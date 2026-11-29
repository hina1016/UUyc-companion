// 设备类型与配置持久化
import Foundation

// 保留旧版设备类型字段兼容已保存的配置；新配置的显示行为由 displayPolicy 决定。
enum DeviceKind: String, Codable {
    case computer, tablet, phone
}

enum Presets {
    /// 首次配置时的类型预填：UU「电脑」组 → 电脑；名称含 iPad/Pad → 平板；其余 → 手机
    static func guessKind(name: String, isComputerGroup: Bool) -> DeviceKind {
        if isComputerGroup { return .computer }
        return name.lowercased().contains("pad") ? .tablet : .phone
    }
}

struct UUDevice: Hashable {
    let name: String
    let isComputerGroup: Bool
    let isSelf: Bool
    /// UU 图标里的系统类型：macos / ios / android / windows…
    var platform: String = ""
}

enum DeviceGroup: String, Codable {
    case computer, mobile

    var title: String { self == .computer ? "电脑" : "手机/平板" }
}

enum DisplayPolicy: String, Codable {
    case group, custom, unmanaged
}

struct DisplayPreset: Codable, Hashable {
    var width: Int
    var height: Int
    var hiDPI: Bool

    var isValid: Bool { DeviceConfig.validSize.contains(width) && DeviceConfig.validSize.contains(height) }
    var desktopWidth: Int { hiDPI ? width / 2 : width }
    var desktopHeight: Int { hiDPI ? height / 2 : height }
    var summary: String { "\(width)×\(height) · \(hiDPI ? "2× HiDPI" : "1×")" }
}

struct DeviceConfig: Codable, Identifiable, Hashable {
    var name: String
    var kind: DeviceKind
    /// 横屏原生像素，由用户自己填写；0 表示还没填
    var width: Int
    var height: Int
    var hiDPI: Bool = false
    /// 从 UU「全部设备」导入时记下的分组与系统类型（用于按 UU 的样子分组、显示图标）
    var uuComputer: Bool?
    var platform: String?
    var groupOverride: DeviceGroup?
    var displayPolicy: DisplayPolicy?
    var id: String { name }

    var sourceGroup: DeviceGroup {
        if let uuComputer { return uuComputer ? .computer : .mobile }
        switch platform {
        case "macos", "windows": return .computer
        case "ios", "android": return .mobile
        default: return kind == .computer ? .computer : .mobile
        }
    }
    var group: DeviceGroup { sourceGroup == .computer ? .computer : (groupOverride ?? .mobile) }
    var policy: DisplayPolicy {
        if let displayPolicy { return displayPolicy }
        // 旧版把“不指定分辨率”写为 .computer，关闭后还会留下上次的宽高。
        if kind == .computer { return sourceGroup == .mobile || hasSize ? .unmanaged : .group }
        return hasSize ? .custom : .group
    }
    var preset: DisplayPreset { DisplayPreset(width: width, height: height, hiDPI: hiDPI) }

    /// 填了合理的分辨率才建虚拟屏
    var hasSize: Bool { preset.isValid }
    static let validSize = 320...16384

    var desktopWidth: Int { preset.desktopWidth }
    var desktopHeight: Int { preset.desktopHeight }
    var sizeLabel: String {
        hiDPI ? "\(width)×\(height) 像素 · 桌面 \(desktopWidth)×\(desktopHeight)（2×）" : "\(width)×\(height) 原尺寸桌面"
    }

    static func make(name: String, kind: DeviceKind) -> DeviceConfig {
        DeviceConfig(name: name, kind: kind, width: 0, height: 0, displayPolicy: .group)
    }
}

struct AppConfig: Codable {
    var devices: [DeviceConfig] = []
    // 缺席的设备暂存偏好，同名重新导入后再启用例外。
    var absentDevices: [DeviceConfig]?
    var computerPreset: DisplayPreset?
    var mobilePreset: DisplayPreset?

    var connectionPreset: DisplayPreset?
    var unmanagedGroups: Set<DeviceGroup>? = []

    var defaultDisplayPreset: DisplayPreset {
        if let connectionPreset, connectionPreset.isValid { return connectionPreset }
        return DisplayPreset(width: 3008, height: 1692, hiDPI: false)
    }

