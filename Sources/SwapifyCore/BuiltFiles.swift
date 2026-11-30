import CryptoKit
import Foundation

/// Copies of the reloadable files as the last build compiled them. The layout guard
/// (LayoutGuard) and the side fields (SideFields) compare the IR of such a copy with the
/// IR of the edit.
struct BuiltFiles {
    let workspace: Workspace

    /// After a build that started at `started`: copies each of `files` that exists,
    /// replacing the last build's copies. A file that was written after the build started
    /// gets no copy: nobody knows which of its texts the build compiled, and a copy of
    /// the wrong one would pass a layout that the app does not have.
    func save(_ files: [String], builtSince started: Date = .distantFuture) throws {
        try? FileManager.default.removeItem(at: workspace.originals)
        for file in files {
            guard let written = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date,
                  written <= started else { continue }
            let copy = copy(of: file)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: file), to: copy)
        }
    }

    /// The copy of `file` as it was built. It keeps the file name, which private
    /// symbol names depend on.
    func copy(of file: String) -> URL {
        let digest = SHA256.hash(data: Data(file.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return workspace.originals.appendingPathComponent(digest).appendingPathComponent(URL(fileURLWithPath: file).lastPathComponent)
    }

    func hasCopy(of file: String) -> Bool { FileManager.default.fileExists(atPath: copy(of: file).path) }

    /// The IR of `file` as it was built, compiled once per build from its copy, with the
    /// build's own `command` for the file. The module's other files are their copies too,
    /// so the result does not depend on what was edited, moved or deleted since: it is
    /// what the app has. Nil if there is no copy, or the copy does not compile.
    func ir(of file: String, command: [String]) throws -> IRModule? {
        let copy = copy(of: file)
        let ir = copy.path + ".ll"
        if !FileManager.default.fileExists(atPath: ir) {
            guard FileManager.default.fileExists(atPath: copy.path) else { return nil }
            let built = try asBuilt(command, list: URL(fileURLWithPath: copy.path + ".SwiftFileList"))
            // Written under another name first: a compile that is stopped halfway must not
            // leave a part of a file that later reloads take for the whole.
            let partial = ir + ".\(getpid()).part"
            defer { try? FileManager.default.removeItem(atPath: partial) }
            guard try Shell.run(FrontendCommand.patchIR(built, primary: copy.path, output: partial)).succeeded,
                  rename(partial, ir) == 0
            else { return nil }
        }
        return IRModule(try String(contentsOfFile: ir, encoding: .utf8))
    }

    /// `command` with each source file that has a copy from the build replaced by the copy,
    /// on the command line and in its `-filelist`, which gets a copy at `list`.
    func asBuilt(_ command: [String], list: URL) throws -> [String] {
        func built(_ path: String) -> String {
            guard path.hasSuffix(".swift") else { return path }
            let copy = copy(of: path).path
            return FileManager.default.fileExists(atPath: copy) ? copy : path
        }
        var result = command.map(built)
        if let index = result.firstIndex(of: "-filelist"), index + 1 < result.count {
            let listed = try String(contentsOfFile: result[index + 1], encoding: .utf8).split(separator: "\n").map { built(String($0)) }
            try listed.map { $0 + "\n" }.joined().write(to: list, atomically: true, encoding: .utf8)
            result[index + 1] = list.path
        }
        return result
    }
}
