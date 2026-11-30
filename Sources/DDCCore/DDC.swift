import CoreFoundation
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> UnsafeMutableRawPointer?

@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(
    _ service: UnsafeMutableRawPointer?,
    _ chipAddress: UInt32,
    _ offset: UInt32,
    _ buffer: UnsafeMutableRawPointer?,
    _ length: UInt32
) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(
    _ service: UnsafeMutableRawPointer?,
    _ chipAddress: UInt32,
    _ dataAddress: UInt32,
    _ buffer: UnsafeMutableRawPointer?,
    _ length: UInt32
) -> IOReturn

/// DDC/CI brightness control for external displays on Apple silicon.
public final class DDCService {
    public static let brightnessCommand: UInt8 = 0x10

    private let handle: UnsafeMutableRawPointer
    private let chipAddress: UInt32 = 0x37
    private let dataAddress: UInt32 = 0x51
    private var maximumValue: UInt16 = 100

    public let location: String

    init(handle: UnsafeMutableRawPointer, location: String) {
        self.handle = handle
        self.location = location
    }

    deinit {
        Unmanaged<CFTypeRef>.fromOpaque(handle).release()
    }

    public func readBrightness() -> Double? {
        guard let result = readBrightnessWithMax() else { return nil }
        return result.value
    }

    public func readBrightnessWithMax() -> (value: Double, max: UInt16)? {
        guard let result = read(command: Self.brightnessCommand), result.max > 0 else {
            return nil
        }
        return (Double(result.current) / Double(result.max), result.max)
    }

    public func setMaximumValue(_ value: UInt16) {
        guard value > 0 else { return }
        maximumValue = value
    }

    @discardableResult
    public func writeBrightness(_ brightness: Double) -> Bool {
        let clamped = max(0, min(1, brightness))
        let maximum = maximumValue > 0 ? maximumValue : 100
        let value = UInt16((clamped * Double(maximum)).rounded())
        return write(command: Self.brightnessCommand, value: value)
    }

    // MARK: - DDC transport

    private func read(command: UInt8, attempts: Int = 3) -> (current: UInt16, max: UInt16)? {
        var packet: [UInt8] = [0x80 | 2, 1, command, 0]
        let initial: UInt8 = UInt8(0x37 << 1) ^ UInt8(0x51)
        packet[3] = checksum(initial, packet, 0..<3)

        for attempt in 0..<attempts {
            if attempt > 0 {
                usleep(20_000)
            }
            usleep(10_000)
            let writeResult = packet.withUnsafeMutableBytes { buffer in
                IOAVServiceWriteI2C(handle, chipAddress, dataAddress, buffer.baseAddress, UInt32(buffer.count))
            }
            guard writeResult == kIOReturnSuccess else { continue }

            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 11)
            let readResult = reply.withUnsafeMutableBytes { buffer in
                IOAVServiceReadI2C(handle, chipAddress, 0, buffer.baseAddress, UInt32(buffer.count))
            }
            guard readResult == kIOReturnSuccess else { continue }
            guard checksum(0x50, reply, 0..<10) == reply[10] else { continue }
            // Validate VCP Feature Reply: opcode 0x02, result 0x00 (no error),
            // matching VCP command code, positive maximum, and in-range value.
            guard reply[2] == 0x02, reply[3] == 0x00, reply[4] == command else { continue }

            let maxValue = UInt16(reply[6]) << 8 | UInt16(reply[7])
            let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
            guard maxValue > 0, current <= maxValue else { continue }

            maximumValue = maxValue
            return (current, maxValue)
        }
        return nil
    }

    private func write(command: UInt8, value: UInt16) -> Bool {
        var packet: [UInt8] = [0x80 | 4, 3, command, UInt8(value >> 8), UInt8(value & 0xFF), 0]
        let initial: UInt8 = UInt8(0x37 << 1) ^ UInt8(0x51)
        packet[5] = checksum(initial, packet, 0..<5)

        usleep(10_000)
        for attempt in 0..<2 {
            if attempt > 0 {
                usleep(20_000)
            }
            let result = packet.withUnsafeMutableBytes { buffer in
                IOAVServiceWriteI2C(handle, chipAddress, dataAddress, buffer.baseAddress, UInt32(buffer.count))
            }
            if result == kIOReturnSuccess {
                return true
            }
        }
        return false
    }

    private func checksum(_ initial: UInt8, _ data: [UInt8], _ range: Range<Int>) -> UInt8 {
        var value = initial
        for index in range {
            value ^= data[index]
        }
        return value
    }
}

