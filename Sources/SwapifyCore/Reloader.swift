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
        guard session.builtFor == session.runningOn else {
            let built = session.builtFor ?? .simulator
            report.errors = ["The last build is for \(built.name), but it is not running. Run `\(built.runCommand)` again."]
            return report
        }
        // Files the build did not compile and no reload has compiled yet. They join the
        // saved session when their own compile passes (see `Session.forgetting`).
        let candidates = paths.filter { session.commands[$0] == nil && session.borrowed[$0] == nil }
        if let problem = session.recordReload(of: paths, root: workspace.root.path, markChanged: markChanged) {
            report.errors = [problem]
            return report
        }
        try workspace.save(session.forgetting(candidates))
        let agent = Agent(workspace: workspace).keepingConnection()

        // dlopen returns the image it already loaded for a known path, so every
        // attempt, failed ones too, gets a new directory.
        workspace.prunePatches()
        let generation = session.generation + 1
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

    /// Guards, links and loads compiled files. Also returns whether the patch has side fields.
    private func load(_ units: [PatchCompiler.Unit], session: Session, agent: Agent, directory: URL, report: ReloadReport,
                      generation: Int, snapshot: Bool, start: ContinuousClock.Instant) throws -> (ReloadReport, sideFields: Bool) {
        var report = report
        if session.runningOn == .device {
            return (try reloadOnDevice(units, session: session, agent: agent, directory: directory, report: report,
                                       snapshot: snapshot, start: start), false)
        }

        // The layout guard, before anything is linked or loaded: a patch that the app must
        // not run never gets into it. A class's change goes to side storage if it can.
        if let change = PatchCompiler.layoutChange(in: units) {
            report.status = .needsRebuild
            report.changedType = Self.demangle(change.type)
            report.changedKind = Self.kind(change.type)
            report.reason = change.reason
            report.errors = ["layout changed"]
            guard report.changedKind == "class" else { return (report, false) }
            return (try reloadWithSideFields(units, session: session, agent: agent, directory: directory, refused: report,
                                             generation: generation, snapshot: snapshot, start: start), true)
        }

        // To objects: the IR gets metadata slots (MetadataSlots), and clang compiles it.
        let objects = try Shell.parallelMap(units) { unit in
            try MetadataSlots.rewrite(unit.ir).write(toFile: unit.stem + ".slots.ll", atomically: false, encoding: .utf8)
            return try Shell.run(FrontendCommand.compileIR(unit.source.command, ir: unit.stem + ".slots.ll", output: unit.stem + ".o"))
        }
        if let failure = objects.first(where: { !$0.succeeded }) {
            report.errors = ["Compiling the patch failed:", failure.output]
            return (report, false)
        }
        report.timings.compile = milliseconds(since: start)

        let dylib = directory.appendingPathComponent("patch.dylib").path
        let link = try Shell.run(FrontendCommand.link(units[0].source.command, objects: units.map { $0.stem + ".o" }, output: dylib))
        guard link.succeeded else {
            report.errors = ["Linking the patch failed:", link.output]
            return (report, false)
        }
        report.timings.link = milliseconds(since: start) - report.timings.compile
        let applied = try apply(dylib, agent: agent, report: report, generation: generation, snapshot: snapshot, start: start)
        // The agent's guard refused what this one could not check: a file with no copy from the build.
        guard applied.status == .needsRebuild, applied.changedKind == "class" else { return (applied, false) }
        return (try reloadWithSideFields(units, session: session, agent: agent, directory: directory, refused: applied,
                                         generation: generation, snapshot: snapshot, start: start), true)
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

    /// A patch that changes the layout of a class, built with the new stored properties of
    /// classes in side storage (SideFields). Returns `refused` unchanged, or with a more
    /// precise reason, when the side route cannot keep objects valid either.
    private func reloadWithSideFields(_ units: [PatchCompiler.Unit], session: Session, agent: Agent, directory: URL,
                                      refused: ReloadReport, generation: Int, snapshot: Bool,
                                      start: ContinuousClock.Instant) throws -> ReloadReport {
        var report = refused
        let sideStart = ContinuousClock.now
        // The edit's SIL names the class and member of each vtable call.
        let compiled = try Shell.parallelMap(units) { unit in
            try Shell.run(FrontendCommand.patchSIL(unit.source.command, primary: unit.source.file, output: unit.stem + ".sil")).succeeded
        }
        guard compiled.allSatisfy({ $0 }) else { return refused }
        let files = try units.map { unit in
            SideFields.File(original: unit.original, ir: unit.ir, sil: try String(contentsOfFile: unit.stem + ".sil", encoding: .utf8))
        }

        switch SideFields.rewrite(files) {
        case .refused(let type, let reason):
            if !type.isEmpty {  // a class the side route could not take: its reason is the precise one
                report.changedType = Self.demangle(type)
                report.changedKind = Self.kind(type)
                report.reason = reason
            }
            return report
        case .rewritten(let texts, let types, let fields):
            // The classes, then the class of each field: `$s…C.name`.
            let names = Self.demangle(types + fields.map { $0[..<$0.lastIndex(of: ".")!] + "Mn" })
            let classes = names.prefix(types.count).map { $0.split(separator: ".").last.map(String.init) ?? $0 }
            if let name = SideFields.subclassElsewhere(of: classes, sources: Array(session.commands.keys),
                                                       patched: Set(units.map(\.source.file))) {
                report.changedType = name
                report.reason = "a class in another file subclasses \(name)"
                return report
            }
            let objects = try Shell.parallelMap(Array(zip(texts, units))) { text, unit in
                try MetadataSlots.rewrite(text).write(toFile: unit.stem + ".side.ll", atomically: false, encoding: .utf8)
                return try Shell.run(FrontendCommand.compileIR(unit.source.command, ir: unit.stem + ".side.ll", output: unit.stem + ".side.o"))
            }
            if let failure = objects.first(where: { !$0.succeeded }) {
                report.status = .failed
                report.errors = ["Compiling the side-field patch failed:", failure.output]
                return report
            }
            report.timings.compile += milliseconds(since: sideStart)
            // Another path than a patch that was loaded and refused: dlopen knows that one.
            let dylib = directory.appendingPathComponent("side.dylib").path
            let link = try Shell.run(FrontendCommand.link(units[0].source.command, objects: units.map { $0.stem + ".side.o" }, output: dylib))
            guard link.succeeded else {
                report.status = .failed
                report.errors = ["Linking the side-field patch failed:", link.output]
                return report
            }
            report.timings.link = milliseconds(since: start) - report.timings.compile
            report.status = .failed  // until the agent loads it
            report.changedType = nil
            report.changedKind = nil
            report.reason = nil
            report.errors = []
            report.sideFields = fields.isEmpty ? nil : zip(fields, names.dropFirst(types.count)).map { key, name in
                name + key[key.lastIndex(of: ".")!...]
            }
            var applied = try apply(dylib, agent: agent, report: report, generation: generation, snapshot: snapshot,
                                    start: start, sideTypes: types)
            if applied.status != .live { applied.sideFields = nil }  // another type changed too, such as a struct
            return applied
        }
    }

    /// The compiles of `files` for a patch: each with the command that compiles it and
    /// the new files of its module as inputs. `index` numbers the first one's file list.
    func patchSources(_ files: [String], session: Session, directory: URL, startingAt index: Int = 0) throws -> [PatchSource] {
        try files.enumerated().map { offset, file in
            guard let (command, inputs) = session.patchCommand(for: file) else {
                throw SwapifyError("\(file) has no compile command. Run `\(session.runCommand)`.")
            }
            let list = directory.appendingPathComponent("\(index + offset).SwiftFileList")
            return PatchSource(file: file, command: try FrontendCommand.adding(inputs, to: command, list: list),
                               isNew: session.commands[file] == nil)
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

    /// A device patch: guarded, built and signed on the Mac (DevicePatches), then sent to
    /// the app, which cannot read the Mac's files.
    private func reloadOnDevice(_ units: [PatchCompiler.Unit], session: Session, agent: Agent, directory: URL,
                                report: ReloadReport, snapshot: Bool, start: ContinuousClock.Instant) throws -> ReloadReport {
        var report = report
        switch try DevicePatches(workspace: workspace).build(units, session: session, directory: directory) {
        case .compileError(let errors):
            report.status = .compileError
            report.errors = errors
            return report
        case .layoutChanged(let type, let reason):
            report.status = .needsRebuild
            report.changedType = Self.demangle(type)
            report.changedKind = Self.kind(type)
            report.reason = reason
            report.errors = ["layout changed"]
            return report
        case .unchecked(let reason):
            report.status = .needsRebuild
            report.reason = reason
            report.errors = [reason]
            return report
        case .built(let dylib, let compile, let link):
            report.timings.compile += compile
            report.timings.link = link
            let sent = ContinuousClock.now
            let bytes = try Data(contentsOf: dylib)
            let put = try agent.send("put \(directory.lastPathComponent).dylib \(bytes.count)", payload: bytes, as: AgentPut.self)
            guard put.ok, let path = put.path else {
                report.errors = [put.error ?? "The app did not take the patch."]
                return report
            }
            report.timings.transfer = milliseconds(since: sent)
            return try apply(path, agent: agent, report: report, generation: session.generation + 1,
                             snapshot: snapshot, start: start)
        }
    }

    /// Loads the patch at `dylib` (a path the app can read), refreshes SwiftUI, and
    /// reads the screen.
    /// With `sideTypes`, the agent's layout guard skips those classes: SideFields kept their objects valid.
    private func apply(_ dylib: String, agent: Agent, report: ReloadReport, generation: Int, snapshot: Bool,
                       start: ContinuousClock.Instant, sideTypes: [String] = []) throws -> ReloadReport {
        var report = report
        var session = workspace.loadSession()
        let command = sideTypes.isEmpty ? "load \(dylib)" : "load-side \(sideTypes.joined(separator: ",")) \(dylib)"
        let load = try agent.send(command, as: AgentLoad.self)
        guard load.ok else {
            if load.needsRebuild == true {
                report.status = .needsRebuild
                report.changedType = load.type.map(Self.demangle)
                report.changedKind = load.type.flatMap(Self.kind)
                report.reason = load.reason
            }
            report.errors = [load.error ?? "The agent rejected the patch."]
            return report
        }
        session.generation = load.generation ?? generation
        try workspace.save(session)
        report.generation = session.generation
        report.timings.patch = Int((load.dlopenMs ?? 0) + (load.patchMs ?? 0))

        let refresh = try agent.send("refresh", as: AgentRefresh.self)
        report.timings.refresh = Int(refresh.ms ?? 0)
        report.status = .live
        if !refresh.ok { report.errors = [refresh.error ?? "SwiftUI refresh failed."] }

        if snapshot {
            report.screenshot = try? capture(agent, name: "reload-\(session.generation)")
            report.visibleText = try? visibleText(agent)
        }
        report.timings.total = milliseconds(since: start)
        return report
    }

    /// Renders the app into a PNG inside the agent and returns its path. A device app
    /// sends the PNG back, and the CLI writes it.
    public func capture(_ agent: Agent, name: String) throws -> String {
        try FileManager.default.createDirectory(at: workspace.screens, withIntermediateDirectories: true)
        let path = workspace.screens.appendingPathComponent(name + ".png").path
        if agent.device != nil {
            let reply = try agent.send("snapshot", as: AgentSnapshot.self)
            guard reply.ok, let png = reply.png.flatMap({ Data(base64Encoded: $0) }) else {
                throw SwapifyError(reply.error.map { $0 == "no visible window" ? "The app is not on screen." : $0 }
                                   ?? "Snapshot failed")
            }
            try png.write(to: URL(fileURLWithPath: path))
            return path
        }
        let reply = try agent.send("snapshot \(path)", as: AgentSnapshot.self)
        guard reply.ok, let written = reply.path else { throw SwapifyError(reply.error ?? "Snapshot failed") }
        return written
    }

    /// Accessibility labels on screen, top to bottom, without repeats.
    public func visibleText(_ agent: Agent) throws -> [String] {
        var seen = Set<String>()
        return (try agent.send("ui", as: AgentUI.self).elements ?? [])
            .map(\.label).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The kind of a nominal type descriptor symbol, `$s…CMn`: "class", "struct" or "enum".
    static func kind(_ symbol: String) -> String? {
        symbol.hasSuffix("CMn") ? "class" : symbol.hasSuffix("VMn") ? "struct" : symbol.hasSuffix("OMn") ? "enum" : nil
    }

    static func demangle(_ symbol: String) -> String { demangle([symbol])[0] }

    /// The names of `symbols`, with one run of the demangler for all of them: it prints
    /// one line for each.
    static func demangle(_ symbols: [String]) -> [String] {
        guard !symbols.isEmpty else { return [] }
        let output = (try? Shell.run(["xcrun", "swift-demangle", "--simplified", "--compact"] + symbols).output) ?? ""
        let names = output.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "nominal type descriptor for ", with: "")
        }
        return symbols.enumerated().map { index, symbol in index < names.count && !names[index].isEmpty ? names[index] : symbol }
    }
}
