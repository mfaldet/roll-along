-- =============================================================================
-- A/B tests: the ab_tests table (step 24)
-- =============================================================================
-- Run once in the Supabase SQL editor.  Creates the table the game reads at
-- launch, lets the app's public key READ it (nobody can write to it except
-- you, from the SQL editor), and adds the first test, STOPPED.
-- Safe to run again: it changes nothing that already exists, except that it
-- re-states the read rule.
--
-- HOW A TEST WORKS
--   One row per game setting under test.  The game reads every row at launch
--   and uses it from the NEXT launch, so a test never changes mid-run.
--   key              the setting (the game knows: pit_fall_seconds)
--   status           'running' or 'stopped'.  Stopped = everyone gets the
--                    normal game.
--   version          raise it by one to start a NEW test of the same setting;
--                    every player is placed again.  Keep it the same to adjust
--                    a running test.
--   variants         the variants, in order, each with a name, a weight
--                    (shares are relative) and the value it gives the setting.
--                    Call the normal game's variant "control".  The variant
--                    listed FIRST keeps all its players when its weight is
--                    raised, so list the one you may ramp up first.
--   min_app_version  players on older versions get the normal game.
--   A value outside the setting's safe range is ignored by the game
--   (pit_fall_seconds: 0.2 to 1.5 seconds).
-- =============================================================================

create table if not exists public.ab_tests (
    key             text        primary key,
    status          text        not null default 'stopped'
                                check (status in ('running', 'stopped')),
    version         int         not null default 1 check (version >= 1),
    variants        jsonb       not null,
    min_app_version text        not null default '1.1.0',
    note            text,
    started_at      timestamptz,
    updated_at      timestamptz not null default now(),
    constraint ab_tests_key_len check (char_length(key) between 1 and 64),
    constraint ab_tests_variants_array check (jsonb_typeof(variants) = 'array')
);

comment on table public.ab_tests is
    'A/B tests the game reads at launch (ABTestStore.swift). One row per game setting. Readable by the app''s public key; written only from the SQL editor.';

alter table public.ab_tests enable row level security;

drop policy if exists "anyone can read ab tests" on public.ab_tests;
create policy "anyone can read ab tests"
    on public.ab_tests
    for select
    to anon, authenticated
    using (true);

grant select on public.ab_tests to anon, authenticated;
revoke insert, update, delete on public.ab_tests from anon, authenticated;

-- The first test: how long the marble takes to sink into a pit.
-- Half the players see 1.0 second ("slow"), half the normal 0.5 ("control").
-- Added STOPPED.  Nothing changes for anyone until you start it.
insert into public.ab_tests (key, status, version, variants, min_app_version, note)
values (
    'pit_fall_seconds', 'stopped', 1,
    '[{"name": "slow",    "weight": 50, "value": 1.0},
      {"name": "control", "weight": 50, "value": 0.5}]'::jsonb,
    '1.1.0',
    'First test: proves the A/B system end to end. Pit-fall length only; no effect on stars, coins, lives, times or trophies.'
)
on conflict (key) do nothing;

-- -----------------------------------------------------------------------------
-- START the test (takes effect at each player's next launch after the game
-- has read the table, so usually the second launch):
--
--   update public.ab_tests
--      set status = 'running', started_at = coalesce(started_at, now()), updated_at = now()
--    where key = 'pit_fall_seconds';
--
-- STOP it (everyone back on the normal game from their next launch):
--
--   update public.ab_tests set status = 'stopped', updated_at = now()
--    where key = 'pit_fall_seconds';
--
-- ADJUST it (same players keep their place; for example 1.0 s → 0.8 s):
--
--   update public.ab_tests
--      set variants = '[{"name": "slow", "weight": 50, "value": 0.8},
--                       {"name": "control", "weight": 50, "value": 0.5}]'::jsonb,
--          updated_at = now()
--    where key = 'pit_fall_seconds';
--
-- SEE what is set:
--
--   select key, status, version, variants, started_at, updated_at from public.ab_tests;
-- -----------------------------------------------------------------------------
