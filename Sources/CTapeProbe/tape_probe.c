// AlphaReplica — a tape drive's presence, asked without loading anything (SPEC § 3.8).
// SPDX-License-Identifier: GPL-3.0-only
//
// LTFS loads a cartridge that sits unloaded in the drive's mouth at every mount (tape_load_tape:
// TEST UNIT READY answering "initializing command required" counts as loadable, then a SCSI LOAD).
// This probe finds the drive as LTFS's IOKit backend does (iokit_service.c: the N-th device with
// SCSITaskDeviceCategory = SCSITaskUserClientDevice and PeripheralDeviceType = sequential access),
// opens it, sends TEST UNIT READY (no data, autosense) and closes it. Unlike LTFS's iokit_open it
// sends no INQUIRY, registers no reservation key and never loads.
//
// Opening is exclusive: SCSITaskLib's plug-in opens the drive's user client with IOServiceOpen in
// IOCreatePlugInInterfaceForService, and the user client takes one opener at a time. So a drive
// another process has open (an ltfs mount, Canister, ITDT) cannot be opened (REPLICA_PROBE_NO_INTERFACE),
// and while the probe has it open, another program's open fails. For a user-client device
// ObtainExclusiveAccess is a no-op (it matters only for the services-layer interface), so it is not
// called. The window is kept short: a few milliseconds when the drive answers, `timeout_ms` per try
// at worst, and a second try only after a unit attention.

#include "tape_probe.h"

#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/scsi/SCSITaskLib.h>
#include <IOKit/scsi/SCSICmds_INQUIRY_Definitions.h>

static io_service_t find_tape(int index) {
    CFMutableDictionaryRef match = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef sub = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (match == NULL || sub == NULL) {
        if (match) CFRelease(match);
        if (sub) CFRelease(sub);
        return IO_OBJECT_NULL;
    }
    CFDictionarySetValue(sub, CFSTR(kIOPropertySCSITaskDeviceCategory), CFSTR(kIOPropertySCSITaskUserClientDevice));
    SInt32 type = kINQUIRY_PERIPHERAL_TYPE_SequentialAccessSSCDevice;
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &type);
    CFDictionarySetValue(sub, CFSTR(kIOPropertySCSIPeripheralDeviceType), n);
    CFRelease(n);
    CFDictionarySetValue(match, CFSTR(kIOPropertyMatchKey), sub);
    CFRelease(sub);
    io_iterator_t it = IO_OBJECT_NULL;
    // IOServiceGetMatchingServices consumes `match`.
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS || it == IO_OBJECT_NULL) return IO_OBJECT_NULL;
    io_service_t found = IO_OBJECT_NULL, s;
    int i = 0;
    while ((s = IOIteratorNext(it)) != IO_OBJECT_NULL) {
        if (i++ == index && found == IO_OBJECT_NULL) { found = s; continue; }
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
    return found;
}

int replica_tape_count(void) {
    int n = 0;
    while (n < 64) {
        io_service_t s = find_tape(n);
        if (s == IO_OBJECT_NULL) break;
        IOObjectRelease(s);
        n++;
    }
    return n;
}

int replica_tape_serial(int index, char *buf, int len) {
    if (buf == NULL || len <= 1) return -1;
    buf[0] = 0;
    io_service_t service = find_tape(index);
    if (service == IO_OBJECT_NULL) return -1;
    // Published by IOSCSIArchitectureModelFamily from the drive's INQUIRY (VPD page 0x80), on the
    // device or one of its parents: read from the registry, the drive is not opened.
    CFTypeRef v = IORegistryEntrySearchCFProperty(service, kIOServicePlane, CFSTR("INQUIRY Unit Serial Number"), kCFAllocatorDefault,
                                                  kIORegistryIterateRecursively | kIORegistryIterateParents);
    IOObjectRelease(service);
    if (v == NULL) return -1;
    int n = -1;
    if (CFGetTypeID(v) == CFStringGetTypeID() && CFStringGetCString((CFStringRef)v, buf, len, kCFStringEncodingUTF8)) n = (int)strlen(buf);
    else if (CFGetTypeID(v) == CFDataGetTypeID()) {
        CFIndex m = CFDataGetLength((CFDataRef)v);
        if (m > len - 1) m = len - 1;
        memcpy(buf, CFDataGetBytePtr((CFDataRef)v), (size_t)m);
        buf[m] = 0;
        n = (int)strlen(buf);
    }
    CFRelease(v);
    return n;
}

