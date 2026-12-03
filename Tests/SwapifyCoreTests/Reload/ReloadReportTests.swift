import Foundation
import Testing
@testable import SwapifyCore

@Suite struct ReloadReportTests {
    @Test func liveSummaryNamesFileTimingAndScreen() {
        var report = ReloadReport(status: .live, files: ["/p/View.swift"])
        report.generation = 3
        report.timings.total = 512
        report.screenshot = "/s.png"
        report.visibleText = ["Today", "3 left"]
        #expect(report.summary == "swapify: View.swift is live in the running app (generation 3, 512 ms). Screenshot: /s.png. Visible text: Today | 3 left")
    }

    @Test func theAppsLogFollowsTheSummary() {
        var report = ReloadReport(status: .live, files: ["/p/View.swift"])
        report.timings.total = 512
        report.log = ConsoleLog.Lines(lines: ["body (×3)", "saved"], skipped: 0)
        #expect(report.summary.hasSuffix("(generation 0, 512 ms).\nThe app's log since the last result:\nbody (×3)\nsaved"))
        report.log?.skipped = 5
        #expect(report.summary.hasSuffix("(generation 0, 512 ms).\nThe app's log since the last result, the last 2 of 7 lines:\nbody (×3)\nsaved"))
        #expect(report.headline == "swapify: View.swift live in 512 ms")
    }

    @Test func aReloadThatChangesNothingOnScreenSaysSo() {
        var report = ReloadReport(status: .live, files: ["/p/Model.swift"])
        report.timings.total = 512
        report.screenChanged = false
        #expect(report.headline == "swapify: Model.swift live in 512 ms, the screen did not change")
        #expect(report.summary == "swapify: Model.swift is live in the running app (generation 0, 512 ms). The screen did not change: "
                + "what the edit changed is not on this screen, or shows only after an action.")
        report.screenChanged = true
        #expect(report.headline == "swapify: Model.swift live in 512 ms")
        #expect(!report.summary.contains("did not change"))
    }

    @Test func rebuildSummaryNamesTheTypeAndReason() {
        var report = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        report.changedType = "TaskItem"
        report.reason = "stored properties changed"
        #expect(report.summary.contains("The layout of TaskItem changed (stored properties changed)"))
        #expect(report.summary.contains("swapify run"))
    }

    @Test func deviceRebuildSummaryNamesTheDeviceCommand() {
        var report = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        report.rebuildCommand = "swapify run --device"
        #expect(report.summary.hasSuffix("Run `swapify run --device` to rebuild."))
    }

    @Test func headlineIsOneShortLine() {
        var live = ReloadReport(status: .live, files: ["/p/View.swift"])
        live.timings.total = 512
        #expect(live.headline == "swapify: View.swift live in 512 ms")

        var broken = ReloadReport(status: .compileError, files: ["/p/View.swift"])
        broken.errors = ["View.swift:3: error: cannot find 'x' in scope"]
        #expect(broken.headline == "swapify: View.swift does not compile, the app keeps the previous code")

        var rebuild = ReloadReport(status: .needsRebuild, files: ["/p/Model.swift"])
        rebuild.changedType = "TaskItem"
        #expect(rebuild.headline == "swapify: Model.swift needs a rebuild, the layout of TaskItem changed")
    }
}
