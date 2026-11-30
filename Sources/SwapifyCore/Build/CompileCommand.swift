import Foundation

/// The swift-frontend command that the build ran for a source file, and the commands
/// of a patch, which derive from it. Only this file knows the flags of the command.
/// It is stored as the array of its arguments.
public struct CompileCommand: Codable, Sendable, Equatable, ExpressibleByArrayLiteral {
    /// `<toolchain>/usr/bin/swift-frontend`, then its arguments.
    public var arguments: [String]

    public init(_ arguments: [String]) {
        self.arguments = arguments
    }

    public init(arrayLiteral arguments: String...) {
        self.arguments = arguments
    }

    public init(from decoder: Decoder) throws {
        arguments = try decoder.singleValueContainer().decode([String].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(arguments)
    }

    // MARK: What the command says

    private func value(of flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// The module that the file is compiled into.
    var moduleName: String? { value(of: "-module-name") }

    /// The platform of its `-target` triple, or nil if it has none or another one, such as watchOS.
    var platform: Session.Platform? { value(of: "-target").flatMap(Session.Platform.init(target:)) }

    /// The files it compiles. A batch job compiles several with one command.
    var primaryFiles: [String] {
        arguments.indices.filter { arguments[$0] == "-primary-file" && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
    }

    /// Whether `file` is one of its arguments: a source file that it lists itself.
    func names(_ file: String) -> Bool { arguments.contains(file) }

    /// `<toolchain>/usr`: the command is `<toolchain>/usr/bin/swift-frontend`.
    private var toolchain: URL {
        URL(fileURLWithPath: arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: Its source files

    /// The command with `inputs` added as source files. A command that reads its
    /// inputs from a `-filelist` gets a copy of that list with them, written to `list`.
    func adding(_ inputs: [String], list: URL) throws -> CompileCommand {
        guard !inputs.isEmpty else { return self }
        return try rewritingFileList(to: list) { $0 + inputs } ?? CompileCommand(arguments + inputs)
    }

    /// The command with each argument changed by `replacement`, which returns other
    /// arguments than source files as they are. The files of its `-filelist` change too,
    /// in a copy of the list at `list`.
    func replacingSources(list: URL, with replacement: (String) -> String) throws -> CompileCommand {
        let replaced = CompileCommand(arguments.map(replacement))
        return try replaced.rewritingFileList(to: list) { $0.map(replacement) } ?? replaced
    }

    /// The command with the lines of its `-filelist` changed by `change`, in a copy of
    /// the list at `list`. Nil for a command with no file list.
    private func rewritingFileList(to list: URL, _ change: ([String]) -> [String]) throws -> CompileCommand? {
        guard let index = arguments.firstIndex(of: "-filelist"), index + 1 < arguments.count else { return nil }
        let listed = try String(contentsOfFile: arguments[index + 1], encoding: .utf8).split(separator: "\n").map(String.init)
        try change(listed).map { $0 + "\n" }.joined().write(to: list, atomically: true, encoding: .utf8)
        var result = self
        result.arguments[index + 1] = list.path
        return result
    }

    // MARK: The commands of a patch

    /// Compiles only `primary` into `output`. Other primary files become plain
    /// inputs, and the build's supplementary outputs are dropped. The file keeps
    /// its path, so `private` names keep their mangling. A new file, which the
    /// command has as a plain input or in its file list, becomes the primary file.
    func patch(primary: String, output: String) -> [String] {
        var result: [String] = []
        var marked = false
        var index = 0
        // With -filelist every source is already in the list, and swift-frontend
        // rejects plain input files next to it.
        let listed = arguments.contains("-filelist")
        while index < arguments.count {
            let argument = arguments[index]
            let value = index + 1 < arguments.count ? arguments[index + 1] : ""
            if argument == "-primary-file" {
                result += value == primary ? [argument, value] : (listed ? [] : [value])
                marked = marked || value == primary
                index += 2
            } else if argument == primary, !marked {
                result += ["-primary-file", primary]
                marked = true
                index += 1
            } else if Self.dropsValue(argument) {
                index += 2
            } else if Self.dropsFlag(argument) {
                index += 1
            } else {
                result.append(argument)
                index += 1
            }
        }
        return result + (marked ? [] : ["-primary-file", primary]) + ["-o", output]
    }

    /// The patch command for LLVM IR instead of an object, without debug info, which
    /// would name definitions the binder drops. With `source`, that file is compiled in
    /// place of `primary`: the copy of the file as it was built, which the layout guard
    /// compares with the edit.
    func patchIR(primary: String, source: String? = nil, output: String) -> [String] {
        patch(primary: primary, output: output).compactMap { argument in
            if argument == "-c" { return "-emit-ir" }
            if argument == primary, let source { return source }
            let debug = argument == "-g" || argument.hasPrefix("-debug-info-format") || argument.hasPrefix("-dwarf-version")
            return debug ? nil : argument
        }
    }

    /// The patch command for the edit's SIL, where each vtable call names its class and
    /// member (SideFields). Without debug info, like `patchIR`.
    func patchSIL(primary: String, output: String) -> [String] {
        patchIR(primary: primary, output: output).map { $0 == "-emit-ir" ? "-emit-sil" : $0 }
    }

    /// Compiles a patch's IR, as rewritten, to an object with the clang next to swift-frontend.
    func compileIR(_ ir: String, output: String) -> [String] {
        [toolchain.appendingPathComponent("bin/clang").path, "-c", "-target", value(of: "-target") ?? "", "-O0", ir, "-o", output]
    }

    /// Links patch objects into a dylib with the clang next to swift-frontend.
    /// App symbols stay undefined and bind to the running app at load time.
    func link(objects: [String], output: String) -> [String] {
        let sdk = value(of: "-sdk") ?? ""
        let target = value(of: "-target") ?? ""
        let libraries = target.contains("-macos") ? "macosx" : target.hasSuffix("-simulator") ? "iphonesimulator" : "iphoneos"
        return [toolchain.appendingPathComponent("bin/clang").path, "-target", target,
                "-isysroot", sdk, "-dynamiclib"] + objects
            + ["-o", output, "-undefined", "dynamic_lookup", "-Wl,-w",
               "-L\(sdk)/usr/lib/swift", "-L\(toolchain.path)/lib/swift/\(libraries)"]
    }

    /// Build outputs without a value of their own. `-emit-localized-strings`
    /// (SWIFT_EMIT_LOC_STRINGS) writes next to the dropped `-emit-localized-strings-path`,
    /// and without that path, to `/`. The coverage flags (code coverage on in the
    /// scheme) reference `___llvm_profile_runtime`, which the patch dylib cannot link.
    private static func dropsFlag(_ argument: String) -> Bool {
        ["-frontend-parseable-output", "-emit-localized-strings",
         "-profile-generate", "-profile-coverage-mapping"].contains(argument)
    }

    private static func dropsValue(_ argument: String) -> Bool {
        ["-o", "-supplementary-output-file-map", "-serialize-diagnostics-path", "-index-store-path",
         "-index-unit-output-path"].contains(argument)
            || (argument.hasPrefix("-emit-") && argument.hasSuffix("-path"))
    }
}
