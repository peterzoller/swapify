import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Run: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Build the app with reload support and launch it in the simulator, on an iPhone, or on this Mac.")

        @Flag(help: "Run on the connected iPhone instead of the simulator. No debugger is attached.")
        var device = false

        @Flag(help: "Build and run the macOS app instead of the iOS one.")
        var mac = false

        @Option(help: ArgumentHelp(
            "Simulator UDID. Default: the last run's simulator if it is booted, then a booted one, then the newest iPhone.",
            discussion: "With --device: the iPhone's name or UDID, when several are connected."))
        var udid: String?

        @Option(help: "A simctl device set, for simulators outside Simulator.app.")
        var deviceSet: String?

        @Flag(help: "Launch the last build again without building.")
        var noBuild = false

        @OptionGroup var output: OutputOptions

        func run() throws {
            let workspace = try currentWorkspace()
            let control = AppControl(workspace: workspace)
            let configuration = try workspace.loadConfiguration()
            let target = try control.target(device ? .device : mac ? .mac : .simulator, udid: udid, deviceSet: deviceSet)
            var phone: Device?
            if case .device(let chosen) = target { phone = chosen }
            var build: BuildReport?
            let launch: LaunchReport
            if noBuild {
                Terminal.progress(phone.map { "Installing and launching on \($0.name)…" } ?? "Launching…")
                launch = try control.launch(on: target)
            } else {
                Terminal.progress("Building \(configuration.scheme) (Debug, reloadable\(phone.map { ", for \($0.name)" } ?? "")), then launching…")
                (build, launch) = try control.run(on: target)
            }
            if output.json {
                struct RunReport: Encodable { var build: BuildReport?; var launch: LaunchReport }
                return try Terminal.json(RunReport(build: build, launch: launch))
            }
            if let build {
                print("\(Terminal.green("✓ built")) \(Terminal.bold(URL(fileURLWithPath: build.app).lastPathComponent))"
                      + Terminal.dim("  \(build.reloadableFiles) reloadable Swift files · \(build.ms / 1000) s"))
                BuildReport.notInTargetMessages(build.notInTarget).forEach { print("  " + Terminal.yellow($0)) }
            }
            let place = launch.device.map { "on \($0)" + (launch.traced == false ? ", no debugger" : "") }
                ?? (mac ? "on this Mac" : "simulator \(launch.udid)")
            print("\(Terminal.green("✓ running")) \(Terminal.bold(launch.bundleID))"
                  + Terminal.dim("  \(place) · agent port \(launch.port)"))
            if let warmup = launch.warmup {
                if launch.reapplied.isEmpty {
                    print(warmup.status == .live
                          ? Terminal.dim("  warm-up reload passed in \(warmup.timings.total) ms")
                          : "  " + Terminal.yellow("warm-up: ") + warmup.summary)
                } else {
                    let files = launch.reapplied.count == 1 ? "1 file" : "\(launch.reapplied.count) files"
                    print(warmup.status == .live
                          ? Terminal.dim("  reloaded the \(files) changed since the build in \(warmup.timings.total) ms")
                          : "  " + Terminal.yellow("The \(files) changed since the build did not reload, so the app runs the build's code: ")
                            + warmup.summary)
                }
            }
            print(Terminal.dim("  console log: \(launch.console)"))
        }
    }
}
