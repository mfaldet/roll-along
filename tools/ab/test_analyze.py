#!/usr/bin/env python3
"""Checks for analyze.py.  Run:  python3 tools/ab/test_analyze.py"""
import csv
import io
import os
import random
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze  # noqa: E402

COLUMNS = ["variant", "skill_group", "visits", "active_days", "sessions_per_day", "clears",
           "levels_per_session", "attempts", "falls", "fall_share", "new_player",
           "returned_d1", "returned_d7"]


def write(rows):
    f = tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False, newline="")
    w = csv.DictWriter(f, fieldnames=COLUMNS)
    w.writeheader()
    for r in rows:
        w.writerow({c: r.get(c, "") for c in COLUMNS})
    f.close()
    return f.name


def run(rows, *extra):
    path = write(rows)
    out = io.StringIO()
    analyze.main([path, *extra], out=out)
    os.unlink(path)
    return out.getvalue()


def player(variant, rng, d1_rate=0.3, falls=0.4, group="middle"):
    return {"variant": variant, "skill_group": group, "sessions_per_day": f"{1 + rng.random():.3f}",
            "levels_per_session": f"{rng.random() * 3:.3f}",
            "fall_share": f"{min(1, max(0, rng.gauss(falls, 0.1))):.3f}",
            "returned_d1": "true" if rng.random() < d1_rate else "false",
            "returned_d7": ""}


class AnalyzeTests(unittest.TestCase):
    def test_six_players_get_no_verdict(self):
        rng = random.Random(1)
        rows = [player("control", rng) for _ in range(3)] + [player("slow", rng) for _ in range(3)]
        text = run(rows)
        self.assertIn("Not enough players to conclude anything.", text)
        self.assertNotIn("is higher than", text)
        self.assertNotIn("is lower than", text)
        self.assertNotIn("No clear difference", text)

    def test_a_large_real_difference_is_found(self):
        rng = random.Random(2)
        rows = [player("control", rng, d1_rate=0.30, falls=0.40) for _ in range(3000)]
        rows += [player("slow", rng, d1_rate=0.45, falls=0.30) for _ in range(3000)]
        text = run(rows)
        self.assertIn("slow is higher than control.", text)   # next-day return
        self.assertIn("slow is lower than control.", text)    # fall share

    def test_no_difference_is_not_called_a_difference(self):
        rng = random.Random(3)
        rows = [player("control", rng) for _ in range(800)] + [player("slow", rng) for _ in range(800)]
        text = run(rows)
        self.assertIn("No clear difference.", text)

    def test_blank_values_are_not_counted(self):
        rng = random.Random(4)
        rows = [player("control", rng) for _ in range(4)] + [player("slow", rng) for _ in range(4)]
        text = run(rows)
        # returned_d7 is blank for everyone: no one measured.
        section = text.split("7-day return")[1].split("Levels cleared")[0]
        self.assertIn("players     0", section)
        self.assertIn("Not enough players to conclude anything.", section)

    def test_wilson_and_newcombe(self):
        lo, hi = analyze.wilson(30, 100)
        self.assertAlmostEqual(lo, 0.2189, places=3)
        self.assertAlmostEqual(hi, 0.3958, places=3)
        lo, hi = analyze.newcombe(35, 100, 30, 100)
        self.assertLess(lo, 0)
        self.assertGreater(hi, 0)


if __name__ == "__main__":
    unittest.main(verbosity=1)
