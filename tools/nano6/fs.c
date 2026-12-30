/* SPDX-License-Identifier: MIT
 * Clean EFI SimpleFileSystem driver for the iPod nano 6G (S5L8723) bootloader.
 * Streams the host-selected decrypted image (NANO6_FIRMWARE via ARM semihosting)
 * so the stock N20 bootloader can load RetailOS (osos.dec) or Disk Mode (disk.dec)
 * without any hardcoded host paths.
 */
typedef unsigned int U;
typedef unsigned short H;
typedef unsigned char B;
typedef unsigned long long Q;
typedef U (*Call)();

#define EFI_SUCCESS          0u
#define EFI_INVALID_PARAM    0x80000002u
#define EFI_UNSUPPORTED      0x80000003u
#define EFI_BUFFER_TOO_SMALL 0x80000005u
#define EFI_DEVICE_ERROR     0x80000007u
#define EFI_OUT_OF_RESOURCES 0x80000009u
#define EFI_NOT_FOUND        0x8000000eu

#define IMG1_HDR_LEN         0x400u
#define IMAGE_BODY_LEN       0x89c2e0u
#define MAX_OPEN_FILES       4u

static int sh(int op, const void *args)
{
    register int r0 asm("r0") = op;
    register const void *r1 asm("r1") = args;
    asm volatile("svc #0xab" : "+r"(r0) : "r"(r1) : "memory");
    return r0;
}

static void log0(const char *s)
{
    sh(4, s);
}

void *memset(void *p, int v, U n)
{
    B *b = (B *)p;
    while (n--) *b++ = (B)v;
    return p;
}

static void copy_bytes(B *dst, const B *src, U n)
{
    for (U i = 0; i < n; i++) dst[i] = src[i];
}

static int guid_eq(const B *a, const B *b)
{
    if (!a || !b) return 0;
    for (U i = 0; i < 16; i++) {
        if (a[i] != b[i]) return 0;
    }
    return 1;
}

static int w_eq(const H *w, const char *s)
{
    if (!w || !s) return 0;
    if (*w == '\\' || *w == '/') w++;
    while (*s) {
        H c = *w;
        if (c >= 'A' && c <= 'Z') c = (H)(c + ('a' - 'A'));
        if (c != (H)(B)*s) return 0;
        w++;
        s++;
    }
    return *w == 0;
}

static const B kFsInfoGuid[16] = {
    0x93,0x6e,0x57,0x09, 0x3f,0x6d, 0xd2,0x11,
    0x8e,0x39,0x00,0xa0, 0xc9,0x69,0x72,0x3b
};
static const B kRsrcValidGuid[16] = {
    0x1a,0x99,0x67,0xd1, 0x83,0x09, 0x25,0x43,
    0x83,0xfc,0x61,0xee, 0x23,0x90,0xac,0xfa
};
static const B kOsosInfoGuid[16] = {
    0x92,0xfe,0x74,0xab, 0x3c,0x0a, 0x30,0x4a,
    0x95,0x09,0x81,0x16, 0x71,0x58,0x1c,0xd2
};
static const B kFileInfoGuid[16] = {
    0x92,0x6e,0x57,0x09, 0x3f,0x6d, 0xd2,0x11,
    0x8e,0x39,0x00,0xa0, 0xc9,0x69,0x72,0x3b
};
static const B kSimpleFsGuid[16] = {
    0x22,0x5b,0x4e,0x96, 0x59,0x64, 0xd2,0x11,
    0x8e,0x39,0x00,0xa0, 0xc9,0x69,0x72,0x3b
};

typedef struct {
    Q revision;
    U open, close, del, read, write, get_pos, set_pos, get_info, set_info, flush;
    U is_file;     /* 0 = root dir, 1 = file */
    U kind;        /* 1 = rsrc, 2 = osos */
    U in_use;
    U pad;
    Q pos;
    Q size;
} FileNode;

static int host_fd = -1;
static FileNode root_node;
static U sfs_proto[3];
static U fs_handle;
static FileNode file_pool[MAX_OPEN_FILES];

