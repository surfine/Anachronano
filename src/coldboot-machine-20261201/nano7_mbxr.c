/*
 * nano7_mbxr.c -- software renderer for the PowerVR MBX Lite model of the
 * iPod nano 7G (S5L8747), Session 32.
 *
 * Stream (RE of the OS GL ES driver + captures of probe/gltest, see
 * docs/research/mbx-gltest-frame.txt). The driver writes the TA FIFO
 * (0x3b800000) in segments, each committed by a doorbell (0x3bc00000).
 * Commands, by the top bits of the word in command position:
 *   0x8000mmmm  vertex program upload: one descriptor word per set bit of
 *               m, then 0x90SS00EE and (EE-SS+1) instruction pairs
 *   0xa0SS00EE  vertex program constants SS..EE, 4 floats each
 *   0x1000mmmm  draw: state blocks for the set bits of the dirty mask m, in
 *               bit order - b0 ISP/TSP word, b1 one word, b2 texture layer 0
 *               (3 words), b3 layer 1 (3 words), b4 tile region word, b5
 *               vertex format, b6 one word, b7 viewport (6 floats: x offset,
 *               x scale, y offset, y scale, z offset, z scale), b8 one word -
 *               then the primitive word (top nibble 4 strip, 5 fan, 7 list),
 *               the control word (bit 30: vertex program), and the
 *               vertices up to the end of the segment
 *   0x4/5/7...  a draw with unchanged state: the primitive word first
 *   0xf0000000  end of the scene's list
 * Vertex format: one nibble per attribute (0 position, 2 colour, 3 uv0),
 * the value is its size in words (5 = packed 0xAABBGGRR colour, 1 word).
 * Vertex processing (Session 56): the uploaded vertex program is executed
 * by an interpreter (vgp_run(), see there for the decoded ISA); the
 * high-level emulation below - transform, lighting, fog, texture matrix,
 * point-sprite expansion - remains as the NANO7_MBXR_VGP=hle fallback, the
 * values for draws whose stages were not uploaded yet after a resume, and
 * the NANO7_MBXR_VGPCHECK cross-check.
 * Batches with bit 30 in the word after the primitive word run through
 * the vertex program (VGP) - transformed draws send 0xf002xxxx there, the
 * pass-through clears 0xb00b0800 (Session 40; earlier sessions keyed this
 * on ISP bit 22, which is really GL_SMOOTH): the driver's fixed-function
 * programs compute clip = c0..c3 . (x, y, z, 1);
 * this renderer does that directly (high-level emulation of the VGP)
 * instead of executing the microcode, clips against the near plane, then
 * divides by w and applies the viewport. Other batches (the clears: full-screen triangles (0,0),
 * (480,0), (0,864)) carry pixel coordinates.
 * Texture layer word 1: address >> 7 in bits 17:0 (GPU virtual), row length
 * in 24:18 (see load_tex; 0: the texels are twiddled, Morton order, y in the
 * low bit), bit 31 bilinear filter (Session 36: set when either
 * GL_TEXTURE_MIN_FILTER or MAG_FILTER is GL_LINEAR - the driver has one bit
 * for both). Size and format: see mbxr_tex_params().
 * GPU addresses go through the MBX MMU: core +0x1000 + 4 * n holds the
 * physical address of page table n (1024 x 4-byte entries, 4 KB pages).
 * Render job registers: +0x65c target (GPU VA), +0x660 stride in pixels,
 * +0x654 / +0x658 last x / y in bits 31:16; ARGB8888.
 *
 * Model: per segment the draws are transformed and set up into triangles;
 * the render job rasterizes them (perspective-correct colour and uv,
 * depth compare / write mask, nearest or bilinear texel (Session 36) with
 * mipmaps (Session 37), texture combine (modulate / replace), blending
 * (Session 33)) into a host frame and writes it to the target, with face
 * culling (Session 34), alpha test (Session 35), flat shading (Session 40),
 * the colour mask (Session 41), fog (Session 42) and fixed-function
 * lighting (Session 43). Not modeled: vertex programs other than the
 * driver's fixed-function ones; stencil does not exist in this driver
 * (Session 39).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_mbxr.h"
#include "exec/memory.h"
#include "exec/address-spaces.h"
#include "qemu/host-utils.h"
#include "migration/vmstate.h"
#include "qemu/timer.h"
#include <math.h>

#define SEG_MAX         (1u << 20)      /* words per segment */
#define TRI_MAX         65536
#define NCONST          256
#define FB_MAX_W        1024
#define FB_MAX_H        1024

typedef struct MbxTex {
    uint32_t w[3];              /* layer words as sent */
} MbxTex;

typedef struct MbxVtx {
    float x, y, z, iw;          /* screen x, y, depth 0..1, 1/w */
    float c[4];                 /* r g b a (0..1), divided by w */
    float u, v;                 /* divided by w */
    float f;                    /* fog factor (1 = no fog), divided by w */
    float u1, v1;               /* texture unit 1, divided by w */
} MbxVtx;

typedef struct MbxTri {
    MbxVtx v[3];
    uint32_t isp;
    uint32_t atest;             /* draw block 1: alpha test, see ATEST_* */
    int16_t tex;                /* index into r->texs, -1 = untextured */
    int16_t tex1;               /* texture unit 1 (layer 1), -1 = off */
    bool depth_only, no_depth_test;
    bool flat;                  /* GL_FLAT: colour of the provoking vertex */
    float fc[4];
    uint32_t keep;              /* ARGB8888 bits kept from the frame (mask) */
    bool fog;                   /* ISP_FOG: blend towards FOG_RGB by v.f */
} MbxTri;

/* ISP/TSP word fields (gltest variants 9-13, docs/research/mbx-gltest-
 * frame.txt): blend factors in the PowerVR2 TSP encoding (0 zero, 1 one,
 * 2 other colour, 3 1 - other colour, 4 src alpha, 5 1 - src alpha, 6 dst
 * alpha, 7 1 - dst alpha; "other" = dst for the source factor, src for the
 * destination factor) - opaque draws carry ONE / ZERO; bit 13 is set with
 * GL_BLEND; bits 11:9 depth compare (GL order: 0 never, 1 less, 2 equal,
 * 3 lequal, 4 greater, 5 notequal, 6 gequal, 7 always; LESS is the GL
 * default, glDisable(GL_DEPTH_TEST) gives 7); bit 7 no depth write (set with
 * the depth test off); bit 17 textured */
#define ISP_SRC(isp)        ((isp) >> 29)
#define ISP_DST(isp)        (((isp) >> 26) & 7)
#define ISP_ZCMP(isp)       (((isp) >> 9) & 7)
#define ISP_NO_ZWRITE       (1u << 7)
/* bit 22 = Gouraud shading: glShadeModel (0x0848141f) puts 0x400000 into
 * the ISP source field gc+0x2bc for GL_SMOOTH, 0 for GL_FLAT (Session 39) */
#define ISP_GOURAUD         (1u << 22)
/* the word after the primitive word: bit 30 = run the vertex program */
#define DRAW_VGP            (1u << 30)

/*
 * glColorMask (Session 41; OS handler 0x08480e5a -> gc+0x3e0, 1 = channel
 * masked: 0x80 R, 0x40 G, 0x20 B, 0x100 A): the dirty flush (0x0810bef4)
 * ORs gc+0x3e0 into texture layer word 0 - for an untextured draw with a
 * partial mask it emits a dummy layer 0 just to carry it - and the ISP build
 * sets ISP bit 14 for a partial mask, bit 8 when all four channels are
 * masked (gltest variants 37-40: layer word 0 0x03319640 G, 0x03319700 A,
 * 0x033197e0 all, 0x033196c0 R + G). Bit 14 also comes with an active alpha
 * test; the layer bits are 0 then.
 */
#define ISP_NO_COLOR        (1u << 8)
#define ISP_MASKED          (1u << 14)
#define LAYER_CMASK(w0)     (((w0) >> 5) & 0xf)     /* bit 0 B .. bit 3 A */

/*
 * Fog (Session 42). The OS driver has no glFog* (vtable slots 0xa4..0xd4
 * are empty); glEnable(GL_FOG) sets ISP bit 24, and apps can only reach the
 * parameters by writing the context (gc+0x32c mode, +0x334 colour, +0x344
 * density, +0x348 start, +0x34c end, +0x350 1 / (end - start)). The vertex
 * program always carries a fog stage (descriptor 0x4000) chosen by the mode;
 * with fog on the driver also uploads the modelview rows as c8..c11, and c91
 * = (end, 1 / (end - start), density * log2(e), density * sqrt(log2(e))).
 * The stage is recognised by its last instruction word (gltest variants
 * 41-44): LINEAR 0x0a09005b, EXP 0x0a020005, EXP2 0x0a020006. Factor per
 * vertex from the eye distance d = |eye z| (GL rules): LINEAR (end - d) /
 * (end - start), EXP 2^(-c91.z d), EXP2 2^(-(c91.w d)^2), clamped; per
 * pixel rgb = f * colour + (1 - f) * fog colour, after texturing. The fog
 * colour is never sent to the GPU (no FIFO word or register changes with
 * it), so the hardware keeps its own - modeled as black, GL's default.
 */
#define ISP_FOG             (1u << 24)
#define FOG_RGB             0.f
#define CST_FOG             91
#define CST_EYE             8           /* modelview rows c8..c11 */
enum { FOG_NONE, FOG_LINEAR, FOG_EXP, FOG_EXP2 };

/*
 * Lighting (Session 43; RE of the driver's light setters 0x08192a6c /
 * material 0x080eded4 / constant upload 0x081558f8 + gltest variants
 * 45-51). Constants, raw (the vertex program forms the products):
 *   c8..c11 modelview rows, c12..c14 normal matrix rows,
 *   c18 / c19 colour-material weights per term (x ambient, y diffuse,
 *   z specular, w emission: material = c18 * material + c19 * vertex
 *   colour), c20 scene colour = (emission + material ambient * model
 *   ambient) * 256/255 with alpha = material diffuse alpha, c22..c25
 *   material ambient / diffuse / specular / emission, c26.x shininess,
 *   c27 + 7k per ENABLED light, directional lights first:
 *     +0 half vector (w 0) / eye position (w 1), +1 direction to the light /
 *     spot direction, +2 ambient, +3 diffuse, +4 specular, positional only:
 *     +5 (spot exponent, cos cutoff, 1 = spot), +6 attenuation (kc, kl, kq).
 * Normals are vertex attribute slot 1 (3 floats; the driver feeds the
 * current normal as a stride-0 attribute when there is no normal array),
 * so a draw is lit when its format has slot 1 and the "any light" stage
 * (program stage bit 10) is the lit fragment (descriptor top byte 0x05,
 * 0x01 when no light is on). Stage 8 / 9 descriptors carry the directional
 * / positional loop count - 1 in bits 19:16; since 0 means 0 or 1 light,
 * a block is only taken when its +0 w matches its kind. No light-model
 * setter exists: infinite viewer, one-sided. Normals are renormalised
 * (GL_NORMALIZE has no consumer in the driver; an assumption).
 */
#define CST_NRM             12
#define VGP_PROG_MAX        256     /* instruction slots (2 words each) */
#define VPDUMP_FRAME        30
/* c92 = (scale, bias) of the normal attribute: (1, 0) for floats, GL's
 * signed-normalised (2c + 1) / (2^b - 1) for short4 normals: (2/255, 1/255)
 * from GL_BYTE, (2/65535, 1/65535) from GL_SHORT (Session 44, gltest 52/53) */
#define CST_NRM_DECODE      92
#define ATTR_SHORT4         8
/* texture unit 1 (Session 48): control word bit 13 (bit 12 = unit 0),
 * texture layer 1 (draw block 3), texcoords in vertex slot 4 */
#define CTL_TEX1            (1u << 13)
#define CTL_UCLIP           ((1u << 20) | (1u << 5))
#define UV1_SLOT            4

/*
 * Texture matrix (Session 51, gltest 69): unit n's GL_TEXTURE matrix is
 * uploaded as c85 + 3n .. c87 + 3n = the rows producing s, t, q (applied to
 * (s, t, 0, 1)); the vertex-program stage of bit 12 + n is a plain copy (1
 * instruction, e.g. 0x00806969) for identity, 2 instructions (0x05506a69)
 * for an affine matrix, 5 (0x05506d69: three dots, a reciprocal of q, a
 * multiply) when the q row is not (0, 0, 0, 1) - the divide by q is per
 * vertex in the hardware, so that is what is modeled (not GL's per-pixel
 * divide).
 */
#define CST_TEXMAT          85
#define STAGE_TEX0          12

/*
 * Points and point sprites (Session 46; gltest variants 56 / 57). The driver
 * has no glPointSize (vtable slots 0x1a4..0x1c0 null): the size is GL's 1
 * unless an app writes the context.
 *   GL_POINTS: primitive word top nibble 0xe (0xe0020000), then one float =
 *   half the point size in pixels (0x3f000000 = 0.5 for size 1), then the
 *   control word and the vertices; each vertex is a screen-aligned square.
 *   Point sprites (GL_POINT_SPRITE_OES + GL_COORD_REPLACE_OES): the driver
 *   sends every point as 4 vertices at the same position, each with a
 *   slot-7 attribute (format nibble 7, one word: corner u16 x | u16 y << 16:
 *   (1,0) (0,0) (1,1) (0,1)) as a strip (0x40020000, control word
 *   0xf002101c); the vertex program copies the corner to the texcoord.
 *   The driver emits the corners from a table ({1,0,0x10001,0x10000}, Y-
 *   flipped {0,1,0x10000,0x10001} when primitive bit 19 is set) and the
 *   vertex program offsets them by the size from constants c99 =
 *   (attenuation a, b, c, 0.5) and c100 = (min 0, max 32, size 1) (the
 *   driver's defaults; nothing can change them but a write to the context:
 *   size gc+0x260, half size of GL_POINTS gc+0x258 / +0x25c). Modeled:
 *   size = clamp(c100.z * sqrt(1 / (a + b d + c d^2)), min, max) with d the
 *   eye distance (GL point parameters), each corner at centre +
 *   (2 corner - 1) * size / 2 in pixels with uv = the corner.
 */
#define CST_PT_ATT          99
#define CST_PT_SIZE         100
#define PRIM_POINTS         0xe
/* lines (Session 53, gltest 74): primitive nibble 6 = a line strip, then a
 * float = half the line width in pixels (glLineWidth / 2), the control word
 * and the vertices; GL_LINES = one 2-vertex strip per segment (doorbell-0
 * restarts), GL_LINE_STRIP = one strip, GL_LINE_LOOP = one strip with the
 * first vertex repeated at the end. Each segment is drawn as GL's wide-line
 * rectangle: offset by +-half width in y for an x-major line, in x for a
 * y-major one. */
#define PRIM_LINES          0x6
#define ATTR_SHORT2         7
#define SPRITE_SLOT         7
#define CST_CM_MAT          18
#define CST_CM_VTX          19
#define CST_SCENE           20
#define CST_MAT             22          /* ambient, diffuse, specular, emission */
#define CST_SHININESS       26
#define CST_LIGHT           27
#define LIGHT_STRIDE        7
#define MAX_LIGHTS          8
#define STAGE_DIR           8
#define STAGE_POS           9
#define STAGE_ANY           10
#define STAGE_LOOP(d)       ((((d) >> 16) & 0xf) + 1)

/* primitive word bits 19:18 = face culling (gltest variants 0/12/20):
 * 0 none (0x40020000), 1 GL_BACK (0x40060000), 2 GL_FRONT (0x400a0000); for
 * GL_FRONT_AND_BACK the driver sends no draw. Front = counter-clockwise in
 * GL window space (y up), i.e. negative edge() area in this renderer's y-down
 * screen space. */
#define PRIM_CULL(prim)     (((prim) >> 18) & 3)

/* draw block 1 = alpha test (OS state build 0x08102784, gltest variants
 * 22-24): bits 31:29 compare in GL order (as ISP_ZCMP), bits 28:21 reference
 * (ref * 256, clamped to 255), compared with the fragment's 8-bit alpha
 * after the texture combine. The driver sends 0xe0000000 (always) while
 * GL_ALPHA_TEST is off, and also sets ISP bit 14 while it is on; a test that
 * can never pass comes as 0 (never) with ISP bits 8:7. A failed fragment
 * writes neither colour nor depth. */
#define ATEST_CMP(b1)       ((b1) >> 29)
#define ATEST_REF(b1)       (((b1) >> 21) & 0xff)

struct MbxR {
    /* persistent TA state */
    uint32_t isp, b1, region, fmt, b6, b8;
    unsigned cull;              /* PRIM_CULL() of the draw being set up */
    uint32_t keep;              /* colour mask of the draw being set up */
    int tex1;                   /* texture unit 1 of the draw being set up */
    unsigned fog_mode;          /* FOG_*: the uploaded fog program stage */
    bool uclip;                 /* the draw clips against the user plane */
    uint32_t stage[16];         /* last program descriptor per stage bit */
    uint32_t stage_valid;       /* stages uploaded since reset / resume */
    uint32_t prog[VGP_PROG_MAX][2]; /* vertex program memory (Session 56) */
    FILE *vpdump;               /* NANO7_MBXR_VPDUMP: per-draw VGP ground truth */
    bool vgp_hle;               /* NANO7_MBXR_VGP=hle: Sessions 32-54 HLE */
    bool vgp_check;             /* NANO7_MBXR_VGPCHECK: interpreter vs HLE */
    float chk[5];               /* max |diff| p, colour, uv, uv1, fog */
    MbxrStats st;               /* workload counters (usage HUD) */
    uint64_t chk_n;
    float point_half;           /* half point size / line width (px) */
    /* doorbell 0 = primitive restart: the next segment holds only more
     * vertices of the same draw (point sprites: one strip of 4 per point) */
    bool cont;
    uint32_t cont_prim, cont_ctl;
    MbxTex layer[2];
    float vp[6];
    float cst[NCONST][4];
    /* segment being received */
    uint32_t *seg;
    uint32_t seg_len;
    /* the scene */
    MbxTri *tri;
    uint32_t ntri;
    MbxTex *texs;
    uint32_t ntex;
    /* host frame */
    uint32_t *fb;
    float *zb;
    /* frame cache: pixels written this frame (fbw, NULL = not tracked) and
     * whether the result depends on the frame's starting contents */
    uint8_t *fbw;
    bool fb_dep;
    uint64_t frames, warned;
    /* NANO7_MBXR_STATS: distinct draw states (isp, b1, fmt, tex word 0) */
    bool stats;
    uint64_t dbg_frame;         /* NANO7_MBXR_FRAME: debug dumps (300) */
    int probe_x, probe_y;       /* NANO7_MBXR_PROBE=x,y: fragments there */
    uint32_t dump_isp;          /* NANO7_MBXR_DUMP=isp: print one segment */
    const char *dump_fb;        /* NANO7_MBXR_DUMPFB=file: frame 300 (or NANO7_MBXR_FRAME) as PAM */
    uint32_t st_key[64][5], st_n[64], st_cnt;
    /* save state: byte sizes of the used part of seg / tri / texs */
    uint32_t vm_seg_bytes, vm_tri_bytes, vm_tex_bytes;
};

static float f32(uint32_t w)
{
    float f;

    memcpy(&f, &w, 4);
    return f;
}

static void warn_once(MbxR *r, unsigned bit, const char *fmt, uint32_t v)
{
    if (!(r->warned & (1ull << bit))) {
        r->warned |= 1ull << bit;
        fprintf(stderr, "[nano7-mbxr] ");
        fprintf(stderr, fmt, v);
        fputc('\n', stderr);
    }
}

static void tw_spread_init(void);

MbxR *mbxr_new(void)
{
    MbxR *r = g_new0(MbxR, 1);

    r->seg = g_new(uint32_t, SEG_MAX);
    r->tri = g_new(MbxTri, TRI_MAX);
    r->texs = g_new(MbxTex, TRI_MAX);
    r->fb = g_new(uint32_t, FB_MAX_W * FB_MAX_H);
    r->zb = g_new(float, FB_MAX_W * FB_MAX_H);
    tw_spread_init();
    r->stats = getenv("NANO7_MBXR_STATS") != NULL;
    r->probe_x = r->probe_y = -1;
    if (getenv("NANO7_MBXR_PROBE")) {
        sscanf(getenv("NANO7_MBXR_PROBE"), "%d,%d", &r->probe_x, &r->probe_y);
    }
    r->dbg_frame = getenv("NANO7_MBXR_FRAME") ?
                   strtoull(getenv("NANO7_MBXR_FRAME"), NULL, 0) : 300;
    r->point_half = 0.5f;       /* GL default point size 1 */
    r->dump_fb = getenv("NANO7_MBXR_DUMPFB");
    r->vgp_check = getenv("NANO7_MBXR_VGPCHECK") != NULL;
    r->vgp_hle = getenv("NANO7_MBXR_VGP") &&
                 !strcmp(getenv("NANO7_MBXR_VGP"), "hle");
    if (getenv("NANO7_MBXR_VPDUMP")) {
        r->vpdump = fopen(getenv("NANO7_MBXR_VPDUMP"), "w");
    }
    if (getenv("NANO7_MBXR_DUMP")) {
        r->dump_isp = strtoul(getenv("NANO7_MBXR_DUMP"), NULL, 16);
    }
    return r;
}

#if defined(__APPLE__) && defined(__arm__) && !defined(MBXR_GLES_DRAW)
static void gles_prestart(void);
#else
static inline void gles_prestart(void)
{
}
#endif

void mbxr_reset(MbxR *r)
{
    gles_prestart();
    r->seg_len = 0;
    r->ntri = 0;
    r->ntex = 0;
    r->cont = false;
    r->stage_valid = 0;         /* program memory: re-uploaded per frame */
}

/* ------------------------------------------------------------------ */
/* save state                                                          */

/* Everything the OS driver does not resend per frame (draw state, the
 * vertex program and constants, texture layers), plus the segment and
 * scene in flight. Floats and the scene arrays are saved as host bytes:
 * save states are only loaded by the same binary. Not saved: the host
 * frame / depth buffers (cleared by every render job), debug and HUD
 * counters. */
static int mbxr_pre_save(void *opaque)
{
    MbxR *r = opaque;

    r->vm_seg_bytes = r->seg_len * sizeof(uint32_t);
    r->vm_tri_bytes = r->ntri * sizeof(MbxTri);
    r->vm_tex_bytes = r->ntex * sizeof(MbxTex);
    return 0;
}

static bool mbxr_sizes_ok(void *opaque, int version_id)
{
    MbxR *r = opaque;

    return r->vm_seg_bytes <= SEG_MAX * sizeof(uint32_t) &&
           r->vm_seg_bytes % sizeof(uint32_t) == 0 &&
           r->vm_tri_bytes <= TRI_MAX * sizeof(MbxTri) &&
           r->vm_tri_bytes % sizeof(MbxTri) == 0 &&
           r->vm_tex_bytes <= TRI_MAX * sizeof(MbxTex) &&
           r->vm_tex_bytes % sizeof(MbxTex) == 0;
}

static int mbxr_post_load(void *opaque, int version_id)
{
    MbxR *r = opaque;

    gles_prestart();
    r->seg_len = r->vm_seg_bytes / sizeof(uint32_t);
    r->ntri = r->vm_tri_bytes / sizeof(MbxTri);
    r->ntex = r->vm_tex_bytes / sizeof(MbxTex);
    return 0;
}

const VMStateDescription vmstate_mbxr = {
    .name = "nano7-mbxr",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = mbxr_pre_save,
    .post_load = mbxr_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(isp, MbxR),
        VMSTATE_UINT32(b1, MbxR),
        VMSTATE_UINT32(region, MbxR),
        VMSTATE_UINT32(fmt, MbxR),
        VMSTATE_UINT32(b6, MbxR),
        VMSTATE_UINT32(b8, MbxR),
        VMSTATE_UINT32(cull, MbxR),
        VMSTATE_UINT32(keep, MbxR),
        VMSTATE_INT32(tex1, MbxR),
        VMSTATE_UINT32(fog_mode, MbxR),
        VMSTATE_BOOL(uclip, MbxR),
        VMSTATE_UINT32_ARRAY(stage, MbxR, 16),
        VMSTATE_UINT32(stage_valid, MbxR),
        VMSTATE_UINT32_2DARRAY(prog, MbxR, VGP_PROG_MAX, 2),
        VMSTATE_BUFFER_UNSAFE(point_half, MbxR, 0, sizeof(float)),
        VMSTATE_BOOL(cont, MbxR),
        VMSTATE_UINT32(cont_prim, MbxR),
        VMSTATE_UINT32(cont_ctl, MbxR),
        VMSTATE_BUFFER_UNSAFE(layer, MbxR, 0, sizeof(MbxTex) * 2),
        VMSTATE_BUFFER_UNSAFE(vp, MbxR, 0, sizeof(float) * 6),
        VMSTATE_BUFFER_UNSAFE(cst, MbxR, 0, sizeof(float) * NCONST * 4),
        VMSTATE_UINT32(vm_seg_bytes, MbxR),
        VMSTATE_UINT32(vm_tri_bytes, MbxR),
        VMSTATE_UINT32(vm_tex_bytes, MbxR),
        VMSTATE_VALIDATE("nano7-mbxr sizes", mbxr_sizes_ok),
        VMSTATE_VBUFFER_UINT32(seg, MbxR, 0, NULL, vm_seg_bytes),
        VMSTATE_VBUFFER_UINT32(tri, MbxR, 0, NULL, vm_tri_bytes),
        VMSTATE_VBUFFER_UINT32(texs, MbxR, 0, NULL, vm_tex_bytes),
        VMSTATE_END_OF_LIST()
    }
};

void mbxr_scene_begin(MbxR *r)
{
    r->ntri = 0;
    r->ntex = 0;
    r->seg_len = 0;
}

void mbxr_fifo_word(MbxR *r, uint32_t w)
{
    if (r->seg_len < SEG_MAX) {
        r->seg[r->seg_len++] = w;
    }
}

/* where mbxr_fifo_word puts them (both stay in place) */
void mbxr_fifo(MbxR *r, uint32_t **words, uint32_t **count, uint32_t *max)
{
    *words = r->seg;
    *count = &r->seg_len;
    *max = SEG_MAX;
}

/* ------------------------------------------------------------------ */
/* vertices -> triangles                                               */

/* words of one attribute from its format nibble: 1..4 = float1..4, 5 = packed
 * ubyte4 colour, 6 = short2, 8 = short4, 9..12 = GL_FIXED1..4 (1..4 words) */
static unsigned attr_words(unsigned n)
{
    if (n == 5 || n == ATTR_SHORT2) {
        return 1;
    }
    if (n == 8) {
        return 2;
    }
    if (n >= 9 && n <= 12) {
        return n - 8;
    }
    return n;
}

/* a vertex before the perspective divide: clip-space position (pixel
 * coordinates and w = 1 for batches without the vertex program) and the
 * plain attributes */
typedef struct ClipVtx {
    float p[4];
    float c[4];
    float u, v;
    float f;                    /* fog factor */
    float ed;                   /* eye distance (point sprites) */
    float u1, v1;               /* texture unit 1 */
    float ud;                   /* user clip plane distance (>= 0 kept) */
    uint32_t corner;            /* sprite corner word (slot 7) */
} ClipVtx;

static void store_tri(MbxR *r, const MbxVtx *a, const MbxVtx *b,
                      const MbxVtx *c, int tex, bool depth_only, bool vgp,
                      const float *fc)
{
    MbxTri *t;

    if (r->ntri >= TRI_MAX) {
        warn_once(r, 0, "scene has more than %u triangles", TRI_MAX);
        return;
    }
    if (a->iw <= 0 || b->iw <= 0 || c->iw <= 0) {
        return;                 /* w <= 0 left after clipping: degenerate */
    }
    if (r->cull) {
        float area = (b->x - a->x) * (c->y - a->y) -
                     (b->y - a->y) * (c->x - a->x);
        bool front = area < 0;

        if (r->cull == 3 || (r->cull == 1 && !front) ||
            (r->cull == 2 && front)) {
            return;
        }
    }
    t = &r->tri[r->ntri++];
    t->v[0] = *a;
    t->v[1] = *b;
    t->v[2] = *c;
    t->isp = r->isp;
    t->atest = r->b1;
    t->tex = tex;
    t->tex1 = r->tex1;
    t->depth_only = depth_only;
    t->no_depth_test = !vgp;    /* clears: always pass */
    t->flat = !(r->isp & ISP_GOURAUD);
    t->keep = r->keep;
    t->fog = (r->isp & ISP_FOG) && vgp && r->fog_mode != FOG_NONE;
    memcpy(t->fc, fc, sizeof(t->fc));
}

/* perspective divide + viewport; attributes are stored divided by w for
 * perspective-correct interpolation */
static void project(MbxR *r, const ClipVtx *cv, bool vgp, MbxVtx *o)
{
    float iw = 1;
    int k;

    if (vgp) {
        iw = cv->p[3] != 0 ? 1.f / cv->p[3] : 0;
        o->x = r->vp[0] + r->vp[1] * cv->p[0] * iw;
        o->y = r->vp[2] + r->vp[3] * cv->p[1] * iw;
        o->z = r->vp[4] + r->vp[5] * cv->p[2] * iw;
    } else {
        o->x = cv->p[0];
        o->y = cv->p[1];
        o->z = cv->p[2];
    }
    o->iw = iw;
    for (k = 0; k < 4; k++) {
        o->c[k] = cv->c[k] * iw;
    }
    o->u = cv->u * iw;
    o->u1 = cv->u1 * iw;
    o->v1 = cv->v1 * iw;
    o->f = cv->f * iw;
    o->v = cv->v * iw;
}

static void clip_lerp(const ClipVtx *a, const ClipVtx *b, float f, ClipVtx *o)
{
    int k;

    for (k = 0; k < 4; k++) {
        o->p[k] = a->p[k] + (b->p[k] - a->p[k]) * f;
        o->c[k] = a->c[k] + (b->c[k] - a->c[k]) * f;
    }
    o->u = a->u + (b->u - a->u) * f;
    o->u1 = a->u1 + (b->u1 - a->u1) * f;
    o->v1 = a->v1 + (b->v1 - a->v1) * f;
    o->ud = a->ud + (b->ud - a->ud) * f;
    o->f = a->f + (b->f - a->f) * f;
    o->v = a->v + (b->v - a->v) * f;
}

/*
 * Near-plane clipping (Session 38), GL convention z >= -w (the viewport z
 * row maps NDC -1..1 to depth 0..1): Sutherland-Hodgman on the triangle in
 * clip space, keeping the vertex order (so the winding the culling sees is
 * unchanged), then a fan of the 3 or 4 vertices. Only the near plane is
 * clipped: x / y are bounded by the rasterizer's screen box, and far
 * fragments (depth > 1) fail the depth test against the cleared 1.0.
 * Batches without the vertex program are already in pixels.
 */
/* clip distance of a vertex against plane k: 0 = near (z >= -w), 1 = the
 * user clip plane (VGP clip-distance output, Session 57) */
