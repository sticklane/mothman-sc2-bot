import json
from types import SimpleNamespace

import pytest
import static_contact_examples as contacts


def test_outcome_keeps_empty_and_filters_command_boundary():
    frames = {20: {1: None}, 24: {1: None}, 108: {}, 112: {}}
    commands = [
        (16, 16, 1, [1], [2, 3]),
        (20, 23, 2, [1], 9),
        (24, 23, 1, [1, 2], 9),
        (110, 16, 1, [1], [2, 3]),
    ]
    empty = contacts.future_outcome(frames, [], 20, {1})
    assert empty["accepted_orders"] == []
    assert empty["remaining_tags"] == []
    assert empty["complete_window"]
    outcome = contacts.future_outcome(frames, commands, 20, {1})
    assert outcome["accepted_orders"] == [
        {"loop": 24, "ability": 23, "tags": [1], "target": 9, "queued": False}
    ]


def test_prior_input_excludes_denied_and_same_tick_commands():
    commands = [
        [8, 23, 1, [1, 2], 100, False],
        [12, 16, 1, [2], [6, 7], True],
        [16, 16, 2, [1], [6, 7], False],
        [20, 16, 1, [1], [5, 6], False],
    ]
    assert contacts.prior_input(commands, 1, 20) == {
        "loop": 8,
        "ability": 23,
        "target": 100,
        "queued": False,
    }
    assert contacts.prior_input(commands, 2, 20)["queued"] is True
    assert contacts.prior_input(commands, 3, 20) is None


def test_ground_reach_respects_blocked_cells():
    grid = SimpleNamespace(
        bits_per_pixel=8,
        size=SimpleNamespace(x=3, y=2),
        data=bytes([1, 0, 1, 1, 0, 1]),
    )
    unit = SimpleNamespace(pos=SimpleNamespace(x=0.5, y=0.5), is_flying=False)
    assert contacts.ground_routes(grid, {1: unit}) == {(0, 0): 0, (0, 1): 1}
    assert contacts.ground_routes(None, {1: unit}) is None


def test_static_marker_then_tile_confirmation_then_casualty(tmp_path, monkeypatch):
    sc = pytest.importorskip("s2clientprotocol.sc2api_pb2")
    raw = pytest.importorskip("s2clientprotocol.raw_pb2")
    wire = tmp_path / "replay-1"
    wire.mkdir()
    data = sc.Response()
    data.data.units.add(unit_id=98, name="SpineCrawler")
    data.data.units.add(unit_id=105, name="Zergling")
    (wire / "data.pb").write_bytes(data.SerializeToString())
    arena = tmp_path / "arena.json"
    arena.write_text(json.dumps({"scenarios": [{"id": "test", "p1_command_log": []}]}))
    actor = raw.Unit(
        tag=1, unit_type=105, alliance=1, health=20, health_max=35, weapon_cooldown=9
    )
    actor.pos.x = 1
    actor.orders.add(ability_id=23, target_unit_tag=2)
    frames = {0: {1: actor}, 4: {1: actor}, 8: {1: actor}, 12: {}}

    def observation(_, tick):
        frame = sc.ResponseObservation()
        snapshot = frame.observation.raw_data
        snapshot.units.add(tag=2, unit_type=105, alliance=4, display_type=1)
        if tick >= 4:
            spine = snapshot.units.add(
                tag=3, unit_type=98, alliance=4, display_type=1, build_progress=1
            )
            spine.pos.x = 2
        grid = snapshot.map_state.visibility
        grid.bits_per_pixel = 8
        grid.size.x, grid.size.y = 3, 1
        grid.data = bytes([2, 2, 2 if tick >= 8 else 1])
        return frame

    monkeypatch.setattr(contacts, "load_capture", lambda *_: (wire, frames, None))
    monkeypatch.setattr(contacts, "observation", observation)
    rows = list(contacts.examples(arena, 4))
    assert [row["reasons"] for row in rows] == [
        ["mobile_only"],
        ["raw_visible"],
        ["tile_confirmed"],
        ["local_casualty"],
    ]
    assert rows[1]["inputs"]["defense"]["tile_visible"] is False
    assert rows[1]["inputs"]["defense"]["health"] is None
    assert rows[2]["inputs"]["defense"]["tile_visible"] is True
    assert rows[2]["inputs"]["remaining_attackers"][0]["orders"][0]["target_tag"] == 2
    assert rows[2]["inputs"]["remaining_attackers"][0]["weapon_cooldown"] == 9
    assert rows[2]["outcome"]["remaining_vitals"] == {}
    assert rows[3]["inputs"]["local_casualty_tags"] == [1]
    assert rows[3]["inputs"]["remaining_attackers"] == []
    assert all(row["outcome"]["accepted_orders"] == [] for row in rows)
