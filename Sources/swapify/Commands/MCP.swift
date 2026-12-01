import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct MCP: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "mcp", abstract: "Serve the swapify tools over MCP on stdin and stdout.")

        func run() throws {
            // Claude Code started with `--dangerously-load-development-channels server:swapify` takes point
            // requests from this server. Nothing else tells a server that it is a channel.
            let channel = Channel.requested(by: Channel.parentArguments())
            MCPServer(root: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
                      channel: channel).serve()
        }
    }
}