static inline float clip_dist(const ClipVtx *v, int k)
{
    return k == 0 ? v->p[2] + v->p[3] : v->ud;
}

/* Sutherland-Hodgman of polygon in[0..n) against plane k into out; vertex
 * order kept (so the cull winding is unchanged) */
static int clip_poly(const ClipVtx *in, int n, int k, ClipVtx *out)
{
    int i, m = 0;

    for (i = 0; i < n; i++) {
        const ClipVtx *a = &in[i], *b = &in[(i + 1) % n];
        float da = clip_dist(a, k), db = clip_dist(b, k);

        if (da >= 0) {
            out[m++] = *a;
        }
        if ((da >= 0) != (db >= 0)) {
            clip_lerp(a, b, da / (da - db), &out[m++]);
        }
    }
    return m;
}

static void emit_tri(MbxR *r, const ClipVtx *a, const ClipVtx *b,
                     const ClipVtx *c, int tex, bool depth_only, bool vgp)
{
    /* GL provoking vertex for flat shading: the last one of the triangle
     * (strips / fans / lists keep it last in this emit order), taken before
     * clipping can replace it */
    const float *fc = c->c;
    ClipVtx poly[2][8];
    MbxVtx pv[8];
    int i, k, n = 3, cur = 0;

    poly[0][0] = *a;
    poly[0][1] = *b;
    poly[0][2] = *c;
    if (!vgp) {
        for (i = 0; i < 3; i++) {
            project(r, &poly[0][i], false, &pv[i]);
        }
        store_tri(r, &pv[0], &pv[1], &pv[2], tex, depth_only, false, fc);
        return;
    }
    for (k = 0; k < (r->uclip ? 2 : 1) && n >= 3; k++) {
        bool all_in = true;

        for (i = 0; i < n; i++) {
            all_in &= clip_dist(&poly[cur][i], k) >= 0;
        }
        if (!all_in) {
            n = clip_poly(poly[cur], n, k, poly[cur ^ 1]);
            cur ^= 1;
        }
    }
    if (n < 3) {
        return;                 /* entirely clipped away */
    }
    for (i = 0; i < n; i++) {
        project(r, &poly[cur][i], true, &pv[i]);
    }
    for (i = 2; i < n; i++) {
        store_tri(r, &pv[0], &pv[i - 1], &pv[i], tex, depth_only, true, fc);
    }
}

