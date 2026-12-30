/* pertri.inc: main.inc that also prints each triangle's time (last rep).
 * python3 gen.py --main pertri.inc out.c nano7_mbxr.c */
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
        for (unsigned v = 0; v < ARRAY_SIZE(variants); v++) {
            double best = 1e30; MbxR r;
            for (int k = 0; k < reps; k++) {
                memset(&r, 0, sizeof r); r.probe_x = r.probe_y = -1; r.dbg_frame = ~0ull;
                memcpy(fb1, fb0, n * 4); memcpy(zb1, zb0, n * 4); r.fb = fb1; r.zb = zb1;
                double t0 = now_ms();
                for (unsigned i = 0; i < ntri; i++) { double ti = now_ms();
                    variants[v](&r, &tri[i], ix[i][0] >= 0 ? &ht[ix[i][0]] : NULL, ix[i][1] >= 0 ? &ht[ix[i][1]] : NULL, W, H); if (k == reps - 1) printf("    tri %u: %.1f ms\n", i, now_ms() - ti); }
                double t = now_ms() - t0; if (t < best) best = t;
            }
            size_t dfb = 0, dzb = 0;
            for (size_t i = 0; i < n; i++) { dfb += fb1[i] != fbr[i]; dzb += memcmp(&zb1[i], &zbr[i], 4) != 0; }
            printf("  v%u: %8.1f ms  %llu fragments  fb diff %zu  zb diff %zu\n", v, best, (unsigned long long)r.st.frags, dfb, dzb);
            bad |= dfb || dzb;
        }
    }
    return bad;
}
