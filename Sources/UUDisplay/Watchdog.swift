// 看门狗：由 launchd 托管（KeepAlive）的独立进程，兜底恢复被禁用的物理屏
// 触发条件（存在禁用记录时）：主程序不在 / 心跳超时（卡死，先强杀再恢复）/ UU 已断开 5 秒
import CoreGraphics
import Foundation
import ServiceManagement

enum Watchdog {
    /// 旧版用 SMAppService 注册的标识，迁移时注销
    static let legacyLabel = "com.corndog.uudisplay.watchdog"
    /// 检查间隔（实测 1 秒间隔时 CPU 约 0.2%，改为 5 秒进一步降低开销，代价是恢复最多慢几秒）
    static let interval: TimeInterval = 5
    static let appMaxAge: TimeInterval = 10
    static let uuGoneLimit: TimeInterval = 5

    /// 心跳超时须大于检查间隔，留出一个间隔的余量
    static var isRunning: Bool { Heartbeat.alive(Heartbeat.watchdogURL, maxAge: interval * 2 + 2) }

    private static let assumeUU = ProcessInfo.processInfo.environment["UUDISPLAY_WATCHDOG_ASSUME_UU"] == "1"

    static func run() -> Never {
        try? FileManager.default.createDirectory(at: ConfigStore.dir, withIntermediateDirectories: true)
        Log.info("[看门狗] 启动 pid=\(getpid())")
        var uuGoneSince: Date?
        let appExecutable = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("UUDisplay")
        let sessionURL = ConfigStore.dir.appendingPathComponent("session.json")
        var lastHandoff: DisplayManager.InterruptedHandoff?
        var power = WatchdogDisplayPower()
        while true {
            autoreleasepool {
                Heartbeat.beat(Heartbeat.watchdogURL)
                let pending = PhysicalDisplays.pending != nil
                let headlessOwnsBuiltin = HeadlessHardware.ownsBuiltin
                guard pending || headlessOwnsBuiltin || FileManager.default.fileExists(atPath: sessionURL.path) else { lastHandoff = nil; uuGoneSince = nil; return }

                let uptime = ProcessInfo.processInfo.systemUptime
                if power.shouldWait(asleep: PhysicalDisplays.screensAsleep(), uptime: uptime, grace: appMaxAge) {
                    lastHandoff = nil
                    uuGoneSince = nil
                    return
                }
                let hb = Heartbeat.read(Heartbeat.appURL)
                let appExists = hb?.belongsToProcess(at: appExecutable) == true
                let appHealthy = appExists && (hb?.age ?? .infinity) < appMaxAge
                if appExists && !appHealthy && uptime < power.heartbeatGraceUntil { return }
                if !appHealthy {
                    // 本地模式的内屏有独立账本。正常的 UU 断开不触发这条恢复路径。
                    // 启用账本可能在撤屏前已经清空；只有本次交接中确实掉线的原屏才需要接手。
                    let handoff = DisplayManager.interruptedHandoff(at: sessionURL)
                    if let handoff, !appExists {
                        DisplayManager.finishInterruptedHandoff(handoff, after: lastHandoff, at: sessionURL)
                    }
                    lastHandoff = appExists ? nil : handoff
                    let missing = handoff?.missing.sorted() ?? []
                    guard pending || !missing.isEmpty || headlessOwnsBuiltin else { uuGoneSince = nil; return }
                    if appExists {
                        guard let latest = Heartbeat.read(Heartbeat.appURL), latest.pid == hb?.pid,
                              latest.age >= appMaxAge, latest.belongsToProcess(at: appExecutable) else { return }
                        Log.info("[看门狗] 主程序心跳超时 \(Int(latest.age)) 秒，强制结束 pid=\(latest.pid)")
                        kill(latest.pid, SIGKILL)
                    }
                    if headlessOwnsBuiltin { _ = HeadlessHardware.restoreBuiltin(waitForLock: false) }
                    let retained = handoff.map { DisplayManager.retainInterruptedHandoff($0, at: sessionURL) } ?? false
                    guard pending || retained else { return }
                    DisplayManager.restorePhysical(reason: "看门狗：主程序\(appExists ? "卡死" : "不在")", sessionURL: sessionURL, waitForLock: false)
                } else {
                    lastHandoff = nil
                    guard pending else { uuGoneSince = nil; return }
                    // 测试开关：假定 UU 一直连着，用于单独验证心跳超时。
                    let uu = assumeUU || hb?.reportsConnection == true || UUMonitor.overlayPresent()
                    uuGoneSince = uu ? nil : (uuGoneSince ?? Date())
                    let lease = AudioReconnectLease.read(from: AudioReconnectWindow.markerURL)
                    let displayOnline = lease.map {
                        CGDisplayIsOnline($0.displayID) == 1 && VirtualDisplayIdentityPool.isCompanionDisplay($0.displayID)
                    } ?? false
                    let shouldRestore = WatchdogRecoveryPolicy.shouldRestore(
                        appHealthy: appHealthy, appPID: hb?.pid,
                        uuGoneFor: uuGoneSince.map { Date().timeIntervalSince($0) },
                        lease: lease, heldDisplayOnline: displayOnline,
                        uptime: ProcessInfo.processInfo.systemUptime, disconnectLimit: uuGoneLimit)
                    if shouldRestore {
                        DisplayManager.restorePhysical(reason: "看门狗：UU 已断开但物理屏未恢复", sessionURL: sessionURL, waitForLock: false)
                    }
                }
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}

import CryptoKit

/// 看门狗的 LaunchAgent 安装（~/Library/LaunchAgents + launchctl）。
/// 不用 SMAppService.agent：自签证书（无 Team ID）签名时，BTM 生成的启动约束为空 cdhash 列表，
/// launchd 持续 spawn 失败（EX_CONFIG / OS_REASON_CODESIGNING）。
enum WatchdogAgent {
    static let label = "com.corndog.uudisplay.watchdog-agent"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var executable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/UUDisplayWatchdog") }
    private static var domain: String { "gui/\(getuid())" }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    static var isLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    private static func plistData(for executable: URL) throws -> Data {
        let image = try Data(contentsOf: executable, options: .mappedIfSafe)
        let fingerprint = Data(SHA256.hash(data: image)).base64EncodedString()
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, "--watchdog"],
            // 同路径覆盖安装也要重载已运行的旧助手；相同可执行文件生成相同配置。
            "EnvironmentVariables": ["UUDISPLAY_WATCHDOG_BUILD": fingerprint],
            "KeepAlive": true,
            // 被结束后最快 5 秒重新拉起（launchd 默认 10 秒），也避免反复崩溃时频繁重启
            "ThrottleInterval": 5,
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            // 让「登录项与扩展」把它显示为本 App（名称、图标），而不是一个陌生的可执行文件
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "com.corndog.uudisplay"],
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    /// 路径、助手构建或配置变化时重载；上次更新中断后，下一次启动继续加载。
    static func ensureInstalled() {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            Log.info("⚠️ 找不到看门狗可执行文件，跳过安装：\(executable.path)")
            return
        }
        migrateFromSMAppService()
        do {
            let data = try plistData(for: executable)
            if (try? Data(contentsOf: plistURL)) != data {
                try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                // 先卸旧进程再写新配置，否则卸载失败后下次启动会误以为已升级。
                if isLoaded {
                    let rc = launchctl(["bootout", "\(domain)/\(label)"])
                    if rc != 0 && isLoaded {
                        Log.info("⚠️ 旧版看门狗未能卸载（launchctl 返回 \(rc)），下次启动重试")
                        return
                    }
                }
                try data.write(to: plistURL, options: .atomic)
            }
        } catch {
            Log.info("⚠️ 无法准备看门狗加载配置：\(error)")
            return
        }
        if !isLoaded {
            let rc = launchctl(["bootstrap", domain, plistURL.path])
            Log.info(rc == 0 ? "✅ 看门狗已加载" : "⚠️ 看门狗加载失败（launchctl 返回 \(rc)），可能被「登录项与扩展」中的后台开关关闭")
        }
    }

    /// 停止本次登录中的看门狗，保留 LaunchAgent 配置（下次打开 App 或重新登录时恢复）
    static func stopForSession() {
        guard isLoaded else { return }
        launchctl(["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(at: Heartbeat.watchdogURL)
        Log.info("已停止本次登录中的看门狗")
    }

    /// 卸载：停止并移除 LaunchAgent（用户在设置里关闭看门狗，或从未开启）
    static func uninstall() {
        migrateFromSMAppService()
        let loaded = isLoaded
        if loaded { launchctl(["bootout", "\(domain)/\(label)"]) }
        let existed = FileManager.default.fileExists(atPath: plistURL.path)
        try? FileManager.default.removeItem(at: plistURL)
        if loaded || existed { Log.info("已卸载看门狗") }
        try? FileManager.default.removeItem(at: Heartbeat.watchdogURL)
    }

    /// 清理旧版 SMAppService 注册的看门狗（launchd 中仍在反复 spawn 失败）
    private static func migrateFromSMAppService() {
        guard launchctl(["print", "\(domain)/\(Watchdog.legacyLabel)"]) == 0 else { return }
        SMAppService.agent(plistName: "\(Watchdog.legacyLabel).plist").unregister { error in
            Log.info(error == nil ? "已注销旧版看门狗（SMAppService）" : "⚠️ 注销旧版看门狗：\(error!.localizedDescription)")
        }
        launchctl(["bootout", "\(domain)/\(Watchdog.legacyLabel)"])
    }
}
