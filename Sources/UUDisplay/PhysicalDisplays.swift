// 远程期间禁用物理屏（CGSConfigureDisplayEnabled 私有 API）及其兜底恢复
// 实测（macOS 27）：
//   - 禁用不受 .forAppOnly 约束，进程退出后不会自动恢复，必须由别的进程重新启用
//   - 被禁用的屏会从 CGGetOnlineDisplayList 中消失，所以禁用前必须先把 ID 写盘
//   - 物理屏全禁用且虚拟屏也移除时，系统会生成一块 1920×1080 占位屏；按 ID 重新启用即可恢复
import ColorSync
import CoreGraphics
import Darwin
import Foundation

/// 同步执行一次显示器配置事务。GUI 进程中不可在主线程调用（会与自身重配置通知死锁）
@discardableResult
func applyDisplayConfig(_ body: (CGDisplayConfigRef?) -> CGError) -> CGError {
    var cfg: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&cfg)
    guard begin == .success else { return begin }
    let configure = body(cfg)
    guard configure == .success else {
        CGCancelDisplayConfiguration(cfg)
        return configure
    }
    let err = CGCompleteDisplayConfiguration(cfg, .forSession)
    if err != .success { CGCancelDisplayConfiguration(cfg) }
    return err
}

/// 新虚拟屏声明的 preferred 模式与 WindowServer 实际选用的 default 模式可能不同。
enum VirtualDesktopMode {
    private static func matches(_ mode: CGDisplayMode, _ cfg: DeviceConfig) -> Bool {
        let scale = cfg.hiDPI ? 2 : 1
        return mode.width == cfg.desktopWidth && mode.height == cfg.desktopHeight
            && mode.pixelWidth == cfg.desktopWidth * scale && mode.pixelHeight == cfg.desktopHeight * scale
    }

    static func matches(_ id: CGDirectDisplayID, _ cfg: DeviceConfig) -> Bool {
        CGDisplayCopyDisplayMode(id).map { matches($0, cfg) } ?? false
    }

    static func selectIfNeeded(_ transaction: CGDisplayConfigRef?, display id: CGDirectDisplayID, desired: DeviceConfig) -> CGError {
        if matches(id, desired) { return .success }
        // 在镜像组内切模可能连带修改物理屏。无法安全选择时保留原屏。
        guard CGDisplayIsInMirrorSet(id) == 0,
              let modes = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode],
              let target = modes.first(where: { $0.isUsableForDesktopGUI() && matches($0, desired) }) else { return .failure }
        return CGConfigureDisplayWithDisplayMode(transaction, id, target, nil)
    }
}

