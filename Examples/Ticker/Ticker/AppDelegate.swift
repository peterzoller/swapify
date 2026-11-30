import AppKit

/// A macOS app with no window. It writes one line to a file five times a second, and
/// scripts/e2e-mac-headless.py reads the file. So the test runs on a Mac without taking
/// the screen or the focus, which Examples/Desk does.
@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var timer: Timer?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.prohibited)  // as LSBackgroundOnly in its Info.plist says
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated { Report.write() }
        }
    }
}
