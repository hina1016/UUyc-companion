import Foundation
import AVFoundation

// 编译实际 Coordinator 与重连状态机，替代 UU、显示器和用户配置，避免访问真实服务。
enum PhysicalDisplays { static var available = true }
final class OfflineDisplayRecovery {
    static var interaction: ((UInt32) -> Void)?
    static var whileDisconnected: (() -> Bool)?
    func request(_ ids: [UInt32], disconnectGeneration: Int, powerGeneration: Int, onInteraction: @escaping (UInt32) -> Void,
                 whileDisconnected: @escaping () -> Bool) {
        Self.interaction = onInteraction
        Self.whileDisconnected = whileDisconnected
    }
}
enum Log {
    static var timings: [String] = []
    static func info(_ message: String) {
        if message.hasPrefix("UU 识别计时") { timings.append(message) }
    }
}
final class AudioCaptureMonitor {
    var status = AudioCaptureStatus()
    var onChange: (() -> Void)?
    var refreshes = 0
    func refresh() { refreshes += 1 }
    func updateContext(connected: Bool, displayID: UInt32?, onlyVirtual: Bool) {
        status = AudioCaptureStatus(kind: !connected ? .disconnected : (onlyVirtual ? .unknown : .physicalScreens))
    }
}
enum UUReader {
    static var isTrusted = true
    static var names: [String]?
    static var tableVisible = false
    static func readControllers(sample: ControllerReadSample) -> [String]? {
        guard let names else { return nil }
        sample.record(.window)
        if tableVisible || !names.isEmpty { sample.record(.table) }
        if !names.isEmpty {
            sample.record(.remoteControlRow)
            sample.record(.name)
        }
        return names
    }
    static func showMainWindow() {}
}
final class UUMonitor {
    var connected = false
    var hasConfirmedIdle = false
    var onConnect: ((String?) -> Void)?
    var onDisconnect: (() -> Void)?
    var onTrustChange: ((Bool) -> Void)?
    var hasDisplayExceptions = false
    func start() {}
    private var readHandler: ((ControllerReadSample, TimeInterval, [String]?, Bool) -> Void)?
    func requestNameReads(_ handler: @escaping (ControllerReadSample, TimeInterval, [String]?, Bool) -> Void) { readHandler = handler }
    func cancelNameReads() { readHandler = nil }
    func finishRead(fresh: Bool = true) {
        let sample = ControllerReadSample()
        let names = UUReader.readControllers(sample: sample)
        readHandler?(sample, ProcessInfo.processInfo.systemUptime, fresh ? names : nil, fresh)
    }
}
final class DisplayManager {
    var powerGeneration = 0
    var screensAsleep = false
    var onChange: (() -> Void)?
    var recoverOfflineDisplays: ([UInt32]) -> Void = { _ in }
    var nativeRecoveryTargets: [UInt32] = []
    func nativeRecoveryStarted(for id: UInt32) { nativeRecoveryTargets.append(id) }
    var canDisableForConnection: () -> Bool = { true }
    var shouldDisablePhysical: () -> Bool = { false }
    var queued: DeviceConfig?
    var deferCreation = false
    var current: DeviceConfig?
    var activeDisplayID: UInt32?
    var physicalOff = false
    var displacedOutputs = false
    var hasManagedDisplaysToRestore: Bool { physicalOff || displacedOutputs }
    var wedged = false
    var recoveryNeedsRestart = false
    var isSettled = true
    var creations = 0
    var removals = 0
    var isActive: Bool { current != nil }
    var modeMatchesConfiguration: Bool { isActive }
    var canRetainForReconnect: Bool { isActive && isSettled && !wedged }
    var onlyVirtualDisplaysOnline: Bool { isActive && hasManagedDisplaysToRestore }
    func recoverIfNeeded() {}
    func matches(_ cfg: DeviceConfig) -> Bool {
        current?.width == cfg.width && current?.height == cfg.height && current?.hiDPI == cfg.hiDPI
    }
    func create(_ cfg: DeviceConfig) {
        if deferCreation { queued = cfg; return }
        if matches(cfg) { current = cfg; return }
        creations += 1
        current = cfg
        activeDisplayID = UInt32(creations)
        physicalOff = shouldDisablePhysical()
        onChange?()
    }
    func remove(endingSession: Bool = true, forRemoteDisconnect: Bool = false, completion: (() -> Void)? = nil) {
        removals += 1
        queued = nil
        current = nil
        activeDisplayID = nil
        physicalOff = false
        onChange?()
        completion?()
    }
    func restorePhysicalNow(override: Bool = true) { physicalOff = false; onChange?() }
    func disablePhysicalIfNeeded() { physicalOff = true; onChange?() }
}

