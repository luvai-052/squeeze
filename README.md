<p align="center">
  <img src="docs/screenshots/overview.png" width="720" alt="Squeeze settings window showing space saved and files optimised">
</p>

<h1 align="center">Squeeze</h1>

<p align="center">
  A macOS menu-bar app that shrinks your screenshots, photos, videos, audio and PDFs as you make them,<br>
  and is built to stay off your CPU while it does it.
</p>

<p align="center">
  <a href="https://github.com/luvai-052/squeeze/releases/latest"><img src="https://img.shields.io/github/v/release/luvai-052/squeeze?label=download" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-native-brightgreen" alt="Apple Silicon native">
  <img src="https://img.shields.io/badge/idle%20CPU-0.03%25-brightgreen" alt="Idle CPU">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="MIT license"></a>
</p>

---

## Install

Paste this in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/luvai-052/squeeze/main/install.sh | zsh
```

This downloads the latest release, puts it in `/Applications` and starts it. Squeeze then appears in your menu bar.

For the smallest files, also install the optional encoders. You need [Homebrew](https://brew.sh) for this:

```bash
curl -fsSL https://raw.githubusercontent.com/luvai-052/squeeze/main/install.sh | zsh -s -- --with-encoders
```

<details>
<summary>Other ways to install</summary>

- **Manual:** download `Squeeze.zip` from [Releases](https://github.com/luvai-052/squeeze/releases/latest), unzip it and drag Squeeze into Applications. The app isn't notarised, so macOS may block it the first time. Open **System Settings → Privacy & Security**, scroll to **Security** and click **Open Anyway**. On macOS 14 you can right-click it and choose **Open** instead.
- **From source:** you need the Xcode Command Line Tools (`xcode-select --install`). Then run:
  ```bash
  git clone https://github.com/luvai-052/squeeze && cd squeeze && ./build.sh --install
  ```
  This also works on Intel Macs.
- **Uninstall:** `rm -rf /Applications/Squeeze.app ~/Library/Application\ Support/Squeeze`

</details>

Requires macOS 14 Sonoma or later. Release builds are for Apple Silicon.

## How efficient is it?

All numbers below were measured on an Apple Silicon MacBook. You can reproduce them with the [benchmark scripts](#measure-it-yourself).

### Sitting in the menu bar

| | Squeeze |
|---|---|
| CPU while idle | **0.03 s per 2 min** (0.03% of one core) |
| Memory | **13 MB** (about 60 MB while the Settings window is open) |
| Background polling | Folders: none, the kernel (FSEvents) watches them. Clipboard: one counter read, about 3× a second in use and once a second when idle |
| Energy Impact (Activity Monitor) | 0.0 |

### Optimising files

CPU time is the total for the job: the app plus every encoder it launched. For comparison, the same files were also run through Clop, a popular paid optimiser, on the same Mac.

| File | Squeeze CPU | Clop CPU | Squeeze saved | Clop saved | Visual quality (SSIM, 1 = identical) |
|---|---:|---:|---:|---:|---|
| Screenshot, PNG 0.7 MB | **0.65 s** | 2.45 s | **72%** | 66% | same |
| Desktop wallpaper, PNG 6.6 MB | **3.3 s** | 5.2 s | 63% | 66% | same |
| Photo, JPEG 4.6 MB | **1.1 s** | 1.6 s | 86% | 92% | same (0.994) |
| Photo, JPEG 2.4 MB | **0.4 s** | 0.8 s | 57% | 65% | same (0.98) |
| Animated GIF, 9.5 MB | **2.5 s** | 3.7 s | 26% | 26% | same |
| Scanned PDF, 7 MB | **38 s** | 98 s | 81% | 90% | – |
| Screen recording, MOV 57 MB | **2.4 s** | 11.4 s | **76%** | 75% | Squeeze sharper (0.982 vs 0.978) |

How many times less CPU Squeeze used for each file:

```mermaid
xychart-beta
    title "Less CPU than Clop (×)"
    x-axis ["Screenshot", "Wallpaper", "Photo 1", "Photo 2", "GIF", "PDF", "Video"]
    y-axis "times less CPU" 0 --> 5
    bar [3.8, 1.6, 1.5, 2.1, 1.4, 2.6, 4.7]
