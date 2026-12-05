<h1 align="center">swapify</h1>

<h3 align="center">Hot reload for coding agents on iOS and macOS.</h3>

<p align="center">
  <img src=".github/assets/hero.png" width="100%" alt="The opening frame of the swapify launch video: a dimmed Claude Code window on a colorful desktop, under the title iOS hot reload for agents. Works on simulators and real devices." />
</p>

swapify is an open-source command-line tool for iOS and macOS projects. When a coding agent edits a Swift file, swapify compiles that file and loads it into the app that is already running, in the iOS Simulator, on an iPhone, or on the Mac. The app keeps its screen, its navigation stack and its `@State`. The agent gets a screenshot and the visible text back, so it can check each change before it makes the next one.

It works with Claude Code, Codex, Cursor and any other MCP client
## Install

```sh
brew tap tornikegomareli/swapify https://github.com/tornikegomareli/swapify
brew install swapify
```

To build the latest `main` instead, use `brew install --HEAD swapify`, or `make install PREFIX=/usr/local` from a clone.

Requirements:

- An Apple silicon Mac
- Xcode 26 or later
- An iOS 26 or later simulator, or an iPhone with iOS 26 or later (tested with Xcode 27.2 and iOS 27.2)
- For a macOS app: macOS 14 or later (tested with macOS 27.2)

## Run it in a project

```sh
cd MyApp          # the folder with your .xcodeproj or .xcworkspace
swapify init      # writes swapify.json, the Claude Code hook and skill, and .mcp.json
swapify run       # builds a Debug app with reload support and launches it in the simulator
```

For a macOS app, `swapify run --mac` builds it and opens it on this Mac.

Your Xcode project does not change. `swapify run` passes the settings it needs on the `xcodebuild` command line and keeps its own DerivedData in `.swapify/`.

`swapify.json` names the project and the scheme. Two more keys are optional: `configuration`, the build configuration, `Debug` when absent, for a project whose debug configuration has another name; and `buildSettings`, more settings for `xcodebuild`, after swapify's own:

```json
{
  "project": "MyApp.xcworkspace",
  "scheme": "MyApp",
  "configuration": "Debug-Staging",
  "buildSettings": ["ENTITLEMENTS_ALLOWED=YES"]
}
```

Then work with your agent as usual. After each edit of a Swift file, the Claude Code hook reloads it and shows one line under the edit:

```text
⎿ PostToolUse:Edit says: swapify: TodayView.swift live in 698 ms
```

The agent gets the full result, with a screenshot it can open:

```text
swapify: TodayView.swift is live in the running app (generation 2, 894 ms).
Screenshot: .swapify/screens/reload-2.png. Visible text: Today | 0 of 4 done | Run | 12 days | …
```

If the file does not compile, the agent gets the compiler errors, and the app keeps running the last code that compiled. If an edit changes the memory layout of a type the app was built with, the agent is told to run `swapify run` again, and nothing is loaded.

The result also has what the app wrote since the last result, with `print`, `Logger` or `NSLog`, and it says when the reload changed nothing on screen. If the app crashed, the next command says how and where:

```text
The app crashed: Fatal error: Index out of range, in TaskModel.toggle(_:), TaskModel.swift:21. Run `swapify run` to start it again.
```

Other agents use the MCP server, which has the same steps as tools: `reload`, `ui`, `tap`, `eval`, `log`, `screenshot`, `run` and `status`.

```sh
codex mcp add swapify -- swapify mcp
claude mcp add swapify -- swapify mcp
```

[docs/agents.md](docs/agents.md) has the setup for each agent.

For hand edits, for example in Xcode, run `swapify watch` in a second terminal after `swapify run`. It reloads the Swift files of the project each time you save them, new files too, and prints one line for each reload:

```text
swapify: TodayView.swift live in 698 ms
```

A save that does not change the text does nothing. Ctrl-C stops the watch.

## Run code in the app

`swapify eval` runs Swift inside the running app, once, on the main thread, and prints its value. The code compiles as a file of the app's module, so it can use the module's internal types and functions. No debugger is attached, in the simulator, on an iPhone or on the Mac.

```sh
swapify eval 'instances(of: TaskModel.self).first?.items.count'
swapify eval 'instances(of: TaskModel.self)[0].items.append(TaskItem(title: "Buy milk"))'
swapify eval 'UIApplication.shared.open(URL(string: "myapp://settings")!)'
```

An expression prints its value, and statements end with `return` to give one. `instances(of: T.self)` gives the live objects of a class, found in the app's memory, such as a model that only a SwiftUI view's state holds. When the code changes the screen, the result has a screenshot and the visible text. If the app crashes on the state that the code set up, the result says how and on which line, as after a reload: a way to reproduce a crash. A coding agent uses it to read the app's state, to set up the state it needs, or to open the screen it changed without tapping its way there. `--in <file>` runs the code in that file's module, such as a Swift package's. `private` members are out of its reach.

