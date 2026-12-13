import notify
import Foundation
import IOKit
import IOKit.ps
import Darwin

enum ProfileControl {
    static let settings = "local.omen.Mux" as CFString
    static let key = "LastConfirmedPerformanceProfile" as CFString
    static let targets = ["performance", "balanced", "economy"]
    static let sysctlKey = "debug.omen_hwp.autonomous"

    static func savedTarget() -> String? {
        CFPreferencesAppSynchronize(settings)
        guard let value = CFPreferencesCopyAppValue(key, settings) as? String else { return nil }
        if value == "cool" { return "economy" }
        guard targets.contains(value) else { return nil }
        return value
    }

    static let changeEvent = "local.omen.Mux.profile.\(getuid())"
    static func save(_ target: String) -> Bool {
        CFPreferencesSetAppValue(key, target as CFString, settings)
        guard CFPreferencesAppSynchronize(settings) else { return false }
        notify_post(changeEvent)
        return true
    }

    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OMEN MUX", isDirectory: true)
    private static let stamp = directory.appendingPathComponent("performance-last-success")
    private static let boot: String? = {
        var uuid = [CChar](repeating: 0, count: 64)
        var count = uuid.count
        guard sysctlbyname("kern.bootsessionuuid", &uuid, &count, nil, 0) == 0,
              count > 1, count <= uuid.count, uuid[count - 1] == 0 else { return nil }
        return UUID(uuidString: String(cString: uuid))?.uuidString
    }()

