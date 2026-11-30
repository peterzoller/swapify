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
        try workspace.locked(timeout: 60) { try reloadLocked(files: files, snapshot: snapshot, markChanged: markChanged) }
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
        // Files the build did not compile and no reload has compiled yet. They join the
        // saved session when their own compile passes (see `Session.forgetting`).
        let candidates = paths.filter { session.build.commands[$0] == nil && session.build.borrowed[$0] == nil }
        if let problem = session.recordReload(of: paths, root: workspace.root.path, markChanged: markChanged) {
            report.errors = [problem]
            return report
        }
        try workspace.save(session.forgetting(candidates))
        let agent = Agent(workspace: workspace).keepingConnection()

        // dlopen returns the image it already loaded for a known path, so every
        // attempt, failed ones too, gets a new directory.
        workspace.prunePatches()
        let generation = (session.launch?.generation ?? 0) + 1
        let directory = workspace.patches.appendingPathComponent("\(generation)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Each file with its build command, as the only primary file, in parallel, to IR.
        let units: [PatchCompiler.Unit], links: [FileLinks]
        switch try compile(paths, session: session, directory: directory) {
        case .failed(let errors, let files):
            report.compiled = files
            report.status = .compileError
            report.errors = errors
            try workspace.save(session.forgetting(Self.failingByThemselves(candidates, errors: errors)))
            return report
        case .compiled(let compiled, let compiledLinks):
            (units, links) = (compiled, compiledLinks)
        }
        report.compiled = units.map(\.source.file)
        try workspace.save(session)
        report.timings.compile = milliseconds(since: start)
        let (result, sideFields) = try load(units, session: session, agent: agent, directory: directory, report: report,
                                            generation: generation, snapshot: snapshot, start: start)
        if result.status == .live {
            // What each file of the patch is linked to, for the next patch. Files of a patch
            // with side fields get none, so they are in every later patch: code in any file
            // can reach such a class's fields, and the rewrite must see it.
            for (unit, links) in zip(units, links) { try workspace.saveLinks(sideFields ? nil : links, of: unit.source.file) }
        }
        return result
    }

    /// Builds a library from compiled files (PatchBuilder) and loads it. Also returns
    /// whether the patch has side fields.
    private func load(_ units: [PatchCompiler.Unit], session: Session, agent: Agent, directory: URL, report: ReloadReport,
                      generation: Int, snapshot: Bool, start: ContinuousClock.Instant) throws -> (ReloadReport, sideFields: Bool) {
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
                var applied = try apply(patch.dylib, agent: agent, report: report, generation: generation, snapshot: snapshot,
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

    enum Compiled {
        /// The files of the patch, and the links of each.
        case compiled([PatchCompiler.Unit], [FileLinks])
        /// The compiler's error lines, and the files that were compiled.
        case failed([String], files: [String])
    }

    /// Compiles `paths`, and then, in rounds, the other changed files that the patch
    /// needs: those linked to a file of the patch (FileLinks), and those with no links,
    /// which a file gets when its patch is loaded. A file of the patch with types that
    /// are new since the build, and a text that no loaded patch has, needs all of them.
    private func compile(_ paths: [String], session: Session, directory: URL) throws -> Compiled {
        let pool = Set(session.filesToCompile(for: paths))
        var units: [PatchCompiler.Unit] = [], links: [FileLinks] = []
        var everything = false
        var next = Array(Set(paths)).sorted()
        while !next.isEmpty {
            let sources = try patchSources(next, session: session, directory: directory, startingAt: units.count)
            switch try PatchCompiler(workspace: workspace).compile(sources, session: session, directory: directory, startingAt: units.count) {
            case .failed(let errors): return .failed(errors, files: units.map(\.source.file) + next)
            case .compiled(let compiled):
                for unit in compiled {
                    let fresh = FileLinks(unit)
                    if fresh.definesNewTypes, workspace.currentLinks(of: unit.source.file) == nil { everything = true }
                    links.append(fresh)
                }
                units += compiled
            }
            next = FileLinks.needed(from: pool.subtracting(units.map(\.source.file)), compiled: links, everything: everything,
                                    known: workspace.currentLinks)
        }
        return .compiled(units, links)
    }

    /// The compiles of `files` for a patch: each with the command that compiles it and
    /// the new files of its module as inputs. `index` numbers the first one's file list.
    func patchSources(_ files: [String], session: Session, directory: URL, startingAt index: Int = 0) throws -> [PatchSource] {
        try files.enumerated().map { offset, file in
            guard let (command, inputs) = session.patchCommand(for: file) else {
                throw SwapifyError("\(file) has no compile command. Run `\(session.runCommand)`.")
            }
            let list = directory.appendingPathComponent("\(index + offset).SwiftFileList")
            return PatchSource(file: file, command: try command.adding(inputs, list: list),
                               isNew: session.build.commands[file] == nil)
        }
    }

    /// The files of `candidates` that have an error of their own in `errors`. A new file
    /// that fails only for an error in another file is a file of the app all the same.
    static func failingByThemselves(_ candidates: [String], errors: [String]) -> [String] {
        candidates.filter { file in errors.contains { $0.hasPrefix(file + ":") } }
    }

    /// The error lines of failed compiles, without repeats, or their whole output.
    static func compileErrors(_ outputs: [String]) -> [String] {
        var seen = Set<String>()
        let errors = outputs.flatMap { $0.split(separator: "\n").filter { $0.contains("error:") }.map(String.init) }
            .filter { seen.insert($0).inserted }
        return errors.isEmpty ? outputs : errors
    }

    /// Loads the patch at `dylib`, refreshes the screen, and reads it.
    /// With `sideTypes`, the agent's layout guard skips those classes: SideFields kept their objects valid.
    private func apply(_ dylib: URL, agent: Agent, report: ReloadReport, generation: Int, snapshot: Bool,
                       start: ContinuousClock.Instant, sideTypes: [String] = []) throws -> ReloadReport {
        var report = report, generation = generation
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

        if snapshot {
            report.screenshot = try? agent.snapshot(to: workspace.screens.appendingPathComponent("reload-\(generation).png"))
            report.visibleText = try? agent.visibleText()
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
