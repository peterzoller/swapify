import Foundation
import Testing
@testable import SwapifyCore

@Suite struct CommandStoreTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")

    func workspace() throws -> Workspace {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".swapify"), withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    /// The files of a batch job share one command.
    var batch: CompileCommand { ["swift-frontend", "-c", "-primary-file", "/p/A.swift", "-primary-file", "/p/B.swift", "-module-name", "App"] }

    /// A reload saves the session several times, and the commands of a large app are tens
    /// of megabytes. They are in a file of their own, each command once.
    @Test func theCommandsAreKeptApartFromTheSessionEachOnce() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        var session = Session()
        session.build.commands = ["/p/A.swift": batch, "/p/B.swift": batch, "/p/C.swift": ["swift-frontend", "-c", "-primary-file", "/p/C.swift"]]
        session.build.changed = ["/p/A.swift"]
        try workspace.save(session)

        let sessionText = try String(contentsOf: workspace.sessionFile, encoding: .utf8)
        #expect(!sessionText.contains("swift-frontend") && sessionText.contains("changed"))
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: workspace.commandsFile)) as? [String: Any]
        #expect((stored?["commands"] as? [Any])?.count == 2)
        #expect((stored?["files"] as? [String: Int])?.count == 3)

        let read = workspace.loadSession()
        #expect(read.build.commands == session.build.commands && read.build.changed == ["/p/A.swift"])
    }

    /// A reload changes the session, and the commands only with a build.
    @Test func theCommandsAreWrittenOnlyWhenTheyChange() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        var session = Session()
        session.build.commands = ["/p/A.swift": batch]
        try workspace.save(session)
        let written = CommandStore.Stamp(path: workspace.commandsFile.path)

        session.build.changed = ["/p/A.swift"]
        try workspace.save(session)
        #expect(CommandStore.Stamp(path: workspace.commandsFile.path) == written)

        session.build.commands["/p/D.swift"] = ["swift-frontend", "-c", "-primary-file", "/p/D.swift"]
        try workspace.save(session)
        #expect(CommandStore.Stamp(path: workspace.commandsFile.path) != written)
        #expect(workspace.loadSession().build.commands.count == 2)
    }

    /// The session of 0.5.0 has the commands in it. They load, and the next save moves them.
    @Test func aSessionOf050KeepsItsCommands() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"build":{"platform":"simulator","commands":{"/p/A.swift":["swift-frontend","-c"]},"borrowed":{},"changed":[]}}"#
            .write(to: workspace.sessionFile, atomically: true, encoding: .utf8)
        let session = workspace.loadSession()
        #expect(session.build.commands == ["/p/A.swift": ["swift-frontend", "-c"]])

        try workspace.save(session)
        #expect(!(try String(contentsOf: workspace.sessionFile, encoding: .utf8)).contains("swift-frontend"))
        #expect(workspace.loadSession().build.commands == ["/p/A.swift": ["swift-frontend", "-c"]])
    }

    /// `commands-<platform>.json` of 0.5.0 maps each file to its command.
    @Test func rememberedCommandsOf050StillRead() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"/p/A.swift":["swift-frontend","-c"]}"#
            .write(to: workspace.stateDirectory.appendingPathComponent("commands-device.json"), atomically: true, encoding: .utf8)
        #expect(workspace.rememberedCommands(for: .device) == ["/p/A.swift": ["swift-frontend", "-c"]])

        try workspace.remember(["/p/B.swift": batch], for: .device)
        #expect(workspace.rememberedCommands(for: .device) == ["/p/B.swift": batch])
    }
}
