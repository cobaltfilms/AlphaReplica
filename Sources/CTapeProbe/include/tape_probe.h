// AlphaReplica — a tape drive's presence, asked without loading anything (SPEC § 3.8).
// SPDX-License-Identifier: GPL-3.0-only
#ifndef REPLICA_TAPE_PROBE_H
#define REPLICA_TAPE_PROBE_H

#include <stdint.h>

/// What one TEST UNIT READY answered (after up to three tries while the drive reports a unit attention).
typedef struct {
    /// 1: the command completed with GOOD status (a cartridge is loaded and ready).
    int good;
    /// The SCSI status byte when not GOOD (0x02: CHECK CONDITION), and the autosense data.
    int status;
    uint8_t senseKey;
    uint8_t asc;
    uint8_t ascq;
} replica_probe_result;

/// The probe's own outcome.
enum {
    REPLICA_PROBE_OK = 0,
    /// No sequential-access (tape) device at that index: the IOKit order LTFS's `devname=N` uses.
    REPLICA_PROBE_NO_DEVICE = -1,
    /// The device's SCSI task interface could not be created.
    REPLICA_PROBE_NO_INTERFACE = -2,
    /// Another process holds the device's exclusive access (an ltfs, Canister): nothing was sent.
    REPLICA_PROBE_BUSY = -3,
    /// The task could not be created or run.
    REPLICA_PROBE_FAILED = -4,
};

/// Sends TEST UNIT READY to the `index`-th tape drive IOKit lists, and nothing else: no LOAD, no
/// reservation, no mode change. Takes the device's exclusive access for the few milliseconds of the
/// command and gives it back; refuses (`REPLICA_PROBE_BUSY`) when another process has it.
int replica_tape_probe(int index, replica_probe_result *out);

#endif
