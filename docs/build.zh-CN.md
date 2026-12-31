[返回 Anachronano](../README.zh-CN.md)

[English](build.md) | 简体中文

# 构建指南

只想装现成的 App，请看 README 里的[安装发布版](../README.zh-CN.md#安装发布版)。本页讲如何自己构建。

所有构建产物都输出到 `build/`。首次运行 `./anachronano build` 时，脚本会自动下载上游开源源码（QEMU 8.2.7、libffi、PCRE2、GLib 和 Pixman）到 `build/cache/` 并给 QEMU 打补丁。

## macOS 前置依赖

安装 Xcode（只编译 macOS 版时安装 Command Line Tools 即可）和以下 Homebrew 软件包：

```sh
brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc xcodegen
./anachronano doctor
```

只有生成 nano 6G 启动文件时才需要 `arm-none-eabi-gcc`。构建 iOS 27 外壳需要 `xcodegen`。

## 构建目标

| 命令 | `make` 目标 | 产物 |
| --- | --- | --- |
| `./anachronano doctor` | `make doctor` | 检查工具链、Xcode SDK 和磁盘剩余空间 |
| `./anachronano build macos` | `make macos` | `build/macos/bin/qemu-system-arm` 和 `build/macos/Anachronano.app` |
| `./anachronano build ios-se` | `make ios-se` | `build/se/NanoOnSE.tipa`（TrollStore）、`build/se/NanoOnSE.ipa`（LiveContainer / 侧载，JIT + TCTI 双后端，iOS 15–27），以及 `build/se/NanoOnSE.deb`（rootless，供 TrollStore Lite 或 Sileo 使用） |
| `./anachronano build ios-27` | `make ios-27` | iOS 26 及以上的 `build/ios27/Anachronano-iOS27.ipa` 和 `.tipa`：3D 机身、复刻、固件、同步和文件。需要 Xcode 和 `xcodegen`。若存在 `firmware/nano7/iPod_1.1.2_39A10023.ipsw` 或 `firmware/nano6/iPod_1.2_36B10147.ipsw`，或设置了 `NANO7_IPSW` / `NANO6_IPSW`，复刻素材从该镜像生成；nano 6G 的素材也可以从 `firmware/nano6/rsrc.fat16` 生成。 |
| `./anachronano build touch4` | `make touch4` | `build/NanoOnTouch4.app`、`qemu-system-arm-nrun`、`pixosync` 和辅助程序 |
| `./anachronano test` | `make test` | 主机单元测试与 Python 语法检查 |

`./anachronano build macos`、`ios-se` 和 `ios-27` 可以加 `--clean` 从头重新编译。

## 安装到 iOS 设备

自己构建出来的安装包和 Releases 页面上的同名。按你的设备选择安装方式：

| 方式 | 使用的安装包 | 说明 |
| --- | --- | --- |
| **LiveContainer**（未越狱 iOS 15–27 推荐） | iOS 26 及以上用 `build/ios27/Anachronano-iOS27.ipa`，iOS 15–27 用 `build/se/NanoOnSE.ipa` | 导入 `.ipa`。iOS 26 及以上把固件放进 `NanoQEMU`（7G）或 `NanoQEMU6`（6G）。SE 包使用 `nano` 和 `nano6`。 |
| **TrollStore**（iOS 14–17.0 或兼容环境） | `build/se/NanoOnSE.tipa`（自动 JIT）或 `build/ios27/Anachronano-iOS27.tipa`（默认 TCTI；开发签名版本可通过 StikDebug 使用 JIT） | 永久签名安装，`NanoOnSE.tipa` 自动启用 JIT |
| **SideStore / AltStore / Sideloadly / Feather** | `build/ios27/Anachronano-iOS27.ipa`（或 `build/se/NanoOnSE.ipa`） | 用普通 Apple ID 即可签装；未开 JIT 时 `NanoOnSE.ipa` 会自动安全回落到 TCTI，不闪退 |
| **Xcode / `devicectl`** | `./anachronano build ios-27 --udid <设备 UDID>` → 安装 `build/ios27/AnachronanoPhone.app` | 可选的本地开发安装方式 |

装好 Anachronano App 后，把固件复制到“文件 › 我的 iPhone › Anachronano › `NanoQEMU`”（7G）或 `NanoQEMU6`（6G）。SE App 叫 Nano，使用“文件 › 我的 iPhone › Nano › `nano`”和 `nano6`。

### iPod touch 4（armv7，iOS 5.1）

这台设备没有现成安装包。你需要一台已越狱并带 OpenSSH 的 iPod touch 4、旧版 armv7 SDK、本地编译的 QEMU 8.2.7，以及用你自己解密的 RetailOS 生成的跳转表。

touch 4 构建从 `build/touch4-cross/` 读取这些内容：

- `sdk/`：armv7 iPhoneOS SDK（例如 Theos 的 `iPhoneOS9.3.sdk`），也可以设置 `SDK=/path/to/sdk`。
- pcre2、libffi、glib 和 pixman 的 armv7 静态库；
- `qemu-8.2.7/`，其中 `build-ios/` 已配置好；
- `tc/armv7-ios-gcc`，编译辅助程序用的交叉编译器包装；
- `compat/cache.o`。

`tools/medialib/build.sh` 读取的是 `IOS_SDK`，不是 `SDK`。如果把 `SDK` 指到别的目录，也要把 `IOS_SDK` 设为同一目录。

1. 用你自己解密的 RetailOS 映像生成 native-run 跳转表：
   - nano 7G：运行 `tools/native-run/mksites.py`、`mkfuncs.py` 和 `mkiram.py` → `tools/native-run/data/nrun-sites.txt` 和 `nrun-hints.bin`。
   - nano 6G：运行 `tools/native-run/mknano6sites.py` → `tools/native-run/data/n6-sites.txt` 和 `n6-hints.bin`。
2. 运行 `./anachronano build touch4`，生成 `build/touch4-cross/qemu-system-arm-nrun`、辅助程序 `mbxgpu`、`mediadec` 和 `videodec`、`build/medialib/pixosync`，以及 `build/NanoOnTouch4.app`。
3. 把固件放进 App 数据目录：`build/firmware/nano7/out/` 的内容放进 `Documents/nano`，`build/firmware/nano6/out/` 的内容放进 `Documents/nano6`。缺文件时 App 会提示缺哪几个。
4. 经 SSH 安装：
   ```sh
   ./tools/install-device.sh 2222          # 默认端口 2222；先用 iproxy 2222 22 转发设备的 22 端口
   ./tools/native-run/install-app.sh native
   ```
   `install-device.sh` 会把 App 传到 `/Applications/NanoOnTouch4.app`，并**在设备上**用设备自带的 `/usr/bin/ldid` 给 `NanoOnTouch4` 签名。iOS 5.1 只认旧的 SHA-1 代码目录，用新版 Mac 上的 `codesign` 或较新的 `ldid` 签出来的二进制一启动就退出。`install-app.sh` 把 `qemu-system-arm-nrun`、`mbxgpu`、`mediadec`、`videodec`、`pixosync` 和跳转表传到 `/var/mobile/nanoontouch4/pixo-native`；它读取 `build/touch4-cross/device.sh`，这是需要你自己准备的、经 SSH 在设备上执行一条命令的小包装脚本。
5. 在设备的主屏幕上打开 **Nano**（bundle ID `me.aaron.nanoontouch4`）。如果设备上已经有 `/var/mobile/nanoontouch4/sblaunch`（由 `tools/touch4-shot/sblaunch.c` 编译），也可以通过 SSH 运行 `/var/mobile/nanoontouch4/sblaunch me.aaron.nanoontouch4` 启动。

如果手动替换 App 二进制，把 `ios/NanoOnTouch4.entitlements` 传到设备上，再用设备自带的 `/usr/bin/ldid` 重新签名：

```sh
# 以下命令在设备上运行，entitlements 文件已放在 /tmp/NanoOnTouch4.entitlements
/usr/bin/ldid -S/tmp/NanoOnTouch4.entitlements /Applications/NanoOnTouch4.app/NanoOnTouch4
chmod 755 /Applications/NanoOnTouch4.app/NanoOnTouch4
```
