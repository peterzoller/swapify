import Foundation
import Testing
@testable import SwapifyCore

/// The listener's parts that need no app: the prompt, the names of the code, and Claude
/// Code's stream-json, as `claude -p --output-format stream-json --verbose` writes it.
@Suite struct ListenerPromptTests {
    private let save = UIElement(label: "Save", value: "", identifier: "save", traits: ["button"], frame: [20, 35, 57, 25])

    @Test func thePromptHasTheRequestTheElementTheCodeAndTheScreenshot() {
        let request = PointRequest(id: 1, text: "make it red", element: save)
        let prompt = Listener.prompt(request, code: ["SaveView", "TodayView (SwiftUI)"], screenshot: "/p/.swapify/screens/point-1.png",
                                     platform: .device)
        #expect(prompt.hasPrefix("\"make it red\"\n\nA person using the app on an iPhone pointed at a part of its screen and asked for this change.\n"))
        #expect(prompt.contains("What they pointed at: [button] \"Save\", identifier \"save\", at x 20, y 35, 57 × 25 points."))
        #expect(prompt.contains("The app's code around it: SaveView, TodayView (SwiftUI)."))
        #expect(prompt.contains("framed in pink: /p/.swapify/screens/point-1.png"))
        #expect(prompt.contains("Do not build or launch the app"))
    }

    @Test func aRequestForTheWholeScreenSaysSo() {
        let prompt = Listener.prompt(PointRequest(id: 1, text: "darker"), code: [], screenshot: nil, platform: .mac)
        #expect(prompt.hasPrefix("\"darker\"\n\nA person using the app on this Mac pointed"))
        #expect(prompt.contains("They pointed at the screen as a whole, not at one element."))
        #expect(!prompt.contains("code around it") && !prompt.contains("screenshot of the screen"))
    }

    @Test func aHostingViewStandsForTheAppsViewsItHosts() {
        let names = Listener.codeNames([
            "Notes.BadgeView",
            "SwiftUI._UIHostingView<SwiftUI.ModifiedContent<SwiftUI.LazyView<Notes.TodayView>, SwiftUI.RootModifier>>",
            "SwiftUI.UIHostingController<Notes.TodayView>",
            "SwiftUI.CellHostingView<SwiftUI.ModifiedContent<SwiftUI._ViewList_View, SwiftUI.CollectionViewCellModifier>>",
            "Notes.BadgeView",
            "LegacyBadgeView",
        ])
        #expect(names == ["BadgeView", "TodayView (SwiftUI)", "LegacyBadgeView"])
    }

    @Test func runtimeClassNamesAreDemangled() {
        #expect(PatchBuilder.demangle(["_TtC5Notes18ListViewController", "UINavigationController"])
                == ["ListViewController", "UINavigationController"])
    }

    @Test func aRowOfASwiftUIListNamesTheAppsView() {
        // The classes around a row of the task list, as Examples/Showcase sent them.
        let classes = [
            "_TtGC7SwiftUI15CellHostingViewGVS_15ModifiedContentVS_14_ViewList_ViewVS_26CollectionViewCellModifier__",
            "_TtCGC7SwiftUI32NavigationStackHostingControllerVS_7AnyView_P10$1ca654c8811HostingView",
            "_TtGC7SwiftUI14_UIHostingViewGVS_15ModifiedContentGVS_8LazyViewV8Showcase12TaskListView_VS_12RootModifier__",
        ]
        #expect(Listener.codeNames(PatchBuilder.demangle(classes, simplified: false)) == ["TaskListView (SwiftUI)"])
    }

    @Test func eachToolIsAStep() {
        func use(_ tool: String, _ input: String = "{}") -> String {
            #"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":""},{"type":"tool_use","id":"t","name":"\#(tool)","input":\#(input)}]}}"#
        }
        #expect(Listener.step(inLine: use("Read", #"{"file_path":"/p/App/TodayView.swift"}"#)) == "Reading TodayView.swift")
        #expect(Listener.step(inLine: use("Edit", #"{"file_path":"/p/App/TodayView.swift","old_string":"a"}"#)) == "Editing TodayView.swift")
        #expect(Listener.step(inLine: use("Grep")) == "Searching the code")
        #expect(Listener.step(inLine: use("mcp__swapify__reload")) == "Using reload")
        #expect(Listener.step(inLine: use("TodoWrite")) == nil)
        #expect(Listener.step(inLine: #"{"type":"assistant","message":{"content":[{"type":"text","text":"Done."}]}}"#) == nil)
        #expect(Listener.step(inLine: #"{"type":"system","subtype":"init"}"#) == nil)
        #expect(Listener.step(inLine: "plain output of another agent") == nil)
    }

    @Test func theResultIsTheAnswer() {
        let done = Listener.answer(inLine: #"{"type":"result","subtype":"success","is_error":false,"result":"The title is red."}"#)
        #expect(done?.text == "The title is red." && done?.failed == false)
        #expect(Listener.answer(inLine: #"{"type":"result","subtype":"error_max_turns","is_error":true}"#)?.failed == true)
        #expect(Listener.summary("The title is red.\n\nI changed TodayView.swift.") == "The title is red.")
        #expect(Listener.summary(String(repeating: "a", count: 300)).count == 160)
    }
}

