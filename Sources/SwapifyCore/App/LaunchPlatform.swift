import Foundation

/// Where to build for and launch.
public enum RunTarget: Sendable, Equatable {
    /// The simulator with this UDID. Without one: the simulator of the last launch if it
    /// is still booted, then any booted simulator, and otherwise a new one. `deviceSet` is
    /// a simctl device set, for simulators outside Simulator.app.
    case simulator(udid: String? = nil, deviceSet: String? = nil)
    case device(Device)
    case mac

    public var platform: Session.Platform {
        switch self {
        case .simulator: .simulator
        case .device: .device
        case .mac: .mac
        }
    }
}

/// A place an app can run in: how the built app gets there and starts. The rest of a
/// launch is the same for every place, and is in `Launcher.launch`.
protocol LaunchPlatform {
    var platform: Session.Platform { get }

    /// Throws if the app cannot start there now. Runs before the last launch is touched.
    func checkReady() throws

    /// Installs the built app and starts it with the agent, which listens on `port` and
    /// asks for `token`. The app's output goes to `console`. `last` is the launch before
    /// this one. Returns where the app runs.
    func start(app: URL, bundleID: String, port: UInt16, token: String, console: URL,
               after last: Session.Launch?) throws -> Session.Launch.Place

    /// How long the agent may take to answer, in seconds, and the pause between two tries.
    var patience: (seconds: Int, pause: TimeInterval) { get }

    /// Between two tries: throws if the app in `place` will not answer any more.
    func checkStarting(in place: Session.Launch.Place, port: UInt16, console: URL) throws

    /// Why no agent answered in time.
    func timedOut(console: URL) -> String
}

extension LaunchPlatform {
    func checkReady() throws {}

    var patience: (seconds: Int, pause: TimeInterval) { (20, 0.2) }

    func checkStarting(in place: Session.Launch.Place, port: UInt16, console: URL) throws {}

    func timedOut(console: URL) -> String {
        "The agent did not start within \(patience.seconds) s. See \(console.path)"
    }
}

/// A simulator, through `simctl`.
struct SimulatorLaunch: LaunchPlatform {
    var udid: String?
    var deviceSet: String?
    let platform = Session.Platform.simulator

    func start(app: URL, bundleID: String, port: UInt16, token: String, console: URL,
               after last: Session.Launch?) throws -> Session.Launch.Place {
        let simulator = Simulator(deviceSet: deviceSet)
        // The simulator of the last launch, if it was in this device set.
        var previous: String?
        if case .simulator(let udid, let set) = last?.place, set == deviceSet { previous = udid }
        let device = try udid ?? simulator.bootedDevice(preferring: previous) ?? simulator.bootNewestiPhone()
        let agent = try Resources.agent(for: .simulator)
        try simulator.install(app: app, on: device)
        try simulator.launch(bundleID: bundleID, on: device, agent: agent, port: port, token: token, console: console)
        return .simulator(udid: device, deviceSet: deviceSet)
    }
}

/// An iPhone, through `devicectl`.
struct DeviceLaunch: LaunchPlatform {
    var device: Device
    var workspace: Workspace
    let platform = Session.Platform.device

    func checkReady() throws {
        guard device.developerMode else { throw SwapifyError(Launcher.developerModeOff(device)) }
        guard try !device.isLocked() else { throw SwapifyError("\(device.name) is locked. Unlock it, then run again.") }
    }

    /// Installs the device build, signs the agent with the app's identity, copies it
    /// into the app's `tmp/`, and launches the app with it.
    func start(app: URL, bundleID: String, port: UInt16, token: String, console: URL,
               after last: Session.Launch?) throws -> Session.Launch.Place {
        try device.install(app: app)
        let identity = try DevicePatches.signingIdentity(of: app)
        let agent = try device.copyToTemporaryDirectory(
            try DevicePatches(workspace: workspace).signedAgent(identity: identity), bundleID: bundleID)
        var phone = Session.Launch.OnDevice(udid: device.udid, name: device.name, signingIdentity: identity)
        phone.consolePID = try device.launch(
            bundleID: bundleID,
            environment: ["DYLD_INSERT_LIBRARIES": agent, "SWAPIFY_PORT": String(port), "SWAPIFY_TOKEN": token,
                          "OS_ACTIVITY_DT_MODE": "YES"],
            console: console)
        phone.host = try device.tunnelAddress()
        return .device(phone)
    }

    var patience: (seconds: Int, pause: TimeInterval) { (40, 0.3) }

    func checkStarting(in place: Session.Launch.Place, port: UInt16, console: URL) throws {
        let output = (try? String(contentsOf: console, encoding: .utf8)) ?? ""
        if case .device(let phone) = place, let pid = phone.consolePID, waitpid(pid, nil, WNOHANG) == pid {
            throw SwapifyError("The app did not start on \(device.name):\n" + output.suffix(1500))
        }
        // The port is free on the Mac, where it was chosen, but taken on the phone.
        if output.contains("cannot listen on port \(port)") {
            throw SwapifyError("Port \(port) is in use on \(device.name). Run `swapify run --device` again: it takes another port.")
        }
    }

    func timedOut(console: URL) -> String {
        (try? device.isLocked()) == true ? "\(device.name) locked while the app started. Unlock it, then run again."
            : "The agent did not start within \(patience.seconds) s. See \(console.path)"
    }
}

/// This Mac, through LaunchServices, as Finder starts an app.
struct MacLaunch: LaunchPlatform {
    let platform = Session.Platform.mac

    /// Quits the copy that the last launch started, then opens the build with the agent.
    func start(app: URL, bundleID: String, port: UInt16, token: String, console: URL,
               after last: Session.Launch?) throws -> Session.Launch.Place {
        Self.quit(executable: app.appendingPathComponent("Contents/MacOS").path + "/")
        let agent = try Resources.agent(for: .mac)
        try? FileManager.default.removeItem(at: console)
        let open = try Shell.run(["/usr/bin/open", "-n", "--env", "DYLD_INSERT_LIBRARIES=\(agent.path)",
                                  "--env", "SWAPIFY_PORT=\(port)", "--env", "SWAPIFY_TOKEN=\(token)",
                                  "--env", "OS_ACTIVITY_DT_MODE=YES",
                                  "--stdout", console.path, "--stderr", console.path, app.path])
        guard open.succeeded else { throw SwapifyError("Launching \(app.path) failed:\n\(open.output)") }
        return .mac
    }

    /// Quits the running copies of the app whose executables are in the folder
    /// `executable`: found by the path of each process's executable, not by its command
    /// line, which a debugger or a `tail` of the app's log has too. One that does not quit
    /// in 5 s is killed.
    static func quit(executable: String) {
        var all = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pids = all.prefix(max(count, 0)).filter { pid in
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            return pid != getpid() && length > 0
                && String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self).hasPrefix(executable)
        }
        for (signal, seconds) in [(SIGTERM, 5.0), (SIGKILL, 2.0)] {
            let running = pids.filter { kill($0, 0) == 0 }
            guard !running.isEmpty else { return }
            for pid in running { kill(pid, signal) }
            let deadline = Date().addingTimeInterval(seconds)
            while running.contains(where: { kill($0, 0) == 0 }), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        }
    }
}
