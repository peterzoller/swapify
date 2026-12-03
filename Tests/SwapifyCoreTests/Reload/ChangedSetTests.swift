import Foundation
import Testing
@testable import SwapifyCore

/// A project whose build compiled `A.swift` and `B.swift`, and a compiler that returns
/// given IR: the rounds of a patch, and what the session keeps, need no real compiler.
private final class Fixture {
    let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
    var a: String { file("A.swift") }
    var b: String { file("B.swift") }
    /// The files of each round, as the compiler got them, and the number of each round's first file.
    private(set) var rounds: [[String]] = []
    private(set) var firsts: [Int] = []
    /// The IR that the compiler returns for a file: what it defines and declares.
    var edits: [String: (defines: [String], declares: [String])] = [:]
    /// The compiler's errors. With some, every round fails.
    var errors: [String] = []

    func remove() { try? FileManager.default.removeItem(at: workspace.root) }

    func file(_ name: String) -> String {
        let path = workspace.root.path + "/App/" + name
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(atPath: workspace.root.path + "/App", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: Data(name.utf8))
        }
        return path
    }

    /// A session whose build compiled A and B, with `changed` reloaded since.
    func session(changed: [String] = []) -> Session {
        var session = Session()
        for file in [a, b] {
            session.build.commands[file] = ["swift-frontend", "-frontend", "-c", "-primary-file", file, "-module-name", "App"]
        }
        session.build.changed = changed
        return session
    }

    static func ir(defines: [String], declares: [String] = []) -> String {
        defines.map { name in
            name.hasSuffix("Mn") ? "@\"\(name)\" = constant <{ i32, i32 }> <{ i32 81, i32 0 }>, align 4\n"
                : "define swiftcc void @\"\(name)\"() {\nentry:\n  ret void\n}\n"
        }.joined(separator: "\n") + "\n" + declares.map { "declare swiftcc void @\"\($0)\"()\n" }.joined()
    }

    /// `file` compiled: its edit defines and declares these, and as built it defined `built`.
    func unit(_ file: String, defines: [String], declares: [String] = [], built: [String]?) -> PatchCompiler.Unit {
        let text = Self.ir(defines: defines, declares: declares)
        return PatchCompiler.Unit(source: PatchSource(file: file, command: [], isNew: built == nil), stem: "/o/0", ir: text,
                                  module: IRModule(text), original: built.map { IRModule(Self.ir(defines: $0)) })
    }

    /// The compiler: an edit of a file's body unless `edits` says more.
    func compile(_ sources: [PatchSource], first: Int) -> PatchCompiler.Outcome {
        rounds.append(sources.map(\.file))
        firsts.append(first)
        guard errors.isEmpty else { return .failed(errors) }
        return .compiled(sources.map { source in
            let own = "$s3App" + URL(fileURLWithPath: source.file).deletingPathExtension().lastPathComponent + "yyF"
            let edit = edits[source.file] ?? ([own], [])
            return unit(source.file, defines: edit.defines, declares: edit.declares, built: source.isNew ? nil : [own])
        })
    }

    func reload(_ files: [String], session: Session) throws -> (ChangedSet, ChangedSet.Compiled) {
        var changed = try ChangedSet(reloading: files, session: session, workspace: workspace)
        let result = try changed.compile(in: workspace.patches.appendingPathComponent("1-test")) { compile($0, first: $1) }
        return (changed, result)
    }

    /// Stores links for `file` as a live patch of it would: it defined and declared these.
    func storeLinks(of file: String, defines: [String], declares: [String] = []) throws {
        let own = "$s3App" + URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent + "yyF"
        try workspace.saveLinks(FileLinks(unit(file, defines: defines, declares: declares, built: [own])), of: file)
    }
}

@Suite struct ChangedSetTests {
    @Test func aChangedFileThatThePatchDoesNotTouchIsNotCompiled() throws {
        let project = Fixture()
        defer { project.remove() }
        try project.storeLinks(of: project.b, defines: ["$s3AppByyF"])  // B's last patch changed a body
        let (_, result) = try project.reload([project.a], session: project.session(changed: [project.b]))
        guard case .compiled(let units) = result else { Issue.record("expected a compiled patch"); return }
        #expect(units.map(\.source.file) == [project.a])
        #expect(project.rounds == [[project.a]])
        #expect(project.workspace.loadSession().build.changed == [project.b, project.a])
    }

    /// A file gets links when its patch is loaded. One with none was never live: it is in every patch.
    @Test func aChangedFileWithNoLinksIsCompiledInTheNextRound() throws {
        let project = Fixture()
        defer { project.remove() }
        let (_, result) = try project.reload([project.a], session: project.session(changed: [project.b]))
        guard case .compiled(let units) = result else { Issue.record("expected a compiled patch"); return }
        #expect(units.map(\.source.file) == [project.a, project.b])
        #expect(project.rounds == [[project.a], [project.b]] && project.firsts == [0, 1])
    }

