//
//  S0ixEcFilter.cpp
//  S0ixStandby: -s0ixecfilter, EC event filter inside Deep Idle (opt-in).
//
//  On machines whose lid (or button) wakes through the EC's SCI GPE, every EC
//  event (battery status, AC, thermal) ends the Deep Idle halt, and macOS turns
//  each one into a DarkWake (#7: on a ThinkPad E16 every 15-20 s on battery right
//  after unplugging at 100 %, ~120 battery events an hour overnight). Linux's
//  s2idle loop runs the EC queries itself and goes back to sleep unless the event
//  is a wake source; this does the same at the active action (boot CPU,
//  interrupts off, other CPUs off), before macOS sees the wake:
//
//    while only the EC GPE ended the halt (no PWRBTN / RTC status, no other armed
//    GPE status) and every EC query read with QR_EC (0x84) is on the ignore list:
//      - clear the EC GPE status (the level-triggered SCI line drops),
//      - accept the SCI that is pending in the local APIC through a copy of the
//        IDT whose gate for that vector only sends EOI (nothing else is delivered:
//        the TPR is raised to just below the SCI's priority class for the
//        two-instruction window),
//      - MWAIT C10 with interrupts as break events until the next interrupt.
//    Any other wake (lid open query, power button, RTC, a key, another vector)
//    leaves the loop and the normal wake path runs.
//
//  Each consumed _Qxx method runs once after the real wake (thread, 300 ms after
//  the wake action), so battery and AC state are current. A query that wakes is
//  replayed the same way (it was consumed by QR_EC). Event numbers are machine
//  specific: read them with the "EC filter log" property, then list the ones to
//  ignore with s0ixecignore=22,24,26,27 (hex, comma separated). Without
//  s0ixecignore only empty EC events (GPE with no query) are consumed.
//
//  The EOI-only gate and the MWAIT C10 wait follow vikenzo196's S0ixSleep
//  (BSD-3-Clause, github.com/vikenzo196/S0ixSleep: ec_ignore and its MWAIT wait).
//
//  SPDX-License-Identifier: BSD-3-Clause
//

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <architecture/i386/pio.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

extern "C" {
__attribute__((used)) volatile uint32_t gEfGateHits = 0;
__attribute__((used)) volatile uint64_t gEfEoi = 0;   // xAPIC: virtual address of the EOI register; 0: x2APIC (MSR 0x80B)
void s0ixEfGate();
}
asm(R"(
	.section __TEXT,__text,regular,pure_instructions
	.p2align 4
	.private_extern _s0ixEfGate
_s0ixEfGate:
	.byte 0xf3, 0x0f, 0x1e, 0xfa
	pushq %rax
	pushq %rcx
	pushq %rdx
	lock incl _gEfGateHits(%rip)
	movq _gEfEoi(%rip), %rax
	testq %rax, %rax
	jz 1f
	movl $0, (%rax)
	jmp 2f
1:
	movl $0x80B, %ecx
	xorl %eax, %eax
	xorl %edx, %edx
	wrmsr
2:
	popq %rdx
	popq %rcx
	popq %rax
	iretq
)");

