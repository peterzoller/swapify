import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Reload: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Patch edited Swift files into the running app.")

        @Argument(help: "The edited Swift files.")
        var files: [String]

        @Flag(help: "Skip the screenshot and visible text.")
        var noSnapshot = false

        @OptionGroup var output: OutputOptions

        func run() throws {
            let report = try Reloader(workspace: try currentWorkspace()).reload(files: files, snapshot: !noSnapshot)
            if output.json { try Terminal.json(report) } else { Terminal.display(report) }
            if report.status != .live { throw ExitCode.failure }
        }
    }
}