    @Test func aChangedFileThatUsesWhatThePatchDefinesIsCompiledToo() throws {
        let project = Fixture()
        defer { project.remove() }
        try project.storeLinks(of: project.b, defines: ["$s3AppByyF"], declares: ["$s3App5addedyyF"])  // B calls a function of A's patch
        project.edits[project.a] = (["$s3AppAyyF", "$s3App5addedyyF"], [])
        _ = try project.reload([project.a], session: project.session(changed: [project.b]))
        #expect(project.rounds == [[project.a], [project.b]])
    }

    /// Code in any file can depend on a new type's layout with no symbol to show for it.
    @Test func aFileWithNewTypesAndANewTextNeedsEveryChangedFile() throws {
        let project = Fixture()
        defer { project.remove() }
        try project.storeLinks(of: project.b, defines: ["$s3AppByyF"])
        project.edits[project.a] = (["$s3AppAyyF", "$s3App3TagVMn"], [])
        _ = try project.reload([project.a], session: project.session(changed: [project.b]))
        #expect(project.rounds == [[project.a], [project.b]])
    }

    /// An eval's code compiles as a new file with the command it borrows, and the session
    /// keeps nothing of it.
    @Test func anEvalsCodeCompilesAndIsNotSaved() throws {
        let project = Fixture()
        defer { project.remove() }
        let session = project.session(changed: [project.b])
        try project.workspace.save(session)
        let code = project.workspace.patches.path + "/2-eval-1/swapify-eval.swift"
        var changed = ChangedSet(evaluating: code, with: project.a, session: session, workspace: project.workspace)
        let result = try changed.compile(in: project.workspace.patches) { project.compile($0, first: $1) }
        guard case .compiled(let units) = result else { Issue.record("expected a compiled patch"); return }
        #expect(units.first?.source.file == code && units.first?.source.isNew == true)
        let saved = project.workspace.loadSession().build
        #expect(saved.borrowed[code] == nil && saved.changed == [project.b])
    }

    /// A file the build did not compile is in the saved session only once it has compiled.
    @Test func aNewFileJoinsTheSessionOnceThePatchCompiles() throws {
        let project = Fixture()
        defer { project.remove() }
        let card = project.file("Card.swift")
        var changed = try ChangedSet(reloading: [card], session: project.session(), workspace: project.workspace)
        #expect(project.workspace.loadSession().build.borrowed[card] == nil)
        let result = try changed.compile(in: project.workspace.patches) { project.compile($0, first: $1) }
        guard case .compiled(let units) = result else { Issue.record("expected a compiled patch"); return }
        #expect(units.first?.source.isNew == true)
        let saved = project.workspace.loadSession().build
        #expect(saved.borrowed[card] == project.a && saved.changed == [card])
    }

    @Test func aNewFileThatFailsByItselfIsForgotten() throws {
        let project = Fixture()
        defer { project.remove() }
        let card = project.file("Card.swift"), tests = project.file("LogicTests.swift")
        project.errors = ["\(tests):1:8: error: no such module 'XCTest'", "\(project.a):3:1: error: expected '}'"]
        let (_, result) = try project.reload([project.a, card, tests], session: project.session())
        guard case .failed(let errors, let files) = result else { Issue.record("expected a failure"); return }
        #expect(errors == project.errors && files == [project.a, card, tests])
        // Card.swift failed too, but only for the error in A.swift: it stays.
        let saved = project.workspace.loadSession().build
        #expect(saved.borrowed == [card: project.a])
        #expect(saved.changed == [project.a, card])
    }

    @Test func aLivePatchStoresTheLinksOfItsFiles() throws {
        let project = Fixture()
        defer { project.remove() }
        let (changed, _) = try project.reload([project.a], session: project.session())
        #expect(project.workspace.currentLinks(of: project.a) == nil)  // compiled, not live yet
        try changed.loaded(sideFields: false)
        #expect(project.workspace.currentLinks(of: project.a) != nil)
        // The files of a patch with side fields get none, so they are in every later patch.
        try changed.loaded(sideFields: true)
        #expect(project.workspace.currentLinks(of: project.a) == nil)
    }

    @Test func aFileOutsideTheBuildIsAProblem() throws {
        let project = Fixture()
        defer { project.remove() }
        let stray = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString).swift").path
        #expect { try ChangedSet(reloading: [stray], session: project.session(), workspace: project.workspace) } throws: {
            ($0 as? ChangedSet.Problem)?.description.contains("is not part of the running app's build") == true
        }
        #expect(project.rounds.isEmpty)
    }
}
