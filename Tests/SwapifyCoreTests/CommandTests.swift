import Foundation
import Testing
@testable import SwapifyCore

@Suite struct ShellSplitTests {
    @Test func splitsOnSpaces() {
        #expect(Shell.split("swift-frontend -frontend -c  a.swift") == ["swift-frontend", "-frontend", "-c", "a.swift"])
    }

    @Test func keepsEscapesFromXcodeLogs() {
        let line = ##"-load-resolved-plugin /x/lib.dylib\#/x/server\#Macros -debug-info-format\=dwarf"##
        #expect(Shell.split(line) == ["-load-resolved-plugin", "/x/lib.dylib#/x/server#Macros", "-debug-info-format=dwarf"])
    }

    @Test func handlesQuotes() {
        #expect(Shell.split(#"a "b c" 'd\e' "f\"g""#) == ["a", "b c", #"d\e"#, #"f"g"#])
    }

    /// Inside double quotes a backslash escapes `$`, a backtick, `"` and itself, and stays otherwise.
    @Test func keepsABackslashThatEscapesNothingInDoubleQuotes() {
        #expect(Shell.split(#""a\b" "c\$d" "e\\f" g\ h"#) == [#"a\b"#, "c$d", #"e\f"#, "g h"])
    }
}

@Suite struct BuildLogTests {
    @Test func mapsEveryPrimaryFileOfABatchJob() {
        let log = """
            CompileSwift normal arm64 (in target 'App' from project 'App')
                /tc/usr/bin/swift-frontend -frontend -c /p/A.swift -primary-file /p/B.swift -primary-file /p/C.swift -o /o/B.o -o /o/C.o
            note: unrelated
            """
        let commands = Xcode.frontendCommands(inBuildLog: log)
        #expect(Set(commands.keys) == ["/p/B.swift", "/p/C.swift"])
        #expect(commands["/p/B.swift"]?.first == "/tc/usr/bin/swift-frontend")
    }

    /// A build for the simulator also compiles a macro plugin for the Mac, and a file can
    /// be in the app and in its widget.
    @Test func keepsTheCommandsOfTheAppAndItsPlatform() {
        func line(_ file: String, module: String, target: String) -> String {
            "    /tc/usr/bin/swift-frontend -frontend -c -primary-file \(file) -module-name \(module) -target \(target) -o /o/x.o\n"
        }
        let simulator = "arm64-apple-ios27.0-simulator"
        let log = line("/p/Macros/Plugin.swift", module: "Plugin", target: "arm64-apple-macos14.0")
            + line("/p/Shared.swift", module: "App", target: simulator)
            + line("/p/Shared.swift", module: "Widget", target: simulator)
            + line("/p/Widget.swift", module: "Widget", target: simulator)
        let commands = Xcode.frontendCommands(inBuildLog: log, for: .simulator, preferring: "App")
        #expect(Set(commands.keys) == ["/p/Shared.swift", "/p/Widget.swift"])
        #expect(Session.moduleName(commands["/p/Shared.swift"] ?? []) == "App")
        #expect(Xcode.frontendCommands(inBuildLog: log).count == 3)  // no platform: every command
    }

    @Test func readsThePlatformOfATarget() {
        #expect(Session.Platform(target: "arm64-apple-ios27.0-simulator") == .simulator)
        #expect(Session.Platform(target: "arm64-apple-ios27.0") == .device)
        #expect(Session.Platform(target: "arm64-apple-macos14.0") == .mac)
        #expect(Session.Platform(target: "arm64-apple-watchos11.0-simulator") == nil)
    }

    /// The app of a scheme that also builds a helper app, which the app embeds, and a test runner.
    @Test func picksTheAppThatNoOtherAppEmbeds() throws {
        let derived = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: derived) }
        let products = derived.appendingPathComponent("Build/Products/Debug")
        func app(_ path: String, id: String) throws {
            let contents = products.appendingPathComponent(path + "/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": "My App"], format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        try app("Main.app", id: "dev.main")
        try app("Main.app/Contents/Library/LoginItems/Helper.app", id: "dev.helper")
        try app("MainUITests-Runner.app", id: "dev.runner")
        try app("Helper.app", id: "dev.helper")  // built last, so the newest
        let built = try Xcode.builtApp(derivedData: derived, mac: true)
        #expect(built.bundleID == "dev.main" && built.module == "My_App")
    }
}

