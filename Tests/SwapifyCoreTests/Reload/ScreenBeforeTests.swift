import Foundation
import Testing
@testable import SwapifyCore

@Suite struct ScreenBeforeTests {
    @Test func theSamePNGHasTheSameDigest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, bytes) in [("a.png", [1, 2, 3]), ("b.png", [1, 2, 3]), ("c.png", [1, 2, 4])] as [(String, [UInt8])] {
            try Data(bytes).write(to: directory.appendingPathComponent(name))
        }
        let digest = { ScreenBefore.digest(ofFile: directory.appendingPathComponent($0).path) }
        #expect(digest("a.png") != nil)
        #expect(digest("a.png") == digest("b.png"))
        #expect(digest("a.png") != digest("c.png"))
        #expect(digest("missing.png") == nil)
    }

    /// An app that does not answer gives no screen to compare with, and the reload goes on.
    @Test func noAppGivesNoScreen() {
        let before = ScreenBefore(launch: nil, file: FileManager.default.temporaryDirectory.appendingPathComponent("never.png"))
        #expect(before.digest == nil)
    }
}
