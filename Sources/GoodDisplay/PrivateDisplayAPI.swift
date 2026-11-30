import CoreGraphics
import Foundation
import IOKit

/// Thin wrapper around the private display APIs used by macOS display utilities.
/// Symbols are resolved at runtime so the app does not link private frameworks.
enum PrivateDisplayAPI {
    typealias GetDisplayListFn = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>, UnsafeMutablePointer<UInt32>) -> CGError
    typealias ConfigureEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias CanChangeBrightnessFn = @convention(c) (CGDirectDisplayID) -> Bool
    typealias DisplayInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let coreGraphics = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)

    private static func symbol<T>(_ name: String, in handles: [UnsafeMutableRawPointer?]) -> T? {
        for handle in handles {
            if let handle, let raw = dlsym(handle, name) {
                return unsafeBitCast(raw, to: T.self)
            }
        }
        return nil
    }

    private static let getDisplayList: GetDisplayListFn? = symbol("CGSGetDisplayList", in: [skyLight, coreGraphics])
    private static let configureDisplayEnabled: ConfigureEnabledFn? = symbol("CGSConfigureDisplayEnabled", in: [skyLight, coreGraphics])
    private static let getBrightness: GetBrightnessFn? = symbol("DisplayServicesGetBrightness", in: [displayServices])
    private static let setBrightness: SetBrightnessFn? = symbol("DisplayServicesSetBrightness", in: [displayServices])
    private static let canChangeBrightness: CanChangeBrightnessFn? = symbol("DisplayServicesCanChangeBrightness", in: [displayServices])
    private static let displayInfo: DisplayInfoFn? = symbol("CoreDisplay_DisplayCreateInfoDictionary", in: [coreDisplay])

    /// All display slots known to the window server, including disabled displays.
    /// Returns `nil` if display enumeration fails so callers do not mistake an
    /// error for zero online displays.
    static func allDisplayIDs() -> [CGDirectDisplayID]? {
        if let getDisplayList {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            let status = getDisplayList(UInt32(ids.count), &ids, &count)
            if status == .success {
                return Array(ids.prefix(min(Int(count), ids.count)))
            }
            AppLog.write("CGSGetDisplayList failed with CGError \(status.rawValue)")
        }

        var onlineCount: UInt32 = 0
        let countStatus = CGGetOnlineDisplayList(0, nil, &onlineCount)
        guard countStatus == .success else {
            AppLog.write("CGGetOnlineDisplayList(count) failed with CGError \(countStatus.rawValue)")
            return nil
        }
        guard onlineCount > 0 else { return [] }

        var online = [CGDirectDisplayID](repeating: 0, count: Int(onlineCount))
        var actualCount: UInt32 = 0
        let listStatus = CGGetOnlineDisplayList(onlineCount, &online, &actualCount)
        guard listStatus == .success else {
            AppLog.write("CGGetOnlineDisplayList(list) failed with CGError \(listStatus.rawValue)")
            return nil
        }
        return Array(online.prefix(min(Int(actualCount), online.count)))
    }

    static func displayInfoDictionary(_ id: CGDirectDisplayID) -> NSDictionary? {
        guard let displayInfo else { return nil }
        return displayInfo(id)?.takeRetainedValue() as NSDictionary?
    }

    /// Enables or disables a display for the current login session.
    static func setDisplayEnabled(_ id: CGDirectDisplayID, enabled: Bool) -> Bool {
        let onlineBefore = CGDisplayIsOnline(id) != 0
        let activeBefore = CGDisplayIsActive(id) != 0
        guard let configureDisplayEnabled else {
            AppLog.write("setDisplayEnabled id=\(id) enabled=\(enabled) failed: CGSConfigureDisplayEnabled unavailable")
            return false
        }

        var configuration: CGDisplayConfigRef?
        let beginResult = CGBeginDisplayConfiguration(&configuration)
        guard beginResult == .success, let configuration else {
            AppLog.write("setDisplayEnabled id=\(id) enabled=\(enabled) begin=\(beginResult.rawValue) online=\(onlineBefore) active=\(activeBefore)")
            return false
        }

        let configureResult = configureDisplayEnabled(configuration, id, enabled)
        guard configureResult == .success else {
            let cancelResult = CGCancelDisplayConfiguration(configuration)
            AppLog.write("setDisplayEnabled id=\(id) enabled=\(enabled) stage=\(configureResult.rawValue) cancel=\(cancelResult.rawValue) online=\(onlineBefore) active=\(activeBefore)")
            return false
        }

        let completeResult = CGCompleteDisplayConfiguration(configuration, .forSession)
        let onlineAfter = CGDisplayIsOnline(id) != 0
        let activeAfter = CGDisplayIsActive(id) != 0

        let succeeded: Bool
        if completeResult == .success {
            succeeded = true
        } else if completeResult == .illegalArgument {
            // kCGErrorIllegalArgument (1001) can indicate a no-op configuration;
            // only treat it as success when the display already matches the target state.
            succeeded = onlineAfter == enabled
        } else {
            succeeded = false
        }

        AppLog.write(
            "setDisplayEnabled id=\(id) enabled=\(enabled) stage=\(configureResult.rawValue) complete=\(completeResult.rawValue) online=\(onlineBefore)->\(onlineAfter) active=\(activeBefore)->\(activeAfter) ok=\(succeeded)"
        )
        return succeeded
    }

    static func brightness(of id: CGDirectDisplayID) -> Double? {
        if let canChangeBrightness, !canChangeBrightness(id) {
            return nil
        }
        var value: Float = 0
        guard let getBrightness, getBrightness(id, &value) == 0, value >= 0, value <= 1 else {
            return nil
        }
        return Double(value)
    }

    @discardableResult
    static func setBrightness(_ value: Double, for id: CGDirectDisplayID) -> Bool {
        guard let setBrightness else { return false }
        return setBrightness(id, Float(max(0, min(1, value)))) == 0
    }
}
