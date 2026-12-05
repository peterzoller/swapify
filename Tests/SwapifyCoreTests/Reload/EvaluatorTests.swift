import Foundation
import Testing
@testable import SwapifyCore

@Suite struct EvaluatorTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")

    @Test func importsAreLinesThatImport() {
        #expect(EvalSource.isImport("import SwiftUI"))
        #expect(EvalSource.isImport("@preconcurrency import Combine"))
        #expect(EvalSource.isImport("@_spi(Internal) import TaskUI"))
        #expect(EvalSource.isImport("import struct TaskUI.CountBadge"))
        #expect(!EvalSource.isImport("let important = 1"))
        #expect(!EvalSource.isImport("// import nothing"))
        #expect(EvalSource.imports(of: "import SwiftUI\nimport TaskUI\n\nstruct A {}\n") == ["import SwiftUI", "import TaskUI"])
    }

    /// Xcode's generated asset symbols import AppKit only where it can be imported. The import
    /// without its condition does not compile for iOS.
    @Test func importsKeepTheConditionsAroundThem() {
        let generated = """
            import Foundation
            #if canImport(AppKit)
            import AppKit
            #endif
            #if canImport(UIKit)
            import UIKit
            #endif

            #if DEBUG
            let debug = true
            #endif
            """
        #expect(EvalSource.imports(of: generated) == [
            "import Foundation", "#if canImport(AppKit)", "import AppKit", "#endif", "#if canImport(UIKit)", "import UIKit", "#endif",
        ])
        let nested = "#if os(iOS)\n#if DEBUG\nimport DebugUI\n#endif\nimport UIKit\n#elseif os(macOS)\nimport AppKit\n#else\nlet none = 0\n#endif"
        #expect(EvalSource.imports(of: nested) == [
            "#if os(iOS)", "#if DEBUG", "import DebugUI", "#endif", "import UIKit", "#elseif os(macOS)", "import AppKit", "#else", "#endif",
        ])
    }

    @Test func eachLineOfAConditionStaysInTheFile() {
        let source = EvalSource(code: "1", imports: ["#if canImport(AppKit)", "import AppKit", "#endif",
                                                    "#if canImport(UIKit)", "import UIKit", "#endif", "import UIKit"], id: "1")
        let lines = source.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(Array(lines[1...9]) == ["import Foundation", "#if canImport(AppKit)", "import AppKit", "#endif",
                                       "#if canImport(UIKit)", "import UIKit", "#endif", "import UIKit", ""])
    }

    /// The code's own imports go above its function, and its lines keep their numbers.
    @Test func theCodeSitsInAFunctionWithTheImportsAbove() {
        let source = EvalSource(code: "import TaskUI\nmodel.items.count", imports: ["import SwiftUI", "import TaskUI"], id: "1a2b3c4d")
        let lines = source.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(Array(lines[1...4]) == ["import Foundation", "import SwiftUI", "import TaskUI", ""])
        #expect(lines[source.firstLine - 2] == "@MainActor private func swapifyEval_1a2b3c4d() throws -> Any {")
        #expect(lines[source.firstLine - 1] == "" && lines[source.firstLine] == "model.items.count" && lines[source.firstLine + 1] == "}")
        #expect(source.text.contains("@_cdecl(\"swapify_eval_1a2b3c4d\")"))
        #expect(source.text.contains("private func instances<T: AnyObject>(of type: T.Type) -> [T]"))
        #expect(EvalSource.entry("1a2b3c4d") == "swapify_eval_1a2b3c4d")
    }

    @Test func statementsWithoutAReturnGetOne() {
        var source = EvalSource(code: "model.items.removeAll()\nprint(model.items)", imports: [], id: "1")
        #expect(!source.text.contains("return ()"))
        source.returnsNothing = true
        #expect(source.text.contains("print(model.items)\nreturn ()\n}"))
    }

    @Test func anErrorInTheCodeHasItsPlaceInTheCode() {
        let source = EvalSource(code: "let a = 1\nmissing + a", imports: [], id: "1")
        let file = "/p/.swapify/patches/2-eval-1/swapify-eval.swift"
        let line = source.firstLine + 1
        #expect(source.placed([
            "\(file):\(line):1: error: cannot find 'missing' in scope",
            "\(file):\(source.firstLine + 9):5: error: something in the entry",
            "/p/App/Other.swift:3:1: error: expected '}'",
        ], file: file) == [
            "eval:2:1: error: cannot find 'missing' in scope",
            "error: something in the entry",
            "/p/App/Other.swift:3:1: error: expected '}'",
        ])
    }

    @Test func theCodeRunsInTheAppsModuleUnlessAFileIsGiven() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("My App.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "My App"], format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Info.plist"))
        #expect(Evaluator.appModule(app.path) == "My_App")

        var session = Session()
        session.build.appPath = app.path
        session.build.commands["/p/Packages/UI/Badge.swift"] = ["swift-frontend", "-module-name", "UI"]
        session.build.commands["/p/App/Zoo.swift"] = ["swift-frontend", "-module-name", "My_App"]
        session.build.commands["/p/App/Home.swift"] = ["swift-frontend", "-module-name", "My_App"]
        #expect(try Evaluator.anchor(nil, session: session) == "/p/App/Home.swift")
        // A file that the build generated sorts first here, and is not taken.
        session.build.commands["/d/App.build/DerivedSources/GeneratedAssetSymbols.swift"] = ["swift-frontend", "-module-name", "My_App"]
        #expect(try Evaluator.anchor(nil, session: session) == "/p/App/Home.swift")
        #expect(try Evaluator.anchor("/p/Packages/UI/Badge.swift", session: session) == "/p/Packages/UI/Badge.swift")
        #expect(throws: SwapifyError.self) { try Evaluator.anchor("/p/App/Tests.swift", session: session) }
    }

    @Test func theSummarySaysWhatTheCodeGave() {
        var report = EvalReport(status: .ran)
        report.ms = 800
        report.value = "- 3"
        #expect(report.summary == "swapify: the code ran in the app (800 ms) and returned:\n- 3")
        report.value = ""
        report.screenChanged = true
        report.screenshot = "/s.png"
        report.visibleText = ["4 open", "Added"]
        report.log = ConsoleLog.Lines(lines: ["left: 3"], skipped: 0)
        #expect(report.summary == "swapify: the code ran in the app (800 ms).\nThe screen changed. Screenshot: /s.png. "
                + "Visible text: 4 open | Added\nThe app's log since the last result:\nleft: 3")

        var threw = EvalReport(status: .threw)
        threw.value = "notFound"
        #expect(threw.summary == "swapify: the code threw: notFound")
        var crashed = EvalReport(status: .crashed)
        crashed.value = ""
        crashed.errors = ["The app crashed: Fatal error: Division by zero, in Week.average.getter, Week.swift:58."]
        #expect(crashed.summary == "swapify: the code ran in the app. The app crashed: Fatal error: Division by zero, "
                + "in Week.average.getter, Week.swift:58.")
        var broken = EvalReport(status: .compileError)
        broken.errors = ["eval:1:1: error: cannot find 'x' in scope"]
        #expect(broken.summary == "swapify: the code does not compile, so nothing ran.\neval:1:1: error: cannot find 'x' in scope")
    }

    @Test func theAgentRunsTheEntryAndSaysWhatItGave() throws {
        let agent = try FakeAgent(token: "t", replies: ["call": #"{"ok":true,"value":"- 3\n","threw":false,"ms":2.5}"#])
        let result = try Agent(port: agent.port, token: "t").call("swapify_eval_1")
        #expect(result.value == "- 3\n" && !result.threw && result.ms == 2)
        #expect(agent.lines() == ["auth t", "call swapify_eval_1"])
    }

    @Test func anOlderAgentAsksForANewLaunch() throws {
        let agent = try FakeAgent(token: "t", replies: ["call": #"{"ok":false,"error":"unknown command: call swapify_eval_1"}"#])
        let error = #expect(throws: SwapifyError.self) { try Agent(port: agent.port, token: "t").call("swapify_eval_1") }
        #expect(error?.description == "The app's agent is older than this swapify. Run `swapify run` again.")
    }
}
