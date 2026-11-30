import Foundation
import Testing
@testable import SwapifyCore

@Suite struct SessionTests {
    @Test func loadsFilesWrittenWithoutNewerKeys() throws {
        let json = #"{"bundleID":"app","commands":{"/p/A.swift":["swift-frontend"]}}"#
        let session = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(session.bundleID == "app")
        #expect(session.port == 0)
        #expect(session.commands.count == 1)
    }
}
