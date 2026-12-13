import Darwin
import Foundation
import IOKit
import SystemConfiguration

struct Metrics {
    private var previousCPU: [UInt32]?
    var cpu: Int?
    var memoryUsed: UInt64 = 0
    var memoryTotal = ProcessInfo.processInfo.physicalMemory
    private let xeOnly = XeMode.off
    var hybrid = false
    private var modeKnown = false
    var gpuName: String { xeOnly || hybrid ? "Iris Xe" : (modeKnown ? "RTX 3060" : "GPU") }

    static func validMode(_ byte: Int?) -> Int? {
        guard let byte, (0...255).contains(byte), byte & 127 <= 1 else { return nil }
        return byte & 127
    }

    private mutating func resetClients() {
        intelClients.removeAll()
        nvClients.removeAll()
        lastScan = -10
    }
    var rtx: Int?
    var rtxTemperature: Int?
    var intelClients = [String]()
    var nvClients = [String]()
    private var lastScan = -10.0
    var desktop: String {
        switch (intelClients.contains("WindowServer"), nvClients.contains("WindowServer")) {
        case (true,false): return "Xe"
        case (false,true): return "RTX"
        case (true,true): return "双卡"
        default: return "未知"
        }
    }

    // Inspect existing IORegistry connections without opening a graphics device.
    private static func clients(_ service: io_service_t) -> [String] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(service,kIOServicePlane,IOOptionBits(kIORegistryIterateRecursively),&iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var names = Set<String>()
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            if let text = IORegistryEntryCreateCFProperty(child,"IOUserClientCreator" as CFString,nil,0)?.takeRetainedValue() as? String,
               let comma = text.firstIndex(of: ",") {
                names.insert(text[text.index(after: comma)...].trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return names.sorted()
    }
    private var lastGT: (ticks: UInt64, hz: UInt64, time: Double)?
    private mutating func sampleGT() {
        let gt = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("OmenGT"))
        guard gt != IO_OBJECT_NULL else { lastGT = nil; return }
        defer { IOObjectRelease(gt) }
        guard let data = IORegistryEntryCreateCFProperty(gt, "GTSample" as CFString, nil, 0)?
            .takeRetainedValue() as? Data, data.count == 24 else { lastGT = nil; return }
        let sample = data.withUnsafeBytes { raw in
            (0..<3).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
        }
        updateGT(sample[0], sample[1], sample[2], ProcessInfo.processInfo.systemUptime)
    }

    mutating func updateGT(_ ticks: UInt64, _ hz: UInt64, _ temperature: UInt64, _ now: Double) {
        gpu = nil
        gpuTemperature = (1...125).contains(temperature) ? Int(temperature) : nil
        guard ticks > 0, [19200000, 24000000, 38400000].contains(hz) else { lastGT = nil; return }
        defer { lastGT = (ticks, hz, now) }
        guard let old = lastGT, old.hz == hz, ticks > old.ticks,
              (0.1...10).contains(now - old.time) else { return }
        let busy = Double(ticks - old.ticks) / Double(hz) / (now - old.time)
        guard busy <= 1.02 else { return }
        gpu = min(100, Int((busy * 100).rounded()))
    }

    var gpu: Int?
    var gpuTemperature: Int?
    var cpuTemperature: Int?

    private var networkBaseline: (name: String, index: UInt32, received: UInt64, sent: UInt64, time: TimeInterval)?
    private(set) var networkRate = "—"

    private mutating func sampleNetwork() {
        func primaryInterface(_ family: String) -> String? {
            let key = "State:/Network/Global/" + family
            let info = SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any]
            return info?["PrimaryInterface"] as? String
        }
        guard let primary = primaryInterface("IPv4") ?? primaryInterface("IPv6") else {
            networkBaseline = nil
            networkRate = "—"
            return
        }
        let index = if_nametoindex(primary)
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(bitPattern: index), IFDATA_GENERAL]
        var info = ifmibdata()
        var length = MemoryLayout.size(ofValue: info)
        guard index != 0, sysctl(&mib, 6, &info, &length, nil, 0) == 0,
              length == MemoryLayout.size(ofValue: info) else {
            networkBaseline = nil
            networkRate = "—"
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let received = info.ifmd_data.ifi_ibytes
        let sent = info.ifmd_data.ifi_obytes
        defer { networkBaseline = (primary, index, received, sent, now) }
        guard let previous = networkBaseline, previous.name == primary, previous.index == index,
              received >= previous.received, sent >= previous.sent,
              now > previous.time, now - previous.time <= 3 else {
            networkRate = "—"
            return
        }
        let elapsed = now - previous.time
        func rate(_ bytes: UInt64) -> String {
            let value = Double(bytes) / elapsed
            if value >= 1_000_000 { return String(format: "%.1f MB/s", value / 1_000_000) }
            return String(format: "%.0f KB/s", value / 1_000)
        }
        networkRate = "↓ " + rate(received - previous.received) + "\n↑ " + rate(sent - previous.sent)
    }

    private var sampledFans: [(String, String)] = []
    private var lastSample: ContinuousClock.Instant?
    func fanRows() -> [(String, String)] { sampledFans }

