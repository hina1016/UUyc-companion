import Foundation

/// 只在串行 AX 队列写入；完成后交给主线程，已取消的识别请求直接丢弃。
final class ControllerReadSample {
    let started = ProcessInfo.processInfo.systemUptime
    private(set) var stages: [(ControllerReadTiming.Stage, TimeInterval)] = []
    private(set) var nameRowStarted: TimeInterval?
    var confirmedNoWindows = false
    var confirmedNoControllers = false

    func recordName(rowStarted: TimeInterval) {
        guard nameRowStarted == nil else { return }
        nameRowStarted = rowStarted
        record(.name)
    }

    func record(_ stage: ControllerReadTiming.Stage) {
        guard !stages.contains(where: { $0.0 == stage }) else { return }
        stages.append((stage, ProcessInfo.processInfo.systemUptime))
    }
}

/// 一次连入期间，记录伴侣首次通过辅助功能观察到的识别阶段。
final class ControllerReadTiming {
    enum Stage: String {
        case window = "窗口可读"
        case table = "被控表格出现"
        case remoteControlRow = "首次读到「远程控制」行"
        case name = "读到设备名"
    }

    private let uptime: () -> TimeInterval
    private let started: TimeInterval
    private var readStarted: TimeInterval = 0
    private var readCount = 0
    private var completedReadTime: TimeInterval = 0
    private var staleReads = 0
    private var windowBaseline: (time: TimeInterval, readTime: TimeInterval)?
    private var observed = Set<Stage>()

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        started = uptime()
    }

    func consume(_ sample: ControllerReadSample, ended: TimeInterval, fresh: Bool) {
        beginRead(at: sample.started)
        for (stage, time) in sample.stages where fresh || stage == .window || stage == .table {
            record(stage, at: time)
        }
        endRead(at: ended)
        if !fresh { staleReads += 1 }
    }

    func beginRead(at time: TimeInterval? = nil) {
        readStarted = time ?? uptime()
        readCount += 1
    }

    func endRead(at time: TimeInterval? = nil) {
        completedReadTime += (time ?? uptime()) - readStarted
    }

    func record(_ stage: Stage, at time: TimeInterval? = nil) {
        guard observed.insert(stage).inserted else { return }
        let now = time ?? uptime()
        let currentReadTime = now - readStarted
        let totalReadTime = completedReadTime + currentReadTime
        var message = "UU 识别计时 · \(stage.rawValue) · 连入后 \(seconds(now - started)) 秒 · 第 \(readCount) 次读取已耗时 \(seconds(currentReadTime)) 秒"
        switch stage {
        case .window:
            windowBaseline = (now, totalReadTime)
        case .remoteControlRow, .name:
            // 取名必先确认这一行，因此两种首次观测之前的完整读取都未取到名称。
            message += summary(misses: readCount - 1, now: now, totalReadTime: totalReadTime)
        case .table:
            break
        }
        Log.info(message)
    }

    func timeoutSummary() -> String {
        guard !observed.contains(.name) else { return "" }
        return summary(misses: readCount, now: uptime(), totalReadTime: completedReadTime)
    }

    private func summary(misses: Int, now: TimeInterval, totalReadTime: TimeInterval) -> String {
        var text = " · 已完成的无名读取 \(misses) 次，累计 \(seconds(completedReadTime)) 秒"
        if staleReads > 0 { text += "（含过期未采用 \(staleReads) 次）" }
        if let windowBaseline {
            let elapsed = now - windowBaseline.time
            let reading = totalReadTime - windowBaseline.readTime
            text += " · 窗口可读后 \(seconds(elapsed)) 秒（读取 \(seconds(reading)) 秒，读取外间隔 \(seconds(max(0, elapsed - reading))) 秒）"
        }
        return text
    }

    private func seconds(_ value: TimeInterval) -> String {
        String(format: "%.3f", value)
    }
}
