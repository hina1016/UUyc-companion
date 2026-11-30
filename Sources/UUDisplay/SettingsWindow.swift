// 设置窗口（上中下结构）
// 上：工作原理图「控制端 ⇢ 被控 Mac ⇢ 兜底」，点各自按钮向下展开对应面板（同一时间只展开一个）
// 中：立即恢复所有屏幕 / 权限设置 / 功能导览
// 下：关于本应用 / 完全退出（右对齐）
import AppKit
import ServiceManagement
import SwiftUI
import SystemSettingsKit

enum SettingsPane: String, CaseIterable, Identifiable {
    case controller, controlled, fallback
    var id: String { rawValue }
}

final class SettingsModel: ObservableObject {
    // 注意：SwiftUI 的 @State 在仅有 Command Line Tools 时无法编译（宏插件缺失），界面状态统一放在 ObservableObject 里
    @Published var expanded: SettingsPane?
    @Published var autoVirtual: Bool
    @Published var disablePhysical: Bool
    @Published var headlessOn = false
    @Published var headlessConfiguration = ""
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var loginError: String?
    @Published var watchdogEnabled: Bool
    @Published var watchdogRunning = Watchdog.isRunning
    @Published var physicalOff = PhysicalDisplays.pending != nil
    @Published var savedHint = false
    @Published var quickStartShown = false
    @Published var audioRecovery = AudioRecoveryStatus()
    @Published var audioCapture = AudioCaptureStatus()

    let devices = WizardModel()
    var onConfigChanged: ((AppConfig) -> Void)?
    var setDisablePhysical: ((Bool) -> Void)?
    var headlessEnabled: (() -> Bool)?
    var headlessSummary: (() -> String)?
    var setHeadlessEnabled: ((Bool) -> Void)?
    var rememberHeadlessDisplay: (() -> Void)?
    var setPaused: ((Bool) -> Void)?
    var restorePhysical: (() -> Void)?
    var hasManagedDisplaysToRestore: (() -> Bool)?
    var openPermissions: (() -> Void)?
    var openTour: (() -> Void)?
    var beginAudioRecovery: (() -> Void)?
    var audioRecoveryStatus: (() -> AudioRecoveryStatus)?
    var audioCaptureStatus: (() -> AudioCaptureStatus)?
    var refreshAudioCapture: (() -> Void)?
    private var timer: Timer?
    private let store = ConfigStore.shared

    init() {
        autoVirtual = !store.config.paused
        disablePhysical = store.config.shouldDisablePhysical
        watchdogEnabled = store.config.shouldRunWatchdog
        devices.onSaved = { [weak self] previous in self?.devicesSaved(previous: previous) }
    }

    var fallbackAvailable: Bool { autoVirtual && (disablePhysical || headlessOn) }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func stop() { timer?.invalidate() }

    func refresh() {
        refreshHeadless()
        if let audioRecoveryStatus { audioRecovery = audioRecoveryStatus() }
        if let audioCaptureStatus { audioCapture = audioCaptureStatus() }
        let running = Watchdog.isRunning
        if running != watchdogRunning { watchdogRunning = running }
        let off = hasManagedDisplaysToRestore?() ?? (PhysicalDisplays.pending != nil)
        if off != physicalOff { physicalOff = off }
        let login = SMAppService.mainApp.status == .enabled
        if login != launchAtLogin { launchAtLogin = login }
    }

    func refreshHeadless() {
        if let enabled = headlessEnabled?(), headlessOn != enabled { headlessOn = enabled }
        if let summary = headlessSummary?(), headlessConfiguration != summary { headlessConfiguration = summary }
    }

