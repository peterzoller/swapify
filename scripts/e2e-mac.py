"""End-to-end test of swapify on Examples/Desk, a macOS app: an AppKit list and a
SwiftUI detail view in a split view.

Usage:
    python3 -I scripts/e2e-mac.py
The app opens on this Mac and takes focus while the test runs. To run it elsewhere,
such as in a second login, copy Examples/Desk there and set SWAPIFY to the swapify
binary and DESK to the copy.
"""
import json
import os
import subprocess
import sys
import time

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
example = os.environ.get("DESK") or os.path.join(root, "Examples", "Desk")
swapify = os.environ.get("SWAPIFY") or os.path.join(root, ".build", "debug", "swapify")
listing = os.path.join(example, "Desk", "ListViewController.swift")
badge = os.path.join(example, "Desk", "BadgeView.swift")
detail = os.path.join(example, "Desk", "DetailView.swift")
store = os.path.join(example, "Desk", "Store.swift")
delegate = os.path.join(example, "Desk", "AppDelegate.swift")
originals = {path: open(path).read() for path in (listing, badge, detail, store, delegate)}
failures = []


def cli(*args):
    result = subprocess.run([swapify, *args, "--json"], cwd=example, capture_output=True, text=True)
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"status": "failed", "errors": [result.stdout + result.stderr]}


def edit(path, old, new):
    text = open(path).read()
    assert old in text, f"{old!r} not in {path}"
    open(path, "w").write(text.replace(old, new))


def check(name, condition, detail):
    print(("PASS " if condition else "FAIL ") + name, flush=True)
    if not condition:
        failures.append(name)
        print("     " + json.dumps(detail)[:1500], flush=True)


def labels():
    elements = cli("ui")
    return [e["label"] for e in elements] if isinstance(elements, list) else []


def tap(label):
    tapped = subprocess.run([swapify, "tap", label], cwd=example, capture_output=True).returncode == 0
    time.sleep(0.3)  # AppKit and SwiftUI update on the next turn of the run loop
    return tapped