## Point and ask

Point at the part of your running app that should change, and say or type how. Claude Code gets the request with the element you picked, the code around it, and a screenshot. It edits the code, and each edit reloads into the app while you watch it.

After `swapify init` and `swapify run`, start Claude Code in the project with swapify's MCP server as a channel:

```sh
claude --dangerously-load-development-channels server:swapify
```

Claude Code asks you to confirm the development channel when it starts. Then the app shows a hand button. Tap it, then tap the part of the screen that should change, and say or type how. The keyboard's dictation works in the field. On a Mac, a click picks the part. The request arrives in your session as a message from swapify, and Claude starts on it. You can still type to Claude. When Claude is done, the app shows its one-sentence answer.

Channels are a research preview of Claude Code. In a Team or Enterprise organization, an owner must turn them on first.

To have each request done by an agent in print mode instead, run `swapify listen` in a second terminal:

```sh
swapify listen                                          # Claude Code
swapify listen --agent "codex exec -s workspace-write"  # another agent: the prompt is its last argument
```

The app then shows each step, such as `Editing TodayView.swift`, and the result. Claude Code runs with `--permission-mode acceptEdits`, so it edits the project's files without asking you. An agent that has no swapify hook or MCP server gets its changed files reloaded when it is done.

The button shows only while a Claude Code session with the channel, or `swapify listen`, asks for requests. A Release build never has it: swapify builds Debug, and the code that draws the button loads only when swapify launches the app.

## Simulator, iPhone or Mac

|  | Simulator | iPhone | Mac |
|---|---|---|---|
| Start | `swapify run` | `swapify run --device` | `swapify run --mac` |
| Which one | the last run's simulator if it is booted, then a booted one, then the newest iPhone; `--udid` picks one | the connected iPhone; `--udid <name or UDID>` picks one of several | this Mac; the app opens and takes focus |
| Needs | an iOS 26 or later simulator | iOS 26 or later, paired with the Mac by cable or Wi-Fi, Developer Mode on, a signing team in the project | a macOS app target |
| Connection | `127.0.0.1` | the CoreDevice tunnel, encrypted | `127.0.0.1` |
| Who may connect | only a client with the token of the current launch | the same | the same |
| A reload of a view file | about 0.5 s | about 1.3 s over Wi-Fi, including the screenshot coming back | about 0.8 s |

On an iPhone, the app runs without a debugger. The screen stays on while the swapify-launched app runs, and locking the phone by hand still works. The phone must be unlocked for a reload.

On the Mac, swapify's Debug build turns off the App Sandbox and the hardened runtime, on the `xcodebuild` command line: a sandboxed app cannot listen for swapify, and the hardened runtime keeps the agent out. The project does not change. macOS scans each new library once before it first loads, so a reload on the Mac costs about 250 ms more than in the simulator.

After either `run`, the other commands work the same way:

```sh
swapify reload MyApp/Views/HomeView.swift
swapify ui                 # every visible element, top to bottom, with traits and frames
swapify tap "Run"          # taps the element with that accessibility label or identifier
swapify eval 'model.count' # runs Swift in the app and prints its value
swapify log                # what the app wrote since the last result
swapify screenshot         # the app at 1x; --full for the whole screen
swapify doctor             # checks the Mac, Xcode, the project, the build, the simulator or iPhone, and the app
```

`run`, `reload`, `watch`, `ui`, `eval` and `doctor` accept `--json`.

## What reloads

| Change | Result |
|---|---|
| Bodies of functions, methods, initializers, computed properties | Live |
| SwiftUI view structure and modifiers | Live, `@State` kept |
| UIKit and AppKit: `viewDidLoad` and other overrides, data source and delegate methods, actions, custom views | Live. The view controllers on screen build their views again in place, and keep their properties and their place in the navigation stack |
| A new `@objc` method, such as a new action, in the simulator or on the Mac | Live |
| New functions, new types, `private` helpers | Live |
| A new Swift file in a folder with app files, or below one | Live |
| Stored properties of a type created since the last build | Live |
| Files in Swift packages that the app builds | Live |
| The initial value of a `static let` or a global constant, changed | Keeps the old value: the app computes it once, with the code it was built with, the first time it is read. A computed property (`static var x: T { … }`) is live |
| A stored property with an initial value, added to a class the app was built with (final or not, `@Observable` too), in the simulator or on the Mac | Live. Existing objects keep their layout, and the property lives beside each object until the next build |
| A method added to or removed from a non-final class, in the simulator | Live. Code that the patch does not compile keeps calling a removed method's old body |
| Any other change to the stored properties of a type the app was built with: a struct's or an enum's, one removed, renamed or retyped, a `@Published` one, or any on an iPhone | Rebuild |
| A method added to or removed from a non-final class on an iPhone | Rebuild |
| A new `@objc` method or property of a class the app was built with, on an iPhone | Rebuild |
| A deleted file, resources, `Info.plist`, dependencies | Rebuild |