static float dot3(const float *a, const float *b)
{
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static void norm3(float *v)
{
    float l = sqrtf(dot3(v, v));

    if (l > 0) {
        v[0] /= l;
        v[1] /= l;
        v[2] /= l;
    }
}

static bool lit_draw(MbxR *r)
{
    return (r->stage[STAGE_ANY] >> 24) == 0x05;
}

/* GL ES 1.1 fixed-function lighting of one vertex (object-space position
 * and normal, vertex colour vc for colour material) into out[4] */
static void light_vertex(MbxR *r, const float *pos, const float *nrm,
                         const float *vc, float *out)
{
    float (*c)[4] = r->cst;
    float ep[3], n[3], mat[4][4];
    unsigned ndir = STAGE_LOOP(r->stage[STAGE_DIR]);
    unsigned npos = STAGE_LOOP(r->stage[STAGE_POS]), l = 0, cnt, k, t;

    for (k = 0; k < 3; k++) {
        ep[k] = c[CST_EYE + k][0] * pos[0] + c[CST_EYE + k][1] * pos[1] +
                c[CST_EYE + k][2] * pos[2] + c[CST_EYE + k][3];
        n[k] = dot3(c[CST_NRM + k], nrm);
    }
    norm3(n);
    for (t = 0; t < 4; t++) {           /* colour material */
        for (k = 0; k < 4; k++) {
            mat[t][k] = c[CST_MAT + t][k] * c[CST_CM_MAT][t] +
                        vc[k] * c[CST_CM_VTX][t];
        }
    }
    for (k = 0; k < 3; k++) {
        out[k] = c[CST_SCENE][k] * (255.f / 256.f);
    }
    out[3] = mat[1][3];                 /* material diffuse alpha */
    for (cnt = 0; cnt < ndir + npos && l < MAX_LIGHTS; cnt++) {
        const float *b = c[CST_LIGHT + LIGHT_STRIDE * l];
        bool positional = cnt >= ndir;
        float L[3], H[3], ndl, ndh, att = 1, spot = 1, sp = 0;

        if ((b[3] != 0) != positional) {
            if (!positional) {
                cnt = ndir - 1;         /* fewer directional lights */
            }
            continue;
        }
        if (!positional) {
            memcpy(L, c[CST_LIGHT + LIGHT_STRIDE * l + 1], sizeof(L));
            memcpy(H, b, sizeof(H));
        } else {
            const float *sd = c[CST_LIGHT + LIGHT_STRIDE * l + 1];
            const float *se = c[CST_LIGHT + LIGHT_STRIDE * l + 5];
            const float *ka = c[CST_LIGHT + LIGHT_STRIDE * l + 6];
            float d;

            for (k = 0; k < 3; k++) {
                L[k] = b[k] - ep[k];
            }
            d = sqrtf(dot3(L, L));
            norm3(L);
            att = ka[0] + ka[1] * d + ka[2] * d * d;
            att = att > 0 ? 1.f / att : 1;
            if (se[2] != 0) {           /* spot */
                float sdl = -dot3(L, sd);

                spot = sdl < se[1] ? 0 : powf(MAX(sdl, 0), se[0]);
            }
            H[0] = L[0];
            H[1] = L[1];
            H[2] = L[2] + 1;            /* infinite viewer */
            norm3(H);
        }
        ndl = dot3(n, L);
        ndh = dot3(n, H);
        if (ndl > 0 && ndh > 0) {
            sp = powf(ndh, c[CST_SHININESS][0]);
        }
        ndl = MAX(ndl, 0);
        for (k = 0; k < 3; k++) {
            out[k] += att * spot *
                      (c[CST_LIGHT + LIGHT_STRIDE * l + 2][k] * mat[0][k] +
                       ndl * c[CST_LIGHT + LIGHT_STRIDE * l + 3][k] *
                       mat[1][k] +
                       sp * c[CST_LIGHT + LIGHT_STRIDE * l + 4][k] *
                       mat[2][k]);
        }
        l++;
    }
    for (k = 0; k < 4; k++) {
        out[k] = out[k] < 0 ? 0 : out[k] > 1 ? 1 : out[k];
    }
}

/* one screen-aligned square of half side h (pixels) around cv: a plain
 * point keeps its own uv; a sprite (spr = its 4 strip vertices) places
 * each vertex by its corner word and takes uv = the corner */
static void emit_point(MbxR *r, const ClipVtx *cv, float h,
                       const ClipVtx *spr, int tex, bool depth_only,
                       bool vgp)
{
    static const uint32_t plain[4] = { 0x00000000u, 0x00000001u,
                                       0x00010000u, 0x00010001u };
    MbxVtx c, q[4];
    int k;

    if (vgp && (cv->p[2] + cv->p[3] < 0 || (r->uclip && cv->ud < 0))) {
        return;                 /* near plane / user clip plane */
    }
    project(r, cv, vgp, &c);
    for (k = 0; k < 4; k++) {
        uint32_t w = spr ? spr[k].corner : plain[k];
        float cx = w & 0xffff, cy = w >> 16;

        q[k] = c;
        q[k].x = c.x + (2 * cx - 1) * h;
        q[k].y = c.y + (2 * cy - 1) * h;
        if (spr) {
            q[k].u = cx * c.iw;
            q[k].v = cy * c.iw;
        }
    }
    /* strip order: (0,1,2), (2,1,3) */
    store_tri(r, &q[0], &q[1], &q[2], tex, depth_only, vgp, cv->c);
    store_tri(r, &q[2], &q[1], &q[3], tex, depth_only, vgp, cv->c);
}

/* one line segment a-b of half width h (pixels): near-clipped in clip
 * space, projected, then GL's wide-line rectangle as two triangles; the
 * flat colour is the second vertex's (GL's provoking vertex for lines) */
static void emit_line(MbxR *r, const ClipVtx *a, const ClipVtx *b, float h,
                      int tex, bool depth_only, bool vgp)
{
    ClipVtx e[2] = { *a, *b };
    MbxVtx p[2], q[4];
    float da, db, dx, dy;
    int k;

    for (k = 0; vgp && k < (r->uclip ? 2 : 1); k++) {
        ClipVtx s0 = e[0], s1 = e[1];

        da = clip_dist(&s0, k);
        db = clip_dist(&s1, k);
        if (da < 0 && db < 0) {
            return;
        }
        if (da < 0) {
            clip_lerp(&s0, &s1, da / (da - db), &e[0]);
        } else if (db < 0) {
            clip_lerp(&s0, &s1, da / (da - db), &e[1]);
        }
    }
    project(r, &e[0], vgp, &p[0]);
    project(r, &e[1], vgp, &p[1]);
    dx = p[1].x - p[0].x;
    dy = p[1].y - p[0].y;
    for (k = 0; k < 4; k++) {
        q[k] = p[k >> 1];
        if (fabsf(dx) >= fabsf(dy)) {
            q[k].y += k & 1 ? h : -h;       /* x-major: vertical extent */
        } else {
            q[k].x += k & 1 ? h : -h;
        }
    }
    store_tri(r, &q[0], &q[1], &q[2], tex, depth_only, vgp, b->c);
    store_tri(r, &q[2], &q[1], &q[3], tex, depth_only, vgp, b->c);
}

/* GL point-parameter size of a sprite, from c99 / c100 */
static float sprite_size(MbxR *r, float d)
{
    const float *a = r->cst[CST_PT_ATT], *ps = r->cst[CST_PT_SIZE];
    float k = a[0] + a[1] * d + a[2] * d * d;
    float sz = ps[2] * (k > 0 ? sqrtf(1.f / k) : 1.f);

    return MIN(MAX(sz, ps[0]), ps[1] > 0 ? ps[1] : sz);
}

/* the texture matrix of unit n on (s, t), when its program stage is more
 * than a copy (descriptor: last - first instruction > 0) */
static void tex_matrix(MbxR *r, int n, float *s, float *t)
{
    uint32_t d = r->stage[STAGE_TEX0 + n];
    const float (*m)[4] = (const float (*)[4])r->cst[CST_TEXMAT + 3 * n];
    float in[2] = { *s, *t }, q;

    if (((d >> 8) & 0xff) <= (d & 0xff)) {
        return;                 /* identity: a plain copy stage */
    }
    q = m[2][0] * in[0] + m[2][1] * in[1] + m[2][3];
    q = q != 0 ? 1.f / q : 1.f;
    *s = (m[0][0] * in[0] + m[0][1] * in[1] + m[0][3]) * q;
    *t = (m[1][0] * in[0] + m[1][1] * in[1] + m[1][3]) * q;
}

/*
 * VGP microcode interpreter (Session 56). The driver's fixed-function
 * programs are pre-encoded fragment templates (.data 0x0874f680..; IDs by
 * stage, table 0x08750738) uploaded per stage; this executes the uploaded
 * program memory instead of high-level emulation. Encoding (decoded from the
 * templates, validated against the HLE outputs of gltest 0..74):
 *   word A: 31:24 / 23:16 / 15:8 = swizzle of src2 / src1 / src0 (2 bits per
 *     component, e4 = xyzw); bits 7:5 negate src2 / src1 / src0 (bit 5 =
 *     src0); 4:0 opcode: 01 MOV, 02 ADD, 03 MAD, 04 MUL, 05 RCP, 06 RSQ,
 *     07 DP3, 08 DP4, 09 MIN, 0a MAX, 0c SGE, 0f LIT, 10 DST, 12 ARL (a0 =
 *     floor), 13 EX2; scalar ops (RCP / RSQ / EX2) read the LAST component of
 *     the swizzle (bits 7:6: e4 -> .w).
 *   word B: 31:26 destination (0 position, 1 colour - BGRA, 2 fog (.w),
 *     3 texcoord 0, 4 texcoord 1, 5 clip distances, 16 + n temp rn), 25:22
 *     write mask (x = bit 22), per source k: file at 17:16 + 2k (0 input,
 *     1 constant, 2 temp), index at 3:0 + 4k; constants: c[base + (idx8 &
 *     0x7f) + (idx8 & 0x80 ? a0 : 0)], idx8 = bits 15:12 << 4 | index.
 *   stage descriptor: 7:0 first, 15:8 last instruction, 23:20 constant base
 *     / 16, 19:16 loop count - 1 (light stages 8 / 9 only).
 * The control word's bits 15:0 select the stages, run in bit order. Inputs:
 * vertex-format slots (floats; 5 = ubyte4 as (b0, b1, b2, b3) / 255, 7 =
 * u16 x2, 8 = s16 x4), default (0, 0, 0, 1).
 */
#define VGP_OUT             6
#define VGP_TEMPS           48

static void vgp_inputs(uint32_t fmt, const uint32_t *p, float in[8][4])
{
    unsigned k, i, off = 0;

    for (k = 0; k < 8; k++) {
        unsigned nib = (fmt >> (4 * k)) & 0xf;

        in[k][0] = in[k][1] = in[k][2] = 0;
        in[k][3] = 1;
        switch (nib) {
        case 0:
            break;
        case 5:
            for (i = 0; i < 4; i++) {
                in[k][i] = ((p[off] >> (8 * i)) & 0xff) / 255.f;
            }
            off++;
            break;
        case ATTR_SHORT2:
            in[k][0] = p[off] & 0xffff;
            in[k][1] = p[off] >> 16;
            off++;
            break;
        case ATTR_SHORT4:
            in[k][0] = (int16_t)p[off];
            in[k][1] = (int16_t)(p[off] >> 16);
            in[k][2] = (int16_t)p[off + 1];
            in[k][3] = (int16_t)(p[off + 1] >> 16);
            off += 2;
            break;
        case 9: case 10: case 11: case 12:
            for (i = 0; i < nib - 8 && i < 4; i++) {
                in[k][i] = (float)(int32_t)p[off + i] / 65536.f;
            }
            off += nib - 8;
            break;
        default:
            for (i = 0; i < nib && i < 4; i++) {
                in[k][i] = f32(p[off + i]);
            }
            off += nib;
            break;
        }
    }
}

static void vgp_run(MbxR *r, uint32_t ctl, const float in[8][4],
                    float out[VGP_OUT][4])
{
    float t[VGP_TEMPS][4];
    int a0 = 0;
    unsigned bit, k, i;

    memset(t, 0, sizeof(t));
    for (k = 0; k < VGP_OUT; k++) {
        out[k][0] = out[k][1] = out[k][2] = 0;
        out[k][3] = 1;
    }
    for (bit = 0; bit < 16; bit++) {
        uint32_t d = r->stage[bit];
        unsigned st = d & 0xff, en = (d >> 8) & 0xff, base, loops, l, pc;

        if (!(ctl & (1u << bit))) {
            continue;
        }
        base = ((d >> 20) & 0xf) * 16;
        loops = bit == STAGE_DIR || bit == STAGE_POS ? ((d >> 16) & 0xf) + 1
                                                       : 1;
        for (l = 0; l < loops; l++) {
            for (pc = st; pc <= en && pc < VGP_PROG_MAX; pc++) {
                uint32_t A = r->prog[pc][0], B = r->prog[pc][1];

                r->st.vgp_ins++;
                unsigned op = A & 0x1f, dst = B >> 26, mask = (B >> 22) & 0xf;
                float s[3][4], res[4], *d4;

                for (k = 0; k < 3; k++) {
                    unsigned f = (B >> (16 + 2 * k)) & 3;
                    unsigned idx = (B >> (4 * k)) & 0xf;
                    unsigned swz = (A >> (8 + 8 * k)) & 0xff;
                    const float *v;
                    static const float zero[4];

                    if (f == 0) {
                        v = in[idx & 7];
                    } else if (f == 1) {
                        unsigned i8 = ((B >> 12) & 0xf) << 4 | idx;

                        v = r->cst[(base + (i8 & 0x7f) +
                                    (i8 & 0x80 ? a0 : 0)) & (NCONST - 1)];
                    } else if (f == 2) {
                        v = t[idx];
                    } else {
                        v = zero;
                    }
                    for (i = 0; i < 4; i++) {
                        s[k][i] = v[(swz >> (2 * i)) & 3];
                        if (A & (1u << (5 + k))) {
                            s[k][i] = -s[k][i];
                        }
                    }
                }
                switch (op) {
                case 0x01:
                    memcpy(res, s[0], sizeof(res));
                    break;
                case 0x02:
                    for (i = 0; i < 4; i++) {
                        res[i] = s[0][i] + s[1][i];
                    }
                    break;
                case 0x03:
                    for (i = 0; i < 4; i++) {
                        res[i] = s[0][i] * s[1][i] + s[2][i];
                    }
                    break;
                case 0x04:
                    for (i = 0; i < 4; i++) {
                        res[i] = s[0][i] * s[1][i];
                    }
                    break;
                case 0x05:
                    res[0] = 1.f / s[0][3];
                    res[1] = res[2] = res[3] = res[0];
                    break;
                case 0x06:
                    res[0] = 1.f / sqrtf(fabsf(s[0][3]));
                    res[1] = res[2] = res[3] = res[0];
                    break;
                case 0x07:
                    res[0] = s[0][0] * s[1][0] + s[0][1] * s[1][1] +
                             s[0][2] * s[1][2];
                    res[1] = res[2] = res[3] = res[0];
                    break;
                case 0x08:
                    res[0] = s[0][0] * s[1][0] + s[0][1] * s[1][1] +
                             s[0][2] * s[1][2] + s[0][3] * s[1][3];
                    res[1] = res[2] = res[3] = res[0];
                    break;
                case 0x09:
                    for (i = 0; i < 4; i++) {
                        res[i] = MIN(s[0][i], s[1][i]);
                    }
                    break;
                case 0x0a:
                    for (i = 0; i < 4; i++) {
                        res[i] = MAX(s[0][i], s[1][i]);
                    }
                    break;
                case 0x0c:
                    for (i = 0; i < 4; i++) {
                        res[i] = s[0][i] >= s[1][i] ? 1.f : 0.f;
                    }
                    break;
                case 0x0f:                      /* LIT */
                    res[0] = res[3] = 1;
                    res[1] = MAX(s[0][0], 0.f);
                    res[2] = s[0][0] > 0 ?
                             (s[0][1] > 0 ? powf(s[0][1], s[0][3]) :
                              s[0][3] == 0 ? 1.f : 0.f) : 0.f;
                    break;
                case 0x10:                      /* DST */
                    res[0] = 1;
                    res[1] = s[0][1] * s[1][1];
                    res[2] = s[0][2];
                    res[3] = s[1][3];
                    break;
                case 0x12:                      /* ARL */
                    a0 = (int)floorf(s[0][0]);
                    continue;
                case 0x13:
                    res[0] = exp2f(s[0][3]);
                    res[1] = res[2] = res[3] = res[0];
                    break;
                default:
                    warn_once(r, 13, "VGP opcode 0x%02x not modeled", op);
                    continue;
                }
                d4 = dst >= 16 ? (dst - 16 < VGP_TEMPS ? t[dst - 16] : NULL) :
                     dst < VGP_OUT ? out[dst] : NULL;
                for (i = 0; d4 && i < 4; i++) {
                    if (mask & (1u << i)) {
                        d4[i] = res[i];
                    }
                }
            }
        }
    }
}

/* the colour output (BGRA, scaled by 256/255 by the programs) as the TA
 * converts it: floor to 8 bits, then this renderer's RGBA floats */
static float vgp_col(float x)
{
    int b = (int)floorf(MAX(x, 0.f) * 255.f + 1e-4f);

    return MIN(b, 255) / 255.f;
}

/* NANO7_MBXR_VPDUMP: one JSON line per transformed draw of frame
 * VPDUMP_FRAME - program, stage descriptors, constants, raw vertices and the
 * HLE outputs - the ground truth for the vertex program interpreter */
static void vp_dump(MbxR *r, uint32_t prim, uint32_t ctl, const uint32_t *v,
                    unsigned stride, unsigned nv, const ClipVtx *vx)
{
    FILE *f = r->vpdump;
    unsigned i, k;

    fprintf(f, "{\"prim\":%u,\"ctl\":%u,\"fmt\":%u,\"isp\":%u,"
            "\"stride\":%u,\"stage\":[", prim, ctl, r->fmt, r->isp, stride);
    for (i = 0; i < 16; i++) {
        fprintf(f, "%s%u", i ? "," : "", r->stage[i]);
    }
    fprintf(f, "],\"prog\":[");
    for (i = 0; i < VGP_PROG_MAX; i++) {
        fprintf(f, "%s[%u,%u]", i ? "," : "", r->prog[i][0], r->prog[i][1]);
    }
    fprintf(f, "],\"cst\":[");
    for (i = 0; i < NCONST; i++) {
        fprintf(f, "%s[%.9g,%.9g,%.9g,%.9g]", i ? "," : "", r->cst[i][0],
                r->cst[i][1], r->cst[i][2], r->cst[i][3]);
    }
    fprintf(f, "],\"vtx\":[");
    for (i = 0; i < nv; i++) {
        fprintf(f, "%s[", i ? "," : "");
        for (k = 0; k < stride; k++) {
            fprintf(f, "%s%u", k ? "," : "", v[i * stride + k]);
        }
        fprintf(f, "]");
    }
    fprintf(f, "],\"out\":[");
    for (i = 0; i < nv; i++) {
        const ClipVtx *o = &vx[i];

        fprintf(f, "%s{\"p\":[%.9g,%.9g,%.9g,%.9g],\"c\":[%.9g,%.9g,%.9g,"
                "%.9g],\"uv\":[%.9g,%.9g],\"uv1\":[%.9g,%.9g],\"f\":%.9g}",
                i ? "," : "", o->p[0], o->p[1], o->p[2], o->p[3], o->c[0],
                o->c[1], o->c[2], o->c[3], o->u, o->v, o->u1, o->v1, o->f);
    }
    fprintf(f, "]}\n");
    fflush(f);
}

static void draw(MbxR *r, uint32_t prim, uint32_t ctl, const uint32_t *v,
                 uint32_t nw)
{
    unsigned sz[8], off[8], stride = 0, i, n, k;
    bool vgp = ctl & DRAW_VGP;

    /* user clip plane (Session 57): control-word stage bit 5 (template ID 39:
     * clip distance oext.z = eye position . c93) and the clip enable bit 20;
     * the only plane the driver's templates support is GL_CLIP_PLANE0 */
    r->uclip = vgp && !r->vgp_hle && (ctl & CTL_UCLIP) == CTL_UCLIP;
    bool has_col, has_uv, has_uv1, depth_only;
    int tex = -1;
    ClipVtx *vx;

    for (i = 0; i < 8; i++) {
        sz[i] = attr_words((r->fmt >> (4 * i)) & 0xf);
        off[i] = stride;
        stride += sz[i];
    }
    if (!sz[0] || !stride) {
        warn_once(r, 1, "draw with vertex format 0x%x", r->fmt);
        return;
    }
    has_col = sz[2] != 0;
    has_uv = sz[3] >= 2;
    depth_only = (!vgp && !has_col) || (r->isp & ISP_NO_COLOR);
    r->keep = 0;
    if (r->isp & ISP_MASKED) {
        unsigned m = LAYER_CMASK(r->layer[0].w[0]);

        r->keep = (m & 1 ? 0x000000ffu : 0) | (m & 2 ? 0x0000ff00u : 0) |
                  (m & 4 ? 0x00ff0000u : 0) | (m & 8 ? 0xff000000u : 0);
    }
    if ((has_uv || sz[SPRITE_SLOT]) && (r->layer[0].w[1] & 0xffffff) &&
        r->ntex < TRI_MAX) {
        r->texs[r->ntex] = r->layer[0];
        tex = r->ntex++;
    }
    /* texture unit 1: control word bit 13, layer 1, texcoords in slot 4 */
    has_uv1 = vgp && (ctl & CTL_TEX1) && sz[UV1_SLOT] >= 2 &&
              (r->layer[1].w[1] & 0xffffff) && r->ntex < TRI_MAX;
    r->tex1 = -1;
    if (has_uv1) {
        r->texs[r->ntex] = r->layer[1];
        r->tex1 = r->ntex++;
    }
    n = nw / stride;
    if (!n) {
        return;
    }
    if (r->stats) {
        uint32_t key[5] = { r->isp, r->b1, r->fmt,
                            tex >= 0 ? r->layer[0].w[0] : 0, ctl }, j;

        for (j = 0; j < r->st_cnt && memcmp(r->st_key[j], key, 20); j++) {
        }
        if (j == r->st_cnt && j < 64) {
            memcpy(r->st_key[j], key, 20);
            r->st_n[j] = 0;
            r->st_cnt++;
        }
        if (j < 64) {
            r->st_n[j] += n;
        }
    }
    vx = g_new(ClipVtx, n);
    for (i = 0; i < n; i++) {
        const uint32_t *p = v + i * stride;
        float x = f32(p[off[0]]), y = sz[0] > 1 ? f32(p[off[0] + 1]) : 0;
        float z = sz[0] > 2 ? f32(p[off[0] + 2]) : 0;
        ClipVtx *o = &vx[i];

        if (vgp) {
            float in[4] = { x, y, z, 1 };
            int j;

            for (j = 0; j < 4; j++) {
                o->p[j] = 0;
                for (k = 0; k < 4; k++) {
                    o->p[j] += r->cst[j][k] * in[k];
                }
            }
        } else {
            o->p[0] = x;
            o->p[1] = y;
            o->p[2] = z;
            o->p[3] = 1;
        }
        if (has_col) {
            uint32_t c = p[off[2]];

            for (k = 0; k < 4; k++) {
                o->c[k] = ((c >> (8 * k)) & 0xff) / 255.f;
            }
        } else if (vgp) {
            /* no colour array: the driver's program outputs constant c15 =
             * glColor (ubyte / 255 scaled by 256 / 255, e.g. 1.0039) */
            for (k = 0; k < 4; k++) {
                float c = r->cst[15][k] * (255.f / 256.f);

                o->c[k] = c < 0 ? 0 : c > 1 ? 1 : c;
            }
        } else {
            for (k = 0; k < 4; k++) {
                o->c[k] = 1;    /* white */
            }
        }
        if (vgp && sz[1] && lit_draw(r)) {
            unsigned nib = (r->fmt >> 4) & 0xf;
            float pos[3] = { x, y, z }, nrm[3], lc[4];
            bool known = true;

            if (nib == 3) {
                for (k = 0; k < 3; k++) {
                    nrm[k] = f32(p[off[1] + k]);
                }
            } else if (nib == ATTR_SHORT4) {
                const float *dc = r->cst[CST_NRM_DECODE];
                int16_t q[3] = { p[off[1]], p[off[1]] >> 16, p[off[1] + 1] };

                for (k = 0; k < 3; k++) {
                    nrm[k] = q[k] * dc[0] + dc[1];
                }
            } else {
                warn_once(r, 10, "lit draw with normal format nibble %u not "
                          "modeled: left unlit", nib);
                known = false;
            }
            if (known) {
                light_vertex(r, pos, nrm, o->c, lc);
                memcpy(o->c, lc, sizeof(lc));
            }
        }
        o->ud = 1;                  /* HLE: no user clip plane */
        o->u = has_uv ? f32(p[off[3]]) : 0;
        o->u1 = has_uv1 ? f32(p[off[UV1_SLOT]]) : 0;
        o->v1 = has_uv1 ? f32(p[off[UV1_SLOT] + 1]) : 0;
        o->f = 1;
        o->corner = sz[SPRITE_SLOT] ? p[off[SPRITE_SLOT]] : 0;
        o->ed = 0;
        if (vgp && sz[SPRITE_SLOT]) {
            float e[3];

            for (k = 0; k < 3; k++) {
                e[k] = r->cst[CST_EYE + k][0] * x + r->cst[CST_EYE + k][1] * y +
                       r->cst[CST_EYE + k][2] * z + r->cst[CST_EYE + k][3];
            }
            o->ed = sqrtf(dot3(e, e));
        }
        if (vgp && (r->isp & ISP_FOG) && r->fog_mode != FOG_NONE) {
            const float *e = r->cst[CST_EYE + 2], *fp = r->cst[CST_FOG];
            float d = fabsf(e[0] * x + e[1] * y + e[2] * z + e[3]), t;

            switch (r->fog_mode) {
            case FOG_LINEAR:
                o->f = (fp[0] - d) * fp[1];
                break;
            case FOG_EXP:
                o->f = exp2f(-fp[2] * d);
                break;
            default:
                t = fp[3] * d;
                o->f = exp2f(-t * t);
                break;
            }
            o->f = o->f < 0 ? 0 : o->f > 1 ? 1 : o->f;
        }
        o->v = has_uv ? f32(p[off[3] + 1]) : 0;
        if (vgp && has_uv) {
            tex_matrix(r, 0, &o->u, &o->v);
        }
        if (vgp && has_uv1) {
            tex_matrix(r, 1, &o->u1, &o->v1);
        }
    }
    if (r->vpdump && vgp && r->frames == VPDUMP_FRAME) {
        vp_dump(r, prim, ctl, v, stride, MIN(n, 8u), vx);
    }
    /* run the uploaded program per vertex - unless a stage it needs has not
     * been uploaded yet (after a snapshot resume the OS loaded the program
     * memory long before T0; the first draws then keep the HLE values) */
    if (!r->vgp_hle && (ctl & 0xffff & ~r->stage_valid) == 0) {
        for (i = 0; i < n; i++) {
            float in[8][4], out[VGP_OUT][4];
            ClipVtx *o = &vx[i];

            vgp_inputs(r->fmt, v + i * stride, in);
            vgp_run(r, ctl, in, out);
            r->st.verts++;
            if (r->vgp_check && !sz[SPRITE_SLOT]) {
                float dc = 0, dp = 0;
                int k2;

                for (k2 = 0; k2 < 4; k2++) {
                    float pv = fabsf(out[0][k2] - o->p[k2]);

                    dp = MAX(dp, pv / MAX(1.f, fabsf(o->p[k2])));
                }
                dc = MAX(MAX(fabsf(vgp_col(out[1][2]) - o->c[0]),
                             fabsf(vgp_col(out[1][1]) - o->c[1])),
                         MAX(fabsf(vgp_col(out[1][0]) - o->c[2]),
                             fabsf(vgp_col(out[1][3]) - o->c[3])));
                if ((dp > 1e-3 || dc > 2.f / 255) && !(r->warned & (1ull << 14))) {
                    r->warned |= 1ull << 14;
                    fprintf(stderr, "[nano7-mbxr] vgpcheck first diff: ctl "
                            "%08x fmt %x vgp %d stage %08x out p %g %g %g %g c "
                            "%g %g %g %g | hle p %g %g %g %g c %g %g %g %g\n",
                            ctl, r->fmt, vgp, r->stage[11], out[0][0],
                            out[0][1], out[0][2], out[0][3], out[1][2],
                            out[1][1], out[1][0], out[1][3], o->p[0], o->p[1],
                            o->p[2], o->p[3], o->c[0], o->c[1], o->c[2],
                            o->c[3]);
                }
                r->chk[0] = MAX(r->chk[0], dp);
                if (has_col || vgp) {
                    r->chk[1] = MAX(r->chk[1], dc);
                }
                if (has_uv) {
                    r->chk[2] = MAX(r->chk[2], MAX(fabsf(out[3][0] - o->u),
                                                   fabsf(out[3][1] - o->v)));
                }
                if (has_uv1) {
                    r->chk[3] = MAX(r->chk[3],
                                    MAX(fabsf(out[4][0] - o->u1),
                                        fabsf(out[4][1] - o->v1)));
                }
                if (r->isp & ISP_FOG) {
                    r->chk[4] = MAX(r->chk[4], fabsf(MIN(MAX(out[2][3], 0.f),
                                                         1.f) - o->f));
                }
                r->chk_n++;
            }
            memcpy(o->p, out[0], sizeof(o->p));
            o->c[0] = vgp_col(out[1][2]);
            o->c[1] = vgp_col(out[1][1]);
            o->c[2] = vgp_col(out[1][0]);
            o->c[3] = vgp_col(out[1][3]);
            o->u = out[3][0];
            o->v = out[3][1];
            o->u1 = out[4][0];
            o->v1 = out[4][1];
            o->f = (r->isp & ISP_FOG) ? MIN(MAX(out[2][3], 0.f), 1.f) : 1.f;
            o->ud = r->uclip ? out[5][2] : 1.f;
        }
    }
    r->cull = 0;                /* points / sprites / lines: no culling */
    if ((prim >> 28) == PRIM_LINES) {
        for (i = 0; i + 1 < n; i++) {
            emit_line(r, &vx[i], &vx[i + 1], r->point_half, tex, depth_only,
                      vgp);
        }
        g_free(vx);
        return;
    }
    if ((prim >> 28) == PRIM_POINTS) {
        for (i = 0; i < n; i++) {
            emit_point(r, &vx[i], r->point_half, NULL, tex, depth_only, vgp);
        }
        g_free(vx);
        return;
    }
    if (sz[SPRITE_SLOT] && r->vgp_hle) {   /* HLE: one point per 4 */
        for (i = 0; i + 3 < n; i += 4) {
            emit_point(r, &vx[i], sprite_size(r, vx[i].ed) / 2, &vx[i], tex,
                       depth_only, vgp);
        }
        g_free(vx);
        return;
    }
    r->cull = PRIM_CULL(prim);
    switch (prim >> 28) {
    case 4:                     /* strip */
        for (i = 2; i < n; i++) {
            if (i & 1) {
                emit_tri(r, &vx[i - 1], &vx[i - 2], &vx[i], tex, depth_only,
                         vgp);
            } else {
                emit_tri(r, &vx[i - 2], &vx[i - 1], &vx[i], tex, depth_only,
                         vgp);
            }
        }
        break;
    case 5:                     /* fan */
        for (i = 2; i < n; i++) {
            emit_tri(r, &vx[0], &vx[i - 1], &vx[i], tex, depth_only, vgp);
        }
        break;
    case 7:                     /* list */
        for (i = 0; i + 2 < n; i += 3) {
            emit_tri(r, &vx[i], &vx[i + 1], &vx[i + 2], tex, depth_only,
                     vgp);
        }
        break;
    default:
        warn_once(r, 2, "primitive word 0x%08x not modeled", prim);
        break;
    }
    g_free(vx);
}

/* primitive word, [points: half size], control word, vertices */
static void draw_cmd(MbxR *r, const uint32_t *s, uint32_t n)
{
    if ((s[0] >> 28) == PRIM_POINTS || (s[0] >> 28) == PRIM_LINES) {
        if (n >= 3) {
            r->point_half = f32(s[1]);
            r->cont_prim = s[0];
            r->cont_ctl = s[2];
            draw(r, s[0], s[2], &s[3], n - 3);
        }
    } else if (n >= 2) {
        r->cont_prim = s[0];
        r->cont_ctl = s[1];
        draw(r, s[0], s[1], &s[2], n - 2);
    }
}

void mbxr_get_stats(const MbxR *r, MbxrStats *st)
{
    *st = r->st;
}

/* parse one doorbell segment; v = the doorbell value (1 commit, 0 commit
 * with the draw left open: the next segment continues it) */
void mbxr_doorbell(MbxR *r, uint32_t v)
{
    const uint32_t *s = r->seg;
    uint32_t n = r->seg_len, i = 0, b;

    r->seg_len = 0;
    if (r->cont) {
        r->cont = v == 0;
        draw(r, r->cont_prim, r->cont_ctl, s, n);
        return;
    }
    r->cont_prim = 0;
    while (i < n) {
        uint32_t w = s[i];

        if ((w >> 28) == 0x8) {                 /* program upload */
            uint32_t j = i + 1, bit;

            for (bit = 0; bit < 16; bit++) {    /* descriptors, bit order */
                if ((w & (1u << bit)) && j < n) {
                    r->stage[bit] = s[j++];
                    r->stage_valid |= 1u << bit;
                }
            }
            i += 1 + ctpop32(w & 0xffff);       /* + descriptors */
            if (i < n && (s[i] >> 28) == 0x9) {
                uint32_t a = (s[i] >> 16) & 0xfff, e = s[i] & 0xfff;
                uint32_t len = 2 * (e >= a ? e - a + 1 : 0);

                if ((w & 0xffff) == 0x4000 && len && i + len < n) {
                    uint32_t last = s[i + len];         /* fog stage */

                    r->fog_mode = last == 0x0a09005b ? FOG_LINEAR :
                                  last == 0x0a020005 ? FOG_EXP :
                                  last == 0x0a020006 ? FOG_EXP2 : FOG_NONE;
                    if (r->fog_mode == FOG_NONE) {
                        warn_once(r, 9, "fog program stage ending 0x%08x "
                                  "not recognised", last);
                    }
                }
                for (j = 0; a + j <= e && a + j < VGP_PROG_MAX &&
                            i + 2 + 2 * j < n; j++) {
                    r->prog[a + j][0] = s[i + 1 + 2 * j];
                    r->prog[a + j][1] = s[i + 2 + 2 * j];
                }
                i += 1 + len;
            }
        } else if ((w >> 24) == 0xa0) {         /* constants */
            uint32_t a = (w >> 16) & 0xff, e = w & 0xff, c;

            i++;
            for (c = a; c <= e && i + 4 <= n; c++, i += 4) {
                r->cst[c][0] = f32(s[i]);
                r->cst[c][1] = f32(s[i + 1]);
                r->cst[c][2] = f32(s[i + 2]);
                r->cst[c][3] = f32(s[i + 3]);
            }
        } else if ((w >> 28) == 0x1) {          /* draw */
            uint32_t m = w & 0xfff;

            i++;
            for (b = 0; b <= 11 && i < n; b++) {
                if (!(m & (1u << b))) {
                    continue;
                }
                switch (b) {
                case 0: r->isp = s[i++]; break;
                case 1: r->b1 = s[i++]; break;
                case 2: case 3:
                    if (i + 3 <= n) {
                        memcpy(r->layer[b - 2].w, &s[i], 12);
                    }
                    i += 3;
                    break;
                case 4: r->region = s[i++]; break;
                case 5: r->fmt = s[i++]; break;
                case 6: r->b6 = s[i++]; break;
                case 7:
                    if (i + 6 <= n) {
                        int k;

                        for (k = 0; k < 6; k++) {
                            r->vp[k] = f32(s[i + k]);
                        }
                    }
                    i += 6;
                    break;
                case 8: r->b8 = s[i++]; break;
                case 9: case 10: case 11: i++; break;
                }
            }
            if (r->dump_isp && r->isp == r->dump_isp) {
                uint32_t k;

                r->dump_isp = 0;                /* once */
                fprintf(stderr, "[nano7-mbxr] segment of isp %08x:", r->isp);
                for (k = 0; k < n; k++) {
                    fprintf(stderr, "%s%08x", k % 8 ? " " : "\n  ", s[k]);
                }
                fputc('\n', stderr);
            }
            draw_cmd(r, &s[i], n - i);
            i = n;                              /* vertices to the end */
        } else if (w == 0xf0000000) {
            i++;
        } else if ((w >> 28) == 4 || (w >> 28) == 5 || (w >> 28) == 7 ||
                   (w >> 28) == PRIM_POINTS || (w >> 28) == PRIM_LINES) {
            /* draw with unchanged state: no 0x1 header, the primitive word
             * comes first (Blocks: 0x70060000) */
            draw_cmd(r, &s[i], n - i);
            i = n;
        } else {
            warn_once(r, 4, "unknown TA command word 0x%08x", w);
            break;
        }
    }
    r->cont = v == 0 && r->cont_prim;   /* a draw left open */
}

/* ------------------------------------------------------------------ */
/* memory through the MBX MMU                                          */

/* host pointer to guest page pa (RAM only), else NULL.  Two remembered
 * RAM runs: GPU page tables and textures may sit in different regions. */
static const uint8_t *ram_page(uint32_t pa)
{
    /* base may be NULL: the native-run engine maps guest RAM at its own
     * addresses.  An unused entry has hi 0. */
    static struct {
        const uint8_t *base;
        uint32_t lo, hi;
    } run[2];
    MemoryRegionSection sec;
    int k;

    for (k = 0; k < 2; k++) {
        if (pa >= run[k].lo && pa < run[k].hi) {
            if (k) {                    /* most recent first */
                typeof(run[0]) t = run[0];

                run[0] = run[1];
                run[1] = t;
            }
            return run[0].base + (pa & ~0xfffu);
        }
    }
    /* the visible run of one region around pa: from its 64 MB boundary (all
     * of DRAM), or from pa on if something else lies in between */
    sec = memory_region_find(get_system_memory(), pa & ~0x3ffffffu,
                             0x100000000ull - (pa & ~0x3ffffffu));
    if (sec.mr && (sec.offset_within_address_space > (pa & ~0xfffu) ||
                   sec.offset_within_address_space + int128_get64(sec.size) <=
                   pa)) {
        memory_region_unref(sec.mr);
        sec = memory_region_find(get_system_memory(), pa & ~0xfffu,
                                 0x100000000ull - (pa & ~0xfffu));
    }
    if (!sec.mr) {
        return NULL;
    }
    if (!memory_region_is_ram(sec.mr)) {
        memory_region_unref(sec.mr);
        return NULL;
    }
    run[1] = run[0];
    run[0].lo = sec.offset_within_address_space;
    run[0].hi = run[0].lo + int128_get64(sec.size);
    run[0].base = (const uint8_t *)memory_region_get_ram_ptr(sec.mr) +
                  sec.offset_within_region - run[0].lo;
    memory_region_unref(sec.mr);
    return run[0].base + (pa & ~0xfffu);
}

static bool mmu_pa(const uint32_t *core, uint32_t va, uint32_t *pa)
{
    uint32_t root = core[(0x1000 >> 2) + ((va >> 22) & 7)], pte;
    const uint8_t *tab;

    if (!root || (va >> 25)) {
        return false;
    }
    tab = ram_page(root);
    if (tab) {
        pte = ldl_le_p(tab + ((va >> 12) & 0x3ff) * 4);
    } else {
        pte = address_space_ldl_le(&address_space_memory,
                                   (root & ~0xfffu) + ((va >> 12) & 0x3ff) * 4,
                                   MEMTXATTRS_UNSPECIFIED, NULL);
    }
    if (pte < 0x08000000 || pte >= 0x0c000000) {
        return false;
    }
    *pa = (pte & ~0xfffu) | (va & 0xfff);
    return true;
}

/* copy len bytes from / to GPU virtual memory, page by page */
static bool gpu_rw(const uint32_t *core, uint32_t va, void *buf, uint32_t len,
                   bool write)
{
    uint8_t *p = buf;

    while (len) {
        uint32_t pa, next, n = MIN(len, 0x1000 - (va & 0xfff));
        const uint8_t *hp;

        if (!mmu_pa(core, va, &pa)) {
            return false;
        }
        while (write && n < len && mmu_pa(core, va + n, &next) &&
               next == pa + n) {        /* one write per physical run */
            n += MIN(len - n, 0x1000);
        }
        if (!write && (hp = ram_page(pa))) {
            memcpy(p, hp + (pa & 0xfff), n);
        } else if (write) {
            address_space_write(&address_space_memory, pa,
                                MEMTXATTRS_UNSPECIFIED, p, n);
        } else {
            address_space_read(&address_space_memory, pa,
                               MEMTXATTRS_UNSPECIFIED, p, n);
        }
        va += n;
        p += n;
        len -= n;
    }
    return true;
}

/* ------------------------------------------------------------------ */
/* textures                                                            */

#define MIP_MAX         12

/*
 * Texture layer word 1 bits 31:26 = filter (gltest variants 0, 27-33; one
 * bit serves both GL_TEXTURE_MIN_FILTER and MAG_FILTER):
 *   NEAREST 0x12......, LINEAR 0x92, NEAREST_MIPMAP_NEAREST 0x32,
 *   LINEAR_MIPMAP_NEAREST 0xb2, NEAREST_MIPMAP_LINEAR 0x4e,
 *   LINEAR_MIPMAP_LINEAR 0xce
 * bit 31 bilinear within a level, bit 29 mipmapped (nearest level), bit 30
 * mipmapped (blend of the two nearest levels; bits 27:26 come with it).
 * Mip levels follow level 0 contiguously, largest first, each twiddled on
 * its own, down to 1x1 (64x64 ARGB8888: +0, +16384, +20480, +21504, +21760,
 * +21824, +21840; no padding seen).
 */
#define TEX_BILINEAR    (1u << 31)
#define TEX_MIP_LINEAR  (1u << 30)
#define TEX_MIP_NEAREST (1u << 29)

typedef struct HostTex {
    uint32_t key[3];
    unsigned w, h;              /* level 0 */
    uint32_t *texel;            /* linear ARGB8888, all levels */
    bool linear;                /* bilinear filter (word 1 bit 31) */
    bool clamp_s, clamp_t;      /* GL_CLAMP_TO_EDGE (word 0 bits 31 / 29) */
    bool mip, mip_linear;
    unsigned nlev, lw[MIP_MAX], lh[MIP_MAX], off[MIP_MAX];
    /* lazy (texel == NULL): texels are read from guest RAM and converted
     * when sampled, through host pointers to the texture's 4 KB pages */
    bool lazy, twid;
    unsigned bpp, fmt, lin_stride;
    uint32_t fail_off;          /* linear: bytes from here on read as 0 */
    uint32_t pg0;               /* texture start within its first page */
    const uint8_t **pg;
    /* texels read this frame, per level: x0, y0, x1, y1 (frame cache) */
    uint16_t fp[MIP_MAX][4];
} HostTex;

/* size (log2) and format of a texture layer, from layer word 0 (gltest
 * variants: 64x64 ARGB8888 0x03319600, 32x16 ARGB8888 0x02119600, 64x64
 * RGB565 0x03305600): bits 27:24 log2(width) - 3, 23:20 log2(height) - 3,
 * 16:12 format - 0x19 ARGB8888, 0x05 RGB565, 0x09 ARGB4444, 0x01 ARGB1555,
 * 0x11 AL88 (luminance-alpha), 0x15 8-bit (luminance or alpha) */
/* wrap (Session 50, gltest 68): layer word 0 bit 31 = GL_CLAMP_TO_EDGE on S,
 * bit 29 on T, clear = GL_REPEAT. GL_MIRRORED_REPEAT_OES is rejected by the
 * driver (state unchanged), so ES 1.1 here has only these two; bits 30 / 28
 * (perhaps hardware mirror) are never set. */
#define TEX_CLAMP_S         (1u << 31)
#define TEX_CLAMP_T         (1u << 29)

/* texture format of layer word 0: bits 16:12 without bit 13, which is the
 * DOT3 flag (Session 49: GL_DOT3_RGB made 0x19 read as 0x1b) */
#define TEX_FMT(w0)         (((w0) >> 12) & 0x1d)

static bool mbxr_tex_params(MbxR *r, const MbxTex *t, unsigned *lw,
                            unsigned *lh, unsigned *bpp)
{
    unsigned fmt = TEX_FMT(t->w[0]) | 1u; /* bit 12: see load_tex */

    *lw = ((t->w[0] >> 24) & 0xf) + 3;
    *lh = ((t->w[0] >> 20) & 0xf) + 3;
    switch (fmt) {
    case 0x19:
        *bpp = 32;
        break;
    case 0x05: case 0x09: case 0x01: case 0x11:
        *bpp = 16;
        break;
    case 0x15:
        *bpp = 8;
        break;
    default:
        warn_once(r, 8, "texture format 0x%02x not modeled", fmt);
        return false;
    }
    return *lw <= 11 && *lh <= 11;
}

static inline uint32_t x4(uint32_t v)
{
    return v << 4 | v;
}

static inline uint32_t x5(uint32_t v)
{
    return v << 3 | v >> 2;
}

/* one texel of a 16 / 8 bpp format -> ARGB8888 */
static uint32_t texel16(unsigned fmt, uint32_t p)
{
    uint32_t a, l;

    switch (fmt) {
    case 0x09:                  /* ARGB4444 */
        return x4(p >> 12) << 24 | x4((p >> 8) & 0xf) << 16 |
               x4((p >> 4) & 0xf) << 8 | x4(p & 0xf);
    case 0x01:                  /* ARGB1555 */
        return (p & 0x8000 ? 0xff000000u : 0) | x5((p >> 10) & 0x1f) << 16 |
               x5((p >> 5) & 0x1f) << 8 | x5(p & 0x1f);
    case 0x11:                  /* AL88: alpha high, luminance low */
        a = p >> 8;
        l = p & 0xff;
        return a << 24 | l << 16 | l << 8 | l;
    default:                    /* RGB565 */
        return 0xff000000u | x5((p >> 11) & 0x1f) << 16 |
               (((p >> 5) & 0x3f) << 2 | ((p >> 5) & 0x3f) >> 4) << 8 |
               x5(p & 0x1f);
    }
}

static unsigned twiddle(unsigned x, unsigned y, unsigned lw, unsigned lh)
{
    unsigned i = 0, b, o = 0, m = MIN(lw, lh);

    for (b = 0; b < m; b++) {
        i |= ((y >> b) & 1) << o++;
        i |= ((x >> b) & 1) << o++;
    }
    /* non-square: the remaining bits of the longer side go on top */
    if (lw > m) {
        i |= (x >> m) << o;
    } else if (lh > m) {
        i |= (y >> m) << o;
    }
    return i;
}

/*
 * PVRTC (Session 62, gltest 78-81): layer word 0 bit 17 set; bit 15 set =
 * 4 bpp (4x4-texel blocks; the 5-bit field then reads 0x19), clear = 2 bpp
 * (8x4 blocks, field 0x01). GL's RGB and RGBA variants give the same word
 * (RGB only changes the combiner: alpha from the vertex). The driver
 * (glCompressedTexImage2D 0x08483794) copies the data verbatim; the
 * hardware reads it as standard PVRTC v1: 64-bit words, modulation data
 * then colour data, in twiddled word order, at least 2 x 2 words per level.
 * Decoded as Imagination's reference decoder does (colours bilinearly
 * upscaled from the word centres with wrap-around, integer weights), so it
 * matches an independent decoder bit for bit. Mip levels (unverified: the
 * driver uploads one level per call) are assumed to follow each other.
 * Paletted textures (GL_PALETTE4 / 8_*) need nothing here: the driver
 * expands them on the CPU to 8888 / 565 / 4444 / 5551.
 */
#define TEX_PVRTC       (1u << 17)
#define TEX_PVRTC_4BPP  (1u << 15)

typedef struct PvCol {
    int r, g, b, a;             /* 5-bit colour, 4-bit alpha */
} PvCol;

/* colour A = bits 15:1 of the colour word (bit 0 = modulation mode),
 * colour B = bits 31:16; bit 15 of each half = opaque */
static PvCol pvrtc_col(uint32_t c, bool b)
{
    PvCol p;

    if (b) {
        uint32_t h = c >> 16;

        if (h & 0x8000) {       /* RGB 555 */
            p = (PvCol){ (h >> 10) & 31, (h >> 5) & 31, h & 31, 15 };
        } else {                /* ARGB 3444 */
            p = (PvCol){ ((h & 0xf00) >> 7) | ((h & 0xf00) >> 11),
                         ((h & 0xf0) >> 3) | ((h & 0xf0) >> 7),
                         ((h & 0xf) << 1) | ((h & 0xf) >> 3),
                         (h & 0x7000) >> 11 };
        }
    } else if (c & 0x8000) {    /* RGB 554 */
        p = (PvCol){ (c >> 10) & 31, (c >> 5) & 31,
                     (c & 0x1e) | ((c & 0x1e) >> 4), 15 };
    } else {                    /* ARGB 3443 */
        p = (PvCol){ ((c & 0xf00) >> 7) | ((c & 0xf00) >> 11),
                     ((c & 0xf0) >> 3) | ((c & 0xf0) >> 7),
                     ((c & 0xe) << 1) | ((c & 0xe) >> 2),
                     (c & 0x7000) >> 11 };
    }
    return p;
}

/* bytes of one PVRTC level */
static unsigned pvrtc_size(unsigned lw, unsigned lh, bool bpp4)
{
    unsigned bw = MAX(2u, (1u << lw) / (bpp4 ? 4 : 8));
    unsigned bh = MAX(2u, (1u << lh) / 4);

    return bw * bh * 8;
}

/* one level: raw words -> w x h ARGB8888 (out, row-major) */
static void pvrtc_decode(const uint8_t *raw, unsigned lw, unsigned lh,
                         bool bpp4, uint32_t *out)
{
    static const int rep[4] = { 0, 3, 5, 8 };
    const unsigned ww = bpp4 ? 4 : 8;
    const unsigned w = 1u << lw, h = 1u << lh;
    const unsigned bw = MAX(2u, w / ww), bh = MAX(2u, h / 4);
    const unsigned pw = bw * ww, ph = bh * 4;   /* padded size */
    unsigned lbw = ctz32(bw), lbh = ctz32(bh);
    g_autofree PvCol *ca = g_new(PvCol, bw * bh);
    g_autofree PvCol *cb = g_new(PvCol, bw * bh);
    g_autofree uint8_t *val = g_new(uint8_t, pw * ph);  /* raw 0..3 */
    g_autofree uint8_t *mode = g_new(uint8_t, pw * ph);
    unsigned bx, by, x, y;

    for (by = 0; by < bh; by++) {
        for (bx = 0; bx < bw; bx++) {
            const uint8_t *wd = raw + twiddle(bx, by, lbw, lbh) * 8;
            uint32_t m = ldl_le_p(wd), c = ldl_le_p(wd + 4);
            unsigned k = by * bw + bx, md = c & 1;

            ca[k] = pvrtc_col(c, false);
            cb[k] = pvrtc_col(c, true);
            if (bpp4) {
                /* weights 0 3 5 8; mode 1: 0 4 4+punch-through 8 */
                for (y = 0; y < 4; y++) {
                    for (x = 0; x < 4; x++, m >>= 2) {
                        unsigned i = (by * 4 + y) * pw + bx * 4 + x;

                        val[i] = m & 3;
                        mode[i] = md;
                    }
                }
            } else if (md) {
                /* half the texels stored (checkerboard), the others
                 * interpolated: 1 = H and V, 2 = H only, 3 = V only */
                unsigned im = 1;

                if (m & 1) {
                    im = m & (1u << 20) ? 3 : 2;
                    m = m & (1u << 21) ? m | 1u << 20 : m & ~(1u << 20);
                }
                m = m & 2 ? m | 1 : m & ~1u;
                for (y = 0; y < 4; y++) {
                    for (x = 0; x < 8; x++) {
                        unsigned i = (by * 4 + y) * pw + bx * 8 + x;

                        mode[i] = im;
                        if (!((x ^ y) & 1)) {
                            val[i] = m & 3;
                            m >>= 2;
                        }
                    }
                }
            } else {            /* 1 bit per texel: 0 or 8 */
                for (y = 0; y < 4; y++) {
                    for (x = 0; x < 8; x++, m >>= 1) {
                        unsigned i = (by * 4 + y) * pw + bx * 8 + x;

                        val[i] = m & 1 ? 3 : 0;
                        mode[i] = 0;
                    }
                }
            }
        }
    }
    for (y = 0; y < MIN(h, ph); y++) {
        for (x = 0; x < MIN(w, pw); x++) {
            /* colours: bilinear between the 4 word centres around */
            int fx = (int)x - (int)ww / 2, fy = (int)y - 2;
            int bx0 = (fx + (int)pw) / (int)ww % (int)bw;
            int by0 = (fy + (int)ph) / 4 % (int)bh;
            int dx = (fx + (int)pw) % (int)ww, dy = (fy + (int)ph) % 4;
            int bx1 = (bx0 + 1) % bw, by1 = (by0 + 1) % bh;
            const PvCol *col[2][4] = {
                { &ca[by0 * bw + bx0], &ca[by0 * bw + bx1],
                  &ca[by1 * bw + bx0], &ca[by1 * bw + bx1] },
                { &cb[by0 * bw + bx0], &cb[by0 * bw + bx1],
                  &cb[by1 * bw + bx0], &cb[by1 * bw + bx1] },
            };
            int up[2][4], k, j, wt, i = y * pw + x;
            bool punch = false;

            for (k = 0; k < 2; k++) {
                for (j = 0; j < 4; j++) {
                    const int *pp = &col[k][0]->r, *pq = &col[k][1]->r;
                    const int *pr = &col[k][2]->r, *ps = &col[k][3]->r;
                    int hp = pp[j] * (int)ww + dx * (pq[j] - pp[j]);
                    int hr = pr[j] * (int)ww + dx * (ps[j] - pr[j]);
                    int v = 4 * hp + dy * (hr - hp);

                    if (j < 3) {
                        up[k][j] = bpp4 ? (v >> 6) + (v >> 1)
                                        : (v >> 7) + (v >> 2);
                    } else {
                        up[k][j] = bpp4 ? (v >> 4) + v : (v >> 5) + (v >> 1);
                    }
                }
            }
            /* modulation weight 0..8 */
            if (bpp4) {
                static const int m1[4] = { 0, 4, 4, 8 };

                wt = mode[i] ? m1[val[i]] : rep[val[i]];
                punch = mode[i] && val[i] == 2;
            } else if (!mode[i] || !((x ^ y) & 1)) {
                wt = rep[val[i]];
            } else {
                int l = rep[val[y * pw + (x + pw - 1) % pw]];
                int r2 = rep[val[y * pw + (x + 1) % pw]];
                int u = rep[val[(y + ph - 1) % ph * pw + x]];
                int d = rep[val[(y + 1) % ph * pw + x]];

                wt = mode[i] == 1 ? (l + r2 + u + d + 2) / 4 :
                     mode[i] == 2 ? (l + r2 + 1) / 2 : (u + d + 1) / 2;
            }
            {
                uint32_t c[4];

                for (j = 0; j < 4; j++) {
                    c[j] = (up[0][j] * (8 - wt) + up[1][j] * wt) / 8;
                }
                if (punch) {
                    c[3] = 0;
                }
                out[y * w + x] = c[3] << 24 | c[0] << 16 | c[1] << 8 | c[2];
            }
        }
    }
}

static bool load_tex_pvrtc(MbxR *r, const uint32_t *core, const MbxTex *t,
                           HostTex *h)
{
    bool bpp4 = t->w[0] & TEX_PVRTC_4BPP;
    unsigned lw = ((t->w[0] >> 24) & 0xf) + 3, lh = ((t->w[0] >> 20) & 0xf) + 3;
    unsigned l, size = 0, ntex = 0, roff[MIP_MAX];
    uint32_t va = (t->w[1] & 0x3ffffu) << 7;
    g_autofree uint8_t *raw = NULL;

    if (lw > 11 || lh > 11) {
        return false;
    }
    h->w = 1u << lw;
    h->h = 1u << lh;
    h->mip = t->w[1] & (TEX_MIP_NEAREST | TEX_MIP_LINEAR);
    h->mip_linear = t->w[1] & TEX_MIP_LINEAR;
    h->nlev = h->mip ? MAX(lw, lh) + 1 : 1;
    for (l = 0; l < h->nlev; l++) {
        h->lw[l] = lw > l ? lw - l : 0;
        h->lh[l] = lh > l ? lh - l : 0;
        h->off[l] = ntex;
        ntex += 1u << (h->lw[l] + h->lh[l]);
        roff[l] = size;
        size += pvrtc_size(h->lw[l], h->lh[l], bpp4);
    }
    raw = g_malloc(size);
    if (!gpu_rw(core, va, raw, size, false)) {
        return false;
    }
    h->texel = g_new(uint32_t, ntex);
    for (l = 0; l < h->nlev; l++) {
        pvrtc_decode(raw + roff[l], h->lw[l], h->lh[l], bpp4,
                     h->texel + h->off[l]);
    }
    if (r->stats && r->frames == r->dbg_frame) {
        fprintf(stderr, "[nano7-mbxr] tex %08x %08x %08x PVRTC %ubpp "
                "%ux%u, %u levels\n", t->w[0], t->w[1], t->w[2],
                bpp4 ? 4 : 2, h->w, h->h, h->nlev);
    }
    memcpy(h->key, t->w, 12);
    h->linear = t->w[1] & TEX_BILINEAR;
    h->clamp_s = t->w[0] & TEX_CLAMP_S;
    h->clamp_t = t->w[0] & TEX_CLAMP_T;
    return true;
}

/*
 * Lazy texture (Session C-12-04): instead of reading and converting every
 * texel at each render (a 2048 x 2048 IOSurface texture took 150-200 ms per
 * frame on the touch 4, of which a frame samples a 240 x 432 window), map
 * the pages the eager reader would have read and convert texels when they
 * are sampled.  Same result: the guest cannot change RAM while the render
 * runs (it waits in the doorbell write under the BQL), and the failure
 * rules are the eager reader's: a twiddled texture needs all its pages; a
 * linear one fails if row 0 does, else reads 0 from the first unmapped
 * chunk on (the rows were read in order and the reader stopped there).
 */
static bool load_tex_lazy(const uint32_t *core, HostTex *h, uint32_t va,
                          uint32_t size, bool twiddled, unsigned lin_stride,
                          unsigned bpp)
{
    uint32_t pg0 = va & 0xfff, npg = (pg0 + size + 0xfff) >> 12, y;

    h->pg = g_new0(const uint8_t *, npg + 1);
    h->pg0 = pg0;
    h->fail_off = size;
    if (twiddled) {
        uint32_t o, n;

        for (o = 0; o < size; o += n) {
            uint32_t pa;

            n = MIN(size - o, 0x1000 - ((va + o) & 0xfff));
            if (!mmu_pa(core, va + o, &pa) ||
                !(h->pg[(pg0 + o) >> 12] = ram_page(pa))) {
                goto fail;
            }
        }
    } else {
        uint32_t row_bytes = lin_stride * bpp / 8;
        uint32_t copy_bytes = MIN(h->w, lin_stride) * bpp / 8;

        for (y = 0; y < h->h; y++) {
            uint32_t o = y * row_bytes, end = o + copy_bytes;

            while (o < end) {
                uint32_t pa, n = MIN(end - o, 0x1000 - ((va + o) & 0xfff));

                if (!mmu_pa(core, va + o, &pa) ||
                    !(h->pg[(pg0 + o) >> 12] = ram_page(pa))) {
                    if (y == 0) {
                        goto fail;
                    }
                    h->fail_off = o;
                    y = h->h;
                    break;
                }
                o += n;
            }
        }
    }
    h->lazy = true;
    h->twid = twiddled;
    h->lin_stride = lin_stride;
    h->bpp = bpp;
    return true;
fail:
    g_free(h->pg);
    h->pg = NULL;
    return false;
}

static bool load_tex(MbxR *r, const uint32_t *core, const MbxTex *t,
                     HostTex *h)
{
    unsigned lw, lh, bpp, x, y, l, ntex = 0;
    uint32_t va = (t->w[1] & 0x3ffffu) << 7, size = 0;
    unsigned s8 = (((t->w[1] >> 18) & 0x7fu) << 1) | (t->w[0] & 1u);
    /* A row length (in 8 texels, w[1][24:18]:w[0][0]) means linear rows, none
     * means Morton-twiddled. The driver has one flag for both: with it the
     * texels are copied to GPU memory as they are (0x0814488a) and the length
     * goes into the word (0x08106d2c), without it they are twiddled and the
     * field stays 0. Bit 12 of w[0] says nothing about this: it is the top of
     * the number of mip levels, bits 12:9, which is 11 for a texture without
     * any (0x08106d50) and 0 for a bound surface (0x081026c0). */
    bool strided = s8 != 0;
    bool twiddled = !strided;
    unsigned lin_stride = 0;
    g_autofree uint8_t *raw = NULL;

    if (t->w[0] & TEX_PVRTC) {
        return load_tex_pvrtc(r, core, t, h);
    }
    if (!mbxr_tex_params(r, t, &lw, &lh, &bpp)) {
        return false;
    }
    h->w = 1u << lw;
    h->h = 1u << lh;
    h->mip = twiddled && (t->w[1] & (TEX_MIP_NEAREST | TEX_MIP_LINEAR));
    h->mip_linear = h->mip && (t->w[1] & TEX_MIP_LINEAR);
    h->nlev = h->mip ? MAX(lw, lh) + 1 : 1;
    for (l = 0; l < h->nlev; l++) {
        h->lw[l] = lw > l ? lw - l : 0;
        h->lh[l] = lh > l ? lh - l : 0;
        h->off[l] = ntex;
        ntex += 1u << (h->lw[l] + h->lh[l]);
    }
    if (!(r->stats && r->frames == r->dbg_frame)) {
        /* va is 128-byte aligned, so no texel straddles a page */
        h->fmt = TEX_FMT(t->w[0]) | 1u;
        lin_stride = twiddled ? 0 : (s8 ? (s8 * 8u) : h->w);
        if (!load_tex_lazy(core, h, va, twiddled ? ntex * bpp / 8 :
                           lin_stride * bpp / 8 * h->h, twiddled,
                           lin_stride, bpp)) {
            return false;
        }
        memcpy(h->key, t->w, 12);
        h->linear = t->w[1] & TEX_BILINEAR;
        h->clamp_s = t->w[0] & TEX_CLAMP_S;
        h->clamp_t = t->w[0] & TEX_CLAMP_T;
        return true;
    }
    if (!twiddled) {
        /* Read row-by-row so NPOT-height IOSurfaces (e.g. 432 < 512) don't fail
         * when trailing padding rows beyond the allocation are unmapped in MMU! */
        lin_stride = s8 ? (s8 * 8u) : h->w;
        uint32_t row_bytes = lin_stride * bpp / 8;
        size = row_bytes * h->h;
        raw = g_malloc0(size);
        for (y = 0; y < h->h; y++) {
            uint32_t copy_bytes = MIN(h->w, lin_stride) * bpp / 8;
            if (!gpu_rw(core, va + y * row_bytes, raw + y * row_bytes, copy_bytes, false)) {
                if (y == 0) {
                    return false;
                }
                break;
            }
        }
    } else {
        size = ntex * bpp / 8;
        raw = g_malloc(size);
        if (!gpu_rw(core, va, raw, size, false)) {
            return false;
        }
    }
    if (r->stats && r->frames == r->dbg_frame) {
        /* raw texels at (0,0) (1,1) (9,1): gltest's border, dark, light */
        static const unsigned pt[3][2] = { { 0, 0 }, { 1, 1 }, { 9, 1 } };
        unsigned k, j;

        fprintf(stderr, "[nano7-mbxr] tex %08x %08x %08x raw:", t->w[0],
                t->w[1], t->w[2]);
        for (k = 0; k < 3; k++) {
            unsigned i = twiddle(pt[k][0], pt[k][1], lw, lh) * bpp / 8;

            fprintf(stderr, " (%u,%u)=", pt[k][0], pt[k][1]);
            for (j = 0; j < MAX(bpp / 8, 1); j++) {
                fprintf(stderr, "%02x", raw[i + j]);
            }
        }
        fputc('\n', stderr);
        if (getenv("NANO7_MBXR_TEXSCAN")) {   /* runs of equal words */
            uint32_t *m = g_new(uint32_t, 0x4000), prev = 0, start = 0;

            if (gpu_rw(core, va - 0x8000, m, 0x10000, false)) {
                for (k = 0; k <= 0x4000; k++) {
                    if (k == 0x4000 || (k && m[k] != prev)) {
                        if (k - start >= 1) {
                            fprintf(stderr, "[nano7-mbxr]  %+6d: %08x x %u\n",
                                    (int)(start * 4) - 0x8000, prev,
                                    k - start);
                        }
                        start = k;
                    }
                    if (k < 0x4000) {
                        prev = m[k];
                    }
                }
            }
            g_free(m);
        }
    }
    h->texel = g_new(uint32_t, ntex);
    for (l = 0; l < h->nlev; l++) {
        unsigned w = 1u << h->lw[l], hh = 1u << h->lh[l];
        unsigned fmt_twid = TEX_FMT(t->w[0]) | 1u;

        for (y = 0; y < hh; y++) {
            for (x = 0; x < w; x++) {
                uint32_t c;
                if (!twiddled && x >= lin_stride) {
                    c = 0;
                } else {
                    unsigned i = twiddled
                        ? (h->off[l] + twiddle(x, y, h->lw[l], h->lh[l]))
                        : (y * lin_stride + x);

                    if (bpp == 32) {
                        c = ldl_le_p(raw + i * 4);
                    } else if (bpp == 16) {
                        c = texel16(fmt_twid, lduw_le_p(raw + i * 2));
                    } else {
                        c = raw[i] * 0x01010101u; /* 8-bit: every channel */
                    }
                }
                h->texel[h->off[l] + y * w + x] = c;
            }
        }
    }
    memcpy(h->key, t->w, 12);
    h->linear = t->w[1] & TEX_BILINEAR;
    h->clamp_s = t->w[0] & TEX_CLAMP_S;
    h->clamp_t = t->w[0] & TEX_CLAMP_T;
    return true;
}

/* ------------------------------------------------------------------ */
/* rasterizer                                                          */

/*
 * Speed on the touch 4 (Cortex-A8): the iOS armv7 ABI passes floats in
 * core registers, and each move between VFP and core registers stalls the
 * A8 pipeline (~20 cycles), so the small float helpers below are forced
 * inline (same operations, same results).  byte / 255.f comes from a table
 * of the same 256 quotients.  Checked bit for bit on dumped scenes with
 * tools/native-run/mbxbench.
 */
#define MBXR_INLINE inline __attribute__((always_inline))
#define MBXR_UNUSED __attribute__((unused))

/* same results on every host: the touch 4's VFP has no fused multiply-add,
 * so none here either (clang fuses a * b + c within an expression on arm64
 * and x86 with FMA by default) */
#ifdef __clang__
#pragma STDC FP_CONTRACT OFF
#endif

static float unorm8[256];
/* (float)i for a byte, from memory rather than a core -> VFP move */
static float byte_f[256];
static bool unorm8_exact;       /* (byte)(unorm8[i] * 255 + .5) == i */

static void unorm8_init(void)
{
    unorm8_exact = true;
    for (int i = 0; i < 256; i++) {
        unorm8[i] = i / 255.f;
        byte_f[i] = i;
        if ((uint32_t)(unorm8[i] * 255.f + .5f) != (uint32_t)i) {
            unorm8_exact = false;
        }
    }
}

static MBXR_INLINE float edge(float ax, float ay, float bx, float by, float px,
                         float py)
{
    return (bx - ax) * (py - ay) - (by - ay) * (px - ax);
}

static MBXR_INLINE float blend_factor(unsigned f, bool src, const float *s,
                          const float *d, int k)
{
    const float *o = src ? d : s;       /* "other" colour */

    switch (f) {
    case 0: return 0;
    case 1: return 1;
    case 2: return o[k];
    case 3: return 1 - o[k];
    case 4: return s[3];
    case 5: return 1 - s[3];
    case 6: return d[3];
    default: return 1 - d[3];
    }
}

static MBXR_INLINE bool depth_pass(unsigned f, float z, float zb)
{
    switch (f) {
    case 0: return false;
    case 1: return z < zb;
    case 2: return z == zb;
    case 3: return z <= zb;
    case 4: return z > zb;
    case 5: return z != zb;
    case 6: return z >= zb;
    default: return true;
    }
}

/*
 * Texture combine (Sessions 48 / 49), from layer word 2: two combiners,
 * colour in bits 31:16 (+ bit 15), alpha in bits 14:0. Decoded from ~80
 * driver codes (gltest 0, 8, 17, 18, 61-67: GL_MODULATE / REPLACE / ADD /
 * DECAL / BLEND and GL_COMBINE functions, sources, operands, scales); each
 * computes  X1 * Y1 + X2 * Y2  (all four after optional complement):
 *   colour half h (bits 15:0 of w2 >> 16):
 *     X1 15:14 (0 K, 1 C, 2 T, 3 one), Y1 12:11 (0 P, 1 C, 2 T, 3 K) with
 *     alpha-replicate bit 13, X2 10:9 (0 P, 1 C, 2 T, 3 one), Y2 7:6 (as
 *     Y1) with alpha-replicate bit 8, complement X1 bit 5 / Y1 4 / Y2 2,
 *     bit 3 drops product 2, bit 1 subtracts 0.5 (GL_ADD_SIGNED);
 *   alpha half a (bits 14:0): X1 14:13 (0 P, 1 C, 2 T, 3 one), Y1 12:11,
 *     X2 10:9, Y2 8:7 (Y: 0 P, 1 C, 2 T, 3 K), complement X1 bit 6 / Y1 5 /
 *     Y2 3, bit 4 drops product 2, bit 2 subtracts 0.5;
 *   result scale (alpha bits 1:0; colour: h bit 0 << 1 | w2 bit 15):
 *     0 x1, 1 x2, 2 x4, 3 = 1 - result (how the driver builds GL_SUBTRACT:
 *     1 - ((1 - a) + b)).
 * T = this unit's texel, P = the primary (vertex) colour, C = the previous
 * stage (P for unit 0), K = the texture env colour. Examples: MODULATE
 * 0x86084610 = T * P, GL_BLEND 0x84e0 = (1 - T) * P + T * K, DECAL (unit 1)
 * 0xb384 = T * T.a + C * (1 - T.a). DOT3 (layer word 0 bit 13): 4 * sum((X1
 * - .5) * (Y1 - .5)) into rgb, and alpha too when the colour Y2 field is 1
 * (GL_DOT3_RGBA). K: glTexEnvfv(GL_TEXTURE_ENV_COLOR) is stored in the
 * context (texture unit +0x10..+0x1c, packed at +0x0c) but nothing of it
 * reaches the FIFO, the MBX registers or GPU memory (searched in the trace
 * and a RAM snapshot) - like the fog colour, the hardware keeps its own;
 * modeled as GL's default (0, 0, 0, 0), unverified.
 */
#define LAYER0_DOT3         (1u << 13)
static const float TEX_ENV_K[4] = { 0, 0, 0, 0 };

/* xsrc: 0 = a Y source (0 P, 1 C, 2 T, 3 K), 1 = X1, 2 = X2 (0 P - or K
 * for the colour X1 -, 1 C, 2 T, 3 one) */
static MBXR_INLINE float tc_src(unsigned code, int xsrc, bool alpha_half, int k,
                    const float *T, const float *P, const float *C)
{
    switch (code) {
    case 0:
        return xsrc == 1 && !alpha_half ? TEX_ENV_K[k] : P[k];
    case 1:
        return C[k];
    case 2:
        return T[k];
    default:
        return xsrc ? 1.f : TEX_ENV_K[k];
    }
}

static MBXR_INLINE float tc_eval(unsigned x1, bool cx1, unsigned y1, bool ay1, bool cy1,
                     unsigned x2, unsigned y2, bool ay2, bool cy2, bool drop2,
                     bool bias, unsigned scale, bool alpha_half, int k,
                     const float *T, const float *P, const float *C)
{
    float a = tc_src(x1, 1, alpha_half, k, T, P, C);
    float b = tc_src(y1, 0, alpha_half, ay1 ? 3 : k, T, P, C);
    float r;

    a = cx1 ? 1 - a : a;
    b = cy1 ? 1 - b : b;
    r = a * b;
    if (!drop2) {
        float c = tc_src(x2, 2, alpha_half, k, T, P, C);
        float d = tc_src(y2, 0, alpha_half, ay2 ? 3 : k, T, P, C);

        r += c * (cy2 ? 1 - d : d);
    }
    if (bias) {
        r -= .5f;
    }
    switch (scale) {
    case 1: r *= 2; break;
    case 2: r *= 4; break;
    case 3: r = 1 - r; break;
    }
    return r < 0 ? 0 : r > 1 ? 1 : r;
}

/* one texture stage: col (the previous stage, C) <- combine of texel s with
 * the primary colour prim */
static MBXR_INLINE void combine_w(uint32_t w2, bool dot3, uint32_t s,
                                  const float *prim, float *col)
{
    uint32_t h = w2 >> 16, a = w2 & 0x7fff;
    unsigned cscale = (h & 1) << 1 | ((w2 >> 15) & 1);
    float T[4] = { unorm8[(s >> 16) & 0xff], unorm8[(s >> 8) & 0xff],
                   unorm8[s & 0xff], unorm8[s >> 24] };
    float C[4], out[4];
    int k;

    memcpy(C, col, sizeof(C));
    if (dot3) {
        float d = 0;

        for (k = 0; k < 3; k++) {
            float x = tc_src((h >> 14) & 3, 1, false, k, T, prim, C);
            float y = tc_src((h >> 11) & 3, 0, false, k, T, prim, C);

            d += (x - .5f) * (y - .5f);
        }
        d = 4 * d;
        d = d < 0 ? 0 : d > 1 ? 1 : d;
        out[0] = out[1] = out[2] = d;
        out[3] = ((h >> 6) & 3) == 1 ? d :
                 tc_eval((a >> 13) & 3, a & 0x40, (a >> 11) & 3, true,
                         a & 0x20, (a >> 9) & 3, (a >> 7) & 3, true,
                         a & 0x08, a & 0x10, a & 0x04, a & 3, true, 3,
                         T, prim, C);
    } else {
        for (k = 0; k < 3; k++) {
            out[k] = tc_eval((h >> 14) & 3, h & 0x20, (h >> 11) & 3,
                             h & 0x2000, h & 0x10, (h >> 9) & 3,
                             (h >> 6) & 3, h & 0x100, h & 0x04, h & 0x08,
                             h & 0x02, cscale, false, k, T, prim, C);
        }
        out[3] = tc_eval((a >> 13) & 3, a & 0x40, (a >> 11) & 3, true,
                         a & 0x20, (a >> 9) & 3, (a >> 7) & 3, true,
                         a & 0x08, a & 0x10, a & 0x04, a & 3, true, 3,
                         T, prim, C);
    }
    memcpy(col, out, sizeof(out));
}

static MBXR_INLINE void combine(const HostTex *tx, uint32_t s, const float *prim,
                    float *col)
{
    combine_w(tx->key[2], tx->key[0] & LAYER0_DOT3, s, prim, col);
}

/* texel of level l at texture coordinates (u, v), repeat wrap: nearest, or
 * the 2x2 bilinear blend around the sample point (texel centres at +0.5) */
#define TEX_TIE_BIAS        1e-4f

/* twiddle() by table: bit b of an index goes to bit 2b */
static uint32_t tw_spread[2048];

static void tw_spread_init(void)
{
    for (unsigned i = 0; i < 2048; i++) {
        uint32_t v = 0;

        for (unsigned b = 0; b < 11; b++) {
            v |= ((i >> b) & 1u) << (2 * b);
        }
        tw_spread[i] = v;
    }
}

static MBXR_INLINE unsigned twiddle_fast(unsigned x, unsigned y, unsigned lw,
                                         unsigned lh)
{
    unsigned m = MIN(lw, lh), mask = (1u << m) - 1;
    unsigned i = tw_spread[y & mask] | tw_spread[x & mask] << 1;

    if (lw > m) {
        i |= (x >> m) << (2 * m);
    } else if (lh > m) {
        i |= (y >> m) << (2 * m);
    }
    return i;
}

/* texel (x, y) of level l, ARGB8888, without recording the footprint */
static MBXR_INLINE uint32_t tex_texel_raw(const HostTex *tx, unsigned l,
                                          int x, int y)
{
    uint32_t i, bo;
    const uint8_t *p;

    if (!tx->lazy) {
        return tx->texel[tx->off[l] + (y << tx->lw[l]) + x];
    }
    if (tx->twid) {
        i = tx->off[l] + twiddle_fast(x, y, tx->lw[l], tx->lh[l]);
    } else {
        if ((unsigned)x >= tx->lin_stride) {
            return 0;
        }
        i = y * tx->lin_stride + x;
    }
    bo = i * (tx->bpp / 8);
    if (bo >= tx->fail_off) {
        /* the eager reader left these bytes 0, then converted them */
        static const uint8_t zero[4];

        p = zero;
    } else {
        bo += tx->pg0;
        p = tx->pg[bo >> 12] + (bo & 0xfff);
    }
    if (tx->bpp == 32) {
        return ldl_le_p(p);
    }
    if (tx->bpp == 16) {
        return texel16(tx->fmt, lduw_le_p(p));
    }
    return *p * 0x01010101u;
}

#ifdef __ARM_NEON
#include <arm_neon.h>
#endif

/* n packed texels at p -> ARGB8888, as tex_texel_raw() converts them */
static void texels_argb(uint32_t *d, const uint8_t *p, unsigned n,
                        unsigned bpp, unsigned fmt)
{
    if (bpp == 32) {
        memcpy(d, p, n * 4);            /* little-endian, as the host */
        return;
    }
#ifdef __ARM_NEON
    /* 8 at a time; memory order B, G, R, A */
    for (; n >= 8; n -= 8, d += 8, p += bpp) {
        const uint8x8_t f8 = vdup_n_u8(0xf8);
        uint8x8x4_t o;
        uint8x8_t v;
        uint16x8_t w;

        if (bpp == 8) {
            v = vld1_u8(p);
            o.val[0] = o.val[1] = o.val[2] = o.val[3] = v;
            vst4_u8((uint8_t *)d, o);
            continue;
        }
        w = vld1q_u16((const uint16_t *)p);
        switch (fmt) {
        case 0x09:                      /* ARGB4444 */
            v = vmovn_u16(w);
            o.val[0] = vsli_n_u8(vand_u8(v, vdup_n_u8(0xf)), v, 4);
            o.val[1] = vsri_n_u8(v, v, 4);
            v = vshrn_n_u16(w, 8);
            o.val[2] = vsli_n_u8(vand_u8(v, vdup_n_u8(0xf)), v, 4);
            o.val[3] = vsri_n_u8(v, v, 4);
            break;
        case 0x01:                      /* ARGB1555 */
            v = vmovn_u16(vshlq_n_u16(w, 3));
            o.val[0] = vsri_n_u8(v, v, 5);
            v = vand_u8(vshrn_n_u16(w, 2), f8);
            o.val[1] = vsri_n_u8(v, v, 5);
            v = vand_u8(vshrn_n_u16(w, 7), f8);
            o.val[2] = vsri_n_u8(v, v, 5);
            o.val[3] = vreinterpret_u8_s8(
                vmovn_s16(vshrq_n_s16(vreinterpretq_s16_u16(w), 15)));
            break;
        case 0x11:                      /* AL88 */
            o.val[0] = o.val[1] = o.val[2] = vmovn_u16(w);
            o.val[3] = vshrn_n_u16(w, 8);
            break;
        default:                        /* RGB565 */
            v = vmovn_u16(vshlq_n_u16(w, 3));
            o.val[0] = vsri_n_u8(v, v, 5);
            v = vand_u8(vshrn_n_u16(w, 3), vdup_n_u8(0xfc));
            o.val[1] = vsri_n_u8(v, v, 6);
            v = vand_u8(vshrn_n_u16(w, 8), f8);
            o.val[2] = vsri_n_u8(v, v, 5);
            o.val[3] = vdup_n_u8(0xff);
            break;
        }
        vst4_u8((uint8_t *)d, o);
    }
#endif
    for (; n; n--, d++, p += bpp / 8) {
        *d = bpp == 16 ? texel16(fmt, lduw_le_p(p)) : *p * 0x01010101u;
    }
}

/* n texels of level l from (x, y) to the right: what tex_texel_raw() gives
 * for each */
static void tex_row(const HostTex *tx, unsigned l, unsigned x, unsigned y,
                    unsigned n, uint32_t *d)
{
    unsigned b = tx->bpp / 8, k, in;
    uint32_t bo;

    if (!tx->lazy) {
        memcpy(d, tx->texel + tx->off[l] + (y << tx->lw[l]) + x, n * 4);
        return;
    }
    if (tx->twid) {
        /* the row's part of the index; the low bits of x go in between */
        unsigned m = MIN(tx->lw[l], tx->lh[l]), mask = (1u << m) - 1;
        uint32_t row = tw_spread[y & mask] | (y >> m) << (2 * m), raw[256];

        for (; n; n -= k, x += k, d += k) {
            k = MIN(n, sizeof(raw) / 4);
            for (in = 0; in < k; in++) {
                unsigned xx = x + in;
                const uint8_t *p;

                bo = (tx->off[l] + (row | tw_spread[xx & mask] << 1 |
                                    (xx >> m) << (2 * m))) * b + tx->pg0;
                p = tx->pg[bo >> 12] + (bo & 0xfff);
                if (b == 4) {
                    d[in] = ldl_le_p(p);
                } else if (b == 2) {
                    ((uint16_t *)raw)[in] = lduw_le_p(p);
                } else {
                    ((uint8_t *)raw)[in] = *p;
                }
            }
            if (b != 4) {
                texels_argb(d, (const uint8_t *)raw, k, tx->bpp, tx->fmt);
            }
        }
        return;
    }
    in = x < tx->lin_stride ? MIN(n, tx->lin_stride - x) : 0;
    memset(d + in, 0, (n - in) * 4);    /* right of the stored rows */
    bo = (y * tx->lin_stride + x) * b;
    for (; in; in -= k, d += k, bo += k * b) {
        uint32_t at = bo + tx->pg0;

        if (bo >= tx->fail_off) {       /* unmapped: zeros, then converted */
            for (k = 0; k < in; k++) {
                d[k] = b == 2 ? texel16(tx->fmt, 0) : 0;
            }
            return;
        }
        k = MIN(in, (0x1000 - (at & 0xfff)) / b);
        k = MIN(k, (tx->fail_off - bo + b - 1) / b);
        texels_argb(d, tx->pg[at >> 12] + (at & 0xfff), k, tx->bpp, tx->fmt);
    }
}

/* the rectangle w x h of level l from (x, y), w texels per row at d */
static void tex_rect(const HostTex *tx, unsigned l, unsigned x, unsigned y,
                     unsigned w, unsigned h, uint32_t *d)
{
#ifdef __ARM_NEON
    /* twiddled 32-bit texels: 4 x 4 of them are 64 bytes in a row, each
     * quarter a 2 x 2 block (y in the low bit) */
    if (tx->lazy && tx->twid && tx->bpp == 32 && w >= 7 && h >= 7 &&
        tx->lw[l] >= 2 && tx->lh[l] >= 2) {
        unsigned x0 = -x & 3, n = (w - x0) & ~3u, i;

        for (; y & 3; y++, h--, d += w) {
            tex_row(tx, l, x, y, w, d);
        }
        for (; h >= 4; y += 4, h -= 4, d += 4 * w) {
            for (i = x0; i < x0 + n; i += 4) {
                uint32_t bo = (tx->off[l] + twiddle_fast(x + i, y, tx->lw[l],
                                                         tx->lh[l])) * 4 +
                              tx->pg0;
                const uint32_t *p = (const uint32_t *)
                    (tx->pg[bo >> 12] + (bo & 0xfff));
                uint32x4x2_t a = vuzpq_u32(vld1q_u32(p), vld1q_u32(p + 8));
                uint32x4x2_t b = vuzpq_u32(vld1q_u32(p + 4), vld1q_u32(p + 12));

                vst1q_u32(d + i, a.val[0]);
                vst1q_u32(d + w + i, a.val[1]);
                vst1q_u32(d + 2 * w + i, b.val[0]);
                vst1q_u32(d + 3 * w + i, b.val[1]);
            }
            for (i = 0; i < 4; i++) {   /* left and right of the blocks */
                tex_row(tx, l, x, y + i, x0, d + i * w);
                tex_row(tx, l, x + x0 + n, y + i, w - x0 - n,
                        d + i * w + x0 + n);
            }
        }
    }
#endif
    for (; h; y++, h--, d += w) {
        tex_row(tx, l, x, y, w, d);
    }
}

/* The rectangle x0..x1, y0..y1 of an RGB565 texture that is stored row by
 * row, red and blue exchanged (the GPU's order, see "GPU rasterizer"); false:
 * not such a texture, or its rows end before x1.  A photo is 0.8 MB this way,
 * not 1.7. */
static bool tex_rect565(const HostTex *tx, unsigned x0, unsigned y0,
                        unsigned x1, unsigned y1, uint16_t *d)
{
    if (!tx->lazy || tx->twid || tx->bpp != 16 || tx->fmt == 0x09 ||
        tx->fmt == 0x01 || tx->fmt == 0x11 || x1 >= tx->lin_stride) {
        return false;
    }
    for (unsigned y = y0; d && y <= y1; y++) {
        uint32_t bo = (y * tx->lin_stride + x0) * 2;
        unsigned n = x1 + 1 - x0, k;

        while (n) {
            uint32_t at = bo + tx->pg0;
            const uint8_t *p;

            if (bo >= tx->fail_off) {       /* unmapped */
                memset(d, 0, n * 2);
                d += n;
                break;
            }
            k = MIN(n, (0x1000 - (at & 0xfff)) / 2);
            k = MIN(k, (tx->fail_off - bo + 1) / 2);
            p = tx->pg[at >> 12] + (at & 0xfff);
            n -= k;
            bo += k * 2;
#ifdef __ARM_NEON
            for (; k >= 8; k -= 8, p += 16, d += 8) {
                uint16x8_t v = vld1q_u16((const uint16_t *)p);
                uint16x8_t o = vsriq_n_u16(vshlq_n_u16(v, 11), v, 11);

                vst1q_u16(d, vorrq_u16(o, vandq_u16(v, vdupq_n_u16(0x7e0))));
            }
#endif
            for (; k; k--, p += 2) {
                uint16_t v = lduw_le_p(p);

                *d++ = v << 11 | (v & 0x7e0) | v >> 11;
            }
        }
    }
    return true;
}

/* texel (x, y) of level l, ARGB8888; records it in the frame cache's
 * footprint of the level */
static MBXR_INLINE uint32_t tex_texel(const HostTex *tx, unsigned l, int x,
                                      int y)
{
    uint16_t *fp = ((HostTex *)tx)->fp[l];

    fp[0] = MIN(fp[0], x);
    fp[1] = MIN(fp[1], y);
    fp[2] = MAX(fp[2], x);
    fp[3] = MAX(fp[3], y);
    return tex_texel_raw(tx, l, x, y);
}

/* (int)floorf(f) without the libm call, which costs two VFP <-> core
 * register moves on the A8: for 0 <= f < 2^31 the truncating conversion is
 * the floor; below 0 one less when f is not integral (the float of an int
 * below 2^24 is exact, and from 2^24 on every float is integral) */
static MBXR_INLINE int ifloorf(float f)
{
    if (f >= 0 && f < 2147483648.f) {
        return (int)f;
    }
    if (f < 0 && f > -2147483648.f) {
        int i = (int)f;

        return (float)i > f ? i - 1 : i;
    }
    return (int)floorf(f);
}

/* texel index along one axis: repeat (wrap) or clamp to the edge texel */
static MBXR_INLINE int tex_wrap(int i, int n, bool clamp)
{
    return clamp ? (i < 0 ? 0 : i >= n ? n - 1 : i) : (i & (n - 1));
}

static MBXR_INLINE uint32_t sample_level(const HostTex *tx, unsigned l, float u, float v)
{
    int w = 1 << tx->lw[l], h = 1 << tx->lh[l];
    bool cs = tx->clamp_s, ct = tx->clamp_t;
    int x0, y0, x1, y1, k;
    float fx, fy, acc[4] = { 0 };
    uint32_t q[4], out = 0;

    if (!tx->linear) {
        /* exact texel-boundary ties go to the upper texel, consistently
         * (TEX_TIE_BIAS > the float spacing of u * w, ~4e-6 at 64) */
        return tex_texel(tx, l,
                         tex_wrap(ifloorf(u * w + TEX_TIE_BIAS), w, cs),
                         tex_wrap(ifloorf(v * h + TEX_TIE_BIAS), h, ct));
    }
    fx = u * w - 0.5f;
    fy = v * h - 0.5f;
    x0 = ifloorf(fx);
    y0 = ifloorf(fy);
    fx -= x0;
    fy -= y0;
    x1 = tex_wrap(x0 + 1, w, cs);
    y1 = tex_wrap(y0 + 1, h, ct);
    x0 = tex_wrap(x0, w, cs);
    y0 = tex_wrap(y0, h, ct);
    q[0] = tex_texel(tx, l, x0, y0);
    q[1] = tex_texel(tx, l, x1, y0);
    q[2] = tex_texel(tx, l, x0, y1);
    q[3] = tex_texel(tx, l, x1, y1);
    for (k = 0; k < 4; k++) {
        float wq = (k & 1 ? fx : 1 - fx) * (k & 2 ? fy : 1 - fy);
        int c;

        for (c = 0; c < 4; c++) {
            acc[c] += wq * byte_f[(q[k] >> (8 * c)) & 0xff];
        }
    }
    for (k = 0; k < 4; k++) {
        out |= (uint32_t)MIN(255, (int)(acc[k] + .5f)) << (8 * k);
    }
    return out;
}

/* texel at (u, v) with level of detail lambda = log2(texels per pixel of
 * level 0), GL rules: lambda <= 0 magnifies from level 0; mipmapped
 * minification picks the nearest level, or blends the two around lambda */
static MBXR_INLINE uint32_t sample(const HostTex *tx, float u, float v, float lambda)
{
    unsigned top = tx->nlev - 1, l0, l1, k;
    uint32_t a, b, out = 0;
    float f;

    if (!tx->mip || lambda <= 0) {
        return sample_level(tx, 0, u, v);
    }
    if (!tx->mip_linear) {
        l0 = lambda <= 0.5f ? 0 : (unsigned)ceilf(lambda + 0.5f) - 1;
        return sample_level(tx, MIN(l0, top), u, v);
    }
    l0 = MIN((unsigned)lambda, top);
    l1 = MIN(l0 + 1, top);
    f = l0 == top ? 0 : lambda - (unsigned)lambda;
    a = sample_level(tx, l0, u, v);
    if (f == 0) {
        return a;
    }
    b = sample_level(tx, l1, u, v);
    for (k = 0; k < 4; k++) {
        float ca = (a >> (8 * k)) & 0xff, cb = (b >> (8 * k)) & 0xff;

        out |= (uint32_t)(ca + (cb - ca) * f + .5f) << (8 * k);
    }
    return out;
}

/* perspective-correct (u, v) of triangle t at pixel position (px, py) */
static MBXR_INLINE double edge_d(double ax, double ay, double bx, double by,
                            double px, double py)
{
    return (bx - ax) * (py - ay) - (by - ay) * (px - ax);
}

/*
 * Perspective-correct (u, v) of unit `unit` at pixel (px, py), in double
 * precision (Session 55): in float the barycentric rounding differs from
 * row to row, so where u * width lands on a texel boundary nearest sampling
 * flipped between the two texels along a straight edge (serrated checker
 * edges, ~3 % of the pixels of an axis-aligned quad). The hardware's fixed-
 * point coordinates are consistent along an edge; double + the tie bias in
 * sample_level() reproduce that.
 *
 * UvPre holds what depends only on the triangle (the area, its inverse and
 * the edge vectors), computed once per triangle with the same operations
 * in the same order as before, so every pixel's (u, v) is bit for bit what
 * the per-pixel version gave (it cost two double divisions per call, about
 * 2.7 us per textured pixel on the touch 4's non-pipelined VFP).
 */
typedef struct UvPre {
    bool zero;                  /* degenerate: (u, v) = 0 */
    double inv;                 /* 1 / area */
    double bcx, bcy, cax, cay, abx, aby;
} UvPre;

static MBXR_INLINE void uv_pre(const MbxTri *t, UvPre *p)
{
    const MbxVtx *a = &t->v[0], *b = &t->v[1], *c = &t->v[2];
    double area = edge_d(a->x, a->y, b->x, b->y, c->x, c->y);

    p->zero = area == 0;
    p->inv = p->zero ? 0 : 1.0 / area;
    p->bcx = (double)c->x - b->x;
    p->bcy = (double)c->y - b->y;
    p->cax = (double)a->x - c->x;
    p->cay = (double)a->y - c->y;
    p->abx = (double)b->x - a->x;
    p->aby = (double)b->y - a->y;
}

static MBXR_INLINE void uv_at(const MbxTri *t, const UvPre *p, int unit, float px,
                  float py, float *u, float *v)
{
    const MbxVtx *a = &t->v[0], *b = &t->v[1], *c = &t->v[2];
    double w0, w1, w2, iw;

    if (p->zero) {
        *u = *v = 0;
        return;
    }
    /* edge_d(b, c, p), edge_d(c, a, p), edge_d(a, b, p) */
    w0 = (p->bcx * ((double)py - b->y) - p->bcy * ((double)px - b->x)) *
         p->inv;
    w1 = (p->cax * ((double)py - c->y) - p->cay * ((double)px - c->x)) *
         p->inv;
    w2 = (p->abx * ((double)py - a->y) - p->aby * ((double)px - a->x)) *
         p->inv;
    iw = w0 * a->iw + w1 * b->iw + w2 * c->iw;
    iw = iw != 0 ? 1.0 / iw : 0;
    if (unit) {
        *u = (w0 * a->u1 + w1 * b->u1 + w2 * c->u1) * iw;
        *v = (w0 * a->v1 + w1 * b->v1 + w2 * c->v1) * iw;
    } else {
        *u = (w0 * a->u + w1 * b->u + w2 * c->u) * iw;
        *v = (w0 * a->v + w1 * b->v + w2 * c->v) * iw;
    }
}

/* texel of texture unit `unit` at pixel (px, py), with its LOD.  With a
 * single level sample() reads level 0 whatever lambda is, so the two
 * neighbour (u, v) and the LOD are only worked out for a real mip chain. */
static MBXR_INLINE uint32_t tex_fetch_uv(const MbxTri *t, const UvPre *p,
                                         const HostTex *tx, int unit, float px,
                                         float py, float u, float v)
{
    float lambda = 0;

    if (tx->mip && tx->nlev > 1) {
        /* screen-space derivatives from the neighbours */
        float ux, vx, uy, vy, rx, ry;

        uv_at(t, p, unit, px + 1, py, &ux, &vx);
        uv_at(t, p, unit, px, py + 1, &uy, &vy);
        rx = hypotf((ux - u) * tx->w, (vx - v) * tx->h);
        ry = hypotf((uy - u) * tx->w, (vy - v) * tx->h);
        lambda = log2f(MAX(MAX(rx, ry), 1e-6f));
    }
    return sample(tx, u, v, lambda);
}

/* (u, v) and texel at (px, py) in one call; raster() computes (u, v) itself
 * now, tools/native-run/difftest checks this against the earlier version */
static MBXR_INLINE MBXR_UNUSED uint32_t tex_fetch(const MbxTri *t, const UvPre *p,
                                    const HostTex *tx, int unit, float px, float py)
{
    float u, v;

    uv_at(t, p, unit, px, py, &u, &v);
    return tex_fetch_uv(t, p, tx, unit, px, py, u, v);
}

/*
 * Coverage (Session 67): edge functions on vertices snapped to 1/16 pixel,
 * in exact integer arithmetic, with the top-left rule for samples exactly
 * on an edge: such a pixel belongs to the triangle that has the edge on its
 * left (inside to the right of it) or, for a horizontal edge, on its top
 * (inside below). Of two triangles sharing an edge exactly one draws a
 * pixel on it, so translucent meshes are not blended twice along their
 * edges and quads cover exactly their [x0, x1) x [y0, y1) pixels (before:
 * any sample with all edge values >= 0 was drawn, by every triangle
 * touching it). gltest 88 checks it. Interpolation still uses the float
 * barycentrics.
 */
#define SUBPIX          16

typedef struct EdgeI {
    int64_t a, b, c;            /* e(px, py) = a * px + b * py + c */
    bool tl;                    /* top-left: e == 0 counts as inside */
} EdgeI;

/* edge P -> Q of a triangle with orientation sign s (+1 / -1), positive
 * inside; coordinates in 1/16 pixel */
static MBXR_INLINE void edge_setup(EdgeI *e, int64_t px, int64_t py, int64_t qx,
                       int64_t qy, int s)
{
    e->a = -(qy - py) * s;
    e->b = (qx - px) * s;
    e->c = -(e->a * px + e->b * py);
    /* the inside normal (a, b): left edge = inside to the right (a > 0);
     * top edge = horizontal with the inside below (a == 0, b > 0) */
    e->tl = e->a > 0 || (e->a == 0 && e->b > 0);
}


/*
 * The fragment loop.  Same operations in the same order as the plain per-
 * pixel version (git cad6c11), so the same results bit for bit; what is
 * constant along a row or a column is worked out once (the A8's VFP is not
 * pipelined: every float operation saved counts):
 *   - intersect the three integer edge half-planes once per row;
 *   - each float or double barycentric (Q.x - P.x) * (py - P.y) - (Q.y -
 *     P.y) * (px - P.x) takes its first product from the row and its
 *     second from a per-column table (rast_cf, rast_cd);
 *   - the double barycentrics and 1 / w for (u, v) are worked out once per
 *     pixel and shared by both texture units (uv_at() did them per unit,
 *     with the same result).
 * S, W2, SF, DF and RAW are compile-time constants at the specialized call
 * sites in raster(): S = one texture unit with combine word W2, blend
 * factors SF / DF, no fog, no colour mask, no alpha test, not depth-only;
 * the compiler then drops the combine and blend switches.  RAW = combine
 * REPLACE (T) without blending, whose output is the texel itself (when
 * byte -> unorm8 -> byte round-trips, checked in unorm8_init()).
 */
#define RAST_MAX_W      1024    /* FB_MAX_W */
#define CMB_REPLACE     0xd6887610u     /* rgb = T, a = T.a */
#define CMB_MODULATE    0x86084610u     /* rgb = T * P, a = T.a * P.a */

typedef struct RastSetup {
    EdgeI e[3];
    bool fix;
    float ia;
    UvPre uvp;
    int x0, x1, y0, y1;
    /* NA: texel coordinates from the plane equation (see na_setup()):
     * per row t = (B * py + C) * size + bias + NA_K, per column A * size *
     * px in rast_nt; m = how far the exact t can be from that */
    double na_b[2], na_c[2], na_m[2], na_size[2];
} RastSetup;

static float rast_cf[3][RAST_MAX_W];
static double rast_cd[3][RAST_MAX_W];
static double rast_nt[2][RAST_MAX_W];

#define NA_K            1048576.0       /* 2^20: keeps t - m positive */

/*
 * Nearest sampling of a triangle without perspective (all 1/w = 1): the
 * texel is floor(t) for t = u * size + TEX_TIE_BIAS, where u is worked out
 * in double (uv_at(), ~25 operations and a division a pixel) and rounded to
 * float.  Mathematically u is then affine in (px, py), so t can come from a
 * plane equation for two additions - not bit for bit the same t, but within
 * m of it, where m bounds the rounding of both (relative 2^-53 a double
 * operation, 2^-24 the float steps) with a wide safety factor.  When floor(t
 * - m) == floor(t + m), every value in between, the exact one included, has
 * that floor; otherwise (t within m of a texel edge) the pixel takes the
 * exact path.  UI quads map pixel centres to texel centres, half a texel
 * from any edge, so nearly every pixel takes the short one.
 *   S = largest coordinate, L_i = (|E_i.x| + |E_i.y|) * 2S / |area| bounds
 * the barycentric |w_i| and the error terms of edge i (E_i the edge
 * vector), Lsum = sum L_i, U = largest |vertex u|:
 *   exact pipeline vs true u: <= 2^-44 (Lsum + 1)^2 (U + 1)  (the leading
 *     terms are a few 2^-52 Lsum U and 2^-50 Lsum^2 U);
 *   plane coefficients and their sum: <= the same again, and 2^-48 of the
 *     magnitudes summed (NA_K included);
 *   float rounding of u and of u * size + bias: <= 2^-23 |t|, taken as
 *     2^-18 Tmax, where Tmax bounds |t| over the bounding box (an affine
 *     function's extremes are at the corners);
 * and 2^-20 for the rest.  Used only when m <= 1/4 and the bounds hold
 * (|area| >= 1, S <= 2^14, U <= 2^10, size <= 2^12).
 */
static bool na_setup(const MbxTri *t, const HostTex *tx, RastSetup *rs)
{
    const MbxVtx *a = &t->v[0], *b = &t->v[1], *c = &t->v[2];
    const UvPre *p = &rs->uvp;
    double ex[3] = { p->bcx, p->cax, p->abx }, ey[3] = { p->bcy, p->cay, p->aby };
    double qx[3] = { b->x, c->x, a->x }, qy[3] = { b->y, c->y, a->y };
    double S = MAX(rs->x1 + 1, rs->y1 + 1), lsum = 0, ainv = fabs(p->inv);
    int i, k;

    if (a->iw != 1.f || b->iw != 1.f || c->iw != 1.f || p->zero ||
        tx->linear || (tx->mip && tx->nlev > 1) || tx->lw[0] > 12 ||
        tx->lh[0] > 12) {
        return false;
    }
    for (i = 0; i < 3; i++) {
        S = MAX(S, MAX(fabs(qx[i]), fabs(qy[i])));
    }
    if (S > 16384 || ainv > 1) {        /* ainv > 1: |area| < 1 */
        return false;
    }
    for (i = 0; i < 3; i++) {
        lsum += (fabs(ex[i]) + fabs(ey[i])) * 2 * S * ainv;
    }
    for (k = 0; k < 2; k++) {
        double uv[3] = { k ? a->v : a->u, k ? b->v : b->u, k ? c->v : c->u };
        double U = MAX(fabs(uv[0]), MAX(fabs(uv[1]), fabs(uv[2])));
        double size = k ? 1 << tx->lh[0] : 1 << tx->lw[0];
        double A = 0, B = 0, C = 0, box = 0, tmax, m;
        int cx, cy;

        if (U > 1024) {
            return false;
        }
        /* u = sum u_i (E_i.x (py - Q_i.y) - E_i.y (px - Q_i.x)) / area */
        for (i = 0; i < 3; i++) {
            A -= uv[i] * ey[i];
            B += uv[i] * ex[i];
            C += uv[i] * (ey[i] * qx[i] - ex[i] * qy[i]);
        }
        A *= p->inv;
        B *= p->inv;
        C *= p->inv;
        for (cx = 0; cx < 2; cx++) {
            for (cy = 0; cy < 2; cy++) {
                double px = cx ? rs->x1 + 1 : rs->x0;
                double py = cy ? rs->y1 + 1 : rs->y0;

                box = MAX(box, fabs(A * px + B * py + C));
            }
        }
        tmax = size * (box * 1.01 + 1e-6) + 1;
        m = size * ldexp((lsum + 1) * (lsum + 1) * (U + 1), -43) +
            ldexp(tmax, -18) +
            ldexp(size * ((fabs(A) + fabs(B)) * S + fabs(C)) + NA_K, -48) +
            ldexp(1, -20);
        if (!(m <= 0.25) || tmax + 1 >= NA_K / 2) {
            return false;
        }
        rs->na_b[k] = B;
        rs->na_c[k] = C;
        rs->na_m[k] = m;
        rs->na_size[k] = size;
        for (i = rs->x0; i <= rs->x1; i++) {
            rast_nt[k][i] = A * size * (i + 0.5);
        }
    }
    return true;
}

/* Intersect the integer edge's half-plane with the current row span.
 * Starting at the endpoint of least coverage means the distance to the
 * first accepted centre is ceil((limit - value) / abs(step)). */
static MBXR_INLINE bool edge_clip_row(const EdgeI *e, int64_t sy,
                                     int *left, int *right)
{
    int64_t limit = !e->tl;
    int64_t step = e->a * SUBPIX;
    int x = step >= 0 ? *left : *right;
    int64_t sx = (int64_t)x * SUBPIX + SUBPIX / 2;
    int64_t need = limit - (e->a * sx + e->b * sy + e->c);

    if (need <= 0) {
        return true;
    }
    int64_t stride = step >= 0 ? step : -step;

    if (need > stride * (*right - *left)) {
        return false;
    }
    int skip = (need + stride - 1) / stride;

    if (step > 0) {
        *left += skip;
    } else {
        *right -= skip;
    }
    return true;
}

#if defined(__APPLE__) && (defined(__arm__) || defined(__aarch64__)) && defined(__ARM_NEON)
#include <arm_neon.h>

/* ARMv7 NEON always uses round-to-nearest, flush-to-zero and default NaN.
 * Use it only when the scalar VFP mode matches and traps are disabled.
 * On AArch64, NEON shares FPCR with scalar FP (full IEEE-754). */
static MBXR_INLINE bool neon_color_mode(void)
{
#ifdef __aarch64__
    return true;
#else
    const uint32_t mode = 0x03f79f00u;  /* DN, FZ, RMode, stride, len, traps */
    uint32_t fpscr;

    __asm__ volatile("vmrs %0, fpscr" : "=r"(fpscr));
    return (fpscr & mode) == 0x03000000u;
#endif
}

/* Keep the four channels in framebuffer byte order (B, G, R, A).
 * Load the original division table: multiplying by 1/255 differs. */
static MBXR_INLINE float32x4_t neon_unorm8(uint32_t p)
{
    const float bgra[4] = { unorm8[p & 255], unorm8[(p >> 8) & 255],
                            unorm8[(p >> 16) & 255], unorm8[p >> 24] };

    return vld1q_f32(bgra);
}

static MBXR_INLINE float32x4_t neon_clamp01(float32x4_t c)
{
    float32x4_t zero = vdupq_n_f32(0), one = vdupq_n_f32(1);

    c = vbslq_f32(vcltq_f32(c, zero), zero, c);
    return vbslq_f32(vcgtq_f32(c, one), one, c);
}

static MBXR_INLINE uint32_t neon_pack(uint32x4_t c)
{
    uint16x4_t half = vmovn_u32(c);
    uint8x8_t bytes = vmovn_u16(vcombine_u16(half, half));

    return vget_lane_u32(vreinterpret_u32_u8(bytes), 0);
}

/* Keep a rounded product before the next addition. Clang can otherwise
 * select ARMv7's non-fused VMLA even with FP_CONTRACT OFF. */
static MBXR_INLINE float32x4_t neon_product(float32x4_t a, float32x4_t b)
{
    float32x4_t p = vmulq_f32(a, b);

    __asm__ ("" : "+w"(p));
    return p;
}

static MBXR_INLINE uint32_t neon_modulate_over(uint32_t texel, uint32_t dst,
                                              float32x4_t prim)
{
    float32x4_t s = neon_clamp01(vmulq_f32(neon_unorm8(texel), prim));
    float32x4_t alpha = vdupq_lane_f32(vget_high_f32(s), 1);
    float32x4_t inv_alpha = vsubq_f32(vdupq_n_f32(1), alpha);
    float32x4_t src_term = neon_product(s, alpha);
    float32x4_t dst_term = neon_product(neon_unorm8(dst), inv_alpha);
    float32x4_t col = neon_clamp01(vaddq_f32(src_term, dst_term));
    float32x4_t scaled = neon_product(col, vdupq_n_f32(255.f));

    return neon_pack(vcvtq_u32_f32(vaddq_f32(scaled, vdupq_n_f32(.5f))));
}
#endif

static MBXR_INLINE void raster_rows(MbxR *r, const MbxTri *t,
                                    const HostTex *tx, const HostTex *tx1,
                                    int W, const RastSetup *rs, const bool S,
                                    const uint32_t W2, const unsigned SF,
                                    const unsigned DF, const bool RAW,
                                    const bool NA, const bool NEON_COLOR)
{
    /* a private copy: stores to the frame, depth and fbw buffers (uint8_t
     * may alias anything) would otherwise reload the vertices every pixel */
    const MbxTri tc = *t;
    const MbxVtx *a = &tc.v[0], *b = &tc.v[1], *c = &tc.v[2];
    /* the vertex attributes in double, as the (u, v) sums promote them */
    const double iw0 = a->iw, iw1 = b->iw, iw2 = c->iw;
    const double u0 = a->u, u1 = b->u, u2 = c->u;
    const double vv0 = a->v, vv1 = b->v, vv2 = c->v;
    const double s0 = a->u1, s1 = b->u1, s2 = c->u1;
    const double q0 = a->v1, q1 = b->v1, q2 = c->v1;
    /* every 1/w 1: x * 1 == x exactly, so the products are left out */
    const bool iw_one = a->iw == 1.f && b->iw == 1.f && c->iw == 1.f;
    uint8_t *const fbw = r->fbw;
    uint64_t frags = 0;
    bool fb_dep = false;
    const float ia = rs->ia;
    const UvPre *up = &rs->uvp;
    const bool fix = S || rs->fix;
    unsigned zcmp = tc.no_depth_test ? 7 : ISP_ZCMP(tc.isp);
    unsigned sf = S ? SF : ISP_SRC(tc.isp), df = S ? DF : ISP_DST(tc.isp);
    bool zwrite = tc.no_depth_test || !(tc.isp & ISP_NO_ZWRITE);
    bool blend = !(sf == 1 && df == 0);
    unsigned acmp = S ? 7 : tc.no_depth_test ? 7 : ATEST_CMP(tc.atest);
    float aref = ATEST_REF(tc.atest);
    bool textured = S || tx || tx1;
    bool depth_only = !S && tc.depth_only;
    bool fog = !S && tc.fog;
    bool flat = tc.flat;
    uint32_t keep = S ? 0 : tc.keep;
    bool probe = !S && r->probe_x >= 0;
#if defined(__APPLE__) && (defined(__arm__) || defined(__aarch64__)) && defined(__ARM_NEON)
    const float ac[4] = { a->c[2], a->c[1], a->c[0], a->c[3] };
    const float bc[4] = { b->c[2], b->c[1], b->c[0], b->c[3] };
    const float cc[4] = { c->c[2], c->c[1], c->c[0], c->c[3] };
    const float fc[4] = { tc.fc[2], tc.fc[1], tc.fc[0], tc.fc[3] };
#endif
    int x, y, k;

    for (y = rs->y0; y <= rs->y1; y++) {
        float py = y + 0.5f;
        int64_t sy = (int64_t)y * SUBPIX + SUBPIX / 2;
        int left = rs->x0, right = rs->x1;

        if (left > right ||
            (fix && (!edge_clip_row(&rs->e[0], sy, &left, &right) ||
                     !edge_clip_row(&rs->e[1], sy, &left, &right) ||
                     !edge_clip_row(&rs->e[2], sy, &left, &right)))) {
            continue;
        }
        float rf0 = (c->x - b->x) * (py - b->y);
        float rf1 = (a->x - c->x) * (py - c->y);
        float rf2 = (b->x - a->x) * (py - a->y);
        double rd0 = 0, rd1 = 0, rd2 = 0;
        double nru = 0, nrv = 0;
        uint32_t *fbrow = r->fb + y * W;
        float *zbrow = r->zb + y * W;

        if (NA) {
            nru = (rs->na_b[0] * py + rs->na_c[0]) * rs->na_size[0] +
                  TEX_TIE_BIAS + NA_K;
            nrv = (rs->na_b[1] * py + rs->na_c[1]) * rs->na_size[1] +
                  TEX_TIE_BIAS + NA_K;
        }
        if (textured) {
            rd0 = up->bcx * ((double)py - b->y);
            rd1 = up->cax * ((double)py - c->y);
            rd2 = up->abx * ((double)py - a->y);
        }
        for (x = left; x <= right; x++) {
            float px = x + 0.5f;
            float w0, w1_, w2;
            float z, iw, col[4];
            float tu0 = 0, tv0 = 0, tu1 = 0, tv1 = 0;
            uint32_t out;

            w0 = (rf0 - rast_cf[0][x]) * ia;
            w1_ = (rf1 - rast_cf[1][x]) * ia;
            w2 = (rf2 - rast_cf[2][x]) * ia;
            if (!fix && (w0 < 0 || w1_ < 0 || w2 < 0)) {
                continue;
            }
            frags++;
            z = zwrite || zcmp != 7 ? w0 * a->z + w1_ * b->z + w2 * c->z : 0;
            if (zcmp != 7 && !depth_pass(zcmp, z, zbrow[x])) {
                continue;
            }
            if (depth_only) {
                if (zwrite) {
                    zbrow[x] = z;
                }
                continue;
            }
            int nix = 0, niy = 0;
            bool na_hit = false;

            if (NA) {
                double tu = nru + rast_nt[0][x], tv = nrv + rast_nt[1][x];
                int i0 = (int)(tu - rs->na_m[0]), i1 = (int)(tu + rs->na_m[0]);
                int j0 = (int)(tv - rs->na_m[1]), j1 = (int)(tv + rs->na_m[1]);

                na_hit = i0 == i1 && j0 == j1;
                nix = i0 - (int)NA_K;
                niy = j0 - (int)NA_K;
            }
            if (textured && !up->zero && !na_hit) {
                /* uv_at(), once for both units */
                double dw0 = (rd0 - rast_cd[0][x]) * up->inv;
                double dw1 = (rd1 - rast_cd[1][x]) * up->inv;
                double dw2 = (rd2 - rast_cd[2][x]) * up->inv;
                double diw = iw_one ? dw0 + dw1 + dw2 :
                             dw0 * iw0 + dw1 * iw1 + dw2 * iw2;

                diw = diw != 0 ? 1.0 / diw : 0;
                if (S || tx) {
                    tu0 = (dw0 * u0 + dw1 * u1 + dw2 * u2) * diw;
                    tv0 = (dw0 * vv0 + dw1 * vv1 + dw2 * vv2) * diw;
                }
                if (!S && tx1) {
                    tu1 = (dw0 * s0 + dw1 * s1 + dw2 * s2) * diw;
                    tv1 = (dw0 * q0 + dw1 * q1 + dw2 * q2) * diw;
                }
            }
            if (RAW) {
                uint32_t s;

                if (na_hit) {   /* sample_level(), nearest, level 0 */
                    s = tex_texel(tx, 0,
                                  tex_wrap(nix, 1 << tx->lw[0], tx->clamp_s),
                                  tex_wrap(niy, 1 << tx->lh[0], tx->clamp_t));
                } else {
                    s = tex_fetch_uv(&tc, up, tx, 0, px, py, tu0, tv0);
                }

                if (zwrite) {
                    zbrow[x] = z;
                }
                fbrow[x] = s;
                if (fbw) {
                    fbw[y * W + x] = 1;
                }
                continue;
            }
            iw = iw_one ? w0 + w1_ + w2 :
                 w0 * a->iw + w1_ * b->iw + w2 * c->iw;
            iw = iw != 0 ? 1.f / iw : 0;
#if defined(__APPLE__) && (defined(__arm__) || defined(__aarch64__)) && defined(__ARM_NEON)
            if (NEON_COLOR) {
                /* MODULATE with SRC_ALPHA / ONE_MINUS_SRC_ALPHA. The
                 * interpolation, clamps and byte conversion keep the
                 * scalar operation order independently in each lane. */
                float32x4_t prim = vld1q_f32(fc);

                if (!flat) {
                    float32x4_t c0 = neon_product(vld1q_f32(ac), vdupq_n_f32(w0));
                    float32x4_t c1 = neon_product(vld1q_f32(bc), vdupq_n_f32(w1_));
                    float32x4_t c2 = neon_product(vld1q_f32(cc), vdupq_n_f32(w2));

                    prim = vmulq_n_f32(vaddq_f32(vaddq_f32(c0, c1), c2), iw);
                }
                uint32_t texel = tex_fetch_uv(&tc, up, tx, 0, px, py, tu0, tv0);

                if (zwrite) {
                    zbrow[x] = z;
                }
                if (fbw && !fbw[y * W + x]) {
                    fb_dep = true;
                }
                fbrow[x] = neon_modulate_over(texel, fbrow[x], prim);
                if (fbw) {
                    fbw[y * W + x] = 1;
                }
                continue;
            }
#endif
            for (k = 0; k < 4; k++) {
                col[k] = flat ? tc.fc[k] :
                         (w0 * a->c[k] + w1_ * b->c[k] + w2 * c->c[k]) * iw;
            }
            if (textured) {
                float prim[4];

                memcpy(prim, col, sizeof(prim));
                if (S) {
                    combine_w(W2, false,
                              tex_fetch_uv(&tc, up, tx, 0, px, py, tu0, tv0),
                              prim, col);
                } else {
                    if (tx) {
                        combine(tx, tex_fetch_uv(&tc, up, tx, 0, px, py, tu0,
                                                 tv0), prim, col);
                    }
                    if (tx1) {
                        combine(tx1, tex_fetch_uv(&tc, up, tx1, 1, px, py, tu1,
                                                  tv1), prim, col);
                    }
                }
            }
            if (fog) {
                float ff = (w0 * a->f + w1_ * b->f + w2 * c->f) * iw;

                ff = ff < 0 ? 0 : ff > 1 ? 1 : ff;
                for (k = 0; k < 3; k++) {
                    col[k] = ff * col[k] + (1 - ff) * FOG_RGB;
                }
            }
            if (!S) {   /* S: combine_w() clamped already, and no fog */
                for (k = 0; k < 4; k++) {
                    col[k] = col[k] < 0 ? 0 : col[k] > 1 ? 1 : col[k];
                }
            }
            if (acmp != 7 &&
                !depth_pass(acmp, (int)(col[3] * 255.f + .5f), aref)) {
                continue;               /* alpha test failed */
            }
            if (zwrite) {
                zbrow[x] = z;
            }
            if (fbw && !fbw[y * W + x] && (blend || keep)) {
                fb_dep = true;          /* reads the starting frame */
            }
            if (blend) {
                uint32_t d32 = fbrow[x];
                float d[4] = { unorm8[(d32 >> 16) & 0xff],
                               unorm8[(d32 >> 8) & 0xff],
                               unorm8[d32 & 0xff], unorm8[d32 >> 24] };
                float o[4];

                for (k = 0; k < 4; k++) {
                    o[k] = col[k] * blend_factor(sf, true, col, d, k) +
                           d[k] * blend_factor(df, false, col, d, k);
                }
                for (k = 0; k < 4; k++) {
                    col[k] = o[k] < 0 ? 0 : o[k] > 1 ? 1 : o[k];
                }
            }
            out = (uint32_t)(col[3] * 255.f + .5f) << 24 |
                  (uint32_t)(col[0] * 255.f + .5f) << 16 |
                  (uint32_t)(col[1] * 255.f + .5f) << 8 |
                  (uint32_t)(col[2] * 255.f + .5f);
            if (probe && x == r->probe_x && y == r->probe_y &&
                r->frames + 1 == r->dbg_frame) {
                fprintf(stderr, "[nano7-mbxr] probe (%d,%d) isp %08x tex %d "
                        "%08x %08x: tri (%.3f,%.3f uv %.4f,%.4f) (%.3f,%.3f "
                        "uv %.4f,%.4f) (%.3f,%.3f uv %.4f,%.4f) bary %.4f "
                        "%.4f %.4f -> %08x over %08x\n", x, y, tc.isp,
                        tc.tex, tc.tex >= 0 ? r->texs[tc.tex].w[0] : 0,
                        tc.tex >= 0 ? r->texs[tc.tex].w[1] : 0,
                        a->x, a->y, a->u / a->iw, a->v / a->iw,
                        b->x, b->y, b->u / b->iw, b->v / b->iw,
                        c->x, c->y, c->u / c->iw, c->v / c->iw, w0, w1_, w2,
                        out, fbrow[x]);
            }
            fbrow[x] = (out & ~keep) | (fbrow[x] & keep);
            if (fbw) {
                fbw[y * W + x] = 1;
            }
        }
    }
    r->st.frags += frags;
    if (fb_dep) {
        r->fb_dep = true;
    }
}

/* the depth buffer raster() starts from */
static void zb_clear(MbxR *r, int W, int H)
{
    int i;

    for (i = 0; i < W * H; i++) {
        r->zb[i] = 1.f;
    }
}

static void raster(MbxR *r, const MbxTri *t, const HostTex *tx,
                   const HostTex *tx1, int W, int H)
{
    const MbxVtx *a = &t->v[0], *b = &t->v[1], *c = &t->v[2];
    float area = edge(a->x, a->y, b->x, b->y, c->x, c->y);
    unsigned sf = ISP_SRC(t->isp), df = ISP_DST(t->isp);
    unsigned acmp = t->no_depth_test ? 7 : ATEST_CMP(t->atest);
    /* integer coverage while the products fit (|coordinate| < 1e7 px;
     * beyond that, far outside the frame, the float test as before) */
    bool fix = fabsf(a->x) < 1e7f && fabsf(a->y) < 1e7f &&
               fabsf(b->x) < 1e7f && fabsf(b->y) < 1e7f &&
               fabsf(c->x) < 1e7f && fabsf(c->y) < 1e7f;
    int64_t ax = fix ? llrintf(a->x * SUBPIX) : 0;
    int64_t ay = fix ? llrintf(a->y * SUBPIX) : 0;
    int64_t bx = fix ? llrintf(b->x * SUBPIX) : 0;
    int64_t by = fix ? llrintf(b->y * SUBPIX) : 0;
    int64_t cx = fix ? llrintf(c->x * SUBPIX) : 0;
    int64_t cy = fix ? llrintf(c->y * SUBPIX) : 0;
    int64_t iarea = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
    RastSetup rs;
    int sgn, x;

    if (fabsf(area) < 1e-6f || (fix && !iarea) ||
        !isfinite(a->x + a->y + b->x + b->y + c->x + c->y) ||
        W > RAST_MAX_W) {
        return;
    }
    sgn = iarea >= 0 ? 1 : -1;
    edge_setup(&rs.e[0], bx, by, cx, cy, sgn);
    edge_setup(&rs.e[1], cx, cy, ax, ay, sgn);
    edge_setup(&rs.e[2], ax, ay, bx, by, sgn);
    rs.fix = fix;
    rs.ia = 1.f / area;
    uv_pre(t, &rs.uvp);
    if (unorm8[255] == 0) {
        unorm8_init();
    }
    rs.x0 = MAX(0, (int)floorf(MIN(a->x, MIN(b->x, c->x))));
    rs.x1 = MIN(W - 1, (int)ceilf(MAX(a->x, MAX(b->x, c->x))));
    rs.y0 = MAX(0, (int)floorf(MIN(a->y, MIN(b->y, c->y))));
    rs.y1 = MIN(H - 1, (int)ceilf(MAX(a->y, MAX(b->y, c->y))));
    for (x = rs.x0; x <= rs.x1; x++) {
        float px = x + 0.5f;

        rast_cf[0][x] = (c->y - b->y) * (px - b->x);
        rast_cf[1][x] = (a->y - c->y) * (px - c->x);
        rast_cf[2][x] = (b->y - a->y) * (px - a->x);
        if (tx || tx1) {
            rast_cd[0][x] = rs.uvp.bcy * ((double)px - b->x);
            rast_cd[1][x] = rs.uvp.cay * ((double)px - c->x);
            rast_cd[2][x] = rs.uvp.aby * ((double)px - a->x);
        }
    }
    if (fix && tx && !tx1 && !t->fog && !t->keep && !t->depth_only &&
        acmp == 7 && r->probe_x < 0 && !(tx->key[0] & LAYER0_DOT3)) {
        uint32_t w2 = tx->key[2];

        if (w2 == CMB_REPLACE && sf == 1 && df == 0) {
            if (unorm8_exact && na_setup(t, tx, &rs)) {
                raster_rows(r, t, tx, NULL, W, &rs, true, CMB_REPLACE, 1, 0,
                            true, true, false);
            } else if (unorm8_exact) {
                raster_rows(r, t, tx, NULL, W, &rs, true, CMB_REPLACE, 1, 0,
                            true, false, false);
            } else {
                raster_rows(r, t, tx, NULL, W, &rs, true, CMB_REPLACE, 1, 0,
                            false, false, false);
            }
            return;
        }
        if (w2 == CMB_REPLACE && sf == 4 && df == 5) {
            raster_rows(r, t, tx, NULL, W, &rs, true, CMB_REPLACE, 4, 5,
                        false, false, false);
            return;
        }
        if (w2 == CMB_MODULATE && sf == 1 && df == 0) {
            raster_rows(r, t, tx, NULL, W, &rs, true, CMB_MODULATE, 1, 0,
                        false, false, false);
            return;
        }
        if (w2 == CMB_MODULATE && sf == 4 && df == 5) {
#if defined(__APPLE__) && (defined(__arm__) || defined(__aarch64__)) && defined(__ARM_NEON)
            if (neon_color_mode()) {
                raster_rows(r, t, tx, NULL, W, &rs, true, CMB_MODULATE, 4, 5,
                            false, false, true);
                return;
            }
#endif
            raster_rows(r, t, tx, NULL, W, &rs, true, CMB_MODULATE, 4, 5,
                        false, false, false);
            return;
        }
    }
    raster_rows(r, t, tx, tx1, W, &rs, false, 0, 0, 0, false, false, false);
}

/* ------------------------------------------------------------------ */
/* GPU rasterizer (touch 4)                                            */

/*
 * The touch 4 has its own PowerVR GPU (SGX535, OpenGL ES 2.0).  Unless
 * NANO7_MBXR_GPU=0, a scene is drawn with it instead of raster(): the same
 * triangles (screen x, y, depth and the perspective-correct attributes),
 * the texture combine of each unit as a generated fragment shader, fog,
 * the alpha test, blending, the depth test and the colour mask.  The output
 * is close to raster()'s, not equal bit for bit (the GPU's coverage,
 * interpolation and filtering round differently): on the dumped Music
 * scene at most 2 of 255 per channel, ~11 ms instead of ~125 ms.
 *
 * The GL calls cannot run in the native-run process: it unmaps the iOS
 * shared cache over the nano's MMIO window (0x38000000-0x3a000000), and
 * EAGL reaches CoreFoundation data there (SIGBUS).  So the emulator packs
 * each scene (gles_pack(): triangles, the texels the scene can sample, the
 * starting frame) into shared memory and a helper process, mbxgpu (built by
 * tools/native-run/build.sh from this file with MBXR_GLES_DRAW), draws it
 * (gles_draw()) and returns the frame.  The bench tools (mbxbench
 * glbench / gltest) call both halves in one process (gles_frame()).
 *
 * Every colour lives in GL as B, G, R, A: the frame and the textures are
 * uploaded as their ARGB8888 bytes with format GL_RGBA, the vertex colours
 * are swapped to match, and glReadPixels(GL_RGBA) gives ARGB8888 back.
 * Every operation is per channel or symmetric in R and B (DOT3), so the
 * swap needs nothing else.  The frame is drawn upside down (row 0 at GL's
 * bottom), so glReadPixels returns it in memory order.
 *
 * Textures: only the texels the scene can sample are sent (2048 x 2048
 * ARGB8888 takes ~31 ms to upload; the Music scene samples 240 x 432 of
 * it).  A texture whose coordinates wrap, or a mipmapped one, goes whole
 * with its own wrap and filter; any other goes as the sub-rectangle its
 * triangles' coordinates span within the frame (+1 texel for the bilinear
 * neighbours), clamped, and the vertex shader maps (u, v) into it.
 * gles_pack() also records the frame cache's footprints.  The starting
 * frame is neither read nor sent when an opaque triangle covers it
 * (gles_covered()).
 *
 * Anything not modeled (a vertex behind the eye, a colour mask that is not
 * whole channels, an incomplete mip chain, a scene larger than the shared
 * memory, a GL error, a dead helper) leaves the frame untouched and
 * raster() draws it.
 */
#if (defined(__APPLE__) && defined(__arm__)) || defined(NANO_SELF_IOS)
#define MBXR_GLES 1
#ifdef NANO_SELF_IOS
#define MBXR_GLES_DRAW 1
#define MBXR_GLES_INPROC 1
#define GLES_SILENCE_DEPRECATION 1
#endif
#include <limits.h>
#include <unistd.h>

#define GLES_TEX_MAX    64
/* "MBXH"; a new one with every change of the packet: a helper of another
 * version then answers "not drawn" */
#define GLES_MAGIC      0x4858424du
/* the shared memory between the emulator and mbxgpu */
#define GLES_SHM_SIZE   (40u << 20)
#define GLES_SHM_OUT    4096                    /* the frame comes back here */
#define GLES_SHM_IN     (GLES_SHM_OUT + (4u << 20))     /* 1024 x 1024 x 4 */

/* scene packet: header, [frame], triangles, texture slots, textures */
typedef struct GlesPkt {
    uint32_t magic, W, H, ntri, ntex, uniform, bg, size;
} GlesPkt;

typedef struct GlesTexHdr {
    uint32_t bits;                      /* 32: ARGB8888, 16: BGR565 */
    uint32_t linear, clamp_s, clamp_t, mip, mip_linear, full, nl;
    uint32_t w, h, x0, y0, x1, y1;      /* level 0 and the rectangle sent */
    uint32_t w2, dot3;
} GlesTexHdr;

/* packing side: one texture of the scene */
typedef struct GlesTex {
    const HostTex *tx;
    bool full;                  /* whole texture, its own wrap and mips */
    int x0[2], x1[2];           /* sub-rectangle of level 0 (s, t) */
} GlesTex;

static GlesTex gles_tex[GLES_TEX_MAX];

/* the texture entry of tx (added on first use) */
static GlesTex *gles_tex_of(const HostTex *tx, unsigned *n)
{
    unsigned i;

    for (i = 0; i < *n; i++) {
        if (gles_tex[i].tx == tx) {
            return &gles_tex[i];
        }
    }
    if (*n == GLES_TEX_MAX) {
        return NULL;
    }
    gles_tex[*n] = (GlesTex) { .tx = tx, .x0 = { INT_MAX, INT_MAX },
                               .x1 = { INT_MIN, INT_MIN } };
    return &gles_tex[(*n)++];
}

/* widen e by the texels triangle t can sample through unit `unit` in a frame
 * of W x H pixels */
static bool gles_tex_need(GlesTex *e, const MbxTri *t, int unit, int W, int H)
{
    const HostTex *tx = e->tx;
    const MbxVtx *p = t->v;
    double ax1 = (double)p[1].x - p[0].x, ay1 = (double)p[1].y - p[0].y;
    double ax2 = (double)p[2].x - p[0].x, ay2 = (double)p[2].y - p[0].y;
    double det = ax1 * ay2 - ax2 * ay1;
    /* the triangle's bounding box within the frame */
    double bx[2] = { MAX(0, MIN(p[0].x, MIN(p[1].x, p[2].x))),
                     MIN(W, MAX(p[0].x, MAX(p[1].x, p[2].x))) };
    double by[2] = { MAX(0, MIN(p[0].y, MIN(p[1].y, p[2].y))),
                     MIN(H, MAX(p[0].y, MAX(p[1].y, p[2].y))) };
    bool affine = p[0].iw == p[1].iw && p[0].iw == p[2].iw &&
                  fabs(det) >= 1 && bx[0] < bx[1] && by[0] < by[1];
    int k, ax;

    if (tx->mip) {
        e->full = true;
        return true;
    }
    for (ax = 0; ax < 2; ax++) {
        int n = ax ? (int)tx->h : (int)tx->w;
        bool clamp = ax ? tx->clamp_t : tx->clamp_s;
        float c3[3], lo = INFINITY, hi = -INFINITY;
        double a, z;

        for (k = 0; k < 3; k++) {
            const MbxVtx *v = &t->v[k];
            float c = unit ? (ax ? v->v1 : v->u1) : (ax ? v->v : v->u);

            c /= v->iw;
            c3[k] = c;
            lo = MIN(lo, c);
            hi = MAX(hi, c);
        }
        if (!isfinite(lo) || !isfinite(hi)) {
            return false;
        }
        if (affine) {
            /* linear in x and y: its range over the visible box.  A picture
             * drawn as one triangle twice the frame's size needs a quarter
             * of the texels its corners span */
            double d1 = (double)c3[1] - c3[0], d2 = (double)c3[2] - c3[0];
            double gx = (d1 * ay2 - d2 * ay1) / det;
            double gy = (d2 * ax1 - d1 * ax2) / det;
            float vlo = INFINITY, vhi = -INFINITY;

            for (k = 0; k < 4; k++) {
                float c = c3[0] + (bx[k & 1] - p[0].x) * gx +
                          (by[k >> 1] - p[0].y) * gy;

                vlo = MIN(vlo, c);
                vhi = MAX(vhi, c);
            }
            lo = MAX(lo, vlo);
            hi = MAX(lo, MIN(hi, vhi));
        }
        /* nearest: floor(c * n); bilinear: floor(c * n - .5) and +1 */
        a = floor((double)lo * n) - 1;
        z = floor((double)hi * n) + 1;
        if (!clamp && (a < 0 || z > n - 1)) {
            e->full = true;             /* wraps: the texture's own repeat */
        }
        z = MAX(MIN(z, n - 1), 0);
        a = MIN(MAX(a, 0), z);
        e->x0[ax] = MIN(e->x0[ax], (int)a);
        e->x1[ax] = MAX(e->x1[ax], (int)z);
    }
    return true;
}

/* does an opaque triangle that every pixel passes cover the whole frame?
 * What the frame held before then does not matter */
static bool gles_covered(const MbxTri *tris, unsigned ntri, int W, int H)
{
    unsigned i, k;

    for (i = 0; i < ntri; i++) {
        const MbxTri *t = &tris[i];
        bool pos = false, neg = false;

        if (t->depth_only || t->keep || ISP_SRC(t->isp) != 1 ||
            ISP_DST(t->isp) != 0 ||
            (!t->no_depth_test && (ISP_ZCMP(t->isp) != 7 ||
                                   ATEST_CMP(t->atest) != 7))) {
            continue;
        }
        for (k = 0; k < 12; k++) {      /* 3 edges, 4 corners of the frame */
            const MbxVtx *a = &t->v[k / 4], *b = &t->v[(k / 4 + 1) % 3];
            double x = k & 1 ? W : 0, y = k & 2 ? H : 0;
            double e = ((double)b->x - a->x) * (y - a->y) -
                       ((double)b->y - a->y) * (x - a->x);

            pos |= e > 0;
            neg |= e < 0;
        }
        if (pos != neg) {
            return true;
        }
    }
    return false;
}

/*
 * Pack the scene (tx0 / tx1: each triangle's textures, NULL = none; fb:
 * the starting frame, W x H, NULL if gles_covered()) into buf (cap bytes).
 * The packet's size, or 0: not modeled or too big (nothing to draw on the
 * GPU).
 */
static size_t gles_pack(const MbxTri *tris, unsigned ntri,
                        const HostTex *const *tx0, const HostTex *const *tx1,
                        const uint32_t *fb, int W, int H, uint8_t *buf,
                        size_t cap)
{
    size_t n = (size_t)W * H, at = sizeof(GlesPkt);
    unsigned i, k, ntex = 0;
    GlesPkt *p = (GlesPkt *)buf;
    int32_t *ix;

    if (cap < at) {
        return 0;
    }
    /* everything modeled?  which texels? */
    for (i = 0; i < ntri; i++) {
        const MbxTri *t = &tris[i];

        for (k = 0; k < 3; k++) {
            const MbxVtx *v = &t->v[k];

            /* depth outside 0..1 would be clipped by GL, not by raster() */
            if (!(v->iw > 0) || !isfinite(v->iw) || !isfinite(v->x) ||
                !isfinite(v->y) || !(v->z >= 0 && v->z <= 1)) {
                return 0;
            }
        }
        for (k = 0; k < 4; k++) {
            uint32_t m = (t->keep >> (8 * k)) & 0xff;

            if (m && m != 0xff) {
                return 0;
            }
        }
        if (t->depth_only) {
            continue;
        }
        for (k = 0; k < 2; k++) {
            const HostTex *tx = k ? tx1[i] : tx0[i];
            GlesTex *e;

            if (!tx) {
                continue;
            }
            e = gles_tex_of(tx, &ntex);
            if (!e || !gles_tex_need(e, t, k, W, H)) {
                return 0;
            }
        }
    }
    p->magic = GLES_MAGIC;
    p->W = W;
    p->H = H;
    p->ntri = ntri;
    p->ntex = ntex;
    p->bg = fb ? fb[0] : 0;
    p->uniform = 1;
    for (i = 1; fb && i < n; i++) {
        if (fb[i] != fb[0]) {
            p->uniform = 0;
            break;
        }
    }
    if (!p->uniform) {
        if (at + n * 4 > cap) {
            return 0;
        }
        memcpy(buf + at, fb, n * 4);
        at += n * 4;
    }
    if (at + ntri * (sizeof(MbxTri) + 8) > cap) {
        return 0;
    }
    memcpy(buf + at, tris, ntri * sizeof(MbxTri));
    at += ntri * sizeof(MbxTri);
    ix = (int32_t *)(buf + at);
    for (i = 0; i < ntri; i++) {
        for (k = 0; k < 2; k++) {
            const HostTex *tx = k ? tx1[i] : tx0[i];
            unsigned j;

            ix[2 * i + k] = -1;
            for (j = 0; tx && !tris[i].depth_only && j < ntex; j++) {
                if (gles_tex[j].tx == tx) {
                    ix[2 * i + k] = j;
                }
            }
        }
    }
    at += ntri * 8;
    for (i = 0; i < ntex; i++) {
        GlesTex *e = &gles_tex[i];
        const HostTex *tx = e->tx;
        GlesTexHdr *h = (GlesTexHdr *)(buf + at);
        unsigned l;

        if (at + sizeof(*h) > cap) {
            return 0;
        }
        if (e->full) {
            e->x0[0] = e->x0[1] = 0;
            e->x1[0] = tx->w - 1;
            e->x1[1] = tx->h - 1;
        }
        *h = (GlesTexHdr) {
            .linear = tx->linear, .clamp_s = tx->clamp_s,
            .clamp_t = tx->clamp_t, .mip = e->full && tx->mip,
            .mip_linear = tx->mip_linear, .full = e->full,
            .nl = e->full && tx->mip ? tx->nlev : 1, .w = tx->w, .h = tx->h,
            .x0 = e->x0[0], .y0 = e->x0[1], .x1 = e->x1[0], .y1 = e->x1[1],
            .w2 = tx->key[2], .dot3 = (tx->key[0] & LAYER0_DOT3) != 0,
        };
        if (h->mip && (tx->lw[h->nl - 1] || tx->lh[h->nl - 1])) {
            return 0;                   /* GL needs the chain to 1 x 1 */
        }
        h->bits = 32;
        if (!h->mip && tex_rect565(tx, 0, 0, h->x1 | 1, 0, NULL)) {
            h->bits = 16;
            h->x0 &= ~1u;               /* rows of whole words */
            h->x1 |= 1;
        }
        at += sizeof(*h);
        for (l = 0; l < h->nl; l++) {
            int x0 = h->x0 >> l, y0 = h->y0 >> l;
            int x1 = h->x1 >> l, y1 = h->y1 >> l;
            int w = x1 - x0 + 1, hh = y1 - y0 + 1;
            size_t n = (size_t)w * hh * (h->bits / 8);

            if (at + n > cap) {
                return 0;
            }
            uint16_t *fp = ((HostTex *)tx)->fp[l];

            fp[0] = MIN(fp[0], x0);
            fp[1] = MIN(fp[1], y0);
            fp[2] = MAX(fp[2], x1);
            fp[3] = MAX(fp[3], y1);
            if (h->bits == 16) {
                tex_rect565(tx, x0, y0, x1, y1, (uint16_t *)(buf + at));
            } else {
                tex_rect(tx, l, x0, y0, w, hh, (uint32_t *)(buf + at));
            }
            at += n;
        }
    }
    p->size = at;
    return at;
}

#ifdef MBXR_GLES_DRAW
/* the drawing half: the mbxgpu helper and the bench tools */
#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdarg.h>

#define GLES_PROG_MAX   64
#define GLES_VTX_F      13      /* pos 4, colour 4, uv0 2, uv1 2, fog 1 */

typedef struct GlesProg {
    uint32_t w2[2];
    uint32_t flags;
    GLuint prog;
    GLint u_t0, u_t1, u_aref;
} GlesProg;

/* drawing side: one uploaded texture */
typedef struct GlesGlTex {
    GLuint id;                  /* 0: none */
    uint32_t w2, dot3;
    float xf[4];                /* uv' = uv * xf[0..1] + xf[2..3] */
    int w, hh, bits;            /* of its one level (0: none, or mipmapped) */
    size_t px;                  /* all of its texels */
    unsigned at;                /* the last scene that used it */
} GlesGlTex;

/* what a scene of one size is drawn into */
typedef struct GlesFrame {
    int W, H;                   /* 0: none */
    GLuint fbo, crb, drb, fbtex;
    bool fbtex_made;
    unsigned at;
} GlesFrame;

/*
 * The world clock draws three dials of two sizes for each picture.  With one
 * frame, and with textures that belong to a place in the scene, the driver
 * made new storage for each dial: 10 of 16 ms.  So the frames of a few sizes
 * stay (together GLES_FRAME_PX, which is two and a half screens of the nano),
 * and a texture is used again by whatever has its shape; one that no scene of
 * the last GLES_TEX_AGE needed goes, and before that the oldest while they
 * have more than GLES_TEX_PX together: a very large picture that is moved with
 * its edge in view has another shape each time.
 */
#define GLES_FRAMES     4
#define GLES_FRAME_PX   (256 * 1024)
#define GLES_TEX_AGE    8
#define GLES_TEX_PX     (2048 * 1024)

static struct {
    bool tried, ok;
    void *ctx;
    GLuint copy_prog;
    GlesFrame frame[GLES_FRAMES], *f;
    GlesProg prog[GLES_PROG_MAX];
    unsigned nprog, scene;
    GlesGlTex pool[GLES_TEX_MAX], *tex[GLES_TEX_MAX];
    float *vb;
    size_t vcap;
} gles;

/* shader source being generated */
typedef struct GlesStr {
    char s[8192];
    size_t n;
} GlesStr;

static void gles_cat(GlesStr *b, const char *fmt, ...)
{
    va_list ap;
    int k;

    va_start(ap, fmt);
    k = vsnprintf(b->s + b->n, sizeof(b->s) - b->n, fmt, ap);
    va_end(ap);
    if (k > 0) {
        b->n = MIN(b->n + k, sizeof(b->s) - 1);
    }
}

/* EAGLContext through the Objective-C runtime (this file is C) */
static bool gles_current(void)
{
    Class cls = objc_getClass("EAGLContext");
    id cur;

    if (!cls) {
        return false;
    }
    if (!gles.ctx) {
        id o = ((id (*)(Class, SEL))objc_msgSend)(cls,
                                                  sel_registerName("alloc"));

        o = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
            o, sel_registerName("initWithAPI:"), 2 /* ES 2 */);
        if (!o) {
            return false;
        }
        gles.ctx = o;
    }
    cur = ((id (*)(Class, SEL))objc_msgSend)(cls,
                                             sel_registerName("currentContext"));
    if (cur == (id)gles.ctx) {
        return true;
    }
    return ((BOOL (*)(Class, SEL, id))objc_msgSend)(
        cls, sel_registerName("setCurrentContext:"), (id)gles.ctx);
}

