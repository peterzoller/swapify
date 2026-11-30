import Foundation
import Testing
@testable import SwapifyCore

@Suite struct DeviceTokenTests {
    @Test func tokenIs128RandomBits() {
        let token = Session.newToken()
        #expect(token.count == 32)
        #expect(token.allSatisfy { $0.isHexDigit })
        #expect(token != Session.newToken())
    }

    @Test func sessionFileIsReadableByItsOwnerOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        var session = Session()
        session.launch = Session.Launch(place: .mac, port: 1)
        try workspace.save(session)
        let attributes = try FileManager.default.attributesOfItem(atPath: workspace.sessionFile.path)
        let mode = attributes[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(workspace.loadSession().launch?.token == session.launch?.token)
    }

    @Test func sendsTheTokenFirst() throws {
        let agent = try FakeAgent(token: "secret")
        let ping = try Agent(port: agent.port, host: "127.0.0.1", token: "secret").ping()
        #expect(ping.bundleID == "app")
        #expect(agent.lines() == ["auth secret", "ping"])
    }

    @Test func reportsAWrongToken() throws {
        let agent = try FakeAgent(token: "secret")
        #expect(throws: SwapifyError.self) { try Agent(port: agent.port, host: "127.0.0.1", token: "wrong").ping() }
        #expect(agent.lines() == ["auth wrong"])
    }

    @Test func aSimulatorAppGetsTheTokenToo() throws {
        let agent = try FakeAgent(token: "secret")
        _ = try Agent(port: agent.port, token: "secret").ping()
        #expect(agent.lines() == ["auth secret", "ping"])
    }
}

@Suite struct AgentConnectionTests {
    @Test func aCommandIsOneLineWhateverItsText() {
        #expect(Agent.escaped("tap Save") == "tap Save")
        #expect(Agent.escaped("tap Save\nChanges") == #"tap Save\nChanges"#)
        #expect(Agent.escaped("tap a\r\nb") == #"tap a\r\nb"#)
        #expect(Agent.escaped(#"load /p/a\b.dylib"#) == #"load /p/a\\b.dylib"#)
    }

    @Test func aLabelOfTwoLinesIsOneCommand() throws {
        let agent = try FakeAgent(token: "secret")
        _ = try? Agent(port: agent.port, token: "secret").sendRaw("tap Save\nload /tmp/other.dylib")
        #expect(agent.lines() == ["auth secret", #"tap Save\nload /tmp/other.dylib"#])
    }

    @Test func aKeptConnectionCarriesSeveralCommands() throws {
        let agent = try FakeAgent(token: "secret")
        do {
            let kept = Agent(port: agent.port, token: "secret").keepingConnection()
            _ = try kept.ping()
            _ = try kept.ping()
        }
        #expect(agent.lines() == ["auth secret", "ping", "ping"])
    }

    /// The app may have run a command whose reply did not arrive, so it is not sent again.
    @Test func aFailedRequestIsNotSentAgain() throws {
        let agent = try FakeAgent(token: "secret", answers: 1)
        do {
            let kept = Agent(port: agent.port, token: "secret").keepingConnection()
            _ = try kept.ping()
            #expect(throws: SwapifyError.self) { try kept.sendRaw("load /tmp/patch.dylib") }
        }
        #expect(agent.lines() == ["auth secret", "ping", "load /tmp/patch.dylib"])
    }
}

/// Each operation of `Agent` against the fake agent: the line it sends, and what it
/// makes of the reply.
@Suite struct AgentOperationTests {
    private func simulatorApp(_ fake: FakeAgent) -> Agent { Agent(port: fake.port, token: "secret") }

