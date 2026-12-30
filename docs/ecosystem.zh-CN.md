[返回 Anachronano](../README.zh-CN.md)

[English](ecosystem.md) | 简体中文

# 插件与文件管理

在 iOS App 中打开 Files，可以在手机上直接管理模拟器里虚拟 iPod 的文件。iOS 27 是“更多 › Files”。iPhone SE 和 iPod touch 4 是“控制 › 文件”。Sync 里没有 Files。

## 支持的操作

- 浏览虚拟 iPod 目录并新建子文件夹。iOS 27 的 nano 7G 使用 `NanoQEMU/disk`，nano 6G 使用 nano 6 的工作磁盘。SE 和 iPod touch 4 使用 `Documents/nano/apps/` 和 `Documents/nano6/`。
- 通过 iOS“文件”选择器导入 `.nanoapp`、主题包或其他文件。
- 通过系统分享导出文件，或左滑删除。
- 点击 `.nanoapp` 切换启用或停用（停用时改名为 `.nanoapp.disabled`）。
- 在工具栏开关 `.autoboot`。
- 点击“应用”把改动写入虚拟磁盘并重新载入。

## 内置插件槽位

Anachronano 不包含第三方二进制或主题文件。请从对应项目自行下载后导入：

| 槽位 | 项目 | 支持机型 | 目标目录 |
| --- | --- | --- | --- |
| NanoApps / napps.store | [nfzerox/NanoApps](https://github.com/nfzerox/NanoApps)、[napps.store](https://napps.store/#featured) | nano 7G | `apps/` |
| Themer | [ZanuZoss/Themer](https://github.com/ZanuZoss/Themer) | nano 6G、nano 7G | `Themes/` |
| iOSOniPodNano | [nfzerox/iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | nano 7G | `apps/` |
| watchOS-but-on-iPod-nano | [surfine/watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | nano 6G、nano 7G | `Themes/watchOS/` |
| OSoniPodNano | [Shimku/OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | nano 6G、nano 7G | `OSoniPodNano/` |

## 自定义插件槽位

在 SE 和 iPod touch 4 的 App 里，把 JSON 文件放入 `Documents/nano/plugins/<id>.json`（nano 7G）或 `Documents/nano6/plugins/<id>.json`（nano 6G），即可在不重新编译 App 的情况下新增槽位：

```json
{
  "id": "my-custom-theme",
  "title": "My Custom Theme Pack",
  "subtitle": "适用于 nano 6G 和 7G 的自定义主题",
  "url": "https://example.com/my-custom-theme",
  "targetSubdir": "Themes/MyTheme",
  "extensions": [".png", ".bin", ".nanoapp"],
  "models": ["nano6", "nano7"],
  "needsRebuild": true
}
```

| 字段 | 必需 | 说明 |
| --- | --- | --- |
| `id` | 是 | 唯一 ASCII 标识符 |
| `title` | 是 | 插件列表显示的名称 |
| `subtitle` | 否 | 一行简介 |
| `url` | 否 | 点击后在 Safari 打开的项目链接 |
| `targetSubdir` | 是 | 虚拟 iPod 根目录下的相对路径（禁止包含 `..`） |
| `extensions` | 否 | 导入时优先匹配的文件后缀 |
| `models` | 否 | `"nano6"`、`"nano7"` 或两者（默认都支持） |
| `needsRebuild` | 否 | 设为 `true` 时，改动后提示点击“应用”重建磁盘 |
