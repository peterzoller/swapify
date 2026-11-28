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
originals = {path: open(path).read() for path in (listing, badge, detail, store)}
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
    run = cli("run", "--mac")
    check("build, launch and warm-up", run.get("launch", {}).get("warmup", {}).get("status") == "live", run)

    # An AppKit override, called through the Objective-C runtime.
    edit(listing, 'NSTextField(labelWithString: "Notes")', 'NSTextField(labelWithString: "Inbox")')
    result = cli("reload", listing)
    check("viewDidLoad edit is live", result["status"] == "live" and "Inbox" in result.get("visibleText", []), result)

    # A table data source method.
    edit(listing, "NSTextField(labelWithString: store.notes[row])", 'NSTextField(labelWithString: "• " + store.notes[row])')
    result = cli("reload", listing)
    check("table data source edit is live", result["status"] == "live" and "• Buy milk" in result.get("visibleText", []), result)

    # A custom view in another file, after the screen's state changed.
    tapped = tap("Add")
    shown = labels()
    edit(badge, '"Count: \\(count)"', '"Total: \\(count)"')
    result = cli("reload", badge)
    check("a custom view's code is live and the screen keeps its state",
          tapped and "Count: 1" in shown and result["status"] == "live" and "Total: 1" in result.get("visibleText", []),
          {"tapped": tapped, "before": shown, "reload": result})

    # A SwiftUI view in an NSHostingController keeps its @State.
    tapped = tap("Like")
    shown = labels()
    edit(detail, '"Likes: \\(likes)"', '"Hearts: \\(likes)"')
    result = cli("reload", detail)
    check("SwiftUI edit is live and @State is kept",
          tapped and "Likes: 1" in shown and result["status"] == "live" and "Hearts: 1" in result.get("visibleText", []),
          {"tapped": tapped, "before": shown, "reload": result})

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

    edit(listing, 'NSTextField(labelWithString: "Inbox")', "NSTextField(labelWithString: missingName)")
    result = cli("reload", listing)
    check("compile error is reported and the app keeps running",
          result["status"] == "compileError" and "Total: 1" in labels(), result)
finally:
    for path, text in originals.items():
        open(path, "w").write(text)

print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
