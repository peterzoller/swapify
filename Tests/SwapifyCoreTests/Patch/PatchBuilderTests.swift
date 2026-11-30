import Foundation
import Testing
@testable import SwapifyCore

private func sdk(_ name: String) -> String? {
    let result = try? Shell.run(["xcrun", "--sdk", name, "--show-sdk-path"])
    return result?.succeeded == true ? result?.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
}

/// The iOS SDK, which a device patch compiles against, and the simulator's.
private let iOSSDK = sdk("iphoneos")
private let simulatorSDK = sdk("iphonesimulator")

/// A project of one module with the real toolchain, for the whole pipeline from edited
/// files to a library: the compile to IR, the guard, the rewrite, the link. No app is
/// needed, and for a device no phone: its library is signed ad hoc on the Mac.
private struct Project {
    let workspace = Workspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)"))
    var view: String { workspace.root.path + "/App/View.swift" }
    var card: String { workspace.root.path + "/App/Card.swift" }

    func remove() { try? FileManager.default.removeItem(at: workspace.root) }

    /// A session whose build compiled `View.swift` with `text`, with its copy for the
    /// guard, and whose app runs in `place`.
    func session(in place: Session.Launch.Place,
                 view text: String = "struct Model { var count = 1 }\nfunc render() -> String { \"\\(Model().count)\" }\n") throws -> Session {
        try FileManager.default.createDirectory(atPath: workspace.root.path + "/App", withIntermediateDirectories: true)
        try text.write(toFile: view, atomically: true, encoding: .utf8)
        let frontend = try Shell.run(["xcrun", "--find", "swift-frontend"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        var session = Session()
        session.launch = Session.Launch(place: place, port: 1)
        let device = session.launch?.platform == .device
        session.build.platform = session.launch?.platform
        session.build.commands[view] = [frontend, "-frontend", "-c", "-primary-file", view, "-module-name", "App",
                                        "-target", device ? "arm64-apple-ios27.0" : "arm64-apple-ios27.0-simulator",
                                        "-sdk", (device ? iOSSDK : simulatorSDK)!, "-enable-implicit-dynamic", "-Onone"]
        try FileManager.default.createDirectory(at: workspace.stateDirectory, withIntermediateDirectories: true)
        try "0x00001000  _$s3App6renderSSyF\n".write(to: workspace.exports, atomically: true, encoding: .utf8)
        let copy = BuiltFiles(workspace: workspace).copy(of: view)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: view, toPath: copy.path)
        return session
    }

    /// The patch of a reload of `files`: compiled, then built. `refusal` is the agent's.
    func reload(_ files: [String], _ session: inout Session, after refusal: PatchBuilder.Refusal? = nil) throws -> PatchBuilder.Outcome {
        #expect(session.recordReload(of: files, root: workspace.root.path) == nil)
        let directory = workspace.patches.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sources = try Reloader(workspace: workspace).patchSources(session.filesToCompile(for: files), session: session, directory: directory)
        guard case .compiled(let units) = try PatchCompiler(workspace: workspace).compile(sources, session: session, directory: directory) else {
            throw SwapifyError("the files do not compile")
        }
        return try PatchBuilder(workspace: workspace).build(units, session: session, directory: directory, after: refusal)
    }
}

/// A patch for the simulator or macOS, which jumps to the app's code: metadata slots,
/// and side storage for a class that gets a stored property.
@Suite(.enabled(if: simulatorSDK != nil, "needs Xcode with the iOS simulator SDK"))
struct JumpPatchTests {
    private let project = Project()
    private let simulator = Session.Launch.Place.simulator(udid: "S", deviceSet: nil)

    @Test func anEditOfABodyBuildsALibrary() throws {
        defer { project.remove() }
        var session = try project.session(in: simulator)
        try "struct Model { var count = 1 }\nfunc render() -> String { \"count \\(Model().count)\" }\n"
            .write(toFile: project.view, atomically: true, encoding: .utf8)
        guard case .built(let patch) = try project.reload([project.view], &session) else {
            Issue.record("the edit did not build")
            return
        }
        #expect(patch.dylib.lastPathComponent == "patch.dylib" && patch.sideTypes == nil && patch.sideFields == nil)
        #expect(try Shell.run(["xcrun", "nm", "-U", "-j", patch.dylib.path]).output.contains("_$s3App6renderSSyF"))
    }

