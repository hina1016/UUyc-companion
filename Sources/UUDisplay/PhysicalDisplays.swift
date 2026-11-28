// 远程期间禁用物理屏（CGSConfigureDisplayEnabled 私有 API）及其兜底恢复
// 实测（macOS 27）：
//   - 禁用不受 .forAppOnly 约束，进程退出后不会自动恢复，必须由别的进程重新启用
//   - 被禁用的屏会从 CGGetOnlineDisplayList 中消失，所以禁用前必须先把 ID 写盘
//   - 物理屏全禁用且虚拟屏也移除时，系统会生成一块 1920×1080 占位屏；按 ID 重新启用即可恢复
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

    static var available: Bool { setEnabled != nil }

    static func canPresent(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(id) != 0 && CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay
            && (CGDisplayIsInHWMirrorSet(id) == 0 || CGDisplayPrimaryDisplay(id) == id)
    }

    /// 已被禁用、待恢复的物理屏记录
    static let markerURL = ConfigStore.dir.appendingPathComponent("disabled-displays.json")

    static var pending: [CGDirectDisplayID]? {
        guard let data = try? Data(contentsOf: markerURL),
              let ids = try? JSONDecoder().decode([CGDirectDisplayID].self, from: data), !ids.isEmpty else { return nil }
        return ids
    }

    // 主程序补关和看门狗恢复不能交错提交。锁文件独立于原子替换的 JSON，进程退出会释放锁。
    private static func withRecordLock(wait: Bool = true, _ operation: () -> CGError) -> CGError {
        let fd = open(markerURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failure }
        defer { close(fd) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { return .failure }
        return operation()
    }

    /// 须在后台队列调用；持锁后再次确认目标屏能独立显示，才对仍在线的物理屏记账并禁用。
    static func disable(_ ids: [CGDirectDisplayID], keeping display: CGDirectDisplayID, extendingRecord: Bool) -> CGError {
        withRecordLock {
            guard let setEnabled, canPresent(display) else { return .failure }
            let previous = pending
            guard !extendingRecord || previous != nil else { return .failure }
            let targets = ids.filter { $0 != display && CGDisplayIsOnline($0) != 0 }
            guard !targets.isEmpty else { return .failure }
            let merged = Set((previous ?? []) + targets).sorted()
            guard (try? JSONEncoder().encode(merged).write(to: markerURL, options: .atomic)) != nil else {
                Log.info("❌ 无法写入物理屏记录，放弃禁用")
                return .failure
            }
            return applyDisplayConfig { cfg in
                for id in targets {
                    let error = setEnabled(cfg, id, false)
                    if error != .success { return error }
                }
                return .success
            }
        }
    }

    /// 按记录重新启用物理屏；成功后删除记录。可在任意进程调用，重复调用无害
    @discardableResult
    static func restore(reason: String, waitForLock: Bool = true) -> CGError {
        withRecordLock(wait: waitForLock) { restoreRecorded(reason: reason) }
    }

    private static func restoreRecorded(reason: String) -> CGError {
        guard let ids = pending else { return .success }
        guard let setEnabled else { return .failure }
        let err = applyDisplayConfig { cfg in
            for id in ids {
                let error = setEnabled(cfg, id, true)
                if error != .success { return error }
            }
            return .success
        }
        if err == .success {
            try? FileManager.default.removeItem(at: markerURL)
            Log.info("✅ 已恢复物理屏 \(ids)（\(reason)）")
            return .success
        }
        Log.info("⚠️ 恢复物理屏失败 CGError=\(err.rawValue)（\(reason)），稍后重试")
        return err
    }
}
