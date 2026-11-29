import Foundation
import CoreFoundation

// 不访问真实 UU 或显示器，只替代 monitor 默认依赖。
enum UUReader {
    static var isTrusted: Bool { false }
    static func readControllers(sample: ControllerReadSample?) -> [String]? { nil }
}
enum Log { static func info(_ message: String) {} }

// 兼容旧 SDK 的 CFString 别名与新 SDK 的 CFRunLoopMode 包装类型。
private func runLoopMode(_ name: CFString, as type: CFString.Type) -> CFString { name }
private func runLoopMode<Mode: RawRepresentable>(_ name: CFString, as type: Mode.Type) -> Mode where Mode.RawValue == CFString {
    guard let mode = Mode(rawValue: name) else { preconditionFailure("Invalid run loop mode") }
    return mode
}

@main struct MonitorTests {
    static func checkIdleEvidence() {
        var time = Date()
        var trusted = true
        var overlay = false
        let lock = NSLock()
        var hasTable = false
        let monitor = UUMonitor(trusted: { trusted }, readControllers: { sample in
            lock.lock(); defer { lock.unlock() }
            if hasTable { sample?.record(.table) }
            return []
        }, hasOverlay: { overlay }, now: { time })
        func poll() {
            monitor.tick()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        precondition(!monitor.hasConfirmedIdle)
        poll()
        precondition(!monitor.hasConfirmedIdle, "其他窗口返回空数组不能确认本机无人被控")
        lock.lock(); hasTable = true; lock.unlock()
        time.addTimeInterval(2.1)
        poll()
        precondition(monitor.hasConfirmedIdle)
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
        precondition(!monitor.hasConfirmedIdle, "权限恢复后需重新读取被控表格")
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
