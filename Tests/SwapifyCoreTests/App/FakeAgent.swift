import Foundation
@testable import SwapifyCore

/// Accepts connections on 127.0.0.1 and answers like the agent: `auth`, then one reply
/// per command: the one in `replies` for the command's first word, or a ping's. It reads
/// the bytes that follow a `put`. It closes a connection at the command after the first
/// `answers`.
final class FakeAgent: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let token: String
    private let answers: Int
    private let replies: [String: String]
    private let lock = NSLock()
    private var received: [String] = []
    private var payloads: [Data] = []
    private var stopping = false
    private let done = DispatchSemaphore(value: 0)

    /// Listens on `port`, or with 0 on a free port.
    init(token: String, answers: Int = .max, replies: [String: String] = [:], port: UInt16 = 0) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        self.token = token
        self.answers = answers
        self.replies = replies
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        self.port = UInt16(bigEndian: address.sin_port)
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
        var line = [CChar](repeating: 0, count: 2048)
        guard fgets(&line, 2048, io) != nil else { return }
        lock.withLock { received.append(text(line)) }
        guard text(line) == "auth \(token)" else {
            fputs("{\"ok\":false,\"error\":\"not authorized\"}\n", io)
            return
        }
        fputs("{\"ok\":true}\n", io)
        fflush(io)
        var answered = 0
        while fgets(&line, 2048, io) != nil {
            let command = text(line)
            lock.withLock { received.append(command) }
            guard answered < answers else { return }
            answered += 1
            let words = command.split(separator: " ")
            if words.first == "put", let size = words.last.flatMap({ Int($0) }) {
                var bytes = [UInt8](repeating: 0, count: size)
                let count = fread(&bytes, 1, size, io)
                lock.withLock { payloads.append(Data(bytes.prefix(count))) }
            }
            let reply = replies[words.first.map(String.init) ?? ""]
                ?? #"{"ok":true,"protocol":\#(agentProtocolVersion),"generation":0,"bundleID":"app"}"#
            fputs(reply + "\n", io)
            fflush(io)
        }
    }

    /// The bytes of each `put`, after `lines()`.
    func receivedPayloads() -> [Data] { lock.withLock { payloads } }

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
