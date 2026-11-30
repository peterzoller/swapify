"""End-to-end test of swapify on Examples/Ticker, a macOS app with no window and an
embedded framework.

Usage:
    python3 -I scripts/e2e-mac-headless.py
The app runs in the background: it has no window and never takes the focus, so this test
can run beside your work. It writes a line to a file five times a second, and the test
reads the file. scripts/e2e-mac.py covers what needs a window: AppKit, SwiftUI, taps.
"""
import json
import os
import socket
import subprocess
import sys
import time

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
example = os.path.join(root, "Examples", "Ticker")
swapify = os.path.join(root, ".build", "debug", "swapify")
report = os.path.join(example, "Ticker", "Report.swift")
kit = os.path.join(example, "TickerKit", "Kit.swift")
originals = {path: open(path).read() for path in (report, kit)}
# Where the app's FileManager.temporaryDirectory is, whatever TMPDIR is here.
output = os.path.join(subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip(),
                      "swapify-ticker.txt")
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


def line(wanted=lambda words: True, seconds=5):
    """The app's line as words, such as ["tick", "kit", "12"]: the first one that `wanted`
    accepts, within `seconds`, or the last one read."""
    deadline = time.time() + seconds
    words = []
    while time.time() < deadline:
        try:
            words = open(output).read().split()
        except OSError:
            words = []
        if len(words) == 3 and wanted(words):
            return words
        time.sleep(0.1)
    return words


def without_token(lines):
    """Sends `lines` to the app's agent on a connection that does not start with the
    session token, as another process on the Mac or a web page could. Returns the reply."""
    session = json.load(open(os.path.join(example, ".swapify", "session.json")))
    with socket.create_connection(("127.0.0.1", session["launch"]["port"]), timeout=5) as connection:
        connection.sendall(lines.encode())
        connection.settimeout(5)
        reply = b""
        try:
            while chunk := connection.recv(4096):
                reply += chunk
        except OSError:
            pass
    return reply.decode()


try:
    subprocess.run(["swift", "build"], cwd=root, check=True, capture_output=True)
    if not os.path.exists(os.path.join(example, "Ticker.xcodeproj")):
        subprocess.run(["xcodegen", "generate"], cwd=example, check=True, capture_output=True)
    if os.path.exists(output):
        os.remove(output)
    # The app has no window, so no accessibility element: the launch must not wait for one.
    run = cli("run", "--mac")
    check("build, launch and warm-up of an app with no window",
          run.get("launch", {}).get("warmup", {}).get("status") == "live", run)
    first = line()
    check("the app runs", first[:2] == ["tick", "kit"], first)

    stolen = os.path.join(example, ".swapify", "stolen.png")
    reply = without_token("POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\n\r\n"
                          f"ping\nsnapshot {stolen}\n")
    check("a connection without the token is refused",
          "not authorized" in reply and reply.count("\n") == 1 and not os.path.exists(stolen), reply)

    # A function of the app. Its static counter has a constant initial value: reloaded code
    # must count on in the app's variable, not start again in a copy of its own.
    before = int(line()[2])
    edit(report, 'return "tick \\(Kit.label()) \\(ticks)"', 'return "tock \\(Kit.label()) \\(ticks)"')
    result = cli("reload", report)
    after = line(lambda words: words[0] == "tock")
    check("an edit of the app is live", result["status"] == "live" and after[0] == "tock", {"reload": result, "line": after})
    check("reloaded code counts on in the app's static", after[0] == "tock" and int(after[2]) > before,
          {"before": before, "line": after})

    # A function of the framework in Ticker.app/Contents/Frameworks.
    edit(kit, '{ "kit" }', '{ "frame" }')
    result = cli("reload", kit)
    after = line(lambda words: words[1] == "frame")
    check("an edit of an embedded framework is live", result["status"] == "live" and after[1] == "frame",
          {"reload": result, "line": after})

    edit(report, "    static var ticks = 0\n", "    static var ticks = 0\n    static var missing: Int = nothing\n")
    result = cli("reload", report)
    check("compile error is reported and the app keeps running",
          result["status"] == "compileError" and line(lambda words: words[1] == "frame")[1] == "frame", result)
finally:
    for path, text in originals.items():
        open(path, "w").write(text)
    # Quit the app: nothing else shows that it runs.
    subprocess.run(["/usr/bin/pkill", "-f", os.path.join(example, ".swapify") + "/.*/Ticker.app/Contents/MacOS/Ticker"],
                   capture_output=True)

print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
