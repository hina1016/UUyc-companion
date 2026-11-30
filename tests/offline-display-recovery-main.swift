import AppKit
import ApplicationServices

// 仅用 AX 句柄作为键；属性读取与动作均在内存中完成，不打开控制中心或操作显示器。
private struct Element {
    var attributes: [String: AnyObject]
    var actions: [String: String] = [:]
    var perform: [String: () -> Void] = [:]
}

private var elements: [AXUIElement: Element] = [:]
private var actions: [String] = []

func AXUIElementCopyAttributeValue(_ element: AXUIElement, _ key: CFString, _ output: UnsafeMutablePointer<AnyObject?>) -> AXError {
    output.pointee = elements[element]?.attributes[key as String]
    return output.pointee == nil ? .noValue : .success
}

func AXUIElementCopyActionNames(_ element: AXUIElement, _ output: UnsafeMutablePointer<CFArray?>) -> AXError {
    guard let element = elements[element] else { return .invalidUIElement }
    output.pointee = Array(element.actions.keys) as CFArray
    return .success
}

func AXUIElementCopyActionDescription(_ element: AXUIElement, _ name: CFString, _ output: UnsafeMutablePointer<CFString?>) -> AXError {
    guard let description = elements[element]?.actions[name as String] else { return .actionUnsupported }
    output.pointee = description as CFString
    return .success
}

func AXUIElementPerformAction(_ element: AXUIElement, _ name: CFString) -> AXError {
    guard let work = elements[element]?.perform[name as String] else { return .actionUnsupported }
    work()
    return .success
}

@discardableResult
func AXUIElementSetMessagingTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError {
    elements[element] == nil ? .invalidUIElement : .success
}

enum PhysicalDisplays { static let pending: [CGDirectDisplayID]? = nil }
enum DisplayManager {
    static var hardware: [CGDirectDisplayID: UInt32] = [:]
    static func isExpectedRecoveryTarget(_ id: CGDirectDisplayID) -> Bool { true }
    static func recoveryHardwareMatches(_ id: CGDirectDisplayID) -> (CGDirectDisplayID) -> Bool {
        let identity = hardware[id]
        return { identity != nil && hardware[$0] == identity }
    }
}
enum Log {
    static var lines: [String] = []
    static func info(_ message: String) { lines.append(message) }
}
enum VirtualDisplayIdentityPool {
    static func isPhysicalCandidate(_ id: CGDirectDisplayID) -> Bool { id == 5 }
}

private func node(_ role: String, _ children: [AXUIElement] = [], identifier: String? = nil,
                  title: String? = nil, description: String? = nil, value: AnyObject? = nil,
                  subrole: String? = nil) -> AXUIElement {
    let handle = AXUIElementCreateApplication(900_001 + Int32(elements.count))
    var attributes: [String: AnyObject] = [kAXRoleAttribute: role as NSString, kAXChildrenAttribute: children as NSArray,
                                           kAXEnabledAttribute: NSNumber(value: true)]
    attributes[kAXIdentifierAttribute] = identifier as NSString?
    attributes[kAXTitleAttribute] = title as NSString?
    attributes[kAXDescriptionAttribute] = description as NSString?
    attributes[kAXValueAttribute] = value
    attributes[kAXSubroleAttribute] = subrole as NSString?
    elements[handle] = Element(attributes: attributes)
    for child in children { elements[child]?.attributes[kAXParentAttribute] = handle }
    return handle
}

private func action(_ element: AXUIElement, _ name: String, description: String, label: String,
                    perform: @escaping () -> Void = {}) {
    elements[element]?.actions[name] = description
    elements[element]?.perform[name] = { actions.append(label); perform() }
}

