// SPDX-License-Identifier: MIT
/* SSH baseline using exactly the app's two static libraries and LCD probes.
 * Run from a new, private output directory with read-only inputs in ../data. */
#import "se_bench.h"
#import "se_bridge.h"
#include "nano7_iosapp.h"
#include "nano7_link.h"
#include <sys/mman.h>
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>

static BOOL tcti;
static BOOL done;
static uint32_t b0_surf[240 * 432];
static const uint32_t *b0_lent;
static uint32_t *lend_surface(const uint32_t *fb)
{
    b0_lent = fb;
    return b0_surf;
}
static void frame(const void *pixels, int w, int h, int stride, void *ctx)
{
    (void)ctx;
    if (pixels && w == 240 && h == 432 && stride == 960) {
        if (b0_lent && pixels == b0_lent) {
            b0_lent = NULL;
            se_bench_frame(b0_surf);
        } else {
            b0_lent = NULL;
            const uint32_t *src = (const uint32_t *)pixels;
            for (int i = 0; i < 240 * 432; i++) b0_surf[i] = src[i] | 0xff000000u;
            se_bench_frame(b0_surf);
        }
    }
}
void nano_se_touch(int x, int y, int down)
{
    if (tcti) nanotcti_ios_touch(x,y,down);
    else nano_ios_touch(x,y,down);
}

static void *qemu_thread(void *arg)
{
    (void)arg;
    char *args[] = {"nano-b0","-accel",
        tcti ? "tcg,thread=single,tb-size=8" : "tcg,thread=single,tb-size=32,split-wx=on",
        "-M","nano7,bootrom=../data/vrom_skip2.bin,nand-miss=blank,nand-store=../data/nand.n7pg,state-dir=.,rtc=host",
        "-display","none",NULL};
    if (tcti) {
        nanotcti_ios_set_frame_cb(frame,NULL);
        nanotcti_ios_set_surface_cb(lend_surface);
        nanotcti_qemu_main(7,args);
    } else {
        nano_ios_set_frame_cb(frame,NULL);
        nano_ios_set_surface_cb(lend_surface);
        nano_qemu_main(7,args);
    }
    _exit(5);
    return NULL;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        setvbuf(stderr, NULL, _IONBF, 0);
        if (argc != 2 || (strcmp(argv[1],"jit") && strcmp(argv[1],"tcti"))) return 2;
        tcti = !strcmp(argv[1],"tcti");
        setenv("NANO7_NAND_OVERLAY","1",1);
        setenv("NANO7_SKIP_BOOT_STATE","1",1);
        setenv("NANO7_V7_MMUOFF_UNALIGNED","1",1);
        setenv("NANO7_OS_ALIGN_OFF","1",1);
        setenv("NANO7_PPN_GEOM","real",1);
        setenv("NANO7_AES_GID_TABLE","../data/gid.tab",1);
        setenv("NANO7_NANDC_FILE","../data/N31.bootloader.rb3",1);
        setenv("NANO7_NAND_CACHE","1",1);
        setenv("NANO7_KEEPAWAKE","0",1);
        setenv("NANO7_TEMP","24",1);
        setenv("NANO7_MEDIA",".",1);
        setenv("NANO7_LINK","file:link.shm",1);
        int fd = open("link.shm",O_CREAT|O_EXCL|O_RDWR,0600);
        if (fd < 0 || ftruncate(fd,sizeof(Nano7Link))) return 3;
        Nano7Link *link = mmap(NULL,sizeof(*link),PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
        close(fd);
        if (link == MAP_FAILED) return 4;
        [NSTimer scheduledTimerWithTimeInterval:8 repeats:YES block:^(NSTimer *timer) {
            if (link->magic == NANO7_LINK_MAGIC && link->g_screen && link->g_ack == link->h_seq) {
                link->h_cmd = NANO7_LINK_ACTIVITY;
                link->h_arg = 0;
                __atomic_store_n(&link->h_seq,link->h_seq+1,__ATOMIC_RELEASE);
            }
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"NanoB0Done"
            object:nil queue:nil usingBlock:^(NSNotification *n) { done = YES; }];
        se_bench_start(@".",tcti ? @"tcti" : @"jit",CACurrentMediaTime());
        pthread_t th;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_create(&th, &attr, qemu_thread, NULL);
        pthread_attr_destroy(&attr);
        while (!done) @autoreleasepool {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        _exit(0);
    }
}
