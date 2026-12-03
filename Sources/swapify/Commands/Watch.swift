import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Watch: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reload Swift files when they are saved, for example by Xcode. Runs until Ctrl-C.")

        @OptionGroup var output: OutputOptions

        func run() throws {
            let workspace = try currentWorkspace()
            let session = workspace.loadSession()
            guard session.launch != nil, !session.build.commands.isEmpty else {
                throw ValidationError("No app is running. Run `swapify run` first, with `--device` or `--mac` for an iPhone or a macOS app.")
            }
            var watcher = Watcher(files: Array(session.build.commands.keys) + Array(session.build.borrowed.keys),
                                  root: workspace.root.path)
            Terminal.progress("Watching \(watcher.files.count) Swift files. Ctrl-C stops.")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let written = { (try? FileManager.default.attributesOfItem(atPath: workspace.sessionFile.path))?[.modificationDate] as? Date }
            var sessionWritten = written()
            while true {
                let (files, deleted) = watcher.next()
                // A `swapify run` since the last look can have compiled files in other folders.
                if written() != sessionWritten {
                    sessionWritten = written()
                    let session = workspace.loadSession()
                    watcher.watch(Array(session.build.commands.keys) + Array(session.build.borrowed.keys))
                }
                for file in deleted {
                    Terminal.progress("\(URL(fileURLWithPath: file).lastPathComponent) was deleted. The app keeps its code until the next `\(workspace.loadSession().runCommand)`.")
                }
                guard !files.isEmpty else { continue }
                var report: ReloadReport
                do {
                    report = try Reloader(workspace: workspace).reload(files: files)
                } catch {
                    report = ReloadReport(status: .failed, files: files)
                    report.errors = ["\(error)"]
                }
                // JSON: one report per line.
                print(output.json ? String(decoding: try encoder.encode(report), as: UTF8.self)
                      : report.status == .live ? report.headline + (report.log.map { "\n" + $0.lines.map { "  " + $0 }.joined(separator: "\n") } ?? "")
                      : report.summary)
                fflush(stdout)
            }
        }
    }
}