static GLuint gles_shader(GLenum kind, const char *src)
{
    GLuint s = glCreateShader(kind);
    GLint ok = 0;

    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];

        glGetShaderInfoLog(s, sizeof(log), NULL, log);
        fprintf(stderr, "[mbxgpu] shader: %s\n%s\n", log, src);
        glDeleteShader(s);
        return 0;
    }
    return s;
}

static GLuint gles_link(const char *vs, const char *fs)
{
    GLuint v = gles_shader(GL_VERTEX_SHADER, vs);
    GLuint f = gles_shader(GL_FRAGMENT_SHADER, fs);
    GLuint p;
    GLint ok = 0;

    if (!v || !f) {
        return 0;
    }
    p = glCreateProgram();
    glAttachShader(p, v);
    glAttachShader(p, f);
    glBindAttribLocation(p, 0, "a_pos");
    glBindAttribLocation(p, 1, "a_col");
    glBindAttribLocation(p, 2, "a_uv");
    glBindAttribLocation(p, 3, "a_fog");
    glLinkProgram(p);
    glDeleteShader(v);
    glDeleteShader(f);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        glDeleteProgram(p);
        return 0;
    }
    return p;
}

/* a combiner source (tc_src()) as GLSL: colour half vec3, alpha half float */
static const char *gles_src(unsigned code, int xsrc, bool alpha_half,
                            bool rep)
{
    static const char *const col[2][3] = {
        { "P.rgb", "C.rgb", "T.rgb" }, { "P.aaa", "C.aaa", "T.aaa" }
    };
    static const char *const alp[3] = { "P.a", "C.a", "T.a" };

    if (alpha_half) {
        return code == 3 ? (xsrc ? "1.0" : "0.0") : alp[code];
    }
    if (code == 0 && xsrc == 1) {
        return "vec3(0.0)";                     /* K */
    }
    if (code == 3) {
        return xsrc ? "vec3(1.0)" : "vec3(0.0)";
    }
    return col[rep][code];
}

