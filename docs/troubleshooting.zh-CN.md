[返回 Anachronano](../README.zh-CN.md)

[English](troubleshooting.md) | 简体中文

# 排查故障

这一页是写给你，也是写给帮你的编程助手的。要交给它，就对它说：

> Read https://raw.githubusercontent.com/surfine/Anachronano/main/docs/troubleshooting.zh-CN.md and find out why the iPod emulator in Anachronano does not work.

这一页讲的是 iOS 26 及以上的 iPhone App，包括 App Store 和 TestFlight 版本。iPhone SE 版（Nano）会把同样的日志写在 文件 › 我的 iPhone › Nano。要自己构建 App 或固件目录，见[构建指南](build.zh-CN.md)和[准备固件与 DFU 指南](what-you-need.zh-CN.md)。

## 从日志开始

App 会把模拟器做过的事写进日志。有这几种拿法：

- 在 App 里：打开模拟器，点**更多（⋯）→ 设置 → 分享日志**，保存文件。如果没有“分享日志”这一项，说明模拟器还没有开始写日志；先看看 nano 屏幕是不是在要固件文件。
- 在“文件”App 里：**我的 iPhone → Anachronano → Emulator Logs**。
- 在 iOS 模拟器里：`xcrun simctl get_app_container booted me.aaronlau.NanoTCTILab data`，然后看 `Documents/Emulator Logs`。

`run.log` 是上一次模拟器启动时写的，`run.prev.log` 是再上一次。每次运行 App，模拟器第一次启动时会把旧的 `run.log` 改名为 `run.prev.log`，再开一份新的。第一行是 iPhone 机型和 iOS 版本，每行开头的时间是本地时间。

日志只说明模拟器做了什么，不说明屏幕显示了什么。要问用户 nano 屏幕上看到了什么，以及出问题前做了什么。

先看这几处：

- `last run ended during: …`：App 在那个步骤中途自己关闭了。
- `start … with …`：启动的是哪台机器、哪个后端。
- `first frame after … s`：屏幕第一次画出画面用了多久。
- `stopped with …`：App 还开着的时候模拟器停了。
- `jit failed: …`：JIT 没启动；冒号后面就是 App 显示的提示。

### 日志里常见的行

| `run.log` 里的行 | 含义 |
| --- | --- |
| `iPhone18,1, iOS 27.3` | iPhone 机型和 iOS 版本。每份日志都以这一行开头。 |
| `start nano7 with jit` | 机型和后端。`jit` 是最快的方式，只有开发签名的版本和模拟器用得上。`interpreter` 和 `threaded` 不使用 JIT，在 App Store 和 TestFlight 版本里是正常的。nano 6G 的行是 `start osos with …`；其他开机模式会写 `disk` 或 `diag`。 |
| `stage: jit boot`、`stage: jit connect`、`stage: jit` | App 正在开启 JIT。如果 App 在这里关闭，下一份日志开头会写 `last run ended during: …` 和这个阶段的名称。 |
| `first frame after 6.4 s` | 从启动机器到 nano 屏幕画出第一幅画面的秒数。读取存档比全新启动快。 |
| `saved and paused` | 正常。App 退到后台或离开模拟器时保存了 iPod。 |
| `paused without saving` | 画面还没画出来，或者不在正常开机模式时，都会这样。 |
| `paused, save failed` | App 退到后台时保存 iPod 失败。再试一次；如果反复出现，带着日志开 issue。 |
| `stopped with 0` 或其他数字 | App 还开着的时候机器停了。nano 屏幕会显示“模拟器已停止。请关闭 App 再重新打开。”关掉 App 再打开；如果反复出现，开 issue。 |
| `jit failed: …` | JIT 没开启。冒号后面就是屏幕上显示的提示。 |
| `jit: starting with builtIn`、`stikDebug`、`external` | 正在用哪种 JIT 方式：App 内建的、通过 StikDebug，或者等待调试器。 |
| `helper: …`、`helper enable: ok` | 内建 JIT 助手的进度和结果。 |
| `last helper: …` | App 关闭前助手最后写的几行。 |
| `[log full]` | 日志到了 4 MB 上限，这一行之后不再记录。 |

如果最新的日志里没有 `start` 这一行，说明 App 没有启动机器：屏幕在要固件文件，或者还停在开启 JIT 的步骤（找 `jit:` 开头的行）。

## 屏幕上要固件文件

nano 屏幕会显示“把这些文件放进‘文件 › 我的 iPhone › Anachronano › NanoQEMU’：”，并列出缺少的文件名。复刻模式不需要固件文件；真固件需要。

