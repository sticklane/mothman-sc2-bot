"""Unit tests for the non-destructive Film Room pro-comparison sidecar publisher."""

from __future__ import annotations

import json
import sqlite3
import sys
import tempfile
import threading
import unittest
import urllib.request
from contextlib import closing
from http.server import ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import drill_gallery as gallery
import film_media
import publish_pro_film_clips as pub


def _make_case(
    run_dir: Path,
    case_id: str,
    *,
    race: str = "Terran",
    enemy: str = "Zerg",
    map_name: str = "AcropolisAIE.SC2Map",
    replay_bytes: bytes = b"fake-replay-payload",
    start_loop: int = 80,
    end_loop: int = 360,
    p1_policy: str = "",
    p2_policy: str = "",
    fronts: list[dict] | None = None,
) -> Path:
    case_dir = run_dir / case_id
    replays_dir = case_dir / "replays"
    replays_dir.mkdir(parents=True)
    replay = replays_dir / f"arena_self_{race}_vs_{enemy}_b0.SC2Replay"
    replay.write_bytes(replay_bytes)
    scen: dict = {
        "id": case_id,
        "description": f"Test drill {case_id}",
        "race": race,
        "enemy_race": enemy,
        "opponent_mode": "self",
        "p1_bot": f"Mothman-{race[0]}",
        "p2_bot": f"Mothman-{enemy[0]}",
        "start_loop": start_loop,
        "end_loop": end_loop,
        "winner": "Mothman-P1",
        "win_type": "ko",
        "category": "spellcasters",
        "arena_cx": 80.0,
        "arena_cy": 84.0,
        "p1_start_types": {"Marine": 6},
        "p2_start_types": {"Zergling": 10},
    }
    if p1_policy:
        scen["p1_combat_policy"] = p1_policy
    if p2_policy:
        scen["p2_combat_policy"] = p2_policy
    if fronts:
        scen["concurrent"] = {"fights": fronts}
        scen["fight_replay"] = str(replay)
        scen["fight_replay_sha256"] = gallery.digest(replay)
    report = {"map": map_name, "rev_id": "test-rev", "scenarios": [scen]}
    (case_dir / "arena.json").write_text(json.dumps(report), encoding="utf-8")
    return case_dir


