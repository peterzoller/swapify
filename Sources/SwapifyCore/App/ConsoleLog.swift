import Foundation

/// The app's output in `.swapify/console.log`: its standard output and standard error as
/// the launch captured them, with its `Logger`, `os_log` and `NSLog` lines copied there
/// (OS_ACTIVITY_DT_MODE). Each launch starts a new log.
///
/// A result shows the lines that are new since the last result. When the app does not
/// answer, the log says whether it crashed: the agent writes the signal and the crashed
/// thread's frames (Agent/Crash.m), and Swift writes the fatal error before them.
public struct ConsoleLog: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// Lines of the log for a result: the newest, and how many came before them.
    public struct Lines: Codable, Sendable, Equatable {
        public var lines: [String]
        /// The new lines left out before `lines`, because a result shows a few only.
        public var skipped: Int
    }

    /// Where the log has been shown up to: a byte offset.
    var shownFile: URL { workspace.stateDirectory.appendingPathComponent("console.shown") }

    /// The lines that the app wrote since the last call, at most `limit`, the newest of
    /// them. Nil if there are none.
    public func unread(limit: Int = 30) -> Lines? {
        guard let handle = try? FileHandle(forReadingFrom: workspace.consoleLog) else { return nil }
        defer { try? handle.close() }
        let shown = (try? String(contentsOf: shownFile, encoding: .utf8)).flatMap { UInt64($0) } ?? 0
        let size = (try? handle.seekToEnd()) ?? 0
        // A smaller log is a new one: the app was launched again.
        let start = shown <= size ? shown : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), let end = data.lastIndex(of: 0x0A) else { return nil }
        // Up to the last whole line: the app may be writing the next one.
        let text = String(decoding: data[data.startIndex...end], as: UTF8.self)
        try? String(start + UInt64(end - data.startIndex + 1)).write(to: shownFile, atomically: true, encoding: .utf8)
        let lines = Self.clean(text)
        guard !lines.isEmpty else { return nil }
        return Lines(lines: Array(lines.suffix(limit)), skipped: max(0, lines.count - limit))
    }

    /// The lines of `text` for a person or an agent: without swapify's own lines, the
    /// device console's, the system's lines of every launch, and what turning accessibility
    /// on makes the system write, without
    /// the date and the process that `Logger` and `NSLog` put before a line, and each line
    /// once, where it first came, with its count: a view's body can run many times in one
    /// reload. A line that came both as itself and as its `Logger` copy, as Swift's fatal
    /// error does, in either order, counts once.
    static func clean(_ text: String) -> [String] {
        var lines: [(text: Substring, written: Int, copied: Int)] = [], index: [Substring: Int] = [:]
        for raw in Self.withoutAccessibilityPreferences(Self.lines(of: text)) {
            guard !raw.hasPrefix("[swapify] "), !(raw.hasPrefix("objc[") && raw.contains("AccessibilityBundles")),
                  !raw.hasPrefix("Launched application with "), !raw.hasPrefix("Waiting for the application to terminate"),
                  !launchNoise.contains(where: raw.contains), !raw.allSatisfy(\.isWhitespace) else { continue }
            let prefix = raw.prefixMatch(of: #/\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+(?:[+-]\d{4})? .+?\[\d+:[0-9a-fx]+\] /#)
            let line = prefix.map { raw[$0.range.upperBound...] } ?? raw
            let at = index[line] ?? lines.count
            if at == lines.count {
                index[line] = at
                lines.append((line, 0, 0))
            }
            if prefix == nil { lines[at].written += 1 } else { lines[at].copied += 1 }
        }
        return lines.map { line in
            let count = max(line.written, line.copied)
            return count == 1 ? String(line.text) : "\(line.text) (×\(count))"
        }
    }

    /// What the system writes in every app at launch, in the simulator and on a device.
    static let launchNoise = ["IOSurfaceClientSetSurfaceNotify failed", "Failed to send CA Event for app launch measurements",
                              #"non-launching port is incompatible with service identifier "com.apple.PointerUI"#]

    /// The lines of `text`. A device's console ends them with CR LF, which is one Character.
    static func lines(of text: String) -> [Substring] {
        text.split(whereSeparator: \.isNewline)
    }

    /// `lines` without the error, three lines long, that a device writes when the agent
    /// turns accessibility on: the app may not write the preferences of com.apple.Accessibility.
    static func withoutAccessibilityPreferences(_ lines: [Substring]) -> [Substring] {
        var kept: [Substring] = [], index = 0
        while index < lines.count {
            if lines[index].hasSuffix("Couldn't write values for keys ("),
               let end = lines[index...].prefix(8).firstIndex(where: { $0.hasPrefix(")") }),
               lines[end].contains("Domain: com.apple.Accessibility") {
                index = end + 1
                continue
            }
            kept.append(lines[index])
            index += 1
        }
        return kept
    }

    // MARK: Crashes

    /// A crash as the log tells it.
    public struct Crash: Sendable, Equatable {
        /// The signal, such as SIGTRAP for a Swift fatal error, if the agent wrote it.
        public var signal: String?
        /// Swift's fatal error, or the uncaught exception, if the app wrote one.
        public var message: String?
        /// The crashed thread's frames, innermost first.
        public var frames: [Frame]
    }

    public struct Frame: Sendable, Equatable {
        public var address: UInt64
        /// The base address of the frame's image, and the nearest symbol in it.
        public var base: UInt64?
        public var symbol: String?
        /// The image's path where the app runs.
        public var image: String?
    }

    /// The crash this launch's log ends with, if it ends with one.
    public func crash() -> Crash? {
        guard let handle = try? FileHandle(forReadingFrom: workspace.consoleLog) else { return nil }
        defer { try? handle.close() }
        // The end is enough: the crash is the last thing the app wrote.
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        return (try? handle.readToEnd()).flatMap { Self.crash(in: String(decoding: $0, as: UTF8.self)) }
    }

    /// The last crash in `text`: the agent's lines for it, and the fatal error or uncaught
    /// exception before them. Nil if there is neither.
    static func crash(in text: String) -> Crash? {
        let lines = Self.lines(of: text)
        let marker = lines.lastIndex { $0.hasPrefix("[swapify] crash: ") }
        var crash = Crash(signal: marker.map { String(lines[$0].dropFirst("[swapify] crash: ".count)) }, message: nil, frames: [])
        if let marker {
            for line in lines[(marker + 1)...] where line.hasPrefix("[swapify] frame ") {
                let parts = line.dropFirst("[swapify] frame ".count).split(separator: " ", maxSplits: 3)
                guard let address = parts.first.flatMap({ UInt64($0.dropFirst(2), radix: 16) }) else { continue }
                crash.frames.append(Frame(address: address, base: parts.count > 1 ? UInt64(parts[1].dropFirst(2), radix: 16) : nil,
                                          symbol: parts.count > 2 && parts[2] != "-" ? String(parts[2]) : nil,
                                          image: parts.count > 3 ? String(parts[3]) : nil))
            }
        }
        // Swift's messages for a trap, and the Objective-C runtime's for an exception.
        let before = lines[..<(marker ?? lines.endIndex)]
        crash.message = before.last { line in
            ["Fatal error: ", "Precondition failed: ", "Assertion failed: ", "*** Terminating app due to uncaught exception"]
                .contains { line.contains($0) }
        }.map { line in
            let text = line.prefixMatch(of: #/\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+(?:[+-]\d{4})? .+?\[\d+:[0-9a-fx]+\] /#)
                .map { line[$0.range.upperBound...] } ?? line
            // The place in Swift's own sources, as for an index out of range, says nothing.
            return String(text.prefixMatch(of: #/Swift\/[^:]+:\d+: /#).map { text[$0.range.upperBound...] } ?? text)
        }
        return marker == nil && crash.message == nil ? nil : crash
    }

    /// What to tell a person or an agent about the crash this launch's log ends with, or
    /// nil if it ends with none.
    public func crashReport() -> String? {
        guard let crash = crash() else { return nil }
        let session = workspace.loadSession()
        var text = "The app crashed" + (crash.message.map { ": \($0)" } ?? crash.signal.map { " (\($0))" } ?? "")
        if let place = location(of: crash, session: session) { text += ", in \(place)" }
        text += ". Run `\(session.runCommand)` to start it again."
        if let last = unread(limit: 10) { text += "\nThe app's last lines:\n" + last.lines.joined(separator: "\n") }
        return text
    }

    /// The first frame in the app's own code: `function, File.swift:line`, or without the
    /// line for code that a patch replaced, which has no debug information.
    func location(of crash: Crash, session: Session) -> String? {
        for (index, frame) in crash.frames.enumerated() {
            guard let image = frame.image, let base = frame.base, let binary = macPath(of: image, session: session) else { continue }
            // A return address is the instruction after the call: the call's line is before it.
            let address = index == 0 ? frame.address : frame.address - 1
            let output = (try? Shell.run(["xcrun", "atos", "-o", binary, "-l", "0x" + String(base, radix: 16),
                                          "0x" + String(address, radix: 16)]))?.output ?? ""
            let symbolicated = output.split(separator: "\n").first.map(String.init) ?? ""
            let function = symbolicated.range(of: " (in ").map { String(symbolicated[..<$0.lowerBound]) } ?? frame.symbol
            guard let function else { continue }
            if let line = symbolicated.firstMatch(of: #/\(([^()]+\.swift:\d+)\)$/#) { return "\(function), \(line.1)" }
            if let file = patchFile(defining: frame.symbol, patch: binary) { return "\(function), \(file)" }
            return function
        }
        return nil
    }

    /// The Mac's copy of an image of the app: a file of the app bundle, or a patch.
    func macPath(of image: String, session: Session) -> String? {
        if image.hasPrefix(workspace.patches.path + "/") { return image }  // simulator and macOS patches
        // Device patches are stored as <patch folder>.dylib in the app's tmp/.
        let name = URL(fileURLWithPath: image).deletingPathExtension().lastPathComponent
        let patch = workspace.patches.appendingPathComponent(name)
        if image.contains("/tmp/"), let dylib = (try? FileManager.default.contentsOfDirectory(atPath: patch.path))?
            .first(where: { $0.hasSuffix(".dylib") }) {
            return patch.appendingPathComponent(dylib).path
        }
        guard let app = session.build.appPath, let inBundle = image.range(of: ".app/", options: .backwards) else { return nil }
        return app + "/" + image[inBundle.upperBound...]
    }

    /// The source file of a patch's function, from the IR of the patch's files beside it,
    /// which are named `<number>-<file>.ll`.
    func patchFile(defining symbol: String?, patch: String) -> String? {
        guard let symbol else { return nil }
        let directory = URL(fileURLWithPath: patch).deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in files.sorted() where name.hasSuffix(".ll") {
            guard let ir = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8),
                  ir.contains("@\(symbol)(") || ir.contains("@\"\(symbol)\"(") else { continue }
            // `0-View.swift.ll`, or `0-View.swift.slots.ll` after a rewrite: `View.swift`.
            let file = name.firstIndex(of: "-").map { name[name.index(after: $0)...] } ?? name[...]
            return file.range(of: ".swift").map { String(file[..<$0.upperBound]) } ?? String(file)
        }
        return nil
    }
}
