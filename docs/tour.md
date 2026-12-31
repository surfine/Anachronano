[Back to Anachronano](../README.md)

English | [简体中文](tour.zh-CN.md)

# A tour in screenshots

Every picture on this page is a capture of the iPhone app from this repository, built from source and run on an iPhone 18 Pro simulator with iOS 27.2. The decrypted firmware files were copied into `NanoQEMU` and `NanoQEMU6` before the first launch. One capture, of the JIT page, comes from a development-signed iPhone 17 Pro and keeps the app in Traditional Chinese; its caption says so.

The simulator always uses JIT. On an iPhone the app normally runs on the TCTI interpreter; the measured difference is in the [README](../README.md#platforms-and-performance).

## 1. The iPod on the screen

<p>
  <img src="tour/clio-home.jpg" width="150" alt="ClioPod's Home: the Emulator card with the line Open the replica, and nine app tiles: Music, Videos, Fitness, Podcasts, Photos, Radio, Clock, Voice Memos and Settings">
  <img src="tour/home-replica.jpg" width="150" alt="The app in Replica mode: an iPod nano 7G body showing the recreated nano home screen with Music, Videos, Fitness, Podcasts, Photos and Radio">
  <img src="tour/firmware-home.jpg" width="150" alt="The app in Firmware mode: the same nano 7G body showing the home screen drawn by the original firmware">
  <img src="tour/firmware-language-picker.jpg" width="150" alt="The nano 7G firmware's own language picker, with English (US) selected and a Done button">
</p>

A new install opens on ClioPod's Home. Tap the **Emulator** card ("Open the replica") to open the nano body. The arrow under the body goes back to ClioPod from Replica; from Firmware it returns to where Firmware was entered.

At the bottom of the screen the app draws an iPod nano 7G. The segmented control under it switches what the screen shows. **Replica** draws the iPhone-side recreation of the nano home screen; **Firmware** shows the picture the original firmware writes to the display. A fresh firmware image starts with the nano's own language picker, as a real iPod does.

## 2. More

<p><img src="tour/more-menu.jpg" width="150" alt="The More menu over the firmware home screen: Sync, Files, Apps, Take Screenshot, Display, Model, Settings and Restart"></p>

The **More (⋯)** button opens the rest of the app: **Sync**, **Files**, **Apps** (nano 7G only), **Take Screenshot**, **Display**, **Model**, **Settings**, and **Restart…**.

## 3. Files

<p>
  <img src="tour/files.jpg" width="150" alt="Files sheet on a fresh nano 7G disk: Apps, Data and Library folders, the line Changes reach iPod when you tap Apply, Reload from iPod, and Apply">
  <img src="tour/files-add.jpg" width="150" alt="The add menu: Import File or Folder, New Folder, Import Project and Go to Folder">
  <img src="tour/import-project.jpg" width="150" alt="The Import Project submenu: iOSOniPodNano, watchOS, OSoniPodNano and NanoApps">
</p>

**More › Files** opens the working folder of the current model: `NanoQEMU` on nano 7G, `NanoQEMU6` on nano 6G. On this fresh nano 7G disk it holds `Apps`, `Data` and `Library`. The page states the rule above the button: changes reach the iPod when you tap **Apply**. **Reload from iPod** replaces the folder with the files on the current disk, and unapplied changes are lost.

The **＋** button opens the menu in the second capture: **Import File or Folder**, **New Folder**, **Import Project** and **Go to Folder**. The last two open a submenu; **Import Project** lists the four community projects in the third capture. [Ecosystem](ecosystem.md) describes what each project expects and where its files land on the disk.

## 4. Apps

<p><img src="tour/apps.jpg" width="150" alt="Apps sheet on a fresh nano 7G disk: Find More Apps, Use Apps on the Disk, a plus button and a search field"></p>

**More › Apps** (nano 7G only) is the app list. On a fresh disk it is empty and offers **Find More Apps**, which opens napps.store inside the app, and **Use Apps on the Disk**. The **＋** button imports a `.nanoapp` folder or a ZIP that contains one. Once the list manages apps, each app appears with a switch, a search field filters them, and swiping an app opens **Open** or **Delete**. When the iPod is using the apps already on its disk, the page says so and offers **Choose Apps**.

## 5. Sync

<p>
  <img src="tour/sync.jpg" width="150" alt="Sync sheet on a fresh install: Music Not Synced, Photos Not Synced with Choose Photos, Videos Not Synced with Add Video, switches for Contacts, Calendars, Reminders and Notes, Recordings and Workouts, and Timer and Stopwatch">
  <img src="tour/music.jpg" width="150" alt="Music page: Songs on iPod Not Synced, Allow Access to Music Library, Playback Automatic, Include All Songs, Songs to Sync 0, Add Music from Files and a Sync button">
</p>

**Sync** is the page for everything that moves between the iPhone and Pixo OS. The first capture is a fresh install: nothing is synced yet, the four two-way switches (Contacts, Calendars, Reminders, Notes) are off, and the entries for recordings and for the timer and stopwatch sit at the bottom.

**Music** asks for access to the iPhone Music library, then shows the songs already on the iPod, the playback and include options, the count of songs to sync, and **Add Music from Files**. The **Sync** button in the top corner starts the copy. On a device with music, the Music row on the Sync page and the count here show how many songs are on the iPod.

**Choose Photos** opens the system photo picker and converts each photo for the nano; the photos then appear in Photos on the iPod. **Add Video** takes one video at a time. [How it works](how-it-works.md) lists what each switch does on the Pixo OS side.

## 6. Settings, snapshots and JIT

<p>
  <img src="tour/settings.jpg" width="150" alt="Settings sheet: Performance Boost, JIT On, Save Snapshot, Shake to Shuffle, Sound Check, Repeat Slideshow, Shuffle Slideshow, Resume Videos, Boot Mode Normal and Share Logs">
  <img src="tour/jit-simulator.jpg" width="150" alt="JIT page in the simulator: Status On and the line The simulator always uses JIT">
</p>

**Settings** holds **Performance Boost** (runs the nano 7G at twice its stock clock), **JIT** with its live status, **Save Snapshot** and, after a snapshot exists, **Restore Snapshot…**, the iPod playback options, **Boot Mode**, and **Share Logs**. The iPod saves its state when you leave; a snapshot is a point you choose yourself, and restoring it discards anything after the snapshot.

In the simulator the JIT page shows only **Status: On** and the line that the simulator always uses JIT. On an iPhone the same page chooses how JIT is turned on: built-in where the helper is present, or through StikDebug with a pairing file and LocalDevVPN. This capture is from a development-signed iPhone 17 Pro during development, with the app in Traditional Chinese:

<p><img src="tour/jit-device.jpg" width="150" alt="JIT page on a development-signed iPhone in Traditional Chinese: status Off, a prompt to import a pairing file, method Built-in, LocalDevVPN not connected, Connect LocalDevVPN, Turn On JIT and Start Without JIT"></p>

A regular release install has no built-in helper and runs on the interpreter; the README lists the measured difference.

## 7. Display and model

<p>
  <img src="tour/display-menu.jpg" width="150" alt="The Display submenu: Body Color, Place in AR, Real Size, Keep Rotation and Screen Only">
  <img src="tour/model-menu.jpg" width="150" alt="The Model submenu: nano 7 checked and nano 6">
</p>

**Display** changes the body colour, places the iPod in AR (this needs the camera of a real iPhone), toggles real size and rotation, and shows the screen only. **Model** switches between nano 7G and nano 6G. Only one model runs at a time: choosing the other asks **Switch to nano 6?**, and **Save and Close** saves the running one and closes the app so the next launch starts the other.

## 8. nano 6G

<p>
  <img src="tour/nano6-language-picker.jpg" width="150" alt="The nano 6G firmware language picker on its square screen">
  <img src="tour/nano6-home.jpg" width="150" alt="The nano 6G firmware home screen, a square display showing the Music menu icon">
  <img src="tour/nano6-menu.jpg" width="150" alt="The More menu on nano 6G: Sync, Files, Take Screenshot, Display, Model, Settings and Restart, without Apps">
</p>

On nano 6G the app draws a square iPod nano 6G and runs Pixo OS 1.2 from `NanoQEMU6`. It has its own first-boot language picker, and its **More** menu has no **Apps** entry.

## What these pictures do not show

- Frame rates and boot times; those numbers are in the [README](../README.md#platforms-and-performance) and come from real devices.
- FM radio (it opens but receives no signal), AirPods, and USB sync with iTunes or Finder.
- The macOS app. It uses the same engine and has its own window; these captures are all from the iPhone app.
