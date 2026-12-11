# CleanShot

One-key clean screenshots, **XIris Atmospheric Photo Boost**, and **XIris Sun-Sweep Timelapse** (auto-compiled to GIF / MP4 / WebP) for **Final Fantasy XI (Windower 4)**.

![CleanShot Blueblade Fell 24h XIris Timelapse](preview.gif)
*Captured completely hands-free in-game with `//snap tl 24h 96 loop boost gif+mp4` (`10 fps`, soft ND-filter shutter drag).*

## Why CleanShot?

Windower's built-in `bind sysrq screenshot png hide` has three common frustrations:
1. It leaves **FFXI's native HUD** (chat log, menus, compass, party list) visible unless you manually press `Scroll Lock` before and after.
2. It leaves **character/NPC/mob nameplates, Master Stars, and Linkshell icons** visible unless you manually type `/names off` and `/names on`.
3. Because `bind sysrq` fires asynchronously from the keyboard hook, keypresses that land between D3D8 `EndScene()` and `Present()` (very common with high-FPS GPUs, VSync, dgVoodoo, or XIris Frame Generation) capture a dirty frame with every Windower overlay (`FFXIDB`, `Timers`, `showfps`, `XIVCrossbar`, `EquipViewer`, `GearSwap`, etc.) still drawn.

**CleanShot** fixes all three automatically with **zero addon unloading and zero state loss** — GearSwap modes, ZoneTimer clocks, Timers buffs, and party trackers stay completely untouched.

---

## Features

* **One-Key Clean Screenshots (`Print Screen`)**
  * Silences Windower console echo (`console_displayactivity 0`).
  * Automatically hides FFXI's native HUD via state-tracked `Scroll Lock` (preserves your state if you already toggled Scroll Lock manually).
  * Automatically hides all PC/NPC/mob nameplates, Master Stars, and Linkshell icons via `/names off` (preserves manual `/names` state and suppresses system chat echo).
  * Waits a brief settle window (`120 ms` / `>= 5` frames) so DLSS / XIris / FrameGen temporal buffers flush with zero ghosted UI.
  * Executes `screenshot <format> hide` **synchronously inside `prerender` (`IDirect3DDevice8::BeginScene`)**, deterministically hitting Windower's native `EndScene` overlay kill-switch before `Present()` captures the frame.
  * Restores everything seamlessly in ~180 ms (with a 2.5 s watchdog failsafe).
* **Raw Screenshots (`Ctrl + Print Screen`)**
  * Still lets you capture full HUD, chat logs, parses, and Windower overlays whenever you want them.
* **Photo Mode & XIris Atmospheric Boost (`//snap photo` / `//snap boost`)**
  * Keeps FFXI HUD, `/names`, and `showfps` hidden while you orbit the camera and fire instant clean shots with `Print Screen`.
  * On **XIris** clients, optionally applies live volumetric god-ray & mist presets (`cinema` / `subtle`) via XIris's per-process IPC (`look-command-<pid>.txt`), snapshotting and restoring your exact gameplay settings automatically on exit, cancel, logout, or unload.
