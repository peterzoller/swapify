import Foundation
import Testing
@testable import SwapifyCore

@Suite struct SimulatorChoiceTests {
    @Test func prefersTheLastRunsSimulatorWhenBooted() {
        #expect(Simulator.choose(booted: ["B", "A"], preferred: "B") == "B")
    }

    @Test func otherwiseTakesTheFirstByUDID() {
        #expect(Simulator.choose(booted: ["B", "A"], preferred: "C") == "A")
        #expect(Simulator.choose(booted: ["B", "A"], preferred: nil) == "A")
        #expect(Simulator.choose(booted: [], preferred: "A") == nil)
    }
}
