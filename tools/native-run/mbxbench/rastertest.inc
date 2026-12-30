/* rastertest: random triangles and render states through variant v0 (old)
 * and v1 (new) from the same starting frame; frame, depth, fragment count
 * and the frame-cache read tracking must match exactly.  Focused cases
 * cover integer row spans and the specialized source-alpha blend. */
static uint32_t rs = 12345;
static uint32_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 17; rs ^= rs << 5; return rs; }
static float rf(float a, float b) { return a + (b - a) * (rnd() / 4294967296.0f); }
static const uint32_t W2S[] = { 0xd6887610, 0x86084610, 0x84e0, 0xb384, 0x86084610 | 0x8000 };

static void mktex(HostTex *tx, uint32_t *texel)
{
    unsigned lw = rnd() % 8, lh = rnd() % 8, off = 0;
    memset(tx, 0, sizeof *tx);
    tx->texel = texel; tx->w = 1u << lw; tx->h = 1u << lh;
    tx->linear = rnd() & 1; tx->clamp_s = rnd() & 1; tx->clamp_t = rnd() & 1;
    tx->mip = rnd() & 1; tx->mip_linear = rnd() & 1;
    tx->nlev = (rnd() & 1) ? 1 : 1 + MIN(lw, lh);
    for (unsigned l = 0; l < tx->nlev; l++) {
        tx->lw[l] = lw > l ? lw - l : 0; tx->lh[l] = lh > l ? lh - l : 0;
        tx->off[l] = off; off += (1u << tx->lw[l]) * (1u << tx->lh[l]);
    }
    tx->key[0] = (rnd() % 8 == 0) ? LAYER0_DOT3 : 0;
    tx->key[2] = (rnd() % 4) ? W2S[rnd() % 5] : rnd();
}

/* The coordinates are offsets from a pixel centre, in 1/16 pixel.
 * Sweep both sides of each centre and reverse the winding independently. */
static void span_case(MbxTri *t, unsigned n, int W, int H)
{
    static const int xy[][3][2] = {
        { {  0,  0 }, { 64,  0 }, {   0, 64 } },  /* shared descending edge */
        { { 64, 64 }, {  0, 64 }, {  64,  0 } },
        { {  0,  0 }, { 64,  0 }, {  64, 64 } },  /* ascending edge */
        { {  0,  0 }, { 48, 16 }, { -16, 48 } },  /* nonintegral span bound */
        { { -1, -8 }, {  1, -8 }, {  -1, 40 } },  /* one-pixel and empty rows */
        { {  2, -8 }, {  6, -8 }, {   2, 40 } },  /* between pixel centres */
        { { -1, -1 }, { 65, -1 }, {  -1,  1 } },  /* narrow horizontal span */
        { { -128, -32 }, { 160, -16 }, { -64, 112 } },  /* clipped to frame */
    };
    unsigned shape = n % ARRAY_SIZE(xy), phase = n / ARRAY_SIZE(xy);
    bool clipped = shape == ARRAY_SIZE(xy) - 1;
    int x = clipped ? (phase & 4 ? W - 1 : 0) : 2 + rnd() % (W - 8);
    int y = clipped ? (phase & 8 ? H - 1 : 0) : 2 + rnd() % (H - 8);
    int x16 = 16 * x + 8 + (int)(phase % 3) - 1;
    int y16 = 16 * y + 8 + (int)(phase / 3 % 3) - 1;

    for (int i = 0; i < 3; i++) {
        int j = (phase / 9 & 1) ? 2 - i : i;

        t->v[i].x = (x16 + xy[shape][j][0]) / 16.0f;
        t->v[i].y = (y16 + xy[shape][j][1]) / 16.0f;
    }
}

