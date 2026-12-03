# Agent wire protocol

The CLI and the MCP server talk to `SwapifyAgent` inside the app over TCP on `127.0.0.1:$SWAPIFY_PORT`. The CLI picks a free port at each launch and stores it in `.swapify/session.json`.

On a device the agent listens on every interface, and the CLI connects through the CoreDevice tunnel address, an encrypted link over the cable or the network.

Each connection must start with `auth`; see below. After that, each request is one line of text and each reply is one line of JSON. Every reply has `ok`, and failed replies have `error`. The current protocol version is 4. `ping` returns it, and the CLI refuses an agent with a different version.

A request is one line whatever its text: the CLI writes a backslash as `\\`, a line feed as `\n` and a carriage return as `\r`, and the agent reverses it. So a label of two lines is one `tap` command, not a `tap` and a second command.

The agent serves one connection at a time. It closes a connection that sends nothing for 30 s, and gives up on a reply that the client does not read within 10 s. The CLI waits 10 s for a reply, and it never sends a request again after a failure: the app may have run it.

## auth

```text
auth 0b02fbb3e53df5cd524edb054571099f
{"ok":true}
```

The token is `$SWAPIFY_TOKEN`, 128 random bits that the CLI makes at each launch and keeps in `.swapify/session.json` (mode 0600). The agent compares it in constant time. A wrong token gets `{"ok":false,"error":"not authorized"}` and the connection closes. So does any other first line, and a connection with no complete first line within 2 s, so a stranger cannot hold the agent's single accept loop. An agent started without `SWAPIFY_TOKEN` does not listen.

The simulator and macOS agents need the token as much as the device agent does. They listen on `127.0.0.1`, which every process on the Mac can reach, and so can a web page: a browser sends a cross-origin `POST` to `127.0.0.1` without asking. Without the token, the body of such a request could `load` a library into the app. With it, the request's first line is not `auth`, and the connection closes.

## ping

```text
ping
{"ok":true,"protocol":4,"generation":3,"bundleID":"dev.hotreload.showcase","swiftUIRefresh":true}
```

`generation` counts applied patches since launch. `swiftUIRefresh` is false if the app uses SwiftUI and this iOS version lacks the SwiftUI symbols that `refresh` uses. An app without SwiftUI reports true. `device` is true on a device, and `traced` says whether a debugger is attached (`P_TRACED`):

```text
{"ok":true,"protocol":4,"generation":0,"bundleID":"dev.swapify.habits","swiftUIRefresh":true,"device":true,"traced":false}
```

## put (device only)

```text
put 3-1A2B3C4D.dylib 97920
<97920 bytes>
{"ok":true,"path":"/private/var/mobile/Containers/Data/Application/…/tmp/3-1A2B3C4D.dylib","bytes":97920,"ms":4.3}
```

Stores the bytes that follow the line in the app's `tmp/`, under the last path component of the name. A device app cannot read the Mac's files, so the CLI sends each patch this way and then sends `load` with the returned path.

## load

```text
load /path/to/.swapify/patches/4-1A2B3C4D/patch.dylib
{"ok":true,"generation":4,"replaced":12,"added":0,"objcReplaced":6,"objcAdded":0,"sharedAccessors":7,"sharedWitnessTables":3,"sharedMetadata":1,"dlopenMs":3.1,"patchMs":0.4}
```

| Field | Meaning |
|---|---|
| `replaced` | Chain roots in the app and earlier patches that now forward to this patch |
| `added` | Chain roots of functions the app does not have: new functions, and functions of types that are new since the build |
| `objcReplaced` | Objective-C methods of app classes that now run the patch's `@objc` thunk: overrides such as `viewDidLoad`, data source and delegate methods, actions |
| `objcAdded` | Objective-C methods new in the edit, added to the app's classes. Simulator only |
| `sharedAccessors` | Patch accessors and addressors that now jump to the app's |
| `sharedWitnessTables` | Witness tables copied from the app |
| `sharedMetadata` | Metadata slots filled with the app's metadata (simulator) |

A patch that cannot share something with the app is rejected, before any old code points at it:

```text
{"ok":false,"needsRebuild":true,"error":"the patch could not share $s4Demo6ConfigO5countSivau with the app","reason":"…"}
```

A layout change rejects the patch:

```text
{"ok":false,"needsRebuild":true,"error":"layout changed","type":"$s8Showcase8TaskItemVMn","reason":"stored properties changed"}
```

On a device, a new `@objc` member of an app class also rejects the patch, because a device patch registers no classes:

```text
{"ok":false,"needsRebuild":true,"reason":"Notes.ListViewController has a new @objc method or property. On a device that needs a rebuild.","error":"…"}
```

## call

```text
call swapify_eval_1a2b3c4d
{"ok":true,"value":"- 3\n","threw":false,"ms":2.1}
```

