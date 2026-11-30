import Foundation

/// Environment checks for `swapify doctor` and the MCP `status` tool.
public struct Doctor: Sendable {
    public struct Check: Codable, Sendable {
        public enum Status: String, Codable, Sendable { case ok, warning, failure }
        public var name: String
        public var status: Status
        public var detail: String
    }

    public let workspace: Workspace?

    public init(workspace: Workspace?) {
        self.workspace = workspace
    }

    public func run() -> [Check] {
        var checks = [mac(), xcode(), agentDylib()]
        guard let workspace else {
            checks.append(Check(name: "Project", status: .failure,
                                detail: "No swapify.json here or above. Run `swapify init` in the project directory."))
            return checks
        }
        checks.append(configuration(workspace))
        let session = workspace.loadSession()
        checks.append(build(session))
        // Where the app runs, or before the first launch, where the build is for.
        switch session.launch?.place {
        case .simulator(let udid, let deviceSet): checks.append(simulator(udid: udid, deviceSet: deviceSet))
        case .device(let phone): checks.append(device(phone))
        case .mac: break
        case nil: if session.build.platform != .mac { checks.append(simulator(udid: nil, deviceSet: nil)) }
        }
        checks.append(agent(workspace))
        return checks
    }

    private func mac() -> Check {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine == "arm64"
            ? Check(name: "Mac", status: .ok, detail: "Apple silicon")
            : Check(name: "Mac", status: .failure, detail: "swapify needs an Apple silicon Mac; this one is \(machine).")
    }

    private func xcode() -> Check {
        guard let result = try? Shell.run(["xcodebuild", "-version"]), result.succeeded else {
            return Check(name: "Xcode", status: .failure, detail: "xcodebuild not found. Install Xcode and run xcode-select.")
        }
        let version = result.output.split(separator: "\n").joined(separator: ", ")
        // "Xcode 27.2": swapify uses compiler and SwiftUI behavior of Xcode 26 and later.
        let major = result.output.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) } ?? 0
        guard major >= 26 else {
            return Check(name: "Xcode", status: .failure, detail: "swapify needs Xcode 26 or later; this is \(version).")
        }
        return Check(name: "Xcode", status: .ok, detail: version)
    }

    private func agentDylib() -> Check {
        // A check looks, and does not build: in a source checkout the agent is built by `swapify run`.
        do {
            let url = try Resources.agent(for: .simulator, build: false)
            _ = try Resources.agent(for: .device, build: false)
            _ = try Resources.agent(for: .mac, build: false)
            return Check(name: "Agent", status: .ok, detail: url.deletingLastPathComponent().path + " (simulator, device and macOS)")
        } catch {
            let notBuilt = "\(error)".contains("not built yet")
            return Check(name: "Agent", status: notBuilt ? .warning : .failure, detail: "\(error)")
        }
    }

    private func configuration(_ workspace: Workspace) -> Check {
        do {
            let configuration = try workspace.loadConfiguration()
            let exists = FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent(configuration.project).path)
            return exists
                ? Check(name: "Project", status: .ok, detail: "\(configuration.project), scheme \(configuration.scheme)")
                : Check(name: "Project", status: .failure, detail: "\(configuration.project) does not exist")
        } catch {
            return Check(name: "Project", status: .failure, detail: "\(error)")
        }
    }

    private func build(_ session: Session) -> Check {
        guard let app = session.build.appPath, FileManager.default.fileExists(atPath: app) else {
            return Check(name: "Build", status: .warning, detail: "Not built yet. Run `swapify run`.")
        }
        return Check(name: "Build", status: .ok,
                     detail: "\(URL(fileURLWithPath: app).lastPathComponent), \(session.build.commands.count) reloadable Swift files")
    }

    private func simulator(udid: String?, deviceSet: String?) -> Check {
        let simulator = Simulator(deviceSet: deviceSet)
        guard let booted = try? simulator.bootedDevice(preferring: udid) else {
            return Check(name: "Simulator", status: .warning, detail: "None booted. `swapify run` boots one.")
        }
        return Check(name: "Simulator", status: .ok, detail: "Booted: \(booted)")
    }

    /// The iPhone of the last `swapify run --device`: connected, Developer Mode, unlocked.
    private func device(_ phone: Session.Launch.OnDevice) -> Check {
        let name = phone.name, udid = phone.udid
        guard let device = try? Device.connected().first(where: { $0.udid == udid }) else {
            return Check(name: "iPhone", status: .failure, detail: "\(name) is not connected. Connect it by cable or on the same Wi-Fi.")
        }
        if !device.developerMode {
            return Check(name: "iPhone", status: .failure, detail: Launcher.developerModeOff(device))
        }
        if (try? device.isLocked()) == true {
            return Check(name: "iPhone", status: .warning, detail: "\(name) is locked, so the app is suspended. Unlock it.")
        }
        return Check(name: "iPhone", status: .ok, detail: "\(name), connected, Developer Mode on, unlocked")
    }

    private func agent(_ workspace: Workspace) -> Check {
        guard let launch = workspace.loadSession().launch else {
            return Check(name: "App", status: .warning, detail: "Not launched with swapify yet.")
        }
        let ping: AgentPing
        do {
            ping = try Agent(workspace: workspace).ping()
        } catch {
            return Check(name: "App", status: .warning, detail: launch.device == nil
                         ? "Not answering on port \(launch.port). It is closed, suspended, or crashed." : "\(error)")
        }
        if !ping.speaksThisProtocol {
            return Check(name: "App", status: .failure,
                         detail: "Agent protocol \(ping.protocol ?? 0), CLI protocol \(agentProtocolVersion). Run `swapify run`.")
        }
        if ping.swiftUIRefresh != true {
            return Check(name: "App", status: .warning,
                         detail: "\(ping.bundleID) runs, but this version of \(launch.platform == .mac ? "macOS" : "iOS") lacks the SwiftUI refresh symbols. Reloads apply; views redraw on their next update.")
        }
        let debugger = ping.traced.map { $0 ? ", a debugger is attached" : ", no debugger" } ?? ""
        return Check(name: "App", status: .ok, detail: "\(ping.bundleID), generation \(ping.generation)\(debugger)")
    }
}