static U f_open(FileNode *self, FileNode **out, const H *name, Q mode, Q attr);
static U f_close(FileNode *self);
static U f_delete(FileNode *self);
static U f_read(FileNode *self, U *len, B *buf);
static U f_write(FileNode *self, U *len, const B *buf);
static U f_get_pos(FileNode *self, Q *pos);
static U f_set_pos(FileNode *self, Q pos);
static U f_get_info(FileNode *self, const B *guid, U *len, B *buf);
static U f_set_info(FileNode *self, const B *guid, U len, const B *buf);
static U f_flush(FileNode *self);

static void init_node(FileNode *n, U is_file, U kind, Q size)
{
    memset(n, 0, sizeof(*n));
    n->revision = 0x10000ULL;
    n->open     = (U)f_open;
    n->close    = (U)f_close;
    n->del      = (U)f_delete;
    n->read     = (U)f_read;
    n->write    = (U)f_write;
    n->get_pos  = (U)f_get_pos;
    n->set_pos  = (U)f_set_pos;
    n->get_info = (U)f_get_info;
    n->set_info = (U)f_set_info;
    n->flush    = (U)f_flush;
    n->is_file  = is_file;
    n->kind     = kind;
    n->in_use   = is_file ? 1u : 0u;
    n->pos      = 0;
    n->size     = size;
}

static U f_open(FileNode *self, FileNode **out, const H *name, Q mode, Q attr)
{
    (void)mode; (void)attr;
    if (self != &root_node) return EFI_UNSUPPORTED;
    if (!out || !name) return EFI_INVALID_PARAM;

    U kind = 0;
    if (w_eq(name, "rsrc")) {
        log0("[nano6_fs] open rsrc\n");
        kind = 1;
    } else if (w_eq(name, "osos")) {
        log0("[nano6_fs] open osos\n");
        kind = 2;
    } else {
        return EFI_NOT_FOUND;
    }

    for (U i = 0; i < MAX_OPEN_FILES; i++) {
        if (!file_pool[i].in_use) {
            init_node(&file_pool[i], 1, kind, kind == 2 ? IMAGE_BODY_LEN : 0ULL);
            *out = &file_pool[i];
            return EFI_SUCCESS;
        }
    }
    return EFI_OUT_OF_RESOURCES;
}

static U f_close(FileNode *self)
{
    if (self && self->is_file == 1) self->in_use = 0;
    return EFI_SUCCESS;
}

static U f_delete(FileNode *self) { (void)self; return EFI_UNSUPPORTED; }
static U f_write(FileNode *self, U *len, const B *buf) { (void)self; (void)len; (void)buf; return EFI_UNSUPPORTED; }
static U f_set_info(FileNode *self, const B *guid, U len, const B *buf) { (void)self; (void)guid; (void)len; (void)buf; return EFI_UNSUPPORTED; }
static U f_flush(FileNode *self) { (void)self; return EFI_SUCCESS; }

static U f_get_pos(FileNode *self, Q *pos)
{
    if (!self || !pos) return EFI_INVALID_PARAM;
    *pos = self->pos;
    return EFI_SUCCESS;
}

static U f_set_pos(FileNode *self, Q pos)
{
    if (!self) return EFI_INVALID_PARAM;
    self->pos = pos;
    return EFI_SUCCESS;
}

static U f_read(FileNode *self, U *len, B *buf)
{
    if (!self || !len) return EFI_INVALID_PARAM;
    if (self->kind != 2 || self->pos >= IMAGE_BODY_LEN) {
        *len = 0;
        return EFI_SUCCESS;
    }
    if (host_fd < 0) {
        U op[3] = { (U)"osos.dec", 0, 8 };
        host_fd = sh(1, op);
        if (host_fd < 0) {
            log0("[nano6_fs] open osos failed\n");
            return EFI_DEVICE_ERROR;
        }
        log0("[nano6_fs] osos opened\n");
    }
    U seek_args[2] = { (U)host_fd, IMG1_HDR_LEN + (U)self->pos };
    if (sh(10, seek_args) != 0) {
        log0("[nano6_fs] seek failed\n");
        return EFI_DEVICE_ERROR;
    }
    U want = *len;
    U rem = IMAGE_BODY_LEN - (U)self->pos;
    if (want > rem) want = rem;
    U done = 0;
    while (done < want) {
        U chunk = want - done;
        if (chunk > 0x10000u) chunk = 0x10000u;
        U rd_args[3] = { (U)host_fd, (U)(buf + done), chunk };
        int un = sh(6, rd_args);
        if (un < 0) {
            log0("[nano6_fs] read failed\n");
            return EFI_DEVICE_ERROR;
        }
        U got = chunk - (U)un;
        done += got;
        if (got < chunk) break;
    }
    self->pos += done;
    *len = done;
    return EFI_SUCCESS;
}