private final class Clock {
    var uptime: TimeInterval = 100
    var tasks: [(TimeInterval, () -> Void)] = []
    func advance(_ seconds: TimeInterval) {
        let target = uptime + seconds
        while let index = tasks.indices.min(by: { tasks[$0].0 < tasks[$1].0 }), tasks[index].0 <= target {
            let (time, work) = tasks.remove(at: index)
            uptime = time
            work()
        }
        uptime = target
    }
}

private final class TestSoundPlayer: AudioTestSoundPlaying {
    enum Failure: Error { case unavailable }
    var onFinish: ((Bool) -> Void)?
    var plays = 0
    var stops = 0
    var fails = false
    func play() throws {
        plays += 1
        if fails { throw Failure.unavailable }
    }
    func stop() { stops += 1 }
}

private final class Fixture {
    let clock = Clock()
    let marker: URL
    let window: AudioReconnectWindow
    let coordinator: Coordinator
    let store: ConfigStore
    init(directory: URL, writable: Bool = true) throws {
        let path = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        marker = writable ? path.appendingPathComponent("lease.json") : path
        let clock = self.clock
        window = AudioReconnectWindow(url: marker, pid: 123,
            now: { clock.uptime }, schedule: { delay, work in clock.tasks.append((clock.uptime + delay, work)) })
        store = ConfigStore(directory: path)
        store.config = AppConfig(devices: [
            DeviceConfig(name: "iPad", kind: .tablet, width: 2360, height: 1640),
            DeviceConfig(name: "phone", kind: .phone, width: 2400, height: 1080),
            DeviceConfig(name: "computer", kind: .computer, width: 0, height: 0)
        ], disablePhysical: true)
        UUReader.names = nil
        coordinator = Coordinator(store: store, audioReconnect: window, now: { Date(timeIntervalSince1970: clock.uptime) })
        coordinator.start()
        connect("iPad")
    }
    func connect(_ name: String) {
        coordinator.monitor.connected = true
        coordinator.simulatedName = name
        coordinator.handleConnect()
    }
    func disconnect() {
        coordinator.monitor.connected = false
        coordinator.simulatedName = nil
        coordinator.handleDisconnect()
    }
    func arm() {
        precondition(coordinator.audioRecoveryStatus.available)
        coordinator.beginAudioRecovery()
        precondition(window.isArmed && window.remainingSeconds == 15)
    }
}

@main struct AudioRecoveryTests {
    static func checkControllerReadTiming() {
        var now: TimeInterval = 100
        let timing = ControllerReadTiming(uptime: { now })
        Log.timings = []
        now = 101
        timing.beginRead() // 窗口还没打开，这两秒只进入无名读取的总计。
        now = 103
        timing.endRead()
        now = 105
        timing.beginRead()
        now = 106
        timing.record(.window)
        now = 107.5
        timing.record(.remoteControlRow) // 这一轮有行标记，仍无名称。
        precondition(Log.timings.last?.contains("已完成的无名读取 1 次，累计 2.000 秒") == true)
        precondition(Log.timings.last?.contains("窗口可读后 1.500 秒（读取 1.500 秒，读取外间隔 0.000 秒）") == true)
        now = 108
        timing.endRead()
        now = 112
        let timeout = timing.timeoutSummary()
        precondition(timeout.contains("无名读取 2 次，累计 5.000 秒") && timeout.contains("读取 2.000 秒，读取外间隔 4.000 秒"))
        now = 114
        timing.beginRead()
        now = 116
        timing.record(.remoteControlRow)
        timing.record(.name)
        precondition(Log.timings.count == 3)
        precondition(Log.timings.last?.contains("无名读取 2 次，累计 5.000 秒") == true)
        precondition(Log.timings.last?.contains("窗口可读后 10.000 秒（读取 4.000 秒，读取外间隔 6.000 秒）") == true)
        now = 117
        timing.endRead()
        precondition(timing.timeoutSummary().isEmpty)
        Log.timings = []
    }