| 机型 | 文件夹 | 文件 |
| --- | --- | --- |
| iPod nano 7G | `NanoQEMU` | `vrom_skip2.bin`、`N31.bootloader.rb3`、`gid.tab`、`nand.n7pg` 或 `nand.factory.n7pg` |
| iPod nano 6G | `NanoQEMU6` | `n6g_bootrom.bin`、`bootloader-fs.dec`、`nand-full2.bin`、`osos.dec` |

- 这些目录由 `./anachronano setup` 生成；步骤见[准备固件与 DFU 指南](what-you-need.zh-CN.md)。
- 把 `build/firmware/nano7/out/` 里的文件（nano 6G 是 `build/firmware/nano6/out/`）直接复制进这个目录，不要再套一层 `out` 文件夹。
- `nand.factory.n7pg` 是 setup 生成的出厂映像；第一次启动时 App 会把它复制成 `nand.n7pg`。旧版本安装把文件放在 `nano` 和 `nano6` 里，而不是 `NanoQEMU` 和 `NanoQEMU6`，App 同样会读取。
- nano 6G 的磁盘模式和诊断模式需要的固件文件是 `disk.dec` 或 `diag.dec`，诊断模式还需要 `bootloader-diag.dec`。
- 复制完以后点**再试一次**。

## 屏幕黑着，或者一直转圈

显示“正在启动”并转圈，在画出来之前是正常的。全新启动要几秒；读取存档会更快。

| nano 屏幕显示 | 怎么做 |
| --- | --- |
| 转圈“正在启动”超过一分钟 | 看日志里有没有 `first frame after`，以及 `start` 那一行写的是哪个后端。没有 JIT 的版本会慢一些，但还是会画出来。如果既没有 `first frame` 也没有 `stopped`，关掉 App 再打开一次看；如果还是这样，带着日志开 issue。 |
| “屏幕正在睡眠。”和**唤醒**按钮 | 读到的存档里 nano 本来是睡着的。点**唤醒**（等同于按 Sleep/Wake）。如果屏幕还是黑的，按机身上的 Sleep/Wake 键。 |
| “模拟器已停止。请关闭 App 再重新打开。” | 机器停了（日志里是 `stopped with …`）。关掉 App 再打开。如果反复出现，开 issue。 |
| 整屏黑着，没有任何文字 | 机器还在启动或还没画出来。等几秒，看日志里的 `first frame after`；也可能是 nano 睡着了，按一下机身上的 Sleep/Wake。 |

全新的固件映像第一次启动会出现 nano 自己的语言选择界面。那是固件，不是故障。

## JIT 打不开

只有开发签名的版本能用 JIT。App Store 和 TestFlight 版本没有 JIT 页面，本来就不用 JIT；模拟器始终使用 JIT。`start` 那行写 `interpreter` 或 `threaded` 是正常的。

开发签名的版本在**更多（⋯）→ 设置 → JIT**里设置。各种提示和做法：

| 提示 | 怎么做 |
| --- | --- |
| “这份 App 无法使用 JIT，请改用开发签名重新安装。” | 这份 App 用不了 JIT。不用 JIT 启动，或者换开发签名的构建。 |
| “上次启动 JIT 时 App 意外关闭。” | 上一次运行停在开启 JIT 的阶段；日志开头写着 `last run ended during: …`。点**再次使用 JIT**，或者**不使用 JIT 启动**。 |
| “请先导入配对文件。”、“这个配对文件无法使用，请导入新的配对文件。”或“这个配对文件格式较旧，请用 iloader 创建新的。” | 在 JIT 页面配置配对文件。 |
| “请先连接 LocalDevVPN。”或“JIT 开启超时。请检查 LocalDevVPN 后重试。” | 连接 LocalDevVPN，再试一次。 |
| “请先安装 StikDebug。”、“正在等待 StikDebug…”或“无法打开 StikDebug。” | 安装 StikDebug；它打开时在那里完成配对握手。 |
| “正在等待调试器…” | App 在等带 `universal.js` 的调试器接入。接上它，或者点**不使用 JIT 启动**。 |
| “内存不足，无法开启 JIT。请关闭其他 App 后重试。” | 关掉其他 App 再试。 |
| “无法设置 JIT 内存。请重启 iPhone 后重试。” | 重新启动 iPhone 再试。 |
| “调试器已断开，请重试。”或“调试器没有响应。请使用 StikDebug 并选择 universal.js。” | 重新接入调试器，或者用 StikDebug 配合 `universal.js`。 |

