import CGVirtualDisplayBridge
import CoreGraphics
import Foundation

// 覆盖本模块使用的系统调用；这些测试不访问 WindowServer。
func CGGetOnlineDisplayList(_ max: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
    if ConfigurationSimulation.queryFails { return .failure }
    let values = Array(DisplaySimulation.online).sorted()
    count?.pointee = UInt32(values.count)
    if let ids { for (index, value) in values.prefix(Int(max)).enumerated() { ids[index] = value } }
    return .success
}
func CGDisplayVendorNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.vendorID ?? 0 }
func CGDisplayModelNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.productID ?? 0 }
func CGDisplaySerialNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.serialNum ?? 0 }
func CGDisplayCreateUUIDFromDisplayID(_ id: CGDirectDisplayID) -> Unmanaged<CFUUID>? {
    guard let value = ConfigurationSimulation.displayUUIDs[id], let uuid = CFUUIDCreateFromString(nil, value as CFString) else { return nil }
    return Unmanaged.passRetained(uuid)
}
func CGMainDisplayID() -> CGDirectDisplayID {
    DisplaySimulation.online.contains(ConfigurationSimulation.mainDisplay) ? ConfigurationSimulation.mainDisplay : 1
}
func CGDisplayBounds(_ id: CGDirectDisplayID) -> CGRect {
    CGRect(origin: ConfigurationSimulation.origins[id] ?? CGPoint(x: id == 1 ? 0 : 1200, y: 0),
           size: CGSize(width: 1200, height: 800))
}
@discardableResult func CGConfigureDisplayOrigin(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ x: Int32, _ y: Int32) -> CGError {
    if ConfigurationSimulation.configureError != .success { return ConfigurationSimulation.configureError }
    ConfigurationSimulation.staged[display] = CGPoint(x: Int(x), y: Int(y))
    return .success
}
enum ConfigurationSimulation {
    static var mainDisplay: CGDirectDisplayID = 1
    static var requestedMain: CGDirectDisplayID?
    static var failNext = false
    static var queryFails = false
    static var configureError = CGError.success
    static var response = CGError.success
    static var layoutChangeResponse: CGError?
    static var fixedOrigins = Set<CGDirectDisplayID>()
    static var origins: [UInt32: CGPoint] = [:]
    static var displayUUIDs: [CGDirectDisplayID: String] = [:]
    static var staged: [UInt32: CGPoint] = [:]
    static var transactions: [(time: TimeInterval, origins: [UInt32: CGPoint], error: CGError)] = []
}
func applyDisplayConfig(_ work: (CGDisplayConfigRef?) -> CGError) -> CGError {
    ConfigurationSimulation.staged = [:]
    ConfigurationSimulation.requestedMain = nil
    let configure = work(nil)
    let changesLayout = ConfigurationSimulation.staged.contains { CGDisplayBounds($0.key).origin != $0.value }
    let response = changesLayout ? (ConfigurationSimulation.layoutChangeResponse ?? ConfigurationSimulation.response) : ConfigurationSimulation.response
    let error = configure != .success ? configure : (ConfigurationSimulation.failNext ? .failure : response)
    ConfigurationSimulation.failNext = false
    if error == .success {
        ConfigurationSimulation.origins.merge(ConfigurationSimulation.staged.filter { !ConfigurationSimulation.fixedOrigins.contains($0.key) }) { _, new in new }
        if let main = ConfigurationSimulation.requestedMain, ConfigurationSimulation.staged[main] == .zero {
            ConfigurationSimulation.mainDisplay = main
        }
    }
    ConfigurationSimulation.transactions.append((DisplaySimulation.time, ConfigurationSimulation.staged, error))
    return error
}
enum Log { static func info(_ message: String) {} }
enum VirtualDesktopMode {
    static var selected: [CGDirectDisplayID] = []
    static var applied = true
    static var refuseNextSelection = false
    static var fallbackWhenOffline: CGDirectDisplayID?
    static var correctionCount = 0
    static var acceptsCorrection = false
    static func matches(_ id: CGDirectDisplayID, _ cfg: DeviceConfig) -> Bool {
        if let previous = fallbackWhenOffline, !DisplaySimulation.online.contains(previous) {
            fallbackWhenOffline = nil
            applied = false
        }
        return applied
    }
    static func selectIfNeeded(_ transaction: CGDisplayConfigRef?, display id: CGDirectDisplayID, desired: DeviceConfig) -> CGError {
        if refuseNextSelection { refuseNextSelection = false; return .failure }
        ConfigurationSimulation.requestedMain = id
        selected.append(id)
        if !matches(id, desired), acceptsCorrection {
            applied = true
            correctionCount += 1
        }
        return .success
    }
}
enum PhysicalDisplays {
    static var pending: [CGDirectDisplayID]?
    static var restorationInProgress = false
    static var restoreFails = false
    static var restoreError = CGError.success
    static var restoreAttempts: [TimeInterval] = []
    static var attachedOffline = Set<CGDirectDisplayID>()
    static func connectedDisplayIDs() -> Set<CGDirectDisplayID>? {
        DisplaySimulation.online.union(attachedOffline).union((pending ?? []).filter { !unplugged.contains($0) })
    }
    static var fullRegistrationAvailable = true
    static var wiredExternal = Set<CGDirectDisplayID>()
    static var vacantExternal = Set<CGDirectDisplayID>()
    static func registeredDisplayIDs() -> Set<CGDirectDisplayID>? { fullRegistrationAvailable ? connectedDisplayIDs() : nil }
    static func isExternalWiredDisplay(_ id: CGDirectDisplayID) -> Bool { wiredExternal.contains(id) }
    static func isVacantExternalPort(_ id: CGDirectDisplayID) -> Bool { vacantExternal.contains(id) }
    static var interruptMigration = false
    static func applyRecoveryMigration(from before: Set<CGDirectDisplayID>, to after: Set<CGDirectDisplayID>, waitForLock: Bool = true) -> CGError {
        if interruptMigration { return .failure }
        let registered = Set(pending ?? [])
        let affected = registered.intersection(before.union(after))
        if affected == after { return .success }
        guard affected == before else { return .failure }
        let result = registered.subtracting(before).union(after)
        pending = result.isEmpty ? nil : result.sorted()
        return .success
    }
    static var enableSubmissions: [(ids: [CGDirectDisplayID], virtualDisplays: Set<CGDirectDisplayID>)] = []
    static var ignoreNextEnable: Set<CGDirectDisplayID> = []
    static var disableAttempts: [[CGDirectDisplayID]] = []
    static var beforeDisable: (() -> Void)?
    static var nextDisableError: CGError = .success
    static var resistsDisable = Set<CGDirectDisplayID>()
    static var disableDelay: TimeInterval = 0
    static var unavailableTarget: CGDirectDisplayID?
    static var unplugged: Set<CGDirectDisplayID> = []
    static var mirrors: Set<CGDirectDisplayID> = []
    static func canPresent(_ id: CGDirectDisplayID) -> Bool { !mirrors.contains(id) && hasOutput(id) }
    static func hasOutput(_ id: CGDirectDisplayID) -> Bool { id != unavailableTarget && DisplaySimulation.online.contains(id) }
    static func outputs(among ids: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID>? {
        ConfigurationSimulation.queryFails ? nil : ids.filter { VirtualDisplayIdentityPool.isPhysicalCandidate($0) && hasOutput($0) }
    }
    static func withRecordLock(at url: URL, wait: Bool = true, _ operation: () -> CGError) -> CGError { operation() }
    static func discardRecovery(_ ids: Set<CGDirectDisplayID>, waitForLock: Bool = true) -> CGError {
        let remaining = (pending ?? []).filter { !ids.contains($0) }
        pending = remaining.isEmpty ? nil : remaining
        restorationInProgress = !remaining.isEmpty
        return .success
    }
    static func retainForRecovery(_ ids: [CGDirectDisplayID], waitForLock: Bool = true) -> CGError {
        precondition(!ids.isEmpty && !ids.contains(kCGNullDirectDisplay) && !ids.contains(.max))
        pending = Set((pending ?? []) + ids).sorted()
        restorationInProgress = true
        return .success
    }
    static func disable(_ ids: [CGDirectDisplayID], keeping display: CGDirectDisplayID, extendingRecord: Bool) -> CGError {
        precondition(canPresent(display) && (!extendingRecord || pending != nil))
        beforeDisable?()
        disableAttempts.append(ids)
        if extendingRecord && restorationInProgress { return .failure }
        restorationInProgress = false
        pending = Array(Set((pending ?? []) + ids)).sorted()
        if nextDisableError != .success {
            defer { nextDisableError = .success }
            return nextDisableError
        }
        for id in ids where !resistsDisable.contains(id) { DisplaySimulation.pending[id] = DisplaySimulation.time + disableDelay }
        DisplaySimulation.advance(to: DisplaySimulation.time)
        return .success
    }
    static func restore(reason: String, waitForLock: Bool = true) -> CGError {
        restoreAttempts.append(DisplaySimulation.time)
        let targets = (pending ?? []).filter { !hasOutput($0) }
        pending = targets.isEmpty ? nil : targets
        restorationInProgress = !targets.isEmpty
        guard !targets.isEmpty else { return .success }
        if restoreFails { return .failure }
        if restoreError != .success { return restoreError }
        enableSubmissions.append((targets, DisplaySimulation.live))
        for id in targets where !unplugged.contains(id) {
            if ignoreNextEnable.remove(id) == nil { DisplaySimulation.online.insert(id) }
        }
        return .success
    }
}

private final class Driver {
    private var tasks: [(TimeInterval, () -> Void)] = []
    var queryFails = false
    let directory: URL
    lazy var manager = DisplayManager(
        identityURL: directory.appendingPathComponent("identities.json"),
        markerURL: directory.appendingPathComponent("session.json"),
        now: { Date(timeIntervalSince1970: DisplaySimulation.time) },
        schedule: { [weak self] delay, work in self?.tasks.append((DisplaySimulation.time + delay, work)) },
        onlineDisplayIDs: { [weak self] in self?.queryFails == true ? nil : Array(DisplaySimulation.online) }
    )