```

### Why it's light

- **No folder polling.** Folder changes come from the kernel (FSEvents). The clipboard check is one integer comparison, about 3 times a second while you're using the Mac and once a second when you're not, on a coalesced timer. The menu is only built when you open it.
- **Efficiency cores.** Files found in watched folders are encoded with `taskpolicy -b`: macOS keeps them on the efficiency cores with throttled disk I/O, so your foreground apps don't compete with Squeeze. Screenshots and files you drop or pick run at full speed.
- **Hardware video.** Decoding and encoding use the Mac's media engine (VideoToolbox), not the CPU.
- **Decode once, at the right size.** Images are decoded straight to their target resolution with ImageIO.
- **Power-aware.**
  - In Low Power Mode, only images are optimised automatically.
  - All automatic work pauses if the Mac gets hot.
  - You can choose to pause everything on battery.
- **One heavy job at a time.** Videos, audio and PDFs never run in parallel.

> Low-impact mode trades speed for quiet: files from watched folders take longer to finish, but your Mac stays responsive and cool. To go faster, turn it off in **Settings → Battery & CPU**.

## What's new

### 1.5 – audio

- **Squeeze now compresses audio, but only when it's worth it.**
  - WAV, AIFF, FLAC and Apple Lossless become AAC in an `.m4a`, typically 7–10× smaller with no audible difference. The original goes to the Trash and Backups, so Restore brings it back. You can turn this off in Settings → Audio.
  - MP3 and AAC files are re-encoded only when their bitrate is well above what they need (for example a 320 kbps MP3 or a 256 kbps AAC). Files that are already lean, like 128 kbps MP3s and HE-AAC, are left alone. A re-encode is only kept if it's at least 15% smaller.
  - Audio-only `.mp4` files (WhatsApp audio) go through the same rules and keep their extension.
  - Tags and cover art are kept. Encoding uses Apple's AAC encoder.
- Settings → Audio: *Standard* (music 128 kbps, voice 64 kbps) or *Smaller* (96 / 48 kbps). Settings → Automatic → Audio picks the watched folders (Desktop and Downloads by default).
- Drop zone and result cards work for audio, including *Fit under* Discord, WhatsApp and Email.
- Files Squeeze leaves unchanged no longer keep a backup copy.

### 1.4.5 – card delay, audio-only files

- **Cards appear a moment after a file is saved.** Settings → General → *Appear after* sets the wait: 0.5, 1 (default), 2, 3, 4 or 5 seconds. It applies to screenshots, downloads and watched folders. Compression still starts at once, and files you drop show their card straight away.
- **Fixed: WhatsApp audio failed with "Stream map '' matches no streams".** WhatsApp saves voice notes and audio as `.mp4` files with no video in them. Squeeze now leaves files like these alone when it finds them automatically, and says "Audio only" if you drop one.

### 1.4.4 – remove PDF passwords, AirDrop fix

- **Remove a PDF's password, on your Mac.** Drop a PDF on *Unlock* in the drop zone, pick *Remove password…* from a PDF card's ⋯ menu, or choose *Remove PDF password…* in the menu bar. Type the password and Squeeze saves a copy without it next to the original (`statement-unlocked.pdf`). The original is never changed. Nothing is uploaded, and the password is never saved, logged or put on a command line.
- **Updates, with nothing personal sent.** Squeeze checks for a new version every few hours and asks before installing it. Updates are signed, and one that doesn't match the signature is refused. A check sends the Squeeze and macOS versions, the chip type, and whether it's this Mac's first check ever and of the day, week and month, so active Macs can be counted without an ID. Totals of file types, actions, failures and space saved are only sent if you agree. Your files and their names never leave your Mac. Turn checks off in Settings.
- A wrong password is caught right away and you can try again. A PDF that opens freely but blocks printing or copying needs its owner password to lift those limits.
- Links, notes, form fields, bookmarks and the title are kept, and pages look the same. With Ghostscript installed the copy stays about the size of the original.
- `squeeze unlock statement.pdf` asks for the password without showing it. Piped in, it reads one password per line. `squeeze://remove-password?path=…` opens the password prompt (the password can't be passed in the link).
- **Fixed: AirDropped photos were compressed twice.** AirDrop rewrites a file just after it lands, which Squeeze took for a second new file. Squeeze now ignores a file it is already working on, and a queued job skips a file that has already been compressed.

