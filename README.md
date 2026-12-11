# CleanShot

One-key clean screenshots for **Final Fantasy XI (Windower 4)** — press **`Print Screen`** to automatically hide FFXI's HUD, nameplates, and **every Windower addon & plugin overlay** without disabling or unloading a single addon.

---

## Why CleanShot?

Normally, getting a truly clean screenshot in Windower 4 means manually toggling `Scroll Lock`, typing `/names off`, and hoping `screenshot png hide` doesn't race your renderer — or unloading addons and losing GearSwap modes, ZoneTimer clocks, and Timers bars.

**CleanShot** handles all of it automatically in a single keypress with **zero addon unloading and zero state loss**:

1. **Hides FFXI's native HUD** (chat log, menus, compass, party list) via state-tracked `Scroll Lock` — preserving your state if you already hid the HUD manually.
2. **Hides character, NPC, and mob nameplates** (including Master Stars and Linkshell icons) via `/names off` — preserving manual `/names` state and suppressing system chat echo.
3. **Fixes Windower's `EndScene`/`Present` overlay race** by firing `screenshot <format> hide` **synchronously inside `prerender` (`IDirect3DDevice8::BeginScene`)**, deterministically activating `Hook.dll`'s native overlay skip so **100% of Windower addons, `FFXIDB`, `Timers`, `showfps`, and console** disappear cleanly for that frame — even under high-FPS pacing, VSync, dgVoodoo, or XIris Frame Generation.
4. **Flushes temporal buffers** (`120 ms` / `>= 5` frames) so DLSS / upscalers leave zero ghosted UI artifacts.
5. **Restores everything seamlessly** in ~180 ms (with a 2.5 s watchdog failsafe).

**Zero external Lua libraries. Works out of the box on vanilla FFXI, dgVoodoo, and XIris.**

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

---

## Keybinds (Auto-Bound on Load, Restored on Unload)

| Key | Action |
|---|---|
| `Print Screen` (`sysrq`) | Take a **100% clean screenshot** (hides FFXI HUD, `/names`, and all Windower overlays) |
| `Ctrl + Print Screen` (`^sysrq`) | Take a **raw screenshot** (keeps HUD, chat logs, parses, and Windower overlays) |
| `ESC` *(during countdown/timelapse)* | Instant cancel — restores HUD and `/names` immediately |

---

## Core Commands (`//cleanshot`, `//cshot`, `//snap`)

| Command | Description |
|---|---|
| `//snap` | Take a clean screenshot immediately |
| `//snap <seconds>` | Countdown timer before capturing (e.g. `//snap 3` for emotes, WS, or poses) |
| `//snap raw` | Take a raw screenshot with UI & overlays visible |
| `//snap photo` *(or `//snap toggle`)* | Toggle **Photo Mode** — keeps FFXI HUD, `/names`, and `showfps` hidden while you move/orbit the camera for multiple instant `Print Screen` shots |
| `//snap format <png\|jpg\|bmp>` | Set screenshot format (default: `png`) |
| `//snap names [on\|off]` | Toggle hiding `/names` during capture (default: `on`) |
| `//snap ui [on\|off]` | Toggle hiding FFXI HUD (`Scroll Lock`) during capture (default: `on`) |
| `//snap delay <ms>` | Tune pre-capture settle delay (`50`–`2000`, default: `120`) |
| `//snap notify [on\|off]` | Toggle post-capture chat confirmation (default: `on`) |
| `//snap bind [on\|off]` | Toggle automatic `sysrq` / `^sysrq` keybinding (default: `on`) |
| `//snap sync [visible\|hidden]` | Resync tracked Scroll Lock state if loaded while HUD was already hidden |
| `//snap cancel` | Cancel an active countdown, capture, or timelapse |
| `//snap status` / `//snap help` | Show active configuration and command help |

---

## Bonus: XIris Photo Boost & Sun-Sweep Timelapse *(Optional)*

If you run the **XIris** renderer, CleanShot automatically detects XIris's per-process IPC (`look-command-<pid>.txt`) and unlocks two extra features — both snapshot your live XIris settings before making changes and restore them automatically on exit, cancel, logout, or unload. *(Ignored cleanly if you don't use XIris.)*

