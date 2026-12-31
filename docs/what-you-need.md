[Back to Anachronano](../README.md)

English | [简体中文](what-you-need.zh-CN.md)

# What you need & DFU guide

The [Releases](../README.md#install-a-release) page has the ready-made apps. To get ready-to-boot firmware folders for both models, decrypt the firmware from an iPod you own as described on this page.

This page is for decrypting Apple's firmware yourself from an iPod you own, or building your own firmware folders from source. Because Apple encrypts iPod nano firmware with a hardware key built into each chip, you connect your own iPod nano to your Mac once so `./anachronano setup` can read its 64 KiB boot ROM and decrypt Apple's official firmware. This process is read-only and leaves your iPod's music and settings untouched. Use your own iPod and keep the decrypted files on your own devices. The build tools in [Build](build.md) are not needed for the wizard (except `arm-none-eabi-gcc` for nano 6G).

## Before you start

1. Download [wInd3x](https://github.com/freemyipod/wInd3x) and place the binary at `build/tools/wInd3x` (or anywhere on your `PATH`).
2. Prepare the right USB cable and plug it directly into your Mac (skip USB hubs):
   - iPod nano 6G: standard 30-pin to USB cable.
   - iPod nano 7G: **USB-A to Lightning** cable (use a USB-C to USB-A adapter on USB-C Macs). USB-C to Lightning cables do not enter DFU mode on nano 7G.

## Guided setup (recommended)

Run one command and follow the prompts:

```sh
./anachronano setup
```

The wizard asks which iPod nano you have, downloads Apple's official IPSW, waits for DFU mode over USB, stops the macOS Apple Devices helper processes that claim the iPod over USB, runs each decryption step automatically (saving progress if interrupted), and builds a verified boot folder.

- iPod nano 6G requires 3 DFU entries (total time about 15 minutes).
- iPod nano 7G requires 4 DFU entries (total time about 20 minutes).

If anything is interrupted, run `./anachronano setup` again. Completed steps are skipped and partial decryption resumes automatically.

## How to enter DFU mode

DFU (Device Firmware Update) is a low-level recovery state built into every iPod. While in DFU mode, the iPod's screen stays completely black.

### iPod nano 6G (square touch screen)

1. Plug your iPod nano 6G directly into your Mac.
2. Press and hold **Sleep/Wake** (top right) and **Volume Down** (the right half of the volume rocker on the top left) together.
3. Keep holding both buttons as the screen turns black, shows the Apple logo, and then turns black a **second time**.
4. Wait 1 second after the second black screen, then release both buttons.

### iPod nano 7G (tall touch screen with Home button)

1. Plug your iPod nano 7G directly into your Mac with a USB-A to Lightning cable.
2. Press and hold **Sleep/Wake** (top edge) and **Home** (the round button below the screen) together.
3. Keep holding both buttons as the screen turns black, shows the Apple logo, and then turns black a **second time**.
4. Wait 1 second after the second black screen, then release both buttons.

### How to know it worked

- The iPod screen stays completely black.
- `./anachronano setup` prints `[OK] Detected iPod ... in DFU mode!` within a second.
- If the Apple logo stays on screen, or a "Connect to iTunes" icon appears (Recovery Mode), you released too early or too late. Hold the same two buttons again from step 2.

## How to exit DFU mode

When setup finishes, unplug your iPod (or leave it plugged in) and hold the same two buttons (nano 6G: **Sleep/Wake + Volume Down**; nano 7G: **Sleep/Wake + Home**) for 8–10 seconds until the Apple logo appears, then release. Your iPod boots normally.

## Where the finished files go

`setup` writes `build/firmware/nano7/out/` and/or `build/firmware/nano6/out/`. Copy the **contents** of that folder (not the folder itself) where your app looks for it:

| Target | Where the files go |
| --- | --- |
| macOS app (`Anachronano.app`, from Releases or `./anachronano build macos`) | `~/Library/Application Support/Anachronano/firmware/` — put the nano 7G files and the nano 6G files in this one folder, as `NanoQEMU/` and `NanoQEMU6/` or as loose files. Then open the app and pick the model. Saved states are kept in `~/Library/Application Support/Anachronano/state7` and `state`. |
| `./anachronano run` from the source checkout | Nothing to copy: it reads `build/firmware/nano7/out/` and `build/firmware/nano6/out/` directly. |
| iPhone on iOS 27.1+, Anachronano app | nano 7G: Files › On My iPhone › Anachronano › `NanoQEMU`; nano 6G: Files › On My iPhone › Anachronano › `NanoQEMU6`. |
| iPhone SE, Nano app | nano 7G: Files › On My iPhone › Nano › `nano`; nano 6G: Files › On My iPhone › Nano › `nano6`. |
| iPod touch 4 (built from source) | nano 7G: `Documents/nano`, nano 6G: `Documents/nano6` in the app's data folder (the app names the missing files if they are not there). See [Build](build.md). |

For the iPhone rows, open the app once and pick that model so it creates the folder first. Put the files directly inside it (not a copy of the `out` folder); if Files still has no folder with that name, create it.

## Manual build (if you already have decrypted `.dec` files)

```sh
# iPod nano 6G
./anachronano firmware build --model nano6 \
  --ipsw auto --bootrom /path/to/n6g_bootrom.bin --decrypted /path/to/dec --pack

# iPod nano 7G (optional: add --apps-dir /path/to/apps)
./anachronano firmware build --model nano7 \
  --ipsw auto --bootrom /path/to/n7g_bootrom.bin --decrypted /path/to/dec
```

A physical iPod nano is needed to create these files yourself; no firmware is distributed with the releases.
