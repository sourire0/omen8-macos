import Foundation
import IOKit

enum XeMode {
    struct Problem: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }
    static func active(_ name: String) -> Bool {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
        guard entry != IO_OBJECT_NULL else { return false }
        IOObjectRelease(entry)
        return true
    }
    static var bootState: Bool? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root,"omen-xe-active-v1" as CFString,nil,0)?.takeRetainedValue() as? Bool
    }
    static var off: Bool { bootState == true }
    static var verified: Bool { off && active("IntelAccelerator") && !active("NVAccel") }
    static var stored: Bool? {
        let options = IORegistryEntryFromPath(kIOMainPortDefault,"IODeviceTree:/options")
        guard options != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(options) }
        guard let raw = IORegistryEntryCreateCFProperty(options,"omen-xe-mode" as CFString,nil,0)?.takeRetainedValue() else { return false }
        guard let data = raw as? Data else { return nil }
        if data == Data("XE1".utf8) { return true }
        if data == Data("OFF".utf8) { return false }
        return nil
    }
    static var requested: Bool { stored == true }
    static var pending: Bool { requested != off }
    static func change(_ enable: Bool) throws {
        guard stored != nil else { throw Problem(text:"显卡偏好无法读取。") }
        if enable {
            guard let snapshot = MuxSnapshot.read(), let raw = snapshot.number("OmenMuxModeByte"),
                  raw & 127 == 0, (snapshot.number("OmenMuxPendingMode") ?? 0) == 0,
                  active("IntelAccelerator") else { throw Problem(text:"请先切回混合模式，重启后确认 Xe 可用。") }
        }
        let helper = URL(fileURLWithPath:"/Library/PrivilegedHelperTools/local.omen.xe")
        let result = runMuxCommand(helper,[enable ? "1" : "0"],timeout:8)
        guard result.success, stored == enable else {
            throw Problem(text:"显卡模式保存失败，请检查后台服务及显卡状态。" + result.output)
        }
    }
}