### 1.4.3 – security fixes

- **Links ask before changing files.** Any web page or app can open a `squeeze://` link, so `squeeze://optimise?path=…` now asks first and shows which files and what it will do. Tick *Always allow links* once if you use Squeeze from Shortcuts.
- **Private files stay private.** A file that only you can read keeps those permissions after optimising. Before, it could become readable by other accounts on the Mac when *Keep file dates* was off.
- **Test-only links are off.** The links that render Squeeze's panels to a PNG for testing could be pointed at any file and overwrite it. They now only work when turned on by hand.
- **Symlinks** are optimised where they point, and the link stays a link.

### 1.4.2 – picks up new files in under half a second

- **Screenshots and downloads are picked up instantly.** From the file appearing to the compressed result: about 0.45 s, down from 3.5–3.9 s. macOS now reports the new file at once instead of after a 1.5 s batch, and files that arrive finished (screenshots, browser downloads) start right away: Squeeze reads the last few bytes to confirm the file is complete instead of waiting 2 s for the size to settle. Files still being written are left alone until they stop growing, as before.
- **Copied images are handled in about 0.1–0.5 s.** The clipboard is checked about 3 times a second while you're using the Mac, and once a second when you're away, same as before. Each check takes about 1 µs.
- **Screenshots run at normal priority** even in low-impact mode, since you usually paste them right away. Downloads stay low-impact.
- **A tip in Screenshots settings** when macOS's floating thumbnail is on: macOS only saves the screenshot once that preview slides away, about 5 s later.
- Idle cost is unchanged: no polling of folders, no CPU while nothing happens.

### 1.4.1 – PDFs 15× faster, and fixed for Preview

- **Image-heavy PDFs compress up to 15× faster.** A 52 MB, 33-page brandbook went from 54 s to under 5 s. Ghostscript was converting every image to sRGB one pixel at a time; colours are now left as they are, which also keeps them more faithful.
- **Fixed: PDFs with transparency could break in Preview.** Pages with soft masks rendered as a tiny box or went blank in Preview, Quick Look and Safari, and some lost their images entirely. If a PDF compressed with an earlier version looks wrong, use Restore on its card or re-run it from the backup.
- **Files you start yourself run at full speed.** Low-impact mode now applies only to files Squeeze finds on its own in watched folders. Drops, menu actions, card actions, bulk folders and the CLI no longer wait on efficiency cores.

### 1.4 – remove background

- **Remove background from images.** Drop a photo on *Remove BG* in the drop zone, or pick *Remove background* from a result card's ⋯ menu after it has been compressed. Squeeze cuts the subject out into a new transparent PNG next to the photo (`photo-no-bg.png`). The original is never touched, and a card that was already compressed is cut out from the untouched backup, not the compressed copy.
- It uses Apple's on-device subject-lifting model, the same one behind *Remove Background* in Photos and Preview. It ships with macOS (no download, Squeeze stays small), runs on the Neural Engine in well under a second, and nothing leaves your Mac. Works best on a clear subject: people, pets, products, objects. Photos with no clear subject, like a landscape, say *No subject found* instead of producing a bad cutout.
- `squeeze optimise photo.jpg --remove-bg`, or `squeeze://optimise?path=…&remove-bg=1`. Cutouts are PNG by default; add `--convert webp` (or HEIC/AVIF/TIFF) for another transparent format.
- Fixed: the first file after launch could fail with *Can't write* because start-up cleanup removed its temp folder.

### 1.3 – cancel and timed pause

- **Cancel mid-compression.** Each result card has a ✕ next to its progress bar. It stops the encoder at once and leaves your original exactly as it was: Squeeze only ever writes into a temp folder, and the result replaces nothing until the very end. Queued files can be cancelled too, and *Stop* on a bulk job now also stops the file in progress.
- **Pause for a while.** *Pause automatic optimisation* in the menu bar now offers 1 hour, 8 hours, 24 hours or until you resume. The menu shows when it ends, and it resumes on its own, even across sleep or a restart.
- `squeeze://cancel` stops every job; `squeeze://pause?hours=8` pauses for a set time.

### 1.2 – live progress

