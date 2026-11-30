import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct MCP: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "mcp", abstract: "Serve the swapify tools over MCP on stdin and stdout.")

        func run() throws {
            MCPServer(root: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)).serve()
        }
    }
}
