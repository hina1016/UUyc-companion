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
    private var lastReadStarted = Date.distantPast
    private var lastTrusted: Bool?

    private let trusted: () -> Bool
    private let readControllers: (ControllerReadSample?) -> [String]?
    private let hasOverlay: () -> Bool
    private let now: () -> Date

    /// 启动时尚未经历断开事件，只有新鲜的空被控表格才能确认可以操作系统选择器。
    var hasConfirmedIdle: Bool {
        let age = now().timeIntervalSince(confirmedEmptyTableAt)
        return !connected && (0...4).contains(age) && trusted() && !hasOverlay()
    }

    init(trusted: @escaping () -> Bool = { UUReader.isTrusted },
         readControllers: @escaping (ControllerReadSample?) -> [String]? = { UUReader.readControllers(sample: $0) },
         hasOverlay: @escaping () -> Bool = { UUMonitor.overlayPresent() }, now: @escaping () -> Date = Date.init) {
        self.trusted = trusted
        self.readControllers = readControllers
        self.hasOverlay = hasOverlay
        self.now = now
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
        let fresh = time.timeIntervalSince(controllersReadAt) <= 1
        apply(overlay: overlay, controllers: fresh ? controllers : nil)
        if previousTrust == false { onTrustChange?(true) }
        // 窗口每拍检查。只靠表格保活或正在认例外时仍每拍读，避免误判断开。
        let interval: TimeInterval
        if nameReadHandler != nil || (connected && (!overlay || hasDisplayExceptions)) { interval = 0 }
        else { interval = connected ? 4 : 2 }
        if time.timeIntervalSince(lastReadStarted) >= interval { startReadIfIdle() }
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
        let observeTable = requested || !connected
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
                let emptyTable = self.controllers?.isEmpty == true && sample?.stages.contains(where: { $0.0 == .table }) == true
                self.confirmedEmptyTableAt = emptyTable ? self.controllersReadAt : .distantPast
                if self.controllers?.first != nil || self.connected {
                    self.apply(overlay: self.hasOverlay(), controllers: self.controllers)
                }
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
        switch session.update(overlay: overlay, controllers: controllers, now: now()) {
        case .connected:
            confirmedEmptyTableAt = .distantPast
            connected = true
            Log.info("检测到 UU 连入（覆盖窗口或被控设备表格）")
            onConnect?(controllers?.first)
        case .controllerChanged:
            Log.info("检测到 UU 控制端变化")
            onConnect?(controllers?.first)
        case .disconnected:
            connected = false
            sessionGeneration += 1
            self.controllers = nil
            Log.info("检测到 UU 断开")
            onDisconnect?()
        case nil:
            break
        }
    }
}
