import Foundation

/// A type whose metadata is static (a struct or enum with a fixed layout, such as a
/// private `ViewModifier` with `Double` fields) has it in the patch too, as `$s…Mf`, with
/// `$s…N` at its address point. Code that names it directly, rather than through the
/// metadata accessor that the agent jumps to the app's, gets the patch's copy: a second
/// type to the runtime. SwiftUI then cannot cast a view built with it to the app's
/// (issue #7).
///
/// In a simulator patch, each such reference in a function becomes a load from a slot,
/// `swapify.meta.<$s…N>`, that holds the patch's own metadata. The agent writes the
/// app's metadata into every slot whose type the app has (Agent/Patch/Patcher.m), and a type
/// new since the build keeps its own. A device patch gets the same from dyld: the binder
/// binds such references to the app's `$s…N` (PatchBinder).
enum MetadataSlots {
    static func rewrite(_ ir: String) -> String {
        let types = staticMetadata(ir)
        guard !types.isEmpty else { return ir }
        var output: [String] = []
        var used = Set<String>()
        var counter = 0
        var function: Int?  // the index in `output` of the function's `define` line
        var phis: [Int] = []  // the indices in `output` of the function's phi lines that name `$s` symbols

        /// The instructions that load `reference`, and the value to use in its place.
        func load(_ reference: Reference) -> (instructions: [String], value: String) {
            counter += 1
            used.insert(reference.metadata)
            let value = "%swp.meta.\(counter)"
            let load = "  \(value) = load ptr, ptr @\"swapify.meta.\(reference.metadata)\", align 8"
            guard reference.delta != 0 else { return ([load], value) }
            return ([load, "  \(value).at = getelementptr inbounds i8, ptr \(value), i64 \(reference.delta)"], value + ".at")
        }

        for line in ir.components(separatedBy: "\n") {
            if line.hasPrefix("define ") {
                function = output.count
                phis = []
            } else if line == "}", let start = function {
                // A phi must come first in its block, so the value of each of its branches is
                // loaded at the end of the block the branch comes from.
                for index in phis.reversed() {
                    rewritePhi(at: index, in: &output, function: start, types: types, load: load)
                }
                function = nil
            }
            guard function != nil, !line.hasPrefix("define "), line.contains("@\"$s") else {
                output.append(line)
                continue
            }
            if line.contains(" = phi ") {
                phis.append(output.count)
                output.append(line)
                continue
            }
            var rewritten = line
            var loads: [String] = []
            for reference in references(in: line, types: types).reversed() {
                let (instructions, value) = load(reference)
                loads += instructions
                rewritten.replaceSubrange(reference.range, with: value)
            }
            output.append(contentsOf: loads)
            output.append(rewritten)
        }
        for metadata in used.sorted() {
            output.append("@\"swapify.meta.\(metadata)\" = internal global ptr @\"\(metadata)\", align 8")
        }
        return output.joined(separator: "\n") + "\n"
    }

