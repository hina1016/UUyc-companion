import Foundation

enum HeadlessContext { case local, locked, remote, settling, asleep }

/// 主线程决定意图，显示事务与现有执行器共用串行队列。配置仅由用户从本地桌面明确保存。
final class HeadlessController {
    private struct Preferences: Codable {
        var enabled = false
        var profiles: [HeadlessProfile] = []
    }
    typealias Submit = (@escaping () -> Bool, @escaping () -> Bool, @escaping (Bool) -> Void) -> Void
    private let url: URL
    private let context: () -> HeadlessContext
    private let uptime: () -> TimeInterval
    private let submit: Submit
    private var preferences: Preferences
    private var unreadablePreferences = false
    private var generation = 0
    private var requested = false
    private var suppressed = false
    private var restoring: Bool
    private var busy = false
    private var tracked: HeadlessProfile?
    private var applied: HeadlessProfile?
    private var observed: HeadlessOutputState?
    private var since: TimeInterval = 0
    private var attempts = 0
    private var retryAt: TimeInterval = 0
    private var mirrorReadback: (profile: HeadlessProfile, deadline: TimeInterval)?
    private var message = ""
    private var finishing: (() -> Void)?
    var enabled: Bool { preferences.enabled }
    var canRestore: Bool { requested || busy || HeadlessHardware.ownsBuiltin }
    var summary: String {
        ([message] + preferences.profiles.map { "\($0.label) · \($0.mode.summary)" }).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    init(directory: URL, context: @escaping () -> HeadlessContext,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, submit: @escaping Submit) {
        url = directory.appendingPathComponent("headless-displays.json")
        self.context = context
        self.uptime = uptime
        self.submit = submit
        do {
            preferences = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            preferences = Preferences()
        } catch {
            preferences = Preferences()
            message = "无法读取已保存的外屏配置。"
            unreadablePreferences = true
        }
        // 上次退出时可能来不及重新启用内屏。即使新版本的配置开关为关，也要接管该责任。
        restoring = HeadlessHardware.ownsBuiltin
    }

    @discardableResult private func save(_ next: Preferences) -> Bool {
        guard !unreadablePreferences else { return false }
        do {
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            preferences = next
            return true
        } catch {
            message = "无法写入外屏配置，请检查应用支持目录。"
            return false
        }
    }

    func setEnabled(_ on: Bool, captureContext: HeadlessContext? = nil) {
        guard on != enabled else { return }
        var next = preferences
        next.enabled = on
        if !on { manualRestore() }
        guard save(next) else { return }
        if on {
            invalidate()
            suppressed = false
            if preferences.profiles.isEmpty { remember(captureContext: captureContext) }
            else { message = "下次断开或本地唤醒时应用已记住的设置。" }
        }
    }

    func remember(captureContext: HeadlessContext? = nil) {
        guard enabled, (captureContext ?? context()) == .local else {
            message = "请在 UU 断开并解锁后，打开要保存的本地桌面。"
            return
        }
        guard let profile = HeadlessHardware.capture() else {
            message = HeadlessHardware.captureBlockedByMirroring ? "请先将目标外屏设为镜像主屏。" : "请选择一块有线外屏作为主屏，再记住它的设置。"
            return
        }
        var next = preferences
        next.profiles.removeAll { HeadlessHardware.sameDisplay($0, profile) }
        next.profiles.append(profile)
        if save(next) {
            invalidate()
            requested = false
            message = "已记住当前外屏设置。"
        }
    }

    private func invalidate() {
        generation += 1
        mirrorReadback = nil
        tracked = nil
        observed = nil
        attempts = 0
        retryAt = 0
    }

    func connected() {
        if busy { restoring = true }
        invalidate()
        requested = false
        suppressed = false
    }

    func disconnected() { arm() }
    func wake() { arm() }
    private func arm() {
        invalidate()
        guard enabled, !suppressed else { return }
        requested = true
        message = "等待本地桌面和外屏稳定。"
    }

    func manualRestore() {
        invalidate()
        applied = nil
        requested = false
        suppressed = true
        restoring = true
        message = "已暂停本轮无头骑士，恢复内建显示器。"
        tick()
    }

    func shutdown(_ done: @escaping () -> Void) {
        finishing = done
        manualRestore()
    }

    private func failure(_ text: String) {
        requested = false
        restoring = true
        message = text
    }

    func tick() {
        if busy {
            // 串行队列可能正在排队。期间观察到的锁屏或热插拔要作废旧事务，即使放行时外观相同。
            if !restoring, requested, let tracked,
               context() != .local || HeadlessHardware.resolve(preferences.profiles) != tracked || HeadlessHardware.state(tracked) != observed {
                invalidate()
            }
            return
        }
        if restoring {
            if !HeadlessHardware.ownsBuiltin {
                restoring = false
                if let done = finishing { finishing = nil; done(); return }
            } else {
                guard uptime() >= retryAt else { return }
                // 熄屏期间让系统继续睡眠，留下恢复账本供唤醒/重启时重试。
                guard context() != .asleep else {
                    if let done = finishing { finishing = nil; done() }
                    return
                }
                retryAt = uptime() + 2
                run(allow: { self.restoring && self.context() != .asleep }, work: HeadlessHardware.restoreBuiltin)
                return
            }
        }
        guard enabled, requested || HeadlessHardware.ownsBuiltin else { return }
        let current = context()
        if current == .settling, HeadlessHardware.ownsBuiltin, HeadlessHardware.resolve(preferences.profiles) == nil {
            // 普通交接或授权状态可能仍未收敛。外屏已经消失时优先还回自己停用的内屏。
            waitForExternal()
        }
        guard current == .local || current == .locked else { tracked = nil; observed = nil; return }
        let selected = HeadlessHardware.resolve(preferences.profiles)
        guard let profile = selected else {
            tracked = nil
            observed = nil
            message = "等待已记住的外屏。换屏后可在本地记住新屏的设置。"
            if HeadlessHardware.ownsBuiltin { waitForExternal() }
            return
        }
        let state = HeadlessHardware.state(profile)
        if state == .unavailable {
            tracked = nil
            observed = nil
            // 同一外屏仍在线，刚退出镜像时模式读取可能暂时失败。拔线走上面的无目标分支。
            if current == .local, let mirrorReadback, profile == mirrorReadback.profile, uptime() < mirrorReadback.deadline { return }
            message = HeadlessHardware.isMirrorFollower(profile) ? "外屏正在跟随另一块屏幕，保留当前布局。" : "外屏或已保存模式暂不可用，保留当前布局。"
            if HeadlessHardware.ownsBuiltin { waitForExternal() }
            return
        }
        if !requested, let applied, !HeadlessHardware.sameDisplay(applied, profile) {
            // 已接管桌面后用户改接另一台记住的屏，按新屏的配置重新核实。
            arm()
        }
        guard requested, current == .local else { tracked = nil; observed = nil; return }
        if tracked != profile || observed != state {
            if tracked != profile { attempts = 0 }
            tracked = profile
            observed = state
            since = uptime()
        }
        guard uptime() - since >= 8, uptime() >= retryAt else { return }
        if state == .ready {
            requested = false
            applied = profile
            message = "\(profile.label) 已接管桌面，内建显示器已停用。"
            return
        }
        guard attempts < 3 else { failure("未能稳定恢复外屏设置，保留可用桌面。"); return }
        attempts += 1
        let version = generation
        retryAt = uptime() + 8
        let allowed = {
            self.generation == version && self.enabled && self.requested && self.context() == .local
                && HeadlessHardware.resolve(self.preferences.profiles) == profile && HeadlessHardware.state(profile) == state
        }
        switch state {
        case .needsMode:
            run(allow: allowed) { HeadlessHardware.prepare(profile, after: state) }
        case .needsMirrorFollowerOff:
            run(allow: allowed, work: { HeadlessHardware.disableBuiltin(profile, after: state) }, onSuccess: {
                if self.generation == version { self.mirrorReadback = (profile, self.uptime() + 2) }
            })
        case .needsBuiltinOff:
            run(allow: allowed) { HeadlessHardware.disableBuiltin(profile, after: state) }
        case .unavailable, .ready: break
        }
    }

    private func waitForExternal() {
        invalidate()
        requested = !suppressed
        applied = nil
        // 队列实际执行前再枚举一次，避免为已经恢复输出的外屏反向切换内屏。
        let version = generation
        run(allow: {
            guard self.generation == version else { return false }
            let current = self.context()
            guard current == .local || current == .locked || current == .settling else { return false }
            if let profile = HeadlessHardware.resolve(self.preferences.profiles),
               current == .settling || HeadlessHardware.state(profile) != .unavailable { return false }
            self.restoring = true
            self.retryAt = self.uptime() + 2
            return true
        }, work: HeadlessHardware.restoreBuiltin)
    }

    private func run(allow: @escaping () -> Bool, work: @escaping () -> Bool, onSuccess: (() -> Void)? = nil) {
        busy = true
        submit(allow, work) { [weak self] success in
            guard let self else { return }
            self.busy = false
            if success { onSuccess?() }
            // 事务成功也只代表已经提交，下次 tick 重新枚举，已取消的请求不得宣布成功。
            if self.finishing != nil || self.restoring { self.tick() }
        }
    }
}
