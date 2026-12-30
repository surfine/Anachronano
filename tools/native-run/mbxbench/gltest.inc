/* gltest: random render states through the CPU rasterizer (v0_raster) and
 * the GPU path (v0_gles_frame) on the touch 4.  The GPU does not match bit
 * for bit, so this measures how far apart they are: each case draws one or
 * two triangles that cover the whole frame (no edge inside it, so the two
 * coverage rules cannot differ) over a random starting frame, and counts
 * the pixels whose largest channel difference is above 8 of 255.  A wrong
 * combine, blend, fog, alpha test, depth or colour-mask mapping moves most
 * pixels; filtering and level-of-detail rounding move a few.  A case is
 * reported when more than 2 % of its pixels are off by more than 8. */
static uint32_t rs = 4242;
static uint32_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 17; rs ^= rs << 5; return rs; }
static float rf(float a, float b) { return a + (b - a) * (rnd() / 4294967296.0f); }
/* driver codes seen in gltest: MODULATE, REPLACE, GL_BLEND, DECAL (unit 1),
 * MODULATE x2, ADD, a few GL_COMBINE ones */
static const uint32_t W2S[] = { 0x86084610, 0xd6887610, 0x84e0, 0xb384,
                                0x86084610 | 0x8000, 0x86084610 | 0x10000 };

/* as RGB565 rows in 4 KB pages, the way the nano keeps a photo; some end early */
static void as565(HostTex *tx, bool smooth)
{
    static uint16_t px[4][1 << 14]; static const uint8_t *pg[4][16]; static int nx;
    uint8_t *p = (uint8_t *)px[nx &= 3];

    tx->pg0 = (rnd() % 64) * 2;
    for (unsigned i = 0; i < tx->w * tx->h && i + tx->pg0 / 2 < 1 << 14; i++) px[nx][i + tx->pg0 / 2] = smooth ? i * 0x21 : rnd();
    for (int i = 0; i < 16; i++) pg[nx][i] = p + i * 4096 < (uint8_t *)px[nx] + sizeof px[nx] ? p + i * 4096 : p;
    tx->pg = pg[nx++]; tx->texel = NULL; tx->lazy = true; tx->twid = false; tx->bpp = 16; tx->fmt = 5; tx->lin_stride = tx->w;
    tx->fail_off = MIN(tx->w * tx->h * 2, sizeof px[0] - tx->pg0) >> (rnd() % 8 == 0);
}

static void mktex(HostTex *tx, uint32_t *texel, bool smooth)
{
    unsigned lw = 2 + rnd() % 6, lh = (rnd() & 1) ? lw : 2 + rnd() % 6, off = 0;
    memset(tx, 0, sizeof *tx);
    tx->texel = texel; tx->w = 1u << lw; tx->h = 1u << lh;
    tx->linear = rnd() & 1; tx->clamp_s = rnd() & 1; tx->clamp_t = rnd() & 1;
    tx->mip = rnd() % 3 == 0; tx->mip_linear = rnd() & 1;
    tx->nlev = tx->mip ? 1 + MAX(lw, lh) : 1;
    for (unsigned l = 0; l < tx->nlev; l++) {
        tx->lw[l] = lw > l ? lw - l : 0; tx->lh[l] = lh > l ? lh - l : 0;
        tx->off[l] = off; off += (1u << tx->lw[l]) * (1u << tx->lh[l]);
    }
    for (unsigned i = 0; i < off; i++) {
        /* smooth: a gradient (filtering differences stay small) */
        texel[i] = smooth ? (i * 0x01030507u) | 0x80000000u : rnd();
    }
    tx->key[0] = (rnd() % 8 == 0) ? LAYER0_DOT3 : 0;
    tx->key[2] = (rnd() % 3) ? W2S[rnd() % ARRAY_SIZE(W2S)] : rnd();
    if (!tx->mip && (rnd() & 1)) as565(tx, smooth);
}

/* a triangle covering the frame: corners far outside it */
static void cover(MbxTri *t, int W, int H)
{
    static const float cx[3] = { -1, 3, -1 }, cy[3] = { -1, -1, 3 };
    float z = rf(0, 1);
    bool part = rnd() & 1;                      /* of the textures, never the same one twice */
    float lo = part ? rf(.1f, .4f) : -1, hi = part ? rf(.5f, .9f) : 2;

    memset(t, 0, sizeof *t);
    for (int k = 0; k < 3; k++) {
        MbxVtx *v = &t->v[k];
        v->x = cx[k] * W; v->y = cy[k] * H;
        v->z = MIN(1, MAX(0, z + rf(-0.2f, 0.2f)));
        v->iw = (rnd() & 1) ? 1.0f : rf(0.5f, 2);
        if (getenv("GLT_IW1")) v->iw = 1;       /* diagnosis: no perspective */
        for (int c = 0; c < 4; c++) v->c[c] = rf(-0.1f, 1.1f) * v->iw;
        v->u = rf(lo, hi) * v->iw; v->v = rf(lo, hi) * v->iw;
        v->u1 = rf(lo, hi) * v->iw; v->v1 = rf(lo, hi) * v->iw;
        v->f = rf(-0.2f, 1.2f) * v->iw;
    }
}

