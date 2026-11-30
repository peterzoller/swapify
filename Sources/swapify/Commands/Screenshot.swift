import ArgumentParser
import Foundation
import SwapifyCore

extension Swapify {
    struct Screenshot: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a screenshot and print its path.")

        @Flag(help: "Capture the whole screen of the simulator or iPhone, including the status bar and system alerts. A macOS app's capture is its window either way.")
        var full = false

        func run() throws {
            let workspace = try currentWorkspace()
            let session = workspace.loadSession()
            let name = "screenshot-\(Int(Date().timeIntervalSince1970))"
            let url = workspace.screens.appendingPathComponent(name + ".png")
            try FileManager.default.createDirectory(at: workspace.screens, withIntermediateDirectories: true)
            switch session.launch?.place {
            case .simulator(let udid, let deviceSet) where full:
                try Simulator(deviceSet: deviceSet).screenshot(on: udid, to: url)
                print(url.path)
            case .device where full:
                try Agent(launch: session.launch).device?.screenshot(to: url)
                print(url.path)
            case nil where full && session.build.platform != .mac:
                throw ValidationError("No simulator yet. Run `swapify run`.")
            default:
                print(try Agent(workspace: workspace).snapshot(to: url))
            }
        }
    }
}
