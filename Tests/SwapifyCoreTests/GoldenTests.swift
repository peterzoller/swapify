import Foundation
import Testing
@testable import SwapifyCore

/// Golden tests of the IR rewriters on patches of real apps. Unit tests check small
/// modules; these check that a change to a rewriter leaves the output for whole files as
/// it was, or shows exactly what it changed.
///
///     make e2e                                   # leaves patches in Examples/*/.swapify
///     mkdir corpus && cp -R Examples/Showcase/.swapify corpus/Showcase
///     SWAPIFY_GOLDEN=$PWD/corpus swift test --filter Golden   # records, then compares
///
/// The corpus is `<name>/patches/<patch>/` and `<name>/originals/`, as `.swapify` has
/// them. The first run writes a `.golden` file next to each input. Later runs compare.
/// The metadata slots and side fields have the app's own output to compare with from the
/// start: `.slots.ll` and `.side.ll`. Copy the corpus before the next `swapify run`,
/// which empties `patches`.
private let corpus = ProcessInfo.processInfo.environment["SWAPIFY_GOLDEN"]

@Suite(.enabled(if: corpus != nil, "set SWAPIFY_GOLDEN to a corpus of patches"))
struct GoldenTests {
    /// Compares `text` with the file at `path`, or writes it when there is none.
    private func check(_ text: String, _ path: String, _ differences: inout [String]) throws {
        guard let expected = try? String(contentsOfFile: path, encoding: .utf8) else {
            return try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        if expected != text { differences.append(path) }
    }

    private func read(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    /// The patches of every app in the corpus, with the built IR of each file by name.
    private func patches() throws -> [(directory: URL, originals: [String: String])] {
        let root = URL(fileURLWithPath: corpus!)
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).flatMap { app -> [(URL, [String: String])] in
            var originals: [String: String] = [:]
            let copies = FileManager.default.enumerator(at: app.appendingPathComponent("originals"), includingPropertiesForKeys: nil)
            while let file = copies?.nextObject() as? URL {
                if file.pathExtension == "ll" { originals[file.deletingPathExtension().lastPathComponent] = file.path }
            }
            let directories = (try? FileManager.default.contentsOfDirectory(at: app.appendingPathComponent("patches"),
                                                                            includingPropertiesForKeys: nil)) ?? []
            return directories.sorted { $0.path < $1.path }.map { ($0, originals) }
        }
    }

    /// `3-TaskModel.swift.ll` -> `TaskModel.swift`. Releases to 0.2.0 named it `3-TaskModel.swift.o.ll`.
    private func sourceName(_ file: String) -> String {
        var name = Substring(file)
        if let dash = name.firstIndex(of: "-") { name = name[name.index(after: dash)...] }
        for suffix in [".o.ll", ".ll"] where name.hasSuffix(suffix) { name = name.dropLast(suffix.count) }
        return String(name)
    }

    /// The IR of an edit as the compiler wrote it, not one that a rewriter wrote.
    private func isCompiledIR(_ name: String) -> Bool {
        name.hasSuffix(".ll") && ![".slots.ll", ".side.ll", ".bound.ll"].contains(where: name.hasSuffix)
    }

    @Test func metadataSlotsBinderAndGuard() throws {
        var differences: [String] = []
        var files = 0
        for (directory, originals) in try patches() where !directory.lastPathComponent.contains("-side-") {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter(isCompiledIR)
            for name in names.sorted() {
                let path = directory.appendingPathComponent(name).path
                let ir = try read(path)
                files += 1
                // The app's own output: `<file>.slots.ll`, and to 0.2.0 `<file>.o.ll.slots.ll`.
                let slots = name.hasSuffix(".o.ll") ? path + ".slots.ll" : String(path.dropLast(3)) + ".slots.ll"
                try check(MetadataSlots.rewrite(ir), slots, &differences)

                let module = IRModule(ir)
                let exports = Set(module.entities.compactMap(\.name))
                let bound = (try? PatchBinder.bind(module, exports: exports).ir) ?? "refused"
                try check(bound, path + ".bound.golden", &differences)

                if let original = originals[sourceName(name)] {
                    let change = LayoutGuard.change(from: IRModule(try read(original)), to: module)
                    try check(change.map { "\($0.type): \($0.reason)\n" } ?? "no change\n", path + ".guard.golden", &differences)
                }
            }
        }
        #expect(files > 0, "the corpus has no patches")
        #expect(differences.isEmpty, "output changed for: \(differences.joined(separator: "\n"))")
    }

    @Test func sideFields() throws {
        var differences: [String] = []
        var count = 0
        for (directory, originals) in try patches() {
            let position = { (stem: String) -> Int in Int(stem.prefix { $0.isNumber }) ?? 0 }
            let names: [String] = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            let stems: [String] = names.filter { $0.hasSuffix(".sil") }.map { String($0.dropLast(4)) }
                .sorted { position($0) < position($1) }
            guard !stems.isEmpty else { continue }  // a patch that needed no side fields
            let files = try stems.map { stem -> SideFields.File in
                let path = directory.appendingPathComponent(stem).path
                return SideFields.File(original: try originals[sourceName(stem)].map { IRModule(try read($0)) },
                                       ir: try read(path + ".ll"), sil: try read(path + ".sil"))
            }
            count += 1
            let outcome = directory.appendingPathComponent("outcome.golden").path
            switch SideFields.rewrite(files) {
            case .refused(let type, let reason):
                try check("refused \(type): \(reason)\n", outcome, &differences)
            case .rewritten(let texts, let types, let fields):
                try check("types \(types)\nfields \(fields)\n", outcome, &differences)
                for (stem, text) in zip(stems, texts) {
                    try check(MetadataSlots.rewrite(text), directory.appendingPathComponent(stem).path + ".side.ll", &differences)
                }
            }
        }
        #expect(count > 0, "the corpus has no side-field patches")
        #expect(differences.isEmpty, "output changed for: \(differences.joined(separator: "\n"))")
    }
}
