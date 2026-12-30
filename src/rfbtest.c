// SPDX-License-Identifier: MIT
/* Host-side smoke test for the RFB client: connect, pump, dump a PPM. */
#include "rfb.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int frames;
static int want = 3;
static char out[256];

static void on_frame(void *ud, const uint8_t *px, int w, int h)
{
    FILE *f;
    int i, n = w * h;
    (void)ud;
    frames++;
    if (frames < want) {
        return;
    }
    snprintf(out, sizeof(out), "/tmp/nano_frame_%dx%d.ppm", w, h);
    f = fopen(out, "wb");
    if (!f) {
        return;
    }
    fprintf(f, "P6\n%d %d\n255\n", w, h);
    for (i = 0; i < n; i++) {
        fwrite(px + i * 4, 1, 3, f);
    }
    fclose(f);
    printf("frame %d saved to %s (%dx%d)\n", frames, out, w, h);
    fflush(stdout);
}

int main(int argc, char **argv)
{
    rfb_t *r;
    int port = argc > 1 ? atoi(argv[1]) : 5905;
    int i;

    if (argc > 2) {
        want = atoi(argv[2]);
    }
    r = rfb_open("127.0.0.1", port, 1);
    if (!r) {
        fprintf(stderr, "rfb_open failed\n");
        return 1;
    }
    printf("connected: %dx%d\n", rfb_width(r), rfb_height(r));
    rfb_set_frame_cb(r, on_frame, NULL);
    for (i = 0; i < 600 && frames < want; i++) {
        if (rfb_pump(r) < 0) {
            fprintf(stderr, "rfb_pump failed at %d\n", i);
            break;
        }
    }
    /* nudge the pointer and a key so a real update is guaranteed */
    rfb_pointer(r, 1, 120, 200);
    rfb_pointer(r, 0, 120, 200);
    rfb_key(r, 1, 'h');
    rfb_key(r, 0, 'h');
    for (i = 0; i < 50 && frames < want + 1; i++) {
        if (rfb_pump(r) < 0) {
            break;
        }
    }
    rfb_close(r);
    printf("frames=%d\n", frames);
    return frames > 0 ? 0 : 1;
}
