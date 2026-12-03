# A/B tests

A test changes **one existing game setting** for a share of players, so its
effect can be measured. You start, stop and adjust tests in the database; no
app update is needed once 1.1 is out.

## How it works

- **Placement.** Each phone has a random install number, kept in the
  Keychain on that phone only. The game turns the number and the test's name
  and version into a bucket and places the phone in a variant. No server call,
  and the same answer every launch. The number usually survives reinstalling
  the game, so a phone keeps its variant.
- **Control from the database.** The game reads the `ab_tests` table at
  launch and uses it from the next launch, so nothing changes mid-run. A
  stopped test, a value outside the setting's safe range, or no connection
  all mean the normal game.
- **Exposure.** The first time in a session that a test changes what the
  player sees, the game sends one `ab_exposure` event: the test, its version,
  the variant and its value. Anonymous, like every other event.
- **Results.** `docs/analytics/ab-results.sql` exports one row per player (no
  IDs); `tools/ab/analyze.py` prints each measure per variant with a 95%
  interval, by skill group too. With fewer than 100 players in a variant it
  prints "Not enough players to conclude anything."

Settings a test can change (code: `ABTestKey` in `RollAlong/ABTests.swift`):

| Key | What it is | Normal | Safe range |
|---|---|---|---|
| `pit_fall_seconds` | How long the marble takes to sink into a pit | 0.5 s | 0.2–1.5 s |

A new setting needs one line in `ABTestKey` and one call where the game uses
it, in an app update.

## Running a test

1. Once: run `docs/analytics/ab-tests.sql` (step 24). It creates the table
   and adds the first test, stopped.
2. Start: the `update … set status = 'running'` line in that file.
3. Check it reaches players: QUERY 1 in `ab-results.sql`.
4. Read results: QUERY 2, download as CSV, then
   `python3 tools/ab/analyze.py results.csv`.
5. Stop: the `update … set status = 'stopped'` line.

Rules worth keeping:

- Decide how long a test runs before starting it, and do not stop early
  because a number looks good.
- To try a different value of a running test, change `variants` and keep the
  version. To start over with everyone placed again, raise `version`.
- Tests change gameplay feel only: never prices, purchases, ads, rewards,
  stars, lives or anything social, so players who compare progress stay on
  equal terms.

## Checking it in a debug build

Settings → Debug → Analytics → A/B tests shows the install number (first 8
characters), each setting's test and this phone's variant, the last exposure
sent and the last read of the table. "Use a sample test on this phone" runs
the whole path without the database; "Force control / slow" overrides this
phone's variant.