Runs the C function `symbol` of a patch that `load` loaded, on the main thread: `swapify eval` compiles code into such a patch, with an entry of a name it uses once. The entry returns its value as text, as `dump` writes it, and an empty `value` for code that gives nothing. If the code threw, `threw` is true and `value` is the error. A name that no loaded image has is an error.

## load-side

```text
load-side $s8Showcase9TaskModelCMn /path/to/.swapify/patches/5-9F8E7D6C/patch.dylib
```

`load` for a patch that keeps the new stored properties of classes in side storage (Agent/Patch/SideFields.m). The CLI rewrote the patch so that existing objects keep their layout, and the layout guard skips the listed type descriptors, separated by commas. The reply is `load`'s.

## refresh

```text
refresh
{"ok":true,"hosts":6,"ms":4.3,"uikit":{"ok":true,"rebuilt":1,"unloaded":0,"deferred":0,"injected":0,"redrawn":1,"reloadedData":1,"ms":6.6}}
```

Runs on the main thread. Invalidates the view graph of every hosting view (`_UIHostingView`, or `NSHostingView` on macOS), then refreshes UIKit for the classes the last patch touched (Agent/Refresh/UIKitRefresh.m). A macOS agent replies with `appkit` instead of `uikit` (Agent/Refresh/AppKitRefresh.m), with the same fields except `deferred`:

| Field | Meaning |
|---|---|
| `rebuilt` | View controllers on screen whose view was loaded again in place |
| `unloaded` | View controllers off screen whose view was unloaded; UIKit loads it again when it shows it |
| `deferred` | View controllers in a transition; each is rebuilt when the transition completes |
| `injected` | View controllers and views that implement `injected()` and got that call instead |
| `redrawn` | Views of patched classes that got `setNeedsLayout` and `setNeedsDisplay` |
| `reloadedData` | Table and collection views whose data source or delegate is patched |

## snapshot

```text
snapshot /path/to/.swapify/screens/reload-4.png
{"ok":true,"path":"/path/to/.swapify/screens/reload-4.png","ms":46.1,"size":[402,874]}
```

Renders the foreground windows at 1x into a PNG at the host path. Simulator apps can write to host paths.

Without a path, the PNG comes back in the reply as base64. A device app uses this form:

```text
snapshot
{"ok":true,"png":"iVBORw0KGgo…","ms":39.2,"size":[466,678]}
```

If no window of the app is in the foreground, the reply is `{"ok":false,"error":"no visible window","applicationState":1,"sceneStates":[1]}`, with the `UIApplication` and `UIScene` activation states.

## ui

```text
ui
{"ok":true,"elements":[{"label":"Today","value":"","identifier":"","traits":["header","text"],"frame":[16,120,95,41]}, …]}
```

Visible accessibility elements, sorted top to bottom, then left to right. Frames are in points. The first `ui` or `tap` turns accessibility on and waits 500 ms for SwiftUI to build its tree.

## tap

```text
tap Write the agent
{"ok":true,"element":{"label":"Write the agent","value":"","identifier":"","traits":["button"],"frame":[16,208,370,52]}}
```

Activates the element whose label or identifier equals the argument, or else the first whose label contains it. A table or collection view cell is selected through its view, as a tap selects it. A control that does not activate for accessibility, such as a navigation bar's back button, gets its tap action. On macOS, `ui` and `tap` cover every visible window of the app, front to back. A button or link is pressed with `accessibilityPerformPress`, also one in a table row. Another view in a table row selects the row, and other elements are pressed. Frames are in points from the top-left corner of the app's front window, title bar included.

## point-next

```text
point-next
{"ok":true}
point-next
{"ok":true,"request":{"id":1,"text":"make it say Love","element":{"label":"Like","value":"","identifier":"","traits":["button"],"frame":[24,90,52,24]},"classes":["_TtC4Desk18ListViewController"],"png":"iVBORw0…"}}
```

A listener sends this twice a second: `swapify listen`, or the MCP server as a channel into a Claude Code session. The app shows its point button while a listener asks, and for 5 s after. Until the first `point-next`, the app shows nothing of it. A reply has a request once a person has picked an element in the app and sent what should change, and only once. `element` is as `ui` describes it, or null when the person picked no element, which is the screen as a whole. `classes` are the runtime names of the app's classes around the element, innermost first: its views and view controllers, and SwiftUI hosting views, whose names have the type of the view they host. `png` is the screen as in `snapshot` with no path, with the element framed.

## point-status

```text
point-status 1 working Editing DetailView.swift
{"ok":true}
point-status 1 done The Like button says Love now.
{"ok":true}
```

`point-status <id> <state> <text>` shows in the app how request `id` goes. The state is `working`, `done` or `failed`. After `done` or `failed`, the request is over. A request id that is not in progress, for example after a launch, gets `ok` false. A listener sends a `working` status at least every 2 s while the agent works: when none comes for 5 s, the app takes the request as failed.
