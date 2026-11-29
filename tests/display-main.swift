import CGVirtualDisplayBridge
import CoreGraphics
import Foundation

// 覆盖本模块使用的系统调用；这些测试不访问 WindowServer。
func CGGetOnlineDisplayList(_ max: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
    if ConfigurationSimulation.queryFails { return .failure }
    let values = Array(DisplaySimulation.online).sorted()
    count?.pointee = UInt32(values.count)
    if let ids { for (index, value) in values.prefix(Int(max)).enumerated() { ids[index] = value } }
    return .success
}
func CGDisplayVendorNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.vendorID ?? 0 }
func CGDisplayModelNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.productID ?? 0 }
func CGDisplaySerialNumber(_ id: CGDirectDisplayID) -> UInt32 { DisplaySimulation.descriptors[id]?.serialNum ?? 0 }
func CGMainDisplayID() -> CGDirectDisplayID {
    DisplaySimulation.online.contains(ConfigurationSimulation.mainDisplay) ? ConfigurationSimulation.mainDisplay : 1
}
func CGDisplayBounds(_ id: CGDirectDisplayID) -> CGRect {
    CGRect(origin: ConfigurationSimulation.origins[id] ?? CGPoint(x: id == 1 ? 0 : 1200, y: 0),
           size: CGSize(width: 1200, height: 800))
}
@discardableResult func CGConfigureDisplayOrigin(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ x: Int32, _ y: Int32) -> CGError {
    if ConfigurationSimulation.configureError != .success { return ConfigurationSimulation.configureError }
    ConfigurationSimulation.staged[display] = CGPoint(x: Int(x), y: Int(y))
    return .success
}
enum ConfigurationSimulation {
    static var mainDisplay: CGDirectDisplayID = 1
    static var requestedMain: CGDirectDisplayID?
    static var failNext = false
    static var queryFails = false
    static var configureError = CGError.success
    static var response = CGError.success
    static var layoutChangeResponse: CGError?
    static var origins: [UInt32: CGPoint] = [:]
    static var staged: [UInt32: CGPoint] = [:]
    static var transactions: [(time: TimeInterval, origins: [UInt32: CGPoint], error: CGError)] = []
}
func applyDisplayConfig(_ work: (CGDisplayConfigRef?) -> CGError) -> CGError {
    ConfigurationSimulation.staged = [:]
    ConfigurationSimulation.requestedMain = nil
    let configure = work(nil)
    let changesLayout = ConfigurationSimulation.staged.contains { CGDisplayBounds($0.key).origin != $0.value }
    let response = changesLayout ? (ConfigurationSimulation.layoutChangeResponse ?? ConfigurationSimulation.response) : ConfigurationSimulation.response
    let error = configure != .success ? configure : (ConfigurationSimulation.failNext ? .failure : response)
    ConfigurationSimulation.failNext = false
    if error == .success {
        ConfigurationSimulation.origins.merge(ConfigurationSimulation.staged) { _, new in new }
        if let main = ConfigurationSimulation.requestedMain, ConfigurationSimulation.staged[main] == .zero {
            ConfigurationSimulation.mainDisplay = main
        }
    }
    ConfigurationSimulation.transactions.append((DisplaySimulation.time, ConfigurationSimulation.staged, error))
    return error
}
enum Log { static func info(_ message: String) {} }
enum VirtualDesktopMode {
    static var selected: [CGDirectDisplayID] = []
    static var applied = true
    static var refuseNextSelection = false
    static var fallbackWhenOffline: CGDirectDisplayID?
    static var correctionCount = 0
    static var acceptsCorrection = false
    static func matches(_ id: CGDirectDisplayID, _ cfg: DeviceConfig) -> Bool {
        if let previous = fallbackWhenOffline, !DisplaySimulation.online.contains(previous) {
            fallbackWhenOffline = nil
            applied = false
        }
        return applied
    }
    static func selectIfNeeded(_ transaction: CGDisplayConfigRef?, display id: CGDirectDisplayID, desired: DeviceConfig) -> CGError {
        if refuseNextSelection { refuseNextSelection = false; return .failure }
        ConfigurationSimulation.requestedMain = id
        selected.append(id)
        if !matches(id, desired), acceptsCorrection {
            applied = true
            correctionCount += 1
        }
        return .success
    }
}
enum PhysicalDisplays {
    static var pending: [CGDirectDisplayID]?
    static var restoreFails = false
    static var restoreError = CGError.success
    static var restoreAttempts: [TimeInterval] = []
    static var disableAttempts: [[CGDirectDisplayID]] = []
    static var nextDisableError: CGError = .success
    static var disableDelay: TimeInterval = 0
    static var unavailableTarget: CGDirectDisplayID?
    static func canPresent(_ id: CGDirectDisplayID) -> Bool { id != unavailableTarget && DisplaySimulation.online.contains(id) }
    static func disable(_ ids: [CGDirectDisplayID], keeping display: CGDirectDisplayID, extendingRecord: Bool) -> CGError {
        precondition(canPresent(display) && (!extendingRecord || pending != nil))
        disableAttempts.append(ids)
        pending = Array(Set((pending ?? []) + ids)).sorted()
        if nextDisableError != .success {
            defer { nextDisableError = .success }
            return nextDisableError
        }
        for id in ids { DisplaySimulation.pending[id] = DisplaySimulation.time + disableDelay }
        DisplaySimulation.advance(to: DisplaySimulation.time)
        return .success
    }
    static func restore(reason: String) -> CGError {
        restoreAttempts.append(DisplaySimulation.time)
        if restoreFails { return .failure }
        if restoreError != .success { return restoreError }
        DisplaySimulation.online.formUnion(pending ?? [])
        pending = nil
        return .success
    }
}

