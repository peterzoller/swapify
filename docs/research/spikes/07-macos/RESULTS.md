# Spike 07: swapify in a macOS app

Question: does swapify's reload work in a SwiftUI macOS app, and what does a macOS app need that an iOS simulator app does not?

Answer: yes. With the agent built for macOS and four changes to the CLI, `swapify run --mac` builds, launches and reloads a SwiftUI macOS app. A view edit was live with `@State` kept. Two build settings must be off for swapify's Debug build: the App Sandbox and the hardened runtime. Each reload pays about 250 ms more than in the simulator, for a Gatekeeper scan of the new patch. Measured on macOS 27.2 with Xcode 27.2 on 2026-11-28, in a second login (Atlas), so the app's windows stayed off the main desktop.

## The app

`App/` is a SwiftUI app with the settings of Xcode's macOS app template: `ENABLE_APP_SANDBOX = YES`, `ENABLE_USER_SELECTED_FILES = readonly`, and ad hoc signing ("Sign to Run Locally"). Generate it with `xcodegen generate` in `App/`.

## Results

**Injection.** `probe.c` is a library that reports, from its constructor, whether it loaded, whether it can read a file in the project, and whether it can listen on 127.0.0.1.

| Build | Probe loads | Reads the project | Listens on 127.0.0.1 |
|---|---|---|---|
| Template settings (sandbox on), ad hoc | yes | yes | no |
| `ENABLE_APP_SANDBOX=NO`, ad hoc | yes | yes | yes |
| `ENABLE_HARDENED_RUNTIME=YES`, ad hoc | yes | yes | yes |
| `ENABLE_HARDENED_RUNTIME=YES`, Apple Development | no | | |
| `ENABLE_HARDENED_RUNTIME=NO`, Apple Development | yes | yes | yes |

- The sandbox entitlement comes from the `ENABLE_APP_SANDBOX` build setting, so `ENABLE_APP_SANDBOX=NO` on the `xcodebuild` command line removes it without a change to the project. A project with its own `.entitlements` file that sets `com.apple.security.app-sandbox` was not tried.
- Xcode applies the hardened runtime only with a signing certificate: an ad hoc build has `flags=0x2(adhoc)` either way. A team-signed build with it gets `flags=0x10000(runtime)`, and dyld then ignores `DYLD_INSERT_LIBRARIES` with no message. `ENABLE_HARDENED_RUNTIME=NO` on the command line gives `flags=0x0(none)`, and the library loads.
- `open -n --env DYLD_INSERT_LIBRARIES=… --stdout … --stderr … App.app`, a LaunchServices launch as from Finder, keeps the variable.

**Reload.** The agent built for `arm64-apple-macos14.0` with AppKit instead of UIKit, and `swapify run --mac`:

- The build captured both files' `swift-frontend` commands, and the warm-up reload went live in 1389 ms.
- After two clicks on the button ("Taps: 2"), `Text("Hello from the Mac")` became `Text("Hot reloaded on macOS")`. `swapify reload` reported `live` in 1201 ms. The window showed the new text and "Taps: 2", in a screenshot of the second login and in the agent's own snapshot (900 × 450 at 1x, with the title bar).
- The load replaced 16 chain roots and made 10 accessors jump to the app's (`sharedAccessors: 10`). So writing a private copy of a code page (`VM_PROT_COPY`) works in a macOS app that is not hardened, as in a simulator app.
- The SwiftUI redraw found the window's `NSHostingView`. macOS SwiftUI exports `NSHostingView.viewGraph` (`$s7SwiftUI13NSHostingViewC9viewGraphAA0dF0Cvg`), and SwiftUICore and AttributeGraph export the same `GraphHost` and `AGGraphInvalidateAllValues` functions as on iOS.

**The Gatekeeper scan.** `dlopen` of the patch took 246 and 251 ms, against 3 to 14 ms in the simulator. It is not the patch: an empty C library took 414 and 609 ms in the app, and 280 to 390 ms in a plain command-line process (`dlopen-time.c`). The same file loads in 0.2 ms the second time. The log shows `syspolicyd` scanning each new library before its first load (`GK Xprotect results`, `scan finished, waking up any waiters`) and `AppleSystemPolicy` allowing it. Signing the library with an Apple Development certificate made it slower (1185 ms), and removing its extended attributes did not help. A patch is a new file every time, so every macOS reload pays the scan. Simulator processes are not scanned.

## What a macOS app needs

- Build: `-destination platform=macOS,arch=arm64`, the reload settings, `ENABLE_APP_SANDBOX=NO` and `ENABLE_HARDENED_RUNTIME=NO`. The app is in `Build/Products/Debug`, and its `Info.plist` in `Contents/`.
- Patch link: the Swift libraries of `lib/swift/macosx`.
- Launch: `open -n --env` with the agent and the port, after quitting the copy that the last launch started.
- Agent: an AppKit slice. The patch loader and the SwiftUI redraw work as in the simulator. The snapshot, the accessibility tree, `tap`, and the view controller rebuild need AppKit versions.

## Not tried

- AppKit view controllers (`NSViewController`), and the accessibility tree and `tap` through AppKit.
- New stored properties of classes (side fields) and metadata slots in a macOS app.
- Whether the Developer Tools permission (System Settings > Privacy & Security) skips the Gatekeeper scan.
- A sandbox set in an `.entitlements` file, and Mac Catalyst apps.
