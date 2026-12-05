# Troubleshooting

Start with `swapify doctor`. It checks the Mac, Xcode, the agent, the project, the build, the simulator, and the running app.

## "The app did not answer"

The app crashed, or iOS suspended it: it is in the background, or stopped at a breakpoint in a debugger. Bring it to the foreground, or run `swapify run --no-build`. Crash reports are in `~/Library/Logs/DiagnosticReports/<App>-*.ips`, and the app's output is in `.swapify/console.log`.

## "has no compile command"

The file was not part of the last build. It is new, or it belongs to a target the scheme does not build. Run `swapify run`.

## "No compile commands were captured"

The build was up to date and `.swapify/commands.json` had no commands from an earlier build. Delete `.swapify/DerivedData` and run `swapify run`.

## "The layout of X changed"

The edit changed the stored properties of a type the app was built with, in a way a reload cannot patch, and the message says how. New code would read existing objects with the wrong layout, so swapify did not apply it. Run the command the message names.

In the simulator and on macOS, a stored property with an initial value that is added to a class reloads, and so does a method added to or removed from a non-final class. A struct's or an enum's stored properties, a property removed, renamed or retyped, and every such change on an iPhone need the rebuild. The README's table of limits has each case.

## A reload is live, but the screen did not change

- The edited code does not run during a redraw. For example, it is in `App.init`, a `static let` initializer, or an `onAppear` that already ran. Trigger it again: navigate away and back, or call it from a view.
- A UIKit or AppKit screen builds its view again after a reload, through `loadView` and `viewDidLoad`. What was set up elsewhere, such as in `init` or by the code that presented the screen, stays as it was. Implement `@objc func injected()` in the view controller to set it up again, or observe the `SwapifyDidReload` notification.
- `swapify doctor` reports whether the SwiftUI refresh symbols exist on this version of iOS or macOS.

## A reload is slow

Its time is the compile time of the slowest file in the patch: the edited file, and the files changed earlier that it needs, in parallel. Large files with many macros, such as TCA reducers, take longer to type-check. Splitting views into smaller files makes reloads faster. After a new stored property of a class goes live, every reload compiles all the files changed since the build, until the next `swapify run`.

## The build fails only with swapify

swapify adds `-enable-implicit-dynamic` to every Swift target. If a target cannot build with it, open an issue with the error from `.swapify/build.log`.

## Two apps at once

Each `swapify run` picks its own port, so two projects can run side by side in one simulator. Only the foreground app answers.

## On an iPhone

`swapify doctor` checks the iPhone of the last `swapify run --device`: connected, Developer Mode on, unlocked.

- **"<iPhone> is locked."** iOS does not launch apps on a locked phone, and it suspends a running app when the phone locks. Unlock it. A running app keeps its state.
- **"The app on <iPhone> did not answer: the phone's screen is off …"** The phone still counts as unlocked for a while after its screen goes dark, but the app is suspended. Wake the phone and bring the app to the front. Keep the screen on while you work, for example with a longer Auto-Lock time.
- **"Developer Mode is off."** Turn it on in Settings > Privacy & Security > Developer Mode, and restart the phone.
- **"No iPhone is connected."** Connect it by cable, or keep it on the same Wi-Fi as the Mac, and pair it once in Xcode > Window > Devices and Simulators. Answer "Trust This Computer" on the phone. Several connected devices: pick one with `swapify run --device --udid <name or UDID>`.
- **"The project has no signing team."** A device build signs the app with the project's own settings. In Xcode, select the app target, open Signing & Capabilities, and pick a Team. With a free Apple ID, also trust the developer on the phone in Settings > General > VPN & Device Management.
- **"The agent refused the session token."** The app was launched by an earlier `swapify run`. Run it again.