public enum DDCDiscovery {
    private struct FramebufferEntry {
        let path: String
        let controllerName: String?
        let busID: UInt64?
    }

    private struct ProxyCandidate {
        let entry: io_service_t?
        let directFramebufferPath: String?
        let controllerName: String?
        let ancestorIDs: Set<UInt64>
    }

    /// Returns DDC services keyed by the framebuffer registry path.
    /// The path matches `IODisplayLocation` from CoreDisplay's display info.
    ///
    /// Pairs each external `DCPAVServiceProxy` with its framebuffer (`AppleCLCD*`
    /// or `IOMobileFramebufferShim*`) via their I/O Registry parent chains and
    /// display controller relationship (for example, `dispext0:dcpav-service-epic:0`
    /// paired with `dispext0@.../AppleCLCD2` under the same IO bus ancestor).
    public static func externalServices() -> [String: DDCService] {
        walk(createServices: true).services
    }

    /// Returns the framebuffer paths that have a DDC-capable external proxy.
    /// This does not open an IOAV service, so it is safe to call often.
    public static func externalDisplayLocations() -> Set<String> {
        walk(createServices: false).locations
    }

    private static func walk(createServices: Bool) -> (services: [String: DDCService], locations: Set<String>) {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return ([:], []) }
        defer { IOObjectRelease(root) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            root,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else {
            return ([:], [])
        }
        defer { IOObjectRelease(iterator) }

        var framebuffers: [FramebufferEntry] = []
        var proxies: [ProxyCandidate] = []
        defer {
            for proxy in proxies {
                if let entry = proxy.entry {
                    IOObjectRelease(entry)
                }
            }
        }

        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(entry) }

            let name = registryName(entry)
            if isFramebufferName(name) {
                guard let path = registryPath(entry) else { continue }
                let (controllerName, busID) = framebufferContext(entry)
                framebuffers.append(FramebufferEntry(path: path, controllerName: controllerName, busID: busID))
                continue
            }

            guard name == "DCPAVServiceProxy",
                  stringProperty(entry, "Location") == "External"
            else { continue }

