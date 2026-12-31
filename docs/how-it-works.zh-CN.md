[返回 Anachronano](../README.zh-CN.md)

[English](how-it-works.md) | 简体中文

# 工作原理

Anachronano 在 QEMU 硬件模型上运行 Apple 原厂 iPod nano 7G（Pixo OS 1.1.2）和 6G（Pixo OS 1.2）固件。

## 启动流程

1. 启动 ROM：nano 7G 的 `vrom_skip2.bin` 初始化芯片并校验引导程序；nano 6G 的 `n6g_bootrom.bin` 通过模拟 USB DFU 载入 `bootloader-fs.dec`。
2. 引导程序：nano 7G 的 `N31.bootloader.rb3` 从 NAND 载入 RetailOS 1.1.2；nano 6G 的 `bootloader-fs.dec` 把 `osos.dec` 读入内存并启动 RetailOS 1.2。
3. RetailOS：初始化定时器、显示、触控和音频驱动，进入语言选择与主屏幕。

存档让下一次启动直接恢复。macOS App 把存档放在 `~/Library/Application Support/Anachronano/`：nano 6G 用 `state`，nano 7G 用 `state7`。在源码目录运行 `./anachronano run` 时，`state` 和 `state7` 放在 `tools/nano6-desktop/`。iOS 上每个机型各自保存：Nano App 用 `Documents/nano/st` 和 `Documents/nano6/st`，Anachronano App 用 `NanoQEMU/state`（nano 7G）和 `NanoQEMU6/state-osos`（nano 6G）。

## 硬件模型

`src/coldboot-machine-20261201/` 包含两个 QEMU ARM 机器模型（GPL-2.0-or-later，基于 [NanoEmu](https://github.com/tenspav/NanoEmu)）。nano 7G 用的是 S5L8740；上游 NanoEmu 把它写成 S5L8747，而 S5L8747 其实是 [Lightning Video Adapter](https://mjtsai.com/blog/2019/08/01/lightning-video-adapters/) 的芯片。

| 模块 | nano 7G（`nano7`，S5L8740） | nano 6G（`nano6`，S5L8723） |
| --- | --- | --- |
| 处理器 | ARMv7-A（以 Cortex-A7 代替 Cortex-A5） | ARM1176JZF-S |
| 显示 | 240×432 LCD | 240×240 LCD，四方向旋转，背光调光 |
| 触控与按键 | 电容触控、按键、加速度计 | 6×6 双指触控、音量加减、睡眠/唤醒 |
| 存储 | FMC/PPN NAND + 内存写时复制层 | mmap FMSS NAND（`N6ND0001` / `N6NZ0001`）+ `.idx` 索引 + 稀疏写时复制层 |
| 加解密与媒体 | AES/GID 表、PKE、I2S 音频、MBX GPU、视频解码 | I2S 音频、ADSP AAC/MP3、MBX 2D/3D GPU |

两个 64 位 iOS App 都把两台机器编入同一个二进制：iOS 15–27 用 NanoOnSE，iOS 26 及以上用 Anachronano。每个机型有自己的数据目录：Nano App 用 `Documents/nano/` 和 `Documents/nano6/`，Anachronano App 用 `NanoQEMU/` 和 `NanoQEMU6/`。切换机型会保存当前状态并关闭 App，重新打开后才启动另一个机型。

## 执行后端

| 设备 | 执行方式 | 原因 |
| --- | --- | --- |
| iPod touch 4（ARMv7） | 用户态原生执行（`tools/native-run/`）+ QEMU 处理特权指令与外设 | 与 RetailOS 同为 32 位 ARMv7；`mbxgpu`、`mediadec`、`videodec` 把图形与音视频解码交给 iOS 5 框架 |
| iPhone SE（iOS 15–27，arm64） | QEMU TCG JIT 或 TCTI 解释器（启动时选择） | iOS 15 及以后不再支持 32 位代码；系统允许可执行内存时用 JIT（TrollStore／越狱），否则用 TCTI |
| iOS 26 及以上的 iPhone（arm64，在 iPhone 18 Pro 上测量） | 默认 TCTI 线程解释器；开发签名版本可通过 StikDebug 使用 JIT | 无需越狱和 JIT 权限 |

## iOS Subsystem for Pixo OS

在 iOS 15 及以上，NanoOnSE 和 Anachronano App 通过共享内存（`link.shm` / `link6.shm`、`audio.shm`）和 iOS 官方框架（`MediaPlayer`、`PhotosUI`、`Contacts`、`EventKit`、`CoreMotion`、`UserNotifications`、`AVFoundation`）把 Pixo OS 接入宿主系统：

| 联动项 | nano 7G（Pixo OS 1.1.2） | nano 6G（Pixo OS 1.2） |
| --- | --- | --- |
| 音量、亮度、亮屏休眠 | 与 iOS 双向同步 | 通过 Dialog PMU 音量键和背光 DAC 双向同步 |
| 电量与充电状态 | 状态栏同步 iOS 电量与充电图标 | 同步 iOS 电量电压曲线与外部供电位到 PMU ADC |
| 时钟与系统设置 | 宿主时钟 + 双向同步时区、24 小时制、单声道、字幕、英里/公里、计时器与秒表 | 宿主本地时钟 + 时区偏移自动同步 |
| 音频、锁屏与 AirPods | 锁屏/控制中心播放卡片（歌名、艺人、封面、进度）、线控切歌、Apple Music 代播与接续播放 | 实时音频输出、锁屏与控制中心播放状态 |
| 音乐、照片与视频 | 通过虚拟 FAT（`NANO7_MEDIA`）挂载曲库、播放列表、封面、照片与视频 | 打包已签名的 `volume.fat`（音乐、封面、照片）并热重载 |
| 语音备忘录与体能训练 | 实时麦克风输入；自动导出 `.m4a` 录音与 `.xml` 运动记录到“文件”；50 Hz CoreMotion 加速度计 | 从 `nand.n6ov` 自动导出 `.m4a` 录音与 `.xml` 运动记录到“文件” |
| 通讯录、日历、提醒事项、备忘录 | 通过 `CNContactStore`、`EKEventStore` 以及“文件”里的 `Nano Notes` 文件夹双向同步（写回默认关闭） | nano 6G 原厂固件无这些应用 |

在 iPod touch 4（iOS 5.1）上，`pixosync` 只读打开 iOS 媒体库数据库副本（不直接修改原库），把 Pixo OS 所需的数据库、封面和缩略图写入虚拟 iPod 磁盘。在 Pixo OS 内产生的修改先进入队列，仅在用户开启写回后同步回系统。
