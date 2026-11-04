import AppKit
import SwiftUI

@main
final class GoodDisplayMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let manager = DisplayManager()

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var popoverClosedAt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        manager.start()

        let content = NSHostingController(
            rootView: MenuContentView()
                .environmentObject(manager)
        )
        // Without this, NSPopover measures the SwiftUI content after showing
        // and places the window well below the menu bar.
        content.sizingOptions = [.preferredContentSize]
        popover.behavior = .transient
        popover.contentViewController = content
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Good Display")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.toolTip = "Good Display"
        statusItem = item
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.stop()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        // Clicking the status item while the popover is open closes it on
        // mouse-down; the mouse-up click must not reopen it.
        if let closedAt = popoverClosedAt, Date().timeIntervalSince(closedAt) < 0.15 {
            return
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        button.highlight(true)
    }

    func popoverDidShow(_ notification: Notification) {
        manager.popoverOpened()
        // Opening a popover focuses its first control, which draws a focus
        // ring over the switch or footer button. Clear it.
        popover.contentViewController?.view.window?.makeFirstResponder(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        manager.popoverClosed()
        statusItem?.button?.highlight(false)
        popoverClosedAt = Date()
    }
}