![CleanShot Blueblade Fell 24h XIris Timelapse](preview.gif)
*Captured completely hands-free in-game with `//snap tl 24h 96 loop boost gif+mp4` (`10 fps`, soft ND-filter shutter drag).*

### XIris Atmospheric Boost
Live-toggles volumetric god-rays, fog, and ground mist profiles (`cinema` or `subtle`) without touching your saved gameplay settings:
* `//snap boost [cinema|subtle|off]` — Live-toggle atmospheric boost anytime
* `//snap photo [cinema|subtle|raw]` — Photo Mode with chosen boost (`raw` keeps your current lighting)
* `//snap photoboost <cinema|subtle|off>` — Set default boost used by `//snap photo`

### XIris Sun-Sweep Timelapse (`//snap tl ...`)
*Additional requirements for timelapse compilation only:* Windower's built-in **Run** plugin + **Python 3** + **FFmpeg** on `PATH` *(optional: `Pillow` for `crossfade` loops)*.

Steps XIris `sun stage on` + `sun hour <H>` across a preset or custom hour range, shows a live viewfinder pill visible to *you* and **100% invisible** in captured frames, then silently compiles **2-pass palette GIF**, **1080p H.264 MP4**, and/or **24-bit Animated WebP** into `screenshots/timelapse/`.

| Command | Description |
|---|---|
| `//snap tl golden` | `14:00 → 19:00`, 60 frames, `pingpong` (afternoon god-rays into sunset) |
| `//snap tl dawn` | `04:30 → 09:30`, 60 frames, `loop` (blue hour into sunrise) |
| `//snap tl day` | `06:00 → 18:30`, 75 frames, `loop` (full daylight arc) |
| `//snap tl sunset` | `16:00 → 20:30`, 60 frames, `loop` (golden hour into twilight) |
| `//snap tl night` | `19:00 → 05:30`, 60 frames, `loop` (crosses midnight cleanly) |
| `//snap tl 24h` | `00:00 → 24:00`, 96 frames, seamless 24h infinite loop |
| `//snap tl <start> <end> [frames] [flags]` | Custom sweep, e.g. `//snap tl 13:30 18:30 60 pingpong boost gif+mp4` |
| `//snap reencode [flags]` | Re-encode your last timelapse folder with new FPS, width, drag, or loop mode |

**Combinable Timelapse Flags (any order):**
* **Frames:** `5`–`600` (e.g. `//snap tl 24h 96`)
* **Loop Mode:** `loop`, `pingpong` (boomerang), `crossfade` (tail-to-head dissolve)
* **Outputs:** `gif`, `mp4`, `webp`, `gif+mp4` *(default)*, `gif+webp`, `mp4+webp`, `all`
* **XIris Boost:** `boost` / `cinema`, `subtle`, `noboost`
* **ND-Filter Shutter Drag:** `drag` / `nd` *(default: soft 3-frame `1 2 1` silky clouds)*, `dragheavy` / `dreamy` *(5-frame `1 2 3 2 1`)*, `nodrag` *(crisp raw frames)*
* **Camera Slider:** `panleft`, `panright` *(subtle camera pan pulse between frames)*
* **Tuning:** `fps=<1..60>`, `width=<240..3840>`, `mp4width=<320..3840>`, `settle=<150..5000>`, `discord` *(auto-fit GIF `< 9.8 MB`)*, `keep` / `clean`

**Persistent Timelapse Defaults:** `//snap tloutputs`, `//snap tlfps`, `//snap tlwidth`, `//snap tldrag <off|soft|heavy>`, `//snap tlsettle`, `//snap tlboost`, `//snap tlkeep`, `//snap tldiscord`.

---

## Troubleshooting & Safety

* **If Windows 11 Snipping Tool steals Print Screen:** Disable *Settings → Accessibility → Keyboard → "Use the Print screen key to open screen capture"* so Windower receives `sysrq`.
* **Loaded while HUD was already hidden?** Run `//snap sync hidden` once so CleanShot knows your Scroll Lock state.
* **Using `//snap tl` with XIris:** Close the `//xiris` panel before starting a timelapse (XIris's settings UI renders outside Windower's `Hook.dll`). Press **`ESC`** anytime to abort.
* **Zero Packet Injection:** Uses strictly official client commands (`setkey`, `input /names`, `screenshot`) and local XIris IPC.