@Suite struct FrontendCommandTests {
    let command = [
        "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
        "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift",
        "-emit-dependencies-path", "/o/B.d", "-serialize-diagnostics-path", "/o/B.dia",
        "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk",
        "-frontend-parseable-output", "-index-store-path", "/index", "-o", "/o/B.o", "-o", "/o/C.o",
    ]

    @Test func compilesOnlyTheEditedFileAndDropsBuildOutputs() {
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
            "/p/B.swift", "-primary-file", "/p/C.swift",
            "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheOtherPrimaryFilesWhenTheSourcesAreInAFileList() {
        let command = [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift", "-o", "/o/B.o", "-o", "/o/C.o",
        ]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/C.swift", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheLocalizedStringsOutput() {
        let command = self.command + ["-emit-localized-strings", "-emit-localized-strings-path", "/o"]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == FrontendCommand.patch(self.command, primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func compilesWithoutCodeCoverage() {
        let command = self.command + ["-profile-generate", "-profile-coverage-mapping"]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == FrontendCommand.patch(self.command, primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func devicePatchesCompileToIRWithoutDebugInfo() {
        let command = self.command + ["-g", "-debug-info-format=dwarf", "-dwarf-version=5"]
        let ir = FrontendCommand.patchIR(command, primary: "/p/C.swift", output: "/tmp/C.ll")
        #expect(ir.contains("-emit-ir") && !ir.contains("-c"))
        #expect(!ir.contains { $0 == "-g" || $0.hasPrefix("-debug-info-format") || $0.hasPrefix("-dwarf-version") })
        #expect(Array(ir.suffix(2)) == ["-o", "/tmp/C.ll"])
        let built = FrontendCommand.patchIR(command, primary: "/p/C.swift", source: "/s/C.swift", output: "/tmp/C0.ll")
        #expect(built.contains("/s/C.swift") && !built.contains("/p/C.swift"))
    }

    @Test func replacesBuiltCopyInFileListForOriginalIR() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-fl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("sources-1")
        let rewritten = dir.appendingPathComponent("copy.SwiftFileList")
        try "/p/A.swift\n/p/C.swift\n".write(to: original, atomically: true, encoding: .utf8)

        let withList = ["/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", original.path, "-primary-file", "/p/C.swift"]
        let replaced = try FrontendCommand.replacing("/p/C.swift", with: "/orig/C.swift", in: withList, list: rewritten)
        #expect(replaced[4] == rewritten.path)
        #expect(try String(contentsOf: rewritten, encoding: .utf8) == "/p/A.swift\n/orig/C.swift\n")

        let ir = FrontendCommand.patchIR(replaced, primary: "/p/C.swift", source: "/orig/C.swift", output: "/tmp/C0.ll")
        #expect(ir.contains("/orig/C.swift") && !ir.contains("/p/C.swift"))
        #expect(try FrontendCommand.replacing("/p/C.swift", with: "/orig/C.swift", in: command, list: rewritten) == command)
    }

    @Test func linksDevicePatchesWithTheDeviceLibraries() {
        let device = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-ios27.0" : $0 }
        let link = FrontendCommand.link(device, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.contains("-L/tc/usr/lib/swift/iphoneos"))
        #expect(FrontendCommand.link(command, objects: [], output: "/x").contains("-L/tc/usr/lib/swift/iphonesimulator"))
    }

    @Test func linksMacPatchesWithTheMacLibraries() {
        let mac = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-macos15.0" : $0 }
        #expect(FrontendCommand.link(mac, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib").contains("-L/tc/usr/lib/swift/macosx"))
    }

    @Test func linksWithTheToolchainNextToTheFrontend() {
        let link = FrontendCommand.link(command, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.first == "/tc/usr/bin/clang")
        #expect(link.contains("-dynamiclib"))
        #expect(link.contains("dynamic_lookup"))
        #expect(link.contains("-L/sdk/usr/lib/swift"))
        #expect(Array(link[1...2]) == ["-target", "arm64-apple-ios27.0-simulator"])
    }
}

@Suite struct MacBuildTests {
    /// A sandboxed app cannot listen for the CLI, and the hardened runtime makes dyld
    /// ignore DYLD_INSERT_LIBRARIES (docs/research/spikes/07-macos).
    @Test func turnsOffTheSandboxAndTheHardenedRuntime() {
        #expect(Xcode.macReloadSettings.contains("ENABLE_APP_SANDBOX=NO"))
        #expect(Xcode.macReloadSettings.contains("ENABLE_HARDENED_RUNTIME=NO"))
        #expect(Xcode.reloadSettings.allSatisfy(Xcode.macReloadSettings.contains))
    }

    @Test func namesTheRunCommandOfThePlatform() {
        var session = Session()
        #expect(session.runCommand == "swapify run")
        session.builtFor = .mac
        #expect(session.builtForMac && session.runCommand == "swapify run --mac")
        session.runningOn = .device  // the app that runs decides, not the last build
        #expect(session.runCommand == "swapify run --device")
    }

    /// A session of 0.2.0 has no platforms. They come from the app's path, as 0.2.0 told them.
    @Test func readsThePlatformsOfAnOlderSession() throws {
        func session(_ json: String) throws -> Session { try JSONDecoder().decode(Session.self, from: Data(json.utf8)) }
        let mac = try session(#"{"appPath":"/p/.swapify/DerivedData/Build/Products/Debug/Desk.app","port":5000}"#)
        #expect(mac.builtFor == .mac && mac.runningOn == .mac)
        let simulator = try session(#"{"appPath":"/p/.swapify/DerivedData/Build/Products/Debug-iphonesimulator/A.app","port":5000}"#)
        #expect(simulator.builtFor == .simulator && simulator.runningOn == .simulator)
        let device = try session(#"{"appPath":"/p/.swapify/DerivedData/Build/Products/Debug-iphoneos/A.app","port":5000,"deviceName":"iPhone"}"#)
        #expect(device.builtFor == .device && device.runningOn == .device)
        #expect(try session("{}").builtFor == nil)
        #expect(try session(#"{"builtFor":"mac","runningOn":"simulator","port":5000}"#).runningOn == .simulator)
    }
}

@Suite struct SessionTests {
    @Test func loadsFilesWrittenWithoutNewerKeys() throws {
        let json = #"{"bundleID":"app","commands":{"/p/A.swift":["swift-frontend"]}}"#
        let session = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(session.bundleID == "app")
        #expect(session.port == 0)
        #expect(session.commands.count == 1)
    }
}

@Suite struct ReloadReportTests {
    @Test func liveSummaryNamesFileTimingAndScreen() {
        var report = ReloadReport(status: .live, files: ["/p/View.swift"])
        report.generation = 3
        report.timings.total = 512
        report.screenshot = "/s.png"
        report.visibleText = ["Today", "3 left"]
        #expect(report.summary == "swapify: View.swift is live in the running app (generation 3, 512 ms). Screenshot: /s.png. Visible text: Today | 3 left")
    }

    @Test func rebuildSummaryNamesTheTypeAndReason() {
        var report = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        report.changedType = "TaskItem"
        report.reason = "stored properties changed"
        #expect(report.summary.contains("The layout of TaskItem changed (stored properties changed)"))
        #expect(report.summary.contains("swapify run"))
    }

    @Test func deviceRebuildSummaryNamesTheDeviceCommand() {
        var report = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        report.rebuildCommand = "swapify run --device"
        #expect(report.summary.hasSuffix("Run `swapify run --device` to rebuild."))
    }

    @Test func headlineIsOneShortLine() {
        var live = ReloadReport(status: .live, files: ["/p/View.swift"])
        live.timings.total = 512
        #expect(live.headline == "swapify: View.swift live in 512 ms")

        var broken = ReloadReport(status: .compileError, files: ["/p/View.swift"])
        broken.errors = ["View.swift:3: error: cannot find 'x' in scope"]
        #expect(broken.headline == "swapify: View.swift does not compile, the app keeps the previous code")

        var rebuild = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        rebuild.changedType = "TaskItem"
        #expect(rebuild.headline == "swapify: Model.swift needs a rebuild, the layout of TaskItem changed")
    }
}

@Suite struct SimulatorChoiceTests {
    @Test func prefersTheLastRunsSimulatorWhenBooted() {
        #expect(Simulator.choose(booted: ["B", "A"], preferred: "B") == "B")
    }

    @Test func otherwiseTakesTheFirstByUDID() {
        #expect(Simulator.choose(booted: ["B", "A"], preferred: "C") == "A")
        #expect(Simulator.choose(booted: ["B", "A"], preferred: nil) == "A")
        #expect(Simulator.choose(booted: [], preferred: "A") == nil)
    }
}
