import Foundation

/// `swapify eval`: Swift code that runs once inside the running app, without a debugger.
/// The code compiles as a new file of the app's module, so it reaches the module's
/// internal types and functions. Its patch loads like a reload's, and the agent calls it
/// on the main thread. The result is the code's value, what the app logged meanwhile,
/// and the screen if the code changed it.
public struct Evaluator: Sendable {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// Runs `code` in the module of `file`, or in the app's module. `code` is an
    /// expression, whose value comes back, or statements, which end with `return` to give
    /// a value.
    public func evaluate(_ code: String, in file: String? = nil) throws -> EvalReport {
        // A reload and an eval patch the same app: one at a time.
        try workspace.locked(timeout: 60) {
            var report = try evaluateLocked(code, in: file)
            report.log = ConsoleLog(workspace: workspace).unread()
            return report
        }
    }

    private func evaluateLocked(_ code: String, in file: String?) throws -> EvalReport {
        let start = ContinuousClock.now
        var session = workspace.loadSession()
        var report = EvalReport(status: .failed)
        guard let launch = session.launch, session.build.platform == launch.platform else {
            report.errors = ["The app is not running with swapify. Run `\(session.runCommand)`."]
            return report
        }
        let anchor = try Self.anchor(file.map(workspace.sourcePath), session: session)
        let generation = launch.generation + 1
        let id = UUID().uuidString.prefix(8).lowercased()
        workspace.prunePatches()
        let directory = workspace.patches.appendingPathComponent("\(generation)-eval-\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("swapify-eval.swift").path
        let before = ScreenBefore(launch: launch, file: workspace.screens.appendingPathComponent("reload-before.png"))

        // An expression gives its value. Statements without a `return` compile once more,
        // with one at their end that gives nothing.
        var source = EvalSource(code: code, imports: EvalSource.imports(of: (try? String(contentsOfFile: anchor, encoding: .utf8)) ?? ""), id: id)
        var units: [PatchCompiler.Unit] = []
        var changed: ChangedSet
        while true {
            try source.text.write(toFile: path, atomically: true, encoding: .utf8)
            changed = ChangedSet(evaluating: path, with: anchor, session: session, workspace: workspace)
            let compiler = PatchCompiler(workspace: workspace), patchSession = changed.session
            switch try changed.compile(in: directory, with: { sources, first in
                try compiler.compile(sources, session: patchSession, directory: directory, startingAt: first)
            }) {
            case .compiled(let compiled):
                units = compiled
            case .failed(let errors, _):
                if !source.returnsNothing, errors.contains(where: { $0.hasPrefix(path + ":") && $0.contains("missing return in global function") }) {
                    source.returnsNothing = true
                    continue
                }
                report.status = .compileError
                report.errors = source.placed(errors, file: path)
                return report
            }
            break
        }

        let built = try PatchBuilder(workspace: workspace).build(units, session: changed.session, directory: directory)
        guard case .built(let patch) = built else {
            if case .failed(let errors, _) = built { report.errors = errors }
            if case .refused(let refusal) = built {
                report.errors = ["A changed file that the code needs changed the layout of \(refusal.type ?? "a type") since it was "
                                 + "loaded. Run `\(session.runCommand)`."]
            }
            return report
        }
        let agent = Agent(workspace: workspace).keepingConnection()
        let digest = before.digest  // the screen before the patch, which loads now
        switch try agent.load(patch.dylib, sideTypes: patch.sideTypes ?? []).answer {
        case .refused(let error), .needsRebuild(_, _, let error):
            report.errors = [error]
            return report
        case .loaded(let loaded, _):
            session = workspace.loadSession()
            session.launch?.generation = loaded ?? generation
            try workspace.save(session)
        }

        let result = try agent.call(EvalSource.entry(id))
        report.status = result.threw ? .threw : .ran
        report.value = result.value.hasSuffix("\n") ? String(result.value.dropLast()) : result.value
        report.ms = milliseconds(since: start)
        // What the code changed shows after SwiftUI's next update, and an app that crashes
        // on the new state crashes then.
        do {
            // The patch also brought changed files that the code needs, or that every patch
            // has, up to date: their views redraw, as after a reload.
            if units.count > 1 { _ = try agent.refresh() }
            Thread.sleep(forTimeInterval: 0.2)
            guard let digest else { _ = try agent.ping(); return report }
            let screenshot = try agent.snapshot(to: workspace.screens.appendingPathComponent("reload-eval-\(generation).png"))
            report.screenChanged = ScreenBefore.digest(ofFile: screenshot) != digest
            if report.screenChanged == true {
                report.screenshot = screenshot
                report.visibleText = try agent.visibleText()
            }
        } catch {
            report.status = .crashed
            report.errors = ["\(error)"]
        }
        return report
    }

    /// The file whose command the code compiles with: `file`, which must be a file of the
    /// app's build, or else the first file of the app's own module that the build did not
    /// generate. A generated file, such as Xcode's asset symbols, lacks the imports of the
    /// module's own files.
    static func anchor(_ file: String?, session: Session) throws -> String {
        let commands = session.build.commands
        if let file {
            guard commands[file] != nil || session.build.borrowed[file] != nil else {
                throw SwapifyError("\((file as NSString).lastPathComponent) is not a file of the running app's build.")
            }
            return file
        }
        let module = session.build.appPath.flatMap(appModule)
        let own = commands.keys.filter { commands[$0]?.moduleName == module }
        guard let first = own.filter({ !isGenerated($0) }).min() ?? own.min() ?? commands.keys.min() else {
            throw SwapifyError("No file of the app is built yet. Run `\(session.runCommand)`.")
        }
        return first
    }

    /// Xcode writes the sources it generates, such as `GeneratedAssetSymbols.swift`, to a
    /// target's `DerivedSources` folder.
    static func isGenerated(_ file: String) -> Bool {
        file.contains("/DerivedSources/")
    }

    /// The Swift module of the app at `path`, named after its executable.
    static func appModule(_ path: String) -> String? {
        let app = URL(fileURLWithPath: path)
        let plist = ["Info.plist", "Contents/Info.plist"].lazy.compactMap { name in
            (try? Data(contentsOf: app.appendingPathComponent(name)))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        }.first
        let executable = plist?["CFBundleExecutable"] as? String ?? app.deletingPathExtension().lastPathComponent
        return Xcode.moduleName(ofExecutable: executable)
    }
}

/// The file an eval's code compiles in: the imports of the module's file and of the
/// code, and the code in a function that returns its value. A C entry of a name used once
/// runs the function on the main thread and returns its value as text. The code can call
/// `instances(of: T.self)` for the live objects of a class, such as a model that only a
/// SwiftUI view's state holds.
struct EvalSource {
    var code: String
    /// The `import` lines of the file whose command the code borrows.
    var imports: [String]
    var id: String
    /// The code is statements without a `return`: the function gets one at its end.
    var returnsNothing = false

