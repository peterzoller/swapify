import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Doctor: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Check Xcode, the project, the build, the simulator or iPhone, and the running app. It changes nothing.")

        @OptionGroup var output: OutputOptions

        func run() throws {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            let checks = SwapifyCore.Doctor(workspace: Workspace.find(from: cwd)).run()
            if output.json { return try Terminal.json(checks) }
            checks.forEach(Terminal.display)
            if checks.contains(where: { $0.status == .failure }) { throw ExitCode.failure }
        }
    }
}