private final class Driver {
    private var tasks: [(TimeInterval, () -> Void)] = []
    var queryFails = false
    let directory: URL
    lazy var manager = DisplayManager(
        identityURL: directory.appendingPathComponent("identities.json"),
        markerURL: directory.appendingPathComponent("session.json"),
        now: { Date(timeIntervalSince1970: DisplaySimulation.time) },
        schedule: { [weak self] delay, work in self?.tasks.append((DisplaySimulation.time + delay, work)) },
        onlineDisplayIDs: { [weak self] in self?.queryFails == true ? nil : Array(DisplaySimulation.online) }
    )

    init(directory: URL) { self.directory = directory }
    func tick() {
        // 先交付后台事务回调，不能在事务尚未完成时跳到几分钟后的旧重试计时。
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        if let index = tasks.indices.min(by: { tasks[$0].0 < tasks[$1].0 }) {
            if !manager.isSettled && tasks[index].0 - DisplaySimulation.time > 1.5 { return }
            let (time, work) = tasks.remove(at: index)
            DisplaySimulation.advance(to: time)
            work()
        } else {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }
    func until(line: UInt = #line, _ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        for _ in 0..<10000 {
            if predicate() { return }
            precondition(Date() < deadline, "Display lifecycle did not converge at test line \(line)")
            tick()
        }
        preconditionFailure("Display lifecycle exceeded step limit")
    }
    func settle(line: UInt = #line) {
        until(line: line) { manager.isSettled }
    }
    func disconnect() {
        var done = false
        manager.remove { done = true }
        until { done }
        precondition(DisplaySimulation.live.isEmpty && DisplaySimulation.online == [1])
    }
}

