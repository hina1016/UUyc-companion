import AppKit
import IOKit.pwr_mgt

/// 只跟踪当前 UU 安装内的被控服务。未知版本、进程切换和查询失败不能证明会话已经结束。
struct UUSessionPower {
    let serverPID: pid_t
    let held: Bool

    static var clientAndServerStopped: Bool {
        UUReader.app == nil && !NSWorkspace.shared.runningApplications.contains {
            $0.executableURL?.lastPathComponent == "UURemoteServer" && !$0.isTerminated
        }
    }

    static func read() -> Self? {
        guard let bundle = UUReader.app?.bundleURL else { return nil }
        let executable = bundle.appendingPathComponent("Contents/Helpers/UURemoteServer")
        let servers = NSWorkspace.shared.runningApplications.filter { $0.executableURL?.path == executable.path }
        guard servers.count == 1, let server = servers.first else { return nil }
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let assertions = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]], !server.isTerminated else { return nil }
        let owned = assertions[NSNumber(value: server.processIdentifier)] ?? []
        let held = owned.contains { row in
            row[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleDisplaySleep
                && row[kIOPMAssertionNameKey] as? String == "UURemote Disable Display Sleep"
                && (row[kIOPMAssertionLevelKey] as? NSNumber)?.intValue == kIOPMAssertionLevelOn
        }
        return Self(serverPID: server.processIdentifier, held: held)
    }
}