- Result cards show a slim progress bar and an estimate that counts down, e.g. *40% · 15 s left*. Videos and PDFs report real progress from ffmpeg and Ghostscript. Images, which take a second or two, get a short gliding bar. Files waiting behind another video or PDF say *Queued*.
- Progress updates are throttled to two a second and the countdown only ticks while a job is running, so idle cost is unchanged.

### 1.1 – rules, screenshots, size targets, bulk folders

All four run on the existing event-driven watchers, so idle cost is unchanged (re-measured: 0.04 s of CPU over 2 minutes). 1.1.1 also made the drop zone a compact square with only the actions that fit what you're dragging (no "To JPEG" for a video), and the result cards smaller.

<img src="docs/screenshots/rules.png" width="49%" alt="Rules"> <img src="docs/screenshots/screenshots.png" width="49%" alt="Screenshot workflow">

- **Rules.** "When a file like this arrives, do that", like Hazel but for media. Match on type, folder, extension, size or "screenshots only". Then optimise (or not), convert, downscale, fit under a size, rename from a template, move into a folder (optionally by month) or copy to the clipboard. The first matching rule wins. Ready-made templates include *HEIC → JPEG*, *Big videos → under 25 MB* and *File PDFs by month*.
- **Screenshot workflow.** Rename new screenshots with the date and the app you were looking at (`Screenshot {date} at {time} – {app}`). Save as JPEG or HEIC, downscale Retina shots to 1×, copy to the clipboard (and optionally trash the file), move them into a folder, or file them by month.
- **Fit under a size.** One click makes a file fit Discord (10 MB), WhatsApp (16 MB), email (25 MB) or a custom limit. It's in the drop zone, on result cards, under *Fit clipboard for* in the menu, and in the CLI (`--target 10MB`). Videos get an exact bitrate, PDFs a computed DPI, and images are scaled and re-encoded until they fit.

  | File | Target | Result | CPU |
  |---|---:|---:|---:|
  | Photo, JPEG 4.6 MB | 1 MB | 374 KB | 0.7 s |
  | Wallpaper, PNG 6.6 MB | 1 MB | 500 KB | 3.2 s |
  | Scanned PDF, 7 MB | 1 MB | 675 KB | 34 s |
  | Screen recording, MOV 57 MB | 10 MB | 9.2 MB | 3.4 s |
- **Bulk folders.** Drop a folder (or more than 5 files), choose *Optimise a whole folder…*, or right-click a folder in Finder. Everything is optimised recursively, with one small progress panel and a Stop button. Files already optimised are skipped, so running it again is instant.

## Features

<img src="docs/screenshots/automatic.png" width="49%" alt="Automatic settings"> <img src="docs/screenshots/videos.png" width="49%" alt="Video settings">

