import Foundation
import Testing
@testable import SwapifyCore

@Suite struct FrontendCommandTests {
    let command = [
        "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
        "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift",
        "-emit-dependencies-path", "/o/B.d", "-serialize-diagnostics-path", "/o/B.dia",
        "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk",
        "-frontend-parseable-output", "-index-store-path", "/index", "-o", "/o/B.o", "-o", "/o/C.o",
    ]

    @Test func compilesOnlyTheEditedFileAndDropsBuildOutputs() {
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "/p/A.swift",
            "/p/B.swift", "-primary-file", "/p/C.swift",
            "-target", "arm64-apple-ios27.0-simulator", "-sdk", "/sdk", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheOtherPrimaryFilesWhenTheSourcesAreInAFileList() {
        let command = [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/B.swift", "-primary-file", "/p/C.swift", "-o", "/o/B.o", "-o", "/o/C.o",
        ]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == [
            "/tc/usr/bin/swift-frontend", "-frontend", "-c", "-filelist", "/o/sources-1",
            "-primary-file", "/p/C.swift", "-o", "/tmp/C.o",
        ])
    }

    @Test func dropsTheLocalizedStringsOutput() {
        let command = self.command + ["-emit-localized-strings", "-emit-localized-strings-path", "/o"]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == FrontendCommand.patch(self.command, primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func compilesWithoutCodeCoverage() {
        let command = self.command + ["-profile-generate", "-profile-coverage-mapping"]
        let patch = FrontendCommand.patch(command, primary: "/p/C.swift", output: "/tmp/C.o")
        #expect(patch == FrontendCommand.patch(self.command, primary: "/p/C.swift", output: "/tmp/C.o"))
    }

    @Test func devicePatchesCompileToIRWithoutDebugInfo() {
        let command = self.command + ["-g", "-debug-info-format=dwarf", "-dwarf-version=5"]
        let ir = FrontendCommand.patchIR(command, primary: "/p/C.swift", output: "/tmp/C.ll")
        #expect(ir.contains("-emit-ir") && !ir.contains("-c"))
        #expect(!ir.contains { $0 == "-g" || $0.hasPrefix("-debug-info-format") || $0.hasPrefix("-dwarf-version") })
        #expect(Array(ir.suffix(2)) == ["-o", "/tmp/C.ll"])
        let built = FrontendCommand.patchIR(command, primary: "/p/C.swift", source: "/s/C.swift", output: "/tmp/C0.ll")
        #expect(built.contains("/s/C.swift") && !built.contains("/p/C.swift"))
    }

    @Test func linksDevicePatchesWithTheDeviceLibraries() {
        let device = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-ios27.0" : $0 }
        let link = FrontendCommand.link(device, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.contains("-L/tc/usr/lib/swift/iphoneos"))
        #expect(FrontendCommand.link(command, objects: [], output: "/x").contains("-L/tc/usr/lib/swift/iphonesimulator"))
    }

    @Test func linksMacPatchesWithTheMacLibraries() {
        let mac = command.map { $0 == "arm64-apple-ios27.0-simulator" ? "arm64-apple-macos15.0" : $0 }
        #expect(FrontendCommand.link(mac, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib").contains("-L/tc/usr/lib/swift/macosx"))
    }

    @Test func linksWithTheToolchainNextToTheFrontend() {
        let link = FrontendCommand.link(command, objects: ["/tmp/C.o"], output: "/tmp/patch.dylib")
        #expect(link.first == "/tc/usr/bin/clang")
        #expect(link.contains("-dynamiclib"))
        #expect(link.contains("dynamic_lookup"))
        #expect(link.contains("-L/sdk/usr/lib/swift"))
        #expect(Array(link[1...2]) == ["-target", "arm64-apple-ios27.0-simulator"])
    }
}
