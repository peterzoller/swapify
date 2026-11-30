import Foundation
import Testing
@testable import SwapifyCore

@Suite struct FileLinksTests {
    func unit(_ ir: String, built: String?, file: String = "/p/A.swift") -> PatchCompiler.Unit {
        PatchCompiler.Unit(source: PatchSource(file: file, command: [], isNew: built == nil), stem: "/o/0-A.swift", ir: ir,
                           module: IRModule(ir), original: built.map { IRModule($0) })
    }

    static let built = """
        %T1A4ItemV = type <{ %TSi }>
        @"$s1A4ItemVMn" = constant <{ i32, i32 }> <{ i32 81, i32 0 }>, align 4
        @"$s1A5localSivp" = internal global i64 0
        @"$s1B5otherSivp" = external global i64

        define swiftcc void @"$s1A3runyyF"() {
        entry:
          ret void
        }

        declare swiftcc void @"$s1B4helpyyF"()

        """

    @Test func anEditOfABodyDefinesNothingNew() {
        let links = FileLinks(unit(Self.built.replacingOccurrences(of: "ret void", with: "call swiftcc void @\"$s1B4helpyyF\"()\n  ret void"),
                                   built: Self.built))
        #expect(links.new.isEmpty && !links.definesNewTypes)
        // What it uses: the declared function, the external global, and the type whose layout it reads.
        #expect(links.uses == Set(["$s1B4helpyyF", "$s1B5otherSivp", "$s1A4ItemVMn"].map(FileLinks.hash)))
    }

    @Test func aNewFunctionAndANewTypeAreNew() {
        let edited = Self.built + """
            @"$s1A3TagVMn" = constant <{ i32, i32 }> <{ i32 81, i32 0 }>, align 4
            define swiftcc void @"$s1A5addedyyF"() {
            entry:
              ret void
            }
            define internal swiftcc void @"$s1A6hiddenyyF"() {
            entry:
              ret void
            }

            """
        let links = FileLinks(unit(edited, built: Self.built))
        #expect(links.new == Set(["$s1A3TagVMn", "$s1A5addedyyF"].map(FileLinks.hash)))  // not the internal one
        #expect(links.definesNewTypes)
        // In a file the build did not compile, everything is new.
        #expect(FileLinks(unit(Self.built, built: nil)).new == Set(["$s1A4ItemVMn", "$s1A3runyyF"].map(FileLinks.hash)))
    }

    func links(new: [String] = [], uses: [String] = [], types: Bool = false) -> FileLinks {
        FileLinks(stamp: "s", definesNewTypes: types, new: Set(new.map(FileLinks.hash)), uses: Set(uses.map(FileLinks.hash)))
    }

    /// The patch is for a view file. The other changed files: a reducer whose body changed,
    /// a file with a new function that the view calls, a file that calls a new function of
    /// the view, and a file that was edited again since its patch.
    @Test func aPatchNeedsOnlyTheFilesLinkedToIt() {
        let view = links(new: ["viewNew"], uses: ["helperNew", "appFunction"])
        let known = ["/p/Reducer.swift": links(uses: ["appFunction"]),
                     "/p/Helper.swift": links(new: ["helperNew"]),
                     "/p/Caller.swift": links(uses: ["viewNew"])]
        let pool: Set = ["/p/Reducer.swift", "/p/Helper.swift", "/p/Caller.swift", "/p/EditedAgain.swift"]
        #expect(FileLinks.needed(from: pool, compiled: [view], everything: false) { known[$0] }
                == ["/p/Caller.swift", "/p/EditedAgain.swift", "/p/Helper.swift"])
        #expect(FileLinks.needed(from: pool, compiled: [view], everything: true) { known[$0] } == pool.sorted())
    }

    @Test func linksAreKeptWhileTheFileHasTheSameText() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        let file = workspace.root.path + "/A.swift"
        try "let a = 1\n".write(toFile: file, atomically: true, encoding: .utf8)
        var saved = links(new: ["x"], uses: ["y"], types: true)
        saved.stamp = try #require(FileLinks.stamp(of: file))
        try workspace.saveLinks(saved, of: file)
        #expect(workspace.currentLinks(of: file) == saved)
        try "let a = 2\n".write(toFile: file, atomically: true, encoding: .utf8)
        #expect(workspace.currentLinks(of: file) == nil)  // no patch has this text
        try workspace.saveLinks(nil, of: file)
        #expect(workspace.currentLinks(of: file) == nil)
    }

    @Test func keepsTheNewestPatchDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        for index in 1...5 {
            let directory = workspace.patches.appendingPathComponent("\(index)-X")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index) * 100)], ofItemAtPath: directory.path)
        }
        workspace.prunePatches(keeping: 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.patches.path).sorted() == ["4-X", "5-X"])
    }
}