/* tc_eval() of one half into `out` */
static void gles_eval(GlesStr *b, const char *out, bool alpha_half,
                      unsigned x1, bool cx1, unsigned y1, bool ay1, bool cy1,
                      unsigned x2, unsigned y2, bool ay2, bool cy2,
                      bool drop2, bool bias, unsigned scale)
{
    const char *one = alpha_half ? "1.0" : "vec3(1.0)";

    gles_cat(b, "  %s = (%s%s%s) * (%s%s%s);\n", out,
             cx1 ? one : "", cx1 ? " - " : "",
             gles_src(x1, 1, alpha_half, false),
             cy1 ? one : "", cy1 ? " - " : "",
             gles_src(y1, 0, alpha_half, ay1));
    if (!drop2) {
        gles_cat(b, "  %s += %s * (%s%s%s);\n", out,
                 gles_src(x2, 2, alpha_half, false),
                 cy2 ? one : "", cy2 ? " - " : "",
                 gles_src(y2, 0, alpha_half, ay2));
    }
    if (bias) {
        gles_cat(b, "  %s -= 0.5;\n", out);
    }
    if (scale == 1) {
        gles_cat(b, "  %s *= 2.0;\n", out);
    } else if (scale == 2) {
        gles_cat(b, "  %s *= 4.0;\n", out);
    } else if (scale == 3) {
        gles_cat(b, "  %s = %s - %s;\n", out, one, out);
    }
    gles_cat(b, "  %s = clamp(%s, 0.0, 1.0);\n", out, out);
}

