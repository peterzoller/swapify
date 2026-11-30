import Foundation
import TickerKit

@MainActor
enum Report {
    /// A static with a constant initial value: reloaded code must count on in this one.
    static var ticks = 0

    static func line() -> String {
        ticks += 1
        return "tick \(Kit.label()) \(ticks)"
    }

    static func write() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-ticker.txt")
        try? (line() + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
