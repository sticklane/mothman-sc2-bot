"""Expand SC2's repeated command targets in order, one stream per replay."""

from collections.abc import Iterable, Iterator
from typing import Any

COMMAND = "NNet.Game.SCmdEvent"
TARGETS = {
    "NNet.Game.SCmdUpdateTargetPointEvent": "TargetPoint",
    "NNet.Game.SCmdUpdateTargetUnitEvent": "TargetUnit",
}
RESET = "NNet.Game.SCommandManagerResetEvent"


def expand_commands(events: Iterable[dict[str, Any]]) -> Iterator[dict[str, Any]]:
    """Keep the current selection and timing, inheriting only the user's ability.

    A repeated target is an order, not evidence that a spell actually fired.
    Unknown updates stay unclassified. Emit exactly one record per input so
    consumers that already count target updates do not inflate APM.
    """
    last = {}
    for event in events:
        kind = event.get("_event")
        if kind == COMMAND or kind == RESET or kind in TARGETS:
            uid = (event.get("_userid") or {}).get("m_userId")
            if uid is not None:
                if kind == RESET:
                    last.pop(uid, None)
                elif kind == COMMAND:
                    # A Smart order has no explicit ability and replaces the old one.
                    data = event.get("m_data") or {}
                    if "TargetPoint" in data or "TargetUnit" in data:
                        last[uid] = event.get("m_abil")
                    else:
                        last.pop(uid, None)
                elif uid in last and isinstance(event.get("m_target"), dict) and event["m_target"]:
                    event = {
                        **event,
                        "_event": COMMAND,
                        "_target_update": kind,
                        "m_abil": last[uid],
                        "m_data": {TARGETS[kind]: event["m_target"]},
                    }
        yield event


def record_player(mapping: dict[int, int], setup: dict[str, Any]) -> None:
    """Record an SPlayerSetupEvent for one of the two competing players."""
    uid, pid = setup.get("m_userId"), setup.get("m_playerId")
    if isinstance(uid, int) and pid in (1, 2):
        mapping[uid] = pid


def player_id(mapping: dict[int, int], uid: int | None) -> int | None:
    """Only assume the first two slots when the replay has no player mapping."""
    if uid is None:
        return None
    if not mapping and uid in (0, 1):
        return uid + 1
    return mapping.get(uid)
