// 控制端设置：UU 来源组、用户分组与显示策略分别保存。
import AppKit
import SwiftUI

enum PresetTarget: Equatable {
    case connection
    case group(DeviceGroup)
    case device(String)
}

enum GroupDisplayMode { case inherit, custom, unmanaged }

final class WizardModel: ObservableObject {
    @Published private(set) var config: AppConfig
    @Published var message: String?
    @Published var saveError: String?
    @Published var trusted = UUReader.isTrusted
    @Published var collapsedComputers = false
    @Published var collapsedMobiles = false
    @Published var editing: PresetTarget?
    @Published var groupMode = GroupDisplayMode.inherit
    var useVirtual: Bool {
        if case .group = editing { return groupMode == .custom }
        return true
    }
    @Published var width = ""
    @Published var height = ""
    @Published var hiDPI = false
    var onSaved: ((AppConfig) -> Void)?
    private let store: ConfigStore

    init(store: ConfigStore = .shared) {
        self.store = store
        config = store.config
    }

    var rows: [DeviceConfig] { config.devices }

    func load() {
        trusted = UUReader.isTrusted
        guard trusted else {
            message = "授权后可从 UU远程导入设备。"
            return
        }
        if !UUReader.hasMainWindow { UUReader.showMainWindow(); Thread.sleep(forTimeInterval: 1) }
        guard let found = UUReader.readDevices(), !found.isEmpty else {
            message = "请打开 UU远程的「全部设备」页面，再点「导入设备列表」。"
            return
        }
        guard save({ $0.importDevices(found) }) else { return }
        message = "已从 UU远程导入 \(rows.count) 台设备（不含这台 Mac）。"
    }

    @discardableResult
    private func save(_ change: (inout AppConfig) -> Void) -> Bool {
        let previous = store.config
        var next = previous
        change(&next)
        do {
            try store.persist(next)
        } catch {
            saveError = "无法保存设置，请检查可用磁盘空间和配置目录的写入权限。"
            return false
        }
        saveError = nil
        config = next
        onSaved?(previous)
        return true
    }

    @discardableResult
    func update(_ row: DeviceConfig) -> Bool {
        guard let index = rows.firstIndex(where: { $0.name == row.name }) else { return false }
        return save { $0.devices[index] = row }
    }

    func move(_ row: DeviceConfig) {
        guard row.sourceGroup == .mobile else { return }
        var moved = row
        moved.groupOverride = row.group == .mobile ? .computer : nil
        update(moved)
    }

    func setPolicy(_ policy: DisplayPolicy, for row: DeviceConfig) {
        var changed = row
        changed.displayPolicy = policy
        update(changed)
    }

    func edit(_ target: PresetTarget) {
        let preset: DisplayPreset?
        switch target {
        case .connection: preset = config.defaultDisplayPreset
        case .group(let group):
            let custom = group == .computer ? config.computerPreset : config.mobilePreset
            groupMode = config.unmanagedGroups?.contains(group) == true ? .unmanaged : (custom == nil ? .inherit : .custom)
            preset = custom ?? config.defaultDisplayPreset
        case .device(let name):
            guard let row = rows.first(where: { $0.name == name }) else { return }
            preset = row.hasSize ? row.preset : config.defaultPreset(for: row.group)
        }
        width = preset.map { String($0.width) } ?? ""
        height = preset.map { String($0.height) } ?? ""
        hiDPI = preset?.hiDPI ?? false
        editing = target
    }

    var draftPreset: DisplayPreset? {
        guard let w = Int(width), let h = Int(height) else { return nil }
        let preset = DisplayPreset(width: w, height: h, hiDPI: hiDPI)
        return preset.isValid ? preset : nil
    }

    func applyDraft() {
        guard let editing, !useVirtual || draftPreset != nil else { return }
        let preset = useVirtual ? draftPreset : nil
        switch editing {
        case .connection:
            guard let preset, save({ $0.connectionPreset = preset }) else { return }
        case .group(let group):
            guard save({ config in
                var unmanaged = config.unmanagedGroups ?? []
                if groupMode == .unmanaged { unmanaged.insert(group) } else { unmanaged.remove(group) }
                config.unmanagedGroups = unmanaged
                if group == .computer { config.computerPreset = preset } else { config.mobilePreset = preset }
            }) else { return }
        case .device(let name):
            guard let preset, var row = rows.first(where: { $0.name == name }) else { return }
            row.displayPolicy = .custom
            row.width = preset.width
            row.height = preset.height
            row.hiDPI = preset.hiDPI
            guard update(row) else { return }
        }
        self.editing = nil
    }
}

