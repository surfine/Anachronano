[Back to Anachronano](../README.md)

English | [简体中文](troubleshooting.zh-CN.md)

# Find a fault

This page is for you, and for a coding agent that helps you. To hand it over, tell your agent:

> Read https://raw.githubusercontent.com/surfine/Anachronano/main/docs/troubleshooting.md and find out why the iPod emulator in Anachronano does not work.

This page covers the iPhone app on iOS 26 and later, including the App Store and TestFlight editions. The iPhone SE app (Nano) writes the same log to Files › On My iPhone › Nano. To build the apps or the firmware folders yourself, see [Build](build.md) and [What you need & DFU guide](what-you-need.md).

## Start with the report

The app writes what the emulator did to a log. Get it in one of these ways:

- In the app: open the Emulator, tap **More (⋯) → Settings → Share Logs**, and save the files. If Share Logs is not there, the emulator has not started a log yet; check whether the nano screen is asking for firmware files.
- In the Files app: **On My iPhone → Anachronano → Emulator Logs**.
- On the iOS Simulator: `xcrun simctl get_app_container booted me.aaronlau.NanoTCTILab data`, then `Documents/Emulator Logs`.

`run.log` is from the last time the emulator started; `run.prev.log` is from the run before it. The first time the emulator starts in an app run, it renames the old `run.log` to `run.prev.log` and begins a new one. The first line names the iPhone model and the iOS version, and times are local time.

The log says what the emulator did, not what the screen showed. Ask the user what they saw on the nano screen and what they did just before.

Read these first:

- `last run ended during: …`: the app closed by itself in the middle of that step.
- `start … with …`: which machine and backend started.
- `first frame after … s`: the screen got its first picture.
- `stopped with …`: the emulator ended while the app was still open.
- `jit failed: …`: JIT did not start; the text is the message the app showed.

### Lines you may see

| In `run.log` | Meaning |
| --- | --- |
| `iPhone18,1, iOS 27.3` | iPhone model and iOS version. Every log starts with this line. |
| `start nano7 with jit` | The model and its backend. `jit` is the fast path, used by development-signed copies and the Simulator. `interpreter` and `threaded` run without JIT and are normal in the App Store and TestFlight editions. Nano 6G starts as `start osos with …`; its other boot modes say `disk` or `diag`. |
| `stage: jit boot`, `stage: jit connect`, `stage: jit` | The app is turning on JIT. If the app closes here, the next log begins with `last run ended during: …` and that stage name. |
| `first frame after 6.4 s` | Seconds from starting the machine to the first picture on the nano screen. A saved state comes back faster than a fresh boot. |
| `saved and paused` | Normal. The iPod was saved when the app left the foreground or you left the Emulator. |
| `paused without saving` | Normal when the screen has not drawn yet or outside Normal boot mode. |
| `paused, save failed` | Saving the iPod failed when the app left the foreground. Try once more; if it repeats, open an issue with the log. |
| `stopped with 0`, or another number | The machine ended while the app was open. The nano screen shows "The emulator stopped. Close the app and open it again." Close and open the app; if it repeats, open an issue. |
| `jit failed: …` | JIT did not turn on. The text after the colon is the message on screen. |
| `jit: starting with builtIn`, `stikDebug`, `external` | The JIT method in use: built into the app, through StikDebug, or waiting for a debugger. |
| `helper: …`, `helper enable: ok` | Progress lines from the built-in JIT helper, and its result. |
| `last helper: …` | Lines the helper wrote just before the app closed. |
| `[log full]` | The log reached its 4 MB limit. Nothing after this line is kept. |

If the newest log has no `start` line, the app stopped before starting the machine: the screen is asking for files, or the page is still turning on JIT (look for `jit:` lines).

## The nano screen asks for files

The nano screen shows "Put these files in Files › On My iPhone › Anachronano › NanoQEMU:" followed by the missing names. Replica works without firmware files; Firmware needs them.

