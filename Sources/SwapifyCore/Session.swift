import Foundation
import os

/// What swapify knows about one running app. Stored in `.swapify/session.json`
/// next to `swapify.json`.
public struct Session: Codable, Sendable {
    public var appPath: String?
    public var bundleID: String?
    public var udid: String?
    public var deviceSet: String?
    public var port: UInt16 = 0
    /// The device's name when the app runs on a device, nil on a simulator.
    public var deviceName: String?
    /// A device app: the SHA-1 of the certificate that signed it, which signs patches too.
    public var signingIdentity: String?
    /// A device app: the detached `devicectl` that holds its console and tunnel.
    public var consolePID: Int32?
    /// A device app: the CoreDevice tunnel address the agent is reached on.
    public var host: String?
    /// The token the app's agent asks for. A new random one per launch.
    public var token: String?
    public var generation = 0
    /// Source file path -> the swift-frontend command that compiled it.
    public var commands: [String: [String]] = [:]
    /// A file the build did not compile -> the compiled file whose command it borrows.
    public var borrowed: [String: String] = [:]
    /// Files reloaded since the last build, in the order of their first reload.
    public var changed: [String] = []

    public init() {}

    /// The app was built for macOS: its products directory is `Debug`, with no platform suffix.
    public var builtForMac: Bool { appPath?.contains("/Build/Products/Debug/") == true }

    /// The command that builds and launches the app where it runs now.
    public var runCommand: String {
        deviceName != nil ? "swapify run --device" : builtForMac ? "swapify run --mac" : "swapify run"
    }

    /// A random 128-bit token, as 32 hex digits. The system generator is cryptographically
    /// secure on Apple platforms and cannot fail.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(UInt64.random(in: .min ... .max, using: &generator), radix: 16) }
            .map { String(repeating: "0", count: 16 - $0.count) + $0 }.joined()
    }

    /// Missing keys keep their defaults, so files from older versions load.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appPath = try container.decodeIfPresent(String.self, forKey: .appPath)
        bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        udid = try container.decodeIfPresent(String.self, forKey: .udid)
        deviceSet = try container.decodeIfPresent(String.self, forKey: .deviceSet)
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        signingIdentity = try container.decodeIfPresent(String.self, forKey: .signingIdentity)
        consolePID = try container.decodeIfPresent(Int32.self, forKey: .consolePID)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        generation = try container.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        commands = try container.decodeIfPresent([String: [String]].self, forKey: .commands) ?? [:]
        borrowed = try container.decodeIfPresent([String: String].self, forKey: .borrowed) ?? [:]
        changed = try container.decodeIfPresent([String].self, forKey: .changed) ?? []
    }
}

/// The project root: the directory with `swapify.json`, and `.swapify/` under it.
public struct Workspace: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = URL(fileURLWithPath: realPath(root.path), isDirectory: true)
    }

    /// The nearest directory at or above `path` that has a `swapify.json` or a
    /// `.swapify/` directory.
    public static func find(from path: URL) -> Workspace? {
        var directory = path.hasDirectoryPath ? path : path.deletingLastPathComponent()
        while true {
            let hasConfig = FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(Configuration.fileName).path)
            let hasState = FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(".swapify/session.json").path)
            if hasConfig || hasState { return Workspace(root: directory) }
            if directory.path == "/" { return nil }
            directory.deleteLastPathComponent()
        }
    }

    /// The path of a source file as the build names it: absolute, with symlinks resolved and
    /// `/private` kept, as the root has it. `file` can be relative to the root, and need
    /// not exist. Without this, a file given through a symlink, or under `/tmp`, is not the
    /// file the build compiled, and is taken for a new one.
    public func sourcePath(_ file: String) -> String {
        let url = URL(fileURLWithPath: file, relativeTo: root)
        if FileManager.default.fileExists(atPath: url.path) { return realPath(url.path) }
        return realPath(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
    }

    /// The lock files this process holds, so that a launch can reload while it holds one.
    private static let held = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Runs `body` while this process holds the project's lock: one reload, build or launch
    /// at a time, whether it comes from `swapify watch`, the hook, the MCP server or a
    /// terminal. Two reloads at once would write the session over each other, and the one
    /// that started first could load its older code last. Waits for the lock, for `timeout`
    /// seconds at most.
    public func locked<Value>(timeout: TimeInterval? = nil, _ body: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let path = stateDirectory.appendingPathComponent("lock").path
        guard Self.held.withLock({ $0.insert(path).inserted }) else { return try body() }
        defer { Self.held.withLock { _ = $0.remove(path) } }
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw SwapifyError("Cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }  // which releases the lock
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw SwapifyError("Cannot lock \(path): \(String(cString: strerror(errno)))")
            }
            if let deadline, Date() > deadline {
                throw SwapifyError("Another swapify command is working on this project, such as a build. Try again when it is done.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return try body()
    }

    public var stateDirectory: URL { root.appendingPathComponent(".swapify", isDirectory: true) }
    public var sessionFile: URL { stateDirectory.appendingPathComponent("session.json") }
    public var derivedData: URL { stateDirectory.appendingPathComponent("DerivedData", isDirectory: true) }
    public var buildLog: URL { stateDirectory.appendingPathComponent("build.log") }
    public var consoleLog: URL { stateDirectory.appendingPathComponent("console.log") }
    public var patches: URL { stateDirectory.appendingPathComponent("patches", isDirectory: true) }
    public var screens: URL { stateDirectory.appendingPathComponent("screens", isDirectory: true) }
    /// Device builds: each reloadable file as it was built, for the layout guard.
    public var originals: URL { stateDirectory.appendingPathComponent("originals", isDirectory: true) }
    /// Device builds: the symbols the app exports, which patches bind to.
    public var exports: URL { stateDirectory.appendingPathComponent("exports.txt") }

    public func loadSession() -> Session {
        guard let data = try? Data(contentsOf: sessionFile) else { return Session() }
        return (try? JSONDecoder().decode(Session.self, from: data)) ?? Session()
    }

    /// Writes the session readable by its owner only (mode 0600): it holds the agent's token.
    public func save(_ session: Session) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let temporary = sessionFile.path + ".\(getpid())"
        guard FileManager.default.createFile(atPath: temporary, contents: try encoder.encode(session),
                                             attributes: [.posixPermissions: 0o600]),
              rename(temporary, sessionFile.path) == 0
        else { throw SwapifyError("Cannot write \(sessionFile.path)") }
    }

    public func loadConfiguration() throws -> Configuration {
        try Configuration.load(from: root)
    }
}
