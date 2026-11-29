import Darwin
import Foundation

enum ConfigStore {
    static let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

@main struct HeartbeatTests {
    static func main() throws {
        let files = FileManager.default
        try files.createDirectory(at: ConfigStore.dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: ConfigStore.dir) }
        let marker = ConfigStore.dir.appendingPathComponent("connected-app")
        let executable = Bundle.main.executableURL!
        let beforeLaunch = Date(timeIntervalSince1970: 1)
        let pid = getpid()

        // 已安装旧版的心跳只含 PID，可以有换行。
        try "\(pid)\n".write(to: Heartbeat.appURL, atomically: true, encoding: .utf8)
        let legacy = Heartbeat.read(Heartbeat.appURL)!
        precondition(legacy.pid == pid && legacy.belongsToProcess(at: executable) && !legacy.reportsConnection)
        precondition(!legacy.belongsToProcess(at: ConfigStore.dir.appendingPathComponent("unrelated")))
        for input in ["", "1", "-3", "not-a-pid"] {
            try input.write(to: Heartbeat.watchdogURL, atomically: true, encoding: .utf8)
            precondition(Heartbeat.read(Heartbeat.watchdogURL) == nil)
        }
        Heartbeat.beat(Heartbeat.watchdogURL)
        precondition(Heartbeat.alive(Heartbeat.watchdogURL, maxAge: 10))
        try files.setAttributes([.modificationDate: beforeLaunch], ofItemAtPath: Heartbeat.watchdogURL.path)
        precondition(!Heartbeat.alive(Heartbeat.watchdogURL, maxAge: 10))
        let oldPID = Heartbeat.read(Heartbeat.watchdogURL)!
        precondition(oldPID.pid == pid && !oldPID.belongsToProcess(at: executable))

        try "\(getppid())".write(to: marker, atomically: true, encoding: .utf8)
        precondition(!legacy.reportsConnection, "其他进程的标记不能保活本次会话")
        Heartbeat.beatApp(connected: false)
        precondition(!files.fileExists(atPath: marker.path))
        Heartbeat.beatApp(connected: true)
        let connected = Heartbeat.read(Heartbeat.appURL)!
        precondition(connected.reportsConnection)
        try files.setAttributes([.modificationDate: beforeLaunch], ofItemAtPath: marker.path)
        precondition(!connected.reportsConnection, "旧进程的连接标记不能因 PID 被复用而延长新会话")
        Heartbeat.beatApp(connected: false)
        precondition(!connected.reportsConnection && !files.fileExists(atPath: marker.path))
        Heartbeat.beatApp(connected: true)
        precondition(!oldPID.reportsConnection && Heartbeat.read(Heartbeat.appURL)!.reportsConnection)
        print("PASS: heartbeat identity, legacy PID files, connection changes, stale markers, expiry and PID reuse")
    }
}
