import Foundation
import CoreFoundation
import AppKit

// 不访问真实 UU 或显示器，只替代 monitor 默认依赖。
enum UUReader {
    static var app: NSRunningApplication? { nil }
    static var isTrusted: Bool { false }
    static func readControllers(sample: ControllerReadSample?) -> [String]? { nil }
}
enum Log { static func info(_ message: String) {} }

// 系统证据从两个后台读取器返回；时间、权限和事件计数只在主线程上推进。
private final class PowerFixture {
    private let lock = NSLock()
    private var names: [String]? = []
    private var noWindows = false
    private var completeAX = true
    private var power: UUSessionPower?
    private var delayedPower: (() -> Void)?
    private var delayedAX: (() -> Void)?
    var now = Date(timeIntervalSince1970: 1000)
    var trusted = true
    var overlay = false
    var begins = 0
    var ends = 0
    lazy var monitor: UUMonitor = {
        let m = UUMonitor(trusted: { [weak self] in self?.trusted == true }, readControllers: { [weak self] sample in
            guard let self else { return nil }
            let (result, wait) = lock.withLock {
                if self.names?.isEmpty == false { sample?.record(.table) }
                sample?.confirmedNoWindows = self.noWindows
                sample?.confirmedNoControllers = self.completeAX && self.names == []
                defer { self.delayedAX = nil }
                return (self.names, self.delayedAX)
            }
            wait?()
            return result
        }, hasOverlay: { [weak self] in self?.overlay == true }, now: { [weak self] in self?.now ?? .distantPast }, readPower: { [weak self] in
            guard let self else { return nil }
            precondition(!Thread.isMainThread, "不能在主线程查询系统电源断言")
            let (value, wait) = lock.withLock {
                defer { self.delayedPower = nil }
                return (self.power, self.delayedPower)
            }
            wait?()
            return value
        })
        m.onConnect = { [weak self] _ in self?.begins += 1 }
        m.onDisconnect = { [weak self] in self?.ends += 1 }
        return m
    }()

    func readNames(_ value: [String]?, confirmedNoWindows: Bool = false, complete: Bool = true) {
        lock.withLock {
            names = value
            noWindows = confirmedNoWindows
            completeAX = complete
        }
    }
    func readPower(_ held: Bool?, pid: pid_t = 81) {
        lock.withLock { power = held.map { UUSessionPower(serverPID: pid, held: $0) } }
    }
    func delayNextRead(power: Bool, until wait: @escaping () -> Void) {
        lock.withLock { if power { delayedPower = wait } else { delayedAX = wait } }
    }
    func tick(_ count: Int = 1) {
        for _ in 0..<count {
            now.addTimeInterval(0.5)
            monitor.tick()
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
    }
    func enterTableSession(held: Bool) {
        let previous = begins
        readPower(held)
        readNames(["平板"])
        tick(4)
        precondition(monitor.connected && begins == previous + 1)
    }
}

// 兼容旧 SDK 的 CFString 别名与新 SDK 的 CFRunLoopMode 包装类型。
private func runLoopMode(_ name: CFString, as type: CFString.Type) -> CFString { name }
private func runLoopMode<Mode: RawRepresentable>(_ name: CFString, as type: Mode.Type) -> Mode where Mode.RawValue == CFString {
    guard let mode = Mode(rawValue: name) else { preconditionFailure("Invalid run loop mode") }
    return mode
}

@main struct MonitorTests {
    private static func checkDelayedSessionPower() {
        for firstBinding in [true, false] {
            let f = PowerFixture()
            f.readPower(true)
            if firstBinding { f.readNames(["手机"]) }
            else { f.enterTableSession(held: true); f.readNames(nil); f.tick(4) }
            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            f.delayNextRead(power: true) {
                started.signal()
                precondition(release.wait(timeout: .now() + 3) == .success)
            }
            if !firstBinding { f.now.addTimeInterval(1.566) }
            f.tick()
            precondition(started.wait(timeout: .now() + 1) == .success && f.begins == 1)
            if firstBinding {
                f.readNames(nil)
                f.now.addTimeInterval(1.087)
                f.tick() // 首次电源回执还在途中，AX 缓存已过期，距连入 1.587 秒。
            }
            release.signal()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            f.tick(8)
            precondition(f.monitor.connected && f.ends == 0 && f.begins == 1,
                         "同轮在途的被控服务仍持有断言，不能撤屏重建")
            f.readNames(nil, confirmedNoWindows: true)
            f.readPower(false)
            f.tick(10)
            precondition(!f.monitor.connected && f.ends == 1 && f.monitor.observedLocalSession)
        }
    }

