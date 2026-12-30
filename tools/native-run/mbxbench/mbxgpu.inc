/* mbxgpu 4 -- the GPU helper of the native-run emulator (see the "GPU
 * rasterizer" section of nano7_mbxr.c).  The emulator starts it with a socket
 * on fd 3 and the shared memory on fd 4; the argument says so (older ones gave
 * a name instead).  The helper maps the memory, makes its GL context and sends
 * 1 (0: failed).  Then, for each byte 1 it reads, it draws the scene packet at
 * GLES_SHM_IN, puts the frame at GLES_SHM_OUT and answers 1 (drawn) or 2 (not
 * drawn).  A byte 0 only asks it to get ready now.  It exits when the socket
 * closes, i.e. when the emulator is gone.
 *
 * Getting ready takes ~0.2 s of CPU, so the helper does it at a low priority;
 * a byte 0 (a scene is waiting) ends that.
 *
 * SIGALRM ends a helper whose drawing hangs: the emulator gives up after 3 s
 * (GLES_SCENE_MS), and nothing else would stop it once the emulator is gone. */
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <mach/mach.h>

static int io(bool wr, uint8_t *c)
{
    for (;;) {
        ssize_t k = wr ? write(3, c, 1) : read(3, c, 1);

        if (k == 1) return 1;
        if (k < 0 && errno == EINTR) continue;
        return 0;
    }
}

static void importance(int v)
{
    thread_precedence_policy_data_t p = { v };

    thread_policy_set(mach_thread_self(), THREAD_PRECEDENCE_POLICY, (thread_policy_t)&p,
                      THREAD_PRECEDENCE_POLICY_COUNT);
}

/* no more low priority once the emulator has written (or is gone) */
static void hurry_if_asked(void)
{
    struct timeval tv = { 0, 0 };
    fd_set f;

    FD_ZERO(&f);
    FD_SET(3, &f);
    if (select(4, &f, NULL, NULL, &tv) > 0) importance(0);
}

/* the first scene would pay for the shader compiler, the driver's first draw,
 * the frame's storage and the shared memory's pages (~80 ms): draw one like
 * the screen transitions' (an opaque picture, a depth clear, a blended
 * picture over it) and one plain triangle */
static void warm_up(uint8_t *in, uint32_t *out)
{
    enum { W = 240, H = 432, TW = W + 2, TH = H + 2 };
    static const uint32_t w2[] = { 0xd6887610, 0x86084610 };
    v0_GlesPkt *p = (v0_GlesPkt *)in;
    MbxTri *t = (MbxTri *)(p + 1);
    int32_t *ix;
    uint8_t *at;
    int i, k;

    for (i = 0; i < 2; i++) {
        v0_gles_prog(w2[i], 0, GF_TEX0 | GF_ACMP(7));
        hurry_if_asked();
    }
    v0_gles_prog(0, 0, GF_ACMP(7));
    hurry_if_asked();
    v0_gles_prog(0, 0, GF_DEPTH_ONLY);
    hurry_if_asked();
    *p = (v0_GlesPkt) { .magic = GLES_MAGIC, .W = W, .H = H, .ntri = 5, .ntex = 2, .uniform = 1 };
    memset(t, 0, 5 * sizeof(*t));
    for (i = 0; i < 5; i++) {
        for (k = 0; k < 3; k++) {
            MbxVtx *v = &t[i].v[k];

            v->x = k == 1 ? 2 * W : 0; v->y = k == 2 ? 2 * H : 0;
            v->u = k == 1 ? 2 : 0; v->v = k == 2 ? 2 : 0;
            v->iw = v->c[0] = v->c[1] = v->c[2] = v->c[3] = 1;
        }
        t[i].isp = i == 3 ? 4u << 29 | 5u << 26 | 7u << 9 | ISP_NO_ZWRITE : 1u << 29 | 7u << 9;
        t[i].atest = 7u << 29;
    }
    t[1].no_depth_test = t[2].no_depth_test = t[4].no_depth_test = true;
    t[2].depth_only = true;
    ix = (int32_t *)(t + 5);
    for (i = 0; i < 10; i++) ix[i] = -1;
    ix[2] = 0;                  /* triangle 1: the opaque picture */
    ix[6] = 1;                  /* triangle 3: the blended one */
    at = (uint8_t *)(ix + 10);
    for (i = 0; i < 2; i++) {
        v0_GlesTexHdr *h = (v0_GlesTexHdr *)at;

        *h = (v0_GlesTexHdr) { .linear = i, .clamp_s = 1, .clamp_t = 1, .nl = 1, .w = 2048, .h = 2048,
                               .x1 = TW - 1, .y1 = TH - 1, .w2 = w2[i] };
        at += sizeof(*h) + TW * TH * 4;
    }
    v0_gles_draw(in, out);
}

int main(int argc, char **argv)
{
    uint8_t *shm = MAP_FAILED, c;

    if (argc > 1 && !strcmp(argv[1], "4")) {
        shm = mmap(NULL, GLES_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, 4, 0);
        close(4);
    }
    c = shm != MAP_FAILED;
    alarm(60);
    importance(-20);
    hurry_if_asked();
    c = c && v0_gles_init() ? 1 : 0;
    if (c) {
        hurry_if_asked();
        warm_up(shm + GLES_SHM_IN, (uint32_t *)(shm + GLES_SHM_OUT));
        importance(0);
    }
    if (!c) fprintf(stderr, "[mbxgpu] cannot start (shared memory %s)\n", shm == MAP_FAILED ? "missing" : "ok");
    alarm(0);
    if (!io(true, &c) || !c) return 1;
    while (io(false, &c)) {
        if (!c) continue;       /* ready already */
        alarm(10);
        c = v0_gles_draw(shm + GLES_SHM_IN, (uint32_t *)(shm + GLES_SHM_OUT)) ? 1 : 2;
        alarm(0);
        if (!io(true, &c)) break;
    }
    return 0;
}
