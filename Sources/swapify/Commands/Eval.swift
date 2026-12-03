import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Eval: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run Swift code inside the running app, and print its value.",
            discussion: """
                The code compiles as a file of the app's module, so it can use the module's internal types \
                and functions, and it runs once on the main thread, without a debugger. An expression prints \
                its value. Statements end with `return` to give one.
                """)

        @Argument(help: "Swift code: an expression, or statements. `-` reads it from standard input.")
        var code: String

        @Option(name: .customLong("in"), help: "A Swift file of the app's build: the code runs in its module, such as a package's.")
        var file: String?

        @OptionGroup var output: OutputOptions

        func run() throws {
            let text = code == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : code
            let report = try Evaluator(workspace: try currentWorkspace()).evaluate(text, in: file)
            if output.json { try Terminal.json(report) } else { Terminal.display(report) }
            if report.status != .ran { throw ExitCode.failure }
        }
    }
}
