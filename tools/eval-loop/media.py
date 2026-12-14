"""Prepare replay jobs for the repo's native renderer. Rendering is explicit."""

import argparse
import os
import sys
import tempfile
from pathlib import Path

from loop import HOME, read, sha
from report import read_probe, render, write


def jobs(report):
    for rev in report["reviews"]:
        for arm in rev["arms"]:
            for c in arm["cues"]:
                if not c.get("render_args"):
                    continue
                path = Path(arm["file"])
                if sha(path) != arm["sha256"]:
                    raise ValueError("Replay changed")
                if Path(c["asset"]).name != c["asset"]:
                    raise ValueError("Invalid asset path")
                yield {
                    "replay_path": str(path),
                    "start_loop": c["start_loop"],
                    "num_frames": (c["end_loop"] - c["start_loop"]) // 2 + 1,
                    "step": 2,
                    "fps": 11,
                    "focus_hint": [c["x"], c["y"]],
                    "video_format": "mp4",
                    "title": arm["label"] + " / " + c["kind"].replace("_", " "),
                    "out_video": c["asset"],
                    "out_png": Path(c["asset"]).with_suffix(".png").name,
                }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("folder", type=Path)
    ap.add_argument("--render", action="store_true")
    args = ap.parse_args()
    out = args.folder.resolve()
    doc = read(out / "report.json")
    todo = list(jobs(doc))
    write(out / "media-jobs.json", todo)
    if not args.render:
        return
    if not Path("/dev/dri").is_dir():
        raise SystemExit("No GPU device exposed. Cue list saved.")
    sys.path[:0] = [
        str(Path.home() / "repos/mothman-sc2-bot/tools/iteration-loop"),
        str(HOME.parent / "pylibs"),
    ]
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    from sc2_3d_renderer import render_replay_clip_sync

    for row in todo:
        video = out / row["out_video"]
        if video.exists() and read_probe(video):
            continue
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            mp4 = Path(tmp) / video.name
            png = mp4.with_suffix(".png")
            render_replay_clip_sync(**dict(row, out_video=str(mp4), out_png=str(png)))
            if not read_probe(mp4):
                raise ValueError("Empty render")
            if png.exists():
                png.replace(video.with_suffix(".png"))
            mp4.replace(video)
        render(doc, out)
    render(doc, out)


if __name__ == "__main__":
    main()
