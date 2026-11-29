import Darwin
import Foundation

enum Heartbeat {
    static let appURL = ConfigStore.dir.appendingPathComponent("heartbeat-app")
    static let watchdogURL = ConfigStore.dir.appendingPathComponent("heartbeat-watchdog")
    private static let connectionURL = ConfigStore.dir.appendingPathComponent("connected-app")
    @MainActor private static var reportedConnection: Bool?

    static func beat(_ url: URL) {
        try? "\(getpid())".write(to: url, atomically: true, encoding: .utf8)
    }

    /// 无覆盖窗口的会话由主程序读取被控表格。沿用旧心跳格式，仅在连接变化时更新标记。
    @MainActor static func beatApp(connected: Bool) {
        beat(appURL)
        guard reportedConnection != connected else { return }
        do {
            if connected {
                try "\(getpid())".write(to: connectionURL, atomically: true, encoding: .utf8)
            } else if FileManager.default.fileExists(atPath: connectionURL.path) {
                try FileManager.default.removeItem(at: connectionURL)
            }
            reportedConnection = connected
        } catch { return } // 下个心跳重试。
    }

    struct Sample {
        let pid: pid_t
        let writtenAt: Date
        var age: TimeInterval { Date().timeIntervalSince(writtenAt) }

        /// PID 可复用。核对可执行文件以及进程启动时间，防止将旧心跳归给后来启动的进程。
        func belongsToProcess(at executable: URL) -> Bool {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard pid > 1, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            let actual = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
            return actual == executable.resolvingSymlinksInPath() && processStarted(by: writtenAt)
        }

        private func processStarted(by date: Date) -> Bool {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            let start = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
            return start <= date.timeIntervalSince1970
        }

        var reportsConnection: Bool {
            guard let marker = Heartbeat.read(connectionURL), marker.pid == pid else { return false }
            return processStarted(by: min(writtenAt, marker.writtenAt))
        }
    }

    static func read(_ url: URL) -> Sample? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        // 写方原子替换文件。通过同一描述符读取 PID 和修改时间，不能将两次心跳拼在一起。
        var metadata = stat()
        guard fstat(file.fileDescriptor, &metadata) == 0, let data = try? file.readToEnd(),
              let text = String(data: data, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else { return nil }
        let stamp = metadata.st_mtimespec
        let date = Date(timeIntervalSince1970: Double(stamp.tv_sec) + Double(stamp.tv_nsec) / 1_000_000_000)
        return Sample(pid: pid, writtenAt: date)
    }

    static func alive(_ url: URL, maxAge: TimeInterval) -> Bool {
        guard let hb = read(url) else { return false }
        return kill(hb.pid, 0) == 0 && hb.age < maxAge
    }
}
