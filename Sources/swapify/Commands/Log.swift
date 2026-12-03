import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Log: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print what the app wrote since the last result: its print, Logger and NSLog lines.")

        func run() throws {
            let workspace = try currentWorkspace()
            guard let log = ConsoleLog(workspace: workspace).unread(limit: 200) else {
                return Terminal.progress("The app wrote nothing since the last result.")
            }
            if log.skipped > 0 { Terminal.progress("\(log.skipped) earlier lines are in \(workspace.consoleLog.path)") }
            log.lines.forEach { print($0) }
        }
    }
}
