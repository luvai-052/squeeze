<p align="center">
  <img src="docs/screenshots/overview.png" width="720" alt="Squeeze settings window showing space saved and files optimised">
</p>

<h1 align="center">Squeeze</h1>

<p align="center">
  A macOS menu-bar app that shrinks your screenshots, photos, videos and PDFs as you make them,<br>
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

- **Manual:** download `Squeeze.zip` from [Releases](https://github.com/luvai-052/squeeze/releases/latest), unzip it and drag Squeeze into Applications. The app isn't notarised, so the first time you open it, right-click it and choose **Open**.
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
| Memory | **20 MB** (about 60 MB while the Settings window is open) |
| Background polling | None: folders are watched by the kernel (FSEvents) |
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

- **No polling.** Folder changes come from the kernel (FSEvents). The clipboard check is one integer comparison per second, on a coalesced timer. The menu is only built when you open it.
- **Efficiency cores.** Jobs run at background priority, and every encoder is launched with `taskpolicy -b`. macOS keeps them on the efficiency cores with throttled disk I/O, so your foreground apps never compete with Squeeze.
- **Hardware video.** Decoding and encoding use the Mac's media engine (VideoToolbox), not the CPU.
- **Decode once, at the right size.** Images are decoded straight to their target resolution with ImageIO.
- **Power-aware.**
  - In Low Power Mode, videos and PDFs wait.
  - All automatic work pauses if the Mac gets hot.
  - You can choose to pause everything on battery.
- **One heavy job at a time.** Videos and PDFs never run in parallel.

> Low-impact mode trades speed for quiet. On efficiency cores a large PDF takes longer to finish (about 39 s vs Clop's 19 s), but your Mac stays responsive and cool. To go faster, turn it off in **Settings → Battery & CPU**.

## Features

<img src="docs/screenshots/automatic.png" width="49%" alt="Automatic settings"> <img src="docs/screenshots/videos.png" width="49%" alt="Video settings">

| | |
|---|---|
| **Clipboard** | Copied images (screenshots, "Copy Image") are optimised before you paste. |
| **Folder watching** | New images, videos and PDFs in the folders you choose. Defaults are Desktop and Downloads, with per-type size limits. |
| **Drop zone** | Drag any file and a panel appears with Optimise, Aggressive, Downscale, Remove audio and To JPEG/HEIC/MP4/GIF. |
| **Result cards** | Before → after size, drag the file out, Restore, Downscale, Convert, Crop, Speed up, Limit FPS, Copy, Show in Finder. |
| **Images** | PNG (smart palette or lossless), JPEG, HEIC, AVIF, GIF, TIFF and WebP. Convert, downscale, crop and strip metadata. |
| **Videos** | HEVC or H.264 on the hardware encoder. Downscale, crop, cap FPS, speed up, remove audio, or convert to MP4/MOV/GIF. |
| **PDFs** | Three levels: print 300 dpi, balanced 150 dpi, or smallest 72 dpi. Crop pages to an aspect ratio. |
| **Safety** | Originals are backed up as APFS clones, which take no extra space until replaced, and pruned after N days. File dates are kept. Squeeze never re-processes its own output. |
| **Shortcuts** | ⌃⇧C clipboard · ⌃⇧A aggressive · ⌃⇧D downscale · ⌃⇧R restore last · ⌃⇧P pause |
| **Finder** | Right-click → Quick Actions → Optimise with Squeeze |
| **CLI** | `squeeze optimise photo.jpg --aggressive`, `--downscale 0.5`, `--convert gif`, `--crop 16:9`, … |
| **Automation** | `squeeze://optimise?path=…`, `squeeze://clipboard`, `squeeze://pause` and `squeeze://resume`, usable from the Shortcuts app |

Squeeze works out of the box with macOS's built-in encoders and ffmpeg. These optional tools make files smaller:

| Tool | Used for |
|---|---|
| `pngquant` | Smart PNG palettes, usually 60–70% smaller |
| `jpegoptim` | Smaller JPEGs at the same visual quality |
| `gifsicle` | Animated GIFs |
| `ghostscript` | PDFs |
| `webp` | WebP output |
| `ffmpeg` | Video and GIF conversion |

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

## License

MIT. Squeeze is an independent project and isn't affiliated with Clop or its developer.