    init(directory: URL) { self.directory = directory }
    func tick() {
        // 先交付后台事务回调，不能在事务尚未完成时跳到几分钟后的旧重试计时。
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        if let index = tasks.indices.min(by: { tasks[$0].0 < tasks[$1].0 }) {
            if !manager.isSettled && tasks[index].0 - DisplaySimulation.time > 1.5 { return }
            let (time, work) = tasks.remove(at: index)
            DisplaySimulation.advance(to: max(time, DisplaySimulation.time))
            work()
        } else {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }
    func until(line: UInt = #line, _ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        for _ in 0..<10000 {
            if predicate() { return }
            precondition(Date() < deadline, "Display lifecycle did not converge at test line \(line)")
            tick()
        }
        preconditionFailure("Display lifecycle exceeded step limit")
    }
    func settle(line: UInt = #line) {
        until(line: line) { manager.isSettled }
    }
    func disconnect() {
        var done = false
        manager.remove { done = true }
        until { done }
        precondition(DisplaySimulation.live.isEmpty && DisplaySimulation.online == [1])
    }
}

@main struct DisplayTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let driver = Driver(directory: directory)
        let a = DeviceConfig(name: "iPad", kind: .tablet, width: 2360, height: 1640)
        let b = DeviceConfig(name: "phone", kind: .phone, width: 2400, height: 1080)
        let c = DeviceConfig(name: "changed", kind: .tablet, width: 3024, height: 1964, hiDPI: false)
        let warm = Driver(directory: directory)
        warm.manager.shouldDisablePhysical = { true }
        warm.manager.create(a)
        let defaultID = DisplaySimulation.creations.last!.id
        var sameSize = a
        sameSize.name = "迟到的名字"
        warm.manager.create(sameSize)
        warm.settle()
        precondition(warm.manager.activeDisplayID == defaultID && DisplaySimulation.creations.count == 1)
        precondition(warm.manager.current == sameSize && PhysicalDisplays.pending == [1])
        warm.manager.restorePhysicalNow()
        warm.settle()
        warm.manager.remove(endingSession: false)
        warm.settle()
        warm.manager.create(b)
        warm.settle()
        precondition(PhysicalDisplays.pending == nil, "本次手动恢复必须跨设备例外保留")
        warm.disconnect()

        let cancel = Driver(directory: directory)
        let writes = ConfigurationSimulation.transactions.count
        let disables = PhysicalDisplays.disableAttempts.count
        cancel.manager.create(a)
        cancel.disconnect()
        precondition(ConfigurationSimulation.transactions.count == writes && PhysicalDisplays.disableAttempts.count == disables)

        let changed = Driver(directory: directory)
        changed.manager.create(a)
        let rejected = DisplaySimulation.creations.last!.id
        changed.manager.create(b)
        changed.settle()
        precondition(changed.manager.current == b && !DisplaySimulation.live.contains(rejected))
        precondition(!VirtualDesktopMode.selected.contains(rejected), "及时识别的例外不应先把默认屏设为主屏")
        changed.disconnect()
        let fallback = Driver(directory: directory)
        fallback.manager.shouldDisablePhysical = { true }
        fallback.manager.create(a)
        let first = DisplaySimulation.creations.last!.id
        fallback.manager.create(b)
        VirtualDesktopMode.refuseNextSelection = true
        fallback.settle()
        precondition(CGMainDisplayID() == 1 && !fallback.manager.modeMatchesConfiguration && PhysicalDisplays.pending == nil)
        fallback.manager.create(a)
        fallback.settle()
        precondition(CGMainDisplayID() == first && fallback.manager.modeMatchesConfiguration && PhysicalDisplays.pending == [1])
        fallback.disconnect()

        // 无论会话中是否关闭实体屏，已上线的屏都可能还需要几秒才恢复桌面输出。
        for disablePhysical in [true, false] {
            let waking = Driver(directory: directory)
            waking.manager.shouldDisablePhysical = { disablePhysical }
            let originalOrigin = CGDisplayBounds(1).origin
            waking.manager.create(a)
            waking.settle()
            precondition(!waking.manager.localHandoffFinished, "远程屏已稳定时仍由远程会话持有，不能启动本地策略")
            let heldDuringWake = waking.manager.activeDisplayID!
            precondition(waking.manager.onlyVirtualDisplaysOnline == disablePhysical)
            PhysicalDisplays.unavailableTarget = 1
            let wakeTime = DisplaySimulation.time + 4
            var disconnected = false
            waking.manager.remove { disconnected = true }
            waking.until { !DisplaySimulation.live.contains(heldDuringWake) || DisplaySimulation.time >= wakeTime }
            precondition(DisplaySimulation.online.contains(1) && !PhysicalDisplays.canPresent(1))
            precondition(!waking.manager.localHandoffFinished, "实体屏上线但画面未就绪，不能把桌面交给本地策略")
            precondition(DisplaySimulation.live.contains(heldDuringWake) && !disconnected,
                         "断开时实体屏已上线但尚不能显示，提前释放了唯一可用的虚拟屏")
            PhysicalDisplays.unavailableTarget = nil
            waking.until { disconnected }
            precondition(DisplaySimulation.live.isEmpty && DisplaySimulation.online == [1] && PhysicalDisplays.canPresent(1))
            precondition(waking.manager.localHandoffFinished, "实体屏恢复且虚拟屏撤下后仍未交还本地策略")
            precondition(CGDisplayBounds(1).origin == originalOrigin)
        }

