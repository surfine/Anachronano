# SPDX-License-Identifier: MIT
"""Restrict the nano 6 EFI loader to the host-selected read-only image."""
from pathlib import Path
import sys
p = Path(sys.argv[1]) / 'semihosting/arm-compat-semi.c'
s = p.read_text()
old_cache = '''        if (n6) {
            static uint8_t *image;
            const size_t capacity = 0x400 + 0x89c2e0;
            ret = -1;
            err = EACCES;
            if (arg1 <= 1 && (g_str_has_suffix(s, "/osos.dec") ||
                              !strcmp(s, "osos.dec") || !strcmp(s, "diag.dec"))) {
                if (!image) {
                    g_autoptr(GMappedFile) file = g_mapped_file_new(n6, false, NULL);
                    if (file && g_mapped_file_get_length(file) >= 0x410) {
                        const uint8_t *d = (void *)g_mapped_file_get_contents(file);
                        size_t len = (size_t)ldl_le_p(d + 12) + 0x400;
                        if (!memcmp(d, "87232.0", 7) && len <= capacity &&
                            len >= 0x410 && len <= g_mapped_file_get_length(file)) {
                            /* Older EFI drivers request the full RetailOS size. */
                            image = g_malloc0(capacity);
                            memcpy(image, d, len);
                            fprintf(stderr, "[nano6] EFI image %s (%zu bytes)\\n", n6, len);
                        }
                    }
                }
                if (image) {'''
new_cache = '''        if (n6) {
            static uint8_t *image;
            static char *image_path;
            const size_t capacity = 0x400 + 0x89c2e0;
            ret = -1;
            err = EACCES;
            if (arg1 <= 1 && (g_str_has_suffix(s, "/osos.dec") ||
                              !strcmp(s, "osos.dec") || !strcmp(s, "diag.dec"))) {
                if (!image || !image_path || strcmp(image_path, n6) != 0) {
                    g_autoptr(GMappedFile) file = g_mapped_file_new(n6, false, NULL);
                    if (file && g_mapped_file_get_length(file) >= 0x410) {
                        const uint8_t *d = (void *)g_mapped_file_get_contents(file);
                        size_t len = (size_t)ldl_le_p(d + 12) + 0x400;
                        if (!memcmp(d, "87232.0", 7) && len <= capacity &&
                            len >= 0x410 && len <= g_mapped_file_get_length(file)) {
                            /* Older EFI drivers request the full RetailOS size. */
                            if (!image) {
                                image = g_malloc0(capacity);
                            } else {
                                memset(image, 0, capacity);
                            }
                            memcpy(image, d, len);
                            g_free(image_path);
                            image_path = g_strdup(n6);
                            fprintf(stderr, "[nano6] EFI image %s (%zu bytes)\\n", n6, len);
                        }
                    }
                }
                if (image) {'''
if 'static char *image_path;' in s:
    sys.exit(0)
if old_cache in s:
    p.write_text(s.replace(old_cache, new_cache, 1))
    sys.exit(0)
if 'NANO6_FIRMWARE' in s:
    sys.exit(0)
a = '    switch (nr) {\n    case TARGET_SYS_OPEN:'
assert s.count(a) == 1
s = s.replace(a, '''    /* nano6_fs only needs a read-only image, seek and diagnostic output.
     * Never allow the guest to choose a host path or run host commands. */
    const char *n6 = getenv("NANO6_FIRMWARE");
    if (n6 && nr != TARGET_SYS_OPEN && nr != TARGET_SYS_READ &&
        nr != TARGET_SYS_SEEK && nr != TARGET_SYS_CLOSE &&
        nr != TARGET_SYS_FLEN && nr != TARGET_SYS_WRITE0) {
        common_semi_cb(cs, -1, EACCES);
        return;
    }

''' + a)
a = '        if (strcmp(s, ":tt") == 0) {'
assert s.count(a) == 1
s = s.replace(a, new_cache + '''
                    ret = alloc_guestfd();
                    staticfile_guestfd(ret, image, capacity);
                    err = 0;
                }
            }
        } else if (strcmp(s, ":tt") == 0) {''')
p.write_text(s)
