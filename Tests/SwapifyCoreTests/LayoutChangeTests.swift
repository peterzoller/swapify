import Foundation
import Testing
@testable import SwapifyCore

/// The iOS simulator SDK, which simulator patches compile against.
private let simulatorSDK: String? = {
    let result = try? Shell.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"])
    return result?.succeeded == true ? result?.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
}()

/// The layout guard on files compiled for the iOS simulator with the real toolchain: one
/// file as built, and the same file edited.
@Suite(.enabled(if: simulatorSDK != nil, "needs Xcode with the iOS simulator SDK"))
struct LayoutChangeTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-layout-\(UUID().uuidString)")

    func module(_ source: String, in folder: String) throws -> IRModule {
        let directory = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Types.swift").path
        try source.write(toFile: file, atomically: true, encoding: .utf8)
        let frontend = try Shell.run(["xcrun", "--find", "swift-frontend"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = [frontend, "-frontend", "-c", "-primary-file", file, "-module-name", "App",
                       "-target", "arm64-apple-ios27.0-simulator", "-sdk", simulatorSDK!,
                       "-enable-implicit-dynamic", "-Onone", "-parse-as-library"]
        let run = try Shell.run(FrontendCommand.patchIR(command, primary: file, output: file + ".ll"))
        try #require(run.succeeded, "\(run.output)")
        return IRModule(try String(contentsOfFile: file + ".ll", encoding: .utf8))
    }

    func change(from built: String, to edited: String) throws -> LayoutGuard.Change? {
        defer { try? FileManager.default.removeItem(at: root) }
        return LayoutGuard.change(from: try module(built, in: "built"), to: try module(edited, in: "edited"))
    }

    static let service = """
        class Service {
            func first() -> Int { 1 }
            func second() -> String { "two" }
        }

        """

    /// The number of vtable entries is the same, but old code calls `first` through the slot
    /// that now holds `second`.
    @Test func methodsInAnotherOrderAreRefused() throws {
        let edited = "class Service {\n    func second() -> String { \"two\" }\n    func first() -> Int { 1 }\n}\n"
        #expect(try change(from: Self.service, to: edited) == .init(type: "$s3App7ServiceCMn", reason: "methods added or removed"))
    }

    @Test func aMethodWithAnotherSignatureIsRefused() throws {
        let edited = Self.service.replacingOccurrences(of: "func first() -> Int { 1 }", with: "func first() -> Double { 1 }")
        #expect(try change(from: Self.service, to: edited)?.type == "$s3App7ServiceCMn")
    }

    @Test func aMethodBodyIsNotLayout() throws {
        let edited = Self.service.replacingOccurrences(of: "{ 1 }", with: "{ 2 }")
        #expect(try change(from: Self.service, to: edited) == nil)
    }

    /// Two types with one name, in different types around them.
    @Test func aPropertyOfAnotherTypeWithTheSameNameIsRefused() throws {
        let built = "enum A { struct State { var x = 1 } }\nenum B { struct State { var x = 1 } }\nstruct Holder { var state = A.State() }\n"
        let edited = built.replacingOccurrences(of: "var state = A.State()", with: "var state = B.State()")
        #expect(try change(from: built, to: edited) == .init(type: "$s3App6HolderVMn", reason: "property 'state' changed type"))
    }

    /// A subclass of a class of a library with library evolution, such as SwiftUI's hosting
    /// controller, has a relative pointer where other classes have a size.
    @Test func aSubclassOfAResilientClassPassesWhenOnlyABodyChanges() throws {
        let built = "import SwiftUI\n\nfinal class Host: UIHostingController<Text> {\n    override func viewDidLoad() {\n        super.viewDidLoad()\n        title = \"a\"\n    }\n}\n"
        #expect(try change(from: built, to: built.replacingOccurrences(of: "\"a\"", with: "\"b\"")) == nil)
    }
}
