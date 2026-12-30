[返回 Anachronano](../README.zh-CN.md)

[English](build.md) | 简体中文

# 构建指南

所有构建产物都输出到 `build/`。首次运行 `./anachronano build` 时，脚本会自动下载上游开源源码（QEMU 8.2.7、libffi、PCRE2、GLib 和 Pixman）到 `build/cache/` 并给 QEMU 打补丁。

## macOS 前置依赖

安装 Xcode（只编译 macOS 版时安装 Command Line Tools 即可）和以下 Homebrew 软件包：

```sh
brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc
./anachronano doctor
```

只有生成 nano 6G 启动文件时才需要 `arm-none-eabi-gcc`。

## 构建目标

| 命令 | `make` 目标 | 产物 |
| --- | --- | --- |
| `./anachronano doctor` | `make doctor` | 检查工具链、Xcode SDK 和磁盘剩余空间 |
| `./anachronano build macos` | `make macos` | `build/macos/bin/qemu-system-arm` 和 `build/macos/Anachronano.app` |
| `./anachronano build ios-se` | `make ios-se` | `build/se/NanoOnSE.tipa`（TrollStore）和 `build/se/NanoOnSE.ipa`（LiveContainer / 侧载，JIT + TCTI 双后端，iOS 15–27） |
| `./anachronano build ios-27` | `make ios-27` | `build/ios27/Anachronano-iOS27.ipa`（LiveContainer / SideStore / AltStore）和 `.tipa`（TrollStore），纯 TCTI，iOS 15–27；可选 `--udid <UDID>` 进行 Xcode 开发签名 |
| `./anachronano build touch4` | `make touch4` | `build/NanoOnTouch4.app`、`qemu-system-arm-nrun`、`pixosync` 和辅助程序 |
| `./anachronano test` | `make test` | 主机单元测试与 Python 语法检查 |

加上 `--clean` 可清理缓存重新编译。

## 安装到 iOS 设备

### iPhone（iOS 15 至 iOS 27）

按你的设备选择安装方式：

| 方式 | 使用的安装包 | 说明 |
| --- | --- | --- |
| **LiveContainer**（未越狱 iOS 15–27 推荐） | `build/ios27/Anachronano-iOS27.ipa`（若搭配 StikDebug 开启 JIT 可用 `build/se/NanoOnSE.ipa`） | 直接导入 `.ipa` 到 LiveContainer，不占 3 个侧载名额，无需 Xcode；把固件目录放进该应用在 LiveContainer 内的数据目录 `Documents/nano/`（7G）或 `Documents/nano6/`（6G） |
| **TrollStore**（iOS 14–17.0 或兼容环境） | `build/se/NanoOnSE.tipa`（自动 JIT）或 `build/ios27/Anachronano-iOS27.tipa`（纯 TCTI） | 永久签名安装，`NanoOnSE.tipa` 自动启用 JIT |
| **SideStore / AltStore / Sideloadly / Feather** | `build/ios27/Anachronano-iOS27.ipa`（或 `build/se/NanoOnSE.ipa`） | 用普通 Apple ID 即可签装；未开 JIT 时 `NanoOnSE.ipa` 会自动安全回落到 TCTI，不闪退 |
| **Xcode / `devicectl`** | `./anachronano build ios-27 --udid <设备 UDID>` → `build/ios27/NanoOnSE.app` | 可选的本地开发签名方式 |

装好后，把准备好的固件目录复制到“文件 › Nano › `nano`”（7G）或“文件 › Nano › `nano6`”（6G）（LiveContainer 用户放入对应容器的数据目录）。

### iPod touch 4（armv7，iOS 5.1）

将旧版 armv7 iPhoneOS SDK（例如 Theos 的 `iPhoneOS9.3.sdk`）放到 `build/touch4-cross/sdk`（或设置 `SDK=/path/to/sdk`），并在 `build/touch4-cross/` 放入 pcre2、libffi、glib 和 pixman 的 armv7 静态库。

1. 用你自己解密的 RetailOS 映像生成 native-run 跳转表：
   - nano 7G：运行 `tools/native-run/mksites.py`、`mkfuncs.py` 和 `mkiram.py` → `tools/native-run/data/nrun-sites.txt` 和 `nrun-hints.bin`。
   - nano 6G：运行 `tools/native-run/mknano6sites.py` → `tools/native-run/data/n6-sites.txt` 和 `n6-hints.bin`。
2. 运行 `./anachronano build touch4`。
3. 通过 `tools/install-device.sh` 和 `tools/native-run/install-app.sh` 经 SSH 安装到设备。
