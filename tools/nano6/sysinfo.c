/* SPDX-License-Identifier: MIT
 * Clean EFI SysInfo protocol driver for the iPod nano 6G (S5L8723 / N20)
 * bootloader. Supplies generic N20 hardware geometry (64 MiB DRAM at
 * 0x08000000, SRAM at 0x22000000, 1.2 build tag) with no device-specific
 * serial numbers or keys.
 */
typedef unsigned int U;
typedef unsigned short H;
typedef unsigned char B;
typedef U (*Call)();

#define EFI_SUCCESS     0u
#define EFI_UNSUPPORTED 0x80000003u

static const B kSysInfoGuid[16] = {
    0xbd,0xee,0x7f,0xca, 0x5f,0x93,0x1f,0x4c,
    0xb5,0x26,0x44,0x6c, 0x41,0x36,0x03,0x42
};

static U proto_unsupported(void)
{
    return EFI_UNSUPPORTED;
}

static void put32(B *p, U v)
{
    p[0] = (B)v; p[1] = (B)(v >> 8); p[2] = (B)(v >> 16); p[3] = (B)(v >> 24);
}

static U get_sysinfo(U self, U unused, B *buf)
{
    (void)self; (void)unused;
    for (U i = 0; i < 0x158u; i++) buf[i] = 0;
    put32(buf + 0x000, 0x53797349u); /* "IsyS" */
    put32(buf + 0x004, 4u);
    put32(buf + 0x084, 240u << 13);  /* display / panel geometry */
    buf[0x088] = 'N';
    buf[0x089] = 'A';
    buf[0x08a] = 0;
    put32(buf + 0x0e0, 0x04000000u); /* 64 MiB DRAM size */
    put32(buf + 0x0e4, 0x08000000u); /* DRAM base */
    put32(buf + 0x0e8, 0x00030000u); /* 192 KiB */
    put32(buf + 0x0ec, 0x22000000u); /* SRAM base */
    put32(buf + 0x118, 0x7672736eu); /* "nsrv" */
    static const char tag[] = "10A332j";
    for (U i = 0; i < sizeof(tag); i++) buf[0x138u + i] = (B)tag[i];
    return EFI_SUCCESS;
}

static U sysinfo_proto[2];
static U sysinfo_handle;

U DriverEntry(U image, U *system)
{
    (void)image;
    if (!system) return EFI_UNSUPPORTED;
    U *bs = (U *)system[15];
    if (!bs) return EFI_UNSUPPORTED;
    sysinfo_proto[0] = (U)proto_unsupported;
    sysinfo_proto[1] = (U)get_sysinfo;
    return ((Call)bs[19])(&sysinfo_handle, kSysInfoGuid, 0, sysinfo_proto);
}
