import Foundation
import Testing
@testable import SwapifyCore

/// The channel's parts that need no app and no Claude Code: which command line makes the
/// server a channel, the message that puts a request into the session, and the server's
/// handshake and tools as a channel.
@Suite struct ChannelTests {
    @Test func theCommandLineNamesTheServerAsAChannel() {
        #expect(Channel.requested(by: ["claude", "--dangerously-load-development-channels", "server:swapify"]))
        #expect(Channel.requested(by: ["claude", "--channels", "plugin:telegram@claude-plugins-official", "server:swapify"]))
        #expect(Channel.requested(by: ["claude", "--channels=server:swapify"]))
        #expect(Channel.requested(by: ["/x/claude", "--model", "opus", "--dangerously-load-development-channels", "server:swapify",
                                       "--permission-mode", "acceptEdits"]))
    }

    @Test func otherCommandLinesDoNot() {
        #expect(!Channel.requested(by: ["claude"]))
        #expect(!Channel.requested(by: ["claude", "--dangerously-load-development-channels", "server:other"]))
        #expect(!Channel.requested(by: ["claude", "server:swapify"]))  // a prompt, not a channel
        #expect(!Channel.requested(by: ["claude", "--channels", "server:other", "--verbose", "server:swapify"]))
    }

    @Test func aRequestIsAMessageFromSwapifyThatStartsWithThePersonsWords() throws {
        let element = UIElement(label: "Distance", value: "18.4 km", identifier: nil, traits: [], frame: [20, 520, 170, 118])
        let message = Channel.message(PointRequest(id: 7, text: "Make this card look like the Energy card, in blue", element: element),
                                      code: ["StatCard (SwiftUI)"], screenshot: "/p/.swapify/screens/point-1.png", platform: .simulator)
        #expect(message["method"] as? String == "notifications/claude/channel")
        let params = try #require(message["params"] as? [String: Any])
        #expect(params["meta"] as? [String: String] == ["request": "7"])
        let content = try #require(params["content"] as? String)
        #expect(content.hasPrefix("\"Make this card look like the Energy card, in blue\"\n"))
        #expect(content.contains("The app's code around it: StatCard (SwiftUI)."))
        #expect(content.hasSuffix(Channel.answer))
        #expect(content.contains("call the swapify tool `answer`"))
    }

    private let channel = MCPServer(root: FileManager.default.temporaryDirectory, channel: true)

    private func request(_ method: String, params: [String: Any] = [:]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
    }

    /// Claude Code sends a channel's messages into the session only on a connection that
    /// opened with `initialize`.
    @Test func aChannelRefusesDiscoveryAndOpensWithInitialize() throws {
        let meta: [String: Any] = ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]
        let discover = try #require(channel.handle(request("server/discover", params: ["_meta": meta])))
        #expect((discover["error"] as? [String: Any])?["code"] as? Int == -32601)

        let initialize = try #require(channel.handle(request("initialize", params: ["protocolVersion": "2025-11-25"])))
        let capabilities = try #require((initialize["result"] as? [String: Any])?["capabilities"] as? [String: Any])
        #expect((capabilities["experimental"] as? [String: Any])?["claude/channel"] != nil)
        #expect(capabilities["tools"] != nil)
    }

    @Test func onlyAChannelHasTheAnswerTool() throws {
        let tools = { (server: MCPServer) -> [String] in
            let reply = server.handle(self.request("tools/list"))
            let list = (reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
            return list.compactMap { $0["name"] as? String }
        }
        #expect(tools(channel).last == "answer")
        #expect(!tools(MCPServer(root: FileManager.default.temporaryDirectory)).contains("answer"))
    }

    @Test func aServerThatIsNoChannelDeclaresNone() throws {
        let server = MCPServer(root: FileManager.default.temporaryDirectory)
        let initialize = try #require(server.handle(request("initialize", params: ["protocolVersion": "2025-11-25"])))
        let capabilities = try #require((initialize["result"] as? [String: Any])?["capabilities"] as? [String: Any])
        #expect(capabilities["experimental"] == nil)
    }

    @Test func anAnswerWithNoRequestInProgressIsAnError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("channel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"project": "App.xcodeproj", "scheme": "App"}"#.write(to: root.appendingPathComponent("swapify.json"),
                                                                    atomically: true, encoding: .utf8)
        let server = MCPServer(root: root, channel: true)
        let reply = try #require(server.handle(request("tools/call", params: ["name": "answer", "arguments": ["text": "Done."]])))
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(((result["content"] as? [[String: Any]])?.first?["text"] as? String)?.contains("No request from the app") == true)
    }
}

/// One request from a fake app, through the channel: into the session, then Claude's answer
/// back to the app.
@Suite struct ChannelRequestTests {
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [[String: Any]] = []
        func add(_ message: [String: Any]) { lock.withLock { messages.append(message) } }
        var all: [[String: Any]] { lock.withLock { messages } }
    }

    @Test func aRequestGoesIntoTheSessionAndTheAnswerToTheApp() throws {
        let fake = try FakeAgent(token: "secret", replies: ["point-status": #"{"ok":true}"#])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        var session = Session()
        session.launch = Session.Launch(place: .mac, port: fake.port, token: "secret")
        try workspace.save(session)
        let sent = Sent()
        let channel = Channel(root: root, send: { sent.add($0) })

        channel.deliver(PointRequest(id: 7, text: "Make this card blue", classes: ["_TtC5Notes18ListViewController"],
                                     screenshot: Data([0x89, 0x50, 0x4E, 0x47])), in: workspace)
        let params = try #require(sent.all.first?["params"] as? [String: Any])
        let content = try #require(params["content"] as? String)
        #expect(content.hasPrefix("\"Make this card blue\"\n\nA person using the app on this Mac pointed"))
        #expect(content.contains("The app's code around it: ListViewController."))
        #expect(content.contains("framed in pink: \(root.path)/.swapify/screens/point-"))

        #expect(try channel.finish("The Distance card is a blue gradient now.\nMore.", failed: false, in: workspace)
                == "The app shows: The Distance card is a blue gradient now.")
        #expect(throws: SwapifyError.self) { try channel.finish("Again.", failed: false, in: workspace) }
        #expect(fake.lines().filter { $0.hasPrefix("point-status") }  // lines() stops the fake app
                == ["point-status 7 working Claude is working", "point-status 7 done The Distance card is a blue gradient now."])
    }
}
