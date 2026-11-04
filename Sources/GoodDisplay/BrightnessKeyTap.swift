import AppKit
import CoreGraphics

/// Intercepts the keyboard brightness keys through a session event tap.
/// Requires Accessibility permission for the app.
final class BrightnessKeyTap {
    /// Returns true when the key was handled and should not reach macOS.
    var handler: ((_ isUp: Bool) -> Bool)?

    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var handledKeyCodes: Set<Int> = []

    private static let brightnessDownKeyCode: Int64 = 145
    private static let brightnessUpKeyCode: Int64 = 144

    func start() -> Bool {
        guard port == nil else { return true }

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<BrightnessKeyTap>.fromOpaque(refcon).takeUnretainedValue()

            if type == .tapDisabledByTimeout {
                AppLog.write("event tap disabled by timeout, re-enabling")
                tap.enable()
                return Unmanaged.passUnretained(event)
            }
            if type == .tapDisabledByUserInput {
                AppLog.write("event tap disabled by user input, re-enabling")
                tap.enable()
                return Unmanaged.passUnretained(event)
            }

            // Some keyboards deliver brightness keys as raw function-key
            // presses instead of system-defined media key events.
            if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                guard keyCode == BrightnessKeyTap.brightnessUpKeyCode || keyCode == BrightnessKeyTap.brightnessDownKeyCode else {
                    return Unmanaged.passUnretained(event)
                }
                guard tap.modifiersAllowHandling(NSEvent(cgEvent: event)) else {
                    return Unmanaged.passUnretained(event)
                }

                let isUp = keyCode == BrightnessKeyTap.brightnessUpKeyCode
                let handled = tap.handler?(isUp) ?? false
                AppLog.write("keyDown brightness key=\(keyCode) handled=\(handled)")
                return handled ? nil : Unmanaged.passUnretained(event)
            }

            guard type.rawValue == UInt32(NX_SYSDEFINED),
                  let nsEvent = NSEvent(cgEvent: event),
                  nsEvent.subtype.rawValue == 8
            else {
                return Unmanaged.passUnretained(event)
            }

            let keyCode = (nsEvent.data1 & 0xFFFF_0000) >> 16
            guard keyCode == NX_KEYTYPE_BRIGHTNESS_UP || keyCode == NX_KEYTYPE_BRIGHTNESS_DOWN else {
                return Unmanaged.passUnretained(event)
            }

            let keyFlags = nsEvent.data1 & 0xFFFF
            let isPressed = ((keyFlags & 0xFF00) >> 8) == 0xA

            guard isPressed else {
                // Swallow the matching key-up once the key-down was handled.
                let wasHandled = tap.handledKeyCodes.remove(keyCode) != nil
                return wasHandled ? nil : Unmanaged.passUnretained(event)
            }

            guard tap.modifiersAllowHandling(nsEvent) else {
                return Unmanaged.passUnretained(event)
            }

            let handled = tap.handler?(keyCode == NX_KEYTYPE_BRIGHTNESS_UP) ?? false
            if handled {
                tap.handledKeyCodes.insert(keyCode)
            }
            AppLog.write("system brightness key=\(keyCode) handled=\(handled)")
            return handled ? nil : Unmanaged.passUnretained(event)
        }

        let mask = CGEventMask(1 << NX_KEYDOWN) | CGEventMask(1 << NX_SYSDEFINED)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            AppLog.write("event tap creation failed")
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            AppLog.write("event tap run loop source creation failed")
            CFMachPortInvalidate(port)
            return false
        }

        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        AppLog.write("event tap created")
        return true
    }

    func stop() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        source = nil
        port = nil
        AppLog.write("event tap stopped")
    }

    private func modifiersAllowHandling(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return modifiers.intersection([.command, .option, .control]).isEmpty
    }

    private func enable() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: true)
    }

    deinit {
        stop()
    }
}
