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
        #expect(commands["/p/B.swift"]?.arguments.first == "/tc/usr/bin/swift-frontend")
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
        #expect(commands["/p/Shared.swift"]?.moduleName == "App")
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
        let built = try Xcode.builtApp(derivedData: derived, for: .mac)
        #expect(built.bundleID == "dev.main" && built.module == "My_App")
    }
}

@Suite struct BuildCommandTests {
    @Test func buildsDebugUnlessTheProjectNamesAConfiguration() {
        let project = URL(fileURLWithPath: "/p/App.xcworkspace"), derived = URL(fileURLWithPath: "/p/.swapify/DerivedData")
        let plain = Xcode.buildArguments(project: project, scheme: "App", configuration: "Debug", buildSettings: [],
                                         derivedData: derived, for: .simulator, device: nil)
        #expect(Array(plain.prefix(8)) == ["xcodebuild", "-workspace", "/p/App.xcworkspace", "-scheme", "App",
                                          "-configuration", "Debug", "-derivedDataPath"])
        #expect(plain.last == "build")

        let named = Xcode.buildArguments(project: project, scheme: "App", configuration: "Debug-Staging",
                                         buildSettings: ["ENTITLEMENTS_ALLOWED=YES", "OTHER_SWIFT_FLAGS=-DSTAGING"],
                                         derivedData: derived, for: .simulator, device: nil)
        #expect(named[named.firstIndex(of: "-configuration")! + 1] == "Debug-Staging")
        // After swapify's own settings, so that the last OTHER_SWIFT_FLAGS is the project's.
        let own = named.firstIndex(of: "OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -enable-implicit-dynamic")!
        #expect(named.firstIndex(of: "OTHER_SWIFT_FLAGS=-DSTAGING")! > own)
        #expect(Array(named.suffix(3)) == ["ENTITLEMENTS_ALLOWED=YES", "OTHER_SWIFT_FLAGS=-DSTAGING", "build"])
    }

    @Test func findsTheAppInTheProductsOfItsConfiguration() throws {
        let derived = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: derived) }
        let app = derived.appendingPathComponent("Build/Products/Debug-Staging-iphonesimulator/App.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.app", "CFBundleExecutable": "App"], format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        #expect(try Xcode.builtApp(derivedData: derived, configuration: "Debug-Staging").bundleID == "dev.app")
        #expect(throws: SwapifyError.self) { try Xcode.builtApp(derivedData: derived) }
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

}
