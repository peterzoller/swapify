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
            let tapped: UIElement?
            do {
                tapped = try AppControl(workspace: workspace).tap(label)
            } catch let refused as TapRefused {
                throw ValidationError(refused.description)
            }
            print("\(Terminal.green("✓ tapped")) \(tapped?.label ?? label)")
            Thread.sleep(forTimeInterval: 0.3)  // what the tap makes the app write
            Terminal.display(ConsoleLog(workspace: workspace).unread())
        }
    }
}
