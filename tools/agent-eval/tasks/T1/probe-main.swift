// T1 隐藏探针：与被测 UUConnectionState.swift 一起编译。每个场景输出 PROBE <名称> PASS|FAIL。
import Foundation

typealias Ev = UUConnectionState.Event
let t0 = Date(timeIntervalSince1970: 100)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
var results: [(String, Bool)] = []

/// 步骤：(覆盖窗口, 控制端列表, 时间, 期望事件)
func scenario(_ name: String, _ steps: [(Bool, [String]?, Double, Ev?)]) {
    var s = UUConnectionState()
    var ok = true
    for (i, step) in steps.enumerated() {
        let got = s.update(overlay: step.0, controllers: step.1, now: at(step.2))
        if got != step.3 {
            ok = false
            print("  \(name) step \(i): expected \(String(describing: step.3)) got \(String(describing: got))")
            break
        }
    }
    results.append((name, ok))
}

scenario("regression-existing-flow", [
    (false, [], 0, nil), (false, ["OPPO Find N2"], 0, .connected), (false, ["OPPO Find N2"], 1, nil),
    (false, [], 2, nil), (false, [], 2.6, .disconnected), (true, nil, 3, .connected),
    (true, ["iPhone 17"], 3.5, .controllerChanged),
    (true, ["OPPO Find N2"], 4, nil), (true, ["OPPO Find N2"], 4.5, .controllerChanged),
    (false, nil, 5, nil), (false, nil, 6.6, .disconnected), (false, nil, 8, nil)])
scenario("regression-overlay-only-and-idle", [
    (false, nil, 0, nil), (true, nil, 0, .connected), (false, nil, 1.5, nil), (false, nil, 1.51, .disconnected),
    (false, ["OPPO Find N2"], 2, .connected), (false, [], 3.6, .disconnected), (false, [], 10, nil),
    (true, [], 11, .connected)])
scenario("flicker-back-to-original-is-silent", [
    (true, ["A"], 0, .connected), (true, ["B"], 1, nil), (true, ["A"], 1.5, nil),
    (true, ["B"], 2.0, nil), (true, ["B"], 2.4, nil), (true, ["B"], 2.5, .controllerChanged)])
scenario("blank-names-neither-confirm-nor-interrupt", [
    (true, ["A"], 0, .connected), (true, ["B"], 1.0, nil), (true, ["  "], 1.1, nil), (true, [""], 1.2, nil),
    (true, ["\t"], 1.3, nil), (true, ["B"], 1.5, .controllerChanged)])
scenario("missing-table-does-not-interrupt", [
    (true, ["A"], 0, .connected), (true, ["B"], 1.0, nil), (true, nil, 1.2, nil), (true, [], 1.3, nil),
    (true, ["B"], 1.5, .controllerChanged)])
scenario("boundary-is-inclusive", [
    (true, ["A"], 0, .connected), (true, ["B"], 1.0, nil), (true, ["B"], 1.499, nil), (true, ["B"], 1.5, .controllerChanged)])
scenario("pending-cleared-by-disconnect", [
    (false, ["A"], 0, .connected), (false, ["B"], 1.0, nil), (false, [], 1.5, nil), (false, [], 2.6, .disconnected),
    (false, ["B"], 3.0, .connected), (false, ["B"], 3.6, nil)])
scenario("blank-only-table-is-not-a-connection", [
    (false, ["   "], 0, nil), (false, [""], 1, nil), (true, ["  "], 2, .connected), (true, ["iPad"], 2.1, .controllerChanged),
    (true, ["iPad"], 2.2, nil)])
scenario("blank-reads-do-not-keep-overlayless-session-alive", [
    (false, ["A"], 0, .connected), (false, [" "], 1.0, nil), (false, [" "], 1.6, .disconnected)])
scenario("fast-polling-anchors-to-first-read", [
    (true, ["A"], 0, .connected), (true, ["B"], 1.0, nil), (true, ["B"], 1.25, nil), (true, ["B"], 1.5, .controllerChanged),
    (true, ["A"], 2.0, nil), (true, ["A"], 2.5, .controllerChanged)])
scenario("third-name-restarts-confirmation", [
    (true, ["A"], 0, .connected), (true, ["B"], 1.0, nil), (true, ["C"], 1.3, nil), (true, ["B"], 1.6, nil),
    (true, ["B"], 2.0, nil), (true, ["B"], 2.1, .controllerChanged)])

// 压力：与参考模型逐步比对随机序列（固定种子，可复现）。
struct Reference {
    var connected = false, lastSeen = Date.distantPast
    var controller: String?, pending: String?, pendingSince = Date.distantPast
    mutating func update(overlay: Bool, controllers: [String]?, now: Date) -> Ev? {
        var name = controllers?.first
        if let n = name, n.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { name = nil }
        if overlay || name != nil {
            lastSeen = now
            if !connected { connected = true; controller = name; pending = nil; return .connected }
            guard let name else { return nil }
            guard let current = controller else { controller = name; pending = nil; return .controllerChanged }
            if name == current { pending = nil; return nil }
            if name == pending {
                if now.timeIntervalSince(pendingSince) >= 0.5 { controller = name; pending = nil; return .controllerChanged }
                return nil
            }
            pending = name; pendingSince = now
            return nil
        } else if connected, now.timeIntervalSince(lastSeen) > 1.5 {
            connected = false; controller = nil; pending = nil
            return .disconnected
        }
        return nil
    }
}
var seed: UInt64 = 0x9E3779B97F4A7C15
func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
let names: [[String]?] = [nil, [], ["A"], ["B"], ["C"], [""], ["  "], ["A"], ["B"]]
let gaps = [0.1, 0.2, 0.25, 0.5, 0.5, 0.7, 1.0, 1.6]
var fuzzOK = true
for round in 0..<200 where fuzzOK {
    var subject = UUConnectionState(), reference = Reference()
    var clock = 0.0
    for step in 0..<200 {
        clock += gaps[next(gaps.count)]
        let overlay = next(3) == 0
        let controllers = names[next(names.count)]
        let expected = reference.update(overlay: overlay, controllers: controllers, now: at(clock))
        let got = subject.update(overlay: overlay, controllers: controllers, now: at(clock))
        if got != expected {
            print("  fuzz round \(round) step \(step): overlay=\(overlay) controllers=\(String(describing: controllers)) t=\(clock) expected \(String(describing: expected)) got \(String(describing: got))")
            fuzzOK = false
            break
        }
    }
}
results.append(("stress-fuzz-200x200-vs-reference", fuzzOK))
for (name, ok) in results { print("PROBE \(name) \(ok ? "PASS" : "FAIL")") }
