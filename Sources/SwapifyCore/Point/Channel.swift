import Foundation

/// Point and ask in a running Claude Code session. Claude Code can start the MCP server as a
/// channel, a server that may send messages into the session. Then the server asks the app for
/// requests, as `swapify listen` does, and sends each one into the session, where Claude works
/// on it as on a message that the person typed. Claude ends a request with the `answer` tool,
/// and the app shows the answer. See docs/architecture.md, section 16.
public final class Channel: @unchecked Sendable {
    /// How Claude gives its answer, the end of each request's prompt.
    static let answer = """
        When you are done, call the swapify tool `answer` with one sentence of 12 words at most that says what \
        changed: the app shows it. If you could not do it, call it with `failed` set to true, and say why.
        """

    private let root: URL
    private let send: @Sendable ([String: Any]) -> Void
    private let lock = NSLock()
    private var started = false
    private var current: Int?  // the request that Claude works on

    /// `send` writes a message to Claude Code.
    init(root: URL, send: @escaping @Sendable ([String: Any]) -> Void) {
        self.root = root
        self.send = send
    }

    /// Whether `arguments`, the command line of Claude Code, name the server `name` as a
    /// channel: `server:swapify` after `--channels` or `--dangerously-load-development-channels`.
    /// Claude Code takes no message from a channel that its command line does not name.
    public static func requested(by arguments: [String], name: String = "swapify") -> Bool {
        let flags = ["--channels", "--dangerously-load-development-channels"]
        let wanted = "server:\(name)"
        var listing = false
        for argument in arguments {
            if flags.contains(argument) {
                listing = true
            } else if let flag = flags.first(where: { argument.hasPrefix($0 + "=") }) {
                if argument.dropFirst(flag.count + 1) == wanted { return true }
                listing = false
            } else if argument.hasPrefix("-") {
                listing = false
            } else if listing, argument == wanted {
                return true
            }
        }
        return false
    }

    /// The command line of this process's parent: Claude Code, for a server that it started.
    public static func parentArguments() -> [String] {
        let ps = try? Shell.run(["/bin/ps", "-ww", "-o", "args=", "-p", String(getppid())])
        return (ps?.output ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Starts to ask the app for requests, once. Claude Code takes a channel's messages only
    /// after the server is initialized.
    func start() {
        let first = lock.withLock {
            defer { started = true }
            return !started
        }
        if first { Thread.detachNewThread { [self] in listen() } }
    }

    /// Asks the app for a request twice a second, as `swapify listen` does, which also keeps
    /// the app's hand button and the request in progress. A launch changes the app's port and
    /// token: each question reads them again.
    private func listen() -> Never {
        while true {
            guard let workspace = Workspace.find(from: root) else {
                Thread.sleep(forTimeInterval: 2)
                continue
            }
            let request: PointRequest?
            do {
                request = try Agent(workspace: workspace).nextPointRequest()
            } catch {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            if let request { deliver(request, in: workspace) } else { Thread.sleep(forTimeInterval: 0.5) }
        }
    }

    /// Sends a request into the session, and tells the app that Claude works on it.
    func deliver(_ request: PointRequest, in workspace: Workspace) {
        let code = Listener.codeNames(PatchBuilder.demangle(request.classes, simplified: false))
        let screenshot = Listener.save(request.screenshot, in: workspace)
        lock.withLock { current = request.id }
        send(Self.message(request, code: code, screenshot: screenshot, platform: workspace.loadSession().launch?.platform))
        _ = try? Agent(workspace: workspace).reportPoint(request.id, .working, "Claude is working")
    }

    /// The notification that puts a request into the session. Claude Code shows it as a
    /// message from swapify.
    static func message(_ request: PointRequest, code: [String], screenshot: String?, platform: Session.Platform?) -> [String: Any] {
        let prompt = Listener.prompt(request, code: code, screenshot: screenshot, platform: platform, answer: answer)
        return ["jsonrpc": "2.0", "method": "notifications/claude/channel",
                "params": ["content": prompt, "meta": ["request": String(request.id)]]]
    }

    /// Ends the request in progress with Claude's answer, which the app shows. What to tell Claude.
    func finish(_ text: String, failed: Bool, in workspace: Workspace) throws -> String {
        guard let id = lock.withLock({ current }) else {
            throw SwapifyError("No request from the app is in progress.")
        }
        lock.withLock { current = nil }
        var summary = Listener.summary(text)
        if summary.isEmpty { summary = failed ? "Failed." : "Done." }
        guard try Agent(workspace: workspace).reportPoint(id, failed ? .failed : .done, summary) else {
            throw SwapifyError("The app no longer has the request: it was relaunched, or swapify stopped listening.")
        }
        return "The app shows: \(summary)"
    }
}
