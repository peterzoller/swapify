import Foundation

/// The wire protocol version this CLI speaks. See docs/protocol.md.
public let agentProtocolVersion = 4

public struct AgentPing: Decodable, Sendable {
    public var ok: Bool
    public var `protocol`: Int?
    public var generation: Int
    public var bundleID: String
    public var swiftUIRefresh: Bool?
    /// Set by a device agent: whether a debugger is attached (P_TRACED).
    public var traced: Bool?

    /// Whether the agent speaks the protocol of this CLI.
    public var speaksThisProtocol: Bool { `protocol` == agentProtocolVersion }
}

public struct UIElement: Codable, Sendable, Equatable {
    public var label: String
    public var value: String
    public var identifier: String?
    public var traits: [String]
    /// x, y, width, height in points.
    public var frame: [Double]
}

/// What the app answered to a patch.
public struct PatchLoad: Sendable, Equatable {
    public enum Answer: Sendable, Equatable {
        /// The patch is in the app. `generation` is the app's count of patches, and `ms`
        /// the time of dlopen and the redirects.
        case loaded(generation: Int?, ms: Int)
        /// The agent's layout guard refused the patch: the stored layout of `type`, a
        /// descriptor symbol, differs from the app's.
        case needsRebuild(type: String?, reason: String?, error: String)
        /// The app did not take the patch.
        case refused(String)
    }

    public var answer: Answer
    /// A device app: the time to send it the patch, in ms. Nil for a simulator or macOS app.
    public var transferMs: Int?
}

/// No element took the tap. The description is the agent's reason.
public struct TapRefused: Error, CustomStringConvertible, Sendable {
    public let description: String
}

/// What a person asked for in the app (point and ask): the element they pointed at, and
/// what should change. See `swapify listen`.
public struct PointRequest: Sendable, Equatable {
    public var id: Int
    public var text: String
    /// The element, as `elements()` describes it, or nil for the screen as a whole.
    public var element: UIElement?
    /// The app's classes around the element, innermost first: its views and view
    /// controllers, and SwiftUI hosting views. Runtime names, which can be mangled.
    public var classes: [String]
    /// The screen as a PNG, with the element framed.
    public var screenshot: Data?

    public init(id: Int, text: String, element: UIElement? = nil, classes: [String] = [], screenshot: Data? = nil) {
        self.id = id
        self.text = text
        self.element = element
        self.classes = classes
        self.screenshot = screenshot
    }
}

/// How a request goes, for the app to show.
public enum PointState: String, Sendable {
    case working, done, failed
}

// The replies as they are on the wire. See docs/protocol.md.

private struct LoadReply: Decodable {
    var ok: Bool
    var generation: Int?
    var dlopenMs: Double?
    var patchMs: Double?
    var error: String?
    var needsRebuild: Bool?
    var type: String?
    var reason: String?
}

private struct RefreshReply: Decodable {
    var ok: Bool
    var ms: Double?
    var error: String?
}

private struct SnapshotReply: Decodable {
    var ok: Bool
    var path: String?
    /// The PNG, base64, when the command had no path (a device app).
    var png: String?
    var error: String?
}

/// The reply to `put`: where the agent stored the bytes.
private struct PutReply: Decodable {
    var ok: Bool
    var path: String?
    var error: String?
}

private struct UIReply: Decodable {
    var ok: Bool
    var elements: [UIElement]?
}

private struct TapReply: Decodable {
    var ok: Bool
    var element: UIElement?
    var error: String?
}

private struct PointNextReply: Decodable {
    var ok: Bool
    var request: Request?
    var error: String?

    struct Request: Decodable {
        var id: Int
        var text: String
        var element: UIElement?
        var classes: [String]?
        var png: String?
    }
}

private struct OKReply: Decodable {
    var ok: Bool
    var error: String?
}

private struct CallReply: Decodable {
    var ok: Bool
    var value: String?
    var threw: Bool?
    var ms: Double?
    var error: String?
}