/* combine_w() of one unit: C <- combine of T with P */
static void gles_combine(GlesStr *b, uint32_t w2, bool dot3)
{
    uint32_t h = w2 >> 16, a = w2 & 0x7fff;
    unsigned cscale = (h & 1) << 1 | ((w2 >> 15) & 1);

    gles_cat(b, "%s", "  {\n  vec3 oc; float oa;\n");
    if (dot3) {
        gles_cat(b, "  oc = vec3(clamp(4.0 * dot(%s - 0.5, %s - 0.5), "
                 "0.0, 1.0));\n",
                 gles_src((h >> 14) & 3, 1, false, false),
                 gles_src((h >> 11) & 3, 0, false, false));
    } else {
        gles_eval(b, "oc", false, (h >> 14) & 3, h & 0x20, (h >> 11) & 3,
                  h & 0x2000, h & 0x10, (h >> 9) & 3, (h >> 6) & 3,
                  h & 0x100, h & 0x04, h & 0x08, h & 0x02, cscale);
    }
    if (dot3 && ((h >> 6) & 3) == 1) {
        gles_cat(b, "%s", "  oa = oc.r;\n");
    } else {
        gles_eval(b, "oa", true, (a >> 13) & 3, a & 0x40, (a >> 11) & 3,
                  true, a & 0x20, (a >> 9) & 3, (a >> 7) & 3, true,
                  a & 0x08, a & 0x10, a & 0x04, a & 3);
    }
    gles_cat(b, "%s", "  C = vec4(oc, oa);\n  }\n");
}

/* program flags */
#define GF_TEX0         (1u << 0)
#define GF_TEX1         (1u << 1)
#define GF_DOT3_0       (1u << 2)
#define GF_DOT3_1       (1u << 3)
#define GF_FOG          (1u << 4)
#define GF_ACMP(c)      ((c) << 5)      /* 3 bits */
#define GF_DEPTH_ONLY   (1u << 8)

static const char gles_vs[] =
    "attribute highp vec4 a_pos;\n"
    "attribute mediump vec4 a_col;\n"
    "attribute highp vec4 a_uv;\n"
    "attribute mediump float a_fog;\n"
    "uniform highp vec4 u_t0, u_t1;\n"
    "varying highp vec2 v_uv0, v_uv1;\n"
    "varying mediump vec4 v_col;\n"
    "varying mediump float v_fog;\n"
    "void main() {\n"
    "  gl_Position = a_pos;\n"
    "  v_col = a_col;\n"
    "  v_uv0 = a_uv.xy * u_t0.xy + u_t0.zw;\n"
    "  v_uv1 = a_uv.zw * u_t1.xy + u_t1.zw;\n"
    "  v_fog = a_fog;\n"
    "}\n";