    /// 点同一个按钮再次收起；兜底面板只在开启软关闭后可展开
    func toggle(_ pane: SettingsPane) {
        if pane == .fallback && !fallbackAvailable { return }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            expanded = expanded == pane ? nil : pane
        }
    }

    /// 设备列表自动保存后：按新配置重新应用，并短暂显示「已自动保存」
    func devicesSaved(previous: AppConfig) {
        onConfigChanged?(previous)
        savedHint = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.savedHint = false }
    }

    func toggleLaunchAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "开机启动没有设置成功：\(error.localizedDescription)。请先把本应用放进「应用程序」文件夹，再试一次。"
            Log.info("⚠️ 开机启动设置失败：\(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func toggleAutoVirtual(_ on: Bool) {
        autoVirtual = on
        setPaused?(!on)
        Log.info("设置：自动启动虚拟屏 → \(on ? "开" : "关")")
        if !fallbackAvailable && expanded == .fallback { withAnimation { expanded = nil } }
    }

    func toggleDisablePhysical(_ on: Bool) {
        disablePhysical = on
        setDisablePhysical?(on)
        Log.info("设置：自动软关闭物理屏 → \(on ? "开" : "关")")
        if !fallbackAvailable && expanded == .fallback { withAnimation { expanded = nil } }
    }

    /// 只有在这里开启，看门狗才会安装为 LaunchAgent 并加载；关闭即卸载
    func toggleWatchdog(_ on: Bool) {
        watchdogEnabled = on
        store.config.watchdogEnabled = on
        Log.info("设置：看门狗 → \(on ? "开" : "关")")
        if on { WatchdogAgent.ensureInstalled() } else { WatchdogAgent.uninstall() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    func showAbout() { AboutPage.show() }

    /// 完全退出：停掉本次登录中的看门狗（不卸载，下次打开 App 或重新登录时恢复），再退出主程序
    func quitCompletely() {
        Log.info("完全退出：停止看门狗并退出主程序")
        WatchdogAgent.stopForSession()
        NSApp.terminate(nil)
    }
}

// MARK: - 快捷键示意图（⌃ ⌥ ⌘ 9 四个键）

private struct HotkeyCap: View {
    let symbol: String
    var name: String? = nil

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.accentColor)
            .shadow(color: .black.opacity(0.18), radius: 1, y: 2)
            .overlay(
                VStack(spacing: 2) {
                    Text(symbol).font(.system(size: name == nil ? 28 : 24, weight: .semibold))
                    if let name { Text(name).font(.system(size: 11, weight: .medium)) }
                }
                .foregroundStyle(.white)
            )
            .frame(width: name == nil ? 64 : 78, height: 64)
    }
}

struct HotkeyKeysView: View {
    var body: some View {
        HStack(spacing: 10) {
            HotkeyCap(symbol: "⌃", name: "control")
            plus
            HotkeyCap(symbol: "⌥", name: "option")
            plus
            HotkeyCap(symbol: "⌘", name: "command")
            plus
            HotkeyCap(symbol: "9")
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("快捷键：同时按下 control、option、command 和 9")
    }

    private var plus: some View {
        Image(systemName: "plus").font(.system(size: 16, weight: .bold)).foregroundStyle(.secondary)
    }
}

// MARK: - 面板

private struct Card<Content: View>: View {
    let icon: String
    let title: String
    let tag: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.title3).foregroundStyle(.tint).frame(width: 24)
                Text(title).font(.headline)
                Text(tag).font(.caption).foregroundStyle(.secondary)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

// MARK: - 工作原理图

/// 虚线箭头，中间带说明文字；纵向对齐到图标中线
private struct DashedConnector: View {
    let label: String

    var body: some View {
        VStack(spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 5))
                        p.addLine(to: CGPoint(x: w - 8, y: 5))
                    }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 6]))
                    Path { p in
                        p.move(to: CGPoint(x: w - 10, y: 0))
                        p.addLine(to: CGPoint(x: w, y: 5))
                        p.addLine(to: CGPoint(x: w - 10, y: 10))
                    }
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(height: 10)
        }
        .padding(.top, 44)  // 文字 + 线大约落在 128 图标的垂直中部
        .frame(minWidth: 70, maxWidth: .infinity)
    }
}

/// 控制端图标：平板 + 手机 组合
private struct ControllerIcon: View {
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "ipad.landscape")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: 112)
                .offset(x: -8, y: -14)
            Image(systemName: "iphone")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(height: 64)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
        }
        .frame(width: 128, height: 128)
    }
}

private struct FlowNode<Icon: View>: View {
    let caption: String
    let buttonTitle: String
    var enabled = true
    var selected = false
    var hint: String? = nil
    let action: () -> Void
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        VStack(spacing: 10) {
            icon()
                .font(.system(size: 96, weight: .light))
                .foregroundStyle(enabled ? Color.accentColor : Color.secondary.opacity(0.45))
                .frame(width: 128, height: 128)
            Text(caption).font(.subheadline.weight(.medium)).foregroundStyle(enabled ? .primary : .secondary)
            Group {
                if selected {
                    Button(action: action) { Label(buttonTitle, systemImage: "chevron.up") }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(action: action) { Label(buttonTitle, systemImage: "chevron.down") }
                        .buttonStyle(.bordered)
                }
            }
            .controlSize(.large)
            .disabled(!enabled)
            .help(hint ?? "")
        }
        .frame(width: 180)
    }
}

// MARK: - 展开面板

/// 被控制端：本机的启动、远程显示与断开后恢复设置
struct ControlledPanel: View {
    @ObservedObject var model: SettingsModel