    static func main() throws {
        checkControllerReadTiming()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 进程重启后，仍应能恢复上一轮留下的多块屏。须先取得本轮已无入站连接的证据。
        let restarted = Coordinator(store: ConfigStore(directory: root))
        restarted.start()
        restarted.display.recoverOfflineDisplays([41, 87])
        precondition(OfflineDisplayRecovery.whileDisconnected?() != true)
        restarted.monitor.hasConfirmedIdle = true
        restarted.display.recoverOfflineDisplays([41, 87])
        precondition(OfflineDisplayRecovery.whileDisconnected?() == true, "重启后读到空的被控表格仍未获准恢复原屏")
        let beforeSleep = OfflineDisplayRecovery.whileDisconnected
        restarted.display.screensAsleep = true
        restarted.display.powerGeneration += 1
        precondition(beforeSleep?() == false)
        restarted.display.screensAsleep = false
        restarted.display.powerGeneration += 1
        precondition(beforeSleep?() == false)
        restarted.display.recoverOfflineDisplays([41, 87])
        let startupRecovery = OfflineDisplayRecovery.whileDisconnected
        restarted.monitor.connected = true
        precondition(startupRecovery?() == false)
        restarted.monitor.connected = false
        restarted.handleDisconnect()
        precondition(startupRecovery?() == false)
        OfflineDisplayRecovery.interaction = nil
        OfflineDisplayRecovery.whileDisconnected = nil

        // 选择器的异步通知只能延长发起它的普通断开；重连和下一次断开都会使旧通知失效。
        let handoff = try Fixture(directory: root)
        handoff.disconnect()
        handoff.coordinator.display.recoverOfflineDisplays([5])
        guard let firstInteraction = OfflineDisplayRecovery.interaction else { preconditionFailure("应安装原生恢复回调") }
        firstInteraction(5)
        handoff.connect("iPad")
        firstInteraction(5)
        handoff.disconnect()
        firstInteraction(5)
        precondition(handoff.coordinator.display.nativeRecoveryTargets == [5])
        handoff.coordinator.display.recoverOfflineDisplays([5])
        OfflineDisplayRecovery.interaction?(5)
        precondition(handoff.coordinator.display.nativeRecoveryTargets == [5, 5])
        OfflineDisplayRecovery.interaction = nil

        let displaced = try Fixture(directory: root)
        displaced.coordinator.display.physicalOff = false
        displaced.coordinator.display.displacedOutputs = true
        precondition(displaced.coordinator.audioRecoveryStatus.available, "建虚拟屏时已离线的实体屏也属于这次独占")
        displaced.disconnect()
        precondition(displaced.coordinator.statusText.contains("恢复"), "还有待恢复的屏时不应显示待机")

        // 解码内置音频但不播放到真实设备；测试播放与连接/恢复状态相互独立。
        let tone = AudioTestTone.waveData()
        let decoded = try AVAudioPlayer(data: tone, fileTypeHint: AVFileType.wav.rawValue)
        precondition(abs(decoded.duration - 4) < 0.01 && decoded.numberOfChannels == 2)
        precondition(tone.count == 44 + 4 * 44_100 * 4)
        var hasSignal = false
        for offset in stride(from: 44, to: tone.count, by: 4) {
            precondition(tone[offset] == tone[offset + 2] && tone[offset + 1] == tone[offset + 3])
            if tone[offset] != 0 || tone[offset + 1] != 0 { hasSignal = true }
        }
        precondition(hasSignal, "测试音必须包含可听信号，且左右声道均可试听")
        let sound = TestSoundPlayer()
        let soundClock = Clock()
        var soundRecovery = AudioRecoveryStatus(available: true)
        var soundCapture = AudioCaptureStatus(kind: .suspected)
        let soundModel = AudioRecoveryGuideModel(
            recoveryStatus: { soundRecovery }, captureStatus: { soundCapture },
            onStart: { soundRecovery = AudioRecoveryStatus(remainingSeconds: 15) },
            onStop: {}, onRefresh: {}, testSoundPlayer: sound, uptime: { soundClock.uptime })
        precondition(sound.plays == 0 && soundModel.canPlayTestSound)
        soundModel.playTestSound()
        let oldCompletion = sound.onFinish
        soundModel.playTestSound() // 播放中重复点击不会叠加声音。
        precondition(sound.plays == 1 && soundModel.testSoundState == .playing)
        soundClock.advance(1.2)
        soundModel.refresh()
        precondition(soundModel.testSoundRemainingSeconds == 3)
        soundModel.stopTestSound()
        precondition(sound.stops == 1 && soundModel.testSoundState == .stopped)
        soundModel.playTestSound()
        oldCompletion?(true)
        precondition(soundModel.testSoundState == .playing, "旧播放回调不能影响新的试听")
        sound.onFinish?(true)
        precondition(soundModel.testSoundState == .finished && soundModel.capture.kind == .suspected)
        precondition(soundModel.testSoundMessage.contains("如果控制设备听到了"))
        soundModel.playTestSound()
        soundModel.startRecovery()
        precondition(soundModel.testSoundState == .stopped && !soundModel.canPlayTestSound)
        let playsBeforeWaiting = sound.plays
        soundModel.playTestSound()
        precondition(sound.plays == playsBeforeWaiting)
        soundRecovery = AudioRecoveryStatus(available: true, outcome: .reconnected)
        soundModel.refresh()
        precondition(sound.plays == playsBeforeWaiting, "重连完成不自动播放")
        soundModel.playTestSound()
        soundCapture = AudioCaptureStatus(kind: .disconnected)
        soundModel.refresh()
        precondition(soundModel.testSoundState == .stopped && !soundModel.canPlayTestSound)
        soundCapture = AudioCaptureStatus(kind: .unknown)
        soundModel.playTestSound()
        soundModel.stopUpdating() // 与实际窗口关闭共用清理入口。
        precondition(soundModel.testSoundState == .stopped && sound.onFinish == nil)
        sound.fails = true
        soundModel.playTestSound()
        precondition(soundModel.testSoundState == .failed && soundModel.testSoundRemainingSeconds == 0)
        sound.fails = false
        soundModel.playTestSound()
        sound.onFinish?(false)
        precondition(soundModel.testSoundState == .failed && soundModel.canPlayTestSound)

        let normal = try Fixture(directory: root)
        normal.disconnect()
        precondition(normal.coordinator.display.removals == 1 && !normal.coordinator.display.isActive)

        // 查看和重复打开均不计时；开始后模型继续存在并更新步骤。
        let cancelledGuide = try Fixture(directory: root)
        cancelledGuide.coordinator.requestAudioRecovery()
        cancelledGuide.clock.advance(20)
        precondition(!cancelledGuide.window.isArmed && cancelledGuide.coordinator.display.removals == 0)
        let guideClock = Clock()
        let guideMarker = root.appendingPathComponent("guide-lease.json")
        let guideWindow = AudioReconnectWindow(url: guideMarker, pid: 123, now: { guideClock.uptime },
            schedule: { delay, work in guideClock.tasks.append((guideClock.uptime + delay, work)) })
        let guideCapture = AudioCaptureMonitor()
        let guideStore = ConfigStore(directory: root)
        guideStore.config.disablePhysical = true
        let guideCoordinator = Coordinator(store: guideStore, audioReconnect: guideWindow, audioCapture: guideCapture)
        var guideModel: AudioRecoveryGuideModel?
        guideCoordinator.onShowAudioRecovery = {
            if guideModel == nil {
                guideModel = AudioRecoveryGuideModel(
                    recoveryStatus: { guideCoordinator.audioRecoveryStatus },
                    captureStatus: { guideCoordinator.audioCaptureStatus },
                    onStart: { guideCoordinator.beginAudioRecovery() },
                    onStop: { guideCoordinator.stopAudioRecovery() },
                    onRefresh: { guideCoordinator.refreshAudioCapture() })
            }
        }
        guideCoordinator.start()
        guideCoordinator.simulatedName = "iPad"
        guideCoordinator.handleConnect()
        guideCoordinator.requestAudioRecovery()
        guideClock.advance(40)
        precondition(!guideWindow.isArmed && !FileManager.default.fileExists(atPath: guideMarker.path))
        guideModel?.startRecovery()
        precondition(guideWindow.remainingSeconds == 15 && guideWindow.lease?.startedAt == 140)
        let originalModel = guideModel
        guideCoordinator.requestAudioRecovery()
        precondition(guideModel === originalModel && guideWindow.remainingSeconds == 15)
        guideClock.advance(2)
        guideModel?.refresh()
        precondition(guideModel?.recovery.remainingSeconds == 13 && guideModel?.recovery.activeStep == 0)
        guideCapture.status = AudioCaptureStatus(kind: .suspected)
        guideModel?.refresh()
        precondition(guideModel?.capture.kind == .suspected)
        guideModel?.refreshCapture()
        precondition(guideCapture.refreshes == 1)
        guideModel?.stopRecovery()
        precondition(!guideWindow.isArmed && guideModel?.recovery.outcome == .cancelled)
        guideCoordinator.shutdown {}
        let changedDuringGuide = Coordinator(store: guideStore, audioReconnect: guideWindow)
        changedDuringGuide.start()
        changedDuringGuide.simulatedName = "iPad"
        changedDuringGuide.handleConnect()
        let changedModel = AudioRecoveryGuideModel(
            recoveryStatus: { changedDuringGuide.audioRecoveryStatus }, captureStatus: { AudioCaptureStatus() },
            onStart: { changedDuringGuide.beginAudioRecovery() }, onStop: {}, onRefresh: {})
        PhysicalDisplays.available = false
        changedModel.startRecovery()
        precondition(!guideWindow.isArmed && !changedModel.recovery.available)
        PhysicalDisplays.available = true
        changedDuringGuide.shutdown {}

        let reconnect = try Fixture(directory: root)
        var remoteEvents: [String] = []
        reconnect.coordinator.onRemoteBegan = { remoteEvents.append("began") }
        reconnect.coordinator.onRemoteEnded = { remoteEvents.append("ended") }
        reconnect.arm()
        precondition(reconnect.coordinator.audioRecoveryStatus.instruction?.contains("第 1 步") == true)
        let original = reconnect.coordinator.display.activeDisplayID
        let lease = reconnect.window.lease!
        reconnect.coordinator.handleConnect() // 同一连接的名称刷新不能提前清除窗口。
        precondition(reconnect.window.isArmed)
        reconnect.clock.advance(3)
        reconnect.coordinator.beginAudioRecovery()
        precondition(reconnect.window.lease == lease && reconnect.window.remainingSeconds == 12)
        reconnect.disconnect()
        precondition(reconnect.coordinator.display.removals == 0 && reconnect.coordinator.display.physicalOff)
        precondition(remoteEvents == ["ended"] && reconnect.coordinator.holdingAudioReconnect,
                     "声音恢复保留屏幕时仍须报告一次断开，并阻止本地策略接管")
        precondition(reconnect.coordinator.audioRecoveryStatus.waitingForReconnect)
        precondition(reconnect.coordinator.audioRecoveryStatus.instruction?.contains("第 2 步") == true)
        reconnect.clock.advance(3)
        reconnect.connect("iPad")
        precondition(reconnect.coordinator.display.activeDisplayID == original && reconnect.coordinator.display.creations == 1)
        precondition(remoteEvents == ["ended", "began"] && !reconnect.coordinator.holdingAudioReconnect)
        precondition(!reconnect.window.isArmed && !FileManager.default.fileExists(atPath: reconnect.marker.path))
        precondition(reconnect.coordinator.audioRecoveryStatus.instruction?.contains("第 3 步") == true)
        reconnect.coordinator.handleConnect()
        precondition(reconnect.coordinator.audioRecoveryStatus.instruction?.contains("第 3 步") == true)
        reconnect.clock.advance(20) // 已取消的到期回调不能拆掉新会话的屏幕。
        precondition(reconnect.coordinator.display.removals == 0)
        reconnect.disconnect()
        precondition(reconnect.coordinator.display.removals == 1)
        precondition(remoteEvents == ["ended", "began", "ended"], "名称刷新或普通断开重复通知")

        let manual = try Fixture(directory: root)
        var localRestores = 0
        manual.coordinator.onRestoreLocalDisplays = { localRestores += 1 }
        manual.coordinator.restorePhysical()
        precondition(localRestores == 1, "快捷键与设置共用的恢复入口必须恢复本地显示器")
        manual.coordinator.setPaused(true)
        precondition(localRestores == 2, "暂停自动调整必须取消本地无头模式")
        manual.coordinator.setPaused(false)
        precondition(localRestores == 2, "取消暂停不能再次触发手动恢复")

        let timeout = try Fixture(directory: root)
        timeout.arm()
        timeout.disconnect()
        timeout.clock.advance(14.99)
        precondition(timeout.coordinator.display.removals == 0)
        timeout.clock.advance(0.01)
        precondition(timeout.coordinator.display.removals == 1 && !timeout.window.isArmed)
        timeout.connect("iPad")
        precondition(timeout.coordinator.display.creations == 2)

        let unchanged = try Fixture(directory: root)
        unchanged.arm()
        unchanged.clock.advance(15) // 未实际断开时只清除窗口，不调整显示器。
        precondition(!unchanged.window.isArmed && unchanged.coordinator.display.removals == 0)

        let changed = try Fixture(directory: root)
        changed.arm()
        changed.disconnect()
        changed.connect("phone")
        precondition(!changed.window.isArmed && changed.coordinator.display.creations == 2)
        precondition(changed.coordinator.display.current?.name == "phone")

        let unknown = try Fixture(directory: root)
        unknown.arm()
        unknown.disconnect()
        UUReader.names = ["unknown"]
        unknown.coordinator.monitor.connected = true
        unknown.coordinator.handleConnect()
        unknown.coordinator.monitor.finishRead()
        precondition(!unknown.window.isArmed && unknown.coordinator.display.current?.preset == unknown.store.config.defaultDisplayPreset)
        UUReader.names = nil

        let revoked = try Fixture(directory: root)
        revoked.arm()
        revoked.disconnect()
        revoked.coordinator.monitor.onTrustChange?(false)
        precondition(!revoked.window.isArmed && !revoked.coordinator.display.physicalOff)

        let delayedName = try Fixture(directory: root)
        delayedName.arm()
        delayedName.disconnect()
        delayedName.coordinator.monitor.connected = true
        delayedName.coordinator.handleConnect()
        precondition(delayedName.coordinator.audioRecoveryStatus.confirmingReconnect)
        delayedName.clock.advance(15)
        precondition(!delayedName.coordinator.display.isActive)

        let cancelActions: [(Coordinator) -> Void] = [
            { $0.restorePhysical() }, { $0.setPaused(true) }, { $0.setDisablePhysical(false) },
            { $0.shutdown {} }
        ]
        for action in cancelActions {
            let fixture = try Fixture(directory: root)
            fixture.arm()
            fixture.disconnect()
            action(fixture.coordinator)
            precondition(!fixture.window.isArmed && !fixture.coordinator.display.isActive)
            let removals = fixture.coordinator.display.removals
            fixture.clock.advance(20)
            precondition(fixture.coordinator.display.removals == removals)
        }
        let warm = try Fixture(directory: root)
        warm.disconnect()
        warm.store.config.connectionPreset = warm.store.config.devices[0].preset
        warm.store.config.devices = [warm.store.config.devices[0]]
        let session = warm.coordinator
        session.monitor.connected = true
        session.monitor.onConnect?(nil)
        let defaultID = session.display.activeDisplayID
        precondition(defaultID != nil && session.display.physicalOff && session.controllerName == nil)
        warm.clock.advance(31)
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        precondition(session.display.activeDisplayID == defaultID)
        session.monitor.onConnect?("未登记控制端")
        precondition(session.controllerName == "未登记控制端" && session.display.activeDisplayID == defaultID)
        let withoutException = warm.store.config
        warm.store.config.devices[0].displayPolicy = .unmanaged
        session.configChanged(previous: withoutException)
        precondition(session.monitor.hasDisplayExceptions && session.controllerName == nil)
        UUReader.names = ["iPad"]
        session.monitor.finishRead(fresh: false)
        precondition(session.display.activeDisplayID == defaultID)
        session.monitor.finishRead()
        precondition(session.controllerName == "iPad" && !session.display.isActive)
        let creations = session.display.creations
        session.monitor.onConnect?("未登记控制端")
        precondition(!session.display.isActive, "设备切换时不要重放连接默认")
        UUReader.names = ["未登记控制端"]
        session.monitor.finishRead()
        precondition(session.display.creations == creations + 1 && session.display.current?.preset == warm.store.config.defaultDisplayPreset)
        warm.disconnect()
        UUReader.names = nil
        session.monitor.connected = true
        session.monitor.onConnect?(nil)
        session.monitor.finishRead()
        let beforeTimeout = session.display.activeDisplayID
        warm.clock.advance(31)
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        precondition(beforeTimeout != nil && session.display.activeDisplayID == beforeTimeout)
        session.monitor.onConnect?("iPad")
        UUReader.names = ["iPad"]
        session.monitor.finishRead()
        precondition(!session.display.isActive, "超时后仍接受新鲜例外")
        warm.disconnect()
        UUReader.isTrusted = false
        session.monitor.connected = true
        session.monitor.onConnect?(nil)
        precondition(!session.display.isActive)
        UUReader.isTrusted = true
        session.monitor.onTrustChange?(true)
        precondition(session.display.isActive)
        session.setPaused(true)
        session.monitor.finishRead()
        precondition(!session.display.isActive)
        session.setPaused(false)
        precondition(session.display.isActive)
        session.shutdown {}
        session.monitor.finishRead()
        session.monitor.onConnect?(nil)
        precondition(!session.display.isActive)

        let grouped = try Fixture(directory: root)
        let prior = grouped.store.config
        grouped.store.config.mobilePreset = DisplayPreset(width: 3008, height: 1692, hiDPI: true)
        grouped.coordinator.configChanged(previous: prior)
        precondition(grouped.coordinator.display.creations == 1, "Unrelated group change rebuilt an override")
        let custom = grouped.store.config
        grouped.store.config.devices[0].displayPolicy = .group
        grouped.coordinator.configChanged(previous: custom)
        precondition(grouped.coordinator.display.current?.desktopWidth == 1504)
        grouped.arm()
        grouped.disconnect()
        let beforeOtherGroup = grouped.store.config
        grouped.store.config.computerPreset = DisplayPreset(width: 1920, height: 1080, hiDPI: false)
        grouped.coordinator.configChanged(previous: beforeOtherGroup)
        precondition(grouped.window.isArmed, "Editing unrelated defaults cancelled reconnect")
        grouped.connect("iPad")
        precondition(!grouped.window.isArmed && grouped.coordinator.display.creations == 2)
        grouped.connect("computer")
        precondition(grouped.coordinator.display.current?.width == 1920)
        grouped.arm()
        grouped.disconnect()
        let beforeDisabling = grouped.store.config
        grouped.store.config.unmanagedGroups = [.computer]
        grouped.coordinator.configChanged(previous: beforeDisabling)
        precondition(!grouped.window.isArmed && !grouped.coordinator.display.isActive)

        let queued = try Fixture(directory: root)
        queued.disconnect()
        queued.store.config.computerPreset = DisplayPreset(width: 2560, height: 1440, hiDPI: false)
        queued.coordinator.display.deferCreation = true
        queued.connect("computer")
        precondition(queued.coordinator.display.queued != nil && !queued.coordinator.display.isActive)
        let enabled = queued.store.config
        queued.store.config.unmanagedGroups = [.computer]
        queued.coordinator.configChanged(previous: enabled)
        precondition(queued.coordinator.display.queued == nil && !queued.coordinator.display.physicalOff)

        let sharedSize = try Fixture(directory: root)
        sharedSize.store.config.computerPreset = sharedSize.store.config.devices[0].preset
        sharedSize.connect("computer")
        precondition(sharedSize.coordinator.display.current?.name == "computer")
        sharedSize.arm()
        sharedSize.disconnect()
        let beforePad = sharedSize.store.config
        sharedSize.store.config.devices[0].displayPolicy = .unmanaged
        sharedSize.coordinator.configChanged(previous: beforePad)
        precondition(sharedSize.window.isArmed && sharedSize.coordinator.display.isActive)
        let beforeComputer = sharedSize.store.config
        sharedSize.store.config.unmanagedGroups = [.computer]
        sharedSize.coordinator.configChanged(previous: beforeComputer)
        precondition(!sharedSize.window.isArmed && !sharedSize.coordinator.display.isActive)

        let wedged = try Fixture(directory: root)
        wedged.arm()
        wedged.disconnect()
        wedged.coordinator.display.wedged = true
        wedged.coordinator.display.onChange?()
        precondition(!wedged.window.isArmed && !wedged.coordinator.display.isActive)

        let restoredElsewhere = try Fixture(directory: root)
        restoredElsewhere.arm()
        restoredElsewhere.disconnect()
        restoredElsewhere.coordinator.display.physicalOff = false
        restoredElsewhere.connect("iPad")
        precondition(!restoredElsewhere.window.isArmed && restoredElsewhere.coordinator.display.creations == 2)

        let failed = try Fixture(directory: root, writable: false)
        failed.coordinator.beginAudioRecovery()
        precondition(!failed.window.isArmed && failed.coordinator.audioRecoveryStatus.error != nil)
        failed.disconnect()
        precondition(failed.coordinator.display.removals == 1)

        func restores(_ value: AudioReconnectLease?, healthy: Bool = true, pid: Int32? = 123,
                      online: Bool = true, uptime: TimeInterval = 110, gone: TimeInterval? = 8) -> Bool {
            WatchdogRecoveryPolicy.shouldRestore(appHealthy: healthy, appPID: pid, uuGoneFor: gone,
                lease: value, heldDisplayOnline: online, uptime: uptime, disconnectLimit: 5)
        }
        precondition(!restores(lease))
        precondition(restores(lease, healthy: false))
        precondition(restores(lease, pid: 999) && restores(lease, pid: nil))
        precondition(restores(lease, online: false))
        precondition(restores(lease, uptime: 115) && restores(lease, uptime: 99))
        precondition(restores(nil) && !restores(nil, gone: 5) && !restores(nil, gone: nil))
        let oversized = AudioReconnectLease(version: 1, pid: 123, displayID: 1, startedAt: 100, deadline: 999)
        precondition(restores(oversized))
        let invalid = AudioReconnectLease(version: 99, pid: 123, displayID: 1, startedAt: 100, deadline: 115)
        precondition(restores(invalid))
        try Data("broken".utf8).write(to: root.appendingPathComponent("broken.json"))
        precondition(AudioReconnectLease.read(from: root.appendingPathComponent("broken.json")) == nil)
        var power = WatchdogDisplayPower()
        precondition(!power.shouldWait(asleep: nil, uptime: 1, grace: 10))
        precondition(power.shouldWait(asleep: true, uptime: 2, grace: 10))
        precondition(power.shouldWait(asleep: nil, uptime: 7, grace: 10))
        precondition(!power.shouldWait(asleep: nil, uptime: 12, grace: 10) && power.heartbeatGraceUntil == 22)
        precondition(power.shouldWait(asleep: true, uptime: 30, grace: 10))
        precondition(!power.shouldWait(asleep: false, uptime: 31, grace: 10) && power.heartbeatGraceUntil == 41)
        print("PASS: audio reconnect preserves the same display, expires within 15 seconds, cancels on explicit actions, rejects invalid leases and never exempts watchdog heartbeat failures")
    }
}
