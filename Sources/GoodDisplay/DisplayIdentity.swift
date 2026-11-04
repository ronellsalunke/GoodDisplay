import CoreGraphics
import Foundation

struct DisplayIdentity {
    let id: CGDirectDisplayID
    let uuid: String?
    let name: String?
    let location: String?
    let isBuiltIn: Bool
    let isVirtual: Bool
    let isAirPlay: Bool

    init(id: CGDirectDisplayID) {
        self.id = id
        let info = PrivateDisplayAPI.displayInfoDictionary(id)
        let rawUUID = info?["kCGDisplayUUID"] as? String
        uuid = rawUUID.flatMap { $0 == "00000000-0000-0000-0000-000000000000" ? nil : $0 }

        let names = info?["DisplayProductName"] as? [String: String]
        name = names?["en_US"] ?? names?.values.first

        location = info?["IODisplayLocation"] as? String
        isBuiltIn = CGDisplayIsBuiltin(id) != 0
        isVirtual = (info?["kCGDisplayIsVirtualDevice"] as? Int) == 1
        isAirPlay = (info?["kCGDisplayIsAirPlay"] as? Int) == 1
    }
}
