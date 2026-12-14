"""Fetch tournament archives and render the current highlights."""

import argparse
import fcntl
import hashlib
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

HOME = Path(__file__).resolve().parent
BASE = "https://zenodo.org/records/14963356/files/"
PACKS = {
    "2024_01_IEM_Katowice.zip": "400c9aa59b4d960a1df28faa3dcf3b62",
    "2024_03_ESL_SC2_Masters_Spring_Finals.zip": "1c53fcf8e8b2a88ec86dcd401b69b489",
    "2024_05_EWC.zip": "40b6a8b8ffa25dc81c73815b5cc7ad5a",
}
# Google Drive file IDs linked from https://lotv.spawningtool.com/replaypacks/
# Unlike the Zenodo releases these do not publish file checksums.
RECENT = {
    "2025_DreamHack_Dallas.zip": "1am1m7Ny5pdVjnet-JbHc4MBybAtBckpE",
    "2025_EWC.zip": "1UhMpPlTQDB78j_afLoCTATkFDWjq7SoQ",
    "2025_FEL_Cracow.zip": "1Bu5OwUjiPvAXYZuVmkOrq7d_A2WxwNrr",
}


def checksum(path):
    with path.open("rb") as f:
        return hashlib.file_digest(
            f, lambda: hashlib.md5(usedforsecurity=False)
        ).hexdigest()


def validate(path, expected):
    if expected and checksum(path) != expected:
        raise ValueError(f"Checksum does not match Zenodo for {path.name}")
    with zipfile.ZipFile(path) as pack:
        if sum(i.file_size for i in pack.infolist()) > 4 * 1024**3:
            raise ValueError("Pack exceeds 4 GiB unpacked")
        if not any(n.lower().endswith(".sc2replay") for n in pack.namelist()):
            raise ValueError("No replay files found")
        if pack.testzip() is not None:
            raise ValueError("Archive failed CRC verification")


def download(folder, name, expected):
    folder.mkdir(parents=True, exist_ok=True)
    dest = folder / name
    if dest.exists():
        validate(dest, expected)
        return
    with tempfile.TemporaryDirectory(dir=folder) as work:
        path = Path(work) / "incoming"
        request = urllib.request.Request(
            f"https://drive.usercontent.google.com/download?id={RECENT[name]}&export=download"
            if name in RECENT
            else BASE + name + "?download=1",
            headers={"User-Agent": "Mothman replay review/1.0"},
        )
        with (
            urllib.request.urlopen(request, timeout=90) as response,
            path.open("wb") as output,
        ):
            while data := response.read(1024**2):
                if output.tell() + len(data) > 128 * 1024**2:
                    raise ValueError("Unexpected archive size")
                output.write(data)
        validate(path, expected)
        dest.hardlink_to(path)


def start_review():
    play = HOME / "runtime/play"
    play.mkdir(exist_ok=True, parents=True)
    with (play / "watch.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(
                "Replay review is running. New packs will be analyzed on the next sweep."
            )
            return
    subprocess.run(
        ["systemctl", "--user", "start", "mothman-replay-review.service"], check=True
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--download-only", action="store_true")
    parser.add_argument(
        "--recent",
        action="store_true",
        help="Fetch 2025 tournament packs from Google Drive",
    )
    opts = parser.parse_args()
    failures = 0
    for name, expected in (dict.fromkeys(RECENT) if opts.recent else PACKS).items():
        try:
            download(HOME / "inputs/pro-packs", name, expected)
            print(
                "Checked ZIP" if opts.recent else "Verified checksum", name, flush=True
            )
        except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
            print(name, error, file=sys.stderr)
            if opts.recent:
                print(
                    f"https://drive.google.com/file/d/{RECENT[name]}/view",
                    file=sys.stderr,
                )
            failures += 1
    if not opts.download_only:
        from games import document
        from run_clips import native

        start_review()
        items = document(HOME / "runtime/highlights/playlist.json").get("items", [])
        if items and Path("/dev/dri").exists():
            native(items)
            print("Rendered", len(items), "SC2 clips")
    return int(failures > 0)


if __name__ == "__main__":
    sys.exit(main())
