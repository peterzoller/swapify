import Foundation

public enum Xcode {
    /// Debug build settings that make an app reloadable. They are passed on the
    /// xcodebuild command line, so the project itself needs no changes.
    public static let reloadSettings = [
        // One architecture: the simulator runs the host's.
        "ARCHS=arm64",
        // Prints every swift-frontend command into the build log.
        "EMIT_FRONTEND_COMMAND_LINES=YES",
        // Cached builds refer to llvmcas:// inputs, which a single-file compile cannot use.
        "COMPILATION_CACHE_ENABLE_CACHING=NO",
        // Every function reads its dynamic replacement chain root first.
        "OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -enable-implicit-dynamic",
    ]

    /// A device build also exports every declaration, `private` ones included, so a
    /// patch can bind to the app's types instead of patching code. See
    /// docs/architecture.md, "On a device".
    public static let deviceReloadSettings = reloadSettings.map {
        $0.hasPrefix("OTHER_SWIFT_FLAGS=") ? $0 + " -Xfrontend -enable-private-imports" : $0
    }

    /// A macOS build also turns off the App Sandbox, which Xcode's macOS app template turns
    /// on: a sandboxed app cannot listen for the CLI or read patches from `.swapify/`. The
    /// hardened runtime would make dyld ignore DYLD_INSERT_LIBRARIES. Both apply to this
    /// Debug build only.
    public static let macReloadSettings = reloadSettings + ["ENABLE_APP_SANDBOX=NO", "ENABLE_HARDENED_RUNTIME=NO"]

    /// Xcode projects and workspaces directly in `directory`, workspaces first.
    public static func projects(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let workspaces = names.filter { $0.hasSuffix(".xcworkspace") }.sorted()
        let projects = names.filter { $0.hasSuffix(".xcodeproj") }.sorted()
        return workspaces + projects
    }

    public static func schemes(project: URL) throws -> [String] {
        let flag = project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
        let result = try Shell.run(["xcodebuild", "-list", "-json", flag, project.path])
        guard result.succeeded, let start = result.output.firstIndex(of: "{") else {
            throw SwapifyError("xcodebuild -list failed for \(project.path):\n\(result.output)")
        }
        let json = try JSONSerialization.jsonObject(with: Data(result.output[start...].utf8)) as? [String: Any]
        let container = (json?["workspace"] ?? json?["project"]) as? [String: Any]
        return container?["schemes"] as? [String] ?? []
    }

    /// Builds for `platform`: the simulator, macOS, or the device with the UDID `device`,
    /// with the project's own signing. Like Xcode, a device build may update provisioning
    /// profiles and register the device with the team.
    public static func build(project: URL, scheme: String, configuration: String = "Debug", buildSettings: [String] = [],
                             derivedData: URL, log: URL,
                             for platform: Session.Platform = .simulator, device: String? = nil) throws -> ProcessResult {
        try Shell.run(buildArguments(project: project, scheme: scheme, configuration: configuration, buildSettings: buildSettings,
                                     derivedData: derivedData, for: platform, device: device),
                      log: log)
    }

    /// The `xcodebuild` command of `build`. The project's `buildSettings` come after
    /// swapify's: one with the name of a setting of swapify's replaces it.
    static func buildArguments(project: URL, scheme: String, configuration: String, buildSettings: [String],
                               derivedData: URL, for platform: Session.Platform, device: String?) -> [String] {
        let flag = project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
        let destination: [String]
        switch platform {
        case .simulator: destination = ["-destination", "generic/platform=iOS Simulator"] + reloadSettings
        case .mac: destination = ["-destination", "platform=macOS,arch=arm64"] + macReloadSettings
        case .device:
            destination = ["-destination", "id=\(device ?? "")", "-allowProvisioningUpdates",
                           "-allowProvisioningDeviceRegistration"] + deviceReloadSettings
        }
        return ["xcodebuild", flag, project.path, "-scheme", scheme, "-configuration", configuration,
                "-derivedDataPath", derivedData.path] + destination + buildSettings + ["build"]
    }

    /// A clear message for the build failures that device builds add.
    public static func signingProblem(inBuildLog log: String) -> String? {
        guard log.contains("requires a development team") else { return nil }
        return "The project has no signing team, which a device build needs. In Xcode, select the app target, "
            + "open Signing & Capabilities, and pick a Team. Then run `swapify run --device` again."
    }

    /// Source path -> frontend command, for each file the build compiled. A
    /// batch job compiles several primary files with one command.
    ///
    /// With `platform`, only the commands for it: a build also compiles macro plugins, for
    /// the Mac, and can compile a watch app. A file that several targets compile, such as
    /// one shared with a widget, keeps the command of module `module`, the app's: a patch
    /// compiled as the widget's module would replace nothing in the app.
    public static func frontendCommands(inBuildLog log: String, for platform: Session.Platform? = nil,
                                        preferring module: String? = nil) -> [String: CompileCommand] {
        var commands: [String: CompileCommand] = [:]
        for line in log.split(separator: "\n") where line.contains("swift-frontend -frontend -c ") {
            let command = CompileCommand(Shell.split(line.drop { $0 == " " }))
            if let platform, let built = command.platform, built != platform { continue }
            for file in command.primaryFiles {
                if let module, let known = commands[file], known.moduleName == module, command.moduleName != module { continue }
                commands[file] = command
            }
        }
        return commands
    }

    public static func errors(inBuildLog log: String) -> [String] {
        log.split(separator: "\n").filter { $0.contains("error:") }.prefix(30).map(String.init)
    }

    /// The app the build made, in the simulator products directory, or the device or macOS
    /// one: the most recently built one that is no test runner and that no other app there
    /// embeds, as an app embeds its helper or watch app. `module` is its Swift module's name.
    public static func builtApp(derivedData: URL, configuration: String = "Debug",
                                for platform: Session.Platform = .simulator) throws -> (path: URL, bundleID: String, module: String) {
        let products = derivedData.appendingPathComponent(platform == .mac ? "Build/Products/\(configuration)"
                                                          : platform == .device ? "Build/Products/\(configuration)-iphoneos"
                                                          : "Build/Products/\(configuration)-iphonesimulator")
        let all = ((try? FileManager.default.contentsOfDirectory(
            at: products, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasSuffix("-Runner.app") }
        let embedded = all.count < 2 ? [] : all.filter { inner in
            all.contains { outer in
                guard outer != inner, let files = FileManager.default.enumerator(atPath: outer.path) else { return false }
                return files.contains { ($0 as? NSString)?.lastPathComponent == inner.lastPathComponent }
            }
        }
        let apps = all.filter { !embedded.contains($0) }
        let newest = apps.max { a, b in
            let dateA = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let dateB = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return dateA < dateB
        }
        guard let app = newest else { throw SwapifyError("The build produced no .app in \(products.path)") }
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: app.appendingPathComponent(platform == .mac ? "Contents/Info.plist" : "Info.plist")), format: nil) as? [String: Any]
        guard let bundleID = plist?["CFBundleIdentifier"] as? String else {
            throw SwapifyError("\(app.lastPathComponent) has no CFBundleIdentifier")
        }
        let executable = plist?["CFBundleExecutable"] as? String ?? app.deletingPathExtension().lastPathComponent
        return (app, bundleID, moduleName(ofExecutable: executable))
    }

    /// The Swift module of an app with this executable: named after the product, with what
    /// an identifier cannot have as `_`.
    static func moduleName(ofExecutable executable: String) -> String {
        let module = String(executable.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        return module.first?.isNumber == true ? "_" + module : module
    }
}
