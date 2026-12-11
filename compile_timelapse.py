#!/usr/bin/env python3
"""
CleanShot Timelapse Compiler (compile_timelapse.py)
Collects frame-locked Windower PNG screenshots from a CleanShot XIris timelapse
run, organizes them into screenshots/timelapse/<run>/frames/, and compiles
cinema-grade 2-pass palette GIF, H.264 MP4, and/or Animated WebP via FFmpeg.

Can also be invoked standalone to re-encode any existing timelapse folder:
    python compile_timelapse.py --reencode <timelapse_dir> [--fps 20] [--width 1280]
                                [--loop pingpong|loop|crossfade] [--outputs gif+mp4]
"""

import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PNG_SIG = b"\x89PNG\r\n\x1a\n"
PNG_IEND = b"IEND\xaeB`\x82"
IMG_RE = re.compile(r"^img_(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})\.(png|jpg|bmp)$", re.I)


def find_ffmpeg() -> str:
    """Locate ffmpeg executable on PATH or standard WinGet install locations."""
    found = shutil.which("ffmpeg")
    if found:
        return found
    local_app = os.environ.get("LOCALAPPDATA", "")
    if local_app:
        winget_root = Path(local_app) / "Microsoft" / "WinGet" / "Packages"
        if winget_root.exists():
            for exe in winget_root.rglob("ffmpeg.exe"):
                return str(exe)
    raise FileNotFoundError("ffmpeg.exe not found on PATH or in WinGet packages.")


def lookup_zone_name(windower_path: Path, zone_id: int) -> str:
    """Parse zone name lazily from Windower4/res/zones.lua without loading it into FFXI RAM."""
    if not zone_id:
        return "Vanadiel"
    zones_lua = windower_path / "res" / "zones.lua"
    if not zones_lua.exists():
        return f"Zone_{zone_id}"
    try:
        text = zones_lua.read_text(encoding="utf-8", errors="ignore")
        pattern = re.compile(rf"\[{int(zone_id)}\]\s*=\s*\{{[^}}]*?en\s*=\s*\"([^\"]+)\"")
        m = pattern.search(text)
        if m:
            raw = m.group(1)
            safe = re.sub(r"[^A-Za-z0-9]+", "_", raw).strip("_")
            return safe or f"Zone_{zone_id}"
    except Exception:
        pass
    return f"Zone_{zone_id}"


def parse_windower_timestamp(filename: str):
    """Parse Hook.dll's img_YYYYMMDD_HHMMSS.<ext> local timestamp into Unix epoch."""
    m = IMG_RE.match(filename)
    if not m:
        return None
    y, mo, d, h, mi, s = (int(m.group(i)) for i in range(1, 7))
    try:
        return datetime.datetime(y, mo, d, h, mi, s).timestamp()
    except ValueError:
        return None


def is_complete_image(path: Path) -> bool:
    """Ensure Hook.dll's async screenshot encoder thread has finished writing the file."""
    try:
        size = path.stat().st_size
        if size < 128:
            return False
        ext = path.suffix.lower()
        with path.open("rb") as f:
            head = f.read(16)
            if ext == ".png":
                if not head.startswith(PNG_SIG):
                    return False
                f.seek(max(0, size - 32))
                tail = f.read(32)
                return PNG_IEND in tail
            elif ext in (".jpg", ".jpeg"):
                if not head.startswith(b"\xff\xd8"):
                    return False
                f.seek(max(0, size - 16))
                tail = f.read(16)
                return b"\xff\xd9" in tail
            return True
    except OSError:
        return False


def wait_for_frames(
    screenshots_dir: Path,
    start_epoch: float,
    end_epoch: float,
    expected_count: int,
    ext: str,
    max_wait_sec: float = 15.0,
) -> list[Path]:
    """Wait for Windower's background PNG thread to finish flushing all captured frames."""
    deadline = time.monotonic() + max_wait_sec
    target_ext = "." + ext.lower().lstrip(".")
    candidates: list[tuple[float, Path]] = []

    while True:
        candidates = []
        temp_bmps_pending = False
        if screenshots_dir.exists():
            for entry in screenshots_dir.iterdir():
                if not entry.is_file():
                    continue
                ts = parse_windower_timestamp(entry.name)
                if ts is None or not ((start_epoch - 1.5) <= ts <= (end_epoch + 3.0)):
                    continue
                suf = entry.suffix.lower()
                if target_ext != ".bmp" and suf == ".bmp":
                    temp_bmps_pending = True
                elif suf == target_ext:
                    candidates.append((ts, entry))
        candidates.sort(key=lambda pair: (pair[0], pair[1].name))

        all_complete = bool(candidates) and all(is_complete_image(p) for _, p in candidates)
        if all_complete and not temp_bmps_pending and len(candidates) >= max(1, expected_count):
            break
        if time.monotonic() >= deadline:
            # Final filter: only keep complete, non-corrupt images
            candidates = [(ts, p) for ts, p in candidates if is_complete_image(p)]
            break
        time.sleep(0.25)

    return [p for _, p in candidates]


