#include <sys/time.h>
static double now_ms(void)
{
    struct timeval tv;              /* iOS 5 has no clock_gettime */
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1e3 + tv.tv_usec / 1e3;
}

static void rd(FILE *f, void *p, size_t n)
{
    if (fread(p, 1, n, f) != n) { fprintf(stderr, "short scene file\n"); exit(2); }
}

int main(int argc, char **argv)
{
    int bad = 0, reps = argc > 2 ? atoi(argv[1]) : 1;
    for (int a = 1 + (argc > 2); a < argc; a++) {
        FILE *f = fopen(argv[a], "rb");
        uint32_t hdr[6];
        if (!f) { perror(argv[a]); return 2; }
        rd(f, hdr, sizeof hdr);
        if (hdr[0] != 0x4d425853 || hdr[5] != sizeof(MbxTri)) { fprintf(stderr, "bad header\n"); return 2; }
        int W = hdr[1], H = hdr[2]; unsigned ntri = hdr[3], ntex = hdr[4];
        MbxTri *tri = calloc(ntri, sizeof *tri); int32_t (*ix)[2] = calloc(ntri, 8);
        for (unsigned i = 0; i < ntri; i++) { rd(f, &tri[i], sizeof *tri); rd(f, ix[i], 8); }
        HostTex *ht = calloc(ntex + 1, sizeof *ht);
        for (unsigned i = 0; i < ntex; i++) {
            uint32_t w[8 + 3 * MIP_MAX];
            rd(f, w, sizeof w);
            memcpy(ht[i].key, w, 12); ht[i].w = w[3]; ht[i].h = w[4]; ht[i].nlev = w[5];
            ht[i].linear = w[6] & 1; ht[i].clamp_s = w[6] >> 1 & 1; ht[i].clamp_t = w[6] >> 2 & 1;
            ht[i].mip = w[6] >> 3 & 1; ht[i].mip_linear = w[6] >> 4 & 1;
            for (int l = 0; l < MIP_MAX; l++) { ht[i].lw[l] = w[8 + l]; ht[i].lh[l] = w[8 + MIP_MAX + l]; ht[i].off[l] = w[8 + 2 * MIP_MAX + l]; }
            if (w[7]) { ht[i].texel = malloc(w[7] * 4); rd(f, ht[i].texel, w[7] * 4); }
        }
        size_t n = (size_t)W * H;
        uint32_t *fb0 = malloc(n * 4), *fb1 = malloc(n * 4), *fbr = malloc(n * 4);
        float *zb0 = malloc(n * 4), *zb1 = malloc(n * 4), *zbr = malloc(n * 4);
        rd(f, fb0, n * 4); rd(f, zb0, n * 4); rd(f, fbr, n * 4); rd(f, zbr, n * 4);
        fclose(f);
        printf("%s: %ux%u, %u triangles, %u textures\n", argv[a], W, H, ntri, ntex);
        const HostTex **t0s = calloc(ntri + 1, sizeof *t0s), **t1s = calloc(ntri + 1, sizeof *t1s);
        for (unsigned i = 0; i < ntri; i++) {
            t0s[i] = ix[i][0] >= 0 ? &ht[ix[i][0]] : NULL;
            t1s[i] = ix[i][1] >= 0 ? &ht[ix[i][1]] : NULL;
        }
        MbxR r;
        double best = 1e30, first = 0;
        bool ok = true;
        for (int k = 0; k < reps && ok; k++) {
            memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
            memcpy(fb1, fb0, n * 4); r.fb = fb1; r.zb = zb1;
            double t0 = now_ms();
            ok = v0_gles_frame(&r, tri, ntri, t0s, t1s, W, H);
            double t = now_ms() - t0; if (!k) first = t; if (t < best) best = t;
        }
        if (!ok) { printf("  GPU: not drawn (fell back)\n"); bad = 1; continue; }
        size_t d1 = 0, d4 = 0, d16 = 0, d64 = 0; int maxd = 0;
        uint8_t *rgb = malloc(n * 3 * 2);
        for (size_t i = 0; i < n; i++) {
            int m = 0;
            for (int c = 0; c < 4; c++) {
                int dv = abs((int)((fb1[i] >> (8 * c)) & 0xff) - (int)((fbr[i] >> (8 * c)) & 0xff));
                if (dv > m) m = dv;
            }
            d1 += m > 0; d4 += m > 4; d16 += m > 16; d64 += m > 64; if (m > maxd) maxd = m;
            for (int c = 0; c < 3; c++) {
                rgb[i * 3 + c] = fb1[i] >> (16 - 8 * c);
                rgb[(n + i) * 3 + c] = m > 4 ? 255 : ((fbr[i] >> (16 - 8 * c)) & 0xff) / 4;
            }
        }
        printf("  GPU: first %.1f ms, best %.1f ms; pixels differing: any %zu, >4 %zu, >16 %zu, >64 %zu of %zu; max %d\n",
               first, best, d1, d4, d16, d64, n, maxd);
        char fn[256]; snprintf(fn, sizeof fn, "%s.gpu.ppm", argv[a]);
        FILE *o = fopen(fn, "wb");
        if (o) { fprintf(o, "P6\n%d %d\n255\n", W, H * 2); fwrite(rgb, 1, n * 6, o); fclose(o); }
        free(rgb);
        /* the CPU for comparison */
        memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
        memcpy(fb1, fb0, n * 4); memcpy(zb1, zb0, n * 4); r.fb = fb1; r.zb = zb1;
        double t0 = now_ms();
        for (unsigned i = 0; i < ntri; i++)
            variants[0](&r, &tri[i], t0s[i], t1s[i], W, H);
        printf("  CPU: %.1f ms\n", now_ms() - t0);
    }
    return bad;
}
