import asyncio
import base64
import hashlib
import json
from pathlib import Path

import duel_replay
import pytest
from s2clientprotocol import sc2api_pb2 as sc2


def encoded(payload):
    return base64.b64encode(payload).decode("ascii")


@pytest.fixture
def capture(tmp_path):
    frames = tmp_path / "frames"
    frames.mkdir()
    rows = []

    def add(kind, tick, name=None):
        request = sc2.Request()
        response = sc2.Response()
        getattr(request, kind).SetInParent()
        getattr(response, kind).SetInParent()
        if kind == "observation":
            response.observation.observation.game_loop = tick
            response.observation.observation.player_common.player_id = 1
        payload = response.SerializeToString()
        if name:
            (frames / name).write_bytes(payload)
        rows.append(
            {
                "tick": tick,
                "request": encoded(request.SerializeToString()),
                "file": name,
                "response": None if name else encoded(payload),
                "sha256": hashlib.sha256(payload).hexdigest(),
            }
        )

    add("game_info", None, "info.pb")
    add("data", None, "data.pb")
    add("observation", 0, "0.pb")
    add("step", 0)
    add("observation", 4, "4.pb")
    return frames, rows


class Socket:
    def __init__(self, requests):
        self.requests = iter(requests)
        self.sent = []

    async def recv(self):
        return next(self.requests)

    async def send(self, data):
        self.sent.append(data)


def test_replays_expected_bytes(capture):
    frames, rows = capture
    duel_replay.validate(frames, rows, [0, 4])
    socket = Socket(base64.b64decode(row["request"]) for row in rows)
    result = asyncio.run(duel_replay.compare(socket, frames, rows))
    assert result == {"identical": len(rows), "first_difference": None}
    assert socket.sent == [duel_replay.reply(frames, row) for row in rows]


def test_stops_at_different_bytes_even_when_decoded_requests_match(capture):
    frames, rows = capture
    requests = [base64.b64decode(row["request"]) for row in rows[:4]]
    # Repeated empty protobuf fields merge to the same value.
    requests[3] += requests[3]
    socket = Socket(requests)
    result = asyncio.run(duel_replay.compare(socket, frames, rows))
    assert result == {
        "identical": 3,
        "first_difference": {
            "tick": 0,
            "recorded": {"step": {}},
            "alternate": {"step": {}},
        },
    }
    assert len(socket.sent) == 3


@pytest.mark.parametrize(
    ("field", "value", "message"),
    [
        ("request", "!!!", "invalid base64"),
        ("request", "AA==", "invalid exchange 3"),
        ("response", None, "expected a base64 string"),
        ("sha256", "0" * 64, "response differs from the capture"),
        ("tick", True, "exchange tick differs"),
        ("tick", 4, "exchange tick differs"),
    ],
)
def test_rejects_malformed_exchange(capture, field, value, message):
    frames, rows = capture
    rows[3][field] = value
    with pytest.raises(ValueError, match=message):
        duel_replay.validate(frames, rows, [0, 4])


def test_rejects_reversed_observations(capture):
    frames, rows = capture
    rows[2], rows[4] = rows[4], rows[2]
    rows[3]["tick"] = 4
    with pytest.raises(ValueError, match="invalid player-one observation or order"):
        duel_replay.validate(frames, rows, [0, 4])


def test_rejects_missing_observation(capture):
    frames, rows = capture
    with pytest.raises(ValueError, match="missing observations"):
        duel_replay.validate(frames, rows[:-1], [0, 4])


@pytest.mark.parametrize("name", ["../info.pb", "/tmp/info.pb", "info.pb"])
def test_rejects_traversal_and_symlink(capture, name):
    frames, rows = capture
    outside = frames.parent / "info.pb"
    (frames / "info.pb").rename(outside)
    (frames / "info.pb").symlink_to(outside)
    rows[0]["file"] = name
    with pytest.raises(ValueError, match="invalid response file"):
        duel_replay.validate(frames, rows, [0, 4])


def test_corrupt_frame_rejected_before_any_package_runs(capture, monkeypatch):
    frames, rows = capture
    setup_case(frames, rows, monkeypatch)
    (frames / "4.pb").write_bytes(b"changed")

    async def run(*_args):
        pytest.fail("invalid capture reached the player")

    monkeypatch.setattr(duel_replay, "run", run)
    with pytest.raises(ValueError, match="response differs from the capture"):
        asyncio.run(duel_replay.replay(frames.parent, [Path("control")]))


def setup_case(frames, rows, monkeypatch):
    (frames / "exchanges.json").write_text(json.dumps(rows))

    def capture_games(folder):
        assert folder == frames.parent
        yield (
            None,
            {"p2_bot": "opponent"},
            {"name": "case", "sha": "sha", "start": 0, "wire_ticks": [0, 4]},
            frames,
        )

    monkeypatch.setattr(duel_replay, "capture_games", capture_games)


@pytest.mark.parametrize("identical", [0, 5])
def test_control_gates_alternate_replay(capture, monkeypatch, identical):
    frames, rows = capture
    setup_case(frames, rows, monkeypatch)
    control, alternate = Path("control"), Path("alternate")
    calls = []

    async def run(package, *_args):
        calls.append(package)
        difference = {"tick": None} if identical == 0 else None
        return {"identical": identical, "first_difference": difference}

    monkeypatch.setattr(duel_replay, "run", run)
    if identical == 0:
        with pytest.raises(ValueError, match="control did not reproduce"):
            asyncio.run(duel_replay.replay(frames.parent, [control, alternate]))
        assert calls == [control]
    else:
        result = asyncio.run(duel_replay.replay(frames.parent, [control, alternate]))
        assert [report["package"] for report in result["runs"]] == [
            "control",
            "alternate",
        ]
        assert calls == [control, alternate]


def test_batch_includes_unchanged_controls_and_rejects_missing_pressure(
    tmp_path, monkeypatch
):
    a, b = Path("a"), Path("b")
    monkeypatch.setattr(duel_replay, "load_roster", lambda _: {"Z": {"name": "Z"}})
    monkeypatch.setattr(duel_replay, "entrypoint", lambda root, p: root / p["name"])

    async def recorded(path, packages):
        assert packages == [a / "Z", b / "Z"]
        diff = {"tick": 380} if path.name == "changed" else None
        return {"case": path.name, "runs": [{}, {"first_difference": diff}]}

    monkeypatch.setattr(duel_replay, "replay", recorded)
    for name in ("same", "changed"):
        folder = tmp_path / name
        folder.mkdir()
        row = {"id": name, "two_base_valid": True, "p1_bot": "Z"}
        (folder / "arena.json").write_text(json.dumps({"scenarios": [row]}))
    report = asyncio.run(duel_replay.batch(tmp_path, [a, b]))
    assert report["changed"] == ["changed"]
    assert len(report["cases"]) == 2
    row["two_base_valid"] = False
    (folder / "arena.json").write_text(json.dumps({"scenarios": [row]}))
    with pytest.raises(ValueError, match="invalid two-base"):
        asyncio.run(duel_replay.batch(tmp_path, [a, b]))
