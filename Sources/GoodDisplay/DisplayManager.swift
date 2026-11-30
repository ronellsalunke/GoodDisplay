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
    private struct PendingDDCWrite {
        let displayName: String
        let cacheKey: String
        let location: String
        let value: Double
        let fallbackBrightness: Double
        let brightnessGen: Int
        let topologyGen: Int
    }

    @Published private(set) var displays: [ManagedDisplay] = []
    @Published private(set) var accessibilityGranted = AXIsProcessTrusted()
    @Published private(set) var keyboardTapActive = false
    @Published private(set) var message: String?

    private var ddcLocations: Set<String> = []
    private var cachedNames: [String: String]
    private var lastSavedNames: [String: String]
    private var cachedBrightness: [String: Double]
    private var lastSavedBrightness: [String: Double]
    private var cachedDDCMaxValues: [String: Int]
    private var lastSavedDDCMaxValues: [String: Int]
    private var lastConfirmedBrightness: [String: Double] = [:]

    private var pendingEnabled: [CGDirectDisplayID: (enabled: Bool, expires: Date)] = [:]
    private var activeToggle: (displayID: CGDirectDisplayID, enabled: Bool, expires: Date)?
    private var appDisabledDisplays: Set<CGDirectDisplayID> = []
    private var knownBuiltInDisplayID: CGDirectDisplayID?
    private var lastRecoveryAttempt = Date.distantPast
    private var recoveryAttempts = 0
    private var reconfigurationRegistered = false
    private var reconfigurationInProgress = false

    private let ddcQueue = DispatchQueue(label: "com.ronell.gooddisplay.ddc", qos: .userInitiated)
    private let stateLock = NSLock()
    // Protected by `stateLock`.
    private var ddcReadyAt = Date.distantPast
    private var topologyGeneration = 0
    private var ddcMaxValues: [String: UInt16] = [:]
    private var lastDDCWrite: [CGDirectDisplayID: Date] = [:]
    private var ddcWriteFailures: [CGDirectDisplayID: Int] = [:]
    private var pendingWrites: [CGDirectDisplayID: PendingDDCWrite] = [:]
    private var activeWriters: Set<CGDirectDisplayID> = []
    private var ddcReadsInFlight: Set<CGDirectDisplayID> = []

    // Main-thread only.
    private var lastBrightnessChange: [CGDirectDisplayID: Date] = [:]
    private var brightnessGeneration: [CGDirectDisplayID: Int] = [:]

    private lazy var brightnessOSD = BrightnessOSD()
    private var keyTap: BrightnessKeyTap?
    private var statusTimer: Timer?
    private var brightnessTimer: Timer?
    private var messageWorkItem: DispatchWorkItem?
    private var topologyRefreshWorkItem: DispatchWorkItem?
    private var toggleIntermediateWorkItem: DispatchWorkItem?
    private var toggleVerifyWorkItem: DispatchWorkItem?
    private var recoveryRetryWorkItem: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private static let nameCacheKey = "cachedDisplayNames"
    private static let brightnessCacheKey = "cachedBrightness"
    private static let ddcMaxCacheKey = "cachedDDCMaxValues"
    private static let builtInDisplayKey = "knownBuiltInDisplayID"
    private static let maxRecoveryAttempts = 5

    private static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
        guard let userInfo else { return }
        let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
        manager.handleDisplayReconfiguration(displayID: displayID, flags: flags)
    }

    init() {
        let names = UserDefaults.standard.dictionary(forKey: Self.nameCacheKey) as? [String: String] ?? [:]
        cachedNames = names
        lastSavedNames = names

        let brightness = UserDefaults.standard.dictionary(forKey: Self.brightnessCacheKey) as? [String: Double] ?? [:]
        cachedBrightness = brightness
        lastSavedBrightness = brightness

        let savedMax = UserDefaults.standard.dictionary(forKey: Self.ddcMaxCacheKey) as? [String: Int] ?? [:]
        var validMaxInt: [String: Int] = [:]
        var validMaxUInt16: [String: UInt16] = [:]
        for (key, value) in savedMax where value > 0 && value <= Int(UInt16.max) {
            validMaxInt[key] = value
            validMaxUInt16[key] = UInt16(value)
        }
        cachedDDCMaxValues = validMaxInt
        lastSavedDDCMaxValues = validMaxInt
        ddcMaxValues = validMaxUInt16

        let savedBuiltInID = UserDefaults.standard.object(forKey: Self.builtInDisplayKey) as? Int
        knownBuiltInDisplayID = savedBuiltInID.map { CGDirectDisplayID($0) }
    }

    // MARK: - Lifecycle

    func start() {
        AppLog.write("app started, accessibility=\(AXIsProcessTrusted())")

        let regStatus = CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        reconfigurationRegistered = (regStatus == .success)
        AppLog.write("CGDisplayRegisterReconfigurationCallback status=\(regStatus.rawValue)")

        refresh(allowRecovery: true)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            AppLog.write("screen parameters changed")
            self.noteTopologyChange(settleDelay: 2.0)
            self.scheduleTopologyRefresh(delay: 0.35)
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            AppLog.write("system woke")
            self.noteTopologyChange(settleDelay: 2.0)
            self.scheduleTopologyRefresh(delay: 0.5)
            self.updateAccessibilityStatus()
        }

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateAccessibilityStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    func stop() {
        statusTimer?.invalidate()
        statusTimer = nil
        brightnessTimer?.invalidate()
        brightnessTimer = nil

        messageWorkItem?.cancel()
        messageWorkItem = nil
        topologyRefreshWorkItem?.cancel()
        topologyRefreshWorkItem = nil
        toggleIntermediateWorkItem?.cancel()
        toggleIntermediateWorkItem = nil
        toggleVerifyWorkItem?.cancel()
        toggleVerifyWorkItem = nil
        recoveryRetryWorkItem?.cancel()
        recoveryRetryWorkItem = nil

        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        if reconfigurationRegistered {
            let removeStatus = CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
            reconfigurationRegistered = false
            AppLog.write("CGDisplayRemoveReconfigurationCallback status=\(removeStatus.rawValue)")
        }

        noteTopologyChange(settleDelay: 0)

        keyTap?.stop()
        keyTap = nil

        if let builtInID = knownBuiltInDisplayID,
           appDisabledDisplays.contains(builtInID),
           CGDisplayIsOnline(builtInID) == 0 {
            AppLog.write("app stopping with app-disabled built-in display \(builtInID) offline; re-enabling")
            let restored = PrivateDisplayAPI.setDisplayEnabled(builtInID, enabled: true)
            AppLog.write("re-enable built-in display on quit success=\(restored)")
            if restored {
                appDisabledDisplays.remove(builtInID)
            }
        }
    }

    // MARK: - Menu

    func menuOpened() {
        refresh(forceDDCRead: true, allowRecovery: false)
        brightnessTimer?.invalidate()
        let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.refreshNativeBrightness()
        }
        RunLoop.main.add(timer, forMode: .common)
        brightnessTimer = timer
    }

    func menuClosed() {
        brightnessTimer?.invalidate()
        brightnessTimer = nil
    }

    // MARK: - Display toggles

    func setEnabled(_ display: ManagedDisplay, _ enabled: Bool) {
        pruneExpiredPendingToggles()
        if activeToggle != nil || !pendingEnabled.isEmpty {
            AppLog.write("ignoring toggle id=\(display.displayID) enabled=\(enabled): another toggle is in flight")
            refresh(allowRecovery: false)
            return
        }

        refresh(allowRecovery: false)

        if !enabled {
            // Count only displays the window server confirms as online and active
            // and that are not pending disable.
            let otherConfirmedActive = displays.contains {
                $0.displayID != display.displayID
                    && CGDisplayIsOnline($0.displayID) != 0
                    && CGDisplayIsActive($0.displayID) != 0
                    && pendingEnabled[$0.displayID]?.enabled != false
            }
            if !otherConfirmedActive {
                show(message: "You can't turn off the only display.")
                return
            }
        }

        noteTopologyChange(settleDelay: 2.0)

        guard PrivateDisplayAPI.setDisplayEnabled(display.displayID, enabled: enabled) else {
            show(message: enabled ? "Couldn't turn on \(display.name)." : "Couldn't turn off \(display.name).")
            refresh(allowRecovery: false)
            return
        }

        if !enabled {
            appDisabledDisplays.insert(display.displayID)
        }

        let expires = Date().addingTimeInterval(2.5)
        activeToggle = (display.displayID, enabled, expires)
        pendingEnabled[display.displayID] = (enabled, expires)
        refresh(allowRecovery: false)

        toggleIntermediateWorkItem?.cancel()
        let intermediate = DispatchWorkItem { [weak self] in
            self?.refresh(allowRecovery: false)
        }
        toggleIntermediateWorkItem = intermediate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: intermediate)

        toggleVerifyWorkItem?.cancel()
        let verify = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.toggleVerifyWorkItem = nil
            if self.activeToggle?.displayID == display.displayID {
                self.activeToggle = nil
            }
            self.pendingEnabled.removeValue(forKey: display.displayID)

            let isOnline = CGDisplayIsOnline(display.displayID) != 0
            if isOnline {
                self.appDisabledDisplays.remove(display.displayID)
            }
            if isOnline != enabled {
                self.show(message: enabled ? "Couldn't turn on \(display.name)." : "Couldn't turn off \(display.name).")
            }
            self.refresh(allowRecovery: true)
        }
        toggleVerifyWorkItem = verify
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: verify)
    }

    // MARK: - Brightness

    @discardableResult
    func setBrightness(_ display: ManagedDisplay, _ value: Double) -> Bool {
        let clamped = max(0, min(1, value))
        guard let index = displays.firstIndex(where: { $0.id == display.id }) else { return false }

        let previousBrightness = displays[index].brightness
        lastBrightnessChange[display.displayID] = Date()
        let generation = brightnessGeneration[display.displayID, default: 0] + 1
        brightnessGeneration[display.displayID] = generation

        switch display.method {
        case .native:
            if PrivateDisplayAPI.setBrightness(clamped, for: display.displayID) {
                displays[index].brightness = clamped
                lastConfirmedBrightness[display.cacheKey] = clamped
                cachedBrightness[display.cacheKey] = clamped
                saveBrightnessCacheIfNeeded()
                return true
            }
            let reverted = PrivateDisplayAPI.brightness(of: display.displayID)
                ?? lastConfirmedBrightness[display.cacheKey]
                ?? previousBrightness
            displays[index].brightness = reverted
            lastConfirmedBrightness[display.cacheKey] = reverted
            cachedBrightness[display.cacheKey] = reverted
            saveBrightnessCacheIfNeeded()
            AppLog.write("native brightness write \(clamped) failed for \(display.name) (id=\(display.displayID)); reverted to \(reverted)")
            show(message: "Couldn't change brightness for \(display.name).")
            return false

        case .ddc:
            guard let location = display.location, ddcLocations.contains(location) else { return false }
            let fallback = lastConfirmedBrightness[display.cacheKey] ?? previousBrightness
            displays[index].brightness = clamped
            cachedBrightness[display.cacheKey] = clamped
            saveBrightnessCacheIfNeeded()
            enqueueDDCWrite(
                displayID: display.displayID,
                displayName: display.name,
                cacheKey: display.cacheKey,
                location: location,
                value: clamped,
                fallbackBrightness: fallback,
                brightnessGen: generation
            )
            return true

        case .none:
            return false
        }
    }

    private func enqueueDDCWrite(
        displayID: CGDirectDisplayID,
        displayName: String,
        cacheKey: String,
        location: String,
        value: Double,
        fallbackBrightness: Double,
        brightnessGen: Int
    ) {
        stateLock.lock()
        let topologyGen = topologyGeneration
        pendingWrites[displayID] = PendingDDCWrite(
            displayName: displayName,
            cacheKey: cacheKey,
            location: location,
            value: value,
            fallbackBrightness: fallbackBrightness,
            brightnessGen: brightnessGen,
            topologyGen: topologyGen
        )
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
                guard let next = self.pendingWrites.removeValue(forKey: displayID) else {
                    self.activeWriters.remove(displayID)
                    self.stateLock.unlock()
                    return
                }
                self.stateLock.unlock()

                // Give the display link a moment to settle after a
                // reconfiguration. Talking DDC too early can wedge the I2C
                // channel until the Mac restarts.
                guard self.waitForDDCReady(expectedTopologyGeneration: next.topologyGen) else {
                    continue
                }

                // Pace writes. Some monitors, including the LG UltraFine,
                // lock their DDC channel when it is hammered by key repeats.
                self.stateLock.lock()
                let lastWrite = self.lastDDCWrite[displayID]
                self.stateLock.unlock()
                if let lastWrite {
                    let wait = 0.2 - Date().timeIntervalSince(lastWrite)
                    if wait > 0 {
                        guard self.sleepUnlessTopologyChanged(wait, expectedTopologyGeneration: next.topologyGen) else {
                            continue
                        }
                    }
                }

                // Re-check topology and whether a newer slider/key value has
                // superseded this pending write during the settle/pacing sleep.
                self.stateLock.lock()
                let topologyMatches = self.topologyGeneration == next.topologyGen
                let superseded = self.pendingWrites[displayID] != nil
                var knownMax = self.ddcMaxValues[next.cacheKey]
                self.stateLock.unlock()

                guard topologyMatches else { continue }
                if superseded { continue }

                // If no validated max value is known yet for this monitor,
                // probe before scaling so 0..255 monitors are not scaled
                // against an assumed 100 maximum. Retry on subsequent writes
                // until a read succeeds and persists the validated maximum.
                if knownMax == nil {
                    if let probed = DDCHelper.read(location: next.location), probed.max > 0 {
                        self.stateLock.lock()
                        let stillSameTopology = self.topologyGeneration == next.topologyGen
                        if stillSameTopology {
                            self.ddcMaxValues[next.cacheKey] = probed.max
                            knownMax = probed.max
                        }
                        self.stateLock.unlock()
                        if stillSameTopology {
                            DispatchQueue.main.async { [weak self] in
                                self?.recordValidatedDDCMax(probed.max, for: next.cacheKey)
                            }
                            guard self.sleepUnlessTopologyChanged(0.04, expectedTopologyGeneration: next.topologyGen) else {
                                continue
                            }
                        } else {
                            continue
                        }
                    }
                }

                // Final topology guard right before spawning the helper process.
                guard self.currentTopologyGeneration() == next.topologyGen else {
                    continue
                }

                let maximum = knownMax ?? 100
                let success = DDCHelper.write(location: next.location, value: next.value, max: maximum)

                self.stateLock.lock()
                self.lastDDCWrite[displayID] = Date()
                let failures = success ? 0 : (self.ddcWriteFailures[displayID] ?? 0) + 1
                self.ddcWriteFailures[displayID] = failures
                self.stateLock.unlock()

                AppLog.write("DDC write \(next.value) (max=\(maximum)) for display \(displayID) success=\(success)")

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.currentTopologyGeneration() == next.topologyGen else { return }

                    if success {
                        self.lastConfirmedBrightness[next.cacheKey] = next.value
                        return
                    }

                    // Only reconcile if no newer brightness change superseded this write.
                    guard self.brightnessGeneration[displayID, default: 0] == next.brightnessGen else {
                        return
                    }
                    guard let index = self.displays.firstIndex(where: { $0.displayID == displayID }),
                          self.displays[index].isEnabled
                    else { return }

                    let reverted = self.lastConfirmedBrightness[next.cacheKey] ?? next.fallbackBrightness
                    self.displays[index].brightness = reverted
                    self.cachedBrightness[next.cacheKey] = reverted
                    self.saveBrightnessCacheIfNeeded()

                    if failures == 1 {
                        self.requestDDCRead(
                            self.displays[index],
                            location: next.location,
                            ignoreRecentChangeGuard: true
                        )
                    } else if failures >= 2 {
                        self.show(message: "Couldn't change brightness for \(next.displayName).")
                    }
                }

                // Back off while a display is not answering, instead of
                // spawning a doomed helper for every key press.
                if !success, failures >= 2 {
                    _ = self.sleepUnlessTopologyChanged(
                        min(5, Double(failures - 1)),
                        expectedTopologyGeneration: next.topologyGen
                    )
                }
                usleep(20_000)
            }
        }
    }

    private func refreshNativeBrightness() {
        var changed = false
        for index in displays.indices {
            let display = displays[index]
            guard display.isEnabled, display.method == .native,
                  let value = PrivateDisplayAPI.brightness(of: display.displayID)
            else { continue }
            lastConfirmedBrightness[display.cacheKey] = value
            if abs(value - display.brightness) > 0.002 {
                displays[index].brightness = value
                cachedBrightness[display.cacheKey] = value
                changed = true
            }
        }
        if changed {
            saveBrightnessCacheIfNeeded()
        }
    }

    private func requestDDCRead(
        _ display: ManagedDisplay,
        location: String,
        ignoreRecentChangeGuard: Bool = false
    ) {
        stateLock.lock()
        guard !ddcReadsInFlight.contains(display.displayID) else {
            stateLock.unlock()
            return
        }
        ddcReadsInFlight.insert(display.displayID)
        let topologyGen = topologyGeneration
        stateLock.unlock()

        let generation = brightnessGeneration[display.displayID, default: 0]

        ddcQueue.async { [weak self] in
            guard let self else { return }

            guard self.waitForDDCReady(expectedTopologyGeneration: topologyGen) else {
                self.finishDDCReadInFlight(display.displayID)
                return
            }

            guard self.currentTopologyGeneration() == topologyGen else {
                self.finishDDCReadInFlight(display.displayID)
                return
            }

            let result = DDCHelper.read(location: location)

            guard self.currentTopologyGeneration() == topologyGen else {
                self.finishDDCReadInFlight(display.displayID)
                return
            }

            if let result, result.max > 0 {
                self.stateLock.lock()
                if self.topologyGeneration == topologyGen {
                    self.ddcMaxValues[display.cacheKey] = result.max
                }
                self.stateLock.unlock()
            }

            DispatchQueue.main.async {
                self.finishDDCReadInFlight(display.displayID)

                guard self.currentTopologyGeneration() == topologyGen else { return }

                if let result, result.max > 0 {
                    self.recordValidatedDDCMax(result.max, for: display.cacheKey)
                }

                guard let index = self.displays.firstIndex(where: { $0.id == display.id }),
                      self.displays[index].isEnabled
                else { return }

                if self.brightnessGeneration[display.displayID, default: 0] != generation {
                    return
                }
                if !ignoreRecentChangeGuard,
                   let changed = self.lastBrightnessChange[display.displayID],
                   Date().timeIntervalSince(changed) < 0.7 {
                    return
                }

                guard let value = result?.value else {
                    // Keep the display controllable. A failed probe is often
                    // transient (display asleep or DDC bus busy).
                    AppLog.write("DDC read failed for \(display.name); keeping cached brightness")
                    return
                }

                self.displays[index].method = .ddc
                self.displays[index].brightness = value
                self.lastConfirmedBrightness[display.cacheKey] = value
                self.cachedBrightness[display.cacheKey] = value
                self.saveBrightnessCacheIfNeeded()
            }
        }
    }

    private func finishDDCReadInFlight(_ displayID: CGDirectDisplayID) {
        stateLock.lock()
        ddcReadsInFlight.remove(displayID)
        stateLock.unlock()
    }

    // MARK: - DDC synchronization helpers

    private func noteTopologyChange(settleDelay: TimeInterval) {
        stateLock.lock()
        topologyGeneration &+= 1
        if settleDelay > 0 {
            let targetReadyAt = Date().addingTimeInterval(settleDelay)
            if targetReadyAt > ddcReadyAt {
                ddcReadyAt = targetReadyAt
            }
        }
        pendingWrites.removeAll()
        ddcWriteFailures.removeAll()
        stateLock.unlock()
    }

    private func currentTopologyGeneration() -> Int {
        stateLock.lock()
        let generation = topologyGeneration
        stateLock.unlock()
        return generation
    }

    private func isDDCReadyNow() -> Bool {
        stateLock.lock()
        let ready = Date() >= ddcReadyAt
        stateLock.unlock()
        return ready
    }

    private func hasValidatedDDCMax(for cacheKey: String) -> Bool {
        stateLock.lock()
        let exists = ddcMaxValues[cacheKey] != nil
        stateLock.unlock()
        return exists
    }

    /// Waits while `ddcReadyAt` is in the future, re-reading under `stateLock`
    /// after each slice so a new reconfiguration extends the wait and a
    /// topology change aborts promptly.
    private func waitForDDCReady(expectedTopologyGeneration: Int) -> Bool {
        while true {
            stateLock.lock()
            let currentTopology = topologyGeneration
            let remaining = ddcReadyAt.timeIntervalSinceNow
            stateLock.unlock()

            if currentTopology != expectedTopologyGeneration {
                return false
            }
            if remaining <= 0 {
                return true
            }
            Thread.sleep(forTimeInterval: min(remaining, 0.1))
        }
    }

    private func sleepUnlessTopologyChanged(_ duration: TimeInterval, expectedTopologyGeneration: Int) -> Bool {
        let deadline = Date().addingTimeInterval(duration)
        while true {
            if currentTopologyGeneration() != expectedTopologyGeneration {
                return false
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return true
            }
            Thread.sleep(forTimeInterval: min(remaining, 0.1))
        }
    }

    // MARK: - Cache persistence

    private func saveNameCacheIfNeeded() {
        guard cachedNames != lastSavedNames else { return }
        UserDefaults.standard.set(cachedNames, forKey: Self.nameCacheKey)
        lastSavedNames = cachedNames
    }

    private func saveBrightnessCacheIfNeeded() {
        guard cachedBrightness != lastSavedBrightness else { return }
        UserDefaults.standard.set(cachedBrightness, forKey: Self.brightnessCacheKey)
        lastSavedBrightness = cachedBrightness
    }

    private func recordValidatedDDCMax(_ maxValue: UInt16, for cacheKey: String) {
        let intValue = Int(maxValue)
        guard cachedDDCMaxValues[cacheKey] != intValue else { return }
        cachedDDCMaxValues[cacheKey] = intValue
        guard cachedDDCMaxValues != lastSavedDDCMaxValues else { return }
        UserDefaults.standard.set(cachedDDCMaxValues, forKey: Self.ddcMaxCacheKey)
        lastSavedDDCMaxValues = cachedDDCMaxValues
    }

    // MARK: - Reconfiguration and recovery

    private func handleDisplayReconfiguration(
        displayID: CGDirectDisplayID,
        flags: CGDisplayChangeSummaryFlags
    ) {
        let flagNames = Self.describeReconfigurationFlags(flags)
        AppLog.write("display reconfiguration id=\(displayID) flags=\(flagNames) raw=0x\(String(flags.rawValue, radix: 16))")
        noteTopologyChange(settleDelay: 2.0)

        let update = { [weak self] in
            guard let self else { return }
            if flags.contains(.beginConfigurationFlag) {
                self.reconfigurationInProgress = true
                // Safety fallback so a missed completion callback never leaves
                // recovery suppressed indefinitely.
                self.scheduleTopologyRefresh(delay: 1.0)
            } else {
                self.reconfigurationInProgress = false
                self.scheduleTopologyRefresh(delay: 0.35)
            }
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private static func describeReconfigurationFlags(_ flags: CGDisplayChangeSummaryFlags) -> String {
        var names: [String] = []
        if flags.contains(.beginConfigurationFlag) { names.append("begin") }
        if flags.contains(.movedFlag) { names.append("moved") }
        if flags.contains(.setMainFlag) { names.append("setMain") }
        if flags.contains(.setModeFlag) { names.append("setMode") }
        if flags.contains(.addFlag) { names.append("add") }
        if flags.contains(.removeFlag) { names.append("remove") }
        if flags.contains(.enabledFlag) { names.append("enabled") }
        if flags.contains(.disabledFlag) { names.append("disabled") }
        if flags.contains(.mirrorFlag) { names.append("mirror") }
        if flags.contains(.unMirrorFlag) { names.append("unMirror") }
        if flags.contains(.desktopShapeChangedFlag) { names.append("desktopShape") }
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    private func scheduleTopologyRefresh(delay: TimeInterval) {
        topologyRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.topologyRefreshWorkItem = nil
            self.reconfigurationInProgress = false
            self.refresh(allowRecovery: true)
        }
        topologyRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func pruneExpiredPendingToggles() {
        let now = Date()
        if let active = activeToggle, active.expires <= now {
            activeToggle = nil
        }
        pendingEnabled = pendingEnabled.filter { $0.value.expires > now }
    }

    private var isTopologySettling: Bool {
        reconfigurationInProgress
            || topologyRefreshWorkItem != nil
            || activeToggle != nil
            || !pendingEnabled.isEmpty
    }

    /// Re-enables the built-in display when it is off and no other display is
    /// online. This happens when the last external display is unplugged while
    /// the built-in display is disabled.
    private func recoverBuiltInDisplayIfNeeded() {
        guard let builtInID = knownBuiltInDisplayID else { return }
        guard !isLidClosed else { return }
        guard recoveryAttempts < Self.maxRecoveryAttempts else {
            AppLog.write("recovery limit (\(Self.maxRecoveryAttempts)) reached for built-in display \(builtInID)")
            return
        }

        let elapsed = Date().timeIntervalSince(lastRecoveryAttempt)
        if elapsed < 3.0 {
            scheduleRecoveryRetry(after: 3.0 - elapsed + 0.1)
            return
        }

        recoveryRetryWorkItem?.cancel()
        recoveryRetryWorkItem = nil

        lastRecoveryAttempt = Date()
        recoveryAttempts += 1

        AppLog.write("no online display left; re-enabling built-in display \(builtInID) (attempt \(recoveryAttempts)/\(Self.maxRecoveryAttempts))")
        let restored = PrivateDisplayAPI.setDisplayEnabled(builtInID, enabled: true)
        AppLog.write("re-enable built-in display success=\(restored)")

        if restored {
            let expires = Date().addingTimeInterval(2.5)
            activeToggle = (builtInID, true, expires)
            pendingEnabled[builtInID] = (true, expires)
            refresh(allowRecovery: false)

            toggleVerifyWorkItem?.cancel()
            let verify = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.toggleVerifyWorkItem = nil
                if self.activeToggle?.displayID == builtInID {
                    self.activeToggle = nil
                }
                self.pendingEnabled.removeValue(forKey: builtInID)
                if CGDisplayIsOnline(builtInID) != 0 {
                    self.appDisabledDisplays.remove(builtInID)
                }
                self.refresh(allowRecovery: true)
            }
            toggleVerifyWorkItem = verify
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: verify)
        } else if recoveryAttempts < Self.maxRecoveryAttempts {
            scheduleRecoveryRetry(after: 3.0)
        }
    }

    private func scheduleRecoveryRetry(after delay: TimeInterval) {
        guard recoveryRetryWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryRetryWorkItem = nil
            self.refresh(allowRecovery: true)
        }
        recoveryRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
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

    // MARK: - Refresh

    func refresh(forceDDCRead: Bool = false, allowRecovery: Bool = true) {
        guard let allIDs = PrivateDisplayAPI.allDisplayIDs() else {
            AppLog.write("display enumeration failed; preserving current display state")
            return
        }

        pruneExpiredPendingToggles()
        let ddcLocations = DDCDiscovery.externalDisplayLocations()
        self.ddcLocations = ddcLocations

        let ddcReady = isDDCReadyNow()
        var discoveredBuiltInID: CGDirectDisplayID?
        var nextDisplays: [ManagedDisplay] = []

        for id in allIDs {
            let identity = DisplayIdentity(id: id)
            if identity.isBuiltIn, discoveredBuiltInID == nil {
                discoveredBuiltInID = id
            }
            if identity.isVirtual || identity.isAirPlay { continue }

            let isOnline = CGDisplayIsOnline(id) != 0
            if isOnline, pendingEnabled[id]?.enabled != false {
                appDisabledDisplays.remove(id)
            }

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

            let isEnabled = pendingEnabled[id]?.enabled ?? isOnline

            var method: BrightnessMethod = .none
            var brightness = cachedBrightness[cacheKey] ?? 0.5

            if isOnline {
                if let nativeBrightness = PrivateDisplayAPI.brightness(of: id) {
                    method = .native
                    brightness = nativeBrightness
                    lastConfirmedBrightness[cacheKey] = nativeBrightness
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

            let needsDDCRead = forceDDCRead
                || (method == .ddc && (cachedBrightness[cacheKey] == nil || !hasValidatedDDCMax(for: cacheKey)))
            if isOnline, method != .native, let location, hasDDC, ddcReady, needsDDCRead {
                requestDDCRead(display, location: location)
            }

            nextDisplays.append(display)
        }

        // Remember the built-in display even while it is turned off. Its slot
        // can disappear from the display list entirely when the last external
        // display is unplugged.
        if let builtInID = discoveredBuiltInID, builtInID != knownBuiltInDisplayID {
            knownBuiltInDisplayID = builtInID
            UserDefaults.standard.set(Int(builtInID), forKey: Self.builtInDisplayKey)
        }

        nextDisplays.sort { lhs, rhs in
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        if nextDisplays != displays {
            let summary = nextDisplays
                .map { "\($0.displayID):\($0.name):enabled=\($0.isEnabled):method=\($0.method)" }
                .joined(separator: " | ")
            AppLog.write("displays updated: \(summary)")
            displays = nextDisplays
        }

        saveNameCacheIfNeeded()
        saveBrightnessCacheIfNeeded()

        let hasUsableDisplay = nextDisplays.contains { CGDisplayIsOnline($0.displayID) != 0 }
        if hasUsableDisplay {
            recoveryAttempts = 0
            recoveryRetryWorkItem?.cancel()
            recoveryRetryWorkItem = nil
        } else if allowRecovery, !isTopologySettling {
            recoverBuiltInDisplayIfNeeded()
        }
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
            lastConfirmedBrightness[target.cacheKey] = actual
            if let index = displays.firstIndex(where: { $0.id == target.id }) {
                displays[index].brightness = actual
                cachedBrightness[target.cacheKey] = actual
            }
        }

        let step = 1.0 / 16.0
        let value = min(1, max(0, current + (isUp ? step : -step)))
        AppLog.write("brightness key \(isUp ? "up" : "down") target=\(target.name) method=\(target.method) \(current) -> \(value)")
        if setBrightness(target, value) {
            brightnessOSD.show(brightness: value, displayID: target.displayID)
        }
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
