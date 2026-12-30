<h1 align="center">Anachronano</h1>

<p align="center"><b>在 iOS 和 macOS 上运行原厂 iPod nano 7G 与 6G 固件</b></p>

<p align="center">
  <a href="LICENSE"><img alt="MIT 许可" src="https://img.shields.io/badge/license-MIT-555"></a>
  <a href="LICENSE"><img alt="QEMU 部分：GPL-2.0-or-later" src="https://img.shields.io/badge/qemu-GPL--2.0--or--later-555"></a>
</p>

<p align="center"><a href="README.md">English</a> | <b>简体中文</b></p>

<p align="center">
  <img src="docs/hero.jpg" width="820" alt="黑色皮革上的三台设备：左边是真机 iPod nano 7G，中间是运行 nano 主屏的白色 iPhone SE，右边是在 nano 音乐播放器里放歌的黑色 iPod touch 4">
  <br>
  <sub>左：真机 iPod nano 7G。中、右：运行原厂 nano 固件的 iPhone SE 与 iPod touch 4。</sub>
</p>

Anachronano 在 macOS 和 iOS 上运行 Apple 原厂 iPod nano 7G（Pixo OS 1.1.2）和 iPod nano 6G（Pixo OS 1.2）固件。

如果只想在 iPhone 或 Apple Watch 上听音乐，可以从 App Store 下载 [ClioPod](https://apps.apple.com/us/app/cliopod/id6849781247)，无需准备固件。

## 快速开始

你需要一台 Mac、一台你自己的真机 iPod nano 6G 或 7G（仅需进入 DFU 模式解密 Apple 官方固件，不会修改或清空你的 iPod 数据），以及 [wInd3x](https://github.com/freemyipod/wInd3x)。

1. 在 Mac 上安装构建依赖：
   ```sh
   brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc
   ```
2. 运行交互式向导。它会自动下载 Apple 官方固件、提示如何按键进入 DFU 模式、通过 USB 自动检测 DFU、完成解密并生成启动目录：
   ```sh
   ./anachronano setup
   ```
3. 编译并在 macOS 上启动：
   ```sh
   ./anachronano build macos
   ./anachronano run --model nano6    # 或 --model nano7
   ```

想在 iPhone 上运行，执行 `./anachronano build ios-27`（iOS 27）或 `./anachronano build ios-se`（iOS 15–27 的 SE 包），通过 **LiveContainer**、**TrollStore**、**SideStore**、**AltStore** 或 **Sideloadly** 安装，再把向导输出的固件放进 App 的文件目录。iOS 27 使用 `NanoQEMU` 和 `NanoQEMU6`。SE 和 iPod touch 4 使用 `nano` 和 `nano6`。

详细的 DFU 按键图解与常见问题见[准备固件与 DFU 指南](docs/what-you-need.zh-CN.md)。

## 支持的平台

| 平台 | 安装方式 | 支持机型 | 性能 |
| --- | --- | --- | --- |
| macOS（Apple Silicon / Intel） | `./anachronano run` 或 `build/macos/Anachronano.app` | nano 6G、nano 7G | 未在统一源码树上重测 |
| iPod touch 4（iOS 5.1） | 越狱 + SSH（`./anachronano build touch4`） | nano 6G、nano 7G | 未在统一源码树上重测 |
| iPhone SE 第一代（iOS 15.8.8） | TrollStore（`NanoOnSE.tipa`） | nano 7G、nano 6G | 未在统一源码树上重测 |
| iPhone 18 Pro（iOS 27） | LiveContainer / SideStore / AltStore（`Anachronano-iOS27.ipa`）或 TrollStore（`.tipa`） | nano 7G、nano 6G | 未在统一源码树上重测 |

## 主要功能

- 共用 iOS 数据：Pixo OS 读取 iOS 中的音乐、播放列表、视频、照片、语音备忘录、Nike + iPod 体能训练、通讯录、日历、提醒事项、备忘录、时钟和部分设置；开启写回后双向同步。
- 虚拟 iPod 文件在 Files 里管理，和 Sync 分开。iOS 27 是“更多 › Files”。iPhone SE 和 iPod touch 4 是“控制 › 文件”。可以浏览、导入、导出、删除，切换 `.nanoapp` 和 `.autoboot`，再应用到虚拟磁盘。
- Sync 负责音乐、照片、视频、通讯录、日历、提醒事项、备忘录、录音和计时。
- 社区插件槽位：内置槽位与自定义 `plugins/*.json` 支持 [NanoApps](https://github.com/nfzerox/NanoApps)、[napps.store](https://napps.store/#featured)、[Themer](https://github.com/ZanuZoss/Themer)、[iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano)、[watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) 和 [OSoniPodNano](https://github.com/Shimku/OSoniPodNano)。

## 已知限制

- 收音机可以打开，但收不到信号。
- 播放视频时可能会掉帧。
- 通讯录、日历、提醒事项和备忘录中的中文显示为拼音，省略重音和表情符号；通讯录只能在 iOS 中删除。
- 未测试真机 AirPods，也未测试通过 USB 与 iTunes 或 Finder 同步。
- 没有 App Store 版本。
- 本仓库不含 Apple 固件、磁盘映像或第三方自制 App。

## 文档

| 页面 | 内容 |
| --- | --- |
| [准备固件与 DFU 指南](docs/what-you-need.zh-CN.md) | 如何进入和退出 DFU 模式、交互式向导与文件存放路径 |
| [构建指南](docs/build.zh-CN.md) | macOS、iPhone SE、iOS 27 和 iPod touch 4 编译步骤 |
| [插件与文件管理](docs/ecosystem.zh-CN.md) | 管理虚拟 iPod 文件与编写自定义插件描述 |
| [工作原理](docs/how-it-works.zh-CN.md) | 架构、QEMU 机器模型与 iOS 子系统 |
| [许可](licenses/README.zh-CN.md) | MIT、GPL-2.0-or-later 与第三方声明 |

## 致谢

- [tenspav](https://github.com/tenspav)（[NanoEmu](https://github.com/tenspav/NanoEmu)，nano 7G 机器模型的 GPL-2.0-or-later 基础）
- [QEMU](https://www.qemu.org)
- [freemyipod](https://github.com/freemyipod)（[wInd3x](https://github.com/freemyipod/wInd3x)，含 gsch 的 S5Late 漏洞利用）
- [nfzerox](https://github.com/nfzerox)（[NanoApps](https://github.com/nfzerox/NanoApps)、[iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano)）
- [napps.store](https://napps.store/#featured)、[Themer](https://github.com/ZanuZoss/Themer)、[watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano)、[OSoniPodNano](https://github.com/Shimku/OSoniPodNano)
- Danilo Fragoso（[n7airpods](https://github.com/danfragoso/n7airpods)，MIT）、Alex Buldiei（ipodsync，MIT）、Kate Temkin（UTM TCTI，MIT）、hashab（公有领域）、[minimp3](https://github.com/lieff/minimp3)（CC0 1.0）

iPod、iPod nano、iPhone 和 iOS 是 Apple Inc. 的商标。本项目与 Apple 无关。

## 许可

原创代码使用 [MIT 许可](LICENSE)。QEMU 机器模型与补丁使用 [GPL-2.0-or-later](licenses/README.zh-CN.md)。