    @Test func aStructThatChangesItsLayoutIsRefusedWithItsName() throws {
        defer { project.remove() }
        var session = try project.session(in: simulator)
        try "struct Model { var count = 1; var total = 2 }\nfunc render() -> String { \"\\(Model().count)\" }\n"
            .write(toFile: project.view, atomically: true, encoding: .utf8)
        guard case .refused(let refusal) = try project.reload([project.view], &session) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refusal == PatchBuilder.Refusal(type: "Model", kind: "struct", reason: "stored properties changed", errors: ["layout changed"]))
    }

    /// The objects of the class keep their layout: the new property lives beside them.
    @Test func aClassThatGetsAStoredPropertyBuildsWithSideFields() throws {
        defer { project.remove() }
        let before = "final class Counter { var count = 1 }\nlet shared = Counter()\nfunc render() -> String { \"\\(shared.count)\" }\n"
        var session = try project.session(in: simulator, view: before)
        try "final class Counter { var count = 1; var total = 2 }\nlet shared = Counter()\nfunc render() -> String { \"\\(shared.count) \\(shared.total)\" }\n"
            .write(toFile: project.view, atomically: true, encoding: .utf8)
        guard case .built(let patch) = try project.reload([project.view], &session) else {
            Issue.record("the class did not build with side fields")
            return
        }
        #expect(patch.dylib.lastPathComponent == "side.dylib")
        #expect(patch.sideTypes == ["$s3App7CounterCMn"])
        #expect(patch.sideFields == ["Counter.total"])
    }
}

/// A patch for a device, compiled for iOS: guarded, bound, linked, and signed.
@Suite(.enabled(if: iOSSDK != nil, "needs Xcode with the iOS SDK"))
struct DevicePatchTests {
    private let project = Project()
    private var workspace: Workspace { project.workspace }
    private var view: String { project.view }
    private var card: String { project.card }

    private func setUp() throws -> Session {
        try project.session(in: .device(.init(udid: "U", name: "Phone", signingIdentity: "-")))
    }

    private func reload(_ files: [String], _ session: inout Session) throws -> PatchBuilder.Outcome {
        try project.reload(files, &session)
    }

    /// A device patch has no side storage: what the agent refused stays refused.
    @Test func theAgentsRefusalStays() throws {
        defer { project.remove() }
        var session = try setUp()
        let refusal = PatchBuilder.Refusal(type: "Counter", kind: "class", reason: "stored properties changed", errors: ["layout changed"])
        guard case .refused(let same) = try project.reload([view], &session, after: refusal) else {
            Issue.record("expected the refusal")
            return
        }
        #expect(same == refusal)
    }

    @Test func aNewFileHasNoGuardAndItsTypeMayChangeLayout() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()

        try "struct Card { var title = \"Run\" }\n".write(toFile: card, atomically: true, encoding: .utf8)
        guard case .built = try reload([card], &session) else {
            Issue.record("the new file did not build")
            return
        }