    private static func checkPowerBindingBoundaries() {
        let f = PowerFixture()
        f.readPower(false)
        f.readNames(["手机"])
        f.tick()
        f.readNames(nil, confirmedNoWindows: true)
        f.tick(2)
        f.readPower(true, pid: 82)
        f.tick(6)
        precondition(f.ends == 1 && !f.monitor.connected, "新进程不能借旧 PID 的首次入站时间保活")
        f.readPower(false, pid: 82)
        f.tick(10)
        precondition(!f.monitor.observedLocalSession)

        let next = PowerFixture()
        next.enterTableSession(held: true)
        next.readNames(nil)
        next.readPower(false)
        next.tick(8)
        precondition(next.ends == 1 && !next.monitor.observedLocalSession)
        next.now.addTimeInterval(30)
        next.readPower(true)
        next.tick(3)
        next.readPower(false)
        next.readNames(nil, confirmedNoWindows: true)
        next.tick(12)
        precondition(next.ends == 1 && !next.monitor.observedLocalSession,
                     "已断开后同 PID 再次持有断言，不能沿用之前的释放确认本地")
    }

    private static func checkSessionPowerTransitions() {
        let f = PowerFixture()
        f.readPower(true)
        f.tick(5)
        precondition(!f.monitor.connected && !f.monitor.observedLocalSession && f.begins == 0,
                     "没有入站连接证据时单独的防熄屏断言不能建屏")
        f.enterTableSession(held: true)
        f.readNames(nil)
        f.tick(8)
        precondition(f.monitor.connected && f.ends == 0, "已识别的同 PID 会话关掉所有 UU 窗口后仍需保活")
        f.readNames([]) // UU 仍运行，返回新鲜空数组，但始终未看见空的被控表格。
        f.readPower(false)
        f.tick(2)
        f.readPower(true)
        f.tick(5)
        precondition(f.monitor.connected && !f.monitor.observedLocalSession && f.begins == 1 && f.ends == 0,
                     "一秒钟的断言释放又持有不应拆屏重建")
        f.readPower(false)
        f.tick(10)
        precondition(!f.monitor.connected && f.ends == 1 && !f.monitor.hasConfirmedIdle && f.monitor.observedLocalSession,
                     "已识别的同 PID 服务持续释放断言，新鲜 AX 空数组应能确认返回本地")

        f.enterTableSession(held: true)
        f.readNames(nil, confirmedNoWindows: true)
        f.readPower(false)
        f.tick(10)
        precondition(!f.monitor.connected && f.ends == 2 && f.monitor.observedLocalSession,
                     "已成功读回 UU 没有主窗口，需与同 PID 的释放共同确认本地")
    }

