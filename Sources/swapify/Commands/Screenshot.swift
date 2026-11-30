import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Screenshot: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a screenshot and print its path.")

        @Flag(help: "Capture the whole screen of the simulator or iPhone, including the status bar and system alerts. A macOS app's capture is its window either way.")
        var full = false

        func run() throws {
            let name = "screenshot-\(Int(Date().timeIntervalSince1970))"
            print(try AppControl(workspace: try currentWorkspace()).screenshot(full: full, named: name))
        }
    }
}
