// 通过辅助功能 API 读取 UU远程 主界面：设备列表、当前控制端设备名
import AppKit
import ApplicationServices

enum UUReader {
    static let bundleID = "com.netease.uuremote"

    static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    private static func appElement() -> AXUIElement? {
        guard let app else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 1.0)  // UU 卡顿时不阻塞主线程太久
        return ax
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func role(_ el: AXUIElement) -> String? { attr(el, kAXRoleAttribute) as? String }
    private static func value(_ el: AXUIElement) -> String? { attr(el, kAXValueAttribute) as? String }
    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    /// 先序遍历；UU 的 AX 树存在环，必须限制深度
    private static func flatten(_ el: AXUIElement, depth: Int = 0, into out: inout [AXUIElement]) {
        guard depth < 25 else { return }
        out.append(el)
        for k in children(el) {
            flatten(k, depth: depth + 1, into: &out)
        }
    }

    private static func windows() -> [AXUIElement] {
        guard let ax = appElement() else { return [] }
        return (attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    static var hasMainWindow: Bool { !windows().isEmpty }

    /// 点 UU 菜单栏图标里的「显示主界面」
    @discardableResult
    static func showMainWindow() -> Bool {
        guard let ax = appElement(), let bar = attr(ax, kAXExtrasMenuBarAttribute),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        var all: [AXUIElement] = []
        flatten(bar as! AXUIElement, into: &all)
        guard let item = all.first(where: { (attr($0, kAXIdentifierAttribute) as? String) == "showWindow" }) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    /// 读取「全部设备」列表。主窗口不存在返回 nil。
    /// 结构：分组标题（电脑 / 手机/平板）→ 32 号设备图标 + 设备名 [+ 「本机」]
    static func readDevices() -> [UUDevice]? {
        let wins = windows()
        guard !wins.isEmpty else { return nil }
        var all: [AXUIElement] = []
        wins.forEach { flatten($0, into: &all) }

        var group: Bool?  // true = 电脑组
        var pendingIcon = false
        var pendingPlatform = ""
        var pendingY: CGFloat = 0
        var ys: [String: CGFloat] = [:]  // AX 顺序与界面相反，按图标的纵坐标排回 UU 的显示顺序
        var result: [UUDevice] = []
        for el in all {
            switch role(el) {
            case kAXImageRole:
                let d = attr(el, kAXDescriptionAttribute) as? String ?? ""
                pendingIcon = d.hasPrefix("icon device") && d.contains(" 32")
                if pendingIcon {
                    pendingPlatform = d.split(separator: " ").dropFirst(2).first.map(String.init) ?? ""
                    var pt = CGPoint.zero
                    if let v = attr(el, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() {
                        AXValueGetValue(v as! AXValue, .cgPoint, &pt)
                    }
                    pendingY = pt.y
                }
            case kAXStaticTextRole:
                guard let v = value(el)?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { continue }
                if v == "电脑" { group = true; pendingIcon = false }
                else if v == "手机/平板" { group = false; pendingIcon = false }
                else if v == "本机", let last = result.popLast() {
                    result.append(UUDevice(name: last.name, isComputerGroup: last.isComputerGroup, isSelf: true, platform: last.platform))
                } else if pendingIcon, let g = group {
                    if !result.contains(where: { $0.name == v }) {
                        result.append(UUDevice(name: v, isComputerGroup: g, isSelf: false, platform: pendingPlatform))
                        ys[v] = pendingY
                    }
                    pendingIcon = false
                }
            default:
                break
            }
        }
        return result.enumerated().sorted { (ys[$0.element.name] ?? 0, $0.offset) < (ys[$1.element.name] ?? 0, $1.offset) }.map(\.element)
    }

    /// 已定位的「本机被控中」表格就是会话来源，包括空表。设备列表也可能出现「远程控制」。
    static func readControllers(sample: ControllerReadSample? = nil) -> [String]? {
        let wins = windows()
        guard !wins.isEmpty else { return nil }
        sample?.record(.window)
        let tables = wins.compactMap(controlledTable(in:))
        guard !tables.isEmpty else {
            return controllerNames(in: wins, excludingDeviceList: true, sample: sample)
        }
        sample?.record(.table)
        let roots = tables.flatMap { table -> [AXUIElement] in
            guard let rows = attr(table, kAXRowsAttribute) as? [AXUIElement] else { return [table] }
            if rows.count <= 1 { return rows }
            // 多行时沿用界面树的顺序；部分版本只通过 AXRows 暴露行。
            let tableChildren = children(table)
            return tableChildren.isEmpty ? rows : tableChildren
        }
        return controllerNames(in: roots, excludingDeviceList: false, sample: sample)
    }

    private static func controlledTable(in window: AXUIElement) -> AXUIElement? {
        var sawHeading = false
        for item in children(window) {
            switch role(item) {
            case kAXStaticTextRole where !sawHeading:
                sawHeading = value(item) == "本机被控中"
            case kAXTableRole where sawHeading:
                return item
            default:
                break
            }
        }
        return nil
    }

    private static let nodeAttributes = [kAXRoleAttribute, kAXChildrenAttribute, kAXValueAttribute] as CFArray

    private static func controllerNames(in roots: [AXUIElement], excludingDeviceList: Bool, sample: ControllerReadSample?) -> [String] {
        var rows: [(table: AXUIElement?, depth: Int, started: TimeInterval, texts: [String])] = []
        var activeRows: [Int] = []
        var path = Set<AXUIElement>()
        func visit(_ element: AXUIElement, table: AXUIElement?, depth: Int) {
            // 查找行从窗口限深；已找到的行从行根重新限深，以兼容旧版深嵌套结构。
            let inRowRange = activeRows.last.map { depth - rows[$0].depth < 25 } ?? false
            guard depth < 25 || inRowRange, path.insert(element).inserted else { return }
            defer { path.remove(element) }
            var result: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(element, nodeAttributes, [], &result)
            let values = result as? [AnyObject]
            let nodeRole: String?
            let children: [AXUIElement]
            let text: String?
            if status == .success, let values, values.count == 3 {
                nodeRole = values[0] as? String
                children = values[1] as? [AXUIElement] ?? []
                text = values[2] as? String
            } else {
                nodeRole = role(element)
                children = Self.children(element)
                text = nodeRole == kAXStaticTextRole && !activeRows.isEmpty ? value(element) : nil
            }
            let enclosingTable = nodeRole == kAXTableRole ? element : table
            let beginsRow = nodeRole == kAXRowRole && depth < 25
            if beginsRow {
                activeRows.append(rows.count)
                rows.append((enclosingTable, depth, ProcessInfo.processInfo.systemUptime, []))
            }
            if nodeRole == kAXStaticTextRole, let text {
                for index in activeRows where depth - rows[index].depth < 25 {
                    rows[index].texts.append(text)
                }
            }
            for child in children { visit(child, table: enclosingTable, depth: depth + 1) }
            if beginsRow { activeRows.removeLast() }
        }
        for root in roots { visit(root, table: nil, depth: 0) }
        // 旧界面的设备列表可通过「本机」标记识别。整张设备表里的操作都不能证明入站连接。
        let deviceTables = Set(rows.compactMap { row in
            excludingDeviceList && row.texts.contains("本机") ? row.table : nil
        })
        var names: [String] = []
        for row in rows where row.texts.contains("远程控制") {
            if excludingDeviceList, row.texts.contains("本机") || row.table.map(deviceTables.contains) == true { continue }
            sample?.record(.remoteControlRow)
            if let name = row.texts.first(where: { $0 != "远程控制" && !$0.hasPrefix("连接时长") && !$0.isEmpty }),
               !names.contains(name) {
                names.append(name)
                if names.count == 1 { sample?.recordName(rowStarted: row.started) }
            }
        }
        return names
    }
}
