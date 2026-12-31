[Back to Anachronano](../README.md)

English | [简体中文](ecosystem.zh-CN.md)

# Ecosystem and virtual iPod files

Both iOS apps manage the files on the emulated iPod without a computer. They work in different ways:

- **Anachronano (iOS 26 and later)** puts Files under More (⋯) › Files. On nano 7G, Apps is also in the More menu. The app has no plugin slot list; use Import Project and Go to Folder instead.
- **Nano (iPhone SE and iPod touch 4)** opens Files from 控制 (Controls) › 檔案 (Files). This app lists the built-in plugin slots and reads `plugins/*.json` descriptors. Its interface is in Traditional Chinese.

Sync is separate from Files in both apps.

The Anachronano **Files** and **Apps** pages are pictured in [A tour in screenshots](tour.md) (steps 3 and 4).

## Anachronano (iOS 26 and later)

### Files

Files shows the working folder of the current model:

| Model | Folder | Apply |
| --- | --- | --- |
| nano 7G | `NanoQEMU/disk` | Writes the folder into a new nano 7G disk and restarts the iPod with it. |
| nano 6G | `NanoQEMU6/Disk` | Writes the folder into a new nano 6G virtual disk and restarts the iPod. |

- Browse folders, import files or folders from Files, create folders, rename and delete items, and share files.
- **Apply** writes the changes to the iPod. The iPod restarts with the new files.
- **Reload from iPod** replaces the folder with the files on the current iPod disk. Unapplied changes are lost.
- On nano 6G, **Use Original Disk** restarts the iPod with its original disk.
- On nano 7G, when `iOS/xnu_ios.bin` and at least one `iOS *.img` exist, the root of Files shows **Start iOS at Power On** and, if there is more than one image, an image picker. These write or remove `iOS/.autoboot`.
- If the Apps list manages apps, Apply ignores the `Apps` folder in Files. Manage apps under More › Apps instead.

The **＋** menu contains **Import File or Folder** and **New Folder**. At the root of the nano 7G disk it also contains:

- **Import App**: shown when apps are not managed from the Apps list.
- **Import Project**: installs iOSOniPodNano, watchOS, OSoniPodNano, or NanoApps from a local folder.
- **Go to Folder**: opens `Android/apps`, `Data/Themer/Wallpapers`, or `Data/Themer/Icons`, and creates the folder if it is missing.

### Import Project

Import Project asks for one folder and merges it into the nano 7G disk:

| Project | Folder to choose | Result |
| --- | --- | --- |
| [iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | Contains `xnu_ios.bin` and at least one `iOS *.img` (not `iOS 8.img` or `iOS 9.img`) | Copies the images and `xnu_ios.bin` into `iOS/`, and writes the first image name into `iOS/.autoboot`. |
| [watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | Contains `xnu_watchos.bin` and one `watchOS *.img` | Copies the image and kernel into `iOS/`, and writes `iOS/.autoboot`. |
| [OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | Unpacked folder that contains `Apps` and `iOS/linux.bin` | Merges the whole folder into the disk. |
| [NanoApps](https://github.com/nfzerox/NanoApps) | Unpacked folder that contains `Apps` | Merges the whole folder into the disk. |

If a file with the same name exists, the app asks before replacing it. For iOSOniPodNano and watchOS, the app also copies its iOS launcher to `Apps/iOS.nanoapp` and `Library/resident.hbapp` when those files are missing.

### Apps (nano 7G)

More › Apps lists the apps on the iPod. On this page you can:

- Import a `.nanoapp` folder or a ZIP that contains one.
- Turn an app on or off with its switch, open it on the iPod, or delete an imported app.
- Open **Find More Apps** to browse napps.store in the app.
- Tap **Use Apps on the Disk** to run the `.nanoapp` files that are already on the disk. The apps in this list stay saved for later.

Return to the iPod's Home screen to see the change.

## Nano (iPhone SE and iPod touch 4)

### Files

Tap 控制, then 檔案. The root shows the plugin slots first, then the virtual disk:

| Model | Disk folder | Plugin folder |
| --- | --- | --- |
| nano 7G | `Documents/nano/disk` | `Documents/nano/plugins` |
| nano 6G | `Documents/nano6/Disk` | `Documents/nano6/plugins` |

- **＋** opens 管理此資料夾: 從「檔案」匯入檔案…, 新增資料夾, and, inside an `iOS` or `watchOS` folder, 啟用 .autoboot / 關閉 .autoboot.
- Tap a `.nanoapp` or `.nanoapp.disabled` file to enable or disable it. Disabling adds `.disabled` to the file name.
- The file menu can share or delete any file. Swipe left to delete a disk item.
- **套用** at the root writes the folder to the virtual disk. On nano 6G it opens a sheet with 建置並即時掛載 Disk/, 匯出目前磁碟變更, and 切回原始 NAND.

### Built-in plugin slots

On nano 6G only Themer appears; the other slots are for nano 7G. Paths are relative to `Documents/nano` (nano 7G) or `Documents/nano6` (nano 6G). The disk root is `disk/` on nano 7G and `Disk/` on nano 6G.

| Slot | Project | Model | Target folder |
| --- | --- | --- | --- |
| NanoApps / napps.store | [nfzerox/NanoApps](https://github.com/nfzerox/NanoApps), [napps.store](https://napps.store/#featured) | nano 7G | `apps/Apps/`; the live apps folder is `apps/`, and the slot also checks `apps/Library/resident.hbapp` |
| Themer | [ZanuZoss/Themer](https://github.com/ZanuZoss/Themer) | nano 6G, nano 7G | `disk/Themes/` (`Disk/Themes/` on nano 6G) |
| iOSOniPodNano | [nfzerox/iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | nano 7G | `disk/iOS/` |
| watchOS-but-on-iPod-nano | [surfine/watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | nano 7G | `disk/watchOS/` |
| OSoniPodNano | [Shimku/OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | nano 7G | `disk/Android/`; the slot status also checks `FirefoxOS`, `Sailfish`, `webOS`, `Nura`, `TempleOS`, `MacOSX`, and `Linux` at the disk root |

Anachronano includes no third-party files. Download each project from its page and import the files into the slot. Tap a slot to open its folder; the app creates the folder if it does not exist.

### Custom plugin slots

Put the JSON file in `Documents/nano/plugins/` (nano 7G) or `Documents/nano6/plugins/` (nano 6G). The app treats every valid `.json` file there as another slot in the Files root. It skips a file when it is not valid JSON, when `id` or `title` is not a string, or when `subpath` is missing, empty, starts with `/`, or contains `..`.

```json
{
  "id": "my-custom-theme",
  "title": "My Custom Theme Pack",
  "subpath": "Themes/MyTheme",
  "homepage": "https://example.com/my-custom-theme",
  "hint": "Custom icons and wallpapers"
}
```

| Field | Required | Purpose |
| --- | --- | --- |
| `id` | Yes | String identifier. It does not need to be unique. |
| `title` | Yes | Name shown in the slot list. |
| `subpath` | Yes | Folder path under the virtual disk root, for example `Themes/MyTheme`. It must not start with `/` or contain `..`. |
| `homepage` | No | Read with the slot; the app does not show or open it. |
| `hint` | No | Read with the slot; the app does not show it. |

Other fields are ignored. A custom slot points to the disk root of the model whose `plugins/` folder holds the file (`disk/` or `Disk/`) plus `subpath`. It has no model filter.