class PublishProFilmClipsTests(unittest.TestCase):
    def test_parse_arm_spec(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp) / "arm_dir"
            d.mkdir()
            a1 = pub.parse_arm_spec(f"default={d}")
            self.assertEqual((a1.label, a1.run_dir, a1.p1_label, a1.p2_label), ("default", d.resolve(), None, None))
            a2 = pub.parse_arm_spec(f"hybrid-v2.2|Mothman (ProHybrid v2.2)|Mothman (pro-v2.1.2)={d}")
            self.assertEqual(a2.label, "hybrid-v2.2")
            self.assertEqual(a2.p1_label, "Mothman (ProHybrid v2.2)")
            self.assertEqual(a2.p2_label, "Mothman (pro-v2.1.2)")
            with self.assertRaises(ValueError):
                pub.parse_arm_spec("no-equals-sign")
            with self.assertRaises(ValueError):
                pub.parse_arm_spec(f"a|b={d}")
            with self.assertRaises(FileNotFoundError):
                pub.parse_arm_spec(f"missing={d / 'nope'}")

    def test_publish_non_destructive_sidecar_playlist_and_http_serving(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "drill-gallery"
            root.mkdir()

            # Existing gallery state that MUST stay 100% untouched.
            orig_index = {
                "clips": [
                    {
                        "key": "111111111111111111111111",
                        "name": "legacy-drill",
                        "description": "Legacy archived drill",
                        "collection": "Catalog",
                        "category": "kiting-concave",
                        "race": "Terran",
                        "enemy": "Protoss",
                        "result": "Win",
                        "reason": "ko",
                        "start": 80,
                        "end": 220,
                        "p1": {"Marine": 8},
                        "p2": {"Stalker": 4},
                        "center": [80.0, 80.0],
                        "fronts": [],
                        "replay": str(base / "none.SC2Replay"),
                        "sha": "0" * 64,
                        "report": str(base / "none.json"),
                        "map": "AcropolisAIE.SC2Map",
                        "recorded": 100,
                    }
                ],
                "missing": [],
            }
            (root / "index.json").write_text(json.dumps(orig_index), encoding="utf-8")
            (root / "live-duels").mkdir()
            orig_live = {"clips": []}
            (root / "live-duels/index.json").write_text(json.dumps(orig_live), encoding="utf-8")
            orig_playlist = [5232912, "111111111111111111111111"]
            (root / "playlist.json").write_text(json.dumps(orig_playlist), encoding="utf-8")
            with closing(sqlite3.connect(root / "comments.sqlite")) as db, db:
                db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")
                db.execute("INSERT INTO notes (body) VALUES ('existing note')")

            # Build two paired micro_duels arms (1 single-front + 1 3-front concurrent).
            arm_def = base / "runs/default"
            arm_pro = base / "runs/pro-v212"
            fronts = [
                {"site": [40.0, 40.0], "result": "win", "first": 100, "last": 260},
                {"site": [80.0, 80.0], "result": "loss", "first": 104, "last": 300},
                {"site": [120.0, 120.0], "result": "win", "first": 108, "last": 280},
            ]
            _make_case(arm_def, "film-note05", fronts=fronts, replay_bytes=b"def-note05", p1_policy="default", p2_policy="default")
            _make_case(arm_pro, "film-note05", fronts=fronts, replay_bytes=b"pro-note05", p1_policy="pro-imitation", p2_policy="pro-imitation")
            _make_case(arm_def, "film-note07", replay_bytes=b"def-note07", p1_policy="default", p2_policy="default")
            _make_case(arm_pro, "film-note07", replay_bytes=b"pro-note07", p1_policy="pro-imitation", p2_policy="pro-imitation")

            rendered_views: list[str] = []

            def fake_render(dest_root: Path, row: dict) -> None:
                rendered_views.append(row["key"])
                media = dest_root / "media"
                media.mkdir(parents=True, exist_ok=True)
                webp = media / f"{row['key']}.webp"
                jpg = media / f"{row['key']}.jpg"
                webp.write_bytes(b"RIFFwebp")
                jpg.write_bytes(b"jpeg")
                first = max(24, row["start"])
                last = row["end"] - 1
                meta = {
                    "first": first,
                    "last": last,
                    "step": 1,
                    "frames": last - first + 1,
                    "site": row.get("view"),
                    "bytes": webp.stat().st_size,
                }
                gallery.save(media / f"{row['key']}.json", meta)

            arms = [
                pub.parse_arm_spec(f"default|Mothman (default)|Mothman (default)={arm_def}"),
                pub.parse_arm_spec(f"pro-v2.1.2|Mothman (pro-v2.1.2)|Mothman (pro-v2.1.2)={arm_pro}"),
            ]
            summary = pub.publish_pro_comparison(
                root,
                arms,
                render=True,
                jobs=2,
                prepend_to_playlist=True,
                renderer=fake_render,
            )
            self.assertEqual(summary["published_count"], 4)
            self.assertEqual(summary["missing_renders"], [])
            # 2 single-front clips (1 view each) + 2 3-front clips (3 views each) = 8 views rendered.
            self.assertEqual(len(rendered_views), 8)

            # Verify side-by-side ordering in pro-comparison/index.json and playlist.json.
            sidecar = json.loads((root / "pro-comparison/index.json").read_text(encoding="utf-8"))
            clips = sidecar["clips"]
            self.assertEqual(
                [(c["name"], c["arm"]) for c in clips],
                [
                    ("film-note05", "default"),
                    ("film-note05", "pro-v2.1.2"),
                    ("film-note07", "default"),
                    ("film-note07", "pro-v2.1.2"),
                ],
            )
            self.assertEqual(clips[0]["controllers"], ["Mothman (default)", "Mothman (default)"])
            self.assertEqual(clips[1]["controllers"], ["Mothman (pro-v2.1.2)", "Mothman (pro-v2.1.2)"])
            self.assertTrue(all(c["checked"] and len(c["key"]) == 24 for c in clips))

            playlist = json.loads((root / "playlist.json").read_text(encoding="utf-8"))
            self.assertEqual(playlist[:4], [c["key"] for c in clips])
            self.assertEqual(playlist[4:], orig_playlist)

            # Re-running prepend_playlist is idempotent (no duplicates).
            pub.prepend_playlist(root, [c["key"] for c in clips])
            self.assertEqual(json.loads((root / "playlist.json").read_text(encoding="utf-8")), playlist)

            # Existing index.json, live-duels/index.json, and comments.sqlite remain untouched.
            self.assertEqual(json.loads((root / "index.json").read_text(encoding="utf-8")), orig_index)
            self.assertEqual(json.loads((root / "live-duels/index.json").read_text(encoding="utf-8")), orig_live)
            with closing(sqlite3.connect(root / "comments.sqlite")) as db:
                self.assertEqual(db.execute("SELECT body FROM notes").fetchall(), [("existing note",)])

            # film_media.library() merges pro-comparison + legacy cleanly with playlist order.
            merged_rows = film_media.library(root, orig_index)
            self.assertEqual(len(merged_rows), 5)
            self.assertEqual(list(merged_rows)[:4], [c["key"] for c in clips])
            self.assertIn("111111111111111111111111", merged_rows)

            # drill_gallery HTTP server serves pro-comparison/media/<key>.webp cleanly.
            server = ThreadingHTTPServer(("127.0.0.1", 0), gallery.handler(root))
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                key0 = clips[0]["key"]
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/media/{key0}.webp") as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(resp.read(), b"RIFFwebp")
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/index") as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
                    self.assertEqual(len(payload["clips"]), 5)
            finally:
                server.shutdown()
                server.server_close()

    def test_merge_preserves_existing_sidecar_and_filters_scenarios(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "gallery"
            root.mkdir()
            arm1 = base / "arm1"
            arm2 = base / "arm2"
            _make_case(arm1, "note-02", replay_bytes=b"a1-n2")
            _make_case(arm1, "note-07", replay_bytes=b"a1-n7")
            _make_case(arm2, "note-07", replay_bytes=b"a2-n7")

            pub.publish_pro_comparison(root, [pub.ArmSpec("v2.1.2", arm1)], scenario_filters=["note-02"])
            res = pub.publish_pro_comparison(
                root,
                [pub.ArmSpec("v2.2", arm2)],
                scenario_filters=["note-07"],
                merge=True,
            )
            self.assertEqual(res["published_count"], 1)
            self.assertEqual(res["total_sidecar_clips"], 2)
            clips = json.loads((root / "pro-comparison/index.json").read_text(encoding="utf-8"))["clips"]
            self.assertEqual({(c["name"], c["arm"]) for c in clips}, {("note-02", "v2.1.2"), ("note-07", "v2.2")})

    def test_replace_playlist_and_latest_only_local_gallery_filter_old_clips_and_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "gallery"
            root.mkdir()
            legacy_key = "111111111111111111111111"
            orig_index = {
                "clips": [
                    {
                        "key": legacy_key,
                        "name": "legacy-drill",
                        "description": "Legacy clip",
                        "collection": "Catalog",
                        "category": "kiting-concave",
                        "race": "Terran",
                        "enemy": "Protoss",
                        "result": "Win",
                        "reason": "ko",
                        "start": 80,
                        "end": 220,
                        "p1": {"Marine": 8},
                        "p2": {"Stalker": 4},
                        "center": [80.0, 80.0],
                        "fronts": [],
                        "replay": str(base / "none.SC2Replay"),
                        "sha": "0" * 64,
                        "report": str(base / "none.json"),
                        "map": "AcropolisAIE.SC2Map",
                        "recorded": 100,
                    }
                ],
                "missing": [],
            }
            (root / "index.json").write_text(json.dumps(orig_index), encoding="utf-8")
            (root / "playlist.json").write_text(json.dumps([legacy_key]), encoding="utf-8")

            arm_new = base / "runs/v33"
            _make_case(arm_new, "v33-clip", replay_bytes=b"v33-bytes", p1_policy="pro-hybrid", p2_policy="pro-hybrid")
            summary = pub.publish_pro_comparison(
                root,
                [pub.ArmSpec("v3.3", arm_new)],
                replace_active_playlist=True,
            )
            self.assertEqual(summary["playlist_length"], 1)
            self.assertIsNotNone(summary["archived_playlist"])
            self.assertTrue(Path(summary["archived_playlist"]).is_file())
            self.assertEqual(json.loads(Path(summary["archived_playlist"]).read_text()), [legacy_key])

            new_key = json.loads((root / "pro-comparison/index.json").read_text())["clips"][0]["key"]
            self.assertEqual(json.loads((root / "playlist.json").read_text()), [new_key])

            # Seed one note on legacy clip and one on new wave clip in comments.sqlite.
            with closing(gallery.connect(root)) as db, db:
                db.execute(
                    "INSERT INTO notes(clip,name,loop,body,created) VALUES(?,?,?,?,?)",
                    (legacy_key, "legacy-drill", 100, "old wave note", 1),
                )
                db.execute(
                    "INSERT INTO notes(clip,name,loop,body,created) VALUES(?,?,?,?,?)",
                    (new_key, "v33-clip", 100, "latest wave note", 2),
                )

            server = ThreadingHTTPServer(
                ("127.0.0.1", 0), gallery.handler(root, latest_only=True)
            )
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                idx = json.loads(
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/index").read()
                )
                self.assertEqual([c["key"] for c in idx["clips"]], [new_key])
                st = json.loads(
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/state").read()
                )
                self.assertEqual([n["body"] for n in st["notes"]], ["latest wave note"])
                cmts = json.loads(
                    urllib.request.urlopen(f"http://127.0.0.1:{port}/comments.json").read()
                )
                self.assertEqual([n["body"] for n in cmts], ["latest wave note"])
            finally:
                server.shutdown()
                server.server_close()

            # Audit trail in local comments.sqlite remains intact (both notes preserved).
            self.assertEqual(len(gallery.notes(root)), 2)


if __name__ == "__main__":
    unittest.main()
