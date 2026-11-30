import CoreGraphics
import Foundation

// 验证实际事务封装的错误传递与取消行为，不访问 WindowServer。
private enum TransactionSimulation {
    static var begin = CGError.success
    static var complete = CGError.success
    static var commits = 0
    static var cancellations = 0
    static var onBegin: (() -> Void)?
    static var onCommit: (() -> Void)?
}

func CGBeginDisplayConfiguration(_ configuration: UnsafeMutablePointer<CGDisplayConfigRef?>?) -> CGError {
    TransactionSimulation.onBegin?()
    return TransactionSimulation.begin
}

func CGCompleteDisplayConfiguration(_ configuration: CGDisplayConfigRef?, _ option: CGConfigureOption) -> CGError {
    TransactionSimulation.commits += 1
    if TransactionSimulation.complete == .success { TransactionSimulation.onCommit?() }
    return TransactionSimulation.complete
}

@discardableResult
func CGCancelDisplayConfiguration(_ configuration: CGDisplayConfigRef?) -> CGError {
    TransactionSimulation.cancellations += 1
    return .success
}

enum Log { static func info(_ message: String) {} }

private enum Outputs {
    static var online: Set<CGDirectDisplayID> = []
    static var active: Set<CGDirectDisplayID> = []
    static var asleep: Set<CGDirectDisplayID> = []
    static var mirrors: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    static var hardwarePrimary: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    static var unknown: Set<CGDirectDisplayID> = []
    static var identities: [CGDirectDisplayID: (UInt32, UInt32)] = [:]
    static var serials: [CGDirectDisplayID: UInt32] = [:]
    static var uuids: [CGDirectDisplayID: UUID] = [:]
    static var builtin: Set<CGDirectDisplayID> = []
    static var onlineListError = CGError.success
    static var activeListError = CGError.success

    static func copyList(_ ids: Set<CGDirectDisplayID>, error: CGError, max: UInt32,
                         to buffer: UnsafeMutablePointer<CGDirectDisplayID>?, count: UnsafeMutablePointer<UInt32>?) -> CGError {
        guard error == .success else { return error }
        let copied = buffer == nil ? ids.count : min(ids.count, Int(max))
        count?.pointee = UInt32(copied)
        if let buffer { for (i, id) in ids.prefix(copied).enumerated() { buffer[i] = id } }
        return .success
    }
}

func CGGetOnlineDisplayList(_ max: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
    Outputs.copyList(Outputs.online, error: Outputs.onlineListError, max: max, to: ids, count: count)
}
func CGGetActiveDisplayList(_ max: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
    Outputs.copyList(Outputs.active, error: Outputs.activeListError, max: max, to: ids, count: count)
}
func CGDisplayVendorNumber(_ id: CGDirectDisplayID) -> UInt32 { Outputs.identities[id]?.0 ?? 0x1234 }
func CGDisplayModelNumber(_ id: CGDirectDisplayID) -> UInt32 { Outputs.identities[id]?.1 ?? 0x5678 }
func CGDisplaySerialNumber(_ id: CGDirectDisplayID) -> UInt32 { Outputs.serials[id] ?? 0 }
func CGDisplayCreateUUIDFromDisplayID(_ id: CGDirectDisplayID) -> Unmanaged<CFUUID>? {
    guard let uuid = Outputs.uuids[id], let cf = CFUUIDCreateFromString(nil, uuid.uuidString as CFString) else { return nil }
    return .passRetained(cf)
}
func CGDisplayIsBuiltin(_ id: CGDirectDisplayID) -> boolean_t { Outputs.builtin.contains(id) ? 1 : 0 }
func CGDisplayIsOnline(_ id: CGDirectDisplayID) -> boolean_t {
    if Outputs.unknown.contains(id) { return ~boolean_t(0) }
    return Outputs.online.contains(id) ? 1 : 0
}
func CGDisplayIsActive(_ id: CGDirectDisplayID) -> boolean_t {
    if Outputs.unknown.contains(id) { return ~boolean_t(0) }
    return Outputs.active.contains(id) ? 1 : 0
}
func CGDisplayIsAsleep(_ id: CGDirectDisplayID) -> boolean_t {
    if Outputs.unknown.contains(id) { return ~boolean_t(0) }
    return Outputs.asleep.contains(id) ? 1 : 0
}
func CGDisplayIsInHWMirrorSet(_ id: CGDirectDisplayID) -> boolean_t { Outputs.hardwarePrimary[id] == nil ? 0 : 1 }
func CGDisplayMirrorsDisplay(_ id: CGDirectDisplayID) -> CGDirectDisplayID { Outputs.mirrors[id] ?? kCGNullDirectDisplay }
func CGDisplayPrimaryDisplay(_ id: CGDirectDisplayID) -> CGDirectDisplayID { Outputs.hardwarePrimary[id] ?? id }