    /// The C name of the entry for `id`.
    static func entry(_ id: String) -> String { "swapify_eval_\(id)" }

    /// The `import` lines of a Swift file, as they are, inside the conditions that enclose
    /// them: `#if canImport(AppKit)` and `import AppKit` and `#endif`. A condition that
    /// encloses no import is left out.
    static func imports(of text: String) -> [String] {
        var groups: [[String]] = [[]]  // the open conditions, outermost first, with their lines so far
        for line in text.split(separator: "\n").map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if opensCondition(trimmed) {
                groups.append([line])
            } else if continuesCondition(trimmed), groups.count > 1 {
                groups[groups.count - 1].append(line)
            } else if closesCondition(trimmed), groups.count > 1 {
                let group = groups.removeLast() + [line]
                if group.contains(where: isImport) { groups[groups.count - 1] += group }
            } else if isImport(line) {
                groups[groups.count - 1].append(line)
            }
        }
        return groups[0]
    }

    static func opensCondition(_ line: String) -> Bool { line.hasPrefix("#if ") || line.hasPrefix("#if(") }
    static func continuesCondition(_ line: String) -> Bool { line.hasPrefix("#elseif") || line == "#else" || line.hasPrefix("#else ") }
    static func closesCondition(_ line: String) -> Bool { line.hasPrefix("#endif") }

    static func isImport(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).firstMatch(of: #/^(@\w+(\([^)]*\))?\s+)*import\s+\S/#) != nil
    }

