import Foundation
import Testing
@testable import SwapifyCore

/// What the CLI and the MCP server both do through `AppControl`: where a run goes, and
/// how the app is looked at and tapped. No JSON-RPC and no command line is in the way.
@Suite struct AppControlTests {
    private let doomile = Device(udid: "U1", name: "Doomile", developerMode: true)
    private let spare = Device(udid: "U2", name: "Spare", developerMode: true)

    /// A project with the session that `change` makes.
    private func control(_ change: (inout Session) -> Void = { _ in }) throws -> AppControl {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
        var session = Session()
        change(&session)
        try workspace.save(session)
        return AppControl(workspace: workspace)
    }

    private func remove(_ control: AppControl) { try? FileManager.default.removeItem(at: control.workspace.root) }

    @Test func aRunGoesWhereItsFlagsSay() throws {
        let control = try control()
        defer { remove(control) }
        #expect(try control.target(.simulator, udid: "S", deviceSet: "/sets/a") == .simulator(udid: "S", deviceSet: "/sets/a"))
        #expect(try control.target(.mac, udid: "ignored") == .mac)
        #expect(try control.target(.device, udid: "Spare", devices: { [doomile, spare] }) == .device(spare))
    }

    /// A device build takes minutes. It must not start for a phone that cannot run the app.
    @Test func anIPhoneWithDeveloperModeOffIsRefusedBeforeTheBuild() throws {
        let control = try control()
        defer { remove(control) }
        let off = Device(udid: "U3", name: "Fresh", developerMode: false)
        #expect { try control.target(.device, devices: { [off] }) } throws: { "\($0)" == Launcher.developerModeOff(off) }
        #expect { try control.targetLikeLast(.device, devices: { [off] }) } throws: { "\($0)" == Launcher.developerModeOff(off) }
    }

    @Test func aRunLikeTheLastGoesToTheSimulatorTheFirstTime() throws {
        let control = try control()
        defer { remove(control) }
        #expect(try control.targetLikeLast() == .simulator(udid: nil, deviceSet: nil))
    }

    /// The simulator of the last launch is not named: the launch takes it if it is still
    /// booted, and another one if it is not.
    @Test func aRunLikeTheLastStaysInTheDeviceSetAndDoesNotNameTheSimulator() throws {
        let control = try control { $0.launch = Session.Launch(place: .simulator(udid: "S", deviceSet: "/sets/a"), port: 1) }
        defer { remove(control) }
        #expect(try control.targetLikeLast() == .simulator(udid: nil, deviceSet: "/sets/a"))
        #expect(try control.targetLikeLast(udid: "S2") == .simulator(udid: "S2", deviceSet: "/sets/a"))
    }

    @Test func aRunLikeTheLastGoesToTheSameIPhone() throws {
        let control = try control {
            $0.launch = Session.Launch(place: .device(.init(udid: "U2", name: "Spare", signingIdentity: "-")), port: 1)
        }
        defer { remove(control) }
        // Two are connected. The last one is taken, and a name takes the other.
        #expect(try control.targetLikeLast(devices: { [doomile, spare] }) == .device(spare))
        #expect(try control.targetLikeLast(udid: "Doomile", devices: { [doomile, spare] }) == .device(doomile))
    }

    @Test func aRunLikeTheLastFollowsTheLaunchThenTheBuild() throws {
        let launched = try control {
            $0.build.platform = .simulator
            $0.launch = Session.Launch(place: .mac, port: 1)
        }
        defer { remove(launched) }
        #expect(try launched.targetLikeLast() == .mac)
        #expect(try launched.targetLikeLast(.simulator) == .simulator(udid: nil, deviceSet: nil))  // a named platform wins

        let built = try control { $0.build.platform = .mac }
        defer { remove(built) }
        #expect(try built.targetLikeLast() == .mac)
    }

    @Test func aFullScreenshotNeedsAnAppThatWasLaunched() throws {
        let simulator = try control { $0.build.platform = .simulator }
        defer { remove(simulator) }
        #expect { try simulator.screenshot(full: true, named: "a") } throws: { "\($0)" == "No simulator yet. Run `swapify run`." }
        // A macOS app renders itself, full or not: without an app there is nobody to ask.
        let mac = try control { $0.build.platform = .mac }
        defer { remove(mac) }
        #expect { try mac.screenshot(full: true, named: "a") } throws: {
            "\($0)" == "The app is not running with swapify. Run `swapify run`."
        }
    }

    /// Without `full`, and for a macOS app with it, the app renders itself.
    @Test func theAppRendersItsOwnScreenshot() throws {
        for (place, full) in [(Session.Launch.Place.simulator(udid: "S", deviceSet: nil), false), (.mac, true)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
            let workspace = Workspace(root: root)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = workspace.screens.appendingPathComponent("shot.png").path
            let app = try FakeAgent(token: "secret", replies: ["snapshot": #"{"ok":true,"path":"\#(file)"}"#])
            var session = Session()
            session.launch = Session.Launch(place: place, port: app.port, token: "secret")
            try workspace.save(session)
            #expect(try AppControl(workspace: workspace).screenshot(full: full, named: "shot") == file)
            #expect(app.lines() == ["auth secret", "snapshot \(file)"])
        }
    }

    @Test func elementsAndTapsGoToTheAppOfTheLastLaunch() throws {
        let screen = #"{"ok":true,"elements":[{"label":"Save","value":"","traits":["button"],"frame":[0,0,10,10]}]}"#
        let tapped = #"{"ok":true,"element":{"label":"Save","value":"","traits":["button"],"frame":[0,0,10,10]}}"#
        let app = try FakeAgent(token: "secret", replies: ["ui": screen, "tap": tapped])
        let control = try control { $0.launch = Session.Launch(place: .mac, port: app.port, token: "secret") }
        defer { remove(control) }
        #expect(try control.elements().map(\.label) == ["Save"])
        #expect(try control.tap("save")?.label == "Save")
        #expect(try control.visibleText() == ["Save"])
        #expect(app.lines() == ["auth secret", "ui", "auth secret", "tap save", "auth secret", "ui"])
    }
}
