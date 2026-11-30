import AppKit
import Foundation

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

@objc protocol OSDUIHelperProtocol {
    func showImage(
        _ image: Int64,
        onDisplayID displayID: UInt32,
        priority: UInt32,
        msecUntilFade: UInt32,
        filledChiclets: UInt32,
        totalChiclets: UInt32,
        locked: Bool
    )
}

/// Shows the native macOS brightness OSD on a specific display through the
/// system OSD helper service.
final class BrightnessOSD {
    private var connection: NSXPCConnection?
    private var proxy: OSDUIHelperProtocol?

    func show(brightness: Double, displayID: CGDirectDisplayID) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.show(brightness: brightness, displayID: displayID)
            }
            return
        }

        let value = max(0, min(1, brightness))
        let filledChiclets = UInt32((value * 16).rounded())
        helper()?.showImage(
            1,
            onDisplayID: displayID,
            priority: 0x1F4,
            msecUntilFade: 1000,
            filledChiclets: filledChiclets,
            totalChiclets: 16,
            locked: false
        )
    }

    private func helper() -> OSDUIHelperProtocol? {
        if let proxy {
            return proxy
        }

        let connection = NSXPCConnection(machServiceName: "com.apple.OSDUIHelper", options: [])
        connection.remoteObjectInterface = NSXPCInterface(with: OSDUIHelperProtocol.self)
        connection.interruptionHandler = { [weak self, weak connection] in
            DispatchQueue.main.async {
                guard let connection else { return }
                self?.reset(connection: connection)
            }
        }
        connection.invalidationHandler = { [weak self, weak connection] in
            DispatchQueue.main.async {
                guard let connection else { return }
                self?.reset(connection: connection)
            }
        }
        connection.resume()

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self, weak connection] _ in
            DispatchQueue.main.async {
                guard let connection else { return }
                self?.reset(connection: connection)
            }
        }) as? OSDUIHelperProtocol else {
            connection.invalidate()
            return nil
        }

        self.connection = connection
        self.proxy = proxy
        return proxy
    }

    private func reset(connection: NSXPCConnection) {
        guard self.connection === connection else { return }
        self.connection?.invalidate()
        self.connection = nil
        self.proxy = nil
    }

    deinit {
        connection?.invalidate()
    }
}