// MARK: - UU 风格的设备图标

/// 简笔安卓机器人（SF Symbols 没有安卓图标）
struct AndroidGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 18
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            var head = Path()
            head.addArc(center: p(9, 8), radius: 6 * s, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            head.closeSubpath()
            ctx.fill(head, with: .color(.white))
            var antenna = Path()
            antenna.move(to: p(5.6, 3.6)); antenna.addLine(to: p(4.2, 1.4))
            antenna.move(to: p(12.4, 3.6)); antenna.addLine(to: p(13.8, 1.4))
            ctx.stroke(antenna, with: .color(.white), style: StrokeStyle(lineWidth: 1.1 * s, lineCap: .round))
            for x in [6.6, 11.4] as [CGFloat] {
                ctx.fill(Path(ellipseIn: CGRect(origin: p(x - 0.8, 4.9), size: CGSize(width: 1.6 * s, height: 1.6 * s))), with: .color(.accentColor))
            }
            ctx.fill(Path(roundedRect: CGRect(origin: p(3, 9), size: CGSize(width: 12 * s, height: 7.5 * s)), cornerRadius: 1.8 * s), with: .color(.white))
        }
    }
}

struct DeviceIcon: View {
    let cfg: DeviceConfig

    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color.accentColor)
            .frame(width: 34, height: 34)
            .overlay(glyph.foregroundStyle(.white))
    }

    @ViewBuilder private var glyph: some View {
        switch cfg.platform ?? "" {
        case "macos", "ios": Image(systemName: "apple.logo").font(.system(size: 17, weight: .medium))
        case "android": AndroidGlyph().frame(width: 20, height: 20)
        case "windows": Image(systemName: "square.grid.2x2.fill").font(.system(size: 15))
        default: Image(systemName: cfg.sourceGroup == .computer ? "desktopcomputer" : "ipad.and.iphone").font(.system(size: 15))
        }
    }
}

private struct PresetEditor: View {
    @ObservedObject var model: WizardModel
    let target: PresetTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch target {
            case .connection:
                Text("连接默认虚拟屏").font(.headline)
                Text("使用单独设置的设备会在识别后切到已保存的规格。").font(.caption).foregroundStyle(.secondary)
            case .group(let group):
                Text("\(group.title)组默认设置").font(.headline)
                Picker("虚拟屏", selection: $model.groupMode) {
                    Text("跟随连接默认").tag(GroupDisplayMode.inherit)
                    Text("指定虚拟屏").tag(GroupDisplayMode.custom)
                    Text("由 UU 决定").tag(GroupDisplayMode.unmanaged)
                }.pickerStyle(.segmented).labelsHidden()
            case .device(let name): Text("\(name) · 单独设置").font(.headline)
            }
            if model.useVirtual {
                HStack {
                    Text("分辨率")
                    Spacer()
                    Menu("常用尺寸…") {
                        Section("通用") {
                            sizeOption("1080p", 1920, 1080)
                            sizeOption("1440p", 2560, 1440)
                            sizeOption("4K UHD", 3840, 2160)
                            sizeOption("20∶9", 2400, 1080)
                            sizeOption("16∶10", 2560, 1600)
                        }
                        Section("MacBook Pro · PROLED XDR") {
                            sizeOption("14 英寸", 3024, 1986)
                            sizeOption("16 英寸", 3472, 2266)
                        }
                        Section("iPad Pro · M4 / M5") {
                            sizeOption("11 英寸", 2420, 1668)
                            sizeOption("13 英寸", 2752, 2064)
                        }
                        Section("OPPO") {
                            sizeOption("Pad 4 Pro · 13.2 英寸", 3392, 2400)
                        }
                    }.fixedSize()
                }
                HStack {
                    TextField("宽", text: $model.width).accessibilityLabel("宽度")
                    Text("×").foregroundStyle(.secondary)
                    TextField("高", text: $model.height).accessibilityLabel("高度")
                    Text("像素").foregroundStyle(.secondary)
                }
                Picker("桌面缩放", selection: $model.hiDPI) {
                    Text("原尺寸桌面（1×）").tag(false)
                    Text("放大桌面（2× HiDPI）").tag(true)
                }
                if let preset = model.draftPreset {
                    let scale = preset.hiDPI ? 2 : 1
                    Text("桌面工作区 \(String(preset.width / scale))×\(String(preset.height / scale))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("宽和高各填 320–16384 像素。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = model.saveError { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { model.editing = nil }.keyboardShortcut(.cancelAction)
                Button("应用") { model.applyDraft() }.keyboardShortcut(.defaultAction)
                    .disabled(model.useVirtual && model.draftPreset == nil)
            }
        }.padding(16).frame(width: 310)
    }

    private func sizeOption(_ title: String, _ width: Int, _ height: Int) -> some View {
        Button("\(title) · \(String(width))×\(String(height))") {
            model.width = String(width)
            model.height = String(height)
        }
    }
}

private extension View {
    func presetEditor(_ target: PresetTarget, model: WizardModel) -> some View {
        popover(isPresented: Binding(get: { model.editing == target }, set: { shown in
            if !shown && model.editing == target { model.editing = nil }
        })) { PresetEditor(model: model, target: target) }
    }
}

private struct DeviceRow: View {
    let row: DeviceConfig
    @ObservedObject var model: WizardModel

