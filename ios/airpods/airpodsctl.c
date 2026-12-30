/* airpodsctl -- what the AirPods report; airpodsctl mode 1..4; aware 1|2 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "aap.h"
#include "airpods.h"

int main(int argc, char **argv)
{
    static const char *const state[] = { "none", "connecting", "ready" };
    static const char *const mode[] = { "?", "off", "noise cancellation",
                                        "transparency", "adaptive" };
    int fd = shm_open(AIRPODS_SHM, O_RDWR, 0), i;
    AirPodsShared *s = fd < 0 ? MAP_FAILED :
        mmap(NULL, sizeof(*s), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

    if (s == MAP_FAILED || s->magic != AIRPODS_MAGIC) {
        puts("BTServer has no AirPods part loaded");
        return 1;
    }
    if (argc == 3) {
        s->cmd = !strcmp(argv[1], "mode") ? AAP_CTL_LISTENING_MODE :
                                            AAP_CTL_CONV_AWARENESS;
        s->arg = atoi(argv[2]);
        __atomic_store_n(&s->seq, s->seq + 1, __ATOMIC_RELEASE);
        for (i = 0; i < 20 && s->ack != s->seq; i++) {
            usleep(100000);
        }
        usleep(500000);
    }
    printf("%s, last error 0x%x, \"%.63s\" %.15s\nmode: %s (allowed 0x%x), "
           "conversation awareness %u\nbattery: left %d right %d case %d, "
           "ears 0x%x\n", state[s->state % 3], s->error, s->name, s->model,
           mode[s->mode % 5], s->allowed, s->aware, s->left, s->right, s->kase,
           s->ear);
    return 0;
}