namespace {
struct __attribute__((packed)) Idtr { uint16_t limit; uint64_t base; };
alignas(4096) uint8_t gIdt[4096];
alignas(64) volatile uint64_t gMonitor[8];
volatile uint32_t *gLapic = nullptr;      // xAPIC page; nullptr with x2APIC
IOMemoryMap *gLapicMap = nullptr, *gIoapicMap = nullptr;
volatile uint32_t *gIoapic = nullptr;
uint32_t gIoapicVer = 0;                  // I/O APIC version register (max RTE in bits 23:16)
uint16_t gEcCmd = 0x66, gEcData = 0x62;   // from the ECDT when it has them
IOACPIPlatformDevice *gEcDev = nullptr;
thread_call_t gReplay = nullptr;
bool gReady = false;
uint32_t gIgnore[8];
char gIgnoreText[96] = "";
// per sleep / totals
uint32_t gSleeps, gLoops, gLoopsTotal, gQIgnored, gEmpty, gExit, gSwallowFail;
uint8_t gVector, gLastQ, gSeq[24], gSeqN, gOrder[32], gOrderN;
uint32_t gQMap[8];
char gHist[16][120];
uint32_t gHistN;

inline uint64_t rdmsr64(uint32_t m) { uint32_t lo, hi; asm volatile("rdmsr" : "=a"(lo), "=d"(hi) : "c"(m)); return ((uint64_t)hi << 32) | lo; }
inline void wrmsr64(uint32_t m, uint64_t v) { asm volatile("wrmsr" : : "c"(m), "a"((uint32_t)v), "d"((uint32_t)(v >> 32))); }
inline uint32_t lapicRd(unsigned off) { return gLapic ? gLapic[off / 4] : (uint32_t)rdmsr64(0x800 + off / 16); }
inline void lapicWr(unsigned off, uint32_t v) { if (gLapic) gLapic[off / 4] = v; else wrmsr64(0x800 + off / 16, v); }
bool irrHas(uint8_t v, bool &others)
{
	bool hit = false; others = false;
	for (unsigned i = 0; i < 8; i++) {
		uint32_t r = lapicRd(0x200 + 0x10 * i);
		if (i == v / 32u) { hit = (r >> (v % 32)) & 1; r &= ~(1u << (v % 32)); }
		if (r) others = true;
	}
	return hit;
}
bool irrAny() { for (unsigned i = 0; i < 8; i++) if (lapicRd(0x200 + 0x10 * i)) return true; return false; }
// ACPI EC status (command port): bit 0 OBF, bit 1 IBF, bit 5 SCI_EVT. Up to ~20 ms.
bool ecWait(uint8_t mask, uint8_t want)
{
	for (int i = 0; i < 2000; i++) { if ((inb(gEcCmd) & mask) == want) return true; IODelay(10); }
	return false;
}
bool swallow(uint8_t v)
{
	Idtr o;
	asm volatile("sidt %0" : "=m"(o));
	if ((size_t)o.limit + 1 < sizeof(gIdt)) return false;          // XNU: limit 0x1000 + CPU number
	memcpy(gIdt, reinterpret_cast<const void *>(o.base), sizeof(gIdt));
	uint16_t cs;
	asm volatile("mov %%cs, %0" : "=r"(cs));
	const uint64_t h = reinterpret_cast<uint64_t>(&s0ixEfGate);
	uint8_t *g = gIdt + v * 16;
	g[0] = (uint8_t)h; g[1] = (uint8_t)(h >> 8); g[2] = (uint8_t)cs; g[3] = (uint8_t)(cs >> 8);
	g[4] = 0; g[5] = 0x8E;                                           // IST 0, present, DPL 0, 64-bit interrupt gate
	g[6] = (uint8_t)(h >> 16); g[7] = (uint8_t)(h >> 24);
	for (unsigned i = 0; i < 4; i++) g[8 + i] = (uint8_t)(h >> (32 + 8 * i));
	g[12] = g[13] = g[14] = g[15] = 0;
	Idtr ours {o.limit, reinterpret_cast<uint64_t>(gIdt)};
	const uint32_t tpr = lapicRd(0x80);
	lapicWr(0x80, (((uint32_t)v >> 4) - 1) << 4);                   // nothing below the SCI's priority class
	asm volatile("lidt %0\n\tsti\n\tnop\n\tnop\n\tcli\n\tlidt %1" : : "m"(ours), "m"(o) : "memory");
	lapicWr(0x80, tpr);
	return true;
}
bool parseList(const char *s, uint32_t *out)
{
	uint32_t m[8] = {};
	int val = -1;
	for (const char *p = s;; p++) {
		const char c = *p;
		const int d = (c >= '0' && c <= '9') ? c - '0' : (c >= 'a' && c <= 'f') ? c - 'a' + 10 : (c >= 'A' && c <= 'F') ? c - 'A' + 10 : -1;
		if (d >= 0) { val = (val < 0 ? 0 : val) * 16 + d; if (val > 0xFF) return false; }
		else if (c == ',' || c == ' ' || c == 0) { if (val >= 0) m[val >> 5] |= 1u << (val & 31); val = -1; if (!c) break; }
		else return false;
	}
	memcpy(out, m, sizeof(m));
	return true;
}
const char *const kExit[10] = { "-", "PWRBTN/RTC", "other GPE", "not the EC", "EC event that wakes", "other vector",
                                "SCI still pending", "loop limit", "no IDT copy", "not ready" };
} // namespace