| Model | Folder | Files |
| --- | --- | --- |
| iPod nano 7G | `NanoQEMU` | `vrom_skip2.bin`, `N31.bootloader.rb3`, `gid.tab`, `nand.n7pg` or `nand.factory.n7pg` |
| iPod nano 6G | `NanoQEMU6` | `n6g_bootrom.bin`, `bootloader-fs.dec`, `nand-full2.bin`, `osos.dec` |

- `./anachronano setup` makes the folders; the steps are in [What you need & DFU guide](what-you-need.md).
- Copy the contents of `build/firmware/nano7/out/` (nano 6G: `build/firmware/nano6/out/`) directly into the folder. Do not copy the `out` folder itself.
- `nand.factory.n7pg` is the factory image from setup; on first start the app copies it to `nand.n7pg`. Older installs that keep the files in `nano` and `nano6` instead of `NanoQEMU` and `NanoQEMU6` are read too.
- For nano 6G Disk Mode and Diagnostics, the firmware file is `disk.dec` or `diag.dec`, and Diagnostics uses `bootloader-diag.dec`.
- After copying, tap **Try Again**.

## The screen is black, or stays on the spinner

"Starting" with a spinner is normal until the first picture. A fresh boot takes several seconds; a saved state comes back sooner.

| What the nano screen shows | What to do |
| --- | --- |
| "Starting" for more than a minute | Look in the log for `first frame after` and for the backend named by `start`. A copy without JIT is slower but still draws. If there is no `first frame` and no `stopped`, close and open the app once and watch again; if it repeats, open an issue with the log. |
| "The screen is asleep." with a **Wake** button | The saved state came back with the nano asleep. Tap **Wake** (it presses Sleep/Wake). If the screen stays dark, press Sleep/Wake on the body. |
| "The emulator stopped. Close the app and open it again." | The machine ended (`stopped with …` in the log). Close and open the app. If it repeats, open an issue. |
| A black screen with no text | The machine is starting or has not drawn yet. Wait a few seconds, check `first frame after` in the log, and try Sleep/Wake on the body in case the nano is asleep. |

A fresh firmware image starts with the nano's own language picker. That is the firmware, not a fault.

## JIT does not turn on

Only a development-signed copy can use JIT. The App Store and TestFlight editions have no JIT page and run without it; the Simulator always uses JIT. A `start` line with `interpreter` or `threaded` is normal.

On a development-signed copy, JIT is set under **More (⋯) → Settings → JIT**. Messages and what to do:

| Message | What to do |
| --- | --- |
| "This copy of the app can't use JIT. Reinstall it with a development signature." | This copy cannot use JIT. Start without JIT, or install a development-signed build. |
| "The app closed unexpectedly while starting JIT last time." | The previous run ended during a JIT stage; the top of the log says `last run ended during: …`. Tap **Use JIT Again**, or **Start Without JIT**. |
| "Import a pairing file first.", "This pairing file doesn't work. Import a new one." or "This pairing file is an older kind. Create a new one with iloader." | Set up the pairing file on the JIT page. |
| "Connect LocalDevVPN first." or "JIT didn't turn on in time. Check LocalDevVPN and try again." | Connect LocalDevVPN, then try again. |
| "Install StikDebug first.", "Waiting for StikDebug…" or "StikDebug couldn't be opened." | Install StikDebug, or finish the handshake in StikDebug when it opens. |
| "Waiting for a debugger…" | The app waits for a debugger with `universal.js` to attach. Attach it, or tap **Start Without JIT**. |
| "There isn't enough memory for JIT. Close other apps and try again." | Close other apps and try again. |
| "JIT memory couldn't be set up. Restart iPhone and try again." | Restart the iPhone and try again. |
| "The debugger disconnected. Try again." or "The debugger didn't respond. Use StikDebug with universal.js." | Attach the debugger again, or use StikDebug with `universal.js`. |

**Start Without JIT** starts the emulator now and runs more slowly.