* **XIris Sun-Sweep Timelapse Engine (`//snap tl ...`)**
  * Sweeps XIris `sun stage on` + `sun hour <H>` across built-in presets (`golden`, `dawn`, `day`, `sunset`, `night`, `24h`) or any custom hour range (supports decimals, `HH:MM`, and midnight wraps).
  * Shows a **live viewfinder HUD** (`CleanShot TL [24h] 24/96 | Sun 06:00 | ~72s left | [ESC] Cancel`) visible to *you* and **100% invisible** in every captured frame.
  * Press **`ESC`** at any time to abort immediately (even while FFXI's HUD is hidden).
  * Silently launches a background FFmpeg compiler that organizes raw PNGs into `screenshots/timelapse/` and builds **2-pass palette GIF**, **1080p H.264 MP4**, and/or **24-bit Animated WebP** — with built-in **ND-filter shutter drag** (`tmix`) for creamy, relaxing rolling clouds, `loop` / `pingpong` / `crossfade` modes, and optional `< 10 MB` Discord GIF auto-fit.
  * Instant re-encoding (`//snap reencode ...`) lets you tweak FPS, width, shutter drag, loop mode, or formats from saved PNGs without re-shooting.

---

## Requirements

| Feature | Requirements |
|---|---|
| Clean Screenshots, Countdown, Photo Mode | **Windower 4 only** (zero external Lua libraries, zero extra installs) |
| XIris Atmospheric Boost | **XIris** renderer running in FFXI |
| XIris Sun-Sweep Timelapse (`//snap tl`) | XIris + Windower's built-in **Run** plugin + **Python 3** + **FFmpeg** on `PATH` *(optional: `Pillow` for `crossfade` loop mode)* |

---

## Installation

1. Copy the `cleanshot` folder into your `Windower4/addons/` directory:
   ```text
   Windower4/addons/cleanshot/
     cleanshot.lua
     compile_timelapse.py
     run_compiler.vbs
     README.md
     LICENSE
   ```
2. Load in-game:
   ```text
   //lua load cleanshot
   ```
3. *(Optional)* Auto-load on startup by adding `lua load cleanshot;` to `Windower4/scripts/init.txt`.
   *(For timelapses, ensure Windower's built-in `Run` plugin is enabled in the Windower launcher.)*

---

## Keybinds (Auto-Bound on Load, Restored on Unload)

| Key | Action |
|---|---|
| `Print Screen` (`sysrq`) | Take a 100% clean screenshot (hides HUD, `/names`, and all Windower overlays) |
| `Ctrl + Print Screen` (`^sysrq`) | Take a raw screenshot (keeps HUD, chat, and Windower overlays) |
| `ESC` *(during timelapse/countdown)* | Instant cancel — restores HUD, `/names`, and XIris lighting immediately |

---

## Commands (`//cleanshot`, `//cshot`, `//snap`)

### Screenshots & Photo Mode
| Command | Description |
|---|---|
| `//snap` | Take a clean screenshot immediately |
| `//snap <seconds>` | Countdown timer before capturing (e.g. `//snap 3` for emotes/poses) |
| `//snap raw` | Take a raw screenshot with UI & overlays visible |
| `//snap photo [cinema\|subtle\|raw]` | Toggle Photo Mode (hides HUD/names/FPS + optional XIris boost) |
| `//snap boost [cinema\|subtle\|off]` | Live-toggle XIris god-ray & mist boost anytime |
| `//snap photoboost <cinema\|subtle\|off>` | Set default XIris boost used by Photo Mode |
| `//snap cancel` | Cancel active countdown, capture, or timelapse |

### XIris Sun-Sweep Timelapse
| Command | Description |
|---|---|
| `//snap tl golden` | `14:00 → 19:00`, 60 frames, `pingpong` (afternoon god-rays into sunset) |
| `//snap tl dawn` | `04:30 → 09:30`, 60 frames, `loop` (blue hour into sunrise) |
| `//snap tl day` | `06:00 → 18:30`, 75 frames, `loop` (full daylight arc) |
| `//snap tl sunset` | `16:00 → 20:30`, 60 frames, `loop` (golden hour into twilight) |
| `//snap tl night` | `19:00 → 05:30`, 60 frames, `loop` (crosses midnight cleanly) |
| `//snap tl 24h` | `00:00 → 24:00`, 96 frames, seamless 24h infinite loop |
| `//snap tl <start> <end> [frames] [flags]` | Custom sweep, e.g. `//snap tl 13:30 18:30 60 pingpong boost gif+mp4` |
| `//snap reencode [flags]` | Re-encode your most recent timelapse folder with new settings |

**Combinable Timelapse Flags (any order):**
* **Frames:** `5`–`600` (e.g. `//snap tl 24h 96`)
* **Loop Mode:** `loop`, `pingpong` (boomerang), `crossfade` (tail-to-head dissolve)
* **Outputs:** `gif`, `mp4`, `webp`, `gif+mp4` *(default)*, `gif+webp`, `mp4+webp`, `all`
* **XIris Boost:** `boost` / `cinema`, `subtle`, `noboost`
* **ND-Filter Shutter Drag:** `drag` / `nd` *(default: soft 3-frame `1 2 1` silky clouds)*, `dragheavy` / `dreamy` *(5-frame `1 2 3 2 1`)*, `nodrag` *(crisp raw frames)*
* **Camera Slider:** `panleft`, `panright` *(subtle camera pan pulse between frames)*
* **Tuning:** `fps=<1..60>`, `width=<240..3840>`, `mp4width=<320..3840>`, `settle=<150..5000>`, `discord` *(auto-fit GIF `< 9.8 MB`)*, `keep` / `clean`

### Persistent Settings
| Command | Description |
|---|---|
| `//snap format <png\|jpg\|bmp>` | Screenshot format (default: `png`) |
| `//snap names [on\|off]` | Hide `/names` during capture (default: `on`) |
| `//snap ui [on\|off]` | Hide FFXI HUD via Scroll Lock (default: `on`) |
| `//snap delay <ms>` | Single-shot settle delay (`50`–`2000`, default: `120`) |
| `//snap tloutputs <fmt>` | Default timelapse output formats (default: `gif+mp4`) |
| `//snap tlfps <N>` | Default timelapse playback FPS (default: `10`) |
| `//snap tlwidth <px>` | Default timelapse GIF/WebP width (default: `960`) |
| `//snap tldrag <off\|soft\|heavy>` | Default ND-filter cloud shutter drag (default: `soft`) |
| `//snap tlsettle <ms>` | Timelapse GI/DLSS settle delay after XIris ack (default: `550`) |
| `//snap tlboost <cinema\|subtle\|off>` | Default XIris boost for timelapses (default: `off`) |
| `//snap tlkeep [on\|off]` | Keep raw PNG frames in subfolder after compile (default: `on`) |
| `//snap tldiscord [on\|off]` | Auto-fit timelapse GIFs under 9.8 MB for Discord (default: `off`) |
| `//snap sync [visible\|hidden]` | Resync tracked Scroll Lock state if loaded while HUD was already hidden |
| `//snap status` / `//snap help` | Show active configuration, XIris status, and command help |

---

## Troubleshooting & Tips

* **Windows 11 Snipping Tool steals Print Screen:** Disable *Settings → Accessibility → Keyboard → "Use the Print screen key to open screen capture"* so Windower receives `sysrq`.
* **Close `//xiris` before starting a timelapse:** XIris's settings panel renders outside Windower's `Hook.dll`, so close the `//xiris` window before running `//snap tl`.
* **Loaded while HUD was already hidden?** Run `//snap sync hidden` once so `CleanShot` knows your Scroll Lock state.
* **Strict Safety:** Uses strictly official client inputs (`setkey`, `input /names`, `screenshot`) and local XIris IPC — **zero packet injection**.