    private static func checkUnprovenPowerRelease() {
        enum MissingProof: CaseIterable { case neverHeld, otherPID, trustLost, readFailed, staleRelease, staleAX, missingAX, partialAX, namedAX }
        for missing in MissingProof.allCases {
            let f = PowerFixture()
            f.enterTableSession(held: missing != .neverHeld)
            f.readNames([])
            if missing != .neverHeld {
                f.tick(5)
                precondition(f.monitor.connected)
            }
            switch missing {
            case .otherPID:
                f.readPower(true, pid: 82)
                f.tick(6) // 没有新表格或覆盖窗口可以把重启后的被控服务关联到这次入站会话。
                f.readPower(false, pid: 82)
            case .trustLost:
                f.trusted = false
                f.tick()
                f.readPower(false)
                f.trusted = true
            case .readFailed:
                f.readPower(nil)
                f.tick(4)
                f.readPower(false)
            case .staleRelease, .staleAX:
                let started = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                if missing == .staleAX { f.readNames(nil) }
                f.readPower(false)
                if missing == .staleAX {
                    f.tick(8) // 已经观察到释放，但仍缺本地窗口证据。
                    precondition(!f.monitor.observedLocalSession)
                    f.readNames([])
                }
                f.delayNextRead(power: missing == .staleRelease) {
                    started.signal()
                    precondition(release.wait(timeout: .now() + 3) == .success)
                }
                f.tick(missing == .staleAX ? 5 : 1)
                precondition(started.wait(timeout: .now() + 1) == .success)
                f.readNames(nil)
                if missing == .staleAX { f.tick(6) } else { f.now.addTimeInterval(3) }
                release.signal()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            case .missingAX:
                f.readNames(nil)
                f.readPower(false)
            case .partialAX:
                f.readNames([], complete: false)
                f.readPower(false)
            case .namedAX:
                f.readNames(["平板"])
                f.readPower(false)
            case .neverHeld:
                f.readPower(false)
            }
            f.tick(10)
            precondition(!f.monitor.observedLocalSession, "\(missing) 不能作为已回到本地桌面的证据")
        }
    }

    private static func checkOverlayLossAfterPowerFailure() {
        let f = PowerFixture()
        f.overlay = true
        f.readNames(nil)
        f.readPower(true)
        f.tick(4)
        f.overlay = false
        f.tick(6)
        precondition(f.monitor.connected && f.ends == 0, "仅靠本轮绑定的服务断言继续保活")
        f.readPower(nil)
        f.tick(8)
        precondition(!f.monitor.connected && f.ends == 1 && !f.monitor.observedLocalSession,
                     "已绑定服务的断言读失败后不能仅凭覆盖窗口消失确认本地")
    }

