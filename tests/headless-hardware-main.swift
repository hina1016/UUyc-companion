import CoreGraphics
import Foundation

// 独立编译替换显示事务与读取函数；整组测试只写临时目录。
struct CGDisplayMode {
    let width: Int, height: Int, pixelWidth: Int, pixelHeight: Int
    let refreshRate: Double, ioDisplayModeID: Int32
    var ioFlags: UInt32 = 0
    func isUsableForDesktopGUI() -> Bool { true }
}

enum ConfigStore { static let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
private enum Fixture {
    static let previous = CGDisplayMode(width: 2200, height: 1400, pixelWidth: 4400, pixelHeight: 2800, refreshRate: 95, ioDisplayModeID: 11)
    static let fallback = CGDisplayMode(width: 1400, height: 900, pixelWidth: 2800, pixelHeight: 1800, refreshRate: 60, ioDisplayModeID: 12)
    static var current = previous
    static var available = [previous, fallback]
    static var online: Set<UInt32> = [7, 13]
    static var registered: Set<UInt32> = [7, 13]
    static var uuids = [UInt32(7): UUID(), 13: UUID(), 15: UUID()]
    static var vendor: [UInt32: UInt32] = [7: 100, 13: 200, 15: 200]
    static var location = [UInt32(7): "IOService:/platform/panel", 13: "IOService:/port-A", 15: "IOService:/port-B"]
    static var mirror: [UInt32: UInt32] = [7: 13]
    static var output: Set<UInt32> = [7, 13]
    static var main: UInt32 = 13
    static var onBegin: (() -> Void)?
    static var switched: [Int32] = []
    static var enabled: [Bool] = []
    static var lockWait = true
    static var lockBusy = false
}

enum VirtualDisplayIdentityPool { static func isCompanionDisplay(_ id: UInt32) -> Bool { id == 555 } }
enum PhysicalDisplays {
    static var available: Bool { true }
    static func onlineDisplayIDs() -> Set<UInt32>? { Fixture.online }
    static func registeredDisplayIDs() -> Set<UInt32>? { Fixture.registered }
    static func isExternalWiredDisplay(_ id: UInt32) -> Bool { id == 13 || id == 15 }
    static func canPresent(_ id: UInt32) -> Bool { Fixture.online.contains(id) && Fixture.output.contains(id) && Fixture.mirror[id] == nil }
    static func displayInfo(_ id: UInt32) -> [String: Any]? {
        guard let path = Fixture.location[id] else { return nil }
        return ["IODisplayLocation": path, "kCGDisplayIsVirtualDevice": false, "kCGDisplayIsAirPlay": false, "DisplayProductName": "Panel"]
    }
    static func withRecordLock(at url: URL, wait: Bool = true, _ body: () -> CGError) -> CGError {
        Fixture.lockWait = wait
        return Fixture.lockBusy ? .failure : body()
    }
    static func configureEnabled(_ config: CGDisplayConfigRef?, _ id: UInt32, _ enabled: Bool) -> CGError {
        precondition(id == 7 && HeadlessHardware.ownsBuiltin)
        Fixture.enabled.append(enabled)
        return .success
    }
    static func hasOutput(_ id: UInt32) -> Bool { Fixture.output.contains(id) }
}
func CGMainDisplayID() -> UInt32 { Fixture.main }
func CGDisplayCreateUUIDFromDisplayID(_ id: UInt32) -> Unmanaged<CFUUID>? {
    guard let uuid = Fixture.uuids[id] else { return nil }; return .passRetained(CFUUIDCreateFromString(nil, uuid.uuidString as CFString))
}
func CGDisplayVendorNumber(_ id: UInt32) -> UInt32 { Fixture.vendor[id] ?? 0 }
func CGDisplayModelNumber(_ id: UInt32) -> UInt32 { Fixture.vendor[id] == nil ? 0 : 1000 }
func CGDisplaySerialNumber(_ id: UInt32) -> UInt32 { 0 }
func CGDisplayIsBuiltin(_ id: UInt32) -> boolean_t { id == 7 && Fixture.online.contains(id) ? 1 : 0 }
func CGDisplayIsOnline(_ id: UInt32) -> boolean_t { Fixture.online.contains(id) ? 1 : 0 }
func CGDisplayMirrorsDisplay(_ id: UInt32) -> UInt32 { Fixture.mirror[id] ?? 0 }
func CGDisplayIsInHWMirrorSet(_ id: UInt32) -> boolean_t { 0 }
func CGDisplayIsInMirrorSet(_ id: UInt32) -> boolean_t { Fixture.mirror[id] != nil || Fixture.mirror.values.contains(id) ? 1 : 0 }
func CGDisplayPrimaryDisplay(_ id: UInt32) -> UInt32 { Fixture.mirror[id] ?? id }
func CGDisplayCopyDisplayMode(_ id: UInt32) -> CGDisplayMode? { Fixture.current }
func CGDisplayCopyAllDisplayModes(_ id: UInt32, _ options: CFDictionary?) -> CFArray? { Fixture.available as CFArray }
func CGConfigureDisplayWithDisplayMode(_ cfg: CGDisplayConfigRef?, _ id: UInt32, _ mode: CGDisplayMode, _ options: CFDictionary?) -> CGError {
    precondition(id == 13); Fixture.switched.append(mode.ioDisplayModeID); Fixture.current = mode; return .success
}
func CGDisplayBounds(_ id: UInt32) -> CGRect { CGRect(x: id == Fixture.main ? 0 : 1800, y: 0, width: 1800, height: 900) }
func CGConfigureDisplayOrigin(_ cfg: CGDisplayConfigRef?, _ id: UInt32, _ x: Int32, _ y: Int32) -> CGError { .success }
func applyDisplayConfig(_ body: (CGDisplayConfigRef?) -> CGError) -> CGError { Fixture.onBegin?(); return body(nil) }

@main struct HeadlessHardwareTests {
    static func main() throws {
        try FileManager.default.createDirectory(at: ConfigStore.dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ConfigStore.dir) }
        let profile = HeadlessHardware.capture()!
        let originalUUID = Fixture.uuids[7]!
        Fixture.online = [7, 15]; Fixture.output.insert(15); Fixture.main = 15; Fixture.mirror = [:]
        let sameModel = HeadlessHardware.capture()!
        precondition(!HeadlessHardware.sameDisplay(profile, sameModel) && HeadlessHardware.resolve([profile]) == nil)
        Fixture.online = [7, 13, 15]; Fixture.main = 7
        precondition(HeadlessHardware.resolve([profile, sameModel]) == nil)
        Fixture.online = [7, 13]; Fixture.main = 13; Fixture.current = Fixture.fallback; Fixture.mirror = [7: 13]
        let mirrorState = HeadlessHardware.state(profile)
        precondition(mirrorState == .needsMirrorFollowerOff(external: 13, builtin: 7, mode: HeadlessDisplayMode(Fixture.fallback)))
        Fixture.available = [Fixture.fallback]
        precondition(HeadlessHardware.state(profile) == .unavailable && !HeadlessHardware.disableBuiltin(profile, after: mirrorState))
        Fixture.available = [Fixture.previous, Fixture.fallback]
        Fixture.online.insert(15); Fixture.mirror[15] = 13
        precondition(HeadlessHardware.state(profile) == .unavailable && Fixture.switched.isEmpty)
        Fixture.online.remove(15); Fixture.mirror[15] = nil
        Fixture.onBegin = { Fixture.online.insert(555) }
        precondition(!HeadlessHardware.disableBuiltin(profile, after: mirrorState) && HeadlessHardware.state(profile) == .unavailable)
        Fixture.online.remove(555); Fixture.onBegin = nil
        Fixture.onBegin = { Fixture.current = Fixture.previous }
        precondition(!HeadlessHardware.disableBuiltin(profile, after: mirrorState) && Fixture.enabled.isEmpty)
        Fixture.current = Fixture.fallback
        Fixture.onBegin = { Fixture.output.remove(13) }
        precondition(!HeadlessHardware.disableBuiltin(profile, after: mirrorState) && Fixture.enabled.isEmpty)
        Fixture.output.insert(13); Fixture.onBegin = nil
        Fixture.mirror = [:]
        let extended = HeadlessHardware.state(profile)
        guard case .needsMode = extended else { preconditionFailure("扩展桌面应先恢复模式") }
        precondition(!HeadlessHardware.disableBuiltin(profile, after: mirrorState))
        Fixture.mirror = [7: 13]
        precondition(!HeadlessHardware.prepare(profile, after: extended) && Fixture.switched.isEmpty)
        precondition(HeadlessHardware.disableBuiltin(profile, after: mirrorState) && Fixture.enabled == [false])
        Fixture.online.remove(7); Fixture.output.remove(7); Fixture.mirror = [:]; Fixture.uuids.removeValue(forKey: 7); Fixture.vendor.removeValue(forKey: 7)
        let standalone = HeadlessHardware.state(profile)
        guard case .needsMode = standalone else { preconditionFailure("退出镜像后还需补保存的模式") }
        precondition(HeadlessHardware.prepare(profile, after: standalone) && Fixture.switched == [11])
        precondition(HeadlessHardware.state(profile) == .ready)
        Fixture.lockBusy = true
        precondition(!HeadlessHardware.restoreBuiltin(waitForLock: false) && !Fixture.lockWait && HeadlessHardware.ownsBuiltin)
        Fixture.lockBusy = false; Fixture.location[7] = "IOService:/unrelated"
        precondition(!HeadlessHardware.restoreBuiltin() && HeadlessHardware.ownsBuiltin && Fixture.enabled == [false])
        Fixture.location[7] = "IOService:/platform/panel"; Fixture.vendor[7] = 200
        precondition(!HeadlessHardware.restoreBuiltin() && Fixture.enabled == [false])
        Fixture.vendor[7] = nil; Fixture.registered.remove(7)
        precondition(!HeadlessHardware.restoreBuiltin() && HeadlessHardware.ownsBuiltin)
        Fixture.registered.insert(7)
        precondition(HeadlessHardware.restoreBuiltin() && Fixture.enabled == [false, true] && HeadlessHardware.ownsBuiltin)
        Fixture.online.insert(7); Fixture.output.insert(7)
        precondition(!HeadlessHardware.restoreBuiltin() && HeadlessHardware.ownsBuiltin, "在线但身份不明时保留账本")
        Fixture.vendor[7] = 100; Fixture.uuids[7] = originalUUID
        precondition(HeadlessHardware.restoreBuiltin() && !HeadlessHardware.ownsBuiltin && Fixture.enabled == [false, true])
        print("PASS: saved display identity and mode, mirror-source preparation, topology races, nonblocking recovery and verified builtin ownership")
    }
}
