import CryptoKit
import Foundation

/// The screen as it was before a reload, to tell whether the reload changed it. It is
/// taken while the patch compiles, on a thread and a connection of its own: the agent
/// serves one connection at a time, so it renders this one before it takes the patch.
final class ScreenBefore: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var taken: String?

    /// Starts the screenshot into `file`.
    init(launch: Session.Launch?, file: URL) {
        // No workspace: an app that does not answer here is the reload's to report.
        let agent = Agent(launch: launch)
        Thread.detachNewThread { [self] in
            taken = (try? agent.snapshot(to: file)).flatMap(Self.digest(ofFile:))
            done.signal()
        }
    }

    /// The digest of the screen before, or nil if the app did not answer within 3 s. The
    /// patch must not load before this returns.
    private(set) lazy var digest: String? = done.wait(timeout: .now() + 3) == .success ? taken : nil

    /// A digest of a screenshot's PNG. The agent encodes the same pixels to the same bytes.
    static func digest(ofFile path: String) -> String? {
        FileManager.default.contents(atPath: path).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }
}