/// SwapifyAgent inside the app, and what it can do: `ping`, `load`, `call`, `refresh`,
/// `snapshot`, `elements`, `visibleText` and `tap`. Only this file knows the wire
/// protocol: one command per line, one JSON object per line back, and `auth <token>`
/// first on each connection. A simulator or macOS app listens on 127.0.0.1 and shares
/// the Mac's files. A device app listens on the device, the CLI reaches it through the
/// CoreDevice tunnel address, and files travel as bytes.
public struct Agent: Sendable {
    public var port: UInt16
    /// The device's CoreDevice tunnel address, or nil for a simulator app.
    public var host: String?
    /// The session token the agent asks for first.
    public var token: String?
    /// The device the app runs on, to explain a failure and to find a new tunnel address.
    public var device: Device?
    /// Where a new tunnel address is saved.
    public var workspace: Workspace?

    public init(port: UInt16, host: String? = nil, token: String? = nil) {
        self.port = port
        self.host = host
        self.token = token
    }

    /// The agent of the app of `launch`. With no launch, every operation says that the
    /// app is not running.
    public init(launch: Session.Launch?) {
        self.init(port: launch?.port ?? 0, host: launch?.device?.host, token: launch?.token)
        if let phone = launch?.device {
            device = Device(udid: phone.udid, name: phone.name, developerMode: true)
        }
    }

    /// The agent of the app that the workspace's session launched.
    public init(workspace: Workspace) {
        self.init(launch: workspace.loadSession().launch)
        self.workspace = workspace
    }

    // MARK: Operations

    public func ping() throws -> AgentPing { try send("ping", as: AgentPing.self) }

    /// Loads the patch at `dylib` into the app. A device app cannot read the Mac's
    /// files, so it gets the bytes first and says where it put them.
    /// With `sideTypes`, the agent's layout guard skips those classes: SideFields kept
    /// their objects valid.
    public func load(_ dylib: URL, sideTypes: [String] = []) throws -> PatchLoad {
        var path = dylib.path, transfer: Int?
        if device != nil {
            let start = ContinuousClock.now
            let bytes = try Data(contentsOf: dylib)
            // Named after its folder, which is new for each attempt: dlopen returns the
            // image it already has for a known path.
            let name = dylib.deletingLastPathComponent().lastPathComponent + ".dylib"
            let put = try send("put \(name) \(bytes.count)", payload: bytes, as: PutReply.self)
            guard put.ok, let stored = put.path else {
                return PatchLoad(answer: .refused(put.error ?? "The app did not take the patch."))
            }
            (path, transfer) = (stored, milliseconds(since: start))
        }
        let command = sideTypes.isEmpty ? "load \(path)" : "load-side \(sideTypes.joined(separator: ",")) \(path)"
        let reply = try send(command, as: LoadReply.self)
        guard reply.ok else {
            let error = reply.error ?? "The agent rejected the patch."
            return PatchLoad(answer: reply.needsRebuild == true
                             ? .needsRebuild(type: reply.type, reason: reply.reason, error: error) : .refused(error),
                             transferMs: transfer)
        }
        return PatchLoad(answer: .loaded(generation: reply.generation, ms: Int((reply.dlopenMs ?? 0) + (reply.patchMs ?? 0))),
                         transferMs: transfer)
    }

    /// Runs the entry `symbol` of a loaded eval patch on the app's main thread (`swapify
    /// eval`). Returns what the code returned, as text, whether it threw, and the time it took.
    public func call(_ symbol: String) throws -> (value: String, threw: Bool, ms: Int) {
        let reply = try send("call \(symbol)", as: CallReply.self)
        guard reply.ok else {
            throw SwapifyError(reply.error?.hasPrefix("unknown command") == true
                ? "The app's agent is older than this swapify. Run `swapify run` again." : reply.error ?? "The app did not run the code.")
        }
        return (reply.value ?? "", reply.threw == true, Int(reply.ms ?? 0))
    }

    /// Redraws what the last patch changed. Returns the time in ms, and the agent's
    /// message when it could not.
    public func refresh() throws -> (ms: Int, error: String?) {
        let reply = try send("refresh", as: RefreshReply.self)
        return (Int(reply.ms ?? 0), reply.ok ? nil : reply.error ?? "SwiftUI refresh failed.")
    }

