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

- **Live.** The message gives a screenshot path and the visible text. Read the screenshot when the change is visual.
- **Does not compile.** The message lists the errors. The app still runs the previous code. Fix the errors.
- **Needs a rebuild.** The edit changed a type's layout, or something else a reload cannot patch. The message says what. Run the command it names: `swapify run`, `swapify run --device` on an iPhone, or `swapify run --mac` for a macOS app. App state resets.
- **Not part of the build.** The file is not in the app, and neither its folder nor a folder above it has an app file. A new file next to app files reloads like any other file.
- **The app did not answer.** It crashed, or it is in the background. Run `swapify run --no-build`.

Without the hook, call `swapify reload <File.swift>...`, or the `reload` MCP tool. Both return the same result.

## Check behavior

- `swapify ui` lists the visible accessibility elements, top to bottom, with traits and frames.
- `swapify tap "<label>"` activates the element with that label or accessibility identifier.
- `swapify screenshot` saves the app's screen. Add `--full` for the whole simulator screen, including system alerts. For a macOS app it is the app's front window.

The MCP tools `ui`, `tap`, and `screenshot` do the same, and `tap` returns the visible text after the tap.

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
