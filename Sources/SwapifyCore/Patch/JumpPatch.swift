import Foundation

/// A patch for an app in the simulator or on macOS, where the agent can write code
/// pages: the app's functions jump to the patch's. The IR of each file gets metadata
/// slots (MetadataSlots), so that the patch uses the app's types and not copies of them.
/// An edit that changes the stored layout of a class builds with the new stored
/// properties in side storage (SideFields), if the objects of the class can stay valid.
enum JumpPatch {
    static func build(_ units: [PatchCompiler.Unit], session: Session, directory: URL,
                      after refusal: PatchBuilder.Refusal?) throws -> PatchBuilder.Outcome {
        // The agent's guard refused what the Mac's could not check: a file with no copy from the build.
        if let refusal { return try withSideFields(units, session: session, directory: directory, refused: refusal) }
        // The layout guard, before anything is linked or loaded: a patch that the app must
        // not run never gets into it. A class's change goes to side storage if it can.
        if let change = PatchCompiler.layoutChange(in: units) {
            let refusal = PatchBuilder.Refusal(symbol: change.type, reason: change.reason)
            guard refusal.kind == "class" else { return .refused(refusal) }
            return try withSideFields(units, session: session, directory: directory, refused: refusal)
        }
        let dylib = directory.appendingPathComponent("patch.dylib")
        do {
            let times = try PatchBuilder.library(dylib, from: units, name: "slots") { index in MetadataSlots.rewrite(units[index].ir) }
            return .built(PatchBuilder.Patch(dylib: dylib, compileMs: times.compileMs, linkMs: times.linkMs))
        } catch let tool as PatchBuilder.ToolFailure {
            return .failed([tool.step == .compile ? "Compiling the patch failed:" : "Linking the patch failed:", tool.output])
        }
    }

    /// A patch that changes the layout of a class, built with the new stored properties of
    /// classes in side storage. Returns `refused`, or a more precise refusal, when the
    /// side route cannot keep objects valid either.
    private static func withSideFields(_ units: [PatchCompiler.Unit], session: Session, directory: URL,
                                       refused: PatchBuilder.Refusal) throws -> PatchBuilder.Outcome {
        let start = ContinuousClock.now
        // The edit's SIL names the class and member of each vtable call.
        let compiled = try Shell.parallelMap(units) { unit in
            try Shell.run(unit.source.command.patchSIL(primary: unit.source.file, output: unit.stem + ".sil")).succeeded
        }
        guard compiled.allSatisfy({ $0 }) else { return .refused(refused) }
        let files = try units.map { unit in
            SideFields.File(original: unit.original, ir: unit.ir, sil: try String(contentsOfFile: unit.stem + ".sil", encoding: .utf8))
        }

        switch SideFields.rewrite(files) {
        case .refused(let type, let reason):
            // A class the side route could not take: its reason is the precise one.
            return .refused(type.isEmpty ? refused : PatchBuilder.Refusal(symbol: type, reason: reason, errors: refused.errors))
        case .rewritten(let texts, let types, let fields):
            // The classes, then the class of each field: `$s…C.name`.
            let names = PatchBuilder.demangle(types + fields.map { $0[..<$0.lastIndex(of: ".")!] + "Mn" })
            let classes = names.prefix(types.count).map { $0.split(separator: ".").last.map(String.init) ?? $0 }
            if let name = SideFields.subclassElsewhere(of: classes, sources: Array(session.build.commands.keys),
                                                       patched: Set(units.map(\.source.file))) {
                var refusal = refused
                refusal.type = name
                refusal.reason = "a class in another file subclasses \(name)"
                return .refused(refusal)
            }
            // Another path than a patch that was loaded and refused: dlopen knows that one.
            let dylib = directory.appendingPathComponent("side.dylib")
            let rewritten = milliseconds(since: start)
            do {
                let times = try PatchBuilder.library(dylib, from: units, name: "side") { index in MetadataSlots.rewrite(texts[index]) }
                let sideFields = fields.isEmpty ? nil : zip(fields, names.dropFirst(types.count)).map { key, name in
                    name + key[key.lastIndex(of: ".")!...]
                }
                return .built(PatchBuilder.Patch(dylib: dylib, compileMs: rewritten + times.compileMs, linkMs: times.linkMs,
                                                 sideTypes: types, sideFields: sideFields))
            } catch let tool as PatchBuilder.ToolFailure {
                return .failed([tool.step == .compile ? "Compiling the side-field patch failed:" : "Linking the side-field patch failed:",
                                tool.output], after: refused)
            }
        }
    }
}