## Emulator, Replica and Firmware

- A new copy opens on ClioPod's Home. Tap the **Emulator** card ("Open the replica") to open the body used last. The arrow under the body goes back to ClioPod from Replica. From Firmware, it goes back to where Firmware was entered: ClioPod, or the body's Replica.
- Under the body, the **Replica** / **Firmware** switch changes what its screen shows. Replica draws ClioPod's own nano screen and needs no firmware files. Firmware shows the original firmware and needs the files listed above.
- **More (⋯) → Model** switches between iPod nano 7G and 6G. Only one model runs at a time: the app asks, shows "Saving and closing…", and closes. Open it again to start the other model.
- If the other model has no firmware files, its screen asks for them in `NanoQEMU` or `NanoQEMU6`.

## Saved state, snapshots and restarts

- The app saves the running iPod when it leaves the foreground; the log says `saved and paused`.
- **More (⋯) → Settings** has **Save Snapshot**, **Restore Snapshot…** (with the date of the last snapshot), and **Boot Mode**.
- "No snapshot for this mode. Save one first." means there is no snapshot for the current mode yet. Save one first.
- "That didn't work. Wait for startup to finish, then try again." means the emulator was busy or had not drawn yet. Wait and try again.
- **More (⋯) → Restart…** restarts the firmware.
- The saved state lives inside the firmware folder: `NanoQEMU/state` for nano 7G (manual snapshot in `NanoQEMU/state/manual`), and `NanoQEMU6/state-osos` for nano 6G. On nano 6G, changes made on the virtual iPod are kept in `state-osos/slot0/nand.n6ov`.
- If a saved state has to be set aside, close the app first, copy the whole firmware folder somewhere safe, and only then move the state folder aside. Never delete it: on nano 6G it can hold changes that exist nowhere else.

## For a test build

These launch arguments work in a DEBUG build from Xcode or the Simulator. Pass them after the bundle ID, for example `xcrun simctl launch booted me.aaronlau.NanoTCTILab -selfFace clio`.

| Argument | Effect |
| --- | --- |
| `-selfFace nano`, `nano6`, `clio` | Start on that face. |
| `-nanoJIT off`, `builtIn`, `stikDebug`, `external` | Pick the JIT method. |
| `-nanoJITSettings` | Show the JIT settings. |
| `-nanoSheet sync`, `music`, `files`, `apps`, `settings`, `jit`, `colors` | Show that sheet after launch. |
| `-nanoDisk` | Open the Files sheet while the emulator runs. |
| `-nanoQEMU` | Start the firmware with the screen only. |
| `-nanoResetState` | Drop the saved state for this run. Only use it on a copy: it removes the saved state. |

## Rules for an agent

- Do not delete or change files in `NanoQEMU` or `NanoQEMU6`. They hold the firmware, the virtual iPod's disk and its saved state, which may be the only copy of the user's music, photos and saves. Work on a copy.
- Do not tell the user to delete the app. On iOS that also removes Files › On My iPhone › Anachronano, with the firmware and the virtual iPod's disk. Ask the user first, and only after a backup.
- Do not ask the user to run `sudo`, turn off phone protections, or install something this page does not mention.
- Do not suggest turning on JIT in the App Store or TestFlight edition: it has no JIT.
- Do not post the log or any user file anywhere. Show them to the owner and let them decide.
- Say what you saw and what you only suspect. If the log does not explain the fault, say so.

## Report a problem

Open an [issue](https://github.com/surfine/Anachronano/issues). Say what you did, what you expected and what happened. Add:

- The `run.log` from the time of the fault, after reading it yourself.
- Your iPhone model and iOS version (also the first line of the log).
- The app version (ClioPod's Home → Settings → Version, or the TestFlight build) and how you installed it: App Store, TestFlight, TrollStore, LiveContainer, SideStore, AltStore, Xcode, or the Simulator.
- Which model you were using, and whether the screen was the Emulator, Replica or Firmware.
