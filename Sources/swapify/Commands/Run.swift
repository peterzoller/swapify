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
            let launcher = Launcher(workspace: workspace)
            let configuration = try workspace.loadConfiguration()
            let target = device ? try Device.choose(Device.connected(), query: udid) : nil
            if let target, !target.developerMode { throw ValidationError(Launcher.developerModeOff(target)) }
            var build: BuildReport?
            let launch: LaunchReport
            if noBuild {
                Terminal.progress(target.map { "Installing and launching on \($0.name)…" } ?? "Launching…")
                launch = try launcher.launch(udid: device ? nil : udid, deviceSet: deviceSet, device: target, mac: mac)
            } else {
                Terminal.progress("Building \(configuration.scheme) (Debug, reloadable\(target.map { ", for \($0.name)" } ?? "")), then launching…")
                (build, launch) = try launcher.run(udid: device ? nil : udid, deviceSet: deviceSet, device: target, mac: mac)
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
                print(warmup.status == .live
                      ? Terminal.dim("  warm-up reload passed in \(warmup.timings.total) ms")
                      : "  " + Terminal.yellow("warm-up: ") + warmup.summary)
            }
            print(Terminal.dim("  console log: \(launch.console)"))
        }
    }
}
