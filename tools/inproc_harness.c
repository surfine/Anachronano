// SPDX-License-Identifier: MIT
/* macOS-only check that QEMU can run on a background thread inside a process
 * (the architecture the iOS in-process app uses).  Run with the same nano7
 * arguments the app would use; it then connects over VNC and reports a frame. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "rfb.h"

extern int nano_qemu_entry(int argc, char **argv);
static int g_argc;
static char **g_argv;

static void *qemu_thread(void *p)
{
    (void)p;
    return (void *)(long)nano_qemu_entry(g_argc, g_argv);
}

static int frames;
static void on_frame(void *ud, const uint8_t *px, int w, int h)
{
    (void)ud; (void)px;
    printf("frame %d %dx%d\n", ++frames, w, h);
}

int main(int argc, char **argv)
{
    pthread_t t;
    rfb_t *r;

    g_argc = argc;
    g_argv = argv;
    if (pthread_create(&t, NULL, qemu_thread, NULL) != 0) {
        printf("pthread_create failed\n");
        return 1;
    }
    sleep(6);
    r = rfb_open("127.0.0.1", 5915, 1);
    if (!r) {
        printf("rfb_open failed\n");
        return 1;
    }
    printf("connected %dx%d\n", rfb_width(r), rfb_height(r));
    rfb_set_frame_cb(r, on_frame, NULL);
    for (int i = 0; i < 200 && frames < 1; i++) {
        if (rfb_pump(r) < 0) {
            break;
        }
    }
    printf(frames ? "INPROC_OK\n" : "INPROC_NO_FRAME\n");
    return frames ? 0 : 1;
}
