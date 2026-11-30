import Foundation

/// The first half of every patch, for the simulator, macOS and a device: each changed
/// file compiled to LLVM IR, with the IR of the file as it was built, and the layout
/// guard on the two. It runs on the Mac, before anything is linked or loaded, so an edit
/// that changes a layout never reaches the app.
struct PatchCompiler {
    let workspace: Workspace

    /// One file of a patch, compiled.
    struct Unit: Sendable {
        var source: PatchSource
        /// The patch's files for this source: `<stem>.ll`, `<stem>.o`.
        var stem: String
        var ir: String
        var module: IRModule
        /// The file's IR as it was built. Nil for a file that is new since the build, and
        /// for one whose copy from the build is missing or does not compile.
        var original: IRModule?
    }

    enum Outcome {
        case compiled([Unit])
        /// The compiler's error lines.
        case failed([String])
    }

    /// Compiles `sources` into `directory`, all at once. The first reload of a file after a
    /// build also compiles its copy from the build, beside the edit. `first` numbers the
    /// first source's files, for a patch that compiles in several rounds.
    func compile(_ sources: [PatchSource], session: Session, directory: URL, startingAt first: Int = 0) throws -> Outcome {
        enum Half: Sendable {
            case edit(ProcessResult)
            case original(IRModule?)
        }
        let built = BuiltFiles(workspace: workspace)
        let results = try Shell.parallelMap(Array(sources.enumerated())) { index, source -> (ProcessResult, Unit?) in
            let stem = directory.appendingPathComponent("\(first + index)-" + URL(fileURLWithPath: source.file).lastPathComponent).path
            let halves = try Shell.parallelMap([true, false]) { edit -> Half in
                if edit { return .edit(try Shell.run(FrontendCommand.patchIR(source.command, primary: source.file, output: stem + ".ll"))) }
                guard !source.isNew, let command = session.commands[source.file] else { return .original(nil) }
                return .original(try built.ir(of: source.file, command: command))
            }
            guard case .edit(let compile) = halves[0], case .original(let original) = halves[1] else { fatalError("two halves") }
            guard compile.succeeded else { return (compile, nil) }
            let ir = try String(contentsOfFile: stem + ".ll", encoding: .utf8)
            return (compile, Unit(source: source, stem: stem, ir: ir, module: IRModule(ir), original: original))
        }
        let failures = results.filter { !$0.0.succeeded }.map(\.0.output)
        return failures.isEmpty ? .compiled(results.compactMap(\.1)) : .failed(Reloader.compileErrors(failures))
    }

    /// The first type of the app whose layout the edit changes. A type can have moved from
    /// one file of the patch to another, so every file as built is compared with every edit.
    static func layoutChange(in units: [Unit]) -> LayoutGuard.Change? {
        LayoutGuard.change(from: units.compactMap(\.original), to: units.map(\.module))
    }

    /// The files of the app whose layout the guard cannot check: no IR of the file as built.
    static func unchecked(_ units: [Unit]) -> [String] {
        units.filter { !$0.source.isNew && $0.original == nil }.map(\.source.file)
    }
}