int main(int argc, char **argv)
{
    int N = argc > 1 ? atoi(argv[1]) : 100000;
    static uint32_t texel[1 << 16], fb0[240 * 160], fb[2][240 * 160];
    static float zb0[240 * 160], zb[2][240 * 160];
    static uint8_t fbw[2][240 * 160];
    long bad = 0, frags = 0, spec = 0;
    long focused = 0, focused_hits = 0, focused_bad = 0;
    for (int i = 0; i < (1 << 16); i++) texel[i] = (rnd() % 3) ? rnd() : rnd() & 0xff0000ff;
    for (int n = 0; n < N; n++) {
        int W = (rnd() & 1) ? 240 : 37, H = (rnd() & 1) ? 160 : 29;
        MbxTri t; HostTex t0, t1;
        memset(&t, 0, sizeof t);
        for (int k = 0; k < 3; k++) {
            MbxVtx *v = &t.v[k];
            int big = rnd() % 8 == 0;
            v->x = (rnd() & 3) ? (float)(rnd() % (W + 1)) : rf(big ? -3e3f : -20, big ? 3e3f : W + 20);
            v->y = (rnd() & 3) ? (float)(rnd() % (H + 1)) : rf(-20, H + 20);
            if (rnd() % 4 == 0) v->x += rf(0, 1);
            v->z = rf(0, 1); v->iw = (rnd() & 1) ? 1.0f : rf(0.1f, 3);
            for (int c = 0; c < 4; c++) v->c[c] = rf(-0.1f, 1.1f) * v->iw;
            v->u = rf(-2, 3) * v->iw; v->v = rf(-2, 3) * v->iw;
            v->u1 = rf(0, 1) * v->iw; v->v1 = rf(0, 1) * v->iw; v->f = rf(-0.2f, 1.2f) * v->iw;
        }
        if (rnd() % 6 == 0) {   /* an axis-aligned half quad like the UI's */
            float x0 = rnd() % W, y0 = rnd() % H, x1 = x0 + 1 + rnd() % (2 * W), y1 = y0 + 1 + rnd() % (2 * H);
            t.v[0].x = x0; t.v[0].y = y0; t.v[1].x = x1; t.v[1].y = y0; t.v[2].x = x0; t.v[2].y = y1;
            if (rnd() & 1) { t.v[0].x = x1; t.v[0].y = y1; }
        }
        static const unsigned bl[][2] = { {1, 0}, {4, 5}, {1, 0}, {4, 5}, {1, 1}, {0, 3} };
        unsigned b = rnd() % 8, sf = b < 6 ? bl[b][0] : rnd() % 8, df = b < 6 ? bl[b][1] : rnd() % 8;
        t.isp = sf << 29 | df << 26 | (rnd() & 0x03fffd7f) | ((rnd() & 1) ? 7u << 9 : (rnd() % 8) << 9) | ((rnd() & 1) << 7);
        t.atest = (rnd() & 1) ? 0xe0000000 : rnd();
        t.no_depth_test = rnd() % 3 == 0; t.depth_only = rnd() % 10 == 0;
        t.flat = rnd() & 1; for (int c = 0; c < 4; c++) t.fc[c] = rf(-0.1f, 1.1f);
        t.keep = (rnd() % 4) ? 0 : (rnd() & 1) ? 0xff000000 : rnd();
        t.fog = rnd() % 5 == 0;
        mktex(&t0, texel); mktex(&t1, texel);
        int tsel = rnd() % 4;   /* none, unit 0 (most), both */
        bool focus = n % 8 == 0;
        if (focus) {
            span_case(&t, focused, W, H);
            t.depth_only = (focused / 8) & 1;
            t.no_depth_test = true;
            t.keep = 0;
            t.fog = false;
            tsel = t.depth_only ? 0 : 1;
            t0.key[0] = 0;
            t0.key[2] = 0x86084610;
            t0.linear = true;
            t.isp = (4u << 29) | (5u << 26);
            focused++;
        } else if (rnd() % 3 == 0) {
            /* a flat copy (REPLACE, no blend, nearest, 1/w = 1) whose pixel
             * centres land on or a hair beside texel edges: the plane
             * equation path must hand those to the exact path */
            static const float sc[] = { 1, 0.5f, 2, 1.0f / 3, 0.25f, 4, 3, 0.1f };
            float s = (rnd() & 1) ? sc[rnd() % 8] : rf(0.05f, 5), so = (rnd() & 1) ? sc[rnd() % 8] : rf(0.05f, 5);
            float eps[] = { 0, 1e-4f, -1e-4f, 1e-7f, -1e-7f, 3e-5f, 0.5f, rf(-1, 1) };
            float ou = rnd() % 7 - 3 + eps[rnd() % 8], ov = rnd() % 7 - 3 + eps[rnd() % 8];
            tsel = 1; t0.key[0] = 0; t0.key[2] = 0xd6887610; t0.linear = 0;
            if (rnd() & 1) t0.mip = 0;
            t.isp = (t.isp & 0x03ffffff) | 1u << 29; t.keep = 0; t.fog = 0; t.depth_only = 0;
            if (rnd() & 1) t.no_depth_test = 1;
            for (int k = 0; k < 3; k++) {
                MbxVtx *v = &t.v[k];
                if (rnd() % 4) { v->x = (float)(int)v->x; v->y = (float)(int)v->y; }
                v->iw = 1;
                /* texel coordinate at pixel centre x + .5: (x + .5) * s + o - bias */
                v->u = ((v->x * s + ou) - 1e-4f) / t0.w;
                v->v = ((v->y * so + ov) - 1e-4f) / t0.h;
                if (rnd() % 8 == 0) v->u += rf(-1e-6f, 1e-6f);
            }
        }
        const HostTex *a0 = tsel ? &t0 : NULL, *a1 = tsel == 3 ? &t1 : NULL;
        t.tex = a0 ? 0 : -1; t.tex1 = a1 ? 1 : -1;
        if (a0 && !a1 && !t.keep && !t.fog && !t.depth_only && !(a0->key[0] & LAYER0_DOT3)) spec++;
        for (int i = 0; i < W * H; i++) { fb0[i] = rnd(); zb0[i] = (rnd() & 1) ? 1.0f : rf(0, 1); }
        if (rnd() & 1) for (int i = 0; i < W * H; i++) zb0[i] = t.v[0].z;   /* ties for EQUAL / LEQUAL */
        uint64_t fr[2]; bool dep[2];
        for (int v = 0; v < 2; v++) {
            MbxR r; memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
            memcpy(fb[v], fb0, W * H * 4); memcpy(zb[v], zb0, W * H * 4); memset(fbw[v], 0, W * H);
            r.fb = fb[v]; r.zb = zb[v]; r.fbw = fbw[v];
            variants[v](&r, &t, a0, a1, W, H);
            fr[v] = r.st.frags; dep[v] = r.fb_dep;
        }
        frags += fr[0];
        focused_hits += focus && fr[0] != 0;
        if (fr[0] != fr[1] || dep[0] != dep[1] || memcmp(fb[0], fb[1], W * H * 4) ||
            memcmp(zb[0], zb[1], W * H * 4) || memcmp(fbw[0], fbw[1], W * H)) {
            focused_bad += focus;
            if (++bad <= 5) {
                int d = 0; while (d < W * H && fb[0][d] == fb[1][d]) d++;
                printf("mismatch case %d: frags %llu/%llu dep %d/%d first fb diff at %d (%08x %08x) isp %08x w2 %08x\n",
                       n, (unsigned long long)fr[0], (unsigned long long)fr[1], dep[0], dep[1], d,
                       d < W * H ? fb[0][d] : 0, d < W * H ? fb[1][d] : 0, t.isp, a0 ? a0->key[2] : 0);
            }
        }
    }
    printf("%d triangles (%ld on the specialized paths' preconditions), %ld fragments, %ld mismatches\n",
           N, spec, frags, bad);
    printf("%ld focused row-span triangles (%ld with coverage), %ld mismatches\n",
           focused, focused_hits, focused_bad);
    return bad != 0;
}
