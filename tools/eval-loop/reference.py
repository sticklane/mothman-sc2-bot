import json
from pathlib import Path

from loop import HOME, read, sha


def build():
    eligible = {
        r["sha256"]
        for r in read(HOME / "archetypes.json")["observations"]
        if r["corpus"] == "human"
        and all(x["perspective"] == "human" for x in r["sides"])
    }
    rows = {}
    for line in (HOME / "inputs/legacy.jsonl").read_text().splitlines():
        r = json.loads(line)
        digest = sha(Path(r["replay_path"]))
        if digest in eligible:
            rows[digest, r["pid"]] = line
    assert rows and len(rows) == 2 * len({k[0] for k in rows})
    (HOME / "inputs/reference.jsonl").write_text("\n".join(rows.values()) + "\n")
    print(len(rows) // 2, "shared two-human replays")


if __name__ == "__main__":
    build()
