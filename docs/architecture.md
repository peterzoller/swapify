# Architecture

swapify makes Swift edits live in a running iOS Simulator app, and the same steps work on an iPhone (section 10) and in a macOS app (section 14). This document describes each step and the Swift ABI structures it touches. Symbol names, offsets, and measurements are from Xcode 27.2, Swift 6.4, and the iOS 27.2 simulator on Apple silicon.

```text
 host (swapify CLI / MCP server)                         simulator app process
 ─────────────────────────────────                       ──────────────────────────────────────
 Edit TaskListView.swift
   │
   ├─ swift-frontend -c -primary-file TaskListView.swift   (the build's own command)
   ├─ clang -dynamiclib -undefined dynamic_lookup
   │
   └─ "load /…/patch.dylib" ──── 127.0.0.1:port ────▶  SwapifyAgent
                                                           ├─ dlopen
                                                           ├─ layout guard  ($s…Mn)
                                                           ├─ new → old     ($s…Ma $s…vau $s…Wl $s…Wa
                                                           │                 $s…Wvd $s…WP)
                                                           ├─ old → new     ($s…TX chain roots)
                                                           ├─ @objc methods ($s…To thunks)
     "refresh" ───────────────────────────────────────▶   ├─ AGGraphInvalidateAllValues per view graph
                                                           ├─ UIKit: rebuild touched view controllers
     "snapshot" / "ui" ───────────────────────────────▶   └─ drawViewHierarchy, accessibility tree
```

## 1. Build

`swapify run` builds the app's Debug configuration into `.swapify/DerivedData` and passes four settings on the `xcodebuild` command line. The project is not changed.

| Setting | Why |
|---|---|
| `OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -enable-implicit-dynamic` | Makes every Swift function dynamically replaceable (section 4). |
| `EMIT_FRONTEND_COMMAND_LINES=YES` | Prints each `swift-frontend -frontend -c …` job into the build log. swapify maps every `-primary-file` to its command. |
| `COMPILATION_CACHE_ENABLE_CACHING=NO` | Cached builds pass `llvmcas://` inputs that a single-file compile cannot read. |
| `ARCHS=arm64` | One slice: the simulator runs the host architecture. |

With `-enable-implicit-dynamic`, each function gets a prologue. This is the IR for a free function `report(_:)` at `-Onone`:

```llvm
@"$s3App6reportyySSFTX" = global %swift.dyn_repl_link_entry { ptr @"$s3App6reportyySSF", ptr null }

define swiftcc void @"$s3App6reportyySSF"(i64 %0, ptr %1) {
entry:
  %8 = call ptr @swift_getFunctionReplacement(ptr @"$s3App6reportyySSFTX", ptr @"$s3App6reportyySSF")
  %9 = icmp eq ptr %8, null
  br i1 %9, label %original_entry, label %forward_to_replaced
forward_to_replaced:
  tail call swiftcc void %8(i64 %0, ptr %1)
  ret void
original_entry:
  ; the function body
```

`swift_getFunctionReplacement(root, self)` returns null when `root->implementationFunction == self`, and the function runs its own body. Otherwise it returns the stored pointer, and the function tail-calls it (`stdlib/public/runtime/FunctionReplacement.cpp`). The chain root `$s…TX` is a `{ implementationFunction, next }` pair in writable `__DATA,__data`. Roots exist for local and `private` symbols too.

The same flag makes the type checker wrap every opaque `body` result in SwiftUI's `DebugReplaceableView` type eraser. A reloaded `body` can therefore return a different view type without breaking callers that cached the opaque type's metadata.

The cost is one runtime call per function call: 7% in a call-heavy micro benchmark at `-Onone`, and no inlining at `-O`. swapify uses Debug builds only.

## 2. Patch build

`swapify reload File.swift` compiles that file, and the other files changed since the last build that its patch needs (section 11). Each compile rewrites the build's own frontend command for its file (`CompileCommand.patch`), and they run in parallel:

- The file stays the only `-primary-file`. Other primary files of the same batch job become plain inputs.
- `-o`, `-emit-*-path`, `-serialize-diagnostics-path`, `-index-*`, and the supplementary output file map are dropped, and a new `-o` is added.
- The file keeps its path. The mangled name of a `private` declaration contains a discriminator derived from the file name, so the patch's `private` symbols match the app's.

Each file compiles to LLVM IR, without debug info (`CompileCommand.patchIR`), which gets metadata slots (section 5), and the clang next to `swift-frontend` compiles the IR to an object. On a SwiftUI view file that costs about 30 ms more than compiling straight to an object. The objects are linked into one dylib with the same clang, as `-dynamiclib -undefined dynamic_lookup`. References to the rest of the app stay undefined and bind to the running process at `dlopen`. The linker signs the dylib ad hoc, which the simulator accepts. Every attempt gets a new directory, because `dlopen` of a path that is already loaded returns the old image.

Measured on a SwiftUI view file: compile 230 ms, link 210 ms.

## 3. The agent

