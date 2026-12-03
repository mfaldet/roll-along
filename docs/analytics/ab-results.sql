-- =============================================================================
-- A/B test results: two read-only queries
-- =============================================================================
-- Read-only. Changes nothing. Paste ONE query at a time into the Supabase SQL
-- editor and run it.  Set the test at the top of each query (the `params`
-- lines): the test's key and version.
--
-- QUERY 1 (quick check) proves the system works end to end: how many
-- players saw each variant, and when.
--
-- QUERY 2 (the export) gives one row per player in the test, with no player
-- ID.  Download it as CSV ("Export" in the results pane) and give the file
-- to tools/ab/analyze.py:
--
--     python3 tools/ab/analyze.py results.csv
--
-- WHO COUNTS
--   A player is in the test from their FIRST ab_exposure for this test and
--   version: the first time the game showed them their variant.  Their
--   variant is the one in that event.  A player who reported two different
--   variants (only possible when a variant was forced on a debug build) is
--   left out.
--   Test devices are left out: any install that sent a debug-build event or
--   used the simulator in the last 90 days.  To include them (for example to
--   check the system on your own phone), set include_test_devices to true.
--
-- WHAT EACH MEASURE MEANS (all counted after the player's first exposure)
--   visits             opening the game: a launch, or a return to it after
--                      at least 30 minutes away.
--   sessions_per_day   visits divided by the days with at least one visit.
--   levels_per_session Adventure levels cleared divided by visits.
--   fall_share         Adventure falls divided by Adventure attempts.
--   returned_d1/_d7    for NEW players only (first launch on or after the
--                      test started): opened the game exactly 1 (or 7) days
--                      after their first day.  Blank until that day has
--                      passed.  Days are US Eastern, as in retention.sql.
--   skill_group        Adventure attempts per level BEFORE the player's
--                      first exposure, so the test itself cannot move a
--                      player between groups:
--                        steady      under 1.5 attempts per level
--                        middle      1.5 to 3
--                        struggling  over 3
--                        new         no Adventure attempts before the test
--
-- Raw events are kept 90 days, so a test is measured within that window.
-- =============================================================================


-- ---------------------------------------------------------------------------
-- QUERY 1: quick check
-- ---------------------------------------------------------------------------
with params as (
    select 'pit_fall_seconds'::text as test_key, 1 as test_version
)
select
    e.properties->>'variant'                       as variant,
    coalesce(e.properties->>'build', '?')           as build,
    count(distinct e.user_id)                       as players,
    count(*)                                        as exposure_events,
    min(e.created_at)                               as first_seen,
    max(e.created_at)                               as last_seen
from public.events e, params p
where e.event_name = 'ab_exposure'
  and e.properties->>'test' = p.test_key
  and (e.properties->>'test_version')::int = p.test_version
group by 1, 2
order by 1, 2;


-- ---------------------------------------------------------------------------
-- QUERY 2: the export, one row per player (download as CSV)
-- ---------------------------------------------------------------------------
with params as (
    select 'pit_fall_seconds'::text as test_key,
           1                        as test_version,
           false                    as include_test_devices
),
test_start as (
    select coalesce((t.started_at at time zone 'America/New_York')::date,
                    (now() at time zone 'America/New_York')::date) as day
    from public.ab_tests t, params p
    where t.key = p.test_key
),
test_devices as (
    select distinct e.user_id
    from public.events e
    where e.created_at >= now() - interval '90 days'
      and (   e.properties->>'build' = 'debug'
           or e.device_model in ('arm64', 'x86_64', 'i386'))
),
exposures as (
    select e.user_id, e.created_at, e.properties->>'variant' as variant
    from public.events e, params p
    where e.event_name = 'ab_exposure'
      and e.properties->>'test' = p.test_key
      and (e.properties->>'test_version')::int = p.test_version
      and (p.include_test_devices or e.user_id not in (select user_id from test_devices))
),
players as (
    select user_id,
           min(created_at)                 as exposed_at,
           min(variant)                    as variant
    from exposures
    group by user_id
    having count(distinct variant) = 1
),
opens as (
    -- Launches and returns, with the time since the player's previous one.
    select e.user_id, e.created_at,
           e.created_at - lag(e.created_at) over (partition by e.user_id order by e.created_at) as gap
    from public.events e
    where e.event_name in ('app_launch', 'app_resume')
      and e.user_id in (select user_id from players)
),
visits as (
    select o.user_id,
           count(*)                                                                as visits,
           count(distinct (o.created_at at time zone 'America/New_York')::date)    as active_days
    from opens o
    join players p on p.user_id = o.user_id
    where o.created_at >= p.exposed_at
      and (o.gap is null or o.gap >= interval '30 minutes')
    group by o.user_id
),
adventure as (
    select e.user_id,
           count(*) filter (where e.event_name = 'level_complete' and e.created_at >= p.exposed_at) as clears,
           count(*) filter (where e.event_name = 'level_attempt'  and e.created_at >= p.exposed_at) as attempts,
           count(*) filter (where e.event_name = 'level_fail'     and e.created_at >= p.exposed_at) as falls,
           count(*) filter (where e.event_name = 'level_attempt'  and e.created_at <  p.exposed_at) as attempts_before,
           count(distinct e.level) filter (where e.event_name = 'level_attempt' and e.created_at < p.exposed_at) as levels_before
    from public.events e
    join players p on p.user_id = e.user_id
    where e.event_name in ('level_complete', 'level_attempt', 'level_fail')
      -- Adventure only.  Events from before 1.1 carry no game_mode.
      and coalesce(e.properties->>'game_mode', 'climb') = 'climb'
    group by e.user_id
),
open_days as (
    select distinct user_id, (created_at at time zone 'America/New_York')::date as day
    from public.events
    where event_name in ('app_launch', 'app_resume')
      and user_id in (select user_id from players)
),
first_days as (
    select i.user_id, (i.first_seen at time zone 'America/New_York')::date as first_day
    from public.analytics_installs i
    where i.user_id in (select user_id from players)
),
today as (
    select (now() at time zone 'America/New_York')::date as d
)
select
    p.variant,
    case
        when coalesce(a.levels_before, 0) = 0 then 'new'
        when a.attempts_before::numeric / a.levels_before < 1.5 then 'steady'
        when a.attempts_before::numeric / a.levels_before <= 3   then 'middle'
        else 'struggling'
    end                                                              as skill_group,
    coalesce(v.visits, 0)                                            as visits,
    coalesce(v.active_days, 0)                                       as active_days,
    case when coalesce(v.active_days, 0) > 0
         then round(v.visits::numeric / v.active_days, 3) end        as sessions_per_day,
    coalesce(a.clears, 0)                                            as clears,
    case when coalesce(v.visits, 0) > 0
         then round(coalesce(a.clears, 0)::numeric / v.visits, 3) end as levels_per_session,
    coalesce(a.attempts, 0)                                          as attempts,
    coalesce(a.falls, 0)                                             as falls,
    case when coalesce(a.attempts, 0) > 0
         then round(a.falls::numeric / a.attempts, 3) end            as fall_share,
    (f.first_day >= (select day from test_start))                    as new_player,
    case when f.first_day >= (select day from test_start) and f.first_day + 1 < (select d from today)
         then exists (select 1 from open_days o where o.user_id = p.user_id and o.day = f.first_day + 1)
    end                                                              as returned_d1,
    case when f.first_day >= (select day from test_start) and f.first_day + 7 < (select d from today)
         then exists (select 1 from open_days o where o.user_id = p.user_id and o.day = f.first_day + 7)
    end                                                              as returned_d7
from players p
left join visits v      on v.user_id = p.user_id
left join adventure a   on a.user_id = p.user_id
left join first_days f  on f.user_id = p.user_id
order by p.variant, skill_group;
