import unittest
from unittest.mock import patch

import scheduler as s


class AdmissionTests(unittest.TestCase):
    def test_only_known_archive_viewers_can_share_the_match_queue(self):
        with (
            patch.object(s, "daemon") as daemon,
            patch.object(s.subprocess, "run") as run,
        ):
            native = daemon.return_value
            native.detect_container_runtime.return_value = "podman"
            native.SC2_CONTAINER_NAME_PREFIXES = ("mothman-",)
            native.SC2_IMAGE_SUBSTRINGS = ("arenaclient",)
            result = run.return_value
            result.returncode = 0
            viewer = f"mothman-archive-vision-0\t{s.IMAGE}\t-B /input/archive_vision.py --shard 0"
            result.stdout = viewer + "\n" + viewer.replace("/input/", "/study/")
            self.assertEqual(s.admission(), "")
            for other in (
                viewer.replace("archive_vision.py", "match.py"),
                viewer.replace("archive-", "live-"),
                viewer.replace(s.IMAGE, "other"),
                f"match\t{s.IMAGE}\tbot",
            ):
                result.stdout = viewer + "\n" + other
                self.assertEqual(s.admission(), "another SC2 container is active")
            result.stdout = "bad listing"
            self.assertEqual(s.admission(), "incomplete container listing")
