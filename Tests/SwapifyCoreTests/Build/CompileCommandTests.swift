import Foundation
import Testing
@testable import SwapifyCore

@Suite struct CompileCommandTests {
    let command: [String] = [
        "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
        "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift",
        "-emit-dependencies-path", "/o/B.d", "-serialize-diagnostics-path", "/o/B.dia",
        "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk",
        "-frontend-parseable-output", "-index-store-path", "/index", "-o", "/o/B.o", "-o", "/o/C.o",
    ]

    /// `.swapify/commands.json` and `commands-<platform>.json` hold each command as an array.
    @Test func isStoredAsTheArrayOfItsArguments() throws {
        let stored = try JSONEncoder().encode(["/p/B.swift": CompileCommand(["swift-frontend", "-c"])])
        #expect(String(decoding: stored, as: UTF8.self) == #"{"\/p\/B.swift":["swift-frontend","-c"]}"#)
        let read = try JSONDecoder().decode([String: CompileCommand].self, from: Data(#"{"/p/B.swift":["swift-frontend","-c"]}"#.utf8))
        #expect(read == ["/p/B.swift": ["swift-frontend", "-c"]])
    }

    @Test func saysItsModuleItsPlatformAndItsFiles() {
        let command = CompileCommand(self.command + ["-module-name", "App"])
        #expect(command.moduleName == "App")
        #expect(command.platform == .simulator)
        #expect(command.primaryFiles == ["/p/B.swift", "/p/C.swift"])
        #expect(command.names("/p/A.swift") && !command.names("/p/D.swift"))
        #expect(CompileCommand(["swift-frontend", "-c", "-target"]).platform == nil)  // a flag with no value
        #expect(CompileCommand(["swift-frontend", "-target", "arm64-apple-watchos11.0-simulator"]).platform == nil)
    }

    /// The compile of a file as it was built: the copies replace the files, in the list too.
    @Test func replacesSourceFilesOnTheLineAndInTheFileList() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let list = folder.appendingPathComponent("App.SwiftFileList"), copy = folder.appendingPathComponent("copy.SwiftFileList")
        try "/p/A.swift\n/p/B.swift\n".write(to: list, atomically: true, encoding: .utf8)
        let asBuilt = { (path: String) in path == "/p/B.swift" ? "/built/B.swift" : path }

        let listed = try CompileCommand(["swift-frontend", "-c", "-filelist", list.path, "-primary-file", "/p/B.swift"])
            .replacingSources(list: copy, with: asBuilt)
        #expect(listed == ["swift-frontend", "-c", "-filelist", copy.path, "-primary-file", "/built/B.swift"])
        #expect(try String(contentsOf: copy, encoding: .utf8) == "/p/A.swift\n/built/B.swift\n")
        #expect(try String(contentsOf: list, encoding: .utf8) == "/p/A.swift\n/p/B.swift\n")  // the build's list stays

        let plain = try CompileCommand(["swift-frontend", "-c", "/p/A.swift", "-primary-file", "/p/B.swift"])
            .replacingSources(list: copy, with: asBuilt)
        #expect(plain == ["swift-frontend", "-c", "/p/A.swift", "-primary-file", "/built/B.swift"])
    }

    @Test func compilesOnlyTheEditedFileAndDropsBuildOutputs() {
        let patch = CompileCommand(command).patch(primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
            "/p/B.swift", "-primary-file", "/p/C.swift",
            "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheOtherPrimaryFilesWhenTheSourcesAreInAFileList() {
        let command: [String] = [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift", "-o", "/o/B.o", "-o", "/o/C.o",
        ]
        let patch = CompileCommand(command).patch(primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/C.swift", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheLocalizedStringsOutput() {
        let command = self.command + ["-emit-localized-strings", "-emit-localized-strings-path", "/o"]
        let patch = CompileCommand(command).patch(primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == CompileCommand(self.command).patch(primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func compilesWithoutCodeCoverage() {
        let command = self.command + ["-profile-generate", "-profile-coverage-mapping"]
        let patch = CompileCommand(command).patch(primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == CompileCommand(self.command).patch(primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func devicePatchesCompileToIRWithoutDebugInfo() {
        let command = self.command + ["-g", "-debug-info-format=dwarf", "-dwarf-version=5"]
        let ir = CompileCommand(command).patchIR(primary: "/p/C.swift", output: "/tmp/C.ll")
        #expect(ir.contains("-emit-ir") && !ir.contains("-c"))
        #expect(!ir.contains { $0 == "-g" || $0.hasPrefix("-debug-info-format") || $0.hasPrefix("-dwarf-version") })
        #expect(Array(ir.suffix(2)) == ["-o", "/tmp/C.ll"])
        let built = CompileCommand(command).patchIR(primary: "/p/C.swift", source: "/s/C.swift", output: "/tmp/C0.ll")
        #expect(built.contains("/s/C.swift") && !built.contains("/p/C.swift"))
    }

    @Test func linksDevicePatchesWithTheDeviceLibraries() {
        let device = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-ios27.0" : $0 }
        let link = CompileCommand(device).link(objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.contains("-L/tc/usr/lib/swift/iphoneos"))
        #expect(CompileCommand(command).link(objects: [], output: "/x").contains("-L/tc/usr/lib/swift/iphonesimulator"))
    }

    @Test func linksMacPatchesWithTheMacLibraries() {
        let mac = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-macos15.0" : $0 }
        #expect(CompileCommand(mac).link(objects: ["/tmp/C.o"], output: "/tmp/patch.dylib").contains("-L/tc/usr/lib/swift/macosx"))
    }

    @Test func linksWithTheToolchainNextToTheFrontend() {
        let link = CompileCommand(command).link(objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.first == "/tc/usr/bin/clang")
        #expect(link.contains("-dynamiclib"))
        #expect(link.contains("dynamic_lookup"))
        #expect(link.contains("-L/sdk/usr/lib/swift"))
        #expect(Array(link[1...2]) == ["-target", "arm64-apple-ios27.0-simulator"])
    }
}
