import Foundation

/// One compile of a patch.
struct PatchSource: Sendable, Equatable {
    var file: String
    /// The build command that compiles `file`, with the module's new files added.
    var command: CompileCommand
    /// The build did not compile this file, so the app has none of its types.
    var isNew: Bool
}

/// Which files a patch compiles, and with which build commands.
///
/// The changed files are those reloaded since the last build, and the new files. A type
/// that did not exist at build time can only be used by these files, so the code that
/// creates it and the code that reads it must come from the same patch. A patch
/// compiles the files it was asked for and the changed files linked to them (FileLinks),
/// which can be all of them. See docs/architecture.md, "New files".
extension Session {
    /// For a file the build did not compile: the file whose command it borrows. That
    /// is the first compiled file, by path, in the nearest folder that has one: the
    /// file's own folder, then each parent folder up to `root`.
    func nearestCompiledFile(to file: String, root: String) -> String? {
        guard (file as NSString).lastPathComponent != "Package.swift" else { return nil }
        var folder = (file as NSString).deletingLastPathComponent
        while true {
            if let first = build.commands.keys.filter({ ($0 as NSString).deletingLastPathComponent == folder }).min() {
                return first
            }
            guard folder != root, folder.hasPrefix(root + "/") else { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    /// Records the files of a reload: a file the build did not compile borrows a
    /// command, and with `markChanged` every file joins the changed set. Returns why a
    /// file cannot be compiled, if one cannot.
    mutating func recordReload(of files: [String], root: String, markChanged: Bool = true) -> String? {
        let exists = { (file: String) in FileManager.default.fileExists(atPath: file) }
        build.borrowed = build.borrowed.filter { exists($0.key) }
        build.changed = build.changed.filter(exists)
        for file in files where build.commands[file] == nil && build.borrowed[file] == nil {
            guard let source = nearestCompiledFile(to: file, root: root) else {
                return "\((file as NSString).lastPathComponent) is not part of the running app's build, "
                    + "and no folder above it has a file that is. If it is an app file, add it to the target "
                    + "and run `\(runCommand)`. If the app links its module prebuilt, such as a binary from a build "
                    + "cache, build that module from source and run `\(runCommand)`."
            }
            build.borrowed[file] = source
        }
        if markChanged {
            for file in files where !build.changed.contains(file) { build.changed.append(file) }
        }
        return nil
    }

    /// The session without `files` as new or changed files. A file the build did not
    /// compile is remembered once its own compile has passed: a file that never compiles
    /// with the app's command, such as a test file beside the app's files, would otherwise
    /// be compiled into every later patch and fail each one.
    func forgetting(_ files: [String]) -> Session {
        var session = self
        for file in files { session.build.borrowed[file] = nil }
        session.build.changed.removeAll(where: files.contains)
        return session
    }

    /// The most a patch for `files` compiles: those, every file reloaded since the
    /// build, and every new file. Sorted.
    func filesToCompile(for files: [String]) -> [String] {
        Set(files + build.changed + build.borrowed.keys).sorted()
    }

    /// The build command that compiles `file` in a patch, its own or the one it
    /// borrows, and the new files of its module that the command does not list.
    func patchCommand(for file: String) -> (command: CompileCommand, inputs: [String])? {
        let commands = build.commands, borrowed = build.borrowed
        guard let command = commands[file] ?? borrowed[file].flatMap({ commands[$0] }) else { return nil }
        let inputs = borrowed.keys.sorted().filter { new in
            !command.names(new) && borrowed[new].flatMap { commands[$0] }.map(\.moduleName) == command.moduleName
        }
        return (command, inputs)
    }

    /// The compiles of `files` for a patch: each with the command that compiles it and
    /// the new files of its module as inputs. `index` numbers the first one's file list.
    func patchSources(_ files: [String], directory: URL, startingAt index: Int = 0) throws -> [PatchSource] {
        try files.enumerated().map { offset, file in
            guard let (command, inputs) = patchCommand(for: file) else {
                throw SwapifyError("\(file) has no compile command. Run `\(runCommand)`.")
            }
            let list = directory.appendingPathComponent("\(index + offset).SwiftFileList")
            return PatchSource(file: file, command: try command.adding(inputs, list: list), isNew: build.commands[file] == nil)
        }
    }

    /// After a build for `platform`: the commands it printed, and an empty changed set. A
    /// new file that the build compiled has its own command now. A deleted file loses its
    /// command, so a file created again with its name borrows a fresh one. Returns the
    /// new files that the build did not compile: they are not in the target.
    ///
    /// A build prints commands only for the files it compiles, so the commands of earlier
    /// builds for the same platform stay. Those of another platform do not compile for
    /// this one: after a switch, the base is `remembered`, this platform's from before.
    mutating func recordBuild(_ built: [String: CompileCommand], for platform: Platform = .simulator,
                              remembered: [String: CompileCommand] = [:]) -> [String] {
        let base = build.platform == nil || build.platform == platform ? build.commands : remembered
        build.commands = base.merging(built) { $1 }.filter { file, command in
            FileManager.default.fileExists(atPath: file) && (command.platform ?? platform) == platform
        }
        build.platform = platform
        build.changed = []
        build.borrowed = build.borrowed.filter { build.commands[$0.key] == nil && FileManager.default.fileExists(atPath: $0.key) }
        return build.borrowed.keys.sorted()
    }
}
