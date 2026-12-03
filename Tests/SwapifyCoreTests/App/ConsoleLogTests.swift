import Foundation
import Testing
@testable import SwapifyCore

@Suite struct ConsoleLogTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")

    func console(_ text: String) throws -> ConsoleLog {
        let workspace = Workspace(root: root)
        try FileManager.default.createDirectory(at: workspace.stateDirectory, withIntermediateDirectories: true)
        try text.write(to: workspace.consoleLog, atomically: true, encoding: .utf8)
        return ConsoleLog(workspace: workspace)
    }

    func append(_ text: String, to log: ConsoleLog) throws {
        let handle = try FileHandle(forWritingTo: log.workspace.consoleLog)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    @Test func swapifysLinesAndTheLoggerPrefixAreLeftOut() {
        let text = """
            [swapify] listening on 127.0.0.1:51484
            objc[14234]: Class UIAccessibilityLoaderWebShared is implemented in both /Runtime/System/Library/AccessibilityBundles/WebCore.axbundle/WebCore and another one.
            2026-12-03 17:44:37.992328+0400 My App[15600:21956903] [list] list drawn
            2026-12-03 17:43:49.571 Showcase[14234:21950534] from NSLog
            IOSurfaceClientSetSurfaceNotify failed e00002c7
            2026-12-04 02:12:01.1+0400 Activity[1:2] [General] Failed to send CA Event for app launch measurements for ca_event_type: 0
            2026-12-04 02:12:01.2+0400 Activity[1:2] [XPCErrors] non-launching port is incompatible with service identifier "com.apple.PointerUI.pointeruid.default-service"
            saved 3 items

            """
        #expect(ConsoleLog.clean(text) == ["[list] list drawn", "from NSLog", "saved 3 items"])
    }

    /// A device's console: CR LF line ends, devicectl's own lines, and the error that the
    /// agent's turning accessibility on causes.
    @Test func aDevicesConsoleHasLinesAndNoNoise() {
        let text = [
            "[swapify] listening on [::]:61499", "Launched application with dev.app bundle identifier.",
            "Waiting for the application to terminate…",
            "2026-12-04 01:46:42.122048+0400 Showcase[10611:2271779] [User Defaults] Couldn't write values for keys (",
            "    ApplicationAccessibilityEnabled",
            ") in CFPrefsPlistSource<0x106060f00> (Domain: com.apple.Accessibility, User: kCFPreferencesCurrentUser)",
            "2026-12-04 01:46:43.1+0400 Showcase[10611:2271779] [User Defaults] Couldn't write values for keys (",
            "    lastOpened",
            ") in CFPrefsPlistSource<0x106060f00> (Domain: dev.app, User: kCFPreferencesCurrentUser)",
            "objc[10611]: Class SBRootFolderViewAccessibility is implemented in both /System/Library/AccessibilityBundles/A and B.",
            "body", "body", "2026-12-04 01:46:49.887071+0400 Showcase[10611:2271779] [phone] drawn",
        ].joined(separator: "\r\n") + "\r\n"
        #expect(ConsoleLog.clean(text) == [
            "[User Defaults] Couldn't write values for keys (", "    lastOpened",
            ") in CFPrefsPlistSource<0x106060f00> (Domain: dev.app, User: kCFPreferencesCurrentUser)",
            "body (×2)", "[phone] drawn",
        ])
        #expect(ConsoleLog.crash(in: "Showcase/A.swift:3: Fatal error: x\r\n[swapify] crash: SIGTRAP\r\n[swapify] frame 0x10 0x1 - /a b/App\r\n")
                == ConsoleLog.Crash(signal: "SIGTRAP", message: "Showcase/A.swift:3: Fatal error: x",
                                    frames: [ConsoleLog.Frame(address: 0x10, base: 0x1, symbol: nil, image: "/a b/App")]))
    }

    /// A view's body can run once for each of its hosting views in one reload.
    @Test func aLineComesOnceWhereItFirstCameWithItsCount() {
        let text = (1...3).map { _ in "body\n2026-12-03 17:44:37.99+0400 App[1:2] [list] drawn\n" }.joined() + "done\n"
        #expect(ConsoleLog.clean(text) == ["body (×3)", "[list] drawn (×3)", "done"])
    }

    /// Swift writes a fatal error to standard error, and its `Logger` copy too.
    @Test func theLoggerCopyOfTheLineBeforeIsLeftOut() {
        let text = """
            Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
            2026-12-03 17:45:30.017840+0400 Showcase[15600:21956903] Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range

            """
        #expect(ConsoleLog.clean(text) == ["Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range"])
        // A device's console can give the copy first.
        let copyFirst = text.split(separator: "\n").reversed().joined(separator: "\n")
        #expect(ConsoleLog.clean(copyFirst) == ["Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range"])
    }

    @Test func eachLineIsShownOnceAndALineInProgressWaits() throws {
        let log = try console("first\nsecond\nhalf")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(log.unread() == ConsoleLog.Lines(lines: ["first", "second"], skipped: 0))
        #expect(log.unread() == nil)
        try append(" done\nthird\n", to: log)
        #expect(log.unread() == ConsoleLog.Lines(lines: ["half done", "third"], skipped: 0))
    }

    @Test func aShorterLogIsANewLaunchsLog() throws {
        let log = try console("an old line that is long\n")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = log.unread()
        try "new\n".write(to: log.workspace.consoleLog, atomically: true, encoding: .utf8)
        #expect(log.unread()?.lines == ["new"])
    }

    @Test func aResultShowsTheNewestLines() throws {
        let log = try console((1...5).map { "line \($0)\n" }.joined())
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(log.unread(limit: 2) == ConsoleLog.Lines(lines: ["line 4", "line 5"], skipped: 3))
    }

    @Test func aCrashHasTheSignalTheFramesAndSwiftsMessage() {
        let text = """
            saving
            Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
            2026-12-03 17:45:30.017840+0400 Showcase[15600:21956903] Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
            [swapify] crash: SIGTRAP
            [swapify] frame 0x00000001c16950f0 0x00000001c1593000 $ss17_assertionFailure /usr/lib/swift/libswiftCore.dylib
            [swapify] frame 0x000000010f3512ac 0x000000010f350000 $s8Showcase12TaskListViewV4bodyQrvg /Users/me/My App/.swapify/patches/3-9E5F2141/patch.dylib
            [swapify] frame 0x0000000102e70e74

            """
        let crash = ConsoleLog.crash(in: text)
        #expect(crash?.signal == "SIGTRAP")
        #expect(crash?.message == "Fatal error: Index out of range")
        #expect(crash?.frames == [
            ConsoleLog.Frame(address: 0x1c16950f0, base: 0x1c1593000, symbol: "$ss17_assertionFailure", image: "/usr/lib/swift/libswiftCore.dylib"),
            ConsoleLog.Frame(address: 0x10f3512ac, base: 0x10f350000, symbol: "$s8Showcase12TaskListViewV4bodyQrvg",
                             image: "/Users/me/My App/.swapify/patches/3-9E5F2141/patch.dylib"),
            ConsoleLog.Frame(address: 0x102e70e74, base: nil, symbol: nil, image: nil),
        ])
    }

    /// A trap in the app's own code: Swift's message has the app's file and line.
    @Test func swiftsMessageAloneIsACrash() {
        let crash = ConsoleLog.crash(in: "Showcase/TaskListView.swift:12: Fatal error: Unexpectedly found nil while unwrapping an Optional value\n")
        #expect(crash == ConsoleLog.Crash(signal: nil, message: "Showcase/TaskListView.swift:12: Fatal error: Unexpectedly found nil while unwrapping an Optional value", frames: []))
    }

    @Test func anUncaughtExceptionIsTheMessage() {
        let text = "*** Terminating app due to uncaught exception 'NSRangeException', reason: 'index 4 beyond bounds'\n[swapify] crash: SIGABRT\n"
        #expect(ConsoleLog.crash(in: text)?.message == "*** Terminating app due to uncaught exception 'NSRangeException', reason: 'index 4 beyond bounds'")
    }

    @Test func aLogWithoutACrashHasNone() {
        #expect(ConsoleLog.crash(in: "[swapify] listening on 127.0.0.1:5\nsaved\n") == nil)
    }

    @Test func theReportSaysWhatCrashedAndHowToStartAgain() throws {
        let log = try console("saving\nShowcase/Store.swift:40: Fatal error: no store\n[swapify] crash: SIGTRAP\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(log.crashReport() == """
            The app crashed: Showcase/Store.swift:40: Fatal error: no store. Run `swapify run` to start it again.
            The app's last lines:
            saving
            Showcase/Store.swift:40: Fatal error: no store
            """)
    }

    @Test func imagesOfTheAppAreFoundOnTheMac() throws {
        let log = try console("")
        defer { try? FileManager.default.removeItem(at: root) }
        var session = Session()
        session.build.appPath = "/DerivedData/Build/Products/Debug-iphonesimulator/My App.app"
        let patches = log.workspace.patches
        // The simulator's copy of the app, and a patch that the app loaded from the Mac.
        #expect(log.macPath(of: "/Devices/D/data/Containers/Bundle/Application/A/My App.app/My App.debug.dylib", session: session)
                == "/DerivedData/Build/Products/Debug-iphonesimulator/My App.app/My App.debug.dylib")
        #expect(log.macPath(of: patches.path + "/3-9E5F2141/patch.dylib", session: session) == patches.path + "/3-9E5F2141/patch.dylib")
        // A patch that a device app keeps in its tmp/.
        try FileManager.default.createDirectory(at: patches.appendingPathComponent("4-12345678"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: patches.path + "/4-12345678/patch.dylib", contents: Data())
        #expect(log.macPath(of: "/private/var/mobile/Containers/Data/Application/B/tmp/4-12345678.dylib", session: session)
                == patches.path + "/4-12345678/patch.dylib")
        #expect(log.macPath(of: "/usr/lib/swift/libswiftCore.dylib", session: session) == nil)
    }

    @Test func aPatchesFunctionIsInTheFileThatDefinesIt() throws {
        let directory = root.appendingPathComponent("3-9E5F2141")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "define swiftcc void @\"$s3App5ModelV4saveyyF\"() {\n}\n".write(to: directory.appendingPathComponent("0-Model.swift.ll"), atomically: true, encoding: .utf8)
        try "define swiftcc void @\"$s3App4ViewV4bodyQrvg\"() {\n}\n".write(to: directory.appendingPathComponent("1-View.swift.slots.ll"), atomically: true, encoding: .utf8)
        let log = ConsoleLog(workspace: Workspace(root: root))
        let patch = directory.appendingPathComponent("patch.dylib").path
        #expect(log.patchFile(defining: "$s3App4ViewV4bodyQrvg", patch: patch) == "View.swift")
        #expect(log.patchFile(defining: "$s3App5ModelV4saveyyF", patch: patch) == "Model.swift")
        #expect(log.patchFile(defining: "$s3App5OtherV", patch: patch) == nil)
    }
}