try:
    if "SWAPIFY" not in os.environ:
        subprocess.run(["swift", "build"], cwd=root, check=True, capture_output=True)
    if not os.path.exists(os.path.join(example, "Desk.xcodeproj")):
        subprocess.run(["xcodegen", "generate"], cwd=example, check=True, capture_output=True)
    # What the app needs for the checks below, built into it:
    # a count of what viewWillAppear starts and viewWillDisappear stops, such as an observer,
    edit(listing, "    private var badge: BadgeView!\n",
         "    private var badge: BadgeView!\n    private var observers = 0\n"
         "    private var observersLabel: NSTextField!\n    private var info: NSPanel?\n")
    edit(listing, "        view.addSubview(stack)\n",
         "        view.addSubview(stack)\n"
         "        observersLabel = NSTextField(labelWithString: \"\")\n"
         "        stack.addArrangedSubview(observersLabel)\n"
         "        let status = StatusViewController()\n        addChild(status)\n        stack.addArrangedSubview(status.view)\n"
         "        stack.addArrangedSubview(NSButton(title: \"Info\", target: self, action: #selector(showInfo(_:))))\n")
    # a button in each table row,
    edit(listing, "        table = NSTableView()\n", "        table = NSTableView()\n        table.rowHeight = 28\n")
    edit(listing, "        NSTextField(labelWithString: store.notes[row])\n    }",
         "        let label = NSTextField(labelWithString: store.notes[row])\n"
         "        let star = NSButton(title: \"Star \\(row)\", target: self, action: #selector(star(_:)))\n"
         "        star.tag = row\n"
         "        return NSStackView(views: [label, star])\n    }")
    # a second window,
    edit(listing, "    @objc private func add(_ sender: Any?) {",
         "    override func viewWillAppear() {\n        super.viewWillAppear()\n        observers += 1\n"
         "        observersLabel.stringValue = \"Observers: \\(observers)\"\n    }\n\n"
         "    override func viewWillDisappear() {\n        super.viewWillDisappear()\n        observers -= 1\n    }\n\n"
         "    @objc private func star(_ sender: NSButton) {\n        store.notes[sender.tag] += \" ★\"\n"
         "        table.reloadData()\n    }\n\n"
         "    @objc private func showInfo(_ sender: Any?) {\n"
         "        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 80), styleMask: [.titled],\n"
         "                            backing: .buffered, defer: false)\n"
         "        let close = NSButton(title: \"Close info\", target: self, action: #selector(closeInfo(_:)))\n"
         "        close.frame = NSRect(x: 20, y: 20, width: 180, height: 32)\n"
         "        panel.contentView?.addSubview(close)\n"
         "        panel.isReleasedWhenClosed = false\n        panel.center()\n        panel.makeKeyAndOrderFront(nil)\n"
         "        info = panel\n    }\n\n"
         "    @objc private func closeInfo(_ sender: Any?) {\n        info?.close()\n        info = nil\n    }\n\n"
         "    @objc private func add(_ sender: Any?) {")
    # and the SwiftUI pane in a subclass of the hosting controller, in the view's file.
    edit(delegate, "NSHostingController(rootView: DetailView(store: store))", "DetailHost(rootView: DetailView(store: store))")
    open(detail, "a").write("\nfinal class DetailHost: NSHostingController<DetailView> {}\n")
    # A child view controller of the list, in the same file: a reload of the file builds its
    # view again in place. It counts as the list does.
    open(detail, "a").write("\nfinal class StatusViewController: NSViewController {\n    private var observers = 0\n"
                            "    private var label: NSTextField!\n\n"
                            "    override func loadView() {\n        label = NSTextField(labelWithString: \"\")\n        view = label\n    }\n\n"
                            "    override func viewWillAppear() {\n        super.viewWillAppear()\n        observers += 1\n"
                            "        label.stringValue = \"Status observers: \\(observers)\"\n    }\n\n"
                            "    override func viewWillDisappear() {\n        super.viewWillDisappear()\n        observers -= 1\n    }\n}\n")

    run = cli("run", "--mac")
    check("build, launch and warm-up", run.get("launch", {}).get("warmup", {}).get("status") == "live", run)

    # An AppKit override, called through the Objective-C runtime.
    edit(listing, 'NSTextField(labelWithString: "Notes")', 'NSTextField(labelWithString: "Inbox")')
    result = cli("reload", listing)
    check("viewDidLoad edit is live", result["status"] == "live" and "Inbox" in result.get("visibleText", []), result)
    # AppKit takes the pane out of the split view and puts it back, with all four calls.
    check("a rebuilt pane appears as often as it disappears", "Observers: 1" in result.get("visibleText", []),
          result.get("visibleText"))

    # A table data source method.
    edit(listing, "NSTextField(labelWithString: store.notes[row])", 'NSTextField(labelWithString: "• " + store.notes[row])')
    result = cli("reload", listing)
    check("table data source edit is live", result["status"] == "live" and "• Buy milk" in result.get("visibleText", []), result)

    # A button in a table row is pressed. The row is not selected in its place.
    tapped = tap("Star 1")
    shown = labels()
    check("a button in a table row is pressed", tapped and "• Call the bank ★" in shown and "Nothing selected" in shown,
          {"tapped": tapped, "ui": shown})

    # A custom view in another file, after the screen's state changed.
    tapped = tap("Add")
    shown = labels()
    edit(badge, '"Count: \\(count)"', '"Total: \\(count)"')
    result = cli("reload", badge)
    check("a custom view's code is live and the screen keeps its state",
          tapped and "Count: 1" in shown and result["status"] == "live" and "Total: 1" in result.get("visibleText", []),
          {"tapped": tapped, "before": shown, "reload": result})

    # A SwiftUI view in an NSHostingController keeps its @State. The controller is of a
    # subclass in the same file, so the patch touches its class: its view must stay all the same.
    tapped = tap("Like")
    shown = labels()
    edit(detail, '"Likes: \\(likes)"', '"Hearts: \\(likes)"')
    result = cli("reload", detail)
    check("SwiftUI edit is live and @State is kept",
          tapped and "Likes: 1" in shown and result["status"] == "live" and "Hearts: 1" in result.get("visibleText", []),
          {"tapped": tapped, "before": shown, "reload": result})
    # The same reload built the view of the child view controller again, in place.
    check("a rebuilt view controller appears as often as it disappears",
          "Status observers: 1" in result.get("visibleText", []), result.get("visibleText"))

    # A view that updates itself after a reload. Its screen is not built again: a new badge
    # would show "Total: 1".
    edit(badge, "    private func update() {",
         "    @objc func injected() {\n        label.stringValue = \"Injected: \\(count)\"\n    }\n\n    private func update() {")
    result = cli("reload", badge)
    check("a view with injected() updates itself, and its screen stays",
          result["status"] == "live" and "Injected: 1" in result.get("visibleText", []), result)

    # A new stored property of the @Observable store, which the SwiftUI view shows.
    tapped = tap("• Buy milk")
    shown = labels()
    edit(store, "    var selected: Int?\n", '    var selected: Int?\n    var subtitle = "From the store"\n')
    edit(detail, "            Button(\"Like\")", "            Text(store.subtitle)\n            Button(\"Like\")")
    result = cli("reload", store, detail)
    shown_after = result.get("visibleText", [])
    check("new stored property of a class is live",
          tapped and "Selected: Buy milk" in shown and result["status"] == "live"
          and result.get("sideFields") == ["Store.subtitle"] and "From the store" in shown_after
          and "Selected: Buy milk" in shown_after,
          {"tapped": tapped, "before": shown, "reload": result})

    # A new target-action: a method the app's class did not have.
    edit(listing, '        let add = NSButton(title: "Add"',
         '        let clear = NSButton(title: "Clear", target: self, action: #selector(clear(_:)))\n'
         '        let add = NSButton(title: "Add"')
    edit(listing, "[title, badge, add, scroll]", "[title, badge, add, clear, scroll]")
    edit(listing, "    @objc private func add(_ sender: Any?) {",
         "    @objc private func clear(_ sender: Any?) {\n        store.selected = nil\n        store.notes.removeAll()\n        table.reloadData()\n    }\n\n"
         "    @objc private func add(_ sender: Any?) {")
    result = cli("reload", listing)
    tapped = tap("Clear")
    shown = labels()
    check("a new @objc action is live", result["status"] == "live" and tapped and "• Buy milk" not in shown
          and "Total: 1" in shown, {"tapped": tapped, "ui": shown, "reload": result.get("status")})

    # A second window. `ui` lists both windows, and `tap` reaches the one behind.
    opened = tap("Info")
    shown = labels()
    added = tap("Add")
    after = labels()
    closed = tap("Close info")
    check("ui and tap cover every window of the app",
          opened and "Close info" in shown and "Add" in shown and added and "Total: 2" in after
          and closed and "Close info" not in labels(),
          {"opened": opened, "ui": shown, "added": added, "after": after, "closed": closed})

    edit(listing, 'NSTextField(labelWithString: "Inbox")', "NSTextField(labelWithString: missingName)")
    result = cli("reload", listing)
    check("compile error is reported and the app keeps running",
          result["status"] == "compileError" and "Total: 2" in labels(), result)
finally:
    for path, text in originals.items():
        open(path, "w").write(text)
    # Quit the app, so the Mac is as it was.
    subprocess.run(["/usr/bin/pkill", "-f", os.path.join(example, ".swapify") + "/.*/Desk.app/Contents/MacOS/Desk"],
                   capture_output=True)

print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
