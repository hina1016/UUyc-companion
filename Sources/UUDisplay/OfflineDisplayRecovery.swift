// 有线显示器可能已经被启用，仍在等待 macOS 选择要显示的内容。
// 仅处理本次切屏前已在输出、断开时仍待恢复的原屏。显示执行器负责核实最终输出。
import AppKit
import ApplicationServices

final class OfflineDisplayRecovery {
    private static let center = "com.apple.controlcenter"
    private static let helper = "com.apple.controlcenter.helper"
    private static let menuBar = "com.apple.MenuBarAgent"
    private static let settings = "com.apple.systempreferences"
    private static let devicePrefix = "screen-mirroring-device-"
    private let queue: DispatchQueue
    private let requestLock = NSLock()
    private var processing = false
    private var latestRequest: (() -> Void)?
    private let application: (String) -> AXUIElement?
    private let eligible: (CGDirectDisplayID) -> Bool
    private let trusted: () -> Bool
    private let now: () -> TimeInterval
    private let pause: () -> Void
    private let openMenuBarSettings: () -> Bool
    // 仅在 queue 上读写。已经打开菜单但后续无法唯一定位目标，也须退避。
    private var lastAttempt: [CGDirectDisplayID: TimeInterval] = [:]
    private var lastReport: [CGDirectDisplayID: (time: TimeInterval, reason: String)] = [:]
    private var lastDisconnectGeneration: Int?
    private var lastPowerGeneration: Int?
    private var verifiedHardware: [CGDirectDisplayID: (CGDirectDisplayID) -> Bool] = [:]

    init(application: @escaping (String) -> AXUIElement? = OfflineDisplayRecovery.applicationElement,
         eligible: @escaping (CGDirectDisplayID) -> Bool = OfflineDisplayRecovery.isOfflineTarget,
         trusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pause: @escaping () -> Void = { Thread.sleep(forTimeInterval: 0.12) },
         openMenuBarSettings: @escaping () -> Bool = {
             guard let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") else { return false }
             return NSWorkspace.shared.open(url)
         },
         queue: DispatchQueue = DispatchQueue(label: "uudisplay.offline-display-recovery", qos: .utility)) {
        self.application = application
        self.eligible = eligible
        self.trusted = trusted
        self.now = now
        self.pause = pause
        self.openMenuBarSettings = openMenuBarSettings
        self.queue = queue
    }

    func request(_ ids: [CGDirectDisplayID], disconnectGeneration: Int = 0, powerGeneration: Int = 0,
                 onInteraction: @escaping (CGDirectDisplayID) -> Void = { _ in }, whileDisconnected: @escaping () -> Bool) {
        guard !ids.isEmpty else { return }
        requestLock.lock()
        // 旧一轮 AX 可能还在返回。只保留最新请求，等它结束后立即处理，不占用主线程。
        latestRequest = {
            // 相邻两次真实断开可能不到 30 秒，每次都需要在虚拟屏撤销前处理。
            if self.lastDisconnectGeneration != disconnectGeneration || self.lastPowerGeneration != powerGeneration {
                self.lastPowerGeneration = powerGeneration
                self.lastDisconnectGeneration = disconnectGeneration
                self.lastAttempt.removeAll()
                self.lastReport.removeAll()
                self.verifiedHardware.removeAll()
            }
            let time = self.now()
            self.lastAttempt = self.lastAttempt.filter { time - $0.value < 30 }
            self.lastReport = self.lastReport.filter { time - $0.value.time < 30 }
            let trusted = self.trusted()
            let batch = Set(ids)
            for id in batch.sorted() where self.lastAttempt[id] == nil {
                var stopped: String?
                let allowed = {
                    guard self.eligibleOriginal(id) else { stopped = "未核实待恢复的离线实体屏"; return false }
                    guard DispatchQueue.main.sync(execute: whileDisconnected) else { stopped = "远控断开状态已变化"; return false }
                    return true
                }
                let result: String
                if !trusted { result = "缺少辅助功能权限" }
                else if allowed() {
                    result = self.recover(id, batch: batch, whileDisconnected: whileDisconnected, allowed: allowed, beginInteraction: {
                        DispatchQueue.main.sync {
                            if whileDisconnected() { onInteraction(id) }
                        }
                    })
                }
                else { result = "已中止" }
                let reason = stopped ?? result
                if self.lastReport[id]?.reason != reason {
                    self.lastReport[id] = (self.now(), reason)
                    Log.info("原生显示恢复 #\(id)：\(reason)")
                }
            }
        }
        let shouldStart = !processing
        processing = true
        requestLock.unlock()
        if shouldStart { queue.async { while let request = self.takeRequest() { request() } } }
    }

