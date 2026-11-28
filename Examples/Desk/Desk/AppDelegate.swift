import AppKit
import SwiftUI

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = Store()
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(viewController: ListViewController(store: store)))
        split.addSplitViewItem(NSSplitViewItem(viewController: NSHostingController(rootView: DetailView(store: store))))
        let window = NSWindow(contentViewController: split)
        window.title = "Desk"
        window.setContentSize(NSSize(width: 720, height: 420))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
