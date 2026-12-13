import Foundation
import IOKit

func findMuxService() -> io_service_t {
    var services: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("OmenMuxProbe"),
                                       &services) == KERN_SUCCESS else {
        return IO_OBJECT_NULL
    }
    defer { IOObjectRelease(services) }
    while true {
        let service = IOIteratorNext(services)
        guard service != IO_OBJECT_NULL else { return IO_OBJECT_NULL }
        if let method = IORegistryEntryCreateCFProperty(
            service, "OmenMuxMethod" as CFString, kCFAllocatorDefault, 0
        ) {
            _ = method.takeRetainedValue()
            return service
        }
        IOObjectRelease(service)
    }
}

// A descendant may retain the output pipe after the direct child exits.
// Drain it independently so neither an inherited descriptor nor a full pipe blocks the caller.
func runMuxCommand(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 12)
    -> (success: Bool, output: String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    do { try process.run() } catch { return (false, error.localizedDescription) }
    let data = NSMutableData()
    let reader = DispatchIO(type: .stream, fileDescriptor: pipe.fileHandleForReading.fileDescriptor,
                            queue: .global()) { _ in _ = pipe }
    let queue = DispatchQueue(label: "local.omen.command.output")
    let drained = DispatchSemaphore(value: 0)
    reader.read(offset: 0, length: Int.max, queue: queue) { finished, chunk, _ in
        if let chunk, data.length < 65536 {
            data.append(Data(chunk.prefix(65536 - data.length)))
        }
        if finished { drained.signal() }
    }
    defer { reader.close(flags: .stop) }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        if process.isRunning { process.terminate() }
        return (false, "命令执行超时，请核对当前设备状态。")
    }
    guard drained.wait(timeout: .now() + 1) == .success else {
        return (false, "无法完整读取命令输出，请核对当前设备状态。")
    }
    return (process.terminationStatus == 0,
            String(decoding: data as Data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

func liveTemperature(_ live: Bool?, _ degrees: Int?) -> UInt8? {
    guard live == true, let degrees, (1...125).contains(degrees) else { return nil }
    return UInt8(degrees)
}

// Use one registry read per cycle so controls and indicators see the same values.
struct MuxSnapshot {
    let values: [String: Any]

    static func read() -> MuxSnapshot? {
        let service = findMuxService()
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        return read(from: service)
    }
    static func read(from service: io_service_t) -> MuxSnapshot? {
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let values = properties?.takeRetainedValue() as? [String: Any] else { return nil }
        return MuxSnapshot(values: values)
    }

    func number(_ key: String) -> Int? { (values[key] as? NSNumber)?.intValue }
    func enabled(_ key: String) -> Bool { values[key] as? Bool == true }
    var allowsEconomy: Bool {
        guard live, let mode = number("OmenMuxModeByte"), (mode & 0x7f) == 0,
              number("OmenMuxPendingMode") != 1 else { return false }
        return !XeMode.off || XeMode.verified
    }
    var live: Bool { enabled("OmenTelemetryLive") }
    var temperature: UInt8? { liveTemperature(live, number("OmenCPUPackageTemperature")) }
    var legacy: UInt8? {
        guard let raw = number("OmenPerformanceRaw"), (0...2).contains(raw) else { return nil }
        return UInt8(raw)
    }
    var accepted: UInt8? {
        guard let legacy, legacy != 2 else { return nil }
        switch number("OmenGamingProfileLastAccepted") {
        case 0x31: return 0
        case 0x30: return 1
        default: return nil
        }
    }
    var profile: UInt8? { accepted ?? legacy }
    var fanMode: UInt8? {
        guard live, let mode = number("OmenFanMaxState"), (0...1).contains(mode) else { return nil }
        return UInt8(mode)
    }
    var fans: [(String, String)] {
        guard let count = number("OmenFanCount"), (1...4).contains(count) else { return [] }
        return (0..<count).map { index in
            let rpm = live ? number("OmenFan\(index)RPM") : nil
            return ("风扇 \(index + 1)", rpm.map { "\($0) RPM" } ?? "—")
        }
    }
}

// kIOPMSystemCapabilityGraphics in IOKit/pwr_mgt/IOPM.h.
// Lid state alone is ambiguous when an external display is connected.
enum SystemActivity {
    static func backgroundOnly(_ capabilities: UInt32?) -> Bool {
        guard let capabilities else { return false }
        return capabilities & 0x02 == 0
    }

    static var darkWake: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, nil, 0)?
            .takeRetainedValue() as? NSNumber
        return backgroundOnly(value?.uint32Value)
    }
}
