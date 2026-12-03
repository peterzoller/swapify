import Foundation

/// The files of one patch, from the request to the outcome: which files the patch
/// compiles, in which rounds, and what the session and the file links remember after
/// it. A reload makes one, compiles with it, and tells it when the patch is live.
///
/// A file that the build did not compile, and that no reload has compiled yet, joins the
/// saved session only once its own compile has passed: a file that never compiles with
/// the app's command, such as a test file beside the app's files, would otherwise be
/// compiled into every later patch and fail each one.
struct ChangedSet {
    let workspace: Workspace
    /// The session with the files of this reload recorded.
    let session: Session
    private let files: [String]
    /// The files of the request that the build did not compile and no reload has compiled yet.
    private let candidates: [String]
    private var compiled: [(unit: PatchCompiler.Unit, links: FileLinks)] = []
    /// False for an eval's code, which never joins the saved session.
    private let saves: Bool

    /// A file of the request cannot be compiled. The description says why.
    struct Problem: Error, CustomStringConvertible {
        let description: String
    }

    /// Starts a patch for `files`, which join the changed set, unless `markChanged` is
    /// false: the warm-up reload of an unchanged file. Throws a `Problem` when a file
    /// has no command to compile it with.
    init(reloading files: [String], session: Session, workspace: Workspace, markChanged: Bool = true) throws {
        var session = session
        candidates = files.filter { session.build.commands[$0] == nil && session.build.borrowed[$0] == nil }
        if let problem = session.recordReload(of: files, root: workspace.root.path, markChanged: markChanged) {
            throw Problem(description: problem)
        }
        try workspace.save(session.forgetting(candidates))
        self.workspace = workspace
        self.session = session
        self.files = files
        saves = true
    }

    /// Starts a patch for an eval's code in `file`, a new file that compiles with the
    /// command of `anchor`. The patch compiles the changed files that the code needs too,
    /// and nothing of it is saved: the code is in this patch only.
    init(evaluating file: String, with anchor: String, session: Session, workspace: Workspace) {
        var session = session
        session.build.borrowed[file] = anchor
        self.workspace = workspace
        self.session = session
        files = [file]
        candidates = []
        saves = false
    }

    enum Compiled {
        /// The files of the patch.
        case compiled([PatchCompiler.Unit])
        /// The compiler's error lines, and the files that were compiled.
        case failed([String], files: [String])
    }

    /// Compiles the patch in rounds: the files of the request, and then the other
    /// changed files that the patch needs. Those are the files linked to a file of the
    /// patch (FileLinks), and those with no links, which a file gets when its patch is
    /// loaded. A file of the patch with types that are new since the build, and a text
    /// that no loaded patch has, needs all of them.
    ///
    /// `compile` compiles the sources of one round. Its second argument numbers the
    /// first of them, for the names of their files. When every round has passed, the
    /// session is saved with all files of the request. When one fails, it is saved
    /// without the new files that have an error of their own.
    mutating func compile(in directory: URL, with compile: ([PatchSource], Int) throws -> PatchCompiler.Outcome) throws -> Compiled {
        let pool = Set(session.filesToCompile(for: files))
        var everything = false
        var next = Array(Set(files)).sorted()
        while !next.isEmpty {
            let sources = try session.patchSources(next, directory: directory, startingAt: compiled.count)
            switch try compile(sources, compiled.count) {
            case .failed(let errors):
                if saves { try workspace.save(session.forgetting(Self.failingByThemselves(candidates, errors: errors))) }
                return .failed(errors, files: compiled.map(\.unit.source.file) + next)
            case .compiled(let units):
                for unit in units {
                    let links = FileLinks(unit)
                    if links.definesNewTypes, workspace.currentLinks(of: unit.source.file) == nil { everything = true }
                    compiled.append((unit, links))
                }
            }
            next = FileLinks.needed(from: pool.subtracting(compiled.map(\.unit.source.file)), compiled: compiled.map(\.links),
                                    everything: everything, known: workspace.currentLinks)
        }
        if saves { try workspace.save(session) }
        return .compiled(compiled.map(\.unit))
    }

    /// The patch is live in the app: stores what each of its files is linked to, for the
    /// next patch. The files of a patch with side fields get no links, so they are in
    /// every later patch: code in any file can reach the fields of such a class, and the
    /// rewrite must see it.
    func loaded(sideFields: Bool) throws {
        for (unit, links) in compiled { try workspace.saveLinks(sideFields ? nil : links, of: unit.source.file) }
    }

    /// The files of `candidates` that have an error of their own in `errors`. A new file
    /// that fails only for an error in another file is a file of the app all the same.
    static func failingByThemselves(_ candidates: [String], errors: [String]) -> [String] {
        candidates.filter { file in errors.contains { $0.hasPrefix(file + ":") } }
    }
}
