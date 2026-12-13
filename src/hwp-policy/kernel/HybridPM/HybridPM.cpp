// SPDX-License-Identifier: MIT
// Alder Lake-H HWP unit conversion and telemetry adapted from HybridPM v0.1.4.
#include <Headers/plugin_start.hpp>
#include <Headers/kern_api.hpp>
#include <Headers/kern_patcher.hpp>
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <sys/sysctl.h>

static inline uint64_t rdmsr64(uint32_t m) { uint32_t lo, hi; asm volatile("rdmsr" : "=a"(lo), "=d"(hi) : "c"(m)); return ((uint64_t)hi << 32) | lo; }
static inline void cpuid(uint32_t leaf, uint32_t sub, uint32_t r[4]) { asm volatile("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(sub)); }
static inline uint32_t cpuidEax(uint32_t leaf) { uint32_t r[4]; cpuid(leaf, 0, r); return r[0]; }

using RendezvousFn = void (*)(void (*)(void *), void *);
using CpuNumberFn = int (*)();
static RendezvousFn rendezvous;
static CpuNumberFn cpuNumber;
static IOLock *sampleLock;
static int ready;

struct CpuSample { uint64_t aperf, mperf, request, capability, type; };
struct Snapshot { CpuSample cpu[64]; };
static Snapshot snapshot;

static void readCpu(void *) {
    const int index = cpuNumber();
    if (index < 0 || index >= 64) return;
    CpuSample &cpu = snapshot.cpu[index];
    cpu.type = cpuidEax(0x1A) >> 24;
    if ((rdmsr64(0x770) & 1) == 0) return;
    cpu.aperf = rdmsr64(0xE8);
    cpu.mperf = rdmsr64(0xE7);
    cpu.request = rdmsr64(0x774);
    cpu.capability = rdmsr64(0x771);
}

static int readSnapshot SYSCTL_HANDLER_ARGS {
    if (!ready) return ENODEV;
    IOLockLock(sampleLock);
    bzero(&snapshot, sizeof(snapshot));
    rendezvous(readCpu, nullptr);
    const int result = SYSCTL_OUT(req, &snapshot, sizeof(snapshot));
    IOLockUnlock(sampleLock);
    return result;
}

SYSCTL_NODE(_debug, OID_AUTO, omen_hwp, CTLFLAG_RD, 0, "OMEN read-only HWP probe");
SYSCTL_INT(_debug_omen_hwp, OID_AUTO, ready, CTLFLAG_RD, &ready, 0, "HWP probe ready");
SYSCTL_PROC(_debug_omen_hwp, OID_AUTO, snapshot, CTLTYPE_OPAQUE | CTLFLAG_RD | CTLFLAG_ANYBODY,
            nullptr, 0, readSnapshot, "S", "Read-only HWP snapshot");

// Fixed ABI for the read-only Alder Lake-H power telemetry endpoint.
struct PowerSample {
    uint64_t version, valid, units, msrLimit, packageEnergy, mmioLimit, validPCores;
    uint64_t coreReasons[64];
};
static_assert(sizeof(PowerSample) == 71 * sizeof(uint64_t), "power snapshot ABI");
using SafeReadMsr = int (*)(uint32_t, uint32_t *, uint32_t *);
static SafeReadMsr safeReadMsr;
static IOMemoryMap *powerRegisters;
static bool triedPowerMap;
static PowerSample powerSample;

static bool readPowerMsr(uint32_t address, uint64_t &value) {
    uint32_t lo = 0, hi = 0;
    if (!safeReadMsr || safeReadMsr(address, &lo, &hi)) return false;
    value = (static_cast<uint64_t>(hi) << 32) | lo;
    return true;
}

static void readCoreReason(void *) {
    if ((cpuidEax(0x1A) >> 24) != 0x40) return;
    const int index = cpuNumber();
    if (index < 0 || index >= 64) return;
    if (readPowerMsr(0x64F, powerSample.coreReasons[index]))
        __sync_fetch_and_or(&powerSample.validPCores, 1ULL << index);
}

static void mapPowerRegisters() {
    if (triedPowerMap) return;
    triedPowerMap = true;
    auto *devices = IOService::getMatchingServices(IOService::serviceMatching("IOPCIDevice"));
    if (!devices) return;
    while (auto *object = devices->getNextObject()) {
        auto *host = OSDynamicCast(IOPCIDevice, object);
        if (!host || host->getBusNumber() || host->getDeviceNumber() || host->getFunctionNumber() ||
            host->configRead32(0) != 0x46218086U) continue;
        const uint64_t low = host->configRead32(0x48);
        const uint64_t high = host->configRead32(0x4c);
        if ((low & 1) == 0 || low == 0xffffffffU || high == 0xffffffffU) break;
        const uint64_t bar = ((high << 32) | low) & (((1ULL << 42) - 1) & ~((1ULL << 17) - 1));
        if (!bar) break;
        auto *descriptor = IOMemoryDescriptor::withPhysicalAddress(bar + 0x5000, 0x1000, kIODirectionIn);
        if (descriptor) {
            powerRegisters = descriptor->createMappingInTask(kernel_task, 0,
                kIOMapAnywhere | kIOMapInhibitCache | kIOMapReadOnly);
            descriptor->release();
        }
        break;
    }
    devices->release();
}

static int readPowerSnapshot SYSCTL_HANDLER_ARGS {
    if (!ready) return ENODEV;
    IOLockLock(sampleLock);
    bzero(&powerSample, sizeof(powerSample));
    powerSample.version = 1;
    if (readPowerMsr(0x606, powerSample.units)) powerSample.valid |= 1;
    if (readPowerMsr(0x610, powerSample.msrLimit)) powerSample.valid |= 2;
    if (readPowerMsr(0x611, powerSample.packageEnergy)) powerSample.valid |= 4;
    if (safeReadMsr) rendezvous(readCoreReason, nullptr);

    // Map the host bridge page only on the first explicit telemetry request.
    mapPowerRegisters();
    if (powerRegisters && powerRegisters->getVirtualAddress()) {
        auto *limit = reinterpret_cast<volatile const uint64_t *>(
            powerRegisters->getVirtualAddress() + 0x9A0);
        powerSample.mmioLimit = *limit;
        if (powerSample.mmioLimit != ~0ULL) powerSample.valid |= 8;
    }

    const int result = SYSCTL_OUT(req, &powerSample, sizeof(powerSample));
    IOLockUnlock(sampleLock);
    return result;
}
SYSCTL_PROC(_debug_omen_hwp, OID_AUTO, power, CTLTYPE_OPAQUE | CTLFLAG_RD | CTLFLAG_ANYBODY,
            nullptr, 0, readPowerSnapshot, "S", "Read-only Alder Lake-H RAPL and limit snapshot");

// Power policy telemetry beyond the package's two advertised RAPL limits.
struct PlatformSample {
    uint64_t version, valid, platformLimit, platformEnergy, corePowerLimit, currentConfig;
};
static_assert(sizeof(PlatformSample) == 6 * sizeof(uint64_t), "platform snapshot ABI");

static int readPlatformSnapshot SYSCTL_HANDLER_ARGS {
    if (!ready || !safeReadMsr) return ENODEV;
    PlatformSample sample {};
    sample.version = 1;
    if (readPowerMsr(0x65C, sample.platformLimit)) sample.valid |= 1;
    if (readPowerMsr(0x64D, sample.platformEnergy)) sample.valid |= 2;
    if (readPowerMsr(0x638, sample.corePowerLimit)) sample.valid |= 4;
    if (readPowerMsr(0x601, sample.currentConfig)) sample.valid |= 8;
    return SYSCTL_OUT(req, &sample, sizeof(sample));
}
SYSCTL_PROC(_debug_omen_hwp, OID_AUTO, platform_power, CTLTYPE_OPAQUE | CTLFLAG_RD | CTLFLAG_ANYBODY,
            nullptr, 0, readPlatformSnapshot, "S", "Read-only PSys and core power policy snapshot");

// Route only the known XCPM writer. The original call remains responsible for
// selecting the policy, while this shim translates P-core HWP units.
static mach_vm_address_t originalSetRatio;
static int routeStatus;
SYSCTL_INT(_debug_omen_hwp, OID_AUTO, route, CTLFLAG_RD, &routeStatus, 0,
           "0 skipped, 1 routed, 2 symbol missing, 3 pattern mismatch, 4 routing error");

// Per-logical-CPU state is updated only by code running on that CPU.
struct AutoState {
    bool enabled;
    uint8_t desired;
    uint8_t max;
    uint8_t epp;
};
static AutoState autoState[64];
static int autoSetting;
static constexpr uint64_t DesiredMask = 0xff0000ULL;
static constexpr uint64_t MaximumMask = 0xff00ULL;
static constexpr uint64_t EppMask = 0xff000000ULL;

static void writeRequest(uint64_t value) {
    asm volatile("wrmsr" : : "c"(0x774), "a"((uint32_t)value), "d"((uint32_t)(value >> 32)));
}

static void setAutoOnCpu(void *context) {
    if ((cpuidEax(0x1A) >> 24) != 0x40) return;
    const int index = cpuNumber();
    if (index < 0 || index >= 64) return;
    auto &state = autoState[index];
    const bool next = *static_cast<const bool *>(context);
    if (state.enabled == next) return;
    if ((rdmsr64(0x770) & 1) == 0) return;
    const uint64_t request = rdmsr64(0x774);
    if (request & (1ULL << 42)) return;
    uint64_t adjusted;
    if (next) {
        state.desired = (request >> 16) & 0xff;
        state.max = (request >> 8) & 0xff;
        state.epp = (request >> 24) & 0xff;
        const uint64_t highest = rdmsr64(0x771) & 0xff;
        adjusted = (request & ~(DesiredMask | MaximumMask | EppMask)) |
                   (highest << 8);
    } else {
        const uint64_t min = request & 0xff;
        const uint64_t bounded = state.desired < min ? min : state.desired;
        const uint64_t restoreMax = state.max == 0 ? ((request >> 8) & 0xff) : state.max;
        const uint64_t desired = state.desired == 0 ? 0 :
            (bounded <= restoreMax ? bounded : restoreMax);
        adjusted = (request & ~(DesiredMask | MaximumMask | EppMask)) |
                   (restoreMax << 8) | (static_cast<uint64_t>(state.epp) << 24) |
                   (desired << 16);
    }
    state.enabled = next;
    if (adjusted != request) writeRequest(adjusted);
}

static int autoControl SYSCTL_HANDLER_ARGS {
    if (!ready || routeStatus != 1) return ENODEV;
    IOLockLock(sampleLock);
    int next = autoSetting;
    int error = sysctl_handle_int(oidp, &next, 0, req);
    if (!error && req->newptr) {
        if (next < 0 || next > 1) {
            error = EINVAL;
        } else if (next != autoSetting) {
            bool enable = next != 0;
            rendezvous(setAutoOnCpu, &enable);
            autoSetting = next;
        }
    }
    IOLockUnlock(sampleLock);
    return error;
}
SYSCTL_PROC(_debug_omen_hwp, OID_AUTO, autonomous, CTLTYPE_INT | CTLFLAG_RW,
            nullptr, 0, autoControl, "I", "Enable only P-core autonomous HWP selection (default off)");

static uint64_t correctRequest(uint64_t ratio, uint64_t a1, uint64_t a2, uint64_t a3) {
    const uint64_t result = FunctionCast(correctRequest, originalSetRatio)(ratio, a1, a2, a3);
    if ((cpuidEax(0x1A) >> 24) != 0x40 || (rdmsr64(0x770) & 1) == 0) return result;
    const uint64_t request = rdmsr64(0x774);
    if (request & (1ULL << 42)) return result;

    const uint32_t highest = rdmsr64(0x771) & 0xff;
    const uint32_t maxRatio = (request >> 8) & 0xff;
    const uint32_t desiredRatio = (request >> 16) & 0xff;
    const int index = cpuNumber();
    const bool autonomous = index >= 0 && index < 64 && autoState[index].enabled;
    if (!maxRatio || (highest <= maxRatio && !autonomous)) return result;

    const auto convert = [highest](uint32_t value) -> uint64_t {
        const uint32_t hwp = (value * 100000 + 78741 / 2) / 78741;
        return hwp < highest ? hwp : highest;
    };
    const uint64_t max = autonomous ? highest : convert(maxRatio);
    if (max < (request & 0xff)) return result;
    const uint64_t desired = autonomous ? 0 :
        (desiredRatio ? convert(desiredRatio < maxRatio ? desiredRatio : maxRatio) : 0);
    uint64_t adjusted = (request & ~0xffff00ULL) | (max << 8) | (desired << 16);
    if (autonomous) {
        adjusted &= ~(DesiredMask | EppMask);
        adjusted |= highest << 8;
    }
    if (adjusted != request) writeRequest(adjusted);
    return result;
}

static void routeWriter(KernelPatcher &patcher) {
    const auto base = patcher.solveSymbol(KernelPatcher::KernelID, "_xcpm_enable_pstate_ctrs");
    patcher.clearError();
    if (!base) { routeStatus = 2; return; }
    static const uint8_t start[] = {0x55,0x48,0x89,0xe5,0x53,0x50,0x89,0xfb};
    static const uint8_t write[] = {0x89,0xf8,0xc1,0xea,0x18,0xb9,0x74,0x07,0x00,0x00,0x0f,0x30};
    mach_vm_address_t target = 0;
    for (mach_vm_address_t address = base; address < base + 0x2000; address++) {
        if (memcmp(reinterpret_cast<const void *>(address), start, sizeof(start)) ||
            memcmp(reinterpret_cast<const void *>(address + 0x168), write, sizeof(write))) continue;
        if (target) { routeStatus = 3; return; }
        target = address;
    }
    if (!target) { routeStatus = 3; return; }
    originalSetRatio = patcher.routeFunction(target, reinterpret_cast<mach_vm_address_t>(correctRequest), true);
    if (!originalSetRatio || patcher.getError() != KernelPatcher::Error::NoError) {
        patcher.clearError();
        routeStatus = 4;
        return;
    }
    routeStatus = 1;
}

static const char *bootargOff[] {"-hpmoff"};
static const char *bootargDebug[] {"-hpmdbg"};
static const char *bootargBeta[] {"-hpmbeta"};

PluginConfiguration ADDPR(config) {
    xStringify(PRODUCT_NAME), parseModuleVersion(xStringify(MODULE_VERSION)), LiluAPI::AllowNormal,
    bootargOff, arrsize(bootargOff), bootargDebug, arrsize(bootargDebug), bootargBeta, arrsize(bootargBeta),
    KernelVersion::Tahoe, KernelVersion::Tahoe,
    []() {
        uint32_t r[4];
        cpuid(0, 0, r);
        if (r[0] < 0x1A || r[1] != 0x756E6547 || r[3] != 0x49656E69 || r[2] != 0x6C65746E) return;
        if ((cpuidEax(1) & 0x0FFF0FF0) != 0x000906A0 || !(cpuidEax(6) & (1U << 7))) return;
        sysctl_register_oid(&sysctl__debug_omen_hwp);
        sysctl_register_oid(&sysctl__debug_omen_hwp_ready);
        sysctl_register_oid(&sysctl__debug_omen_hwp_route);
        lilu.onPatcherLoadForce([](void *, KernelPatcher &patcher) {
            rendezvous = reinterpret_cast<RendezvousFn>(patcher.solveSymbol(KernelPatcher::KernelID, "_mp_rendezvous_no_intrs"));
            cpuNumber = reinterpret_cast<CpuNumberFn>(patcher.solveSymbol(KernelPatcher::KernelID, "_cpu_number"));
            safeReadMsr = reinterpret_cast<SafeReadMsr>(patcher.solveSymbol(KernelPatcher::KernelID, "_rdmsr_carefully"));
            patcher.clearError();
            if (!rendezvous || !cpuNumber || !(sampleLock = IOLockAlloc())) return;
            ready = 1;
            sysctl_register_oid(&sysctl__debug_omen_hwp_snapshot);
            sysctl_register_oid(&sysctl__debug_omen_hwp_power);
            sysctl_register_oid(&sysctl__debug_omen_hwp_platform_power);
            routeWriter(patcher);
            if (routeStatus == 1) sysctl_register_oid(&sysctl__debug_omen_hwp_autonomous);
        });
    }
};

// Match Xcode's kext lifecycle: libkmod forwards start/stop through _realmain and _antimain.
extern "C" {
extern kern_return_t _start(kmod_info_t *, void *);
extern kern_return_t _stop(kmod_info_t *, void *);
extern kern_return_t HybridPM_kern_start(kmod_info_t *, void *);
extern kern_return_t HybridPM_kern_stop(kmod_info_t *, void *);
__attribute__((visibility("default"))) KMOD_EXPLICIT_DECL(org.local.OmenHwpProbe, xStringify(MODULE_VERSION), _start, _stop)
__attribute__((visibility("hidden"))) kmod_start_func_t *_realmain = HybridPM_kern_start;
__attribute__((visibility("hidden"))) kmod_stop_func_t *_antimain = HybridPM_kern_stop;
__attribute__((visibility("hidden"))) int _kext_apple_cc = __APPLE_CC__;
}