    private func takeRequest() -> (() -> Void)? {
        requestLock.lock()
        defer { requestLock.unlock() }
        let request = latestRequest
        latestRequest = nil
        if request == nil { processing = false }
        return request
    }

    private static func applicationElement(_ bundle: String) -> AXUIElement? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let app = apps.first else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    private static func isOfflineTarget(_ id: CGDirectDisplayID) -> Bool {
        PhysicalDisplays.pending?.contains(id) == true && DisplayManager.isExpectedRecoveryTarget(id) && VirtualDisplayIdentityPool.isPhysicalCandidate(id)
            && CGDisplayVendorNumber(id) != 0 && CGDisplayModelNumber(id) != 0
            && CGDisplayIsBuiltin(id) == 0 && CGDisplayIsOnline(id) == 0
    }

    // 每次尝试仅返回一个结果；记录固定的步骤文字，不写设备名或读到的任何界面内容。
    private func recover(_ id: CGDirectDisplayID, batch: Set<CGDirectDisplayID>, whileDisconnected: () -> Bool,
                         allowed: () -> Bool, beginInteraction: () -> Void) -> String {
        guard let center = application(Self.center), let windows = elements(center, kAXWindowsAttribute) else { return "无法读取控制中心窗口" }
        guard windows.contains(where: isUnselectedShield) else { return "未读到等待选择用途的遮罩" }
        guard let choosers = chooserWindows() else { return "无法读取系统选择器窗口" }
        guard choosers.isEmpty else { return "系统选择器已打开" }
        let identifier = Self.devicePrefix + "Display:\(id)"
        var interactionBegan = false

        func press(_ element: AXUIElement, _ action: String = kAXPressAction, stage: String) -> String? {
            guard enabled(element) else { return "\(stage)控件未启用" }
            guard actions(element).contains(action) else { return "\(stage)缺少所需的辅助功能动作" }
            guard allowed() else { return "已中止" }
            if !interactionBegan {
                guard elements(center, kAXWindowsAttribute)?.contains(where: isUnselectedShield) == true else { return "交互前遮罩已消失或不可读" }
                guard chooserWindows()?.isEmpty == true else { return "交互前系统选择器已打开或不可读" }
                beginInteraction()
                guard allowed() else { return "已中止" }
                interactionBegan = true
            }
            lastAttempt[id] = now()
            let error = AXUIElementPerformAction(element, action as CFString)
            return error == .success ? nil : "\(stage)动作失败（AXError=\(error.rawValue)）"
        }

        func menu() -> [AXUIElement] {
            guard let windows = elements(center, kAXWindowsAttribute) else { return [] }
            return tree(windows.filter { string($0, kAXTitleAttribute) != "Screen Mirroring shield" })
        }
        func hasRows(_ nodes: [AXUIElement]) -> Bool {
            nodes.contains { role($0) == kAXCheckBoxRole && identifierOf($0).hasPrefix(Self.devicePrefix) }
        }
        func module(_ nodes: [AXUIElement]) -> AXUIElement? {
            only(nodes.filter { identifierOf($0) == "controlcenter-screen-mirroring" && enabled($0) })
        }
        func openedMenu() -> [AXUIElement]? {
            let nodes = menu()
            return hasRows(nodes) || module(nodes) != nil ? nodes : nil
        }

        var nodes = menu()
        if !hasRows(nodes), module(nodes) == nil {
            guard let bar = application(Self.menuBar), let extras = element(bar, kAXExtrasMenuBarAttribute) else { return "无法读取系统菜单栏" }
            let items = tree([extras]).filter { role($0) == kAXMenuBarItemRole && string($0, kAXSubroleAttribute) == "AXMenuExtra" }
            let mirror = items.filter { identifierOf($0) == "com.apple.menuextra.screen-mirroring" }
            let primary = items.filter { identifierOf($0) == "com.apple.menuextra.controlcenter" }
            let candidates = mirror.isEmpty ? primary : mirror
            guard let item = only(candidates) else { return candidates.isEmpty ? "未找到菜单栏入口" : "菜单栏存在多个候选入口" }
            guard windows.allSatisfy(isUnselectedShield) else { return "控制中心已有其他面板" }
            // 普通单击打开控制面板；AXShowMenu 会进入菜单栏编辑菜单。
            if let failure = press(item, stage: "打开菜单栏") { return failure }
            if let opened = wait(allowed, for: openedMenu) {
                nodes = opened
            } else {
                // 系统只有占位桌面时，菜单栏图标可能没有可用位置。系统设置里的按钮也能打开控制中心。
                func mayOpenPanel() -> Bool {
                    guard allowed(), let current = elements(center, kAXWindowsAttribute), !current.isEmpty,
                          current.allSatisfy(isUnselectedShield) else { return false }
                    return chooserWindows()?.isEmpty == true
                }
                func controlsButtons() -> [AXUIElement] {
                    guard let app = application(Self.settings), let windows = elements(app, kAXWindowsAttribute) else { return [] }
                    return tree(windows).filter { role($0) == kAXButtonRole && labeled($0, ["添加控制…", "Add Controls…"]) }
                }
                guard mayOpenPanel() else { return "系统设置后备已取消：遮罩或系统面板已变化" }
                var buttons = controlsButtons()
                if buttons.isEmpty {
                    guard mayOpenPanel(), openMenuBarSettings() else { return "未打开系统设置的菜单栏页面" }
                    guard let found = wait(mayOpenPanel, attempts: 20, for: {
                        let buttons = controlsButtons()
                        return buttons.isEmpty ? nil : buttons
                    }) else { return "系统设置后备未取得添加控制按钮或已取消" }
                    buttons = found
                }
                guard let add = only(buttons) else { return "系统设置中添加控制按钮不唯一" }
                guard mayOpenPanel() else { return "添加控制前遮罩或系统面板已变化" }
                if let failure = press(add, stage: "打开添加控制") { return failure }
                guard let opened = wait(allowed, attempts: 20, for: openedMenu) else { return "添加控制已响应，未读到屏幕镜像模块或设备列表" }
                nodes = opened
            }
        }
        if !hasRows(nodes) {
            guard let item = module(nodes) else { return "无法唯一定位屏幕镜像模块" }
            guard let detail = only(actions(item).filter { action in
                var description: CFString?
                guard AXUIElementCopyActionDescription(item, action as CFString, &description) == .success else { return false }
                return ["显示详细信息", "show details"].contains((description as String?)?.lowercased() ?? "")
            }) else { return "无法唯一定位显示详细信息动作" }
            if let failure = press(item, detail, stage: "打开屏幕镜像详情") { return failure }
            guard let opened = wait(allowed, for: {
                let nodes = menu()
                return hasRows(nodes) ? nodes : nil
            }) else { return "未读到屏幕镜像设备列表" }
            nodes = opened
        }

        let rows = nodes.filter { role($0) == kAXCheckBoxRole && identifierOf($0).hasPrefix(Self.devicePrefix) }
        guard let row = only(rows.filter { identifierOf($0) == identifier }), enabled(row) else { return "无法唯一定位可用的目标有线设备行" }
        guard let name = string(row, kAXDescriptionAttribute), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "目标设备名称缺失" }
        let namesakes = rows.filter { string($0, kAXDescriptionAttribute) == name }
        guard areOriginalRows(namesakes, batch: batch) else { return "目标设备名称与其他设备冲突" }
        let controls = nodes.filter { identifierOf($0) == identifier && role($0) == kAXButtonRole }
        guard let choose = only(controls.filter { labeled($0, ["Choose Content", "选取内容"]) }) else { return "目标行缺少唯一的选取内容按钮" }
        guard elements(center, kAXWindowsAttribute)?.contains(where: isUnselectedShield) == true else { return "选取内容前遮罩已消失或不可读" }
        guard let choosers = chooserWindows() else { return "选取内容前无法读取系统选择器" }
        guard choosers.isEmpty else { return "选取内容前系统选择器已打开" }
        if let failure = press(choose, stage: "选取内容") { return failure }