    private func row(_ title: String, _ detail: String, isOn: Binding<Bool>, enabled: Bool = true) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(enabled ? .primary : .secondary)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden().disabled(!enabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("被控端设置").font(.title3.bold())
            row("开机启动",
                "待机时内存占用约60MB。",
                isOn: Binding(get: { model.launchAtLogin }, set: { model.toggleLaunchAtLogin($0) }))
            if let err = model.loginError {
                Text(err).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            row("自动准备虚拟屏",
                "远程开始时自动准备名为\"UUyc Companion\"的虚拟屏，供控制设备使用，须手工选择此屏幕，则可实现远程时上下无黑边且文字清晰；\n远程结束时会自动关闭。",
                isOn: Binding(get: { model.autoVirtual }, set: { model.toggleAutoVirtual($0) }))
            Divider()
            row("远程时关闭除虚拟屏之外的所有屏幕",
                "若不想手工选择虚拟屏，或者想确保远程时所有内容只显示在虚拟屏中，请打开此功能；远程结束时自动恢复。\n若担心恢复失败，可以在「恢复兜底」里打开守护助手。",
                isOn: Binding(get: { model.disablePhysical }, set: { model.toggleDisablePhysical($0) }),
                enabled: model.autoVirtual)
            if !model.autoVirtual {
                Text("要先打开「自动准备虚拟屏」。").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                row("无头骑士", "远控断开或本地唤醒后恢复外屏设置。桌面解锁、外屏输出稳定后，停用 MacBook 内屏。",
                    isOn: Binding(get: { model.headlessOn }, set: { on in
                        model.setHeadlessEnabled?(on)
                        model.refreshHeadless()
                    }), enabled: model.autoVirtual || model.headlessOn)
                if model.headlessOn {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("外接显示器设置").font(.subheadline.weight(.medium))
                            Text(model.headlessConfiguration.isEmpty ? "尚未记住外接显示器设置。" : model.headlessConfiguration)
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Button("记住当前外屏设置") {
                            model.rememberHeadlessDisplay?()
                            model.refreshHeadless()
                        }
                        .disabled(!model.autoVirtual)
                        .help("记住当前设为主屏的外接显示器。仅连接一块外屏时，直接记住这块屏幕。")
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("远程没有声音？").font(.headline)
                AudioCaptureStatusView(status: model.audioCapture, onRefresh: {
                    model.refreshAudioCapture?()
                    model.refresh()
                })
                AudioRecoveryStepsView(introduction: "先点「查看恢复步骤…」阅读指引，准备好后再开始 15 秒计时。")
                HStack(spacing: 12) {
                    Button("查看恢复步骤…") {
                        model.beginAudioRecovery?()
                        model.refresh()
                    }
                    if model.audioRecovery.remainingSeconds > 0 {
                        Text("剩余 \(model.audioRecovery.remainingSeconds) 秒")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if !model.audioRecovery.available {
                        Text("窗口可随时查看，虚拟屏就绪且物理屏关闭后可开始恢复。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let instruction = model.audioRecovery.instruction {
                    Text(instruction).font(.callout).foregroundStyle(.blue)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.audioRecovery.error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 兜底选项：快捷键 + 看门狗
struct FallbackPanel: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("恢复兜底").font(.title3.bold())
                Text("远程结束时，虚拟屏之外的屏幕会自动恢复。万一失败，请用下面的方法兜底找回。").foregroundStyle(.secondary)
            }

            Card(icon: "keyboard", title: "快捷键人肉兜底", tag: "随时可用") {
                Text("在 Mac 上同时按下 **⌃ control + ⌥ option + ⌘ command + 9**，即可开始恢复本次关闭的屏幕。远程连接会继续。")
                    .fixedSize(horizontal: false, vertical: true)
                HotkeyKeysView()
                Text("若没人在本机前，再次远程本机，点设置窗口的「立即恢复所有屏幕」，效果一样。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Card(icon: "shield.lefthalf.filled", title: "守护助手", tag: "可选") {
                Text("打开后，守护助手每 5 秒检查一次。遇到以下情况时，它会按记录尝试重新启用屏幕。")
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("• 本程序 崩溃或意外退出")
                    Text("• 本程序 卡住超过 10 秒没响应")
                    Text("• 远程已经断开，但屏幕却没亮")
                }
                .font(.callout)
                Text("守护助手若意外退出，macOS 会尝试重新启动它。")
                    .font(.callout).foregroundStyle(.secondary)

                Divider()
                Text("需要你允许的事").font(.subheadline.bold())
                Text("守护助手打开后，macOS 会提示「UUDisplayWatchdog已添加后台项目」，占用内存3MB。守护助手无需其他权限；关掉此处开关就会被彻底移除。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Toggle(isOn: Binding(get: { model.watchdogEnabled }, set: { model.toggleWatchdog($0) })) {
                        Text("打开守护助手")
                    }
                    .toggleStyle(.switch)
                    if model.watchdogEnabled {
                        Label(model.watchdogRunning ? "正在值守" : "没有运行",
                              systemImage: model.watchdogRunning ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundStyle(model.watchdogRunning ? .green : .orange)
                        if !model.watchdogRunning {
                            Button("去系统设置里允许") { SystemSettings.open(.loginItems) }
                        }
                    }
                }
            }

            if !model.watchdogEnabled {
                Label("若本程序意外退出，远程结束时被关闭的屏幕不会自动恢复。",
                      systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 快速上手

private struct QuickStartView: View {
    private let steps = [
        "将所有打算用于远程的平板、手机、电脑，都下载并登录同一个UU远程帐号，本软件会自动读取已登录的设备列表。",
        "在「控制端设置」点组标题右侧的「编辑…」填写横屏像素与缩放；某台设备也可以选「单独设置…」。",
        "启用“自动准备虚拟屏”功能，远程时会多一个名为\"UUyc Companion\"的虚拟屏幕，选择它就会实现无黑边的高清的画面。",
        "若不想手工切，或多显示器下，遇上窗口跑不见，Dock栏到处跑的情况，请打开“远程时关闭除虚拟屏之外的所有屏幕”功能。",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快速上手").font(.headline)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(step).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

// MARK: - 整体

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// 离屏渲染时展开内容不放进 ScrollView（便于检查完整排版）
    var forRender = false

    @ViewBuilder private var expandedContent: some View {
        switch model.expanded {
        case .controller:
            WizardView(model: model.devices, openPermissions: model.openPermissions, embedded: true,
                       savedHint: model.savedHint)
                .frame(height: 500)
        case .controlled:
            if forRender {
                ControlledPanel(model: model)
            } else {
                ScrollView { ControlledPanel(model: model) }
                    .frame(height: min(450, max(180, (NSScreen.main?.visibleFrame.height ?? 850) - 400)))
            }
        case .fallback:
            if forRender {
                FallbackPanel(model: model)
            } else {
                ScrollView { FallbackPanel(model: model) }.frame(height: 520)
            }
        case .none:
            EmptyView()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 上：工作原理图
            HStack(alignment: .top, spacing: 0) {
                FlowNode(caption: "用于远程的设备", buttonTitle: "控制端设置",
                         selected: model.expanded == .controller, action: { model.toggle(.controller) }) {
                    ControllerIcon()
                }
                DashedConnector(label: "使用 UU远程 远程操控")
                FlowNode(caption: "本机", buttonTitle: "设置被控端",
                         selected: model.expanded == .controlled, action: { model.toggle(.controlled) }) {
                    Image(systemName: "desktopcomputer")
                }
                DashedConnector(label: "只保留虚拟屏时")
                FlowNode(caption: "万一物理屏没恢复", buttonTitle: "恢复兜底",
                         enabled: model.fallbackAvailable, selected: model.expanded == .fallback,
                         hint: model.fallbackAvailable ? nil : "先开启自动准备虚拟屏，并开启远程关屏或无头骑士。",
                         action: { model.toggle(.fallback) }) {
                    Image(systemName: "lifepreserver")
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 28)
            .padding(.bottom, 20)

            if model.expanded != nil {
                expandedContent
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Divider()

            // 中：常用操作
            HStack(spacing: 14) {
                Button { model.restorePhysical?() } label: {
                    Label("立即恢复所有屏幕", systemImage: "display.2")
                }
                .disabled(!model.physicalOff)
                .help(model.physicalOff ? "也可以按 ⌃ control + ⌥ option + ⌘ command + 9" : "现在没有熄灭的屏幕")
                Button { model.openPermissions?() } label: { Label("权限设置", systemImage: "hand.raised") }
                Button { model.openTour?() } label: { Label("功能介绍", systemImage: "sparkles") }
                Button { model.quickStartShown.toggle() } label: { Label("快速上手", systemImage: "list.number") }
                    .popover(isPresented: $model.quickStartShown, arrowEdge: .bottom) { QuickStartView() }
            }
            .controlSize(.large)
            .padding(.vertical, 16)

            Divider()

            // 下：关于 / 完全退出
            HStack(spacing: 10) {
                Spacer()
                Button("关于 UU远程伴侣") { model.showAbout() }
                Button("完全退出", role: .destructive) { model.quitCompletely() }
                    .help("关闭 UU远程伴侣，守护助手也会一起停下（下次打开时恢复）")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 900)
        .clipped()
    }
}

final class SettingsWindowController {
    private var window: NSWindow?
    private var model: SettingsModel?
    /// 自测用：当前设置窗口的模型与窗口
    var currentModel: SettingsModel? { model }
    var currentWindow: NSWindow? { window }
    var openPermissions: (() -> Void)?
    var openTour: (() -> Void)?
    var onConfigChanged: ((AppConfig) -> Void)?
    var setDisablePhysical: ((Bool) -> Void)?
    var headlessEnabled: (() -> Bool)?
    var headlessSummary: (() -> String)?
    var setHeadlessEnabled: ((Bool) -> Void)?
    var rememberHeadlessDisplay: (() -> Void)?
    var setPaused: ((Bool) -> Void)?
    var restorePhysical: (() -> Void)?
    var hasManagedDisplaysToRestore: (() -> Bool)?
    var beginAudioRecovery: (() -> Void)?
    var audioRecoveryStatus: (() -> AudioRecoveryStatus)?
    var audioCaptureStatus: (() -> AudioCaptureStatus)?
    var refreshAudioCapture: (() -> Void)?

    /// - Parameter pane: 打开时展开的面板，nil 表示全部收起
    func show(pane: SettingsPane? = nil) {
        if let window, let model {
            if let pane, model.expanded != pane { model.toggle(pane) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = SettingsModel()
        model.onConfigChanged = onConfigChanged
        model.devices.load()
        model.setDisablePhysical = setDisablePhysical
        model.headlessEnabled = headlessEnabled
        model.headlessSummary = headlessSummary
        model.setHeadlessEnabled = setHeadlessEnabled
        model.rememberHeadlessDisplay = rememberHeadlessDisplay
        model.setPaused = setPaused
        model.restorePhysical = restorePhysical
        model.hasManagedDisplaysToRestore = hasManagedDisplaysToRestore
        model.beginAudioRecovery = beginAudioRecovery
        model.audioRecoveryStatus = audioRecoveryStatus
        model.audioCaptureStatus = audioCaptureStatus
        model.refreshAudioCapture = refreshAudioCapture
        model.openPermissions = openPermissions
        model.openTour = openTour
        model.start()
        model.expanded = (pane == .fallback && !model.fallbackAvailable) ? nil : pane
        self.model = model
        // 用 NSHostingController 作为内容控制器：窗口尺寸随 SwiftUI 内容（展开/收起）自动调整。
        // 注意：直接给 NSHostingView 设 sizingOptions = .preferredContentSize 会让窗口初始尺寸为 0×0（看不见）
        let hosting = NSHostingController(rootView: SettingsView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: hosting)
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.title = "设置"
        w.isReleasedWhenClosed = false
        w.setContentSize(hosting.view.fittingSize)  // 先定好尺寸再居中，否则按 0×0 居中会偏到右侧
        w.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            self?.model?.stop()
            self?.model = nil
            self?.window = nil
        }
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 调试：渲染各状态为 PNG（--render-settings <目录>）
    static func render(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cases: [(String, SettingsPane?, Bool, Bool)] = [
            ("collapsed-physical-off", nil, false, false),
            ("collapsed-physical-on", nil, true, false),
            ("controller", .controller, false, false),
            ("controlled", .controlled, true, false),
            ("controlled-headless", .controlled, true, false),
            ("controlled-audio-disconnect", .controlled, true, false),
            ("controlled-audio-reconnect", .controlled, true, false),
            ("fallback", .fallback, true, true),
        ]
        for (name, pane, physical, watchdog) in cases {
            let model = SettingsModel()
            model.autoVirtual = true
            model.disablePhysical = physical
            model.watchdogEnabled = watchdog
            model.watchdogRunning = false
            model.expanded = pane
            model.audioRecovery.available = physical
            if name == "controlled-headless" {
                model.headlessOn = true
                model.headlessConfiguration = "外接显示器 · 3840 × 2160 · 60 Hz"
            } else if name == "controlled-audio-disconnect" {
                model.audioRecovery = AudioRecoveryStatus(remainingSeconds: 15)
            } else if name == "controlled-audio-reconnect" {
                model.audioRecovery = AudioRecoveryStatus(remainingSeconds: 10, waitingForReconnect: true)
            }
            let view = NSHostingView(rootView: SettingsView(model: model, forRender: true)
                .environment(\.colorScheme, .light)
                .background(Color(nsColor: .windowBackgroundColor)))
            view.appearance = NSAppearance(named: .aqua)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("settings-\(name).png"))
            }
        }
    }
}
