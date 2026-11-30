import ColorSync
import CoreGraphics
import Foundation
import IOKit.graphics

struct HeadlessDisplayIdentity: Codable, Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let uuid: UUID?

    init(vendor: UInt32, model: UInt32, serial: UInt32, uuid: UUID?) {
        self.vendor = vendor
        self.model = model
        self.serial = serial
        self.uuid = uuid
    }

    fileprivate init(reading id: CGDirectDisplayID) {
        let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        self.init(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id),
                  uuid: cf.flatMap { UUID(uuidString: CFUUIDCreateString(nil, $0) as String) })
    }

    init?(_ id: CGDirectDisplayID) {
        self.init(reading: id)
        guard valid else { return nil }
    }

    private var hasSerial: Bool { serial != 0 && serial != .max }
    private var valid: Bool { vendor != 0 && vendor != .max && model != 0 && model != .max && (uuid != nil || hasSerial) }

    func matches(_ other: Self) -> Bool {
        guard valid, other.valid, vendor == other.vendor, model == other.model else { return false }
        if hasSerial && other.hasSerial && serial != other.serial { return false }
        if let uuid, let otherUUID = other.uuid { return uuid == otherUUID }
        return hasSerial && other.hasSerial && serial == other.serial
    }

    fileprivate func agreesWithKnownFields(of other: Self) -> Bool {
        func known(_ value: UInt32) -> Bool { value != 0 && value != .max }
        return (!known(other.vendor) || vendor == other.vendor) && (!known(other.model) || model == other.model)
            && (!hasSerial || !other.hasSerial || serial == other.serial) && (uuid == nil || other.uuid == nil || uuid == other.uuid)
    }
}

struct HeadlessDisplayMode: Codable, Equatable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let ioModeID: Int32
    let interlaced: Bool

    init(_ mode: CGDisplayMode) {
        width = mode.width
        height = mode.height
        pixelWidth = mode.pixelWidth
        pixelHeight = mode.pixelHeight
        refreshRate = mode.refreshRate
        ioModeID = mode.ioDisplayModeID
        interlaced = mode.ioFlags & UInt32(kDisplayModeInterlacedFlag) != 0
    }

    var summary: String {
        let hz = refreshRate > 0 ? " · \(refreshRate.formatted(.number.precision(.fractionLength(0...2)))) Hz" : ""
        let scale = width != pixelWidth || height != pixelHeight ? " HiDPI" : ""
        return "\(width)×\(height)\(scale)\(hz)"
    }

    fileprivate func matches(_ candidate: CGDisplayMode) -> Bool {
        let mode = Self(candidate)
        return width == mode.width && height == mode.height && pixelWidth == mode.pixelWidth && pixelHeight == mode.pixelHeight
            && interlaced == mode.interlaced && (refreshRate == 0 ? mode.refreshRate == 0 : mode.refreshRate > 0 && abs(refreshRate - mode.refreshRate) < 0.01)
    }

    fileprivate func availableMode(on id: CGDirectDisplayID) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let all = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return nil }
        let candidates = all.filter { $0.isUsableForDesktopGUI() && matches($0) }
        if let exact = candidates.first(where: { $0.ioDisplayModeID == ioModeID }) { return exact }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

struct HeadlessProfile: Codable, Equatable {
    let identity: HeadlessDisplayIdentity
    let label: String
    let mode: HeadlessDisplayMode
}

enum HeadlessOutputState: Equatable {
    case unavailable, needsBuiltinOff, ready
    case needsMode(external: CGDirectDisplayID, main: CGDirectDisplayID, online: Set<CGDirectDisplayID>, mode: HeadlessDisplayMode)
    case needsMirrorFollowerOff(external: CGDirectDisplayID, builtin: CGDirectDisplayID, mode: HeadlessDisplayMode)
}

enum HeadlessHardware {
    // 单台 MacBook 的内屏。账本按硬件身份解析当前 ID，跨进程只通过这把锁改写。
    private static let recordURL = ConfigStore.dir.appendingPathComponent("headless-builtin.json")
    static var ownsBuiltin: Bool { FileManager.default.fileExists(atPath: recordURL.path) }

