import CoreServices
import CryptoKit
import Foundation

/// Finds the Swift files that changed on disk, for `swapify watch`: the files of the
/// session, and every Swift file under their folders, new files too. A file changed
/// when its content hash changed, so a save of the same text is no change. Hidden
/// folders, `.build`, `.swapify`, and DerivedData are skipped.
public struct Watcher {
    /// The folders that are scanned, each with its subfolders.
    public private(set) var folders: [String]
    private let root: String
    private var stamps: [String: Stamp] = [:]
    private var hashes: [String: SHA256.Digest] = [:]
    /// The folders that a scan has read. The files of a folder's first scan are seen, not changed.
    private var scanned = Set<String>()
    private var events: Events?

    private struct Stamp: Equatable {
        var modified: Date
        var size: Int
    }

    /// Watches the folders of `files`. The first scan reads every file, and reports nothing.
    public init(files: [String], root: String) {
        self.root = root
        folders = Self.folders(of: files, root: root)
        _ = changes()
    }

    /// The folders of `files` that no other of them contains.
    private static func folders(of files: [String], root: String) -> [String] {
        let parents = Set(files.map { ($0 as NSString).deletingLastPathComponent }).filter { !ignores($0, root: root) }
        return parents.filter { folder in !parents.contains { folder.hasPrefix($0 + "/") } }.sorted()
    }

    /// Watches the folders of `files` from now on: a build can compile files in folders
    /// that the session did not have. Files in a new folder count as seen, not as changed.
    public mutating func watch(_ files: [String]) {
        folders = Self.folders(of: files, root: root)
    }

    /// The watched files, as of the last scan.
    public var files: [String] { stamps.keys.sorted() }

    /// The files whose content differs from the last scan, and new files. Sorted.
    public mutating func changes() -> [String] { scan().changed }

    /// One scan: the files whose content differs from the last one or that are new, and
    /// the files that are gone. Both sorted.
    private mutating func scan() -> (changed: [String], deleted: [String]) {
        var seen: [String: Stamp] = [:]
        var changed: [String] = []
        for folder in folders {
            guard let items = FileManager.default.enumerator(atPath: folder) else { continue }
            while let item = items.nextObject() as? String {
                let name = (item as NSString).lastPathComponent
                let attributes = items.fileAttributes ?? [:]
                if attributes[.type] as? FileAttributeType == .typeDirectory {
                    if Self.ignores(name) { items.skipDescendants() }
                    continue
                }
                guard name.hasSuffix(".swift"), !name.hasPrefix("."), name != "Package.swift" else { continue }
                let path = folder + "/" + item
                let stamp = Stamp(modified: attributes[.modificationDate] as? Date ?? .distantPast,
                                  size: (attributes[.size] as? NSNumber)?.intValue ?? 0)
                if stamps[path] == stamp {
                    seen[path] = stamp
                    continue
                }
                guard let data = FileManager.default.contents(atPath: path) else { continue }
                seen[path] = stamp
                let hash = SHA256.hash(data: data)
                if hashes.updateValue(hash, forKey: path) != hash, scanned.contains(folder) { changed.append(path) }
            }
        }
        scanned = Set(folders)
        let deleted = stamps.keys.filter { seen[$0] == nil }
        for path in deleted { hashes[path] = nil }
        stamps = seen
        return (changed.sorted(), deleted.sorted())
    }

    /// Waits until files change, then until no file changed for `settle` seconds, so
    /// the writes of one save are one batch.
    public mutating func nextChanges(poll: TimeInterval = 2, settle: TimeInterval = 0.15) -> [String] {
        while true {
            let batch = next(poll: poll, settle: settle)
            if !batch.changed.isEmpty { return batch.changed }
        }
    }

    /// Waits until the file system reports a change under the root, for `poll` seconds at
    /// most, and scans. If files changed, it scans again until none did for `settle`
    /// seconds. Returns the files that changed and the files that were deleted, which
    /// can both be none. While nothing is saved this costs one scan each `poll` seconds:
    /// the file system reports saves, and the scans between are for volumes that do not.
    public mutating func next(poll: TimeInterval = 2, settle: TimeInterval = 0.15) -> (changed: [String], deleted: [String]) {
        if events == nil { events = Events(root: root) }
        events?.wait(poll)
        var (changed, deleted) = scan()
        var batch = Set(changed), gone = Set(deleted)
        while !changed.isEmpty {
            Thread.sleep(forTimeInterval: settle)
            (changed, deleted) = scan()
            batch.formUnion(changed)
            gone.formUnion(deleted)
        }
        // A save can remove a file and write it again: only a file that stays away is deleted.
        return (batch.sorted(), gone.filter { !FileManager.default.fileExists(atPath: $0) }.sorted())
    }

    /// Whether `folder`, or a folder above it up to `root`, is skipped.
    static func ignores(_ folder: String, root: String) -> Bool {
        let relative = folder == root ? "" : folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) : folder
        return relative.split(separator: "/").contains { ignores(String($0)) }
    }

    /// Hidden folders, which include `.build` and `.swapify`, and DerivedData.
    static func ignores(_ folderName: String) -> Bool {
        folderName.hasPrefix(".") || folderName == "DerivedData"
    }

    /// File system events for the Swift files under a folder, so the watch scans when a
    /// file is saved, not four times a second.
    private final class Events: @unchecked Sendable {
        private var stream: FSEventStreamRef?
        private let saved = DispatchSemaphore(value: 0)
        private let root: String

        init(root: String) {
            self.root = root
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                               retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
                guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
                let events = Unmanaged<Events>.fromOpaque(info).takeUnretainedValue()
                // swapify's own files, in `.swapify`, are no reason to scan.
                let source = paths.contains { $0.hasSuffix(".swift") && !Watcher.ignores(($0 as NSString).deletingLastPathComponent, root: events.root) }
                if source { events.saved.signal() }
            }
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                         0.05, FSEventStreamCreateFlags(flags))
            guard let stream else { return }
            FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "swapify.watch"))
            FSEventStreamStart(stream)
        }

        /// Waits for a save, `seconds` at most. Saves that came in a burst are one.
        func wait(_ seconds: TimeInterval) {
            _ = saved.wait(timeout: .now() + seconds)
            while saved.wait(timeout: .now()) == .success {}
        }

        deinit {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
