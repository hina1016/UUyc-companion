// 合并覆盖窗口与 UU 被控设备表格，兼容没有覆盖窗口的远控会话。
import CoreGraphics
import Foundation

final class UUMonitor {
    typealias NameReadHandler = (ControllerReadSample, TimeInterval, [String]?, Bool) -> Void
    var onConnect: ((String?) -> Void)?
    var onDisconnect: (() -> Void)?
    var onTrustChange: ((Bool) -> Void)?
    var hasDisplayExceptions = false
    private(set) var connected = false
    private(set) var observedLocalSession = false
    private var lastSignalHadOverlay = false
    private let readPower: () -> UUSessionPower?
    private var powerReadStarted: Date?
    private var firstInbound: (time: Date, serverPID: pid_t?)?
    private var checkAbsenceAfterPowerRead = false
    private var sessionServerPID: pid_t?
    private var sawSessionPower = false
    private var power: UUSessionPower?
    private var powerReadAt = Date.distantPast
    private var releasedAt: Date?

    private var timer: Timer?
    private var session = UUConnectionState()
    private let readerQueue = DispatchQueue(label: "uudisplay.controller-reader", qos: .utility)
    private var readInFlight = false
    private var sessionGeneration = 0
    private var lookupGeneration = 0
    private var nameReadHandler: NameReadHandler?
    private var controllers: [String]?
    private var controllersReadAt = Date.distantPast
    private var confirmedEmptyTableAt = Date.distantPast
    private var noControllerReadStarted = Date.distantPast
    private var lastReadStarted = Date.distantPast
    private var lastTrusted: Bool?

    private let trusted: () -> Bool
    private let readControllers: (ControllerReadSample?) -> [String]?
    private let hasOverlay: () -> Bool
    private let now: () -> Date

    /// 启动时尚未经历断开事件，只有新鲜的空被控表格才能确认可以操作系统选择器。
    var hasConfirmedIdle: Bool {
        let age = now().timeIntervalSince(confirmedEmptyTableAt)
        return !connected && freshPower?.held != true && (0...4).contains(age) && trusted() && !hasOverlay()
    }

    init(trusted: @escaping () -> Bool = { UUReader.isTrusted },
         readControllers: @escaping (ControllerReadSample?) -> [String]? = { UUReader.readControllers(sample: $0) },
         hasOverlay: @escaping () -> Bool = { UUMonitor.overlayPresent() }, now: @escaping () -> Date = Date.init,
         readPower: @escaping () -> UUSessionPower? = UUSessionPower.read) {
        self.trusted = trusted
        self.readControllers = readControllers
        self.hasOverlay = hasOverlay
        self.now = now
        self.readPower = readPower
    }

