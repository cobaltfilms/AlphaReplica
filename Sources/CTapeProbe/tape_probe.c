// AlphaReplica — a tape drive's presence, asked without loading anything (SPEC § 3.8).
// SPDX-License-Identifier: GPL-3.0-only
//
// LTFS loads a cartridge that sits unloaded in the drive's mouth at every mount (tape_load_tape:
// TEST UNIT READY answering "initializing command required" counts as loadable, then a SCSI LOAD).
// This probe finds the drive as LTFS's IOKit backend does (iokit_service.c: the N-th device with
// SCSITaskDeviceCategory = SCSITaskUserClientDevice and PeripheralDeviceType = sequential access),
// takes its exclusive access for one command, sends TEST UNIT READY (no data, autosense), and gives
// the access back. Unlike LTFS's iokit_open it sends no INQUIRY, registers no reservation key and
// never loads.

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

int replica_tape_probe(int index, replica_probe_result *out) {
    if (out == NULL || index < 0) return REPLICA_PROBE_NO_DEVICE;
    memset(out, 0, sizeof(*out));
    io_service_t service = find_tape(index);
    if (service == IO_OBJECT_NULL) return REPLICA_PROBE_NO_DEVICE;

    IOCFPlugInInterface **plugin = NULL;
    SCSITaskDeviceInterface **device = NULL;
    SInt32 score = 0;
    int rc = REPLICA_PROBE_NO_INTERFACE;
    if (IOCreatePlugInInterfaceForService(service, kIOSCSITaskDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score) != kIOReturnSuccess || plugin == NULL) {
        IOObjectRelease(service);
        return rc;
    }
    if ((*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOSCSITaskDeviceInterfaceID), (LPVOID *)&device) != S_OK || device == NULL) {
        IODestroyPlugInInterface(plugin);
        IOObjectRelease(service);
        return rc;
    }
    IOReturn access = (*device)->ObtainExclusiveAccess(device);
    if (access != kIOReturnSuccess) {
        rc = access == kIOReturnBusy ? REPLICA_PROBE_BUSY : REPLICA_PROBE_FAILED;
    } else {
        rc = REPLICA_PROBE_FAILED;
        SCSITaskInterface **task = (*device)->CreateSCSITask(device);
        if (task != NULL) {
            SCSICommandDescriptorBlock cdb;
            memset(cdb, 0, sizeof(cdb));   // TEST UNIT READY: operation code 0x00, no data
            for (int attempt = 0; attempt < 3; attempt++) {
                SCSI_Sense_Data sense;
                SCSITaskStatus status = kSCSITaskStatus_No_Status;
                UInt64 transferred = 0;
                memset(&sense, 0, sizeof(sense));
                if ((*task)->SetCommandDescriptorBlock(task, cdb, kSCSICDBSize_6Byte) != kIOReturnSuccess) break;
                (*task)->SetTimeoutDuration(task, 10000);
                if ((*task)->ExecuteTaskSync(task, &sense, &status, &transferred) != kIOReturnSuccess) break;
                rc = REPLICA_PROBE_OK;
                out->good = status == kSCSITaskStatus_GOOD;
                out->status = (int)status;
                out->senseKey = sense.SENSE_KEY & kSENSE_KEY_Mask;
                out->asc = sense.ADDITIONAL_SENSE_CODE;
                out->ascq = sense.ADDITIONAL_SENSE_CODE_QUALIFIER;
                // A unit attention (power on, medium changed) is reported once: asked again.
                if (out->good || status != kSCSITaskStatus_CHECK_CONDITION || out->senseKey != 0x06) break;
            }
            (*task)->Release(task);
        }
        (*device)->ReleaseExclusiveAccess(device);
    }
    (*device)->Release(device);
    IODestroyPlugInInterface(plugin);
    IOObjectRelease(service);
    return rc;
}
