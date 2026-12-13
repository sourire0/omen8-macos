#include <mach/mach_time.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOService.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <libkern/c++/OSSerialize.h>
#include <i386/cpuid.h>
#include <i386/proc_reg.h>
#include "gate.h"

// No PCI config writes, force-wake, or user-supplied offsets.
static bool sample(void *, void *, OSSerialize *stream) {
    UInt64 out[3] = {};
    IORegistryEntry *entry = IORegistryEntry::fromPath("/PC00@0/IGPU@2", gIODTPlane);
    auto pci = OSDynamicCast(IOPCIDevice, entry);
    UInt32 id[4]{};
    do_cpuid(1,id);
    if (pci && !pci->isInactive() && pci->getPowerState() >= 2 &&
        !(id[2] & (1u<<31)) && (id[3]&32) &&
        ((id[0]&0xf0ff0)==0x906a0 || (id[0]&0xf0ff0)==0xa0650) &&
        pci->configRead32(0)==0x46a68086 && (pci->configRead16(4)&2)) {
        auto map = pci->mapDeviceMemoryWithRegister(0x10, kIOMapReadOnly);
        if (map && map->getLength() >= 0x1381bc && map->getVirtualAddress()) {
            auto base = map->getVirtualAddress();
            UInt64 ticks = *reinterpret_cast<volatile UInt64 *>(base+0x138190);
            UInt32 temp = *reinterpret_cast<volatile UInt32 *>(base+0x1381b8);
            UInt32 tj = (rdmsr64(0x1a2)>>16)&255, delta=(temp>>16)&255;
            if ((temp>>31) && tj>=60 && tj<=125 && delta<tj) out[2]=tj-delta;
            do_cpuid(0x15,id);
            if (ticks && ticks!=~0ULL && (id[2]==24000000 || id[2]==19200000 || id[2]==38400000)) {
                out[0]=ticks; out[1]=id[2];
            }
        }
        if (map) map->release();
    }
    if (entry) entry->release();
    auto data=OSData::withBytes(out,sizeof(out));
    if (!data) return false;
    bool ok=data->serialize(stream);
    data->release();
    return ok;
}

class OmenGT : public IOService {
    OSDeclareDefaultStructors(OmenGT)
public:
    IOTimerEventSource *timer=nullptr;
    IOWorkLoop *loop=nullptr;
    void readPin(IOACPIPlatformDevice *bridge,const char *name,const char *key) {
        OSObject *obj=nullptr;
        IOReturn status=bridge->evaluateObject(name,&obj);
        auto pair=OSDynamicCast(OSArray,obj);
        if (status==kIOReturnSuccess && pair && pair->getCount()==2) {
            auto pad=OSDynamicCast(OSNumber,pair->getObject(0));
            auto polarity=OSDynamicCast(OSNumber,pair->getObject(1));
            if (pad && polarity && pad->unsigned32BitValue()!=0 &&
                pad->unsigned32BitValue()!=0xffffffff && polarity->unsigned64BitValue()<=1) {
                OSObject *args[]={pad};
                UInt32 level=2;
                status=bridge->evaluateInteger("\\_SB.GGOV",&level,args,1);
                if (status==kIOReturnSuccess && level<=1)
                    setProperty(key,level==polarity->unsigned32BitValue());
            }
        }
        if (obj) obj->release();
    }
    static void inspectPins(OSObject *owner,IOTimerEventSource *) {
        auto self=OSDynamicCast(OmenGT,owner);
        if (!self || self->isInactive() ||
            IORegistryEntry::getRegistryRoot()->getProperty("omen-xe-active-v1")!=kOSBooleanTrue) return;
        auto entry=IORegistryEntry::fromPath("IOACPIPlane:/_SB/PC00@0/PEG1@10000");
        auto bridge=OSDynamicCast(IOACPIPlatformDevice,entry);
        if (bridge) {
            self->readPin(bridge,"PWRG","OmenPowerEnable");
            self->readPin(bridge,"RSTG","OmenResetAsserted");
            UInt32 value=2;
            if (bridge->evaluateInteger("PSTA",&value)==kIOReturnSuccess && value<=1)
                self->setProperty("OmenFirmwareOn",value==1);
        }
        if (entry) entry->release();
        self->setProperty("OmenBridgeFound",bridge!=nullptr);
    }
    void stop(IOService *p) override {
        if (timer) {
            timer->cancelTimeout();
            loop->removeEventSource(timer);
            timer->release();
            timer=nullptr;
        }
        if (loop) { loop->release(); loop=nullptr; }
        IOService::stop(p);
    }
    bool start(IOService *provider) override {
        if (!IOService::start(provider)) return false;
        auto s=OSSerializer::forTarget(nullptr,sample,nullptr);
        if (!s) return false;
        bool ok=setProperty("GTSample",s);
        s->release();
        if (ok) {
            loop=IOWorkLoop::workLoop();
            if (loop) timer=IOTimerEventSource::timerEventSource(this,inspectPins);
            if (timer && loop->addEventSource(timer)!=kIOReturnSuccess) {
                timer->release(); timer=nullptr;
            }
            if (timer) timer->setTimeoutMS(45000);
            registerService();
        }
        return ok;
    }
};
OSDefineMetaClassAndStructors(OmenGT,IOService)