            let (directPath, controllerName, ancestorIDs) = proxyContext(entry)
            var retainedEntry: io_service_t?
            if createServices {
                IOObjectRetain(entry)
                retainedEntry = entry
            }
            proxies.append(ProxyCandidate(
                entry: retainedEntry,
                directFramebufferPath: directPath,
                controllerName: controllerName,
                ancestorIDs: ancestorIDs
            ))
        }

        var services: [String: DDCService] = [:]
        var locations: Set<String> = []

        for proxy in proxies {
            guard let location = resolveFramebufferPath(for: proxy, framebuffers: framebuffers) else {
                continue
            }
            locations.insert(location)
            guard createServices,
                  services[location] == nil,
                  let entry = proxy.entry,
                  let handle = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)
            else { continue }

            services[location] = DDCService(handle: handle, location: location)
        }
        return (services, locations)
    }

    private static func isFramebufferName(_ name: String) -> Bool {
        name.hasPrefix("AppleCLCD") || name.hasPrefix("IOMobileFramebufferShim")
    }

    private static func framebufferContext(_ entry: io_registry_entry_t) -> (controllerName: String?, busID: UInt64?) {
        var parent: io_registry_entry_t = IO_OBJECT_NULL
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS,
              parent != IO_OBJECT_NULL
        else { return (nil, nil) }
        defer { IOObjectRelease(parent) }

        let controllerName = registryName(parent)
        var grandparent: io_registry_entry_t = IO_OBJECT_NULL
        var busID: UInt64?
        if IORegistryEntryGetParentEntry(parent, kIOServicePlane, &grandparent) == KERN_SUCCESS,
           grandparent != IO_OBJECT_NULL {
            busID = registryEntryID(grandparent)
            IOObjectRelease(grandparent)
        }
        return (controllerName.isEmpty ? nil : controllerName, busID)
    }

    private static func proxyContext(
        _ entry: io_registry_entry_t
    ) -> (directFramebufferPath: String?, controllerName: String?, ancestorIDs: Set<UInt64>) {
        var directFramebufferPath: String?
        var epicController: String?
        var dcpController: String?
        var ancestorIDs: Set<UInt64> = []

        var current = entry
        var shouldReleaseCurrent = false
        for _ in 0..<32 {
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            let status = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            if shouldReleaseCurrent {
                IOObjectRelease(current)
                shouldReleaseCurrent = false
            }
            guard status == KERN_SUCCESS, parent != IO_OBJECT_NULL else {
                break
            }
            current = parent
            shouldReleaseCurrent = true

            if let id = registryEntryID(current) {
                ancestorIDs.insert(id)
            }

            let name = registryName(current)
            if directFramebufferPath == nil, isFramebufferName(name) {
                directFramebufferPath = registryPath(current)
            }
            if epicController == nil {
                epicController = epicControllerName(current, fallbackName: name)
            }
            if dcpController == nil {
                dcpController = dcpControllerName(from: name)
            }
        }
        if shouldReleaseCurrent {
            IOObjectRelease(current)
        }

        return (directFramebufferPath, epicController ?? dcpController, ancestorIDs)
    }

    private static func resolveFramebufferPath(
        for proxy: ProxyCandidate,
        framebuffers: [FramebufferEntry]
    ) -> String? {
        if let direct = proxy.directFramebufferPath {
            return direct
        }
        guard let controllerName = proxy.controllerName else {
            return nil
        }

        let sameBus = framebuffers.filter { fb in
            fb.controllerName == controllerName
                && fb.busID.map { proxy.ancestorIDs.contains($0) } == true
        }
        guard sameBus.count == 1 else {
            return nil
        }
        return sameBus[0].path
    }

    private static func epicControllerName(_ entry: io_registry_entry_t, fallbackName: String) -> String? {
        let candidate = stringProperty(entry, "interface-name") ?? fallbackName
        guard let colonIndex = candidate.firstIndex(of: ":") else { return nil }
        let prefix = candidate[..<colonIndex]
        guard prefix.hasPrefix("disp") else { return nil }
        return String(prefix)
    }

    private static func dcpControllerName(from name: String) -> String? {
        if name == "dcp" {
            return "disp0"
        }
        if name.hasPrefix("dcpext") {
            let suffix = name.dropFirst("dcpext".count)
            if suffix.isEmpty {
                return "dispext0"
            }
            if suffix.allSatisfy(\.isNumber) {
                return "dispext\(suffix)"
            }
            return nil
        }
        if name.hasPrefix("dcp") {
            let suffix = name.dropFirst("dcp".count)
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) {
                return "disp\(suffix)"
            }
        }
        return nil
    }

    private static func registryEntryID(_ entry: io_registry_entry_t) -> UInt64? {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS else {
            return nil
        }
        return entryID
    }

    private static func stringProperty(_ entry: io_service_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return value.takeRetainedValue() as? String
    }

    private static func registryName(_ entry: io_service_t) -> String {
        var name = [CChar](repeating: 0, count: 128)
        name.withUnsafeMutableBufferPointer { buffer in
            _ = IORegistryEntryGetName(entry, buffer.baseAddress)
        }
        return String(cString: name)
    }

    private static func registryPath(_ entry: io_service_t) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        path.withUnsafeMutableBufferPointer { buffer in
            _ = IORegistryEntryGetPath(entry, kIOServicePlane, buffer.baseAddress)
        }
        let value = String(cString: path)
        return value.isEmpty ? nil : value
    }
}