@main struct DisplayConfigurationTests {
    static func main() throws {
        for error in [CGError.cannotComplete, CGError(rawValue: 1014)!] {
            TransactionSimulation.begin = error
            let result = applyDisplayConfig { _ in
                preconditionFailure("Configured after begin failed")
            }
            precondition(result == error)
        }
        precondition(TransactionSimulation.commits == 0 && TransactionSimulation.cancellations == 0)
        TransactionSimulation.begin = .success
        precondition(applyDisplayConfig { _ in .illegalArgument } == .illegalArgument)
        precondition(TransactionSimulation.commits == 0 && TransactionSimulation.cancellations == 1)
        TransactionSimulation.complete = CGError(rawValue: 1014)!
        precondition(applyDisplayConfig { _ in .success } == TransactionSimulation.complete)
        precondition(TransactionSimulation.commits == 1 && TransactionSimulation.cancellations == 2)
        TransactionSimulation.complete = .success
        precondition(applyDisplayConfig { _ in .success } == .success)
        precondition(TransactionSimulation.commits == 2 && TransactionSimulation.cancellations == 2)
        print("PASS: display transactions preserve begin/configure/commit errors and cancel only failed transactions")

        precondition(PhysicalDisplays.screensAsleep() == nil)
        Outputs.online = [72]
        Outputs.asleep = [72]
        precondition(PhysicalDisplays.screensAsleep() == true)
        Outputs.online.insert(3)
        precondition(PhysicalDisplays.screensAsleep() == false)
        Outputs.unknown = [3]
        precondition(PhysicalDisplays.screensAsleep() == nil)
        Outputs.online = []; Outputs.asleep = []; Outputs.unknown = []
        try checkPhysicalRecovery()
        print("PASS: physical recovery confirms original outputs on a later read, handles mirrored screens, isolates stale IDs and preserves timeouts")
        try checkDiscardedRecovery()
        print("PASS: discarding reassigned IDs preserves unrelated recovery entries and never configures displays")
        try checkPartialDisable()
        print("PASS: an unsupported screen cannot block other displays from switching off and coming back")
        try checkRemapping()
        print("PASS: current registered IDs are remapped simultaneously, leaving unrelated recovery and flags intact")
        checkVacantPort()
        print("PASS: only the complete signature of a vacant external port is accepted")
    }

    private static func checkVacantPort() {
        let port: CGDirectDisplayID = 77
        let vacant: [String: Any] = ["IODisplayLocation": "IOService:/FakeController/Port", "kDisplayTransportType": 0]
        let one = CGSize(width: 1, height: 1)
        Outputs.online = []; Outputs.active = []; Outputs.identities[port] = (0, 0); Outputs.serials[port] = 0
        func check(_ details: [String: Any]? = vacant, _ pixels: CGSize? = one) -> Bool {
            PhysicalDisplays.isVacantExternalPort(port, info: { _ in details }, pixelSize: { _ in pixels })
        }
        precondition(check(), "已有外接 IOService 且明确零传输、无硬件、离线无 UUID 的 1×1 已注册槽位应判空")
        precondition(!check(nil) && !check(vacant, nil) && !check(vacant, CGSize(width: 1, height: 2)))
        for key in vacant.keys { precondition(!check(vacant.filter { $0.key != key })) }
        for (key, value): (String, Any) in [("IODisplayLocation", "AirPlay:Test"), ("kDisplayTransportType", 1),
                                            ("kDisplayTransportType", "0"), ("kDisplayTransportType", false),
                                            ("kCGDisplayIsVirtualDevice", true), ("kCGDisplayIsAirPlay", true)] {
            var details = vacant; details[key] = value; precondition(!check(details))
        }
        Outputs.builtin.insert(port); precondition(!check()); Outputs.builtin.remove(port)
        Outputs.online.insert(port); precondition(!check()); Outputs.online.remove(port)
        Outputs.unknown.insert(port); precondition(!check()); Outputs.unknown.remove(port)
        Outputs.uuids[port] = UUID(); precondition(!check()); Outputs.uuids[port] = nil
        for fields: (UInt32, UInt32, UInt32) in [(0x100, 0, 0), (0, 0x200, 0), (0, 0, 100), (.max, .max, .max)] {
            Outputs.identities[port] = (fields.0, fields.1); Outputs.serials[port] = fields.2
            precondition(!check())
        }
        Outputs.identities[port] = nil; Outputs.serials[port] = nil
    }