        // 占位屏可显示桌面，但真正被关掉的外屏要等第二次启用才上线。
        let placeholder: CGDirectDisplayID = 77
        let placeholderDescriptor = CGVirtualDisplayDescriptor()
        placeholderDescriptor.vendorID = 0x756e6b6e // unkn
        placeholderDescriptor.productID = 0x76697274 // virt
        DisplaySimulation.descriptors[placeholder] = placeholderDescriptor
        let exclusive = Driver(directory: directory)
        exclusive.manager.shouldDisablePhysical = { true }
        exclusive.manager.create(a)
        exclusive.settle()
        let disablesBeforePlaceholder = PhysicalDisplays.disableAttempts.count
        DisplaySimulation.online.insert(placeholder)
        for _ in 0..<4 { exclusive.tick() }
        precondition(PhysicalDisplays.disableAttempts.count == disablesBeforePlaceholder && PhysicalDisplays.pending == [1],
                     "WindowServer 的占位输出不能登记为下次要恢复的实体屏")
        DisplaySimulation.online.remove(placeholder)
        exclusive.disconnect()
        let layoutMarker = directory.appendingPathComponent("session.json")
        // 建屏/apply 时系统已让原电视停止输出，伴侣还没有机会显式关屏。
        let tv: CGDirectDisplayID = 5
        let tvDescriptor = CGVirtualDisplayDescriptor()
        tvDescriptor.vendorID = 0x4d67
        tvDescriptor.productID = 0x4201
        tvDescriptor.serialNum = 806
        DisplaySimulation.descriptors[tv] = tvDescriptor
        // 两种厂商的屏先后进场并都被关断。断开前，原屏改号、旧号被另一硬件复用。
        let secondary: CGDirectDisplayID = 27
        let renumbered: CGDirectDisplayID = 41
        let secondaryDescriptor = CGVirtualDisplayDescriptor()
        secondaryDescriptor.vendorID = 0x10ac
        secondaryDescriptor.productID = 0xa1b2
        secondaryDescriptor.serialNum = 4012
        let replacement = CGVirtualDisplayDescriptor()
        replacement.vendorID = 0x1e6d
        replacement.productID = 0xcb12
        replacement.serialNum = 9028
        DisplaySimulation.descriptors[secondary] = secondaryDescriptor
        DisplaySimulation.online = [tv]
        ConfigurationSimulation.displayUUIDs[tv] = UUID().uuidString
        ConfigurationSimulation.mainDisplay = tv
        ConfigurationSimulation.origins[tv] = CGPoint(x: 75, y: 5)
        let different = Driver(directory: directory)
        different.manager.shouldDisablePhysical = { true }
        different.manager.create(a)
        different.settle()
        DisplaySimulation.online.insert(secondary)
        ConfigurationSimulation.origins[secondary] = CGPoint(x: 3095, y: 5)
        different.until { PhysicalDisplays.pending == [tv, secondary] && different.manager.isSettled }
        DisplaySimulation.descriptors[tv] = replacement
        DisplaySimulation.descriptors[renumbered] = tvDescriptor
        ConfigurationSimulation.displayUUIDs[renumbered] = UUID().uuidString // 同一唯一厂商序列换端口后 UUID 可以变化。
        PhysicalDisplays.attachedOffline = [tv, secondary, renumbered]
        ConfigurationSimulation.origins[renumbered] = .zero
        ConfigurationSimulation.origins[tv] = CGPoint(x: -500, y: 100)
        ConfigurationSimulation.origins[secondary] = .zero
        let beforeRenumbered = PhysicalDisplays.enableSubmissions.count
        precondition(!DisplayManager.isExpectedRecoveryTarget(tv, sessionURL: layoutMarker))
        let watchdogObservation = DisplayManager.interruptedHandoff(at: layoutMarker)
        precondition(watchdogObservation?.missing == [renumbered, secondary] && PhysicalDisplays.pending == [secondary, renumbered],
                     "进程退出后，看门狗也应在仍连接的硬件中按身份重新编号")
        precondition(DisplayManager.isExpectedRecoveryTarget(renumbered, sessionURL: layoutMarker))
        different.manager.remove()
        different.until { different.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        let restoredAfterRenumber = Set(PhysicalDisplays.enableSubmissions.dropFirst(beforeRenumbered).flatMap { $0.ids })
        precondition(restoredAfterRenumber == [renumbered, secondary] && !DisplaySimulation.online.contains(tv),
                     "显式关过的屏换 ID 或热插拔后，必须恢复两块原屏，不能启用占用旧 ID 的另一硬件")
        precondition(CGDisplayBounds(renumbered).origin == CGPoint(x: 75, y: 5) && CGDisplayBounds(secondary).origin == CGPoint(x: 3095, y: 5))
        precondition(CGDisplayBounds(tv).origin == CGPoint(x: -500, y: 100))
        PhysicalDisplays.attachedOffline = []
        DisplaySimulation.descriptors[renumbered] = nil
        DisplaySimulation.descriptors[tv] = tvDescriptor

        // 两台原屏互换了数字 ID，账本里只剩其中一台。任一步崩溃重启都不能再交换一次。
        for ledgerAlreadyChanged in [false, true] {
            let previousOrigin = CGPoint(x: 80, y: 12)
            let path = directory.appendingPathComponent(ledgerAlreadyChanged ? "after-migration" : "before-migration")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let marker = path.appendingPathComponent("session.json")
            struct Original: Encodable {
                let origin: CGPoint
                let vendor, model, serial: UInt32
                init(_ descriptor: CGVirtualDisplayDescriptor, at origin: CGPoint) {
                    self.origin = origin
                    vendor = descriptor.vendorID
                    model = descriptor.productID
                    serial = descriptor.serialNum
                }
            }
            struct Handoff: Encodable {
                var owner = UUID()
                let origins: [String: CGPoint]
                let managedPhysical: [CGDirectDisplayID]
                let virtualDisplays: [CGDirectDisplayID]
                let originalDisplays: [CGDirectDisplayID: Original]
            }
            let old = Handoff(origins: [String(tv): previousOrigin, String(secondary): .zero], managedPhysical: [tv, secondary],
                              virtualDisplays: [], originalDisplays: [tv: Original(tvDescriptor, at: previousOrigin), secondary: Original(secondaryDescriptor, at: .zero)])
            try JSONEncoder().encode(old).write(to: marker)
            PhysicalDisplays.pending = [tv]
            DisplaySimulation.descriptors[tv] = secondaryDescriptor
            DisplaySimulation.descriptors[secondary] = tvDescriptor
            DisplaySimulation.online = [tv]
            PhysicalDisplays.attachedOffline = [secondary]
            ConfigurationSimulation.mainDisplay = tv
            ConfigurationSimulation.origins[tv] = .zero
            ConfigurationSimulation.origins[secondary] = .zero
            PhysicalDisplays.interruptMigration = true
            precondition(DisplayManager.interruptedHandoff(at: marker) == nil)
            let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as! [String: Any]
            precondition(persisted["migration"] != nil && !DisplayManager.isExpectedRecoveryTarget(tv, sessionURL: marker))
            let blocked = Driver(directory: path)
            blocked.manager.recoverIfNeeded()
            var stopped = false
            blocked.manager.remove { stopped = true }
            blocked.tick()
            precondition(stopped && PhysicalDisplays.pending == [tv], "恢复记录上锁时也能退出，不能操作身份未确认的显示器")
            PhysicalDisplays.interruptMigration = false
            if ledgerAlreadyChanged { PhysicalDisplays.pending = [secondary] }
            let enableIndex = PhysicalDisplays.enableSubmissions.count
            let resumed = Driver(directory: path)
            resumed.manager.recoverIfNeeded()
            resumed.until { resumed.manager.isSettled && !FileManager.default.fileExists(atPath: marker.path) }
            precondition(PhysicalDisplays.enableSubmissions.dropFirst(enableIndex).map { $0.ids } == [[secondary]])
            precondition(CGDisplayBounds(secondary).origin == previousOrigin && PhysicalDisplays.pending == nil)
        }
        PhysicalDisplays.attachedOffline = []
        DisplaySimulation.descriptors[secondary] = secondaryDescriptor
        DisplaySimulation.descriptors[tv] = tvDescriptor

        // 新线缆在独占期间接入后直接拿到离线 ID，未出现在 online 枚举，甚至与远控断开在同一轮。
        enum Cable: CaseIterable { case immediatelyDisconnects, duringSession, initiallyDisabled, unknownBaseline, unknownTransport, unplugged, renumberedOriginal, vacantSlots, unknownOldSlot, identifiedVacantSlot }
        for cable in Cable.allCases {
            let newcomer: CGDirectDisplayID = 65
            let originalOffline: CGDirectDisplayID = 69
            DisplaySimulation.online = [tv]
            DisplaySimulation.descriptors[newcomer] = secondaryDescriptor
            DisplaySimulation.descriptors[originalOffline] = secondaryDescriptor
            PhysicalDisplays.attachedOffline = cable == .initiallyDisabled ? [newcomer] : (cable == .renumberedOriginal ? [originalOffline] : [])
            if cable == .vacantSlots || cable == .unknownOldSlot || cable == .identifiedVacantSlot {
                PhysicalDisplays.attachedOffline.formUnion([1, 2, 3, 4])
                if cable == .unknownOldSlot || cable == .identifiedVacantSlot {
                    PhysicalDisplays.attachedOffline.insert(newcomer)
                    DisplaySimulation.descriptors[newcomer] = nil
                }
            }
            PhysicalDisplays.vacantExternal = cable == .identifiedVacantSlot ? [newcomer] : []
            PhysicalDisplays.wiredExternal = cable == .unknownTransport ? [] : [newcomer, originalOffline]
            PhysicalDisplays.fullRegistrationAvailable = cable != .unknownBaseline
            let cableSession = Driver(directory: directory)
            cableSession.manager.shouldDisablePhysical = { true }
            cableSession.manager.create(a)
            cableSession.settle()
            precondition(PhysicalDisplays.pending == [tv])
            PhysicalDisplays.fullRegistrationAvailable = true
            if cable == .renumberedOriginal { PhysicalDisplays.attachedOffline.remove(originalOffline) }
            DisplaySimulation.descriptors[newcomer] = secondaryDescriptor
            PhysicalDisplays.vacantExternal = []
            PhysicalDisplays.attachedOffline.insert(newcomer)
            if cable == .duringSession || cable == .unplugged {
                for _ in 0..<3 { cableSession.tick() }
            }
            precondition(PhysicalDisplays.pending == [tv], "远控中仅记录离线新线缆，不能启用它或改独占账本")
            if cable == .unplugged {
                PhysicalDisplays.attachedOffline.remove(newcomer)
                let missing = DisplayManager.interruptedHandoff(at: layoutMarker)?.missing
                precondition(missing?.contains(newcomer) != true, "看门狗也不应唤醒远控期间已经断开的新线缆")
            }
            let count = PhysicalDisplays.enableSubmissions.count
            cableSession.manager.remove()
            cableSession.until { cableSession.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            let enabled = Set(PhysicalDisplays.enableSubmissions.dropFirst(count).flatMap { $0.ids })
            let expected: Set<CGDirectDisplayID> = [.immediatelyDisconnects, .duringSession, .vacantSlots, .identifiedVacantSlot].contains(cable) ? [tv, newcomer] : [tv]
            precondition(enabled == expected && DisplaySimulation.online == expected, "本次独占中新接且被系统留在线下的有线原屏应在断开时恢复：\(cable)")
        }
        PhysicalDisplays.attachedOffline = []
        PhysicalDisplays.wiredExternal = []

        for exchangesIDs in [false, true] {
            let clonedSerial = CGVirtualDisplayDescriptor()
            clonedSerial.vendorID = 0x44bb
            clonedSerial.productID = 0xab12
            clonedSerial.serialNum = 2255
            let firstUUID = UUID().uuidString, secondUUID = UUID().uuidString
            let newFirst: CGDirectDisplayID = exchangesIDs ? secondary : 73
            let newSecond: CGDirectDisplayID = exchangesIDs ? tv : 74
            DisplaySimulation.descriptors[tv] = clonedSerial
            DisplaySimulation.descriptors[secondary] = clonedSerial
            ConfigurationSimulation.displayUUIDs = [tv: firstUUID, secondary: secondUUID]
            ConfigurationSimulation.origins[tv] = CGPoint(x: 100, y: 20)
            ConfigurationSimulation.origins[secondary] = CGPoint(x: 3410, y: 20)
            DisplaySimulation.online = [tv, secondary]
            let twins = Driver(directory: directory)
            twins.manager.shouldDisablePhysical = { true }
            twins.manager.create(a)
            twins.settle()
            let sameHardware = DisplayManager.recoveryHardwareMatches(tv)
            DisplaySimulation.descriptors[tv] = replacement
            DisplaySimulation.descriptors[secondary] = replacement
            DisplaySimulation.descriptors[newFirst] = clonedSerial
            DisplaySimulation.descriptors[newSecond] = clonedSerial
            ConfigurationSimulation.displayUUIDs = [newFirst: firstUUID, newSecond: secondUUID]
            ConfigurationSimulation.origins[newFirst] = .zero
            ConfigurationSimulation.origins[newSecond] = .zero
            PhysicalDisplays.attachedOffline = [newFirst, newSecond]
            if exchangesIDs { precondition(!DisplayManager.isExpectedRecoveryTarget(tv, sessionURL: layoutMarker)) }
            precondition(sameHardware(newFirst) && !sameHardware(newSecond), "两台屏上报同一序列号，选择器必须按可辨认的 UUID 保持硬件对应")
            twins.manager.remove()
            twins.until { twins.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            precondition(CGDisplayBounds(newFirst).origin == CGPoint(x: 100, y: 20) && CGDisplayBounds(newSecond).origin == CGPoint(x: 3410, y: 20))
        }
        PhysicalDisplays.attachedOffline = []
        ConfigurationSimulation.displayUUIDs = [:]
        DisplaySimulation.descriptors[secondary] = secondaryDescriptor
        DisplaySimulation.descriptors[tv] = tvDescriptor

        // 实际显示器可以没有 EDID 序列。唯一的系统屏幕 UUID 可跨 ID，两个同款同 UUID 则不能猜。
        for ambiguous in [false, true] {
            let twin: CGDirectDisplayID = 54
            let noSerial = CGVirtualDisplayDescriptor()
            noSerial.vendorID = 0x610
            noSerial.productID = 0x7890
            DisplaySimulation.descriptors[tv] = noSerial
            let hardwareUUID = UUID().uuidString
            ConfigurationSimulation.displayUUIDs = [tv: hardwareUUID]
            DisplaySimulation.online = [tv]
            let byUUID = Driver(directory: directory)
            byUUID.manager.shouldDisablePhysical = { true }
            byUUID.manager.create(a)
            byUUID.settle()
            DisplaySimulation.descriptors[tv] = replacement
            DisplaySimulation.descriptors[renumbered] = noSerial
            ConfigurationSimulation.displayUUIDs = [tv: UUID().uuidString, renumbered: hardwareUUID]
            PhysicalDisplays.attachedOffline = [tv, renumbered]
            if ambiguous {
                DisplaySimulation.descriptors[twin] = noSerial
                ConfigurationSimulation.displayUUIDs[twin] = hardwareUUID
                PhysicalDisplays.attachedOffline.insert(twin)
            }
            let firstEnable = PhysicalDisplays.enableSubmissions.count
            byUUID.manager.remove()
            byUUID.until { byUUID.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            let enabled = Set(PhysicalDisplays.enableSubmissions.dropFirst(firstEnable).flatMap { $0.ids })
            precondition(enabled == (ambiguous ? [] : [renumbered]), "没有序列号时必须按唯一的系统显示 UUID 匹配，不能碰同款未授权设备")
            PhysicalDisplays.attachedOffline = []
            ConfigurationSimulation.displayUUIDs = [:]
            DisplaySimulation.descriptors[twin] = nil
            DisplaySimulation.descriptors[renumbered] = nil
        }
        DisplaySimulation.descriptors[tv] = tvDescriptor

        // 事务已提交但某屏仍在输出。目标主屏健康时要等下一轮预算，再补关该屏。
        DisplaySimulation.online = [tv, secondary]
        let resists = Driver(directory: directory)
        resists.manager.shouldDisablePhysical = { true }
        PhysicalDisplays.resistsDisable = [secondary]
        let retryStart = DisplaySimulation.time
        resists.manager.create(a)
        resists.until { DisplaySimulation.time >= retryStart + 35 }
        precondition(!DisplaySimulation.online.contains(tv) && PhysicalDisplays.pending == [tv, secondary])
        PhysicalDisplays.resistsDisable = []
        resists.until { resists.manager.onlyVirtualDisplaysOnline && resists.manager.isSettled }
        resists.manager.remove()
        resists.until { resists.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        precondition(DisplaySimulation.online == [tv, secondary])

        // 系统逐台显示两块不同厂商屏的内容选择。第二块在第一块出图后才可操作。
        for secondInteracts in [false, true] {
            DisplaySimulation.online = [tv, secondary]
            let serialChooser = Driver(directory: directory)
            serialChooser.manager.shouldDisablePhysical = { true }
            serialChooser.manager.create(a)
            serialChooser.settle()
            let held = serialChooser.manager.activeDisplayID!
            PhysicalDisplays.unplugged = [tv, secondary]
            let disconnected = DisplaySimulation.time
            var started = false
            serialChooser.manager.recoverOfflineDisplays = { ids in
                if !started, ids.contains(tv), DisplaySimulation.live.contains(held) {
                    started = true
                    serialChooser.manager.nativeRecoveryStarted(for: tv)
                }
            }
            serialChooser.manager.remove()
            serialChooser.until { DisplaySimulation.time >= disconnected + 13 }
            precondition(started && DisplaySimulation.live.contains(held))
            DisplaySimulation.online.insert(tv)
            serialChooser.until { DisplaySimulation.time >= disconnected + 14.5 || !DisplaySimulation.live.contains(held) }
            if secondInteracts {
                precondition(DisplaySimulation.live.contains(held), "上一块出图后，尚需给同批第二块原屏响应系统窗口的机会")
                serialChooser.manager.nativeRecoveryStarted(for: secondary)
                serialChooser.until { DisplaySimulation.time >= disconnected + 21 || !DisplaySimulation.live.contains(held) }
                precondition(DisplaySimulation.live.contains(held), "每个已确认操作的目标都应有自己的出图时间")
                DisplaySimulation.online.insert(secondary)
            }
            serialChooser.until { !DisplaySimulation.live.contains(held) }
            precondition(secondInteracts ? DisplaySimulation.time < disconnected + 26 : DisplaySimulation.time <= disconnected + 18)
            PhysicalDisplays.unplugged = []
            serialChooser.until { serialChooser.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        }
        DisplaySimulation.online = [tv]
        ConfigurationSimulation.mainDisplay = tv
        let tvOrigin = CGPoint(x: 45, y: 20)
        ConfigurationSimulation.origins[tv] = tvOrigin
        let displaced = Driver(directory: directory)
        displaced.manager.shouldDisablePhysical = { true }
        let beforeDisplacement = PhysicalDisplays.disableAttempts.count
        displaced.manager.create(a)
        let temporary = displaced.manager.activeDisplayID!
        DisplaySimulation.online.remove(tv)
        ConfigurationSimulation.origins[tv] = .zero
        displaced.settle()
        precondition(PhysicalDisplays.pending == nil && PhysicalDisplays.disableAttempts.count == beforeDisplacement && displaced.manager.hasManagedDisplaysToRestore)
        PhysicalDisplays.unplugged = [tv] // CGS 启用提交成功，系统仍在等“选择内容”。
        var choseContent = false
        displaced.manager.recoverOfflineDisplays = { ids in
            precondition(ids == [tv] && PhysicalDisplays.pending == [tv] && DisplaySimulation.live.contains(temporary),
                         "必须在虚拟屏仍在线时，只为建屏前确认过的电视请求选择内容")
            choseContent = true
            PhysicalDisplays.unplugged.remove(tv)
        }
        displaced.manager.remove()
        displaced.until { !DisplaySimulation.live.contains(temporary) }
        precondition(choseContent && PhysicalDisplays.hasOutput(tv), "建屏时系统隐藏了原电视，断开未将它交给系统恢复入口")
        displaced.until { displaced.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        precondition(CGDisplayBounds(tv).origin == tvOrigin && PhysicalDisplays.pending == nil && !displaced.manager.hasManagedDisplaysToRestore)

        // 只接原点为 (0,0) 的电视。系统接受布局事务后可继续返回同一个已偏移的原点。
        for movesAgain in [false, true] {
            DisplaySimulation.online = [tv]
            ConfigurationSimulation.mainDisplay = tv
            ConfigurationSimulation.origins[tv] = .zero
            let returning = Driver(directory: directory)
            returning.manager.shouldDisablePhysical = { true }
            returning.manager.create(a)
            returning.settle()
            precondition(PhysicalDisplays.pending == [tv] && CGDisplayBounds(tv).origin != .zero)
            returning.manager.remove()
            returning.until { !returning.manager.isActive }
            precondition(PhysicalDisplays.hasOutput(tv) && PhysicalDisplays.pending == nil)
            let beforeLayout = ConfigurationSimulation.transactions.count
            ConfigurationSimulation.fixedOrigins = [tv]
            returning.until { ConfigurationSimulation.transactions.count > beforeLayout }
            let firstSubmission = ConfigurationSimulation.transactions[beforeLayout].time
            if movesAgain {
                // 输出复核期间发生了另一处真实位移，允许提交新的还原。
                ConfigurationSimulation.origins[tv] = CGPoint(x: -3800, y: 120)
                ConfigurationSimulation.fixedOrigins = []
            }
            let limit = firstSubmission + 5
            returning.until { DisplaySimulation.time >= limit || returning.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            let submissions = ConfigurationSimulation.transactions.dropFirst(beforeLayout)
            precondition(submissions.count == (movesAgain ? 2 : 1) && submissions.allSatisfy { $0.origins == [tv: .zero] },
                         "同一实体屏出图后不得每半秒重复提交同一个布局")
            precondition(!FileManager.default.fileExists(atPath: layoutMarker.path) && PhysicalDisplays.pending == nil && DisplaySimulation.online == [tv])
            precondition(DisplaySimulation.time >= submissions.last!.time + 1.5, "还原后仍须独立读回稳定的实体输出")
            if movesAgain { precondition(CGDisplayBounds(tv).origin == .zero) }
            ConfigurationSimulation.fixedOrigins = []
        }

        // 旧版有时把建屏后的临时偏移写成原点。主屏独自在线时只可能位于 (0,0)。
        for hasPartner in [false, true] {
            let partner: CGDirectDisplayID = 12
            let ids = hasPartner ? [tv, partner] : [tv]
            let oldLayout: [String: [Int]] = hasPartner ? ["5": [3392, 0], "12": [0, 0]] : ["5": [3392, 0]]
            let oldSession: [String: Any] = ["owner": UUID().uuidString, "origins": oldLayout, "managedPhysical": ids, "virtualDisplays": [80]]
            try JSONSerialization.data(withJSONObject: oldSession).write(to: layoutMarker)
            DisplaySimulation.online = [tv]
            ConfigurationSimulation.mainDisplay = tv
            ConfigurationSimulation.origins[tv] = .zero
            ConfigurationSimulation.fixedOrigins = [tv]
            PhysicalDisplays.unplugged = hasPartner ? [partner] : []
            let old = Driver(directory: directory)
            let beforeOldLayout = ConfigurationSimulation.transactions.count
            old.manager.recoverIfNeeded()
            let clock = DisplaySimulation.time
            old.until { DisplaySimulation.time >= clock + 3 || old.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            precondition(ConfigurationSimulation.transactions.count == beforeOldLayout, "仅有的原屏已是系统主屏，不能恢复旧版本记下的不可能偏移")
            ConfigurationSimulation.fixedOrigins = []
            if hasPartner {
                struct OldLayout: Decodable { let origins: [String: CGPoint] }
                let waiting = try JSONDecoder().decode(OldLayout.self, from: Data(contentsOf: layoutMarker))
                precondition(waiting.origins.keys.sorted() == ["12", "5"] && PhysicalDisplays.pending == [partner],
                             "另一块原屏仍未上线时，必须保留两块屏的相对位置")
                PhysicalDisplays.unplugged = []
                DisplaySimulation.online.insert(partner)
                ConfigurationSimulation.mainDisplay = partner
                ConfigurationSimulation.origins[partner] = .zero
                old.until { old.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
                precondition(CGDisplayBounds(tv).origin == CGPoint(x: 3392, y: 0) && CGDisplayBounds(partner).origin == .zero)
            }
            precondition(PhysicalDisplays.pending == nil && !FileManager.default.fileExists(atPath: layoutMarker.path))
        }

        // 选择内容后，系统切换链接并真正出图可能超过 8 秒。用调度器经历完整延迟和硬截止。
        enum NativeResult: CaseIterable { case unrelated, late, recovers, timesOut, manual, quitting, reconnects }
        for result in NativeResult.allCases {
            DisplaySimulation.online = [tv]
            let slow = Driver(directory: directory)
            slow.manager.create(a)
            let virtual = slow.manager.activeDisplayID!
            DisplaySimulation.online.remove(tv)
            slow.settle()
            PhysicalDisplays.unplugged = [tv]
            let start = DisplaySimulation.time
            let elapsed = { DisplaySimulation.time - start }
            var interactions = 0
            slow.manager.recoverOfflineDisplays = { ids in
                guard DisplaySimulation.live.contains(virtual) else { return }
                precondition(ids == [tv])
                interactions += 1
                switch result {
                case .unrelated: slow.manager.nativeRecoveryStarted(for: 900)
                case .late: break
                default: slow.manager.nativeRecoveryStarted(for: tv)
                }
            }
            slow.manager.remove()
            slow.until { interactions > 0 && elapsed() >= 3 }
            var quit = false
            switch result {
            case .manual:
                slow.manager.restorePhysicalNow()
            case .quitting:
                slow.manager.remove { quit = true }
            case .reconnects:
                slow.manager.create(a)
                slow.manager.nativeRecoveryStarted(for: tv) // 先前回调在重新连接后返回。
                slow.until { slow.manager.isSettled && elapsed() >= 8 }
                precondition(DisplaySimulation.live.contains(virtual))
                let second = DisplaySimulation.time
                slow.manager.recoverOfflineDisplays = { _ in }
                slow.manager.remove()
                slow.until { !DisplaySimulation.live.contains(virtual) }
                precondition(DisplaySimulation.time - second <= DisplayManager.releaseWaitLimit)
            case .recovers:
                slow.until { elapsed() >= 10 || !DisplaySimulation.live.contains(virtual) }
                precondition(DisplaySimulation.live.contains(virtual), "系统已开始选择，链接切换期间应继续保留临时屏")
                DisplaySimulation.online.insert(tv)
            case .late:
                slow.until { !DisplaySimulation.live.contains(virtual) }
                slow.manager.nativeRecoveryStarted(for: tv)
            case .timesOut, .unrelated: break
            }
            slow.until { !DisplaySimulation.live.contains(virtual) }
            switch result {
            case .recovers: precondition(elapsed() >= 10 && elapsed() < 15, "读回原屏输出后应立即完成交接")
            case .timesOut: precondition(elapsed() == DisplayManager.nativeReleaseWaitLimit && interactions > 2,
                                         "重复系统操作不能续期，必须在本次断开的固定截止时间撤屏")
            case .reconnects: break
            default: precondition(elapsed() == DisplayManager.releaseWaitLimit, "没有有效按钮操作或已取消时，应按普通 8 秒撤屏")
            }
            if result == .quitting { slow.until { quit } }
            precondition(result == .recovers || PhysicalDisplays.pending == [tv])
            PhysicalDisplays.unplugged = []
            let finish = result == .quitting ? Driver(directory: directory) : slow
            if result == .quitting { finish.manager.recoverIfNeeded() }
            finish.until { finish.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        }

        // 镜像从屏也确实输出画面，不能因它不能单独作为主屏而漏记或拆散镜像。
        let mirrored = Driver(directory: directory)
        DisplaySimulation.online = [1, tv]
        PhysicalDisplays.mirrors = [tv]
        let beforeMirror = ConfigurationSimulation.transactions.count
        mirrored.manager.create(a)
        DisplaySimulation.online.remove(tv)
        mirrored.settle()
        precondition(DisplayManager.interruptedHandoff(at: layoutMarker)?.missing == [tv] && PhysicalDisplays.pending == nil)
        mirrored.manager.remove()
        mirrored.until { mirrored.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        precondition(PhysicalDisplays.hasOutput(tv) && !PhysicalDisplays.canPresent(tv))
        precondition(!ConfigurationSimulation.transactions.dropFirst(beforeMirror).contains { $0.origins[tv] != nil })
        PhysicalDisplays.mirrors = []

        // 基线本身、建屏后接上的设备、会话中自行恢复后再拔的屏，都不产生恢复责任。
        for brieflyDisplaced in [false, true] {
            DisplaySimulation.online = [1]
            let late = Driver(directory: directory)
            let enables = PhysicalDisplays.enableSubmissions.count
            late.manager.create(a)
            if brieflyDisplaced { DisplaySimulation.online.remove(1) }
            late.settle()
            DisplaySimulation.online.formUnion([1, tv])
            late.manager.create(a)
            late.settle()
            DisplaySimulation.online.subtract([1, tv])
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker) == nil)
            late.manager.recoverOfflineDisplays = { _ in preconditionFailure("不能恢复本次建屏未影响的屏幕") }
            late.manager.remove()
            late.until { late.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            precondition(PhysicalDisplays.pending == nil && PhysicalDisplays.enableSubmissions.count == enables)
        }

        // 同一数字 ID 已被另一台真实设备复用，登记前后均不能再启用或对它套用旧布局。
        for alreadyRecorded in [false, true] {
            DisplaySimulation.descriptors[tv] = tvDescriptor
            DisplaySimulation.online = [tv]
            let reused = Driver(directory: directory)
            reused.manager.create(a)
            DisplaySimulation.online.remove(tv)
            reused.settle()
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker)?.missing == [tv])
            PhysicalDisplays.unplugged = [tv]
            let enables = PhysicalDisplays.enableSubmissions.count
            if alreadyRecorded {
                reused.manager.remove()
                reused.until { PhysicalDisplays.enableSubmissions.count > enables }
            }
            let replacement = CGVirtualDisplayDescriptor()
            replacement.vendorID = tvDescriptor.vendorID
            replacement.productID = tvDescriptor.productID
            replacement.serialNum = tvDescriptor.serialNum + 1
            DisplaySimulation.descriptors[tv] = replacement
            let replacementOrigin = CGPoint(x: 347, y: 28)
            ConfigurationSimulation.origins[tv] = replacementOrigin
            DisplaySimulation.online.insert(tv)
            PhysicalDisplays.unavailableTarget = tv
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker) == nil)
            reused.manager.recoverOfflineDisplays = { _ in preconditionFailure("另一台显示器占用了旧 ID") }
            if !alreadyRecorded { reused.manager.remove() }
            reused.until { reused.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            precondition(PhysicalDisplays.pending == nil && PhysicalDisplays.enableSubmissions.count == enables + (alreadyRecorded ? 1 : 0))
            precondition(CGDisplayBounds(tv).origin == replacementOrigin)
            PhysicalDisplays.unavailableTarget = nil
            PhysicalDisplays.unplugged = []
        }
        DisplaySimulation.descriptors[tv] = tvDescriptor

        // 构造、apply 或模式核实失败均不能把建屏前的快照当作已证实的切换。
        for failure in 0..<3 {
            DisplaySimulation.online = [tv]
            let failed = Driver(directory: directory)
            let enables = PhysicalDisplays.enableSubmissions.count
            if failure == 0 { DisplaySimulation.constructorFailures = 1 }
            if failure == 1 { DisplaySimulation.applyFailures = 1 }
            if failure == 2 { VirtualDesktopMode.refuseNextSelection = true }
            failed.manager.create(a)
            DisplaySimulation.online.remove(tv)
            failed.settle()
            failed.manager.remove()
            failed.until { failed.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
            precondition(PhysicalDisplays.pending == nil && PhysicalDisplays.enableSubmissions.count == enables)
        }
        DisplaySimulation.online = [1]
        ConfigurationSimulation.mainDisplay = 1
        ConfigurationSimulation.origins[1] = .zero

        // 撤屏前读回实体屏已经有画面，旧虚拟屏离线后它却再次消失，只剩占位屏。
        for restart in [false, true] {
            let handoff = Driver(directory: directory)
            handoff.manager.shouldDisablePhysical = { true }
            let origin = CGDisplayBounds(1).origin
            handoff.manager.create(a)
            handoff.settle()
            let virtual = handoff.manager.activeDisplayID!
            DisplaySimulation.removalDelay = 3
            handoff.manager.recoverOfflineDisplays = { _ in preconditionFailure("原屏正常恢复时不应请求后备操作") }
            handoff.manager.remove()
            handoff.until { !DisplaySimulation.live.contains(virtual) }
            precondition(PhysicalDisplays.hasOutput(1) && PhysicalDisplays.pending == nil)
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker)?.missing == [])
            let finishing = restart ? Driver(directory: directory) : handoff
            if restart { finishing.manager.recoverIfNeeded() }
            finishing.until { !DisplaySimulation.online.contains(virtual) }
            DisplaySimulation.online.remove(1)
            DisplaySimulation.online.insert(placeholder)
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker)?.missing == [1], "进程失联后看门狗也必须能找回原屏")
            let attempts = PhysicalDisplays.enableSubmissions.count
            let deadline = DisplaySimulation.time + 20
            finishing.until {
                DisplaySimulation.time >= deadline || finishing.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path)
            }
            precondition(PhysicalDisplays.hasOutput(1) && PhysicalDisplays.pending == nil
                         && PhysicalDisplays.enableSubmissions.dropFirst(attempts).map(\.ids) == [[1]],
                         "撤屏后原屏再次离线，必须持续恢复原来的显示器")
            precondition(CGDisplayBounds(1).origin == origin && !FileManager.default.fileExists(atPath: layoutMarker.path))
            precondition(DisplayManager.interruptedHandoff(at: layoutMarker) == nil)
            DisplaySimulation.online.remove(placeholder)
            DisplaySimulation.removalDelay = 0
        }
        // 主程序退出后，看门狗两轮确认即可结束交接，旧观察结果不能覆盖新进程接手的记录。
        let orphaned = Driver(directory: directory)
        orphaned.manager.shouldDisablePhysical = { true }
        orphaned.manager.create(a)
        orphaned.settle()
        orphaned.manager.remove()
        orphaned.until { !orphaned.manager.isActive }
        let firstOrphan = DisplayManager.interruptedHandoff(at: layoutMarker)!
        DisplaySimulation.online.remove(1)
        let missingOrphan = DisplayManager.interruptedHandoff(at: layoutMarker)!
        DisplaySimulation.online.insert(1)
        let orphanMarker = directory.appendingPathComponent("orphan-session.json")
        try FileManager.default.copyItem(at: layoutMarker, to: orphanMarker)
        let secondOrphan = DisplayManager.interruptedHandoff(at: orphanMarker)!
        DisplayManager.finishInterruptedHandoff(secondOrphan, after: nil, at: orphanMarker)
        precondition(DisplayManager.interruptedHandoff(at: orphanMarker) != nil)
        DisplayManager.finishInterruptedHandoff(secondOrphan, after: firstOrphan, at: orphanMarker)
        precondition(DisplayManager.interruptedHandoff(at: orphanMarker) == nil && FileManager.default.fileExists(atPath: orphanMarker.path))
        let nextOwner = Driver(directory: directory)
        nextOwner.manager.recoverIfNeeded()
        let claimed = DisplayManager.interruptedHandoff(at: layoutMarker)!
        precondition(claimed.owner != firstOrphan.owner)
        DisplayManager.finishInterruptedHandoff(secondOrphan, after: firstOrphan, at: layoutMarker)
        precondition(DisplayManager.interruptedHandoff(at: layoutMarker)?.owner == claimed.owner)
        precondition(!DisplayManager.retainInterruptedHandoff(missingOrphan, at: layoutMarker) && PhysicalDisplays.pending == nil)
        nextOwner.until { nextOwner.manager.isSettled && !FileManager.default.fileExists(atPath: layoutMarker.path) }
        // 旧虚拟屏已撤、原屏尚在复核时出现新连接，旧定时器不能唤醒新会话主动关闭的实体屏。
        let reconnected = Driver(directory: directory)
        reconnected.manager.shouldDisablePhysical = { true }
        reconnected.manager.create(a)
        reconnected.settle()
        reconnected.manager.remove()
        reconnected.until { !reconnected.manager.isActive }
        let beforeNewSession = PhysicalDisplays.enableSubmissions.count
        reconnected.manager.create(b)
        reconnected.until { reconnected.manager.isSettled && reconnected.manager.onlyVirtualDisplaysOnline }
        for _ in 0..<3 { reconnected.tick() }
        precondition(PhysicalDisplays.pending == [1] && PhysicalDisplays.enableSubmissions.count == beforeNewSession)
        reconnected.disconnect()
        for manual in [false, true] {
            let retry = Driver(directory: directory)
            retry.manager.shouldDisablePhysical = { true }
            retry.manager.create(a)
            retry.settle()
            let virtual = retry.manager.activeDisplayID!
            precondition(PhysicalDisplays.pending == [1] && retry.manager.onlyVirtualDisplaysOnline)
            DisplaySimulation.online.insert(placeholder)
            PhysicalDisplays.ignoreNextEnable = [1]
            let start = PhysicalDisplays.enableSubmissions.count
            let startedAt = DisplaySimulation.time
            var offeredFallback = false
            retry.manager.recoverOfflineDisplays = { ids in
                precondition(ids == [1] && !PhysicalDisplays.hasOutput(1) && DisplaySimulation.live.contains(virtual))
                precondition(DisplaySimulation.time - startedAt >= 2 && !manual)
                offeredFallback = true
            }
            let deadline = DisplaySimulation.time + 30
            if manual { retry.manager.restorePhysicalNow() } else { retry.manager.remove() }
            retry.until {
                DisplaySimulation.time >= deadline || (retry.manager.isSettled && PhysicalDisplays.pending == nil
                    && (manual || !retry.manager.isActive && !FileManager.default.fileExists(atPath: layoutMarker.path)))
            }
            let submissions = PhysicalDisplays.enableSubmissions.dropFirst(start)
            precondition(submissions.count >= 2 && submissions.allSatisfy { $0.ids == [1] }
                         && PhysicalDisplays.canPresent(1), "占位屏仍在线时，首次启用虽已提交却没有恢复原屏，必须重试原 ID")
            precondition(submissions[start + 1].virtualDisplays.contains(virtual), "恢复原屏前提前释放了虚拟屏")
            precondition(PhysicalDisplays.pending == nil && retry.manager.isActive == manual)
            precondition(offeredFallback == !manual, "普通断开时原 ID 持续没有输出，撤屏前要通知后备处理")
            DisplaySimulation.online.remove(placeholder)
            if manual { retry.disconnect() }
        }

        // 实体屏拔线时有界撤屏。普通断开由定时重试恢复；退出后由新实例读取剩余记录。
        for quitting in [false, true] {
            let unplugged = Driver(directory: directory)
            unplugged.manager.shouldDisablePhysical = { true }
            let origin = CGDisplayBounds(1).origin
            unplugged.manager.create(a)
            unplugged.settle()
            var offeredAfterRemoval = false
            unplugged.manager.recoverOfflineDisplays = { ids in
                precondition(!quitting && ids == [1], "退出时不应启动系统后备操作")
                if DisplaySimulation.live.isEmpty { offeredAfterRemoval = true }
            }
            precondition(unplugged.manager.onlyVirtualDisplaysOnline && PhysicalDisplays.pending == [1])
            PhysicalDisplays.unplugged = [1]
            DisplaySimulation.online.insert(placeholder)
            let deadline = DisplaySimulation.time + 30
            var quit = false
            if quitting { unplugged.manager.remove { quit = true } } else { unplugged.manager.remove() }
            unplugged.until {
                DisplaySimulation.time >= deadline || (quitting ? quit : !unplugged.manager.isActive && unplugged.manager.isSettled)
            }
            precondition((!quitting || quit) && DisplaySimulation.live.isEmpty && DisplaySimulation.online == [placeholder],
                         "唯一的实体屏已经拔掉，断开不应无限等待")
            precondition(PhysicalDisplays.pending == [1], "占位屏不能清除离线实体屏的恢复记录")
            struct Layout: Decodable { let origins: [String: CGPoint] }
            let saved = try JSONDecoder().decode(Layout.self, from: Data(contentsOf: layoutMarker))
            precondition(saved.origins["1"] == origin, "实体屏离线时要保留待还原的原点")
            let recovery = quitting ? Driver(directory: directory) : unplugged
            if !quitting {
                let later = DisplaySimulation.time + 60
                unplugged.until { DisplaySimulation.time >= later && unplugged.manager.isSettled }
                precondition(DisplaySimulation.online == [placeholder] && PhysicalDisplays.pending == [1] && offeredAfterRemoval)
            }
            PhysicalDisplays.unplugged = []
            if quitting { recovery.manager.recoverIfNeeded() }
            recovery.until {
                recovery.manager.isSettled && PhysicalDisplays.pending == nil && !FileManager.default.fileExists(atPath: layoutMarker.path)
            }
            precondition(PhysicalDisplays.canPresent(1) && CGDisplayBounds(1).origin == origin)
            DisplaySimulation.online.remove(placeholder)
        }

        let restoreFirst = Driver(directory: directory)
        restoreFirst.manager.shouldDisablePhysical = { true }
        restoreFirst.manager.create(a)
        restoreFirst.settle()
        let lastWorkingID = restoreFirst.manager.activeDisplayID!
        precondition(restoreFirst.manager.onlyVirtualDisplaysOnline)
        restoreFirst.manager.create(b)
        VirtualDesktopMode.applied = false
        ConfigurationSimulation.configureError = .failure
        restoreFirst.until { PhysicalDisplays.pending == nil }
        precondition(DisplaySimulation.live.contains(lastWorkingID) && DisplaySimulation.online.contains(1))
        ConfigurationSimulation.configureError = .success
        VirtualDesktopMode.applied = true
        restoreFirst.disconnect()

        let oneSlot = Driver(directory: directory)
        oneSlot.manager.create(a)
        let occupied = CGVirtualDisplayDescriptor()
        occupied.vendorID = VirtualDisplayIdentityPool.vendorID
        occupied.productID = VirtualDisplayIdentityPool.productID
        occupied.serialNum = VirtualDisplayIdentityPool.serials.first { $0 != DisplaySimulation.creations.last!.serial }!
        DisplaySimulation.descriptors[90] = occupied
        DisplaySimulation.online.insert(90)
        oneSlot.manager.create(b)
        oneSlot.settle()
        precondition(oneSlot.manager.current == b && oneSlot.manager.modeMatchesConfiguration)
        DisplaySimulation.online.remove(90)
        DisplaySimulation.descriptors[90] = nil
        oneSlot.disconnect()
        // 模式事务可提交但系统仍保持小桌面，或无法选模，均不得关闭原屏。
        driver.manager.shouldDisablePhysical = { true }
        VirtualDesktopMode.applied = false
        driver.manager.create(a)
        driver.settle()
        precondition(!driver.manager.isActive && DisplaySimulation.online == [1] && PhysicalDisplays.pending == nil)
        driver.disconnect()
        VirtualDesktopMode.applied = true
        VirtualDesktopMode.refuseNextSelection = true
        driver.manager.create(a)
        driver.settle()
        precondition(!driver.manager.isActive && PhysicalDisplays.pending == nil)
        driver.disconnect()
        // 首次关闭内置屏后，外屏才在 WindowServer 完成重配置后上线。
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.create(a)
        driver.settle()
        precondition(PhysicalDisplays.pending == [1])
        DisplaySimulation.online.insert(3)
        precondition(!driver.manager.onlyVirtualDisplaysOnline)
        driver.until { PhysicalDisplays.pending == [1, 3] && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending == [1, 3] && !DisplaySimulation.online.contains(3), "Missed late external display")
        // 已在恢复记录里的屏也可能重新上线；目标是镜像从屏时必须留下物理屏。
        let virtual = driver.manager.activeDisplayID!
        PhysicalDisplays.unavailableTarget = virtual
        DisplaySimulation.online.insert(3)
        driver.tick()
        precondition(DisplaySimulation.online.contains(3))
        PhysicalDisplays.unavailableTarget = nil
        driver.until { !DisplaySimulation.online.contains(3) && driver.manager.isSettled }
        DisplaySimulation.online.insert(3)
        driver.until { !DisplaySimulation.online.contains(3) && driver.manager.isSettled }
        DisplaySimulation.online.insert(3)
        for _ in 0..<5 { driver.tick() }
        precondition(DisplaySimulation.online.contains(3) && PhysicalDisplays.disableAttempts.filter { $0 == [3] }.count == 3)
        driver.manager.remove()
        driver.settle()
        precondition(DisplaySimulation.online.isSuperset(of: [1, 3]) && PhysicalDisplays.pending == nil)
        DisplaySimulation.online.remove(3)
        // 看门狗清账后不争抢恢复。重新打开开关后可再次独占；手动恢复持续到断开。
        driver.manager.create(a)
        driver.settle()
        let beforeWatchdog = PhysicalDisplays.disableAttempts.count
        precondition(PhysicalDisplays.restore(reason: "守护恢复") == .success)
        precondition(PhysicalDisplays.pending == [1] && PhysicalDisplays.hasOutput(1))
        driver.until { PhysicalDisplays.pending == nil && driver.manager.isSettled }
        driver.tick()
        precondition(DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil
                     && PhysicalDisplays.disableAttempts.count == beforeWatchdog, "主程序必须采纳看门狗已经发出的启用，不得再次禁用")
        driver.manager.disablePhysicalIfNeeded()
        driver.settle()
        precondition(driver.manager.onlyVirtualDisplaysOnline)
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.pending == nil && driver.manager.isSettled }
        driver.tick()
        precondition(DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil)
        driver.manager.shouldDisablePhysical = { false }
        driver.disconnect()
        // 主程序因 1014 自行恢复不能算作看门狗恢复；服务恢复后本连接仍应独占。
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.create(a)
        driver.settle()
        DisplaySimulation.online.insert(3)
        PhysicalDisplays.nextDisableError = CGError(rawValue: 1014)!
        driver.until { driver.manager.wedged && PhysicalDisplays.pending == nil }
        driver.until { !driver.manager.wedged && driver.manager.onlyVirtualDisplaysOnline && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending == [1, 3])
        driver.manager.remove()
        driver.settle()
        DisplaySimulation.online.remove(3)
        driver.manager.shouldDisablePhysical = { false }
        precondition(!DeviceConfig.make(name: "New", kind: .tablet).hiDPI, "New desktops should open at the requested size")
        let legacy = try JSONDecoder().decode(DeviceConfig.self, from: Data(#"{"name":"Test","kind":"tablet","width":3008,"height":1692,"hiDPI":true}"#.utf8))
        precondition(legacy.hiDPI && legacy.desktopWidth == 1504 && legacy.desktopHeight == 846)
        precondition(a.desktopWidth == a.width && a.desktopHeight == a.height)
        // 旧对象释放后三秒才真正离线，此时 WindowServer 把已核实的新屏改回小桌面。
        driver.manager.create(a)
        driver.settle()
        DisplaySimulation.removalDelay = 3
        VirtualDesktopMode.fallbackWhenOffline = driver.manager.activeDisplayID!
        VirtualDesktopMode.acceptsCorrection = true
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.modeMatchesConfiguration && VirtualDesktopMode.correctionCount == 1,
                     "Retiring display went offline after initial mode verification; target resolution was not restored")
        // 切换收尾后用户自行切模，不再纠正。
        VirtualDesktopMode.applied = false
        driver.manager.create(c)
        driver.settle()
        precondition(!driver.manager.modeMatchesConfiguration && VirtualDesktopMode.correctionCount == 1)
        VirtualDesktopMode.applied = true
        VirtualDesktopMode.acceptsCorrection = false
        DisplaySimulation.removalDelay = 0
        driver.disconnect()
        // 物理屏关断也会触发模式重放。纠正失败时，留下可用的虚拟屏，先恢复物理屏。
        driver.manager.shouldDisablePhysical = { true }
        PhysicalDisplays.disableDelay = 3
        VirtualDesktopMode.fallbackWhenOffline = 1
        driver.manager.create(c)
        driver.until { driver.manager.isSettled && PhysicalDisplays.pending == nil && !driver.manager.modeMatchesConfiguration }
        precondition(driver.manager.isActive && DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil)
        precondition(!driver.manager.modeMatchesConfiguration)
        driver.disconnect()
        PhysicalDisplays.disableDelay = 0
        VirtualDesktopMode.applied = true
        // 已关闭实体屏但在线枚举失效，仍须在有限时间内恢复实体屏。
        driver.manager.create(c)
        driver.until { PhysicalDisplays.pending == [1] }
        driver.queryFails = true
        driver.until { PhysicalDisplays.pending == nil && DisplaySimulation.online.contains(1) }
        driver.queryFails = false
        driver.disconnect()
        driver.manager.shouldDisablePhysical = { false }
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)
        precondition(driver.manager.canRetainForReconnect && driver.manager.activeDisplayID == DisplaySimulation.creations.last?.id)
        driver.manager.create(b)
        precondition(!driver.manager.canRetainForReconnect)
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)

        // CGVirtualDisplay 构造失败不能移走健康的旧屏，也不能无限重试。
        DisplaySimulation.constructorFailures = 1
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)
        let failedAttempts = DisplaySimulation.attempts.count
        driver.manager.create(a)
        driver.settle()
        precondition(DisplaySimulation.attempts.count == failedAttempts)
        driver.manager.create(b)
        driver.settle()
        precondition(driver.manager.current == b)

        // applySettings 失败的对象仍占用槽位，并遵守最短存活时间。
        DisplaySimulation.applyFailures = 1
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == b && DisplaySimulation.live.count == 1)
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == a)

        ConfigurationSimulation.failNext = true
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)

        // 未上线的新屏超时后回退到旧屏。
        DisplaySimulation.nextNeverOnline = true
        driver.manager.create(b)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)
        driver.disconnect()

        // 系统查询失败应停止建屏；失败不能被当成“离线”。
        driver.queryFails = true
        let before = DisplaySimulation.creations.count
        driver.manager.create(a)
        for _ in 0..<10 { driver.tick() }
        precondition(DisplaySimulation.creations.count == before)
        driver.queryFails = false
        driver.settle()

        // 槽位被其他进程占用时等待；手动恢复物理屏不能被等待挡住。
        let other = CGVirtualDisplayDescriptor()
        other.vendorID = VirtualDisplayIdentityPool.vendorID
        other.productID = VirtualDisplayIdentityPool.productID
        let activeSerial = DisplaySimulation.creations.last!.serial
        other.serialNum = VirtualDisplayIdentityPool.serials.first { $0 != activeSerial }!
        DisplaySimulation.descriptors[90] = other
        DisplaySimulation.online.insert(90)
        let attemptCount = DisplaySimulation.attempts.count
        driver.manager.create(b)
        for _ in 0..<10 { driver.tick() }
        precondition(DisplaySimulation.attempts.count == attemptCount)
        PhysicalDisplays.pending = [1]
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.pending == nil }
        DisplaySimulation.online.remove(90)
        DisplaySimulation.descriptors[90] = nil
        driver.manager.shouldDisablePhysical = { false }
        driver.settle()
        precondition(driver.manager.current == b)

        // 延迟撤销期间的快速重建不能借用仍在系统中的身份。
        DisplaySimulation.removalDelay = 7
        driver.manager.create(b)
        driver.settle()
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == c)
        driver.disconnect()
        DisplaySimulation.removalDelay = 0

        for _ in 0..<30 {
            driver.manager.create(a)
            driver.settle()
            driver.manager.create(b)
            driver.manager.create(c)
            driver.settle()
            precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)
            driver.disconnect()
        }
        let invalidDirectory = directory.appendingPathComponent("invalid")
        try FileManager.default.createDirectory(at: invalidDirectory, withIntermediateDirectories: true)
        try Data("corrupt registry".utf8).write(to: invalidDirectory.appendingPathComponent("identities.json"))
        let invalidDriver = Driver(directory: invalidDirectory)
        let attemptsBefore = DisplaySimulation.attempts.count
        invalidDriver.manager.create(a)
        precondition(invalidDriver.manager.isSettled && !invalidDriver.manager.isActive)
        precondition(DisplaySimulation.attempts.count == attemptsBefore)

        // 独立关屏账本可以写，但身份和布局文件被目录占用。持续失败不得关屏，也不消耗硬件重试预算。
        let unavailable = directory.appendingPathComponent("unwritable-session")
        let unavailableMarker = unavailable.appendingPathComponent("session.json")
        try FileManager.default.createDirectory(at: unavailableMarker, withIntermediateDirectories: true)
        let gated = Driver(directory: unavailable)
        let original = CGVirtualDisplayDescriptor()
        original.vendorID = 0x41bc
        original.productID = 0x67ab
        original.serialNum = 5591
        DisplaySimulation.descriptors[1] = original
        let disablesAtStart = PhysicalDisplays.disableAttempts.count
        gated.manager.shouldDisablePhysical = { true }
        gated.manager.create(a)
        let testStarted = DisplaySimulation.time
        gated.until { DisplaySimulation.time >= testStarted + 20 }
        precondition(PhysicalDisplays.disableAttempts.count == disablesAtStart && PhysicalDisplays.hasOutput(1) && PhysicalDisplays.pending == nil,
                     "恢复身份未能写入 session.json 时仍关闭了实体屏")
        try FileManager.default.removeItem(at: unavailableMarker)
        struct SavedIdentity: Decodable { let serial: UInt32 }
        struct SavedScreen: Decodable {
            let origins: [String: CGPoint]
            let originalDisplays: [CGDirectDisplayID: SavedIdentity]
        }
        PhysicalDisplays.beforeDisable = {
            let stored = try? JSONDecoder().decode(SavedScreen.self, from: Data(contentsOf: unavailableMarker))
            precondition(stored?.originalDisplays[1]?.serial == original.serialNum && stored?.origins["1"] == CGPoint.zero,
                         "CGS 关屏入口必须已经能够从磁盘取回本次硬件及其布局")
        }
        let repairedAt = DisplaySimulation.time
        gated.until { DisplaySimulation.time >= repairedAt + 8 || PhysicalDisplays.pending == [1] && gated.manager.isSettled }
        precondition(PhysicalDisplays.pending == [1] && gated.manager.onlyVirtualDisplaysOnline && PhysicalDisplays.disableAttempts.count == disablesAtStart + 1)
        PhysicalDisplays.beforeDisable = nil
        gated.disconnect()
        DisplaySimulation.descriptors[1] = nil

        // 系统已经自动还原布局时，不提交冗余事务。
        func recoveryDriver(_ name: String, origin: [Int]) throws -> Driver {
            let path = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["1": origin]).write(to: path.appendingPathComponent("session.json"))
            return Driver(directory: path)
        }
        let unchangedDriver = try recoveryDriver("unchanged", origin: [0, 0])
        let transactionsBefore = ConfigurationSimulation.transactions.count
        DisplaySimulation.online.remove(1)
        precondition(DisplayManager.interruptedHandoff(at: unchangedDriver.directory.appendingPathComponent("session.json")) == nil,
                     "单独的旧版布局记录不能让看门狗把用户的屏当成被伴侣关闭")
        DisplaySimulation.online.insert(1)
        unchangedDriver.manager.recoverIfNeeded()
        unchangedDriver.settle()
        precondition(ConfigurationSimulation.transactions.count == transactionsBefore)
        precondition(!FileManager.default.fileExists(atPath: unchangedDriver.directory.appendingPathComponent("session.json").path))

        // 普通还原失败也要保留记录，后续成功后才能删除。
        let retryDriver = try recoveryDriver("retry", origin: [80, 40])
        let retryMarker = retryDriver.directory.appendingPathComponent("session.json")
        ConfigurationSimulation.response = .failure
        retryDriver.manager.recoverIfNeeded()
        retryDriver.until { ConfigurationSimulation.transactions.count == transactionsBefore + 1 && retryDriver.manager.isSettled }
        precondition(FileManager.default.fileExists(atPath: retryMarker.path))
        ConfigurationSimulation.response = .success
        retryDriver.until { !FileManager.default.fileExists(atPath: retryMarker.path) && retryDriver.manager.isSettled }
        precondition(CGDisplayBounds(1).origin == CGPoint(x: 80, y: 40))
        ConfigurationSimulation.origins[1] = .zero

        // 还原超时后保留记录；冷却期间不建屏，失败检查退避，查询失败不算恢复。
        let protectedDriver = try recoveryDriver("protected", origin: [80, 40])
        let protectedMarker = protectedDriver.directory.appendingPathComponent("session.json")
        let createdBeforeProtection = DisplaySimulation.creations.count
        var notifications = 0
        protectedDriver.manager.onChange = { notifications += 1 }
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        protectedDriver.manager.recoverIfNeeded()
        protectedDriver.until { protectedDriver.manager.wedged && protectedDriver.manager.isSettled }
        precondition(notifications > 0 && FileManager.default.fileExists(atPath: protectedMarker.path))
        let timeoutIndex = ConfigurationSimulation.transactions.count - 1
        protectedDriver.manager.create(a)
        protectedDriver.manager.create(b)
        protectedDriver.manager.create(c)
        precondition(DisplaySimulation.creations.count == createdBeforeProtection)
        ConfigurationSimulation.response = .cannotComplete
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 2 && protectedDriver.manager.isSettled }
        let failedCheck = ConfigurationSimulation.transactions.last!
        precondition(failedCheck.time - ConfigurationSimulation.transactions[timeoutIndex].time >= 30)
        precondition(protectedDriver.manager.wedged && DisplaySimulation.creations.count == createdBeforeProtection)
        ConfigurationSimulation.response = .success
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 3 && protectedDriver.manager.isSettled }
        let firstSuccess = ConfigurationSimulation.transactions.last!
        precondition(firstSuccess.time - failedCheck.time >= 60)
        precondition(firstSuccess.origins == [1: .zero])
        precondition(protectedDriver.manager.wedged)

        ConfigurationSimulation.queryFails = true
        protectedDriver.tick()
        protectedDriver.until { protectedDriver.manager.isSettled }
        precondition(ConfigurationSimulation.transactions.count == timeoutIndex + 3 && protectedDriver.manager.wedged)
        ConfigurationSimulation.queryFails = false
        // 暂存原点失败即使服务器可提交事务，也不能被判为健康。
        ConfigurationSimulation.configureError = .failure
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 4 && protectedDriver.manager.isSettled }
        precondition(protectedDriver.manager.wedged)
        ConfigurationSimulation.configureError = .success
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 5 && protectedDriver.manager.isSettled }
        precondition(protectedDriver.manager.wedged && FileManager.default.fileExists(atPath: protectedMarker.path))
        protectedDriver.until { !protectedDriver.manager.wedged && protectedDriver.manager.current == c && protectedDriver.manager.isSettled }
        precondition(DisplaySimulation.creations.count == createdBeforeProtection + 1)
        precondition(CGDisplayBounds(1).origin == CGPoint(x: -1120, y: 40))
        protectedDriver.disconnect()
        precondition(CGDisplayBounds(1).origin == CGPoint(x: 80, y: 40))
        ConfigurationSimulation.origins[1] = .zero

        // 超时发生在建屏/设主屏阶段时，服务确认恢复前不能释放或创建对象。
        let releasesBefore = DisplaySimulation.releases.count
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        driver.manager.create(a)
        driver.until { driver.manager.wedged && driver.manager.isSettled }
        let createdDuringTimeout = DisplaySimulation.creations.count
        driver.manager.create(b)
        precondition(DisplaySimulation.creations.count == createdDuringTimeout && DisplaySimulation.releases.count == releasesBefore)
        // 物理屏兜底失败会退避，手动恢复可以绕过等待。
        PhysicalDisplays.pending = [1]
        DisplaySimulation.online.remove(1)
        PhysicalDisplays.restoreFails = true
        let restoreCount = PhysicalDisplays.restoreAttempts.count
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.restoreAttempts.count == restoreCount + 1 && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending != nil && DisplaySimulation.releases.count == releasesBefore)
        PhysicalDisplays.restoreFails = false
        let beforeManualRetry = PhysicalDisplays.enableSubmissions.count
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.pending == nil && driver.manager.isSettled }
        precondition(PhysicalDisplays.restoreAttempts.count == restoreCount + 3
                     && PhysicalDisplays.enableSubmissions.count == beforeManualRetry + 1 && PhysicalDisplays.hasOutput(1))
        ConfigurationSimulation.response = .success
        let healthCount = ConfigurationSimulation.transactions.count
        driver.until { ConfigurationSimulation.transactions.count == healthCount + 1 && driver.manager.isSettled }
        precondition(driver.manager.wedged && DisplaySimulation.releases.count == releasesBefore)
        driver.until { !driver.manager.wedged && driver.manager.current == b && driver.manager.isSettled }
        driver.disconnect()

        // 保护状态可立即结束退出收尾，保留布局记录；已排队的检查不会在退出后继续执行。
        let exitDriver = try recoveryDriver("exit", origin: [120, 60])
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        exitDriver.manager.recoverIfNeeded()
        exitDriver.until { exitDriver.manager.wedged && exitDriver.manager.isSettled }
        let exitTransactions = ConfigurationSimulation.transactions.count
        var exited = false
        exitDriver.manager.remove { exited = true }
        precondition(exited && FileManager.default.fileExists(atPath: exitDriver.directory.appendingPathComponent("session.json").path))
        exitDriver.tick()
        precondition(ConfigurationSimulation.transactions.count == exitTransactions)
        ConfigurationSimulation.response = .success

        // 物理屏恢复阶段的原始超时码也必须进入保护状态，而不是按普通失败无限重试。
        let physicalDriver = try recoveryDriver("physical-timeout", origin: [0, 0])
        PhysicalDisplays.pending = [1]
        DisplaySimulation.online.remove(1)
        PhysicalDisplays.restoreError = CGError(rawValue: 1014)!
        physicalDriver.manager.recoverIfNeeded()
        physicalDriver.until { physicalDriver.manager.wedged && physicalDriver.manager.isSettled }
        precondition(PhysicalDisplays.pending != nil)
        PhysicalDisplays.restoreError = .success
        physicalDriver.manager.restorePhysicalNow()
        physicalDriver.until { PhysicalDisplays.pending == nil && physicalDriver.manager.isSettled }
        physicalDriver.until { !physicalDriver.manager.wedged && physicalDriver.manager.isSettled }
        precondition(!FileManager.default.fileExists(atPath: physicalDriver.directory.appendingPathComponent("session.json").path))

        // 手动恢复成功后，已有的 5 分钟退避计时不能挡住间隔 5 秒的确认检查。
        let timerDriver = try recoveryDriver("timer-priority", origin: [80, 40])
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        timerDriver.manager.recoverIfNeeded()
        timerDriver.until { timerDriver.manager.wedged && timerDriver.manager.isSettled }
        PhysicalDisplays.pending = [1]
        DisplaySimulation.online.remove(1)
        PhysicalDisplays.restoreFails = true
        let timerRestores = PhysicalDisplays.restoreAttempts.count
        timerDriver.manager.restorePhysicalNow()
        timerDriver.until { PhysicalDisplays.restoreAttempts.count >= timerRestores + 6 && timerDriver.manager.isSettled }
        PhysicalDisplays.restoreFails = false
        ConfigurationSimulation.response = .success
        let timerChecks = ConfigurationSimulation.transactions.count
        timerDriver.manager.restorePhysicalNow()
        timerDriver.until { !timerDriver.manager.wedged && timerDriver.manager.isSettled }
        let confirmationGap = ConfigurationSimulation.transactions[timerChecks + 1].time - ConfigurationSimulation.transactions[timerChecks].time
        precondition(confirmationGap >= 5 && confirmationGap < 10, "Stale backoff timer delayed health confirmation")
        ConfigurationSimulation.origins[1] = .zero

        // 真实顺序：断开、启用实体屏的事务在途、锁屏休眠、数分钟后重连并唤醒。
        let power = Driver(directory: directory)
        power.manager.shouldDisablePhysical = { true }
        power.manager.create(a)
        power.settle()
        let held = power.manager.activeDisplayID!
        var holds = 0
        power.manager.holdDisplayAwake = { seconds in
            precondition(seconds == DisplayManager.nativeReleaseWaitLimit)
            holds += 1
            return { holds -= 1 }
        }
        PhysicalDisplays.restoreError = CGError(rawValue: 1014)!
        power.manager.remove(forRemoteDisconnect: true)
        precondition(holds == 1)
        power.manager.setScreensAsleep(true)
        power.settle()
        precondition(power.manager.wedged && holds == 0 && PhysicalDisplays.pending == [1])
        let attemptsWhileAsleep = PhysicalDisplays.restoreAttempts.count
        let checksWhileAsleep = ConfigurationSimulation.transactions.count
        power.manager.create(a)
        for _ in 0..<4 { power.tick() }
        precondition(PhysicalDisplays.restoreAttempts.count == attemptsWhileAsleep && ConfigurationSimulation.transactions.count == checksWhileAsleep)
        precondition(DisplaySimulation.live == [held])
        DisplaySimulation.advance(to: DisplaySimulation.time + 600)
        PhysicalDisplays.restoreError = .success
        ConfigurationSimulation.response = .success
        DisplaySimulation.online.insert(1)
        let wokeAt = DisplaySimulation.time
        power.manager.setScreensAsleep(false)
        power.manager.setScreensAsleep(false)
        power.until { !power.manager.wedged && power.manager.onlyVirtualDisplaysOnline && power.manager.isSettled }
        let wakeChecks = ConfigurationSimulation.transactions.dropFirst(checksWhileAsleep)
        precondition(wakeChecks.count >= 2 && wakeChecks.first!.time - wokeAt < 5)
        precondition(wakeChecks.dropFirst().first!.time - wakeChecks.first!.time >= 5)
        precondition(DisplaySimulation.time - wokeAt < 30 && PhysicalDisplays.pending == [1])
        power.disconnect()

        // 即使没有 1014，睡眠时间也不能耗掉实体屏的恢复窗口。
        let ordinary = Driver(directory: directory)
        ordinary.manager.shouldDisablePhysical = { true }
        ordinary.manager.create(a)
        ordinary.settle()
        let ordinaryID = ordinary.manager.activeDisplayID!
        ordinary.manager.setScreensAsleep(true)
        ordinary.manager.remove(forRemoteDisconnect: true)
        let previousSubmissions = PhysicalDisplays.enableSubmissions.count
        DisplaySimulation.advance(to: DisplaySimulation.time + 600)
        ordinary.manager.setScreensAsleep(false)
        ordinary.until { PhysicalDisplays.enableSubmissions.count > previousSubmissions }
        precondition(DisplaySimulation.live.contains(ordinaryID), "实体屏在撤虚拟屏前必须获准恢复")
        ordinary.disconnect()

        // 相同配置复用旧虚拟屏时，唤醒后须先纠正系统选回的实体主屏，再关闭它。
        let reuse = Driver(directory: directory)
        reuse.manager.shouldDisablePhysical = { true }
        reuse.manager.create(a)
        reuse.settle()
        let reusedID = reuse.manager.activeDisplayID!
        reuse.manager.setScreensAsleep(true)
        reuse.manager.remove(forRemoteDisconnect: true)
        reuse.manager.create(a)
        DisplaySimulation.online.insert(1)
        ConfigurationSimulation.mainDisplay = 1
        ConfigurationSimulation.origins[1] = .zero
        ConfigurationSimulation.origins[reusedID] = CGPoint(x: 1200, y: 0)
        PhysicalDisplays.beforeDisable = { precondition(CGMainDisplayID() == reusedID) }
        reuse.manager.setScreensAsleep(false)
        reuse.until { reuse.manager.onlyVirtualDisplaysOnline && reuse.manager.isSettled }
        precondition(reuse.manager.activeDisplayID == reusedID)
        PhysicalDisplays.beforeDisable = nil
        reuse.disconnect()

        let asleepExit = try recoveryDriver("sleep-exit", origin: [0, 0])
        asleepExit.manager.setScreensAsleep(true)
        asleepExit.manager.recoverIfNeeded()
        var exitedAsleep = false
        asleepExit.manager.remove { exitedAsleep = true }
        precondition(exitedAsleep && FileManager.default.fileExists(atPath: asleepExit.directory.appendingPathComponent("session.json").path))
        print("PASS: display sleep pauses recovery, wake bypasses stale backoff with two checks, sleep preserves handoff and shutdown records")

        // 相同布局检查成功不代表真正切屏一定成功；反复失败时最多自动恢复两轮。
        let boundedDriver = try recoveryDriver("bounded-recovery", origin: [80, 40])
        ConfigurationSimulation.layoutChangeResponse = CGError(rawValue: 1014)!
        let boundedStart = ConfigurationSimulation.transactions.count
        boundedDriver.manager.recoverIfNeeded()
        boundedDriver.until { boundedDriver.manager.recoveryNeedsRestart && boundedDriver.manager.isSettled }
        let boundedTransactions = Array(ConfigurationSimulation.transactions.dropFirst(boundedStart))
        precondition(boundedDriver.manager.wedged && boundedTransactions.filter { $0.error.rawValue == 1014 }.count == 3)
        precondition(boundedTransactions.count == 7)
        precondition(FileManager.default.fileExists(atPath: boundedDriver.directory.appendingPathComponent("session.json").path))
        let stoppedTransactions = ConfigurationSimulation.transactions.count
        boundedDriver.manager.remove()
        boundedDriver.tick()
        precondition(ConfigurationSimulation.transactions.count == stoppedTransactions)
        ConfigurationSimulation.layoutChangeResponse = nil
        precondition(Set(DisplaySimulation.creations.map(\.serial)) == Set(VirtualDisplayIdentityPool.serials))
        precondition(Set(DisplaySimulation.creations.map(\.name)) == ["UUyc companion"])
        precondition(DisplaySimulation.releases.count == DisplaySimulation.creations.count)
        print("PASS: display lifecycle, 30 reconnect cycles, redundant layout avoidance, retained recovery records, timeout protection, health-check backoff, two consecutive successes, manual physical recovery and shutdown")
    }
}