`SwapifyAgent.dylib` is inserted at launch with `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES`. `simctl` passes `SIMCTL_CHILD_*` variables into the app without the prefix. The agent's constructor:

1. Reads the symbol table of every image in the app bundle, local symbols included: the executable, `<App>.debug.dylib` (Xcode 16 and later builds Debug apps as a stub executable plus that library), and the embedded frameworks. A macOS bundle has them in `Contents/MacOS` and `Contents/Frameworks`. A framework that the app loads later is read at the next `load`.
2. Starts a thread that serves the line protocol ([protocol.md](protocol.md)) on `127.0.0.1:$SWAPIFY_PORT`. The CLI picks a free port per launch. Simulator apps share the host's network stack, so every process on the Mac can reach that port: each connection must first send the launch's token (`SWAPIFY_TOKEN`).

On `load <path>` the agent runs `dlopen` and reads the patch's symbols on its own thread, then runs sections 4 to 6 in order on the main thread, before any patch code can run. So no code of the app's main thread, such as a view update, runs between two writes and sees half a patch. A thread of the app's own can still be in the middle of a function while its callee changes, as with any hot reload. Before old code can reach the patch (section 4), the agent puts a memory barrier after the writes of section 5: a thread on another core that reads a new chain root then also reads the new slots and offsets.

## 4. Old callers run new code

For each chain root `$s…TX` in the patch whose function the app has, the agent finds the root with the same name in the app and in every earlier patch, and copies the patch root's `implementationFunction` into it. From then on, every entry into the old function forwards to the new body:

- direct calls and calls through the GOT;
- class vtable dispatch, because the vtable points at the old function, whose prologue forwards;
- protocol witness thunks, which call the concrete function;
- `private` functions, because their roots are in the symbol table.

The new function reads its own root, which still points at itself, so it runs its body. A second patch updates the app's roots and the first patch's roots.

A function that only patches define, one of a type that is new since the build, is not forwarded: each patch keeps its own copy (section 11).

`@objc` members have no chain root, so UIKit's calls through `objc_msgSend` need a second path (section 13).

## 5. New code keeps old types

The patch is a compilation of the whole file, so it defines its own copy of every type, static, and conformance in it. Left alone, the new code would allocate instances of a second `TaskModel` class, read a second copy of every `static let`, and show SwiftUI a second `TaskRow` type. SwiftUI would then rebuild that subtree and drop its `@State`, and `as?` casts between old and new instances would fail.

So the patch is pointed back at the app:

| Patch symbol | Action | Effect |
|---|---|---|
| `$s…Ma` type metadata accessor | Overwritten with `ldr x16, #8; br x16; .quad <app accessor>` | New code and mangled-name lookups get the app's metadata |
| `$s…vau` global and static addressor | Same jump | New code uses the app's storage for globals and `static` properties |
| `$s…Wl`, `$s…Wa` witness table accessors | Same jump | New code gets the app's conformances |
| `swapify.meta.$s…N` metadata slot | The app's metadata stored in it | Code that names a type's static metadata directly reads it from this slot (see below) |
| `$s…Wvd` field offset | Copied from the app | Field offsets of types whose layout depends on resilient types are set when the metadata initializes. The patch's metadata never initializes. |
| `$s…WP` protocol witness table | Copied word by word from the app | The table names the app's conformance descriptor. Its function entries are the app's witness thunks, which reach the new code through section 4. |