    func defaultPreset(for group: DeviceGroup) -> DisplayPreset? {
        if unmanagedGroups?.contains(group) == true { return nil }
        let preset = group == .computer ? computerPreset : mobilePreset
        return preset ?? defaultDisplayPreset
    }

    private func effectivePreset(for row: DeviceConfig) -> DisplayPreset? {
        switch row.policy {
        case .unmanaged: return nil
        case .custom: return row.hasSize ? row.preset : nil
        case .group:
            guard let preset = defaultPreset(for: row.group), preset.isValid else { return nil }
            return preset
        }
    }

    var hasDisplayExceptions: Bool {
        let preset = defaultDisplayPreset
        return devices.contains { effectivePreset(for: $0) != preset }
    }

    func resolvedDevice(named name: String?) -> DeviceConfig? {
        if var row = devices.first(where: { $0.name == name }) {
            guard let preset = effectivePreset(for: row) else { return nil }
            row.width = preset.width
            row.height = preset.height
            row.hiDPI = preset.hiDPI
            return row
        }
        let preset = defaultDisplayPreset
        return DeviceConfig(name: name ?? "连接默认", kind: .computer, width: preset.width,
                            height: preset.height, hiDPI: preset.hiDPI, displayPolicy: .custom)
    }

    mutating func importDevices(_ found: [UUDevice]) {
        let remote = found.filter { !$0.isSelf }
        guard !found.isEmpty else { return }
        let known = devices + (absentDevices ?? [])
        devices = remote.map { device in
            var row = known.first { $0.name == device.name }
                ?? DeviceConfig.make(name: device.name, kind: Presets.guessKind(name: device.name, isComputerGroup: device.isComputerGroup))
            row.uuComputer = device.isComputerGroup
            row.platform = device.platform
            row.displayPolicy = row.policy
            return row
        }
        let visible = Set(devices.map(\.name))
        let absent = known.filter { !visible.contains($0.name) }
        absentDevices = absent.isEmpty ? nil : absent
    }

    var paused = false
    /// 远程时关闭物理屏（缺省关闭，在设置里开启；可选类型以兼容旧配置文件）
    var disablePhysical: Bool?
    var shouldDisablePhysical: Bool { disablePhysical ?? false }
    /// 看门狗（兜底恢复物理屏）缺省关闭，只有用户在设置里开启才安装
    var watchdogEnabled: Bool?
    var shouldRunWatchdog: Bool { watchdogEnabled ?? false }
    /// 是否已看过首次启动功能导览
    var tourShown: Bool?
}

final class ConfigStore {
    static let shared = ConfigStore()

    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("UUDisplay", isDirectory: true)
    private let url: URL

    private var current: AppConfig
    var config: AppConfig {
        get { current }
        set {
            // 暂停、恢复等既有控制操作即使磁盘暂不可写，也要在本次运行中生效。
            do { try persist(newValue) } catch { current = newValue }
        }
    }

    var isConfigured: Bool {
        config.connectionPreset != nil || !config.devices.isEmpty || config.absentDevices?.isEmpty == false
            || config.computerPreset != nil || config.mobilePreset != nil || config.unmanagedGroups?.isEmpty == false
    }

    init(directory: URL = ConfigStore.dir) {
        url = directory.appendingPathComponent("config.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            var saved = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
            // 旧版的空组预设代表由 UU 决定。保留已跟随这类组的设备的实际行为。
            if saved.unmanagedGroups == nil {
                let rows = saved.devices + (saved.absentDevices ?? [])
                saved.unmanagedGroups = Set(rows.filter { row in
                    row.policy == .group && (row.group == .computer ? saved.computerPreset : saved.mobilePreset) == nil
                }.map(\.group))
            }
            current = saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            current = AppConfig()
        } catch {
            // 无法读取已有策略时先暂停，避免误把所有控制端当作默认设备。
            current = AppConfig(paused: true)
        }
    }

    func persist(_ next: AppConfig) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(next).write(to: url, options: .atomic)
        current = next
    }
}
