import json

import film_followup as followup
from drill_gallery import digest

SCENARIO = "blink-drill"


def report(root, job, arm, *, hashed=True, game_end=280):
    folder = root.parent / "runs" / job / arm
    replays = folder / "replays"
    replays.mkdir(parents=True)
    replay = replays / "arena_dummy_Protoss_vs_Zerg_b0.SC2Replay"
    replay.write_bytes(arm.encode())
    row = {
        "id": SCENARIO,
        "race": "Protoss",
        "enemy_race": "Zerg",
        "winner": "Mothman",
        "start_loop": 80,
        "end_loop": game_end,
        "arena_cx": 80,
        "arena_cy": 88,
    }
    if hashed:
        row.update(fight_replay=replay.name, fight_replay_sha256=digest(replay))
    path = folder / "arena.json"
    path.write_text(json.dumps({"map": "Test.SC2Map", "scenarios": [row]}))
    path.with_name("manifest.json").write_text(
        json.dumps({"report_sha256": digest(path)})
    )
    return path, replay


def note(job):
    return {"report": {"job": job}, "scenario": SCENARIO}


def render(root, row):
    base = root / "media" / row["key"]
    base.with_suffix(".webp").write_bytes(b"video")
    base.with_suffix(".jpg").write_bytes(b"poster")
    base.with_suffix(".json").write_text(
        json.dumps(
            {
                "first": row["start"],
                "last": row["end"] - 1,
                "frames": row["end"] - row["start"],
                "step": 1,
                "bytes": 5,
            }
        )
    )


def test_renders_named_pair_atomically_once(tmp_path, monkeypatch):
    root = tmp_path / "drill-gallery"
    root.mkdir()
    for arm in followup.ARMS:
        report(root, "job-1", arm)
    monkeypatch.setattr(followup, "pending", lambda _: [note("job-1")] * 2)
    monkeypatch.setattr(followup, "render_one", render)
    assert followup.follow_up(root) == 1
    path = root / "followup/index.json"
    original = path.read_bytes()
    rows = json.loads(original)["clips"]
    assert [row["arm"] for row in rows] == ["baseline", "candidate"]
    assert all(row["job"] == "job-1" and row["name"] == SCENARIO for row in rows)
    assert len({row["key"] for row in rows}) == 2
    assert followup.follow_up(root) == 0
    assert path.read_bytes() == original


def test_rejects_changed_explicit_replay_and_missing_pair(tmp_path, monkeypatch):
    root = tmp_path / "drill-gallery"
    root.mkdir()
    _, replay = report(root, "job-1", "baseline")
    report(root, "job-1", "candidate")
    report(root, "job-2", "baseline")
    replay.write_bytes(b"changed")
    # A known matching clock cannot replace a replay carrying a stale digest.
    monkeypatch.setattr(
        followup,
        "replay_index",
        lambda _: {("Protoss", "Zerg", 280): [replay]},
    )
    monkeypatch.setattr(followup, "pending", lambda _: [note("job-1"), note("job-2")])
    assert followup.follow_up(root) == 0
    assert not (root / "followup/index.json").exists()


def test_missing_render_leaves_no_index_or_media(tmp_path, monkeypatch):
    root = tmp_path / "drill-gallery"
    root.mkdir()
    for arm in followup.ARMS:
        report(root, "job-1", arm)
    monkeypatch.setattr(followup, "pending", lambda _: [note("job-1")])
    monkeypatch.setattr(
        followup,
        "render_one",
        lambda root, row: render(root, row) if row["arm"] == "baseline" else None,
    )
    assert followup.follow_up(root) == 0
    assert not (root / "followup/index.json").exists()
    assert not list((root / "followup/media").iterdir())


def test_pair_caps_and_duration_cap(tmp_path, monkeypatch):
    root = tmp_path / "drill-gallery"
    root.mkdir()
    for job in ("one", "two", "three"):
        for arm in followup.ARMS:
            report(root, job, arm, game_end=1920)
    monkeypatch.setattr(
        followup, "pending", lambda _: [note(j) for j in ("one", "two", "three")]
    )
    monkeypatch.setattr(followup, "render_one", render)
    monkeypatch.setattr(followup, "PAIRS_PER_PASS", 1)
    monkeypatch.setattr(followup, "MAX_PAIRS", 2)
    assert followup.follow_up(root) == 1
    assert followup.follow_up(root) == 1
    assert followup.follow_up(root) == 0
    rows = json.loads((root / "followup/index.json").read_bytes())["clips"]
    assert {row["job"] for row in rows} == {"one", "two"}
    assert all(row["end"] - row["start"] == followup.MAX_LOOPS for row in rows)


def test_accepts_unique_clock_and_checks_report_hash(tmp_path, monkeypatch):
    path, replay = report(tmp_path / "drill-gallery", "job-1", "baseline", hashed=False)
    monkeypatch.setattr(
        followup, "replay_index", lambda _: {("Protoss", "Zerg", 280): [replay]}
    )
    row = followup.exact_clip(path, "job-1", "baseline", SCENARIO)
    assert row["replay"] == str(replay)
    path.write_text(path.read_text() + " ")
    assert followup.exact_clip(path, "job-1", "baseline", SCENARIO) is None
    assert not followup.requested_pairs([note("../outside")])