def build_sequence_dir(frames: list[Path], loop_mode: str, temp_root: Path) -> tuple[Path, int, str]:
    """
    Create a numbered sequence directory for FFmpeg input supporting:
      - loop      : 1 .. N
      - pingpong  : 1 .. N, N-1 .. 2 (zero duplicate pause at endpoints)
      - crossfade : dissolves tail K frames smoothly into head K frames for an invisible loop
    Uses hardlinks (or copies on cross-volume) for zero wasted disk I/O.
    """
    seq_dir = temp_root / "seq"
    seq_dir.mkdir(parents=True, exist_ok=True)
    ext = frames[0].suffix.lower()

    effective_mode = loop_mode.lower()

    if effective_mode == "crossfade" and len(frames) >= 12:
        try:
            from PIL import Image
            n = len(frames)
            k = max(4, min(10, n // 5))
            idx = 1
            # Body: frames[k .. n-k-1]
            for src in frames[k : n - k]:
                dst = seq_dir / f"f_{idx:05d}{ext}"
                try:
                    os.link(src, dst)
                except OSError:
                    shutil.copy2(src, dst)
                idx += 1
            # Crossfade bridge: dissolve frames[n-k+i] -> frames[i], wrapping cleanly into frames[k]
            for i in range(k):
                alpha = (i + 1) / float(k + 1)
                with Image.open(frames[n - k + i]) as im_a, Image.open(frames[i]) as im_b:
                    blended = Image.blend(im_a.convert("RGB"), im_b.convert("RGB"), alpha)
                    dst = seq_dir / f"f_{idx:05d}{ext}"
                    blended.save(dst)
                idx += 1
            return seq_dir, idx - 1, "crossfade"
        except Exception:
            effective_mode = "loop"

    ordered: list[Path] = list(frames)
    if effective_mode in ("pingpong", "boomerang", "bounce") and len(frames) >= 3:
        ordered = list(frames) + list(reversed(frames[1:-1]))
        effective_mode = "pingpong"
    else:
        effective_mode = "loop"

    for idx, src in enumerate(ordered, start=1):
        dst = seq_dir / f"f_{idx:05d}{ext}"
        try:
            os.link(src, dst)
        except OSError:
            shutil.copy2(src, dst)

    return seq_dir, len(ordered), effective_mode


def run_ffmpeg(cmd: list[str]) -> None:
    creationflags = subprocess.CREATE_NO_WINDOW if sys.platform == "win32" else 0
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        creationflags=creationflags,
    )
    if proc.returncode != 0:
        err_tail = (proc.stderr or "").strip().splitlines()[-8:]
        raise RuntimeError("FFmpeg failed: " + " | ".join(err_tail))


def build_base_filter(
    width: int,
    fps: int,
    frame_count: int,
    effective_mode: str,
    shutter_drag: str = "off",
) -> tuple[str, str]:
    """
    Build the FFmpeg video filter chain.
    Returns (filter_complex_body, output_label) so GIF/MP4/WebP can chain cleanly.
    """
    scale_expr = f"scale='min({int(width)},iw)':-2:flags=lanczos"
    drag = (shutter_drag or "off").lower()
    drag_expr = ""
    if drag in ("soft", "on", "true", "drag", "nd", "1"):
        drag_expr = ",tmix=frames=3:weights='1 2 1'"
    elif drag in ("heavy", "strong", "dreamy", "2"):
        drag_expr = ",tmix=frames=5:weights='1 2 3 2 1'"
    fc = f"[0:v]{scale_expr}{drag_expr},fps={fps}[base]"
    return fc, "[base]"


def encode_gif(
    ffmpeg: str,
    input_pattern: str,
    fps: int,
    width: int,
    frame_count: int,
    effective_mode: str,
    out_path: Path,
    discord_limit_mb: float = 0.0,
    shutter_drag: str = "off",
) -> Path:
    def _render(target_width: int, max_colors: int, bayer_scale: int) -> None:
        base_fc, base_lbl = build_base_filter(target_width, fps, frame_count, effective_mode, shutter_drag)
        fc = (
            f"{base_fc};"
            f"{base_lbl}split=2[s0][s1];"
            f"[s0]palettegen=max_colors={max_colors}:stats_mode=diff[p];"
            f"[s1][p]paletteuse=dither=bayer:bayer_scale={bayer_scale}:diff_mode=rectangle[out]"
        )
        cmd = [
            ffmpeg, "-y", "-hide_banner", "-loglevel", "error",
            "-framerate", str(fps),
            "-i", input_pattern,
            "-filter_complex", fc,
            "-map", "[out]",
            "-loop", "0",
            str(out_path),
        ]
        run_ffmpeg(cmd)

    _render(width, 256, 3)

    # Optional Discord auto-fit (< 9.8 MB) without destroying crispness unnecessarily
    if discord_limit_mb > 0 and out_path.exists():
        limit_bytes = int(discord_limit_mb * 1024 * 1024)
        for fallback_w, colors, bayer in ((768, 224, 3), (640, 192, 2), (540, 160, 2)):
            if out_path.stat().st_size <= limit_bytes:
                break
            if fallback_w >= width:
                continue
            _render(fallback_w, colors, bayer)

    return out_path


def encode_mp4(
    ffmpeg: str,
    input_pattern: str,
    fps: int,
    width: int,
    frame_count: int,
    effective_mode: str,
    out_path: Path,
    shutter_drag: str = "off",
) -> Path:
    base_fc, base_lbl = build_base_filter(width, fps, frame_count, effective_mode, shutter_drag)
    fc = f"{base_fc};{base_lbl}format=yuv420p[out]"
    cmd = [
        ffmpeg, "-y", "-hide_banner", "-loglevel", "error",
        "-framerate", str(fps),
        "-i", input_pattern,
        "-filter_complex", fc,
        "-map", "[out]",
        "-c:v", "libx264",
        "-crf", "16",
        "-preset", "medium",
        "-movflags", "+faststart",
        str(out_path),
    ]
    run_ffmpeg(cmd)
    return out_path


def encode_webp(
    ffmpeg: str,
    input_pattern: str,
    fps: int,
    width: int,
    frame_count: int,
    effective_mode: str,
    out_path: Path,
    shutter_drag: str = "off",
) -> Path:
    base_fc, base_lbl = build_base_filter(width, fps, frame_count, effective_mode, shutter_drag)
    cmd = [
        ffmpeg, "-y", "-hide_banner", "-loglevel", "error",
        "-framerate", str(fps),
        "-i", input_pattern,
        "-filter_complex", base_fc,
        "-map", base_lbl,
        "-c:v", "libwebp_anim",
        "-lossless", "0",
        "-quality", "85",
        "-compression_level", "5",
        "-loop", "0",
        str(out_path),
    ]
    run_ffmpeg(cmd)
    return out_path


def parse_outputs(outputs_str: str) -> list[str]:
    low = (outputs_str or "gif+mp4").lower().strip()
    if low == "all":
        return ["gif", "mp4", "webp"]
    tokens = [t.strip() for t in re.split(r"[+,/\s]+", low) if t.strip()]
    valid = [t for t in tokens if t in ("gif", "mp4", "webp")]
    # Preserve order, deduplicate
    seen = set()
    out = []
    for v in valid:
        if v not in seen:
            seen.add(v)
            out.append(v)
    return out or ["gif", "mp4"]


def fmt_size(path: Path) -> str:
    b = path.stat().st_size
    if b >= 1024 * 1024:
        return f"{b / (1024 * 1024):.1f} MB"
    return f"{b / 1024:.0f} KB"


def write_status(status_file: Path | None, ok: bool, run_dir: str, summary: str) -> None:
    if not status_file:
        return
    try:
        status_file.parent.mkdir(parents=True, exist_ok=True)
        prefix = "OK" if ok else "ERR"
        status_file.write_text(f"{prefix}|{run_dir}|{summary}\n", encoding="utf-8")
    except OSError:
        pass


def compile_frames(
    frames: list[Path],
    out_dir: Path,
    base_name: str,
    fps: int,
    gif_width: int,
    mp4_width: int,
    outputs: list[str],
    loop_mode: str,
    discord_limit_mb: float,
    shutter_drag: str = "off",
) -> list[Path]:
    ffmpeg = find_ffmpeg()
    ext = frames[0].suffix.lower()
    produced: list[Path] = []

    with tempfile.TemporaryDirectory(prefix="cleanshot_tl_") as tmp:
        seq_dir, seq_count, effective_mode = build_sequence_dir(frames, loop_mode, Path(tmp))
        pattern = str(seq_dir / f"f_%05d{ext}")

        for kind in outputs:
            if kind == "gif":
                out_file = out_dir / f"{base_name}.gif"
                encode_gif(ffmpeg, pattern, fps, gif_width, seq_count, effective_mode, out_file, discord_limit_mb, shutter_drag)
                produced.append(out_file)
            elif kind == "mp4":
                out_file = out_dir / f"{base_name}.mp4"
                encode_mp4(ffmpeg, pattern, fps, mp4_width, seq_count, effective_mode, out_file, shutter_drag)
                produced.append(out_file)
            elif kind == "webp":
                out_file = out_dir / f"{base_name}.webp"
                encode_webp(ffmpeg, pattern, fps, gif_width, seq_count, effective_mode, out_file, shutter_drag)
                produced.append(out_file)

    return produced


def process_job(job_path: Path) -> int:
    job = json.loads(job_path.read_text(encoding="utf-8"))
    status_file = Path(job["status_file"]) if job.get("status_file") else None
    last_dir_file = Path(job["last_dir_file"]) if job.get("last_dir_file") else None

    try:
        mode = job.get("mode", "capture")
        fps = max(1, min(60, int(job.get("fps", 18))))
        gif_width = max(240, min(3840, int(job.get("gif_width", 960))))
        mp4_width = max(320, min(3840, int(job.get("mp4_width", 1920))))
        outputs = parse_outputs(job.get("outputs", "gif+mp4"))
        loop_mode = str(job.get("loop_mode", "loop")).lower()
        discord_limit_mb = float(job.get("discord_limit_mb", 0.0))
        shutter_drag = str(job.get("shutter_drag", "off")).lower()

        if mode == "reencode":
            run_dir = Path(job["run_dir"])
            frames_dir = run_dir / "frames"
            if not frames_dir.exists():
                raise RuntimeError(f"Frames folder not found: {frames_dir}")
            frames = sorted(
                [p for p in frames_dir.iterdir() if p.is_file() and p.suffix.lower() in (".png", ".jpg", ".bmp")]
            )
            if len(frames) < 2:
                raise RuntimeError(f"Need at least 2 frames to encode (found {len(frames)}).")
            meta_file = run_dir / "meta.json"
            meta = json.loads(meta_file.read_text(encoding="utf-8")) if meta_file.exists() else {}
            base_stem = meta.get("base_name", run_dir.name)
            drag_tag = f"_drag-{shutter_drag}" if shutter_drag not in ("off", "", "none") else ""
            suffix = f"_{fps}fps_{gif_width}w_{loop_mode}{drag_tag}"
            produced = compile_frames(
                frames, run_dir, base_stem + suffix, fps, gif_width, mp4_width, outputs, loop_mode, discord_limit_mb, shutter_drag
            )
            summary = f"{len(frames)} frames -> " + " + ".join(f"{p.name} ({fmt_size(p)})" for p in produced)
            write_status(status_file, True, str(run_dir), summary)
            return 0

        # Standard capture harvest mode
        windower_path = Path(job["windower_path"])
        screenshots_dir = Path(job["screenshots_dir"])
        start_epoch = float(job["start_epoch"])
        end_epoch = float(job["end_epoch"])
        expected_count = int(job.get("expected_count", 1))
        ext = str(job.get("format", "png")).lower()
        preset = re.sub(r"[^A-Za-z0-9_-]+", "", str(job.get("preset", "custom"))) or "custom"
        zone_id = int(job.get("zone_id", 0))
        zone_name = lookup_zone_name(windower_path, zone_id)
        keep_frames = bool(job.get("keep_frames", True))

        harvested = wait_for_frames(screenshots_dir, start_epoch, end_epoch, expected_count, ext)
        if len(harvested) < 2:
            raise RuntimeError(f"Only found {len(harvested)} captured frame(s) in {screenshots_dir}.")

        stamp = datetime.datetime.fromtimestamp(start_epoch).strftime("%Y%m%d_%H%M%S")
        run_name = f"{stamp}_{zone_name}_{preset}"
        run_dir = screenshots_dir / "timelapse" / run_name
        frames_dir = run_dir / "frames"
        frames_dir.mkdir(parents=True, exist_ok=True)

        moved_frames: list[Path] = []
        for idx, src in enumerate(harvested, start=1):
            dst = frames_dir / f"frame_{idx:04d}{src.suffix.lower()}"
            shutil.move(str(src), str(dst))
            moved_frames.append(dst)

        base_name = f"{zone_name}_{preset}_{len(moved_frames)}f"
        produced = compile_frames(
            moved_frames, run_dir, base_name, fps, gif_width, mp4_width, outputs, loop_mode, discord_limit_mb, shutter_drag
        )

        # Save metadata for future instant re-encodes (`//snap reencode`)
        meta = {
            "zone_id": zone_id,
            "zone_name": zone_name,
            "preset": preset,
            "base_name": base_name,
            "frame_count": len(moved_frames),
            "start_hour": job.get("start_hour"),
            "end_hour": job.get("end_hour"),
            "fps": fps,
            "gif_width": gif_width,
            "mp4_width": mp4_width,
            "loop_mode": loop_mode,
            "outputs": outputs,
            "boost": job.get("boost"),
            "pan": job.get("pan"),
            "shutter_drag": shutter_drag,
            "created_at": stamp,
        }
        (run_dir / "meta.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")

        if not keep_frames:
            shutil.rmtree(frames_dir, ignore_errors=True)

        if last_dir_file:
            last_dir_file.parent.mkdir(parents=True, exist_ok=True)
            last_dir_file.write_text(str(run_dir) + "\n", encoding="utf-8")

        summary = f"{len(moved_frames)} frames -> " + " + ".join(f"{p.name} ({fmt_size(p)})" for p in produced)
        write_status(status_file, True, str(run_dir), summary)
        return 0

    except Exception as exc:
        write_status(status_file, False, "", str(exc))
        return 1
    finally:
        # Remove transient job file once processed
        if job.get("cleanup_job", True):
            try:
                job_path.unlink(missing_ok=True)
            except OSError:
                pass


def main() -> int:
    parser = argparse.ArgumentParser(description="CleanShot XIris Timelapse Compiler")
    parser.add_argument("job", nargs="?", help="Path to CleanShot JSON job manifest")
    parser.add_argument("--reencode", help="Standalone re-encode of an existing timelapse directory")
    parser.add_argument("--fps", type=int, default=18)
    parser.add_argument("--width", type=int, default=960)
    parser.add_argument("--mp4-width", type=int, default=1920)
    parser.add_argument("--outputs", default="gif+mp4")
    parser.add_argument("--loop", default="loop")
    parser.add_argument("--drag", default="off", choices=["off", "soft", "heavy"], help="ND-filter shutter drag cloud smoothing")
    parser.add_argument("--discord", action="store_true", help="Auto-fit GIF under 9.8 MB for Discord")
    args = parser.parse_args()

    if args.reencode:
        run_dir = Path(args.reencode).resolve()
        frames_dir = run_dir / "frames"
        frames = sorted(
            [p for p in frames_dir.iterdir() if p.is_file() and p.suffix.lower() in (".png", ".jpg", ".bmp")]
        )
        if len(frames) < 2:
            print(f"Error: need at least 2 frames in {frames_dir}", file=sys.stderr)
            return 1
        outputs = parse_outputs(args.outputs)
        drag_tag = f"_drag-{args.drag}" if args.drag != "off" else ""
        produced = compile_frames(
            frames,
            run_dir,
            f"{run_dir.name}_{args.fps}fps_{args.width}w_{args.loop}{drag_tag}",
            args.fps,
            args.width,
            args.mp4_width,
            outputs,
            args.loop,
            9.8 if args.discord else 0.0,
            args.drag,
        )
        for p in produced:
            print(f"Wrote {p} ({fmt_size(p)})")
        return 0

    if not args.job:
        parser.print_help()
        return 2

    return process_job(Path(args.job))


if __name__ == "__main__":
    sys.exit(main())
