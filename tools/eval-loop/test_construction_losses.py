from construction_losses import Foundation, Foundations, retry_links, summarize


def test_tracker_preserves_recycled_tags_and_keeps_cancel_credit_separate():
    tracker = Foundations()

    def record(kind, tick, index, recycle, **fields):
        tracker.observe(
            {
                "_event": "NNet.Replay.Tracker.SUnit" + kind + "Event",
                "_gameloop": tick,
                "m_unitTagIndex": index,
                "m_unitTagRecycle": recycle,
                **fields,
            }
        )

    def start(tick, recycle, name="Barracks"):
        record(
            "Init",
            tick,
            19,
            recycle,
            m_controlPlayerId=1,
            m_unitTypeName=name.encode(),
            m_x=10,
            m_y=20,
        )

    record("Born", 0, 17, 3, m_unitTypeName=b"Stalker", m_controlPlayerId=2)
    start(20, 1)
    record("Died", 50, 19, 1, m_killerPlayerId=1)
    start(64, 2)
    record(
        "Died",
        80,
        19,
        2,
        m_killerPlayerId=2,
        m_killerUnitTagIndex=17,
        m_killerUnitTagRecycle=3,
    )
    start(84, 3)
    record("Died", 100, 19, 3)
    start(110, 4)
    record("Done", 120, 19, 4)
    record("Died", 130, 19, 4, m_killerPlayerId=2)
    start(140, 5, name="Stalker")

    cancelled, killed, unknown, completed = tracker.rows.values()
    assert cancelled.credit == "own"
    assert (killed.credit, killed.attacker, killed.source) == (
        "enemy",
        "Stalker",
        (17, 3),
    )
    assert unknown.credit == "uncredited"
    assert completed.done == 120
    assert retry_links(tracker.rows.values(), 6, 448) == []


def test_retries_require_sequential_losses_at_a_local_site():
    first = Foundation(
        (1, 1),
        1,
        "SpineCrawler",
        (10, 20),
        12,
        death=30,
        credit="enemy",
        attacker="Adept",
        source=(9, 1),
    )
    second = Foundation(
        (1, 2),
        1,
        "SpineCrawler",
        (13, 24),
        40,
        death=70,
        credit="enemy",
        attacker="Adept",
        source=(9, 2),
    )
    distant = Foundation(
        (2, 1),
        1,
        "SpineCrawler",
        (21, 20),
        80,
        death=97,
        credit="enemy",
        attacker="Adept",
        source=(9, 1),
    )
    third = Foundation(
        (1, 3),
        1,
        "SpineCrawler",
        (14, 25),
        99,
        death=110,
        credit="enemy",
        attacker="Adept",
        source=(9, 2),
    )
    late = Foundation(
        (1, 4),
        1,
        "SpineCrawler",
        (14, 25),
        200,
        death=202,
        credit="enemy",
        attacker="Adept",
        source=(9, 2),
    )
    rows = [first, second, distant, third, late]
    expected = [
        {
            "first": first.tag,
            "retry": second.tag,
            "unit": "SpineCrawler",
            "same_attacker_type": True,
            "same_attacker_tag": False,
        },
        {
            "first": second.tag,
            "retry": third.tag,
            "unit": "SpineCrawler",
            "same_attacker_type": True,
            "same_attacker_tag": True,
        },
    ]
    assert retry_links(rows, 6, 50) == expected
    second.done = 60
    assert retry_links(rows, 6, 50) == []
    second.done = None
    second.start = 20
    assert retry_links(rows, 6, 50) == expected[1:]


def test_summary_keeps_wins_losses_and_races_in_the_denominator():
    sides = [
        {
            "name": "Mothman-T2",
            "outcome": "win",
            "race": "T",
            "started": 3,
            "failed": [{"credit": "enemy"}],
            "retries": [],
        },
        {
            "name": "Mothman-X",
            "outcome": "loss",
            "race": "P",
            "started": 6,
            "failed": [{"credit": "enemy"}, {"credit": "enemy"}, {"credit": "own"}],
            "retries": [
                {
                    "unit": "Pylon",
                    "same_attacker_type": False,
                    "same_attacker_tag": False,
                }
            ],
        },
        {
            "name": "Opponent",
            "outcome": "win",
            "race": "T",
            "started": 2,
            "failed": [],
            "retries": [],
        },
    ]
    summary = summarize([{"sides": sides}, {"error": "parse failed"}], "Mothman-")
    assert summary["all"]["sides"] == 2
    assert summary["T win"]["sides_with_retry"] == 0
    assert summary["P loss"]["sides_with_retry"] == 1
    assert summary["P loss"]["sides_with_freestanding_retry"] == 1
    assert summary["all"]["enemy_kills"] == 3
    assert summary["all"]["own_credit"] == 1
