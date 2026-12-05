import Foundation

public struct BuildReport: Codable, Sendable {
    public var app: String
    public var bundleID: String
    public var reloadableFiles: Int
    public var ms: Int
    /// New files that were reloaded but that this build did not compile.
    public var notInTarget: [String] = []

    /// The line for each file of `notInTarget`.
    public static func notInTargetMessages(_ files: [String]) -> [String] {
        files.map { "\(URL(fileURLWithPath: $0).lastPathComponent) is not in the target; add it in Xcode." }
    }
}

public struct LaunchReport: Codable, Sendable {
    public var udid: String
    public var bundleID: String
    public var port: UInt16
    public var console: String
    /// The device's name when the app runs on a device.
    public var device: String?
    /// On a device: whether a debugger is attached to the app.
    public var traced: Bool?
    /// The first reload of a process pays a one-time dlopen cost. Launch pays
    /// it by reloading one unchanged file, which also checks the pipeline.
    public var warmup: ReloadReport?
    /// A launch without a build starts the code of the last build. The files reloaded
    /// since then are reloaded again in its warm-up, so that the app runs what they say.
    public var reapplied: [String] = []
}

/// Builds the app with reload settings, and launches it with the agent.
public struct Launcher: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public func build(for target: RunTarget = .simulator()) throws -> BuildReport {
        try workspace.locked { try buildLocked(for: target) }
    }

    private func buildLocked(for target: RunTarget) throws -> BuildReport {
        let start = ContinuousClock.now
        let started = Date()
        let configuration = try workspace.loadConfiguration()
        var session = workspace.loadSession()
        try FileManager.default.createDirectory(at: workspace.stateDirectory, withIntermediateDirectories: true)

        let platform = target.platform
        var device: String?
        if case .device(let phone) = target { device = phone.udid }
        let project = workspace.root.appendingPathComponent(configuration.project)
        let result = try Xcode.build(project: project, scheme: configuration.scheme,
                                     derivedData: workspace.derivedData, log: workspace.buildLog, for: platform, device: device)
        let log = (try? String(contentsOf: workspace.buildLog, encoding: .utf8)) ?? ""
        guard result.succeeded else {
            if platform == .device, let problem = Xcode.signingProblem(inBuildLog: log) { throw SwapifyError(problem) }
            let errors = Xcode.errors(inBuildLog: log)
                + BuildReport.notInTargetMessages(session.build.borrowed.keys.sorted().filter { FileManager.default.fileExists(atPath: $0) })
            throw SwapifyError("The build failed. Full log: \(workspace.buildLog.path)\n" + errors.joined(separator: "\n"))
        }

        // Commands are printed only for files that compiled in this build.
        let app = try Xcode.builtApp(derivedData: workspace.derivedData, for: platform)
        if let last = session.build.platform, last != platform { try workspace.remember(session.build.commands, for: last) }
        let notInTarget = session.recordBuild(Xcode.frontendCommands(inBuildLog: log, for: platform, preferring: app.module),
                                              for: platform, remembered: workspace.rememberedCommands(for: platform))
        guard !session.build.commands.isEmpty else {
            throw SwapifyError("The build was up to date, so no compile commands were captured. "
                               + "Delete \(workspace.derivedData.path) and build again.")
        }
        try BuiltFiles(workspace: workspace).save(Array(session.build.commands.keys), builtSince: started)
        try? FileManager.default.removeItem(at: workspace.links)  // of the files changed since the last build
        if platform == .device { try DevicePatches(workspace: workspace).prepare(app: app.path) }
        session.build.appPath = app.path.path
        session.build.bundleID = app.bundleID
        try workspace.save(session)
        return BuildReport(app: app.path.path, bundleID: app.bundleID,
                           reloadableFiles: session.build.commands.count, ms: milliseconds(since: start), notInTarget: notInTarget)
    }

    /// Installs and launches the built app with the agent on `target`, then waits for its
    /// first screen.
    public func launch(on target: RunTarget = .simulator()) throws -> LaunchReport {
        switch target {
        case .simulator(let udid, let deviceSet): try launch(SimulatorLaunch(udid: udid, deviceSet: deviceSet))
        case .device(let device): try launch(DeviceLaunch(device: device, workspace: workspace))
        case .mac: try launch(MacLaunch())
        }
    }

    /// Builds, then launches, with no reload of another command in between: such a reload
    /// would patch the app that still runs with the commands of the new build.
    public func run(on target: RunTarget = .simulator()) throws -> (build: BuildReport, launch: LaunchReport) {
        try workspace.locked {
            let build = try build(for: target)
            return (build, try launch(on: target))
        }
    }

    /// A launch, which is the same in every place but for how the app gets there and
    /// starts (`platform`): a new port and token, the start, the launch record in the
    /// session, the wait for the app's agent and first screen, and the warm-up reload.
    /// The session gets its new launch once the app has started, so a start that fails
    /// leaves the record of the app that may still run.
    func launch(_ platform: some LaunchPlatform) throws -> LaunchReport {
        try workspace.locked {
            var session = workspace.loadSession()
            guard let appPath = session.build.appPath, let bundleID = session.build.bundleID,
                  session.build.platform == platform.platform else {
                throw SwapifyError(Self.notBuilt(for: platform.platform, last: session.build.platform))
            }
            try platform.checkReady()
            // The console of the last launch on a device.
            Self.stopConsole(session.launch?.device?.consolePID)
            let port = try Agent.freePort(), token = Session.newToken(), console = workspace.consoleLog
            workspace.removeReloadFiles()
            let place = try platform.start(app: URL(fileURLWithPath: appPath), bundleID: bundleID, port: port, token: token,
                                           console: console, after: session.launch)
            let launch = Session.Launch(place: place, port: port, token: token)
            session.launch = launch
            try workspace.save(session)

            // A plain connection: the device checks of Agent(launch:) cost a second per try.
            let ping = try waitForApp(Agent(port: port, host: launch.device?.host, token: token), bundleID: bundleID,
                                      seconds: platform.patience.seconds, pause: platform.patience.pause,
                                      check: {
                                          try platform.checkStarting(in: place, port: port, console: console)
                                          if let crash = ConsoleLog(workspace: workspace).crashReport() { throw SwapifyError(crash) }
                                      },
                                      timedOut: { platform.timedOut(console: console) })
            var report: LaunchReport
            switch place {
            case .simulator(let udid, _):
                report = LaunchReport(udid: udid, bundleID: bundleID, port: port, console: console.path)
            case .device(let phone):
                report = LaunchReport(udid: phone.udid, bundleID: bundleID, port: port, console: console.path)
                report.device = phone.name
                report.traced = ping.traced
            case .mac:
                report = LaunchReport(udid: "macOS", bundleID: bundleID, port: port, console: console.path)
            }
            report.reapplied = session.build.changed.filter { FileManager.default.fileExists(atPath: $0) }
            report.warmup = try warmUp(session, reloading: report.reapplied)
            return report
        }
    }

    /// Why a launch on `platform` has nothing to start. `last` is the platform of the last build.
    private static func notBuilt(for platform: Session.Platform, last: Session.Platform?) -> String {
        switch platform {
        case .simulator:
            last.map { "The last build is for \($0.name). Run `swapify run` to build for the simulator." }
                ?? "Nothing is built yet. Run `swapify run`."
        case .device: "Nothing is built for a device yet. Run `swapify run --device`."
        case .mac: "Nothing is built for macOS yet. Run `swapify run --mac`."
        }
    }

    /// The first reload of a process pays a one-time dlopen cost. This reloads `changed`,
    /// the files reloaded since the build, which the new process does not run yet. With
    /// none, it reloads one unchanged file to pay the cost, which also checks the whole
    /// pipeline: the smallest file that has a copy from the build, so that the layout
    /// guard runs too.
    private func warmUp(_ session: Session, reloading changed: [String]) throws -> ReloadReport? {
        if !changed.isEmpty { return try Reloader(workspace: workspace).reload(files: changed, snapshot: false, markChanged: false) }
        let built = BuiltFiles(workspace: workspace)
        let size = { (file: String) in ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.intValue }
        let files = session.build.commands.keys.compactMap { file in size(file).map { (file, $0) } }
        guard let file = files.filter({ built.hasCopy(of: $0.0) }).min(by: { ($0.1, $0.0) < ($1.1, $1.0) })?.0
                ?? files.map(\.0).min() else { return nil }
        return try Reloader(workspace: workspace).reload(files: [file], snapshot: false, markChanged: false)
    }

    /// Waits for this launch's agent to answer, then for the app's first screen: its
    /// accessibility elements. An app that has none, such as a game view or a menu bar
    /// app, is ready `settle` after its agent first answered. `check` runs between tries
    /// and can throw, and `timedOut` is the message when no agent answers in `seconds`.
    func waitForApp(_ agent: Agent, bundleID: String, seconds: Int, pause: TimeInterval = 0.2, settle: Duration = .seconds(3),
                    check: () throws -> Void = {}, timedOut: () -> String) throws -> AgentPing {
        let deadline = ContinuousClock.now + .seconds(seconds)
        var answered: ContinuousClock.Instant?
        while true {
            if let ping = try? agent.ping(), ping.bundleID == bundleID {
                guard ping.speaksThisProtocol else {
                    throw SwapifyError("The agent speaks protocol \(ping.protocol ?? 0), this CLI \(agentProtocolVersion). Reinstall swapify.")
                }
                let first = answered ?? .now
                answered = first
                let elements = (try? agent.elements()) ?? []
                if !elements.isEmpty || ContinuousClock.now - first > settle { return ping }
            }
            try check()
            guard ContinuousClock.now < deadline else { throw SwapifyError(timedOut()) }
            Thread.sleep(forTimeInterval: pause)
        }
    }

    public static func developerModeOff(_ device: Device) -> String {
        "Developer Mode is off on \(device.name). Turn it on in Settings > Privacy & Security > Developer Mode, "
            + "restart the phone, then run again."
    }

    /// Stops the `devicectl` that held the previous device app's console. If this process
    /// started it, as `swapify mcp` does, which lives on, this also waits for it: a child
    /// that nobody waits for stays in the process table.
    static func stopConsole(_ pid: Int32?) {
        guard let pid, pid > 0,
              (try? Shell.run(["ps", "-p", String(pid), "-o", "command="]))?.output.contains("devicectl") == true
        else { return }
        kill(pid, SIGTERM)
        for _ in 0..<40 where waitpid(pid, nil, WNOHANG) == 0 { Thread.sleep(forTimeInterval: 0.05) }
    }
}
