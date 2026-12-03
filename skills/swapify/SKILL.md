---
name: swapify
description: Patch Swift edits into the running app, in the iOS simulator, on an iPhone, or on macOS, in about a second, without a rebuild, then check them with a screenshot, the visible text, and taps. Use when you change Swift, SwiftUI, UIKit or AppKit code of an app that has a swapify.json, or when a swapify message appears after an edit.
---

# swapify

swapify recompiles only the Swift files you edit and patches them into the running app, in the iOS simulator, on an iPhone, or on macOS. App state stays: the current screen, navigation, `@State`, models, and singletons.

## Start

Run once per session, in the directory with `swapify.json`:

```sh
swapify run
```

It builds the app with reload support, boots a simulator if none is booted, and launches the app. If there is no `swapify.json`, run `swapify init` first. To work on the connected iPhone instead, run `swapify run --device`. For a macOS app, run `swapify run --mac`: the app opens on this Mac.

## After each edit

The Claude Code hook reloads every Swift file you edit and reports one of these:

- **Live.** The message gives a screenshot path and the visible text. Read the screenshot when the change is visual. If it says that the screen did not change, what you edited is not on this screen, or shows only after an action: open that screen, or tap, before you judge the edit.
- **Does not compile.** The message lists the errors. The app still runs the previous code. Fix the errors.
- **Needs a rebuild.** The edit changed a type's layout, or something else a reload cannot patch. The message says what. Run the command it names: `swapify run`, `swapify run --device` on an iPhone, or `swapify run --mac` for a macOS app. App state resets.
- **Not part of the build.** The file is not in the app, and neither its folder nor a folder above it has an app file. A new file next to app files reloads like any other file.
- **The app crashed.** The message gives Swift's fatal error or the exception, and the function, file and line where the app crashed, and the app's last lines. Code that a reload replaced has no line, only its function and file. Fix the code, then run the command that the message names.
- **The app did not answer.** It is in the background, or stopped in a debugger. Run `swapify run --no-build`.

Each result ends with the app's log since the last result: what it wrote with `print`, `Logger` or `NSLog`, each line once with its count. Without the hook, call `swapify reload <File.swift>...`, or the `reload` MCP tool. Both return the same result.

## Check behavior

- `swapify ui` lists the visible accessibility elements, top to bottom, with traits and frames.
- `swapify tap "<label>"` activates the element with that label or accessibility identifier.
- `swapify screenshot` saves the app's screen. Add `--full` for the whole simulator screen, including system alerts. For a macOS app it is the app's front window.

- `swapify log` prints what the app wrote since the last result.

The MCP tools `ui`, `tap`, `screenshot`, and `log` do the same, and `tap` returns the visible text and the log after the tap.

## Run code in the app

`swapify eval '<Swift>'` runs code inside the running app, once, on the main thread, and returns its value. The MCP tool `eval` does the same. The code compiles as a file of the app's module, so it can use the app's internal types and functions, but not `private` ones. No debugger is needed.

- Read state: `swapify eval 'instances(of: TaskModel.self).first?.items.count'`. `instances(of: T.self)` gives the live objects of a class, such as a model that only a view's `@State` holds.
- Set up the state you need, or open the screen you changed instead of tapping your way there, for example `swapify eval 'instances(of: Router.self)[0].path.append(.settings)'` in an app with such a router.
- An expression returns its value. Statements end with `return value` to return one. What the code prints comes back in the log.

When the code changes the screen, the result has a screenshot and the visible text. If the app crashes on the state the code set up, the result says how and on which line: set up the state a bug needs, and the crash points at the code to fix. Change the app's code in its Swift files, not with eval: eval runs once and leaves the files as they are.

## What needs a rebuild

Types that existed at the last build keep their layout. Types you created since then may change freely.

- A stored property of a struct or an enum: added, removed, renamed, or retyped. An enum's cases.
- A stored property of a class: removed, renamed, or retyped. One added without an initial value, a `weak` or `unowned` one, a `@Published` one, or one of a generic class.
- On an iPhone: any stored property change, a method added to or removed from a non-final class, and a new `@objc` method or property.
- A deleted file.
- Resources, `Info.plist`, entitlements, or package dependencies.

In the simulator and on macOS these reload without a rebuild:

- A stored property with an initial value, added to a class (`@Observable` too). It lives beside each existing object until the next build, and the reload names it.
- A method added to or removed from a non-final class.
- A new file, and a new `@objc` method such as an action.

These reload, but objects that exist keep their old values:

- The initial value of a stored property.
- Code that ran once at launch, such as `App.init`.

A changed initial value of a `static let` or a global constant keeps its old value, even if nothing read it before the reload: the app computes it once, with the code it was built with. A computed property (`static var x: T { … }`) reloads. If the screen still shows an old constant, make it a computed property, or run `swapify run`.

Each reload compiles the files you pass, and the files changed earlier that they need, in parallel. A large file with many macros can take several seconds.
