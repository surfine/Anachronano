[返回 Anachronano](../README.zh-CN.md)

[English](ecosystem.md) | 简体中文

# 插件与文件管理

两个 iOS App 都可以直接在手机上管理模拟器里虚拟 iPod 的文件，但操作方式不同：

- **Anachronano（iOS 26 及以上）**：文件在“更多（⋯）› 文件”。nano 7G 的 App 也在“更多”菜单里。这个 App 没有插件槽位列表，要用“导入专案”和“前往文件夹”。
- **Nano（iPhone SE 和 iPod touch 4）**：点“控制”，再点“檔案”打开文件页。这个 App 提供内置插件槽位，也会读取 `plugins/*.json` 描述文件。它的界面是繁体中文。

两个 App 里，同步都和文件分开。

Anachronano 的**文件**页和 **App** 页见[截图走查](tour.zh-CN.md)（第 3、4 步）。

## Anachronano（iOS 26 及以上）

### 文件

文件页打开当前机型的工作目录：

| 机型 | 目录 | 套用 |
| --- | --- | --- |
| nano 7G | `NanoQEMU/disk` | 把目录写入新的 nano 7G 磁盘，并用它重启 iPod。 |
| nano 6G | `NanoQEMU6/Disk` | 把目录写入新的 nano 6G 虚拟磁盘并重启 iPod。 |

- 可以浏览目录，从“文件”导入文件或目录，新建目录，重命名和删除项目，以及分享文件。
- 点 **套用** 把改动写入 iPod；iPod 会用新文件重启。
- **从 iPod 重新读取** 会用 iPod 当前磁盘上的文件替换这个目录，还没套用的改动会丢失。
- nano 6G 的 **使用原始磁盘** 会用原始磁盘重启 iPod。
- nano 7G 在 `iOS/xnu_ios.bin` 和至少一个 `iOS *.img` 存在时，文件页根部会显示 **开机时直接进入 iOS** 开关；有多个映像档时还会显示映像选择器。它们会写入或移除 `iOS/.autoboot`。
- 如果 App 清单正在管理 App，点套用时文件页里的 `Apps` 文件夹不会生效。App 要在“更多 › App”里管理。

右上角 **＋** 菜单里有 **导入文件或文件夹** 和 **新增文件夹**。nano 7G 的根目录还会多出：

- **导入 App**：只在 App 不由 App 清单管理时出现。
- **导入专案**：从本地目录安装 iOSOniPodNano、watchOS、OSoniPodNano 或 NanoApps。
- **前往文件夹**：打开 `Android/apps`、`Data/Themer/Wallpapers` 或 `Data/Themer/Icons`，目录不存在时先创建。

### 导入专案

“导入专案”选择一个目录，把它合并进 nano 7G 的磁盘：

