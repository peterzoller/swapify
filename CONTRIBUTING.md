# Contributing

## Layout

| Path | Content |
|---|---|
| `Sources/swapify` | The command-line interface: the root command, and one file for each command in `Commands/` |
| `Sources/SwapifyCore/Project` | A project and its state on disk: `swapify.json`, the `.swapify` folder and its lock, the session, `swapify init`, `swapify doctor` |
| `Sources/SwapifyCore/Build` | The Xcode build, and the compile commands it prints |
| `Sources/SwapifyCore/Patch` | From edited files to a library: the compile to IR, the layout guard, and the IR rewriters |
| `Sources/SwapifyCore/Reload` | A reload from start to report: which files a patch compiles, the report, and the file watcher |
| `Sources/SwapifyCore/App` | The running app: the launch in a simulator, on an iPhone or on the Mac, and the client of the agent |
| `Sources/SwapifyCore/Point` | `swapify listen`: requests from the app, given to a coding agent |
| `Sources/SwapifyCore/MCP`, `Support` | The MCP server, and running programs |
| `Agent` | The in-app agent, Objective-C, built by `scripts/build-agent.sh`: the server, and `Patch/`, `Refresh/`, `Inspect/` and `Point/` |
| `Tests/SwapifyCoreTests` | Unit tests (Swift Testing), in the folders of the sources they test |
| `Examples/Showcase`, `Notes`, `Desk`, `Ticker` | A SwiftUI app with a local package, a UIKit app, a macOS app, and a macOS app with no window and an embedded framework, used by the end-to-end tests |
| `scripts` | The agent's build, the end-to-end tests, and the release |
| `docs` | Architecture, protocol, agents, troubleshooting, and research |

## Develop

```sh
swift build            # the CLI; it builds the agent on demand from a source checkout
make test              # unit tests
make e2e               # the whole pipeline against Examples/Showcase (SwiftUI) and Examples/Notes (UIKit) in a simulator,
                       # and against Examples/Ticker, a macOS app with no window
make e2e-mac           # the same against Examples/Desk on this Mac; its window opens and takes focus
```

`make e2e` needs `xcodegen` to generate the example projects. It uses the booted simulator or boots the newest iPhone. Pass a device with `python3 -I scripts/e2e.py --udid <UDID>`, and run on the connected iPhone with `--device`.

Run the end-to-end tests after any change to `Agent/` or the patch pipeline, and on every new Xcode or iOS version. Give a fix its own check there, and see the check fail before the fix.

For a change to an IR rewriter (`MetadataSlots`, `PatchBinder`, `SideFields`, `LayoutGuard`), also run the golden tests. They compare the rewriters' output for whole files of real apps with what it was, so a change shows up as a diff, intended or not:

```sh
make e2e                                                    # leaves patches in Examples/*/.swapify
mkdir corpus && cp -R Examples/Showcase/.swapify corpus/Showcase
SWAPIFY_GOLDEN=$PWD/corpus swift test --filter Golden       # the first run records, later runs compare
```

## A new iOS version

The SwiftUI refresh calls exported functions by mangled name (`Agent/Refresh/SwiftUIRefresh.m`). To check them on a new simulator runtime, attach LLDB to any running SwiftUI app and look the names up:

```sh
xcrun lldb -p <pid> -o 'image lookup -s "$s7SwiftUI14_UIHostingViewC9viewGraphAA0dF0Cvg"' -o detach
```

To find a renamed function, dump the symbol tables with mangled names and search them:

```sh
xcrun lldb -p <pid> -o "image dump symtab -m SwiftUICore" -o detach > symbols.txt
```

`swapify doctor` reports `swiftUIRefresh: false` when a symbol is missing.

## Style

- Swift 6 language mode. Keep `SwapifyCore` free of terminal output; the CLI and the MCP server format results.
- Agent code is C and Objective-C with `-Wall -Werror` and hidden visibility. Internal functions use the `SWP` prefix.
- Explain ABI offsets and private symbols in comments, with the header or binary they come from.
- One logical change per commit.