        // 选取内容后系统可能先撤下原来的遮罩，再显示选项，不能重新要求遮罩仍可见。
        var reason = "未找到系统选择器"
        var openedWindow: AXUIElement?
        var submitted = false
        defer {
            if let openedWindow {
                // 某块屏选模失败时，只撤回本轮亲手打开且硬件身份仍可确定的选择器，给下一次尝试让出面板。
                if !submitted, allowed(), verifiedHardware[id] != nil, let windows = chooserWindows(),
                   let window = only(windows), CFEqual(window, openedWindow) {
                    let nodes = tree([window])
                    if chooserLanguage(in: window, nodes: nodes, name: name) != nil,
                       let cancel = only(nodes.filter({ role($0) == kAXButtonRole && labeled($0, ["Cancel", "取消"]) })) {
                        _ = press(cancel, stage: "取消本次选择器")
                    }
                }
                if batch.contains(where: { $0 > id }) {
                    // 该屏已提交后可以马上上线；等待这张窗口消失时只需核实远控仍然断开。
                    _ = wait({ DispatchQueue.main.sync(execute: whileDisconnected) }, for: { () -> Bool? in
                        guard let windows = self.chooserWindows(), !windows.contains(where: { CFEqual($0, openedWindow) }) else { return nil }
                        return true
                    })
                }
            }
        }
        guard let option = wait(allowed, for: { self.chooserButton(for: name, openedWindow: &openedWindow, confirming: false, reason: &reason) }) else { return reason }
        if let failure = press(option, stage: "选择扩展显示器") { return failure }
        guard let confirm = wait(allowed, for: { self.chooserButton(for: name, openedWindow: &openedWindow, confirming: true, reason: &reason) }) else { return reason }
        if let failure = press(confirm, stage: "确认扩展显示器") { return failure }
        submitted = true
        return "已提交扩展，等待系统读回"
    }

    private func areOriginalRows(_ rows: [AXUIElement], batch: Set<CGDirectDisplayID>) -> Bool {
        // 原屏一旦恢复会从下一批待处理列表消失，控制中心仍可能列出它。只允许本次断开中核实过的同名原屏。
        let candidates = batch.union(verifiedHardware.keys)
        let identifiers = Dictionary(uniqueKeysWithValues: candidates.map { (Self.devicePrefix + "Display:\($0)", $0) })
        let ids = rows.compactMap { identifiers[identifierOf($0)] }
        guard ids.count == rows.count, Set(ids).count == ids.count else { return false }
        let current = ids.filter { batch.contains($0) && eligibleOriginal($0) }
        for id in ids where !current.contains(id) {
            guard let matchesHardware = verifiedHardware[id], ids.filter(matchesHardware) == [id] else { return false }
        }
        for id in current where verifiedHardware[id] == nil {
            let matchesHardware = DisplayManager.recoveryHardwareMatches(id)
            if matchesHardware(id) { verifiedHardware[id] = matchesHardware }
        }
        return true
    }

    private func eligibleOriginal(_ id: CGDirectDisplayID) -> Bool {
        eligible(id) && (verifiedHardware[id]?(id) ?? true)
    }

    private func isUnselectedShield(_ window: AXUIElement) -> Bool {
        guard string(window, kAXTitleAttribute) == "Screen Mirroring shield" else { return false }
        return tree([window]).contains { node in
            guard role(node) == kAXStaticTextRole, let text = string(node, kAXValueAttribute) else { return false }
            let label = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return [("Choose to Mirror or Extend Display from the ", " menu"), ("从", "菜单中选择镜像或扩展显示器")].contains { start, end in
                label.hasPrefix(start) && label.hasSuffix(end) &&
                    !label.dropFirst(start.count).dropLast(end.count).trimmingCharacters(in: .whitespaces).isEmpty
            }
        }
    }

    private func chooserWindows() -> [AXUIElement]? {
        guard let helper = application(Self.helper) else { return [] }
        return elements(helper, kAXWindowsAttribute)
    }

    private enum ChooserLanguage { case english, chinese }

    private func chooserLanguage(in window: AXUIElement, nodes: [AXUIElement], name: String) -> ChooserLanguage? {
        let english = "What do you want to show on “\(name)”?", chinese = "要在“\(name)”上显示什么内容？"
        let headings = [window] + nodes.filter { role($0) == kAXStaticTextRole }
        let isEnglish = headings.contains { labeled($0, [english]) }
        let isChinese = headings.contains { labeled($0, [chinese]) }
        guard isEnglish != isChinese else { return nil }
        return isEnglish ? .english : .chinese
    }

    private func chooserButton(for name: String, openedWindow: inout AXUIElement?, confirming: Bool, reason: inout String) -> AXUIElement? {
        reason = "无法读取系统选择器窗口"
        guard let windows = chooserWindows() else { return nil }
        reason = windows.isEmpty ? "未找到系统选择器" : "系统选择器存在多个窗口"
        guard let window = only(windows) else { return nil }
        reason = "扩展前后系统选择器窗口已变化"
        guard openedWindow.map({ CFEqual($0, window) }) ?? true else { return nil }
        openedWindow = window
        let nodes = tree([window])
        reason = "系统选择器标题与目标有线设备不匹配"
        guard let language = chooserLanguage(in: window, nodes: nodes, name: name) else { return nil }
        reason = confirming ? "系统选择器缺少唯一可用的扩展确认按钮" : "系统选择器缺少唯一的扩展选项"
        let buttons = nodes.filter { role($0) == kAXButtonRole }
        if language == .english {
            guard let option = only(buttons.filter { labeled($0, ["Extended Display"]) }) else { return nil }
            if !confirming { return option }
            guard let confirm = only(buttons.filter { labeled($0, ["Extend Display"]) }), !CFEqual(option, confirm), enabled(confirm) else { return nil }
            return confirm
        }
        let extend = buttons.filter { labeled($0, ["扩展显示器"]) }
        let defaultButton = element(window, kAXDefaultButtonAttribute)
        if confirming {
            guard extend.count == 2, enabled(extend[1]), defaultButton.map({ CFEqual($0, extend[1]) }) ?? true else { return nil }
            return extend[1]
        }
        // 镜像可能是当前选项；选择扩展前，确认按钮还叫「开始镜像」。
        if extend.count == 1 {
            guard ["整个屏幕", "窗口或App", "取消"].allSatisfy({ title in buttons.contains { labeled($0, [title]) } }) else { return nil }
        }
        guard (1...2).contains(extend.count), defaultButton.map({ !CFEqual($0, extend[0]) }) ?? true else { return nil }
        return extend[0]
    }

    private func wait<T>(_ allowed: () -> Bool, attempts: Int = 10, for read: () -> T?) -> T? {
        for attempt in 0..<attempts {
            guard allowed() else { return nil }
            if let result = read() { return result }
            if attempt + 1 < attempts { pause() }
        }
        return nil
    }

    private func tree(_ roots: [AXUIElement]) -> [AXUIElement] {
        var result: [AXUIElement] = [], seen = Set<AXUIElement>()
        var truncated = false
        func visit(_ node: AXUIElement, depth: Int) {
            guard !truncated, seen.insert(node).inserted else { return }
            guard depth < 22, result.count < 512 else { truncated = true; return }
            // AX 超时仅作用于设置它的句柄，应用根上的设置不会传给子元素。
            AXUIElementSetMessagingTimeout(node, 0.25)
            result.append(node)
            for child in elements(node, kAXChildrenAttribute) ?? [] { visit(child, depth: depth + 1) }
        }
        for root in roots { visit(root, depth: 0) }
        return truncated ? [] : result
    }

    private func attribute(_ node: AXUIElement, _ key: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
    }
    private func string(_ node: AXUIElement, _ key: String) -> String? { attribute(node, key) as? String }
    private func elements(_ node: AXUIElement, _ key: String) -> [AXUIElement]? { attribute(node, key) as? [AXUIElement] }
    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    private func role(_ node: AXUIElement) -> String? { string(node, kAXRoleAttribute) }
    private func identifierOf(_ node: AXUIElement) -> String { string(node, kAXIdentifierAttribute) ?? "" }
    private func enabled(_ node: AXUIElement) -> Bool { attribute(node, kAXEnabledAttribute) as? Bool == true }
    private func labeled(_ node: AXUIElement, _ values: [String]) -> Bool {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
            string(node, key).map(values.contains) == true
        }
    }
    private func actions(_ node: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(node, &names) == .success ? names as? [String] ?? [] : []
    }
    private func only<T>(_ values: [T]) -> T? { values.count == 1 ? values[0] : nil }
}