private final class Fixture {
    let menuBar = node(kAXApplicationRole)
    let center = node(kAXApplicationRole)
    let helper = node(kAXApplicationRole)
    let settings = node(kAXApplicationRole)
    let queue = DispatchQueue(label: "test.offline-display-recovery")
    var eligibleIDs: Set<CGDirectDisplayID> = [5]
    var disconnected = true
    var trusted = true
    var time: TimeInterval = 100
    var onPause: (() -> Void)?
    var onConfirm: (() -> Void)?
    var shield: AXUIElement!
    var list: AXUIElement!
    var device: AXUIElement!
    var choice: AXUIElement!
    var picker: AXUIElement!
    var heading: AXUIElement!
    var confirm: AXUIElement!
    var cancel: AXUIElement!
    var menuBarPane: AXUIElement!
    var interactionIDs: [CGDirectDisplayID] = []
    var actionsAtInteraction: [[String]] = []
    private var currentGeneration = 0
    var onMenu: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onDetails: (() -> Void)?
    var onChoose: (() -> Void)?
    var onSelect: (() -> Void)?
    private lazy var recovery = OfflineDisplayRecovery(application: { [self] id in
        switch id {
        case "com.apple.MenuBarAgent": return menuBar
        case "com.apple.controlcenter": return center
        case "com.apple.controlcenter.helper": return helper
        case "com.apple.systempreferences": return settings
        default: return nil
        }
    }, eligible: { [self] in eligibleIDs.contains($0) }, trusted: { [self] in trusted },
    now: { [self] in time }, pause: { [self] in time += 0.1; onPause?() }, openMenuBarSettings: { [self] in
        actions.append("settings")
        elements[settings]?.attributes[kAXWindowsAttribute] = [menuBarPane!] as NSArray
        onOpenSettings?()
        return true
    }, queue: queue)