@main struct DisplayTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let driver = Driver(directory: directory)
        let a = DeviceConfig(name: "iPad", kind: .tablet, width: 2360, height: 1640)
        let b = DeviceConfig(name: "phone", kind: .phone, width: 2400, height: 1080)
        let c = DeviceConfig(name: "changed", kind: .tablet, width: 3024, height: 1964, hiDPI: false)
        let warm = Driver(directory: directory)
        warm.manager.shouldDisablePhysical = { true }
        warm.manager.create(a)
        let defaultID = DisplaySimulation.creations.last!.id
        var sameSize = a
        sameSize.name = "迟到的名字"
        warm.manager.create(sameSize)
        warm.settle()
        precondition(warm.manager.activeDisplayID == defaultID && DisplaySimulation.creations.count == 1)
        precondition(warm.manager.current == sameSize && PhysicalDisplays.pending == [1])
        warm.manager.restorePhysicalNow()
        warm.settle()
        warm.manager.remove(endingSession: false)
        warm.settle()
        warm.manager.create(b)
        warm.settle()
        precondition(PhysicalDisplays.pending == nil, "本次手动恢复必须跨设备例外保留")
        warm.disconnect()

        let cancel = Driver(directory: directory)
        let writes = ConfigurationSimulation.transactions.count
        let disables = PhysicalDisplays.disableAttempts.count
        cancel.manager.create(a)
        cancel.disconnect()
        precondition(ConfigurationSimulation.transactions.count == writes && PhysicalDisplays.disableAttempts.count == disables)

        let changed = Driver(directory: directory)
        changed.manager.create(a)
        let rejected = DisplaySimulation.creations.last!.id
        changed.manager.create(b)
        changed.settle()
        precondition(changed.manager.current == b && !DisplaySimulation.live.contains(rejected))
        precondition(!VirtualDesktopMode.selected.contains(rejected), "及时识别的例外不应先把默认屏设为主屏")
        changed.disconnect()
        let fallback = Driver(directory: directory)
        fallback.manager.shouldDisablePhysical = { true }
        fallback.manager.create(a)
        let first = DisplaySimulation.creations.last!.id
        fallback.manager.create(b)
        VirtualDesktopMode.refuseNextSelection = true
        fallback.settle()
        precondition(CGMainDisplayID() == 1 && !fallback.manager.modeMatchesConfiguration && PhysicalDisplays.pending == nil)
        fallback.manager.create(a)
        fallback.settle()
        precondition(CGMainDisplayID() == first && fallback.manager.modeMatchesConfiguration && PhysicalDisplays.pending == [1])
        fallback.disconnect()

        let restoreFirst = Driver(directory: directory)
        restoreFirst.manager.shouldDisablePhysical = { true }
        restoreFirst.manager.create(a)
        restoreFirst.settle()
        let lastWorkingID = restoreFirst.manager.activeDisplayID!
        precondition(restoreFirst.manager.onlyVirtualDisplaysOnline)
        restoreFirst.manager.create(b)
        VirtualDesktopMode.applied = false
        ConfigurationSimulation.configureError = .failure
        restoreFirst.until { PhysicalDisplays.pending == nil }
        precondition(DisplaySimulation.live.contains(lastWorkingID) && DisplaySimulation.online.contains(1))
        ConfigurationSimulation.configureError = .success
        VirtualDesktopMode.applied = true
        restoreFirst.disconnect()

        let oneSlot = Driver(directory: directory)
        oneSlot.manager.create(a)
        let occupied = CGVirtualDisplayDescriptor()
        occupied.vendorID = VirtualDisplayIdentityPool.vendorID
        occupied.productID = VirtualDisplayIdentityPool.productID
        occupied.serialNum = VirtualDisplayIdentityPool.serials.first { $0 != DisplaySimulation.creations.last!.serial }!
        DisplaySimulation.descriptors[90] = occupied
        DisplaySimulation.online.insert(90)
        oneSlot.manager.create(b)
        oneSlot.settle()
        precondition(oneSlot.manager.current == b && oneSlot.manager.modeMatchesConfiguration)
        DisplaySimulation.online.remove(90)
        DisplaySimulation.descriptors[90] = nil
        oneSlot.disconnect()
        // 模式事务可提交但系统仍保持小桌面，或无法选模，均不得关闭原屏。
        driver.manager.shouldDisablePhysical = { true }
        VirtualDesktopMode.applied = false
        driver.manager.create(a)
        driver.settle()
        precondition(!driver.manager.isActive && DisplaySimulation.online == [1] && PhysicalDisplays.pending == nil)
        driver.disconnect()
        VirtualDesktopMode.applied = true
        VirtualDesktopMode.refuseNextSelection = true
        driver.manager.create(a)
        driver.settle()
        precondition(!driver.manager.isActive && PhysicalDisplays.pending == nil)
        driver.disconnect()
        // 首次关闭内置屏后，外屏才在 WindowServer 完成重配置后上线。
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.create(a)
        driver.settle()
        precondition(PhysicalDisplays.pending == [1])
        DisplaySimulation.online.insert(3)
        precondition(!driver.manager.onlyVirtualDisplaysOnline)
        driver.until { PhysicalDisplays.pending == [1, 3] && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending == [1, 3] && !DisplaySimulation.online.contains(3), "Missed late external display")
        // 已在恢复记录里的屏也可能重新上线；目标是镜像从屏时必须留下物理屏。
        let virtual = driver.manager.activeDisplayID!
        PhysicalDisplays.unavailableTarget = virtual
        DisplaySimulation.online.insert(3)
        driver.tick()
        precondition(DisplaySimulation.online.contains(3))
        PhysicalDisplays.unavailableTarget = nil
        driver.until { !DisplaySimulation.online.contains(3) && driver.manager.isSettled }
        DisplaySimulation.online.insert(3)
        driver.until { !DisplaySimulation.online.contains(3) && driver.manager.isSettled }
        DisplaySimulation.online.insert(3)
        for _ in 0..<5 { driver.tick() }
        precondition(DisplaySimulation.online.contains(3) && PhysicalDisplays.disableAttempts.filter { $0 == [3] }.count == 3)
        driver.manager.remove()
        driver.settle()
        precondition(DisplaySimulation.online.isSuperset(of: [1, 3]) && PhysicalDisplays.pending == nil)
        DisplaySimulation.online.remove(3)
        // 看门狗清账后不争抢恢复。重新打开开关后可再次独占；手动恢复持续到断开。
        driver.manager.create(a)
        driver.settle()
        precondition(PhysicalDisplays.restore(reason: "守护恢复") == .success)
        driver.tick()
        precondition(DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil)
        driver.manager.disablePhysicalIfNeeded()
        driver.settle()
        precondition(driver.manager.onlyVirtualDisplaysOnline)
        driver.manager.restorePhysicalNow()
        driver.settle()
        driver.tick()
        precondition(DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil)
        driver.manager.shouldDisablePhysical = { false }
        driver.disconnect()
        // 主程序因 1014 自行恢复不能算作看门狗恢复；服务恢复后本连接仍应独占。
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.create(a)
        driver.settle()
        DisplaySimulation.online.insert(3)
        PhysicalDisplays.nextDisableError = CGError(rawValue: 1014)!
        driver.until { driver.manager.wedged && PhysicalDisplays.pending == nil }
        driver.until { !driver.manager.wedged && driver.manager.onlyVirtualDisplaysOnline && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending == [1, 3])
        driver.manager.remove()
        driver.settle()
        DisplaySimulation.online.remove(3)
        driver.manager.shouldDisablePhysical = { false }
        precondition(!DeviceConfig.make(name: "New", kind: .tablet).hiDPI, "New desktops should open at the requested size")
        let legacy = try JSONDecoder().decode(DeviceConfig.self, from: Data(#"{"name":"Test","kind":"tablet","width":3008,"height":1692,"hiDPI":true}"#.utf8))
        precondition(legacy.hiDPI && legacy.desktopWidth == 1504 && legacy.desktopHeight == 846)
        precondition(a.desktopWidth == a.width && a.desktopHeight == a.height)
        // 旧对象释放后三秒才真正离线，此时 WindowServer 把已核实的新屏改回小桌面。
        driver.manager.create(a)
        driver.settle()
        DisplaySimulation.removalDelay = 3
        VirtualDesktopMode.fallbackWhenOffline = driver.manager.activeDisplayID!
        VirtualDesktopMode.acceptsCorrection = true
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.modeMatchesConfiguration && VirtualDesktopMode.correctionCount == 1,
                     "Retiring display went offline after initial mode verification; target resolution was not restored")
        // 切换收尾后用户自行切模，不再纠正。
        VirtualDesktopMode.applied = false
        driver.manager.create(c)
        driver.settle()
        precondition(!driver.manager.modeMatchesConfiguration && VirtualDesktopMode.correctionCount == 1)
        VirtualDesktopMode.applied = true
        VirtualDesktopMode.acceptsCorrection = false
        DisplaySimulation.removalDelay = 0
        driver.disconnect()
        // 物理屏关断也会触发模式重放。纠正失败时，留下可用的虚拟屏，先恢复物理屏。
        driver.manager.shouldDisablePhysical = { true }
        PhysicalDisplays.disableDelay = 3
        VirtualDesktopMode.fallbackWhenOffline = 1
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.isActive && DisplaySimulation.online.contains(1) && PhysicalDisplays.pending == nil)
        precondition(!driver.manager.modeMatchesConfiguration)
        driver.disconnect()
        PhysicalDisplays.disableDelay = 0
        VirtualDesktopMode.applied = true
        // 已关闭实体屏但在线枚举失效，仍须在有限时间内恢复实体屏。
        driver.manager.create(c)
        driver.until { PhysicalDisplays.pending == [1] }
        driver.queryFails = true
        driver.until { PhysicalDisplays.pending == nil && DisplaySimulation.online.contains(1) }
        driver.queryFails = false
        driver.disconnect()
        driver.manager.shouldDisablePhysical = { false }
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)
        precondition(driver.manager.canRetainForReconnect && driver.manager.activeDisplayID == DisplaySimulation.creations.last?.id)
        driver.manager.create(b)
        precondition(!driver.manager.canRetainForReconnect)
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)

        // CGVirtualDisplay 构造失败不能移走健康的旧屏，也不能无限重试。
        DisplaySimulation.constructorFailures = 1
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)
        let failedAttempts = DisplaySimulation.attempts.count
        driver.manager.create(a)
        driver.settle()
        precondition(DisplaySimulation.attempts.count == failedAttempts)
        driver.manager.create(b)
        driver.settle()
        precondition(driver.manager.current == b)

        // applySettings 失败的对象仍占用槽位，并遵守最短存活时间。
        DisplaySimulation.applyFailures = 1
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == b && DisplaySimulation.live.count == 1)
        driver.manager.create(a)
        driver.settle()
        precondition(driver.manager.current == a)

        ConfigurationSimulation.failNext = true
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)

        // 未上线的新屏超时后回退到旧屏。
        DisplaySimulation.nextNeverOnline = true
        driver.manager.create(b)
        driver.settle()
        precondition(driver.manager.current == a && DisplaySimulation.live.count == 1)
        driver.disconnect()

        // 系统查询失败应停止建屏；失败不能被当成“离线”。
        driver.queryFails = true
        let before = DisplaySimulation.creations.count
        driver.manager.create(a)
        for _ in 0..<10 { driver.tick() }
        precondition(DisplaySimulation.creations.count == before)
        driver.queryFails = false
        driver.settle()

        // 槽位被其他进程占用时等待；手动恢复物理屏不能被等待挡住。
        let other = CGVirtualDisplayDescriptor()
        other.vendorID = VirtualDisplayIdentityPool.vendorID
        other.productID = VirtualDisplayIdentityPool.productID
        let activeSerial = DisplaySimulation.creations.last!.serial
        other.serialNum = VirtualDisplayIdentityPool.serials.first { $0 != activeSerial }!
        DisplaySimulation.descriptors[90] = other
        DisplaySimulation.online.insert(90)
        let attemptCount = DisplaySimulation.attempts.count
        driver.manager.create(b)
        for _ in 0..<10 { driver.tick() }
        precondition(DisplaySimulation.attempts.count == attemptCount)
        PhysicalDisplays.pending = [1]
        driver.manager.shouldDisablePhysical = { true }
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.pending == nil }
        DisplaySimulation.online.remove(90)
        DisplaySimulation.descriptors[90] = nil
        driver.manager.shouldDisablePhysical = { false }
        driver.settle()
        precondition(driver.manager.current == b)

        // 延迟撤销期间的快速重建不能借用仍在系统中的身份。
        DisplaySimulation.removalDelay = 7
        driver.manager.create(b)
        driver.settle()
        driver.manager.create(c)
        driver.settle()
        precondition(driver.manager.current == c)
        driver.disconnect()
        DisplaySimulation.removalDelay = 0

        for _ in 0..<30 {
            driver.manager.create(a)
            driver.settle()
            driver.manager.create(b)
            driver.manager.create(c)
            driver.settle()
            precondition(driver.manager.current == c && DisplaySimulation.live.count == 1)
            driver.disconnect()
        }
        let invalidDirectory = directory.appendingPathComponent("invalid")
        try FileManager.default.createDirectory(at: invalidDirectory, withIntermediateDirectories: true)
        try Data("corrupt registry".utf8).write(to: invalidDirectory.appendingPathComponent("identities.json"))
        let invalidDriver = Driver(directory: invalidDirectory)
        let attemptsBefore = DisplaySimulation.attempts.count
        invalidDriver.manager.create(a)
        precondition(invalidDriver.manager.isSettled && !invalidDriver.manager.isActive)
        precondition(DisplaySimulation.attempts.count == attemptsBefore)

        // 系统已经自动还原布局时，不提交冗余事务。
        func recoveryDriver(_ name: String, origin: [Int]) throws -> Driver {
            let path = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["1": origin]).write(to: path.appendingPathComponent("session.json"))
            return Driver(directory: path)
        }
        let unchangedDriver = try recoveryDriver("unchanged", origin: [0, 0])
        let transactionsBefore = ConfigurationSimulation.transactions.count
        unchangedDriver.manager.recoverIfNeeded()
        unchangedDriver.settle()
        precondition(ConfigurationSimulation.transactions.count == transactionsBefore)
        precondition(!FileManager.default.fileExists(atPath: unchangedDriver.directory.appendingPathComponent("session.json").path))

        // 普通还原失败也要保留记录，后续成功后才能删除。
        let retryDriver = try recoveryDriver("retry", origin: [80, 40])
        let retryMarker = retryDriver.directory.appendingPathComponent("session.json")
        ConfigurationSimulation.response = .failure
        retryDriver.manager.recoverIfNeeded()
        retryDriver.until { ConfigurationSimulation.transactions.count == transactionsBefore + 1 && retryDriver.manager.isSettled }
        precondition(FileManager.default.fileExists(atPath: retryMarker.path))
        ConfigurationSimulation.response = .success
        retryDriver.until { !FileManager.default.fileExists(atPath: retryMarker.path) && retryDriver.manager.isSettled }
        precondition(CGDisplayBounds(1).origin == CGPoint(x: 80, y: 40))
        ConfigurationSimulation.origins[1] = .zero

        // 还原超时后保留记录；冷却期间不建屏，失败检查退避，查询失败不算恢复。
        let protectedDriver = try recoveryDriver("protected", origin: [80, 40])
        let protectedMarker = protectedDriver.directory.appendingPathComponent("session.json")
        let createdBeforeProtection = DisplaySimulation.creations.count
        var notifications = 0
        protectedDriver.manager.onChange = { notifications += 1 }
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        protectedDriver.manager.recoverIfNeeded()
        protectedDriver.until { protectedDriver.manager.wedged && protectedDriver.manager.isSettled }
        precondition(notifications > 0 && FileManager.default.fileExists(atPath: protectedMarker.path))
        let timeoutIndex = ConfigurationSimulation.transactions.count - 1
        protectedDriver.manager.create(a)
        protectedDriver.manager.create(b)
        protectedDriver.manager.create(c)
        precondition(DisplaySimulation.creations.count == createdBeforeProtection)
        ConfigurationSimulation.response = .cannotComplete
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 2 && protectedDriver.manager.isSettled }
        let failedCheck = ConfigurationSimulation.transactions.last!
        precondition(failedCheck.time - ConfigurationSimulation.transactions[timeoutIndex].time >= 30)
        precondition(protectedDriver.manager.wedged && DisplaySimulation.creations.count == createdBeforeProtection)
        ConfigurationSimulation.response = .success
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 3 && protectedDriver.manager.isSettled }
        let firstSuccess = ConfigurationSimulation.transactions.last!
        precondition(firstSuccess.time - failedCheck.time >= 60)
        precondition(firstSuccess.origins == [1: .zero])
        precondition(protectedDriver.manager.wedged)

        ConfigurationSimulation.queryFails = true
        protectedDriver.tick()
        protectedDriver.until { protectedDriver.manager.isSettled }
        precondition(ConfigurationSimulation.transactions.count == timeoutIndex + 3 && protectedDriver.manager.wedged)
        ConfigurationSimulation.queryFails = false
        // 暂存原点失败即使服务器可提交事务，也不能被判为健康。
        ConfigurationSimulation.configureError = .failure
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 4 && protectedDriver.manager.isSettled }
        precondition(protectedDriver.manager.wedged)
        ConfigurationSimulation.configureError = .success
        protectedDriver.until { ConfigurationSimulation.transactions.count == timeoutIndex + 5 && protectedDriver.manager.isSettled }
        precondition(protectedDriver.manager.wedged && FileManager.default.fileExists(atPath: protectedMarker.path))
        protectedDriver.until { !protectedDriver.manager.wedged && protectedDriver.manager.current == c && protectedDriver.manager.isSettled }
        precondition(DisplaySimulation.creations.count == createdBeforeProtection + 1)
        precondition(CGDisplayBounds(1).origin == CGPoint(x: -1120, y: 40))
        protectedDriver.disconnect()
        precondition(CGDisplayBounds(1).origin == CGPoint(x: 80, y: 40))
        ConfigurationSimulation.origins[1] = .zero

        // 超时发生在建屏/设主屏阶段时，服务确认恢复前不能释放或创建对象。
        let releasesBefore = DisplaySimulation.releases.count
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        driver.manager.create(a)
        driver.until { driver.manager.wedged && driver.manager.isSettled }
        let createdDuringTimeout = DisplaySimulation.creations.count
        driver.manager.create(b)
        precondition(DisplaySimulation.creations.count == createdDuringTimeout && DisplaySimulation.releases.count == releasesBefore)
        // 物理屏兜底失败会退避，手动恢复可以绕过等待。
        PhysicalDisplays.pending = [1]
        PhysicalDisplays.restoreFails = true
        let restoreCount = PhysicalDisplays.restoreAttempts.count
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.restoreAttempts.count == restoreCount + 1 && driver.manager.isSettled }
        precondition(PhysicalDisplays.pending != nil && DisplaySimulation.releases.count == releasesBefore)
        PhysicalDisplays.restoreFails = false
        driver.manager.restorePhysicalNow()
        driver.until { PhysicalDisplays.pending == nil && driver.manager.isSettled }
        precondition(PhysicalDisplays.restoreAttempts.count == restoreCount + 2)
        ConfigurationSimulation.response = .success
        let healthCount = ConfigurationSimulation.transactions.count
        driver.until { ConfigurationSimulation.transactions.count == healthCount + 1 && driver.manager.isSettled }
        precondition(driver.manager.wedged && DisplaySimulation.releases.count == releasesBefore)
        driver.until { !driver.manager.wedged && driver.manager.current == b && driver.manager.isSettled }
        driver.disconnect()

        // 保护状态可立即结束退出收尾，保留布局记录；已排队的检查不会在退出后继续执行。
        let exitDriver = try recoveryDriver("exit", origin: [120, 60])
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        exitDriver.manager.recoverIfNeeded()
        exitDriver.until { exitDriver.manager.wedged && exitDriver.manager.isSettled }
        let exitTransactions = ConfigurationSimulation.transactions.count
        var exited = false
        exitDriver.manager.remove { exited = true }
        precondition(exited && FileManager.default.fileExists(atPath: exitDriver.directory.appendingPathComponent("session.json").path))
        exitDriver.tick()
        precondition(ConfigurationSimulation.transactions.count == exitTransactions)
        ConfigurationSimulation.response = .success

        // 物理屏恢复阶段的原始超时码也必须进入保护状态，而不是按普通失败无限重试。
        let physicalDriver = try recoveryDriver("physical-timeout", origin: [0, 0])
        PhysicalDisplays.pending = [1]
        PhysicalDisplays.restoreError = CGError(rawValue: 1014)!
        physicalDriver.manager.recoverIfNeeded()
        physicalDriver.until { physicalDriver.manager.wedged && physicalDriver.manager.isSettled }
        precondition(PhysicalDisplays.pending != nil)
        PhysicalDisplays.restoreError = .success
        physicalDriver.manager.restorePhysicalNow()
        physicalDriver.until { PhysicalDisplays.pending == nil && physicalDriver.manager.isSettled }
        physicalDriver.until { !physicalDriver.manager.wedged && physicalDriver.manager.isSettled }
        precondition(!FileManager.default.fileExists(atPath: physicalDriver.directory.appendingPathComponent("session.json").path))

        // 手动恢复成功后，已有的 5 分钟退避计时不能挡住间隔 5 秒的确认检查。
        let timerDriver = try recoveryDriver("timer-priority", origin: [80, 40])
        ConfigurationSimulation.response = CGError(rawValue: 1014)!
        timerDriver.manager.recoverIfNeeded()
        timerDriver.until { timerDriver.manager.wedged && timerDriver.manager.isSettled }
        PhysicalDisplays.pending = [1]
        PhysicalDisplays.restoreFails = true
        let timerRestores = PhysicalDisplays.restoreAttempts.count
        timerDriver.manager.restorePhysicalNow()
        timerDriver.until { PhysicalDisplays.restoreAttempts.count >= timerRestores + 6 && timerDriver.manager.isSettled }
        PhysicalDisplays.restoreFails = false
        ConfigurationSimulation.response = .success
        let timerChecks = ConfigurationSimulation.transactions.count
        timerDriver.manager.restorePhysicalNow()
        timerDriver.until { !timerDriver.manager.wedged && timerDriver.manager.isSettled }
        let confirmationGap = ConfigurationSimulation.transactions[timerChecks + 1].time - ConfigurationSimulation.transactions[timerChecks].time
        precondition(confirmationGap >= 5 && confirmationGap < 10, "Stale backoff timer delayed health confirmation")
        ConfigurationSimulation.origins[1] = .zero

        // 相同布局检查成功不代表真正切屏一定成功；反复失败时最多自动恢复两轮。
        let boundedDriver = try recoveryDriver("bounded-recovery", origin: [80, 40])
        ConfigurationSimulation.layoutChangeResponse = CGError(rawValue: 1014)!
        let boundedStart = ConfigurationSimulation.transactions.count
        boundedDriver.manager.recoverIfNeeded()
        boundedDriver.until { boundedDriver.manager.recoveryNeedsRestart && boundedDriver.manager.isSettled }
        let boundedTransactions = Array(ConfigurationSimulation.transactions.dropFirst(boundedStart))
        precondition(boundedDriver.manager.wedged && boundedTransactions.filter { $0.error.rawValue == 1014 }.count == 3)
        precondition(boundedTransactions.count == 7)
        precondition(FileManager.default.fileExists(atPath: boundedDriver.directory.appendingPathComponent("session.json").path))
        let stoppedTransactions = ConfigurationSimulation.transactions.count
        boundedDriver.manager.remove()
        boundedDriver.tick()
        precondition(ConfigurationSimulation.transactions.count == stoppedTransactions)
        ConfigurationSimulation.layoutChangeResponse = nil
        precondition(Set(DisplaySimulation.creations.map(\.serial)) == Set(VirtualDisplayIdentityPool.serials))
        precondition(Set(DisplaySimulation.creations.map(\.name)) == ["UUyc companion"])
        precondition(DisplaySimulation.releases.count == DisplaySimulation.creations.count)
        print("PASS: display lifecycle, 30 reconnect cycles, redundant layout avoidance, retained recovery records, timeout protection, health-check backoff, two consecutive successes, manual physical recovery and shutdown")
    }
}
