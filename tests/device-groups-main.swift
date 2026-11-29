import Foundation

@main struct DeviceGroupTests {
    static func main() throws {
        let legacy = """
        {"paused":false,"watchdogEnabled":true,"disablePhysical":true,"devices":[
          {"name":"Desk","kind":"phone","uuComputer":true,"width":2560,"height":1440,"hiDPI":true},
          {"name":"Off","kind":"computer","uuComputer":false,"width":2400,"height":1080,"hiDPI":true},
          {"name":"Slate","kind":"tablet","width":3008,"height":1692,"hiDPI":false},
          {"name":"Laptop","kind":"computer","width":0,"height":0,"hiDPI":false}
        ]}
        """
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(legacy.utf8))
        let desktop = DisplayPreset(width: 3840, height: 2160, hiDPI: true)
        let mobile = DisplayPreset(width: 2400, height: 1080, hiDPI: false)
        config.computerPreset = desktop
        config.mobilePreset = mobile
        var uniform = AppConfig()
        let initial = uniform.defaultDisplayPreset
        precondition(initial == DisplayPreset(width: 3008, height: 1692, hiDPI: false))
        precondition(uniform.resolvedDevice(named: nil)?.preset == initial && !uniform.hasDisplayExceptions)
        uniform.connectionPreset = mobile
        uniform.devices = [DeviceConfig(name: "Override", kind: .tablet, width: mobile.width, height: mobile.height),
                           DeviceConfig(name: "Group", kind: .phone, width: 0, height: 0)]
        precondition(!uniform.hasDisplayExceptions && uniform.resolvedDevice(named: "New")?.preset == mobile)
        uniform.devices[0].hiDPI = true
        precondition(uniform.hasDisplayExceptions)
        uniform.devices[0].hiDPI = false
        uniform.unmanagedGroups = [.mobile]
        precondition(uniform.hasDisplayExceptions && uniform.resolvedDevice(named: "Group") == nil)
        precondition(config.devices[0].group == .computer && config.resolvedDevice(named: "Desk")?.desktopWidth == 1280)
        precondition(config.devices[1].policy == .unmanaged && config.resolvedDevice(named: "Off") == nil)
        precondition(config.resolvedDevice(named: "Slate")?.desktopWidth == 3008)
        precondition(config.resolvedDevice(named: "Laptop")?.preset == desktop)

        let slate = UUDevice(name: "Slate", isComputerGroup: false, isSelf: false, platform: "android")
        let phone = UUDevice(name: "Phone", isComputerGroup: false, isSelf: false)
        let thisMac = UUDevice(name: "Host", isComputerGroup: true, isSelf: true)
        config.importDevices([slate, phone, thisMac])
        precondition(config.devices.count == 2 && config.resolvedDevice(named: "Host")?.preset == initial)
        precondition(config.resolvedDevice(named: "Desk")?.preset == initial && config.resolvedDevice(named: "Phone")?.preset == mobile)
        config.devices[0].groupOverride = .computer
        precondition(config.resolvedDevice(named: "Slate")?.desktopWidth == 3008)
        config.devices[0].displayPolicy = .group
        precondition(config.resolvedDevice(named: "Slate")?.preset == desktop)
        config.importDevices([phone])
        precondition(config.resolvedDevice(named: "Slate")?.preset == initial)
        config = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        config.importDevices([slate, phone])
        config.importDevices([])
        precondition(config.devices[0].group == .computer && config.resolvedDevice(named: "Slate")?.preset == desktop)
        config.devices[0].groupOverride = nil
        config.importDevices([slate, phone])
        precondition(config.resolvedDevice(named: "Slate")?.preset == mobile)
        config.devices[0].displayPolicy = .custom
        precondition(config.resolvedDevice(named: "Slate")?.width == 3008)
        config.mobilePreset = DisplayPreset(width: 319, height: 900, hiDPI: false)
        precondition(config.resolvedDevice(named: "Phone") == nil && config.resolvedDevice(named: nil)?.preset == initial)
        config.importDevices([thisMac])
        precondition(config.devices.isEmpty && config.resolvedDevice(named: "Slate")?.preset == initial && !config.hasDisplayExceptions)
        config.importDevices([slate])
        precondition(config.resolvedDevice(named: "Slate")?.width == 3008)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: temp.appendingPathComponent("config.json"))
        let store = ConfigStore(directory: temp)
        precondition(store.config.unmanagedGroups == [.computer] && store.config.resolvedDevice(named: "Laptop") == nil)
        precondition(store.config.resolvedDevice(named: "New")?.preset == initial)
        defer { try? FileManager.default.removeItem(at: temp) }
        try store.persist(config)
        let reloaded = ConfigStore(directory: temp)
        precondition(reloaded.config.devices == config.devices)
        var noDevices = AppConfig()
        noDevices.connectionPreset = desktop
        try reloaded.persist(noDevices)
        precondition(ConfigStore(directory: temp).isConfigured)
        try Data("{".utf8).write(to: temp.appendingPathComponent("config.json"))
        precondition(ConfigStore(directory: temp).config.paused, "损坏的配置不能触发默认独占")
        let unavailable = ConfigStore(directory: temp.appendingPathComponent("config.json"))
        do {
            try unavailable.persist(config)
            preconditionFailure("Saving below a regular file should fail")
        } catch { precondition(unavailable.config.devices.isEmpty) }
        precondition(config.shouldRunWatchdog && config.shouldDisablePhysical)
        print("PASS: legacy device policies, independent defaults, single-device overrides, move, reimport, absent devices and persistence")
    }
}
