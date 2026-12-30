/* btserver.c against a stand-in for BTServer's L2CAP: cc -I.. test_btserver.c ../aap.c */
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#define FN(i, type) ((type)fake[i])
static void *fake[8];
static int plays, pauses;
#define MEDIA(on) (*((on) ? &plays : &pauses) += 1)
#include "../btserver.c"

static void (*timer)(void *);
static int connects, closes, connect_error, sends, refuse, origs;
static unsigned due;
static u8 sent[16][64];
static int sentlen[16];
static ConnectCfm cfm; static DisconnectInd disc; static RecvInd recv_; static WriteCfm wcfm;

static int f_connect(ConnectCfm c, DisconnectInd d, RecvInd r, u16 psm, const u8 *bd,
                     const L2cfg *l, u16 *cid, const SecSvc *s)
{
    assert(psm == 0x1001 && l->mtu == 672 && s->type == 0x00100003);
    connects++; cfm = c; disc = d; recv_ = r;
    if (connect_error) { return connect_error; }
    *cid = 0x41; return 0;
}
static int f_send(WriteCfm w, u16 cid, const u8 *bd, const void *p, u16 n)
{
    assert(cid == 0x41 && !wcfm);
    if (refuse) { return 0x19a; }
    memcpy(sent[sends], p, n); sentlen[sends++] = n; wcfm = w; return 0;
}
static int f_close(u16 cid) { closes++; disc(cid, 0x1b4); return 0; }
static void *f_acl(const u8 *bd) { return fake; }
static int f_timer(void (*f)(void *), void *a, u16 t, uint32_t *id) { assert(!timer); timer = f; due = t; return 0; }
static int f_orig(const u8 *bd, int st) { origs++; return 7; }
static void run(void) { void (*t)(void *) = timer; assert(t); timer = NULL; t(NULL); }
static void written(void) { WriteCfm w = wcfm; assert(w); wcfm = NULL; w(0x41, NULL, 0, 0); }

int main(void)
{
    static AirPodsShared mem;
    const u8 bd[6] = { 1, 2, 3, 4, 5, 6 };
    void *f[] = { f_connect, f_send, f_close, f_acl, f_timer, f_orig, f_orig };
    u8 mode[] = { 4, 0, 4, 0, 9, 0, 0x0d, 3, 0, 0, 0 };
    u8 batt[] = { 4, 0, 4, 0, 4, 0, 2, 2, 1, 80, 2, 1, 4, 1, 77, 1, 1 };
    int i;

    memcpy(fake, f, sizeof(f));
    shm = &mem;
    set_state(AIRPODS_NONE);

    /* an ordinary headset: three refusals, then quiet */
    assert(a2dp_connected(bd, 0) == 7 && due == 15);
    for (i = 0; i < 3; i++) { run(); assert(connects == i + 1); cfm(0x41, 0, 0, 0x1d3); }
    run(); assert(connects == 3 && !timer && mem.state == AIRPODS_NONE && mem.error == 0x1d3);
    assert(a2dp_gone(bd, 0) == 7 && !closes);
    /* a failed A2DP connection does nothing */
    a2dp_connected(bd, 5); assert(!timer);

    /* AirPods */
    a2dp_connected(bd, 0); run(); assert(connects == 4 && mem.state == AIRPODS_CONNECTING);
    cfm(0x41, 672, 672, 0);
    assert(sends == 1 && sentlen[0] == 16 && sent[0][0] == 0 && sent[0][2] == 4 && mem.state == AIRPODS_READY);
    run(); assert(sends == 1);                  /* the hello is not confirmed yet */
    written(); run(); assert(sends == 2 && sent[1][4] == 0x0f);
    written(); refuse = 1; run(); assert(sends == 2); refuse = 0;
    run(); assert(sends == 3 && sent[2][4] == 0x4d);
    written(); run(); assert(sends == 3);
    recv_(0x41, mode, sizeof(mode)); assert(mem.mode == 3 && mem.allowed == 0x0f);
    recv_(0x41, batt, sizeof(batt)); assert(mem.right == 80 && mem.left == 77 && mem.kase == -1);
    recv_(0x41, mode, 3); recv_(0x41, mode, 0);  /* cut short */
    recv_(0x99, mode, sizeof(mode));             /* somebody else's channel */
    /* requests */
    mem.cmd = 0x0d; mem.arg = 2; mem.seq++; run();
    { u8 want[] = { 4, 0, 4, 0, 9, 0, 0x0d, 2, 0, 0, 0 };
      assert(sends == 4 && sentlen[3] == 11 && !memcmp(sent[3], want, 11) && mem.ack == mem.seq); }
    written(); run(); assert(sends == 4);
    mem.cmd = 0x0d; mem.arg = 9; mem.seq++; run(); assert(sends == 4 && mem.ack == mem.seq);
    mem.cmd = 0x99; mem.arg = 1; mem.seq++; run(); assert(sends == 4 && mem.ack == mem.seq);
    /* ears: both in, one out, back; both out one by one, back; swapped roles */
#define EAR(a, b) do { u8 p[] = { 4, 0, 4, 0, 6, 0, a, b }; recv_(0x41, p, 8); } while (0)
    EAR(0, 0); assert(!plays && !pauses);
    EAR(0, 1); assert(pauses == 1); EAR(1, 0); assert(pauses == 1 && !plays);
    EAR(0, 0); assert(plays == 1);
    EAR(1, 0); EAR(1, 1); EAR(0, 1); assert(pauses == 2 && plays == 1);
    EAR(0, 0); assert(plays == 2);
    EAR(2, 2); assert(pauses == 3 && mem.ear == 0x202);
    /* another headset leaves; then this one */
    { const u8 other[6] = { 9 }; a2dp_gone(other, 0); assert(!closes && g.a2dp); }
    a2dp_gone(bd, 0); assert(closes == 1 && mem.state == AIRPODS_NONE && mem.mode == 0 && mem.left == -1);
    run(); assert(!timer);                      /* the timer ends with the headset */
    /* and back */
    a2dp_connected(bd, 0); run(); cfm(0x41, 672, 672, 0); wcfm = NULL;
    disc(0x41, 0x1af); assert(mem.state == AIRPODS_NONE && timer);
    run(); assert(connects == 6);
    puts("ok");
    return 0;
}