    private static func preferred(_ candidates: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        let main = CGMainDisplayID()
        if candidates.contains(main) { return main }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func captureTarget() -> CGDirectDisplayID? {
        guard let online = localDesktop() else { return nil }
        return preferred(online.filter { PhysicalDisplays.isExternalWiredDisplay($0) }.sorted())
    }

    private static func mirrorFollower(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay || (CGDisplayIsInHWMirrorSet(id) == 1 && CGDisplayPrimaryDisplay(id) != id)
    }

    static var captureBlockedByMirroring: Bool { captureTarget().map(mirrorFollower) ?? false }

    static func capture() -> HeadlessProfile? {
        guard let id = captureTarget(), PhysicalDisplays.canPresent(id), let identity = HeadlessDisplayIdentity(id),
              let mode: CGDisplayMode = CGDisplayCopyDisplayMode(id), mode.width > 1, mode.height > 1, mode.isUsableForDesktopGUI() else { return nil }
        let info = PhysicalDisplays.displayInfo(id)
        let names = info?["DisplayProductName"] as? [String: String]
        let language = Bundle.preferredLocalizations(from: names.map { Array($0.keys) } ?? []).first
        let label = (info?["DisplayProductName"] as? String) ?? language.flatMap { names?[$0] } ?? "有线外接屏"
        return HeadlessProfile(identity: identity, label: label, mode: HeadlessDisplayMode(mode))
    }

    static func sameDisplay(_ a: HeadlessProfile, _ b: HeadlessProfile) -> Bool { a.identity.matches(b.identity) }

    private static func resolveID(_ identity: HeadlessDisplayIdentity, in candidates: Set<CGDirectDisplayID>) -> CGDirectDisplayID? {
        let matches = candidates.filter { id in HeadlessDisplayIdentity(id).map { identity.matches($0) } == true }
        return matches.count == 1 ? matches.first : nil
    }

    private static func externalID(_ profile: HeadlessProfile, online: Set<CGDirectDisplayID>) -> CGDirectDisplayID? {
        resolveID(profile.identity, in: online.filter { PhysicalDisplays.isExternalWiredDisplay($0) })
    }

    private static func localDesktop() -> Set<CGDirectDisplayID>? {
        guard let ids = PhysicalDisplays.onlineDisplayIDs(), !ids.contains(where: VirtualDisplayIdentityPool.isCompanionDisplay) else { return nil }
        return ids
    }

    static func resolve(_ profiles: [HeadlessProfile]) -> HeadlessProfile? {
        guard let online = PhysicalDisplays.onlineDisplayIDs() else { return nil }
        let wired = online.filter { PhysicalDisplays.isExternalWiredDisplay($0) }
        let matches = profiles.compactMap { profile in resolveID(profile.identity, in: wired).map { ($0, profile) } }
        guard let id = preferred(matches.map(\.0)) else { return nil }
        let selected = matches.filter { $0.0 == id }
        return selected.count == 1 ? selected[0].1 : nil
    }

    static func isMirrorFollower(_ profile: HeadlessProfile) -> Bool {
        guard let online = PhysicalDisplays.onlineDisplayIDs(), let id = externalID(profile, online: online) else { return false }
        return mirrorFollower(id)
    }

    private static func builtins(in ids: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID>? {
        // 查询失败返回 -1。不能把未知成员当成“内屏已离线”。
        var result = Set<CGDirectDisplayID>()
        for id in ids {
            switch CGDisplayIsBuiltin(id) {
            case 0: continue
            case 1: result.insert(id)
            default: return nil
            }
        }
        return result
    }

    private static func prepared(_ profile: HeadlessProfile, id: CGDirectDisplayID) -> Bool {
        CGMainDisplayID() == id && CGDisplayCopyDisplayMode(id).map(profile.mode.matches) == true
    }

    private static func canChangeMode(on id: CGDirectDisplayID, online: Set<CGDirectDisplayID>) -> Bool {
        switch CGDisplayIsInMirrorSet(id) {
        case 0: return true
        case 1:
            // 镜像状态下只允许确认是桌面主屏的外屏带唯一内屏从屏。
            guard CGMainDisplayID() == id, !mirrorFollower(id) else { return false }
            let others = online.subtracting([id]).filter { CGDisplayIsInMirrorSet($0) != 0 }
            guard others.count == 1, let follower = others.first, CGDisplayIsInMirrorSet(follower) == 1,
                  CGDisplayIsBuiltin(follower) == 1 else { return false }
            return CGDisplayMirrorsDisplay(follower) == id || (CGDisplayIsInHWMirrorSet(follower) == 1 && CGDisplayPrimaryDisplay(follower) == id)
        default: return false
        }
    }

    private static func canDisable(_ builtin: CGDirectDisplayID, keeping id: CGDirectDisplayID, online: Set<CGDirectDisplayID>) -> Bool {
        switch CGDisplayIsInMirrorSet(builtin) {
        case 0: return true
        case 1: return CGDisplayIsInMirrorSet(id) == 1 && canChangeMode(on: id, online: online)
        default: return false
        }
    }

    static func state(_ profile: HeadlessProfile) -> HeadlessOutputState {
        guard let online = localDesktop(), let id = externalID(profile, online: online) else { return .unavailable }
        return state(profile, id: id, online: online)
    }

    private static func state(_ profile: HeadlessProfile, id: CGDirectDisplayID, online: Set<CGDirectDisplayID>) -> HeadlessOutputState {
        guard PhysicalDisplays.canPresent(id), let inner = builtins(in: online),
              let mode: CGDisplayMode = CGDisplayCopyDisplayMode(id) else { return .unavailable }
        // 内屏退出镜像时 WindowServer 会重新选模。外屏已在独立提供桌面，等它单屏后再校正模式。
        if let builtin = inner.first, online == [id, builtin], CGDisplayIsInMirrorSet(builtin) == 1,
           canDisable(builtin, keeping: id, online: online) {
            guard mode.width > 1, mode.height > 1, mode.isUsableForDesktopGUI(),
                  profile.mode.matches(mode) || profile.mode.availableMode(on: id) != nil else { return .unavailable }
            return .needsMirrorFollowerOff(external: id, builtin: builtin, mode: HeadlessDisplayMode(mode))
        }
        let main = CGMainDisplayID()
        if !profile.mode.matches(mode) || main != id {
            guard profile.mode.matches(mode) || canChangeMode(on: id, online: online) else { return .unavailable }
            return .needsMode(external: id, main: main, online: online, mode: HeadlessDisplayMode(mode))
        }
        if inner.isEmpty { return .ready }
        guard inner.count == 1, let builtin = inner.first, canDisable(builtin, keeping: id, online: online) else { return .unavailable }
        return .needsBuiltinOff
    }

    /// 单一事务中选定已记录的模式并整体平移独立桌面。中途失败会取消整笔配置。
    static func prepare(_ profile: HeadlessProfile, after expected: HeadlessOutputState) -> Bool {
        guard case .needsMode = expected, let online = localDesktop(), let id = externalID(profile, online: online),
              PhysicalDisplays.canPresent(id) else { return false }
        if prepared(profile, id: id) { return true }
        return applyDisplayConfig { cfg in
            guard localDesktop() == online, externalID(profile, online: online) == id,
                  state(profile, id: id, online: online) == expected,
                  let current: CGDisplayMode = CGDisplayCopyDisplayMode(id) else { return .failure }
            if !profile.mode.matches(current) {
                guard canChangeMode(on: id, online: online), let target = profile.mode.availableMode(on: id) else { return .failure }
                let error = CGConfigureDisplayWithDisplayMode(cfg, id, target, nil)
                guard error == .success else { return error }
            }
            if CGMainDisplayID() != id {
                let origin = CGDisplayBounds(id).origin
                guard origin != .zero else { return .failure }
                for screen in [id] + online.subtracting([id]).sorted() where !mirrorFollower(screen) {
                    let old = CGDisplayBounds(screen).origin
                    guard let x = Int32(exactly: old.x - origin.x), let y = Int32(exactly: old.y - origin.y) else { return .failure }
                    let error = CGConfigureDisplayOrigin(cfg, screen, x, y)
                    guard error == .success else { return error }
                }
            }
            return .success
        } == .success
    }

    private struct BuiltinRecord: Codable {
        let identity: HeadlessDisplayIdentity
        let id: CGDirectDisplayID
        let location: String

        static func location(of id: CGDirectDisplayID) -> String? {
            guard let info = PhysicalDisplays.displayInfo(id), let path = info["IODisplayLocation"] as? String,
                  path.hasPrefix("IOService:/"), (info["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue == false,
                  (info["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue == false else { return nil }
            return path
        }

        func resolve() -> CGDirectDisplayID? {
            guard let registered = PhysicalDisplays.registeredDisplayIDs() else { return nil }
            if let match = resolveID(identity, in: registered), CGDisplayIsBuiltin(match) == 1 { return match }
            // 软停用时 Quartz 可能丢失内屏标志甚至全部身份。只在当初的内屏端口重新启用同一注册 ID。
            guard registered.contains(id), CGDisplayIsOnline(id) == 0, Self.location(of: id) == location,
                  identity.agreesWithKnownFields(of: HeadlessDisplayIdentity(reading: id)) else { return nil }
            return id
        }
    }

    private static func readOwner() throws -> BuiltinRecord? {
        do { return try JSONDecoder().decode(BuiltinRecord.self, from: Data(contentsOf: recordURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func disableBuiltin(_ profile: HeadlessProfile, after expected: HeadlessOutputState) -> Bool {
        guard PhysicalDisplays.available else { return false }
        switch expected {
        case .needsBuiltinOff, .needsMirrorFollowerOff: break
        default: return false
        }
        return PhysicalDisplays.withRecordLock(at: recordURL) {
            guard let online = localDesktop(), let id = externalID(profile, online: online),
                  state(profile, id: id, online: online) == expected, let inner = builtins(in: online),
                  inner.count == 1, let builtin = inner.first, let identity = HeadlessDisplayIdentity(builtin),
                  canDisable(builtin, keeping: id, online: online),
                  let location = BuiltinRecord.location(of: builtin), PhysicalDisplays.registeredDisplayIDs()?.contains(builtin) == true else { return .failure }
            do {
                if let owner = try readOwner() {
                    guard identity.matches(owner.identity) else { return .failure }
                }
                try JSONEncoder().encode(BuiltinRecord(identity: identity, id: builtin, location: location)).write(to: recordURL, options: .atomic)
            } catch { return .failure }
            return applyDisplayConfig { cfg in
                guard localDesktop() == online, externalID(profile, online: online) == id,
                      state(profile, id: id, online: online) == expected, builtins(in: online) == [builtin],
                      HeadlessDisplayIdentity(builtin).map(identity.matches) == true else { return .failure }
                return PhysicalDisplays.configureEnabled(cfg, builtin, false)
            }
        } == .success
    }

    /// 启用请求后保留账本，下一轮独立读回内屏的真实输出（含镜像源）才交还所有权。
    static func restoreBuiltin() -> Bool { restoreBuiltin(waitForLock: true) }

    static func restoreBuiltin(waitForLock: Bool) -> Bool {
        PhysicalDisplays.withRecordLock(at: recordURL, wait: waitForLock) {
            do {
                guard let owner = try readOwner() else { return .success }
                guard let id = owner.resolve() else { return .failure }
                if PhysicalDisplays.hasOutput(id), CGDisplayIsBuiltin(id) == 1, HeadlessDisplayIdentity(id).map(owner.identity.matches) == true {
                    try FileManager.default.removeItem(at: recordURL)
                    return .success
                }
                return applyDisplayConfig { cfg in
                    guard owner.resolve() == id else { return .failure }
                    return PhysicalDisplays.configureEnabled(cfg, id, true)
                }
            } catch { return .failure }
        } == .success
    }
}
