import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct UI: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ui", abstract: "List the visible accessibility elements, top to bottom.")

        @OptionGroup var output: OutputOptions

        func run() throws {
            let workspace = try currentWorkspace()
            let elements = try Agent(workspace: workspace).send("ui", as: AgentUI.self).elements ?? []
            if output.json { return try Terminal.json(elements) }
            elements.forEach { print(MCPServer.describe($0)) }
        }
    }
}
