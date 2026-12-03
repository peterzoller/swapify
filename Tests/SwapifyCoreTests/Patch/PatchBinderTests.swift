import Foundation
import Testing
@testable import SwapifyCore

/// A patch of a file that defines `Foo`, which the app has and exports, and `Bar`,
/// which is new in the edit. Shaped like Swift's IR, reduced to what the binder reads.
@Suite struct PatchBinderTests {
    static let patch = #"""
        %swift.type = type { i64 }
        @"$s1A3FooVMf" = internal constant <{ ptr, ptr, i64, ptr }> <{ ptr null, ptr @"$sytWV", i64 512, ptr @"$s1A3FooVMn" }>, align 8
        @"$s1A3FooVN" = alias %swift.type, getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3FooVMf", i32 0, i32 2)
        @"$s1A3FooVMn" = constant <{ i32, i32 }> <{ i32 81, i32 0 }>, section "__TEXT,__constg_swiftt", align 4
        @"$s1A3FooVHn" = private constant i32 trunc (i64 sub (i64 ptrtoint (ptr @"$s1A3FooVMn" to i64), i64 ptrtoint (ptr @"$s1A3FooVHn" to i64)) to i32), section "__TEXT, __swift5_types, regular", align 4
        @"$s1A3BarVMn" = constant <{ i32, i32 }> <{ i32 81, i32 0 }>, section "__TEXT,__constg_swiftt", align 4
        @"$s1A3BarVHn" = private constant i32 trunc (i64 sub (i64 ptrtoint (ptr @"$s1A3BarVMn" to i64), i64 ptrtoint (ptr @"$s1A3BarVHn" to i64)) to i32), section "__TEXT, __swift5_types, regular", align 4
        @"symbolic _____ 1A3FooV" = linkonce_odr hidden constant <{ i8, i32, i8 }> <{ i8 1, i32 trunc (i64 sub (i64 ptrtoint (ptr @"$s1A3FooVMn" to i64), i64 ptrtoint (ptr getelementptr inbounds (<{ i8, i32, i8 }>, ptr @"symbolic _____ 1A3FooV", i32 0, i32 1) to i64)) to i32), i8 0 }>, section "__TEXT,__swift5_typeref, regular", align 2
        @"$s1A3runyyFTX" = global { ptr, ptr } { ptr @"$s1A3runyyF", ptr null }, align 8
        @llvm.used = appending global [3 x ptr] [ptr @"$s1A3FooVHn", ptr @"$s1A3BarVHn", ptr @"$s1A3runyyFTX"], section "llvm.metadata"

        define swiftcc { ptr, i64 } @"$s1A3FooVMa"(i64 %0) #0 {
        entry:
          ret { ptr, i64 } { ptr getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3FooVMf", i32 0, i32 2), i64 0 }
        }

