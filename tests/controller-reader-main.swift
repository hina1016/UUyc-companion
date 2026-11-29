import AppKit
import ApplicationServices

// 用真实 AX 句柄承载内存树，替代跨进程属性读取；不启动 UU、不创建窗口或显示器。
private var nodes: [AXUIElement: [String: AnyObject]] = [:]
private var visited = Set<AXUIElement>()
private let appPID: pid_t = 900_001
final class NSRunningApplication {
    let processIdentifier = appPID
    static func runningApplications(withBundleIdentifier _: String) -> [NSRunningApplication] { [NSRunningApplication()] }
}
func AXUIElementCopyAttributeValue(_ el: AXUIElement, _ key: CFString, _ output: UnsafeMutablePointer<AnyObject?>) -> AXError {
    visited.insert(el)
    output.pointee = nodes[el]?[key as String]
    return output.pointee == nil ? .noValue : .success
}
func AXUIElementCopyMultipleAttributeValues(_ el: AXUIElement, _ keys: CFArray, _ options: AXCopyMultipleAttributeOptions,
                                            _ output: UnsafeMutablePointer<CFArray?>) -> AXError {
    visited.insert(el)
    output.pointee = (keys as! [String]).map { nodes[el]?[$0] ?? NSNull() } as CFArray
    return .success
}
enum Log { static func info(_ message: String) {} }

private func node(_ role: String, _ children: [AXUIElement] = [], text: String? = nil) -> AXUIElement {
    let handle = AXUIElementCreateApplication(appPID + Int32(nodes.count + 1))
    nodes[handle] = [kAXRoleAttribute: role as NSString, kAXChildrenAttribute: children as NSArray]
    if let text { nodes[handle]?[kAXValueAttribute] = text as NSString }
    return handle
}

@main struct ControllerReaderTests {
    static func main() {
        let app = AXUIElementCreateApplication(appPID)
        nodes[app] = [:]
        precondition(UUReader.readControllers() == nil)
        let row = node(kAXRowRole, [node(kAXStaticTextRole, text: "连接时长 00:10"),
                                    node(kAXStaticTextRole, text: "控制端甲"), node(kAXStaticTextRole, text: "远程控制")])
        let table = node(kAXTableRole, [row])
        nodes[table]?[kAXRowsAttribute] = [row] as NSArray
        let unrelated = node(kAXGroupRole)
        let sidebar = node(kAXScrollAreaRole, [unrelated])
        let heading = node(kAXStaticTextRole, text: "本机被控中")
        let window = node(kAXWindowRole, [sidebar, heading, table])
        nodes[app]?[kAXWindowsAttribute] = [window] as NSArray
        visited = []
        let sample = ControllerReadSample()
        precondition(UUReader.readControllers(sample: sample) == ["控制端甲"])
        precondition(!visited.contains(unrelated) && sample.nameRowStarted != nil)
        precondition(sample.stages.map(\.0) == [.window, .table, .remoteControlRow, .name])

        let otherRow = node(kAXRowRole, [node(kAXStaticTextRole, text: "远程控制"), node(kAXStaticTextRole, text: "控制端乙")])
        // AXRows 的顺序可与 AXChildren 不同；多行沿用原先序并去重。
        nodes[table]?[kAXRowsAttribute] = [row, otherRow] as NSArray
        nodes[table]?[kAXChildrenAttribute] = [otherRow, row, otherRow] as NSArray
        precondition(UUReader.readControllers() == ["控制端乙", "控制端甲"])
        nodes[table]?[kAXRowsAttribute] = nil
        // UU 的设备侧栏也有「远程控制」和计时。在另一个窗口打开时，它不能成为入站会话来源。
        let action = node(kAXStaticTextRole, text: "远程控制")
        let localRow = node(kAXRowRole, [node(kAXStaticTextRole, text: "登记设备甲"), action,
                                        node(kAXStaticTextRole, text: "本机"), node(kAXStaticTextRole, text: "连接时长 00:03")])
        let deviceRow = node(kAXRowRole, [node(kAXStaticTextRole, text: "登记设备乙"), action])
        let deviceTable = node(kAXTableRole, [deviceRow, localRow])
        let otherWindow = node(kAXWindowRole, [node(kAXSplitGroupRole, [node(kAXScrollAreaRole, [deviceTable])])])
        nodes[app]?[kAXWindowsAttribute] = [otherWindow, window] as NSArray
        visited = []
        let multiple = ControllerReadSample()
        let connected = UUReader.readControllers(sample: multiple)
        precondition(connected == ["控制端乙", "控制端甲"] && !visited.contains(localRow))
        precondition(multiple.stages.contains { $0.0 == .table })
        var session = UUConnectionState()
        let start = Date(timeIntervalSince1970: 100)
        precondition(session.update(overlay: false, controllers: connected, now: start) == .connected)
        nodes[table]?[kAXRowsAttribute] = [] as NSArray
        nodes[table]?[kAXChildrenAttribute] = [] as NSArray
        let disconnected = UUReader.readControllers()
        precondition(disconnected == [], "被控表格已空，其他窗口的设备行不能维持连接")
        precondition(session.update(overlay: false, controllers: disconnected, now: start.addingTimeInterval(2)) == .disconnected)
        nodes[app]?[kAXWindowsAttribute] = [otherWindow] as NSArray
        precondition(UUReader.readControllers() == [], "被控窗口关闭后，侧栏不能单独触发连入")

        var nested = row
        for _ in 0..<23 { nested = node(kAXGroupRole, [nested]) }
        nodes[window]?[kAXChildrenAttribute] = [nested, window] as NSArray
        nodes[app]?[kAXWindowsAttribute] = [window] as NSArray
        precondition(UUReader.readControllers() == ["控制端甲"])
        let unmarked = node(kAXRowRole, [node(kAXStaticTextRole, text: "无标记")])
        nodes[window]?[kAXChildrenAttribute] = [unmarked] as NSArray
        precondition(UUReader.readControllers() == [])
        print("PASS: scoped controller lookup, multi-window disconnect with device sidebar, legacy rows, cycles and marker guards")
    }
}
