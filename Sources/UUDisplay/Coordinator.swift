// 连入/断开 → 选设备配置 → 建屏/还原
// 连入先应用连接默认规格；新鲜设备名只用于识别例外和声音重连。
import AppKit

final class Coordinator {
    let monitor = UUMonitor()
    let display = DisplayManager()
    private let store: ConfigStore
    private let offlineDisplayRecovery = OfflineDisplayRecovery()
    private var disconnectGeneration = 0
    private let audioReconnect: AudioReconnectWindow
    private var reconnectControllerName: String?
    private var audioRecoveryError: String?
    private var audioRecoveryNotice: String?
    private let audioCapture: AudioCaptureMonitor
    private var audioRecoveryOutcome: AudioRecoveryStatus.Outcome?
    var onShowAudioRecovery: (() -> Void)?
    var onRemoteBegan: (() -> Void)?
    var onRemoteEnded: (() -> Void)?
    var onRestoreLocalDisplays: (() -> Void)?
    var holdingAudioReconnect: Bool { audioReconnect.isArmed }

    /// 状态变化时通知菜单栏刷新
    var onChange: (() -> Void)?

    private(set) var controllerName: String?
    private var controllerReadTiming: ControllerReadTiming?
    private var nameDeadline: Timer?
    private var connectedAt = Date.distantPast
    private var openedUUWindow = false
    private var sessionStarted = false
    private var shuttingDown = false
    private let now: () -> Date

    /// 调试：模拟连入的控制端名称（不读 UU）
    var simulatedName: String?

    var connected: Bool { monitor.connected || simulatedName != nil }

    init(store: ConfigStore = .shared, audioReconnect: AudioReconnectWindow = AudioReconnectWindow(),
         audioCapture: AudioCaptureMonitor = AudioCaptureMonitor(), now: @escaping () -> Date = Date.init) {
        self.store = store
        self.audioReconnect = audioReconnect
        self.audioCapture = audioCapture
        self.now = now
        audioReconnect.onExpire = { [weak self] wasDisconnected in
            guard let self else { return }
            if wasDisconnected {
                self.stopNameLookup()
                self.display.remove()
                self.audioRecoveryNotice = "15 秒已结束，未完成重连；正在恢复屏幕。重新连接后可再次尝试。"
                self.audioRecoveryOutcome = .expired
                Log.info("声音恢复重连窗口已到期，恢复物理屏并收尾虚拟屏")
            } else {
                self.audioRecoveryNotice = "计时已结束，未检测到完整断开重连；当前会话保留，请播放音频确认声音。"
                self.audioRecoveryOutcome = .finishedWaiting
            }
            self.notifyChange()
        }
    }

    var audioRecoveryStatus: AudioRecoveryStatus {
        AudioRecoveryStatus(available: connected && !store.config.paused && physicalDisableAllowed
                            && display.hasManagedDisplaysToRestore && display.onlyVirtualDisplaysOnline && display.canRetainForReconnect && !audioReconnect.isArmed,
                            remainingSeconds: audioReconnect.remainingSeconds,
                            waitingForReconnect: audioReconnect.waitingForReconnect,
                            confirmingReconnect: audioReconnect.waitingForReconnect && connected,
                            error: audioRecoveryError, notice: audioRecoveryNotice, outcome: audioRecoveryOutcome)
    }

    var audioCaptureStatus: AudioCaptureStatus { audioCapture.status }
    func refreshAudioCapture() { audioCapture.refresh() }

    /// 打开非模态状态窗口；查看、刷新或重复打开均不开始计时。
    func requestAudioRecovery() {
        onShowAudioRecovery?()
    }

    func beginAudioRecovery() {
        guard audioRecoveryStatus.available, let id = display.activeDisplayID else { return }
        audioRecoveryError = nil
        audioRecoveryNotice = nil
        audioRecoveryOutcome = nil
        if audioReconnect.begin(displayID: id) {
            reconnectControllerName = controllerName
            Log.info("声音恢复：保留虚拟屏 #\(id) 15 秒，请在控制端断开并重新连接")
        } else {
            audioRecoveryError = "未能准备重连窗口，请稍后重试。"
            Log.info("无法保存声音恢复重连记录，保留正常断开行为")
        }
        notifyChange()
    }