A struct or enum with a fixed layout has static metadata, `$s…Mf`, with `$s…N` at its address point, and code may name it directly instead of calling the accessor. A private `ViewModifier` with `Double` fields, passed to `.modifier(_:)`, is an example. The patch's copy is then a second type, which SwiftUI cannot cast to the app's (issue #7). So before the patch is compiled, every reference to static metadata that is an instruction's operand becomes a load from a slot that holds the patch's own metadata (`MetadataSlots.swift`), and the agent stores the app's metadata in each slot whose type the app has. A type new since the build keeps its own. A reference inside an aggregate constant, such as the accessor's own return value, stays, and the accessor's jump covers it.

A witness table has one word for the conformance descriptor and one per protocol requirement. The agent reads `NumRequirements` at offset 16 of the protocol descriptor that the conformance's relative indirectable pointer names.

The jumps are written to a private copy of the code page (`vm_protect` with `VM_PROT_COPY`), then the page gets its protection back and the instruction cache is flushed. A constant page that a copy goes to gets its protection back too. Simulator processes are ad hoc signed and not hardened, so this is allowed. A device does not allow it.

An accessor of 16 bytes or more gets the jump above, which reaches any address. Some are 12 bytes: the addressor of a static with a constant initial value is `adrp, add, ret`. It gets `adrp x16, <page>; add x16, x16, <offset>; br x16`, which reaches 4 GB either way, and a patch loads within that of the app. If an accessor, a slot or a copy cannot be written, the agent rejects the patch before any old code points at it (`needsRebuild`): a patch that kept its own copy would run with two values of one static, or two types.

dyld never unloads an image that contains Swift or Objective-C, so each reload stays mapped: 65 KB for a small view file, 1.5 MB for a large reducer file. The Objective-C runtime logs `Class … is implemented in both`, which is expected.

## 6. The layout guard

New code runs on objects with the old layout, so a patch must not change stored properties or a class vtable. Two checks see to that.

**On the Mac, before anything is linked or loaded** (`LayoutGuard.swift`, on every platform). After a build, swapify keeps a copy of each reloadable file in `.swapify/originals/`. A file written after the build started gets none: nobody knows which of its texts the build compiled. The first reload of a file compiles its copy to IR, once per build, beside the edit, with the module's other files as their copies too. So the result is the layout the app has, whatever was edited, moved or deleted since. For each type that a file as built and an edit both define, in any two files of the patch, the guard compares the field records (name, `let` or `var`, type) and the type descriptor, which holds a class's vtable in order, with each method's symbol. A direct and an indirect symbolic reference to one type are equal. A patch that fails is not linked, so it never runs `dlopen`: no category of it replaces a method, and nothing of it is registered.

**In the app, after `dlopen`, in the simulator and on macOS** (`Agent/Patch/Layout.m`). The agent compares every nominal type descriptor `$s…Mn` in the patch with the app's, following `swift/ABI/Metadata.h`:

- Classes (kind 16): `NumImmediateMembers` at offset 32 (vtable entries), metadata bounds, field count, field offset vector offset, and the superclass's mangled name at offset 20. A class with a resilient superclass, such as a subclass of `UIHostingController`, has a relative pointer at offset 24 where other classes have a size; that word is not compared.
- Structs (17) and enums (18): field count and field offset vector offset, or payload and empty case counts.
- Every field record: name, `let` or `var`, and mangled type name. Symbolic references in a type name point into different images, so they compare by the referenced descriptor's name and the names of the contexts around it, up to the module. A direct reference (`0x01`) and an indirect one (`0x02`) to the same type are equal: the linker chooses one or the other.

This second check is coarser: it does not see a reordered vtable. It is there for what the first cannot compare: a file with no copy from the build, and a type that moved in from a file that is not in the patch. If it finds a difference, the agent patches nothing and replies `needsRebuild` with the type and the reason. That dylib stays loaded but inert, because nothing points at its code.

A device patch has no descriptors of its own (section 10), so there the first check is the only one, and it does not load what it cannot check: a file with no copy from the build, or a type of the app that the patch defines in a file it was not built in.

In the simulator and on macOS, a refusal for a class then tries section 12.

## 7. SwiftUI redraw

Replacing a `body` does not tell SwiftUI to evaluate it again. `SwiftUI.AppPreviewHost.invalidateEverything()`, which Xcode Previews uses, does this inside the graph host's update group:

```text
GraphHost.incrementPhase()
AGGraphInvalidateAllValues(GraphHost.graph)
GraphHost.emptyTransaction(Transaction())
GraphHost.flushTransactions()
```

The agent repeats this for every `_UIHostingView` in the app's windows, but skips `incrementPhase()`. A new view phase is what resets `@State`. It also calls `DebugReplaceableView.invalidateEverything()`, which only clears the lazy container cache. All functions are exported from SwiftUI, SwiftUICore, and AttributeGraph. The agent calls them through `dlsym` with Swift's calling convention. Clang's `swiftcall` attribute with a `swift_context` parameter puts `self` in `x20`. A full refresh takes 2 to 30 ms.

If a future iOS renames these functions, `ping` reports `"swiftUIRefresh": false`, reloads still apply, and views redraw on their next state change.

The agent also posts `SwapifyDidReload` with the generation in `userInfo`, and `INJECTION_BUNDLE_NOTIFICATION`, which keeps Inject's `@ObserveInjection` working. UIKit screens refresh by themselves (section 13).

## 8. Verification

After a reload the CLI asks the agent for two things:

- **Snapshot.** The agent renders the foreground windows with `drawViewHierarchyInRect:afterScreenUpdates:YES` at 1x. This applies pending updates first, so no delay is needed after the refresh. It takes about 46 ms and gives a 402 × 874 PNG, about 480 image tokens for a model.
- **Changed or not.** While the patch compiles, the CLI takes a screenshot on a second connection, and loads the patch only once it has it: the agent serves one connection at a time. The reload's own screenshot is then compared with it by SHA-256, because the agent renders the same pixels to the same PNG bytes. If they are equal, the result says that the screen did not change. A one-point spacing change counts as a change.
- **Visible text.** SwiftUI builds its accessibility tree only while accessibility is on, so the agent calls `_AXSApplicationAccessibilitySetEnabled(1)` once, then walks the accessibility containers of every window. Elements are sorted by frame, because tree order can lag behind the screen. `tap` calls `accessibilityActivate` on the element whose label or identifier matches. If the element does not activate, a table or collection view cell under it is selected through its view's delegate, and a control under it gets its tap action.

## 9. Timings

Warm reload of a SwiftUI view file on an M-series Mac with Xcode 27.2:

| Step | Time |
|---|---|
| Compile one file | 230 ms (a 495-line TCA reducer: 9.6 s) |
| Link | 210 ms |
| `dlopen` and patch | 3 to 14 ms (the first patch of a process: about 800 ms) |
| SwiftUI refresh | 2 to 30 ms |
| Snapshot and visible text | about 60 ms |
| Total | 506 to 543 ms |

`swapify run` reloads one unchanged file right after launch, so the agent's first real edit does not pay the cold `dlopen` cost.

## 10. On a device

`swapify run --device` runs the same loop against an app on a connected iPhone, with no debugger attached. Three things differ, because iOS on a device does not let a process write or create code pages, and the app is on another machine. [docs/research/spikes](research/spikes) has the measurements behind each choice.

**Build and launch.** The device build adds `-Xfrontend -enable-private-imports` to the reload settings, so the app exports every declaration, `private` ones included, and uses the project's own signing. After the build, the CLI records what the app's images export (`dyld_info -exports`, the debug dylib included) and copies each reloadable file into `.swapify/originals/`. At launch it signs the device agent with the identity that signed the app, copies it into the app's `tmp/` with `devicectl device copy to`, and launches the app with `DYLD_INSERT_LIBRARIES`, `SWAPIFY_PORT`, and a new `SWAPIFY_TOKEN`. iOS loads a library from the app's data container if the app's own team signed it. A `devicectl … --console` stays attached to the app, detached from the terminal: it writes the app's output to `.swapify/console.log` and holds the CoreDevice tunnel open, which closes within seconds without a client.

**Binding instead of jumps.** A device patch is compiled to LLVM IR with the build's own command, and `PatchBinder` rewrites it before clang compiles it. Every symbol the app exports, except chain roots, becomes an external declaration: type metadata, type and conformance descriptors, witness tables, field offsets, static storage, and the accessors and addressors. Code that names a type's metadata directly gets the app's `$s…N` instead. The patch keeps only the new bodies, its chain roots, and what they use, plus the types and conformances that are new in the edit. dyld binds the rest to the app when the agent `dlopen`s the patch, so section 5 needs no jumps and no copies: the agent only copies chain roots, which are data. The CLI signs each patch with the app's identity and sends its bytes over the socket (`put`), since the app cannot read the Mac's files.

**The layout guard runs on the Mac only.** A bound patch has no type descriptors of its own, so the agent cannot compare layouts. The check of section 6 on the Mac is the only one, and it is strict: a file whose copy from the build is missing or does not compile is not loaded, and neither is a type of the app that the patch defines in a file it was not built in.

**The connection.** The agent listens on every interface of the device, and the CLI connects to the device's CoreDevice tunnel address, an encrypted link over the cable or the network, never the Wi-Fi address. Every connection must first send `auth <token>` within 2 s. The token is 128 random bits per launch, kept in `.swapify/session.json` with mode 0600. The CLI reads the tunnel address at launch, and reads it again once if a connection fails. A device app answers only while it is in the foreground and the phone's screen is on, so the device agent keeps the screen on while the swapify-launched app runs (`idleTimerDisabled`); locking the phone by hand still works.

## 11. New files

A Swift file that the build did not compile has no frontend command of its own. On its first reload it borrows the command of the nearest file that the build compiled: a file in the same folder, else in the nearest parent folder, up to the directory with `swapify.json`. `.swapify/session.json` keeps the record (`borrowed`). The new file is added to that command's inputs and compiled as the primary file. A command with a `-filelist` gets a copy of the list with the new file in the patch directory, because the frontend refuses file inputs next to a file list. From then on, every patch compile in that module gets the module's new files as inputs, so the files the build compiled can use the new types.

The app has none of a new file's types, so they need different rules from the app's own types:

- **The changed set.** The changed files are those reloaded since the last build (`changed`), and the new files. A type that is new since the build can only be used by these files, and the code that creates such a type and the code that reads it must come from the same patch, so that they agree on its layout. Its stored properties may change from one patch to the next.
- **Which of them a patch compiles.** Compiling all of them at each reload is always right, and costs the compile time of the slowest of them every time: one large file, edited once, would slow every later reload until the next build. So when a patch is loaded, swapify records for each of its files (`FileLinks.swift`, in `.swapify/links/`) a digest of its text, the symbols it defines that the file as built does not, and the symbols and types it uses. A later patch compiles the files it was asked for, then, in rounds, each other changed file that is linked to one of them: one of the two uses a symbol that only the other's patch has. A file whose edits changed function bodies and nothing else is linked to no one. Three cases compile more. A file with no record, or with another text than its record, is always in the patch. A file with types that are new since the build, and a text that no loaded patch has, brings every changed file with it: code elsewhere can use such a type's layout with no symbol to show for it, such as a field read or a vtable call. And the files of a patch with side fields (section 12) get no records, so they are in every later patch: the rewrite must see every file that could reach such a class's fields.
- **No jumps, no forwarding, no guard.** The agent finds no metadata accessor, field offset, or witness table of such a type in the app, so section 5 leaves the patch's own copy alone. Section 4 does not forward an earlier patch's copy of its functions to the new patch. Forwarding ran new code on values that an earlier patch had laid out, which showed wrong values or crashed. The layout guard compares only types the app has.
- **On a device**, a new file has no copy in `.swapify/originals/`, so the Mac's layout guard skips it. The bound patch keeps the new types' definitions, because the app does not export them. The files of one patch are bound together: a definition that one file's IR declares and another file's IR defines is kept in the file that defines it. The metadata of a new view, `$s…VN`, is an example: only the files that use the view name it.

`swapify run` builds the project again and clears the changed set. A synchronized folder adds the new files to the target, and they get commands of their own. With classic groups the build does not compile a new file, and `swapify run` prints `X.swift is not in the target; add it in Xcode.` swapify does not edit the project.

Measured with Examples/Showcase on a 14-core Apple silicon Mac: a reload of `TaskListView.swift`, with small new view files in the changed set. Each value is the median of 5 reloads, from two runs.

| Changed files | Edit to verified screen |
|---|---|
| 1 | 494 and 510 ms |
| 3 | 437 and 449 ms |
| 6 | 445 and 448 ms |

## 12. New stored properties of a class

In the simulator and on macOS, when the layout guard finds that a class changed, the CLI takes the patch's IR through the side-field rewrite (`JumpPatch`, `SideFields.swift`) instead of linking it as it is. The guard runs before the link, so the patch that it refused is never built or loaded. Objects the app made keep their layout, and each new stored property of a class lives beside the object, in memory attached to it as an associated object (Agent/Patch/SideFields.m). Every file of the patch is compiled to IR and to SIL, and the file as built (from `.swapify/originals/`) to IR. Then the IR of every file is rewritten:

- **Field accesses.** Code reaches a stored field of a class with one instruction, `getelementptr inbounds %T…C, ptr %object, i32 0, i32 <element>`. The class's struct type goes back to the built layout, superclass fields first. An access to an existing field gets its built element. An access to a new field calls a helper that returns the field's address in side storage. On an object the app made, the first access stores the property's initial value there (`…vpfi`). A designated initializer (`…fc`) stores the first value of its own object itself. Until the first value is stored, other threads that reach the field wait. The storage key carries the field's type, so a later edit that retypes a side field gets new storage. The storage's size, alignment and destroy function come from the field type's value witnesses, through the mangled type name in the field descriptor.
- **Vtable calls.** Class metadata puts the field offset vector before the vtable, so a new stored property moves the slot of every method of a non-final class. In IR, a vtable call is a load of the isa, a `getelementptr` with the slot, and a load marked `!invariant.load`, and nothing names the class. The file's SIL does: each `class_method` names the class and the member, and a member is its name and its type, because overloads share a name. The two are matched in order, function by function. A call to an existing member gets the member's slot as built, read from the full metadata (`$s…Mf`) in the built IR. A call to a new member becomes a direct call to the patch's implementation: no class the app was built with can override a member it has never seen. A method added to or removed from a non-final class takes this path even when no stored property changed: the remaining members get their built slots, and code outside the patch keeps calling a removed method's old body.

The agent then loads the patch with `load-side`, which skips the layout guard for those classes. The rewrite refuses, and the edit needs a rebuild, whenever it cannot prove the objects stay valid: a field whose type, `let` or `var`, or order changed; a new field that the struct type does not cover, behind a field of a resilient type such as `Published<Int>`; a new property without an initial value, or one returned indirectly; a new member that a class in the patch overrides; a vtable call whose SIL and IR do not match, or a class whose moved slots no call matched; a subclass in a file outside the patch, or a new class in the patch that subclasses a changed one; a key path to a stored property of a class, which holds the field's offset inline; a changed superclass, or one in another module. Structs keep needing a rebuild: a copy of a struct has no identity to attach storage to.

Measured on Examples/Showcase in the simulator: adding `var taps = 0` to `TaskModel` and showing it took 1587 ms from edit to verified screen, the guard's refusal included. A plain view edit right after it took 480 ms. docs/research/spikes/06-side-fields has the derivation, a macOS harness, and the measurements behind each rule.

## 13. UIKit

UIKit calls a view controller's `viewDidLoad`, a data source's `tableView(_:cellForRowAt:)` and a button's action through `objc_msgSend`. Each `@objc` member, written or implied by an override or an Objective-C protocol, has an Objective-C thunk `$s…To`, and the class's method list points at the thunk. `-enable-implicit-dynamic` gives these members no chain root, so section 4 alone leaves UIKit running the old bodies.

**Methods.** The agent keeps every `$s…To` symbol of the app and of each patch. A thunk's symbol starts with the mangled name of its class, and the Swift runtime finds the class by that name (`swift_getTypeByMangledNameInContext`). So the class can be nested, private, or have a name of its own for Objective-C (`@objc(Name)`), and an extension of a UIKit class resolves to that class. For each class that has a thunk in the patch, the agent walks the app class's method list and its metaclass's. A method whose implementation is a thunk of the app or of an earlier patch gets the patch's thunk of the same name (`method_setImplementation`). The patch's thunk calls the new body. `dealloc`, `.cxx_destruct` and `.cxx_construct` keep the app's. In the simulator, a method new in the edit, such as a new action, is added from the patch's own copy of the class in `__objc_classlist` (`class_addMethod`). This runs before field offsets are copied, because reading a class's methods realizes it, and realizing a class with an Objective-C superclass sets its field offsets. On a device, `PatchBinder` keeps the thunks although nothing in the patch calls them. A device patch registers no classes, so a new `@objc` member of an app class needs a rebuild there, and `load` refuses it.

**Screens.** A UIKit screen is what `loadView` and `viewDidLoad` built, with the code of that moment. After `refresh`, the agent finds every view controller that the patch touches: its class or a superclass is in the patch, or a view of a patched class is in its view tree. A view of a patched class that implements `injected()` gets that call, and its view controller is then not touched by it: the view updated itself. Navigation, tab, split and page controllers keep their views, because they own their children's. A hosting controller (`UIHostingController`, or a subclass) keeps its view too: SwiftUI redraws it (section 7), and a new hosting view would start with new `@State`. Then, for each other one that is not inside another one:

- If it implements `injected()`, as with InjectionIII, it gets that call and nothing else.
- If it is in a transition, it is rebuilt when the transition completes.
- If its view is on screen, the view is built again in place. The agent records the view's superview, index, frame, autoresizing mask and the constraints the app made that pin it. It removes the child view controllers whose views are inside, calls `viewWillDisappear` and `viewDidDisappear`, sets `view = nil` and calls `loadViewIfNeeded`, so the view controller's own `loadView`, nib or storyboard, and `viewDidLoad` run with the new code. The new view takes the old one's place and constraints, then `viewWillAppear` and `viewDidAppear` run. The disappear calls come first, so an observer or a timer that `viewWillAppear` starts and `viewWillDisappear` stops does not double at each reload.
- If its view is loaded but off screen, deeper in a navigation stack or in another tab, the view is unloaded. UIKit loads it with the new code when it shows it again.

The view controller object stays, so its properties, its place in the navigation stack and the app's data are kept. Navigation, tab, split and page controllers are not rebuilt, because they own their children's views. Views of patched classes then get `setNeedsLayout` and `setNeedsDisplay`, and table and collection views whose data source or delegate is patched get `reloadData`.

A reload of Examples/Notes, a UIKit app built in code, rebuilds the list in 2 to 7 ms. scripts/e2e-uikit.py checks an override, a data source method, a custom view, a pushed screen that stays pushed, a new action, and a compile error.

## 14. macOS

`swapify run --mac` runs the simulator's route against a macOS app. A macOS process may write a private copy of a code page as a simulator process may, so new code keeps old types through the same jumps and copies (section 5), and the layout guard and side fields run in the app as in the simulator. docs/research/spikes/07-macos has the measurements.

**Build and launch.** The build uses `-destination platform=macOS,arch=arm64` and the reload settings, plus `ENABLE_APP_SANDBOX=NO` and `ENABLE_HARDENED_RUNTIME=NO`. Xcode's macOS app template turns the sandbox on, and a sandboxed app cannot listen on `127.0.0.1`. A team-signed build with the hardened runtime makes dyld ignore `DYLD_INSERT_LIBRARIES` without a message. Both are build settings, so the project does not change; an ad hoc build never gets the hardened runtime. The CLI quits the copy that the last launch started, then opens the app through LaunchServices with `open -n --env DYLD_INSERT_LIBRARIES=… --env SWAPIFY_PORT=…`, which keeps both variables. Patches link against `lib/swift/macosx`.

**The agent.** `SwapifyAgent-macos.dylib` is the same agent built against AppKit. `SWP_ON_MAC` is true in the simulator and on macOS, where the app can read the Mac's files, listen on `127.0.0.1` and write code pages.

- The SwiftUI redraw walks each window's view tree for `NSHostingView`s, and gets each one's graph through `NSHostingView.viewGraph` (`$s7SwiftUI13NSHostingViewC9viewGraphAA0dF0Cvg`). The `GraphHost` functions are those of section 7.
- `@objc` methods are replaced and added as on iOS (section 13).
- The AppKit refresh (Agent/Refresh/AppKitRefresh.m) rebuilds the touched `NSViewController`s as section 13 rebuilds UIKit ones. Which view controllers a patch touches is one piece of code for both toolkits (Agent/Refresh/TouchedViewControllers.m). `NSViewController.view` accepts nil, and `loadViewIfNeeded` then runs `loadView` and `viewDidLoad` with the new code. A window's content view controller gets its new view through `NSWindow.contentView`. A pane of an `NSSplitViewController` is an arranged subview that only the split view controller manages, so its split view item is removed and inserted again at its index, and the dividers go back to where they were. Split, tab and page view controllers themselves are not rebuilt, and neither is a hosting controller. AppKit makes the appearance calls that UIKit leaves to the agent: `viewWillAppear` and `viewDidAppear` when the new view enters the window, and all four calls for a split view pane that leaves and comes back. So the agent calls only `viewWillDisappear` and `viewDidDisappear`, before it unloads a view that is not a pane's. Table, outline and collection views whose data source or delegate is patched reload their data.
- The inspector (Agent/Inspect/AppKitInspector.m) reads the accessibility tree of every visible window of the app, in the app's own process, from the key window back. `NSApp.orderedWindows` has no panels, so a sheet, a popover and a panel come from `NSApp.windows`, each in front of the window it is attached to. Scroll and table views give their children through the older `accessibilityAttributeValue:` API, and a table reaches each cell through its rows and its columns, so each node is visited once. SwiftUI builds a hosting view's elements only once an accessibility client asks, so `ui` and `tap` first set `NSHostingView.accessibilityEnabled` on every hosting view that does not have it. Frames are in points from the front window's top-left corner, title bar included. `tap` presses a button or link with `accessibilityPerformPress`, also one in a table row. For another element in a table row it selects the row, as a click does, and it presses anything else. The snapshot renders the window's frame view at 1x with `cacheDisplayInRect:toBitmapImageRep:`.

**The Gatekeeper scan.** macOS scans every library once before its first load: `syspolicyd` logs `GK Xprotect results` and `AppleSystemPolicy` allows it. A patch is a new file every time, so `dlopen` takes about 250 ms on the Mac, against 3 to 14 ms in the simulator, whose processes are not scanned. A file that was loaded once loads in 0.2 ms. On Examples/Desk, a reload of one file takes 0.8 to 0.9 s.

scripts/e2e-mac.py checks Examples/Desk, an AppKit list and a SwiftUI detail in a split view: a `viewDidLoad` edit, a table data source edit, a custom view, a SwiftUI edit with `@State` kept, a new stored property of the `@Observable` store, a new action, and a compile error.

## 15. Point and ask

Point and ask turns the running app into the place where a change starts. The agent in the app shows a button only while a listener asks for requests with `point-next` (docs/protocol.md), so an app with no listener has nothing of it. A listener is `swapify listen`, or the MCP server as a channel into a Claude Code session. The button is in a window of its own above the app's (UIKit), or in a panel attached to the app's main window (AppKit), which takes no touch or click outside its controls. The inspector, the snapshot and `ui` leave these windows out, so a coding agent never sees them.

A tap on the button starts pointing. The agent reads the app's visible accessibility elements, the same ones `ui` lists, and frames the smallest one under the finger or the mouse, or the whole screen where there is none. When the person picks one, the agent takes the screenshot with the element framed, before the keyboard covers the screen, and names the app's classes around it: each view and view controller of the app, and SwiftUI hosting views, whose class names have the type of the view they host. A class is the app's when its image is not in a system folder. A text field asks what should change. The request waits in the app until the listener takes it.

The listener runs the coding agent in the project's folder with a prompt: the person's words, the element, the demangled class names, the screenshot's path, and how the change reaches the app. Claude Code runs in print mode and writes each step as a line of JSON; the listener turns its tool uses into steps such as `Editing DetailView.swift`, and sends each to the app with `point-status`, at least every 2 s. The agent's edits reach the app as any edits do: the Claude Code hook reloads each one, so the app changes while the person watches. When the agent is done, the listener reloads the Swift files that it changed if the app's generation did not move, which is the case for an agent with no hook or MCP server. Then the app shows the agent's one-sentence answer.

The channel gives the request to a Claude Code session that is already open, instead of to a new agent. Claude Code starts the MCP server as a channel when its command line names `server:swapify` after `--dangerously-load-development-channels` or `--channels`. The server reads that command line from its parent process, because Claude Code tells a server nothing else. As a channel, the server opens connections with `initialize` only, declares the `claude/channel` capability, and asks the app for requests on a thread of its own. It sends each request into the session as a channel message with the same prompt, and tells the app that Claude is working. Claude ends the request with the `answer` tool, which reports `done` or `failed` to the app. The server sees none of Claude's steps: the person sees them in the session, and the hook reloads each edit.

## 16. Eval

`swapify eval` compiles Swift code as a new file of the app's module and runs it once. The file is the code inside a function that returns `Any`, below the imports of the module's file whose command it borrows and the code's own imports, with a `@_cdecl` entry of a name used once. The entry runs the function under `MainActor.assumeIsolated` and returns its value as text, as `dump` writes it. A single expression is the function's value. Statements without a `return` fail with "missing return", and compile once more with `return ()` at their end. The code's own lines keep their numbers in the file, so an error becomes `eval:<line>:<column>`.

The file goes through the patch pipeline as a new file does (section 11), with the command of the first file of the app's module, or of `--in <file>`. Nothing of it joins the session: `ChangedSet` compiles it with the changed files it needs and saves nothing. The agent loads the patch with `load`, then runs the entry with `call` (docs/protocol.md). When the patch also brought other changed files up to date, the agent refreshes after the call, as after a reload: without it, a view whose code the patch replaced stops updating. Then the CLI compares the screen with the one before (section 8), and returns the screenshot and the visible text only if it changed.

`instances(of: T.self)` in the code calls the agent's `swapify_instances` (Agent/Instances.m). It walks the app's heap as lldb's heap tools and FLEX do: each malloc zone, locked, lists its blocks in use, and a block of at least the class's instance size whose first word is the class is an object of it. The first word is the metadata pointer itself for a Swift object, and the isa under `objc_debug_isa_class_mask` for an Objective-C one. Nothing allocates while a zone is locked. A model that only SwiftUI state holds has no other way in.

## 17. The app's log and crashes

Each launch sends the app's standard output and standard error to a new `.swapify/console.log`: `simctl launch --stdout --stderr`, `devicectl … --console`, or `open --stdout --stderr`. The launch sets `OS_ACTIVITY_DT_MODE`, so `Logger`, `os_log` and `NSLog` lines are copied to standard error too, as under Xcode. The agent makes standard output line-buffered when it loads: to a file or a pipe, C buffers it in blocks, and a `print` would arrive only when the buffer fills.

A result shows the lines written since the last result, which `.swapify/console.shown` counts in bytes. The agent's own lines are left out, and so are the loader warnings that turning accessibility on causes. The date and the process before a `Logger` or `NSLog` line go, a `Logger` copy of the line just before it goes, and each line comes once, where it first came, with its count: a view's body runs once for each of its hosting views in one reload.

The agent installs a handler for SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGILL and SIGFPE, on a stack of its own for the main thread (Agent/Crash.m). It writes `[swapify] crash: <signal>` and a `[swapify] frame` line for the crashed thread's program counter and each return address up the frame records, each with its image's base, the nearest symbol and the image's path. Then it puts back the handler from before and returns: a fault runs again and crashes as it would have, and `abort` raises again. When a command finds no app to answer, the CLI reads the end of the log: Swift's fatal error or the uncaught exception, and the first frame in the app's own code, a file of the app bundle or a patch. `atos` gives the line of code from the build, which has DWARF in its object files. A patch is compiled without debug info, so its frame gets the function, and the file from the patch's IR.

## 18. Code map

The CLI (`Sources/swapify`) and the MCP server parse input and write output. The work is in `SwapifyCore`, in a few modules with small interfaces:

| Module | File | What it does |
|---|---|---|
| `AppControl` | App/AppControl.swift | What a person or a coding agent does with the app apart from a reload: where a run goes, run, launch, screenshot, elements, tap. The CLI and the MCP server both call it. |
| `Launcher` | App/Launcher.swift | The build, and the launch, which is one sequence for every place. |
| `LaunchPlatform` | App/LaunchPlatform.swift | What differs between the places an app runs in: the install and the start. `SimulatorLaunch`, `DeviceLaunch` and `MacLaunch` are the three. |
| `Agent` | App/Agent.swift | The client of the in-app agent: `ping`, `load`, `call`, `refresh`, `snapshot`, `elements`, `tap`. Only this file knows the wire protocol, and whether a file goes to the app as a path or as bytes. |
| `Session` | Project/Session.swift | The last build (`build`) and the app that was launched last (`launch`), stored in `.swapify/session.json`. Each launch makes a new launch record. |
| `CompileCommand` | Build/CompileCommand.swift | A file's swift-frontend command from the build, and the commands of a patch that derive from it. Only this file knows the command's flags. |
| `Reloader` | Reload/Reloader.swift | A reload from start to report: the changed set, the compile, the library, the load. |
| `Evaluator` | Reload/Evaluator.swift | `swapify eval`: the code's file, its patch, the call, and the report (section 16). |
| `ConsoleLog` | App/ConsoleLog.swift | The app's log: the lines new since the last result, and the crash it ends with (section 17). |
| `ChangedSet` | Reload/ChangedSet.swift | The files of one patch: which files it compiles, in which rounds, and what the session and the file links keep after it (section 11). |
| `PatchCompiler` | Patch/PatchCompiler.swift | Each file to LLVM IR, with the IR of the file as it was built. |
| `Listener` | Point/Listener.swift | `swapify listen`: takes the requests that a person makes in the app, runs a coding agent with each, and tells the app how it goes (section 15). |
| `Channel` | Point/Channel.swift | The MCP server as a channel: sends the app's requests into a running Claude Code session, and Claude's answers back to the app (section 15). |
| `PatchBuilder` | Patch/PatchBuilder.swift | Compiled files in, a library or a refusal out. `JumpPatch` is the route of the simulator and macOS (sections 4, 5 and 12), `DevicePatches` the route of a device (section 10). |

In the agent, `Crash.m` writes a crash's frames, `Instances.m` finds the live objects of a class for eval, `Point/` is the request and the overlay of point and ask, and `Refresh/TouchedViewControllers.m` decides which view controllers a patch touches for UIKit and AppKit alike, and `Refresh/UIKitRefresh.m` and `Refresh/AppKitRefresh.m` build their views again, each in its toolkit's way.
