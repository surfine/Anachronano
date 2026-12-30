# 许可

[English](README.md) | 简体中文

本仓库的原创代码采用 [LICENSE](../LICENSE) 中的 MIT 许可，以下列出的部分除外。每一部分保留各自原有的许可。

| 部分 | 文件 | 许可 | 说明 |
| --- | --- | --- | --- |
| QEMU nano 7G 与 6G 机器模型及 QEMU 钩子 | `src/coldboot-machine-20261201/`（`hashab/` 和 `minimp3.h` 除外）、`src/coldboot-patches/`、`tools/native-run/src/`、`tools/native-run/qemu-hooks.py`、`tools/native-run/qemu-hooks.patch`、`tools/se/nano7_iosapp.*`、`tools/se/apply-se.py`、`ios/qemu_inproc.c` | [GPL 2.0 或更新版本](GPL-2.0-or-later.txt) | 文件头标有 `SPDX-License-Identifier: GPL-2.0-or-later`。nano 7G 机器模型源自 tenspav 基于 QEMU 的 [NanoEmu](https://github.com/tenspav/NanoEmu)。 |
| QEMU 本身 | 未包含 | [GPL 2.0](GPL-2.0-or-later.txt) | 由 `./anachronano build` 从 [qemu.org](https://www.qemu.org) 下载 8.2.7 版本。 |
| 文件头标明 GPL 的文件 | `ios/pimtext.m`、`ios/pimtext.h`、`tools/medialib/pixosync.c`、`tools/medialib/film.c`、`tools/medialib/film.h`、`tools/medialib/test/pim/nano.c`、`tools/native-run/mediadec.c`、`tools/native-run/videodec.c`、`tools/native-run/lcdtest/filmtest.c` | GPL 2.0 或更新版本 | 以各文件头声明为准。 |
| hashab | `src/coldboot-machine-20261201/hashab/` | 公有领域（[Unlicense](hashab-Unlicense.txt)） | `hashab/edonr.c` 版权归 Aleksey Kravchenko（Copyright (c) 2011），适用其文件头中的 ISC 式许可。 |
| minimp3 | `src/coldboot-machine-20261201/minimp3.h` | 公有领域（CC0 1.0） | 来自 [lieff/minimp3](https://github.com/lieff/minimp3)。 |
| UTM TCTI 解释器 | `tools/se/tcti/` | [MIT](UTM-TCTI-MIT.txt) | Copyright (c) 2021 Kate Temkin。 |
| n7airpods | `ios/airpods/` 中源自它的部分 | [MIT](n7airpods-MIT.txt) | Copyright (c) 2026 Danilo Fragoso。见 `ios/airpods/NOTICE.md`。 |
| ipodsync 封面原子 | `tools/medialib/art_atoms.h` | [MIT](ipodsync-MIT.txt) | Copyright (c) 2026 Alex Buldiei。见 `tools/medialib/NOTICE.md`。 |
| music-sync 附带的库 | `tools/music-sync/third_party/`、`tools/music-sync/hashab/` | SQLite 与 stb_image：公有领域。miniz：MIT。HashAB：Unlicense。 | 从用于重建 nano 曲库的 nano 7 music-sync 目录复制。 |
| music-sync 其余部分 | `tools/music-sync/csrc/` | 尚未声明许可 | 上游 nano7-untethered 的 README 写明 music-sync 其余部分尚未声明许可。 |

本仓库不包含 Apple 固件、iPod nano 磁盘映像、NanoApps（[nfzerox/NanoApps](https://github.com/nfzerox/NanoApps)）、wInd3x（[freemyipod/wInd3x](https://github.com/freemyipod/wInd3x)），以及 [docs/ecosystem.zh-CN.md](../docs/ecosystem.zh-CN.md) 中列出的其他社区项目二进制文件。
