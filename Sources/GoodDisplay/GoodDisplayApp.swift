import AppKit
import Combine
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let manager = DisplayManager()

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private let displaysMenuItem = NSMenuItem()
    private let statusMenuItem = NSMenuItem()
    private var hostingView: MenuHostingView<AnyView>?
    private var managerSubscription: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        manager.start()

        let view = MenuHostingView(
            rootView: AnyView(
                MenuContentView()
                    .environmentObject(manager)
            ),
            width: MenuContentView.menuWidth
        )
        hostingView = view
        displaysMenuItem.view = view

        let quitItem = NSMenuItem(
            title: "Quit Good Display",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self

        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(displaysMenuItem)
        menu.addItem(.separator())
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        updateStatusMenuItem()

        managerSubscription = manager.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.updateStatusMenuItem()
                self.hostingView?.updateSize()
            }
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Good Display")
        item.button?.toolTip = "Good Display"
        item.menu = menu
        statusItem = item
    }

    func applicationWillTerminate(_ notification: Notification) {
        managerSubscription?.cancel()
        managerSubscription = nil
        manager.stop()
    }

    func menuWillOpen(_ menu: NSMenu) {
        manager.menuOpened()
        updateStatusMenuItem()
        hostingView?.updateSize()
        hostingView?.ensureActiveControlAppearance()
        DispatchQueue.main.async { [weak self] in
            self?.hostingView?.ensureActiveControlAppearance()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        manager.menuClosed()
    }

    private func updateStatusMenuItem() {
        if manager.accessibilityGranted, manager.keyboardTapActive {
            statusMenuItem.title = "Brightness keys follow pointer"
            statusMenuItem.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
            statusMenuItem.target = nil
            statusMenuItem.action = nil
            statusMenuItem.isEnabled = false
            statusMenuItem.toolTip = nil
        } else if manager.accessibilityGranted {
            statusMenuItem.title = "Retry Keyboard Brightness Keys"
            statusMenuItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            statusMenuItem.target = self
            statusMenuItem.action = #selector(restartKeyboardTap)
            statusMenuItem.isEnabled = true
            statusMenuItem.toolTip = nil
        } else {
            statusMenuItem.title = "Enable Brightness Keys…"
            statusMenuItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            statusMenuItem.target = self
            statusMenuItem.action = #selector(requestAccessibility)
            statusMenuItem.isEnabled = true
            statusMenuItem.toolTip = "Allow Good Display in System Settings > Privacy & Security > Accessibility"
        }
    }

    @objc private func requestAccessibility() {
        manager.requestAccessibility()
    }

    @objc private func restartKeyboardTap() {
        manager.restartKeyboardTap()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

/// Hosts SwiftUI controls inside an NSMenuItem and keeps the item's frame
/// synchronized with SwiftUI's fitted height as displays or messages change.
private final class MenuHostingView<Content: View>: NSHostingView<Content> {
    private let fixedWidth: CGFloat

    init(rootView: Content, width: CGFloat) {
        self.fixedWidth = width
        super.init(rootView: rootView)
        autoresizingMask = []
        updateSize()
    }

    @MainActor @preconcurrency required init(rootView: Content) {
        self.fixedWidth = MenuContentView.menuWidth
        super.init(rootView: rootView)
        autoresizingMask = []
        updateSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureActiveControlAppearance()
    }

    /// NSMenu's popup window renders without key appearance in an accessory app,
    /// which makes native NSSwitch controls draw in inactive gray instead of
    /// the system accent color.
    func ensureActiveControlAppearance() {
        guard let window else { return }
        let selector = NSSelectorFromString("acquireKeyAppearance")
        if window.responds(to: selector) {
            _ = window.perform(selector)
        }
    }

    override func layout() {
        super.layout()
        let targetHeight = max(1, ceil(fittingSize.height))
        if abs(frame.size.width - fixedWidth) > 0.5 || abs(frame.size.height - targetHeight) > 0.5 {
            DispatchQueue.main.async { [weak self] in
                self?.updateSize()
            }
        }
    }

    func updateSize() {
        let target = CGSize(width: fixedWidth, height: max(1, ceil(fittingSize.height)))
        if abs(frame.size.width - target.width) > 0.5 || abs(frame.size.height - target.height) > 0.5 {
            setFrameSize(target)
        }
    }
}