enum PhysicalDisplays {
    private typealias EnableFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private static let setEnabled: EnableFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled")
        .map { unsafeBitCast($0, to: EnableFn.self) }
    typealias KnownDisplayList = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> Int32
    private static let readConnected = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSGetDisplayList")
        .map { unsafeBitCast($0, to: KnownDisplayList.self) }
    private typealias DisplayInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private static let readDisplayInfo: DisplayInfoFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let function = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(function, to: DisplayInfoFn.self)
    }()

    static var available: Bool { setEnabled != nil }

    static func configureEnabled(_ cfg: CGDisplayConfigRef?, _ id: CGDirectDisplayID, _ enabled: Bool) -> CGError {
        setEnabled?(cfg, id, enabled) ?? .failure
    }

    static func onlineDisplayIDs() -> Set<CGDirectDisplayID>? {
        OutputSnapshot.displayIDs(CGGetOnlineDisplayList)
    }

    /// 分拆事务时显示拓扑会在两次提交之间变化。本次读到的硬件字段必须继续匹配。
    private struct TransactionIdentity {
        let id: CGDirectDisplayID
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let displayUUID: CFUUID?

        init(_ id: CGDirectDisplayID) {
            self.id = id
            vendor = CGDisplayVendorNumber(id)
            model = CGDisplayModelNumber(id)
            serial = CGDisplaySerialNumber(id)
            displayUUID = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        }

        var stillMatches: Bool {
            func agrees(_ original: UInt32, _ current: UInt32) -> Bool {
                original == 0 || original == .max || original == current
            }
            guard agrees(vendor, CGDisplayVendorNumber(id)), agrees(model, CGDisplayModelNumber(id)),
                  agrees(serial, CGDisplaySerialNumber(id)) else { return false }
            if let displayUUID, let current = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                return CFEqual(displayUUID, current)
            }
            return true
        }
    }

    static func canPresent(_ id: CGDirectDisplayID) -> Bool {
        guard id != kCGNullDirectDisplay, id != .max, CGDisplayIsOnline(id) == 1, CGDisplayIsActive(id) == 1,
              CGDisplayIsAsleep(id) == 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return false }
        switch CGDisplayIsInHWMirrorSet(id) {
        case 0: return true
        case 1: return CGDisplayPrimaryDisplay(id) == id
        default: return false
        }
    }

    /// 私有显示状态切换时单屏布尔查询可能返回 -1。以本轮正常枚举的确切 ID 为准。
    private struct OutputSnapshot {
        let online: Set<CGDirectDisplayID>
        let active: Set<CGDirectDisplayID>

        init?() {
            guard let online = Self.displayIDs(CGGetOnlineDisplayList), let active = Self.displayIDs(CGGetActiveDisplayList) else { return nil }
            self.online = online
            self.active = active
        }

        fileprivate static func displayIDs(_ read: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> Set<CGDirectDisplayID>? {
            var count: UInt32 = 0
            guard read(0, nil, &count) == .success else { return nil }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            let capacity = count
            guard read(capacity, &ids, &count) == .success, count <= capacity else { return nil }
            return Set(ids.prefix(Int(count)))
        }

        func hasOutput(_ id: CGDirectDisplayID) -> Bool {
            guard online.contains(id), VirtualDisplayIdentityPool.isPhysicalCandidate(id), CGDisplayIsOnline(id) == 1, CGDisplayIsAsleep(id) == 0 else { return false }
            // 镜像从屏可不在 active 列表，但它正在显示的源须确实在线、醒着且可绘制。
            let mirrored = CGDisplayMirrorsDisplay(id)
            let source = mirrored == kCGNullDirectDisplay ? CGDisplayPrimaryDisplay(id) : mirrored
            return source != kCGNullDirectDisplay && source != .max && online.contains(source) && active.contains(source)
                && CGDisplayIsOnline(source) == 1 && CGDisplayIsActive(source) == 1 && CGDisplayIsAsleep(source) == 0
        }
    }

    /// 包含独占时唯一在线的虚拟屏。查询失败或空列表不能证明全局休眠。
    static func screensAsleep() -> Bool? {
        guard let online = OutputSnapshot.displayIDs(CGGetOnlineDisplayList), !online.isEmpty else { return nil }
        let states = online.map { CGDisplayIsAsleep($0) }
        if states.contains(0) { return false }
        return states.allSatisfy { $0 == 1 } ? true : nil
    }

    static func hasOutput(_ id: CGDirectDisplayID) -> Bool {
        OutputSnapshot()?.hasOutput(id) == true
    }

    static func outputs(among ids: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID>? {
        guard let snapshot = OutputSnapshot() else { return nil }
        return ids.filter(snapshot.hasOutput)
    }

    static func connectedDisplayIDs() -> Set<CGDirectDisplayID>? { connectedDisplayIDs(readKnown: readConnected) }

    /// 观察新接入但尚未上线的屏时必须取得完整的当前注册列表；从不以在线列表代替。
    static func registeredDisplayIDs() -> Set<CGDirectDisplayID>? {
        guard let readConnected else { return nil }
        return connectedDisplayIDs(readKnown: readConnected)
    }

    /// 当前 WindowServer 仍识别的显示器，包括停用后不在在线列表内的原屏。不使用历史显示器缓存。
    static func connectedDisplayIDs(readKnown: KnownDisplayList?) -> Set<CGDirectDisplayID>? {
        guard let online = OutputSnapshot.displayIDs(CGGetOnlineDisplayList) else { return nil }
        guard let readKnown else { return online }
        var capacity: UInt32 = 16
        while capacity <= 65536 {
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
            var count: UInt32 = 0
            guard readKnown(capacity, &ids, &count) == 0 else { return nil }
            if count < capacity {
                return online.union(ids.prefix(Int(count))).subtracting([kCGNullDirectDisplay, .max])
            }
            capacity *= 2
        }
        return nil
    }

    static func displayInfo(_ id: CGDirectDisplayID) -> [String: Any]? {
        readDisplayInfo?(id)?.takeRetainedValue() as? [String: Any]
    }

    static func isExternalWiredDisplay(_ id: CGDirectDisplayID) -> Bool {
        isExternalWiredDisplay(id, info: displayInfo)
    }

    /// 当前已注册的空接线端也有显示 ID 和 1×1 模式。任意字段未知时保留为未识别的旧设备。
    static func isVacantExternalPort(_ id: CGDirectDisplayID) -> Bool {
        isVacantExternalPort(id, info: { readDisplayInfo?($0)?.takeRetainedValue() as? [String: Any] }, pixelSize: {
            CGDisplayCopyDisplayMode($0).map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
        })
    }

    static func isVacantExternalPort(_ id: CGDirectDisplayID, info: (CGDirectDisplayID) -> [String: Any]?,
                                     pixelSize: (CGDirectDisplayID) -> CGSize?) -> Bool {
        guard id != kCGNullDirectDisplay, id != .max, CGDisplayIsOnline(id) == 0, CGDisplayIsBuiltin(id) == 0,
              CGDisplayVendorNumber(id) == 0, CGDisplayModelNumber(id) == 0, CGDisplaySerialNumber(id) == 0,
              CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() == nil,
              pixelSize(id) == CGSize(width: 1, height: 1), let details = info(id),
              let path = details["IODisplayLocation"] as? String, path.hasPrefix("IOService:/"),
              let transport = details["kDisplayTransportType"] as? NSNumber,
              CFGetTypeID(transport) == CFNumberGetTypeID(), transport.doubleValue == 0 else { return false }
        return (details["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue != true
            && (details["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue != true
    }

    /// 调用方在当前注册表中发现该 ID 后，核实其实际 IOService 路径与传输，避免把无线或软件显示当成新插入的外屏。
    static func isExternalWiredDisplay(_ id: CGDirectDisplayID, info: (CGDirectDisplayID) -> [String: Any]?) -> Bool {
        guard CGDisplayIsBuiltin(id) == 0, VirtualDisplayIdentityPool.isPhysicalCandidate(id),
              CGDisplayVendorNumber(id) != 0, CGDisplayModelNumber(id) != 0, let details = info(id),
              let path = details["IODisplayLocation"] as? String, path.hasPrefix("IOService:/"),
              let transport = details["kDisplayTransportType"] as? NSNumber, transport.int64Value > 0,
              (details["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue == false,
              (details["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue == false else { return false }
        return true
    }

    /// 已被禁用、待恢复的物理屏记录
    static let markerURL = ConfigStore.dir.appendingPathComponent("disabled-displays.json")

    private static func recordedIDs(at url: URL) throws -> [CGDirectDisplayID] {
        do {
            return try JSONDecoder().decode([CGDirectDisplayID].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    static var pending: [CGDirectDisplayID]? {
        guard let ids = try? recordedIDs(at: markerURL), !ids.isEmpty else { return nil }
        return ids
    }

    /// JSON 保持原格式；恢复期间独立标志可跨进程阻止旧会话补关刚刚启用的屏。
    static var restorationInProgress: Bool {
        FileManager.default.fileExists(atPath: markerURL.appendingPathExtension("restoring").path) && pending != nil
    }

    private static func clearRestorationFlag(at url: URL) throws {
        let flag = url.appendingPathExtension("restoring")
        if FileManager.default.fileExists(atPath: flag.path) { try FileManager.default.removeItem(at: flag) }
    }

    private static func markRestoring(at url: URL) throws {
        let flag = url.appendingPathExtension("restoring")
        if !FileManager.default.fileExists(atPath: flag.path) { try Data().write(to: flag, options: .atomic) }
    }

    // 主程序补关和看门狗恢复不能交错提交。锁文件独立于原子替换的 JSON，进程退出会释放锁。
    static func withRecordLock(at url: URL, wait: Bool = true, _ operation: () -> CGError) -> CGError {
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failure }
        defer { close(fd) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { return .failure }
        return operation()
    }

    /// 进程可能在更新禁用记录与会话标记之间退出。重放已持久化的迁移，只接受原始或最终成员集合。
    @discardableResult
    static func applyRecoveryMigration(from before: Set<CGDirectDisplayID>, to after: Set<CGDirectDisplayID>,
                                       waitForLock: Bool = true, recordURL: URL = markerURL) -> CGError {
        let affected = before.union(after)
        guard !affected.isEmpty else { return .success }
        guard !before.isEmpty, !after.isEmpty, !affected.contains(kCGNullDirectDisplay), !affected.contains(.max) else { return .illegalArgument }
        return withRecordLock(at: recordURL, wait: waitForLock) {
            do {
                let previous = Set(try recordedIDs(at: recordURL))
                let members = previous.intersection(affected)
                if members == after { return .success }
                guard members == before else { return .failure }
                let updated = previous.subtracting(before).union(after)
                try JSONEncoder().encode(updated.sorted()).write(to: recordURL, options: .atomic)
                return .success
            } catch {
                return .failure
            }
        }
    }

    /// 撤掉虚拟屏后，重新记录本次会话实际禁用过、但又失去输出的原屏。
    @discardableResult
    static func retainForRecovery(_ ids: [CGDirectDisplayID], waitForLock: Bool = true, recordURL: URL = markerURL) -> CGError {
        guard !ids.isEmpty else { return .success }
        guard !ids.contains(kCGNullDirectDisplay), !ids.contains(.max) else { return .illegalArgument }
        return withRecordLock(at: recordURL, wait: waitForLock) {
            do {
                let previous = try recordedIDs(at: recordURL)
                let merged = Set(previous + ids).sorted()
                try markRestoring(at: recordURL)
                if merged != previous { try JSONEncoder().encode(merged).write(to: recordURL, options: .atomic) }
                return .success
            } catch {
                return .failure
            }
        }
    }

    /// 已确认别的实体屏占用了旧 ID。只撤销对应记录，其他屏继续原来的恢复流程。
    @discardableResult
    static func discardRecovery(_ ids: Set<CGDirectDisplayID>, waitForLock: Bool = true, recordURL: URL = markerURL) -> CGError {
        guard !ids.isEmpty else { return .success }
        return withRecordLock(at: recordURL, wait: waitForLock) {
            do {
                let recorded = try recordedIDs(at: recordURL)
                let remaining = recorded.filter { !ids.contains($0) }
                guard remaining.count < recorded.count else { return .success }
                if remaining.isEmpty {
                    // 最后再删账本。清标志失败时仍有原始数据可重试。
                    let flag = recordURL.appendingPathExtension("restoring")
                    let removedFlag = unlink(flag.path) == 0
                    guard removedFlag || errno == ENOENT else { return .failure }
                    guard unlink(recordURL.path) == 0 else {
                        if removedFlag { try markRestoring(at: recordURL) }
                        return .failure
                    }
                } else {
                    try JSONEncoder().encode(remaining).write(to: recordURL, options: .atomic)
                }
                return .success
            } catch {
                return .failure
            }
        }
    }

    /// 须在后台队列调用；持锁后再次确认目标屏能独立显示，才对仍在线的物理屏记账并禁用。
    static func disable(_ ids: [CGDirectDisplayID], keeping display: CGDirectDisplayID, extendingRecord: Bool) -> CGError {
        guard let setEnabled else { return .failure }
        return disable(ids, keeping: display, extendingRecord: extendingRecord, recordURL: markerURL,
                       disableOutput: { cfg, id in setEnabled(cfg, id, false) })
    }

    static func disable(_ ids: [CGDirectDisplayID], keeping display: CGDirectDisplayID, extendingRecord: Bool,
                        recordURL: URL, disableOutput: (CGDisplayConfigRef?, CGDirectDisplayID) -> CGError) -> CGError {
        withRecordLock(at: recordURL) {
            guard let snapshot = OutputSnapshot(), snapshot.online.contains(display), snapshot.active.contains(display), canPresent(display) else { return .failure }
            guard let previous = try? recordedIDs(at: recordURL), !extendingRecord || !previous.isEmpty else { return .failure }
            if extendingRecord, FileManager.default.fileExists(atPath: recordURL.appendingPathExtension("restoring").path) { return .failure }
            var seen = Set<CGDirectDisplayID>()
            let targets = ids.filter { $0 != display && snapshot.online.contains($0) && VirtualDisplayIdentityPool.isPhysicalCandidate($0)
                && CGDisplayIsOnline($0) == 1 && seen.insert($0).inserted }
            guard !targets.isEmpty else { return .failure }
            let anchor = TransactionIdentity(display)
            let identities = Dictionary(uniqueKeysWithValues: targets.map { ($0, TransactionIdentity($0)) })
            let merged = Set(previous + targets).sorted()
            guard (try? JSONEncoder().encode(merged).write(to: recordURL, options: .atomic)) != nil else {
                Log.info("❌ 无法写入物理屏记录，放弃禁用")
                return .failure
            }
            var owned = Set(previous)
            var committed = false
            var began = false
            func submit(_ part: [CGDirectDisplayID]) -> CGError {
                began = false
                var readyToCommit = false
                let error = applyDisplayConfig { cfg in
                    began = true
                    guard anchor.stillMatches, canPresent(display) else { return .failure }
                    for id in part {
                        guard identities[id]?.stillMatches == true, VirtualDisplayIdentityPool.isPhysicalCandidate(id), CGDisplayIsOnline(id) == 1 else { return .illegalArgument }
                        let error = disableOutput(cfg, id)
                        if error != .success { return error }
                    }
                    readyToCommit = true
                    return .success
                }
                // 已送交 WindowServer 的事务即使返回错误，仍应在断开时逐屏读回。
                if readyToCommit { owned.formUnion(part) }
                if error == .success { committed = true }
                return error
            }

            var result = submit(targets)
            if targets.count > 1, began, result != .success, !isTimeout(result) {
                result = .success
                for id in targets {
                    guard let current = OutputSnapshot(), current.online.contains(display), current.active.contains(display), anchor.stillMatches, canPresent(display) else {
                        if result == .success { result = .failure }
                        break
                    }
                    guard current.online.contains(id) else { continue }
                    let individual = submit([id])
                    if isTimeout(individual) { result = individual; break }
                    if result == .success { result = individual }
                    if !began { break }
                }
            }
            do {
                if owned.count != merged.count {
                    if owned.isEmpty { try FileManager.default.removeItem(at: recordURL) }
                    else { try JSONEncoder().encode(owned.sorted()).write(to: recordURL, options: .atomic) }
                }
                if !extendingRecord, committed { try clearRestorationFlag(at: recordURL) }
            } catch {
                return result == .success ? .failure : result
            }
            return result
        }
    }

    /// 事务成功只表示已提交。主程序和看门狗都只清除读回时确实有输出的原屏 ID。
    @discardableResult
    static func restore(reason: String, waitForLock: Bool = true) -> CGError {
        restore(reason: reason, waitForLock: waitForLock, recordURL: markerURL,
                enable: { cfg, id in setEnabled?(cfg, id, true) ?? .failure })
    }

    static func restore(reason: String, waitForLock: Bool, recordURL: URL,
                        enable: (CGDisplayConfigRef?, CGDirectDisplayID) -> CGError) -> CGError {
        withRecordLock(at: recordURL, wait: waitForLock) {
            guard let ids = try? recordedIDs(at: recordURL) else { return .failure }
            guard !ids.isEmpty else {
                do { try clearRestorationFlag(at: recordURL) } catch { return .failure }
                return .success
            }
            do { try markRestoring(at: recordURL) } catch { return .failure }
            guard let before = OutputSnapshot() else { return .failure }
            let targets = ids.filter { !before.hasOutput($0) }
            let transactionError = enableRecorded(targets, enable: enable)
            // 启用时可能只短暂上线。新提交的 ID 留待下轮独立读回，并复核其他屏仍有输出。
            let submitted = Set(targets)
            var after: OutputSnapshot? = before
            if !targets.isEmpty && targets.count < ids.count { after = OutputSnapshot() }
            let remaining = ids.filter { submitted.contains($0) || after?.hasOutput($0) != true }
            if remaining != ids {
                do {
                    if remaining.isEmpty {
                        try FileManager.default.removeItem(at: recordURL)
                        try clearRestorationFlag(at: recordURL)
                    } else {
                        try JSONEncoder().encode(remaining).write(to: recordURL, options: .atomic)
                    }
                } catch {
                    Log.info("⚠️ 无法更新物理屏恢复记录（\(reason)）")
                    return transactionError == .success ? .failure : transactionError
                }
            }
            if remaining.isEmpty {
                Log.info("✅ 已核实物理屏 \(ids) 恢复输出（\(reason)）")
            } else {
                Log.info("物理屏仍待核实 \(remaining)，启用事务 CGError=\(transactionError.rawValue)（\(reason)）")
            }
            return transactionError
        }
    }

    private static func isTimeout(_ error: CGError) -> Bool { error == .cannotComplete || error.rawValue == 1014 }

    /// 正常多屏恢复合并为同一事务。遇到过期 ID 时回滚整批，再分开提交其余屏。
    private static func enableRecorded(_ ids: [CGDirectDisplayID],
                                       enable: (CGDisplayConfigRef?, CGDirectDisplayID) -> CGError) -> CGError {
        let validIDs = ids.filter { $0 != kCGNullDirectDisplay && $0 != .max }
        guard !validIDs.isEmpty else { return ids.isEmpty ? .success : .illegalArgument }
        func submit(_ targets: [TransactionIdentity]) -> CGError {
            applyDisplayConfig { cfg in
                for target in targets {
                    guard target.stillMatches, VirtualDisplayIdentityPool.isPhysicalCandidate(target.id) else { return .illegalArgument }
                    let error = enable(cfg, target.id)
                    if error != .success { return error }
                }
                return .success
            }
        }
        let invalidIDError: CGError = validIDs.count == ids.count ? .success : .illegalArgument
        // 系统占位屏、伴侣虚拟屏或尚不可识别的 ID 留在记录里，等待原屏重新出现。
        let physical = validIDs.filter(VirtualDisplayIdentityPool.isPhysicalCandidate).map(TransactionIdentity.init)
        guard !physical.isEmpty else { return invalidIDError }
        let groupError = submit(physical)
        if groupError == .success { return invalidIDError }
        guard physical.count > 1, !isTimeout(groupError) else { return groupError }
        var firstError = CGError.success
        for target in physical {
            guard let snapshot = OutputSnapshot() else { return groupError }
            guard !snapshot.hasOutput(target.id) else { continue }
            let error = submit([target])
            if isTimeout(error) { return error }
            if firstError == .success { firstError = error }
        }
        return firstError == .success ? invalidIDError : firstError
    }
}
