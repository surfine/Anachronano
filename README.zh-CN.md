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

Anachronano 在 macOS 和 iOS 上运行 Apple 原厂 iPod nano 7G（Pixo OS 1.1.2）和 iPod nano 6G（Pixo OS 1.2）固件。免费使用，无账号、无广告、无追踪。

如果只想在 iPhone 或 Apple Watch 上听音乐，可以从 App Store 下载 [ClioPod](https://apps.apple.com/us/app/cliopod/id6849781247)，无需准备固件。

## 截图

<p>
  <img src="docs/tour/firmware-home.jpg" width="170" alt="iPhone App 运行原厂 iPod nano 7G 固件，画出 nano 机身和主屏">
  <img src="docs/tour/files.jpg" width="170" alt="虚拟 nano 磁盘的文件页：文件夹列表、套用与从 iPod 重新读取">
  <img src="docs/tour/sync.jpg" width="170" alt="同步页：音乐、照片、视频、联络人、行事历、提醒事项和备忘录的开关，以及录音、计时器与秒表">
  <img src="docs/tour/nano6-home.jpg" width="170" alt="方形屏幕上的 iPod nano 6G 固件主屏">
</p>

<sub>真固件模式下的 nano 7G、文件、同步，以及 nano 6G。全部截自 iPhone App；逐屏讲解见<a href="docs/tour.zh-CN.md">截图走查</a>。</sub>

## 安装发布版

macOS、iPhone 和 iPhone SE 的现成安装包都在 [Releases](https://github.com/surfine/Anachronano/releases/latest) 页面。固件不随包提供：要得到两款机型可直接启动的固件目录，请按[准备固件与 DFU 指南](docs/what-you-need.zh-CN.md)用你自己的 iPod nano 运行一次 `./anachronano setup`。iPod touch 4 只能从源码构建。

按设备安装，并把固件放到对应位置。两个固件目录是 `NanoQEMU`（iPod nano 7G）和 `NanoQEMU6`（iPod nano 6G）。

### macOS（Apple Silicon，macOS 14 及以上）

1. 下载 `Anachronano-macOS.zip`，解压后把 `Anachronano.app` 拖进“应用程序”。
2. 把固件放进 `~/Library/Application Support/Anachronano/firmware/`，把 `./anachronano setup` 生成的目录复制过去：
   ```sh
   mkdir -p ~/Library/Application\ Support/Anachronano/firmware
   cp -R build/firmware/nano7/out ~/Library/Application\ Support/Anachronano/firmware/NanoQEMU
   cp -R build/firmware/nano6/out ~/Library/Application\ Support/Anachronano/firmware/NanoQEMU6
   ```
   App 会从该目录读取 `NanoQEMU`、`NanoQEMU6`，也兼容 `./anachronano setup` 直接放在里面的文件。
3. 打开 Anachronano.app，选择 iPod nano 7G 或 6G。第一次启动需要右键选“打开”，因为 App 只做了本地签名，没有经过公证。

存档放在 `~/Library/Application Support/Anachronano/`。

### iPhone（iOS 26 及以上）

TrollStore 装 `Anachronano-iOS27.tipa`，LiveContainer、SideStore、AltStore 或 Sideloadly 装 `Anachronano-iOS27.ipa`。先打开一次 App 并选好要用的机型，它会在 文件 › 我的 iPhone › Anachronano 里建好 `NanoQEMU`（nano 7G）或 `NanoQEMU6`（nano 6G）。再把固件复制进对应目录：

- nano 7G：把 `build/firmware/nano7/out/` 里的文件复制到 文件 › 我的 iPhone › Anachronano › `NanoQEMU`
- nano 6G：把 `build/firmware/nano6/out/` 里的文件复制到 文件 › 我的 iPhone › Anachronano › `NanoQEMU6`

文件要直接放在这个目录里，不要套一层 `out` 文件夹。

### iPhone SE（iOS 15 至 27）

TrollStore 用 `NanoOnSE.tipa`，LiveContainer、SideStore、AltStore 或 Sideloadly 用 `NanoOnSE.ipa`，也可以装 `NanoOnSE.deb`。App 名称为 Nano。把 `./anachronano setup` 生成的固件目录里的文件复制过去：

- nano 7G：把 `NanoQEMU` 里的文件复制到 文件 › 我的 iPhone › Nano › `nano`
- nano 6G：把 `NanoQEMU6` 里的文件复制到 文件 › 我的 iPhone › Nano › `nano6`

### iPod touch 4（iOS 5.1）

没有现成安装包，需要从源码构建：[构建指南](docs/build.zh-CN.md#ipod-touch-4armv7ios-51)。

### 校验下载

每个发布版都附带 `SHA256SUMS`。在下载文件所在的目录运行：

```sh
shasum -a 256 -c SHA256SUMS
```

## 从源码构建

想直接用现成的 App，见[安装发布版](#安装发布版)。如果想自己解密固件，你需要一台 Mac、一台你自己的真机 iPod nano 6G 或 7G（仅需进入 DFU 模式解密 Apple 官方固件，不会修改或清空你的 iPod 数据），以及 [wInd3x](https://github.com/freemyipod/wInd3x)。

1. 在 Mac 上安装构建依赖：
   ```sh
   brew install pkg-config meson ninja glib pixman arm-none-eabi-gcc xcodegen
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
4. 构建 iPhone 安装包：iOS 26 及以上用 `./anachronano build ios-27`，iOS 15 至 27 用 `./anachronano build ios-se`。按“安装发布版”里的方式安装，再把 `setup` 生成的目录放进 App 的文件目录。

详细的 DFU 按键图解、常见问题和每个目标对应的目录见[准备固件与 DFU 指南](docs/what-you-need.zh-CN.md)。

## 支持的平台与性能

| 平台 | 安装方式 | 支持机型 | 性能 |
| --- | --- | --- | --- |
| macOS（发布版仅 Apple Silicon；Intel 从源码构建） | `Anachronano-macOS.zip`、`build/macos/Anachronano.app` 或 `./anachronano run` | nano 6G、nano 7G | 打包后的 App 能让两款机型启动到主屏 |
| iPhone SE 第一代（iOS 15.8.8） | `NanoOnSE.tipa`、`.ipa` 或 `.deb` | nano 7G、nano 6G | 用 JIT 时从存档启动到主屏约 0.4 秒 |
| iOS 26 及以上的 iPhone（在 iPhone 18 Pro、iOS 27.3 上测量） | `Anachronano-iOS27.tipa` 或 `.ipa` | nano 7G、nano 6G | 空闲占用单核 21–25%；启动 6.4–7.0 秒；翻页与列表 52–60 fps；音乐 38–42 fps；设置首次打开会短暂停顿 |
| iPod touch 4（iOS 5.1） | 从源码构建；越狱 + SSH | nano 7G、nano 6G | 翻页、列表和音乐 40–60 fps；原厂 App 刚打开的一瞬间会短暂掉帧 |

在真机 iPhone 上，Anachronano App 默认走 TCTI 线程解释执行。开发签名安装的版本可以通过 StikDebug 改用 JIT：启动缩短到 3.8–3.9 秒，空闲降到单核 18–19%，设置界面 0.6 秒打开；代价是 Clock 约 45 fps，退出音乐 App 回到主屏会停顿约 2.8 秒。iOS 27 模拟器直接使用 JIT，启动 4.5 秒，空闲 7–8% CPU。

## 主要功能

- 共用 iOS 数据：Pixo OS 读取 iOS 中的音乐、播放列表、视频、照片、语音备忘录、Nike + iPod 体能训练、通讯录、日历、提醒事项、备忘录、时钟和部分设置；开启写回后双向同步。
- 在 App 里管理虚拟 iPod 的文件。Anachronano（iOS 26 及以上）：更多 › 文件，nano 7G 的 App 在更多 › App 里管理。Nano（iPhone SE 和 iPod touch 4）：控制 › 檔案，可以切换 `.nanoapp` 和 `.autoboot`。
- 同步负责音乐、照片、视频、通讯录、日历、提醒事项、备忘录、录音和计时。
- 安装社区扩展包：[NanoApps](https://github.com/nfzerox/NanoApps)、[napps.store](https://napps.store/#featured)、[Themer](https://github.com/ZanuZoss/Themer)、[iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano)、[watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) 和 [OSoniPodNano](https://github.com/Shimku/OSoniPodNano)。侧载的 Anachronano App 从文件页安装项目，并在更多 › App 里打开 napps.store；App Store 版只能从文件页安装项目。Nano App 提供内置槽位，并读取自定义 `plugins/*.json`。详见[插件与文件管理](docs/ecosystem.zh-CN.md)。

## 已知限制

- 收音机可以打开，但收不到信号。
- 播放视频时可能会掉帧。
- 通讯录、日历、提醒事项和备忘录中的中文显示为拼音，省略重音和表情符号；通讯录只能在 iOS 中删除。
- 未测试真机 AirPods，也未测试通过 USB 与 iTunes 或 Finder 同步。
- App Store 版本在 TestFlight 上测试；它用解释器运行固件（不用 JIT），也没有内建的应用浏览器，Replica 画面使用自带素材。
- macOS 下载版仅支持 Apple Silicon，且没有经过公证；Intel Mac 请从源码构建。
- 固件不随包提供：固件目录由 `./anachronano setup` 从你自己的 iPod 生成。

## 固件

`./anachronano setup` 从 Apple 的服务器下载 Apple 公开的固件，并用你自己的 iPod 在 DFU 模式下解密。解密出的文件留在你自己的设备上。

## 文档

| 页面 | 内容 |
| --- | --- |
| [截图走查](docs/tour.zh-CN.md) | iPhone App 的每个主要页面与操作步骤，配实拍截图 |
| [准备固件与 DFU 指南](docs/what-you-need.zh-CN.md) | 如何进入和退出 DFU 模式、交互式向导与固件文件放置位置 |
| [构建指南](docs/build.zh-CN.md) | macOS、iPhone SE、iOS 27 和 iPod touch 4 编译步骤 |
| [排查故障](docs/troubleshooting.zh-CN.md) | 模拟器日志在哪里、每一行什么意思，以及缺文件、黑屏或 JIT 打不开时怎么做 |
| [插件与文件管理](docs/ecosystem.zh-CN.md) | 管理虚拟 iPod 文件与编写自定义插件描述 |
| [工作原理](docs/how-it-works.zh-CN.md) | 架构、QEMU 机器模型与 iOS 子系统 |
| [许可](licenses/README.zh-CN.md) | MIT、GPL-2.0-or-later 与第三方声明 |
| [隐私政策](docs/privacy.zh-CN.md) | App 使用哪些数据，以及数据保存在哪里 |

## 致谢

- [tenspav](https://github.com/tenspav)（[NanoEmu](https://github.com/tenspav/NanoEmu)，nano 7G 机器模型的 GPL-2.0-or-later 基础）
- [QEMU](https://www.qemu.org)
- [freemyipod](https://github.com/freemyipod)（[wInd3x](https://github.com/freemyipod/wInd3x)，含 gsch 的 S5Late 漏洞利用）
- [nfzerox](https://github.com/nfzerox)（[NanoApps](https://github.com/nfzerox/NanoApps)、[iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano)）
- [napps.store](https://napps.store/#featured)、[Themer](https://github.com/ZanuZoss/Themer)、[watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano)、[OSoniPodNano](https://github.com/Shimku/OSoniPodNano)
- Danilo Fragoso（[n7airpods](https://github.com/danfragoso/n7airpods)，MIT）、Alex Buldiei（ipodsync，MIT）、Kate Temkin（UTM TCTI，MIT）、hashab（公有领域）、[minimp3](https://github.com/lieff/minimp3)（CC0 1.0）

iPod、iPod nano、iPhone 和 iOS 是 Apple Inc. 的商标。

## 许可

原创代码使用 [MIT 许可](LICENSE)。QEMU 机器模型与补丁使用 [GPL-2.0-or-later](licenses/README.zh-CN.md)。
