import Foundation
import IOKit
import IOKit.ps
import Darwin

enum ProfileControl {
    static let settings = "local.omen.Mux" as CFString
    static let key = "LastConfirmedPerformanceProfile" as CFString
    static let targets = ["performance", "balanced", "cool"]
    static let sysctlKey = "debug.omen_hwp.autonomous"

    static func savedTarget() -> String? {
        CFPreferencesAppSynchronize(settings)
        guard let value = CFPreferencesCopyAppValue(key, settings) as? String,
              targets.contains(value) else { return nil }
        return value
    }

    static func save(_ target: String) -> Bool {
        CFPreferencesSetAppValue(key, target as CFString, settings)
        return CFPreferencesAppSynchronize(settings)
    }

    static func locked<T>(_ body: () -> T) -> T? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OMEN MUX", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { return nil }
        let fd = open(dir.appendingPathComponent("profile.lock").path, O_CREAT | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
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
            let expected = ProfileControl.targets.firstIndex(of: target)
            return profile.map(Int.init) == expected && autonomous == (target == "performance")
        }
    }

    static func state() -> State? {
        let service = findMuxService()
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        func property(_ name: String) -> CFTypeRef? {
            IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        let raw = (property("OmenPerformanceRaw") as? NSNumber)?.uint8Value
        let mode = (property("OmenGamingProfileLastAccepted") as? NSNumber)?.uint8Value
        let gaming = raw != 2 && (mode == 0x30 || mode == 0x31)
        return State(profile: gaming ? (mode == 0x31 ? 0 : 1) : raw, gaming: gaming,
                     writable: property("OmenPerformanceControlEnabled") as? Bool == true,
                     temperature: (property("OmenCPUPackageTemperature") as? NSNumber)?.uint8Value,
                     autonomous: autonomous())
    }

    static func run(_ path: String, _ arguments: [String]) -> (success: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus == 0,
                    String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        } catch { return (false, error.localizedDescription) }
    }

    static func apply(_ target: String, cli: String) -> (success: Bool, output: String) {
        guard targets.contains(target), let current = state(), current.writable,
              let previous = current.autonomous else { return (false, "选频或固件控制尚未就绪。") }
        let enabled = target == "performance"
        func changePolicy(_ value: Bool) -> (success: Bool, output: String) {
            run("/usr/bin/sudo", ["-n", "--", "/usr/sbin/sysctl", "-w", "\(sysctlKey)=\(value ? 1 : 0)"])
        }
        if previous != enabled {
            let result = changePolicy(enabled)
            guard result.success else { return result }
        }
        let result = run(cli, ["profile", target])
        if result.success, state()?.matches(target) == true { return result }
        if previous != enabled {
            let rollback = changePolicy(previous)
            if !rollback.success { return (false, result.output + "\n恢复原选频失败。\n" + rollback.output) }
        }
        return (false, result.success ? "固件档位或选频状态未确认。" : result.output)
    }
}
