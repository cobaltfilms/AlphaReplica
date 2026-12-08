// AlphaReplica — a tape drive's presence, asked without loading anything (SPEC § 3.8).
// SPDX-License-Identifier: GPL-3.0-only
#ifndef REPLICA_TAPE_PROBE_H
#define REPLICA_TAPE_PROBE_H

#include <stdint.h>

/// What TEST UNIT READY answered: the last try (a second try is made only after a unit attention).
typedef struct {
    /// 1: the command completed with GOOD status (a cartridge is loaded and ready).
    int good;
    /// SCSITaskLib's task status of the last try: the SCSI status byte when the command completed
    /// (0x00 GOOD, 0x02 CHECK CONDITION, 0x08 BUSY, 0x18 RESERVATION CONFLICT…), else the service
    /// failure IOKit gives in its place (0x01 timeout, 0x03 not responding, 0x04 not present, 0x05
    /// delivery failure; 0x02 also stands for a protocol timeout, told apart by the missing sense).
    int status;
    /// The autosense data's response code (byte 0, bits 6-0): 0x70/0x71 fixed format, 0x72/0x73
    /// descriptor format; anything else (0 included) means no sense data came back.
    uint8_t responseCode;
    /// Sense key, ASC and ASCQ, read where the response code's format puts them (fixed: bytes 2,
    /// 12, 13; descriptor: bytes 1, 2, 3). Zero when there is no sense data.
    uint8_t senseKey;
    uint8_t asc;
    uint8_t ascq;
    /// How many times TEST UNIT READY was sent (1 or 2).
    int tries;
    /// IOKit's own answer when the probe could not open the drive or run the task (0 otherwise).
    int32_t ioReturn;
} replica_probe_result;

/// The probe's own outcome. Anything but REPLICA_PROBE_OK means the drive did not say what it holds.
enum {
    REPLICA_PROBE_OK = 0,
    /// No sequential-access (tape) device at that index: the IOKit order LTFS's `devname=N` uses.
    REPLICA_PROBE_NO_DEVICE = -1,
    /// The drive could not be opened: SCSITaskLib opens the drive's user client exclusively in
    /// IOCreatePlugInInterfaceForService (IOServiceOpen), so this is what a drive another process
    /// has open — an ltfs mount, Canister, ITDT — answers (ioReturn says which error). Nothing was sent.
    REPLICA_PROBE_NO_INTERFACE = -2,
    /// The drive was opened but the task could not be created or run (ioReturn says why).
    REPLICA_PROBE_FAILED = -4,
};

/// Sends TEST UNIT READY to the `index`-th tape drive IOKit lists, and nothing else: no LOAD, no
/// reservation, no mode change. The drive is open (exclusively, as SCSITaskLib opens it) only for
/// the command: at most `timeout_ms` per try, a second try only after a unit attention.
int replica_tape_probe(int index, int timeout_ms, replica_probe_result *out);

/// Reads sense key, ASC and ASCQ from autosense data where its response code's format puts them
/// (fixed 0x70/0x71: bytes 2, 12, 13; descriptor 0x72/0x73: bytes 1, 2, 3) into `out`; any other
/// response code, or too few bytes, leaves them all zero (no sense data).
void replica_parse_sense(const uint8_t *bytes, int len, replica_probe_result *out);

/// How many tape drives IOKit lists, in the order `replica_tape_probe` and LTFS number them. No
/// drive is opened.
int replica_tape_count(void);

/// The `index`-th tape drive's serial number as macOS's registry has it (INQUIRY Unit Serial Number),
/// into `buf` (NUL-terminated): its length, or -1 when not found. No drive is opened.
int replica_tape_serial(int index, char *buf, int len);

#endif
