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
            if full, !session.builtForMac {
                guard let udid = session.udid else { throw ValidationError("No simulator yet. Run `swapify run`.") }
                try FileManager.default.createDirectory(at: workspace.screens, withIntermediateDirectories: true)
                let url = workspace.screens.appendingPathComponent(name + ".png")
                if let device = Agent(session: session).device {
                    try device.screenshot(to: url)
                } else {
                    try Simulator(deviceSet: session.deviceSet).screenshot(on: udid, to: url)
                }
                print(url.path)
            } else {
                print(try Agent(workspace: workspace).snapshot(to: workspace.screens.appendingPathComponent(name + ".png")))
            }
        }
    }
}