/// One request from a fake app, with a script in the role of the agent.
@Suite struct ListenerRequestTests {
    private let png = Data([0x89, 0x50, 0x4E, 0x47])

    /// A project whose app is `fake`, and a script that the listener runs as its agent.
    private func listener(_ fake: FakeAgent, script: String) throws -> (Listener, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swapify-\(UUID().uuidString)")
        let workspace = Workspace(root: root)
        var session = Session()
        session.launch = Session.Launch(place: .mac, port: fake.port, token: "secret")
        try workspace.save(session)
        let file = root.appendingPathComponent("agent.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        return (Listener(workspace: workspace, command: ["/bin/sh", file.path]), root)
    }

    @Test func theAgentGetsThePromptAndTheAppSeesEachStep() throws {
        let fake = try FakeAgent(token: "secret", replies: ["point-status": #"{"ok":true}"#])
        let (listener, root) = try listener(fake, script: """
            printf '%s' "$1" > "$(dirname "$0")/prompt.txt"
            printf '%s\\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/p/TodayView.swift"}}]}}'
            printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"The title is red.\\nMore."}'
            """)
        defer { try? FileManager.default.removeItem(at: root) }
        var events: [String] = []
        let request = PointRequest(id: 7, text: "make the title red", element: nil, classes: ["_TtC5Notes18ListViewController"],
                                   screenshot: png)
        let done = listener.handle(request) { event in
            switch event {
            case .request(let request, let screenshot): events.append("request \(request.id) \(screenshot.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? "-")")
            case .step(let step): events.append("step \(step)")
            case .finished(let ok, let summary, _): events.append("finished \(ok) \(summary)")
            default: events.append("other")
            }
        }
        #expect(done)
        #expect(events == ["request 7 screens", "step Editing TodayView.swift", "finished true The title is red."])
        let prompt = try String(contentsOf: root.appendingPathComponent("prompt.txt"), encoding: .utf8)
        #expect(prompt.contains("\"make the title red\"") && prompt.contains("The app's code around it: ListViewController."))
        let screenshot = try #require(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".swapify/screens").path).first)
        #expect(try Data(contentsOf: root.appendingPathComponent(".swapify/screens/" + screenshot)) == png)
        #expect(fake.lines().filter { $0.hasPrefix("point-status") }
                == ["point-status 7 working sh is working", "point-status 7 working Editing TodayView.swift", "point-status 7 done The title is red."])
    }

    @Test func anAgentThatFailsFailsTheRequest() throws {
        let fake = try FakeAgent(token: "secret", replies: ["point-status": #"{"ok":true}"#])
        let (listener, root) = try listener(fake, script: "echo 'no credits' >&2\nexit 3\n")
        defer { try? FileManager.default.removeItem(at: root) }
        var finished: (Bool, String)?
        let done = listener.handle(PointRequest(id: 2, text: "bigger")) { event in
            if case .finished(let ok, let summary, _) = event { finished = (ok, summary) }
        }
        #expect(!done && finished?.0 == false && finished?.1 == "sh stopped with status 3. no credits")
        #expect(fake.lines().last == "point-status 2 failed sh stopped with status 3. no credits")
    }
}
