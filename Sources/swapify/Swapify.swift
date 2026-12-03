import ArgumentParser
import Foundation
import SwapifyCore

@main
struct Swapify: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "swapify",
        abstract: "Agentic hot reload for iOS and macOS apps: patch Swift edits into the running app, in the simulator, on an iPhone or on the Mac.",
        discussion: """
            Start with `swapify init` in your project directory, then `swapify run`. \
            After that, `swapify reload <File.swift>` makes an edit live in about a second.
            """,
        version: SwapifyInfo.version,
        subcommands: [Init.self, Run.self, Reload.self, Watch.self, Listen.self, UI.self, Tap.self, Screenshot.self, Eval.self, Log.self,
                      Doctor.self, MCP.self, Hook.self]
    )
}

struct OutputOptions: ParsableArguments {
    @Flag(help: "Print JSON instead of text.")
    var json = false
}

/// The project for commands that need one: the nearest `swapify.json` at or
/// above the current directory.
func currentWorkspace() throws -> Workspace {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    guard let workspace = Workspace.find(from: cwd) else {
        throw ValidationError("No swapify.json here or above. Run `swapify init` in your project directory.")
    }
    return workspace
}

/// The path that runs this binary, for agent configuration files.
func swapifyCommand() -> String {
    let invoked = CommandLine.arguments[0]
    if invoked.contains("/") {
        return URL(fileURLWithPath: invoked, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .standardizedFileURL.path
    }
    for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
        let candidate = "\(directory)/\(invoked)"
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return invoked
}