    /// An agent as `Agent(session:)` makes it for an app on a device.
    private func deviceApp(_ fake: FakeAgent) -> Agent {
        var agent = Agent(port: fake.port, host: "127.0.0.1", token: "secret")
        agent.device = Device(udid: "U", name: "Phone", developerMode: true)
        return agent
    }

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
    }

    @Test func aSimulatorAppLoadsThePatchFromTheMacsDisk() throws {
        let fake = try FakeAgent(token: "secret", replies: ["load": #"{"ok":true,"generation":3,"dlopenMs":1.4,"patchMs":2.2}"#])
        let load = try simulatorApp(fake).load(URL(fileURLWithPath: "/p/7-abcd/patch.dylib"))
        #expect(load == PatchLoad(answer: .loaded(generation: 3, ms: 3), transferMs: nil))
        #expect(fake.lines() == ["auth secret", "load /p/7-abcd/patch.dylib"])
    }

    @Test func aPatchWithSideFieldsNamesItsClasses() throws {
        let fake = try FakeAgent(token: "secret", replies: ["load-side": #"{"ok":true,"generation":4}"#])
        let load = try simulatorApp(fake).load(URL(fileURLWithPath: "/p/8-abcd/side.dylib"), sideTypes: ["$s4Demo1ACMn", "$s4Demo1BCMn"])
        #expect(load.answer == .loaded(generation: 4, ms: 0))
        #expect(fake.lines() == ["auth secret", "load-side $s4Demo1ACMn,$s4Demo1BCMn /p/8-abcd/side.dylib"])
    }

    /// A device app cannot read the Mac's files: it gets the bytes, and loads its own copy.
    @Test func aDeviceAppGetsTheBytesOfThePatchFirst() throws {
        let folder = temporaryFolder().appendingPathComponent("7-abcd")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0A, 0x00, 0x0A])  // line feeds too: the bytes are not lines
        try bytes.write(to: folder.appendingPathComponent("patch.dylib"))
        let fake = try FakeAgent(token: "secret", replies: ["put": #"{"ok":true,"path":"/app/tmp/7-abcd.dylib"}"#,
                                                            "load": #"{"ok":true,"generation":1}"#])
        let load = try deviceApp(fake).keepingConnection().load(folder.appendingPathComponent("patch.dylib"))
        #expect(load.answer == .loaded(generation: 1, ms: 0))
        #expect(load.transferMs != nil)
        #expect(fake.lines() == ["auth secret", "put 7-abcd.dylib 7", "load /app/tmp/7-abcd.dylib"])
        #expect(fake.receivedPayloads() == [bytes])
    }

    @Test func aDeviceAppThatDoesNotTakeTheBytesLoadsNothing() throws {
        let folder = temporaryFolder().appendingPathComponent("7-abcd")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("patch.dylib"))
        let fake = try FakeAgent(token: "secret", replies: ["put": #"{"ok":false,"error":"no space left"}"#])
        let load = try deviceApp(fake).keepingConnection().load(folder.appendingPathComponent("patch.dylib"))
        #expect(load == PatchLoad(answer: .refused("no space left"), transferMs: nil))
        #expect(fake.lines() == ["auth secret", "put 7-abcd.dylib 3"])
    }

    @Test func theAgentsLayoutGuardAsksForARebuild() throws {
        let reply = #"{"ok":false,"needsRebuild":true,"type":"$s4Demo5ModelCMn","reason":"a stored property was added","error":"layout changed"}"#
        let fake = try FakeAgent(token: "secret", replies: ["load": reply])
        let load = try simulatorApp(fake).load(URL(fileURLWithPath: "/p/1-a/patch.dylib"))
        #expect(load.answer == .needsRebuild(type: "$s4Demo5ModelCMn", reason: "a stored property was added", error: "layout changed"))
        _ = fake.lines()
    }

    @Test func aPatchTheAppRejectsCarriesItsReason() throws {
        let fake = try FakeAgent(token: "secret", replies: ["load": #"{"ok":false,"error":"dlopen: symbol not found"}"#])
        #expect(try simulatorApp(fake).load(URL(fileURLWithPath: "/p/1-a/patch.dylib")).answer == .refused("dlopen: symbol not found"))
        _ = fake.lines()
        let silent = try FakeAgent(token: "secret", replies: ["load": #"{"ok":false}"#])
        #expect(try simulatorApp(silent).load(URL(fileURLWithPath: "/p/1-a/patch.dylib")).answer == .refused("The agent rejected the patch."))
        _ = silent.lines()
    }

    @Test func refreshGivesItsTimeAndItsFailure() throws {
        let fake = try FakeAgent(token: "secret", replies: ["refresh": #"{"ok":true,"hosts":2,"ms":12.7}"#])
        let refresh = try simulatorApp(fake).refresh()
        #expect(refresh.ms == 12 && refresh.error == nil)
        #expect(fake.lines() == ["auth secret", "refresh"])
        let failing = try FakeAgent(token: "secret", replies: ["refresh": #"{"ok":false}"#])
        #expect(try simulatorApp(failing).refresh().error == "SwiftUI refresh failed.")
        _ = failing.lines()
    }

    /// A simulator or macOS app writes the PNG: the command carries the path.
    @Test func aSimulatorAppWritesItsSnapshot() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("screens/reload-1.png")
        let fake = try FakeAgent(token: "secret", replies: ["snapshot": #"{"ok":true,"path":"\#(file.path)"}"#])
        #expect(try simulatorApp(fake).snapshot(to: file) == file.path)
        #expect(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))  // for the app to write into
        #expect(fake.lines() == ["auth secret", "snapshot \(file.path)"])
    }

    /// A device app sends the PNG back, and this side writes it.
    @Test func aDeviceAppSendsItsSnapshot() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("screens/reload-1.png")
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let fake = try FakeAgent(token: "secret", replies: ["snapshot": #"{"ok":true,"png":"\#(png.base64EncodedString())"}"#])
        #expect(try deviceApp(fake).keepingConnection().snapshot(to: file) == file.path)
        #expect(try Data(contentsOf: file) == png)
        #expect(fake.lines() == ["auth secret", "snapshot"])
    }

    @Test func aDeviceAppOffScreenSaysSo() throws {
        let fake = try FakeAgent(token: "secret", replies: ["snapshot": #"{"ok":false,"error":"no visible window"}"#])
        let file = temporaryFolder().appendingPathComponent("a.png")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect { try deviceApp(fake).keepingConnection().snapshot(to: file) } throws: { "\($0)" == "The app is not on screen." }
        _ = fake.lines()
    }

    @Test func visibleTextIsEachLabelOnce() throws {
        let element = { (label: String) in #"{"label":"\#(label)","value":"","traits":[],"frame":[0,0,10,10]}"# }
        let reply = #"{"ok":true,"elements":[\#(["Save", "", "Save", "Cancel"].map(element).joined(separator: ","))]}"#
        let fake = try FakeAgent(token: "secret", replies: ["ui": reply])
        do {
            let agent = simulatorApp(fake).keepingConnection()
            #expect(try agent.elements().map(\.label) == ["Save", "", "Save", "Cancel"])
            #expect(try agent.visibleText() == ["Save", "Cancel"])
        }
        #expect(fake.lines() == ["auth secret", "ui", "ui"])
    }

    @Test func tapGivesTheElementThatTookIt() throws {
        let reply = #"{"ok":true,"element":{"label":"Save changes","value":"","traits":["button"],"frame":[0,0,10,10]}}"#
        let fake = try FakeAgent(token: "secret", replies: ["tap": reply])
        #expect(try simulatorApp(fake).tap("save")?.label == "Save changes")
        #expect(fake.lines() == ["auth secret", "tap save"])
    }

    @Test func aTapThatNoElementTookIsRefusedWithTheAgentsReason() throws {
        let fake = try FakeAgent(token: "secret", replies: ["tap": #"{"ok":false,"error":"No visible element is labeled Nope."}"#])
        #expect { try simulatorApp(fake).tap("Nope") } throws: { ($0 as? TapRefused)?.description == "No visible element is labeled Nope." }
        _ = fake.lines()
    }

    @Test func aPersonsRequestComesWithItsElementClassesAndScreenshot() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let element = #"{"label":"Save","value":"","identifier":"save","traits":["button"],"frame":[20,35,57,25]}"#
        let request = #"{"id":3,"text":"make it red","element":\#(element),"classes":["_TtC5Notes8SaveView"],"png":"\#(png.base64EncodedString())"}"#
        let fake = try FakeAgent(token: "secret", replies: ["point-next": #"{"ok":true,"request":\#(request)}"#])
        let next = try #require(try simulatorApp(fake).nextPointRequest())
        #expect(next.id == 3 && next.text == "make it red" && next.classes == ["_TtC5Notes8SaveView"] && next.screenshot == png)
        #expect(next.element?.label == "Save" && next.element?.identifier == "save" && next.element?.frame == [20, 35, 57, 25])
        #expect(fake.lines() == ["auth secret", "point-next"])
    }

    @Test func noRequestIsNilAndAWholeScreenRequestHasNoElement() throws {
        let fake = try FakeAgent(token: "secret", replies: ["point-next": #"{"ok":true}"#])
        #expect(try simulatorApp(fake).nextPointRequest() == nil)
        _ = fake.lines()
        let screen = try FakeAgent(token: "secret", replies: ["point-next": #"{"ok":true,"request":{"id":1,"text":"darker","element":null,"classes":[],"png":""}}"#])
        #expect(try simulatorApp(screen).nextPointRequest() == PointRequest(id: 1, text: "darker", screenshot: Data()))
        _ = screen.lines()
    }

    /// A status of several lines is one command: the agent's summary can have line feeds.
    @Test func aStatusIsOneLine() throws {
        let fake = try FakeAgent(token: "secret", replies: ["point-status": #"{"ok":false,"error":"no request in progress has that id"}"#])
        #expect(try simulatorApp(fake).reportPoint(4, .done, "Done.\nThe title is red.") == false)
        #expect(fake.lines() == ["auth secret", #"point-status 4 done Done.\nThe title is red."#])
    }
}

/// A place for a launch in a test. Its app is a fake agent, which listens once the
/// launch starts it, on the port and with the token that the launch chose.
private final class FakePlace: LaunchPlatform, @unchecked Sendable {
    let platform: Session.Platform
    let place: Session.Launch.Place
    var notReady: String?
    var cannotStart: String?
    private(set) var app: FakeAgent?
    private(set) var token: String?
    /// The launch before this one, as `start` got it.
    private(set) var last: Session.Launch?

    init(_ place: Session.Launch.Place) {
        self.place = place
        platform = Session.Launch(place: place, port: 0).platform
    }

    func checkReady() throws {
        if let notReady { throw SwapifyError(notReady) }
    }

    func start(app: URL, bundleID: String, port: UInt16, token: String, console: URL,
               after last: Session.Launch?) throws -> Session.Launch.Place {
        if let cannotStart { throw SwapifyError(cannotStart) }
        let screen = #"{"ok":true,"elements":[{"label":"Hello","value":"","traits":[],"frame":[0,0,1,1]}]}"#
        self.app = try FakeAgent(token: token, replies: ["ui": screen], port: port)
        self.token = token
        self.last = last
        return place
    }
}

/// The launch sequence, with a fake place in the role of the simulator, the iPhone or the Mac.
@Suite struct LaunchSequenceTests {
    private let phone = Session.Launch.OnDevice(udid: "U", name: "Phone", signingIdentity: "-", host: "127.0.0.1")

    /// A project whose last build is for `platform`, and whose last launch, if any, was in `place`.
    private func workspace(builtFor platform: Session.Platform, lastLaunch place: Session.Launch.Place? = nil) throws -> Workspace {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
        var session = Session()
        session.build.platform = platform
        session.build.appPath = "/built/App.app"
        session.build.bundleID = "app"  // what the fake agent's ping says
        session.launch = place.map { Session.Launch(place: $0, port: 5000, token: "old") }
        session.launch?.generation = 7
        try workspace.save(session)
        return workspace
    }

    @Test func aLaunchRecordsWhereTheAppRunsWithANewPortAndToken() throws {
        let workspace = try workspace(builtFor: .mac, lastLaunch: .simulator(udid: "S", deviceSet: nil))
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try FileManager.default.createDirectory(at: workspace.patches.appendingPathComponent("7-abcd"), withIntermediateDirectories: true)
        let mac = FakePlace(.mac)

        let report = try Launcher(workspace: workspace).launch(mac)

        let launch = try #require(workspace.loadSession().launch)
        #expect(launch.platform == .mac && launch.generation == 0)
        #expect(launch.port != 5000 && launch.token != "old" && launch.token == mac.token)
        #expect(report.udid == "macOS" && report.bundleID == "app" && report.port == launch.port && report.device == nil)
        #expect(mac.last?.port == 5000)  // the place sees the launch before it
        #expect(!FileManager.default.fileExists(atPath: workspace.patches.path))  // no patch of the last app stays
        #expect(mac.app?.lines().prefix(3) == ["auth \(launch.token)", "ping", "auth \(launch.token)"])
    }

    @Test func aLaunchOnADeviceReportsTheDevice() throws {
        let workspace = try workspace(builtFor: .device)
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let device = FakePlace(.device(phone))
        let report = try Launcher(workspace: workspace).launch(device)
        #expect(report.udid == "U" && report.device == "Phone")
        #expect(workspace.loadSession().launch?.device?.name == "Phone")
        _ = device.app?.lines()
    }

    /// The session gets the new launch once the app has started.
    @Test func aStartThatFailsKeepsTheLastLaunch() throws {
        let workspace = try workspace(builtFor: .simulator, lastLaunch: .simulator(udid: "S", deviceSet: nil))
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let simulator = FakePlace(.simulator(udid: "S2", deviceSet: nil))
        simulator.cannotStart = "simctl launch failed"
        #expect { try Launcher(workspace: workspace).launch(simulator) } throws: { "\($0)" == "simctl launch failed" }
        let launch = try #require(workspace.loadSession().launch)
        #expect(launch.port == 5000 && launch.token == "old" && launch.generation == 7)
    }

    @Test func aPlaceThatIsNotReadyStartsNothing() throws {
        let workspace = try workspace(builtFor: .device)
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let device = FakePlace(.device(phone))
        device.notReady = "Phone is locked. Unlock it, then run again."
        #expect { try Launcher(workspace: workspace).launch(device) } throws: { "\($0)" == "Phone is locked. Unlock it, then run again." }
        #expect(device.app == nil && workspace.loadSession().launch == nil)
    }

    @Test func aBuildForAnotherPlatformIsNotLaunched() throws {
        let workspace = try workspace(builtFor: .mac)
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let launcher = Launcher(workspace: workspace)
        let simulator = FakePlace(.simulator(udid: "S", deviceSet: nil)), device = FakePlace(.device(phone))
        #expect { try launcher.launch(simulator) } throws: {
            "\($0)" == "The last build is for macOS. Run `swapify run` to build for the simulator."
        }
        #expect { try launcher.launch(device) } throws: { "\($0)" == "Nothing is built for a device yet. Run `swapify run --device`." }
        #expect(simulator.app == nil && device.app == nil)

        let empty = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
        #expect { try Launcher(workspace: empty).launch(FakePlace(.simulator(udid: "S", deviceSet: nil))) } throws: {
            "\($0)" == "Nothing is built yet. Run `swapify run`."
        }
        #expect { try Launcher(workspace: empty).launch(FakePlace(.mac)) } throws: {
            "\($0)" == "Nothing is built for macOS yet. Run `swapify run --mac`."
        }
    }
}

@Suite struct LaunchTests {
    /// An app with no accessibility elements, such as a game view: the fake agent's `ui`
    /// has none. The launch must not wait for elements that never come.
    @Test func anAppWithNoElementsIsReadyOnceItsAgentAnswers() throws {
        let agent = try FakeAgent(token: "secret")
        let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
        let start = ContinuousClock.now
        let ping = try Launcher(workspace: workspace).waitForApp(
            Agent(port: agent.port, token: "secret"), bundleID: "app", seconds: 5, pause: 0.05, settle: .milliseconds(200)) { "timed out" }
        #expect(ping.bundleID == "app")
        #expect(ContinuousClock.now - start < .seconds(3))
        _ = agent.lines()
    }

    /// The running copy of a macOS app is found by its executable's path.
    @Test func quitsTheProcessesOfAnAppsExecutableFolder() throws {
        let root = URL(fileURLWithPath: realPath(FileManager.default.temporaryDirectory.path)).appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("My (App)+.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: folder.appendingPathComponent("sleeper").path)
        let app = Process(), other = Process()
        app.executableURL = folder.appendingPathComponent("sleeper")
        app.arguments = ["100"]
        FileManager.default.createFile(atPath: folder.appendingPathComponent("log").path, contents: Data())
        other.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        other.arguments = ["-f", folder.appendingPathComponent("log").path]  // names the folder on its command line only
        try app.run()
        try other.run()
        defer { other.terminate() }
        MacLaunch.quit(executable: folder.path + "/")
        app.waitUntilExit()
        #expect(!app.isRunning && other.isRunning)
    }
}
