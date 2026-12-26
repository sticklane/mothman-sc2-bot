import pytest
from enemy_labels import labels


def tracker(tick, kind, **fields):
    return {
        "_event": f"NNet.Replay.Tracker.S{kind}Event",
        "_gameloop": tick,
        **fields,
    }


def stats(tick, side, minerals, gas, workers):
    return tracker(
        tick,
        "PlayerStats",
        m_playerId=side,
        m_stats={
            "m_scoreValueMineralsCollectionRate": minerals,
            "m_scoreValueVespeneCollectionRate": gas,
            "m_scoreValueWorkersActiveCount": workers,
        },
    )


def unit(tick, kind, index, generation=1, **fields):
    return tracker(
        tick, f"Unit{kind}", m_unitTagIndex=index, m_unitTagRecycle=generation, **fields
    )


def birth(tick, index, name, side=2, generation=1, *, kind="Born", **fields):
    return unit(
        tick,
        kind,
        index,
        generation,
        m_unitTypeName=name,
        m_controlPlayerId=side,
        **fields,
    )


def upgrade(tick, name, side=2, count=1):
    return tracker(
        tick, "Upgrade", m_playerId=side, m_upgradeTypeName=name, m_count=count
    )


def test_rates_and_workers_use_only_recent_target_samples():
    events = [
        stats(1, 2, 0, 0, 12),
        stats(80, 1, 200, 100, 23),
        stats(160, 2, 500, 75, 17),
        stats(482, 2, 930, 150, 26),
        stats(520, 2, 950, None, 27),
    ]
    rows = labels(iter(events), 2, [0, 1, 159, 160, 319, 320, 481, 482, 520])
    assert list(rows) == [1, 159, 160, 319, 482]
    assert rows[159] == {
        "minerals": 0.0,
        "gas": 0.0,
        "workers": 12,
        "extractors": 0,
        "army": {},
        "upgrades": [],
    }
    assert [rows[160][key] for key in ("minerals", "gas", "workers")] == [500, 75, 17]
    assert rows[319] == rows[160]
    assert rows[482]["workers"] == 26
    assert type(rows[482]["minerals"]) is float


def test_gas_counts_completed_and_living_structures():
    events = [
        stats(1, 2, 0, 0, 12),
        birth(2, 1, b"ExtractorRich", kind="Init"),
        birth(3, 2, b"Refinery"),
        birth(3, 3, b"AssimilatorRich", side=1),
        unit(4, "Done", 1),
        unit(4, "OwnerChange", 3, m_controlPlayerId=2),
        unit(5, "Died", 2),
        birth(6, 1, b"RefineryRich", generation=2, kind="Init"),
        unit(7, "Done", 1),
        unit(8, "Done", 1, generation=2),
        unit(9, "Died", 1),
    ]
    rows = labels(events, 2, range(1, 10))
    assert [row["extractors"] for row in rows.values()] == [0, 0, 1, 3, 2, 1, 1, 2, 2]
    assert all(row["army"] == {} for row in rows.values())


def test_army_preserves_durable_units_and_real_morphs():
    events = [
        stats(1, 2, 0, 0, 12),
        birth(2, 1, "SiegeTank"),
        birth(2, 2, b"Overlord"),
        birth(2, 3, b"Zealot", kind="Init"),
        birth(2, 4, b"Phoenix", m_creatorAbilityName=b"HallucinationPhoenix"),
        birth(2, 5, b"Probe"),
        birth(2, 6, b"LocustMP"),
        birth(2, 7, b"AdeptPhaseShift"),
        birth(2, 8, b"Interceptor"),
        birth(2, 9, b"Medivac", side=1),
        birth(2, 10, b"OverlordTransport"),
        unit(3, "TypeChange", 1, m_unitTypeName=b"SiegeTankSieged"),
        unit(3, "TypeChange", 2, m_unitTypeName=b"OverlordCocoon"),
        unit(3, "Done", 3),
        unit(4, "TypeChange", 2, m_unitTypeName=b"OverseerSiegeMode"),
        unit(4, "Died", 3),
        unit(4, "OwnerChange", 4, m_controlPlayerId=2),
        unit(4, "OwnerChange", 9, m_controlPlayerId=2),
    ]
    rows = labels(events, 2, [2, 3, 4])
    assert rows[2]["army"] == {"OverlordTransport": 1, "SiegeTank": 1}
    assert rows[3]["army"] == {"OverlordTransport": 1, "SiegeTank": 1, "Zealot": 1}
    assert rows[4]["army"] == {
        "Medivac": 1,
        "OverlordTransport": 1,
        "Overseer": 1,
        "SiegeTank": 1,
    }


def test_games_only_emit_completed_melee_research_for_the_target_side():
    events = [
        stats(1, 2, 0, 0, 12),
        upgrade(1, b"GameHeartActive"),
        upgrade(2, b"SprayTerran"),
        upgrade(2, b"RewardDanceGhost"),
        upgrade(2, b"ArbitraryModMarker"),
        upgrade(3, "ExtendedThermalLance", side=1),
        upgrade(3, "TerranInfantryWeaponsLevel1", count=0),
        upgrade(4, b"Stimpack"),
        upgrade(5, "TerranInfantryWeaponsLevel1"),
        upgrade(6, b"STIMPACK", count=2),
        upgrade(7, "TerranInfantryWeaponsLevel2"),
    ]
    rows = labels(events, 2, [1, 3, 4, 5, 6, 7])
    assert rows[1]["upgrades"] == rows[3]["upgrades"] == []
    assert rows[4]["upgrades"] == ["Stimpack"]
    assert (
        rows[5]["upgrades"]
        == rows[6]["upgrades"]
        == [
            "Stimpack",
            "TerranInfantryWeaponsLevel1",
        ]
    )
    assert rows[7]["upgrades"] == [
        "Stimpack",
        "TerranInfantryWeaponsLevel1",
        "TerranInfantryWeaponsLevel2",
    ]


def test_rejects_ambiguous_side_and_tick_order():
    with pytest.raises(ValueError, match="tracker player ID"):
        labels([], True, [0])
    with pytest.raises(ValueError, match="sorted"):
        labels([], 2, [4, 2])