    private func cancelAudioRecovery() {
        if audioReconnect.cancel() { display.remove() }
        audioRecoveryError = nil
        audioRecoveryNotice = nil
        audioRecoveryOutcome = nil
    }

    func stopAudioRecovery() {
        guard audioReconnect.isArmed else { return }
        cancelAudioRecovery()
        audioRecoveryOutcome = .cancelled
        audioRecoveryNotice = "已停止本次恢复。需要时可再次开始。"
        notifyChange()
    }

    private func notifyChange() {
        audioCapture.updateContext(connected: connected, displayID: display.activeDisplayID,
                                   onlyVirtual: display.onlyVirtualDisplaysOnline)
        onChange?()
    }

    func start() {
        audioCapture.onChange = { [weak self] in self?.onChange?() }
        display.onChange = { [weak self] in
            guard let self else { return }
            if self.audioReconnect.isArmed,
               self.display.wedged || !self.display.hasManagedDisplaysToRestore || self.display.activeDisplayID != self.audioReconnect.lease?.displayID {
                self.cancelAudioRecovery()
            }
            self.notifyChange()
        }
        display.canDisableForConnection = { [weak self] in self?.connected == true }
        display.shouldDisablePhysical = { [weak self] in self?.physicalDisableAllowed ?? false }
        display.recoverOfflineDisplays = { [weak self] displays in
            guard let self else { return }
            let generation = self.disconnectGeneration
            let powerGeneration = self.display.powerGeneration
            let disconnected = { [weak self] in
                guard let self else { return false }
                return self.disconnectGeneration == generation && self.display.powerGeneration == powerGeneration
                    && !self.display.screensAsleep && !self.connected && !self.shuttingDown
                    && !self.audioReconnect.isArmed && UUReader.isTrusted && (generation > 0 || self.monitor.hasConfirmedIdle)
            }
            guard disconnected() else { return }
            self.offlineDisplayRecovery.request(displays, disconnectGeneration: generation, powerGeneration: powerGeneration, onInteraction: { [weak self] id in
                guard disconnected() else { return }
                self?.display.nativeRecoveryStarted(for: id)
            }, whileDisconnected: disconnected)
        }
        display.recoverIfNeeded()
        monitor.hasDisplayExceptions = store.config.hasDisplayExceptions
        monitor.onConnect = { [weak self] name in self?.handleConnect(observedName: name) }
        monitor.onTrustChange = { [weak self] trusted in
            guard let self, !self.shuttingDown else { return }
            if trusted {
                if self.connected && !self.sessionStarted { self.handleConnect() }
            } else if self.connected || self.audioReconnect.isArmed {
                self.stopNameLookup()
                self.sessionStarted = false
                self.controllerName = nil
                self.cancelAudioRecovery()
                self.display.remove(endingSession: false)
                self.notifyChange()
            }
        }
        monitor.onDisconnect = { [weak self] in self?.handleDisconnect() }
        monitor.start()
    }

    /// 开关打开且私有 API 可用时关闭物理屏；看门狗是可选兜底（快捷键 ⌃⌥⌘9 始终可用）
    var physicalDisableAllowed: Bool {
        store.config.shouldDisablePhysical && PhysicalDisplays.available
    }

