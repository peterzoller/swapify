import Foundation

/// What a person or a coding agent does with the app apart from a reload: run it, look
/// at it, and tap it. The CLI and the MCP server read their input, call this, and write
/// the result in their own form, so the two cannot differ in what they do.
public struct AppControl: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    private var agent: Agent { Agent(workspace: workspace) }

    // MARK: Run

    /// Where a run on `platform` goes. `udid` is the simulator's UDID, or the name or
    /// UDID of the iPhone when several are connected. `devices` lists the connected
    /// iPhones. Throws if Developer Mode is off on the iPhone: a build for it would be
    /// for nothing.
    public func target(_ platform: Session.Platform, udid: String? = nil, deviceSet: String? = nil,
                       devices: () throws -> [Device] = Device.connected) throws -> RunTarget {
        switch platform {
        case .simulator: return .simulator(udid: udid, deviceSet: deviceSet)
        case .mac: return .mac
        case .device:
            let device = try Device.choose(devices(), query: udid)
            guard device.developerMode else { throw SwapifyError(Launcher.developerModeOff(device)) }
            return .device(device)
        }
    }

    /// Where a run goes that says only what differs from the last one. Without
    /// `platform`: where the app ran last, else what it was built for, else the
    /// simulator. Without `udid`: the iPhone of the last launch, or in the device set of
    /// the last launch, the simulator of the last launch if it is still booted.
    public func targetLikeLast(_ platform: Session.Platform? = nil, udid: String? = nil,
                               devices: () throws -> [Device] = Device.connected) throws -> RunTarget {
        let session = workspace.loadSession()
        var deviceSet: String?
        if case .simulator(_, let last) = session.launch?.place { deviceSet = last }
        let platform = platform ?? session.launch?.platform ?? session.build.platform ?? .simulator
        return try target(platform, udid: udid ?? (platform == .device ? session.launch?.device?.udid : nil),
                          deviceSet: deviceSet, devices: devices)
    }

    /// Builds the app with reload support and launches it on `target`.
    public func run(on target: RunTarget) throws -> (build: BuildReport, launch: LaunchReport) {
        try Launcher(workspace: workspace).run(on: target)
    }

    /// Launches the last build on `target`, without a build.
    public func launch(on target: RunTarget) throws -> LaunchReport {
        try Launcher(workspace: workspace).launch(on: target)
    }

    // MARK: Look and touch

    /// The visible accessibility elements, top to bottom.
    public func elements() throws -> [UIElement] {
        try agent.elements()
    }

    /// Accessibility labels on screen, top to bottom, without repeats.
    public func visibleText() throws -> [String] {
        try agent.visibleText()
    }

    /// Activates the visible element with this accessibility label or identifier, and
    /// returns it. Throws `TapRefused` when no element took the tap.
    public func tap(_ label: String) throws -> UIElement? {
        try agent.tap(label)
    }

    /// Captures the app into `<name>.png` in the project's screenshots, and returns the
    /// path. With `full`, the capture is the whole screen of the simulator or iPhone,
    /// with the status bar and system alerts. Otherwise, and for a macOS app either way,
    /// the app renders itself: its window.
    public func screenshot(full: Bool = false, named name: String) throws -> String {
        let session = workspace.loadSession()
        let file = workspace.screens.appendingPathComponent(name + ".png")
        try FileManager.default.createDirectory(at: workspace.screens, withIntermediateDirectories: true)
        switch session.launch?.place {
        case .simulator(let udid, let deviceSet) where full:
            try Simulator(deviceSet: deviceSet).screenshot(on: udid, to: file)
            return file.path
        case .device(let phone) where full:
            try Device(udid: phone.udid, name: phone.name, developerMode: true).screenshot(to: file)
            return file.path
        case nil where full && session.build.platform != .mac:
            throw SwapifyError("No simulator yet. Run `swapify run`.")
        default:
            return try agent.snapshot(to: file)
        }
    }
}
