// 虚拟屏与物理屏的显示拓扑管理：目标状态 + 逐步收敛
// 调用方只声明「应该是什么样」（desired），执行器一次只做一步拓扑变化，每步之后等待系统稳定再做下一步。
// 原因（实测）：重新启用物理屏的热插拔事件尚未处理完时又新建虚拟屏，applySettings 失败，
//              随后 WindowServer 在 GenerateModeListForDisplay 中 abort，系统注销重启。
//      另：虚拟屏创建后约 1 秒、尚未完全上线时就释放，会让 WindowServer 显示配置卡死（所有事务 10 秒超时），
//      因此释放前必须已上线且存活 ≥ 2.5 秒；超时后暂停拓扑变化，配置服务连续响应后再恢复。
// 其他要点：虚拟屏只声明一次模式，上线时校验系统的实际选择；布局事务放 cgQueue；
//          以在线列表核实独占状态，断开时恢复主动关断或在建屏时失去输出的原屏。
import CGVirtualDisplayBridge
import ColorSync
import CoreGraphics
import Foundation

final class DisplayManager {
    static let vendorID = VirtualDisplayIdentityPool.vendorID

    // 目标状态
    private var desired: DeviceConfig?
    private var shutdownCompletion: (() -> Void)?
    /// 是否应禁用物理屏（由 Coordinator 按设置与看门狗状态决定）
    var shouldDisablePhysical: () -> Bool = { false }
    var canDisableForConnection: () -> Bool = { true }
    /// 普通断开后持续没有输出的原屏，交给协调器异步查找系统恢复入口。
    var recoverOfflineDisplays: ([CGDirectDisplayID]) -> Void = { _ in }
    /// 异步显示状态变化时刷新菜单栏
    var onChange: (() -> Void)?
    /// 用户手动恢复后，本次连接内不再禁用
    private var physicalOverride = false
    private var physicalRestoreRequested = false
    private var expectsPhysicalRecord = false
    private var disableAttempts: [CGDirectDisplayID: [Date]] = [:]
    private var nextIdentityWriteAt = Date.distantPast
    private var lastObservedExclusive = false

    // 实际状态
    private var vd: CGVirtualDisplay?
    private(set) var current: DeviceConfig?
    private var mainSet = false
    private var verifyingInitialMode = false
    /// WindowServer 会在旧屏真正离线或物理屏关闭后，再次套用已保存的模式。
    private struct TopologyModeCheck {
        let expectedOffline: Set<CGDirectDisplayID>
        let deadline: Date
        var matchedSince: Date?
        var attemptedCorrection = false
    }
    private var modeCheck: TopologyModeCheck?
    /// 换设备时的旧屏，等新屏成为主屏后释放
    private var retiring: [CGVirtualDisplay] = []
    private var retiringConfig: DeviceConfig?
    /// 配置失败的虚拟屏，稳定后再释放（立即释放曾触发 WindowServer 崩溃）
    private var broken: [CGVirtualDisplay] = []
    /// 同一配置创建失败后不再重试，直到目标变化
    private var failedCfg: DeviceConfig?
    /// 建屏前各物理屏的原点，用于还原
    private var savedOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private struct OriginalDisplay: Codable {
        let origin: CGPoint
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let displayUUID: UUID?

        private static func uuid(for id: CGDirectDisplayID) -> UUID? {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
            return UUID(uuidString: CFUUIDCreateString(nil, uuid) as String)
        }

        init(_ id: CGDirectDisplayID, origin: CGPoint? = nil) {
            self.origin = origin ?? CGDisplayBounds(id).origin
            vendor = CGDisplayVendorNumber(id)
            model = CGDisplayModelNumber(id)
            serial = CGDisplaySerialNumber(id)
            displayUUID = Self.uuid(for: id)
        }

        private func sameSerial(as other: OriginalDisplay) -> Bool {
            serial != 0 && serial != .max && serial == other.serial && vendor == other.vendor && model == other.model
        }

        func repeatedSerial(in originals: [CGDirectDisplayID: OriginalDisplay], connected: Set<CGDirectDisplayID>) -> Bool {
            guard serial != 0, serial != .max else { return false }
            if originals.values.filter({ sameSerial(as: $0) }).count > 1 { return true }
            return connected.filter { CGDisplayVendorNumber($0) == vendor && CGDisplayModelNumber($0) == model && CGDisplaySerialNumber($0) == serial }.count > 1
        }

        func matchesHardware(_ id: CGDirectDisplayID, requireUUID: Bool = false) -> Bool {
            guard vendor != 0, vendor != .max, model != 0, model != .max,
                  vendor == CGDisplayVendorNumber(id), model == CGDisplayModelNumber(id) else { return false }
            let candidateSerial = CGDisplaySerialNumber(id)
            if serial != 0, serial != .max, candidateSerial != 0, candidateSerial != .max {
                if serial != candidateSerial { return false }
                if !requireUUID { return true }
            }
            return displayUUID.map { $0 == Self.uuid(for: id) } == true
        }

        func hasBeenReplaced(at id: CGDirectDisplayID, sharedSerial: Bool = false) -> Bool {
            // 离线 ID、伴侣屏和系统占位屏都不能证明原屏已被另一台真实设备替代。
            guard VirtualDisplayIdentityPool.isPhysicalCandidate(id) else { return false }
            let otherVendor = CGDisplayVendorNumber(id), otherModel = CGDisplayModelNumber(id)
            guard otherVendor != 0, otherModel != 0 else { return false }
            func differs(_ before: UInt32, _ after: UInt32) -> Bool {
                before != 0 && before != .max && after != 0 && after != .max && before != after
            }
            let otherSerial = CGDisplaySerialNumber(id)
            if differs(vendor, otherVendor) || differs(model, otherModel) || differs(serial, otherSerial) { return true }
            if !sharedSerial, serial != 0, serial != .max, serial == otherSerial { return false }
            if let displayUUID, let currentUUID = Self.uuid(for: id) { return displayUUID != currentUUID }
            return false
        }

        var identifiable: Bool {
            vendor != 0 && vendor != .max && model != 0 && model != .max
                && (serial != 0 && serial != .max || displayUUID != nil)
        }
    }
    /// 只观察第一次建屏至主屏核实之间的输出；稍后的普通拔线不建立恢复责任。
    private var beforeFirstVirtual: [CGDirectDisplayID: OriginalDisplay]?
    private var displacedOriginals: [CGDirectDisplayID: OriginalDisplay] = [:]
    private var originalDisplays: [CGDirectDisplayID: OriginalDisplay] = [:]
    /// 首块虚拟屏前完整的已登记硬件；可区分原本关着的屏与远程中才接入、却从未上线的线缆。
    private var registeredBeforeExclusive: [CGDirectDisplayID: OriginalDisplay]?
    private var newlyAttachedOffline = Set<CGDirectDisplayID>()
    /// 已开始交接的原屏；撤掉虚拟屏前的一次启用不代表最终交接完成。
    private var managedPhysical = Set<CGDirectDisplayID>()
    private var handoffVirtuals = Set<CGDirectDisplayID>()
    private var outputSince: [CGDirectDisplayID: Date] = [:]
    /// 系统接受布局事务后可能继续使用同一原点；只对真正的新位移再次提交。
    private var submittedFromOrigin: [CGDirectDisplayID: CGPoint] = [:]
    private var sessionOwner = UUID()

    private struct SessionRecord: Codable {
        let owner: UUID?
        var origins: [String: CGPoint]
        var managedPhysical: Set<CGDirectDisplayID>
        var virtualDisplays: Set<CGDirectDisplayID>
        var displacedOriginals: [CGDirectDisplayID: OriginalDisplay]?
        var originalDisplays: [CGDirectDisplayID: OriginalDisplay]?
        var newlyAttachedOffline: Set<CGDirectDisplayID>?
        struct RecoveryMigration: Codable {
            let before: Set<CGDirectDisplayID>
            let after: Set<CGDirectDisplayID>
        }
        var migration: RecoveryMigration?

        var identities: [CGDirectDisplayID: OriginalDisplay] {
            (originalDisplays ?? [:]).merging(displacedOriginals ?? [:]) { original, _ in original }
        }

        mutating func discardUnpluggedAttachments(registered: Set<CGDirectDisplayID>) -> Bool {
            let unplugged = (newlyAttachedOffline ?? []).subtracting(managedPhysical).subtracting(registered)
            for id in unplugged {
                newlyAttachedOffline?.remove(id)
                displacedOriginals?[id] = nil
                originalDisplays?[id] = nil
            }
            return !unplugged.isEmpty
        }

        var handoffDisplays: Set<CGDirectDisplayID> {
            managedPhysical.union((displacedOriginals ?? [:]).keys)
        }

        static func read(at url: URL) -> Self? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            let decoder = JSONDecoder()
            if let record = try? decoder.decode(Self.self, from: data) { return record }
            // 旧版只保存 ID 到原点的字典；它不能证明伴侣曾关闭这些屏。
            guard let coordinates = try? decoder.decode([String: [Double]].self, from: data) else { return nil }
            let origins = coordinates.compactMapValues { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
            return Self(owner: nil, origins: origins, managedPhysical: [], virtualDisplays: [])
        }

