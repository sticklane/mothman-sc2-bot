"""Build attribution uses sender IDs from the same replay as the tracker data."""

import unittest
from unittest.mock import MagicMock, patch

from production_review import replay_build_tags


def chat(uid, text):
    return dict(_event="NNet.Game.SChatMessage", _userid={"m_userId": uid}, m_string=text)


class BuildTags(unittest.TestCase):
    def decode(self, *events, setup=((4, 2), (7, 1)), payload=b"messages"):
        archive, protocol = MagicMock(), MagicMock()
        archive.read_file.return_value = payload
        protocol.decode_replay_message_events.return_value = iter(events)
        with patch("production_review._streams") as streams:
            streams.return_value.__enter__.return_value = (archive, {}, protocol)
            result = replay_build_tags("replay", set(setup))
        if events and payload and len(setup) == 2:
            archive.read_file.assert_called_once_with("replay.message.events")
            protocol.decode_replay_message_events.assert_called_once_with(payload)
        return result

    def test_both_sides_reversed_users_and_repeated_tags(self):
        first = chat(7, b"Tag:v_vpyynkkm_a2939254")
        self.assertEqual(
            self.decode(chat(4, b"Tag:v_other.1-3"), first, first),
            {1: "v_vpyynkkm_a2939254", 2: "v_other.1-3"},
        )

    def test_one_tag_cannot_identify_both_players(self):
        self.assertEqual(
            self.decode(
                chat(4, b"Tag:v_only"), chat(0, b"Tag:v_observer"),
                chat(None, b"Tag:v_unknown"), chat(7, b"Tag:v_invalid<text>"),
                chat(7, b"hello Tag:v_misc"), chat(7, b"Tag:v_" + b"x" * 33),
            ),
            {2: "v_only"},
        )

    def test_missing_ambiguous_and_damaged_data(self):
        tag = chat(4, b"Tag:v_a")
        self.assertEqual(self.decode(tag, payload=None), {})
        self.assertEqual(self.decode(tag, setup=()), {})
        self.assertEqual(self.decode(tag, setup=((4, 2), (4, 1), (7, 1))), {})
        self.assertEqual(self.decode(tag, chat(4, b"Tag:v_b"), chat(7, b"Tag:v_c")), {1: "v_c"})
        with patch("production_review._streams", side_effect=ValueError("bad MPQ")):
            self.assertEqual(replay_build_tags("replay", {(4, 1), (7, 2)}), {})


if __name__ == "__main__":
    unittest.main()
