//
//  S0ixLpss.cpp
//  S0ixStandby: -s0ixlpssd3, Intel LPSS functions in D3hot for the Deep Idle halt (opt-in).
//
//  Linux's pmc_core S0i2.0 requirements on TGL / ADL / RPL include LPSS_PG_STS (and on the ThinkPad E16 Gen 3 also
//  IS_D3_STS cleared with it). Linux runtime-suspends the LPSS functions (intel-lpss) even while awake; under macOS the
//  I2C controllers behind VoodooI2C (touchpad) stay in D0 through Deep Idle, so LPSS power gating never happens and
//  SLP_S0 can't assert. -s0ixd3 doesn't touch them because they have a driver.
//
//  For every Intel LPSS function on bus 0 (00:15.x, 00:19.x, 00:1e.x, PCI class 0x0c80 / 0x0780) that its driver left
//  in D0, at the sleep action (Deep Idle only, after the drivers):
//    - save the config header (16 dwords) and the LPSS private registers (BAR0 + 0x200, 9 dwords, as Linux
//      intel_lpss_suspend saves them),
//    - D3hot.
//  At the wake action, before the drivers wake: D0, 10 ms, the header back if the BARs were lost, Command as it was,
//  the private registers back with the resets register (0x204) first (intel_lpss_resume: deassert reset, then the
//  saved context). The I2C controller itself is re-initialised by its driver as after any sleep.
//  "LPSS PCI PM" lists the functions; "LPSS PCI power state" the last sleep.
//
//  ThinkPad E16 Gen 3 (RPL-H, VoodooI2C on 00:15.0 / 00:15.2): LPSS_PG_STS and IS_D3_STS met at the halt, the touchpad
//  back after every wake (#7).
//
//  SPDX-License-Identifier: BSD-3-Clause
//

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r > 0) n = (n + (size_t)r < cap) ? n + (size_t)r : cap - 1;
}

void S0ixStandby::setupLpssPM()
{
	if (!lpssPM || lpssSearched) return;
	lpssSearched = true;
	OSDictionary *match = serviceMatching("IOPCIDevice");
	OSIterator *it = match ? getMatchingServices(match) : nullptr;
	OSSafeReleaseNULL(match);
	if (!it) return;
	while (OSObject *o = it->getNextObject()) {
		if (lpssCount >= kMaxLpss) break;
		IOPCIDevice *dev = OSDynamicCast(IOPCIDevice, o);
		if (!dev || dev->getBusNumber() != 0) continue;
		const uint8_t slot = dev->getDeviceNumber();
		if (slot != 0x15 && slot != 0x19 && slot != 0x1E) continue;
		const uint32_t id = dev->configRead32(kIOPCIConfigVendorID);
		const uint32_t cls = dev->configRead32(kIOPCIConfigClassCode) >> 16;
		if ((id & 0xFFFF) != 0x8086 || (cls != 0x0C80 && cls != 0x0780)) continue;
		UInt8 pm = 0;
		if (!dev->findPCICapability(kIOPCIPowerManagementCapability, &pm) || !pm) continue;
		LpssDev &l = lpss[lpssCount++];
		l = LpssDev {};
		dev->retain();
		l.dev = dev; l.pmCap = pm; l.did = (uint16_t)(id >> 16);
		l.slot = slot; l.fn = dev->getFunctionNumber();
		if (!(dev->configRead32(kIOPCIConfigBaseAddress0) & 1)) {
			l.map = dev->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0, kIOMapInhibitCache);
			if (l.map && l.map->getLength() >= 0x224)
				l.reg = reinterpret_cast<volatile uint32_t *>(l.map->getVirtualAddress());
		}
	}
	it->release();
	char buf[600]; size_t n = 0; buf[0] = 0;
	for (uint32_t k = 0; k < lpssCount && n + 1 < sizeof(buf); k++) {
		LpssDev &l = lpss[k];
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "%s00:%02x.%x 8086:%04x D%u%s%s", k ? "; " : "", l.slot, l.fn,
		      l.did, l.dev->configRead16(l.pmCap + 4) & 3, l.dev->getClient() ? " (driver)" : "", l.reg ? "" : " (no BAR0 map)"));
	}
	setProperty("LPSS PCI PM", lpssCount ? buf : "no Intel LPSS function found");
}

void S0ixStandby::lpssSleep()
{
	lpssSleepValid = false;
	if (!lpssPM || !lpssCount) return;
	lpssSleepValid = true;
	for (uint32_t k = 0; k < lpssCount; k++) {
		LpssDev &l = lpss[k];
		l.d3Set = l.privSaved = l.restored = false;
		l.pmSleep = l.dev->configRead16(l.pmCap + 4);
		if (l.pmSleep == 0xFFFF || (l.pmSleep & 3) != 0) { l.pmHalt = l.pmSleep; continue; }   // not readable / already D3
		for (uint32_t i = 0; i < 16; i++) l.cfg[i] = l.dev->configRead32((UInt8)(i * 4));
		if (l.reg && (l.cfg[1] & kIOPCICommandMemorySpace) && l.reg[0x200 / 4] != 0xFFFFFFFF) {
			for (uint32_t i = 0; i < 9; i++) l.priv[i] = l.reg[0x200 / 4 + i];
			l.privSaved = true;
		}
		l.dev->configWrite16(l.pmCap + 4, (uint16_t)((l.pmSleep & ~0x8003u) | 3u));
		l.d3Set = true;
		l.pmHalt = l.dev->configRead16(l.pmCap + 4);
	}
}

void S0ixStandby::lpssWake()
{
	if (!lpssSleepValid) return;
	for (uint32_t k = 0; k < lpssCount; k++) {
		LpssDev &l = lpss[k];
		if (!l.d3Set) continue;
		l.dev->configWrite16(l.pmCap + 4, (uint16_t)(l.dev->configRead16(l.pmCap + 4) & ~0x8003u));
		IODelay(10000);
		bool reset = false;
		for (uint32_t i = 4; i <= 9; i++) if (l.dev->configRead32((UInt8)(i * 4)) != l.cfg[i]) reset = true;
		if (reset) {
			for (uint32_t i = 4; i <= 9; i++) l.dev->configWrite32((UInt8)(i * 4), l.cfg[i]);
			l.dev->configWrite32(0x3C, l.cfg[15]);
			l.restored = true;
		}
		l.dev->configWrite16(kIOPCIConfigCommand, (uint16_t)l.cfg[1]);
		if (l.privSaved && l.reg) {
			l.reg[0x204 / 4] = l.priv[1];                               // resets deasserted first
			for (uint32_t i = 0; i < 9; i++) l.reg[0x200 / 4 + i] = l.priv[i];
		}
		l.pmWake = l.dev->configRead16(l.pmCap + 4);
		l.d3Set = false;
	}
}

// After the wake (publish): report.
void S0ixStandby::lpssLate()
{
	if (!lpssPM || !lpssCount || !lpssSleepValid) return;
	char buf[900]; size_t n = 0; buf[0] = 0;
	for (uint32_t k = 0; k < lpssCount && n + 1 < sizeof(buf); k++) {
		LpssDev &l = lpss[k];
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "%s00:%02x.%x: D%u at the sleep action, D%u during the halt%s%s",
		      k ? "; " : "", l.slot, l.fn, l.pmSleep & 3, l.pmHalt & 3, l.privSaved ? ", private registers restored" : "",
		      l.restored ? ", header restored" : ""));
	}
	setProperty("LPSS PCI power state", buf);
	LOG("LPSS %s", buf);
}
