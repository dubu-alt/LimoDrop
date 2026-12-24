<p align="center"><a href="https://dubu-alt.github.io/NaruDrop/en/"><img src="docs/brand/narudrop-penguin-en.png" alt="NaruDrop · A penguin in a green scarf carries a sunset photo in a wooden boat" width="820"></a></p>

# NaruDrop

[한국어](README.md) | **English**

Drag photos, videos and documents between your Android phone and Mac over USB or Wi-Fi.
Preview photos and videos as thumbnails, then check which files are backed up before clearing space on your phone.

*Naru* means “ferry landing” in Korean. The penguin in the green scarf carries a photo across the water, just as NaruDrop carries your files between devices.

[Website](https://dubu-alt.github.io/NaruDrop/en/) · [Download for Mac](https://github.com/dubu-alt/NaruDrop/releases/latest) · [Installation](#install)

<p align="center"><img src="docs/media/demo.gif" alt="NaruDrop demo: drag photos to an external drive, page through them in Quick Look, and clear backed-up ones from the phone" width="780"></p>
<p align="center"><sub>Demo (<a href="docs/media/demo.mp4">watch as MP4</a>) · Pick several photos and drag them onto the Mac panel (an external drive), page through them with Space, then Check Backup moves only the backed-up ones to the phone's trash.<br>The demo and screenshots show the previous app name, LimoDrop.</sub></p>

## Screenshots

Shown with the Korean UI (the default). On an English Mac the same screens appear in English.

| Grid view and Mac panel | List view |
|---|---|
| ![Grid view and Mac panel](docs/media/grid-ko.png) | ![List view](docs/media/list-ko.png) |

| Check Backup |
|---|
| ![Check Backup: finds backed-up files by content, even renamed](docs/media/backup-ko.png) |

## Features

- **Automatic thumbnails** in both grid and list view.
  - Photos are read and downscaled; videos use the phone's MediaStore thumbnails.
  - PDF, Word, Excel, PowerPoint and Hangul (HWP/HWPX) documents show their first page (up to 20 MB).
  - Thumbnails are cached in `~/Library/Caches/NaruDrop`, so they aren't fetched twice.
- **Send to Mac**: select and press **Send to Mac**, or drag to Finder (several items at once on macOS 26+).
- **Send to Phone**: press **Send to Phone**, or drag files and folders from Finder into the window. Click a folder in the path at the top to jump back to it.
- **Live progress**: a bar under every copy shows how much has moved, the speed and about how long is left
  (with the window closed, the menu bar icon shows it too, like `16% · 10s`). Stop it with the ✕ next to the bar (⌘.) or
  **Stop Transfer** in the menu bar menu: the half-copied file is removed, finished ones stay.
- **Live Activities in the menu bar (macOS 27.3 and later)**: transfer progress, a finished or failed transfer, new photos
  and videos on the phone, backup check results and a phone that went away show up live in the menu bar. On macOS 27.2
  and earlier, the finished events come as ordinary notifications. Turn it off with **Live Activities in the Menu Bar**
  in the menu bar menu.
- **Finder's Share menu**: select files in Finder and pick **Share → NaruDrop**, then choose the phone folder. The first
  time, switch it on with **Add to Finder's Share Menu…** in the menu bar menu (System Settings → General → Login Items &
  Extensions → Sharing). Dropping files on the Dock icon does the same.
