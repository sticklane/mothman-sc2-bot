"""Check both native participants against one replay before comparing games."""

import argparse
import json
from pathlib import Path

from assault_study import replay, score
from clips import _streams
from native_match_review import review as completed_review


def lobby_seed(path):
    with _streams(Path(path)) as (archive, _, protocol):
        data = protocol.decode_replay_initdata(archive.read_file("replay.initData"))
        return data["m_syncLobbyState"]["m_lobbyState"]["m_randomSeed"]


def economy(guest, game):
    """Check a gas opening and second base against events from this player."""
    hall, gas, advanced = {
        "Terran": ("CommandCenter", "Refinery", "Reaper"),
        "Protoss": ("Nexus", "Assimilator", "Stalker"),
        "Zerg": ("Hatchery", "Extractor", "Roach"),
    }[guest["race"]]
    side = guest["player_id"]
    stats = guest["stats"]
    if guest.get("gas") is not True or guest.get("expand") is not True:
        raise ValueError("expected gas and expansion enabled for the guest")

    def completed(kind):
        return min(
            (
                row[5]
                for row in game["buildings"]
                if row[1] == side
                and row[2] == kind
                and row[0] > 0
                and row[5] is not None
            ),
            default=None,
        )

    expansion = completed(hall)
    extractor = completed(gas)
    first = min(
        (row[0] for row in game["born"] if row[1] == side and row[2] == advanced),
        default=None,
    )
    for event, key in ((expansion, "expansion_complete"), (first, "first_advanced")):
        observed = stats.get(key)
        if (
            event is None
            or type(observed) is not int
            or not 0 <= observed - event < 4
            or observed > guest["end_tick"]
        ):
            raise ValueError(f"missing or mismatched guest {key}")
    income = stats.get("first_gas_income")
    if extractor is None or type(income) is not int or not extractor <= income < first:
        raise ValueError(
            "guest gas income must follow a completed gas building and precede the combat unit"
        )
    return {
        "expansion": hall,
        "completed": expansion,
        "gas_building": gas,
        "gas_completed": extractor,
        "income_observed": income,
        "unit": advanced,
        "born": first,
    }


def review(duel, *, require_economy=False):
    host, guest = duel["host"], duel["guest"]
    if (
        host["mode"] != "host"
        or guest["mode"] != "join"
        or {host["player_id"], guest["player_id"]} != {1, 2}
        or host["end_tick"] != guest["end_tick"]
        or host["binary_sha256"] != duel["binary_sha256"]
        or any(
            host[k] != guest[k] or host[k] != duel[k]
            for k in ("replay_sha256", "replay_path", "seed", "map_sha256")
        )
    ):
        raise ValueError("inconsistent duel metadata")
    if host["result"] == guest["result"] == "Limit":
        if any(a["end_tick"] != a["loop_limit"] for a in (host, guest)):
            raise ValueError("partial duel before limit")
    else:
        completed_review(host)
        completed_review(guest)
    game = replay(host)
    result = {
        "requested_seed": duel["seed"],
        "lobby_seed": lobby_seed(duel["replay_path"]),
        "patch": game["patch"],
        "through": game["end"],
        "replay_sha256": duel["replay_sha256"],
    }
    for name, actor, other in (("host", host, guest), ("guest", guest, host)):
        if (
            actor["opponent"] != other["race"]
            or actor["opponent_binary_sha256"] != other["binary_sha256"]
        ):
            raise ValueError("duel participant mismatch")
        stats = actor["stats"]
        side = actor["player_id"]
        result[name] = {
            "race": actor["race"],
            "start": game["bases"][str(side)],
            "result": actor["result"],
            "first_contact": stats["first_contact"],
            "army_orders": stats["army_orders"],
            "charged_events": stats["charged_events"],
            "rejected": stats["rejected"],
            "delayed_errors": stats["delayed_errors"],
            "cohesion": actor["cohesion"],
            "losses": score(game["kills"], side),
        }
    if require_economy:
        result["guest"]["economy"] = economy(guest, game)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--require-economy", action="store_true")
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                [
                    review(
                        json.loads(p.read_text()), require_economy=args.require_economy
                    )
                    for p in args.reports
                ],
                indent=2,
            )
        )
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))
