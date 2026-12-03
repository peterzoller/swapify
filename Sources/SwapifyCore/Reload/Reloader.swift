import Foundation

/// Recompiles edited files, loads them into the running app, refreshes SwiftUI
/// and reports what the screen shows. See docs/architecture.md.
public struct Reloader: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// Reloads `files`. The patch also compiles every other file changed since the
    /// build (see ChangedFiles.swift). Without `markChanged`, `files` do not join the
    /// changed set: the warm-up reload of an unchanged file.
    public func reload(files: [String], snapshot: Bool = true, markChanged: Bool = true) throws -> ReloadReport {
        // One reload at a time: a hook and `swapify watch` can both see the same save.
        try workspace.locked(timeout: 60) {
            var report = try reloadLocked(files: files, snapshot: snapshot, markChanged: markChanged)
            // The warm-up reload of a launch leaves the launch's lines to the first result.
            if markChanged { report.log = ConsoleLog(workspace: workspace).unread() }
            return report
        }
    }

    private func reloadLocked(files: [String], snapshot: Bool, markChanged: Bool) throws -> ReloadReport {
        let start = ContinuousClock.now
        var session = workspace.loadSession()
        let paths = files.map(workspace.sourcePath)
        var report = ReloadReport(status: .failed, files: paths)
        if session.runCommand != Session.Platform.simulator.runCommand { report.rebuildCommand = session.runCommand }
        // A run that built for one platform and failed to launch leaves the app of
        // the other platform in the session. Its build commands do not fit that app.
        guard session.build.platform == session.launch?.platform else {
            let built = session.build.platform ?? .simulator
            report.errors = ["The last build is for \(built.name), but it is not running. Run `\(built.runCommand)` again."]
            return report
        }
        var changed: ChangedSet
        do {
            changed = try ChangedSet(reloading: paths, session: session, workspace: workspace, markChanged: markChanged)
        } catch let problem as ChangedSet.Problem {
            report.errors = [problem.description]
            return report
        }
        session = changed.session
        let agent = Agent(workspace: workspace).keepingConnection()
        let before = snapshot ? ScreenBefore(launch: session.launch, file: workspace.screens.appendingPathComponent("reload-before.png")) : nil

        // dlopen returns the image it already loaded for a known path, so every
        // attempt, failed ones too, gets a new directory.
        workspace.prunePatches()
        let generation = (session.launch?.generation ?? 0) + 1
        let directory = workspace.patches.appendingPathComponent("\(generation)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Each file with its build command, as the only primary file, in parallel, to IR.
        let units: [PatchCompiler.Unit]
        let compiler = PatchCompiler(workspace: workspace)
        switch try changed.compile(in: directory, with: { sources, first in
            try compiler.compile(sources, session: session, directory: directory, startingAt: first)
        }) {
        case .failed(let errors, let files):
            report.compiled = files
            report.status = .compileError
            report.errors = errors
            return report
        case .compiled(let compiled):
            units = compiled
        }
        report.compiled = units.map(\.source.file)
        report.timings.compile = milliseconds(since: start)
        let (result, sideFields) = try load(units, session: session, agent: agent, directory: directory, report: report,
                                            generation: generation, before: before, start: start)
        if result.status == .live { try changed.loaded(sideFields: sideFields) }
        return result
    }

    /// Builds a library from compiled files (PatchBuilder) and loads it. Also returns
    /// whether the patch has side fields.
    private func load(_ units: [PatchCompiler.Unit], session: Session, agent: Agent, directory: URL, report: ReloadReport,
                      generation: Int, before: ScreenBefore?, start: ContinuousClock.Instant) throws -> (ReloadReport, sideFields: Bool) {
        var report = report
        // What the agent's layout guard refused, for the second library.
        var refusal: PatchBuilder.Refusal?
        while true {
            switch try PatchBuilder(workspace: workspace).build(units, session: session, directory: directory, after: refusal) {
            case .refused(let refused):
                report.refuse(refused)
                return (report, false)
            case .failed(let errors, let after):
                if let after { report.refuse(after) }
                report.status = .failed
                report.errors = errors
                return (report, false)
            case .built(let patch):
                report.timings.compile += patch.compileMs
                report.timings.link += patch.linkMs
                report.status = .failed  // until the agent loads it
                report.changedType = nil
                report.changedKind = nil
                report.reason = nil
                report.errors = []
                report.sideFields = patch.sideFields
                var applied = try apply(patch.dylib, agent: agent, report: report, generation: generation, before: before,
                                        start: start, sideTypes: patch.sideTypes ?? [])
                if applied.status != .live { applied.sideFields = nil }  // another type changed too, such as a struct
                // The agent's guard refused a class that the Mac's could not check: a file
                // with no copy from the build. The builder gets one more try, with the refusal.
                guard refusal == nil, patch.sideTypes == nil, applied.status == .needsRebuild, applied.changedKind == "class" else {
                    return (applied, patch.sideTypes != nil)
                }
                refusal = PatchBuilder.Refusal(type: applied.changedType, kind: applied.changedKind, reason: applied.reason,
                                               errors: applied.errors)
                report = applied
            }
        }
    }

    /// The error lines of failed compiles, without repeats, or their whole output.
    static func compileErrors(_ outputs: [String]) -> [String] {
        var seen = Set<String>()
        let errors = outputs.flatMap { $0.split(separator: "\n").filter { $0.contains("error:") }.map(String.init) }
            .filter { seen.insert($0).inserted }
        return errors.isEmpty ? outputs : errors
    }

    /// Loads the patch at `dylib`, refreshes the screen, and reads it: whether it differs
    /// from the screen `before`, if there is one, and otherwise nothing.
    /// With `sideTypes`, the agent's layout guard skips those classes: SideFields kept their objects valid.
    private func apply(_ dylib: URL, agent: Agent, report: ReloadReport, generation: Int, before: ScreenBefore?,
                       start: ContinuousClock.Instant, sideTypes: [String] = []) throws -> ReloadReport {
        var report = report, generation = generation
        let digest = before?.digest
        let load = try agent.load(dylib, sideTypes: sideTypes)
        report.timings.transfer = load.transferMs
        switch load.answer {
        case .refused(let error):
            report.errors = [error]
            return report
        case .needsRebuild(let type, let reason, let error):
            report.refuse(PatchBuilder.Refusal(symbol: type, reason: reason, errors: [error]))
            return report
        case .loaded(let loaded, let ms):
            generation = loaded ?? generation
            report.timings.patch = ms
        }
        var session = workspace.loadSession()
        session.launch?.generation = generation
        try workspace.save(session)
        report.generation = generation

        let refresh = try agent.refresh()
        report.timings.refresh = refresh.ms
        report.status = .live
        if let error = refresh.error { report.errors = [error] }

        if before != nil {
            report.screenshot = try? agent.snapshot(to: workspace.screens.appendingPathComponent("reload-\(generation).png"))
            report.visibleText = try? agent.visibleText()
            if let digest, let after = report.screenshot.flatMap(ScreenBefore.digest(ofFile:)) { report.screenChanged = after != digest }
        }
        report.timings.total = milliseconds(since: start)
        return report
    }
}

private extension ReloadReport {
    /// The report of an edit that needs a rebuild.
    mutating func refuse(_ refusal: PatchBuilder.Refusal) {
        status = .needsRebuild
        changedType = refusal.type
        changedKind = refusal.kind
        reason = refusal.reason
        errors = refusal.errors
    }
}
