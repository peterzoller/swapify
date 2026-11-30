import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Listen: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take requests from the running app: point at an element, say what should change, and a coding agent changes it.",
            discussion: """
                While this runs, the app shows a hand button. Tap it, tap what should change, and say or type how. \
                The agent edits the code in this project, and each edit reloads into the app. Runs until Ctrl-C.
                """)

        @Option(help: "The agent for each request: claude, or a command that takes the prompt as its last argument, such as \"codex exec -s workspace-write\".")
        var agent = "claude"

        @OptionGroup var output: OutputOptions

        func run() throws {
            let workspace = try currentWorkspace()
            let command = agent == "claude" ? Listener.claude : Shell.split(agent)
            guard let program = command.first,
                  program.hasPrefix("/") || (try? Shell.run(["/usr/bin/which", program]))?.succeeded == true
            else {
                throw ValidationError("\(command.first ?? agent) is not on PATH. Install it, or name another agent with --agent.")
            }
            let json = output.json
            if !json { Terminal.progress("Listening. In the app, tap the hand button, then what should change. Ctrl-C stops.") }
            Listener(workspace: workspace, command: command).run { event in
                if json {
                    Self.printJSON(event)
                } else {
                    Self.print(event)
                }
                fflush(stdout)
            }
        }

        static func print(_ event: Listener.Event) {
            switch event {
            case .listening:
                Swift.print(Terminal.dim("The app answers: its hand button shows."))
            case .waiting(let reason):
                Swift.print(Terminal.yellow("Waiting for the app: ") + reason)
            case .request(let request, _):
                let element = request.element.map { "  " + Terminal.dim(MCPServer.describe($0)) } ?? ""
                Swift.print("\(Terminal.bold("→")) \"\(request.text)\"" + element)
            case .step(let step):
                Swift.print(Terminal.dim("  " + step))
            case .finished(let ok, let summary, let seconds):
                Swift.print((ok ? Terminal.green("✓") : Terminal.red("✕")) + Terminal.dim(" \(seconds) s ") + summary)
            }
        }

        /// One JSON object per line.
        static func printJSON(_ event: Listener.Event) {
            var object: [String: Any]
            switch event {
            case .listening: object = ["event": "listening"]
            case .waiting(let reason): object = ["event": "waiting", "reason": reason]
            case .request(let request, let screenshot):
                object = ["event": "request", "id": request.id, "text": request.text, "classes": request.classes]
                if let element = request.element, let data = try? JSONEncoder().encode(element) {
                    object["element"] = try? JSONSerialization.jsonObject(with: data)
                }
                if let screenshot { object["screenshot"] = screenshot }
            case .step(let step): object = ["event": "step", "step": step]
            case .finished(let ok, let summary, let seconds):
                object = ["event": "finished", "ok": ok, "summary": summary, "seconds": seconds]
            }
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) {
                Swift.print(String(decoding: data, as: UTF8.self))
            }
        }
    }
}