    init(chinese: Bool = false, pickerName: String = "OLED G42P5", targetID: String = "Display:5",
         sameNameAirPlay: Bool = false, defaultButton: Bool = true, initiallyMirroring: Bool = false, menuSupportsPress: Bool = true,
         missingAnchor: Bool = false) {
        DisplayManager.hardware = [5: 5]
        let displayName = "OLED G42P5"
        let press = kAXPressAction
        let chooseText = chinese ? "选取内容" : "Choose Content"
        let shieldText = chinese ? "从 屏幕共享 菜单中选择镜像或扩展显示器" : "Choose to Mirror or Extend Display\nfrom the Screen Sharing menu"
        shield = node(kAXWindowRole, [node(kAXStaticTextRole, value: shieldText as NSString)], title: "Screen Mirroring shield")
        elements[center]?.attributes[kAXWindowsAttribute] = [shield!] as NSArray
        elements[helper]?.attributes[kAXWindowsAttribute] = [] as NSArray

        let menuItem = node(kAXMenuBarItemRole, identifier: "com.apple.menuextra.controlcenter",
                            description: chinese ? "控制中心" : "Control Center", subrole: "AXMenuExtra")
        let extras = node(kAXMenuBarRole, [node(kAXGroupRole), node(kAXGroupRole, [node(kAXGroupRole, [menuItem])])])
        elements[menuBar]?.attributes[kAXExtrasMenuBarAttribute] = extras
        let module = node(kAXCheckBoxRole, identifier: "controlcenter-screen-mirroring", description: chinese ? "屏幕镜像" : "Screen Mirroring")
        let moduleWindow = node(kAXWindowRole, [node(kAXGroupRole, [module])])
        let addControls = node(kAXButtonRole, title: chinese ? "添加控制…" : "Add Controls…")
        menuBarPane = node(kAXWindowRole, [node(kAXGroupRole, [addControls])], title: chinese ? "菜单栏" : "Menu Bar")
        elements[settings]?.attributes[kAXWindowsAttribute] = [] as NSArray
        action(addControls, press, description: "press", label: "add-controls") { [self] in
            elements[center]?.attributes[kAXWindowsAttribute] = [shield!, moduleWindow] as NSArray
        }
        if menuSupportsPress {
            action(menuItem, press, description: "press", label: "menu") { [self] in
                if !missingAnchor { elements[center]?.attributes[kAXWindowsAttribute] = [shield!, moduleWindow] as NSArray }
                onMenu?()
            }
        }
        // 系统把 AXShowMenu 映射到菜单栏编辑菜单，只有 AXPress 打开正常控制中心。
        let editMenu = node(kAXMenuRole, [node(kAXMenuItemRole, description: "Remove")])
        action(menuItem, kAXShowMenuAction, description: "show menu", label: "context-menu") { [self] in
            elements[center]?.attributes[kAXWindowsAttribute] = [shield!, editMenu] as NSArray
        }

        func row(_ suffix: String, _ name: String) -> [AXUIElement] {
            let id = "screen-mirroring-device-" + suffix
            return [node(kAXCheckBoxRole, identifier: id, description: name, value: NSNumber(value: true)),
                    node(kAXStaticTextRole, identifier: id, value: (chinese ? "已连接" : "Connected") as NSString),
                    node(kAXButtonRole, identifier: id, description: chooseText)]
        }
        let target = row(targetID, displayName)
        let other = row("Display:50", "Other display")
        let airplay = row("AirPlay:test", sameNameAirPlay ? displayName : "AirPlay television")
        device = target[0]
        choice = target[2]
        list = node(kAXGroupRole, airplay + other + target, identifier: "screen-mirroring-device-list")
        let devicesWindow = node(kAXWindowRole, [node(kAXGroupRole, [list!])])
        action(module, press, description: "press", label: "unexpected-module-toggle")
        action(module, "AXCustomDetails-7", description: chinese ? "显示详细信息" : "show details", label: "details") { [self] in
            elements[center]?.attributes[kAXWindowsAttribute] = [shield!, devicesWindow] as NSArray
            onDetails?()
        }
        for wrong in [airplay[2], other[2]] { action(wrong, press, description: "press", label: "wrong-device") }
        for toggle in [airplay[0], other[0], target[0]] { action(toggle, press, description: "press", label: "unexpected-device-toggle") }

        let title = chinese ? "要在“\(pickerName)”上显示什么内容？" : "What do you want to show on “\(pickerName)”?"
        heading = node(kAXStaticTextRole, value: title as NSString)
        let entire = node(kAXButtonRole, description: chinese ? "整个屏幕" : "Entire Screen")
        let app = node(kAXButtonRole, description: chinese ? "窗口或App" : "Window or App")
        let option = node(kAXButtonRole, description: chinese ? "扩展显示器" : "Extended Display")
        let detail = node(kAXStaticTextRole, value: (chinese ? "将此屏幕用作附加显示器。" : "Use this screen as an additional display.") as NSString)
        cancel = node(kAXButtonRole, description: chinese ? "取消" : "Cancel")
        let confirmLabel = chinese ? "扩展显示器" : "Extend Display"
        let mirrorLabel = chinese ? "开始镜像" : "Start Mirroring"
        confirm = node(kAXButtonRole, description: initiallyMirroring ? mirrorLabel : confirmLabel)
        let group = node(kAXGroupRole, [heading!, entire, app, option, detail, cancel!, confirm!])
        picker = node(kAXWindowRole, [group], subrole: kAXFloatingWindowSubrole)
        if defaultButton { elements[picker]?.attributes[kAXDefaultButtonAttribute] = confirm }
        action(choice, press, description: "press", label: "choose") { [self] in
            elements[helper]?.attributes[kAXWindowsAttribute] = [picker!] as NSArray
            onChoose?()
        }
        action(option, press, description: "press", label: "option") { [self] in
            elements[confirm]?.attributes[kAXDescriptionAttribute] = confirmLabel as NSString
            onSelect?()
        }
        action(confirm, press, description: "press", label: "confirm") { [self] in onConfirm?() }
        action(cancel, press, description: "press", label: "cancel-own") { [self] in
            elements[helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
        }
        for wrong in [entire, app] { action(wrong, press, description: "press", label: "wrong-option") }
    }

    func addSecondTarget(name: String, id: CGDirectDisplayID) {
        eligibleIDs.insert(id)
        DisplayManager.hardware[id] = id
        let identifier = "screen-mirroring-device-Display:\(id)"
        let toggle = node(kAXCheckBoxRole, identifier: identifier, description: name, value: NSNumber(value: true))
        let choose = node(kAXButtonRole, identifier: identifier, description: "Choose Content")
        let existing = elements[list]?.attributes[kAXChildrenAttribute] as! [AXUIElement]
        elements[list]?.attributes[kAXChildrenAttribute] = (existing + [toggle, choose]) as NSArray
        let heading = node(kAXStaticTextRole, value: "What do you want to show on “\(name)”?" as NSString)
        let option = node(kAXButtonRole, description: "Extended Display")
        let confirm = node(kAXButtonRole, description: "Extend Display")
        let window = node(kAXWindowRole, [node(kAXGroupRole, [heading, option, confirm])], subrole: kAXFloatingWindowSubrole)
        action(choose, kAXPressAction, description: "press", label: "choose-\(id)") { [self] in
            elements[helper]?.attributes[kAXWindowsAttribute] = [window] as NSArray
        }
        action(option, kAXPressAction, description: "press", label: "option-\(id)")
        action(confirm, kAXPressAction, description: "press", label: "confirm-\(id)") { [self] in
            elements[helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
            eligibleIDs.remove(id)
        }
    }

    func submit(_ ids: [CGDirectDisplayID] = [5], generation: Int, powerGeneration: Int = 0, onInteraction: ((CGDirectDisplayID) -> Void)? = nil) {
        currentGeneration = generation
        recovery.request(ids, disconnectGeneration: generation, powerGeneration: powerGeneration, onInteraction: { [self] id in
            precondition(Thread.isMainThread)
            interactionIDs.append(id)
            actionsAtInteraction.append(actions)
            onInteraction?(id)
        }) { [self] in disconnected && currentGeneration == generation }
    }

    func run(_ ids: [CGDirectDisplayID] = [5], generation: Int = 0, powerGeneration: Int = 0, onInteraction: ((CGDirectDisplayID) -> Void)? = nil) {
        actions = []
        Log.lines = []
        interactionIDs = []
        actionsAtInteraction = []
        submit(ids, generation: generation, powerGeneration: powerGeneration, onInteraction: onInteraction)
        // 工作队列从主线程复核连接，等待时继续交付主线程回调。
        var done = false
        queue.async { DispatchQueue.main.async { done = true } }
        let deadline = Date().addingTimeInterval(2)
        while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        precondition(done, "界面模拟未在截止时间内结束")
    }
}

@main struct OfflineDisplayRecoveryTests {
    static func main() {
        for chinese in [false, true] {
            let fixture = Fixture(chinese: chinese, defaultButton: !chinese)
            fixture.run()
            precondition(actions == ["menu", "details", "choose", "option", "confirm"], "扩展自己的有线显示器，操作顺序错误：\(actions)")
            precondition(fixture.interactionIDs == [5], "原生操作开始前未通知或重复通知了撤屏执行器")
            precondition(fixture.actionsAtInteraction == [[]], "必须在首个界面动作前通知主线程")
            precondition(Log.lines.count == 1 && Log.lines[0].contains("#5") && Log.lines[0].contains("已提交扩展"))
            let initiallyMirroring = Fixture(chinese: chinese, initiallyMirroring: true)
            initiallyMirroring.run()
            precondition(actions == ["menu", "details", "choose", "option", "confirm"], "切换选项前确认按钮仍为‘开始镜像’：\(actions)")
            let missingAnchor = Fixture(chinese: chinese, missingAnchor: true)
            missingAnchor.run()
            precondition(actions == ["menu", "settings", "add-controls", "details", "choose", "option", "confirm"],
                         "菜单栏没有位置锚点，未通过系统设置打开控制中心：\(actions)")
        }
        let noShield = Fixture()
        elements[noShield.center]?.attributes[kAXWindowsAttribute] = [] as NSArray
        noShield.run()
        precondition(actions.isEmpty)
        precondition(noShield.interactionIDs.isEmpty)
        precondition(Log.lines.count == 1 && Log.lines[0].contains("遮罩"))
        noShield.run()
        precondition(Log.lines.isEmpty, "没有遮罩的快速轮询产生了重复日志")
        noShield.time += 31
        noShield.run()
        precondition(Log.lines.count == 1)
        let existingSettings = Fixture(missingAnchor: true)
        elements[existingSettings.settings]?.attributes[kAXWindowsAttribute] = [existingSettings.menuBarPane!] as NSArray
        existingSettings.run()
        precondition(actions == ["menu", "add-controls", "details", "choose", "option", "confirm"])
        let retracting = Fixture(missingAnchor: true)
        retracting.onMenu = { retracting.disconnected = false }
        retracting.run()
        precondition(actions == ["menu"])
        let interruptedSettings = Fixture(missingAnchor: true)
        interruptedSettings.onOpenSettings = {
            elements[interruptedSettings.helper]?.attributes[kAXWindowsAttribute] = [interruptedSettings.picker!] as NSArray
        }
        interruptedSettings.run()
        precondition(actions == ["menu", "settings"])
        let unrelatedShield = Fixture()
        let waiting = node(kAXStaticTextRole, value: "Waiting for a connection" as NSString)
        elements[unrelatedShield.shield]?.attributes[kAXChildrenAttribute] = [waiting] as NSArray
        unrelatedShield.run()
        precondition(actions.isEmpty)

        // macOS 或用户可在打开控制中心与拉起选择器之间完成选择。
        let dismissedShield = Fixture()
        dismissedShield.onDetails = {
            let windows = elements[dismissedShield.center]?.attributes[kAXWindowsAttribute] as! [AXUIElement]
            elements[dismissedShield.center]?.attributes[kAXWindowsAttribute] = windows.filter { $0 != dismissedShield.shield } as NSArray
        }
        dismissedShield.run()
        precondition(actions == ["menu", "details"], "遮罩已消失仍打开了设备选择器：\(actions)")

        let wrongTitle = Fixture(pickerName: "Another display")
        wrongTitle.run()
        precondition(actions == ["menu", "details", "choose"])
        precondition(Log.lines.count == 1 && Log.lines[0].contains("标题") && !Log.lines[0].contains("Another display"))

        let duplicateItems = Fixture()
        let extras = elements[duplicateItems.menuBar]?.attributes[kAXExtrasMenuBarAttribute] as! AXUIElement
        let originalGroups = elements[extras]?.attributes[kAXChildrenAttribute] as! [AXUIElement]
        let otherItem = node(kAXMenuBarItemRole, identifier: "com.apple.menuextra.controlcenter", subrole: "AXMenuExtra")
        let otherGroup = node(kAXGroupRole, [otherItem])
        elements[extras]?.attributes[kAXChildrenAttribute] = (originalGroups + [otherGroup]) as NSArray
        duplicateItems.run()
        precondition(actions.isEmpty && Log.lines.count == 1 && Log.lines[0].contains("多个候选入口"))

        let contextOnly = Fixture(menuSupportsPress: false)
        contextOnly.run()
        precondition(actions.isEmpty && Log.lines.count == 1 && Log.lines[0].contains("缺少所需的辅助功能动作"))
        precondition(contextOnly.interactionIDs.isEmpty)

        let interruptedBeforeInteraction = Fixture()
        interruptedBeforeInteraction.run { _ in interruptedBeforeInteraction.disconnected = false }
        precondition(interruptedBeforeInteraction.interactionIDs == [5] && actions.isEmpty)

        // 第一轮仍占着后台队列时，重连随后又断开。保留最新断开，跳过中间已失效的一轮。
        let overlap = Fixture()
        var handledGenerations: [Int] = []
        overlap.run(generation: 1) { _ in
            handledGenerations.append(1)
            overlap.submit(generation: 2) { _ in handledGenerations.append(2) }
            overlap.submit(generation: 3) { _ in handledGenerations.append(3) }
        }
        precondition(handledGenerations == [1, 3] && actions == ["menu", "details", "choose", "option", "confirm"],
                     "原生恢复仍在执行时丢失了最新断开请求")

        let actionFailed = Fixture()
        elements[actionFailed.confirm]?.perform[kAXPressAction] = nil
        actionFailed.run()
        precondition(actions == ["menu", "details", "choose", "option", "cancel-own"], "单独重试时自己的失败选择器也须释放：\(actions)")
        precondition(Log.lines.count == 1 && Log.lines[0].contains("确认扩展显示器动作失败") && Log.lines[0].contains("AXError="))

        for id in ["AirPlay:5", "Display:55"] {
            let fixture = Fixture(targetID: id)
            fixture.run()
            precondition(actions == ["menu", "details"], "相似 ID 或隔空播放目标触发了选择：\(actions)")
        }
        let ambiguousName = Fixture(sameNameAirPlay: true)
        ambiguousName.run()
        precondition(actions == ["menu", "details"])

        let twins = Fixture(missingAnchor: true)
        let secondID: CGDirectDisplayID = 712
        twins.addSecondTarget(name: "OLED G42P5", id: secondID)
        var closeAt = TimeInterval.infinity
        twins.onConfirm = {
            twins.eligibleIDs.remove(5)
            closeAt = twins.time + 0.3
        }
        twins.onPause = {
            if twins.time >= closeAt {
                closeAt = .infinity
                elements[twins.helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
            }
        }
        twins.run([secondID, 5, secondID])
        let first = ["menu", "settings", "add-controls", "details", "choose", "option", "confirm"]
        precondition(actions == first + ["choose-712", "option-712", "confirm-712"],
                     "同名有线屏须按各自 ID 依次恢复，系统冷启动和上一选择器消失延迟都不应导致漏屏：\(actions)")
        precondition(twins.interactionIDs == [5, secondID] && twins.actionsAtInteraction == [[], first])

        let failedFirst = Fixture()
        failedFirst.addSecondTarget(name: "OLED G42P5", id: secondID)
        elements[failedFirst.confirm]?.perform[kAXPressAction] = nil
        failedFirst.run([5, secondID])
        precondition(actions == ["menu", "details", "choose", "option", "cancel-own", "choose-712", "option-712", "confirm-712"],
                     "第一块的确认被系统拒绝，应仅撤回自己创建的窗口并继续第二块：\(actions)")
        action(failedFirst.confirm, kAXPressAction, description: "press", label: "confirm") {
            elements[failedFirst.helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
        }
        failedFirst.run([5])
        precondition(actions.isEmpty, "失败的屏幕须等待自己的退避结束")
        failedFirst.time += 31
        DisplayManager.hardware[secondID] = 800
        failedFirst.run([5])
        precondition(actions.isEmpty, "已在线的同名屏换成另一台后，不能借旧的设备 ID 消除歧义")
        DisplayManager.hardware[secondID] = secondID
        DisplayManager.hardware[5] = secondID
        failedFirst.run([5])
        precondition(actions.isEmpty, "已经完成的同名屏硬件身份不唯一，不能据此操作")
        DisplayManager.hardware[5] = 5
        failedFirst.run([5])
        precondition(actions == ["choose", "option", "confirm"] && failedFirst.interactionIDs == [5],
                     "下一次只重试仍待恢复的那一块，已成功的同名原屏仍在设备列表中：\(actions)")
        failedFirst.run([5], generation: 1)
        precondition(actions.isEmpty, "新一轮断开不能沿用上一轮已恢复的同名设备身份")

        let foreignWindow = Fixture()
        foreignWindow.addSecondTarget(name: "Studio panel", id: secondID)
        let originalGroup = elements[foreignWindow.picker]?.attributes[kAXChildrenAttribute] as! [AXUIElement]
        let lookalike = node(kAXWindowRole, originalGroup, subrole: kAXFloatingWindowSubrole)
        foreignWindow.onSelect = { elements[foreignWindow.helper]?.attributes[kAXWindowsAttribute] = [lookalike] as NSArray }
        foreignWindow.run([5, secondID])
        precondition(actions == ["menu", "details", "choose", "option"], "不能确认或关闭替换了原对话框的同名窗口")

        let replacedBeforeTitle = Fixture()
        let untitled = node(kAXWindowRole, subrole: kAXFloatingWindowSubrole)
        replacedBeforeTitle.onChoose = { elements[replacedBeforeTitle.helper]?.attributes[kAXWindowsAttribute] = [untitled] as NSArray }
        replacedBeforeTitle.onPause = { elements[replacedBeforeTitle.helper]?.attributes[kAXWindowsAttribute] = [replacedBeforeTitle.picker!] as NSArray }
        replacedBeforeTitle.run()
        precondition(actions == ["menu", "details", "choose"], "第一张窗口在标题出现前就被替换，不能绑定后来的同名窗口")

        let missingOption = Fixture()
        missingOption.addSecondTarget(name: "Studio panel", id: secondID)
        elements[missingOption.picker]?.attributes[kAXChildrenAttribute] = [missingOption.heading!, missingOption.cancel!] as NSArray
        missingOption.run([5, secondID])
        precondition(actions == ["menu", "details", "choose", "cancel-own", "choose-712", "option-712", "confirm-712"],
                     "已绑定的窗口暂时不提供扩展模式时仍可放行另一台：\(actions)")

        let replacedHardware = Fixture()
        replacedHardware.addSecondTarget(name: "Studio panel", id: secondID)
        elements[replacedHardware.confirm]?.perform[kAXPressAction] = nil
        replacedHardware.onSelect = { DisplayManager.hardware[5] = 800 }
        replacedHardware.run([5, secondID])
        precondition(actions == ["menu", "details", "choose", "option"], "替换了有线硬件后不能关闭已经失去归属的选择器")

        let unownedTwin = Fixture()
        unownedTwin.addSecondTarget(name: "OLED G42P5", id: secondID)
        unownedTwin.run([5])
        precondition(actions == ["menu", "details"], "未受本批管理的同名有线屏不能作为候选")

        let previousPicker = Fixture()
        elements[previousPicker.helper]?.attributes[kAXWindowsAttribute] = [previousPicker.picker!] as NSArray
        previousPicker.run()
        precondition(!actions.contains("choose") && !actions.contains("option") && !actions.contains("confirm"))
        precondition(Log.lines.count == 1 && Log.lines[0].contains("已打开"))

        let quick = Fixture()
        quick.run(generation: 1)
        precondition(actions.last == "confirm")
        elements[quick.helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
        elements[quick.center]?.attributes[kAXWindowsAttribute] = [quick.shield!] as NSArray
        quick.time += 4
        quick.run(generation: 1)
        precondition(actions.isEmpty)
        quick.run(generation: 2)
        precondition(actions.last == "confirm", "快速重连后断开必须能在本轮撤屏前选择原屏")

        elements[quick.helper]?.attributes[kAXWindowsAttribute] = [] as NSArray
        elements[quick.center]?.attributes[kAXWindowsAttribute] = [quick.shield!] as NSArray
        quick.run(generation: 2, powerGeneration: 2)
        precondition(actions.last == "confirm", "唤醒不能沿用休眠前的选择器退避")

        let unowned = Fixture()
        unowned.eligibleIDs = [3]
        unowned.run()
        precondition(actions.isEmpty)
        let connected = Fixture()
        connected.disconnected = false
        connected.run()
        precondition(actions.isEmpty)
        let reconnect = Fixture()
        reconnect.onSelect = { reconnect.disconnected = false }
        reconnect.run()
        precondition(actions == ["menu", "details", "choose", "option"], "远控重连后仍确认：\(actions)")
        precondition(Log.lines.count == 1 && Log.lines[0].contains("断开"))
        let replugged = Fixture()
        replugged.onChoose = { replugged.eligibleIDs = [] }
        replugged.run()
        precondition(actions == ["menu", "details", "choose"])
        print("PASS: native display recovery handles same-name wired screens, retries failed targets independently, and stops on unrelated UI or reconnect")
    }
}
