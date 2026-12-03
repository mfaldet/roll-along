#!/usr/bin/env python3
"""
A/B test results for Roll Along.

Reads the CSV exported from QUERY 2 in docs/analytics/ab-results.sql (one row
per player, no player IDs) and prints, for each measure, every variant's
players and value, its difference from "control" with a 95% confidence
interval, and a plain verdict.  Then the same, by skill group.

    python3 tools/ab/analyze.py results.csv
    python3 tools/ab/analyze.py results.csv --min-players 100

Standard library only.  The numbers are per PLAYER: a player's many attempts
are averaged into one value first, so one busy player cannot dominate.

Verdicts:
  * fewer than --min-players (default 100) players in any variant compared:
        "Not enough players to conclude anything."
  * otherwise, if the 95% interval excludes zero: the variant is higher or lower;
  * otherwise: "No clear difference."
"""
import argparse
import csv
import math
import random
import sys

CONTROL = "control"
# (column, label, kind): kind "share" = a yes/no per player; "mean" = a number.
MEASURES = [
    ("returned_d1", "Next-day return (new players)", "share"),
    ("returned_d7", "7-day return (new players)", "share"),
    ("levels_per_session", "Levels cleared per session", "mean"),
    ("fall_share", "Share of attempts ending in a fall", "mean"),
    ("sessions_per_day", "Sessions per day", "mean"),
]
Z = 1.959964  # 95%


def parse_bool(text):
    t = (text or "").strip().lower()
    if t in ("t", "true", "1", "yes"):
        return True
    if t in ("f", "false", "0", "no"):
        return False
    return None  # blank: not measured for this player


def parse_float(text):
    try:
        v = float(text)
        return v if math.isfinite(v) else None
    except (TypeError, ValueError):
        return None


def wilson(k, n):
    """95% Wilson interval for k successes out of n."""
    if n == 0:
        return (float("nan"), float("nan"))
    p = k / n
    d = 1 + Z * Z / n
    c = (p + Z * Z / (2 * n)) / d
    h = Z * math.sqrt(p * (1 - p) / n + Z * Z / (4 * n * n)) / d
    return (c - h, c + h)


def newcombe(k1, n1, k0, n0):
    """95% interval for p1 - p0 (Newcombe's method, from two Wilson intervals)."""
    p1, p0 = k1 / n1, k0 / n0
    l1, u1 = wilson(k1, n1)
    l0, u0 = wilson(k0, n0)
    d = p1 - p0
    return (d - math.sqrt((p1 - l1) ** 2 + (u0 - p0) ** 2),
            d + math.sqrt((u1 - p1) ** 2 + (p0 - l0) ** 2))


def bootstrap_diff(xs, ys, rounds=4000, seed=7):
    """95% percentile interval for mean(xs) - mean(ys), resampling players."""
    rng = random.Random(seed)
    diffs = []
    for _ in range(rounds):
        a = [xs[rng.randrange(len(xs))] for _ in xs]
        b = [ys[rng.randrange(len(ys))] for _ in ys]
        diffs.append(sum(a) / len(a) - sum(b) / len(b))
    diffs.sort()
    return (diffs[int(0.025 * rounds)], diffs[int(0.975 * rounds) - 1])


def fmt(v, kind):
    if v is None or (isinstance(v, float) and math.isnan(v)):
        return "-"
    return f"{100 * v:.1f}%" if kind == "share" else f"{v:.3f}"


def fmt_diff(v, kind):
    return f"{100 * v:+.1f} pts" if kind == "share" else f"{v:+.3f}"


def report(rows, title, min_players, out):
    print(f"\n=== {title} ===", file=out)
    variants = sorted({r["variant"] for r in rows if r.get("variant")})
    counts = {v: sum(1 for r in rows if r["variant"] == v) for v in variants}
    print("Players: " + ", ".join(f"{v} {counts[v]}" for v in variants), file=out)
    if CONTROL not in variants:
        print(f'No "{CONTROL}" variant in these rows: nothing to compare.', file=out)
        return
    others = [v for v in variants if v != CONTROL]
    for col, label, kind in MEASURES:
        print(f"\n{label}", file=out)
        values = {}
        for v in variants:
            vals = []
            for r in rows:
                if r["variant"] != v:
                    continue
                x = parse_bool(r.get(col)) if kind == "share" else parse_float(r.get(col))
                if x is not None:
                    vals.append(float(x))
            values[v] = vals
            n = len(vals)
            mean = sum(vals) / n if n else None
            print(f"  {v:<12} players {n:>5}   {fmt(mean, kind)}", file=out)
        c = values[CONTROL]
        for v in others:
            t = values[v]
            if not t or not c:
                print(f"  {v} vs {CONTROL}: no players measured on one side.", file=out)
                print("  Verdict: Not enough players to conclude anything.", file=out)
                continue
            diff = sum(t) / len(t) - sum(c) / len(c)
            if kind == "share":
                lo, hi = newcombe(int(sum(t)), len(t), int(sum(c)), len(c))
            else:
                lo, hi = bootstrap_diff(t, c)
            print(f"  {v} vs {CONTROL}: {fmt_diff(diff, kind)}   95% interval "
                  f"{fmt_diff(lo, kind)} to {fmt_diff(hi, kind)}", file=out)
            if min(len(t), len(c)) < min_players:
                verdict = "Not enough players to conclude anything."
            elif lo > 0:
                verdict = f"{v} is higher than {CONTROL}."
            elif hi < 0:
                verdict = f"{v} is lower than {CONTROL}."
            else:
                verdict = "No clear difference."
            print(f"  Verdict: {verdict}", file=out)


def main(argv=None, out=sys.stdout):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv", help="the CSV exported from QUERY 2 of docs/analytics/ab-results.sql")
    ap.add_argument("--min-players", type=int, default=100,
                    help="players needed in each variant before any verdict (default 100)")
    args = ap.parse_args(argv)
    with open(args.csv, newline="", encoding="utf-8") as f:
        rows = [r for r in csv.DictReader(f) if r.get("variant")]
    if not rows:
        print("The file has no players.", file=out)
        return 1
    report(rows, "All players", args.min_players, out)
    for group in sorted({r.get("skill_group") or "unknown" for r in rows}):
        report([r for r in rows if (r.get("skill_group") or "unknown") == group],
               f"Skill group: {group}", args.min_players, out)
    print("\nNumbers are per player.  Skill groups use attempts per level from BEFORE each "
          "player's first exposure.", file=out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
