import Foundation
import IOKit
import Darwin

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

if CommandLine.arguments.dropFirst().elementsEqual(["metrics"]) {
    var metrics = Metrics()
    metrics.sample(includeClients: true)
    Thread.sleep(forTimeInterval: 0.5)
    metrics.sample(includeClients: true)
    for (name, value) in metrics.rows { print("\(name)  \(value)") }
    exit(0)
}

let action = Array(CommandLine.arguments.dropFirst())
if action == ["set","integrated"] || (action == ["set","hybrid"] && (XeMode.off || XeMode.requested)) {
    let enable = action.last == "integrated"
    do {
        try XeMode.change(enable)
        print(enable == XeMode.off ? "已确认启动设置。" : "已保存显卡模式，请重启 macOS。")
        exit(0)
    } catch { fail(error.localizedDescription) }
}
if action == ["set","discrete"] && MuxSnapshot.read()?.profile == 2 {
    fail("请先退出省电模式，再切换独显直连。")
}
if action.count == 2 && action[0] == "profile" {
    let serviceURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        .appendingPathComponent("omen-profile-service")
    let result = runMuxCommand(serviceURL, ["--select", action[1] == "cool" ? "economy" : action[1]], timeout: 45)
    if !result.success { fail(result.output) }
    print(result.output)
    exit(0)
}
if action == ["set","discrete"] && (XeMode.off || XeMode.stored != false || !XeMode.active("NVAccel")) {
    fail("请先恢复混合模式并重启，确认 NVIDIA 驱动已加载。")
}

var key = "OmenMuxTarget"
let target: UInt8?
switch Array(CommandLine.arguments.dropFirst()) {
case ["status"], ["firmware"]: target = nil
case ["gaming-profile", "performance"]: key = "OmenGamingProfileTarget"; target = 0
case ["gaming-profile", "balanced"]: key = "OmenGamingProfileTarget"; target = 1
case ["firmware-profile", "performance"]: key = "OmenPerformanceTarget"; target = 0
case ["firmware-profile", "balanced"]: key = "OmenPerformanceTarget"; target = 1
case ["firmware-profile", "economy"]: key = "OmenPerformanceTarget"; target = 2
case ["fan", "auto"]: key = "OmenFanMaxTarget"; target = 0
case ["fan", "max"]: key = "OmenFanMaxTarget"; target = 1
case ["set", "hybrid"]: target = 0
case ["set", "discrete"]: target = 1
default: fail("用法：omen-mux metrics | omen-mux firmware | omen-mux status | omen-mux set integrated | omen-mux set hybrid | omen-mux set discrete | omen-mux fan auto|max | omen-mux profile performance|balanced|economy | omen-mux gaming-profile performance|balanced", code: 64)
}
let service = findMuxService()
guard service != IO_OBJECT_NULL else {
    fail("未发现 OMEN MUX 探针。")
}
defer { IOObjectRelease(service) }

func readNumber(_ key: String) -> NSNumber? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber
}

if CommandLine.arguments.dropFirst().elementsEqual(["firmware"]) {
    let keys = ["OmenMuxModeByte", "OmenFanCount", "OmenFanMaxState", "OmenPerformanceRaw", "OmenGamingProfileLastAccepted", "OmenGamingProfileFirmwareResult"]
    for key in keys {
        let value = readNumber(key).map { String(format: "0x%02x", $0.uint32Value) } ?? "无读数"
        print("\(key)  \(value)")
    }
    exit(0)
}

func send(_ property: String, _ value: UInt8) -> kern_return_t {
    IORegistryEntrySetCFProperties(service, [property: NSNumber(value: value)] as CFDictionary)
}
func checkStatus(_ status: kern_return_t) {
    guard status == KERN_SUCCESS else {
        fail(String(format: "切换请求失败（IOKit 0x%08x）。", UInt32(bitPattern: status)))
    }
}

if key == "OmenPerformanceTarget", let target {
    if target == 2 && MuxSnapshot.read()?.allowsEconomy != true { fail("省电仅支持核显或混合模式。") }
    let gamingKey = "OmenGamingProfileTarget"
    // Leave the legacy cooling policy first if it is currently active.
    if target != 2, readNumber("OmenPerformanceRaw")?.uint8Value == 2 {
        checkStatus(send(key, 1))
    }
    let status = send(gamingKey, target == 2 ? 1 : target)
    if status != kIOReturnBadArgument && status != kIOReturnUnsupported {
        checkStatus(status)
        if target != 2 {
            print("固件已接受 OMEN PerformanceControl 请求。")
            exit(0)
        }
    }
    checkStatus(send(key, target))
    print("已读取并确认固件性能档。")
    exit(0)
}

if let target {
    checkStatus(send(key, target))
    if key == "OmenGamingProfileTarget" {
        print("固件已接受 OMEN PerformanceControl 请求。")
    } else if key == "OmenFanMaxTarget" {
        print("固件已接受风扇设置。请核对实际转速。")
    } else if readNumber("OmenMuxPendingMode") != nil {
        print("固件已接受请求。重启后请运行 omen-mux status 确认模式。")
    } else {
        print("固件已处于所选模式。")
    }
    exit(0)
}

guard let mode = readNumber("OmenMuxModeByte")?.uint8Value else {
    for key in ["OmenMuxWDGStatus", "OmenMuxReadStatus", "OmenMuxFirmwareStatus"] {
        if let status = readNumber(key) {
            print(String(format: "%@ = 0x%08x", key, status.uint32Value))
        }
    }
    fail("固件未返回显卡模式。")
}

let name: String
switch mode & 0x7f {
case 0: name = XeMode.verified ? "核显模式" : (XeMode.off ? "核显模式待核实" : "混合模式")
case 1: name = "独显直连"
case 2: name = "Optimus"
case 3: name = "仅核显"
default: name = "未知模式"
}
print(String(format: "%@（固件模式字节 0x%02x）", name, UInt32(mode)))
if let pending = readNumber("OmenMuxPendingMode")?.uint8Value {
    print("待重启确认：" + (pending == 0 ? "混合模式" : "独显直连"))
}
if XeMode.pending { print(XeMode.requested ? "待重启确认：核显模式" : "待重启确认：混合模式") }