static GlesProg *gles_prog(uint32_t w2_0, uint32_t w2_1, uint32_t flags)
{
    static const char *const cmp[8] = {
        "false", "a8 < u_aref", "a8 == u_aref", "a8 <= u_aref",
        "a8 > u_aref", "a8 != u_aref", "a8 >= u_aref", "true"
    };
    unsigned i, acmp = (flags >> 5) & 7;
    GlesProg *p;
    GlesStr *b;

    if (!(flags & GF_TEX0)) {
        w2_0 = 0;
    }
    if (!(flags & GF_TEX1)) {
        w2_1 = 0;
    }
    for (i = 0; i < gles.nprog; i++) {
        p = &gles.prog[i];
        if (p->w2[0] == w2_0 && p->w2[1] == w2_1 && p->flags == flags) {
            return p;
        }
    }
    if (gles.nprog == GLES_PROG_MAX) {
        return NULL;
    }
    b = g_new0(GlesStr, 1);
    gles_cat(b, "%s", "precision mediump float;\n"
             "varying highp vec2 v_uv0, v_uv1;\n"
             "varying vec4 v_col;\n"
             "varying float v_fog;\n"
             "uniform sampler2D s0, s1;\n"
             "uniform float u_aref;\n"
             "void main() {\n");
    if (flags & GF_DEPTH_ONLY) {
        gles_cat(b, "%s", "  gl_FragColor = vec4(0.0);\n}\n");
    } else {
        gles_cat(b, "%s", "  vec4 P = v_col, C = v_col, T;\n");
        if (flags & GF_TEX0) {
            gles_cat(b, "%s", "  T = texture2D(s0, v_uv0);\n");
            gles_combine(b, w2_0, flags & GF_DOT3_0);
        }
        if (flags & GF_TEX1) {
            gles_cat(b, "%s", "  T = texture2D(s1, v_uv1);\n");
            gles_combine(b, w2_1, flags & GF_DOT3_1);
        }
        if (flags & GF_FOG) {
            gles_cat(b, "%s", "  C.rgb *= clamp(v_fog, 0.0, 1.0);\n");
        }
        gles_cat(b, "%s", "  C = clamp(C, 0.0, 1.0);\n");
        if (acmp != 7) {
            gles_cat(b, "  float a8 = floor(C.a * 255.0 + 0.5);\n"
                     "  if (!(%s)) discard;\n", cmp[acmp]);
        }
        gles_cat(b, "%s", "  gl_FragColor = C;\n}\n");
    }
    p = &gles.prog[gles.nprog];
    p->prog = gles_link(gles_vs, b->s);
    g_free(b);
    if (!p->prog) {
        return NULL;
    }
    glUseProgram(p->prog);
    glUniform1i(glGetUniformLocation(p->prog, "s0"), 0);
    glUniform1i(glGetUniformLocation(p->prog, "s1"), 1);
    p->u_t0 = glGetUniformLocation(p->prog, "u_t0");
    p->u_t1 = glGetUniformLocation(p->prog, "u_t1");
    p->u_aref = glGetUniformLocation(p->prog, "u_aref");
    p->w2[0] = w2_0;
    p->w2[1] = w2_1;
    p->flags = flags;
    gles.nprog++;
    return p;
}

static bool gles_init(void)
{
    if (gles.tried) {
        return gles.ok;
    }
    gles.tried = true;
    if (!gles_current()) {
        fprintf(stderr, "[mbxgpu] no OpenGL ES 2 context\n");
        return false;
    }
    gles.copy_prog = gles_link(
        "attribute highp vec4 a_pos;\n"
        "varying highp vec2 v;\n"
        "void main() { gl_Position = a_pos; v = a_pos.xy * 0.5 + 0.5; }\n",
        "precision mediump float;\n"
        "varying highp vec2 v;\n"
        "uniform sampler2D s0;\n"
        "void main() { gl_FragColor = texture2D(s0, v); }\n");
    gles.ok = gles.copy_prog != 0 && glGetError() == GL_NO_ERROR;
    return gles.ok;
}

static void gles_drop(GlesFrame *f)
{
    if (f->W) {
        glDeleteFramebuffers(1, &f->fbo);
        glDeleteRenderbuffers(1, &f->crb);
        glDeleteRenderbuffers(1, &f->drb);
        glDeleteTextures(1, &f->fbtex);
    }
    memset(f, 0, sizeof(*f));
}

static bool gles_target(int W, int H)
{
    GlesFrame *f, *old;
    size_t px;
    unsigned i;

    for (;;) {
        for (px = i = 0, f = old = NULL; i < GLES_FRAMES; i++) {
            GlesFrame *g = &gles.frame[i];

            if (g->W == W && g->H == H) {
                g->at = gles.scene;
                gles.f = g;
                glBindFramebuffer(GL_FRAMEBUFFER, g->fbo);
                return true;
            }
            px += (size_t)g->W * g->H;
            if (!g->W) {
                f = g;
            } else if (!old || (int)(g->at - old->at) < 0) {
                old = g;
            }
        }
        if (f && (!old || px + (size_t)W * H <= GLES_FRAME_PX)) {
            break;
        }
        gles_drop(old);
    }
    glGenFramebuffers(1, &f->fbo);
    glGenRenderbuffers(1, &f->crb);
    glGenRenderbuffers(1, &f->drb);
    glGenTextures(1, &f->fbtex);
    f->W = W;
    f->H = H;
    f->at = gles.scene;
    gles.f = f;
    glBindFramebuffer(GL_FRAMEBUFFER, f->fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, f->crb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8_OES, W, H);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                              GL_RENDERBUFFER, f->crb);
    glBindRenderbuffer(GL_RENDERBUFFER, f->drb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24_OES, W, H);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                              GL_RENDERBUFFER, f->drb);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        gles_drop(f);
        return false;
    }
    return true;
}

/*
 * Upload texture packet h (texels follow it) into a GL texture, *out; the
 * bytes it took.
 *
 * While pictures slide over the screen, the rectangle has another size in
 * each frame.  A new GL texture each time took most of the frame: 20 of 25 ms
 * for two photos (storage and its pages in the driver).  So the GL texture is
 * as large as the nano's, and the rectangle goes to its place there; from a
 * very large one, as large as needed so far.
 */
#ifndef GLES_KEEP_MAX
#define GLES_KEEP_MAX   (512u * 1024)
#endif

/* a texture that this scene has not used yet: one of this shape (bits 0: any
 * will do; big: or a larger one), else a free one, else the oldest */
static GlesGlTex *gles_tex_get(int w, int hh, int bits, bool big)
{
    GlesGlTex *g = NULL;
    unsigned i;

    for (i = 0; i < GLES_TEX_MAX; i++) {
        GlesGlTex *t = &gles.pool[i];

        if (t->id && t->at == gles.scene) {
            continue;
        }
        if (bits && t->bits == bits && t->w && (big ?
            t->w > w && t->hh > hh : t->w == w && t->hh == hh)) {
            return t;
        }
        if (!g || (g->id && (!t->id || (int)(t->at - g->at) < 0))) {
            g = t;
        }
    }
    return big ? NULL : g;
}

/* after a scene's textures have come: those that are not to stay go */
static void gles_tex_trim(void)
{
    GlesGlTex *t, *old;
    size_t px;

    do {
        px = 0;
        old = NULL;
        for (t = gles.pool; t < gles.pool + GLES_TEX_MAX; t++) {
            px += t->id ? t->px : 0;
            if (t->id && t->at != gles.scene &&     /* mipmapped: first */
                (!old || !t->w || (old->w && (int)(t->at - old->at) < 0))) {
                old = t;
            }
        }
        if (old && old->w && px <= GLES_TEX_PX &&
            gles.scene - old->at <= GLES_TEX_AGE) {
            old = NULL;
        }
        if (old) {
            glDeleteTextures(1, &old->id);
            memset(old, 0, sizeof(*old));
        }
    } while (old);
}

static size_t gles_upload(const GlesTexHdr *h, GlesGlTex **out)
{
    const uint8_t *px = (const uint8_t *)(h + 1);
    GLenum mag = h->linear ? GL_LINEAR : GL_NEAREST, min = mag;
    GLenum fmt = h->bits == 16 ? GL_RGB : GL_RGBA;
    GLenum type = h->bits == 16 ? GL_UNSIGNED_SHORT_5_6_5 : GL_UNSIGNED_BYTE;
    int rw = h->x1 - h->x0 + 1, rh = h->y1 - h->y0 + 1;
    int x0 = h->x0, y0 = h->y0, w = h->w, hh = h->h;
    GlesGlTex *g = NULL;
    bool same;
    unsigned l;

    if (h->mip) {
        min = h->mip_linear ?
              (h->linear ? GL_LINEAR_MIPMAP_LINEAR : GL_NEAREST_MIPMAP_LINEAR) :
              (h->linear ? GL_LINEAR_MIPMAP_NEAREST : GL_NEAREST_MIPMAP_NEAREST);
    }
    if (!h->full && (uint64_t)w * hh > GLES_KEEP_MAX) {
        /* up to the edge: GL_CLAMP_TO_EDGE needs it to be this one's */
        w = h->x1 == w - 1 ? rw : MIN(ROUND_UP(rw + 1, 64), w);
        hh = h->y1 == hh - 1 ? rh : MIN(ROUND_UP(rh + 1, 64), hh);
        if (h->x1 != h->w - 1 && h->y1 != h->h - 1 &&
            (g = gles_tex_get(rw, rh, h->bits, true))) {
            w = g->w;
            hh = g->hh;
        }
        x0 = y0 = 0;
    }
    if (!g) {
        g = gles_tex_get(w, hh, h->nl == 1 ? h->bits : 0, false);
    }
    g->at = gles.scene;
    same = h->nl == 1 && g->w == w && g->hh == hh && g->bits == h->bits;
    if (!same) {
        /* a new object for a new shape: iOS 5's driver samples black or old
         * texels from one that had another size or mip levels before */
        if (g->id) {
            glDeleteTextures(1, &g->id);
        }
        glGenTextures(1, &g->id);
        g->w = h->nl == 1 ? w : 0;
        g->hh = hh;
        g->bits = h->bits;
        g->px = (size_t)w * hh * (h->nl == 1 ? 3 : 4) / 3;
    }
    glBindTexture(GL_TEXTURE_2D, g->id);
    if (h->nl == 1) {
        if (!same) {
            glTexImage2D(GL_TEXTURE_2D, 0, fmt, w, hh, 0, fmt, type,
                         rw == w && rh == hh ? px : NULL);
        }
        if (same || rw != w || rh != hh) {
            glTexSubImage2D(GL_TEXTURE_2D, 0, x0, y0, rw, rh, fmt, type, px);
        }
        px += (size_t)rw * rh * (h->bits / 8);
    } else {
        for (l = 0; l < h->nl; l++) {
            int lw = (h->x1 >> l) - (h->x0 >> l) + 1;
            int lh = (h->y1 >> l) - (h->y0 >> l) + 1;

            glTexImage2D(GL_TEXTURE_2D, l, GL_RGBA, lw, lh, 0, GL_RGBA,
                         GL_UNSIGNED_BYTE, px);
            px += (size_t)lw * lh * 4;
        }
    }
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, mag);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, min);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S,
                    h->full && !h->clamp_s ? GL_REPEAT : GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T,
                    h->full && !h->clamp_t ? GL_REPEAT : GL_CLAMP_TO_EDGE);
    g->w2 = h->w2;
    g->dot3 = h->dot3;
    g->xf[0] = (float)h->w / w;
    g->xf[1] = (float)h->h / hh;
    g->xf[2] = (float)(x0 - (int)h->x0) / w;
    g->xf[3] = (float)(y0 - (int)h->y0) / hh;
    *out = g;
    return px - (const uint8_t *)h;
}

/* draw state of one batch */
typedef struct GlesState {
    GlesProg *p;
    GlesGlTex *t0, *t1;
    unsigned sf, df, zcmp;
    bool zwrite, cmask[4];
    float aref;
} GlesState;

static void gles_flush(const GlesState *s, const float *vb, unsigned nv)
{
    static const GLenum bf[2][8] = {
        { GL_ZERO, GL_ONE, GL_DST_COLOR, GL_ONE_MINUS_DST_COLOR, GL_SRC_ALPHA,
          GL_ONE_MINUS_SRC_ALPHA, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA },
        { GL_ZERO, GL_ONE, GL_SRC_COLOR, GL_ONE_MINUS_SRC_COLOR, GL_SRC_ALPHA,
          GL_ONE_MINUS_SRC_ALPHA, GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA },
    };
    static const float id_xf[4] = { 1, 1, 0, 0 };

    if (!nv) {
        return;
    }
    glUseProgram(s->p->prog);
    glUniform4fv(s->p->u_t0, 1, s->t0 ? s->t0->xf : id_xf);
    glUniform4fv(s->p->u_t1, 1, s->t1 ? s->t1->xf : id_xf);
    glUniform1f(s->p->u_aref, s->aref);
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, s->t1 ? s->t1->id : 0);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, s->t0 ? s->t0->id : 0);
    if (s->sf == 1 && s->df == 0) {
        glDisable(GL_BLEND);
    } else {
        glEnable(GL_BLEND);
        glBlendFunc(bf[0][s->sf], bf[1][s->df]);
    }
    glDepthFunc(GL_NEVER + s->zcmp);
    glDepthMask(s->zwrite);
    glColorMask(s->cmask[0], s->cmask[1], s->cmask[2], s->cmask[3]);
    glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, GLES_VTX_F * 4, vb);
    glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, GLES_VTX_F * 4, vb + 4);
    glVertexAttribPointer(2, 4, GL_FLOAT, GL_FALSE, GLES_VTX_F * 4, vb + 8);
    glVertexAttribPointer(3, 1, GL_FLOAT, GL_FALSE, GLES_VTX_F * 4, vb + 12);
    glDrawArrays(GL_TRIANGLES, 0, nv);
    if (getenv("MBXG_DEBUG")) {
        fprintf(stderr, "[mbxgpu] batch %u vertices: flags %x sf %u df %u zcmp %u "
                "zwrite %d cmask %d%d%d%d; v0 %g %g %g %g col %g %g %g %g, "
                "err %x\n", nv, s->p->flags, s->sf, s->df, s->zcmp, s->zwrite,
                s->cmask[0], s->cmask[1], s->cmask[2], s->cmask[3], vb[0],
                vb[1], vb[2], vb[3], vb[4], vb[5], vb[6], vb[7], glGetError());
    }
}

/* draw scene packet pkt (gles_pack()) and read the frame into out */
static bool gles_draw(const uint8_t *pkt, uint32_t *out)
{
    const GlesPkt *p = (const GlesPkt *)pkt;
    int W = p->W, H = p->H;
    size_t at = sizeof(*p);
    const uint32_t *fb = NULL;
    const MbxTri *tris;
    const int32_t *ix;
    unsigned i, k, ntri = p->ntri, nv = 0, bstart = 0;
    GlesState cur = { 0 }, st;

    gles.scene++;
    if (p->magic != GLES_MAGIC || p->ntex > GLES_TEX_MAX || !gles_init() ||
        !gles_current() || !gles_target(W, H)) {
        return false;
    }
    if (!p->uniform) {
        fb = (const uint32_t *)(pkt + at);
        at += (size_t)W * H * 4;
    }
    tris = (const MbxTri *)(pkt + at);
    at += ntri * sizeof(MbxTri);
    ix = (const int32_t *)(pkt + at);
    at += ntri * 8;
    for (i = 0; i < p->ntex; i++) {
        at += gles_upload((const GlesTexHdr *)(pkt + at), &gles.tex[i]);
    }
    gles_tex_trim();
    if (ntri * 3 * GLES_VTX_F > gles.vcap) {
        g_free(gles.vb);
        gles.vcap = ntri * 3 * GLES_VTX_F;
        gles.vb = g_new(float, gles.vcap);
    }
    /* the starting frame */
    glViewport(0, 0, W, H);
    glDisable(GL_CULL_FACE);
    glDisable(GL_DITHER);
    glDisable(GL_SCISSOR_TEST);
    glColorMask(1, 1, 1, 1);
    glDepthMask(1);
    glClearDepthf(1);
    if (!fb) {
        uint32_t c = p->bg;

        glClearColor((c & 0xff) / 255.f, ((c >> 8) & 0xff) / 255.f,
                     ((c >> 16) & 0xff) / 255.f, (c >> 24) / 255.f);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    } else {
        static const float quad[8] = { -1, -1, 1, -1, -1, 1, 1, 1 };

        glClear(GL_DEPTH_BUFFER_BIT);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, gles.f->fbtex);
        if (gles.f->fbtex_made) {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, W, H, GL_RGBA,
                            GL_UNSIGNED_BYTE, fb);
        } else {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, W, H, 0, GL_RGBA,
                         GL_UNSIGNED_BYTE, fb);
            gles.f->fbtex_made = true;
        }
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glUseProgram(gles.copy_prog);
        glUniform1i(glGetUniformLocation(gles.copy_prog, "s0"), 0);
        glDisable(GL_BLEND);
        glDisable(GL_DEPTH_TEST);
        glDisableVertexAttribArray(1);
        glDisableVertexAttribArray(2);
        glDisableVertexAttribArray(3);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, quad);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glEnable(GL_DEPTH_TEST);
    for (k = 0; k < 4; k++) {
        glEnableVertexAttribArray(k);
    }
    /* vertices and batches */
    for (i = 0; i < ntri; i++) {
        const MbxTri *t = &tris[i];
        GlesGlTex *a = ix[2 * i] >= 0 ? gles.tex[ix[2 * i]] : NULL;
        GlesGlTex *b = ix[2 * i + 1] >= 0 ? gles.tex[ix[2 * i + 1]] : NULL;
        uint32_t flags = 0, keep = t->keep;
        unsigned acmp = t->no_depth_test ? 7 : ATEST_CMP(t->atest);
        float *o;

        memset(&st, 0, sizeof(st));
        st.zcmp = t->no_depth_test ? 7 : ISP_ZCMP(t->isp);
        st.zwrite = t->no_depth_test || !(t->isp & ISP_NO_ZWRITE);
        if (t->depth_only) {
            if (!st.zwrite) {
                continue;
            }
            a = b = NULL;
            flags = GF_DEPTH_ONLY;
            st.sf = 1;
            st.df = 0;
        } else {
            st.sf = ISP_SRC(t->isp);
            st.df = ISP_DST(t->isp);
            /* GL channels are B, G, R, A: byte k of the ARGB8888 word */
            for (k = 0; k < 4; k++) {
                st.cmask[k] = !((keep >> (8 * k)) & 0xff);
            }
            st.aref = ATEST_REF(t->atest);
            flags = GF_ACMP(acmp) | (t->fog ? GF_FOG : 0);
            if (a) {
                flags |= GF_TEX0 | (a->dot3 ? GF_DOT3_0 : 0);
            }
            if (b) {
                flags |= GF_TEX1 | (b->dot3 ? GF_DOT3_1 : 0);
            }
            st.t0 = a;
            st.t1 = b;
        }
        st.p = gles_prog(a ? a->w2 : 0, b ? b->w2 : 0, flags);
        if (!st.p) {
            return false;
        }
        if (nv && memcmp(&st, &cur, sizeof(st))) {
            gles_flush(&cur, gles.vb + (size_t)bstart * GLES_VTX_F,
                       nv - bstart);
            bstart = nv;
        }
        cur = st;
        for (k = 0; k < 3; k++) {
            const MbxVtx *v = &t->v[k];
            float w = 1.f / v->iw;
            const float *c = t->flat ? t->fc : v->c;
            float cw = t->flat ? 1.f : w;

            o = gles.vb + (size_t)nv++ * GLES_VTX_F;
            /* y down, row 0 at GL's bottom: drawn upside down */
            o[0] = (v->x * (2.f / W) - 1.f) * w;
            o[1] = (v->y * (2.f / H) - 1.f) * w;
            /* depth 0 / 1 exactly on GL's near / far plane: rounding
             * clips part of the triangle away, so squeeze depth inwards
             * (linear and monotonic: the depth order is kept) */
            o[2] = (v->z * 2.f - 1.f) * (1.f - 1.f / 1024) * w;
            o[3] = w;
            o[4] = c[2] * cw;           /* B */
            o[5] = c[1] * cw;           /* G */
            o[6] = c[0] * cw;           /* R */
            o[7] = c[3] * cw;
            o[8] = v->u * w;
            o[9] = v->v * w;
            o[10] = v->u1 * w;
            o[11] = v->v1 * w;
            o[12] = v->f * w;
        }
    }
    gles_flush(&cur, gles.vb + (size_t)bstart * GLES_VTX_F, nv - bstart);
    if (glGetError() != GL_NO_ERROR) {
        return false;
    }
    glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, out);
    return glGetError() == GL_NO_ERROR;
}

#ifdef MBXR_GLES_INPROC
static bool gles_wanted(void)
{
    static int want = -1;

    if (want < 0) {
        const char *e = getenv("NANO7_MBXR_GPU");
        want = !e || e[0] != '0';
    }
    return want;
}

static bool gles_run_inproc(const MbxTri *tris, unsigned ntri,
                            const HostTex *const *tx0,
                            const HostTex *const *tx1, const uint32_t *fb_in,
                            uint32_t *fb_out, int W, int H)
{
    static uint8_t *buf;
    const size_t cap = 16u << 20;

    if (!buf) {
        buf = g_new(uint8_t, cap);
    }
    if (!gles_pack(tris, ntri, tx0, tx1, fb_in, W, H, buf, cap)) {
        return false;
    }
    return gles_draw(buf, fb_out);
}
#endif

/* both halves in this process (the bench tools) */
static bool gles_frame(MbxR *r, const MbxTri *tris, unsigned ntri,
                       const HostTex *const *tx0, const HostTex *const *tx1,
                       int W, int H)
{
    static uint8_t *buf;
    static uint32_t *out;
    const size_t cap = 48u << 20;

    if (!buf) {
        buf = g_new(uint8_t, cap);
        out = g_new(uint32_t, 1024 * 1024);
    }
    if (!gles_pack(tris, ntri, tx0, tx1,
                   gles_covered(tris, ntri, W, H) ? NULL : r->fb, W, H, buf,
                   cap) ||
        !gles_draw(buf, out)) {
        return false;
    }
    memcpy(r->fb, out, (size_t)W * H * 4);
    return true;
}

#else /* the emulator: the mbxgpu helper draws */
#include <spawn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <mach-o/dyld.h>

extern char **environ;

/* The machine stands still while it waits for the helper.  A scene takes
 * 10-60 ms, the start 0.2 s of CPU. */
#define GLES_SCENE_MS   3000
#define GLES_READY_MS   8000
#define GLES_TRIES      3       /* helpers per run */

static struct {
    int state;                  /* 0 not started, 2 starting, 1 running, -1 off */
    int fd;                     /* socket to the helper */
    pid_t pid;
    uint8_t *shm;
    unsigned logs, fails;
} gler;

static bool gles_io(bool wr, uint8_t *c, int ms)
{
    int64_t end = g_get_monotonic_time() + ms * 1000LL;

    for (;;) {
        ssize_t k;

        if (!wr) {
            struct pollfd p = { .fd = gler.fd, .events = POLLIN };
            int64_t left = (end - g_get_monotonic_time()) / 1000;
            int n = poll(&p, 1, MAX(left, 0));

            if (!n) {
                return false;
            }
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return false;
            }
        }
        k = wr ? write(gler.fd, c, 1) : read(gler.fd, c, 1);
        if (k == 1) {
            return true;
        }
        if (k < 0 && errno == EINTR) {
            continue;
        }
        return false;
    }
}

static void gles_stop(const char *why)
{
    int st;

    fprintf(stderr, "[nano7-mbxr] GPU helper: %s; rasterizing on the CPU\n",
            why);
    gler.state = -1;
    if (gler.fd >= 0) {
        close(gler.fd);
        gler.fd = -1;
    }
    if (gler.shm) {
        munmap(gler.shm, GLES_SHM_SIZE);
        gler.shm = NULL;
    }
    if (gler.pid > 0) {
        kill(gler.pid, SIGKILL);
        waitpid(gler.pid, &st, WNOHANG);
        gler.pid = 0;
    }
}

static void gles_exit(void)
{
    if (gler.pid > 0) {
        kill(gler.pid, SIGKILL);
    }
}

/* it hangs or has crashed: this scene is for the CPU, the next one gets a
 * new helper, unless that happened before */
static void gles_lost(const char *why)
{
    gles_stop(why);
    if (++gler.fails < GLES_TRIES) {
        gler.state = 0;
        gles_prestart();
    }
}

/* start mbxgpu (next to this executable, or NANO7_MBXR_GPU_HELPER); it
 * makes its GL context while the emulator runs on: gles_ready() waits */
static bool gles_start(void)
{
    char exe[1024], path[1100], name[32];
    uint32_t sz = sizeof(exe);
    const char *helper = getenv("NANO7_MBXR_GPU_HELPER");
    posix_spawn_file_actions_t fa;
    int sv[2], fd, one = 1;
    char *argv[3];

    gler.state = -1;
    gler.fd = -1;
    if (!helper) {
        char *slash;

        if (_NSGetExecutablePath(exe, &sz) || !(slash = strrchr(exe, '/'))) {
            return false;
        }
        *slash = 0;
        snprintf(path, sizeof(path), "%s/mbxgpu", exe);
        helper = path;
    }
    /* The name goes at once and the helper gets the descriptor: the memory of
     * an object that still has its name stays in use after both processes
     * have ended, until the next boot. */
    snprintf(name, sizeof(name), "/mbxg.%d", (int)getpid());
    shm_unlink(name);
    fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) {
        gles_stop("no shared memory");
        return false;
    }
    if (ftruncate(fd, GLES_SHM_SIZE) ||
        (gler.shm = mmap(NULL, GLES_SHM_SIZE, PROT_READ | PROT_WRITE,
                         MAP_SHARED, fd, 0)) == MAP_FAILED) {
        close(fd);
        shm_unlink(name);
        gler.shm = NULL;
        gles_stop("no shared memory");
        return false;
    }
    shm_unlink(name);
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) {
        close(fd);
        gles_stop("no socket");
        return false;
    }
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    fcntl(sv[0], F_SETFD, FD_CLOEXEC);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
    posix_spawn_file_actions_adddup2(&fa, fd, 4);
    argv[0] = (char *)helper;
    argv[1] = (char *)"4";
    argv[2] = NULL;
    if (posix_spawn(&gler.pid, helper, &fa, NULL, argv, environ)) {
        posix_spawn_file_actions_destroy(&fa);
        close(sv[0]);
        close(sv[1]);
        close(fd);
        gles_stop("cannot start mbxgpu");
        return false;
    }
    posix_spawn_file_actions_destroy(&fa);
    close(sv[1]);
    close(fd);
    gler.fd = sv[0];
    gler.state = 2;
    if (!gler.fails) {
        atexit(gles_exit);
    }
    return true;
}

static bool gles_ready(void)
{
    uint8_t c = 0;

    /* a 0 byte ends the helper's low priority; it says 1 when it has its GL
     * context */
    if (!gles_io(true, &c, 0) || !gles_io(false, &c, GLES_READY_MS) || c != 1) {
        gles_lost("mbxgpu did not start");
        return false;
    }
    gler.state = 1;
    fprintf(stderr, "[nano7-mbxr] GPU helper %d: drawing scenes on the GPU\n",
            (int)gler.pid);
    return true;
}

static bool gles_wanted(void)
{
    static int on = -1;

    if (on < 0) {
        /* draw with the touch 4's GPU (gles_run()); NANO7_MBXR_GPU=0: on
         * the CPU, bit for bit as before */
        on = !getenv("NANO7_MBXR_GPU") || atoi(getenv("NANO7_MBXR_GPU")) > 0;
    }
    return on && gler.state >= 0;
}

/* at reset and resume: start the helper before the first scene needs it */
/* The helper takes ~0.2 s of CPU to get ready.  Start it a while after the
 * emulator, which has its first picture to show before; a scene that comes
 * earlier starts it at once (gles_run()). */
#define GLES_START_MS   1500

static void gles_late_start(void *opaque)
{
    if (!gler.state) {
        gles_start();
    }
}

static void gles_prestart(void)
{
    static QEMUTimer *late;

    if (gles_wanted() && !gler.state) {
        if (!late) {
            late = timer_new_ms(QEMU_CLOCK_REALTIME, gles_late_start, NULL);
        }
        if (!timer_pending(late)) {
            timer_mod(late, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
                      GLES_START_MS);
        }
    }
}

/* NANO7_MBXR_GPUCHECK=1: draw every scene on the CPU as well (r->fb: the
 * starting frame) and log how far the GPU's frame is from that */
static void gles_check(MbxR *r, const HostTex *const *tx0,
                       const HostTex *const *tx1, int W, int H)
{
    const uint32_t *gpu = (const uint32_t *)(gler.shm + GLES_SHM_OUT);
    size_t n = (size_t)W * H, i, over4 = 0, over16 = 0;
    unsigned k, worst = 0;

    zb_clear(r, W, H);
    for (i = 0; i < r->ntri; i++) {
        raster(r, &r->tri[i], tx0[i], tx1[i], W, H);
    }
    for (i = 0; i < n; i++) {
        unsigned m = 0;

        for (k = 0; k < 32; k += 8) {
            m = MAX(m, (unsigned)abs((int)((gpu[i] >> k) & 0xff) -
                                     (int)((r->fb[i] >> k) & 0xff)));
        }
        worst = MAX(worst, m);
        over4 += m > 4;
        over16 += m > 16;
    }
    fprintf(stderr, "[nano7-mbxr] GPU check: frame %" PRIu64 ", %u triangles, "
            "largest difference %u, pixels off by more than 4: %zu, 16: %zu\n",
            r->frames, r->ntri, worst, over4, over16);
}

/* draw the scene through the helper, over the frame fb (NULL: what it holds
 * does not matter); the frame is then at GLES_SHM_OUT.  false: not drawn */
static bool gles_run(const MbxTri *tris, unsigned ntri,
                     const HostTex *const *tx0, const HostTex *const *tx1,
                     const uint32_t *fb, int W, int H)
{
    uint8_t c = 1;
    int64_t t0, t1, t2;

    if (gler.state < 0 || (!gler.state && !gles_start()) ||
        (gler.state == 2 && !gles_ready())) {
        return false;
    }
    t0 = g_get_monotonic_time();
    if (!gles_pack(tris, ntri, tx0, tx1, fb, W, H,
                   gler.shm + GLES_SHM_IN, GLES_SHM_SIZE - GLES_SHM_IN)) {
        return false;
    }
    t1 = g_get_monotonic_time();
    if (!gles_io(true, &c, 0) || !gles_io(false, &c, GLES_SCENE_MS)) {
        gles_lost("no answer from mbxgpu");
        return false;
    }
    t2 = g_get_monotonic_time();
    if (c != 1) {
        return false;
    }
    if (gler.logs++ < 8) {
        fprintf(stderr, "[nano7-mbxr] GPU scene: pack %" PRId64 " us, helper "
                "%" PRId64 " us\n", t1 - t0, t2 - t1);
    }
    return true;
}
#endif /* MBXR_GLES_DRAW */
#endif /* touch 4 */

/* the host copy of scene texture idx, loaded once; an identical earlier
 * layer of the scene is reused */
static HostTex *host_tex(MbxR *r, const uint32_t *core, HostTex *ht, int idx)
{
    uint32_t j;

    if (idx < 0) {
        return NULL;
    }
    for (j = 0; j < (uint32_t)idx; j++) {
        if ((ht[j].texel || ht[j].lazy) &&
            !memcmp(ht[j].key, r->texs[idx].w, 12)) {
            break;
        }
    }
    if (j == (uint32_t)idx && !ht[j].texel && !ht[j].lazy) {
        unsigned l;

        for (l = 0; l < MIP_MAX; l++) {
            ht[j].fp[l][0] = ht[j].fp[l][1] = 0xffff;
            ht[j].fp[l][2] = ht[j].fp[l][3] = 0;
        }
        if (!load_tex(r, core, &r->texs[j], &ht[j])) {
            warn_once(r, 6, "texture at GPU VA 0x%08x unreadable",
                      (r->texs[j].w[1] & 0x3ffffu) << 7);
        }
    }
    return ht[j].texel || ht[j].lazy ? &ht[j] : NULL;
}

