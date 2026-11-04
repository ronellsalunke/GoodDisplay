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

            let maxValue = UInt16(reply[6]) << 8 | UInt16(reply[7])
            let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
            if maxValue > 0 {
                maximumValue = maxValue
            }
            return (current, maxValue)
        }
        return nil
    }

    private func write(command: UInt8, value: UInt16) -> Bool {
        var packet: [UInt8] = [0x80 | 4, 3, command, UInt8(value >> 8), UInt8(value & 0xFF), 0]
        let initial: UInt8 = UInt8(0x37 << 1) ^ UInt8(0x51)
        packet[5] = checksum(initial, packet, 0..<5)

        usleep(10_000)
        var result: IOReturn = kIOReturnError
        for _ in 0..<2 {
            result = packet.withUnsafeMutableBytes { buffer in
                IOAVServiceWriteI2C(handle, chipAddress, dataAddress, buffer.baseAddress, UInt32(buffer.count))
            }
            usleep(5_000)
        }
        return result == kIOReturnSuccess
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
    /// Returns DDC services keyed by the framebuffer registry path.
    /// The path matches `IODisplayLocation` from CoreDisplay's display info.
    ///
    /// The registry walk pairs each framebuffer (AppleCLCD2) with the
    /// DCPAVServiceProxy that follows it in the IOService plane.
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

        var services: [String: DDCService] = [:]
        var locations: Set<String> = []
        var framebufferPath: String?

        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(entry) }

            let name = registryName(entry)
            if name.hasPrefix("AppleCLCD") || name.hasPrefix("IOMobileFramebufferShim") {
                framebufferPath = registryPath(entry)
                continue
            }

            guard name == "DCPAVServiceProxy",
                  stringProperty(entry, "Location") == "External",
                  let location = framebufferPath
            else { continue }

            locations.insert(location)
            guard createServices,
                  let handle = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)
            else { continue }

            services[location] = DDCService(handle: handle, location: location)
        }
        return (services, locations)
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