    private var head: [String] {
        let lines = ["import Foundation"] + imports + code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter(Self.isImport)
        // An import that a condition encloses stays where it is, and so does each line of the condition.
        var seen = Set<String>(), depth = 0
        let kept = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            if Self.opensCondition(line) { depth += 1 } else if Self.closesCondition(line) { depth -= 1 }
            return depth > 0 || Self.closesCondition(line) || seen.insert(line).inserted
        }
        return ["// swapify eval: code that runs once in the app. It is not a file of the project."]
            + kept + ["", "@MainActor private func swapifyEval_\(id)() throws -> Any {"]
    }

    /// The line of the file where the code starts, from 1.
    var firstLine: Int { head.count + 1 }

    var text: String {
        // The code's own imports move above, and leave empty lines: its lines keep their numbers.
        let body = code.split(separator: "\n", omittingEmptySubsequences: false).map { Self.isImport(String($0)) ? "" : String($0) }
        return (head + body + (returnsNothing ? ["return ()"] : []) + ["}", "", """
            @_cdecl("\(Self.entry(id))")
            public func swapifyEvalEntry_\(id)(_ threw: UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<CChar>? {
                let (text, failed) = MainActor.assumeIsolated { () -> (String, Bool) in
                    do {
                        let value = try swapifyEval_\(id)()
                        if value is Void { return ("", false) }
                        var text = ""
                        dump(value, to: &text, maxDepth: 4, maxItems: 200)
                        return (text, false)
                    } catch {
                        return (String(describing: error), true)
                    }
                }
                threw.pointee = failed ? 1 : 0
                return strdup(text)
            }

            /// The objects of class `type` that are alive in the app now, found in its heap by the agent.
            private func instances<T: AnyObject>(of type: T.Type) -> [T] {
                typealias Find = @convention(c) (AnyClass, UnsafeMutablePointer<UnsafeRawPointer?>, Int32) -> Int32
                guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swapify_instances") else { return [] }
                var found = [UnsafeRawPointer?](repeating: nil, count: 100)
                let count = unsafeBitCast(symbol, to: Find.self)(type, &found, 100)
                return found.prefix(Int(count)).compactMap { $0.map { Unmanaged<T>.fromOpaque($0).takeUnretainedValue() } }
            }
            """]).joined(separator: "\n") + "\n"
    }

    /// The compiler's lines, with the place in the eval file as the place in the code,
    /// `eval:2:5: error: …`. A line about the function around the code loses its place.
    func placed(_ errors: [String], file: String) -> [String] {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).count
        return errors.map { error in
            guard error.hasPrefix(file + ":") else { return error }
            let rest = error.dropFirst(file.count + 1)
            let parts = rest.split(separator: ":", maxSplits: 2)
            guard parts.count == 3, let line = Int(parts[0]), Int(parts[1]) != nil else { return String(rest) }
            let inCode = line - firstLine + 1
            return (1...lines).contains(inCode) ? "eval:\(inCode):\(parts[1]):\(parts[2])" : String(parts[2]).trimmingCharacters(in: .whitespaces)
        }
    }
}

/// The result of one eval, for people (`summary`) and programs (JSON).
public struct EvalReport: Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// The code ran. `value` is what it returned, empty for nothing.
        case ran
        /// The code threw. `value` is the error.
        case threw
        /// The code ran, and then the app crashed, or stopped answering: `errors` says how.
        case crashed
        /// The code does not compile. Nothing ran.
        case compileError
        /// The code did not run: the patch did not build or load.
        case failed
    }

    public var status: Status
    public var value: String?
    /// Compiler errors, or one message that explains a failure.
    public var errors: [String] = []
    /// Whether the screen differs from before the code ran. Nil when not known.
    public var screenChanged: Bool?
    /// The screen after the code ran, and its text, when the code changed it.
    public var screenshot: String?
    public var visibleText: [String]?
    /// The app's log lines since the last result: also what the code printed.
    public var log: ConsoleLog.Lines?
    public var ms = 0

    public init(status: Status) {
        self.status = status
    }

    /// Short, factual text for a coding agent.
    public var summary: String {
        var text: String
        switch status {
        case .ran:
            text = "swapify: the code ran in the app (\(ms) ms)"
            if let value, !value.isEmpty { text += " and returned:\n" + value } else { text += "." }
            if screenChanged == true {
                text += "\nThe screen changed." + (screenshot.map { " Screenshot: \($0)." } ?? "")
                if let visibleText { text += " Visible text: " + visibleText.prefix(40).joined(separator: " | ") }
            }
        case .threw:
            text = "swapify: the code threw: \(value ?? "")"
        case .crashed:
            text = "swapify: the code ran in the app" + (value?.isEmpty == false ? " and returned:\n\(value ?? "")\n" : ". ")
                + errors.joined(separator: "\n")
        case .compileError:
            text = "swapify: the code does not compile, so nothing ran.\n" + errors.joined(separator: "\n")
        case .failed:
            text = "swapify: the code did not run. " + errors.joined(separator: " ")
        }
        if let log { text += "\n" + log.text }
        return text
    }
}
