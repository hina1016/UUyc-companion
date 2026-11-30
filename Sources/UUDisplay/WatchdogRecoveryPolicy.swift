import Foundation

enum WatchdogRecoveryPolicy {
    static func shouldRestore(appHealthy: Bool, appPID: Int32?, uuGoneFor: TimeInterval?,
                              lease: AudioReconnectLease?, heldDisplayOnline: Bool,
                              uptime: TimeInterval, disconnectLimit: TimeInterval) -> Bool {
        // 退出或心跳超时始终优先，不能被重连窗口豁免。
        guard appHealthy else { return true }
        guard let uuGoneFor, uuGoneFor > disconnectLimit else { return false }
        if let lease, let appPID, heldDisplayOnline, lease.isValid(at: uptime, appPID: appPID) { return false }
        return true
    }
}

/// 没有在线屏时无法判断是否熄屏。短暂沿用明确的休眠样本，然后恢复兜底，避免永久等待。
struct WatchdogDisplayPower {
    private var lastSleep: TimeInterval?
    private(set) var heartbeatGraceUntil: TimeInterval = 0

    mutating func shouldWait(asleep: Bool?, uptime: TimeInterval, grace: TimeInterval) -> Bool {
        if asleep == true {
            lastSleep = uptime
            return true
        }
        if let lastSleep {
            if asleep == nil && uptime - lastSleep < grace { return true }
            heartbeatGraceUntil = uptime + grace
            self.lastSleep = nil
        }
        return false
    }
}
