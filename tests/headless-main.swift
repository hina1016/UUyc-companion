import Foundation

// 该可执行文件只链接真实控制器。屏幕状态、事务和运行时钟全部由测试提供。
struct HeadlessProfile: Codable, Equatable {
    struct Mode: Codable, Equatable { let summary: String }
    let hardwareID: Int
    let label: String
    let mode: Mode
}

enum HeadlessOutputState: Equatable { case unavailable, needsMode, needsBuiltinOff, ready, needsMirrorFollowerOff(Int) }

enum HeadlessHardware {
    static let screenA = HeadlessProfile(hardwareID: 11, label: "显示器", mode: .init(summary: "3840×2160"))
    static let screenB = HeadlessProfile(hardwareID: 22, label: "显示器", mode: .init(summary: "2560×1440"))
    static var attached: HeadlessProfile?
    static var output: HeadlessOutputState = .unavailable
    static var mirrorFollower = false
    static var captureBlockedByMirroring = false
    static var ownsBuiltin = false
    static var prepared: [HeadlessProfile] = []
    static var disabled: [HeadlessProfile] = []
    static var modeAfterUnmirroring: HeadlessOutputState = .ready

    static func reset() {
        attached = nil
        output = .unavailable
        mirrorFollower = false
        captureBlockedByMirroring = false
        ownsBuiltin = false
        prepared = []
        disabled = []
        modeAfterUnmirroring = .ready
    }

    static func capture() -> HeadlessProfile? { captureBlockedByMirroring ? nil : attached }
    static func isMirrorFollower(_ profile: HeadlessProfile) -> Bool { mirrorFollower }
    static func sameDisplay(_ a: HeadlessProfile, _ b: HeadlessProfile) -> Bool { a.hardwareID == b.hardwareID }
    static func resolve(_ saved: [HeadlessProfile]) -> HeadlessProfile? {
        guard let attached else { return nil }
        return saved.first { sameDisplay($0, attached) }
    }

    static func state(_ profile: HeadlessProfile) -> HeadlessOutputState {
        guard let attached, sameDisplay(profile, attached) else { return .unavailable }
        return output
    }

    static func prepare(_ profile: HeadlessProfile, after expected: HeadlessOutputState) -> Bool {
        prepared.append(profile)
        guard state(profile) == expected && expected == .needsMode else { return false }
        output = ownsBuiltin ? .ready : .needsBuiltinOff
        return true
    }

    static func disableBuiltin(_ profile: HeadlessProfile, after expected: HeadlessOutputState) -> Bool {
        disabled.append(profile)
        guard state(profile) == expected else { return false }
        ownsBuiltin = true
        output = modeAfterUnmirroring
        return true
    }

    static func restoreBuiltin() -> Bool {
        ownsBuiltin = false
        if output == .ready { output = .needsBuiltinOff }
        return true
    }
}

private final class Fixture {
    var time: TimeInterval = 100
    var context = HeadlessContext.local
    var holdTransactions = false
    var pending: [() -> Void] = []
    let directory: URL

    init(root: URL) throws {
        directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        HeadlessHardware.reset()
    }

    func controller() -> HeadlessController {
        HeadlessController(directory: directory, context: { self.context }, uptime: { self.time }) { allowed, work, done in
            let execute = { done(allowed() && work()) }
            if self.holdTransactions { self.pending.append(execute) } else { execute() }
        }
    }

    func advance(_ seconds: TimeInterval, _ controller: HeadlessController) {
        let end = time + seconds
        controller.tick()
        while time < end {
            time = min(time + 0.25, end)
            controller.tick()
        }
    }

    func flush() {
        let work = pending
        pending.removeAll()
        work.forEach { $0() }
    }
}