        func save(at url: URL) throws {
            if origins.isEmpty && handoffDisplays.isEmpty && migration == nil {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            } else {
                try JSONEncoder().encode(self).write(to: url, options: .atomic)
            }
        }
    }

    // 执行器
    private var busy = false
    private(set) var screensAsleep = false
    private(set) var powerGeneration = 0
    private var needsWakeReadback = false
    // 只在真实断开且有原屏交接时暂缓自动熄屏，系统端也有截止时间。
    var holdDisplayAwake: (TimeInterval) -> (() -> Void)? = { _ in nil }
    private var endDisplayHold: (() -> Void)?

    private func releaseDisplayHold() {
        endDisplayHold?()
        endDisplayHold = nil
    }

    func setScreensAsleep(_ asleep: Bool) {
        guard screensAsleep != asleep else { return }
        screensAsleep = asleep
        powerGeneration += 1
        if asleep {
            healthCheckSuccesses = 0
            releaseDisplayHold()
        } else {
            needsWakeReadback = true
        }
        Log.info(asleep ? "显示器休眠，保留当前屏幕恢复记录" : "显示器已唤醒，重新核实屏幕状态")
        kick()
    }

    /// 启动时先把残留状态恢复干净，期间忽略目标设备
    private var recovering = false
    private var waitingForRecoveryRecord = false
    private var waitOnlineTries = 0
    private var bornAt: [CGDirectDisplayID: Date] = [:]
    private var displaySerials: [CGDirectDisplayID: UInt32] = [:]
    private var identities: VirtualDisplayIdentityPool?
    private var waitingForSlot = false
    private var releaseWaitStart: Date?
    private struct NativeHandoff {
        let disconnectedAt: Date
        var interacting = Set<CGDirectDisplayID>()
        var latestDeadline: Date?
        var nextInteractionDeadline: Date?
    }
    private var nativeHandoff: NativeHandoff?
    private var shutdownFinished = false
    private var layoutRestoreRetryAt = Date.distantPast
    /// WindowServer 显示配置无响应（事务超时）：停止建屏/删屏/改布局
    private(set) var wedged = false
    private var retryAt: Date?
    private var retryGeneration = 0
    private var automaticRecoveryAttempts = 0
    private(set) var recoveryNeedsRestart = false
    private var nextHealthCheckAt = Date.distantPast
    private var nextPhysicalRestoreAt = Date.distantPast
    private var physicalRestoreStartedAt: Date?
    private var healthCheckDelay: TimeInterval = 30
    private var healthCheckSuccesses = 0
    static let minLifetime: TimeInterval = 2.5
    static let releaseWaitLimit: TimeInterval = 8
    static let nativeReleaseWaitLimit: TimeInterval = 18
    private let cgQueue = DispatchQueue(label: "uudisplay.display-config")
    typealias Scheduler = (TimeInterval, @escaping () -> Void) -> Void
    private let identityURL: URL
    private let markerURL: URL
    private let now: () -> Date
    private let schedule: Scheduler
    private let onlineDisplayIDs: () -> [CGDirectDisplayID]?