int main(int argc, char **argv)
{
    enum { W = 96, H = 64 };
    int N = argc > 1 ? atoi(argv[1]) : 300;
    static uint32_t tex[4][1 << 16], fb0[W * H], fbc[W * H], fbg[W * H];
    static float zb[W * H];
    long reported = 0, fell = 0, done = 0, off8 = 0, offany = 0;
    int maxd = 0;

    for (int n = 0; n < N; n++) {
        MbxTri t[2]; HostTex hx[4];
        const HostTex *t0s[2], *t1s[2];
        int ntri = 1 + (rnd() & 1);
        bool smooth = rnd() & 1;

        for (int i = 0; i < 4; i++) mktex(&hx[i], tex[i], smooth);
        for (int k = 0; k < ntri; k++) {
            static const unsigned bl[][2] = { {1, 0}, {4, 5}, {1, 1}, {0, 3}, {2, 0}, {6, 7} };
            unsigned b = rnd() % 8;
            unsigned sf = b < 6 ? bl[b][0] : rnd() % 8, df = b < 6 ? bl[b][1] : rnd() % 8;
            int tsel = rnd() % 4;       /* none, unit 0 (two of four), both */

            cover(&t[k], W, H);
            t[k].isp = sf << 29 | df << 26 | (rnd() % 8) << 9 | ((rnd() & 1) << 7);
            t[k].atest = (rnd() & 1) ? 0xe0000000u : rnd();
            t[k].no_depth_test = rnd() % 3 == 0;
            t[k].depth_only = k == 0 && ntri == 2 && rnd() % 6 == 0;
            t[k].flat = rnd() % 4 == 0;
            for (int c = 0; c < 4; c++) t[k].fc[c] = rf(-0.1f, 1.1f);
            t[k].keep = (rnd() % 5) ? 0 : (0xffu << (8 * (rnd() % 4)));
            t[k].fog = rnd() % 5 == 0;
            t0s[k] = tsel ? &hx[2 * k] : NULL;
            t1s[k] = tsel == 3 ? &hx[2 * k + 1] : NULL;
            t[k].tex = t0s[k] ? 0 : -1; t[k].tex1 = t1s[k] ? 1 : -1;
        }
        for (int i = 0; i < W * H; i++) fb0[i] = (rnd() & 1) ? 0xff336699u : rnd();
        /* CPU */
        MbxR r; memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
        memcpy(fbc, fb0, sizeof fbc); for (int i = 0; i < W * H; i++) zb[i] = 1.0f;
        r.fb = fbc; r.zb = zb;
        for (int k = 0; k < ntri; k++) variants[0](&r, &t[k], t0s[k], t1s[k], W, H);
        /* GPU */
        memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
        memcpy(fbg, fb0, sizeof fbg); r.fb = fbg; r.zb = zb;
        if (getenv("GLT_ONLY") && atoi(getenv("GLT_ONLY")) == n) setenv("MBXG_DEBUG", "1", 1);
        bool drawn = v0_gles_frame(&r, t, ntri, t0s, t1s, W, H);
        unsetenv("MBXG_DEBUG");
        if (!drawn) { fell++; continue; }
        done++;
        long o8 = 0, o1 = 0; int m = 0, wx = 0, wy = 0;
        for (int i = 0; i < W * H; i++) {
            int d = 0;
            for (int c = 0; c < 4; c++) {
                int dv = abs((int)((fbc[i] >> (8 * c)) & 0xff) - (int)((fbg[i] >> (8 * c)) & 0xff));
                d = MAX(d, dv);
            }
            o1 += d > 0; o8 += d > 8;
            if (d > m) { m = d; wx = i % W; wy = i / W; }
        }
        off8 += o8; offany += o1; maxd = MAX(maxd, m);
        if (o8 * 50 > W * H) {
            reported++;
            if (reported <= 25) {
                printf("case %d: %ld of %d pixels off by > 8 (max %d at %d,%d: cpu %08x gpu %08x, start %08x), %s\n",
                       n, o8, W * H, m, wx, wy, fbc[wy * W + wx], fbg[wy * W + wx], fb0[wy * W + wx],
                       smooth ? "smooth textures" : "noise textures");
                for (int k = 0; k < ntri; k++) {
                    const HostTex *a = t0s[k], *b = t1s[k];
                    printf("   tri %d: isp %08x atest %08x zt %d donly %d flat %d keep %08x fog %d iw %.2f %.2f %.2f\n",
                           k, t[k].isp, t[k].atest, !t[k].no_depth_test, t[k].depth_only, t[k].flat, t[k].keep,
                           t[k].fog, t[k].v[0].iw, t[k].v[1].iw, t[k].v[2].iw);
                    for (int u = 0; u < 2; u++) {
                        const HostTex *x = u ? b : a;
                        if (x) printf("     unit %d: %ux%u w2 %08x dot3 %d linear %d clamp %d%d mip %d/%d nlev %u\n",
                                      u, x->w, x->h, x->key[2], !!(x->key[0] & LAYER0_DOT3), x->linear,
                                      x->clamp_s, x->clamp_t, x->mip, x->mip_linear, x->nlev);
                    }
                }
            }
        }
    }
    printf("%d cases: %ld drawn on the GPU, %ld fell back; %ld reported (> 2 %% of pixels off by > 8)\n",
           N, done, fell, reported);
    printf("pixels: %.2f %% differ at all, %.3f %% by more than 8; largest difference %d\n",
           100.0 * offany / (done * W * H + 1), 100.0 * off8 / (done * W * H + 1), maxd);
    return reported != 0;
}
