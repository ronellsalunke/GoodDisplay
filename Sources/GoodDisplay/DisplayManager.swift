import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import DDCCore
import Foundation
import IOKit

enum BrightnessMethod {
    case native
    case ddc
    case none
}

struct ManagedDisplay: Identifiable, Equatable {
    let id: String
    let cacheKey: String
    let displayID: CGDirectDisplayID
    let name: String
    let isBuiltIn: Bool
    var isEnabled: Bool
    let location: String?
    var method: BrightnessMethod
    var brightness: Double

    var isControllable: Bool { method != .none }
}

final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [ManagedDisplay] = []
    @Published private(set) var accessibilityGranted = AXIsProcessTrusted()
    @Published private(set) var keyboardTapActive = false
    @Published private(set) var message: String?

    private var ddcLocations: Set<String> = []
    private var ddcMaxValues: [CGDirectDisplayID: UInt16] = [:]
    private var lastDDCWrite: [CGDirectDisplayID: Date] = [:]
    private var ddcFailures: [CGDirectDisplayID: Int] = [:]
    private var cachedNames: [String: String]
    private var cachedBrightness: [String: Double]
    private var pendingEnabled: [CGDirectDisplayID: (enabled: Bool, expires: Date)] = [:]
    private var knownBuiltInDisplayID: CGDirectDisplayID?
    private var lastRecoveryAttempt = Date.distantPast
    private var recoveryAttempts = 0
    private var ddcReadyAt = Date.distantPast

    private let ddcQueue = DispatchQueue(label: "com.ronell.gooddisplay.ddc", qos: .userInitiated)
    private let stateLock = NSLock()
    private var pendingWrites: [CGDirectDisplayID: Double] = [:]
    private var pendingWriteLocations: [CGDirectDisplayID: String] = [:]
    private var activeWriters: Set<CGDirectDisplayID> = []
    private var ddcReadsInFlight: Set<CGDirectDisplayID> = []
    private var lastBrightnessChange: [CGDirectDisplayID: Date] = [:]
    private var brightnessGeneration: [CGDirectDisplayID: Int] = [:]

    private lazy var brightnessOSD = BrightnessOSD()
    private var keyTap: BrightnessKeyTap?
    private var statusTimer: Timer?
    private var brightnessTimer: Timer?
    private var messageWorkItem: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private static let nameCacheKey = "cachedDisplayNames"
    private static let brightnessCacheKey = "cachedBrightness"
    private static let builtInDisplayKey = "knownBuiltInDisplayID"

    init() {
        cachedNames = UserDefaults.standard.dictionary(forKey: Self.nameCacheKey) as? [String: String] ?? [:]
        cachedBrightness = UserDefaults.standard.dictionary(forKey: Self.brightnessCacheKey) as? [String: Double] ?? [:]
        let savedBuiltInID = UserDefaults.standard.object(forKey: Self.builtInDisplayKey) as? Int
        knownBuiltInDisplayID = savedBuiltInID.map { CGDirectDisplayID($0) }
    }

    // MARK: - Lifecycle

    func start() {
        AppLog.write("app started, accessibility=\(AXIsProcessTrusted())")
        refresh()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.ddcReadyAt = Date().addingTimeInterval(2)
            self?.refresh()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
            self?.updateAccessibilityStatus()
        }

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateAccessibilityStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    func stop() {
        statusTimer?.invalidate()
        brightnessTimer?.invalidate()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        keyTap?.stop()
        keyTap = nil
    }

    // MARK: - Popover

    func popoverOpened() {
        refresh(forceDDCRead: true)
        let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.refreshNativeBrightness()
        }
        RunLoop.main.add(timer, forMode: .common)
        brightnessTimer = timer
    }

    func popoverClosed() {
        brightnessTimer?.invalidate()
        brightnessTimer = nil
    }

    // MARK: - Display toggles

    func setEnabled(_ display: ManagedDisplay, _ enabled: Bool) {
        refresh()
        if let pending = pendingEnabled[display.displayID], pending.expires > Date() {
            return
        }
        if !enabled {
            // Count only displays that the window server currently reports as
            // online. Optimistic enable requests do not count.
            let otherConfirmedActive = displays.contains {
                $0.displayID != display.displayID && CGDisplayIsOnline($0.displayID) != 0
            }
            if !otherConfirmedActive {
                show(message: "You can't turn off the only display.")
                return
            }
        }

        guard PrivateDisplayAPI.setDisplayEnabled(display.displayID, enabled: enabled) else {
            show(message: enabled ? "Couldn't turn on \(display.name)." : "Couldn't turn off \(display.name).")
            refresh()
            return
        }

        pendingEnabled[display.displayID] = (enabled, Date().addingTimeInterval(2))
        ddcReadyAt = Date().addingTimeInterval(2)
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refresh() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            self.refresh()
            let isOnline = CGDisplayIsOnline(display.displayID) != 0
            if isOnline != enabled {
                self.pendingEnabled.removeValue(forKey: display.displayID)
                self.refresh()
                self.show(message: enabled ? "Couldn't turn on \(display.name)." : "Couldn't turn off \(display.name).")
            }
        }
    }

    // MARK: - Brightness

    func setBrightness(_ display: ManagedDisplay, _ value: Double) {
        let clamped = max(0, min(1, value))
        guard let index = displays.firstIndex(where: { $0.id == display.id }) else { return }
        displays[index].brightness = clamped
        lastBrightnessChange[display.displayID] = Date()
        brightnessGeneration[display.displayID, default: 0] += 1
        cachedBrightness[display.cacheKey] = clamped
        saveBrightnessCache()

        switch display.method {
        case .native:
            PrivateDisplayAPI.setBrightness(clamped, for: display.displayID)
        case .ddc:
            guard let location = display.location, ddcLocations.contains(location) else { return }
            enqueueDDCWrite(displayID: display.displayID, location: location, value: clamped)
        case .none:
            break
        }
    }

    private func enqueueDDCWrite(displayID: CGDirectDisplayID, location: String, value: Double) {
        stateLock.lock()
        pendingWrites[displayID] = value
        pendingWriteLocations[displayID] = location
        let alreadyWriting = activeWriters.contains(displayID)
        if !alreadyWriting {
            activeWriters.insert(displayID)
        }
        stateLock.unlock()

        guard !alreadyWriting else { return }

        ddcQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.stateLock.lock()
                guard let next = self.pendingWrites.removeValue(forKey: displayID),
                      let nextLocation = self.pendingWriteLocations.removeValue(forKey: displayID)
                else {
                    self.activeWriters.remove(displayID)
                    self.stateLock.unlock()
                    return
                }
                self.stateLock.unlock()

                // Give the display link a moment to settle after a
                // reconfiguration. Talking DDC too early can wedge the I2C
                // channel until the Mac restarts.
                let settleDelay = self.ddcReadyAt.timeIntervalSinceNow
                if settleDelay > 0 {
                    Thread.sleep(forTimeInterval: settleDelay)
                }

                // Pace writes. Some monitors, including the LG UltraFine,
                // lock their DDC channel when it is hammered by key repeats.
                self.stateLock.lock()
                let lastWrite = self.lastDDCWrite[displayID]
                let maximum = self.ddcMaxValues[displayID] ?? 100
                self.stateLock.unlock()
                if let lastWrite {
                    let wait = 0.2 - Date().timeIntervalSince(lastWrite)
                    if wait > 0 {
                        Thread.sleep(forTimeInterval: wait)
                    }
                }

                let success = DDCHelper.write(location: nextLocation, value: next, max: maximum)

                self.stateLock.lock()
                self.lastDDCWrite[displayID] = Date()
                let failures = (self.ddcFailures[displayID] ?? 0) + (success ? 0 : 1)
                self.ddcFailures[displayID] = success ? 0 : failures
                self.stateLock.unlock()

                AppLog.write("DDC write \(next) for display \(displayID) success=\(success)")

                // Back off while a display is not answering, instead of
                // spawning a doomed helper for every key press.
                if !success, failures >= 2 {
                    Thread.sleep(forTimeInterval: min(5, Double(failures - 1)))
                }
                usleep(20_000)
            }
        }
    }

    private func refreshNativeBrightness() {
        for index in displays.indices {
            let display = displays[index]
            guard display.isEnabled, display.method == .native,
                  let value = PrivateDisplayAPI.brightness(of: display.displayID)
            else { continue }
            if abs(value - display.brightness) > 0.002 {
                displays[index].brightness = value
                cachedBrightness[display.cacheKey] = value
            }
        }
    }

    private func requestDDCRead(_ display: ManagedDisplay, location: String) {
        stateLock.lock()
        guard !ddcReadsInFlight.contains(display.displayID) else {
            stateLock.unlock()
            return
        }
        ddcReadsInFlight.insert(display.displayID)
        stateLock.unlock()

        let generation = brightnessGeneration[display.displayID, default: 0]

        ddcQueue.async { [weak self] in
            let result = DDCHelper.read(location: location)
            if let result, let self {
                self.stateLock.lock()
                self.ddcMaxValues[display.displayID] = result.max
                self.ddcFailures[display.displayID] = 0
                self.stateLock.unlock()
            }
            let value = result?.value
            DispatchQueue.main.async {
                guard let self else { return }
                self.stateLock.lock()
                self.ddcReadsInFlight.remove(display.displayID)
                self.stateLock.unlock()

                guard let index = self.displays.firstIndex(where: { $0.id == display.id }),
                      self.displays[index].isEnabled
                else { return }

                if self.brightnessGeneration[display.displayID, default: 0] != generation {
                    return
                }
                if let changed = self.lastBrightnessChange[display.displayID],
                   Date().timeIntervalSince(changed) < 0.7 {
                    return
                }

                guard let value else {
                    // Keep the display controllable. A failed probe is often
                    // transient (display asleep or DDC bus busy).
                    AppLog.write("DDC read failed for \(display.name); keeping cached brightness")
                    return
                }

                self.displays[index].method = .ddc
                self.displays[index].brightness = value
                self.cachedBrightness[display.cacheKey] = value
                self.saveBrightnessCache()
            }
        }
    }

    private func saveBrightnessCache() {
        UserDefaults.standard.set(cachedBrightness, forKey: Self.brightnessCacheKey)
    }

    // MARK: - Refresh

    /// Re-enables the built-in display when it is off and no other display is
    /// online. This happens when the last external display is unplugged while
    /// the built-in display is disabled.
    private func recoverBuiltInDisplayIfNeeded() {
        guard let builtInID = knownBuiltInDisplayID else { return }
        guard !isLidClosed else { return }
        guard recoveryAttempts < 3,
              Date().timeIntervalSince(lastRecoveryAttempt) > 3
        else { return }
        lastRecoveryAttempt = Date()
        recoveryAttempts += 1

        AppLog.write("no online display left; re-enabling built-in display \(builtInID)")
        let restored = PrivateDisplayAPI.setDisplayEnabled(builtInID, enabled: true)
        AppLog.write("re-enable built-in display success=\(restored)")
        if restored {
            recoveryAttempts = 0
            pendingEnabled[builtInID] = (true, Date().addingTimeInterval(2))
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
    }

    /// True when the MacBook lid is closed. Enabling the internal display in
    /// clamshell mode is not useful and can keep the Mac awake.
    private var isLidClosed: Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let state = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? Bool
        return state ?? false
    }

    func refresh(forceDDCRead: Bool = false) {
        let allIDs = PrivateDisplayAPI.allDisplayIDs()
        let ddcLocations = DDCDiscovery.externalDisplayLocations()
        self.ddcLocations = ddcLocations

        var nextDisplays: [ManagedDisplay] = []

        for id in allIDs {
            let identity = DisplayIdentity(id: id)
            if identity.isVirtual || identity.isAirPlay { continue }

            let isOnline = CGDisplayIsOnline(id) != 0
            let location = identity.location
            let hasDDC = location.map { ddcLocations.contains($0) } ?? false

            // Hide displays that are unplugged rather than turned off.
            if !isOnline && !identity.isBuiltIn && !hasDDC { continue }

            let cacheKey = location ?? identity.uuid ?? "display-\(id)"
            let rowID = identity.uuid ?? "location-\(cacheKey)"

            let name: String
            if identity.isBuiltIn {
                name = "Built-in Display"
            } else if let productName = identity.name, !productName.isEmpty {
                name = productName
            } else if let cachedName = cachedNames[cacheKey] {
                name = cachedName
            } else {
                name = "External Display"
            }

            if let productName = identity.name, !productName.isEmpty, !identity.isBuiltIn {
                cachedNames[cacheKey] = productName
            }

            var isEnabled = isOnline
            if let pending = pendingEnabled[id] {
                if pending.expires > Date() {
                    isEnabled = pending.enabled
                } else {
                    pendingEnabled.removeValue(forKey: id)
                }
            }

            var method: BrightnessMethod = .none
            var brightness = cachedBrightness[cacheKey] ?? 0.5

            if isOnline {
                if let nativeBrightness = PrivateDisplayAPI.brightness(of: id) {
                    method = .native
                    brightness = nativeBrightness
                    cachedBrightness[cacheKey] = nativeBrightness
                } else if hasDDC {
                    method = .ddc
                }
            }

            let display = ManagedDisplay(
                id: rowID,
                cacheKey: cacheKey,
                displayID: id,
                name: name,
                isBuiltIn: identity.isBuiltIn,
                isEnabled: isEnabled,
                location: location,
                method: method,
                brightness: brightness
            )

            if isOnline, method != .native, let location, hasDDC,
               Date() >= ddcReadyAt,
               forceDDCRead || (method == .ddc && cachedBrightness[cacheKey] == nil) {
                requestDDCRead(display, location: location)
            }

            nextDisplays.append(display)
        }

        // Remember the built-in display even while it is turned off. Its slot
        // can disappear from the display list entirely when the last external
        // display is unplugged.
        if let builtInID = allIDs.first(where: { DisplayIdentity(id: $0).isBuiltIn }),
           builtInID != knownBuiltInDisplayID {
            knownBuiltInDisplayID = builtInID
            UserDefaults.standard.set(Int(builtInID), forKey: Self.builtInDisplayKey)
        }

        nextDisplays.sort { lhs, rhs in
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let hasEnabledDisplay = nextDisplays.contains { $0.isEnabled }
        if hasEnabledDisplay {
            recoveryAttempts = 0
        } else {
            recoverBuiltInDisplayIfNeeded()
        }

        if nextDisplays != displays {
            let summary = nextDisplays
                .map { "\($0.displayID):\($0.name):enabled=\($0.isEnabled):method=\($0.method)" }
                .joined(separator: " | ")
            AppLog.write("displays updated: \(summary)")
            displays = nextDisplays
        }

        UserDefaults.standard.set(cachedNames, forKey: Self.nameCacheKey)
        saveBrightnessCache()
    }

    // MARK: - Keyboard brightness keys

    private func updateAccessibilityStatus() {
        let trusted = AXIsProcessTrusted()
        if trusted != accessibilityGranted {
            AppLog.write("accessibility changed to \(trusted)")
            accessibilityGranted = trusted
        }
        if trusted {
            startKeyTapIfNeeded()
        } else {
            if keyTap != nil {
                keyTap?.stop()
                keyTap = nil
            }
            keyboardTapActive = false
        }
    }

    private func startKeyTapIfNeeded() {
        guard keyTap == nil, AXIsProcessTrusted() else { return }
        let tap = BrightnessKeyTap()
        tap.handler = { [weak self] isUp in
            self?.handleBrightnessKey(isUp: isUp) ?? false
        }
        if tap.start() {
            keyTap = tap
            keyboardTapActive = true
            AppLog.write("keyboard tap active")
        } else {
            keyboardTapActive = false
            AppLog.write("keyboard tap inactive; check Accessibility permission")
        }
    }

    func restartKeyboardTap() {
        keyTap?.stop()
        keyTap = nil
        keyboardTapActive = false
        startKeyTapIfNeeded()
    }

    private func handleBrightnessKey(isUp: Bool) -> Bool {
        guard let target = targetDisplay() else {
            AppLog.write("brightness key pressed but no controllable display")
            return false
        }

        // Let macOS keep its own native OSD for the built-in display.
        if target.isBuiltIn, target.method == .native {
            return false
        }

        var current = target.brightness
        if target.method == .native,
           let actual = PrivateDisplayAPI.brightness(of: target.displayID) {
            current = actual
            if let index = displays.firstIndex(where: { $0.id == target.id }) {
                displays[index].brightness = actual
                cachedBrightness[target.cacheKey] = actual
            }
        }

        let step = 1.0 / 16.0
        let value = min(1, max(0, current + (isUp ? step : -step)))
        AppLog.write("brightness key \(isUp ? "up" : "down") target=\(target.name) method=\(target.method) \(current) -> \(value)")
        setBrightness(target, value)
        brightnessOSD.show(brightness: value, displayID: target.displayID)
        return true
    }

    private func targetDisplay() -> ManagedDisplay? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
           let display = displays.first(where: {
               $0.displayID == screen.displayID && $0.isEnabled && $0.isControllable
           }) {
            return display
        }
        return displays.first(where: { $0.isEnabled && $0.isControllable })
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
        if !accessibilityGranted,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Messages

    private func show(message: String) {
        messageWorkItem?.cancel()
        self.message = message
        let workItem = DispatchWorkItem { [weak self] in
            self?.message = nil
        }
        messageWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: workItem)
    }
}