    /// Rewrites `%r = phi ptr [ <constant>, %block ], …` at `output[index]`: each constant
    /// that is static metadata becomes a value loaded before the terminator of its block. A
    /// branch whose block or terminator is not found keeps its constant.
    private static func rewritePhi(at index: Int, in output: inout [String], function: Int, types: [String: StaticMetadata],
                                   load: (Reference) -> (instructions: [String], value: String)) {
        let line = output[index]
        var insertions: [(at: Int, lines: [String])] = []
        var replacements: [(range: Range<String.Index>, value: String)] = []
        for incoming in phiIncoming(line) {
            // The constant must be the whole value, not a part of a larger constant.
            guard let reference = references(in: line, types: types, operandsOnly: false)
                    .first(where: { $0.range == incoming.value }),
                  let terminator = terminator(ofBlock: incoming.label, in: output, function: function) else { continue }
            let (instructions, value) = load(reference)
            insertions.append((terminator, instructions))
            replacements.append((incoming.value, value))
        }
        var rewritten = line
        for replacement in replacements.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            rewritten.replaceSubrange(replacement.range, with: replacement.value)
        }
        output[index] = rewritten
        for insertion in insertions.sorted(by: { $0.at > $1.at }) { output.insert(contentsOf: insertion.lines, at: insertion.at) }
    }

    /// The branches of a phi: the range of each value in `line`, and its block's label.
    static func phiIncoming(_ line: String) -> [(value: Range<String.Index>, label: String)] {
        guard let phi = line.range(of: " = phi ") else { return [] }
        var result: [(Range<String.Index>, String)] = []
        var depth = 0
        var open: String.Index?, comma: String.Index?
        for i in line[phi.upperBound...].indices {
            switch line[i] {
            case "[", "(", "{", "<":
                if depth == 0, line[i] == "[" { open = i; comma = nil }
                depth += 1
            case "]", ")", "}", ">":
                depth -= 1
                if depth == 0, line[i] == "]", let start = open, let split = comma {
                    let label = line[line.index(after: split)..<i].trimmingCharacters(in: .whitespaces)
                    var value = line.index(after: start)..<split
                    while value.lowerBound < value.upperBound, line[value.lowerBound] == " " {
                        value = line.index(after: value.lowerBound)..<value.upperBound
                    }
                    if label.hasPrefix("%") { result.append((value, String(label.dropFirst()))) }
                    open = nil
                }
            case "," where depth == 1 && open != nil:
                comma = i  // the last comma of the branch is before its label
            default: break
            }
        }
        return result
    }

    /// The index in `output` of the first line of the terminator of block `label`, in the
    /// function that starts at `output[function]` and has no closing line yet.
    static func terminator(ofBlock label: String, in output: [String], function: Int) -> Int? {
        func isLabel(_ line: String) -> Bool {
            guard let first = line.first, first != " ", first != "}", let colon = line.firstIndex(of: ":") else { return false }
            return !line[..<colon].contains(" ") || line.hasPrefix("\"")
        }
        var start: Int?
        for index in (function + 1)..<output.count where isLabel(output[index]) {
            let name = output[index].prefix { $0 != ":" }
            if name == label || name == "\"\(label)\"" { start = index + 1; break }
        }
        // The first block of a function can have no label line.
        if start == nil, !(function + 1 < output.count && isLabel(output[function + 1])) { start = function + 1 }
        guard let start else { return nil }
        var end = start
        while end < output.count, !isLabel(output[end]) { end += 1 }
        let opcodes = ["br ", "switch ", "indirectbr ", "invoke ", "callbr "]
        return (start..<end).last { index in
            let line = output[index].drop { $0 == " " }
            let instruction = line.range(of: " = ").map { line[$0.upperBound...] } ?? line
            return output[index].hasPrefix("  ") && !output[index].hasPrefix("   ") && opcodes.contains { instruction.hasPrefix($0) }
        }
    }

    struct StaticMetadata {
        var metadata: String  // `$s…N`
        var addressPoint: Int  // byte offset of `$s…N` in `$s…Mf`
        var offsets: [Int]     // byte offset of each element of `$s…Mf`, up to the first of unknown size
    }

    /// The end of `getelementptr [inbounds] [nuw] (<{ `, the last one that starts before `end`:
    /// the range of the instruction's name and flags, and where the struct type's fields start.
    static func aggregateGEP(in line: Substring, before end: String.Index) -> (start: String.Index, fields: String.Index)? {
        guard let gep = line.range(of: "getelementptr", options: .backwards, range: line.startIndex..<end) else { return nil }
        var rest = line[gep.upperBound..<end]
        while let flag = [" inbounds", " nuw", " nusw"].first(where: { rest.hasPrefix($0) }) { rest = rest.dropFirst(flag.count) }
        guard rest.hasPrefix(" (<{ ") else { return nil }
        return (gep.lowerBound, line.index(rest.startIndex, offsetBy: 5))
    }

    /// The size in bytes of an element type of static metadata, or nil if it is not known.
    static func size(of type: Substring) -> Int? {
        if let scalar = ["ptr": 8, "i64": 8, "i32": 4, "i16": 2, "i8": 1][type] { return scalar }
        guard type.hasPrefix("["), type.hasSuffix("]"), let x = type.range(of: " x ") else { return nil }
        guard let count = Int(type[type.index(after: type.startIndex)..<x.lowerBound]),
              let element = size(of: type[x.upperBound..<type.index(before: type.endIndex)]) else { return nil }
        return count * element
    }

    /// `$s…Mf` -> its `$s…N`, from the aliases `@"$s…N" = … alias %swift.type,
    /// getelementptr inbounds (<{ … }>, ptr @"$s…Mf", i32 0, i32 K)`.
    static func staticMetadata(_ ir: String) -> [String: StaticMetadata] {
        var types: [String: StaticMetadata] = [:]
        for line in ir.split(separator: "\n") where line.hasPrefix("@\"$s") && line.contains(" alias %swift.type, getelementptr") {
            guard let name = IRModule.definedName(String(line)), name.hasSuffix("N"),
                  let close = line.range(of: " }>, ptr @\""), let gep = aggregateGEP(in: line, before: close.lowerBound),
                  let full = line[close.upperBound...].split(separator: "\"").first, full.hasSuffix("Mf"),
                  let point = line.range(of: "i32 0, i32 ", options: .backwards).flatMap({ Int(line[$0.upperBound...].prefix { $0.isNumber }) })
            else { continue }
            var offsets: [Int] = [], at = 0
            for type in splitFields(line[gep.fields..<close.lowerBound]) {
                offsets.append(at)
                guard let size = size(of: type) else { break }  // an offset after an unknown size is not known
                at += size
            }
            guard point < offsets.count else { continue }
            types[String(full)] = StaticMetadata(metadata: name, addressPoint: offsets[point], offsets: offsets)
        }
        return types
    }

    /// The fields of a struct type's body, split at the commas outside nested types.
    private static func splitFields(_ body: Substring) -> [Substring] {
        var fields: [Substring] = [], depth = 0, start = body.startIndex
        for index in body.indices {
            switch body[index] {
            case "[", "{", "<", "(": depth += 1
            case "]", "}", ">", ")": depth -= 1
            case "," where depth == 0:
                fields.append(body[start..<index])
                start = body.index(after: index)
            default: break
            }
        }
        fields.append(body[start...])
        return fields.map { $0.trimmingCharacters(in: .whitespaces)[...] }
    }

    struct Reference {
        var range: Range<String.Index>
        var metadata: String
        var delta: Int
    }

    /// The references to static metadata in one instruction: with `operandsOnly`, those
    /// that are the instruction's own operands. A reference inside a constant expression
    /// or an aggregate constant stays: an instruction cannot use a loaded value there.
    static func references(in line: String, types: [String: StaticMetadata], operandsOnly: Bool = true) -> [Reference] {
        var found: [Reference] = []
        var search = line.startIndex..<line.endIndex
        while let start = line.range(of: "@\"$s", range: search) {
            guard let end = line[start.upperBound...].firstIndex(of: "\"") else { break }
            let name = String(line[line.index(after: start.lowerBound)..<end].dropFirst())
            search = line.index(after: end)..<line.endIndex
            var reference: Reference?
            if name.hasSuffix("Mf"), let type = types[name],
               let gep = aggregateGEP(in: line[...], before: start.lowerBound),
               line[gep.fields..<start.lowerBound].hasSuffix(" }>, ptr "),
               line[gep.fields..<start.lowerBound].range(of: "(") == nil,
               let tail = line[line.index(after: end)...].range(of: ")"),
               line[line.index(after: end)..<tail.lowerBound].hasPrefix(", i32 0, i32 "),
               let element = Int(line[line.index(after: end)..<tail.lowerBound].dropFirst(", i32 0, i32 ".count)),
               element < type.offsets.count {
                reference = Reference(range: gep.start..<tail.upperBound, metadata: type.metadata,
                                      delta: type.offsets[element] - type.addressPoint)
            } else if let type = types.values.first(where: { $0.metadata == name }) {
                reference = Reference(range: start.lowerBound..<line.index(after: end), metadata: type.metadata, delta: 0)
            }
            if let reference, !operandsOnly || isOperand(line, at: reference.range.lowerBound) { found.append(reference) }
        }
        return found
    }

    /// Parameter attributes that can stand between `ptr` and an argument, such as the
    /// metatype a static method of a protocol extension gets: `ptr swiftself <constant>`.
    static let parameterAttributes = ["swiftself", "swiftasync", "noundef", "nonnull", "noalias", "nocapture", "readonly",
                                      "readnone", "writeonly", "captures", "dereferenceable", "dereferenceable_or_null"]

    /// The constant at `index` is an instruction's operand: `ptr <constant>`, with
    /// parameter attributes between them at most, and with no enclosing aggregate
    /// (`{ … }`, `[ … ]`) or constant expression (`ptrtoint (…)`).
    static func isOperand(_ line: String, at index: String.Index) -> Bool {
        var typed = line[..<index]
        while !typed.hasSuffix("ptr ") {
            guard typed.hasSuffix(" "), let space = typed.dropLast().lastIndex(of: " ") else { return false }
            let word = typed[typed.index(after: space)...].dropLast()
            guard parameterAttributes.contains(where: { word == $0 || word.hasPrefix($0 + "(") }) else { return false }
            typed = typed[...space]
        }
        var parens: [String.Index] = []
        var braces = 0
        for i in line[..<index].indices {
            switch line[i] {
            case "(": parens.append(i)
            case ")": _ = parens.popLast()
            case "{", "[": braces += 1
            case "}", "]": braces -= 1
            default: break
            }
        }
        guard braces == 0 else { return false }
        guard let open = parens.last else { return true }
        // The innermost open parenthesis is a call's argument list (`@f(`, `%f(`), not a
        // constant expression (`ptrtoint (`, `getelementptr inbounds (`, `bitcast (`).
        let before = line[..<open]
        return before.hasSuffix("\"") || before.last.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } == true
            && !["ptrtoint", "inttoptr", "bitcast", "getelementptr", "inbounds", "trunc", "sub", "add", "zext", "sext",
                 "select", "icmp", "addrspacecast", "nuw", "nsw"].contains(where: { before.hasSuffix(" " + $0) || before.hasSuffix($0) && before.count == $0.count })
    }
}