void replica_parse_sense(const uint8_t *b, int len, replica_probe_result *out) {
    out->responseCode = 0; out->senseKey = 0; out->asc = 0; out->ascq = 0;
    if (b == NULL || len < 1) return;
    uint8_t code = b[0] & 0x7F;
    switch (code) {
    case 0x70: case 0x71:   // fixed format: key in byte 2, ASC/ASCQ in bytes 12-13
        if (len < 14) return;
        out->responseCode = code; out->senseKey = b[2] & 0x0F; out->asc = b[12]; out->ascq = b[13];
        break;
    case 0x72: case 0x73:   // descriptor format: key, ASC, ASCQ in bytes 1-3
        if (len < 4) return;
        out->responseCode = code; out->senseKey = b[1] & 0x0F; out->asc = b[2]; out->ascq = b[3];
        break;
    default:                // no sense data (none returned, or not a format SPC defines)
        break;
    }
}

int replica_tape_probe(int index, int timeout_ms, replica_probe_result *out) {
    if (out == NULL) return REPLICA_PROBE_NO_DEVICE;
    memset(out, 0, sizeof(*out));
    if (index < 0) return REPLICA_PROBE_NO_DEVICE;
    if (timeout_ms <= 0) timeout_ms = 2000;
    io_service_t service = find_tape(index);
    if (service == IO_OBJECT_NULL) return REPLICA_PROBE_NO_DEVICE;

    IOCFPlugInInterface **plugin = NULL;
    SCSITaskDeviceInterface **device = NULL;
    SInt32 score = 0;
    // The exclusive open happens here: another process holding the drive makes it fail.
    IOReturn opened = IOCreatePlugInInterfaceForService(service, kIOSCSITaskDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (opened != kIOReturnSuccess || plugin == NULL) {
        out->ioReturn = opened != kIOReturnSuccess ? opened : kIOReturnError;
        IOObjectRelease(service);
        return REPLICA_PROBE_NO_INTERFACE;
    }
    HRESULT q = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOSCSITaskDeviceInterfaceID), (LPVOID *)&device);
    if (q != S_OK || device == NULL) {
        out->ioReturn = (int32_t)q;
        IODestroyPlugInInterface(plugin);
        IOObjectRelease(service);
        return REPLICA_PROBE_NO_INTERFACE;
    }
    int rc = REPLICA_PROBE_FAILED;
    SCSITaskInterface **task = (*device)->CreateSCSITask(device);
    if (task == NULL) {
        out->ioReturn = kIOReturnNoMemory;
    } else {
        SCSICommandDescriptorBlock cdb;
        memset(cdb, 0, sizeof(cdb));   // TEST UNIT READY: operation code 0x00, no data
        for (int attempt = 0; attempt < 2; attempt++) {
            SCSI_Sense_Data sense;
            SCSITaskStatus status = kSCSITaskStatus_No_Status;
            UInt64 transferred = 0;
            memset(&sense, 0, sizeof(sense));
            IOReturn r = (*task)->SetCommandDescriptorBlock(task, cdb, kSCSICDBSize_6Byte);
            if (r == kIOReturnSuccess) r = (*task)->SetTimeoutDuration(task, (UInt32)timeout_ms);
            if (r == kIOReturnSuccess) r = (*task)->ExecuteTaskSync(task, &sense, &status, &transferred);
            if (r != kIOReturnSuccess) { out->ioReturn = r; break; }
            rc = REPLICA_PROBE_OK;
            out->tries = attempt + 1;
            out->good = status == kSCSITaskStatus_GOOD;
            out->status = (int)status;
            if (status == kSCSITaskStatus_CHECK_CONDITION) replica_parse_sense((const uint8_t *)&sense, (int)sizeof(sense), out);
            else replica_parse_sense(NULL, 0, out);
            // A unit attention (power on, medium changed) is reported once: asked once more.
            int unitAttention = status == kSCSITaskStatus_CHECK_CONDITION && out->responseCode >= 0x70 && out->responseCode <= 0x73 && out->senseKey == 0x06;
            if (!unitAttention) break;
        }
        (*task)->Release(task);
    }
    (*device)->Release(device);
    IODestroyPlugInInterface(plugin);
    IOObjectRelease(service);
    return rc;
}
