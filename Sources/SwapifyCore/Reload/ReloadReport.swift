import Foundation

/// The result of one reload, for people (`summary`) and programs (JSON).
public struct ReloadReport: Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// The new code runs in the app.
        case live
        /// A file does not compile. The app runs the previous code.
        case compileError
        /// The edit changes a type's layout. Rebuild and relaunch to apply it.
        case needsRebuild
        /// Anything else: link, load or agent errors.
        case failed
    }

    public struct Timings: Codable, Sendable {
        public var compile = 0
        public var link = 0
        public var patch = 0
        public var refresh = 0
        public var total = 0
        /// On a device: sending the patch to the phone. Nil on a simulator.
        public var transfer: Int?
    }

    public var status: Status
    public var files: [String]
    /// Every file the patch compiled: `files` and the other files changed since the build.
    public var compiled: [String]?
    public var generation: Int?
    public var timings = Timings()
    public var screenshot: String?
    public var visibleText: [String]?
    /// Compiler errors, or one message that explains a failure.
    public var errors: [String] = []
    /// The type whose layout changed, for `needsRebuild`.
    public var changedType: String?
    /// Its kind: "class", "struct" or "enum".
    public var changedKind: String?
    public var reason: String?
    /// The command that rebuilds and relaunches, if not `swapify run`: `swapify run --device`.
    public var rebuildCommand: String?
    /// New stored properties of classes the app was built with, as `Class.property`. They
    /// live beside each object until the next build, because the objects keep the layout
    /// they were made with (SideFields).
    public var sideFields: [String]?
    /// Whether the screenshot differs from the screen before the patch loaded. Nil when
    /// there is no screenshot, or no screen from before.
    public var screenChanged: Bool?
    /// The app's log lines since the last result.
    public var log: ConsoleLog.Lines?

    public init(status: Status, files: [String]) {
        self.status = status
        self.files = files
    }

    private var names: String {
        files.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
    }

    /// One line for the person who watches the agent.
    public var headline: String {
        switch status {
        case .live: return "swapify: \(names) live in \(timings.total) ms" + (screenChanged == false ? ", the screen did not change" : "")
        case .compileError: return "swapify: \(names) does not compile, the app keeps the previous code"
        case .needsRebuild: return "swapify: \(names) needs a rebuild" + (changedType.map { ", the layout of \($0) changed" } ?? "")
        case .failed: return "swapify: \(names) was not applied"
        }
    }

    /// Short, factual text for a coding agent.
    public var summary: String {
        var text: String
        switch status {
        case .live:
            text = "swapify: \(names) is live in the running app (generation \(generation ?? 0), \(timings.total) ms)."
            if screenChanged == false {
                text += " The screen did not change: what the edit changed is not on this screen, or shows only after an action."
            }
            if let sideFields {
                text += " \(sideFields.joined(separator: ", ")) live\(sideFields.count == 1 ? "s" : "") beside existing objects until the next build."
            }
            if let screenshot { text += " Screenshot: \(screenshot)." }
            if let visibleText { text += " Visible text: " + visibleText.prefix(40).joined(separator: " | ") }
        case .compileError:
            text = "swapify: \(names) does not compile, so the app still runs the previous code.\n"
                + errors.joined(separator: "\n")
        case .needsRebuild:
            // With a type, the layout guard refused. Without one, `reason` is the whole story.
            let why = changedType.map { "The layout of \($0) changed" + (reason.map { " (\($0))" } ?? "") + ", which a reload cannot patch." }
                ?? reason.map { $0.hasSuffix(".") ? $0 : $0 + "." } ?? "A reload cannot patch this edit."
            text = "swapify: \(names) was not applied. \(why) The app still runs the previous code. "
                + "Run `\(rebuildCommand ?? "swapify run")` to rebuild."
        case .failed:
            text = "swapify: \(names) was not applied. " + errors.joined(separator: " ")
        }
        if let log { text += "\n" + log.text }
        return text
    }
}

extension ConsoleLog.Lines {
    /// The lines under a heading, for a coding agent.
    public var text: String {
        "The app's log since the last result" + (skipped > 0 ? ", the last \(lines.count) of \(lines.count + skipped) lines:" : ":")
            + "\n" + lines.joined(separator: "\n")
    }
}
