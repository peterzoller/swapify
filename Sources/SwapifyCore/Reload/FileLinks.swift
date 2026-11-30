import CryptoKit
import Foundation

/// What a changed file defined and used when its last patch was loaded. A later patch
/// needs another changed file only if the two are linked: one uses a symbol that only
/// the other's patch has. A file whose edits changed function bodies, and nothing else,
/// is linked to no one, and a reload of another file does not compile it again.
///
/// Without these records every patch compiles every file changed since the build, which
/// is always right and costs the compile time of the slowest of them at each reload.
struct FileLinks: Codable, Equatable {
    /// A digest of the file's text, to tell whether it is still what the patch compiled.
    var stamp: String
    /// The file defines a type that the build does not have. Code in another file can
    /// depend on such a type's layout with no symbol to show for it: a field read, or a
    /// vtable call.
    var definesNewTypes: Bool
    /// Hashes of the symbols the file defines that the file as built does not.
    var new: Set<UInt64>
    /// Hashes of the symbols and types the file uses and does not define.
    var uses: Set<UInt64>

    init(stamp: String, definesNewTypes: Bool, new: Set<UInt64>, uses: Set<UInt64>) {
        self.stamp = stamp
        self.definesNewTypes = definesNewTypes
        self.new = new
        self.uses = uses
    }

    init(_ unit: PatchCompiler.Unit) {
        let built = unit.original.map(Self.definitions) ?? []
        let added = Self.definitions(unit.module).subtracting(built)
        var used = unit.module.declarations
        // `%T3App4ItemV = type …`: the file uses the layout of `$s3App4ItemV`, which its
        // descriptor stands for here.
        for entity in unit.module.entities where entity.kind == .other && entity.text.hasPrefix("%T") {
            if let end = entity.text.range(of: " = type") { used.insert("$s" + entity.text[..<end.lowerBound].dropFirst(2) + "Mn") }
        }
        self.init(stamp: Self.stamp(of: unit.source.file) ?? "",
                  definesNewTypes: added.contains { $0.hasPrefix("$s") && $0.hasSuffix("Mn") },
                  new: Set(added.map(Self.hash)), uses: Set(used.map(Self.hash)))
    }

    /// One of the two files uses what only the other's patch defines.
    func isLinked(to other: FileLinks) -> Bool {
        !new.isDisjoint(with: other.uses) || !uses.isDisjoint(with: other.new)
    }

    /// The names a module defines for other files: its globals and functions that are
    /// not `internal` or `private` to the module's object, and not declarations.
    static func definitions(_ module: IRModule) -> Set<String> {
        Set(module.entities.compactMap { entity -> String? in
            guard let name = entity.name, let start = entity.text.range(of: entity.kind == .function ? "define " : " = ") else { return nil }
            let rest = entity.text[start.upperBound...]
            return ["internal ", "private ", "external ", "extern_weak "].contains(where: rest.hasPrefix) ? nil : name
        })
    }

    static func stamp(of file: String) -> String? {
        FileManager.default.contents(atPath: file).map { SHA256.hash(data: $0).prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    /// FNV-1a, 64 bits.
    static func hash(_ name: String) -> UInt64 {
        name.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    /// The files of `pool`, changed since the build and not compiled yet, that a patch of
    /// files with the links `compiled` needs too. With `everything`, all of them: a file
    /// of the patch has new types and a new text. `known` gives a file's stored links,
    /// or nil if it has none or its text changed since: such a file is always needed.
    static func needed(from pool: Set<String>, compiled: [FileLinks], everything: Bool, known: (String) -> FileLinks?) -> [String] {
        pool.filter { file in
            guard !everything, let links = known(file) else { return true }
            return compiled.contains { $0.isLinked(to: links) }
        }.sorted()
    }
}

extension Workspace {
    /// The links of each changed file, from its last loaded patch.
    var links: URL { stateDirectory.appendingPathComponent("links", isDirectory: true) }

    private func linksFile(_ file: String) -> URL {
        links.appendingPathComponent(SHA256.hash(data: Data(file.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
    }

    /// The stored links of `file`, if its text is still what they were made from.
    func currentLinks(of file: String) -> FileLinks? {
        guard let data = try? Data(contentsOf: linksFile(file)),
              let links = try? PropertyListDecoder().decode(FileLinks.self, from: data),
              links.stamp == FileLinks.stamp(of: file) else { return nil }
        return links
    }

    /// Stores `links` for `file`, or with nil forgets them: the file is then in every patch.
    func saveLinks(_ links: FileLinks?, of file: String) throws {
        guard let links else {
            try? FileManager.default.removeItem(at: linksFile(file))
            return
        }
        try FileManager.default.createDirectory(at: self.links, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(links).write(to: linksFile(file), options: .atomic)
    }
}
