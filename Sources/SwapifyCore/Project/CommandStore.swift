import Foundation
import os

/// The compile commands of a build, on disk: `.swapify/commands.json` for the session's
/// platform, and `commands-<platform>.json` for another platform's. The files of one batch
/// job share one command, so a project of thousands of files has a few hundred commands.
/// Each is written once, and each file names its command by index:
///
///     {"commands": [["swift-frontend", …], …], "files": {"/p/A.swift": 0, …}}
///
/// A file in the format of swapify 0.5.0, a map of each file to its command, still reads.
enum CommandStore {
    private struct Stored: Codable {
        var commands: [CompileCommand]
        var files: [String: Int]
    }

    static func encode(_ commands: [String: CompileCommand]) throws -> Data {
        var stored = Stored(commands: [], files: [:])
        var index: [[String]: Int] = [:]
        for (file, command) in commands.sorted(by: { $0.key < $1.key }) {
            if let known = index[command.arguments] {
                stored.files[file] = known
            } else {
                index[command.arguments] = stored.commands.count
                stored.files[file] = stored.commands.count
                stored.commands.append(command)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(stored)
    }

    static func decode(_ data: Data) throws -> [String: CompileCommand] {
        if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            return stored.files.compactMapValues { stored.commands.indices.contains($0) ? stored.commands[$0] : nil }
        }
        return try JSONDecoder().decode([String: CompileCommand].self, from: data)
    }

    /// The file as it was when it was read or written: a file written again is a new file,
    /// with another inode, since every write replaces it.
    struct Stamp: Equatable, Sendable {
        var inode: UInt64
        var size: Int64
        var modified: timespec

        init?(descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return nil }
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec
        }

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec
        }

        static func == (a: Stamp, b: Stamp) -> Bool {
            a.inode == b.inode && a.size == b.size
                && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
        }
    }

    /// The commands of each file as last read or written by this process. A reload reads
    /// the session more than once, and `swapify watch` and the MCP server read it at every
    /// reload, while the commands change only with a build.
    private static let cache = OSAllocatedUnfairLock(initialState: [String: (stamp: Stamp, commands: [String: CompileCommand])]())

    static func read(_ file: URL) -> [String: CompileCommand] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        guard let stamp = Stamp(descriptor: handle.fileDescriptor) else { return [:] }
        if let cached = cache.withLock({ $0[file.path] }), cached.stamp == stamp { return cached.commands }
        guard let data = try? handle.readToEnd(), let commands = try? decode(data) else { return [:] }
        cache.withLock { $0[file.path] = (stamp, commands) }
        return commands
    }

    /// Writes `commands` to `file`, unless the file has them already.
    static func write(_ commands: [String: CompileCommand], to file: URL) throws {
        if let cached = cache.withLock({ $0[file.path] }), cached.stamp == Stamp(path: file.path), cached.commands == commands {
            return
        }
        try encode(commands).write(to: file, options: .atomic)
        if let stamp = Stamp(path: file.path) { cache.withLock { $0[file.path] = (stamp, commands) } }
    }
}
