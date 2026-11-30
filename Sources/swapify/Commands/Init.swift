import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Init: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set up swapify in this project: swapify.json, .gitignore, the Claude Code hook, skill, and MCP server.")

        @Option(help: "The .xcworkspace or .xcodeproj, if there are several.")
        var project: String?

        @Option(help: "The app scheme, if there are several.")
        var scheme: String?

        @Flag(help: "Skip the Claude Code hook, skill, and .mcp.json.")
        var noAgents = false

        func run() throws {
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            let setup = Setup(root: Workspace(root: root).root, command: swapifyCommand())
            let project = try setup.project(project)
            Terminal.progress("Reading schemes of \(project)…")
            let scheme = try setup.scheme(project: project, scheme)

            print(Terminal.bold("swapify init") + Terminal.dim("  \(project) · \(scheme)"))
            Terminal.display(try setup.writeConfiguration(Configuration(project: project, scheme: scheme)))
            if let change = try setup.ignoreStateDirectory() { Terminal.display(change, note: ".swapify/") }
            if !noAgents {
                Terminal.display(try setup.installClaudeHook(), note: "reload after every Swift edit")
                Terminal.display(try setup.installSkill(try Resources.skill()))
                Terminal.display(try setup.installMCPServer(), note: "MCP tools for any agent")
            }
            print("\nNext: " + Terminal.bold("swapify run"))
        }
    }
}
