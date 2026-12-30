# Licenses

English | [简体中文](README.zh-CN.md)

Original code in this repository uses the MIT license in [LICENSE](../LICENSE), except for the parts listed below. Each part keeps its own license.

| Part | Files | License | Notes |
| --- | --- | --- | --- |
| QEMU nano 7G and 6G machines and QEMU hooks | `src/coldboot-machine-20261201/` (except `hashab/` and `minimp3.h`), `src/coldboot-patches/`, `tools/native-run/src/`, `tools/native-run/qemu-hooks.py`, `tools/native-run/qemu-hooks.patch`, `tools/se/nano7_iosapp.*`, `tools/se/apply-se.py`, `ios/qemu_inproc.c` | [GPL 2.0 or later](GPL-2.0-or-later.txt) | File headers carry `SPDX-License-Identifier: GPL-2.0-or-later`. The nano 7G model started from [NanoEmu](https://github.com/tenspav/NanoEmu) by tenspav, built on QEMU. |
| QEMU itself | Not included | [GPL 2.0](GPL-2.0-or-later.txt) | Downloaded from [qemu.org](https://www.qemu.org) (version 8.2.7) by `./anachronano build`. |
| Files marked GPL in their headers | `ios/pimtext.m`, `ios/pimtext.h`, `tools/medialib/pixosync.c`, `tools/medialib/film.c`, `tools/medialib/film.h`, `tools/medialib/test/pim/nano.c`, `tools/native-run/mediadec.c`, `tools/native-run/videodec.c`, `tools/native-run/lcdtest/filmtest.c` | GPL 2.0 or later | As stated in each file header. |
| hashab | `src/coldboot-machine-20261201/hashab/` | Public domain ([Unlicense](hashab-Unlicense.txt)) | `hashab/edonr.c` is Copyright (c) 2011 Aleksey Kravchenko under the ISC-style license in its header. |
| minimp3 | `src/coldboot-machine-20261201/minimp3.h` | Public domain (CC0 1.0) | From [lieff/minimp3](https://github.com/lieff/minimp3). |
| UTM TCTI interpreter | `tools/se/tcti/` | [MIT](UTM-TCTI-MIT.txt) | Copyright (c) 2021 Kate Temkin. |
| n7airpods | Derived parts in `ios/airpods/` | [MIT](n7airpods-MIT.txt) | Copyright (c) 2026 Danilo Fragoso. See `ios/airpods/NOTICE.md`. |
| ipodsync artwork atoms | `tools/medialib/art_atoms.h` | [MIT](ipodsync-MIT.txt) | Copyright (c) 2026 Alex Buldiei. See `tools/medialib/NOTICE.md`. |
| music-sync bundled libraries | `tools/music-sync/third_party/`, `tools/music-sync/hashab/` | SQLite and stb_image: public domain. miniz: MIT. HashAB: Unlicense. | Copied from the nano 7 music-sync tree used to rebuild the nano library. |
| music-sync remainder | `tools/music-sync/csrc/` | No license stated yet | The upstream nano7-untethered README says the rest of music-sync states no license yet. |

Not included in this repository: Apple firmware, iPod nano disk images, NanoApps ([nfzerox/NanoApps](https://github.com/nfzerox/NanoApps)), wInd3x ([freemyipod/wInd3x](https://github.com/freemyipod/wInd3x)), and other community packages listed in [docs/ecosystem.md](../docs/ecosystem.md).