    static func overlayPresent() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { ($0[kCGWindowOwnerName as String] as? String) == "UURemoteServer" }
    }

    func start() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func requestNameReads(_ handler: @escaping NameReadHandler) {
        lookupGeneration += 1
        nameReadHandler = handler
        if trusted() { startReadIfIdle() }
    }

    func cancelNameReads() {
        lookupGeneration += 1
        nameReadHandler = nil
    }

    func tick() {
        let authorized = trusted()
        let overlay = hasOverlay()
        let previousTrust = lastTrusted
        lastTrusted = authorized
        if !authorized {
            confirmedEmptyTableAt = .distantPast
            noControllerReadStarted = .distantPast
            observedLocalSession = false
            lastSignalHadOverlay = false
            sessionServerPID = nil
            firstInbound = nil
            checkAbsenceAfterPowerRead = false
            power = nil
            releasedAt = nil
            if previousTrust == true {
                sessionGeneration += 1
                lastReadStarted = .distantPast
                onTrustChange?(false)
            }
            controllers = nil
            controllersReadAt = .distantPast
            apply(overlay: overlay, controllers: nil)
            return
        }
        let time = now()
        if connected || sessionServerPID != nil || overlay || time.timeIntervalSince(powerReadAt) >= 2 { samplePower() }
        let fresh = time.timeIntervalSince(controllersReadAt) <= 1
        apply(overlay: overlay, controllers: fresh ? controllers : nil)
        if previousTrust == false { onTrustChange?(true) }
        // 窗口每拍检查。只靠表格保活或正在认例外时仍每拍读，避免误判断开。
        let interval: TimeInterval
        if nameReadHandler != nil || (connected && (!overlay || hasDisplayExceptions)) { interval = 0 }
        else { interval = connected ? 4 : 2 }
        if time.timeIntervalSince(lastReadStarted) >= interval { startReadIfIdle() }
    }

    private var freshPower: UUSessionPower? {
        (0...2).contains(now().timeIntervalSince(powerReadAt)) ? power : nil
    }

    // 待机查询也可能与首次入站交错。只关联本轮连入前后两秒内启动、回执仍新鲜的查询。
    private func overlapsFirstInbound(_ started: Date) -> Bool {
        firstInbound.map { abs(started.timeIntervalSince($0.time)) <= 2 } ?? false
    }

    private func continuesPowerSampling(_ started: Date) -> Bool {
        // 上一份结果和接续它的查询各有两秒有效期。更长的空档必须重新观察入站证据。
        (0...4).contains(started.timeIntervalSince(powerReadAt))
    }

    /// IOKit 与 AX 分开取样，慢窗口读取期间仍能观察到同一被控服务释放或重新持有断言。
    private func samplePower() {
        guard powerReadStarted == nil else { return }
        let generation = sessionGeneration, started = now(), read = readPower
        powerReadStarted = started
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let value = read()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.powerReadStarted = nil
                guard self.sessionGeneration == generation, self.lastTrusted == true else { return }
                let time = self.now()
                defer {
                    if self.checkAbsenceAfterPowerRead {
                        self.checkAbsenceAfterPowerRead = false
                        let names = (0...1).contains(time.timeIntervalSince(self.controllersReadAt)) ? self.controllers : nil
                        self.apply(overlay: self.hasOverlay(), controllers: names)
                    }
                }
                if !self.continuesPowerSampling(started) || (self.freshPower == nil && value?.held != true) {
                    // 采样中断后直接读到释放，不能据此确认先前的会话何时结束。
                    self.sessionServerPID = nil
                    self.releasedAt = nil
                }
                self.powerReadAt = started
                self.power = value
                guard let current = self.freshPower else {
                    self.sessionServerPID = nil
                    self.firstInbound = nil
                    self.releasedAt = nil
                    return
                }
                if let expected = self.firstInbound?.serverPID, expected != current.serverPID {
                    self.firstInbound = nil
                } else if self.firstInbound != nil {
                    self.firstInbound?.serverPID = current.serverPID
                }
                if self.sessionServerPID != current.serverPID { self.sessionServerPID = nil }
                if current.held {
                    self.observedLocalSession = false
                    self.releasedAt = nil
                    if !self.connected { self.sessionServerPID = nil }
                    // 新 PID 必须重新得到入站证据；单凭上一个 PID 保活的 connected 不能绑定它。
                    if self.connected && (self.overlapsFirstInbound(started) || self.hasOverlay() || (self.controllers?.first != nil && (0...1).contains(time.timeIntervalSince(self.controllersReadAt)))) {
                        self.sessionServerPID = current.serverPID
                        self.sawSessionPower = true
                        self.firstInbound = nil
                    }
                } else if self.sessionServerPID == current.serverPID {
                    if self.releasedAt == nil { self.releasedAt = time }
                    if !self.connected && !self.hasOverlay() { self.confirmPowerRelease() }
                } else { self.releasedAt = nil }
            }
        }
    }

    private func confirmPowerRelease() {
        guard let current = freshPower, !current.held, sessionServerPID == current.serverPID,
              let releasedAt, now().timeIntervalSince(releasedAt) >= 1.5,
              noControllerReadStarted >= releasedAt, (0...4).contains(now().timeIntervalSince(noControllerReadStarted)) else { return }
        observedLocalSession = true
        sessionServerPID = nil
        self.releasedAt = nil
        Log.info("UU 被控服务已释放本轮防熄屏断言，已确认返回本地桌面")
    }

    private func startReadIfIdle() {
        // AX 调用可能阻塞；后台串行读取且不堆积任务。
        guard !readInFlight else { return }
        readInFlight = true
        let started = now()
        lastReadStarted = started
        let generation = sessionGeneration
        let lookup = lookupGeneration
        let requested = nameReadHandler != nil
        let observeTable = requested || !connected || sessionServerPID != nil
        let read = readControllers
        readerQueue.async(qos: requested ? .userInitiated : .utility) { [weak self] in
            let sample = observeTable ? ControllerReadSample() : nil
            let controllers = read(sample)
            let ended = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readInFlight = false
                guard generation == self.sessionGeneration, self.trusted() else { return }
                // 不使用延迟过久的界面快照确认连接。
                self.controllersReadAt = self.now()
                let fresh = self.controllersReadAt.timeIntervalSince(started) <= 2
                self.controllers = fresh ? controllers : nil
                // 有响应的空窗口列表也能交叉核对断言释放。AX 超时或权限不足没有这份证据。
                let clear = sample?.confirmedNoControllers == true || sample?.confirmedNoWindows == true
                self.noControllerReadStarted = fresh && clear ? started : .distantPast
                let emptyTable = fresh && sample?.confirmedNoControllers == true && sample?.stages.contains(where: { $0.0 == .table }) == true
                self.confirmedEmptyTableAt = emptyTable ? self.controllersReadAt : .distantPast
                if self.controllers?.first != nil || self.connected {
                    self.apply(overlay: self.hasOverlay(), controllers: self.controllers)
                }
                if emptyTable && self.hasConfirmedIdle { self.observedLocalSession = true }
                if requested, generation == self.sessionGeneration, lookup == self.lookupGeneration, let sample {
                    // 整窗扫描可能很慢。当前会话刚读过的目标行仍可用于确认；缓存绝不放宽。
                    let delivered = ProcessInfo.processInfo.systemUptime
                    let rowIsFresh = sample.nameRowStarted.map { delivered - $0 <= 2 } ?? false
                    let missingWindowIsRecent = controllers == nil && delivered - ended <= 2
                    self.nameReadHandler?(sample, ended, controllers, fresh || rowIsFresh || missingWindowIsRecent)
                } else if self.nameReadHandler != nil {
                    // 连入前已在途的监测快照不能确认新会话；直接发起本轮读取。
                    self.startReadIfIdle()
                }
            }
        }
    }

    private func apply(overlay: Bool, controllers: [String]?) {
        let currentPower = freshPower
        if overlay || controllers?.first != nil {
            lastSignalHadOverlay = overlay && lastTrusted == true
            observedLocalSession = false
            if !connected { sawSessionPower = false }
            if !connected || releasedAt.map({ now().timeIntervalSince($0) > 3 }) == true {
                // 已释放数秒后仍有远控信号，这次释放属于旧状态，不能用于下次关窗。
                sessionServerPID = nil
                releasedAt = nil
            }
            if let currentPower, currentPower.held {
                sessionServerPID = currentPower.serverPID
                sawSessionPower = true
                firstInbound = nil
            }
        }
        // 断言只给已识别的入站会话保活，不能单凭一个电源断言建虚拟屏。
        let holding = connected && currentPower?.held == true && sessionServerPID == currentPower?.serverPID
        if connected, !overlay, controllers?.first == nil, !holding, let started = powerReadStarted,
           (0...2).contains(now().timeIntervalSince(started)),
           overlapsFirstInbound(started) || (continuesPowerSampling(started) && power?.held == true && power?.serverPID == sessionServerPID) {
            // 只把这次缺席判定留给在途的查询，不刷新会话的最后在线时间。
            checkAbsenceAfterPowerRead = true
            return
        }
        switch session.update(overlay: overlay, controllers: controllers, now: now(), keepingConnected: holding) {
        case .connected:
            confirmedEmptyTableAt = .distantPast
            noControllerReadStarted = .distantPast
            connected = true
            if lastTrusted == true && !sawSessionPower {
                firstInbound = (now(), currentPower?.serverPID)
                samplePower()
            }
            Log.info("检测到 UU 连入（覆盖窗口：\(overlay)，AX 控制端行：\(controllers?.first != nil)）")
            onConnect?(controllers?.first)
        case .controllerChanged:
            Log.info("检测到 UU 控制端变化")
            onConnect?(controllers?.first)
        case .disconnected:
            connected = false
            firstInbound = nil
            checkAbsenceAfterPowerRead = false
            // 仅表格可见的会话可能只关闭了主窗口，等下一次真实空表确认本地桌面。
            observedLocalSession = lastSignalHadOverlay && lastTrusted == true && !sawSessionPower
            confirmPowerRelease()
            lastSignalHadOverlay = false
            sessionGeneration += 1
            self.controllers = nil
            Log.info("检测到 UU 断开")
            onDisconnect?()
        case nil:
            break
        }
    }
}
