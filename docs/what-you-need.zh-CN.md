[返回 Anachronano](../README.zh-CN.md)

[English](what-you-need.md) | 简体中文

# 准备固件与 DFU 指南

[Releases](../README.zh-CN.md#安装发布版) 页面提供现成的 App。要得到两款机型可直接启动的固件目录，请按本页说明用你自己拥有的 iPod 解密固件。

本页说明如何用你自己拥有的 iPod 解密 Apple 固件，或从源码构建自己的固件目录。Apple 用芯片内置的硬件密钥加密了 iPod nano 固件，所以你需要把自己的真机 iPod nano 连到 Mac 上一次，由 `./anachronano setup` 读取 64 KiB 启动 ROM 并解密 Apple 官方固件。整个过程只读，不会改动你 iPod 里的音乐和设置。用你自己的 iPod 执行这一流程，解密出的文件留在你自己的设备上。向导不需要[构建指南](build.zh-CN.md)里的那些构建工具（nano 6G 除外，它需要 `arm-none-eabi-gcc`）。

## 开始之前

1. 从 [freemyipod/wInd3x](https://github.com/freemyipod/wInd3x) 下载 `wInd3x`，放到 `build/tools/wInd3x`（或加入 `PATH`）。
2. 准备好数据线并直接插在 Mac 接口上（不要经过 USB 扩展坞）：
   - iPod nano 6G：普通 30-pin 转 USB 数据线。
   - iPod nano 7G：必须用 **USB-A 转 Lightning** 数据线（USB-C 口的 Mac 可接一个 USB-C 转 USB-A 转接头）。USB-C 转 Lightning 线无法在 nano 7G 上正常进入 DFU 模式。

## 交互式向导（推荐）

运行一条命令，按屏幕提示操作即可：

```sh
./anachronano setup
```

向导会询问你的机型，自动下载 Apple 官方固件、通过 USB 实时检测 DFU 状态、结束会抢占 USB 的 macOS Apple Devices 辅助进程、依次执行解密（支持断点续传），最后生成并校验启动目录。

- iPod nano 6G 共需进入 3 次 DFU（全程约 15 分钟）。
- iPod nano 7G 共需进入 4 次 DFU（全程约 20 分钟）。

中途拔线或出错时，重新运行 `./anachronano setup` 即可自动跳过已完成步骤并继续未完成的解密。

## 如何进入 DFU 模式

DFU（设备固件更新）是每台 iPod 内置的底层模式。进入 DFU 后，iPod 屏幕会保持完全黑屏。

### iPod nano 6G（方形触屏）

1. 把 iPod nano 6G 直接插到 Mac 上。
2. 同时按住 **睡眠/唤醒键**（顶部右侧）和 **音量减键**（顶部左侧音量条的右半边）。
3. 不要松手，屏幕会依次出现：黑屏 → Apple 标志 → **第二次黑屏**。
4. 第二次黑屏后再默数 1 秒，然后同时松开两个按键。

### iPod nano 7G（长条触屏，带圆形 Home 键）

1. 用 USB-A 转 Lightning 数据线把 iPod nano 7G 直接插到 Mac 上。
2. 同时按住 **睡眠/唤醒键**（顶部）和 **Home 键**（屏幕下方圆键）。
3. 不要松手，屏幕会依次出现：黑屏 → Apple 标志 → **第二次黑屏**。
4. 第二次黑屏后再默数 1 秒，然后同时松开两个按键。

### 怎么确认进对了

- iPod 屏幕保持全黑。
- 终端里的 `./anachronano setup` 会在 1 秒内显示 `[OK] Detected iPod ... in DFU mode!`。
- 如果屏幕一直停在 Apple 标志，或者出现“连接 iTunes”图标（进入了恢复模式），说明松手太早或太晚。从第 2 步重新按住两个键即可。

## 如何退出 DFU 模式

全部完成后，同时按住那两个键（nano 6G 按 **睡眠/唤醒键 + 音量减键**；nano 7G 按 **睡眠/唤醒键 + Home 键**）约 8 至 10 秒，看到 Apple 标志后松手。iPod 会正常开机，原有数据不变。

## 生成的文件放哪里

`setup` 会生成 `build/firmware/nano7/out/` 和/或 `build/firmware/nano6/out/`。把该目录里的**文件内容**（不是目录本身）复制到对应 App 读取的位置：

| 运行平台 | 文件放哪里 |
| --- | --- |
| macOS App（Releases 下载的或 `./anachronano build macos` 生成的 `Anachronano.app`） | `~/Library/Application Support/Anachronano/firmware/`：把 nano 7G 和 nano 6G 的文件都放进这一个目录，可以是 `NanoQEMU/` 和 `NanoQEMU6/`，也可以直接放文件。然后打开 App 选择机型。存档保存在 `~/Library/Application Support/Anachronano/state7` 和 `state`。 |
| 在源码目录里运行 `./anachronano run` | 不用复制，它直接读取 `build/firmware/nano7/out/` 和 `build/firmware/nano6/out/`。 |
| iOS 27.1 及以上的 iPhone，Anachronano App | nano 7G：文件 › 我的 iPhone › Anachronano › `NanoQEMU`；nano 6G：文件 › 我的 iPhone › Anachronano › `NanoQEMU6`。 |
| iPhone SE，Nano App | nano 7G：文件 › 我的 iPhone › Nano › `nano`；nano 6G：文件 › 我的 iPhone › Nano › `nano6`。 |
| iPod touch 4（从源码构建） | nano 7G：App 数据目录里的 `Documents/nano`；nano 6G：`Documents/nano6`（缺文件时 App 会提示缺哪几个）。见[构建指南](build.zh-CN.md)。 |

iPhone 的几行先打开一次 App 并选好对应机型，App 会建好同名目录；如果“文件”里仍然没有，再手动新建一个。文件要直接放进目录里，不要套一层 `out` 文件夹。

## 手动构建（如果你已经有解密好的 `.dec` 文件）

```sh
# iPod nano 6G
./anachronano firmware build --model nano6 \
  --ipsw auto --bootrom /path/to/n6g_bootrom.bin --decrypted /path/to/dec --pack

# iPod nano 7G（可选加 --apps-dir /path/to/apps 预装自制 App）
./anachronano firmware build --model nano7 \
  --ipsw auto --bootrom /path/to/n7g_bootrom.bin --decrypted /path/to/dec
```

这些文件需要有你自己的真机 iPod nano 才能生成；发布版不附带固件。
