import Foundation
import os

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
        // Closed in every program this process starts: a child that kept it would keep the lock.
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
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

    /// Removes the directories of earlier patches, all but the newest `keeping`: each
    /// reload writes the IR, objects and library of every file it compiles. A library that
    /// the app has loaded stays mapped when its file goes.
    func prunePatches(keeping: Int = 8) {
        let directories = ((try? FileManager.default.contentsOfDirectory(
            at: patches, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (directory, _) in directories.dropFirst(keeping) { try? FileManager.default.removeItem(at: directory) }
    }

    /// After a launch, no patch is loaded: removes every patch, and the screenshots that
    /// reloads took. Screenshots that a person or an agent asked for stay. The console log
    /// starts again too, so what it says is about this launch.
    func removeReloadFiles() {
        try? FileManager.default.removeItem(at: patches)
        try? FileManager.default.removeItem(at: consoleLog)
        try? FileManager.default.removeItem(at: ConsoleLog(workspace: self).shownFile)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: screens.path)) ?? [] where name.hasPrefix("reload-") {
            try? FileManager.default.removeItem(at: screens.appendingPathComponent(name))
        }
    }

    /// The compile commands of the last builds for `platform`, kept while the session has
    /// another platform's. A build prints commands only for the files it compiles, so a
    /// build for a platform that was built before needs the ones it printed then.
    func rememberedCommands(for platform: Session.Platform) -> [String: CompileCommand] {
        CommandStore.read(commandsFile(platform))
    }

    func remember(_ commands: [String: CompileCommand], for platform: Session.Platform) throws {
        try CommandStore.write(commands, to: commandsFile(platform))
    }

    private func commandsFile(_ platform: Session.Platform) -> URL {
        stateDirectory.appendingPathComponent("commands-\(platform.rawValue).json")
    }

    /// The compile commands of the session's build, apart from the session: they change
    /// only with a build, and the session changes at every reload.
    public var commandsFile: URL { stateDirectory.appendingPathComponent("commands.json") }

    public func loadSession() -> Session {
        guard let data = try? Data(contentsOf: sessionFile),
              var session = try? JSONDecoder().decode(Session.self, from: data) else { return Session() }
        // A session of swapify 0.5.0 has its commands in it.
        if session.build.commands.isEmpty { session.build.commands = CommandStore.read(commandsFile) }
        return session
    }

    /// Writes the session readable by its owner only (mode 0600): it holds the agent's token.
    /// The commands go to their own file, which is written only when they changed.
    public func save(_ session: Session) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try CommandStore.write(session.build.commands, to: commandsFile)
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
