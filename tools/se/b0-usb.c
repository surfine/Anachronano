// SPDX-License-Identifier: MIT
/* House Arrest, VendDocuments only. No network, Media folder or shell access.
 * A clean install is staged in a new directory and published by rename. */
#include <libimobiledevice/house_arrest.h>
#include <libimobiledevice/afc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static afc_client_t afc;
static const char *staging = "Documents/nano-b0-incoming";
static const char *dest = "Documents/nano";
static char buf[131072], checkbuf[131072];

static void require(int ok, const char *why)
{
    if (!ok) { fprintf(stderr, "B0: %s\n", why); exit(1); }
}

static int exists(const char *path)
{
    char **info = NULL;
    afc_error_t rc = afc_get_file_info(afc, path, &info);
    if (info) afc_dictionary_free(info);
    require(rc == AFC_E_SUCCESS || rc == AFC_E_OBJECT_NOT_FOUND, "cannot stat app path");
    return rc == AFC_E_SUCCESS;
}

static void send_file(const char *name)
{
    char path[160];
    snprintf(path, sizeof(path), "%s/%s", staging, name);
    FILE *src = fopen(name, "rb");
    uint64_t fd = 0;
    require(src && !exists(path) &&
            !afc_file_open(afc, path, AFC_FOPEN_WRONLY, &fd), "cannot create file");
    size_t n;
    uint32_t k;
    while ((n = fread(buf, 1, sizeof(buf), src)))
        require(!afc_file_write(afc, fd, buf, n, &k) && k == n, "short write");
    require(feof(src) && !afc_file_close(afc, fd), "copy failed");
    rewind(src);
    require(!afc_file_open(afc, path, AFC_FOPEN_RDONLY, &fd), "readback failed");
    while ((n = fread(buf, 1, sizeof(buf), src))) {
        size_t got = 0;
        while (got < n) {
            require(!afc_file_read(afc, fd, checkbuf+got, n-got, &k) && k, "short read");
            got += k;
        }
        require(!memcmp(buf, checkbuf, n), "readback differs");
    }
    k = 0;
    afc_error_t end = afc_file_read(afc, fd, checkbuf, 1, &k);
    require(feof(src) && (!end || end == AFC_E_END_OF_DATA) && !k &&
            !afc_file_close(afc, fd), "length mismatch");
    fclose(src);
}

static int fetch(const char *name)
{
    char path[160];
    snprintf(path, sizeof(path), "%s/%s", dest, name);
    if (!exists(path)) return 0;
    uint64_t fd = 0;
    FILE *out = fopen(name, "wx");
    require(out && !afc_file_open(afc, path, AFC_FOPEN_RDONLY, &fd), "cannot collect");
    unsigned total = 0;
    for (;;) {
        uint32_t n = 0;
        afc_error_t rc = afc_file_read(afc, fd, buf, sizeof(buf), &n);
        require(!rc || rc == AFC_E_END_OF_DATA, "read failed");
        if (!n) break;
        total += n;
        require(total <= 1024*1024 && fwrite(buf, 1, n, out) == n, "invalid result");
    }
    require(!fclose(out) && !afc_file_close(afc, fd), "close failed");
    return 1;
}

int main(int argc, char **argv)
{
    idevice_t dev = NULL;
    house_arrest_client_t ha = NULL;
    plist_t reply = NULL;
    const char *id = getenv("SE_USB_TARGET");
    require(argc == 2 && id && *id && !idevice_new(&dev, id), "USB connection failed");
    require(!house_arrest_client_start_service(dev, &ha, "NanoOnSE") &&
            !house_arrest_send_command(ha, "VendDocuments", "me.aaron.nanoonse") &&
            !house_arrest_get_result(ha, &reply) && reply &&
            !plist_dict_get_item(reply, "Error") &&
            !afc_client_new_from_house_arrest_client(ha, &afc), "NanoOnSE Documents unavailable");
    if (!strcmp(argv[1], "ready") || !strcmp(argv[1], "stage")) {
        const char *marker = "Documents/b0-ready.txt";
        if (!exists(marker)) return 4;
        FILE *fp = fopen("../se/NanoOnSE.app/b0-build.txt", "rb");
        uint64_t h = 0;
        uint32_t n = 0;
        require(fp && fread(buf, 1, sizeof(buf), fp) == 37 &&
                !afc_file_open(afc, marker, AFC_FOPEN_RDONLY, &h) &&
                !afc_file_read(afc, h, checkbuf, 38, &n) && n == 37 &&
                !memcmp(buf, checkbuf, 37) && !afc_file_close(afc, h),
                "build marker mismatch");
        fclose(fp);
    }
    if (!strcmp(argv[1], "stage")) {
        require(exists("Documents") && !exists(dest) && !exists(staging),
                "app directory exists or Documents unavailable; nothing overwritten");
        require(!afc_make_directory(afc, staging), "cannot create staging directory");
        send_file("gid.tab");
        send_file("N31.bootloader.rb3");
        send_file("nand.n7pg");
        send_file("vrom_skip2.bin");
        char flag[160];
        snprintf(flag, sizeof(flag), "%s/b0", staging);
        uint64_t fd = 0;
        require(!afc_file_open(afc, flag, AFC_FOPEN_WRONLY, &fd) && !afc_file_close(afc, fd)
                && !exists(dest) && !afc_rename_path(afc, staging, dest), "cannot publish");
        puts("4 files verified, B0 enabled");
    } else if (!strcmp(argv[1], "status")) {
        fetch("b0-jit.json");
        fetch("b0-tcti.json");
    } else if (!strcmp(argv[1], "collect")) {
        const char *suffix[] = {".json", "-home.png", "-page2.png", "-settings.png",
                                "-scrolled.png", "-timeout.png"};
        int count = 0;
        for (int i = 0; i < 2; i++) {
            for (size_t j = 0; j < sizeof(suffix)/sizeof(*suffix); j++) {
                char name[80];
                snprintf(name, sizeof(name), "b0-%s%s", i ? "tcti" : "jit", suffix[j]);
                count += fetch(name);
            }
        }
        require(count, "no B0 results");
        printf("collected %d files\n", count);
    }
    plist_free(reply);
    afc_client_free(afc);
    house_arrest_client_free(ha);
    idevice_free(dev);
    return 0;
}