- **Clean up what's backed up**: compares photos and videos on the phone with an external drive and clears from the phone only
  the ones that are backed up byte for byte, even renamed or moved into other folders. Plugging in the backup drive checks
  again. See [Backup check](#backup-check-and-trash).
- **Trash**: deleted items aren't erased at once; they wait in the phone's `NaruDrop 휴지통` (NaruDrop Trash) for 30 days.
- **Waits in the menu bar**: closing the window keeps NaruDrop in the menu bar; plug in a phone and a notification opens it.
  See [Menu bar](#menu-bar-and-opening-on-plug-in).
- **New folder / rename / delete**, and Quick Look preview with Space or a double-click. Rename with Return or right-click → **Rename…**, as in Finder.
- **Search**: type in the toolbar search field to show only the items in this folder whose names contain it.
- **Copy and move on the phone**: ⌘C, then ⌘V (copy) or ⌥⌘V (move) in another folder, as in Finder. Right-click a folder
  for **Paste / Move into “folder”**. Same-named items are asked about first; replaced ones go to the NaruDrop trash.
- **Import new photos**: **Photos ▾ → Import New Photos** at the top of the Mac panel copies the phone's DCIM photos and videos that the
  folder (or its subfolders) doesn't have yet, by name and size. A same-named file with different content is skipped, never overwritten.
- **Storage and SD card**: the sidebar shows how much space is left on the phone. Phones with an SD card get an **SD Card** entry.
- **Mac panel and external drives**: Mac folders and external SSDs or USB drives open next to the phone's files, so you
  can move files inside the app without Finder. See [Mac panel](#mac-panel-and-external-drives).
- **Sort and group**: sort by name, date, size or kind, and group by kind or by day. Pick them from the ⇅ toolbar button; the choice is remembered.
- **Wireless**: scan one QR code and it works over Wi-Fi without a cable. See [Connect wirelessly](#4-connect-wirelessly-optional).
- **Asks before replacing**: when a same-named file exists, choose Replace, Skip or Cancel. Files replaced on the Mac go to the Trash.
- **Select several**: ⌘-click adds or removes one; ⇧-click selects everything from the last click to here, as in Finder.
- **Shortcuts**: ⌘⌫ delete, ⌘R refresh, ↑↓←→ move the selection (⇧ to extend), ⌘↓ open, ⌘[ back, ⌘↑ up, ⌘A select all, ⇧⌘N new folder, Return rename, ⌘. stop transfer, ⌘C/⌘V copy, ⌥⌘V move
- **Korean file names**: names that macOS stores decomposed (NFD) are written to the phone in standard form (NFC).
- **Korean by default, English supported**: see [Language](#language).

## Install

### 1. adb (installed for you)

NaruDrop talks to the phone through Google's `adb`. **You don't need to install it.**

- If you already have it, NaruDrop uses it: Homebrew (`/opt/homebrew/bin`, `/usr/local/bin`), then the Android SDK
  (`~/Library/Android/sdk/platform-tools`).
- If not, the first launch downloads Google's official platform-tools into `~/Library/Application Support/NaruDrop`,
  **only after checking Google's signature (Google LLC)**. If you were offline, click **Install adb** in the sidebar or
  in the getting-started guide.

### 2. Install the app

> Coming from **LimoDrop**, the old name? Update inside the app and it becomes `NaruDrop.app`, keeping your settings and trash.
> If you install from the DMG by hand, delete the old `LimoDrop.app`.

1. Download `NaruDrop-<version>.dmg` from [Releases](../../releases), open it, and drag `NaruDrop` onto `Applications`.
2. The app isn't notarized by Apple, so macOS blocks the first launch.
   Click "Open Anyway" in **System Settings → Privacy & Security**, or run this once in Terminal:

   ```bash
   xattr -dr com.apple.quarantine /Applications/NaruDrop.app
   ```

**Updates (automatic from v1.7.0)**: NaruDrop checks for a new version at launch and once a day. When there is one it
asks **Update / Later / What's New**; Update downloads it, replaces the app and opens it again. While waiting in the menu
bar it sends a notification instead. Use **Check for Updates…** (NaruDrop menu or the menu bar icon) to check now, and
**Check for Updates Automatically** to turn it off. NaruDrop must be in `Applications` to replace itself.

### 3. Connect the phone (once)

With no phone connected, the NaruDrop window shows a **getting-started guide** that walks you through these steps.
Each step ticks itself off, and it tells you when the phone is waiting for you to tap Allow. Open it again any time with
**Help → Getting Started**.

1. Turn on Developer options on the phone. On Samsung: **Settings → About phone → Software information**, then tap
   **Build number** seven times.
2. Turn on **Settings → Developer options → USB debugging**.
3. Connect the phone to the Mac with a USB cable. The phone asks "Allow USB debugging?";
   tick **Always allow from this computer** and tap **Allow**.
4. Open NaruDrop: the phone's name appears under **Device** at the top left.

### 4. Connect wirelessly (optional)

The phone and the Mac must be on the **same Wi-Fi**. Click **Device → Connect Wirelessly…** at the top left and pick a way:

- **QR code (easiest, Android 11+)**: on the phone, tap **Settings → Developer options → Wireless debugging → Pair device
  with QR code** and scan the code NaruDrop shows. Pairing and connecting happen in one go.
  The first time, macOS asks whether NaruDrop may find devices on your local network: click **Allow**.
- **A phone already connected by USB**: click **Switch to Wi-Fi**, then unplug the cable.
  Restarting the phone ends the wireless connection; plug it in and switch again.
- **Pairing code (Android 11+)**: for when scanning is awkward.
  1. On the phone, turn on **Settings → Developer options → Wireless debugging** and tap **Pair device with pairing code**.
  2. When NaruDrop fills in the IP address and port, enter the six-digit **pairing code** shown on the phone and click **Pair**.
     If the address doesn't fill in, type the one shown on the phone.
  3. You only pair once. Next time, turning on Wireless debugging connects by itself; if it doesn't, enter the IP
     address and port shown at the top of Wireless debugging under **Connect a paired phone**.

A wireless phone shows a Wi-Fi icon in the device list. Its **ⓧ button** (or right-click → **Disconnect**) ends the
connection.

**Phones you've connected are remembered**, so closing the window or the app doesn't mean starting over.

| Situation | Wireless debugging (QR, pairing code) | Switch to Wi-Fi |
|---|---|---|
| Close and reopen the window or app | Stays connected | Stays connected |
| Mac restarts | Connects by itself while Wireless debugging is on | The app reconnects when it opens |
| After ⓧ | Wireless debugging is turned off on the phone; turn it back on and it connects by itself (no re-pairing) | Press **Reconnect** in the sidebar |
| Phone restarts | Turn Wireless debugging back on | Plug in by USB and press **Switch to Wi-Fi** again |

A phone you disconnected with ⓧ isn't reconnected at launch until you press **Reconnect**. To drop it from the list,
right-click → **Forget This Phone**.

**Plugged in by USB means USB only.** If the same phone is also connected wirelessly, that connection is dropped so the
phone appears once. For Wireless debugging phones, Wireless debugging is turned off on the phone too (Samsung phones do
this themselves on USB). A phone connected with **Switch to Wi-Fi** picks up over Wi-Fi when you unplug the cable.
To remove the pairing itself, tap the Mac under **Wireless debugging → Paired devices** on the phone and choose **Forget**;
it can't be removed from the Mac side.
Wi-Fi is slower than USB, so use the cable for large videos.

### If the phone doesn't show up

Run `adb devices` in Terminal and check the status.

| Status | Fix |
|---|---|
| `unauthorized` | Tap **Allow** on the phone's prompt. If it stays unauthorized, run `adb reconnect` or replug the cable. |
| No prompt appears | Tap **Developer options → Revoke USB debugging authorizations**, then replug the cable. |
| Empty list | Make sure the cable carries data (not charge-only) and the phone is unlocked. |

If another phone manager that ships its own adb is running, the two may fight over the phone. Keep just one open.

## Mac panel and external drives

The **Mac** section at the bottom left lists Home, Desktop, Documents and Downloads, plus any **external SSD or USB drive**
plugged into the Mac. The list updates as drives come and go, and the ⏏ button ejects one.

Click one to open the **Mac panel** to the right of the phone's files (the rightmost toolbar button shows or hides it).

- **Phone → Mac/SSD**: drag phone files onto the Mac panel, or select them and press **Copy to Mac Panel** in the toolbar.
- **Mac/SSD → phone**: drag files from the Mac panel onto the phone side, or select them and press **Send to Phone**.
- In the Mac panel, double-click a folder to open it, or a file to open it in its Mac app.

The first time you open Downloads or an external drive, macOS asks whether NaruDrop may access it: click **Allow**.

## Backup check and trash

When photos and videos you copied to an external drive (or a Mac folder) are still on the phone, NaruDrop can clear just
the backed-up ones from the phone.

1. In the **Mac panel**, open the backup. If you sorted it into several folders, open the top of the SSD.
2. Choose **Photos ▾ → Check Backup…** at the top of the Mac panel and pick **All photos and videos** (the whole phone) or **This folder**
   (the open folder, or the selected files). Hidden folders, `Android/` and the trash are skipped.
3. For each phone photo or video, NaruDrop looks for files of the **same size** in the Mac folder (subfolders included)
   and checks that the **content (checksum)** matches, **whatever the name or folder**. Phone checksums are computed on
   the phone, so large videos aren't copied again; Mac checksums are remembered, so later checks are faster.
4. Results:
   - **Backed up**: the same content is on the Mac
   - **Kept on the phone**: backed up, but newer than **Keep recent ones on the phone** (7, 30 or 90 days)
   - **Different content**: a same-named file is on the Mac but differs (edited or converted); left alone
   - **Not on the Mac**: left alone
5. **Move N to Trash** moves only the backed-up files to the phone's trash. Then **Delete Now** empties them from the
   trash to free the space at once, or **Keep for 30 Days** leaves them there.

**Automatic check**: NaruDrop remembers the folder you last checked. When you plug in that drive with a phone connected,
it opens the folder and checks right away; it still asks before moving anything. Turn it off with **Check again when this
drive is plugged in**.

**Trash**: open **NaruDrop Trash** in the sidebar. Every delete (⌘⌫) goes here too.

- Items are moved into the phone's `NaruDrop 휴지통` folder, which is instant and hidden from the gallery.
- **Restore** puts them back where they were. If something with the same name is already there, the item stays in the trash.
- After **30 days** they're deleted for good when the app opens, or use **Empty Trash** any time.
- Items in the trash still use space on the phone. Empty it to free that space right away.

## Menu bar and opening on plug-in

Closing the window doesn't quit NaruDrop: it stays in the menu bar as a phone icon (and leaves the Dock). To quit, use
**Quit NaruDrop** in the menu bar icon, or ⌘Q.

When a phone is plugged in by USB while the window is closed or behind other apps, **When a Phone Is Plugged In** in the
menu bar icon decides what happens:

| Setting | What happens |
|---|---|
| Ask with a Notification (default) | Clicking the "SM S931N connected" notification opens the window on that phone |
| Open NaruDrop | The window comes forward right away |
| Do Nothing | Nothing |

- If the phone is asking to **Allow USB debugging**, NaruDrop reminds you to tap Allow. Tick **Always allow from this
  computer** so it doesn't ask again.
- macOS asks once whether NaruDrop may send notifications: click **Allow**.
- **Open at Login (in the Menu Bar)** starts NaruDrop at login with no window, only the menu bar icon. macOS shows a
  "Background item added" notice, and the login item may be listed as `open`.
- With the window closed, NaruDrop checks for phones less often to save battery, and checks right away when USB is plugged in.

## Requirements

- macOS 14 or later, on **both Apple silicon and Intel Macs** (universal app)
  - Multi-item drag needs macOS 26 or later; older versions drag one item at a time.
- **USB debugging** turned on on the phone (see [Connect the phone](#3-connect-the-phone-once))
- `adb`: NaruDrop uses yours or downloads Google's itself (see [adb](#1-adb-installed-for-you))

## Language

- The default language is **Korean**. Macs set to English get English; any other language gets Korean.
- To use a different language for this app only, add NaruDrop under
  **System Settings → General → Language & Region → Applications**.
- UI text lives in `Localization/ko.lproj/Localizable.strings` (Korean). The keys are the English strings used in the code.

## What's new

- [v1.7.9 update notes](docs/updates/v1.7.9.md): arrow-key selection, VoiceOver support, errors that say what failed
- [v1.7.8 update notes](docs/updates/v1.7.8.md): tidier toolbar and Mac panel, sortable list headers, progress for copies on the phone
- [v1.7.7 update notes](docs/updates/v1.7.7.md): copy and move on the phone, import new photos, storage and SD card
- [v1.7.6 update notes](docs/updates/v1.7.6.md): stop a transfer, rename, search
- [v1.7.5 update notes](docs/updates/v1.7.5.md): one name for sending, coloured send buttons, clickable path
- [v1.7.4 update notes](docs/updates/v1.7.4.md): folding sidebar, Shift-click range selection, menu bar progress
- [v1.7.3 update notes](docs/updates/v1.7.3.md): live transfer progress, Finder Share menu
- [v1.7.2 update notes](docs/updates/v1.7.2.md): adb installed for you, getting-started guide
- [v1.7.1 update notes](docs/updates/v1.7.1.md): thumbnail and selection fixes, new demo video
- [v1.7.0 update notes](docs/updates/v1.7.0.md): automatic updates
- [v1.6.0 update notes](docs/updates/v1.6.0.md): waits in the menu bar, opens on plug-in, open at login
- [v1.5.0 update notes](docs/updates/v1.5.0.md): finds renamed or moved backups, whole-phone check, checks when the drive is plugged in
- [v1.4.0 update notes](docs/updates/v1.4.0.md): backup check and cleanup, phone trash
- [v1.3.1 update notes](docs/updates/v1.3.1.md): USB only while plugged in, picks up over Wi-Fi when unplugged
- [v1.3.0 update notes](docs/updates/v1.3.0.md): remembered wireless phones and Reconnect, UI polish
- [v1.2.2 update notes](docs/updates/v1.2.2.md): preview fixes, phone (green) and Mac (blue) told apart
- [v1.2.1 update notes](docs/updates/v1.2.1.md): asks before replacing, sidebar shows where you are, shortcuts
- [v1.2.0 update notes](docs/updates/v1.2.0.md): wireless (QR code), Mac panel and external drives, sort and group
- [v1.1.1 update notes](docs/updates/v1.1.1.md): works on its own without AndroidFileSync, adb install guide
- [v1.1.0 update notes](docs/updates/v1.1.0.md): new app icon, screenshots and a demo video
- The full history is in [CHANGELOG.md](CHANGELOG.md).

## Build

```bash
./build.sh
```

This produces a universal `NaruDrop.app` and `NaruDrop-<version>.dmg`. To run the self-test during development:

```bash
swift build && .build/debug/NaruDrop --selftest
```

## Versions and releases

Managed automatically with [release-please](https://github.com/googleapis/release-please).

1. Write commit messages as `feat: …` (new feature) or `fix: …` (bug fix).
2. Pushing to main opens a **release PR** with the next version and `CHANGELOG.md`.
3. Merging that PR creates the tag (e.g. `v1.2.0`) and GitHub release, and bumps `version.txt`.
4. A macOS build runner then builds the universal DMG and attaches it to that release.

| Commit | Version change |
|---|---|
| `fix: …` | 1.0.0 → 1.0.1 |
| `feat: …` | 1.0.0 → 1.1.0 |
| `feat!: …` or `BREAKING CHANGE:` in the body | 1.0.0 → 2.0.0 |
