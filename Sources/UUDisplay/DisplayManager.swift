// 虚拟屏与物理屏的显示拓扑管理：目标状态 + 逐步收敛
// 调用方只声明「应该是什么样」（desired），执行器一次只做一步拓扑变化，每步之后等待系统稳定再做下一步。
// 原因（实测）：重新启用物理屏的热插拔事件尚未处理完时又新建虚拟屏，applySettings 失败，
//              随后 WindowServer 在 GenerateModeListForDisplay 中 abort，系统注销重启。
//      另：虚拟屏创建后约 1 秒、尚未完全上线时就释放，会让 WindowServer 显示配置卡死（所有事务 10 秒超时），
//      因此释放前必须已上线且存活 ≥ 2.5 秒；超时后暂停拓扑变化，配置服务连续响应后再恢复。
// 其他要点：虚拟屏只声明一次模式，上线时校验系统的实际选择；布局事务放 cgQueue；
//          以在线列表核实独占状态，磁盘记录只用于恢复曾禁用的屏幕。
import CGVirtualDisplayBridge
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
    /// 异步显示状态变化时刷新菜单栏
    var onChange: (() -> Void)?
    /// 用户手动恢复后，本次连接内不再禁用
    private var physicalOverride = false
    private var expectsPhysicalRecord = false
    private var disableAttempts: [CGDirectDisplayID: [Date]] = [:]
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

    // 执行器
    private var busy = false
    /// 启动时先把残留状态恢复干净，期间忽略目标设备
    private var recovering = false
    private var waitOnlineTries = 0
    private var bornAt: [CGDirectDisplayID: Date] = [:]
    private var displaySerials: [CGDirectDisplayID: UInt32] = [:]
    private var identities: VirtualDisplayIdentityPool?
    private var waitingForSlot = false
    private var releaseWaitStart: Date?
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
    private var healthCheckDelay: TimeInterval = 30
    private var healthCheckSuccesses = 0
    static let minLifetime: TimeInterval = 2.5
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
    var physicalOff: Bool { PhysicalDisplays.pending != nil }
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
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    static func isVirtual(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendorID
    }

    private static func same(_ a: DeviceConfig?, _ b: DeviceConfig?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.width == b.width && a.height == b.height && a.hiDPI == b.hiDPI
    }

    func matches(_ cfg: DeviceConfig) -> Bool { vd != nil && Self.same(current, cfg) && Self.same(desired, cfg) }

    // MARK: - 对外接口：只改目标状态

    func create(_ cfg: DeviceConfig) {
        shutdownFinished = false
        if !DisplayManager.same(desired, cfg) {
            failedCfg = nil
            modeCheck = nil
        }
        desired = cfg
        if Self.same(current, cfg) { current = cfg }
        kick()
    }

    func remove(endingSession: Bool = true, completion: (() -> Void)? = nil) {
        desired = nil
        modeCheck = nil
        failedCfg = nil
        if endingSession { physicalOverride = false }
        expectsPhysicalRecord = false
        disableAttempts.removeAll()
        nextPhysicalRestoreAt = .distantPast
        if let completion { shutdownCompletion = completion }
        kick()
    }

    func disablePhysicalIfNeeded() {
        physicalOverride = false
        disableAttempts.removeAll()
        kick()
    }

    /// 快捷键 / 菜单 / 关闭开关：立即恢复物理屏，虚拟屏保留
    func restorePhysicalNow(override: Bool = true) {
        modeCheck = nil
        if override { physicalOverride = true }
        expectsPhysicalRecord = false
        nextPhysicalRestoreAt = .distantPast
        kick()
    }

    /// 启动时：读回上次未收尾的布局记录；残留的物理屏禁用记录由执行器按「目标=无」自动恢复
    func recoverIfNeeded() {
        if let data = try? Data(contentsOf: markerURL),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [Double]] {
            for (k, v) in dict where v.count == 2 {
                if let id = UInt32(k) { savedOrigins[id] = CGPoint(x: v[0], y: v[1]) }
            }
        }
        if !savedOrigins.isEmpty || physicalOff {
            Log.info("发现上次异常退出的残留状态，先恢复物理屏与显示器布局")
            recovering = true
        }
        kick()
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
        cgQueue.async {
            let err = work()
            DispatchQueue.main.async {
                if err == .cannotComplete || err.rawValue == 1014 { self.enterWedged(err) }
                after?(err)
                self.finish(settle: settle)
            }
        }
    }

    private func enterWedged(_ err: CGError) {
        guard !wedged else { return }
        wedged = true
        modeCheck = nil
        healthCheckDelay = 30
        healthCheckSuccesses = 0
        nextHealthCheckAt = now().addingTimeInterval(healthCheckDelay)
        nextPhysicalRestoreAt = .distantPast
        recoveryNeedsRestart = automaticRecoveryAttempts >= 2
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
        if physicalOff {
            guard now() >= nextPhysicalRestoreAt else {
                return scheduleRetry(at: nextPhysicalRestoreAt)
            }
            return runCG(settle: 1.5, after: { [weak self] error in
                guard let self else { return }
                if error == .success {
                    self.expectsPhysicalRecord = false
                } else {
                    self.healthCheckSuccesses = 0
                    self.nextPhysicalRestoreAt = self.now().addingTimeInterval(self.healthCheckDelay)
                    self.healthCheckDelay = min(self.healthCheckDelay * 2, 300)
                }
            }) { PhysicalDisplays.restore(reason: "保护状态") }
        }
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

    /// 释放前确认每块屏已上线且存活足够久；最多等 8 秒
    private func readyToRelease(_ displays: [CGVirtualDisplay], online: Set<CGDirectDisplayID>) -> Bool {
        let young = displays.contains { d in
            !online.contains(d.displayID) || now().timeIntervalSince(bornAt[d.displayID] ?? .distantPast) < DisplayManager.minLifetime
        }
        guard young else { releaseWaitStart = nil; return true }
        let start = releaseWaitStart ?? now()
        releaseWaitStart = start
        if now().timeIntervalSince(start) > 8 { releaseWaitStart = nil; return true }
        return false
    }

    private func rejectCurrentDisplay() {
        verifyingInitialMode = false
        failedCfg = current
        if let failed = vd { broken.append(failed) }
        vd = retiring.popLast()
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

    private func step() {
        guard !busy, !shutdownFinished else { return }
        if wedged { return stepProtected() }

        // 断开或用户要求恢复时优先处理物理屏，不能被身份等待/失败回收挡住。
        if physicalOff, desired == nil || recovering || physicalOverride || !shouldDisablePhysical() {
            return runCG(settle: 1.5) { PhysicalDisplays.restore(reason: "远程结束或手动恢复") }
        }
        if let check = modeCheck, let id = activeDisplayID, now() >= check.deadline {
            return abandonModeCheck(id)
        }

        // 查询失败不能当作“全部离线”，否则可能重用系统仍占用的序列号。
        guard let onlineIDs = onlineDisplayIDs() else {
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
            if physicalOff {
                return runCG(settle: 1.5) { PhysicalDisplays.restore(reason: "远程结束") }
            }
            if vd != nil || !retiring.isEmpty {
                guard readyToRelease(retiring + [vd].compactMap { $0 }, online: online) else { busy = true; return finish(settle: 0.5) }
                busy = true
                var all = retiring + [vd].compactMap { $0 }
                retiring = []
                retiringConfig = nil
                vd = nil
                current = nil
                mainSet = false
                release(&all)
                return finish(settle: 1.5)
            }
            if !savedOrigins.isEmpty {
                if identities?.hasPendingRemoval == true {
                    busy = true
                    return finish(settle: 0.5)
                }
                if now() < layoutRestoreRetryAt {
                    return scheduleRetry(at: layoutRestoreRetryAt)
                }
                let origins = savedOrigins
                return runCG(settle: 0.5, after: { [weak self] error in
                    guard let self else { return }
                    if error == .success {
                        self.savedOrigins = [:]
                        try? FileManager.default.removeItem(at: self.markerURL)
                    } else {
                        self.layoutRestoreRetryAt = self.now().addingTimeInterval(5)
                    }
                }) { DisplayManager.restoreOrigins(origins) }
            }
            if identities?.hasPendingRemoval == true {
                busy = true
                return finish(settle: 0.5)
            }
            if recovering {
                recovering = false
                Log.info("残留状态已恢复")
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
            && !Self.isVirtual(primary) && PhysicalDisplays.canPresent(primary)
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
            if savedOrigins.isEmpty {
                savedOrigins = Dictionary(uniqueKeysWithValues: onlineIDs.filter { !DisplayManager.isVirtual($0) }
                    .map { ($0, CGDisplayBounds($0).origin) })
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
            if let display = createDisplay(want.preset, serial: serial) {
                adopt(display, for: want)
                Log.info("✅ 已创建虚拟屏 #\(display.displayID) serial=\(serial) \(want.name) \(want.sizeLabel)")
            } else { failedCfg = want }
            return finish(settle: 1.0)
        }

        if expectsPhysicalRecord, !physicalOff {
            // 看门狗已完成恢复。直到下次连接或用户重新开启开关，都保留这次恢复。
            physicalOverride = true
            expectsPhysicalRecord = false
            modeCheck = nil
            onChange?()
        }
        let wantOff = shouldDisablePhysical() && !physicalOverride
        if wantOff, mainSet, Self.same(current, want), let id = activeDisplayID {
            // 独占会话持续核对在线列表（含镜像从屏）；等待不占用执行器，断开可立即收尾。
            scheduleRetry(at: now().addingTimeInterval(4))
            if canDisableForConnection(), online.contains(id), PhysicalDisplays.canPresent(id) {
                // 先前提交关断的屏可能在第一次读回前就重新上线；仍按原预算补关。
                // 等旧虚拟屏离线期间，不启动新的物理屏关断。
                let candidates = onlineIDs.filter { modeCheck?.expectedOffline.contains($0) ?? true }
                let physical = physicalDisplaysToDisable(candidates, at: now())
                if !physical.isEmpty {
                    let extending = expectsPhysicalRecord
                    // 保留用户主动选择的模式；只保护本次事务开始时已经匹配的配置。
                    let matchedBeforeDisable = VirtualDesktopMode.matches(id, want)
                    return runCG(settle: 0.25, after: { [weak self] error in
                        if let self, self.desired != nil, !self.physicalOverride, self.shouldDisablePhysical(),
                           error == .success || self.physicalOff {
                            self.expectsPhysicalRecord = true
                            if error == .success, matchedBeforeDisable, self.modeCheck == nil, Self.same(self.desired, want) {
                                self.modeCheck = TopologyModeCheck(expectedOffline: Set(physical), deadline: self.now().addingTimeInterval(8))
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
        if !wantOff, physicalOff {
            return runCG(settle: 1.5) { PhysicalDisplays.restore(reason: "手动恢复") }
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
        for id in online where !Self.isVirtual(id) {
            let recent = (disableAttempts[id] ?? []).filter { time.timeIntervalSince($0) < 120 }
            // 每屏两分钟最多三次，持续重上线的设备不会触发密集的显示事务。
            guard recent.count < 3, time.timeIntervalSince(recent.last ?? .distantPast) >= 4 else { continue }
            disableAttempts[id] = recent + [time]
            result.append(id)
        }
        return result
    }

    private func reserveIdentity(online: [CGDirectDisplayID]) throws -> UInt32? {
        if identities == nil { identities = try VirtualDisplayIdentityPool(url: identityURL) }
        let occupied = Set(online.filter {
            CGDisplayVendorNumber($0) == Self.vendorID && CGDisplayModelNumber($0) == VirtualDisplayIdentityPool.productID
        }.map { CGDisplaySerialNumber($0) })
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
        Log.info(err == .success ? "✅ 已还原显示器布局" : "⚠️ 还原布局 CGError=\(err.rawValue)")
        return err
    }

    private func writeMarker() {
        let dict = Dictionary(uniqueKeysWithValues: savedOrigins.map { ("\($0.key)", [$0.value.x, $0.value.y]) })
        try? JSONSerialization.data(withJSONObject: dict).write(to: markerURL, options: .atomic)
    }
}