    mutating func sample(snapshot: MuxSnapshot? = MuxSnapshot.read(), includeClients: Bool = false) {
        let now = ContinuousClock.now
        if let lastSample, lastSample.duration(to: now) > .seconds(3) {
            previousCPU = nil
            cpu = nil
            networkBaseline = nil
            lastGT = nil
            resetClients()
        }
        lastSample = now
        sampleNetwork()
        cpuTemperature = snapshot?.temperature.map(Int.init) ?? SMCTemperature.cpu()
        sampledFans = snapshot?.fans ?? []
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            let ticks = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]
            if let previousCPU {
                let delta = zip(ticks, previousCPU).map { UInt64($0 &- $1) }
                let total = delta.reduce(0, +)
                if total > 0 { cpu = Int((total - delta[Int(CPU_STATE_IDLE)]) * 100 / total) }
            }
            previousCPU = ticks
        } else {
            previousCPU = nil
            cpu = nil
        }

        var vm = vm_statistics64()
        count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if vmResult == KERN_SUCCESS {
            let app = UInt64(vm.internal_page_count) - min(UInt64(vm.internal_page_count), UInt64(vm.purgeable_count))
            let pages = app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
            memoryUsed = min(memoryTotal, pages * UInt64(vm_kernel_page_size))
        }

        gpu = nil
        gpuTemperature = nil
        rtx = nil
        rtxTemperature = nil
        let mode = Self.validMode(snapshot?.number("OmenMuxModeByte"))
        modeKnown = xeOnly || mode != nil
        let nextHybrid = !xeOnly && mode == 0
        if !modeKnown || hybrid != nextHybrid {
            lastGT = nil
            resetClients()
        }
        hybrid = nextHybrid
        guard modeKnown else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let scan = includeClients && hybrid && uptime - lastScan >= 10
        if scan {
            lastScan = uptime
            intelClients = []
            nvClients = []
        }
        if xeOnly || hybrid {
            let intel = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IntelAccelerator"))
            if intel != 0 {
                sampleGT()
                if scan { intelClients = Self.clients(intel) }
                IOObjectRelease(intel)
            } else { lastGT = nil; intelClients.removeAll() }
            if xeOnly { return }
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"))
        guard service != 0 else { nvClients.removeAll(); return }
        defer { IOObjectRelease(service) }
        // A sleeping PCI parent may still have a published accelerator.
        func asleep(_ entry: io_registry_entry_t) -> Bool {
            let pm = IORegistryEntryCreateCFProperty(entry,"IOPowerManagement" as CFString,nil,0)?.takeRetainedValue() as? [String:Any]
            return (pm?["CurrentPowerState"] as? NSNumber)?.intValue == 0
        }
        guard !asleep(service) else { nvClients.removeAll(); return }
        if hybrid {
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(service,kIOServicePlane,&parent) == KERN_SUCCESS {
                defer { IOObjectRelease(parent) }
                if asleep(parent) { nvClients.removeAll(); return }
            }
        }
        if scan { nvClients = Self.clients(service) }
        guard let stats = IORegistryEntryCreateCFProperty(
            service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [String: Any] else { return }
        let key = "GPU Core Utilization %"
        if let usage = (stats[key] as? NSNumber)?.intValue, (0...100).contains(usage) {
            if hybrid { rtx = usage } else { gpu = usage }
        }
        if let t = (stats["Temperature(C)"] as? NSNumber)?.intValue, (1...125).contains(t) {
            if hybrid { rtxTemperature = t } else { gpuTemperature = t }
        }
    }

    var memorySummary: String {
        let used = Double(memoryUsed) / 1_073_741_824
        let total = Double(memoryTotal) / 1_073_741_824
        return String(format: "%.1f / %.1f GiB", used, total)
    }

    var rows: [(String, String)] {
        var result: [(String,String)] = [
            ("CPU 使用率", cpu.map { "\($0)%" } ?? "—"),
            ("内存使用量", memorySummary),
            (gpuName + " 核心使用率", gpu.map { (xeOnly || hybrid) && $0 == 0 ? "<1%" : "\($0)%" } ?? "—"),
            ("CPU 温度", cpuTemperature.map { "\($0) °C" } ?? "—"),
            (gpuName + " 温度", gpuTemperature.map { "\($0) °C" } ?? "—"),
        ]
        if hybrid { result += [
            ("RTX 3060 使用率", rtx.map { "\($0)%" } ?? "—"),
            ("RTX 3060 温度", rtxTemperature.map { "\($0) °C" } ?? "—"),
            ("桌面连接", desktop)
        ] }
        return result + fanRows()
    }
}

// Keep registry traversal and host statistics off the SwiftUI executor.
actor MonitorSampler {
    private var value = Metrics()
    private var service: io_service_t = IO_OBJECT_NULL
    deinit { if service != IO_OBJECT_NULL { IOObjectRelease(service) } }

    private func snapshot() -> MuxSnapshot? {
        if service != IO_OBJECT_NULL {
            if let result = MuxSnapshot.read(from: service), result.live { return result }
            IOObjectRelease(service)
        }
        service = findMuxService()
        return service == IO_OBJECT_NULL ? nil : MuxSnapshot.read(from: service)
    }
    func read() -> (Metrics, MuxSnapshot?) {
        let snapshot = self.snapshot()
        value.sample(snapshot: snapshot)
        return (value, snapshot)
    }
}
