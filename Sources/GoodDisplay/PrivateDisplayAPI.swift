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
    static func allDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        if let getDisplayList, getDisplayList(32, &ids, &count) == .success {
            return Array(ids.prefix(Int(count)))
        }
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &onlineCount)
        var online = [CGDirectDisplayID](repeating: 0, count: Int(onlineCount))
        CGGetOnlineDisplayList(onlineCount, &online, &onlineCount)
        return Array(online.prefix(Int(onlineCount)))
    }

    static func displayInfoDictionary(_ id: CGDirectDisplayID) -> NSDictionary? {
        guard let displayInfo else { return nil }
        return displayInfo(id)?.takeRetainedValue() as NSDictionary?
    }

    /// Enables or disables a display for the current login session.
    static func setDisplayEnabled(_ id: CGDirectDisplayID, enabled: Bool) -> Bool {
        guard let configureDisplayEnabled else { return false }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else {
            return false
        }
        let configureResult = configureDisplayEnabled(configuration, id, enabled)
        let completeResult = CGCompleteDisplayConfiguration(configuration, .forSession)
        // kCGErrorIllegalArgument (1001) means the configuration had no effect.
        return configureResult == .success && (completeResult == .success || completeResult.rawValue == 1001)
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
