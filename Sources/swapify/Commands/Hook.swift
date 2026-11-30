import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Hook: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Claude Code PostToolUse hook: reload the edited Swift file.", shouldDisplay: false)

        func run() throws {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let event = try? JSONSerialization.jsonObject(with: input) as? [String: Any]
            let toolInput = event?["tool_input"] as? [String: Any]
            guard let file = toolInput?["file_path"] as? String, file.hasSuffix(".swift"),
                  let workspace = Workspace.find(from: URL(fileURLWithPath: file)) else { return }
            let session = workspace.loadSession()
            guard session.port != 0 else { return }  // never launched: stay quiet

            let message: String
            let headline: String
            do {
                let report = try Reloader(workspace: workspace).reload(files: [file])
                message = report.summary
                headline = report.status == .failed ? report.summary : report.headline
            } catch {
                message = "swapify: \(URL(fileURLWithPath: file).lastPathComponent) was not reloaded: \(error)"
                headline = message
            }
            // additionalContext goes to the model; systemMessage is the line the person sees.
            let reply: [String: Any] = [
                "systemMessage": headline,
                "hookSpecificOutput": ["hookEventName": "PostToolUse", "additionalContext": message],
            ]
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