// Thread context (start / the 60 s timer), once the EC GPE is known.
void S0ixStandby::ecFilterSetup()
{
	if (!ecFilter || gReady) return;
	char t[240];
	if (PE_parse_boot_argn("s0ixecignore", gIgnoreText, sizeof(gIgnoreText)) && !parseList(gIgnoreText, gIgnore)) {
		snprintf(t, sizeof(t), "off: s0ixecignore=%s is not a hex list", gIgnoreText);
		setProperty("EC filter", t);
		ecFilter = false;
		return;
	}
	if (ecGpe == 0xFFFFFFFF || !gpe0StsPort || !gpe0EnPort) { setProperty("EC filter", "waiting for the EC GPE"); return; }
	if (!gEcDev) {                                                    // the EC device, for the _Qxx replay
		if (OSString *hid = OSString::withCString("PNP0C09")) {
			if (const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane"))
				if (IORegistryIterator *it = IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively)) {
					while (IORegistryEntry *e = it->getNextObject())
						if (IOACPIPlatformDevice *ec = OSDynamicCast(IOACPIPlatformDevice, e))
							if (ec->compareName(hid, nullptr)) { ec->retain(); gEcDev = ec; break; }
					it->release();
				}
			hid->release();
		}
	}
	if (!gIoapic) {                                                   // I/O APIC 0 at 0xFEC00000 (MADT default), version check
		if (IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(0xFEC00000ULL, 0x1000, kIODirectionInOut)) {
			gIoapicMap = md->map(kIOMapInhibitCache);
			md->release();
		}
		if (gIoapicMap) {
			volatile uint32_t *io = reinterpret_cast<volatile uint32_t *>(gIoapicMap->getVirtualAddress());
			io[0] = 0x01;
			const uint32_t ver = io[4];
			// The SCI's GSI (FADT SCI_INT) must be one of I/O APIC 0's inputs.
			if ((ver & 0xFF) >= 0x11 && ((ver >> 16) & 0xFF) >= sciGsi) { gIoapic = io; gIoapicVer = ver; }
			else OSSafeReleaseNULL(gIoapicMap);
		}
	}
	const uint64_t base = rdmsr64(0x1B);
	uint32_t a = 1, b, c = 0, d;
	asm volatile("cpuid" : "+a"(a), "=b"(b), "+c"(c), "=d"(d));
	const bool mwait = (c >> 3) & 1, x2 = (base & 0x400) != 0;
	if ((base & 0x800) && mwait && !x2 && !gLapicMap)
		if (IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(base & 0xFFFFFF000ULL, 0x1000, kIODirectionInOut)) {
			gLapicMap = md->map(kIOMapInhibitCache);
			md->release();
		}
	gLapic = (!x2 && gLapicMap) ? reinterpret_cast<volatile uint32_t *>(gLapicMap->getVirtualAddress()) : nullptr;
	gEfEoi = gLapic ? reinterpret_cast<uint64_t>(gLapic) + 0xB0 : 0;
	gEcCmd = ecCmdPort;
	gEcData = ecDataPort;
	gReady = (base & 0x800) && mwait && (x2 || gLapic) && gIoapic && gEcDev;
	if (gReady && !gReplay) gReplay = thread_call_allocate(ecFilterReplay, this);
	snprintf(t, sizeof(t), "%s: EC GPE 0x%x, EC ports 0x%x/0x%x (%s), SCI GSI %u, %s, MWAIT %d, I/O APIC %d, EC device %d; ignore %s (s0ixecignore)",
	         gReady ? "on (-s0ixecfilter)" : "NOT ready", ecGpe, gEcCmd, gEcData, ecPortsFromEcdt ? "ECDT" : "default",
	         sciGsi, x2 ? "x2APIC" : "xAPIC", mwait, gIoapic != nullptr,
	         gEcDev != nullptr, gIgnoreText[0] ? gIgnoreText : "none (empty EC events only)");
	setProperty("EC filter", t);
	LOG("EC filter %s", t);
}