/*
 * Frame cache (Session C-12-04): while an app launches, the GPU redraws the
 * same frame several times (two dumped scenes: same triangles, same output;
 * the big texture changed only in rows the frame never samples), ~0.5 s
 * each on the touch 4.  A render whose inputs match the last one reuses its
 * output.  The inputs are everything raster() reads: the triangles, the
 * texture layer words (but not the texture's address: the guest moves an
 * unchanged surface around) and which textures loaded, the texels actually read
 * (each texture level's bounding box of them, compared texel by texel) and,
 * only if some pixel was read before being written or never written, the
 * starting frame.  The depth buffer starts at 1.0 every render.  Off with
 * NANO7_MBXR_NOCACHE=1 and while any debug output is on.
 */
#define CACHE_SNAP_MAX  (1u << 20)      /* texels kept for the comparison */

typedef struct MbxCacheFp {
    int16_t tex;
    uint8_t l;
    uint16_t x0, y0, x1, y1;
} MbxCacheFp;

static struct {
    bool valid;
    int W, H;
    uint32_t ntri, ntex;
    MbxTri *tri;
    MbxTex *texs;
    int32_t *ix;
    bool fb_dep;
    uint32_t *fb_in, *fb_out;
    MbxCacheFp *fp;
    uint32_t nfp;
    uint32_t *snap;
    uint64_t frags, hits, misses;
} mc;

/* resolved texture slots of every triangle (-1: none or unreadable) */
static void cache_ix(MbxR *r, const uint32_t *core, HostTex *ht, int32_t *ix)
{
    uint32_t i;

    for (i = 0; i < r->ntri; i++) {
        HostTex *t0 = host_tex(r, core, ht, r->tri[i].tex);
        HostTex *t1 = host_tex(r, core, ht, r->tri[i].tex1);

        ix[2 * i] = t0 ? (int32_t)(t0 - ht) : -1;
        ix[2 * i + 1] = t1 ? (int32_t)(t1 - ht) : -1;
    }
}

/* 0 = hit, else which input differs (for the miss log) */
static int cache_miss_why(MbxR *r, const uint32_t *core, HostTex *ht, int W,
                          int H)
{
    g_autofree int32_t *ix = NULL;
    uint32_t i, k = 0;

    if (!mc.valid) {
        return 1;
    }
    if (mc.W != W || mc.H != H || mc.ntri != r->ntri || mc.ntex != r->ntex) {
        return 2;
    }
    if (memcmp(mc.tri, r->tri, r->ntri * sizeof(MbxTri))) {
        return 3;
    }
    /* where a texture lives (word 1 bits 17:0) does not matter: its texels
     * are compared below, and nothing else in raster() uses the address */
    for (i = 0; i < r->ntex; i++) {
        if (mc.texs[i].w[0] != r->texs[i].w[0] ||
            mc.texs[i].w[2] != r->texs[i].w[2] ||
            ((mc.texs[i].w[1] ^ r->texs[i].w[1]) & ~0x3ffffu)) {
            return 4;
        }
    }
    ix = g_new(int32_t, 2 * r->ntri + 1);
    cache_ix(r, core, ht, ix);
    if (memcmp(ix, mc.ix, 2 * r->ntri * sizeof(int32_t))) {
        return 5;
    }
    if (mc.fb_dep && memcmp(mc.fb_in, r->fb, W * H * 4)) {
        return 6;
    }
    for (i = 0; i < mc.nfp; i++) {
        const MbxCacheFp *f = &mc.fp[i];
        unsigned x, y;

        for (y = f->y0; y <= f->y1; y++) {
            for (x = f->x0; x <= f->x1; x++) {
                if (tex_texel(&ht[f->tex], f->l, x, y) != mc.snap[k++]) {
                    return 7;
                }
            }
        }
    }
    return 0;
}

static bool cache_hit(MbxR *r, const uint32_t *core, HostTex *ht, int W, int H)
{
    static unsigned logs;
    int why = cache_miss_why(r, core, ht, W, H);

    if (why > 1 && logs < 40 && getenv("NANO7_MBXR_CACHELOG")) {
        logs++;
        fprintf(stderr, "[nano7-mbxr] cache miss: %s (%u triangles, %ux%u, "
                "start frame %s)\n", (const char *[]) { "", "", "size",
                "triangles", "texture words", "texture loads", "start frame",
                "texels" }[why], r->ntri, W, H,
                mc.fb_dep ? "read" : "not read");
    }
    return why == 0;
}

static void cache_store(MbxR *r, const uint32_t *core, HostTex *ht, int W,
                        int H, const uint32_t *fb_in, uint64_t frags)
{
    uint32_t i, l, n = 0, k = 0;

    mc.valid = false;
    for (i = 0; i < r->ntex; i++) {
        for (l = 0; (ht[i].texel || ht[i].lazy) && l < ht[i].nlev; l++) {
            if (ht[i].fp[l][0] <= ht[i].fp[l][2]) {
                n += (ht[i].fp[l][2] - ht[i].fp[l][0] + 1) *
                     (ht[i].fp[l][3] - ht[i].fp[l][1] + 1);
            }
        }
    }
    if (n > CACHE_SNAP_MAX) {
        return;
    }
    g_free(mc.tri);
    g_free(mc.texs);
    g_free(mc.ix);
    g_free(mc.fp);
    g_free(mc.snap);
    mc.tri = g_memdup2(r->tri, r->ntri * sizeof(MbxTri) + 1);
    mc.texs = g_memdup2(r->texs, r->ntex * sizeof(MbxTex) + 1);
    mc.ix = g_new(int32_t, 2 * r->ntri + 1);
    cache_ix(r, core, ht, mc.ix);
    mc.fp = g_new(MbxCacheFp, r->ntex * MIP_MAX + 1);
    mc.snap = g_new(uint32_t, n + 1);
    mc.nfp = 0;
    for (i = 0; i < r->ntex; i++) {
        for (l = 0; (ht[i].texel || ht[i].lazy) && l < ht[i].nlev; l++) {
            uint16_t *b = ht[i].fp[l];
            unsigned x, y;

            if (b[0] > b[2]) {
                continue;
            }
            mc.fp[mc.nfp++] = (MbxCacheFp) { i, l, b[0], b[1], b[2], b[3] };
            for (y = b[1]; y <= b[3]; y++) {
                for (x = b[0]; x <= b[2]; x++) {
                    mc.snap[k++] = tex_texel(&ht[i], l, x, y);
                }
            }
        }
    }
    if (!mc.fb_in) {
        mc.fb_in = g_new(uint32_t, FB_MAX_W * FB_MAX_H);
        mc.fb_out = g_new(uint32_t, FB_MAX_W * FB_MAX_H);
    }
    mc.fb_dep = r->fb_dep;
    if (mc.fb_dep) {
        memcpy(mc.fb_in, fb_in, W * H * 4);
    }
    memcpy(mc.fb_out, r->fb, W * H * 4);
    mc.W = W;
    mc.H = H;
    mc.ntri = r->ntri;
    mc.ntex = r->ntex;
    mc.frags = frags;
    mc.valid = true;
}

/* the frame a scene starts from (W x H, r->fb): the background colour, or
 * what the target holds */
static void start_frame(MbxR *r, const uint32_t *core, int W, int H)
{
    uint32_t target = core[0x65c >> 2], stride = core[0x660 >> 2] & 0xffff;
    uint32_t pbe_mode = core[0x650 >> 2];
    uint32_t pbe_fmt = pbe_mode & 7u;
    bool pbe_twiddled = (pbe_mode & (1u << 20)) != 0;
    uint32_t bg = core[0x63c >> 2];
    bool fmt16 = (pbe_fmt == 1u || pbe_fmt == 2u || pbe_fmt == 3u);
    uint32_t stride_bytes = stride * 4u; /* CORE(0x660) is always in 32-bit words! */
    uint32_t i, y;
    uint32_t bg_tsp = 0;
    bool preserve_fb = false;
    if (core[0x60c >> 2] &&
        gpu_rw(core, core[0x60c >> 2] + 0x10u, &bg_tsp, 4u, false) &&
        (bg_tsp & (1u << 17)) != 0) {
        preserve_fb = true;
    }

    if (!bg) {
        bg = 0xff000000u;
    }
    for (i = 0; i < (uint32_t)(W * H); i++) {
        r->fb[i] = bg;
    }
    if (preserve_fb) {
        if (pbe_twiddled) {
            unsigned lw = ((pbe_mode >> 21) & 0xfu) + 3u;
            int dh = (int)((pbe_mode >> 25) & 0xfu);
            if (dh >= 8) {
                dh -= 16;
            }
            unsigned lh = (unsigned)(4 + dh);
            unsigned tw_w = (lw <= 11u) ? (1u << lw) : 0u;
            unsigned tw_h = (lh <= 11u) ? (1u << lh) : 0u;

            if (tw_w && tw_h && fmt16) {
                uint16_t *tw_buf = g_new0(uint16_t, tw_w * tw_h);
                if (gpu_rw(core, target, tw_buf, tw_w * tw_h * 2u, false)) {
                    for (y = 0; y < (uint32_t)H && y < tw_h; y++) {
                        uint32_t *dst = &r->fb[y * W];
                        for (unsigned x = 0; x < (unsigned)W && x < tw_w; x++) {
                            uint16_t px = tw_buf[twiddle(x, y, lw, lh)];
                            if (pbe_fmt == 1u) {
                                uint32_t R = ((px >> 11) & 0x1fu); R = (R << 3) | (R >> 2);
                                uint32_t G = ((px >> 5)  & 0x3fu); G = (G << 2) | (G >> 4);
                                uint32_t B = ( px        & 0x1fu); B = (B << 3) | (B >> 2);
                                dst[x] = 0xff000000u | (R << 16) | (G << 8) | B;
                            } else if (pbe_fmt == 2u) {
                                uint32_t A = ((px >> 12) & 0xfu) * 17u;
                                uint32_t R = ((px >> 8)  & 0xfu) * 17u;
                                uint32_t G = ((px >> 4)  & 0xfu) * 17u;
                                uint32_t B = ( px        & 0xfu) * 17u;
                                dst[x] = (A << 24) | (R << 16) | (G << 8) | B;
                            } else {
                                uint32_t A = (px & 0x8000u) ? 0xffu : 0u;
                                uint32_t R = ((px >> 10) & 0x1fu); R = (R << 3) | (R >> 2);
                                uint32_t G = ((px >> 5)  & 0x1fu); G = (G << 3) | (G >> 2);
                                uint32_t B = ( px        & 0x1fu); B = (B << 3) | (B >> 2);
                                dst[x] = (A << 24) | (R << 16) | (G << 8) | B;
                            }
                        }
                    }
                }
                g_free(tw_buf);
            } else if (tw_w && tw_h) {
                uint32_t *tw_buf = g_new0(uint32_t, tw_w * tw_h);
                if (gpu_rw(core, target, tw_buf, tw_w * tw_h * 4u, false)) {
                    for (y = 0; y < (uint32_t)H && y < tw_h; y++) {
                        uint32_t *dst = &r->fb[y * W];
                        for (unsigned x = 0; x < (unsigned)W && x < tw_w; x++) {
                            dst[x] = tw_buf[twiddle(x, y, lw, lh)];
                        }
                    }
                }
                g_free(tw_buf);
            }
        } else if (fmt16) {
            uint16_t row16[FB_MAX_W];
            for (y = 0; y < (uint32_t)H; y++) {
                if (!gpu_rw(core, target + y * stride_bytes, row16, W * 2, false)) {
                    break;
                }
                uint32_t *dst = &r->fb[y * W];
                for (int x = 0; x < W; x++) {
                    uint16_t px = row16[x];
                    if (pbe_fmt == 1u) {
                        uint32_t R = ((px >> 11) & 0x1fu); R = (R << 3) | (R >> 2);
                        uint32_t G = ((px >> 5)  & 0x3fu); G = (G << 2) | (G >> 4);
                        uint32_t B = ( px        & 0x1fu); B = (B << 3) | (B >> 2);
                        dst[x] = 0xff000000u | (R << 16) | (G << 8) | B;
                    } else if (pbe_fmt == 2u) {
                        uint32_t A = ((px >> 12) & 0xfu) * 17u;
                        uint32_t R = ((px >> 8)  & 0xfu) * 17u;
                        uint32_t G = ((px >> 4)  & 0xfu) * 17u;
                        uint32_t B = ( px        & 0xfu) * 17u;
                        dst[x] = (A << 24) | (R << 16) | (G << 8) | B;
                    } else {
                        uint32_t A = (px & 0x8000u) ? 0xffu : 0u;
                        uint32_t R = ((px >> 10) & 0x1fu); R = (R << 3) | (R >> 2);
                        uint32_t G = ((px >> 5)  & 0x1fu); G = (G << 3) | (G >> 2);
                        uint32_t B = ( px        & 0x1fu); B = (B << 3) | (B >> 2);
                        dst[x] = (A << 24) | (R << 16) | (G << 8) | B;
                    }
                }
            }
        } else {
            for (y = 0; y < (uint32_t)H; y++) {
                if (!gpu_rw(core, target + y * stride_bytes, &r->fb[y * W], W * 4, false)) {
                    break;
                }
            }
        }
    }
}

void mbxr_render(MbxR *r, const uint32_t *core)
{
    uint32_t target = core[0x65c >> 2], stride = core[0x660 >> 2] & 0xffff;
    uint32_t pbe_mode = core[0x650 >> 2];
    uint32_t pbe_fmt = pbe_mode & 7u;
    bool pbe_twiddled = (pbe_mode & (1u << 20)) != 0;
    bool fmt16 = (pbe_fmt == 1u || pbe_fmt == 2u || pbe_fmt == 3u);
    uint32_t stride_bytes = stride * 4u; /* CORE(0x660) is always in 32-bit words! */
    uint32_t row_bytes = (uint32_t)((core[0x654 >> 2] >> 16) + 1) * (fmt16 ? 2u : 4u);
    int W = (core[0x654 >> 2] >> 16) + 1, H = (core[0x658 >> 2] >> 16) + 1;
    HostTex *ht = NULL;
    uint32_t i, y;
    uint32_t *own_fb = r->fb;
    bool to_gpu = false, covered = false;

    if (!target || W > FB_MAX_W || H > FB_MAX_H ||
        (!pbe_twiddled && (!stride || row_bytes > stride_bytes))) {
        warn_once(r, 5, "render job target 0x%08x not modeled", target);
        return;
    }
#ifdef MBXR_GLES
    to_gpu = gles_wanted() && r->ntri && r->probe_x < 0 && !r->stats &&
             !r->dump_fb && !getenv("NANO7_MBXR_SCENES");
    covered = to_gpu && gles_covered(r->tri, r->ntri, W, H);
#endif
    if (!covered) {
        start_frame(r, core, W, H);
    }
    if (r->ntex) {
        ht = g_new0(HostTex, r->ntex);
    }
    /* NANO7_MBXR_SCENES=dir: the first NANO7_MBXR_SCENES_N (8) scenes as
     * raster input and output, for tools/native-run/mbxbench (replay and
     * timing of the rasterizer outside QEMU) */
    FILE *dump = NULL;
    {
        static const char *dir;
        static unsigned dump_n, dumped;
        static bool init;

        if (!init) {
            init = true;
            dir = getenv("NANO7_MBXR_SCENES");
            dump_n = getenv("NANO7_MBXR_SCENES_N") ?
                     atoi(getenv("NANO7_MBXR_SCENES_N")) : 8;
        }
        if (dir && dumped < dump_n) {
            g_autofree char *fn = g_strdup_printf("%s/scene%03u.bin", dir,
                                                  dumped++);
            dump = fopen(fn, "wb");
        }
    }
    if (dump) {
        uint32_t hdr[6] = { 0x4d425853, W, H, r->ntri, r->ntex,
                            sizeof(MbxTri) };

        fwrite(hdr, 4, 6, dump);
        for (i = 0; i < r->ntri; i++) {
            const MbxTri *t = &r->tri[i];
            HostTex *t0 = host_tex(r, core, ht, t->tex);
            HostTex *t1 = host_tex(r, core, ht, t->tex1);
            int32_t ix[2] = { t0 ? (int32_t)(t0 - ht) : -1,
                              t1 ? (int32_t)(t1 - ht) : -1 };

            fwrite(t, sizeof(*t), 1, dump);
            fwrite(ix, 4, 2, dump);
        }
        for (i = 0; i < r->ntex; i++) {
            const HostTex *h = &ht[i];
            uint32_t w[8 + 3 * MIP_MAX], n = 0, l;

            memcpy(w, h->key, 12);
            w[3] = h->w; w[4] = h->h; w[5] = h->nlev;
            w[6] = h->linear | h->clamp_s << 1 | h->clamp_t << 2 |
                   h->mip << 3 | h->mip_linear << 4;
            for (l = 0; l < MIP_MAX; l++) {
                w[8 + l] = h->lw[l];
                w[8 + MIP_MAX + l] = h->lh[l];
                w[8 + 2 * MIP_MAX + l] = h->off[l];
            }
            for (l = 0; (h->texel || h->lazy) && l < h->nlev; l++) {
                n = h->off[l] + (1u << (h->lw[l] + h->lh[l]));
            }
            w[7] = n;
            fwrite(w, 4, ARRAY_SIZE(w), dump);
            if (h->lazy) {
                for (l = 0; l < h->nlev; l++) {
                    for (uint32_t k = 0; k < (1u << (h->lw[l] + h->lh[l]));
                         k++) {
                        uint32_t c = tex_texel(h, l, k & ((1u << h->lw[l]) - 1),
                                               k >> h->lw[l]);

                        fwrite(&c, 4, 1, dump);
                    }
                }
            } else {
                fwrite(h->texel, 4, n, dump);
            }
        }
        zb_clear(r, W, H);
        fwrite(r->fb, 4, W * H, dump);
        fwrite(r->zb, 4, W * H, dump);
    }
    int64_t slow_t0 = g_get_monotonic_time(), slow_tex = 0;
    static int nocache = -1, cachecheck;

    if (nocache < 0) {
        nocache = getenv("NANO7_MBXR_NOCACHE") != NULL;
        /* NANO7_MBXR_CACHECHECK=1: render on a hit too, compare */
        cachecheck = getenv("NANO7_MBXR_CACHECHECK") != NULL;
    }
    /* the GPU draws a scene in less time than the cache takes to compare
     * and keep one (gles_run()), so it is off then */
    bool cache_on = !nocache && !dump && r->probe_x < 0 && !r->stats &&
                    !r->vgp_check && !r->dump_fb;
#ifdef MBXR_GLES
    cache_on = cache_on && !gles_wanted();
#endif
    uint64_t frags0 = r->st.frags;

    bool hit = cache_on && cache_hit(r, core, ht, W, H);

    if (hit && !cachecheck) {
        memcpy(r->fb, mc.fb_out, W * H * 4);
        r->st.frags += mc.frags;
        if ((mc.hits++ & 63) == 0) {
            fprintf(stderr, "[nano7-mbxr] frame cache: %" PRIu64 " hits, %"
                    PRIu64 " misses\n", mc.hits, mc.misses);
        }
    } else {
        g_autofree uint32_t *fb_in = NULL;

        if (cache_on) {
            /* the comparison above may have widened the footprints */
            for (i = 0; ht && i < r->ntex; i++) {
                for (unsigned l = 0; l < MIP_MAX; l++) {
                    ht[i].fp[l][0] = ht[i].fp[l][1] = 0xffff;
                    ht[i].fp[l][2] = ht[i].fp[l][3] = 0;
                }
            }
            fb_in = g_memdup2(r->fb, W * H * 4);
            r->fbw = g_new0(uint8_t, W * H);
            r->fb_dep = false;
            mc.misses++;
        }
        bool gpu = false;
#ifdef MBXR_GLES
        if (to_gpu) {
            const HostTex **t0s = g_new(const HostTex *, r->ntri);
            const HostTex **t1s = g_new(const HostTex *, r->ntri);
            int64_t q = g_get_monotonic_time();

            for (i = 0; i < r->ntri; i++) {
                t0s[i] = host_tex(r, core, ht, r->tri[i].tex);
                t1s[i] = host_tex(r, core, ht, r->tri[i].tex1);
            }
            slow_tex += g_get_monotonic_time() - q;
#ifdef MBXR_GLES_INPROC
            gpu = gles_run_inproc(r->tri, r->ntri, t0s, t1s,
                                  covered ? NULL : r->fb, r->fb, W, H);
#else
            gpu = gles_run(r->tri, r->ntri, t0s, t1s, covered ? NULL : r->fb,
                           W, H);
            if (gpu && getenv("NANO7_MBXR_GPUCHECK")) {
                gles_check(r, t0s, t1s, W, H);
            }
            if (gpu) {
                r->fb = (uint32_t *)(gler.shm + GLES_SHM_OUT);
            }
#endif
            {
                static unsigned gpu_logs;
                int64_t el = g_get_monotonic_time() - slow_t0;

                if (gpu && (el > 20000 || gpu_logs < 4) && gpu_logs++ < 40) {
                    fprintf(stderr, "[nano7-mbxr] GPU frame #%" PRIu64 ": %"
                            PRId64 " ms (textures %" PRId64 " ms), %u "
                            "triangles\n", r->frames, el / 1000,
                            slow_tex / 1000, r->ntri);
                }
            }
            g_free(t0s);
            g_free(t1s);
        }
#endif
        if (!gpu) {
            if (covered) {
                start_frame(r, core, W, H);
            }
            zb_clear(r, W, H);
        }
        for (i = 0; !gpu && i < r->ntri; i++) {
            const MbxTri *t = &r->tri[i];
            int64_t q = g_get_monotonic_time();
            HostTex *t0 = host_tex(r, core, ht, t->tex);
            HostTex *t1 = host_tex(r, core, ht, t->tex1);

            slow_tex += g_get_monotonic_time() - q;
            raster(r, t, t0, t1, W, H);
        }
        if (cache_on) {
            if (memchr(r->fbw, 0, W * H)) {
                r->fb_dep = true;       /* pixels left from the start */
            }
            if (hit) {
                static uint64_t checked, bad;
                uint32_t diff = 0;

                for (i = 0; i < (uint32_t)(W * H); i++) {
                    diff += r->fb[i] != mc.fb_out[i];
                }
                bad += diff != 0;
                if (++checked <= 64 || !(checked & 63) || diff) {
                    fprintf(stderr, "[nano7-mbxr] cache check: %" PRIu64
                            " hits checked, %" PRIu64 " wrong (this one %u "
                            "pixels)\n", checked, bad, diff);
                }
            }
            cache_store(r, core, ht, W, H, fb_in, r->st.frags - frags0);
            g_free(r->fbw);
            r->fbw = NULL;
        }
    }
    if (dump) {
        fwrite(r->fb, 4, W * H, dump);
        fwrite(r->zb, 4, W * H, dump);
        fclose(dump);
    }
    {
        static unsigned slow_logs;
        int64_t el = g_get_monotonic_time() - slow_t0;

        if (el > 50000 && slow_logs++ < 40) {
            fprintf(stderr, "[nano7-mbxr] slow render #%" PRIu64 ": %" PRId64
                    " ms (textures %" PRId64 " ms, %u textures), %u "
                    "triangles, %dx%d\n", r->frames, el / 1000,
                    slow_tex / 1000, r->ntex, r->ntri, W, H);
            for (i = 0; ht && i < r->ntex && i < 4; i++) {
                fprintf(stderr, "[nano7-mbxr]   texture %u: %ux%u mip %d "
                        "levels %u linear %d words %08x %08x\n", i, ht[i].w,
                        ht[i].h, ht[i].mip, ht[i].nlev, ht[i].linear,
                        ht[i].key[0], ht[i].key[1]);
            }
        }
    }
    if (pbe_twiddled) {
        unsigned lw = ((pbe_mode >> 21) & 0xfu) + 3u;
        int dh = (int)((pbe_mode >> 25) & 0xfu);
        if (dh >= 8) {
            dh -= 16;
        }
        unsigned lh = (unsigned)(4 + dh);
        unsigned tw_w = (lw <= 11u) ? (1u << lw) : 0u;
        unsigned tw_h = (lh <= 11u) ? (1u << lh) : 0u;

        if (!tw_w || !tw_h) {
            warn_once(r, 5, "twiddled render target mode 0x%08x not modeled", pbe_mode);
        } else if (fmt16) {
            uint16_t *tw_buf = g_new0(uint16_t, tw_w * tw_h);
            if ((unsigned)W < tw_w || (unsigned)H < tw_h) {
                gpu_rw(core, target, tw_buf, tw_w * tw_h * 2u, false);
            }
            for (y = 0; y < (uint32_t)H && y < tw_h; y++) {
                const uint32_t *src = &r->fb[y * W];
                for (unsigned x = 0; x < (unsigned)W && x < tw_w; x++) {
                    uint32_t p = src[x];
                    uint16_t px16;
                    if (pbe_fmt == 1u) {
                        px16 = (uint16_t)((((p >> 16) & 0xf8u) << 8) |
                                          (((p >> 8)  & 0xfcu) << 3) |
                                          ((p         & 0xf8u) >> 3));
                    } else if (pbe_fmt == 2u) {
                        px16 = (uint16_t)((((p >> 24) & 0xf0u) << 8) |
                                          (((p >> 16) & 0xf0u) << 4) |
                                          (((p >> 8)  & 0xf0u)     ) |
                                          ((p         & 0xf0u) >> 4));
                    } else {
                        px16 = (uint16_t)(((p >> 31) << 15) |
                                          (((p >> 16) & 0xf8u) << 7) |
                                          (((p >> 8)  & 0xf8u) << 2) |
                                          ((p         & 0xf8u) >> 3));
                    }
                    tw_buf[twiddle(x, y, lw, lh)] = px16;
                }
            }
            if (!gpu_rw(core, target, tw_buf, tw_w * tw_h * 2u, true)) {
                warn_once(r, 7, "render target GPU VA 0x%08x not mapped", target);
            }
            g_free(tw_buf);
        } else {
            uint32_t *tw_buf = g_new0(uint32_t, tw_w * tw_h);
            if ((unsigned)W < tw_w || (unsigned)H < tw_h) {
                gpu_rw(core, target, tw_buf, tw_w * tw_h * 4u, false);
            }
            for (y = 0; y < (uint32_t)H && y < tw_h; y++) {
                const uint32_t *src = &r->fb[y * W];
                for (unsigned x = 0; x < (unsigned)W && x < tw_w; x++) {
                    tw_buf[twiddle(x, y, lw, lh)] = src[x];
                }
            }
            if (!gpu_rw(core, target, tw_buf, tw_w * tw_h * 4u, true)) {
                warn_once(r, 7, "render target GPU VA 0x%08x not mapped", target);
            }
            g_free(tw_buf);
        }
    } else if (fmt16) {
        uint16_t row16[FB_MAX_W];

        for (y = 0; y < (uint32_t)H; y++) {
            const uint32_t *src = &r->fb[y * W];

            if (pbe_fmt == 1u) { /* RGB565 ('L565') */
                for (int x = 0; x < W; x++) {
                    uint32_t p = src[x];
                    row16[x] = (uint16_t)((((p >> 16) & 0xf8u) << 8) |
                                          (((p >> 8)  & 0xfcu) << 3) |
                                          ((p         & 0xf8u) >> 3));
                }
            } else if (pbe_fmt == 2u) { /* ARGB4444 */
                for (int x = 0; x < W; x++) {
                    uint32_t p = src[x];
                    row16[x] = (uint16_t)((((p >> 24) & 0xf0u) << 8) |
                                          (((p >> 16) & 0xf0u) << 4) |
                                          (((p >> 8)  & 0xf0u)     ) |
                                          ((p         & 0xf0u) >> 4));
                }
            } else { /* ARGB1555 */
                for (int x = 0; x < W; x++) {
                    uint32_t p = src[x];
                    row16[x] = (uint16_t)(((p >> 31) << 15) |
                                          (((p >> 16) & 0xf8u) << 7) |
                                          (((p >> 8)  & 0xf8u) << 2) |
                                          ((p         & 0xf8u) >> 3));
                }
            }
            if (!gpu_rw(core, target + y * stride_bytes, row16, W * 2, true)) {
                warn_once(r, 7, "render target GPU VA 0x%08x not mapped", target);
                break;
            }
        }
    } else {
        /* rows without gaps: all in one go */
        uint32_t n = stride_bytes == W * 4u ? H : 1;

        for (y = 0; y < (uint32_t)H; y += n) {
            if (!gpu_rw(core, target + y * stride_bytes, &r->fb[y * W],
                        W * 4 * n, true)) {
                warn_once(r, 7, "render target GPU VA 0x%08x not mapped", target);
                break;
            }
        }
    }
    r->fb = own_fb;
    for (i = 0; ht && i < r->ntex; i++) {
        g_free(ht[i].texel);
        g_free(ht[i].pg);
    }
    g_free(ht);
    r->frames++;
    r->st.frames++;
    /* a '%' in the name ("fb%05u.pam"): every NANO7_MBXR_FRAME-th frame */
    if (r->dump_fb && (strchr(r->dump_fb, '%') ?
                       r->frames % r->dbg_frame == 0 :
                       r->frames == r->dbg_frame)) {
        g_autofree char *fn = strchr(r->dump_fb, '%') ?
            g_strdup_printf(r->dump_fb, (unsigned)r->frames) :
            g_strdup(r->dump_fb);
        FILE *f = fopen(fn, "wb");              /* RGBA, before display */

        if (f) {
            fprintf(f, "P7\nWIDTH %d\nHEIGHT %d\nDEPTH 4\nMAXVAL 255\n"
                    "TUPLTYPE RGB_ALPHA\nENDHDR\n", W, H);
            for (i = 0; i < (uint32_t)(W * H); i++) {
                uint8_t px[4] = { r->fb[i] >> 16, r->fb[i] >> 8, r->fb[i],
                                  r->fb[i] >> 24 };

                fwrite(px, 1, 4, f);
            }
            fclose(f);
        }
    }
    if (r->vgp_check && r->frames == r->dbg_frame) {
        fprintf(stderr, "[nano7-mbxr] vgpcheck %" PRIu64 " vertices: max diff "
                "pos %g (rel) colour %g uv %g uv1 %g fog %g\n", r->chk_n,
                r->chk[0], r->chk[1] * 255.f, r->chk[2], r->chk[3],
                r->chk[4]);
    }
    if (r->stats && r->frames == r->dbg_frame) {
        for (i = 0; i < r->st_cnt; i++) {
            fprintf(stderr, "[nano7-mbxr] state isp %08x b1 %08x fmt %04x "
                    "tex0 %08x ctl %08x: %u vertices\n", r->st_key[i][0],
                    r->st_key[i][1], r->st_key[i][2], r->st_key[i][3],
                    r->st_key[i][4], r->st_n[i]);
        }
        fprintf(stderr, "[nano7-mbxr] viewport x %g + %g, y %g + %g, "
                "z %g + %g * ndc\n", r->vp[0], r->vp[1], r->vp[2], r->vp[3],
                r->vp[4], r->vp[5]);
    }
}
