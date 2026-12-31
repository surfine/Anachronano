[返回 Anachronano](../README.zh-CN.md)

[English](tour.md) | 简体中文

# 截图走查

本页的每一张图都是这个仓库的 iPhone App 的实拍画面：从源码构建，运行在 iOS 27.2 的 iPhone 18 Pro 模拟器上。首次启动前，解密后的固件文件已复制进 `NanoQEMU` 和 `NanoQEMU6`。只有 JIT 页面那一张来自一台开发签名的 iPhone 17 Pro，App 界面保持繁体中文，图注里已说明。

模拟器始终使用 JIT。在真机 iPhone 上，App 默认走 TCTI 解释器；两者的实测差异见 [README](../README.zh-CN.md#支持的平台与性能)。

## 1. 屏幕上的 iPod

<p>
  <img src="tour/clio-home.jpg" width="150" alt="ClioPod 首页：radio、music、podcasts、videos、photos、memos、clock、fitness、emulator、settings 的字堆列表，下方是最近一首歌的 QuickPlay 卡片">
  <img src="tour/home-replica.jpg" width="150" alt="复刻模式下的 App：iPod nano 7G 机身显示由 App 复刻的 nano 主屏，有音乐、视频、健身、播客、照片和收音机">
  <img src="tour/firmware-home.jpg" width="150" alt="真固件模式下的 App：同样的 nano 7G 机身显示原厂固件画出的主屏">
  <img src="tour/firmware-language-picker.jpg" width="150" alt="nano 7G 固件自带的选择语言界面，已选中 English (US)，右上角是 Done 按钮">
</p>

新安装会先打开 ClioPod 首页。点 **emulator** 字进入 nano 机身。机身下方的箭头：在复刻里按就回到 ClioPod；在真固件里按，回到进入真固件之前的地方。

App 在屏幕下方画出一台 iPod nano 7G。底部中间的切换控件决定屏幕显示什么：**复刻**显示 App 在 iPhone 上重新绘制的 nano 主屏；**真固件**显示原厂固件写入显示屏的画面。全新的固件映像第一次启动时会出现 nano 自己的语言选择界面，和真机一样。

## 2. 更多（⋯）菜单

<p><img src="tour/more-menu.jpg" width="150" alt="真固件主屏上的更多菜单：同步、文件、App、截图、显示、机型、设置和重新启动"></p>

**更多（⋯）**按钮展开其余功能：**同步**、**文件**、**App**（仅 nano 7G）、**截图**、**显示**、**机型**、**设置**和**重新启动…**。

## 3. 文件

<p>
  <img src="tour/files.jpg" width="150" alt="全新 nano 7G 磁盘上的文件页：Apps、Data、Library 三个文件夹，提示“轻点套用后，变更才会写入 iPod”，还有从 iPod 重新读取和套用按钮">
  <img src="tour/files-add.jpg" width="150" alt="加号菜单：导入文件或文件夹、新增文件夹、导入专案和前往文件夹">
  <img src="tour/import-project.jpg" width="150" alt="导入专案子菜单：iOSOniPodNano、watchOS、OSoniPodNano、NanoApps">
</p>

**更多 › 文件**打开当前机型的工作文件夹：nano 7G 是 `NanoQEMU`，nano 6G 是 `NanoQEMU6`。这个全新的 nano 7G 磁盘里有 `Apps`、`Data` 和 `Library`。按钮上方的提示写着规则：轻点**套用**后，变更才会写入 iPod。**从 iPod 重新读取**会用当前磁盘上的文件覆盖这个文件夹，尚未套用的改动会丢失。

**＋**按钮打开第二张图里的菜单：**导入文件或文件夹**、**新增文件夹**、**导入专案**和**前往文件夹**。后两项会展开子菜单；**导入专案**列出第三张图里的四个社区专案。每个专案需要什么目录、文件最终写到磁盘哪里，见[插件与文件管理](ecosystem.zh-CN.md)。

## 4. App

<p><img src="tour/apps.jpg" width="150" alt="全新 nano 7G 磁盘上的 App 页：寻找更多 App、改用磁盘上原有的 App、加号按钮和搜索框"></p>

**更多 › App**（仅 nano 7G）是 App 列表。全新的磁盘上没有 App，页面提供**寻找更多 App**（在 App 内打开 napps.store）和**改用磁盘上原有的 App**。右上角的**＋**用来导入一个 `.nanoapp` 文件夹或包含它的 ZIP。列表开始管理 App 后，每个 App 显示一个开关，搜索框可以筛选，向左滑可以**打开**或**删除**。当 iPod 改用磁盘上原有的 App 时，页面会写明这一点，并提供**选择 App**。

## 5. 同步

<p>
  <img src="tour/sync.jpg" width="150" alt="全新安装后的同步页：音乐、照片、视频尚未同步，带选择照片和添加视频按钮；联络人、行事历、提醒事项和备忘录四个开关；录音与体能训练；计时器与秒表">
  <img src="tour/music.jpg" width="150" alt="音乐页：iPod 上的歌曲尚未同步，允许取用音乐库，播放方式自动，同步范围全部歌曲，可同步的歌曲 0，从“文件”加入音乐，右上角是同步按钮">
</p>

**同步**集中管理在 iPhone 和 Pixo OS 之间来回的数据。第一张图是全新安装：什么都还没同步，联络人、行事历、提醒事项和备忘录四个双向开关都关着，录音与体能训练、计时器与秒表列在最下面。

**音乐**页先请求取用 iPhone 的音乐库，然后列出 iPod 上已有的歌曲、播放方式和同步范围、可同步的歌曲数量，以及**从“文件”加入音乐**。右上角的**同步**按钮开始复制歌曲。设备上有音乐后，同步页的音乐行和这里的数字会显示 iPod 上已有多少首歌。

**选择照片**打开系统照片选择器，并把每张照片转换成 nano 能用的格式，之后照片会出现在 iPod 的照片 App 里。**添加视频**一次添加一个视频。每个开关在 Pixo OS 端具体做什么，见[工作原理](how-it-works.zh-CN.md)。

## 6. 设置、快照与 JIT

<p>
  <img src="tour/settings.jpg" width="150" alt="设置页：性能加速、JIT 开启、保存快照、摇动来随机播放、音量平衡、重复和随机播放幻灯片秀、接力播放视频、正常开机、分享日志">
  <img src="tour/jit-simulator.jpg" width="150" alt="模拟器里的 JIT 页：状态为开启，并写着模拟器始终使用 JIT">
</p>

**设置**里有**性能加速**（让 nano 7G 以原厂两倍的频率运行）、显示实时状态的 **JIT**、**保存快照**（保存过快照后还会出现**恢复快照…**）、iPod 的播放选项、**开机模式**和**分享日志**。离开 App 时 iPod 会自动保存状态；快照是你自己选的一个时间点，恢复它会丢掉快照之后的所有进度。

在模拟器里，JIT 页只显示状态“开启”和“模拟器始终使用 JIT”这句话。在真机 iPhone 上，同一页用来选择开启 JIT 的方式：有内建助手时用内建方式，否则通过 StikDebug，配对一个配对档和 LocalDevVPN。下面这张图是开发期间在一台开发签名的 iPhone 17 Pro 上拍的，App 界面是繁体中文：

<p><img src="tour/jit-device.jpg" width="150" alt="开发签名 iPhone 上的 JIT 页（繁体中文）：状态关闭，提示先汇入配对档，方式内建，LocalDevVPN 未连接，连接 LocalDevVPN，开启 JIT 与不使用 JIT 启动"></p>

普通的发布版安装没有内建助手，走解释器运行；实测差异在 README 里。

## 7. 显示与机型

<p>
  <img src="tour/display-menu.jpg" width="150" alt="显示子菜单：机身颜色、放到 AR、实际大小、固定旋转角度、只显示屏幕">
  <img src="tour/model-menu.jpg" width="150" alt="机型子菜单：已勾选的 nano 7 和 nano 6">
</p>

**显示**用来改机身颜色、把 iPod 放进 AR（需要真机 iPhone 的摄像头）、切换实际大小和旋转、只显示屏幕。**机型**在 nano 7G 和 nano 6G 之间切换。一次只能运行一个机型：选另一个会弹出**切换至 nano 6？**，点**保存并关闭**会保存当前机型并关闭 App，下次打开就是另一台。

## 8. nano 6G

<p>
  <img src="tour/nano6-language-picker.jpg" width="150" alt="方形屏幕上的 nano 6G 固件语言选择界面">
  <img src="tour/nano6-home.jpg" width="150" alt="nano 6G 固件的主屏，方形屏幕中间是音乐图标">
  <img src="tour/nano6-menu.jpg" width="150" alt="nano 6G 上的更多菜单：同步、文件、截图、显示、机型、设置和重新启动，没有 App">
</p>

切到 nano 6G 后，App 画出一台方屏的 iPod nano 6G，并用 `NanoQEMU6` 运行 Pixo OS 1.2。它有自己的首次启动语言选择界面，**更多**菜单里也没有 **App** 这一项。

## 这些图没有展示的东西

- 帧率和启动时间。这些数字来自真机，见 [README](../README.zh-CN.md#支持的平台与性能)。
- FM 收音机（能打开但收不到信号）、AirPods，以及用 USB 与 iTunes 或 Finder 同步。
- macOS App。它用同一套引擎、有自己的窗口；本页这些图全部来自 iPhone App。
