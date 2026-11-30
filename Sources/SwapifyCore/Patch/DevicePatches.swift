import CryptoKit
import Foundation

/// A patch for an app on a device, and what a device build and launch need for it. A
/// device cannot write code pages, so a device patch is bound to the app's types by dyld
/// instead of jumping to them: its IR (PatchCompiler) is checked by the layout guard,
/// rewritten by PatchBinder, compiled, linked, and signed with the identity that signed
/// the app. See docs/architecture.md, "On a device".
struct DevicePatches {
    let workspace: Workspace

    /// After a device build: the symbols the app's images export. The binder binds
    /// the patch to them.
    func prepare(app: URL) throws {
        let exports = try Shell.run(["xcrun", "dyld_info", "-exports"] + Self.images(in: app).map(\.path))
        guard exports.succeeded else { throw SwapifyError("dyld_info failed:\n\(exports.output)") }
        try exports.output.write(to: workspace.exports, atomically: true, encoding: .utf8)
    }

    /// Guards, binds, links and signs compiled files. A device app has no second layout
    /// guard that could stop a patch, and no side storage: every doubt is a refusal.
    func build(_ units: [PatchCompiler.Unit], session: Session, directory: URL) throws -> PatchBuilder.Outcome {
        let start = ContinuousClock.now
        let exports = PatchBinder.exports(fromDyldInfo: (try? String(contentsOf: workspace.exports, encoding: .utf8)) ?? "")
        guard !exports.isEmpty, let identity = session.launch?.device?.signingIdentity else {
            throw SwapifyError("This device build has no record of the app's symbols. Run `swapify run --device`.")
        }
        if let change = PatchCompiler.layoutChange(in: units) { return .refused(.init(symbol: change.type, reason: change.reason)) }
        if let file = PatchCompiler.unchecked(units).first {
            let reason = "The layout of \(URL(fileURLWithPath: file).lastPathComponent) cannot be checked: its copy "
                + "from the build is missing or does not compile. It was written while the app was built, or Xcode changed since."
            return .refused(.init(reason: reason, errors: [reason]))
        }
        // A type of the app that the patch defines, built in a file that is not in the patch:
        // it moved here from that file, and its layout as built is not at hand.
        let checked = Set(units.compactMap(\.original).flatMap(LayoutGuard.definedTypes))
        for unit in units {
            if let type = LayoutGuard.definedTypes(unit.module).first(where: { exports.contains($0) && !checked.contains($0) }) {
                return .refused(.init(symbol: type, reason: "it moved from a file that is not in this reload"))
            }
        }

        // The modules bind knowing each other: a new type keeps the definitions that
        // the other files of the patch use, such as its metadata.
        let declared = units.reduce(into: Set<String>()) { $0.formUnion($1.module.declarations) }
        let dylib = directory.appendingPathComponent("patch.dylib")
        let guarded = milliseconds(since: start)
        let times: (compileMs: Int, linkMs: Int)
        do {
            times = try PatchBuilder.library(dylib, from: units, name: "bound") { index in
                try PatchBinder.bind(units[index].module, exports: exports, keep: declared).ir
            }
        } catch let tool as PatchBuilder.ToolFailure {
            throw SwapifyError((tool.step == .compile ? "Compiling the bound patch failed:\n" : "Linking the patch failed:\n") + tool.output)
        }
        let sign = try Shell.run(["codesign", "--force", "--sign", identity, dylib.path])
        guard sign.succeeded else { throw SwapifyError("Signing the patch failed:\n\(sign.output)") }
        let compileMs = guarded + times.compileMs
        return .built(PatchBuilder.Patch(dylib: dylib, compileMs: compileMs, linkMs: milliseconds(since: start) - compileMs))
    }

    /// The Mach-O images in an app bundle: the executable, top-level dylibs (Xcode's
    /// `<App>.debug.dylib`), and embedded frameworks.
    static func images(in app: URL) -> [URL] {
        let fileManager = FileManager.default
        let executable = (NSDictionary(contentsOf: app.appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String)
            .map { app.appendingPathComponent($0) }
        let dylibs = ((try? fileManager.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "dylib" }
        let frameworks = ((try? fileManager.contentsOfDirectory(at: app.appendingPathComponent("Frameworks"),
                                                                 includingPropertiesForKeys: nil)) ?? [])
            .map { $0.pathExtension == "framework" ? $0.appendingPathComponent($0.deletingPathExtension().lastPathComponent) : $0 }
        return ([executable].compactMap { $0 } + dylibs + frameworks).filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// The SHA-1 of the certificate that signed `app`, as `codesign --sign` takes it.
    static func signingIdentity(of app: URL) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = directory.appendingPathComponent("cert").path
        try Shell.run(["codesign", "-d", "--extract-certificates=\(prefix)", app.path])
        guard let certificate = try? Data(contentsOf: URL(fileURLWithPath: prefix + "0")) else {
            throw SwapifyError("\(app.lastPathComponent) is not signed with a certificate. A device build needs the project's signing.")
        }
        return Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
    }

    /// Signs a copy of the device agent with the app's identity, so the app may load it.
    func signedAgent(identity: String) throws -> URL {
        let copy = workspace.stateDirectory.appendingPathComponent("SwapifyAgent.dylib")
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: try Resources.agent(for: .device), to: copy)
        let sign = try Shell.run(["codesign", "--force", "--sign", identity, copy.path])
        guard sign.succeeded else { throw SwapifyError("Signing the agent failed:\n\(sign.output)") }
        return copy
    }
}
