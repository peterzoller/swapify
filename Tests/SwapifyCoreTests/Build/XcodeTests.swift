import Foundation
import Testing
@testable import SwapifyCore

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
