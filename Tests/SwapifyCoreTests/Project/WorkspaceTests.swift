import Foundation
import Testing
@testable import SwapifyCore

/// One test at a time: a program that one test starts has the lock file of another test
/// open until its `exec`, and that other test would see its lock still held.
@Suite(.serialized) struct WorkspaceTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")

    func workspace() throws -> Workspace {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App"), withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    /// The temporary directory is under `/var`, a symlink to `/private/var`. The build log
    /// has the real path, so a file given any other way must come out as that path.
    @Test func aSourcePathIsThePathTheBuildNames() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = workspace.root.path + "/App/View.swift"
        FileManager.default.createFile(atPath: real, contents: Data())
        #expect(real.hasPrefix("/private/"))
        #expect(workspace.sourcePath(real) == real)
        #expect(workspace.sourcePath("App/View.swift") == real)
        #expect(workspace.sourcePath("App/../App/View.swift") == real)
        #expect(workspace.sourcePath(String(real.dropFirst("/private".count))) == real)  // /var/…: through the symlink

        let link = workspace.root.path + "/Link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: workspace.root.path + "/App")
        #expect(workspace.sourcePath(link + "/View.swift") == real)
        // A file that does not exist yet, or was deleted, in a folder that does.
        #expect(workspace.sourcePath(link + "/New.swift") == workspace.root.path + "/App/New.swift")
    }

    @Test func theLockIsHeldOnlyWhileTheBodyRuns() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = workspace.stateDirectory.appendingPathComponent("lock").path
        /// Whether another holder, such as a second process, could take the lock now.
        func free() -> Bool {
            let fd = open(path, O_CREAT | O_RDWR, 0o600)
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == 0
        }
        let inside = try workspace.locked {
            // A launch reloads while it holds the lock: the same process gets it again.
            try workspace.locked { free() }
        }
        #expect(!inside)
        #expect(free())
    }

    @Test func aLockHeldElsewhereTimesOut() throws {
        let workspace = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: workspace.stateDirectory, withIntermediateDirectories: true)
        let other = open(workspace.stateDirectory.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(other) }
        #expect(flock(other, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: SwapifyError.self) { try workspace.locked(timeout: 0.2) {} }
        flock(other, LOCK_UN)
        try workspace.locked(timeout: 0.2) {}
    }

    /// The console of a device app is a process that outlives `swapify run`. If it
    /// inherits the lock, no other command can work on the project while the app runs.
    @Test func aDetachedProcessDoesNotKeepTheLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        var child: pid_t = 0
        try workspace.locked {
            child = try Shell.spawnDetached(["sleep", "30"], log: root.appendingPathComponent("log"))
        }
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        try workspace.locked(timeout: 0.5) {}
    }

    @Test func aNewFileThatFailsByItselfIsForgotten() {
        var session = Session()
        session.build.commands["/r/App/A.swift"] = ["swift-frontend"]
        session.build.borrowed = ["/r/App/Card.swift": "/r/App/A.swift", "/r/App/LogicTests.swift": "/r/App/A.swift"]
        session.build.changed = ["/r/App/A.swift", "/r/App/Card.swift", "/r/App/LogicTests.swift"]
        let errors = ["/r/App/LogicTests.swift:1:8: error: no such module 'XCTest'", "/r/App/A.swift:3:1: error: expected '}'"]
        // Card.swift failed too, but only for the error in A.swift: it stays.
        let failing = ChangedSet.failingByThemselves(["/r/App/Card.swift", "/r/App/LogicTests.swift"], errors: errors)
        #expect(failing == ["/r/App/LogicTests.swift"])
        let kept = session.forgetting(failing)
        #expect(kept.build.borrowed == ["/r/App/Card.swift": "/r/App/A.swift"])
        #expect(kept.build.changed == ["/r/App/A.swift", "/r/App/Card.swift"])
    }
}
