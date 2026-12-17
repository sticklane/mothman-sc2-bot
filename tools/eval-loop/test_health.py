"""Exercise the offline evaluation dashboard in a real browser."""

import json
import shutil
import subprocess
import tempfile
import unittest
from html import escape
from pathlib import Path
from unittest.mock import patch

import health


@unittest.skipUnless(shutil.which("chromium"), "Chromium is needed for the layout test")
class DashboardTests(unittest.TestCase):
    def test_narrow_and_wide_layouts_and_filters(self):
        # Use two same-origin frames so Chromium's minimum window width
        # doesn't silently widen the phone viewport.
        sample = """
        <section class="series"><table>
          <thead><tr><th>Race</th><th>Standard v1</th><th>Standard v2</th><th>Cheese</th></tr></thead>
          <tbody><tr><th>Protoss</th><td>Unverified</td><td><a href="rating.html">1,500</a><br>200 points to go</td><td>Unverified</td></tr></tbody>
        </table></section>
        <div class="series">
          <div class="filters"><button data-filter="all">All games</button>
            <button data-filter="won">Tested bot won</button><button data-filter="lost">Tested bot lost</button></div>
          <div class="cards"><div class="game won">Win</div><div class="game pending">Pending</div></div>
          <p class="empty" hidden>No matching games.</p>
        </div>"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = {
                "active": {},
                "jobs": {},
                "status": "running",
                "heartbeat": "2026-12-17T12:00:00Z",
            }
            with patch.object(health, "ladder", return_value=sample):
                health.render(state, {"sc2": ["screen", "target"]}, root)
            page = escape((root / "index.html").read_text())
            harness = root / "test.html"
            harness.write_text(
                "<!doctype html>"
                + "".join(
                    f'<iframe width="{width}" height="720" srcdoc="{page}"></iframe>'
                    for width in [320, 1200]
                )
                + """<script>
                window.onload = () => {
                  const errors = [];
                  for (const frame of document.querySelectorAll('iframe')) {
                    const doc = frame.contentDocument;
                    const one = s => doc.querySelector(s);
                    const narrow = frame.width === '320';
                    for (const node of doc.querySelectorAll('html,body,section,table,.filters,.panels,.updates')) {
                      if (node.scrollWidth > node.clientWidth + 1) errors.push(frame.width + ' overflow ' + node.tagName);
                    }
                    const cols = frame.contentWindow.getComputedStyle(one('.panels')).gridTemplateColumns.split(' ');
                    if (cols.length !== (narrow ? 1 : 2)) errors.push('panel layout');
                    if (!one('[data-label="Standard v2"] a[href="rating.html"]')) errors.push('lost rating link');
                    if (!one('a[href="#clips"]').hidden || one('a[href="#ratings"]').hidden) errors.push('empty links');
                    const win = frame.contentWindow;
                    win.scrollTo(0, 600);
                    win.dispatchEvent(new Event('scroll'));
                    if (one('#to-top').hidden || !one('#update-message').textContent.includes('paused')) errors.push('pause');
                    one('#to-top').click();
                    if (win.scrollY !== 0) errors.push('top');
                    for (const [filter, count] of [['won',1], ['lost',0], ['all',2]]) {
                      const button = one('[data-filter=' + filter + ']');
                      button.click();
                      if (button.getAttribute('aria-pressed') !== 'true' || one('.empty').hidden !== !!count ||
                          doc.querySelectorAll('.game:not([hidden])').length !== count ||
                          one('output').textContent !== 'Showing ' + count + ' of 2 games') errors.push(filter);
                    }
                  }
                  document.body.textContent = errors.join(', ') || 'PASS';
                };
                </script>"""
            )
            result = subprocess.run(
                [
                    "chromium",
                    "--headless",
                    "--disable-gpu",
                    "--disable-background-networking",
                    f"--user-data-dir={root / 'profile'}",
                    "--dump-dom",
                    harness.as_uri(),
                ],
                check=True,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertIn("<body>PASS</body>", result.stdout[:600])


class ResultTests(unittest.TestCase):
    def test_moving_weapon_activity_requires_observations_in_both_arms(self):
        from result_pages import drill_changes

        def arm(rises, steps):
            return {"p1_weapon_activity": {"78": dict(moving_cooldown_rises=rises, moving_transitions=steps)}}

        row = dict(patterns=["moving-shot-micro"], delta=0, baseline_metrics=arm(0, 0), metrics=arm(3, 50))
        self.assertIn("0 across 0 moving intervals to 3 across 50", drill_changes(row)[0])
        self.assertEqual(drill_changes(dict(row, delta=None)), [])
        self.assertEqual(drill_changes(dict(row, baseline_metrics={"p1_weapon_activity": {"78": {}}})), [])
        self.assertEqual(drill_changes(dict(row, patterns=[])), [])

    def test_tied_drill_outcomes_show_gains_and_losses_without_regrading(self):
        from result_pages import drill_details

        row = dict(id="<Oracle>", scoring_mode="mineral-defense", result="loss",
                   baseline_result="loss", delta=0,
                   baseline_metrics={"workers_lost": 10, "minerals_gathered": 140},
                   metrics={"workers_lost": 16, "minerals_gathered": 65})
        win = dict(row, id="Defense", result="win", baseline_result="win",
                   metrics={"workers_lost": 0, "minerals_gathered": 220})
        combat = dict(row, id="Escape", scoring_mode="combat",
                      baseline_metrics={"p1_lost_val": 450, "spell_verified": True},
                      metrics={"p1_lost_val": 200, "spell_verified": False})
        html = drill_details([row, win, combat])
        summary, table = html.split('<h2 id="all-drills">All drills</h2>')
        self.assertIn("1 win · 2 losses", summary)
        for phrase in ("&lt;Oracle&gt;", "Workers lost 10 to 16", "Minerals gathered 140 to 65",
                       "Workers lost 10 to 0", "Our losses in resources 450 to 200", "Spell check now fails"):
            self.assertIn(phrase, summary)
        self.assertEqual(table.count(">Same<"), 3)
        for item in (dict(row, delta=None), dict(row, baseline_metrics={}),
                     dict(row, metrics={"workers_lost": False}), dict(row, metrics=row["baseline_metrics"])):
            self.assertNotIn("despite the same result", drill_details([item]))

    def test_schedule_and_history_share_reviewed_html(self):
        from result_pages import result_page

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "runs" / "test"
            folder.mkdir(parents=True)
            for arm in ("baseline", "candidate"):
                (folder / arm).mkdir()
                (folder / arm / "summary.json").write_text('{"matches":[]}')
            values = [
                (
                    "macro",
                    {
                        "regressions": [],
                        "recoveries": [],
                        "candidate_failed": 0,
                        "baseline_failed": 0,
                        "trajectories": 33,
                    },
                    "33 scenarios",
                ),
                (
                    "target",
                    [
                        {
                            "id": "<marine>",
                            "result": "win",
                            "baseline_result": "loss",
                            "delta": 1,
                            "diagnostic": "trade",
                        }
                    ],
                    "&lt;marine&gt;",
                ),
                (
                    "screen",
                    {
                        "pairs": [],
                        "valid": 0,
                        "expected": 1,
                        "missing_or_invalid": [[["A", "B", "Map", 7], "Timeout"]],
                    },
                    "Timeout",
                ),
            ]
            for lane, data, expected in values:
                (folder / "comparison.json").write_text(json.dumps(data))
                page, summary = result_page(
                    folder, lane, health.NAMES[lane], health.outcome
                )
                self.assertEqual(page.name, "comparison.html")
                self.assertIn(expected, page.read_text())
                self.assertNotIn("<marine>", page.read_text())
                self.assertIn("../../index.html#history", page.read_text())
                self.assertTrue(summary)
