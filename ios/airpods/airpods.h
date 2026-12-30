/* airpods.h -- what the BTServer part (btserver.c) shares with whoever shows
 * the AirPods or switches their listening mode: POSIX shared memory */
#ifndef AIRPODS_H
#define AIRPODS_H

#include <stdint.h>

#define AIRPODS_SHM   "/touch4.airpods"
#define AIRPODS_MAGIC 0x31504154u

enum { AIRPODS_NONE, AIRPODS_CONNECTING, AIRPODS_READY };
/* requests: the number of an AAP control command and its value */
typedef struct {
    uint32_t magic;
    uint32_t state;             /* AIRPODS_* */
    uint32_t change;            /* + 1 with every change below */
    uint32_t mode;              /* 1 off, 2 noise cancellation, 3 transparency,
                                 * 4 adaptive, 0 not known yet */
    uint32_t allowed;           /* bit 0 .. 3: the modes the device has */
    uint32_t aware;             /* conversation awareness: 1 on, 2 off, 0 ? */
    int32_t left, right, kase;  /* battery %, -1 unknown */
    uint32_t ear;               /* primary | secondary << 8 (aap_ear_state_t) */
    int32_t error;              /* the last L2CAP status that was not 0 */
    uint8_t addr[8];            /* its Bluetooth address, first byte first */
    char name[64];
    char model[16];
    uint32_t seq, cmd, arg;     /* written by the asking side, seq last */
    uint32_t ack;
} AirPodsShared;

#endif