    private static func checkPartialDisable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("disabled-displays.json")
        let flag = url.appendingPathExtension("restoring")
        let targets: [CGDirectDisplayID] = [51, 52, 53]
        let anchor: CGDirectDisplayID = 90
        Outputs.online = Set(targets + [anchor]); Outputs.active = Outputs.online
        var staged: [CGDirectDisplayID] = []
        var calls: [CGDirectDisplayID] = []
        TransactionSimulation.onBegin = { staged = [] }
        TransactionSimulation.onCommit = { Outputs.online.subtract(staged); Outputs.active.subtract(staged) }
        defer { TransactionSimulation.onBegin = nil; TransactionSimulation.onCommit = nil }
        func disable() -> CGError {
            PhysicalDisplays.disable(targets, keeping: anchor, extendingRecord: false, recordURL: url) { _, id in
                calls.append(id)
                guard id != 52 else { return .illegalArgument }
                staged.append(id)
                return .success
            }
        }
        func stored() throws -> [CGDirectDisplayID] { try JSONDecoder().decode([CGDirectDisplayID].self, from: Data(contentsOf: url)) }
        try JSONEncoder().encode([UInt32(50)]).write(to: url)
        try Data().write(to: flag)
        precondition(disable() == .illegalArgument)
        precondition(Outputs.online == [52, anchor], "一块屏拒绝导致另外两块可禁用的屏也没有关断")
        let kept = try stored()
        precondition(kept == [50, 51, 53] && calls == [51, 52, 51, 52, 53])
        precondition(!FileManager.default.fileExists(atPath: flag.path))

        TransactionSimulation.onCommit = { Outputs.online.formUnion(staged); Outputs.active.formUnion(staged) }
        var enabled: [CGDirectDisplayID] = []
        func restore() -> CGError {
            PhysicalDisplays.restore(reason: "测试", waitForLock: false, recordURL: url) { _, id in
                enabled.append(id); staged.append(id); return .success
            }
        }
        precondition(restore() == .success && restore() == .success)
        precondition(enabled == [50, 51, 53] && Outputs.online == [50, 51, 52, 53, anchor])
        precondition(!FileManager.default.fileExists(atPath: url.path) && !FileManager.default.fileExists(atPath: flag.path))

        // 分屏提交之间虚拟主屏消失时，后面的物理屏必须继续显示。
        calls = []
        TransactionSimulation.onCommit = { Outputs.online.subtract(staged); Outputs.active.subtract(staged + [anchor]) }
        precondition(disable() != .success && calls == [51, 52, 51])
        let interrupted = try stored()
        precondition(interrupted == [51] && Outputs.online.contains(53))

        // 第一块成功关断后，第三块原有的数字 ID 可能已经换成了另一块实体屏。
        Outputs.online.insert(51); Outputs.active = Outputs.online
        Outputs.identities[53] = (0x3210, 17); Outputs.serials[53] = 100
        calls = []
        TransactionSimulation.onCommit = {
            Outputs.online.subtract(staged); Outputs.active.subtract(staged); Outputs.serials[53] = 101
        }
        precondition(disable() == .illegalArgument)
        precondition(!calls.contains(53) && Outputs.online.contains(53), "同 ID 已换屏，不应关掉它")
        let whenReplaced = try stored()
        precondition(whenReplaced == [51])