    var statusText: String {
        if display.recoveryNeedsRestart { return "⚠️ 屏幕调整反复失败，请退出并重新打开应用" }
        if display.wedged { return "⚠️ 屏幕调整已暂停，正在等待系统恢复" }
        if store.config.paused { return "虚拟屏已暂停：连接时不做调整" }
        if audioReconnect.isArmed {
            let instruction = audioRecoveryStatus.instruction ?? "请按操作指引完成重连。"
            return "剩余 \(audioReconnect.remainingSeconds) 秒 · \(instruction)"
        }
        if let audioRecoveryError { return "⚠️ \(audioRecoveryError)" }
        guard connected else {
            return display.hasManagedDisplaysToRestore ? "等待实体屏恢复桌面输出" : "等待其它设备连接中"
        }
        let who = controllerName ?? "未知设备"
        if let c = display.current, display.isActive {
            let status = display.modeMatchesConfiguration ? "虚拟屏已匹配" : "虚拟屏目标"
            return "\(who) 已连接 · \(status) \(c.sizeLabel)\(display.onlyVirtualDisplaysOnline ? " · 仅虚拟屏在线" : "")"
        }
        return "\(who) 已连接 · 虚拟屏没有调整"
    }

    // MARK: - 事件

    func handleConnect(observedName: String? = nil) {
        if !sessionStarted { onRemoteBegan?() }
        guard !shuttingDown, !store.config.paused else { return }
        if let simulatedName {
            stopNameLookup()
            sessionStarted = true
            resolve(simulatedName)
            return
        }
        guard UUReader.isTrusted else { notifyChange(); return }
        if !sessionStarted {
            sessionStarted = true
            audioRecoveryNotice = nil
            audioRecoveryError = nil
            if !audioReconnect.isArmed {
                Log.info("检测到连入，应用连接默认虚拟屏 · \(store.config.defaultDisplayPreset.summary)")
                apply(store.config.resolvedDevice(named: nil))
            }
        }
        if !store.config.hasDisplayExceptions && !audioReconnect.isArmed {
            if let observedName { controllerName = observedName }
            notifyChange()
            return
        }
        if let observedName, observedName == controllerName { return }
        if nameDeadline == nil {
            controllerReadTiming = ControllerReadTiming()
            connectedAt = now()
            openedUUWindow = false
            controllerName = nil
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
                guard let self, self.nameDeadline === timer else { return timer.invalidate() }
                if self.now().timeIntervalSince(self.connectedAt) >= 30 {
                    Log.info("30 秒内未读到控制端名称，停止等待" + (self.controllerReadTiming?.timeoutSummary() ?? ""))
                    self.stopNameLookup()
                }
            }
            nameDeadline = timer
            RunLoop.main.add(timer, forMode: .common)
            // 例外和声音重连只能采用本次请求的新鲜读回。
            monitor.requestNameReads { [weak self] sample, ended, names, fresh in
                self?.receivedNameRead(sample, ended: ended, names: names, fresh: fresh)
            }
        }
        notifyChange()
    }

    private func stopNameLookup() {
        nameDeadline?.invalidate()
        nameDeadline = nil
        monitor.cancelNameReads()
    }

    func handleDisconnect() {
        disconnectGeneration += 1
        onRemoteEnded?()
        sessionStarted = false
        controllerReadTiming = nil
        audioRecoveryNotice = nil
        audioRecoveryOutcome = nil
        audioRecoveryError = nil
        stopNameLookup()
        if !store.config.paused, physicalDisableAllowed, display.hasManagedDisplaysToRestore, display.onlyVirtualDisplaysOnline, display.canRetainForReconnect,
           audioReconnect.holdOnDisconnect(displayID: display.activeDisplayID) {
            Log.info("声音恢复：远程已断开，暂时保留同一虚拟屏等待重连")
        } else {
            audioReconnect.cancel()
            display.remove(forRemoteDisconnect: true)
        }
        controllerName = nil
        notifyChange()
    }

    private func receivedNameRead(_ sample: ControllerReadSample, ended: TimeInterval, names: [String]?, fresh: Bool) {
        guard nameDeadline != nil, connected, !shuttingDown, !store.config.paused, UUReader.isTrusted else { return }
        controllerReadTiming?.consume(sample, ended: ended, fresh: fresh)
        guard fresh else { return }
        if let name = names?.first {
            stopNameLookup()
            resolve(name)
        } else if names == nil && !openedUUWindow {
            openedUUWindow = true
            Log.info("UU 主窗口未打开，尝试打开以读取控制端名称")
            UUReader.showMainWindow()
        }
    }

    private func resolve(_ name: String) {
        controllerName = name
        Log.info("控制端：\(name)")
        let cfg = store.config.resolvedDevice(named: name)
        if audioReconnect.isArmed {
            if let cfg, display.matches(cfg), display.canRetainForReconnect, display.hasManagedDisplaysToRestore, display.onlyVirtualDisplaysOnline,
               audioReconnect.lease?.displayID == display.activeDisplayID, audioReconnect.remainingSeconds > 0 {
                if audioReconnect.completeReconnect(displayID: display.activeDisplayID) {
                    audioRecoveryNotice = "第 3 步：已重新连接，请播放一段音频，确认远程声音是否恢复。"
                    audioRecoveryOutcome = .reconnected
                    Log.info("声音恢复：重连已匹配原虚拟屏，请在控制端确认声音")
                }
            } else {
                cancelAudioRecovery()
            }
        }
        apply(cfg)
    }

    private func apply(_ cfg: DeviceConfig?) {
        defer { notifyChange() }
        guard let cfg else {
            // 等待系统就绪时可能已有建屏目标，但尚未产生虚拟屏对象。
            display.remove(endingSession: false)
            Log.info("设备例外由 UU 决定，恢复原有屏幕")
            return
        }
        display.create(cfg)
    }

    // MARK: - 菜单操作

    func setPaused(_ paused: Bool) {
        store.config.paused = paused
        if paused {
            onRestoreLocalDisplays?()
            sessionStarted = false
            controllerName = nil
            cancelAudioRecovery()
            stopNameLookup()
            display.remove()
        } else if connected {
            handleConnect()
        }
        notifyChange()
    }

    /// 配置变更后，若正在被控则按新配置重新应用
    func configChanged(previous: AppConfig) {
        guard !shuttingDown else { return }
        let config = store.config
        monitor.hasDisplayExceptions = config.hasDisplayExceptions
        let name = controllerName ?? (audioReconnect.isArmed ? reconnectControllerName : nil)
        let sameTarget = previous.resolvedDevice(named: name)?.preset == config.resolvedDevice(named: name)?.preset
        if audioReconnect.isArmed {
            if sameTarget { return }
            cancelAudioRecovery()
        }
        guard connected, !config.paused, simulatedName != nil || UUReader.isTrusted else { return }
        if !previous.hasDisplayExceptions && config.hasDisplayExceptions && simulatedName == nil {
            // 上一次低频读到的名字可能已经变了，新增例外时重新确认。
            controllerName = nil
            apply(config.resolvedDevice(named: nil))
            handleConnect()
        } else if !config.hasDisplayExceptions {
            stopNameLookup()
            apply(config.resolvedDevice(named: controllerName))
        } else if !sameTarget {
            if let name = controllerName { resolve(name) }
            else {
                apply(config.resolvedDevice(named: nil))
                handleConnect()
            }
        }
        notifyChange()
    }

    /// 快捷键 ⌃⌥⌘9 / 菜单：立即恢复物理屏
    func restorePhysical() {
        Log.info("手动恢复物理屏")
        onRestoreLocalDisplays?()
        cancelAudioRecovery()
        display.restorePhysicalNow()
        notifyChange()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.notifyChange() }
    }

    func setDisablePhysical(_ on: Bool) {
        cancelAudioRecovery()
        store.config.disablePhysical = on
        if on { display.disablePhysicalIfNeeded() } else { display.restorePhysicalNow(override: false) }
        notifyChange()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.notifyChange() }
    }

    func shutdown(completion: @escaping () -> Void) {
        shuttingDown = true
        stopNameLookup()
        audioReconnect.cancel()
        audioCapture.updateContext(connected: false, displayID: nil, onlyVirtual: false)
        display.remove(completion: completion)
    }
}
