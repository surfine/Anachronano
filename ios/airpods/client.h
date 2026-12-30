/* client.h -- the asking side of airpods.h: Settings (settings.m) and
 * NanoOnTouch4 (main.m) */
#ifndef AIRPODS_CLIENT_H
#define AIRPODS_CLIENT_H

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include "airpods.h"

#define CTL_MODE    0x0d
#define CTL_AWARE   0x28

static AirPodsShared *g_s;
static const int airpodsOrder[] = { 1, 3, 4, 2 };       /* as iOS lists them */

/* the languages this was written in; English for the others */
static NSString *airpodsText(int i)
{
    static NSString *const t[][3] = {
        { @"Noise Control", @"噪音控制", @"噪声控制" },
        { @"Off", @"關閉", @"关闭" },
        { @"Noise Cancellation", @"主動式降噪", @"降噪" },
        { @"Transparency", @"通透模式", @"通透模式" },
        { @"Adaptive", @"適應性", @"自适应" },
        { @"Conversation Awareness", @"對話感知", @"对话感知" },
        { @"Left", @"左耳", @"左耳" },
        { @"Right", @"右耳", @"右耳" },
        { @"Case", @"充電盒", @"充电盒" },
        { @"Battery", @"電量", @"电量" },
        { @"Cancel", @"取消", @"取消" },
    };
    NSString *l = [[NSLocale preferredLanguages] count] ?
                  [[NSLocale preferredLanguages] objectAtIndex:0] : @"en";

    return t[i][[l hasPrefix:@"zh-Hant"] ? 1 : [l hasPrefix:@"zh"] ? 2 : 0];
}

static void airpodsMap(void)
{
    int fd;
    void *p;

    if (g_s) {
        return;
    }
    fd = shm_open(AIRPODS_SHM, O_RDWR, 0);
    if (fd < 0) {
        return;
    }
    p = mmap(NULL, sizeof(*g_s), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p != MAP_FAILED) {
        g_s = p;
    }
}

static void airpodsAsk(int cmd, int arg)
{
    g_s->cmd = cmd;
    g_s->arg = arg;
    __atomic_store_n(&g_s->seq, g_s->seq + 1, __ATOMIC_RELEASE);
}

static BOOL airpodsReady(void)
{
    airpodsMap();
    return g_s && g_s->magic == AIRPODS_MAGIC && g_s->state == AIRPODS_READY;
}

static NSString *airpodsBattery(void)
{
    NSMutableArray *a = [NSMutableArray array];
    int32_t v[3] = { g_s->left, g_s->right, g_s->kase };
    int i;

    for (i = 0; i < 3; i++) {
        if (v[i] >= 0 && v[i] <= 100) {
            [a addObject:[NSString stringWithFormat:@"%@ %d%%", airpodsText(6 + i), v[i]]];
        }
    }
    return [a count] ? [NSString stringWithFormat:@"%@  %@", airpodsText(9),
                        [a componentsJoinedByString:@"  "]] : nil;
}

#endif
