import Foundation
import Testing
@testable import SwapifyCore

@Suite struct SessionTests {
    private let phone = Session.Launch.OnDevice(udid: "U", name: "Doomile", signingIdentity: "AB12", consolePID: 77, host: "fd00::1")

    @Test func namesTheRunCommandOfThePlatform() {
        var session = Session()
        #expect(session.runCommand == "swapify run")
        session.build.platform = .mac
        #expect(session.runCommand == "swapify run --mac")
        session.launch = Session.Launch(place: .device(phone), port: 1)  // the app that runs decides, not the last build
        #expect(session.runCommand == "swapify run --device")
    }

    /// A launch makes a new record: the next one has nothing of the one before it.
    @Test func aLaunchHasOnlyWhatItsPlaceHas() {
        var session = Session()
        session.launch = Session.Launch(place: .device(phone), port: 5000)
        #expect(session.launch?.platform == .device && session.launch?.device?.host == "fd00::1")
        session.launch?.generation = 4
        session.launch = Session.Launch(place: .mac, port: 5001)
        #expect(session.launch?.platform == .mac && session.launch?.device == nil && session.launch?.generation == 0)
        #expect(Session.Launch(place: .simulator(udid: "S", deviceSet: nil), port: 1).platform == .simulator)
    }

    /// A tunnel that comes back with another address changes the device's host only.
    @Test func aDevicesHostCanChange() {
        var launch = Session.Launch(place: .device(phone), port: 5000)
        launch.device?.host = "fd00::2"
        #expect(launch.device?.host == "fd00::2" && launch.device?.consolePID == 77)
        var mac = Session.Launch(place: .mac, port: 1)
        mac.device?.host = "fd00::2"
        #expect(mac.device == nil)
    }

    @Test func theSessionFileKeepsBothRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        var session = Session()
        session.build.platform = .device
        session.build.commands = ["/p/A.swift": ["swift-frontend", "-c"]]
        session.build.changed = ["/p/A.swift"]
        for place in [Session.Launch.Place.device(phone), .simulator(udid: "S", deviceSet: "/sets/a"), .mac] {
            session.launch = Session.Launch(place: place, port: 5000)
            session.launch?.generation = 2
            try workspace.save(session)
            let read = workspace.loadSession()
            #expect(read.build.platform == .device && read.build.commands == session.build.commands && read.build.changed == ["/p/A.swift"])
            #expect(read.launch?.port == 5000 && read.launch?.token == session.launch?.token && read.launch?.generation == 2)
            #expect(read.launch?.platform == session.launch?.platform)
            if case .simulator(let udid, let set) = read.launch?.place { #expect(udid == "S" && set == "/sets/a") }
            if case .device = place { #expect(read.launch?.device?.signingIdentity == "AB12" && read.launch?.device?.consolePID == 77) }
        }
    }

    /// The file of 0.2.0 has another shape. It reads as no session: `swapify run` writes a new one.
    @Test func aFileOfAnOlderVersionReadsAsNoSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        try FileManager.default.createDirectory(at: workspace.stateDirectory, withIntermediateDirectories: true)
        try #"{"appPath":"/p/A.app","bundleID":"app","port":5000,"commands":{"/p/A.swift":["swift-frontend"]}}"#
            .write(to: workspace.sessionFile, atomically: true, encoding: .utf8)
        let session = workspace.loadSession()
        #expect(session.launch == nil && session.build.platform == nil && session.build.commands.isEmpty)
    }

    @Test func theAgentOfALaunchIsReachedWhereTheAppRuns() {
        let device = Agent(launch: Session.Launch(place: .device(phone), port: 5000, token: "t"))
        #expect(device.port == 5000 && device.host == "fd00::1" && device.token == "t" && device.device?.name == "Doomile")
        let simulator = Agent(launch: Session.Launch(place: .simulator(udid: "S", deviceSet: nil), port: 5001, token: "t"))
        #expect(simulator.port == 5001 && simulator.host == nil && simulator.device == nil)
        #expect { try Agent(launch: nil).ping() } throws: { "\($0)" == "The app is not running with swapify. Run `swapify run`." }
    }
}