## How it works

swapify uses no private Apple services. It is one compiler flag, one `dlopen`, and pointer writes. [docs/architecture.md](docs/architecture.md) has every offset.

1. **Build once.** `swapify run` builds the app with `-enable-implicit-dynamic`. Every function then starts by reading its chain root, `$s…TX`, a pointer in writable data. If the pointer names a new body, the function jumps there.
2. **Compile the changed files.** swapify compiles the edited file, and the other files changed since the build that the patch needs, in parallel, with the exact `swift-frontend` command Xcode used for each. A new file borrows the command of a file next to it. The objects are linked into a small dylib.
3. **Check the layout.** New code runs on objects the app already made, so their layout must not change. swapify compares each type the app was built with against the new code: stored properties and their types, and the vtable of each class. If one differs, nothing is loaded, and the agent is told why.
4. **Load and repoint.** An agent inside the app `dlopen`s the patch and copies each new chain root into the old one. Direct calls, vtables and protocol witnesses all go through that pointer, so every caller runs the new body. Each type keeps one identity, so existing objects, statics and `@State` stay valid. In the simulator, the patch's type accessors jump to the app's originals. On an iPhone, where a process cannot write code, the patch is built so that dyld binds it to the app's types when it loads.
5. **Redraw.** SwiftUI does not know that a `body` changed. For each hosting view, swapify invalidates the AttributeGraph and flushes a transaction, as Xcode Previews does, without the phase bump that resets `@State`. UIKit and AppKit call `@objc` methods through the Objective-C runtime, so swapify also points those methods at the patch's thunks. Then each view controller on screen that the edit touches loads its view again through its own `loadView` and `viewDidLoad`, in the same place.
6. **Report.** The agent in the app renders the windows at 1x and reads the accessibility tree. The screenshot and the visible text go back to the coding agent.

A warm reload of a SwiftUI view file in the simulator takes about 512 ms: 230 ms to compile, 210 ms to link, 14 ms to load and check, 5 ms to redraw, and 53 ms for the screenshot and text. A reload costs what compiling its files costs, so a file that is slow to type-check reloads slowly. Other files do not pay for it: a file that was edited earlier is compiled again only when the patch needs it, for example because it uses a new type of the edited file.

## Limits

- Apple silicon Macs and Debug builds only.
- The SwiftUI redraw calls functions by their mangled names. If a future iOS renames them, reloads still apply and views redraw on their next state change. `swapify doctor` reports it.
- A UIKit or AppKit screen keeps what was set up outside its view controller's `loadView`, `viewDidLoad` and `viewWillAppear`, for example in `init` or by the code that presented it. Such a view controller can implement `@objc func injected()` to set it up again after a reload. A view can implement it too: it then updates itself, and its screen is not built again.
- The app must be in the foreground, because iOS suspends background apps.
- A macOS app runs without the App Sandbox under swapify, so it reads and writes files outside its container: it does not see the data it saved in its container before.

## Remove

```sh
brew uninstall swapify && brew untap tornikegomareli/swapify
```

In a project, delete `swapify.json`, `.swapify/`, the `swapify` entry in `.mcp.json`, `.claude/skills/swapify/`, and the swapify hook in `.claude/settings.json`.

## Development

```sh
swift build                          # the CLI; the agent inside the app is built from Agent/
make test                            # unit tests
make e2e                             # the whole pipeline against Examples/Showcase (SwiftUI) and Examples/Notes (UIKit) in a simulator, and Examples/Ticker, a macOS app with no window
python3 -I scripts/e2e.py --device   # Showcase on the connected iPhone (it needs a signing team); e2e-uikit.py takes --device too
python3 -I scripts/e2e-mac.py        # Examples/Desk, AppKit and SwiftUI, on this Mac; its window opens and takes focus
scripts/release.sh 0.1.0             # tags and publishes a release; see the script's header
```

[CONTRIBUTING.md](CONTRIBUTING.md) explains the layout and how to check the SwiftUI symbols on a new iOS version. [docs/protocol.md](docs/protocol.md) is the wire protocol between the CLI and the agent in the app, and [docs/troubleshooting.md](docs/troubleshooting.md) covers the common failures.

## License

swapify is open source under the [MIT License](LICENSE).