        // 同型号的两块屏可以共用出厂序号。分拆事务期间，非空 UUID 改变也必须停止操作旧 ID。
        Outputs.online.insert(51); Outputs.active = Outputs.online
        let firstUUID = UUID(), secondUUID = UUID()
        Outputs.uuids[53] = firstUUID
        calls = []; TransactionSimulation.onCommit = {
            Outputs.online.subtract(staged); Outputs.active.subtract(staged); Outputs.uuids[53] = secondUUID
        }
        precondition(disable() == .illegalArgument)
        precondition(!calls.contains(53) && Outputs.online.contains(53), "序号相同但 UUID 已改变的屏不应被前一次事务关断")

        // 提交超时可能已在系统中生效，所有已提交的目标继续留账，也不能再补发事务。
        Outputs.active = Outputs.online
        Outputs.online.insert(51); Outputs.active.insert(51)
        calls = []; TransactionSimulation.complete = .cannotComplete
        let timeout = PhysicalDisplays.disable(targets, keeping: anchor, extendingRecord: true, recordURL: url) { _, id in
            calls.append(id); return .success
        }
        TransactionSimulation.complete = .success
        let uncertain = try stored()
        precondition(timeout == .cannotComplete && uncertain == targets && calls == targets)
    }

    private static func checkRemapping() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("disabled-displays.json"), flag = url.appendingPathExtension("restoring")
        func migrate(_ before: Set<CGDirectDisplayID>, _ after: Set<CGDirectDisplayID>, wait: Bool = true) -> CGError {
            PhysicalDisplays.applyRecoveryMigration(from: before, to: after, waitForLock: wait, recordURL: url)
        }
        func data() -> Data? { try? Data(contentsOf: url) }
        let commits = TransactionSimulation.commits
        precondition(migrate([], []) == .success && migrate([11], [12]) == .failure && data() == nil)
        let original = Data("[ 11, 12, 13 ]".utf8)
        try original.write(to: url); try Data().write(to: flag)
        precondition(migrate([11, 12], [12, 11]) == .success && data() == original)
        precondition(migrate([11], [.max]) == .illegalArgument && data() == original)
        let lock = open(url.appendingPathExtension("lock").path, O_RDWR)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        precondition(migrate([11], [14], wait: false) == .failure && data() == original)
        close(lock)
        precondition(migrate([11, 12, 13], [12, 14]) == .success)
        let changed = try JSONDecoder().decode([UInt32].self, from: Data(contentsOf: url))
        precondition(changed == [12, 14] && FileManager.default.fileExists(atPath: flag.path))
        // 两屏换号期间进程退出，只登记其中一块，重放不能再把它反向换回。
        try Data("[11,99]".utf8).write(to: url)
        for _ in 0..<2 {
            precondition(migrate([11], [12]) == .success)
            let replayed = try JSONDecoder().decode([UInt32].self, from: Data(contentsOf: url))
            precondition(replayed == [12, 99] && FileManager.default.fileExists(atPath: flag.path))
        }
        try original.write(to: url)
        precondition(migrate([11], [12]) == .failure && data() == original)
        let corrupt = Data("broken".utf8); try corrupt.write(to: url)
        precondition(migrate([12], [19]) == .failure && data() == corrupt && TransactionSimulation.commits == commits)

        Outputs.online = [99]
        let currentlyKnown = PhysicalDisplays.connectedDisplayIDs { limit, ids, count in
            let values = Array(UInt32(1)...UInt32(20)) + [0, .max]
            let returned = Array(values.prefix(Int(limit)))
            count?.pointee = UInt32(returned.count)
            for (i, id) in returned.enumerated() { ids?[i] = id }
            return 0
        }
        precondition(currentlyKnown == Set(UInt32(1)...UInt32(20)).union([99]))
        precondition(PhysicalDisplays.connectedDisplayIDs(readKnown: nil) == [99])
        precondition(PhysicalDisplays.connectedDisplayIDs { _, _, _ in -1 } == nil)

        Outputs.identities[72] = (0x5555, 2); Outputs.serials[72] = 0x55550001
        Outputs.identities[73] = (0x5555, 1); Outputs.serials[73] = 77
        Outputs.identities[74] = (0x5555, 1); Outputs.serials[74] = 0x55550002
        Outputs.identities[75] = (0x756e6b6e, 0x76697274)
        precondition(VirtualDisplayIdentityPool.isPhysicalCandidate(72) && !VirtualDisplayIdentityPool.isCompanionDisplay(72))
        precondition(VirtualDisplayIdentityPool.isPhysicalCandidate(73) && !VirtualDisplayIdentityPool.isCompanionDisplay(73))
        precondition(!VirtualDisplayIdentityPool.isPhysicalCandidate(74) && VirtualDisplayIdentityPool.isCompanionDisplay(74))
        precondition(!VirtualDisplayIdentityPool.isPhysicalCandidate(75) && !VirtualDisplayIdentityPool.isCompanionDisplay(75))

        let wired: [String: Any] = ["IODisplayLocation": "IOService:/TestController/ExternalPort/Display",
                                     "kDisplayTransportType": 3, "kCGDisplayIsVirtualDevice": false, "kCGDisplayIsAirPlay": false]
        func qualifies(_ details: [String: Any]?) -> Bool { PhysicalDisplays.isExternalWiredDisplay(76) { _ in details } }
        precondition(qualifies(wired))
        for key in wired.keys { precondition(!qualifies(wired.filter { $0.key != key })) }
        for (key, value): (String, Any) in [("IODisplayLocation", "AirPlay:Display"), ("kDisplayTransportType", 0),
                                            ("kCGDisplayIsVirtualDevice", true), ("kCGDisplayIsAirPlay", true)] {
            var other = wired; other[key] = value; precondition(!qualifies(other))
        }
        Outputs.builtin = [76]; precondition(!qualifies(wired)); Outputs.builtin = []
    }

    private static func checkDiscardedRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("disabled-displays.json")
        let flag = url.appendingPathExtension("restoring")
        let commits = TransactionSimulation.commits
        let cancellations = TransactionSimulation.cancellations
        func discard(_ ids: Set<CGDirectDisplayID>) -> CGError { PhysicalDisplays.discardRecovery(ids, recordURL: url) }
        func data(at file: URL) -> Data? { try? Data(contentsOf: file) }

        precondition(discard([17]) == .success && !FileManager.default.fileExists(atPath: url.path))
        let original = Data("[ 42, 17, 8 ]".utf8)
        try original.write(to: url)
        precondition(discard([]) == .success && discard([99]) == .success && data(at: url) == original)
        let lock = open(url.appendingPathExtension("lock").path, O_RDWR)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        precondition(PhysicalDisplays.discardRecovery([17], waitForLock: false, recordURL: url) == .failure && data(at: url) == original)
        close(lock)
        precondition(discard([17, 99]) == .success && data(at: flag) == nil)
        var remaining = try JSONDecoder().decode([CGDirectDisplayID].self, from: Data(contentsOf: url))
        precondition(remaining == [42, 8])

        try Data().write(to: flag)
        precondition(discard([42]) == .success && data(at: flag) == Data())
        remaining = try JSONDecoder().decode([CGDirectDisplayID].self, from: Data(contentsOf: url))
        precondition(remaining == [8])
        precondition(discard([8]) == .success && data(at: url) == nil && data(at: flag) == nil)
        precondition(discard([8]) == .success)

        let corrupt = Data("damaged".utf8)
        try corrupt.write(to: url)
        try Data().write(to: flag)
        precondition(discard([8]) == .failure && data(at: url) == corrupt && data(at: flag) == Data())
        try FileManager.default.removeItem(at: flag)
        try FileManager.default.createDirectory(at: flag, withIntermediateDirectories: false)
        try original.write(to: url)
        precondition(discard([42, 17, 8]) == .failure && data(at: url) == original,
                     "若不能清除恢复标志，必须保留原始账本")
        precondition(TransactionSimulation.commits == commits && TransactionSimulation.cancellations == cancellations)
    }

    private static func checkPhysicalRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("disabled-displays.json")
        func record(_ ids: [CGDirectDisplayID]) throws { try JSONEncoder().encode(ids).write(to: url) }
        func remaining() -> [CGDirectDisplayID]? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try! JSONDecoder().decode([CGDirectDisplayID].self, from: Data(contentsOf: url))
        }
        var requested: [CGDirectDisplayID] = []
        var errors: [CGDirectDisplayID: CGError] = [:]
        func restore() -> CGError {
            requested = []
            return PhysicalDisplays.restore(reason: "测试", waitForLock: false, recordURL: url, enable: { _, id in
                requested.append(id)
                return errors[id] ?? .success
            })
        }

        // 撤掉原屏后同一个数字 ID 可能属于占位屏或伴侣虚拟屏。等原屏重新出现后再处理这笔记录。
        for replacement: (UInt32, UInt32) in [(0x756e6b6e, 0x76697274), (0x5555, 1), (.max, .max)] {
            Outputs.identities[1] = replacement
            Outputs.online = [1]; Outputs.active = [1]
            try record([1])
            precondition(restore() == .success && remaining() == [1] && requested.isEmpty,
                         "复用原 ID 的占位或虚拟桌面不能核销实体屏记录，也不能对它提交启用")
        }
        Outputs.identities[1] = nil
        precondition(restore() == .success && remaining() == nil && requested.isEmpty)

        // 另一块占位屏在线。原 ID 在启用事务后短暂输出，又离线，必须能继续恢复。
        Outputs.online = [90]
        Outputs.active = [90]
        try record([1])
        Outputs.unknown = [1]
        precondition(restore() == .success && remaining() == [1] && requested == [1],
                     "原屏不在在线或活动列表，CG 单屏查询返回 -1，误清了恢复记录")
        precondition(!PhysicalDisplays.canPresent(1))
        Outputs.unknown = []
        TransactionSimulation.onCommit = { Outputs.online.insert(1); Outputs.active.insert(1) }
        precondition(restore() == .success && remaining() == [1] && requested == [1])
        TransactionSimulation.onCommit = nil
        Outputs.online.remove(1)
        Outputs.active.remove(1)
        precondition(restore() == .success && remaining() == [1] && requested == [1])
        Outputs.online.insert(1)
        precondition(restore() == .success && remaining() == [1] && requested == [1])
        Outputs.active.insert(1)
        Outputs.onlineListError = .failure
        precondition(restore() == .failure && remaining() == [1] && requested.isEmpty)
        Outputs.onlineListError = .success
        Outputs.activeListError = .failure
        precondition(restore() == .failure && remaining() == [1] && requested.isEmpty)
        Outputs.activeListError = .success
        Outputs.unknown.insert(1)
        precondition(restore() == .success && remaining() == [1] && requested == [1])
        Outputs.unknown.remove(1)
        precondition(restore() == .success && remaining() == nil && requested.isEmpty)

        // 镜像从屏要能实际显示源的内容；睡眠或镜像源已停用的从屏继续保留。
        Outputs.online = [1, 2, 3, 4, 5, 6]
        Outputs.active = [1]
        Outputs.mirrors = [2: 1, 4: 1, 5: 6]
        Outputs.hardwarePrimary = [3: 1]
        Outputs.asleep = [4]
        Outputs.unknown = [6]
        precondition(PhysicalDisplays.outputs(among: [2, 3, 4, 5, 90]) == [2, 3])
        Outputs.activeListError = .failure
        precondition(PhysicalDisplays.outputs(among: [2, 3]) == nil)
        Outputs.activeListError = .success
        try record([2, 3, 4, 5])
        let beforeGroup = TransactionSimulation.commits
        precondition(restore() == .success && remaining() == [4, 5] && requested == [4, 5])
        precondition(TransactionSimulation.commits == beforeGroup + 1, "可一起启用的屏应只提交一次")
        Outputs.asleep.remove(4)
        Outputs.mirrors[5] = 1
        Outputs.unknown.remove(6)
        precondition(restore() == .success && remaining() == nil && requested.isEmpty)

        // 已在输出的屏也可能在同组启用其他 ID 时掉线；提交后枚举失败仍需留账。
        try record([1, 7])
        TransactionSimulation.onCommit = { Outputs.activeListError = .failure }
        precondition(restore() == .success && requested == [7] && remaining() == [1, 7])
        TransactionSimulation.onCommit = nil
        Outputs.activeListError = .success
        precondition(restore() == .success && requested == [7] && remaining() == [7])
        try record([0, .max, 7])
        precondition(restore() == .illegalArgument && requested == [7] && remaining() == [0, .max, 7])

        // 失效 ID 会使整批事务取消。其余屏独立启用，下次读回后只留下失效的那块。
        try record([11, 12, 13])
        errors = [12: .illegalArgument]
        let beforeSplit = TransactionSimulation.commits
        TransactionSimulation.onCommit = {
            let id = requested.last!
            Outputs.online.insert(id)
            Outputs.active.insert(id)
        }
        precondition(restore() == .illegalArgument && requested == [11, 12, 11, 12, 13])
        precondition(remaining() == [11, 12, 13] && TransactionSimulation.commits == beforeSplit + 2)
        precondition(restore() == .illegalArgument && requested == [12] && remaining() == [12])
        TransactionSimulation.onCommit = nil

        // 真正的配置超时保留原码，中止后续事务。
        try record([21, 22, 23])
        for error in [CGError.cannotComplete, CGError(rawValue: 1014)!] {
            errors = [21: error]
            precondition(restore() == error && requested == [21] && remaining() == [21, 22, 23])
            errors = [21: .illegalArgument, 22: error]
            precondition(restore() == error && requested == [21, 21, 22] && remaining() == [21, 22, 23])
        }

        // 看门狗非阻塞重入不能清掉主程序仍在核实的记录。
        try record([31])
        let lock = open(url.appendingPathExtension("lock").path, O_RDWR)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        precondition(restore() == .failure && requested.isEmpty && remaining() == [31])
        close(lock)
        Outputs.online.insert(31)
        Outputs.active.insert(31)
        precondition(restore() == .success && requested.isEmpty && remaining() == nil)
        precondition(restore() == .success && requested.isEmpty)

        // 看门狗已提交启用，主程序的补关计时先于看门狗下一轮核实到达。
        try record([41])
        let flag = url.appendingPathExtension("restoring")
        func restoring() -> Bool { FileManager.default.fileExists(atPath: flag.path) }
        Outputs.online = [90]
        Outputs.active = [90]
        errors = [:]
        TransactionSimulation.onCommit = {
            precondition(restoring())
            Outputs.online.insert(41)
            Outputs.active.insert(41)
        }
        precondition(restore() == .success && remaining() == [41] && restoring())
        TransactionSimulation.onCommit = nil
        var disabled: [CGDirectDisplayID] = []
        func disable(_ id: CGDirectDisplayID, extending: Bool) -> CGError {
            PhysicalDisplays.disable([id], keeping: 90, extendingRecord: extending, recordURL: url) { _, id in
                disabled.append(id)
                return .success
            }
        }
        precondition(disable(41, extending: true) == .failure && disabled.isEmpty,
                     "主程序补关了看门狗已经重新启用、尚待下一轮核实的实体屏")
        precondition(restore() == .success && requested.isEmpty && remaining() == nil && !restoring())

        // 新会话成功禁用后才接管记录；事务失败时旧恢复继续。遗留的孤立标志也可清理。
        try record([41])
        try Data().write(to: flag)
        TransactionSimulation.complete = .failure
        precondition(disable(41, extending: false) == .failure && restoring())
        TransactionSimulation.complete = .success
        precondition(disable(41, extending: false) == .success && remaining() == [41] && !restoring())
        Outputs.online.insert(42)
        precondition(disable(42, extending: true) == .success && remaining() == [41, 42])
        try FileManager.default.removeItem(at: url)
        try Data().write(to: flag)
        precondition(restore() == .success && !restoring() && requested.isEmpty)
        try Data().write(to: flag)
        precondition(disable(41, extending: false) == .success && remaining() == [41] && !restoring())

        // 收尾后再度离线的原屏与已有恢复记录合并，不触发显示事务。
        let priorCommits = TransactionSimulation.commits
        precondition(PhysicalDisplays.retainForRecovery([42, 42], recordURL: url) == .success)
        precondition(remaining() == [41, 42] && restoring() && TransactionSimulation.commits == priorCommits)
        precondition(PhysicalDisplays.retainForRecovery([0, 43], recordURL: url) == .illegalArgument && remaining() == [41, 42])
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: url)
        precondition(PhysicalDisplays.retainForRecovery([43], recordURL: url) == .failure)
        let preserved = try Data(contentsOf: url)
        precondition(preserved == corrupt)
    }
}