        // The new type gains a stored property, and the existing file starts to use it.
        try "struct Card { var title = \"Run\"; var detail = \"5 km\" }\n".write(toFile: card, atomically: true, encoding: .utf8)
        try "struct Model { var count = 1 }\nfunc render() -> String { \"\\(Model().count) \\(Card().detail)\" }\n"
            .write(toFile: view, atomically: true, encoding: .utf8)
        guard case .built(let patch) = try reload([view], &session) else {
            Issue.record("the changed files did not build")
            return
        }
        // The patch defines the new copy of Card, which View.swift's code uses.
        let symbols = try Shell.run(["xcrun", "nm", "-U", patch.dylib.path]).output
        #expect(symbols.contains("_$s3App4CardV6detailSSvg"))
    }

    /// The new file's module never names the view's metadata, only the existing
    /// file's module does. The patch must still define it.
    @Test func anExistingFileCanUseANewFilesView() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()

        let chip = workspace.root.path + "/App/Chip.swift"
        try "import SwiftUI\nstruct Chip: View {\n    var body: some View { Text(\"Run\") }\n}\n"
            .write(toFile: chip, atomically: true, encoding: .utf8)
        guard case .built = try reload([chip], &session) else {
            Issue.record("the new file did not build")
            return
        }
        try ("import SwiftUI\nstruct Model { var count = 1 }\nfunc render() -> String { \"\\(Model().count)\" }\n"
            + "func screen() -> some View { VStack { Chip() } }\n")
            .write(toFile: view, atomically: true, encoding: .utf8)
        guard case .built(let patch) = try reload([view], &session) else {
            Issue.record("the changed files did not build")
            return
        }
        let defined = try Shell.run(["xcrun", "nm", "-U", "-j", patch.dylib.path]).output.split(separator: "\n")
        let undefined = try Shell.run(["xcrun", "nm", "-u", "-j", patch.dylib.path]).output.split(separator: "\n")
        #expect(defined.contains("_$s3App4ChipVN"))
        #expect(!undefined.contains { $0.hasPrefix("_$s3App4Chip") })
    }

    @Test func anAppTypeStillRefusesALayoutChange() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()
        try "struct Model { var count = 1; var total = 2 }\nfunc render() -> String { \"\\(Model().count)\" }\n"
            .write(toFile: view, atomically: true, encoding: .utf8)
        guard case .refused(let refusal) = try reload([view], &session) else {
            Issue.record("expected a layout change")
            return
        }
        #expect(refusal == PatchBuilder.Refusal(type: "Model", kind: "struct", reason: "stored properties changed", errors: ["layout changed"]))
    }

    /// A type moves to a new file and gains a stored property there. The file it was built
    /// in is in the patch, so the guard still compares the two.
    @Test func aTypeThatMovedToANewFileIsStillGuarded() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()
        try "func render() -> String { \"\\(Model().count)\" }\n".write(toFile: view, atomically: true, encoding: .utf8)
        let model = workspace.root.path + "/App/Model.swift"
        try "struct Model { var count = 1; var total = 2 }\n".write(toFile: model, atomically: true, encoding: .utf8)
        guard case .refused(let refusal) = try reload([view, model], &session) else {
            Issue.record("expected a layout change")
            return
        }
        #expect(refusal.type == "Model" && refusal.reason == "stored properties changed")
    }

    /// Only the new file is reloaded, so the file the type was built in is not in the patch.
    @Test func aTypeOfTheAppInAFileThatIsNotItsOwnIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()
        try "0x00001000  _$s3App6renderSSyF\n0x00002000  _$s3App5ModelVMn\n".write(to: workspace.exports, atomically: true, encoding: .utf8)
        try "func render() -> String { \"\\(Model().count)\" }\n".write(toFile: view, atomically: true, encoding: .utf8)
        let model = workspace.root.path + "/App/Model.swift"
        try "struct Model { var count = 1; var total = 2 }\n".write(toFile: model, atomically: true, encoding: .utf8)
        // The view's file is written but not reloaded: the session does not know it changed.
        guard case .refused(let refusal) = try reload([model], &session) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refusal.type == "Model" && refusal.reason == "it moved from a file that is not in this reload")
    }

    /// A device app has no guard of its own, so a file with no copy from the build is not loaded.
    @Test func aFileWithNoCopyFromTheBuildIsNotLoaded() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()
        try FileManager.default.removeItem(at: workspace.originals)
        guard case .refused(let refusal) = try reload([view], &session) else {
            Issue.record("expected the file to be refused")
            return
        }
        #expect(refusal.type == nil && refusal.reason?.hasPrefix("The layout of View.swift cannot be checked") == true)
        #expect(refusal.errors == [refusal.reason ?? ""])
    }

    /// The file as built compiles against the module as built: an edit elsewhere, such as a
    /// type that moved to a new file, does not stop the guard.
    @Test func theBuiltFileCompilesWhateverChangedSince() throws {
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var session = try setUp()
        // `Model` moves to a new file, and View.swift gets a second type with a new field.
        let model = workspace.root.path + "/App/Model.swift"
        try "struct Model { var count = 1 }\n".write(toFile: model, atomically: true, encoding: .utf8)
        try "struct Header { var title = \"a\" }\nfunc render() -> String { \"\\(Model().count)\" }\n".write(toFile: view, atomically: true, encoding: .utf8)
        guard case .built = try reload([view, model], &session) else {
            Issue.record("a moved type with the same layout builds")
            return
        }
    }
}
