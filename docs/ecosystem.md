[Back to Anachronano](../README.md)

English | [简体中文](ecosystem.zh-CN.md)

# Ecosystem and virtual iPod files

Open Files in the iOS app to manage files on the emulated iPod without a computer. On iOS 27, Files is More › Files. On iPhone SE and iPod touch 4, Files is Controls › Files. Sync does not contain Files.

## File actions

- Browse folders and create new subfolders on the virtual iPod disk. iOS 27 uses `NanoQEMU/disk` for nano 7G and the nano 6 working disk for nano 6G. The SE and iPod touch 4 apps use `Documents/nano/apps/` and `Documents/nano6/`.
- Import `.nanoapp` apps, themes, or other files from the iOS Files picker.
- Export files through the iOS share sheet, or swipe left to delete them.
- Tap a `.nanoapp` file to enable or disable it (disabling renames it to `.nanoapp.disabled`).
- Toggle `.autoboot` from the toolbar.
- Tap Apply to write staged changes into the virtual disk and reload.

## Built-in plugin slots

Anachronano includes no third-party binaries or themes. Download packages from each project and import them into its slot:

| Slot | Project | Models | Target folder |
| --- | --- | --- | --- |
| NanoApps / napps.store | [nfzerox/NanoApps](https://github.com/nfzerox/NanoApps), [napps.store](https://napps.store/#featured) | nano 7G | `apps/` |
| Themer | [ZanuZoss/Themer](https://github.com/ZanuZoss/Themer) | nano 6G, nano 7G | `Themes/` |
| iOSOniPodNano | [nfzerox/iOSOniPodNano](https://github.com/nfzerox/iOSOniPodNano) | nano 7G | `apps/` |
| watchOS-but-on-iPod-nano | [surfine/watchOS-but-on-iPod-nano](https://github.com/surfine/watchOS-but-on-iPod-nano) | nano 6G, nano 7G | `Themes/watchOS/` |
| OSoniPodNano | [Shimku/OSoniPodNano](https://github.com/Shimku/OSoniPodNano) | nano 6G, nano 7G | `OSoniPodNano/` |

## Custom plugin slots

In the SE and iPod touch 4 apps, a plugin slot can be added without rebuilding: drop a JSON file in `Documents/nano/plugins/<id>.json` (nano 7G) or `Documents/nano6/plugins/<id>.json` (nano 6G):

```json
{
  "id": "my-custom-theme",
  "title": "My Custom Theme Pack",
  "subtitle": "Custom icons and wallpapers for nano 6G and 7G",
  "url": "https://example.com/my-custom-theme",
  "targetSubdir": "Themes/MyTheme",
  "extensions": [".png", ".bin", ".nanoapp"],
  "models": ["nano6", "nano7"],
  "needsRebuild": true
}
```

| Field | Required | Purpose |
| --- | --- | --- |
| `id` | Yes | Unique ASCII identifier |
| `title` | Yes | Display name in the Plugins list |
| `subtitle` | No | One-line description |
| `url` | No | Homepage opened in Safari |
| `targetSubdir` | Yes | Relative path under the virtual iPod root (`..` is rejected) |
| `extensions` | No | File extensions prioritized during import |
| `models` | No | `"nano6"`, `"nano7"`, or both (defaults to both) |
| `needsRebuild` | No | If `true`, marks the disk dirty so Apply rebuilds it |