@main struct HeadlessTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try profileIsolation(root)
        try outputStability(root)
        try modeStability(root)
        try mirrorHandoff(root)
        try mirrorReadback(root)
        try cableRemoval(root)
        try cancelInFlight(root)
        try lostStabilityWhileQueued(root)
        try unplugReplugLocally(root)
        try manualCancelAfterRemembering(root)
        print("PASS: isolated headless profiles, stable output before disabling the built-in display, disconnect/wake, and cancellation")
    }

    private static func mirrorHandoff(_ root: URL) throws {
        for needsCorrection in [false, true] {
            let f = try Fixture(root: root)
            let c = f.controller()
            HeadlessHardware.attached = HeadlessHardware.screenA
            HeadlessHardware.output = .needsMirrorFollowerOff(144)
            HeadlessHardware.modeAfterUnmirroring = needsCorrection ? .needsMode : .ready
            c.setEnabled(true)
            c.disconnected()
            f.advance(7, c)
            HeadlessHardware.output = .needsMirrorFollowerOff(120)
            f.advance(7, c)
            precondition(HeadlessHardware.disabled.isEmpty && HeadlessHardware.prepared.isEmpty,
                         "同一外屏镜像中的实际模式变化后须重新核实八秒")
            f.advance(2, c)
            precondition(HeadlessHardware.disabled == [HeadlessHardware.screenA] && HeadlessHardware.prepared.isEmpty)
            f.advance(30, c)
            precondition(HeadlessHardware.disabled.count == 1 && HeadlessHardware.prepared.count == (needsCorrection ? 1 : 0),
                         "退出镜像后仅在系统没有选回已存模式时校正一次")
        }
    }

    private static func mirrorReadback(_ root: URL) throws {
        enum Result: CaseIterable { case transient, unavailable, unplugged, recoveredWhileQueued }
        for result in Result.allCases {
            let f = try Fixture(root: root)
            let c = f.controller()
            HeadlessHardware.attached = HeadlessHardware.screenA
            HeadlessHardware.output = .needsMirrorFollowerOff(144)
            HeadlessHardware.modeAfterUnmirroring = .unavailable
            c.setEnabled(true)
            c.disconnected()
            f.advance(8.25, c)
            precondition(HeadlessHardware.ownsBuiltin)
            if result == .unplugged { HeadlessHardware.attached = nil }
            f.advance(0.75, c)
            precondition(HeadlessHardware.ownsBuiltin == (result != .unplugged), "退出镜像后的短暂模式重配与真的拔线要分开处理")
            if result == .transient { HeadlessHardware.output = .ready }
            f.holdTransactions = result == .recoveredWhileQueued
            f.advance(2, c)
            if result == .recoveredWhileQueued {
                precondition(f.pending.count == 1)
                HeadlessHardware.output = .ready
                f.flush()
            }
            precondition(HeadlessHardware.ownsBuiltin == (result == .transient || result == .recoveredWhileQueued))
        }
    }

    private static func profileIsolation(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        precondition(!c.enabled)
        c.setEnabled(true)
        HeadlessHardware.attached = HeadlessHardware.screenB
        HeadlessHardware.output = .needsBuiltinOff
        c.wake()
        f.advance(40, c)
        precondition(HeadlessHardware.disabled.isEmpty && HeadlessHardware.prepared.isEmpty,
                     "首次启用时没有捕获配置，不能用后来出现的屏幕直接停内屏")

        HeadlessHardware.attached = HeadlessHardware.screenA
        c.setEnabled(true)
        c.remember()
        HeadlessHardware.attached = HeadlessHardware.screenB
        c.wake()
        f.advance(40, c)
        precondition(HeadlessHardware.disabled.isEmpty && HeadlessHardware.prepared.isEmpty,
                     "同名但没有保存的屏幕误用了另一个屏幕的配置")
        c.remember()

        for screen in [HeadlessHardware.screenB, HeadlessHardware.screenA] {
            HeadlessHardware.attached = screen
            HeadlessHardware.output = .needsMode
            HeadlessHardware.ownsBuiltin = false
            let reopened = f.controller()
            precondition(reopened.enabled, "重开丢失启用状态")
            reopened.disconnected()
            f.advance(45, reopened)
            precondition(HeadlessHardware.prepared.last == screen && HeadlessHardware.disabled.last == screen,
                         "断开后未从独立存储取回当前硬件对应的布局")
        }
    }

    private static func outputStability(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        HeadlessHardware.attached = HeadlessHardware.screenA
        HeadlessHardware.output = .needsBuiltinOff
        c.setEnabled(true)
        f.advance(20, c)
        precondition(HeadlessHardware.disabled.isEmpty, "开启功能本身不应立即关屏")
        c.wake()
        f.advance(7.75, c)
        precondition(HeadlessHardware.disabled.isEmpty, "外屏尚未稳定八秒就停了内屏")
        HeadlessHardware.output = .unavailable
        f.advance(1, c)
        precondition(HeadlessHardware.disabled.isEmpty)
        HeadlessHardware.output = .needsBuiltinOff
        f.advance(7.75, c)
        precondition(HeadlessHardware.disabled.isEmpty, "短暂掉线前的确认时间不能算入新的稳定期")
        f.advance(10, c)
        precondition(HeadlessHardware.disabled == [HeadlessHardware.screenA], "稳定后应当只提交一次停内屏")
        c.setEnabled(false)
        f.advance(25, c)
        precondition(!c.enabled && !HeadlessHardware.ownsBuiltin, "撤销开关应恢复由伴侣停用的内屏")
        c.disconnected()
        f.advance(25, c)
        precondition(HeadlessHardware.disabled.count == 1, "关闭后收到新的断开仍然停内屏")
    }

    private static func modeStability(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        HeadlessHardware.attached = HeadlessHardware.screenB
        HeadlessHardware.output = .needsMode
        c.setEnabled(true)
        f.context = .settling
        c.disconnected()
        f.advance(12, c)
        precondition(HeadlessHardware.prepared.isEmpty && HeadlessHardware.disabled.isEmpty,
                     "远程恢复尚未交接时，无头模式与恢复流程同时改了屏幕")
        f.context = .local
        let deadline = f.time + 30
        while HeadlessHardware.prepared.isEmpty && f.time < deadline { f.advance(0.25, c) }
        precondition(HeadlessHardware.prepared == [HeadlessHardware.screenB], "未应用记住的外屏模式")
        f.advance(7.75, c)
        precondition(HeadlessHardware.disabled.isEmpty, "外屏改模式后尚未稳定八秒就停了内屏")
        f.advance(10, c)
        precondition(HeadlessHardware.disabled == [HeadlessHardware.screenB])
    }

    private static func cableRemoval(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        HeadlessHardware.attached = HeadlessHardware.screenA
        HeadlessHardware.output = .needsBuiltinOff
        c.setEnabled(true)
        c.disconnected()
        f.advance(25, c)
        precondition(HeadlessHardware.ownsBuiltin)
        f.context = .asleep
        HeadlessHardware.attached = nil
        HeadlessHardware.output = .unavailable
        f.advance(25, c)
        precondition(HeadlessHardware.ownsBuiltin, "熄屏时不应强制亮起内屏")
        f.context = .locked
        c.wake()
        f.advance(5, c)
        precondition(!HeadlessHardware.ownsBuiltin, "拔线后应恢复自己停用的内屏，锁屏也要留出登录入口")
        HeadlessHardware.attached = HeadlessHardware.screenA
        HeadlessHardware.output = .needsBuiltinOff
        f.advance(25, c)
        precondition(HeadlessHardware.disabled.count == 1, "重新接线后尚未解锁就再次停用了内屏")
        f.context = .local
        f.advance(7.75, c)
        precondition(HeadlessHardware.disabled.count == 1, "把解锁前的时间计入了外屏稳定期")
    }

    private static func cancelInFlight(_ root: URL) throws {
        enum Cancellation: CaseIterable { case remote, sleep, lock, manual, switchOff }
        for action in Cancellation.allCases {
            let f = try Fixture(root: root)
            let c = f.controller()
            HeadlessHardware.attached = HeadlessHardware.screenA
            HeadlessHardware.output = .needsBuiltinOff
            c.setEnabled(true)
            f.holdTransactions = true
            c.disconnected()
            f.advance(25, c)
            precondition(!f.pending.isEmpty, "本用例需要真实到达异步提交边界")
            switch action {
            case .remote:
                f.context = .remote
                c.connected()
            case .sleep:
                f.context = .asleep
                c.tick()
            case .lock:
                f.context = .locked
                c.tick()
            case .manual: c.manualRestore()
            case .switchOff: c.setEnabled(false)
            }
            f.holdTransactions = false
            f.flush()
            f.advance(25, c)
            precondition(HeadlessHardware.disabled.isEmpty, "\(action) 后仍执行了旧会话的停屏事务")
        }
    }

    private static func lostStabilityWhileQueued(_ root: URL) throws {
        enum Interruption: CaseIterable { case lock, unplug }
        for interruption in Interruption.allCases {
            let f = try Fixture(root: root)
            let c = f.controller()
            HeadlessHardware.attached = HeadlessHardware.screenA
            HeadlessHardware.output = .needsBuiltinOff
            c.setEnabled(true)
            f.holdTransactions = true
            c.disconnected()
            f.advance(9, c)
            precondition(f.pending.count == 1 && HeadlessHardware.disabled.isEmpty)
            switch interruption {
            case .lock: f.context = .locked
            case .unplug: HeadlessHardware.attached = nil
            }
            f.advance(1, c) // 主线程观察到变化，显示事务仍然排队。
            f.context = .local
            HeadlessHardware.attached = HeadlessHardware.screenA
            c.tick()
            f.holdTransactions = false
            f.flush()
            precondition(HeadlessHardware.disabled.isEmpty, "\(interruption) 已打断稳定期，恢复后执行了过期事务")
            f.advance(7.75, c)
            precondition(HeadlessHardware.disabled.isEmpty, "\(interruption) 恢复后未重新等待八秒")
            f.advance(5, c)
            precondition(HeadlessHardware.disabled == [HeadlessHardware.screenA], "新稳定期完成后应重新提交一次")
        }
    }

    private static func unplugReplugLocally(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        HeadlessHardware.attached = HeadlessHardware.screenA
        HeadlessHardware.output = .needsBuiltinOff
        c.setEnabled(true)
        c.wake()
        f.advance(25, c)
        precondition(HeadlessHardware.ownsBuiltin && HeadlessHardware.disabled.count == 1)
        HeadlessHardware.attached = nil
        HeadlessHardware.output = .unavailable
        f.advance(4, c)
        precondition(!HeadlessHardware.ownsBuiltin, "本地外屏拔线后应优先恢复内屏")
        HeadlessHardware.attached = HeadlessHardware.screenA
        HeadlessHardware.output = .needsBuiltinOff
        f.advance(7.75, c)
        precondition(HeadlessHardware.disabled.count == 1, "重插的外屏还未稳定就停了内屏")
        f.advance(5, c)
        precondition(HeadlessHardware.disabled.count == 2 && HeadlessHardware.ownsBuiltin,
                     "重新插入已记住的外屏后应自动接管，不依赖额外的远控断开或系统唤醒")
    }

    private static func manualCancelAfterRemembering(_ root: URL) throws {
        let f = try Fixture(root: root)
        let c = f.controller()
        c.setEnabled(true)
        HeadlessHardware.attached = HeadlessHardware.screenB
        HeadlessHardware.output = .needsMode
        c.remember()
        c.disconnected()
        f.advance(5, c)
        c.manualRestore()
        c.wake()
        f.advance(25, c)
        precondition(HeadlessHardware.prepared.isEmpty && HeadlessHardware.disabled.isEmpty,
                     "手动恢复取消了等待，本地后续的唤醒不能重启已取消的会话")
        c.connected()
        c.disconnected()
        f.advance(30, c)
        precondition(HeadlessHardware.disabled == [HeadlessHardware.screenB], "新一轮远控断开后应继续使用已记住的配置")
    }
}