    // Only consult this hint after all power, temperature and profile checks.
    // Never replay a previous boot's timestamp or an unconfirmed request.
    static func recordAccepted(_ target: String) {
        guard target == "performance", let boot else {
            try? FileManager.default.removeItem(at: stamp)
            return
        }
        let record = boot + " " + String(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
        try? Data(record.utf8).write(to: stamp, options: .atomic)
    }

    static func recentRequestAge() -> Duration? {
        guard let boot else { return nil }
        let fd = open(stamp.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 96)
        let count = read(fd, &bytes, bytes.count)
        guard count > 0, count < bytes.count else { return nil }
        return requestAge(String(decoding: bytes.prefix(count), as: UTF8.self),
                          boot: boot, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
    }

    static func requestAge(_ record: String, boot: String, now: UInt64) -> Duration? {
        let fields = record.split(separator: " ")
        guard fields.count == 2, fields[0] == boot, let tick = UInt64(fields[1]),
              tick <= now, now - tick < 90_000_000_000 else { return nil }
        return .nanoseconds(Int64(now - tick))
    }

    static func locked<T>(wait: Bool = true, _ body: () -> T) -> T? {
        let dir = directory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { return nil }
        let fd = open(dir.appendingPathComponent("profile.lock").path, O_CREAT | (wait ? 0 : O_NONBLOCK) | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return body()
    }

    static func autonomous() -> Bool? {
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        return sysctlbyname(sysctlKey, &value, &size, nil, 0) == 0 && size == MemoryLayout<Int32>.size ? value != 0 : nil
    }

    static func onACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return (IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?) == kIOPMACPowerKey
    }

    struct State {
        let profile: UInt8?
        let gaming: Bool
        let writable: Bool
        let temperature: UInt8?
        let autonomous: Bool?

        func matches(_ target: String) -> Bool {
            guard let expected = ProfileControl.targets.firstIndex(of: target) else { return false }
            return profile.map(Int.init) == expected && autonomous == (target == "performance")
        }
    }

    static func state(_ snapshot: MuxSnapshot? = MuxSnapshot.read()) -> State? {
        guard let snapshot, snapshot.live, snapshot.profile != nil else { return nil }
        return State(profile: snapshot.profile, gaming: snapshot.accepted != nil,
                     writable: snapshot.enabled("OmenPerformanceControlEnabled"),
                     temperature: snapshot.temperature, autonomous: autonomous())
    }

    static func run(_ path: String, _ arguments: [String]) -> (success: Bool, output: String) {
        runMuxCommand(URL(fileURLWithPath: path), arguments)
    }

    private static let ownedKey = "BatterySaverEnabledByMux" as CFString
    static var ownsSaver: Bool { CFPreferencesCopyAppValue(ownedKey, settings) as? Bool == true }
    static func batteryValue(_ key: String) -> Int? {
        let result = run("/usr/bin/pmset", ["-g","custom"])
        guard result.success else { return nil }
        var battery = false
        for line in result.output.split(separator: "\n") {
            if line.hasSuffix(":") { battery = line == "Battery Power:" }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if battery && fields.count == 2 && fields[0] == Substring(key) {
                return Int(fields[1])
            }
        }
        return nil
    }
    private static let displayKey = "BatteryDisplaySleepByMux" as CFString
    static var ownsDisplay: Bool { CFPreferencesCopyAppValue(displayKey,settings) as? Bool == true }
    static func displaySaver(_ enable: Bool) -> Bool {
        if !enable && !ownsDisplay { return true }
        guard let current = batteryValue("displaysleep") else { return false }
        // Only override "never". Preserve any other user-selected timer.
        if enable && current != 0 { return true }
        if enable {
            CFPreferencesSetAppValue(displayKey,kCFBooleanTrue,settings)
            guard CFPreferencesAppSynchronize(settings) else { return false }
        }
        if enable || current == 15 {
            let desired = enable ? 15 : 0
            guard run("/usr/bin/sudo",["-n","--","/usr/bin/pmset","-b","displaysleep",String(desired)]).success,
                  batteryValue("displaysleep") == desired else { return false }
        }
        if !enable {
            CFPreferencesSetAppValue(displayKey,nil,settings)
            return CFPreferencesAppSynchronize(settings)
        }
        return true
    }
    static func saver(_ enable: Bool) -> Bool {
        let low = ownsSaver, display = ownsDisplay
        if lowPower(enable) && displaySaver(enable) { return true }
        if display != ownsDisplay { _ = displaySaver(display) }
        if low != ownsSaver { _ = lowPower(low) }
        return false
    }
    static func lowPower(_ enable: Bool) -> Bool {
        if !enable && !ownsSaver { return true }
        guard let raw = batteryValue("lowpowermode"), raw == 0 || raw == 1 else { return false }
        let before = raw == 1
        if enable && before { return true }
        if enable {
            CFPreferencesSetAppValue(ownedKey, kCFBooleanTrue, settings)
            guard CFPreferencesAppSynchronize(settings) else { return false }
        }
        if before != enable {
            guard run("/usr/bin/sudo", ["-n","--","/usr/bin/pmset","-b","lowpowermode",enable ? "1":"0"]).success,
                  batteryValue("lowpowermode") == (enable ? 1 : 0) else { return false }
        }
        if !enable {
            CFPreferencesSetAppValue(ownedKey,nil,settings)
            return CFPreferencesAppSynchronize(settings)
        }
        return true
    }

    static func apply(_ target: String, cli: String) -> (success: Bool, output: String) {
        guard targets.contains(target), let current = state(), current.writable,
              let previous = current.autonomous else { return (false, "选频或固件控制尚未就绪。") }
        if target == "economy" && MuxSnapshot.read()?.allowsEconomy != true {
            return (false,"省电仅支持核显或混合模式。")
        }
        let enabled = target == "performance"
        func changePolicy(_ value: Bool) -> (success: Bool, output: String) {
            run("/usr/bin/sudo", ["-n", "--", "/usr/sbin/sysctl", "-w", "\(sysctlKey)=\(value ? 1 : 0)"])
        }
        if previous != enabled {
            let result = changePolicy(enabled)
            guard result.success else { return result }
        }
        let wasOwned = ownsSaver, hadDisplay = ownsDisplay
        let economy = target == "economy"
        let ready = saver(economy)
        let result: (success: Bool, output: String) = ready ? run(cli, ["firmware-profile", target]) : (false,"电池低电量模式切换失败。")
        if result.success, state()?.matches(target) == true {
            return economy ? (true, "省电模式已启用，电池供电时使用低电量模式。") : result
        }
        if ownsSaver != wasOwned { _ = lowPower(wasOwned) }
        if ownsDisplay != hadDisplay { _ = displaySaver(hadDisplay) }
        if let old = current.profile, old < 3, state()?.profile != old {
            _ = run(cli, ["firmware-profile", targets[Int(old)]])
        }
        if previous != enabled {
            let rollback = changePolicy(previous)
            if !rollback.success { return (false, result.output + "\n恢复原选频失败。\n" + rollback.output) }
        }
        return (false, result.success ? "固件档位或选频状态未确认。" : result.output)
    }
}
