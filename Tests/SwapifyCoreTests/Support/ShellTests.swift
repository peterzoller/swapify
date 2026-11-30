import Foundation
import Testing
@testable import SwapifyCore

@Suite struct ShellSplitTests {
    @Test func splitsOnSpaces() {
        #expect(Shell.split("swift-frontend -frontend -c  a.swift") == ["swift-frontend", "-frontend", "-c", "a.swift"])
    }

    @Test func keepsEscapesFromXcodeLogs() {
        let line = ##"-load-resolved-plugin /x/lib.dylib\#/x/server\#Macros -debug-info-format\=dwarf"##
        #expect(Shell.split(line) == ["-load-resolved-plugin", "/x/lib.dylib#/x/server#Macros", "-debug-info-format=dwarf"])
    }

    @Test func handlesQuotes() {
        #expect(Shell.split(#"a "b c" 'd\e' "f\"g""#) == ["a", "b c", #"d\e"#, #"f"g"#])
    }

    /// Inside double quotes a backslash escapes `$`, a backtick, `"` and itself, and stays otherwise.
    @Test func keepsABackslashThatEscapesNothingInDoubleQuotes() {
        #expect(Shell.split(#""a\b" "c\$d" "e\\f" g\ h"#) == [#"a\b"#, "c$d", #"e\f"#, "g h"])
    }
}