    static func checkIdleEvidence() {
        var time = Date()
        var trusted = true
        var overlay = false
        let lock = NSLock()
        var hasTable = false
        var completeAX = true
        var controllers: [String]? = []
        let monitor = UUMonitor(trusted: { trusted }, readControllers: { sample in
            lock.lock(); defer { lock.unlock() }
            if hasTable { sample?.record(.table) }
            sample?.confirmedNoControllers = completeAX && controllers == []
            return controllers
        }, hasOverlay: { overlay }, now: { time })
        func poll(after seconds: TimeInterval = 0) {
            time.addTimeInterval(seconds)
            monitor.tick()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        func setTable(_ names: [String]?, complete: Bool = true) {
            lock.lock(); defer { lock.unlock() }
            hasTable = names != nil
            controllers = names
            completeAX = complete
        }
        precondition(!monitor.hasConfirmedIdle)
        poll()
        precondition(!monitor.hasConfirmedIdle && !monitor.observedLocalSession, "其他窗口返回空数组不能确认本机无人被控")
        setTable([], complete: false)
        poll(after: 2.1)
        precondition(!monitor.hasConfirmedIdle && !monitor.observedLocalSession, "被控表格行读取失败不能作为空表确认本地")
        setTable([])
        poll(after: 2.1)
        precondition(monitor.hasConfirmedIdle && monitor.observedLocalSession, "新鲜的空被控表格确认本地会话")
        overlay = true
        precondition(!monitor.hasConfirmedIdle, "新出现的远控覆盖窗口立即使空表过时")
        overlay = false
        time.addTimeInterval(4.1)
        precondition(!monitor.hasConfirmedIdle)
        poll()
        precondition(monitor.hasConfirmedIdle)
        trusted = false
        poll()
        trusted = true
        precondition(!monitor.hasConfirmedIdle && !monitor.observedLocalSession, "撤销权限后必须丢弃先前的本地证据")

        setTable(["平板"])
        poll(after: 2.1)
        precondition(monitor.connected && !monitor.observedLocalSession)
        setTable(nil)
        poll(after: 2.1)
        precondition(!monitor.connected && !monitor.observedLocalSession, "仅依赖表格的远控丢失表格后，不能据此切换本地显示器")
        setTable([])
        poll(after: 2.1)
        precondition(monitor.observedLocalSession, "疑似断开的会话需由新鲜空表确认")

        setTable(nil)
        overlay = true
        poll(after: 2.1)
        precondition(monitor.connected && !monitor.observedLocalSession, "下一次连入必须丢弃旧的本地证据")
        overlay = false
        poll(after: 2.1)
        precondition(!monitor.connected && monitor.observedLocalSession, "已见过覆盖窗口的会话结束时，即使没有表格也能确认本地")
    }

    static func checkReadFrequency() {
        var time = Date()
        var overlay = true
        var trusted = true
        var reads = 0
        var names = ["平板"]
        let lock = NSLock()
        let monitor = UUMonitor(trusted: { trusted }, readControllers: { _ in
            lock.lock(); defer { lock.unlock() }
            reads += 1
            return names
        }, hasOverlay: { overlay }, now: { time })
        func poll(_ ticks: Int) {
            for _ in 0..<ticks {
                time.addTimeInterval(0.5)
                monitor.tick()
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            }
        }
        func count() -> Int { lock.lock(); defer { lock.unlock() }; return reads }
        var permissionChanges: [Bool] = []
        monitor.onTrustChange = { permissionChanges.append($0) }
        poll(8)
        precondition(monitor.connected && count() == 1, "统一规格的稳定连接每 4 秒读一次表格")
        monitor.hasDisplayExceptions = true
        poll(2)
        precondition(count() == 3)
        monitor.hasDisplayExceptions = false
        overlay = false
        poll(5)
        precondition(monitor.connected && count() == 8, "没有覆盖窗口时必须用表格持续保活")
        lock.lock(); names = []; lock.unlock()
        poll(6)
        precondition(!monitor.connected)
        let idleReads = count()
        poll(8)
        precondition(count() == idleReads + 2, "待机表格每 2 秒检查一次")
        lock.lock(); names = ["另一台平板"]; lock.unlock()
        poll(4)
        precondition(monitor.connected, "必须能从无窗口覆盖的待机状态发现表格连接")
        trusted = false
        poll(5)
        precondition(!monitor.connected && permissionChanges == [false])
        trusted = true
        poll(1)
        precondition(monitor.connected && permissionChanges == [false, true])
    }

    static func main() {
        checkDelayedSessionPower()
        checkPowerBindingBoundaries()
        checkSessionPowerTransitions()
        checkUnprovenPowerRelease()
        checkOverlayLossAfterPowerFailure()
        checkIdleEvidence()
        checkReadFrequency()
        let lock = NSLock()
        var reads = 0
        var overlay = true
        var connects = 0
        var disconnects = 0
        var pulses = 0
        let monitor = UUMonitor(trusted: { true }, readControllers: { _ in
            lock.lock(); reads += 1; lock.unlock()
            Thread.sleep(forTimeInterval: 3)
            return ["stale controller"]
        }, hasOverlay: { overlay })
        monitor.onConnect = { name in precondition(name == nil); connects += 1 }
        monitor.onDisconnect = { disconnects += 1 }
        monitor.start()
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in pulses += 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        precondition(connects == 1, "覆盖窗口检测不能等待 AX 返回")
        overlay = false
        RunLoop.main.run(until: Date().addingTimeInterval(1.9))
        precondition(disconnects == 1, "AX 阻塞时仍应按覆盖窗口缺席触发断开")
        lock.lock(); let count = reads; lock.unlock()
        precondition(count == 1, "AX 读取不能堆积或并发")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        precondition(connects == 1, "过期的 AX 结果不能重新触发连接")
        precondition(pulses >= 30, "AX 读取不能阻塞主线程")
        heartbeat.invalidate()
        // 尚未超过 AX 的 2 秒有效期也可能已经断开；旧名称不能触发第二次连入。
        let releaseRead = DispatchSemaphore(value: 0)
        var timestamp = Date()
        var oldOverlay = true
        var firstRead = true
        var observedNames: [String?] = []
        let crossSession = UUMonitor(trusted: { true }, readControllers: { _ in
            guard firstRead else { return [] }
            firstRead = false
            _ = releaseRead.wait(timeout: .now() + 3)
            return ["上一会话"]
        }, hasOverlay: { oldOverlay }, now: { timestamp })
        crossSession.onConnect = { observedNames.append($0) }
        crossSession.onDisconnect = { releaseRead.signal() }
        crossSession.start()
        oldOverlay = false
        timestamp.addTimeInterval(1.8)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        precondition(!crossSession.connected && observedNames == [nil])

        // 已在途的被动监测、随后撤销的识别、最新识别串行完成，只有最后一份能确认名称。
        let readStarted = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var sharedReads = 0 // 仅在 readerQueue 访问。
        let shared = UUMonitor(trusted: { true }, readControllers: { sample in
            sharedReads += 1
            let sequence = sharedReads
            if sequence <= 2 {
                precondition((sample == nil) == (sequence == 1))
                readStarted.signal()
                precondition(release.wait(timeout: .now() + 4) == .success)
            }
            sample?.record(.window)
            return ["read-\(sequence)"]
        }, hasOverlay: { true })
        shared.start()
        precondition(readStarted.wait(timeout: .now() + 1) == .success)
        shared.requestNameReads { _, _, _, _ in preconditionFailure("被动监测结果误入新请求") }
        release.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        precondition(readStarted.wait(timeout: .now() + 1) == .success)
        shared.cancelNameReads()
        var delivered: [[String]] = []
        shared.requestNameReads { sample, _, names, fresh in
            precondition(fresh && sample.stages.map(\.0) == [.window])
            delivered.append(names ?? [])
            shared.cancelNameReads()
        }
        release.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        precondition(delivered == [["read-3"]], "撤销前启动的读取不得确认新请求")

        // 模拟整轮已超过 2 秒：行也过期时拒绝，目标行刚读回时可确认仍在线的会话。
        var slowClock = Date()
        var activeAttempts = 0
        var accepted: [Bool] = []
        let slow = UUMonitor(trusted: { true }, readControllers: { sample in
            guard let sample else { return [] }
            activeAttempts += 1
            let rowStarted = ProcessInfo.processInfo.systemUptime - (activeAttempts == 1 ? 3 : 0.01)
            sample.recordName(rowStarted: rowStarted)
            return ["控制端"]
        }, hasOverlay: { true }, now: { slowClock.addTimeInterval(3); return slowClock })
        slow.onConnect = { _ in
            slow.requestNameReads { _, _, _, fresh in
                accepted.append(fresh)
                if fresh { slow.cancelNameReads() }
            }
        }
        slow.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        precondition(accepted == [false, true])
        slow.onConnect = nil
        // 操作指引的模态窗口中，连接监测和同样注册在 common modes 的心跳仍可运行。
        let mode = RunLoop.Mode("NSModalPanelRunLoopMode")
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), runLoopMode(mode.rawValue as CFString, as: CFRunLoopMode.self))
        var modalOverlay = true
        let modalMonitor = UUMonitor(trusted: { false }, hasOverlay: { modalOverlay })
        modalMonitor.start()
        precondition(modalMonitor.connected)
        var modalPulses = 0
        let commonHeartbeat = Timer(timeInterval: 0.05, repeats: true) { _ in modalPulses += 1 }
        RunLoop.main.add(commonHeartbeat, forMode: .common)
        modalOverlay = false
        let modalDeadline = Date().addingTimeInterval(1.9)
        while Date() < modalDeadline { RunLoop.main.run(mode: mode, before: modalDeadline) }
        precondition(!modalMonitor.connected && modalPulses >= 20, "操作指引显示时必须继续监测连接和维持心跳")
        commonHeartbeat.invalidate()
        print("PASS: blocked AX keeps main thread responsive; no overlapping reads; overlay disconnect; stale results; monitoring and common-mode heartbeat continue in modal guidance")
    }
}