| | |
|---|---|
| **Clipboard** | Copied images (screenshots, "Copy Image") are optimised before you paste. |
| **Folder watching** | New images, videos, audio and PDFs in the folders you choose, with per-type size limits. Defaults: Desktop and Downloads for images and audio, Desktop for videos, Downloads for PDFs. |
| **Drop zone** | Drag any file or folder and a panel appears with Optimise, Aggressive, Downscale, Remove background, Trim or Join (videos), Edit pages, Sign or Combine (PDFs), To JPG, Split, Unlock (PDF password), Mute, Extract audio, To JPEG/HEIC/MP4/GIF and Fit under… (Discord, WhatsApp, email or your own size). |
| **Result cards** | Live progress with time left, and a cancel button that stops the job and keeps the original untouched. Then before → after size, drag the file out, Restore, Remove background, Edit pages, Save pages as and Remove password (PDFs), Extract audio (videos), Downscale, Convert, Crop, Speed up, Limit FPS, Copy, Show in Finder. |
| **Images** | PNG (smart palette or lossless), JPEG, HEIC, AVIF, GIF, TIFF and WebP. Convert, downscale, crop and strip metadata. |
| **Videos** | HEVC or H.264 on the hardware encoder. Downscale, crop, cap FPS, speed up, remove audio, or convert to MP4/MOV/GIF. Extract the audio as M4A (copied without loss when the video uses AAC, as most do) or MP3; the video isn't changed. |
| **Audio** | WAV, AIFF and FLAC become M4A. MP3 and AAC are re-encoded only when it's worth it. Tags and cover art are kept. |
| **PDFs** | Three levels: print 300 dpi, balanced 150 dpi, or smallest 72 dpi. Crop pages to an aspect ratio. |
| **Trim and join videos** | A window to trim a video, cut a piece out of the middle, or put several in order and join them. Cuts are copied with no quality loss when possible, and a clip may then start a moment early; *Exact cuts* re-encodes to cut on the spot. Videos of different shapes are fitted to the first one with black bars. Your originals are never changed. |
| **Sign PDFs** | Draw your signature with the mouse or a finger on the trackpad, or take it from a photo of it on paper. Click to place it, along with initials, the date or any text, on one page or all of them. It becomes part of the page, so it can't be dragged off. This is a picture of your signature, not a certificate-based digital signature. Saved signatures stay on your Mac. |
| **PDF tools** | A window that shows every page. Combine PDFs and images, drag to reorder, rotate, delete, split, save pages as JPG, PNG or text, and save a copy with a password. All on your Mac; your files are never changed unless you save over one. |
| **Safety** | Originals are backed up as APFS clones, which take no extra space until replaced, and pruned after N days. File dates are kept. Squeeze never re-processes its own output. |
| **Pause** | From the menu bar: for 1, 8 or 24 hours, or until you resume. Watchers fully stop while paused. |
| **Shortcuts** | ⌃⇧C clipboard · ⌃⇧A aggressive · ⌃⇧D downscale · ⌃⇧R restore last · ⌃⇧P pause |
| **Finder** | Right-click files or folders → Quick Actions → Optimise with Squeeze, Edit or Combine as PDF with Squeeze, or Trim or Join Videos with Squeeze |
| **CLI** | `squeeze optimise photo.jpg --aggressive`, `--downscale 0.5`, `--convert gif`, `--crop 16:9`, `--target 10MB`, `--remove-bg`, `--extract-audio` (add `--mp3` for MP3), or a whole folder: `squeeze optimise ~/Pictures`. `squeeze unlock file.pdf` removes a PDF's password. `squeeze pdf combine a.pdf b.jpg -o out.pdf`, `squeeze pdf split file.pdf --every 2`, `squeeze pdf pages file.pdf "1-3, 7" -o out.pdf`, `squeeze pdf jpg file.pdf`. `squeeze video trim clip.mp4 --from 0:05 --to 1:20`, `squeeze video join a.mp4 b.mp4 -o out.mp4` |
| **Automation** | `squeeze://optimise?path=…&target=10MB` or `&extract-audio=mp3` (asks before changing files unless you allow links), `squeeze://clipboard`, `squeeze://cancel` (stop all jobs), `squeeze://pause` (or `?hours=8`), `squeeze://resume` and `squeeze://pdf?path=…` and `squeeze://video?path=…` (open those windows), usable from the Shortcuts app |

Squeeze works out of the box with macOS's built-in encoders. These optional tools make files smaller:

| Tool | Used for |
|---|---|
| `pngquant` | Smart PNG palettes, usually 60–70% smaller |
| `jpegoptim` | Smaller JPEGs at the same visual quality |
| `gifsicle` | Animated GIFs |
| `ghostscript` | PDFs |
| `webp` | WebP output |
| `ffmpeg` | Better video and audio compression, all video actions, MKV/WebM/AVI, re-encoding MP3s |

## Measure it yourself

```bash
git clone https://github.com/luvai-052/squeeze && cd squeeze

bench/idle.sh 300                       # CPU and memory while idle, over 5 minutes
bench/bench.sh ~/Desktop/*.png          # CPU, time and size per file (works on copies)
```

`bench/bench.sh` reports the total CPU time of Squeeze plus every encoder it spawned. It also shows how much of that ran on efficiency vs performance cores.

## Building

```bash
./build.sh            # → build/Squeeze.app
./build.sh --install  # → /Applications/Squeeze.app
./build.sh --zip      # → build/Squeeze.zip (what the release contains)
```

Pushing a `v*` tag builds the app on GitHub Actions and attaches `Squeeze.zip` to the release.

## Made by

Squeeze is built by [luvai.dev](https://luvai.dev). Find more apps there.

## License

MIT. Squeeze is an independent project and isn't affiliated with Clop or its developer.
