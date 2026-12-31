"""Pause arena writers on low free space or Btrfs metadata/unallocated pressure."""

import argparse
import errno
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ARENA = Path.home() / "sc2-local-arena"
GIB = 1024**3
PAUSE_GIB = 96
RESUME_GIB = 128
PAUSE_UNALLOC_GIB = 10
RESUME_UNALLOC_GIB = 16
PAUSE_META_GIB = 2
RESUME_META_GIB = 4
WRITERS = (
    "mothman-archive-vision.service",
    "mothman-air-contacts.service",
    "mothman-archive-pairs.service",
    "mothman-archive-review.service",
    "mothman-parallel-orders.service",
    "mothman-local-eval.service",
    "mothman-replay-review.service",
)


def stage_asset(source, destination):
    """Give every package its own inode, sharing unchanged extents where possible."""
    if not hasattr(fcntl, "FICLONE"):
        return shutil.copy2(source, destination)
    with open(source, "rb") as src, open(destination, "xb") as out:
        try:
            fcntl.ioctl(out, fcntl.FICLONE, src.fileno())
        except OSError as error:
            if error.errno not in (
                errno.EXDEV,
                errno.EOPNOTSUPP,
                errno.ENOTTY,
                errno.EINVAL,
            ):
                raise
            shutil.copyfileobj(src, out)
    shutil.copystat(source, destination)
    return destination


def systemctl(*args):
    return subprocess.check_output(
        ["systemctl", "--user", *args], text=True, timeout=10
    )


def save(path, state):
    pending = path.with_suffix(".tmp")
    pending.write_text(json.dumps(state) + "\n")
    pending.replace(path)


def reconcile(path, state):
    owned = state["owned"]
    failed = False
    for unit in WRITERS:
        if not state["paused"] and unit not in owned:
            continue
        try:
            output = systemctl(
                "show", "-p", "ActiveState,FreezerState,InvocationID", unit
            )
            props = dict(line.split("=", 1) for line in output.splitlines())
            run = props.get("InvocationID")
            active = run and props["ActiveState"] == "active"
            freezer = props.get("FreezerState")
            if unit in owned and (
                not active or owned[unit] != run or freezer == "running"
            ):
                del owned[unit]
                save(path, state)
            if state["paused"] and active and freezer == "running":
                systemctl("freeze", unit)
                owned[unit] = run
                save(path, state)
                print("Froze", unit, run)
            elif not state["paused"] and unit in owned and freezer == "frozen":
                systemctl("thaw", unit)
                del owned[unit]
                save(path, state)
                print("Thawed", unit, run)
        except subprocess.SubprocessError as error:
            print(unit, error, file=sys.stderr)
            failed = True
    return int(failed)


def _unescape_mount(raw):
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), raw)


def btrfs_headroom(
    path,
    mountinfo=Path("/proc/self/mountinfo"),
    sysfs=Path("/sys/fs/btrfs"),
):
    """Return (unallocated_bytes, usable_metadata_free_bytes) for a Btrfs mount, else None."""
    try:
        target = Path(path).resolve()
        best = None
        for line in Path(mountinfo).read_text().splitlines():
            left, sep, right = line.partition(" - ")
            if not sep:
                continue
            lfields = left.split()
            rfields = right.split()
            if len(lfields) < 5 or len(rfields) < 2:
                continue
            mount_point = Path(_unescape_mount(lfields[4]))
            if target == mount_point or mount_point in target.parents:
                depth = len(mount_point.parts)
                if best is None or depth > best[0]:
                    best = (depth, rfields[0], _unescape_mount(rfields[1]))
        if not best or best[1] != "btrfs":
            return None
        dev_name = Path(best[2]).resolve().name
        uuid_dir = None
        for candidate in Path(sysfs).iterdir():
            if (candidate / "devices" / dev_name).exists():
                uuid_dir = candidate
                break
        if uuid_dir is None:
            return None
        dev_total = sum(
            int((dev / "size").read_text()) * 512
            for dev in (uuid_dir / "devices").iterdir()
        )
        alloc = uuid_dir / "allocation"
        disk_alloc = sum(
            int((alloc / space / "disk_total").read_text())
            for space in ("data", "metadata", "system")
        )
        unallocated = max(0, dev_total - disk_alloc)
        meta_total = int((alloc / "metadata" / "total_bytes").read_text())
        meta_used = int((alloc / "metadata" / "bytes_used").read_text())
        global_rsv = int((alloc / "global_rsv_size").read_text())
        meta_free = max(0, meta_total - meta_used - global_rsv)
        return unallocated, meta_free
    except (OSError, ValueError):
        return None


def should_pause(free, paused, btrfs=None):
    data_low = free < (RESUME_GIB if paused else PAUSE_GIB) * GIB
    meta_low = False
    if btrfs is not None:
        unalloc, meta_free = btrfs
        unalloc_floor = (RESUME_UNALLOC_GIB if paused else PAUSE_UNALLOC_GIB) * GIB
        meta_floor = (RESUME_META_GIB if paused else PAUSE_META_GIB) * GIB
        meta_low = unalloc < unalloc_floor and meta_free < meta_floor
    return data_low or meta_low


def check(root, condition=False):
    # The user runtime directory stays writable if the arena volume fills.
    root.mkdir(mode=0o700, exist_ok=True)
    path = root / "state.json"
    with (root / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = (
            json.loads(path.read_text())
            if path.exists()
            else {"paused": False, "owned": {}}
        )
        free = shutil.disk_usage(ARENA).free
        btrfs = btrfs_headroom(ARENA)
        paused = should_pause(free, state["paused"], btrfs)
        if paused != state["paused"]:
            state["paused"] = paused
            save(path, state)
            detail = f"Arena has {free / GIB:.2f} GiB free"
            if btrfs is not None:
                detail += (
                    f", btrfs unallocated {btrfs[0] / GIB:.2f} GiB"
                    f", usable metadata {btrfs[1] / GIB:.2f} GiB"
                )
            print(f"{detail}, paused={paused}")
        if condition:
            return int(paused)
        return reconcile(path, state)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--condition", action="store_true", help="Skip a scheduled job under pressure"
    )
    args = parser.parse_args()
    runtime = Path(os.environ["XDG_RUNTIME_DIR"]) / "mothman-storage-guard"
    sys.exit(check(runtime, args.condition))