    init(identityURL: URL = ConfigStore.dir.appendingPathComponent("display-identities.json"),
         markerURL: URL = ConfigStore.dir.appendingPathComponent("session.json"),
         now: @escaping () -> Date = Date.init,
         schedule: @escaping Scheduler = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         },
         onlineDisplayIDs: @escaping () -> [CGDirectDisplayID]? = DisplayManager.checkedOnlineDisplays) {
        self.identityURL = identityURL
        self.markerURL = markerURL
        self.now = now
        self.schedule = schedule
        self.onlineDisplayIDs = onlineDisplayIDs
    }

    var isActive: Bool { vd != nil }
    var modeMatchesConfiguration: Bool {
        guard mainSet, retiring.isEmpty, modeCheck == nil, let id = activeDisplayID, let current else { return false }
        return VirtualDesktopMode.matches(id, current)
    }
    var activeDisplayID: CGDirectDisplayID? { vd?.displayID }
    var canRetainForReconnect: Bool {
        guard !busy, !wedged, !recovering, modeCheck == nil, mainSet, let id = vd?.displayID,
              retiring.isEmpty, broken.isEmpty, DisplayManager.same(current, desired) else { return false }
        return onlineDisplayIDs()?.contains(id) == true
    }
    var isSettled: Bool { !busy }
    /// 原有布局、虚拟屏和恢复记录全部交还之后，本地显示策略才可开始。
    var localHandoffFinished: Bool {
        !busy && !recovering && !wedged && !waitingForRecoveryRecord && desired == nil && vd == nil
            && retiring.isEmpty && broken.isEmpty && identities?.hasPendingRemoval != true
            && managedPhysical.isEmpty && displacedOriginals.isEmpty && savedOrigins.isEmpty && !physicalOff
            && !FileManager.default.fileExists(atPath: markerURL.path)
    }

    func submitLocalDisplayChange(allowed: @escaping () -> Bool, work: @escaping () -> Bool,
                                  done: @escaping (Bool) -> Void) {
        cgQueue.async {
            let result = DispatchQueue.main.sync(execute: allowed) && work()
            DispatchQueue.main.async { done(result) }
        }
    }
    var physicalOff: Bool { PhysicalDisplays.pending != nil }
    var hasManagedDisplaysToRestore: Bool {
        if physicalOff { return true }
        let candidates = managedPhysical.union(displacedOriginals.keys)
        guard !candidates.isEmpty else { return false }
        let targets = candidates.subtracting(Self.reassigned(in: originalDisplays, connected: PhysicalDisplays.connectedDisplayIDs() ?? []))
        guard !targets.isEmpty, let outputs = PhysicalDisplays.outputs(among: targets) else { return false }
        return outputs != targets
    }
    var onlyVirtualDisplaysOnline: Bool {
        guard let id = activeDisplayID, let ids = onlineDisplayIDs() else { return false }
        return ids == [id] && PhysicalDisplays.canPresent(id)
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        checkedOnlineDisplays() ?? []
    }

    private static func checkedOnlineDisplays() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let capacity = count
        guard CGGetOnlineDisplayList(capacity, &ids, &count) == .success, count <= capacity else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    private static func same(_ a: DeviceConfig?, _ b: DeviceConfig?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.width == b.width && a.height == b.height && a.hiDPI == b.hiDPI
    }

    func matches(_ cfg: DeviceConfig) -> Bool { vd != nil && Self.same(current, cfg) && Self.same(desired, cfg) }

    // MARK: - 对外接口：只改目标状态

    func create(_ cfg: DeviceConfig) {
        releaseDisplayHold()
        shutdownFinished = false
        nativeHandoff = nil
        if desired == nil {
            releaseWaitStart = nil
            physicalRestoreRequested = false
            outputSince.removeAll()
            submittedFromOrigin.removeAll()
            if !recovering {
                physicalRestoreStartedAt = nil
                sessionOwner = UUID()
                if !managedPhysical.isEmpty { writeMarker() }
            }
        }
        if !DisplayManager.same(desired, cfg) {
            failedCfg = nil
            modeCheck = nil
        }
        desired = cfg
        if Self.same(current, cfg) { current = cfg }
        kick()
    }

    func remove(endingSession: Bool = true, forRemoteDisconnect: Bool = false, completion: (() -> Void)? = nil) {
        if waitingForRecoveryRecord, let completion {
            desired = nil
            shutdownFinished = true
            completion()
            return
        }
        if desired != nil {
            if forRemoteDisconnect, !screensAsleep, !wedged, vd != nil, hasManagedDisplaysToRestore, endDisplayHold == nil {
                endDisplayHold = holdDisplayAwake(Self.nativeReleaseWaitLimit)
            }
            if (mainSet || vd.map { PhysicalDisplays.canPresent($0.displayID) } == true), !physicalOverride, shouldDisablePhysical() {
                observeOfflineAttachments()
            }
            registeredBeforeExclusive = nil
            let time = now()
            releaseWaitStart = time
            nativeHandoff = vd != nil && !recovering ? NativeHandoff(disconnectedAt: time) : nil
            physicalRestoreStartedAt = nil
        }
        if !endingSession || completion != nil { nativeHandoff = nil }
        desired = nil
        modeCheck = nil
        failedCfg = nil
        if endingSession { physicalOverride = false }
        expectsPhysicalRecord = false
        disableAttempts.removeAll()
        nextIdentityWriteAt = .distantPast
        nextPhysicalRestoreAt = .distantPast
        if let completion { shutdownCompletion = completion }
        kick()
    }

    func disablePhysicalIfNeeded() {
        physicalOverride = false
        physicalRestoreRequested = false
        if !screensAsleep, registeredBeforeExclusive == nil, vd != nil { registeredBeforeExclusive = captureRegisteredDisplays() }
        expectsPhysicalRecord = false
        disableAttempts.removeAll()
        kick()
    }

    /// 快捷键 / 菜单 / 关闭开关：立即恢复物理屏，虚拟屏保留
    func restorePhysicalNow(override: Bool = true) {
        modeCheck = nil
        if mainSet, !physicalOverride { observeOfflineAttachments() }
        registeredBeforeExclusive = nil
        nativeHandoff = nil
        if override { physicalOverride = true }
        physicalRestoreRequested = true
        expectsPhysicalRecord = false
        physicalRestoreStartedAt = nil
        nextPhysicalRestoreAt = .distantPast
        kick()
    }

    /// 协调器确认本次断开的系统遮罩与原屏匹配，且已开始本地操作时调用。
    func nativeRecoveryStarted(for id: CGDirectDisplayID) {
        let time = now()
        let pending = Set(PhysicalDisplays.pending ?? [])
        guard let deadline = physicalReleaseDeadline(pending: pending), time < deadline,
              var handoff = nativeHandoff, desired == nil, vd != nil, !recovering, !wedged,
              shutdownCompletion == nil, managedPhysical.contains(id), pending.contains(id),
              Self.isExpectedRecoveryTarget(id, sessionURL: markerURL), !PhysicalDisplays.hasOutput(id),
              handoff.interacting.insert(id).inserted else { return }
        let extra = Self.nativeReleaseWaitLimit - Self.releaseWaitLimit
        if let previous = handoff.latestDeadline {
            handoff.latestDeadline = max(previous, time.addingTimeInterval(extra))
        } else { handoff.latestDeadline = handoff.disconnectedAt.addingTimeInterval(Self.nativeReleaseWaitLimit) }
        handoff.nextInteractionDeadline = nil
        nativeHandoff = handoff
        Log.info("实体屏 #\(id) 已开始系统内容选择，等待桌面输出")
    }

    /// 启动时：读回上次未收尾的布局记录；残留的物理屏禁用记录由执行器按「目标=无」自动恢复
    func recoverIfNeeded() {
        if screensAsleep {
            waitingForRecoveryRecord = true
            return
        }
        var current: SessionRecord?
        guard Self.currentSession(at: markerURL, waitForLock: true, record: &current) == .success else {
            // 不把待迁移的旧账本解释成目前的硬件。启动恢复完成前保留新连接的目标。
            if !waitingForRecoveryRecord { Log.info("恢复记录暂不可用，等下次核实后再调整显示器") }
            waitingForRecoveryRecord = true
            recovering = true
            busy = true
            schedule(1) { [weak self] in
                guard let self, !self.shutdownFinished else { return }
                self.busy = false
                self.recoverIfNeeded()
            }
            return
        }
        waitingForRecoveryRecord = false
        if let record = current {
            for (key, origin) in record.origins {
                if let id = CGDirectDisplayID(key) { savedOrigins[id] = origin }
            }
            managedPhysical = record.managedPhysical
            displacedOriginals = record.displacedOriginals ?? [:]
            originalDisplays = record.identities
            newlyAttachedOffline = record.newlyAttachedOffline ?? []
            handoffVirtuals = record.virtualDisplays
            if !record.handoffDisplays.isEmpty { writeMarker() }
        }
        if !savedOrigins.isEmpty || !managedPhysical.isEmpty || !displacedOriginals.isEmpty || physicalOff {
            Log.info("发现上次异常退出的残留状态，先恢复物理屏与显示器布局")
            recovering = true
        }
        kick()
    }

    struct InterruptedHandoff {
        let owner: UUID
        let missing: Set<CGDirectDisplayID>
        fileprivate let outputAfterRemoval: Set<CGDirectDisplayID>
    }

    /// ID 可被 WindowServer 重新分配。当前连接中，只有序列号或显示 UUID 能唯一确认原硬件时才迁移。
    private static func rebinding(for originals: [CGDirectDisplayID: OriginalDisplay], connected: Set<CGDirectDisplayID>) -> [CGDirectDisplayID: CGDirectDisplayID]? {
        let physical = connected.filter(VirtualDisplayIdentityPool.isPhysicalCandidate)
        let shared = Set(originals.compactMap { id, original in original.repeatedSerial(in: originals, connected: physical) ? id : nil })
        var remapping: [CGDirectDisplayID: CGDirectDisplayID] = [:]
        for (old, original) in originals {
            if physical.contains(old), !original.hasBeenReplaced(at: old, sharedSerial: shared.contains(old)) { continue }
            let matches = physical.filter { original.matchesHardware($0, requireUUID: shared.contains(old)) }
            guard matches.count == 1, let new = matches.first, old != new,
                  originals.filter({ $0.value.matchesHardware(new, requireUUID: shared.contains($0.key)) }).count == 1 else { continue }
            remapping[old] = new
        }
        return remapping.isEmpty ? nil : remapping
    }

    private static func remapped<Value>(_ entries: [CGDirectDisplayID: Value], using changes: [CGDirectDisplayID: CGDirectDisplayID]) -> [CGDirectDisplayID: Value] {
        var result = entries.filter { changes[$0.key] == nil }
        for (old, new) in changes { if let value = entries[old] { result[new] = value } }
        return result
    }

    static func isExpectedRecoveryTarget(_ id: CGDirectDisplayID, sessionURL: URL = ConfigStore.dir.appendingPathComponent("session.json")) -> Bool {
        guard let record = SessionRecord.read(at: sessionURL) else {
            if FileManager.default.fileExists(atPath: sessionURL.path) { return false }
            return PhysicalDisplays.pending?.contains(id) == true
        }
        guard record.migration == nil else { return false }
        guard let original = record.identities[id] else { return PhysicalDisplays.pending?.contains(id) == true }
        let shared = original.repeatedSerial(in: record.identities, connected: PhysicalDisplays.connectedDisplayIDs() ?? [])
        return !original.hasBeenReplaced(at: id, sharedSerial: shared) && (record.handoffDisplays.contains(id) || PhysicalDisplays.pending?.contains(id) == true)
    }

    static func recoveryHardwareMatches(_ id: CGDirectDisplayID) -> (CGDirectDisplayID) -> Bool {
        let original = OriginalDisplay(id)
        let shared = original.repeatedSerial(in: [:], connected: PhysicalDisplays.connectedDisplayIDs() ?? [])
        return { original.matchesHardware($0, requireUUID: shared) }
    }

    private static func reassigned(in originals: [CGDirectDisplayID: OriginalDisplay], connected: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID> {
        Set(originals.compactMap { id, original in
            let shared = original.repeatedSerial(in: originals, connected: connected)
            return original.hasBeenReplaced(at: id, sharedSerial: shared) ? id : nil
        })
    }

    private static func currentSession(at url: URL, waitForLock: Bool, record: inout SessionRecord?) -> CGError {
        PhysicalDisplays.withRecordLock(at: url, wait: waitForLock) {
            guard var session = SessionRecord.read(at: url) else { return FileManager.default.fileExists(atPath: url.path) ? .failure : .success }
            func finishMigration() -> CGError {
                guard let migration = session.migration else { return .success }
                let error = PhysicalDisplays.applyRecoveryMigration(from: migration.before, to: migration.after, waitForLock: waitForLock)
                guard error == .success else { return error }
                session.migration = nil
                do { try session.save(at: url); return .success } catch { return .failure }
            }
            let previous = finishMigration()
            guard previous == .success else { return previous }
            if !session.identities.isEmpty, let connected = PhysicalDisplays.connectedDisplayIDs(),
               let changes = rebinding(for: session.identities, connected: connected) {
                let scope = Set(changes.keys).union(changes.values)
                let before = Set(PhysicalDisplays.pending ?? []).intersection(scope)
                let after = Set(before.map { changes[$0] ?? $0 })
                let origins = Dictionary(uniqueKeysWithValues: session.origins.compactMap { key, value in CGDirectDisplayID(key).map { ($0, value) } })
                session.origins = Dictionary(uniqueKeysWithValues: remapped(origins, using: changes).map { (String($0.key), $0.value) })
                session.managedPhysical = Set(session.managedPhysical.map { changes[$0] ?? $0 })
                session.originalDisplays = remapped(session.originalDisplays ?? [:], using: changes)
                session.displacedOriginals = remapped(session.displacedOriginals ?? [:], using: changes)
                if let attached = session.newlyAttachedOffline { session.newlyAttachedOffline = Set(attached.map { changes[$0] ?? $0 }) }
                if before != after { session.migration = .init(before: before, after: after) }
                do { try session.save(at: url) } catch { return .failure }
                let applied = finishMigration()
                guard applied == .success else { return applied }
            }
            if session.newlyAttachedOffline?.isEmpty == false, let registered = PhysicalDisplays.registeredDisplayIDs(),
               session.discardUnpluggedAttachments(registered: registered) {
                do { try session.save(at: url) } catch { return .failure }
            }
            record = session
            return .success
        }
    }

    /// 主进程和看门狗共用。恢复账本可能早于当前硬件重用该 ID，因此在执行启用前再次核对。
    @discardableResult
    static func restorePhysical(reason: String, sessionURL: URL, waitForLock: Bool = true) -> CGError {
        var current: SessionRecord?
        let read = currentSession(at: sessionURL, waitForLock: waitForLock, record: &current)
        guard read == .success else { return read }
        if let record = current {
            let originals = record.identities
            let replaced = reassigned(in: originals, connected: PhysicalDisplays.connectedDisplayIDs() ?? [])
            if !replaced.isEmpty {
                let error = PhysicalDisplays.discardRecovery(replaced, waitForLock: waitForLock)
                guard error == .success else { return error }
            }
        }
        return PhysicalDisplays.restore(reason: reason, waitForLock: waitForLock)
    }

    /// 独立看门狗仅在主进程失联时接手。单独的布局基线不能触发恢复。
    static func interruptedHandoff(at url: URL) -> InterruptedHandoff? {
        var current: SessionRecord?
        guard currentSession(at: url, waitForLock: false, record: &current) == .success,
              let record = current, let owner = record.owner, !record.handoffDisplays.isEmpty,
              let onlineIDs = checkedOnlineDisplays() else { return nil }
        let online = Set(onlineIDs)
        let connected = PhysicalDisplays.connectedDisplayIDs() ?? online
        let originals = record.handoffDisplays.subtracting(reassigned(in: record.identities, connected: connected))
        guard !originals.isEmpty, let output = PhysicalDisplays.outputs(among: originals) else { return nil }
        let hasVirtual = record.virtualDisplays.contains { online.contains($0) && VirtualDisplayIdentityPool.isCompanionDisplay($0) }
        return InterruptedHandoff(owner: owner, missing: originals.subtracting(output), outputAfterRemoval: hasVirtual ? [] : output)
    }

    static func retainInterruptedHandoff(_ sample: InterruptedHandoff, at url: URL) -> Bool {
        guard !sample.missing.isEmpty else { return false }
        return PhysicalDisplays.withRecordLock(at: url, wait: false) {
            guard let record = SessionRecord.read(at: url), record.owner == sample.owner else { return .failure }
            let missing = sample.missing.intersection(record.handoffDisplays).subtracting(reassigned(in: record.identities, connected: PhysicalDisplays.connectedDisplayIDs() ?? []))
            guard !missing.isEmpty else { return .failure }
            return PhysicalDisplays.retainForRecovery(missing.sorted(), waitForLock: false)
        } == .success
    }

    /// 主进程已经退出且连续两次轮询确认后停止看护这些屏。布局留待下次启动还原。
    static func finishInterruptedHandoff(_ sample: InterruptedHandoff, after previous: InterruptedHandoff?, at url: URL) {
        guard let previous, previous.owner == sample.owner else { return }
        let stable = previous.outputAfterRemoval.intersection(sample.outputAfterRemoval)
        guard !stable.isEmpty else { return }
        _ = PhysicalDisplays.withRecordLock(at: url, wait: false) {
            guard var record = SessionRecord.read(at: url), record.owner == sample.owner else { return .success }
            record.managedPhysical.subtract(stable)
            for id in stable { record.displacedOriginals?[id] = nil }
            if record.handoffDisplays.isEmpty { record.virtualDisplays.removeAll() }
            do { try record.save(at: url); return .success } catch { return .failure }
        }
    }

    // MARK: - 执行器

    private func kick() {
        guard !busy else { return }
        step()
    }

    /// 完成一步后等待 settle 秒再评估下一步
    private func finish(settle: TimeInterval) {
        schedule(settle) { [weak self] in
            guard let self else { return }
            self.busy = false
            self.step()
            self.onChange?()
        }
    }

    /// 在 cgQueue 执行配置事务，回到主线程后进入稳定等待；事务超时则进入保护状态
    private func runCG(settle: TimeInterval, after: ((CGError) -> Void)? = nil, _ work: @escaping () -> CGError) {
        busy = true
        let generation = powerGeneration
        cgQueue.async {
            let err = work()
            DispatchQueue.main.async {
                if err == .cannotComplete || err.rawValue == 1014 {
                    self.enterWedged(err, currentPower: generation == self.powerGeneration)
                }
                if generation == self.powerGeneration { after?(err) }
                self.finish(settle: settle)
            }
        }
    }

    private func enterWedged(_ err: CGError, currentPower: Bool) {
        guard !wedged else { return }
        wedged = true
        releaseDisplayHold()
        nativeHandoff = nil
        modeCheck = nil
        healthCheckDelay = 30
        healthCheckSuccesses = 0
        nextHealthCheckAt = now().addingTimeInterval(healthCheckDelay)
        nextPhysicalRestoreAt = .distantPast
        recoveryNeedsRestart = currentPower && automaticRecoveryAttempts >= 2
        Log.info("⛔️ 显示配置超时（CGError=\(err.rawValue)），暂停屏幕调整；稍后检查系统是否恢复")
        if recoveryNeedsRestart {
            Log.info("自动恢复后屏幕调整再次超时，停止继续自动恢复；请退出并重新打开应用，持续失败时再注销或重启 Mac")
        }
        onChange?()
    }

    /// 长时间等待不占用 busy，手动恢复物理屏和退出仍可立即处理。
    private func scheduleRetry(at date: Date) {
        // 新目标需要更早检查时替换原计时，旧回调通过代次失效。
        if let retryAt, retryAt <= date { return }
        retryAt = date
        retryGeneration += 1
        let generation = retryGeneration
        schedule(max(0, date.timeIntervalSince(now()))) { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            self.retryAt = nil
            self.kick()
        }
    }

    private func stepProtected() {
        if physicalOff, now() >= nextPhysicalRestoreAt {
            return runCG(settle: 1.5, after: { [weak self] error in
                guard let self else { return }
                self.expectsPhysicalRecord = false
                if error == .success {
                    self.nextPhysicalRestoreAt = self.now().addingTimeInterval(self.healthCheckDelay)
                } else {
                    self.healthCheckSuccesses = 0
                    self.nextPhysicalRestoreAt = self.now().addingTimeInterval(self.healthCheckDelay)
                    self.healthCheckDelay = min(self.healthCheckDelay * 2, 300)
                }
            }) { Self.restorePhysical(reason: "保护状态", sessionURL: self.markerURL) }
        }
        if physicalOff { scheduleRetry(at: nextPhysicalRestoreAt) }
        if let done = shutdownCompletion {
            shutdownCompletion = nil
            shutdownFinished = true
            done()
            return
        }
        guard !recoveryNeedsRestart else { return }
        guard now() >= nextHealthCheckAt else {
            return scheduleRetry(at: nextHealthCheckAt)
        }
        return runCG(settle: 1.5, after: { [weak self] error in
            guard let self else { return }
            if error == .success {
                self.healthCheckSuccesses += 1
                if self.healthCheckSuccesses >= 2 {
                    self.automaticRecoveryAttempts += 1
                    self.wedged = false
                    self.recovering = true
                    self.nextPhysicalRestoreAt = .distantPast
                    self.failedCfg = nil
                    Log.info("✅ 显示配置服务连续两次响应，先恢复残留布局，再应用当前连接配置")
                    self.onChange?()
                } else {
                    self.nextHealthCheckAt = self.now().addingTimeInterval(5)
                }
            } else {
                self.healthCheckSuccesses = 0
                self.healthCheckDelay = min(self.healthCheckDelay * 2, 300)
                self.nextHealthCheckAt = self.now().addingTimeInterval(self.healthCheckDelay)
                Log.info("显示配置服务尚未恢复（CGError=\(error.rawValue)），\(Int(self.healthCheckDelay)) 秒后再检查；持续无响应可注销或重启 Mac")
            }
        }) { DisplayManager.checkConfigurationResponse() }
    }

    /// 保证最短存活时间。普通交接等 8 秒，只有本次已开始系统操作的原屏可以使用更长的固定截止时间。
    private func readyToRelease(_ displays: [CGVirtualDisplay], online: Set<CGDirectDisplayID>, waitingForPhysical: Bool = false, deadline: Date? = nil) -> Bool {
        let time = now()
        let mature = displays.allSatisfy { time.timeIntervalSince(bornAt[$0.displayID] ?? .distantPast) >= Self.minLifetime }
        if mature, !waitingForPhysical, displays.allSatisfy({ online.contains($0.displayID) }) {
            releaseWaitStart = nil
            return true
        }
        let start = releaseWaitStart ?? time
        releaseWaitStart = start
        guard mature, time >= (deadline ?? start.addingTimeInterval(Self.releaseWaitLimit)) else { return false }
        if waitingForPhysical { Log.info("等待实体屏恢复桌面输出超时，继续撤销虚拟屏") }
        releaseWaitStart = nil
        return true
    }

    private func rejectCurrentDisplay() {
        verifyingInitialMode = false
        failedCfg = current
        if let failed = vd { broken.append(failed) }
        vd = retiring.popLast()
        if vd == nil { beforeFirstVirtual = nil }
        current = retiringConfig
        retiringConfig = nil
        mainSet = false
        if let id = vd?.displayID, let current {
            mainSet = CGMainDisplayID() == id && VirtualDesktopMode.matches(id, current)
        }
        if !mainSet && physicalOff {
            // 退回的旧屏无法确认仍为可用主屏，先恢复实体输出，再回收失败对象。
            physicalOverride = true
            expectsPhysicalRecord = false
        }
        waitOnlineTries = 0
    }

    private func capturePhysicalOutputs() -> [CGDirectDisplayID: OriginalDisplay] {
        guard let ids = onlineDisplayIDs() else { return [:] }
        let physical = Set(ids.filter(VirtualDisplayIdentityPool.isPhysicalCandidate))
        guard let output = PhysicalDisplays.outputs(among: physical) else { return [:] }
        return Dictionary(uniqueKeysWithValues: output.map { ($0, OriginalDisplay($0)) })
    }

    private func captureRegisteredDisplays() -> [CGDirectDisplayID: OriginalDisplay]? {
        guard let ids = PhysicalDisplays.registeredDisplayIDs() else { return nil }
        // 只有同时符合无显示设备的硬件、传输和模式特征，才将原本空着的端口排除。其余未知 ID 仍视为早已登记。
        let occupied = ids.filter { !PhysicalDisplays.isVacantExternalPort($0) }
        return Dictionary(uniqueKeysWithValues: occupied.map { ($0, OriginalDisplay($0)) })
    }

    private func observeOfflineAttachments() {
        guard !screensAsleep, let baseline = registeredBeforeExclusive, let registered = PhysicalDisplays.registeredDisplayIDs(),
              let online = onlineDisplayIDs() else { return }
        let physical = registered.filter(VirtualDisplayIdentityPool.isPhysicalCandidate)
        let lost = newlyAttachedOffline.subtracting(physical).subtracting(managedPhysical).filter { id in
            guard let original = originalDisplays[id] else { return true }
            let shared = original.repeatedSerial(in: originalDisplays, connected: physical)
            return !physical.contains { original.matchesHardware($0, requireUUID: shared) }
        }
        var changed = !lost.isEmpty
        for id in lost {
            newlyAttachedOffline.remove(id)
            displacedOriginals[id] = nil
            originalDisplays[id] = nil
        }
        let candidates = physical.subtracting(online).subtracting(managedPhysical).subtracting(displacedOriginals.keys)
        for id in candidates {
            if let previous = baseline[id], !previous.hasBeenReplaced(at: id, sharedSerial: previous.repeatedSerial(in: baseline, connected: physical)) { continue }
            guard PhysicalDisplays.isExternalWiredDisplay(id), !baseline.values.contains(where: {
                $0.matchesHardware(id, requireUUID: $0.repeatedSerial(in: baseline, connected: physical))
            }) else { continue }
            if originalDisplays.values.contains(where: { $0.matchesHardware(id, requireUUID: $0.repeatedSerial(in: originalDisplays, connected: physical)) }) { continue }
            let original = OriginalDisplay(id)
            let shared = original.repeatedSerial(in: baseline, connected: physical)
            guard original.identifiable, physical.filter({ original.matchesHardware($0, requireUUID: shared) }).count == 1 else { continue }
            newlyAttachedOffline.insert(id)
            displacedOriginals[id] = original
            originalDisplays[id] = original
            handoffVirtuals.formUnion(displaySerials.keys)
            changed = true
            Log.info("独占期间新接的有线显示器 #\(id) 已登记但没有输出，等待断开时恢复")
        }
        if changed { writeMarker() }
    }

    private func finishStartupObservation(online: Set<CGDirectDisplayID>) {
        guard let before = beforeFirstVirtual else { return }
        beforeFirstVirtual = nil
        let output = PhysicalDisplays.outputs(among: Set(before.keys))
        for (id, original) in before {
            if original.hasBeenReplaced(at: id) { savedOrigins[id] = nil; continue }
            guard !(output?.contains(id) ?? online.contains(id)) else { continue }
            displacedOriginals[id] = original
            originalDisplays[id] = original
            Log.info("建屏前实体屏 #\(id) 正在输出，创建虚拟主屏后失去输出，等待断开时恢复")
        }
        if !displacedOriginals.isEmpty {
            handoffVirtuals.formUnion(displaySerials.keys)
        }
        if !before.isEmpty { writeMarker() }
    }

    private func migrateDisplayIDs(_ changes: [CGDirectDisplayID: CGDirectDisplayID]) -> Bool {
        guard !changes.isEmpty else { return true }
        var updated: SessionRecord?
        guard Self.currentSession(at: markerURL, waitForLock: false, record: &updated) == .success, let updated,
              updated.owner == sessionOwner, changes.allSatisfy({ updated.identities[$0.value]?.matchesHardware($0.value) == true }) else {
            busy = true
            finish(settle: 0.5)
            return false
        }
        originalDisplays = Self.remapped(originalDisplays, using: changes)
        displacedOriginals = Self.remapped(displacedOriginals, using: changes)
        newlyAttachedOffline = Set(newlyAttachedOffline.map { changes[$0] ?? $0 })
        savedOrigins = Self.remapped(savedOrigins, using: changes)
        disableAttempts = Self.remapped(disableAttempts, using: changes)
        managedPhysical = Set(managedPhysical.map { changes[$0] ?? $0 })
        outputSince = outputSince.filter { changes[$0.key] == nil && !changes.values.contains($0.key) }
        submittedFromOrigin = submittedFromOrigin.filter { changes[$0.key] == nil && !changes.values.contains($0.key) }
        writeMarker()
        return true
    }

    private var physicalHandoffRequested: Bool {
        desired == nil || recovering || physicalOverride || physicalRestoreRequested
    }

    private func physicalReleaseDeadline(pending: Set<CGDirectDisplayID>) -> Date? {
        guard var handoff = nativeHandoff else { return releaseWaitStart?.addingTimeInterval(Self.releaseWaitLimit) }
        let ordinary = handoff.disconnectedAt.addingTimeInterval(Self.releaseWaitLimit)
        guard let latest = handoff.latestDeadline else { return ordinary }
        let targets = handoff.interacting.intersection(pending)
        if !targets.isEmpty && PhysicalDisplays.outputs(among: targets) != targets { return latest }
        guard !pending.isSubset(of: handoff.interacting) else { return ordinary }
        // 第一块刚出图时，等系统关闭上一块的选择器，让下一块有机会确认自己的操作。
        if let next = handoff.nextInteractionDeadline { return next }
        let next = min(latest, max(ordinary, now().addingTimeInterval(2)))
        handoff.nextInteractionDeadline = next
        nativeHandoff = handoff
        return next
    }

    /// 同步已实际关断的屏、以及建屏时失去输出的原屏。只有开始交接才能写启用账本。
    private func reconcilePhysicalHandoff(recorded: Set<CGDirectDisplayID>, replaced: Set<CGDirectDisplayID>,
                                          onlineIDs: [CGDirectDisplayID]?) {
        let discarded = replaced.subtracting(recorded)
        for id in discarded {
            displacedOriginals[id] = nil
            newlyAttachedOffline.remove(id)
            originalDisplays[id] = nil
            managedPhysical.remove(id)
            savedOrigins[id] = nil
            outputSince[id] = nil
            disableAttempts[id] = nil
        }
        let displaced = Set(displacedOriginals.keys).subtracting(replaced)
        var managed = managedPhysical.union(recorded.subtracting(replaced))
        var changed = !discarded.isEmpty
        if physicalHandoffRequested {
            managed.formUnion(displaced)
        } else {
            // 会话中自行恢复的原屏，随后被拔掉时不应再次唤醒。
            let observed = displaced.subtracting(managed)
            if !observed.isEmpty {
                let back = PhysicalDisplays.outputs(among: observed) ?? []
                for id in back { displacedOriginals[id] = nil; newlyAttachedOffline.remove(id) }
                changed = changed || !back.isEmpty
                if back != observed { scheduleRetry(at: now().addingTimeInterval(4)) }
            }
        }
        if managed != managedPhysical || (!managed.isEmpty || !displacedOriginals.isEmpty) && !Set(displaySerials.keys).isSubset(of: handoffVirtuals) {
            managedPhysical = managed
            handoffVirtuals.formUnion(displaySerials.keys)
            changed = true
        }
        if managedPhysical.isEmpty && displacedOriginals.isEmpty { handoffVirtuals.removeAll() }
        if changed { writeMarker() }

        if now() < layoutRestoreRetryAt {
            if !replaced.intersection(recorded).isEmpty || physicalHandoffRequested && !displaced.isEmpty {
                scheduleRetry(at: layoutRestoreRetryAt)
            }
            return
        }
        let invalidRecords = recorded.intersection(replaced)
        if !invalidRecords.isEmpty {
            // 自己撤销被其他硬件接手的数字 ID，不是看门狗发起的手动恢复。
            if recorded.isSubset(of: invalidRecords), !PhysicalDisplays.restorationInProgress { expectsPhysicalRecord = false }
            return updateRecoveryRecord { PhysicalDisplays.discardRecovery(invalidRecords) }
        }
        let unrecorded = displaced.subtracting(recorded)
        guard physicalHandoffRequested, !unrecorded.isEmpty, let onlineIDs else { return }
        let output = PhysicalDisplays.outputs(among: unrecorded)
        let missing = unrecorded.filter { !(output?.contains($0) ?? onlineIDs.contains($0)) }
        if !missing.isEmpty { updateRecoveryRecord { PhysicalDisplays.retainForRecovery(missing.sorted()) } }
    }

    private func updateRecoveryRecord(_ work: @escaping () -> CGError) {
        runCG(settle: 0.25, after: { [weak self] error in
            if let self, error != .success { self.layoutRestoreRetryAt = self.now().addingTimeInterval(5) }
        }, work)
    }

    private func step() {
        guard !busy, !shutdownFinished else { return }
        if screensAsleep {
            if let done = shutdownCompletion {
                shutdownCompletion = nil
                shutdownFinished = true
                done()
            }
            return
        }
        if needsWakeReadback {
            needsWakeReadback = false
            // 在途事务返回后再消费唤醒事件，旧回调不能重新推迟检查。
            nextHealthCheckAt = .distantPast
            nextPhysicalRestoreAt = .distantPast
            layoutRestoreRetryAt = .distantPast
            healthCheckDelay = 30
            healthCheckSuccesses = 0
            physicalRestoreStartedAt = nil
            releaseWaitStart = nil
            if nativeHandoff != nil { nativeHandoff = NativeHandoff(disconnectedAt: now()) }
            outputSince.removeAll()
            submittedFromOrigin.removeAll()
            modeCheck = nil
            verifyingInitialMode = false
            waitOnlineTries = 0
            if let id = activeDisplayID, let current {
                mainSet = CGMainDisplayID() == id && PhysicalDisplays.canPresent(id) && VirtualDesktopMode.matches(id, current)
            }
            if waitingForRecoveryRecord { return recoverIfNeeded() }
        }
        let onlineIDs = onlineDisplayIDs()
        if desired == nil || recovering, let onlineIDs { finishStartupObservation(online: Set(onlineIDs)) }
        var recorded = Set(PhysicalDisplays.pending ?? [])
        if desired != nil, mainSet, !physicalOverride, canDisableForConnection(), shouldDisablePhysical() {
            observeOfflineAttachments()
        }
        let connected = originalDisplays.isEmpty ? nil : PhysicalDisplays.connectedDisplayIDs()
        if let connected,
           let changes = Self.rebinding(for: originalDisplays, connected: connected) {
            guard migrateDisplayIDs(changes) else { return }
            recorded = Set(PhysicalDisplays.pending ?? [])
        }
        let replaced = Self.reassigned(in: originalDisplays, connected: connected ?? [])
        reconcilePhysicalHandoff(recorded: recorded, replaced: replaced, onlineIDs: onlineIDs)
        guard !busy else { return }
        let pending = recorded.subtracting(replaced)
        if wedged { return stepProtected() }
        let deadline = desired == nil && vd != nil ? physicalReleaseDeadline(pending: pending) : nil

        // 断开或用户要求恢复时优先处理物理屏，不能被身份等待/失败回收挡住。
        if expectsPhysicalRecord, pending.isEmpty || PhysicalDisplays.restorationInProgress {
            // 看门狗已开始恢复。保留它的决定，即使外屏尚未出图、禁用记录仍在。
            physicalOverride = true
            expectsPhysicalRecord = false
            modeCheck = nil
            onChange?()
            guard !busy, !shutdownFinished else { return }
        }
        if !pending.isEmpty, recorded.isDisjoint(with: replaced), physicalHandoffRequested || !shouldDisablePhysical() {
            let time = now()
            let start = physicalRestoreStartedAt ?? time
            physicalRestoreStartedAt = start
            let releaseDue = deadline.map { time >= $0 } == true
            if time >= nextPhysicalRestoreAt, !releaseDue {
                // 系统在建屏时挤掉的原屏可能正等选择内容，保留整个撤屏等待窗口给系统选择器。
                // 显式关断的屏先让 WindowServer 按原 ID 启用；拔线后仍留账，转为低频重试。
                let elapsed = time.timeIntervalSince(start)
                if desired == nil, shutdownCompletion == nil {
                    let missing = pending.filter { (elapsed >= 2 || displacedOriginals[$0] != nil) && !PhysicalDisplays.hasOutput($0) }
                    if !missing.isEmpty { recoverOfflineDisplays(missing.sorted()) }
                }
                let delay: TimeInterval = elapsed < Self.releaseWaitLimit || deadline.map { time < $0 } == true ? 2 : 30
                nextPhysicalRestoreAt = time.addingTimeInterval(delay)
                let settle = min(1.5, deadline?.timeIntervalSince(time) ?? 1.5)
                return runCG(settle: settle) { Self.restorePhysical(reason: "远程结束或手动恢复", sessionURL: self.markerURL) }
            }
            if !releaseDue { scheduleRetry(at: nextPhysicalRestoreAt) }
        } else {
            physicalRestoreStartedAt = nil
            nextPhysicalRestoreAt = .distantPast
        }
        if let check = modeCheck, let id = activeDisplayID, now() >= check.deadline {
            // 屏幕暂时关不掉，但目标虚拟主屏保持正确模式：继续按每屏预算补关。
            if let onlineIDs, !check.expectedOffline.isDisjoint(with: onlineIDs), onlineIDs.contains(id),
               let current, CGMainDisplayID() == id, PhysicalDisplays.canPresent(id), VirtualDesktopMode.matches(id, current) {
                modeCheck = nil
            } else { return abandonModeCheck(id) }
        }

        // 查询失败不能当作“全部离线”，否则可能重用系统仍占用的序列号。
        guard let onlineIDs else {
            busy = true
            return finish(settle: 1)
        }
        let online = Set(onlineIDs)
        identities?.reconcile(onlineDisplayIDs: online)
        let exclusive = activeDisplayID.map { onlineIDs == [$0] && PhysicalDisplays.canPresent($0) } ?? false
        if lastObservedExclusive != exclusive {
            lastObservedExclusive = exclusive
            onChange?()
            // 通知可能取消重连并更新目标，重新进入执行器前检查并发事务。
            guard !busy, !shutdownFinished else { return }
        }

        // 1. 配置失败的屏：稳定后释放
        if !broken.isEmpty {
            guard readyToRelease(broken, online: online) else { busy = true; return finish(settle: 0.5) }
            busy = true
            release(&broken)
            return finish(settle: 1.5)
        }

        guard let want = recovering ? nil : desired else {
            // 目标=无：恢复物理屏 → 释放虚拟屏 → 还原布局
            if vd != nil || !retiring.isEmpty {
                // 启用事务完成、甚至重新上线时，实体屏仍可能尚未能承接桌面。
                let physical = onlineIDs.filter(VirtualDisplayIdentityPool.isPhysicalCandidate)
                let hasPhysicalLayout = !savedOrigins.isEmpty || !physical.isEmpty
                let waitingForPhysical = !pending.isEmpty || (hasPhysicalLayout && !physical.contains(where: PhysicalDisplays.canPresent))
                var all = retiring + [vd].compactMap { $0 }
                guard readyToRelease(all, online: online, waitingForPhysical: waitingForPhysical, deadline: deadline) else {
                    busy = true
                    return finish(settle: min(0.5, max(0, deadline?.timeIntervalSince(now()) ?? 0.5)))
                }
                busy = true
                retiring = []
                retiringConfig = nil
                vd = nil
                nativeHandoff = nil
                current = nil
                mainSet = false
                release(&all)
                return finish(settle: 1.5)
            }
            let unconfirmed = Set(pending)
            let available = managedPhysical.subtracting(replaced).filter { online.contains($0) && PhysicalDisplays.hasOutput($0) }
            let ready = available.subtracting(unconfirmed)
            outputSince = outputSince.filter { ready.contains($0.key) }
            submittedFromOrigin = submittedFromOrigin.filter { ready.contains($0.key) }
            let missing = managedPhysical.subtracting(available).subtracting(unconfirmed).subtracting(replaced)
            if !missing.isEmpty, now() >= layoutRestoreRetryAt {
                // 已被启用的屏可能在虚拟屏退出时再次掉线。只补回本次交接仍负责的 ID。
                return updateRecoveryRecord { PhysicalDisplays.retainForRecovery(missing.sorted()) }
            }
            if !missing.isEmpty { scheduleRetry(at: layoutRestoreRetryAt) }
            // 重启后身份池没有旧进程的对象，需按持久记录等待这些伴侣屏真正离线。
            let virtualStillOnline = handoffVirtuals.contains { online.contains($0) && VirtualDisplayIdentityPool.isCompanionDisplay($0) }
            if identities?.hasPendingRemoval == true || virtualStillOnline {
                busy = true
                return finish(settle: 0.5)
            }
            // 旧版可能把虚拟屏上线后的偏移记作原点。唯一正在出图的主屏无法摆在 (0,0) 以外。
            let primary = CGMainDisplayID()
            let onlyPrimary = onlineIDs.filter { VirtualDisplayIdentityPool.isPhysicalCandidate($0) && PhysicalDisplays.canPresent($0) } == [primary]
            let deferredOrigin: CGDirectDisplayID? = managedPhysical.contains(primary) && onlyPrimary && CGDisplayBounds(primary).origin == .zero
                && savedOrigins[primary].map { $0 != .zero } == true ? primary : nil
            let awaitingPartner = !managedPhysical.subtracting([primary]).isSubset(of: ready)
            var origins: [CGDirectDisplayID: CGPoint] = [:]
            var observedOrigins: [CGDirectDisplayID: CGPoint] = [:]
            for (id, origin) in savedOrigins where id != deferredOrigin && !replaced.contains(id) {
                if !managedPhysical.contains(id) { origins[id] = origin; continue }
                guard ready.contains(id), PhysicalDisplays.canPresent(id) else { continue }
                let actual = CGDisplayBounds(id).origin
                if actual == origin { submittedFromOrigin[id] = nil; continue }
                if submittedFromOrigin[id] != actual {
                    origins[id] = origin
                    observedOrigins[id] = actual
                }
            }
            if !origins.isEmpty {
                if now() < layoutRestoreRetryAt {
                    return scheduleRetry(at: layoutRestoreRetryAt)
                }
                return runCG(settle: 0.5, after: { [weak self] error in
                    guard let self else { return }
                    if error == .success {
                        self.submittedFromOrigin.merge(observedOrigins) { _, actual in actual }
                        for id in origins.keys {
                            self.outputSince[id] = nil
                            if !self.managedPhysical.contains(id) {
                                self.savedOrigins[id] = nil
                                self.originalDisplays[id] = nil
                            }
                        }
                        self.writeMarker()
                    } else {
                        self.layoutRestoreRetryAt = self.now().addingTimeInterval(5)
                    }
                }) { DisplayManager.restoreOrigins(origins) }
            }
            if !managedPhysical.isEmpty {
                let time = now()
                for id in ready where outputSince[id] == nil { outputSince[id] = time }
                let verified = ready.filter { time.timeIntervalSince(outputSince[$0] ?? time) >= 1.5 }
                let stable = verified.filter { $0 != deferredOrigin || !awaitingPartner }
                if !stable.isEmpty {
                    for id in stable {
                        managedPhysical.remove(id)
                        displacedOriginals[id] = nil
                        newlyAttachedOffline.remove(id)
                        originalDisplays[id] = nil
                        savedOrigins[id] = nil
                        outputSince[id] = nil
                        submittedFromOrigin[id] = nil
                    }
                    if managedPhysical.isEmpty { handoffVirtuals.removeAll() }
                    writeMarker()
                }
                if ready != verified {
                    busy = true
                    return finish(settle: 0.5)
                }
            }
            releaseDisplayHold()
            if recovering {
                recovering = false
                if pending.isEmpty { Log.info("残留状态已恢复") }
                if desired != nil { return step() }
            }
            automaticRecoveryAttempts = 0
            if let done = shutdownCompletion {
                shutdownCompletion = nil
                shutdownFinished = true
                done()
            }
            return
        }

        // 先完成已经开始的切换，避免连续配置变更累积第三块虚拟屏。
        // 默认屏尚未提交布局时已认出例外，实体主屏仍可用，直接为新目标建屏。
        let primary = CGMainDisplayID()
        let supersededBeforeLayout = !mainSet && !verifyingInitialMode && retiring.isEmpty
            && !Self.same(current, want) && online.contains(primary)
            && VirtualDisplayIdentityPool.isPhysicalCandidate(primary) && PhysicalDisplays.canPresent(primary)
        if !mainSet, !supersededBeforeLayout, let id = vd?.displayID, let createdConfig = current {
            guard online.contains(id) else {
                waitOnlineTries += 1
                if waitOnlineTries > 20 {
                    Log.info("⚠️ 虚拟屏 5 秒内未上线，保留旧屏并回收新屏")
                    rejectCurrentDisplay()
                }
                busy = true
                return finish(settle: 0.25)
            }
            if verifyingInitialMode {
                if CGMainDisplayID() == id, VirtualDesktopMode.matches(id, createdConfig) {
                    verifyingInitialMode = false
                    mainSet = true
                    finishStartupObservation(online: online)
                    Log.info("已核实虚拟主屏 #\(id) · \(createdConfig.sizeLabel)")
                    return step()
                }
                waitOnlineTries += 1
                if waitOnlineTries >= 8 {
                    Log.info("⚠️ 未能核实虚拟主屏或目标分辨率，保留原屏")
                    rejectCurrentDisplay()
                }
                busy = true
                return finish(settle: 0.25)
            }
            if savedOrigins.isEmpty || retiring.isEmpty {
                for id in onlineIDs where VirtualDisplayIdentityPool.isPhysicalCandidate(id) && savedOrigins[id] == nil {
                    savedOrigins[id] = CGDisplayBounds(id).origin
                }
            }
            writeMarker()
            return runCG(settle: 0.5, after: { [weak self] error in
                guard let self, !self.wedged else { return }
                if error == .success { self.verifyingInitialMode = true; self.waitOnlineTries = 0 }
                else { self.rejectCurrentDisplay() }
            }) {
                let err = applyDisplayConfig { cfg in
                    let modeError = VirtualDesktopMode.selectIfNeeded(cfg, display: id, desired: createdConfig)
                    guard modeError == .success else { return modeError }
                    let t = CGDisplayBounds(id).origin
                    for d in onlineIDs {
                        // 移动已有的物理镜像从屏会解除用户的镜像。
                        if d != id && !PhysicalDisplays.canPresent(d) { continue }
                        let o = CGDisplayBounds(d).origin
                        let error = CGConfigureDisplayOrigin(cfg, d, Int32(o.x - t.x), Int32(o.y - t.y))
                        if error != .success { return error }
                    }
                    return .success
                }
                Log.info(err == .success ? "已提交虚拟屏模式和主屏布局，等待读回" : "⚠️ 设置虚拟屏模式或主屏失败 CGError=\(err.rawValue)")
                return err
            }
        }

        if !retiring.isEmpty {
            guard readyToRelease(retiring, online: online) else { busy = true; return finish(settle: 0.5) }
            busy = true
            if Self.same(current, want) {
                modeCheck = TopologyModeCheck(expectedOffline: Set(retiring.map(\.displayID)), deadline: now().addingTimeInterval(8))
            }
            release(&retiring)
            retiringConfig = nil
            return finish(settle: modeCheck == nil ? 1.5 : 0.125)
        }

        // 目标变化时先预留空闲身份；失败和槽位不足都保留现有屏幕。
        if (vd == nil || !DisplayManager.same(current, want)), !DisplayManager.same(failedCfg, want) {
            let reservation: UInt32?
            do {
                reservation = try reserveIdentity(online: onlineIDs)
            } catch {
                Log.info("❌ 无法读取或保存虚拟屏身份记录，停止建屏：\(error)")
                failedCfg = want
                return
            }
            guard let serial = reservation else {
                if supersededBeforeLayout, let unused = vd {
                    // 实体主屏仍在输出。安全回收尚未设主的默认屏，让例外复用它的身份槽。
                    broken.append(unused)
                    vd = nil
                    current = nil
                    busy = true
                    return finish(settle: 0.25)
                }
                if !waitingForSlot {
                    Log.info("等待虚拟屏身份槽位释放；不会生成新的随机身份")
                    waitingForSlot = true
                }
                busy = true
                return finish(settle: 1.5)
            }
            waitingForSlot = false
            busy = true
            let firstOutputs = vd == nil && beforeFirstVirtual == nil ? capturePhysicalOutputs() : nil
            let startingRegistration = firstOutputs != nil && !physicalOverride && shouldDisablePhysical() && canDisableForConnection() ? captureRegisteredDisplays() : nil
            if let display = createDisplay(want.preset, serial: serial) {
                adopt(display, for: want)
                if let firstOutputs {
                    registeredBeforeExclusive = startingRegistration
                    beforeFirstVirtual = firstOutputs
                    for (id, screen) in firstOutputs where savedOrigins[id] == nil { savedOrigins[id] = screen.origin }
                    writeMarker()
                }
                Log.info("✅ 已创建虚拟屏 #\(display.displayID) serial=\(serial) \(want.name) \(want.sizeLabel)")
            } else { failedCfg = want }
            return finish(settle: 1.0)
        }

        let wantOff = shouldDisablePhysical() && !physicalOverride
        if wantOff, mainSet, Self.same(current, want), let id = activeDisplayID {
            // 独占会话持续核对在线列表（含镜像从屏）；等待不占用执行器，断开可立即收尾。
            scheduleRetry(at: now().addingTimeInterval(4))
            if canDisableForConnection(), online.contains(id), PhysicalDisplays.canPresent(id) {
                // 先前提交关断的屏可能在第一次读回前就重新上线；仍按原预算补关。
                // 等旧虚拟屏离线期间，不启动新的物理屏关断。
                let candidates = onlineIDs.filter { modeCheck?.expectedOffline.contains($0) ?? true }
                let time = now()
                let physical = physicalDisplaysToDisable(candidates, at: time)
                if !physical.isEmpty {
                    // 先持久化身份和坐标。只有 CGS 随后真正登记的屏会成为恢复责任。
                    let newlyObserved = physical.filter { originalDisplays[$0] == nil }
                    for target in newlyObserved {
                        let original = OriginalDisplay(target, origin: savedOrigins[target])
                        originalDisplays[target] = original
                        savedOrigins[target] = original.origin
                    }
                    guard time >= nextIdentityWriteAt else { return }
                    guard writeMarker() else {
                        nextIdentityWriteAt = time.addingTimeInterval(4)
                        return
                    }
                    nextIdentityWriteAt = .distantPast
                    for target in physical { disableAttempts[target, default: []].append(time) }
                    let extending = expectsPhysicalRecord
                    // 提交后可能立即休眠。唤醒时即使回调已过期，仍能识别守护助手已开始恢复。
                    expectsPhysicalRecord = true
                    // 保留用户主动选择的模式；只保护本次事务开始时已经匹配的配置。
                    let matchedBeforeDisable = VirtualDesktopMode.matches(id, want)
                    return runCG(settle: 0.25, after: { [weak self] error in
                        if let self, self.desired != nil, !self.physicalOverride, self.shouldDisablePhysical() {
                            self.expectsPhysicalRecord = extending || error == .success || self.physicalOff
                            let accepted = Set(physical).intersection(PhysicalDisplays.pending ?? [])
                            if !self.wedged, !accepted.isEmpty, matchedBeforeDisable, self.modeCheck == nil, Self.same(self.desired, want) {
                                self.modeCheck = TopologyModeCheck(expectedOffline: accepted, deadline: self.now().addingTimeInterval(8))
                            }
                        }
                    }) {
                        let err = PhysicalDisplays.disable(physical, keeping: id, extendingRecord: extending)
                        Log.info(err == .success ? "已提交关闭物理屏 \(physical)，等待核实虚拟屏 #\(id) 独占" : "⚠️ 关闭物理屏失败 CGError=\(err.rawValue)")
                        return err
                    }
                }
            }
        }
        if modeCheck != nil, let id = activeDisplayID, Self.same(current, want) {
            return verifyModeAfterTopologyChange(id, desired: want, online: online)
        }
        // 完整切屏流程收敛后，才把本次连续故障计数清零。
        if let id = activeDisplayID, mainSet, DisplayManager.same(current, want), !wantOff || onlineIDs == [id] {
            automaticRecoveryAttempts = 0
        }
    }

    // MARK: - 单步操作

    private func verifyModeAfterTopologyChange(_ id: CGDirectDisplayID, desired: DeviceConfig, online: Set<CGDirectDisplayID>) {
        guard var check = modeCheck else { return }
        if check.expectedOffline.isDisjoint(with: online), online.contains(id), CGMainDisplayID() == id, PhysicalDisplays.canPresent(id) {
            if VirtualDesktopMode.matches(id, desired) {
                let since = check.matchedSince ?? now()
                if now().timeIntervalSince(since) >= 0.75 {
                    modeCheck = nil
                    Log.info("已核实拓扑变化后的虚拟主屏 #\(id) · \(desired.sizeLabel)")
                    return step()
                }
                check.matchedSince = since
            } else {
                check.matchedSince = nil
                if !check.attemptedCorrection {
                    check.attemptedCorrection = true
                    modeCheck = check
                    Log.info("拓扑变化后虚拟屏 #\(id) 模式回落，重新选择 \(desired.sizeLabel)")
                    return runCG(settle: 0.25, after: { [weak self] error in
                        guard let self, error != .success, self.modeCheck != nil else { return }
                        self.abandonModeCheck(id)
                    }) {
                        guard CGMainDisplayID() == id, PhysicalDisplays.canPresent(id) else { return .failure }
                        return applyDisplayConfig { VirtualDesktopMode.selectIfNeeded($0, display: id, desired: desired) }
                    }
                }
            }
        } else {
            check.matchedSince = nil
        }
        modeCheck = check
        busy = true
        finish(settle: 0.125)
    }

    private func abandonModeCheck(_ id: CGDirectDisplayID) {
        modeCheck = nil
        physicalOverride = true
        expectsPhysicalRecord = false
        Log.info("⚠️ 拓扑变化后未能核实虚拟屏 #\(id) 的目标模式，保留虚拟屏并恢复物理屏")
        kick()
    }

    private func physicalDisplaysToDisable(_ online: [CGDirectDisplayID], at time: Date) -> [CGDirectDisplayID] {
        var result: [CGDirectDisplayID] = []
        for id in online where VirtualDisplayIdentityPool.isPhysicalCandidate(id) {
            let recent = (disableAttempts[id] ?? []).filter { time.timeIntervalSince($0) < 120 }
            disableAttempts[id] = recent
            // 每屏两分钟最多三次，持续重上线的设备不会触发密集的显示事务。
            guard recent.count < 3, time.timeIntervalSince(recent.last ?? .distantPast) >= 4 else { continue }
            result.append(id)
        }
        return result
    }

    private func reserveIdentity(online: [CGDirectDisplayID]) throws -> UInt32? {
        if identities == nil { identities = try VirtualDisplayIdentityPool(url: identityURL) }
        let occupied = Set(online.filter(VirtualDisplayIdentityPool.isCompanionDisplay).map { CGDisplaySerialNumber($0) })
        return identities?.reserve(occupiedSerials: occupied)
    }

    private func createDisplay(_ cfg: DisplayPreset, serial: UInt32) -> CGVirtualDisplay? {
        let w = cfg.width, h = cfg.height
        let desc = CGVirtualDisplayDescriptor()
        desc.name = "UUyc companion"  // 身份和名称都复用，不随连接设备变化
        desc.maxPixelsWide = UInt32(w)
        desc.maxPixelsHigh = UInt32(h)
        let pixelsPerInch: Double = cfg.hiDPI ? 220 : 110
        desc.sizeInMillimeters = CGSize(width: Double(w) / pixelsPerInch * 25.4, height: Double(h) / pixelsPerInch * 25.4)
        desc.vendorID = DisplayManager.vendorID
        desc.productID = VirtualDisplayIdentityPool.productID
        desc.serialNum = serial

        let created: CGVirtualDisplay? = autoreleasepool { CGVirtualDisplay(descriptor: desc) }
        guard let display = created else {
            identities?.cancelReservation(serial)
            Log.info("❌ 创建虚拟屏失败（serial=\(serial)，CGVirtualDisplay 返回 nil），保留现有屏幕")
            return nil
        }
        displaySerials[display.displayID] = serial
        bornAt[display.displayID] = now()
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = cfg.hiDPI
        guard let mode = CGVirtualDisplayMode(width: UInt(cfg.desktopWidth), height: UInt(cfg.desktopHeight), refreshRate: 60) else {
            broken.append(display)
            return nil
        }
        settings.modes = [mode]
        guard autoreleasepool(invoking: { display.apply(settings) }) else {
            Log.info("❌ 虚拟屏 applySettings 失败，稳定后释放")
            broken.append(display)
            return nil
        }
        return display
    }

    private func adopt(_ display: CGVirtualDisplay, for cfg: DeviceConfig) {
        if let old = vd { retiring.append(old); retiringConfig = current }
        vd = display
        current = cfg
        mainSet = false
        verifyingInitialMode = false
        waitOnlineTries = 0
    }

    private func release(_ displays: inout [CGVirtualDisplay]) {
        guard !displays.isEmpty else { return }
        let ids = displays.map { "#\($0.displayID)" }.joined(separator: " ")
        for display in displays {
            if let serial = displaySerials.removeValue(forKey: display.displayID) {
                identities?.awaitRemoval(serial: serial, displayID: display.displayID)
            }
            bornAt[display.displayID] = nil
        }
        autoreleasepool { displays.removeAll() }
        Log.info("已释放虚拟屏对象 \(ids)，身份槽位等待系统确认离线；历史 ColorSync 记录不在此处清理")
    }

    /// 空事务可能直接返回成功，必须提交当前原点才能检查实际的显示配置服务。
    /// 不创建屏幕、不切换模式；仅在保护状态下从 cgQueue 调用。
    private static func checkConfigurationResponse() -> CGError {
        guard let online = checkedOnlineDisplays() else { return .failure }
        let drawable = online.filter(PhysicalDisplays.canPresent)
        guard !drawable.isEmpty else { return .failure }
        return applyDisplayConfig { cfg in
            for id in drawable {
                let origin = CGDisplayBounds(id).origin
                let error = CGConfigureDisplayOrigin(cfg, id, Int32(origin.x), Int32(origin.y))
                if error != .success { return error }
            }
            return .success
        }
    }

    private static func restoreOrigins(_ origins: [CGDirectDisplayID: CGPoint]) -> CGError {
        guard let onlineIDs = checkedOnlineDisplays() else { return .failure }
        let online = Set(onlineIDs)
        let targets = origins.filter { online.contains($0.key) && PhysicalDisplays.canPresent($0.key) && CGDisplayBounds($0.key).origin != $0.value }
        guard !targets.isEmpty else { return .success }
        let err = applyDisplayConfig { cfg in
            for (id, o) in targets {
                let error = CGConfigureDisplayOrigin(cfg, id, Int32(o.x), Int32(o.y))
                if error != .success { return error }
            }
            return .success
        }
        Log.info(err == .success ? "已提交显示器原点还原，等待系统读回" : "⚠️ 还原布局 CGError=\(err.rawValue)")
        return err
    }

    @discardableResult
    private func writeMarker() -> Bool {
        let origins = Dictionary(uniqueKeysWithValues: savedOrigins.map { (String($0.key), $0.value) })
        let record = SessionRecord(owner: sessionOwner, origins: origins, managedPhysical: managedPhysical,
                                   virtualDisplays: handoffVirtuals, displacedOriginals: displacedOriginals.isEmpty ? nil : displacedOriginals,
                                   originalDisplays: originalDisplays.isEmpty ? nil : originalDisplays,
                                   newlyAttachedOffline: newlyAttachedOffline.isEmpty ? nil : newlyAttachedOffline)
        let error = PhysicalDisplays.withRecordLock(at: markerURL) {
            do { try record.save(at: markerURL); return .success } catch { return .failure }
        }
        if error != .success { Log.info("⚠️ 无法保存显示器交接记录") }
        return error == .success
    }
}