// Active action, interrupts off, before anything else reads the wake status.
void S0ixStandby::ecFilterLoop()
{
	gLoops = 0; gSeqN = 0; gExit = 9;
	if (!gReady || !ecFilter || ecGpe == 0xFFFFFFFF) return;
	gIoapic[0] = 0x10 + 2u * sciGsi;                                 // RTE low of the SCI's GSI (FADT SCI_INT)
	const uint8_t v = (uint8_t)(gIoapic[4] & 0xFF);
	gVector = v;
	if (v < 0x20) return;
	gSleeps++;
	const uint32_t grp = (ecGpe / 32) * 4, bit = 1u << (ecGpe % 32);
	for (;;) {
		const uint16_t pm1 = pm1StsPort ? inw(pm1StsPort) : 0;
		if (pm1 & ((1u << 8) | (1u << 10))) { gExit = 1; break; }     // PWRBTN_STS, RTC_STS
		bool other = false, ec = false;
		for (uint32_t i = 0; i + 4 <= gpe0Half; i += 4) {
			uint32_t act = inl((uint16_t)(gpe0StsPort + i)) & inl((uint16_t)(gpe0EnPort + i));
			if (i == grp) { ec = act & bit; act &= ~bit; }
			if (act) other = true;
		}
		if (other) { gExit = 2; break; }
		if (!ec) { gExit = 3; break; }
		bool wake = false, any = false;
		for (int i = 0; i < 8 && (inb(gEcCmd) & 0x20); i++) {          // SCI_EVT: read the queued events
			if (!ecWait(0x02, 0)) break;
			outb(gEcCmd, 0x84);                                       // QR_EC
			if (!ecWait(0x01, 0x01)) break;
			const uint8_t q = inb(gEcData);
			if (!q) continue;
			any = true;
			gLastQ = q;
			if (!(gQMap[q >> 5] & (1u << (q & 31)))) { gQMap[q >> 5] |= 1u << (q & 31); if (gOrderN < sizeof(gOrder)) gOrder[gOrderN++] = q; }
			const bool ign = gIgnore[q >> 5] & (1u << (q & 31));
			if (gSeqN < sizeof(gSeq)) gSeq[gSeqN++] = ign ? q : 0;
			if (ign) gQIgnored++; else wake = true;
		}
		if (!any) gEmpty++;
		if (wake) { gExit = 4; break; }
		outl((uint16_t)(gpe0StsPort + grp), bit);                    // EC GPE status: write 1 to clear
		bool others;
		const bool pend = irrHas(v, others);
		if (others) { gExit = 5; break; }
		if (pend) {
			if (!swallow(v)) { gSwallowFail++; gExit = 8; break; }
			// With EOI broadcast suppressed (SVR bit 12) the local EOI doesn't
			// reach the I/O APIC, whose Remote IRR would then block every later
			// SCI: send the directed EOI too (I/O APIC version 0x20+).
			if ((lapicRd(0xF0) & 0x1000) && (gIoapicVer & 0xFF) >= 0x20) gIoapic[0x40 / 4] = v;
			if (irrHas(v, others)) { gExit = 6; break; }
		}
		if (++gLoops >= 100000) { gExit = 7; break; }
		gLoopsTotal++;
		while (!irrAny()) {
			asm volatile(".byte 0x0f, 0x01, 0xc8" : : "a"(gMonitor), "c"(0U), "d"(0U) : "memory");   // MONITOR
			asm volatile(".byte 0x0f, 0x01, 0xc9" : : "a"(0x60U), "c"(1U) : "memory");             // MWAIT C10, IF=0 breaks
		}
	}
}

// Wake action: replay and report from a thread.
void S0ixStandby::ecFilterWake()
{
	if (ecFilter && gReplay && lastSleepType == 7) {
		uint64_t dl; clock_interval_to_deadline(300, kMillisecondScale, &dl);
		thread_call_enter_delayed(gReplay, dl);
	}
}

void S0ixStandby::ecFilterReplay(thread_call_param_t self, thread_call_param_t)
{
	S0ixStandby *me = static_cast<S0ixStandby *>(self);
	uint8_t q[32];
	const uint8_t n = gOrderN;
	for (uint8_t i = 0; i < n; i++) q[i] = gOrder[i];
	gOrderN = 0;
	for (auto &m : gQMap) m = 0;
	for (uint8_t i = 0; i < n && gEcDev; i++) {
		char name[8]; snprintf(name, sizeof(name), "_Q%02X", q[i]);
		gEcDev->evaluateObject(name);
	}
	clock_sec_t sec; clock_usec_t us; clock_get_calendar_microtime(&sec, &us);
	char h[120];
	int k = snprintf(h, sizeof(h), "#%u %02lu:%02lu:%02lu UTC %s, %u ignored wakes, queries:", gSleeps,
	                 (unsigned long)((sec / 3600) % 24), (unsigned long)((sec / 60) % 60), (unsigned long)(sec % 60),
	                 gExit < 10 ? kExit[gExit] : "?", gLoops);
	for (uint8_t i = 0; i < gSeqN && k > 0 && k < (int)sizeof(h) - 6; i++)
		k += gSeq[i] ? snprintf(h + k, sizeof(h) - (size_t)k, " %02X", gSeq[i]) : snprintf(h + k, sizeof(h) - (size_t)k, " [%02X]", gLastQ);
	if (!gSeqN && k > 0 && k < (int)sizeof(h) - 6) snprintf(h + k, sizeof(h) - (size_t)k, " none");
	snprintf(gHist[gHistN % 16], sizeof(gHist[0]), "%s", h);
	gHistN++;
	if (OSArray *a = OSArray::withCapacity(16)) {
		const uint32_t cnt = gHistN < 16 ? gHistN : 16;
		for (uint32_t j = 0; j < cnt; j++)
			if (OSString *s = OSString::withCString(gHist[(gHistN - cnt + j) % 16])) { a->setObject(s); s->release(); }
		me->setProperty("EC filter log", a);
		a->release();
	}
	char t[200];
	snprintf(t, sizeof(t), "%u sleeps, %u ignored wakes, %u queries ignored, %u empty EC events; SCI vector 0x%02x, gate hits %u%s",
	         gSleeps, gLoopsTotal, gQIgnored, gEmpty, gVector, gEfGateHits, gSwallowFail ? ", IDT copy failed" : "");
	me->setProperty("EC filter totals", t);
	LOG("EC filter: %s", h);
}
