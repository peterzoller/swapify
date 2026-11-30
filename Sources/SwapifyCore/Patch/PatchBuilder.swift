import Foundation

/// The second half of every patch: compiled files (PatchCompiler) in, a library that the
/// app can load, or the reason there is none, out. How the library reaches the app's
/// types depends on where the app runs: by jumps in the simulator and on macOS
/// (JumpPatch), bound by dyld on a device (DevicePatches).
struct PatchBuilder {
    let workspace: Workspace

    /// A library for the app.
    struct Patch {
        var dylib: URL
        /// Milliseconds to guard, rewrite and compile it, and to link it. On a device the
        /// second one has the signing too.
        var compileMs: Int
        var linkMs: Int
        /// A patch with the new stored properties of classes in side storage (SideFields):
        /// those classes, which the agent's layout guard skips. Nil for any other patch.
        var sideTypes: [String]?
        /// Those properties, as `Class.property`.
        var sideFields: [String]?
    }

    /// Why there is no library: the edit needs a rebuild.
    struct Refusal: Equatable {
        /// The type whose layout changed: its name, and "class", "struct" or "enum".
        var type: String?
        var kind: String?
        var reason: String?
        var errors: [String]

        init(type: String? = nil, kind: String? = nil, reason: String?, errors: [String]) {
            self.type = type
            self.kind = kind
            self.reason = reason
            self.errors = errors
        }

        /// The refusal of a layout guard for the type with the descriptor `symbol`, `$s…Mn`.
        init(symbol: String?, reason: String?, errors: [String] = ["layout changed"]) {
            self.init(type: symbol.map(PatchBuilder.demangle), kind: symbol.flatMap(PatchBuilder.kind), reason: reason, errors: errors)
        }
    }

    enum Outcome {
        case built(Patch)
        case refused(Refusal)
        /// A tool failed: a line that says which, then its output. `after` is the refusal
        /// that the failed library was to get around.
        case failed([String], after: Refusal? = nil)
    }

    /// Builds one library from `units`, into `directory`. `refusal` is the agent's, when
    /// its layout guard refused the last library for a class: a route that can keep the
    /// objects of such a class valid builds another library, and any other route returns
    /// the refusal.
    func build(_ units: [PatchCompiler.Unit], session: Session, directory: URL, after refusal: Refusal? = nil) throws -> Outcome {
        if session.launch?.platform == .device {
            if let refusal { return .refused(refusal) }
            return try DevicePatches(workspace: workspace).build(units, session: session, directory: directory)
        }
        return try JumpPatch.build(units, session: session, directory: directory, after: refusal)
    }

    /// Clang failed on a patch: at which step, and what it printed.
    struct ToolFailure: Error {
        enum Step { case compile, link }
        var step: Step
        var output: String
    }

    /// One library from rewritten IR. `text` gives the IR of the unit at an index, as the
    /// route rewrites it. The texts compile to objects in parallel, as `<stem>.<name>.ll`
    /// and `<stem>.<name>.o`, and the objects link into `dylib`. Returns the milliseconds
    /// of the two steps. Throws a `ToolFailure` when clang fails.
    static func library(_ dylib: URL, from units: [PatchCompiler.Unit], name: String,
                        text: @Sendable (Int) throws -> String) throws -> (compileMs: Int, linkMs: Int) {
        let start = ContinuousClock.now
        let objects = try Shell.parallelMap(Array(units.indices)) { index -> ProcessResult in
            let stem = units[index].stem + "." + name
            try text(index).write(toFile: stem + ".ll", atomically: false, encoding: .utf8)
            return try Shell.run(units[index].source.command.compileIR(stem + ".ll", output: stem + ".o"))
        }
        if let failure = objects.first(where: { !$0.succeeded }) { throw ToolFailure(step: .compile, output: failure.output) }
        let compileMs = milliseconds(since: start)
        let link = try Shell.run(units[0].source.command.link(objects: units.map { $0.stem + "." + name + ".o" }, output: dylib.path))
        guard link.succeeded else { throw ToolFailure(step: .link, output: link.output) }
        return (compileMs, milliseconds(since: start) - compileMs)
    }

    /// The kind of a nominal type descriptor symbol, `$s…CMn`: "class", "struct" or "enum".
    static func kind(_ symbol: String) -> String? {
        symbol.hasSuffix("CMn") ? "class" : symbol.hasSuffix("VMn") ? "struct" : symbol.hasSuffix("OMn") ? "enum" : nil
    }

    static func demangle(_ symbol: String) -> String { demangle([symbol])[0] }

    /// The names of `symbols`, with one run of the demangler for all of them: it prints
    /// one line for each. A name that is not `simplified` keeps its modules.
    static func demangle(_ symbols: [String], simplified: Bool = true) -> [String] {
        guard !symbols.isEmpty else { return [] }
        let options = simplified ? ["--simplified", "--compact"] : ["--compact"]
        let output = (try? Shell.run(["xcrun", "swift-demangle"] + options + symbols).output) ?? ""
        let names = output.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "nominal type descriptor for ", with: "")
        }
        return symbols.enumerated().map { index, symbol in index < names.count && !names[index].isEmpty ? names[index] : symbol }
    }
}
