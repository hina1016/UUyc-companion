// 固定身份槽位：先持久化再使用；对象撤销后须确认显示器离线，才允许复用。
import CoreGraphics
import Foundation

final class VirtualDisplayIdentityPool {
    static let vendorID: UInt32 = 0x5555
    static let productID: UInt32 = 0x0001
    static let serials: [UInt32] = [0x5555_0001, 0x5555_0002]

    static func isCompanionDisplay(_ id: CGDirectDisplayID) -> Bool {
        id != kCGNullDirectDisplay && id != .max && CGDisplayVendorNumber(id) == vendorID
            && CGDisplayModelNumber(id) == productID && serials.contains(CGDisplaySerialNumber(id))
    }

    /// 无真实输出时，WindowServer 会为桌面分配 unkn/virt 占位屏。无效 ID 查询可返回 UInt32.max。
    static func isPhysicalCandidate(_ id: CGDirectDisplayID) -> Bool {
        guard id != kCGNullDirectDisplay, id != .max else { return false }
        let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
        guard vendor != .max, model != .max, !(vendor == 0x756e6b6e && model == 0x76697274) else { return false }
        if vendor == vendorID && model == productID {
            let serial = CGDisplaySerialNumber(id)
            // 槽位尚不能读回时保留现有屏，等下次核实；别家显示器可使用同一厂商代码。
            return serial != 0 && serial != .max && !serials.contains(serial)
        }
        return true
    }

    private struct Registry: Codable {
        let version: Int
        let serials: [UInt32]
    }

    enum RegistryError: Error { case incompatibleRegistry }

    private var reserved: Set<UInt32> = []
    private var awaitingRemoval: [UInt32: UInt32] = [:]
    var hasPendingRemoval: Bool { !awaitingRemoval.isEmpty }

    init(url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let registry = try JSONDecoder().decode(Registry.self, from: Data(contentsOf: url))
            guard registry.version == 1, registry.serials == Self.serials else {
                throw RegistryError.incompatibleRegistry
            }
        } else {
            // 文件丢失时仍恢复同一组常量，不能生成另一批身份。
            let registry = Registry(version: 1, serials: Self.serials)
            try JSONEncoder().encode(registry).write(to: url, options: .atomic)
        }
    }

    func reserve(occupiedSerials: Set<UInt32>) -> UInt32? {
        guard let serial = Self.serials.first(where: {
            !reserved.contains($0) && awaitingRemoval[$0] == nil && !occupiedSerials.contains($0)
        }) else { return nil }
        reserved.insert(serial)
        return serial
    }

    /// 构造器返回 nil 时没有创建显示器，可以立即退回预留槽位。
    func cancelReservation(_ serial: UInt32) {
        reserved.remove(serial)
    }

    /// 仅移除对象引用不代表系统已撤销显示器，继续占用槽位。
    func awaitRemoval(serial: UInt32, displayID: UInt32) {
        reserved.remove(serial)
        awaitingRemoval[serial] = displayID
    }

    func reconcile(onlineDisplayIDs: Set<UInt32>) {
        awaitingRemoval = awaitingRemoval.filter { onlineDisplayIDs.contains($0.value) }
    }
}