    private var policyLabel: String {
        switch row.policy {
        case .group: return "使用\(row.group.title)组默认设置"
        case .custom: return "单独设置"
        case .unmanaged: return "由 UU 远程决定"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            DeviceIcon(cfg: row)
            Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
            Spacer()
            if let effective = model.config.resolvedDevice(named: row.name) {
                Text(effective.preset.summary).foregroundStyle(.secondary)
            }
            Menu(policyLabel) {
                Button("使用\(row.group.title)组默认设置") { model.setPolicy(.group, for: row) }
                Button("单独设置…") { model.edit(.device(row.name)) }
                Button("由 UU 远程决定") { model.setPolicy(.unmanaged, for: row) }
            }
            .fixedSize().presetEditor(.device(row.name), model: model)
            if row.sourceGroup == .mobile {
                Menu {
                    Button(row.group == .mobile ? "移到电脑组" : "移回手机/平板组") { model.move(row) }
                } label: {
                    Label("\(row.name)的分组选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("\(row.name)的分组选项")
            }
        }
        .padding(.horizontal, 14).frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct WizardView: View {
    @ObservedObject var model: WizardModel
    var openPermissions: (() -> Void)?
    var embedded = false
    var savedHint = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("控制设备的虚拟屏设置").font(.title2.bold())
                Spacer()
                if savedHint { Label("已自动保存", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                Button("导入设备列表") { model.load() }
            }
            if let error = model.saveError { Text(error).foregroundStyle(.red) }
            else if let message = model.message { Text(message).foregroundStyle(.secondary) }
            if !model.trusted { Button("去授权…") { openPermissions?() } }
            HStack {
                Text("连接默认虚拟屏").font(.headline)
                Spacer()
                Text(model.config.defaultDisplayPreset.summary).foregroundStyle(.secondary)
                Button("编辑…") { model.edit(.connection) }
                    .accessibilityLabel("编辑连接默认虚拟屏").presetEditor(.connection, model: model)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    section(.computer, collapsed: $model.collapsedComputers)
                    section(.mobile, collapsed: $model.collapsedMobiles)
                }.padding(.trailing, 4)
            }.frame(minHeight: 220)
        }
        .padding(embedded ? 24 : 20)
        .frame(minWidth: embedded ? nil : 860, minHeight: 460)
    }

    @ViewBuilder private func section(_ group: DeviceGroup, collapsed: Binding<Bool>) -> some View {
        let rows = model.rows.filter { $0.group == group }
        HStack {
            Button { collapsed.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: collapsed.wrappedValue ? "chevron.right" : "chevron.down").frame(width: 12)
                    Text(group.title).font(.headline)
                    Text("\(rows.count) 台").foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Spacer()
            Text("默认：\(model.config.defaultPreset(for: group)?.summary ?? "由 UU 远程决定")")
                .foregroundStyle(.secondary)
            Button("编辑…") { model.edit(.group(group)) }
                .accessibilityLabel("编辑\(group.title)组默认设置")
                .presetEditor(.group(group), model: model)
        }.padding(.vertical, 4)
        if !collapsed.wrappedValue {
            ForEach(rows) { row in DeviceRow(row: row, model: model) }
        }
    }
}
