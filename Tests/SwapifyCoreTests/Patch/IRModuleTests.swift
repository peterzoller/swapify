import Foundation
import Testing
@testable import SwapifyCore

@Suite struct IRModuleTests {
    /// A brace, a bracket or a comma inside quotes is text, as in an Objective-C selector's name.
    @Test func quotedTextDoesNotSplitElements() {
        let line = #"@x = constant { ptr, i32 } { ptr @"\01-[Foo bar:baz:], {x}", i32 7 }"#
        #expect(IRModule.elements(of: line) == [#"ptr @"\01-[Foo bar:baz:], {x}""#, "i32 7"])
    }

    @Test func aStringCutShortDoesNotTrap() {
        #expect(IRModule.cString(#"@.str = private constant [3 x i8] c"ab\0"#) == "ab\\0")
        #expect(IRModule.cString(#"@.str = private constant [3 x i8] c"ab\00""#) == "ab")
    }

    @Test func searchesOfNothingFindNothing() {
        #expect(IRModule.offset(of: Array("x".utf8), in: []) == nil)
        #expect(!IRModule.contains("", "x"))
    }
}