        define swiftcc ptr @"$s1A3runyyF"() #0 {
        entry:
          %0 = load ptr, ptr @"symbolic _____ 1A3FooV", align 8
          ret ptr getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3FooVMf", i32 0, i32 2)
        }

        attributes #0 = { noinline }

        """#
    static let exports: Set<String> = ["$s1A3FooVMn", "$s1A3FooVN", "$s1A3FooVMa", "$s1A3runyyF", "$s1A3runyyFTX"]

    let lines: [String]

    init() throws {
        lines = try PatchBinder.bind(Self.patch, exports: Self.exports).ir.split(separator: "\n").map(String.init)
    }

    func line(defining name: String) -> String? {
        lines.first { $0.hasPrefix("@\"\(name)\" =") || $0.contains("@\"\(name)\"(") }
    }

    @Test func importsWhatTheAppExports() {
        #expect(line(defining: "$s1A3FooVMn") == #"@"$s1A3FooVMn" = external global i8, align 8"#)
        #expect(line(defining: "$s1A3FooVN") == #"@"$s1A3FooVN" = external global i8, align 8"#)
        #expect(line(defining: "$s1A3FooVMa") == #"declare swiftcc { ptr, i64 } @"$s1A3FooVMa"(i64) #0"#)
    }

    @Test func newCodeUsesTheAppsMetadata() {
        #expect(lines.contains(#"  ret ptr @"$s1A3FooVN""#))
        #expect(!lines.contains { $0.contains("$s1A3FooVMf") })
    }

    @Test func keepsBodiesAndChainRoots() {
        #expect(lines.contains(#"define swiftcc ptr @"$s1A3runyyF"() #0 {"#))
        #expect(line(defining: "$s1A3runyyFTX") != nil)
    }

    @Test func keepsObjectiveCThunksThatNothingCalls() throws {
        let patch = #"""
            define internal void @"$s1A4ViewC4loadyyFTo"(ptr %0, ptr %1) #0 {
            entry:
              ret void
            }

            define internal void @"$s1A6unusedyyF"() #0 {
            entry:
              ret void
            }

            attributes #0 = { noinline }

            """#
        let ir = try PatchBinder.bind(patch, exports: []).ir
        #expect(ir.contains(#"define internal void @"$s1A4ViewC4loadyyFTo"(ptr %0, ptr %1) #0 {"#))
        #expect(!ir.contains("$s1A6unusedyyF"))
    }

    @Test func keepsTheRecordsOfNewTypesOnly() {
        #expect(line(defining: "$s1A3BarVHn") != nil)
        #expect(line(defining: "$s1A3BarVMn") != nil)
        #expect(line(defining: "$s1A3FooVHn") == nil)
        #expect(lines.contains(#"@llvm.used = appending global [2 x ptr] [ptr @"$s1A3BarVHn", ptr @"$s1A3runyyFTX"], section "llvm.metadata""#))
    }

    /// Another module of the patch uses `Bar`'s metadata, which nothing in this module names.
    @Test func keepsANewTypesDefinitionsThatAnotherModuleDeclares() throws {
        let patch = Self.patch + #"""
            @"$s1A3BarVMf" = internal constant <{ ptr, ptr, i64, ptr }> <{ ptr null, ptr @"$sytWV", i64 512, ptr @"$s1A3BarVMn" }>, align 8
            @"$s1A3BarVN" = hidden alias %swift.type, getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3BarVMf", i32 0, i32 2)

            """#
        let other = IRModule(#"""
            @"$s1A3BarVN" = external global %swift.type, align 8
            @"$s1A3FooVN" = external global %swift.type, align 8
            declare swiftcc void @"$s1A3BazyyF"() #0

            """#)
        #expect(other.declarations == ["$s1A3BarVN", "$s1A3FooVN", "$s1A3BazyyF"])

        let alone = try PatchBinder.bind(patch, exports: Self.exports).ir
        #expect(!alone.contains(#"@"$s1A3BarVN" ="#))
        let bound = try PatchBinder.bind(patch, exports: Self.exports, keep: other.declarations).ir
        #expect(bound.contains(#"@"$s1A3BarVN" = hidden alias"#))
        #expect(bound.contains(#"@"$s1A3BarVMf" = internal constant"#))
        // The app's type stays imported.
        #expect(bound.contains(#"@"$s1A3FooVN" = external global i8, align 8"#))
    }

    @Test func makesSymbolicReferencesToTheAppIndirect() throws {
        let symbolic = try #require(line(defining: "symbolic _____ 1A3FooV"))
        #expect(symbolic.contains(#"<{ i8 2, i32 trunc (i64 sub (i64 ptrtoint (ptr @"got.$s1A3FooVMn" to i64)"#))
        #expect(lines.contains(#"@"got.$s1A3FooVMn" = private unnamed_addr constant ptr @"$s1A3FooVMn""#))
    }

    @Test func refusesARelativeReferenceIntoTheApp() {
        let patch = Self.patch.replacingOccurrences(of: "ptr @\"$s1A3BarVMn\" to i64), i64 ptrtoint (ptr @\"$s1A3BarVHn\"",
                                                    with: "ptr @\"$s1A3FooVMn\" to i64), i64 ptrtoint (ptr @\"$s1A3BarVHn\"")
        #expect(throws: SwapifyError.self) { try PatchBinder.bind(patch, exports: Self.exports) }
    }

    /// A key path to a computed property of a class the app has, such as an `@Observable`
    /// one, names the property by a method descriptor inside the class's descriptor.
    static let keyPathPatch = #"""
        %swift.method_descriptor = type { i32, i32 }
        @"$s1A3BazCMn" = constant <{ i32, i32, %swift.method_descriptor }> <{ i32 80, i32 0, %swift.method_descriptor zeroinitializer }>, section "__TEXT,__constg_swiftt", align 4
        @keypath = private global <{ i32, i32, i32, i32 }> <{ i32 0, i32 37748736, i32 trunc (i64 sub (i64 ptrtoint (ptr getelementptr inbounds (<{ i32, i32, %swift.method_descriptor }>, ptr @"$s1A3BazCMn", i32 0, i32 2) to i64), i64 ptrtoint (ptr getelementptr inbounds (<{ i32, i32, i32, i32 }>, ptr @keypath, i32 0, i32 2) to i64)) to i32), i32 trunc (i64 sub (i64 ptrtoint (ptr @"$s1A3BazC4nameSSvpACTK" to i64), i64 ptrtoint (ptr getelementptr inbounds (<{ i32, i32, i32, i32 }>, ptr @keypath, i32 0, i32 3) to i64)) to i32) }>, section "__TEXT,__const", align 8

        define linkonce_odr hidden swiftcc void @"$s1A3BazC4nameSSvpACTK"() #0 {
        entry:
          ret void
        }

        define swiftcc ptr @"$s1A3useyyF"() #0 {
        entry:
          %0 = call ptr @swift_getKeyPath(ptr @keypath, ptr undef)
          ret ptr %0
        }

        declare ptr @swift_getKeyPath(ptr, ptr)

        attributes #0 = { noinline }

        """#

    /// The key path's identity goes through a pointer to the app's method descriptor, and
    /// its header says so: the key path equals the app's.
    @Test func makesAKeyPathsIdentityInTheAppIndirect() throws {
        let bound = try PatchBinder.bind(Self.keyPathPatch, exports: ["$s1A3BazCMn", "$s1A3useyyF"]).ir
        #expect(bound.contains(#"i32 37748738, i32 trunc (i64 sub (i64 ptrtoint (ptr @"got.keypath.0" to i64)"#))
        #expect(bound.contains(#"@"got.keypath.0" = private unnamed_addr constant ptr getelementptr inbounds "#
                               + #"(<{ i32, i32, %swift.method_descriptor }>, ptr @"$s1A3BazCMn", i32 0, i32 2)"#))
        #expect(bound.contains(#"ptr @"$s1A3BazC4nameSSvpACTK" to i64"#))  // the getter stays the patch's
    }

    /// Any other relative reference into the app, also into a part of a symbol, is refused.
    @Test func refusesARelativeReferenceIntoAPartOfTheApp() {
        let patch = Self.keyPathPatch.replacingOccurrences(of: "i32 37748736", with: "i32 16777216")  // a struct component
        #expect(throws: SwapifyError.self) { try PatchBinder.bind(patch, exports: ["$s1A3BazCMn", "$s1A3useyyF"]) }
    }

    @Test func declarationDropsLinkageAndParameterNames() {
        #expect(PatchBinder.declaration("define internal swiftcc void @f(i64 %0, ptr swiftself %self) #2 {\n")
                == "declare swiftcc void @f(i64, ptr swiftself) #2\n")
    }

    @Test func readsDyldInfoExports() {
        let output = """
            /x/App.debug.dylib [arm64]:
                -exports:
                    offset      symbol
                    0x00007ED4  _$s3App4mainyyF
                    0x00010220  _$s3App4mainyyFTX
            """
        #expect(PatchBinder.exports(fromDyldInfo: output) == ["$s3App4mainyyF", "$s3App4mainyyFTX"])
    }

    /// A private type's `$s…N` is an `internal alias`. Code that names its metadata gets the
    /// app's all the same.
    @Test func anAliasWithLinkageWordsIsStillAnAlias() throws {
        let line = #"@"$s1A3FooVN" = internal unnamed_addr alias %swift.type, getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3FooVMf", i32 0, i32 2)"#
        #expect(PatchBinder.aliasExpression(line) == #"getelementptr inbounds (<{ ptr, ptr, i64, ptr }>, ptr @"$s1A3FooVMf", i32 0, i32 2)"#)
        #expect(PatchBinder.aliasExpression(#"@"$s1A3FooVN" = internal global ptr null"#) == nil)

        let patch = Self.patch.replacingOccurrences(of: #"@"$s1A3FooVN" = alias"#, with: #"@"$s1A3FooVN" = internal alias"#)
        let bound = try PatchBinder.bind(patch, exports: Self.exports).ir
        #expect(bound.contains(#"ret ptr @"$s1A3FooVN""#))
        #expect(!bound.contains(#"@"$s1A3FooVMf""#))
    }

    @Test func aDeclarationHasNoLinkageOfADefinition() {
        let declaration = PatchBinder.declaration("define weak_odr hidden swiftcc ptr @\"$s1A3FooVMa\"(i64 %0) local_unnamed_addr #0 {\n}\n")
        #expect(declaration == "declare swiftcc ptr @\"$s1A3FooVMa\"(i64) #0\n")
    }
}
