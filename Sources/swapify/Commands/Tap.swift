import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Tap: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Activate the visible element with this accessibility label or identifier.")

        @Argument(help: "Accessibility label or identifier.")
        var label: String

        func run() throws {
            let workspace = try currentWorkspace()
            let tap = try Agent(workspace: workspace).send("tap \(label)", as: AgentTap.self)
            guard tap.ok else { throw ValidationError(tap.error ?? "The element did not respond to activation.") }
            print("\(Terminal.green("✓ tapped")) \(tap.element?.label ?? label)")
        }
    }
}
