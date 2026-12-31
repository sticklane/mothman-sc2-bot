#!/usr/bin/env python3
"""Parallel contact-sheet renderer for Film Room animated WebP clips.

Uses ProcessPoolExecutor across CPU cores to bypass the Python GIL during
Pillow animated-WebP frame decoding, resizing, and PNG/JPEG encoding.
Zero SC2 dependency, strictly ASCII output, atomic writes.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

FPS = 22.4


@dataclass(frozen=True)
class SheetTask:
    webp_path: Path
    out_path: Path
    title: str
    subtitle: str
    n_frames: int = 6
    cols: int = 3
    tile_w: int = 440
    tile_h: int = 330
    start_loop: int | None = None
    step: int = 1


def _safe_stem(name: str) -> str:
    return re.sub(r"[^a-zA-Z0-9._-]+", "_", name).strip("_") or "clip"


def _load_font(size: int) -> ImageFont.ImageFont:
    for candidate in (
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    ):
        if os.path.isfile(candidate):
            try:
                return ImageFont.truetype(candidate, size)
            except OSError:
                pass
    return ImageFont.load_default()


def _sample_indices(total_frames: int, n_frames: int) -> list[int]:
    if total_frames <= 0:
        return []
    count = max(1, min(n_frames, total_frames))
    if count == 1:
        return [0]
    return [round(i * (total_frames - 1) / (count - 1)) for i in range(count)]


def _fmt_loop_time(loop: int) -> str:
    sec = max(0.0, loop / FPS)
    mins = int(sec // 60)
    rem = sec - mins * 60
    return f"{mins:02d}:{rem:04.1f}"


def render_webp_contact_sheet(task: SheetTask) -> dict[str, Any]:
    """Decode evenly spaced frames from one animated WebP and write a labeled grid sheet."""
    try:
        if not task.webp_path.is_file():
            return {
                "webp": str(task.webp_path),
                "out": str(task.out_path),
                "status": "failed",
                "error": "missing webp file",
            }
        frames: list[tuple[int, Image.Image]] = []
        with Image.open(task.webp_path) as im:
            total = max(1, int(getattr(im, "n_frames", 1)))
            indices = _sample_indices(total, task.n_frames)
            for idx in indices:
                im.seek(idx)
                frames.append((idx, im.convert("RGB")))
        if not frames:
            return {
                "webp": str(task.webp_path),
                "out": str(task.out_path),
                "status": "failed",
                "error": "no frames decoded",
            }

        cols = max(1, task.cols)
        rows = max(1, math.ceil(len(frames) / cols))
        pad = 10
        header_h = 54
        canvas_w = pad + cols * (task.tile_w + pad)
        canvas_h = header_h + pad + rows * (task.tile_h + pad)

        canvas = Image.new("RGB", (canvas_w, canvas_h), (18, 22, 28))
        draw = ImageDraw.Draw(canvas)
        f_title = _load_font(16)
        f_sub = _load_font(12)
        f_badge = _load_font(12)

        draw.rectangle([(0, 0), (canvas_w, header_h)], fill=(28, 35, 46))
        draw.text((pad, 8), task.title[:120], fill=(242, 246, 252), font=f_title)
        draw.text((pad, 31), task.subtitle[:150], fill=(176, 194, 214), font=f_sub)

        for pos, (fidx, frame) in enumerate(frames):
            r = pos // cols
            c = pos % cols
            x0 = pad + c * (task.tile_w + pad)
            y0 = header_h + pad + r * (task.tile_h + pad)
            resized = frame.resize((task.tile_w, task.tile_h), Image.Resampling.LANCZOS)
            canvas.paste(resized, (x0, y0))
            draw.rectangle(
                [(x0, y0), (x0 + task.tile_w, y0 + task.tile_h)],
                outline=(65, 78, 96),
                width=2,
            )
            if task.start_loop is not None:
                loop_now = task.start_loop + fidx * max(1, task.step)
                lbl = f"#{pos + 1} {_fmt_loop_time(loop_now)} (L{loop_now})"
            else:
                lbl = f"#{pos + 1} frame {fidx + 1}/{total}"
            pill_w = min(task.tile_w - 8, 14 + 7 * len(lbl))
            px0 = x0 + task.tile_w - pill_w - 4
            py0 = y0 + task.tile_h - 24
            draw.rectangle(
                [(px0, py0), (x0 + task.tile_w - 4, y0 + task.tile_h - 4)],
                fill=(14, 18, 24),
                outline=(95, 115, 140),
                width=1,
            )
            draw.text((px0 + 6, py0 + 3), lbl, fill=(235, 240, 248), font=f_badge)

        task.out_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = task.out_path.with_name(f".{task.out_path.name}.tmp.{os.getpid()}")
        ext = task.out_path.suffix.lower()
        fmt = "JPEG" if ext in (".jpg", ".jpeg") else "PNG"
        save_kwargs: dict[str, Any] = {"quality": 88} if fmt == "JPEG" else {"optimize": False}
        canvas.save(tmp, format=fmt, **save_kwargs)
        tmp.replace(task.out_path)
        return {
            "webp": str(task.webp_path),
            "out": str(task.out_path),
            "frames": len(frames),
            "total_frames": total,
            "status": "ok",
        }
    except Exception as exc:  # noqa: BLE001 - worker reports per-clip failure
        return {
            "webp": str(task.webp_path),
            "out": str(task.out_path),
            "status": "failed",
            "error": str(exc),
        }


def collect_tasks_from_sidecar(
    sidecar_root: Path,
    out_dir: Path,
    *,
    n_frames: int = 6,
    ext: str = ".png",
) -> list[SheetTask]:
    """Collect contact-sheet tasks for all primary and multi-front views in pro-comparison/index.json."""
    index_path = sidecar_root / "index.json"
    doc = json.loads(index_path.read_text(encoding="utf-8"))
    media_dir = sidecar_root / "media"
    tasks: list[SheetTask] = []
    for clip in doc.get("clips", []):
        key = str(clip["key"])
        name = str(clip.get("name") or key)
        arm = str(clip.get("arm") or "")
        controllers = " vs ".join(str(c) for c in (clip.get("controllers") or ()))
        base_stem = _safe_stem(f"{arm}_{name}" if arm else name)
        candidates = [(key, base_stem, "Primary")]
        for idx in range(1, len(clip.get("fronts") or ()) + 1):
            vkey = f"{key}-{idx}"
            if (media_dir / f"{vkey}.webp").is_file():
                candidates.append((vkey, f"{base_stem}_front{idx}", f"Front {idx}"))
        for vkey, stem, view_lbl in candidates:
            webp = media_dir / f"{vkey}.webp"
            meta_path = media_dir / f"{vkey}.json"
            start_loop = clip.get("start")
            step = 1
            if meta_path.is_file():
                try:
                    meta = json.loads(meta_path.read_text(encoding="utf-8"))
                    start_loop = meta.get("first", start_loop)
                    step = int(meta.get("step", 1))
                except (OSError, ValueError, TypeError):
                    pass
            title = f"[{arm}] {name} ({view_lbl})" if arm else f"{name} ({view_lbl})"
            subtitle = controllers or str(clip.get("description") or "")
            tasks.append(
                SheetTask(
                    webp_path=webp,
                    out_path=out_dir / f"{stem}{ext}",
                    title=title,
                    subtitle=subtitle,
                    n_frames=n_frames,
                    start_loop=int(start_loop) if isinstance(start_loop, int) else None,
                    step=step,
                )
            )
    return tasks


def collect_tasks_from_dir(
    media_dir: Path,
    out_dir: Path,
    *,
    n_frames: int = 6,
    ext: str = ".png",
) -> list[SheetTask]:
    """Collect contact-sheet tasks for every .webp file in media_dir."""
    tasks: list[SheetTask] = []
    for webp in sorted(media_dir.glob("*.webp")):
        stem = _safe_stem(webp.stem)
        meta_path = webp.with_suffix(".json")
        start_loop = None
        step = 1
        if meta_path.is_file():
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                if isinstance(meta.get("first"), int):
                    start_loop = meta["first"]
                step = int(meta.get("step", 1))
            except (OSError, ValueError, TypeError):
                pass
        tasks.append(
            SheetTask(
                webp_path=webp,
                out_path=out_dir / f"{stem}{ext}",
                title=webp.stem,
                subtitle=str(media_dir.name),
                n_frames=n_frames,
                start_loop=start_loop,
                step=step,
            )
        )
    return tasks


def render_sheets_parallel(
    tasks: list[SheetTask],
    *,
    jobs: int = 4,
) -> list[dict[str, Any]]:
    """Render all SheetTasks in parallel across processes, preserving input order."""
    if not tasks:
        return []
    workers = max(1, min(jobs, len(tasks)))
    if workers == 1:
        return [render_webp_contact_sheet(t) for t in tasks]
    with ProcessPoolExecutor(max_workers=workers) as pool:
        return list(pool.map(render_webp_contact_sheet, tasks))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument(
        "--sidecar-root",
        type=Path,
        help="Path to pro-comparison directory containing index.json and media/",
    )
    src.add_argument(
        "--media-dir",
        type=Path,
        help="Directory containing animated .webp files",
    )
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--n-frames", type=int, default=6)
    parser.add_argument("--ext", choices=(".png", ".jpg"), default=".png")
    parser.add_argument(
        "--jobs",
        type=int,
        default=min(8, os.cpu_count() or 4),
        help="Parallel worker processes (default: min(8, cpu_count))",
    )
    args = parser.parse_args(argv)
    if args.sidecar_root is not None:
        tasks = collect_tasks_from_sidecar(
            args.sidecar_root.resolve(),
            args.out_dir.resolve(),
            n_frames=args.n_frames,
            ext=args.ext,
        )
    else:
        tasks = collect_tasks_from_dir(
            args.media_dir.resolve(),
            args.out_dir.resolve(),
            n_frames=args.n_frames,
            ext=args.ext,
        )
    results = render_sheets_parallel(tasks, jobs=args.jobs)
    failed = [r for r in results if r["status"] != "ok"]
    print(
        json.dumps(
            {
                "total": len(results),
                "ok": len(results) - len(failed),
                "failed": len(failed),
                "errors": failed[:10],
            },
            indent=2,
        )
    )
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