    /// Renders the app into a PNG at `file`, and returns the path of the PNG. A simulator
    /// or macOS app writes it. A device app sends the PNG back, and this side writes it.
    public func snapshot(to file: URL) throws -> String {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if device != nil {
            let reply = try send("snapshot", as: SnapshotReply.self)
            guard reply.ok, let png = reply.png.flatMap({ Data(base64Encoded: $0) }) else {
                throw SwapifyError(reply.error.map { $0 == "no visible window" ? "The app is not on screen." : $0 }
                                   ?? "Snapshot failed")
            }
            try png.write(to: file)
            return file.path
        }
        let reply = try send("snapshot \(file.path)", as: SnapshotReply.self)
        guard reply.ok, let written = reply.path else { throw SwapifyError(reply.error ?? "Snapshot failed") }
        return written
    }

    /// The visible accessibility elements, top to bottom.
    public func elements() throws -> [UIElement] {
        try send("ui", as: UIReply.self).elements ?? []
    }

    /// Accessibility labels on screen, top to bottom, without repeats.
    public func visibleText() throws -> [String] {
        var seen = Set<String>()
        return try elements().map(\.label).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Activates the visible element with this accessibility label or identifier, and
    /// returns it. Throws `TapRefused` when no element took the tap.
    public func tap(_ label: String) throws -> UIElement? {
        let reply = try send("tap \(label)", as: TapReply.self)
        guard reply.ok else { throw TapRefused(description: reply.error ?? "The element did not respond to activation.") }
        return reply.element
    }

    /// The request a person made in the app since the last call, or nil. Each call also
    /// tells the app that a listener runs: it shows its point button while one does.
    public func nextPointRequest() throws -> PointRequest? {
        let reply = try send("point-next", as: PointNextReply.self)
        guard reply.ok else { throw SwapifyError(reply.error ?? "The app did not take point-next.") }
        guard let request = reply.request else { return nil }
        return PointRequest(id: request.id, text: request.text, element: request.element, classes: request.classes ?? [],
                            screenshot: request.png.flatMap { Data(base64Encoded: $0) })
    }

    /// Shows in the app how request `id` goes. False if the app has no such request in
    /// progress, for example after a launch.
    @discardableResult
    public func reportPoint(_ id: Int, _ state: PointState, _ text: String) throws -> Bool {
        try send("point-status \(id) \(state.rawValue) \(text)", as: OKReply.self).ok
    }

    // MARK: The wire

    func send<Reply: Decodable>(_ command: String, payload: Data = Data(), as reply: Reply.Type) throws -> Reply {
        let line = try sendRaw(command, payload: payload)
        do {
            return try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
        } catch {
            throw SwapifyError("Unexpected agent reply to `\(command)`: \(line.prefix(500))")
        }
    }

    /// Sends one command line, then `payload` as raw bytes, and returns the reply line.
    /// An app that does not answer may have crashed: then the error says how, from the
    /// app's console log. Point and ask's polling, every second while the app is gone,
    /// does not read the log.
    func sendRaw(_ command: String, payload: Data = Data()) throws -> String {
        do {
            return try sendOnce(command, payload: payload)
        } catch {
            guard !command.hasPrefix("point-"), let workspace, let crash = ConsoleLog(workspace: workspace).crashReport()
            else { throw error }
            throw SwapifyError(crash)
        }
    }

    private func sendOnce(_ command: String, payload: Data) throws -> String {
        guard let device else { return try exchange(command, payload: payload) }
        do {
            return try exchange(command, payload: payload)
        } catch let error as Unreachable {
            // The CoreDevice tunnel can come back with a new address: read it again once.
            guard let address = try? device.tunnelAddress(), address != host else { throw explain(device, error) }
            if let workspace {
                var session = workspace.loadSession()
                session.launch?.device?.host = address
                try? workspace.save(session)
            }
            var retry = self
            retry.host = address
            do { return try retry.exchange(command, payload: payload) } catch { throw explain(device, error) }
        } catch {
            throw explain(device, error)
        }
    }

    /// A device app did not answer: say whether the phone is locked.
    private func explain(_ device: Device, _ error: Error) -> Error {
        if error is SwapifyError, "\(error)".contains("refused the session token") { return error }
        if (try? device.isLocked()) == true {
            return SwapifyError("\(device.name) is locked, so the app is suspended. Unlock it and try again; the app keeps its state.")
        }
        return SwapifyError("The app on \(device.name) did not answer: the phone's screen is off, or the app is in "
                            + "the background or stopped. Wake the phone and bring the app to the front, or run `swapify run --device`.")
    }

    private struct Unreachable: Error {}

    /// One connection for several commands. On a device, each new connection costs a
    /// tunnel round trip and `auth`, about 90 ms; a reload sends five commands.
    public func keepingConnection() -> Agent {
        var agent = self
        agent.kept = Kept()
        return agent
    }

    private final class Kept: @unchecked Sendable {
        var connection: Connection?
    }

    private var kept: Kept?

    private func exchange(_ command: String, payload: Data) throws -> String {
        guard let kept else { return try open().request(command, payload: payload) }
        // A request that failed is never sent again: the app may have run it, and a second
        // `load` or `tap` is not the same as one. The failed connection is dropped.
        let connection = try kept.connection ?? open()
        kept.connection = nil
        let reply = try connection.request(command, payload: payload)
        kept.connection = connection
        return reply
    }

    /// Connects and sends `auth`.
    private func open() throws -> Connection {
        let fd: Int32
        do { fd = try connectSocket() } catch { throw host == nil ? error : Unreachable() }
        let connection = Connection(fd: fd)
        // A suspended app (in the background, or stopped in a debugger) never answers, and
        // never reads. An app that went away must not end this process with SIGPIPE.
        var timeout = timeval(tv_sec: 10, tv_usec: 0), yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        if let token {
            try writeAll(fd, Data("auth \(token)\n".utf8))
            guard let reply = try? connection.reader.line() else { throw SwapifyError("The app did not answer.") }
            guard reply.contains(#""ok":true"#) else {
                throw SwapifyError("The agent refused the session token. Run `swapify run` again, with `--device` or `--mac` as before.")
            }
        }
        return connection
    }

    /// An open connection: lines out, lines back.
    private final class Connection {
        let fd: Int32
        var reader: LineReader

        init(fd: Int32) {
            self.fd = fd
            reader = LineReader(fd: fd)
        }

        deinit { close(fd) }

        func request(_ command: String, payload: Data) throws -> String {
            try writeAll(fd, Data((Agent.escaped(command) + "\n").utf8) + payload)
            guard let reply = try? reader.line(), !reply.isEmpty else {
                throw SwapifyError(
                    "The app did not answer. It crashed, or it is suspended: in the background or stopped in the debugger.")
            }
            return reply
        }
    }

    /// A command as one line: a backslash becomes `\\`, a line feed `\n` and a carriage
    /// return `\r`. The agent reverses it. Without this, a label of two lines would be
    /// two commands.
    static func escaped(_ command: String) -> String {
        guard command.contains(where: { $0 == "\\" || $0.isNewline }) else { return command }
        return command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\r\n", with: "\\r\\n")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
    }

    private func connectSocket() throws -> Int32 {
        guard port != 0 else { throw SwapifyError("The app is not running with swapify. Run `swapify run`.") }
        guard let host else {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw SwapifyError("Cannot open a socket: \(String(cString: strerror(errno)))") }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                close(fd)
                throw SwapifyError("The app is not running with swapify. Run `swapify run`.")
            }
            return fd
        }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let address = info else {
            throw SwapifyError("\(host) is not an address.")
        }
        defer { freeaddrinfo(info) }
        let fd = socket(address.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SwapifyError("Cannot open a socket: \(String(cString: strerror(errno)))") }
        // A device that went away leaves the connect hanging, so wait 5 s at most.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        let started = connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0
            || (errno == EINPROGRESS && poll(&ready, 1, 5000) == 1
                && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0)
        guard started else {
            close(fd)
            throw SwapifyError("Cannot reach the app on the device at [\(host)]:\(port).")
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    /// A TCP port on 127.0.0.1 that is free now. Simulator apps share the
    /// host's network stack, so the app can listen on it.
    public static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SwapifyError("Cannot open a socket: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw SwapifyError("No free TCP port on 127.0.0.1") }
        return UInt16(bigEndian: address.sin_port)
    }
}

private func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { buffer in
        var sent = 0
        while sent < buffer.count {
            let n = write(fd, buffer.baseAddress! + sent, buffer.count - sent)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw SwapifyError("Cannot write to the agent") }
            sent += n
        }
    }
}

/// Reads newline-terminated lines from a socket, in chunks.
private struct LineReader {
    let fd: Int32
    var buffer = Data()

    mutating func line() throws -> String {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...end)
                return line
            }
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw SwapifyError("The agent closed the connection.") }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
