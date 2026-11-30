import Foundation
import Testing
@testable import SwapifyCore

@Suite struct DeviceTokenTests {
    @Test func tokenIs128RandomBits() {
        let token = Session.newToken()
        #expect(token.count == 32)
        #expect(token.allSatisfy { $0.isHexDigit })
        #expect(token != Session.newToken())
    }

    @Test func sessionFileIsReadableByItsOwnerOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        var session = Session()
        session.token = Session.newToken()
        try workspace.save(session)
        let attributes = try FileManager.default.attributesOfItem(atPath: workspace.sessionFile.path)
        let mode = attributes[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(workspace.loadSession().token == session.token)
    }

    @Test func sendsTheTokenFirst() throws {
        let agent = try FakeAgent(token: "secret")
        let ping = try Agent(port: agent.port, host: "127.0.0.1", token: "secret").ping()
        #expect(ping.bundleID == "app")
        #expect(agent.lines() == ["auth secret", "ping"])
    }

    @Test func reportsAWrongToken() throws {
        let agent = try FakeAgent(token: "secret")
        #expect(throws: SwapifyError.self) { try Agent(port: agent.port, host: "127.0.0.1", token: "wrong").ping() }
        #expect(agent.lines() == ["auth wrong"])
    }

    @Test func aSimulatorAppGetsTheTokenToo() throws {
        let agent = try FakeAgent(token: "secret")
        _ = try Agent(port: agent.port, token: "secret").ping()
        #expect(agent.lines() == ["auth secret", "ping"])
    }
}

@Suite struct AgentConnectionTests {
    @Test func aCommandIsOneLineWhateverItsText() {
        #expect(Agent.escaped("tap Save") == "tap Save")
        #expect(Agent.escaped("tap Save\nChanges") == #"tap Save\nChanges"#)
        #expect(Agent.escaped("tap a\r\nb") == #"tap a\r\nb"#)
        #expect(Agent.escaped(#"load /p/a\b.dylib"#) == #"load /p/a\\b.dylib"#)
    }

    @Test func aLabelOfTwoLinesIsOneCommand() throws {
        let agent = try FakeAgent(token: "secret")
        _ = try? Agent(port: agent.port, token: "secret").sendRaw("tap Save\nload /tmp/other.dylib")
        #expect(agent.lines() == ["auth secret", #"tap Save\nload /tmp/other.dylib"#])
    }

    @Test func aKeptConnectionCarriesSeveralCommands() throws {
        let agent = try FakeAgent(token: "secret")
        do {
            let kept = Agent(port: agent.port, token: "secret").keepingConnection()
            _ = try kept.ping()
            _ = try kept.ping()
        }
        #expect(agent.lines() == ["auth secret", "ping", "ping"])
    }

    /// The app may have run a command whose reply did not arrive, so it is not sent again.
    @Test func aFailedRequestIsNotSentAgain() throws {
        let agent = try FakeAgent(token: "secret", answers: 1)
        do {
            let kept = Agent(port: agent.port, token: "secret").keepingConnection()
            _ = try kept.ping()
            #expect(throws: SwapifyError.self) { try kept.sendRaw("load /tmp/patch.dylib") }
        }
        #expect(agent.lines() == ["auth secret", "ping", "load /tmp/patch.dylib"])
    }
}

/// Accepts connections on 127.0.0.1 and answers like the agent: `auth`, then one reply
/// per command. It closes a connection at the command after the first `answers`.
private final class FakeAgent: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let token: String
    private let answers: Int
    private let lock = NSLock()
    private var received: [String] = []
    private var stopping = false
    private let done = DispatchSemaphore(value: 0)

    init(token: String, answers: Int = .max) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        self.token = token
        self.answers = answers
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        listen(fd, 4)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if lock.withLock({ stopping }) || client < 0 {
                    if client >= 0 { close(client) }
                    break
                }
                serve(client)
            }
            close(fd)
            done.signal()
        }
    }

    private func serve(_ client: Int32) {
        let io = fdopen(client, "r+")
        defer { fclose(io) }
        var line = [CChar](repeating: 0, count: 512)
        guard fgets(&line, 512, io) != nil else { return }
        lock.withLock { received.append(text(line)) }
        guard text(line) == "auth \(token)" else {
            fputs("{\"ok\":false,\"error\":\"not authorized\"}\n", io)
            return
        }
        fputs("{\"ok\":true}\n", io)
        fflush(io)
        var answered = 0
        while fgets(&line, 512, io) != nil {
            lock.withLock { received.append(text(line)) }
            guard answered < answers else { return }
            answered += 1
            fputs("{\"ok\":true,\"protocol\":2,\"generation\":0,\"bundleID\":\"app\"}\n", io)
            fflush(io)
        }
    }

    private func text(_ line: [CChar]) -> String {
        String(decoding: line.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
    }

    /// The lines received, after every connection so far has closed.
    func lines() -> [String] {
        lock.withLock { stopping = true }
        let wake = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(wake, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        done.wait()
        close(wake)
        return lock.withLock { received }
    }
}