// Reserve both functions only in the same latched boot mode as NullMoth.
static bool matchesData(IORegistryEntry *p,const char *key,const void *v,unsigned n) {
    if (!p) return false;
    OSObject *raw=p->copyProperty(key);
    auto d=OSDynamicCast(OSData,raw);
    bool ok=d && d->isEqualTo(v,n);
    if (raw) raw->release();
    return ok;
}
class OmenEarlyXe : public IOService {
    OSDeclareDefaultStructors(OmenEarlyXe)
    IONotifier *subscription=nullptr;
    static bool published(void *target,void *,IOService *p,IONotifier *) {
        auto gpu=OSDynamicCast(IOPCIDevice,p);
        if (!gpu || gpu->getBusNumber()!=1 || gpu->getDeviceNumber()!=0 ||
            gpu->getFunctionNumber()!=0) return true;
        const UInt32 nv=0x10de,rtx=0x2520,vga=0x030000;
        if (!matchesData(p,"vendor-id",&nv,4) || !matchesData(p,"device-id",&rtx,4)) return true;
        auto self=static_cast<OmenEarlyXe *>(target);
        self->setProperty("OmenXeNotifyTicks",mach_absolute_time(),64);
        auto opt=IORegistryEntry::fromPath("/options",gIODTPlane);
        bool requested=matchesData(opt,"omen-xe-mode","XE1",3);
        if (opt) opt->release();
        if (!requested) return true;
        auto ig=IORegistryEntry::fromPath("/PC00@0/IGPU@2",gIODTPlane);
        const UInt32 xe=0x46a6;
        bool ready=matchesData(ig,"device-id",&xe,4);
        if (ig) ig->release();
        if (!ready || IORegistryEntry::getRegistryRoot()->getProperty("omen-xe-active-v1")==kOSBooleanFalse)
            return true;
        if (matchesData(p,"class-code",&vga,4)) {
            UInt32 other=0xff0000;
            bool changed=p->setProperty("class-code",&other,4);
            self->setProperty("OmenXeClassChanged",changed);
        }
        return true;
    }
public:
    bool start(IOService *p) override {
        if (!IOService::start(p)) return false;
        auto match=serviceMatching("IOPCIDevice");
        if (!match) return false;
        setProperty("OmenXeStartTicks",mach_absolute_time(),64);
        subscription=addMatchingNotification(gIOPublishNotification,match,published,this,nullptr,900000);
        match->release();
        if (!subscription) return false;
        registerService();
        return true;
    }
    void stop(IOService *p) override {
        if (subscription) { subscription->remove(); subscription=nullptr; }
        IOService::stop(p);
    }
};
OSDefineMetaClassAndStructors(OmenEarlyXe,IOService)

class OmenXeReserve : public IOService {
    OSDeclareDefaultStructors(OmenXeReserve)
public:
    IOService *probe(IOService *p,SInt32 *score) override {
        auto pci=OSDynamicCast(IOPCIDevice,p);
        if (!pci || pci->getBusNumber()!=1 || pci->getDeviceNumber()!=0 ||
            pci->getFunctionNumber()>1) return nullptr;
        auto options=IORegistryEntry::fromPath("/options",gIODTPlane);
        if (!options) return nullptr;
        bool xe=omenXeOnly(options);
        options->release();
        if (!xe || !IOService::probe(p,score)) return nullptr;
        // Classify the reserved VGA function during matching, before start.
        if (pci && pci->getFunctionNumber()==0) {
            OSObject *raw=p->copyProperty("class-code");
            auto cls=OSDynamicCast(OSData,raw);
            const UInt32 vga=0x030000, other=0xff0000;
            if (cls && cls->isEqualTo(&vga,sizeof(vga)))
                p->setProperty("class-code", (void *)&other, sizeof(other));
            if (raw) raw->release();
        }
        return this;
    }
    bool start(IOService *p) override {
        if (!IOService::start(p)) return false;
        // Reservation services never touch the device. Release their demand
        // for parent power without overriding the PCI bus driver's policy.
        static IOPMPowerState states[2] = {
            {1,0,0,0,0,0,0,0,0,0,0,0},
            {1,kIOPMPowerOn,kIOPMPowerOn,kIOPMPowerOn,0,0,0,0,0,0,0,0}
        };
        PMinit();
        p->joinPMtree(this);
        IOReturn result=registerPowerDriver(this,states,2);
        if (result==kIOReturnSuccess) result=changePowerStateToPriv(0);
        setProperty("OmenIdleRequestAccepted",result==kIOReturnSuccess);
        registerService();
        return true;
    }
    unsigned long initialPowerStateForDomainState(IOPMPowerFlags) override { return 0; }
    IOReturn setPowerState(unsigned long state,IOService *device) override {
        if (device!=this || state>1) return kIOReturnBadArgument;
        return IOPMAckImplied;
    }
    void stop(IOService *p) override {
        PMstop();
        IOService::stop(p);
    }
};
OSDefineMetaClassAndStructors(OmenXeReserve,IOService)
#include <mach/kmod.h>

static kern_return_t muxModuleStart(kmod_info_t *, void *)
{
    return KERN_SUCCESS;
}

static kern_return_t muxModuleStop(kmod_info_t *, void *)
{
    return KERN_SUCCESS;
}

extern "C" {
KMOD_EXPLICIT_DECL(local.omen.GT, "1.0.7", muxModuleStart, muxModuleStop)
}
