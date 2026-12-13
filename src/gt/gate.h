// OMEN 8A13: latch the preference once, before any display probes attach.
// Unknown values or missing integrated graphics leave normal probing intact.
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSBoolean.h>
static inline bool omenXeOnly(IORegistryEntry *options)
{
    IORegistryEntry *root = IORegistryEntry::getRegistryRoot();
    if (!root) return false;
    const char *key = "omen-xe-active-v1";
    if (OSObject *v = root->copyProperty(key)) {
        const bool active = v == kOSBooleanTrue;
        v->release();
        return active;
    }
    OSObject *o = options->copyProperty("omen-xe-mode");
    OSData *data = OSDynamicCast(OSData, o);
    bool active = data && data->isEqualTo("XE1", 3);
    if (o) o->release();
    if (active) {
        IORegistryEntry *igpu = IORegistryEntry::fromPath("/PC00@0/IGPU@2", gIODTPlane);
        OSObject *id = igpu ? igpu->copyProperty("device-id") : nullptr;
        OSData *dev = OSDynamicCast(OSData, id);
        const UInt32 xe = 0x46a6;
        active = dev && dev->isEqualTo(&xe, sizeof(xe));
        if (id) id->release();
        if (igpu) igpu->release();
    }
    root->setProperty(key, active ? kOSBooleanTrue : kOSBooleanFalse);
    return active;
}