| 项目 | 要选的目录 | 结果 |
| --- | --- | --- |
| [iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | 含 `xnu_ios.bin` 和至少一个 `iOS *.img`（`iOS 8.img` 和 `iOS 9.img` 除外） | 把映像和 `xnu_ios.bin` 复制到 `iOS/`，并把第一个映像名写进 `iOS/.autoboot`。 |
| [watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | 含 `xnu_watchos.bin` 和一个 `watchOS *.img` | 把映像和内核复制到 `iOS/`，并写入 `iOS/.autoboot`。 |
| [OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | 含 `Apps` 和 `iOS/linux.bin` 的解压目录 | 把整个目录合并进磁盘。 |
| [NanoApps](https://github.com/nfzerox/NanoApps) | 含 `Apps` 的解压目录 | 把整个目录合并进磁盘。 |

已有同名文件时，App 会先询问是否替换。导入 iOSOniPodNano 和 watchOS 时，如果 `Apps/iOS.nanoapp` 或 `Library/resident.hbapp` 缺失，App 会把自带的 iOS 启动器复制过去。

### App（nano 7G）

“更多 › App”列出 iPod 上的 App。在这个页面可以：

- 导入 `.nanoapp` 目录，或装着它的 ZIP。
- 用开关启用或停用 App，在 iPod 上打开它，或删除导入的 App。
- 点 **寻找更多 App** 在 App 内浏览 napps.store。
- 点 **改用磁盘上原有的 App**，让 iPod 运行磁盘里已有的 `.nanoapp`。这个列表里的 App 会保留下来。

改完回到 iPod 主屏幕就能看到变化。

## Nano（iPhone SE 和 iPod touch 4）

### 文件

点“控制”，再点“檔案”。页面根部先列出插件槽位，下面是虚拟磁盘：

| 机型 | 磁盘目录 | 插件描述目录 |
| --- | --- | --- |
| nano 7G | `Documents/nano/disk` | `Documents/nano/plugins` |
| nano 6G | `Documents/nano6/Disk` | `Documents/nano6/plugins` |

- **＋** 打开“管理此資料夾”：從「檔案」匯入檔案…、新增資料夾；在 `iOS` 或 `watchOS` 目录里还会多出“啟用 .autoboot / 關閉 .autoboot”。
- 点 `.nanoapp` 或 `.nanoapp.disabled` 文件可启用或停用它。停用会在文件名末尾加上 `.disabled`。
- 文件菜单可以分享或删除任何文件；左滑可以删除磁盘项目。
- 根目录的 **套用** 把目录写回虚拟磁盘。nano 6G 会打开一个选项页：建置並即時掛載 Disk/、匯出目前磁碟變更、切回原始 NAND。

### 内置插件槽位

nano 6G 只会显示表中的 Themer，其余槽位只在 nano 7G 上出现。路径相对于 `Documents/nano`（nano 7G）或 `Documents/nano6`（nano 6G）。nano 7G 的磁盘根目录是 `disk/`，nano 6G 是 `Disk/`。

| 槽位 | 项目 | 机型 | 目标目录 |
| --- | --- | --- | --- |
| NanoApps / napps.store | [nfzerox/NanoApps](https://github.com/nfzerox/NanoApps)、[napps.store](https://napps.store/#featured) | nano 7G | `apps/Apps/`；App 实际读取的目录是 `apps/`，槽位还会检查 `apps/Library/resident.hbapp` |
| Themer | [ZanuZoss/Themer](https://github.com/ZanuZoss/Themer) | nano 6G、nano 7G | `disk/Themes/`（nano 6G 为 `Disk/Themes/`） |
| iOSOniPodNano | [nfzerox/iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | nano 7G | `disk/iOS/` |
| watchOS-but-on-iPod-nano | [surfine/watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | nano 7G | `disk/watchOS/` |
| OSoniPodNano | [Shimku/OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | nano 7G | `disk/Android/`；槽位状态还会检查磁盘根目录下的 `FirefoxOS`、`Sailfish`、`webOS`、`Nura`、`TempleOS`、`MacOSX` 和 `Linux` |

Anachronano 不包含第三方文件。请从项目页面下载，再导入对应槽位。点槽位会打开对应目录，不存在时先创建。

### 自定义插件槽位

把 JSON 文件放进 `Documents/nano/plugins/`（nano 7G）或 `Documents/nano6/plugins/`（nano 6G）。App 会把里面每个有效的 `.json` 文件当作文件页根部的另一个槽位。如果文件不是合法 JSON、`id` 或 `title` 不是字符串，或者 `subpath` 缺失、为空、以 `/` 开头、包含 `..`，这个文件会被跳过。

```json
{
  "id": "my-custom-theme",
  "title": "My Custom Theme Pack",
  "subpath": "Themes/MyTheme",
  "homepage": "https://example.com/my-custom-theme",
  "hint": "Custom icons and wallpapers"
}
```

| 字段 | 必需 | 作用 |
| --- | --- | --- |
| `id` | 是 | 字符串标识符，不要求唯一。 |
| `title` | 是 | 槽位列表里显示的名称。 |
| `subpath` | 是 | 虚拟磁盘根目录下的目录路径，例如 `Themes/MyTheme`。不能以 `/` 开头，也不能包含 `..`。 |
| `homepage` | 否 | 随槽位读取；App 不会显示或打开它。 |
| `hint` | 否 | 随槽位读取；App 不会显示它。 |

其他字段会被忽略。自定义槽位指向放着这个文件的机型的磁盘根目录（`disk/` 或 `Disk/`）加 `subpath`，没有机型过滤。