**不使用 JIT 启动**会立即启动模拟器，只是慢一些。

## 模拟器、复刻和真固件

- 新安装会先打开 ClioPod 首页。点**模拟器**卡片（“打开 Replica”）进入上次用过的机身。机身下方的箭头：在复刻里按就回到 ClioPod；在真固件里按，回到进入真固件之前的地方——ClioPod 或者这台机身的复刻。
- 机身下方中间的**复刻** / **真固件**切换决定屏幕显示什么。复刻显示 ClioPod 自己绘制的 nano 屏幕，不需要固件文件；真固件显示原厂固件，需要上面列出的文件。
- **更多（⋯）→ 机型**在 iPod nano 7G 和 6G 之间切换。一次只能运行一种机型：App 会先询问，显示“正在保存并关闭…”，然后关闭。重新打开就会启动另一种机型。
- 如果另一种机型没有固件文件，它的屏幕会要你放进 `NanoQEMU` 或 `NanoQEMU6`。

## 存档、快照和重新启动

- App 退到后台时会保存正在运行的 iPod，日志里是 `saved and paused`。
- **更多（⋯）→ 设置**里有**保存快照**、**恢复快照…**（带上次快照的日期）和**开机模式**。
- “这个模式还没有快照，请先保存快照。”表示当前模式还没有快照，先保存一个。
- “操作失败。请等开机完成后再试一次。”表示模拟器正忙或者还没画出来，等一下再试。
- **更多（⋯）→ 重新启动…**会重启固件。
- 存档在固件目录里：nano 7G 是 `NanoQEMU/state`（手动快照在 `NanoQEMU/state/manual`），nano 6G 是 `NanoQEMU6/state-osos`。nano 6G 上在虚拟 iPod 里做的改动保存在 `state-osos/slot0/nand.n6ov`。
- 如果必须把存档挪开，先关闭 App，把整个固件目录复制到安全的地方，再把存档目录改名或移走。不要删除：nano 6G 的存档里可能有别处都没有的改动。

## 测试用的启动参数

下面这些启动参数只在 Xcode 或模拟器的 DEBUG 构建里有效。写在 bundle ID 后面，例如 `xcrun simctl launch booted me.aaronlau.NanoTCTILab -selfFace clio`。

| 参数 | 作用 |
| --- | --- |
| `-selfFace nano`、`nano6`、`clio` | 从那个界面启动。 |
| `-nanoJIT off`、`builtIn`、`stikDebug`、`external` | 选择 JIT 方式。 |
| `-nanoJITSettings` | 打开 JIT 设置。 |
| `-nanoSheet sync`、`music`、`files`、`apps`、`settings`、`jit`、`colors` | 启动后打开对应的面板。 |
| `-nanoDisk` | 模拟器运行时打开“文件”面板。 |
| `-nanoQEMU` | 只显示固件屏幕，不画机身。 |
| `-nanoResetState` | 这次启动不带存档。只在一份副本上用：它会删掉存档。 |

## 给编程助手的规矩

- 不要删除或修改 `NanoQEMU`、`NanoQEMU6` 里的文件。那里有固件、虚拟 iPod 的磁盘和存档，可能是用户音乐、照片和进度的唯一一份。在副本上动手。
- 不要让用户删除并重装 App。在 iOS 上，这也会删掉 文件 › 我的 iPhone › Anachronano，连同固件和虚拟 iPod 的磁盘。要先征得用户同意，而且只在备份之后。
- 不要让用户运行 `sudo`、关掉手机的保护，或者安装这一页没提到的软件。
- 不要让用户在 App Store 或 TestFlight 版本里打开 JIT：那个版本没有 JIT。
- 不要把日志或用户的文件发到任何地方。给机主看，由他们决定。
- 说清楚你看到了什么、只是怀疑什么。如果日志解释不了故障，就直说。

## 报告问题

开一个 [issue](https://github.com/surfine/Anachronano/issues)。说明你做了什么、期待什么、实际发生了什么。附上：

- 出故障时的 `run.log`，附之前自己先读一遍。
- 你的 iPhone 机型和 iOS 版本（也是日志的第一行）。
- App 版本（ClioPod 首页 → 设置 → 版本，或 TestFlight 的构建号），以及安装方式：App Store、TestFlight、TrollStore、LiveContainer、SideStore、AltStore、Xcode 或模拟器。
- 用的是哪种机型，屏幕当时是模拟器、复刻还是真固件。