static void put32(B *p, U v)
{
    p[0] = (B)v; p[1] = (B)(v >> 8); p[2] = (B)(v >> 16); p[3] = (B)(v >> 24);
}

static void put64(B *p, U lo, U hi)
{
    put32(p, lo);
    put32(p + 4, hi);
}

static const H kVolLabel[9] = { 'I','m','a','g','e','1','F','s',0 };
static const H kNameOsos[5] = { 'o','s','o','s',0 };
static const H kNameRsrc[5] = { 'r','s','r','c',0 };

static U f_get_info(FileNode *self, const B *guid, U *len, B *buf)
{
    if (!self || !guid || !len) return EFI_INVALID_PARAM;
    if (!self->is_file) {
        if (!guid_eq(guid, kFsInfoGuid)) return EFI_UNSUPPORTED;
        U need = 54u; /* 36 + sizeof(kVolLabel) */
        if (*len < need) { *len = need; return EFI_BUFFER_TOO_SMALL; }
        if (!buf) return EFI_INVALID_PARAM;
        memset(buf, 0, need);
        put64(buf + 0, need, 0);
        buf[8] = 0;
        put64(buf + 16, 157u << 20, 0);
        put64(buf + 24, 0, 0);
        put32(buf + 32, 512u);
        copy_bytes(buf + 36, (const B *)kVolLabel, sizeof(kVolLabel));
        *len = need;
        return EFI_SUCCESS;
    }
    if (guid_eq(guid, kRsrcValidGuid)) {
        if (*len < 8u) { *len = 48u; return EFI_BUFFER_TOO_SMALL; }
        if (!buf) return EFI_INVALID_PARAM;
        memset(buf, 0, 8u);
        buf[0] = 1;
        *len = 8u;
        return EFI_SUCCESS;
    }
    if (guid_eq(guid, kOsosInfoGuid)) {
        if (*len < 48u) { *len = 48u; return EFI_BUFFER_TOO_SMALL; }
        if (!buf) return EFI_INVALID_PARAM;
        memset(buf, 0, 48u);
        put32(buf + 24, IMAGE_BODY_LEN);
        put32(buf + 28, 129u << 20);
        put32(buf + 40, 0);
        *len = 48u;
        return EFI_SUCCESS;
    }
    if (guid_eq(guid, kFileInfoGuid)) {
        const H *nm = (self->kind == 2) ? kNameOsos : kNameRsrc;
        U need = 80u + 10u;
        if (*len < need) { *len = need; return EFI_BUFFER_TOO_SMALL; }
        if (!buf) return EFI_INVALID_PARAM;
        memset(buf, 0, need);
        put64(buf + 0, need, 0);
        put64(buf + 8, (U)self->size, (U)(self->size >> 32));
        put64(buf + 16, (U)self->size, (U)(self->size >> 32));
        copy_bytes(buf + 80, (const B *)nm, 10u);
        *len = need;
        return EFI_SUCCESS;
    }
    return EFI_UNSUPPORTED;
}

static U open_volume(U self, FileNode **root)
{
    (void)self;
    if (!root) return EFI_INVALID_PARAM;
    log0("[nano6_fs] open volume\n");
    *root = &root_node;
    return EFI_SUCCESS;
}

U DriverEntry(U image, U *system)
{
    (void)image;
    log0("[nano6_fs] entry\n");
    if (!system) return EFI_INVALID_PARAM;
    U *bs = (U *)system[15];
    if (!bs) return EFI_INVALID_PARAM;
    init_node(&root_node, 0, 0, 0);
    sfs_proto[0] = 0x10000u;
    sfs_proto[1] = 0u;
    sfs_proto[2] = (U)open_volume;
    U rc = ((Call)bs[19])(&fs_handle, kSimpleFsGuid, 0, sfs_proto);
    log0(rc ? "[nano6_fs] install failed\n" : "[nano6_fs] installed\n");
    return rc;
}
