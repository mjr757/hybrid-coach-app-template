-- Hybrid Coach database: the whole schema in one file (tables, views, statistics functions, the Hub's API, security).
-- Don't run this file as is: `node configure.mjs` (repository root) fills in the placeholders from coach.config.json and
-- writes worker/build/schema.sql, which you paste into the Supabase SQL editor (or run through Claude's Supabase connector) once,
-- on a new, empty project. Then run build/seed.sql.
--
-- Security model (read before changing anything):
--   * Row-level security is on for every table and no policies exist, so the public API roles (anon, authenticated) see nothing.
--   * The Worker uses the secret key (service_role) for syncing; the Hub uses the read-only role coach_dash, which can only
--     read the metric cache, catalog and tags, run the statistics functions, and write through checked functions.
--   * Any new table needs `grant select on <table> to service_role` (backups) and RLS left on.

-- Functions refer to tables created later in this file.
set check_function_bodies = false;

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_cron;

-- Automatic RLS: every table created in public gets row-level security turned on.
-- (Supabase creates this when "Automatic RLS" is on; the definition here is a no-op if it already exists.)
create or replace function public.rls_auto_enable() returns event_trigger language plpgsql security definer set search_path = pg_catalog as $$
declare r record;
begin
  for r in select * from pg_event_trigger_ddl_commands()
           where command_tag in ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO') and object_type in ('table', 'partitioned table') loop
    if r.schema_name = 'public' then execute format('alter table %s enable row level security', r.object_identity); end if;
  end loop;
end $$;
do $$ begin
  if not exists (select from pg_event_trigger where evtname = 'ensure_rls') then
    create event trigger ensure_rls on ddl_command_end execute function public.rls_auto_enable();
  end if;
end $$;
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;

-- New tables, sequences and functions are not granted to the public API roles by default.
alter default privileges for role postgres in schema public revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema public revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema public revoke all on functions from anon, authenticated, public;

-- The Hub's database role: no login of its own; the Worker reaches it with a signed token (scripts/new-dash-key.mjs).
do $$ begin
  if not exists (select from pg_roles where rolname = 'coach_dash') then create role coach_dash nologin noinherit; end if;
end $$;
grant coach_dash to authenticator;
alter role coach_dash set statement_timeout = '10s';
grant usage on schema public to coach_dash;

-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

--
-- Name: a_correlations(integer, date, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.a_correlations(p_days integer DEFAULT 84, p_end date DEFAULT CURRENT_DATE, p_min_n integer DEFAULT 8) RETURNS TABLE(direction text, feature text, outcome text, n integer, pearson_r numeric, spearman_rho numeric, slope numeric, outcome_when_high numeric, outcome_when_low numeric, strength text, confidence text)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
with p as (
  select * from public.a_day_pairs where day > p_end - p_days and day <= p_end
),
f as (
  -- training features (all days; rest days count as zero load)
  select day, 'training_to_recovery' as direction, x.feature, x.v::numeric as v
  from p cross join lateral (values
    ('load', p.load), ('training_min', p.strength_min + p.run_min), ('strength_min', p.strength_min),
    ('hard_sets', p.hard_sets), ('tonnage_lb', p.tonnage_lb), ('main_sets', p.main_sets),
    ('run_min', p.run_min), ('miles', p.miles), ('run_trimp', p.run_trimp), ('run_z4_5_min', p.run_z4_5_min),
    ('acute_7d', p.acute_7d), ('acwr', p.acwr), ('monotony', p.monotony), ('strain', p.strain),
    ('session_rpe', p.session_rpe), ('energy_after', p.energy_after),
    ('session_start_h', p.start_h), ('hours_since_meal', p.hours_since_meal),
    ('fasted', case p.fed when 'fasted' then 1 when 'fed' then 0 end),
    ('at_gym', case when p.location is null then null when p.location = 'gym' then 1 else 0 end)
  ) x(feature, v)
  union all
  -- hard sets per movement pattern, on strength days only
  select p.day, 'training_to_recovery', 'hard_sets:' || k.pattern, coalesce((p.hard_sets_by_pattern ->> k.pattern)::numeric, 0)
  from p cross join (select distinct pattern from public.exercise_patterns where pattern <> 'warmup') k
  where p.strength_min > 0
  union all
  -- did this main lift appear today (1/0), on strength days only
  select p.day, 'training_to_recovery', 'did:' || k.lift,
         case when exists (select 1 from public.a_strength_sets s
                           where s.day = p.day and s.working and coalesce(s.lift_key, s.exercise_title) = k.lift) then 1 else 0 end
  from p cross join (select distinct coalesce(lift_key, title) as lift from public.exercise_patterns where is_main) k
  where p.strength_min > 0
  union all
  -- everyday life (all days)
  select day, 'life_to_recovery', x.feature, x.v::numeric
  from p cross join lateral (values
    ('steps', p.steps), ('stress_high_min', p.stress_high_min), ('recovery_high_min', p.recovery_high_min),
    ('other_activity_min', p.other_activity_min), ('sedentary_h', p.sedentary_h),
    ('bedtime_after', p.bedtime_after), ('sleep_h_after', p.sleep_h_after),
    ('trained', p.trained::int)
  ) x(feature, v)
  union all
  -- going-in state (training days only)
  select day, 'recovery_to_training', x.feature, x.v::numeric
  from p cross join lateral (values
    ('readiness_z_in', p.readiness_z_in), ('hrv_z_in', p.hrv_z_in), ('rhr_z_in', p.rhr_z_in),
    ('sleep_h_in', p.sleep_h_in), ('sleep_z_in', p.sleep_z_in), ('recovery_z_in', p.recovery_z_in),
    ('acute_7d_before', p.acute_7d - p.load)
  ) x(feature, v)
  where p.trained
),
o as (
  select day, d.direction, x.outcome, x.y::numeric as y
  from p cross join (values ('training_to_recovery'), ('life_to_recovery')) d(direction)
  cross join lateral (values
    ('hrv_z_after', p.hrv_z_after), ('rhr_z_after', p.rhr_z_after), ('sleep_z_after', p.sleep_z_after),
    ('readiness_z_after', p.readiness_z_after), ('recovery_z_after', p.recovery_z_after),
    ('temp_z_after', p.temp_z_after), ('deep_h_after', p.deep_h_after), ('latency_after', p.latency_after),
    ('recovery_z_2n', p.recovery_z_2n), ('post_hr_elevation', p.post_hr_elevation)
  ) x(outcome, y)
  union all
  select day, 'recovery_to_training', x.outcome, x.y::numeric
  from p cross join lateral (values
    ('session_rpe', p.session_rpe), ('avg_set_rpe', p.avg_set_rpe), ('energy_before', p.energy_before),
    ('energy_delta', p.energy_delta), ('perf_index', p.perf_index), ('flag_score', p.flag_score),
    ('run_m_per_beat', (select avg(m_per_beat) from public.a_runs r where r.day = p.day)),
    ('run_pace', (select avg(pace_min_per_mile) from public.a_runs r where r.day = p.day))
  ) x(outcome, y)
  where p.trained
),
j as (
  select f.direction, f.feature, o.outcome, f.v, o.y
  from f join o on o.day = f.day and o.direction = f.direction
  where f.v is not null and o.y is not null and not (f.direction = 'life_to_recovery' and f.feature = 'sleep_h_after' and o.outcome like 'sleep%')
),
rk as (
  select j.*,
         rank() over (partition by direction, feature, outcome order by v) +
           (count(*) over (partition by direction, feature, outcome, v) - 1) / 2.0 as rv,
         rank() over (partition by direction, feature, outcome order by y) +
           (count(*) over (partition by direction, feature, outcome, y) - 1) / 2.0 as ry,
         avg(v) over (partition by direction, feature, outcome) as v_mean
  from j
),
g as (
  select direction, feature, outcome, count(*)::int as n,
         round(corr(v, y)::numeric, 2)        as pearson_r,
         round(corr(rv, ry)::numeric, 2)      as spearman_rho,
         round(regr_slope(y, v)::numeric, 3)  as slope,
         round(avg(y) filter (where v >  v_mean)::numeric, 2) as outcome_when_high,
         round(avg(y) filter (where v <= v_mean)::numeric, 2) as outcome_when_low
  from rk group by 1, 2, 3
)
select g.*,
       case when spearman_rho is null then 'no variation'
            when abs(spearman_rho) < 0.1 then 'none'
            when abs(spearman_rho) < 0.3 then 'weak'
            when abs(spearman_rho) < 0.5 then 'moderate'
            else 'strong' end as strength,
       case when n < p_min_n then 'too few days'
            when abs(spearman_rho) >= 2 / sqrt(n) then 'likely real'
            else 'could be noise' end as confidence
from g
order by (n >= p_min_n) desc, abs(spearman_rho) desc nulls last;
$$;

--
-- Name: a_rehab_correlations(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.a_rehab_correlations(p_injury text) RETURNS TABLE(feature text, outcome text, n integer, r numeric, better_when_high numeric, better_when_low numeric)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  with d as (select * from a_rehab_response where injury_id = p_injury and (d_worst is not null or d_stiff is not null)),
  f(feature, v, row_date) as (
    select 'direct_share', direct_share, date from d union all
    select 'sets_total', sets_total::numeric, date from d union all
    select 'sessions', sessions::numeric, date from d union all
    select 'span_h', span_h, date from d union all
    select 'support_areas_hit_n', support_areas_hit_n::numeric, date from d union all
    select 'night_sleep_vs_mean_h', night_sleep_vs_mean_h, date from d union all
    select 'night_hrv_z', night_hrv_z, date from d union all
    select 'day_stress_min', day_stress_min::numeric, date from d),
  o(outcome, v, row_date) as (
    select 'd_worst (neg = better)', d_worst::numeric, date from d union all
    select 'd_stiff (neg = better)', d_stiff::numeric, date from d union all
    select 'd_range (pos = better)', d_range, date from d),
  j as (select f.feature, o.outcome, f.v as x, o.v as y from f join o using (row_date) where f.v is not null and o.v is not null),
  med as (select feature, percentile_cont(0.5) within group (order by x) as mx from (select distinct feature, x from j) z group by feature)
  select j.feature, j.outcome, count(*)::int, round(corr(j.x, j.y)::numeric, 2),
    round(avg(j.y) filter (where j.x > med.mx), 2), round(avg(j.y) filter (where j.x <= med.mx), 2)
  from j join med using (feature) group by j.feature, j.outcome order by j.outcome, j.feature
$$;

--
-- Name: a_scoreboard(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.a_scoreboard(p_end date DEFAULT CURRENT_DATE) RETURNS TABLE(sort integer, grp text, metric text, label text, unit text, direction text, past7 numeric, mean90 numeric, sd90 numeric, pct numeric, z numeric, range_lo numeric, range_hi numeric, verdict text, tone text, past_days integer, base_windows integer, period_start date, period_end date, base_start date, base_end date)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
with meta(sort, grp, metric, label, unit, direction) as (values
  (1, 'Recovery',      'readiness',  'Readiness',           'score', 'higher'),
  (2, 'Recovery',      'hrv',        'HRV',                 'ms',    'higher'),
  (3, 'Recovery',      'rhr',        'Resting heart rate',  'bpm',   'lower'),
  (4, 'Recovery',      'sleep_h',    'Sleep',               'h',     'higher'),
  (5, 'Training',      'load',       'Training load',       'load',  'neutral'),
  (6, 'Everyday life', 'stress_h',   'Cumulative stress',         'h',     'lower'),
  (7, 'Everyday life', 'bedtime_sd', 'Bedtime consistency', 'min',   'lower')
),
d as (
  select c.day::date as day, r.readiness::numeric as readiness, r.hrv, r.rhr, r.sleep_h,
         r.stress_high_min / 60.0 as stress_h, r.bedtime_h_after_6pm as bt,
         case when c.day::date <= (select max(day) from public.a_daily_recovery) then coalesce(t.load, 0) end as load
  from generate_series(p_end - 96, p_end, interval '1 day') c(day)
  left join public.a_daily_recovery r on r.day = c.day::date
  left join public.a_daily_training t on t.day = c.day::date
),
long as (
  select d.day, m.metric, m.v::numeric as v
  from d cross join lateral (values ('readiness', d.readiness), ('hrv', d.hrv), ('rhr', d.rhr), ('sleep_h', d.sleep_h),
                                    ('load', d.load), ('stress_h', d.stress_h), ('bedtime_sd', d.bt)) m(metric, v)
),
roll as (
  select day, metric, count(v) over x as n,
         case metric when 'bedtime_sd' then stddev_pop(v) over x * 60
                     when 'load'       then sum(v) over x
                     else avg(v) over x end as val
  from long
  window x as (partition by metric order by day rows between 6 preceding and current row)
),
cur  as (select metric, val, n from roll where day = p_end),
base as (select metric, avg(val) as mu, stddev_samp(val) as sd, count(*) as nb
         from roll where day between p_end - 90 and p_end - 7 and n >= 4 group by metric),
s as (
  select m.*, c.val, c.n, b.mu, b.sd, b.nb,
         (c.val - b.mu) / nullif(b.sd, 0) as zr
  from meta m left join cur c using (metric) left join base b using (metric)
),
o as (select s.*, case when direction = 'lower' then -zr else zr end as zo from s)
select sort, grp, metric, label, unit, direction,
       round(val, 2), round(mu, 2), round(sd, 2),
       round((val - mu) / nullif(mu, 0) * 100, 1),
       round(zo, 2),
       round(greatest(case when metric in ('load','bedtime_sd') then 0 end, mu - sd), 2),
       round(mu + sd, 2),
       case when coalesce(n, 0) < 4 or nb is null or nb < 14 then 'Not enough data'
            when direction = 'neutral' then
              case when zo >= 1 then 'Well above usual' when zo >= 0.5 then 'Above usual, inside your range'
                   when zo > -0.5 then 'About your usual' when zo > -1 then 'Below usual, inside your range'
                   else 'Well below usual' end
            when metric = 'bedtime_sd' and zo >= 0.5 then 'Steadier than usual'
            when zo >= 1    then 'Better than normal'
            when zo >= 0.5  then 'Slightly better than normal'
            when zo > -0.5  then 'Normal'
            when zo > -1    then 'Slightly worse than normal'
            when zo > -2    then 'Worse than normal'
            else 'Much worse than normal' end,
       case when coalesce(n, 0) < 4 or nb is null or nb < 14 or direction = 'neutral' then 'normal'
            when zo >= 0.5 then 'good' when zo > -0.5 then 'normal' when zo > -1 then 'watch' else 'bad' end,
       coalesce(n, 0)::int, coalesce(nb, 0)::int,
       p_end - 6, p_end, p_end - 96, p_end - 7
from o order by sort;
$$;

--
-- Name: a_seasonal_compare(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.a_seasonal_compare(p_end date DEFAULT CURRENT_DATE) RETURNS TABLE(metric text, better text, window_days integer, this_year numeric, last_year numeric, two_years_ago numeric, vs_last_year numeric, this_vs_prior90 numeric, last_vs_prior90 numeric, season_adjusted numeric, n_this integer, n_last integer)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
with m(metric, better) as (values
  ('hrv','higher'),('rhr','lower'),('readiness','higher'),('sleep_h','higher'),
  ('bedtime_h_after_6pm','lower'),('stress_high_min','lower'),('mod_high_activity_min','higher')),
w(window_days) as (values (7),(28)),
d as (
  select day, 'hrv' metric, hrv::numeric v from a_daily_recovery
  union all select day, 'rhr', rhr::numeric from a_daily_recovery
  union all select day, 'readiness', readiness::numeric from a_daily_recovery
  union all select day, 'sleep_h', sleep_h::numeric from a_daily_recovery
  union all select day, 'bedtime_h_after_6pm', bedtime_h_after_6pm::numeric from a_daily_recovery
  union all select day, 'stress_high_min', stress_high_min::numeric from a_daily_recovery
  union all select day, 'mod_high_activity_min', mod_high_activity_min::numeric from a_daily_recovery
),
calc as (
  select m.metric, m.better, w.window_days,
    avg(v) filter (where day >  p_end - w.window_days and day <= p_end) ty,
    count(v) filter (where day >  p_end - w.window_days and day <= p_end) n_ty,
    avg(v) filter (where day >  p_end - 364 - w.window_days and day <= p_end - 364) ly,
    count(v) filter (where day >  p_end - 364 - w.window_days and day <= p_end - 364) n_ly,
    avg(v) filter (where day >  p_end - 728 - w.window_days and day <= p_end - 728) ly2,
    avg(v) filter (where day >  p_end - w.window_days - 90 and day <= p_end - w.window_days) ty_base,
    avg(v) filter (where day >  p_end - 364 - w.window_days - 90 and day <= p_end - 364 - w.window_days) ly_base
  from m cross join w join d on d.metric = m.metric
  group by 1,2,3
)
select metric, better, window_days,
  round(ty,1), round(ly,1), round(ly2,1),
  round(ty - ly,1),
  round(ty - ty_base,1),
  round(ly - ly_base,1),
  round(case when better = 'higher' then 1 else -1 end * ((ty - ty_base) - (ly - ly_base)),1),
  n_ty::int, n_ly::int
from calc
order by window_days, array_position(array['hrv','rhr','readiness','sleep_h','bedtime_h_after_6pm','stress_high_min','mod_high_activity_min'], metric);
$$;

--
-- Name: backup_restore_check(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_restore_check(p_table text, p_rows jsonb) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $_$
declare
  restored bigint;
  live bigint;
  only_backup bigint;
  only_live bigint;
begin
  if p_table not in (select public.backup_tables()) then
    raise exception 'not a backup table: %', p_table;
  end if;
  drop table if exists pg_temp._restore_check;
  execute format('create temp table _restore_check (like public.%I) on commit drop', p_table);
  execute format('insert into _restore_check select * from jsonb_populate_recordset(null::public.%I, $1)', p_table) using p_rows;
  select count(*) into restored from _restore_check;
  execute format('select count(*) from public.%I', p_table) into live;
  execute format('select count(*) from (select to_jsonb(r) from _restore_check r except select to_jsonb(l) from public.%I l) x', p_table) into only_backup;
  execute format('select count(*) from (select to_jsonb(l) from public.%I l except select to_jsonb(r) from _restore_check r) x', p_table) into only_live;
  drop table _restore_check;
  return jsonb_build_object(
    'table', p_table, 'backup_rows', jsonb_array_length(p_rows), 'restored_rows', restored,
    'live_rows', live, 'only_in_backup', only_backup, 'only_in_live', only_live
  );
end;
$_$;

--
-- Name: backup_table(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_table(p_table text) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public'
    AS $$
declare
  out jsonb;
begin
  if p_table not in (select public.backup_tables()) then
    raise exception 'not a backup table: %', p_table;
  end if;
  execute format('select coalesce(jsonb_agg(to_jsonb(t)), ''[]''::jsonb) from public.%I t', p_table) into out;
  return out;
end;
$$;

--
-- Name: backup_tables(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.backup_tables() RETURNS SETOF text
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select c.relname::text
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind = 'r'
    and c.relname not in (
      'oura_heartrate', 'oura_documents',                       -- Oura API (3 years re-pullable)
      'garmin_activities', 'garmin_streams',                    -- Garmin API
      'hevy_workouts', 'hevy_sets', 'hevy_exercise_templates'   -- Hevy API
    )
  order by 1;
$$;

--
-- Name: dash_actor(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_actor() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case when coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'coach_dash'
              then 'athlete' else 'claude' end;
$$;

--
-- Name: dash_card_week(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_card_week(p_week_start date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select jsonb_build_object(
    'plan', (select jsonb_build_object('status', w.status, 'created_by', w.created_by, 'updated_at', w.updated_at,
                                       'pushed_at', w.pushed_at, 'approved_at', w.approved_at, 'sessions', w.sessions)
             from weekly_plans w where w.week_start = p_week_start and jsonb_typeof(w.sessions) = 'array' and jsonb_array_length(w.sessions) > 0),
    'feedback', coalesce((select jsonb_agg(jsonb_build_object(
        'cardId', f.card_id, 'date', f.date, 'variant', f.variant, 'rpe', f.rpe, 'energyBefore', f.energy_before,
        'energyAfter', f.energy_after, 'bodyFlags', f.body_flags, 'flagRegion', f.flag_region, 'flagScore', f.flag_score,
        'fed', f.fed, 'fedSize', f.fed_size, 'lastMealTime', to_char(f.last_meal_time, 'HH24:MI'), 'lastMealDay', f.last_meal_day,
        'location', f.location, 'startTime', to_char(f.start_time, 'HH24:MI'), 'notes', f.notes, 'savedAt', f.saved_at,
        'source', f.source) order by f.date)
      from card_feedback f where f.date between p_week_start and p_week_start + 6), '[]'::jsonb));
$$;

--
-- Name: dash_check_spec(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_check_spec(p_kind text, p_spec jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  s jsonb := coalesce(p_spec, '{}'::jsonb);
  k text;
  allowed text[];
  i int;
begin
  if jsonb_typeof(s) <> 'object' then raise exception 'spec must be an object'; end if;
  allowed := case p_kind
    when 'kpi'          then array['metric','stat','compare','higher_better']
    when 'trend'        then array['metric','days','avg7']
    when 'forecast'     then array['metric','days','horizon']
    when 'scatter'      then array['x','y','lag','days']
    when 'link'         then array['x','y','lag','days']
    when 'rank'         then array['target','days','detrend','max_lag','groups']
    when 'before_after' then array['metric','tag','split','days_each']
    when 'note'         then array['text']
    when 'matrix'       then array['metrics','days','detrend']
  end;
  if allowed is null then raise exception 'unknown widget kind %', p_kind; end if;
  for k in select jsonb_object_keys(s) loop
    if not k = any(allowed) then raise exception 'unknown field % for %', k, p_kind; end if;
  end loop;

  foreach k in array array['metric','x','y','target'] loop
    if k = any(allowed) then
      if not public.dash_metric_ok(s ->> k) then raise exception 'unknown metric in %', k; end if;
    end if;
  end loop;

  if 'days' = any(allowed) then
    i := coalesce((s ->> 'days')::int, case p_kind when 'trend' then 90 when 'forecast' then 60 else 365 end);
    if i not between 14 and 1100 then raise exception 'days out of range'; end if;
    s := s || jsonb_build_object('days', i);
  end if;
  if p_kind = 'forecast' then
    i := coalesce((s ->> 'horizon')::int, 14);
    if i not between 1 and 60 then raise exception 'horizon out of range'; end if;
    s := s || jsonb_build_object('horizon', i);
  end if;
  if p_kind = 'scatter' then
    i := coalesce((s ->> 'lag')::int, 0);
    if i not between 0 and 3 then raise exception 'lag out of range'; end if;
    s := s || jsonb_build_object('lag', i);
  end if;
  if p_kind = 'link' then
    i := coalesce((s ->> 'lag')::int, 1);
    if i not in (0, 1, 7) then raise exception 'lag must be 0, 1 or 7'; end if;
    s := s || jsonb_build_object('lag', i);
  end if;
  if p_kind = 'rank' then
    i := coalesce((s ->> 'max_lag')::int, 3);
    if i not between 0 and 3 then raise exception 'max_lag out of range'; end if;
    s := s || jsonb_build_object('max_lag', i);
    if s ? 'groups' then
      if jsonb_typeof(s -> 'groups') <> 'array' or exists (
        select 1 from jsonb_array_elements_text(s -> 'groups') g
         where not exists (select 1 from public.metric_catalog c where c.grp = g)) then
        raise exception 'unknown group';
      end if;
    end if;
  end if;
  if p_kind in ('lag','rank','matrix') then
    s := s || jsonb_build_object('detrend', coalesce((s ->> 'detrend')::boolean, true));
  end if;
  if p_kind = 'trend' then
    s := s || jsonb_build_object('avg7', coalesce((s ->> 'avg7')::boolean, true));
  end if;
  if p_kind = 'kpi' then
    s := s || jsonb_build_object('stat', coalesce(s ->> 'stat', 'avg7'), 'compare', coalesce(s ->> 'compare', 'normal90'));
    if not (s ->> 'stat') = any(array['avg7','avg28','sum7','sum28','latest']) then raise exception 'unknown stat'; end if;
    if not (s ->> 'compare') = any(array['normal90','lastyear']) then raise exception 'unknown compare'; end if;
    if s ? 'higher_better' and jsonb_typeof(s -> 'higher_better') not in ('boolean','null') then raise exception 'higher_better must be true, false or null'; end if;
  end if;
  if p_kind = 'before_after' then
    if (s ? 'tag') = (s ? 'split') then raise exception 'give a tag or a split date, not both'; end if;
    if s ? 'tag' and not exists (select 1 from public.tags where tag = s ->> 'tag') then raise exception 'unknown tag'; end if;
    if s ? 'split' then perform (s ->> 'split')::date; end if;
    i := coalesce((s ->> 'days_each')::int, 28);
    if i not between 7 and 180 then raise exception 'days_each out of range'; end if;
    s := s || jsonb_build_object('days_each', i);
  end if;
  if p_kind = 'note' then
    if length(coalesce(s ->> 'text', '')) not between 1 and 2000 then raise exception 'note text 1-2000 characters'; end if;
  end if;
  if p_kind = 'matrix' then
    if jsonb_typeof(s -> 'metrics') is distinct from 'array'
       or jsonb_array_length(s -> 'metrics') not between 3 and 8 then
      raise exception 'pick 3 to 8 metrics';
    end if;
    if exists (select 1 from jsonb_array_elements(s -> 'metrics') m
                where jsonb_typeof(m) <> 'string' or not public.dash_metric_ok(m #>> '{}')) then
      raise exception 'unknown metric in metrics';
    end if;
    if (select count(distinct m) from jsonb_array_elements_text(s -> 'metrics') m) <> jsonb_array_length(s -> 'metrics') then
      raise exception 'each metric once';
    end if;
  end if;
  return s;
end $$;

--
-- Name: dash_daily(date, date, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_daily(p_from date, p_to date, p_metrics text[]) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if p_metrics is null or cardinality(p_metrics) = 0 or cardinality(p_metrics) > 16 then raise exception 'pick 1 to 16 metrics'; end if;
  if p_to - p_from > 1100 then raise exception 'range too long'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('day', d.day, 'v', d.v) order by d.day desc), '[]'::jsonb) from (
    select m.day, jsonb_object_agg(m.metric, m.value) v
    from metric_daily m
    where m.metric = any (p_metrics) and m.day between p_from and p_to
    group by m.day) d);
end $$;

--
-- Name: dash_day(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_day(p_day date) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'day', p_day,
    'metrics', coalesce((
      select jsonb_agg(jsonb_build_object('metric', c.key, 'name', c.name, 'grp', c.grp, 'unit', c.unit,
                       'decimals', c.decimals, 'higher_better', c.higher_better, 'value', m.value,
                       'normal', b.mean, 'sd', b.sd, 'n', b.n) order by c.sort)
        from public.metric_catalog c
        join public.metric_daily m on m.metric = c.key and m.day = p_day
        cross join lateral (select round(avg(x.value), 3) mean, round(stddev_samp(x.value), 3) sd, count(x.value)::int n
                              from public.metric_daily x
                             where x.metric = c.key and x.day between p_day - 90 and p_day - 1) b
       where c.active and m.value is not null), '[]'::jsonb),
    'tags', coalesce((select jsonb_agg(distinct d.tag) from public.a_tag_days d
                       join public.tags t on t.id = d.tag_id
                      where d.day = p_day and not t.ongoing), '[]'::jsonb),
    'ongoing', coalesce((select jsonb_agg(jsonb_build_object('tag', t.tag, 'since', coalesce(t.effect_start, t.start_day)) order by coalesce(t.effect_start, t.start_day))
                          from public.tags t
                         where t.ongoing and coalesce(t.effect_start, t.start_day) <= p_day
                           and (t.end_day is null or t.end_day >= p_day)), '[]'::jsonb));
$$;

--
-- Name: dash_discover(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_discover(p jsonb DEFAULT '{}'::jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare c record; last_y text; total int; left_ int;
begin
  select y into last_y from public.discover_seen order by last_at desc limit 1;
  select count(*) into total from public.discover_candidates;
  select d.*, s.verdict sv, s.last_at sl into c
    from public.discover_candidates d
    left join public.discover_seen s on s.x = d.x and s.y = d.target and s.lag = d.lag
   where s.verdict is distinct from 'useless'
   order by (s.verdict is not null), s.last_at nulls first,
            d.score * case when d.target = last_y then 0.7 else 1 end desc
   limit 1;
  if not found then return jsonb_build_object('found', false, 'total', total); end if;
  insert into public.discover_seen (x, y, lag) values (c.x, c.target, c.lag)
  on conflict (x, y, lag) do update set times = discover_seen.times + 1, last_at = now(),
    verdict = case when discover_seen.verdict = 'saved' then 'saved' else 'shown' end;
  select count(*) into left_ from public.discover_candidates d
   where not exists (select 1 from public.discover_seen s where s.x = d.x and s.y = d.target and s.lag = d.lag);
  return jsonb_build_object('found', true, 'total', total, 'unseen', left_, 'repeat', c.sv is not null,
    'x', c.x, 'y', c.target, 'lag', c.lag, 'n', c.n, 'n_eff', c.n_eff, 'rho', c.rho, 'q', c.q, 'tested', c.tested,
    'rho_a', c.rho_a, 'n_a', c.n_a, 'rho_b', c.rho_b, 'n_b', c.n_b, 'rho_recent', c.rho_recent, 'n_recent', c.n_recent,
    'control', c.control, 'rho_partial', c.rho_partial, 'effect', c.effect, 'score', c.score, 'computed_at', c.computed_at);
end $$;

--
-- Name: dash_discover_card(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_discover_card(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
#variable_conflict use_variable
declare x text := p->>'x'; y text := p->>'y'; lag_ int; win text := coalesce(p->>'window', 'all');
        today date := (now() at time zone '__TIMEZONE__')::date; st date; rho_w numeric; n_w int; card jsonb; sc record;
        era date := (select start_day from public.tags where category = 'era' order by start_day desc limit 1);
begin
  if coalesce(p->>'lag', '') !~ '^(0|1|7)$' then raise exception 'lag must be 0, 1 or 7'; end if;
  lag_ := (p->>'lag')::int;
  if win not in ('era', '6m', '1y', 'all') then raise exception 'window must be era, 6m, 1y or all'; end if;
  if not exists (select 1 from public.discover_cards where discover_cards.x = p->>'x' and discover_cards.y = p->>'y' and kind <> 'event') then
    raise exception 'unknown link';
  end if;
  st := case win when 'era' then era when '6m' then today - 182 when '1y' then today - 365 else date '2023-01-01' end;
  if lag_ = 7 then
    select r.rho, r.n into rho_w, n_w from public.discover_roll_core(array[x], y, today - greatest(st, date '2023-01-01') + 1, today) r limit 1;
  else
    select r.rho, r.n into rho_w, n_w from public.m_corr(x, y, today - greatest(st, date '2023-01-01') + 1, today, lag_, true, null, null) r limit 1;
  end if;
  card := public.discover_card_finish(public.discover_card_build(x, y, lag_, coalesce(rho_w, 0), rho_w, coalesce(n_w, 0), st));
  select * into sc from public.discover_candidates c where c.x = p->>'x' and c.target = p->>'y' and c.lag = lag_;
  return card || jsonb_build_object('window', win, 'custom', true, 'rho_win', round(rho_w, 3), 'n_win', n_w,
    'rho', coalesce(sc.rho, round(rho_w, 3)), 'q', sc.q, 'tested', sc.tested, 'n_scan', sc.n, 'n_eff', sc.n_eff,
    'rho_a', sc.rho_a, 'rho_b', sc.rho_b, 'rho_recent', sc.rho_recent, 'n_recent', sc.n_recent,
    'ctrl', public.discover_control(x), 'id', x || '|' || y || '|' || lag_);
end $_$;

--
-- Name: dash_discover_feed(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_discover_feed() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'computed_at', (select max(computed_at) from public.discover_cards),
    'cards', coalesce((select jsonb_agg(d.card || jsonb_build_object('id', d.id, 'ctrl', d.ctrl, 'related', d.related, 'rank', round(d.rank, 3),
                 'verdict', s.verdict) order by d.rank desc)
        from public.discover_cards d left join public.discover_seen s on s.x = d.x and s.y = d.y and s.lag = d.lag
       where d.status = 'show' and s.verdict is distinct from 'useless'), '[]'::jsonb),
    'hidden', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'x', d.x, 'y', d.y, 'lag', d.lag, 'rule', d.rule, 'why', d.why) order by d.rule, d.rank desc)
        from public.discover_cards d where d.status = 'hidden' and d.rule <> 'Same link, other timing'), '[]'::jsonb),
    'useless', (select count(*) from public.discover_cards d join public.discover_seen s on s.x = d.x and s.y = d.y and s.lag = d.lag
                 where d.status = 'show' and s.verdict = 'useless'))
$$;

--
-- Name: dash_discover_feedback(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_discover_feedback(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v text := p->>'verdict';
begin
  if v not in ('useless', 'saved', 'shown') then raise exception 'verdict must be useless, saved or shown'; end if;
  if not exists (select 1 from public.discover_cards where x = p->>'x' and y = p->>'y' and lag = (p->>'lag')::int) then
    raise exception 'unknown link';
  end if;
  insert into public.discover_seen (x, y, lag, verdict) values (p->>'x', p->>'y', (p->>'lag')::int, v)
  on conflict (x, y, lag) do update set verdict = excluded.verdict, last_at = now(), times = discover_seen.times + 1;
  return jsonb_build_object('ok', true);
end $$;

--
-- Name: dash_experiment_cancel(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_experiment_cancel(p_id bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update public.discover_experiments set status = 'cancelled' where id = p_id and status = 'running';
  if not found then raise exception 'no running test with that id'; end if;
  return jsonb_build_object('ok', true);
end $$;

--
-- Name: dash_experiment_start(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_experiment_start(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
declare today date := (now() at time zone '__TIMEZONE__')::date; st date; id_ bigint;
begin
  if not exists (select 1 from public.metric_catalog where key = p->>'x') or not exists (select 1 from public.metric_catalog where key = p->>'y') then
    raise exception 'unknown metric';
  end if;
  if public.discover_control(p->>'x') = 'no' then raise exception 'that is not something you can change'; end if;
  if coalesce(p->>'op', '') not in ('lt', 'ge') then raise exception 'op must be lt or ge'; end if;
  if (p->>'value') is null or (p->>'value') !~ '^-?[0-9]+(\.[0-9]+)?$' then raise exception 'value must be a number'; end if;
  if coalesce((p->>'days')::int, 0) not in (7, 14, 21) then raise exception 'days must be 7, 14 or 21'; end if;
  if (select count(*) from public.discover_experiments where status = 'running' and start_day + days + 2 > today) >= 3 then
    raise exception 'three tests are already running';
  end if;
  st := coalesce((p->>'start')::date, today);
  if st < today or st > today + 14 then raise exception 'start must be today or within two weeks'; end if;
  insert into public.discover_experiments (x, y, lag, op, value, title, start_day, days)
  values (p->>'x', p->>'y', least(coalesce((p->>'lag')::int, 0), 1), p->>'op', (p->>'value')::numeric, left(p->>'title', 140), st, (p->>'days')::int)
  returning id into id_;
  return jsonb_build_object('ok', true, 'id', id_);
end $_$;

--
-- Name: dash_experiments(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_experiments() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with ex as (
    select e.*, (now() at time zone '__TIMEZONE__')::date today from public.discover_experiments e
     where e.status = 'running' and e.start_day + e.days + 30 >= (now() at time zone '__TIMEZONE__')::date
  ), dd as (
    select ex.id, g::date as day,
           (select value from public.metric_daily m where m.metric = ex.x and m.day = g::date) xv,
           (select value from public.metric_daily m where m.metric = ex.y and m.day = g::date + ex.lag) yv
      from ex, generate_series(ex.start_day, ex.start_day + ex.days - 1, interval '1 day') g
  ), dk as (
    select dd.*, case when dd.xv is null then null when ex.op = 'lt' then dd.xv < ex.value else dd.xv >= ex.value end hit
      from dd join ex using (id)
  ), base as (
    select ex.id,
           avg(m.value) filter (where m.day between ex.start_day + ex.lag - 14 and ex.start_day + ex.lag - 1) b_now,
           count(m.value) filter (where m.day between ex.start_day + ex.lag - 14 and ex.start_day + ex.lag - 1) nb_now,
           avg(m.value) filter (where m.day between ex.start_day + ex.lag - 14 - 364 and ex.start_day + ex.lag - 1 - 364) b_ly,
           avg(m.value) filter (where m.day between ex.start_day + ex.lag - 364 and ex.start_day + ex.lag + ex.days - 1 - 364) t_ly
      from ex join public.metric_daily m on m.metric = ex.y and m.day between ex.start_day + ex.lag - 14 - 364 and ex.start_day + ex.lag + ex.days
     group by ex.id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', ex.id, 'x', ex.x, 'y', ex.y, 'lag', ex.lag, 'op', ex.op, 'value', ex.value, 'title', ex.title,
      'start', ex.start_day, 'days', ex.days, 'end', ex.start_day + ex.days - 1,
      'done', (select max(day) from dk where dk.id = ex.id and yv is not null) >= ex.start_day + ex.days - 1,
      'min_eff', coalesce((select min_diff from public.discover_min_effect where metric = ex.y), (select 0.3 * stddev(value) from public.metric_daily where metric = ex.y)),
      'log', (select jsonb_agg(jsonb_build_object('day', day, 'x', round(xv::numeric, 3), 'y', round(yv::numeric, 3), 'hit', hit) order by day) from dk where dk.id = ex.id),
      'hits', (select count(*) filter (where hit) from dk where dk.id = ex.id),
      'test', (select round(avg(yv)::numeric, 3) from dk where dk.id = ex.id and hit and yv is not null),
      'n_test', (select count(*) from dk where dk.id = ex.id and hit and yv is not null),
      'base', round(b.b_now::numeric, 3), 'n_base', b.nb_now,
      'season', round((b.t_ly - b.b_ly)::numeric, 3)
    ) order by ex.start_day desc), '[]'::jsonb)
    from ex left join base b using (id)
$$;

--
-- Name: dash_health(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_health() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'sources', (select jsonb_agg(jsonb_build_object('source', s.source, 'last_day', s.last_day) order by s.source)
                  from (select c.source, max(m.day) last_day
                          from public.metric_daily m join public.metric_catalog c on c.key = m.metric
                         where m.value is not null and not c.zero_fill
                         group by c.source) s),
    'jobs', (select jsonb_agg(jsonb_build_object('job', j.job, 'last_ok', j.last_ok, 'last_fail', j.last_fail,
                                                 'fails_24h', j.fails_24h) order by j.job)
               from (select job,
                            max(finished_at) filter (where ok) last_ok,
                            max(coalesce(finished_at, started_at)) filter (where not ok) last_fail,
                            count(*) filter (where not ok and started_at > now() - interval '24 hours')::int fails_24h
                       from public.sync_log
                      where started_at > now() - interval '30 days'
                        and job in ('oura_morning','oura_refresh','oura_heartrate','garmin_daily','garmin_sweep',
                                    'garmin_morning','hevy_sync','hevy_webhook','metric_refresh','backup','access_watch')
                      group by job) j),
    'cache', (select jsonb_build_object('refreshed_at', finished_at, 'rows', rows)
                from public.sync_log where job = 'metric_refresh' and ok order by finished_at desc limit 1));
$$;

--
-- Name: dash_insights(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_insights() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'updated_at', (select greatest(max(updated_at), max(chart_at)) from insight_cards where active),
    'cards', coalesce((select jsonb_agg(jsonb_build_object('slug', slug, 'mode', mode, 'horizon', horizon, 'title', title,
                 'what', what, 'action', action, 'sure', sure, 'sure_why', sure_why, 'caveat', caveat, 'chart', chart,
                 'updated_at', greatest(updated_at, chart_at)) order by rank, slug)
               from insight_cards where active), '[]'::jsonb))
$$;

--
-- Name: dash_lags(text, text, integer, date, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_lags(p_x text, p_y text, p_days integer DEFAULT 365, p_end date DEFAULT NULL::date, p_detrend boolean DEFAULT true) RETURNS TABLE(lag integer, n integer, n_eff numeric, rho numeric, ci_lo numeric, ci_hi numeric, p numeric, q numeric, verdict text)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with r as (
    select c.lag, c.n, c.n_eff, c.rho, c.ci_lo, c.ci_hi, c.p
      from generate_series(0, 3) l
      cross join lateral public.m_corr(p_x, p_y, least(greatest(p_days, 30), 1100), p_end, l, p_detrend, null, null) c),
  q as (
    select r.*, least(1, min(r.p * 4.0 / rk) over (order by r.p desc rows between unbounded preceding and current row)) qv
      from (select r.*, rank() over (order by r.p) rk from r) r)
  select q.lag, q.n, q.n_eff, q.rho, q.ci_lo, q.ci_hi, q.p, round(q.qv, 4),
         case when q.n < 30 then 'too early to say'
              when q.qv < .05 and abs(q.rho) >= .3 then 'strict'
              when q.qv < .05 then 'possible'
              else 'no link' end
    from q order by q.lag;
$$;

--
-- Name: dash_link(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_link(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare x text := p->>'x'; y text := p->>'y'; lg int := coalesce((p->>'lag')::int, 1);
  d int := coalesce((p->>'days')::int, 365); e date := (p->>'end')::date;
begin
  if not public.dash_metric_ok(x) or not public.dash_metric_ok(y) then raise exception 'unknown metric'; end if;
  if lg not in (0, 1, 7) then raise exception 'lag must be 0, 1 or 7'; end if;
  if d not between 14 and 1100 then raise exception 'days out of range'; end if;
  if e is null then select max(day) into e from public.metric_daily where metric = y; end if;
  return public.discover_bins(x, y, lg, e - d + 1, e);
end $$;

--
-- Name: dash_list(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_list() RETURNS TABLE(id bigint, slug text, name text, grp text, sort integer, pinned boolean, widgets integer)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select d.id, d.slug, d.name, d.grp, d.sort, d.pinned,
         (select count(*)::int from public.dash_placements p where p.dashboard_id = d.id)
    from public.dash_dashboards d
   where d.deleted_at is null
   order by d.pinned desc, d.grp, d.sort, d.name;
$$;

--
-- Name: dash_load(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_load(p_slug text) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'id', d.id, 'slug', d.slug, 'name', d.name, 'grp', d.grp, 'pinned', d.pinned,
    'widgets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', w.id, 'kind', w.kind, 'title', w.title, 'spec', w.spec, 'version', w.version,
               'updated_by', w.updated_by, 'updated_at', w.updated_at,
               'section', p.section, 'pos', p.pos, 'w', p.w, 'h', p.h, 'phone_pos', p.phone_pos)
             order by p.section desc, p.pos)
        from public.dash_placements p join public.dash_widgets w on w.id = p.widget_id
       where p.dashboard_id = d.id and w.deleted_at is null), '[]'::jsonb))
    from public.dash_dashboards d
   where d.slug = p_slug and d.deleted_at is null;
$$;

--
-- Name: dash_marks(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_marks() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(m order by m->>'from', m->>'kind'), '[]'::jsonb) from (
    -- phases (one band per run of weeks in the same phase)
    select jsonb_build_object('kind', 'phase', 'from', min(week_start), 'to', max(week_start) + 6,
             'label', phase, 'note', 'Cycle ' || min(cycle) || ', weeks ' || min(week) || '-' || max(week)) m
    from (select *, week - row_number() over (partition by cycle, phase order by week) g from plan_weeks) p
    group by cycle, phase, g
    union all
    select jsonb_build_object('kind', kind, 'from', week_start, 'to', week_start + 6,
             'label', case kind when 'test' then 'Test week' when 'deload' then 'Deload' when 'taper' then 'Taper' else 'Intro week' end,
             'note', 'Week ' || week || ': ' || coalesce(theme, ''))
    from plan_weeks where kind <> 'train'
    union all
    select jsonb_build_object('kind', coalesce(category, 'life'), 'from', start_day,
             'to', coalesce(end_day, case when ongoing then (now() at time zone '__TIMEZONE__')::date else start_day end),
             'label', tag, 'note', null)
    from tags
  ) x;
$$;

--
-- Name: dash_metric_ok(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_metric_ok(p_key text) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.metric_catalog where key = p_key and active);
$$;

--
-- Name: dash_pairs(text, text, integer, integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_pairs(p_x text, p_y text, p_lag integer DEFAULT 0, p_days integer DEFAULT 365, p_end date DEFAULT NULL::date) RETURNS TABLE(day date, x numeric, y numeric, tagged boolean)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with e as (select coalesce(p_end, (select max(day) from public.metric_daily where metric = p_y)) d)
  select a.day, a.value, b.value, exists (select 1 from public.a_tag_days t where t.day = b.day)
    from public.metric_daily a
    join public.metric_daily b on b.metric = p_y and b.day = a.day + least(greatest(p_lag, 0), 3), e
   where a.metric = p_x and b.day between e.d - least(greatest(p_days, 14), 1100) + 1 and e.d
     and a.value is not null and b.value is not null
   order by a.day;
$$;

--
-- Name: dash_place_widget(text, bigint, integer, integer, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_place_widget(p_slug text, p_widget bigint, p_pos integer, p_w integer, p_h integer, p_phone_pos integer) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_dash bigint; v_kind text;
begin
  select id into v_dash from public.dash_dashboards where slug = p_slug and deleted_at is null;
  select kind into v_kind from public.dash_widgets where id = p_widget;
  if v_dash is null or v_kind is null then return false; end if;
  update public.dash_widgets set deleted_at = null where id = p_widget;
  insert into public.dash_placements (dashboard_id, widget_id, section, pos, w, h, phone_pos)
  values (v_dash, p_widget, case when v_kind = 'kpi' then 'kpi' else 'chart' end,
          least(greatest(p_pos, 0), 1000),
          case when v_kind = 'kpi' then 3 else least(greatest(p_w, 2), 12) end,
          case when v_kind = 'kpi' then 1 else least(greatest(p_h, 1), 6) end,
          least(greatest(p_phone_pos, 0), 1000))
  on conflict (dashboard_id, widget_id) do nothing;
  return true;
end $$;

--
-- Name: dash_prs(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_prs(p_from date, p_to date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  with s as (
    select exercise_title ex, pattern, is_main, lift_key, day, weight_lb, load_lb, reps, rpe, e1rm_lb
    from a_strength_sets where working and load_lb > 0 and reps > 0
  ), best as (
    select ex, max(pattern) pattern, bool_or(is_main) is_main, count(*) sets, max(day) last_day,
      (array_agg(jsonb_build_object('v', round(e1rm_lb), 'day', day, 'set', round(weight_lb) || 'x' || reps || ' @' || rpe)
                 order by e1rm_lb desc, day) filter (where rpe >= 8 and e1rm_lb is not null))[1] e1rm,
      (array_agg(jsonb_build_object('v', round(load_lb), 'day', day, 'set', round(weight_lb) || 'x' || reps || coalesce(' @' || rpe, '')) order by load_lb desc, reps desc, day))[1] heaviest,
      (array_agg(jsonb_build_object('v', round(load_lb), 'day', day) order by load_lb desc, day) filter (where reps >= 3))[1] r3,
      (array_agg(jsonb_build_object('v', round(load_lb), 'day', day) order by load_lb desc, day) filter (where reps >= 5))[1] r5,
      (array_agg(jsonb_build_object('v', round(load_lb), 'day', day) order by load_lb desc, day) filter (where reps >= 8))[1] r8
    from s group by ex
  ), rep as (
    select exercise ex, main, pattern,
      jsonb_strip_nulls(jsonb_build_object(
        'v', load_lb, 'added', added_lb, 'reps', reps, 'day', pr_day, 'when', when_text,
        'conf', confidence, 'note', note)) j
    from lift_prs_reported
  ), allx as (
    select coalesce(b.ex, r.ex) ex, coalesce(b.pattern, r.pattern) pattern,
      coalesce(b.is_main, false) or coalesce(r.main, false) is_main,
      coalesce(b.sets, 0) sets, b.last_day, b.e1rm, b.heaviest, b.r3, b.r5, b.r8, r.j reported
    from best b full join rep r on r.ex = b.ex
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'exercise', ex, 'pattern', pattern, 'main', is_main, 'sets', sets, 'last_day', last_day,
      'e1rm', e1rm, 'heaviest', heaviest, 'r3', r3, 'r5', r5, 'r8', r8, 'reported', reported,
      -- best e1RM as % of the reported 1RM (only when both are a one-rep max on the bar)
      'vs_pr', case when (reported->>'v') is not null and (reported->>'reps')::int = 1 and e1rm is not null
                    then round(100 * (e1rm->>'v')::numeric / (reported->>'v')::numeric) end,
      'in_range', exists (select 1 from jsonb_each(jsonb_build_object('a', e1rm, 'b', heaviest, 'c', r3, 'd', r5, 'e', r8)) j
                          where j.value <> 'null'::jsonb and (j.value->>'day')::date between p_from and p_to))
    order by is_main desc, greatest((e1rm->>'v')::numeric, coalesce((reported->>'v')::numeric, 0)) desc nulls last,
             (heaviest->>'v')::numeric desc nulls last, ex), '[]'::jsonb)
  from allx;
$$;

--
-- Name: dash_rehab_content(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_rehab_content() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select data from rehab_content where key = 'tracker';
$$;

--
-- Name: dash_rehab_save(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_rehab_save(e jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
begin
  if jsonb_typeof(e) <> 'object' or length(e::text) > 20000 then raise exception 'not a valid entry' using errcode = 'P0001'; end if;
  if not (
    (e->>'kind' = 'checkin' and coalesce(e->>'injuryId','') ~ '^[\w-]{1,60}$' and coalesce(e->>'date','') ~ '^\d{4}-\d{2}-\d{2}$') or
    (e->>'kind' = 'report' and coalesce(e->>'reportId','') ~ '^[\w-]{1,40}$') or
    (e->>'kind' = 'video' and coalesce(e->>'videoId','') ~ '^[\w-]{1,60}$' and e->>'rating' in ('good','rejected','unreviewed')) or
    (e->>'kind' = 'pref' and coalesce(e->>'drillId','') ~ '^[\w-]{1,60}$' and e->>'pref' in ('keep','skip','none'))
  ) then raise exception 'not a valid entry' using errcode = 'P0001'; end if;
  return public.save_injury_entry(e || jsonb_build_object('source', 'hub'));
end $_$;

--
-- Name: dash_rehab_state(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_rehab_state() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select jsonb_build_object(
    'checkins', coalesce((select jsonb_agg(jsonb_build_object(
        'kind', 'checkin', 'injuryId', c.injury_id, 'date', c.date, 'dayN', c.day_n, 'phase', c.phase, 'painRest', c.pain_rest,
        'painWorst', c.pain_worst, 'stiffness', c.stiffness, 'vsYesterday', c.vs_yesterday, 'range', coalesce(c.range, '{}'::jsonb),
        'exercises', coalesce(c.exercises, '[]'::jsonb), 'sessions', coalesce(c.sessions, '[]'::jsonb), 'sleepPosition', c.sleep_position,
        'sleepPositions', to_jsonb(c.sleep_positions), 'redFlags', c.red_flags, 'triggers', c.triggers, 'notes', c.notes, 'savedAt', c.saved_at)
        order by c.date) from injury_checkins c), '[]'::jsonb),
    'videos', coalesce((select jsonb_agg(jsonb_build_object('kind', 'video', 'videoId', v.video_id, 'rating', v.rating, 'note', v.note, 'savedAt', v.saved_at))
        from rehab_video_feedback v), '[]'::jsonb),
    'reports', coalesce((select jsonb_agg(r.data order by r.reported_at) from injury_reports r), '[]'::jsonb),
    'prefs', coalesce((select jsonb_agg(jsonb_build_object('kind', 'pref', 'drillId', x.drill_id, 'pref', x.pref, 'savedAt', x.saved_at))
        from rehab_drill_prefs x), '[]'::jsonb),
    'analysis', coalesce((select jsonb_agg(jsonb_build_object('date', a.date, 'injuryId', a.injury_id, 'status', a.status, 'headline', a.headline,
        'journal', a.journal, 'recovery', a.recovery, 'training', a.training, 'next', a.next, 'writtenAt', a.written_at) order by a.date desc)
        from (select * from rehab_daily_analysis order by date desc limit 400) a), '[]'::jsonb));
$$;

--
-- Name: dash_remove_widget(text, bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_remove_widget(p_slug text, p_widget bigint) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_dash bigint;
begin
  select id into v_dash from public.dash_dashboards where slug = p_slug and deleted_at is null;
  delete from public.dash_placements where dashboard_id = v_dash and widget_id = p_widget;
  if not found then return false; end if;
  update public.dash_widgets set deleted_at = now()
   where id = p_widget and not exists (select 1 from public.dash_placements where widget_id = p_widget);
  return true;
end $$;

--
-- Name: dash_runs(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_runs(p_from date, p_to date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'day', r.day, 'start', to_char(r.start_time_local, 'HH24:MI'), 'name', r.name, 'sport', r.sport,
      'run_type', r.run_type, 'type_set', r.run_type_set, 'miles', r.miles, 'minutes', r.run_min,
      'pace', r.pace_min_per_mile, 'gap_pace', r.gap_pace, 'avg_hr', r.avg_hr, 'max_hr', r.max_hr,
      'pct_max', round(r.avg_pct_max * 100, 0), 'z2_min', r.z2_min, 'z45_min', r.z4_5_min, 'trimp', r.trimp,
      'te_aerobic', r.te_aerobic, 'te_anaerobic', r.te_anaerobic, 'te_label', r.te_label, 'garmin_load', r.garmin_load,
      'cadence', r.cadence_spm, 'm_per_beat', r.m_per_beat, 'decoupling', r.decoupling_pct, 'hrr60', r.hrr60,
      'laps', r.laps, 'kcal', r.active_kcal)
    order by r.start_time_local desc), '[]'::jsonb)
  from a_runs r
  where r.day between p_from and p_to;
$$;

--
-- Name: dash_save_card_feedback(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_save_card_feedback(p jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare k text;
begin
  if jsonb_typeof(p) <> 'object' then raise exception 'feedback must be an object' using errcode = 'P0001'; end if;
  for k in select jsonb_object_keys(p) loop
    if k not in ('cardId','date','variant','rpe','energyBefore','energyAfter','bodyFlags','flagRegion','flagScore','fed','fedSize',
                 'lastMealTime','lastMealDay','location','startTime','notes','savedAt') then
      raise exception 'unknown field %', k using errcode = 'P0001';
    end if;
  end loop;
  if coalesce(p->>'cardId','') !~ '^\d{4}-\d{2}-\d{2}$' or p->>'cardId' <> p->>'date' then
    raise exception 'card id must be the card date' using errcode = 'P0001'; end if;
  if (p->>'date')::date not between current_date - 400 and current_date + 400 then
    raise exception 'date out of range' using errcode = 'P0001'; end if;
  if p->>'rpe' is not null and (p->>'rpe')::numeric not between 1 and 10 then raise exception 'RPE 1-10' using errcode = 'P0001'; end if;
  if p->>'energyBefore' is not null and (p->>'energyBefore')::numeric not between 1 and 5 then raise exception 'energy 1-5' using errcode = 'P0001'; end if;
  if p->>'energyAfter' is not null and (p->>'energyAfter')::numeric not between 1 and 5 then raise exception 'energy 1-5' using errcode = 'P0001'; end if;
  if p->>'flagScore' is not null and (p->>'flagScore')::numeric not between 0 and 10 then raise exception 'flag score 0-10' using errcode = 'P0001'; end if;
  if coalesce(p->>'variant','home') not in ('home','gym') then raise exception 'variant home or gym' using errcode = 'P0001'; end if;
  if coalesce(p->>'bodyFlags','none') not in ('none','add') then raise exception 'body flags none or add' using errcode = 'P0001'; end if;
  if p->>'fed' is not null and p->>'fed' not in ('fed','fasted') then raise exception 'fed or fasted' using errcode = 'P0001'; end if;
  if p->>'fedSize' is not null and (p->>'fedSize' not in ('snack','meal') or p->>'fed' is distinct from 'fed') then raise exception 'snack or meal, only when fed' using errcode = 'P0001'; end if;
  if p->>'lastMealDay' is not null and p->>'lastMealDay' not in ('today','yesterday') then raise exception 'meal day today or yesterday' using errcode = 'P0001'; end if;
  if nullif(p->>'lastMealTime','') is not null and p->>'lastMealDay' is null then raise exception 'Pick Today or Yesterday for your last meal' using errcode = 'P0001'; end if;
  if p->>'location' is not null and p->>'location' not in ('home','gym','hotel') then raise exception 'location home, gym or hotel' using errcode = 'P0001'; end if;
  if coalesce(p->>'lastMealTime','') !~ '^(\d{2}:\d{2})?$' or coalesce(p->>'startTime','') !~ '^(\d{2}:\d{2})?$' then
    raise exception 'times as HH:MM' using errcode = 'P0001'; end if;
  if length(coalesce(p->>'notes','')) > 2000 or length(coalesce(p->>'flagRegion','')) > 80 then raise exception 'text too long' using errcode = 'P0001'; end if;
  return public.save_card_feedback(p || jsonb_build_object('source', 'hub', 'savedAt', now()));
end $_$;

--
-- Name: dash_save_dashboard(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_save_dashboard(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_slug text := p ->> 'slug'; v_id bigint;
begin
  if coalesce((p ->> 'delete')::boolean, false) then
    if v_slug = 'home' then raise exception 'Home cannot be deleted'; end if;
    update public.dash_dashboards set deleted_at = now() where slug = v_slug and deleted_at is null returning id into v_id;
    return jsonb_build_object('id', v_id, 'deleted', v_id is not null);
  end if;
  insert into public.dash_dashboards (slug, name, grp, pinned, sort)
  values (v_slug, btrim(p ->> 'name'), coalesce(btrim(p ->> 'grp'), 'Dashboards'),
          coalesce((p ->> 'pinned')::boolean, false), coalesce((p ->> 'sort')::int, 100))
  on conflict (slug) do update
     set name = coalesce(btrim(p ->> 'name'), dash_dashboards.name),
         grp = coalesce(btrim(p ->> 'grp'), dash_dashboards.grp),
         pinned = coalesce((p ->> 'pinned')::boolean, dash_dashboards.pinned),
         sort = coalesce((p ->> 'sort')::int, dash_dashboards.sort),
         deleted_at = null, updated_at = now()
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'slug', v_slug);
end $$;

--
-- Name: dash_save_layout(text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_save_layout(p_slug text, p_items jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_dash bigint; v_n int;
begin
  select id into v_dash from public.dash_dashboards where slug = p_slug and deleted_at is null;
  if v_dash is null then raise exception 'no dashboard %', p_slug; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 200 then raise exception 'items must be an array'; end if;
  update public.dash_placements d
     set pos = least(greatest(i.pos, 0), 1000),
         w = case when d.section = 'kpi' then 3 else least(greatest(i.w, 2), 12) end,
         h = case when d.section = 'kpi' then 1 else least(greatest(i.h, 1), 6) end,
         phone_pos = least(greatest(i.phone_pos, 0), 1000)
    from jsonb_to_recordset(p_items) as i(widget_id bigint, pos int, w int, h int, phone_pos int)
   where d.dashboard_id = v_dash and d.widget_id = i.widget_id;
  get diagnostics v_n = row_count;
  update public.dash_dashboards set updated_at = now() where id = v_dash;
  return v_n;
end $$;

--
-- Name: dash_save_widget(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_save_widget(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_by   text := public.dash_actor();
  v_id   bigint := (p ->> 'id')::bigint;
  v_kind text := p ->> 'kind';
  v_title text := btrim(coalesce(p ->> 'title', ''));
  v_spec jsonb;
  v_dash bigint;
  v_sec  text;
  v_ver  int;
begin
  v_spec := public.dash_check_spec(v_kind, p -> 'spec');
  if length(v_title) not between 1 and 80 then raise exception 'title 1-80 characters'; end if;
  if v_id is null then
    insert into public.dash_widgets (kind, title, spec, created_by, updated_by)
    values (v_kind, v_title, v_spec, v_by, v_by) returning id, version into v_id, v_ver;
  else
    update public.dash_widgets
       set kind = v_kind, title = v_title, spec = v_spec, version = version + 1,
           updated_by = v_by, updated_at = now(), deleted_at = null
     where id = v_id returning version into v_ver;
    if not found then raise exception 'no widget %', v_id; end if;
  end if;
  insert into public.dash_widget_versions (widget_id, version, kind, title, spec, changed_by)
  values (v_id, v_ver, v_kind, v_title, v_spec, v_by);

  if p ? 'dashboard' then
    select id into v_dash from public.dash_dashboards where slug = p ->> 'dashboard' and deleted_at is null;
    if v_dash is null then raise exception 'no dashboard %', p ->> 'dashboard'; end if;
    v_sec := case when v_kind = 'kpi' then 'kpi' else 'chart' end;
    insert into public.dash_placements (dashboard_id, widget_id, section, pos, w, h, phone_pos)
    select v_dash, v_id, v_sec,
           coalesce((select max(pos) + 1 from public.dash_placements where dashboard_id = v_dash and section = v_sec), 0),
           case when v_sec = 'kpi' then 3 else least(greatest(coalesce((p ->> 'w')::int, 6), 2), 12) end,
           case when v_sec = 'kpi' then 1 else least(greatest(coalesce((p ->> 'h')::int, 2), 1), 6) end,
           coalesce((select max(phone_pos) + 1 from public.dash_placements where dashboard_id = v_dash), 0)
    on conflict (dashboard_id, widget_id) do nothing;
  end if;
  return jsonb_build_object('id', v_id, 'version', v_ver);
end $$;

--
-- Name: dash_sessions(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_sessions(p_from date, p_to date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(r order by r->>'day' desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'day', s.day,
      'start', to_char(s.start_local, 'HH24:MI'),
      'title', (select string_agg(w.title, ' + ' order by w.start_time) from hevy_workouts w
                 where w.deleted_at is null and (w.start_time at time zone '__TIMEZONE__')::date = s.day),
      'main', (select string_agg(x.txt, '; ' order by x.ord) from (
                 select min(ss.exercise_index) ord,
                        regexp_replace(ss.exercise_title, ' \((Barbell|Dumbbell)\)', '') || ' ' ||
                        (array_agg(round(ss.weight_lb)::text || 'x' || ss.reps || coalesce(' @' || ss.rpe, '')
                                   order by ss.load_lb desc nulls last, ss.reps desc))[1] txt
                 from a_strength_sets ss
                 where ss.day = s.day and ss.is_main and ss.working and ss.weight_lb > 0
                 group by ss.exercise_title) x),
      'minutes', round(s.strength_min),
      'working_sets', s.working_sets, 'hard_sets', s.hard_sets, 'tonnage_lb', round(s.tonnage_lb),
      'avg_rpe', s.avg_set_rpe, 'max_rpe', s.max_set_rpe, 'session_rpe', s.session_rpe,
      'energy_before', s.energy_before, 'energy_after', s.energy_after,
      'fed', s.fed, 'food', coalesce((select f.fed_size from card_feedback f where f.date = s.day order by f.updated_at desc limit 1), s.fed), 'hours_since_meal', s.hours_since_meal, 'location', s.location,
      'body_flag', nullif(s.body_flag_region, 'none'), 'flag_score', s.flag_score, 'notes', s.notes,
      'week', pw.week, 'phase', pw.phase) r
    from a_strength_sessions s
    left join plan_weeks pw on s.day between pw.week_start and pw.week_start + 6
    where s.day between p_from and p_to
  ) t;
$$;

--
-- Name: dash_trend(text, integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_trend(p_metric text, p_days integer DEFAULT 90, p_end date DEFAULT NULL::date) RETURNS TABLE(day date, value numeric, avg7 numeric, band_lo numeric, band_hi numeric)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with e as (select coalesce(p_end, (select max(day) from public.metric_daily where metric = p_metric)) d),
  s as (
    select m.day, m.value,
           avg(m.value) over w7 a7, count(m.value) over w7 n7,
           avg(m.value) over w90 a90, stddev_samp(m.value) over w90 sd90, count(m.value) over w90 n90
      from public.metric_daily m, e
     where m.metric = p_metric and m.day between e.d - least(greatest(p_days, 7), 1100) - 90 and e.d
    window w7  as (order by m.day range between interval '6 days' preceding and current row),
           w90 as (order by m.day range between interval '90 days' preceding and interval '1 day' preceding))
  select s.day, s.value,
         case when s.n7 >= 4 then round(s.a7, 3) end,
         case when s.n90 >= 30 then round(s.a90 - s.sd90, 3) end,
         case when s.n90 >= 30 then round(s.a90 + s.sd90, 3) end
    from s, e where s.day > e.d - least(greatest(p_days, 7), 1100)
   order by s.day;
$$;

--
-- Name: dash_weeks(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dash_weeks(p_from date, p_to date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'week_start', w.week_start, 'week', pw.week, 'phase', pw.phase,
      'training_days', w.training_days, 'strength_days', w.strength_days, 'runs', w.runs, 'miles', w.miles,
      'cond_min', (select round(sum(m.value)) from metric_daily m where m.metric = 'cond_min' and m.day between w.week_start and w.week_start + 6),
      'load', w.load, 'hard_sets', w.hard_sets, 'tonnage_lb', round(w.tonnage_lb), 'z45_min', w.run_z4_5_min,
      'avg_session_rpe', w.avg_session_rpe, 'avg_energy_before', w.avg_energy_before,
      'hrv', (select round(avg(m.value)) from metric_daily m where m.metric = 'hrv' and m.day between w.week_start and w.week_start + 6),
      'rhr', (select round(avg(m.value), 1) from metric_daily m where m.metric = 'rhr' and m.day between w.week_start and w.week_start + 6),
      'sleep_h', w.sleep_h, 'recovery_z', w.recovery_z, 'poor_recovery_days', w.poor_recovery_days,
      'avg_steps', w.avg_steps, 'avg_stress_high_min', w.avg_stress_high_min,
      'bodyweight', (select round(avg(m.value), 1) from metric_daily m where m.metric = 'bodyweight' and m.day between w.week_start and w.week_start + 6))
    order by w.week_start desc), '[]'::jsonb)
  from a_weekly_summary w
  left join plan_weeks pw on pw.week_start = w.week_start
  where w.week_start between date_trunc('week', p_from)::date and p_to;
$$;

--
-- Name: discover_allowed(text, text, text, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_allowed(x text, xg text, y text, yg text, lag integer) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when x = y then false
    -- composite scores (made from the metrics they'd "predict"), slow or derived duplicates
    when x = any (array['readiness','sleep_score','resilience','stress_summary','vascular_age','vo2_max','bodyweight','bw_trend_28d',
                        'e1rm_bw_bp','e1rm_bw_bs','e1rm_bw_dl','e1rm_bw_pu','e1rm_bw_sp','energy_after'])
      or y = any (array['readiness','sleep_score','resilience','stress_summary','vascular_age','vo2_max']) then false
    -- time order: y must not happen before x
    when public.discover_timing(y, yg) = 'morning' and public.discover_timing(x, xg) = 'day' and lag = 0 then false
    when public.discover_timing(x, xg) = 'morning' and public.discover_timing(y, yg) = 'day' and lag = 1 then false
    -- same night: sleep stages and overnight heart measures are one recording
    when public.discover_timing(x, xg) = 'morning' and public.discover_timing(y, yg) = 'morning' and lag = 0 and x <> 'bedtime' then false
    when x = 'bedtime' and lag = 0 and yg = 'Sleep' then false
    -- same group: mostly one device measuring one thing several ways
    when xg = yg and not (
         (xg = 'Sessions' and x in ('fed','hours_since_meal','start_h','at_home','energy_before') and y in ('session_rpe','energy_delta'))
      or (xg = 'Sleep' and lag = 1)) then false
    -- training x training: the weekly schedule and the load formulas link these by design
    when xg in ('Strength','Runs','Conditioning','Training load') and yg in ('Strength','Runs','Conditioning','Training load')
      and not (x in ('acute_7d','chronic_28d','acwr','monotony','strain') and lag = 1 and yg <> 'Training load') then false
    -- movement counters include the training itself
    when (xg = 'Activity' and yg in ('Strength','Runs','Conditioning','Training load','Sessions'))
      or (yg = 'Activity' and xg in ('Strength','Runs','Conditioning','Training load','Sessions') and lag = 0) then false
    when lag = 0 and ((xg = 'Activity' and yg = 'Stress') or (yg = 'Activity' and xg = 'Stress')) then false
    when lag = 0 and xg in ('Strength','Runs','Conditioning','Training load') and yg in ('Stress','Sessions') then false
    when lag = 0 and xg = 'Sessions' and yg in ('Strength','Runs','Conditioning','Training load')
      and x not in ('fed','hours_since_meal','start_h','at_home','energy_before') then false
    when exists (select 1 from public.discover_known k where k.x = discover_allowed.x and k.y = discover_allowed.y and k.lag = discover_allowed.lag) then false
    else true end
$$;

--
-- Name: discover_bins(text, text, integer, date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_bins(p_x text, p_y text, p_lag integer, p_start date, p_end date) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with pr as (select * from public.discover_pairs(p_x, p_y, p_lag, p_start, p_end)),
  z as (select coalesce(avg((xb = 0)::int), 0) zr, count(*) n from pr),
  b as (
    select case when p_lag <> 7 and (select zr from z) >= 0.3 then case when xb = 0 then 0 else ntile(4) over (partition by xb = 0 order by xb) end
                else ntile(5) over (order by xb) - 1 end bin, xb, yd, yv
      from pr
  ), s as (
    select bin, count(*) n, min(xb) x_lo, max(xb) x_hi,
           percentile_cont(0.5) within group (order by yd) y_med,
           percentile_cont(0.25) within group (order by yd) y_q1,
           percentile_cont(0.75) within group (order by yd) y_q3,
           percentile_cont(0.5) within group (order by yv) y_raw
      from b group by bin
  )
  select jsonb_build_object(
    'mode', case when p_lag <> 7 and (select zr from z) >= 0.3 then 'any' else 'bands' end,
    'x_vs', case when p_lag = 7 then 'month' else 'raw' end,
    'n', (select n from z),
    'rho', (select round(corr(rx, ry)::numeric, 3) from (select rank() over (order by xb) rx, rank() over (order by yd) ry from pr) r),
    'y_typ', (select round(percentile_cont(0.5) within group (order by yv)::numeric, 3) from pr),
    'bins', coalesce((select jsonb_agg(jsonb_build_object('bin', bin, 'n', n, 'x_lo', round(x_lo::numeric, 3), 'x_hi', round(x_hi::numeric, 3),
        'y_med', round(y_med::numeric, 3), 'y_q1', round(y_q1::numeric, 3), 'y_q3', round(y_q3::numeric, 3), 'y_raw', round(y_raw::numeric, 3)) order by bin) from s), '[]'::jsonb))
$$;

--
-- Name: discover_card_build(text, text, integer, numeric, numeric, integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_card_build(p_x text, p_y text, p_lag integer, p_rho numeric, p_rho_recent numeric, p_n_recent integer, p_start date DEFAULT NULL::date) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  era date := (select start_day from public.tags where category = 'era' order by start_day desc limit 1);
  today date := (now() at time zone '__TIMEZONE__')::date;
  me numeric; n int; zr numeric; nd int; bins jsonb; k int; best_k int; best_s numeric := -1;
  nl numeric; nr numeric; sl numeric; sr numeric; ml numeric; mr numeric; s numeric; lo_rng numeric; hi_rng numeric;
  cut numeric; groups jsonb; eff_all numeric; eff_post numeric; minn int; minpost int; headline text; eff numeric;
  agree boolean; wkj jsonb; split_from date; hi_m numeric; lo_m numeric; hi_n int; lo_n int; pre_hi numeric; pre_lo numeric;
  pre_n int; pmed numeric; thr numeric; nweeks int; rule text; why text; lp jsonb; rp jsonb; ctx jsonb; d0 date; d1 date;
  g_lo_hi numeric; g_hi_lo numeric;
begin
  me := coalesce((select min_diff from public.discover_min_effect where metric = p_y),
                 (select 0.3 * stddev(value) from public.metric_daily where metric = p_y), 1);
  create temp table if not exists _side (day date, side text) on commit drop;
  truncate _side;
  -- ------------------------------------------------------------ week pattern (7-day links)
  if p_lag = 7 then
    create temp table if not exists _dw (wk date, xv float8, yv float8) on commit drop;
    truncate _dw;
    insert into _dw
      with x as (select date_trunc('week', day)::date wk, avg(value) v, count(*) c from public.metric_daily where metric = p_x group by 1),
           y as (select date_trunc('week', day)::date wk, avg(value) v, count(*) c from public.metric_daily where metric = p_y group by 1)
      select x.wk, x.v, y.v from x join y using (wk)
       where x.c >= 4 and y.c >= 4 and x.wk < date_trunc('week', today)::date;
    split_from := case when p_start is not null then greatest(date_trunc('week', p_start + 6)::date, (select min(wk) from _dw))
                       when era is not null and (select count(*) from _dw where wk >= era) >= 6 then era
                       else (select max(wk) - 7 * 25 from _dw) end;
    select percentile_cont(0.5) within group (order by xv), count(*), min(wk), max(wk) + 6 into thr, nweeks, d0, d1 from _dw where wk >= split_from;
    select avg(yv) filter (where xv > thr), count(*) filter (where xv > thr), avg(yv) filter (where xv <= thr), count(*) filter (where xv <= thr)
      into hi_m, hi_n, lo_m, lo_n from _dw where wk >= split_from;
    select percentile_cont(0.5) within group (order by xv) into pmed from _dw where wk < split_from;
    select avg(yv) filter (where xv > pmed), avg(yv) filter (where xv <= pmed), count(*) into pre_hi, pre_lo, pre_n
      from _dw where wk < split_from;
    eff := hi_m - lo_m;
    select jsonb_agg(jsonb_build_object('wk', wk, 'x', round(xv::numeric, 3), 'y', round(yv::numeric, 3)) order by wk) into wkj
      from _dw where wk >= least(split_from, (select max(wk) from _dw) - 7 * 27);
    insert into _side select g::date, case when w.xv > thr then 'hi' else 'lo' end
      from _dw w, generate_series(w.wk, w.wk + 6, interval '1 day') g where w.wk >= split_from;
    ctx := public.discover_context(p_x, p_y);
    agree := sign(eff) = sign(case when split_from = era and p_n_recent >= 20 then coalesce(p_rho_recent, p_rho) else p_rho end) or eff = 0;
    rule := case when nweeks < 6 or least(hi_n, lo_n) < 3 then 'Too few weeks'
                 when abs(eff) < me then 'Too small to matter'
                 when not agree then 'Chart disagrees' end;
    why := case rule when 'Too few weeks' then format('%s weeks to compare', nweeks)
                     when 'Too small to matter' then format('a %s gap; it needs %s', round(abs(eff)::numeric, 2), round(me, 2))
                     when 'Chart disagrees' then 'the weeks point the other way from the scan' end;
    return jsonb_build_object('kind', 'week', 'x', p_x, 'y', p_y, 'lag', p_lag, 'min_eff', round(me, 3), 'era', era,
      'split_from', split_from, 'since_era', split_from = era, 'weeks', wkj, 'thr', round(thr::numeric, 3), 'n_weeks', nweeks,
      'from', d0, 'to', d1, 'context', ctx,
      'hi', jsonb_build_object('n', hi_n, 'y', round(hi_m::numeric, 3)), 'lo', jsonb_build_object('n', lo_n, 'y', round(lo_m::numeric, 3)),
      'pre', case when pre_n >= 12 then jsonb_build_object('n', pre_n, 'hi', round(pre_hi::numeric, 3), 'lo', round(pre_lo::numeric, 3)) end,
      'effect', round(eff::numeric, 3), 'rule', rule, 'why', why);
  end if;

  -- ------------------------------------------------------------ same day / next day: pairs in raw units
  create temp table if not exists _dp (day date, xv float8, yv float8) on commit drop;
  truncate _dp;
  insert into _dp select day, xv, yv from public.discover_pairs(p_x, p_y, p_lag, coalesce(p_start, '2023-01-01'), today);
  select count(*), coalesce(avg((xv = 0)::int), 0), count(distinct xv), min(day), max(day) into n, zr, nd, d0, d1 from _dp;
  if n < 40 then
    return jsonb_build_object('kind', 'groups', 'x', p_x, 'y', p_y, 'lag', p_lag, 'groups', '[]'::jsonb, 'effect', 0, 'n', n,
      'from', d0, 'to', d1, 'min_eff', round(me, 3), 'rule', 'Too few days', 'why', format('%s paired days', n));
  end if;

  -- tipping point: deciles of X, best single split with the smaller side at least 30 days and at most 40% of days
  if zr < 0.3 and nd > 5 then
    select jsonb_agg(jsonb_build_object('d', d, 'n', c, 'x', round(xm::numeric, 3), 'lo', round(xl::numeric, 3), 'hi', round(xh::numeric, 3), 'y', round(ym::numeric, 3)) order by d)
      into bins
      from (select d, count(*) c, percentile_cont(0.5) within group (order by xv) xm, min(xv) xl, max(xv) xh, avg(yv) ym
              from (select ntile(10) over (order by xv, day) d, xv, yv from _dp) t group by d) z;
    for k in 1..9 loop
      select sum((e->>'n')::numeric) filter (where (e->>'d')::int <= k), sum((e->>'n')::numeric) filter (where (e->>'d')::int > k),
             sum((e->>'n')::numeric * (e->>'y')::numeric) filter (where (e->>'d')::int <= k),
             sum((e->>'n')::numeric * (e->>'y')::numeric) filter (where (e->>'d')::int > k)
        into nl, nr, sl, sr from jsonb_array_elements(bins) e;
      if least(nl, nr) >= 30 and least(nl, nr) <= 0.4 * n then
        s := abs(sr / nr - sl / nl) * sqrt(nl * nr / n);
        if s > best_s then best_s := s; best_k := k; end if;
      end if;
    end loop;
    if best_k is not null then
      select sum((e->>'n')::numeric) filter (where (e->>'d')::int <= best_k), sum((e->>'n')::numeric) filter (where (e->>'d')::int > best_k),
             sum((e->>'n')::numeric * (e->>'y')::numeric) filter (where (e->>'d')::int <= best_k),
             sum((e->>'n')::numeric * (e->>'y')::numeric) filter (where (e->>'d')::int > best_k),
             max((e->>'y')::numeric) filter (where (e->>'d')::int <= best_k) - min((e->>'y')::numeric) filter (where (e->>'d')::int <= best_k),
             max((e->>'y')::numeric) filter (where (e->>'d')::int > best_k) - min((e->>'y')::numeric) filter (where (e->>'d')::int > best_k),
             (max((e->>'hi')::numeric) filter (where (e->>'d')::int = best_k) + min((e->>'lo')::numeric) filter (where (e->>'d')::int = best_k + 1)) / 2
        into nl, nr, sl, sr, lo_rng, hi_rng, cut from jsonb_array_elements(bins) e;
      ml := sl / nl; mr := sr / nr; eff := mr - ml;
      if abs(eff) >= me and (case when nl >= nr then lo_rng else hi_rng end) <= abs(eff) and sign(eff) = sign(p_rho) then
        select jsonb_build_object('n', count(*), 'y', round(avg(yv)::numeric, 3),
                 'n_post', count(*) filter (where day >= era), 'y_post', round((avg(yv) filter (where day >= era))::numeric, 3)) into lp
          from _dp where xv < cut;
        select jsonb_build_object('n', count(*), 'y', round(avg(yv)::numeric, 3),
                 'n_post', count(*) filter (where day >= era), 'y_post', round((avg(yv) filter (where day >= era))::numeric, 3)) into rp
          from _dp where xv >= cut;
        insert into _side select day, case when xv >= cut then 'hi' else 'lo' end from _dp;
        ctx := public.discover_context(p_x, p_y);
        return jsonb_build_object('kind', 'threshold', 'x', p_x, 'y', p_y, 'lag', p_lag, 'n', n, 'era', era, 'from', d0, 'to', d1,
          'min_eff', round(me, 3), 'bins', bins, 'cut', round(cut, 3), 'left', lp, 'right', rp, 'context', ctx,
          'effect', round(((rp->>'y')::numeric - (lp->>'y')::numeric), 3), 'rule', null, 'why', null);
      end if;
    end if;
  end if;

  -- groups: none + three groups of the rest (mostly-zero X), one group per value (few values), else quarters
  select jsonb_agg(jsonb_build_object('g', g, 'n', c, 'lo', round(xl::numeric, 3), 'hi', round(xh::numeric, 3), 'y', round(ym::numeric, 3),
           'n_pre', cpre, 'y_pre', round(ypre::numeric, 3), 'n_post', cpost, 'y_post', round(ypost::numeric, 3)) order by g)
    into groups
    from (select g, count(*) c, min(xv) xl, max(xv) xh, avg(yv) ym,
                 count(*) filter (where era is null or day < era) cpre, avg(yv) filter (where era is null or day < era) ypre,
                 count(*) filter (where day >= era) cpost, avg(yv) filter (where day >= era) ypost
            from (select day, xv, yv,
                         case when nd <= 5 then dense_rank() over (order by xv) - 1
                              when zr >= 0.3 then case when xv = 0 then 0 else ntile(3) over (partition by xv = 0 order by xv, day) end
                              else ntile(4) over (order by xv, day) - 1 end g
                    from _dp) t
           group by g) z;
  select (groups->-1->>'y')::numeric - (groups->0->>'y')::numeric,
         (groups->-1->>'y_post')::numeric - (groups->0->>'y_post')::numeric,
         (select min((e->>'n')::int) from jsonb_array_elements(groups) e),
         (select min((e->>'n_post')::int) from jsonb_array_elements(groups) e)
    into eff_all, eff_post, minn, minpost;
  headline := case when era is not null and minpost >= 8 and abs(coalesce(eff_post, 0)) >= me
                        and abs(eff_post) >= 2 * abs(coalesce(eff_all, 0)) then 'post' else 'all' end;
  eff := case headline when 'post' then eff_post else eff_all end;
  -- the two end groups are the sides compared (since the era start only when that is the headline)
  g_lo_hi := (groups->0->>'hi')::numeric; g_hi_lo := (groups->-1->>'lo')::numeric;
  insert into _side select day, case when xv >= g_hi_lo then 'hi' else 'lo' end from _dp
   where (xv <= g_lo_hi or xv >= g_hi_lo) and (headline = 'all' or day >= era);
  ctx := public.discover_context(p_x, p_y);
  agree := sign(eff) = sign(case when headline = 'post' and p_n_recent >= 20 then coalesce(p_rho_recent, p_rho) else p_rho end) or eff = 0;
  rule := case when jsonb_array_length(groups) < 2 or (headline = 'all' and minn < 10) then 'Too few days'
               when abs(eff) < me then 'Too small to matter'
               when not agree then 'Chart disagrees' end;
  why := case rule when 'Too few days' then format('its smallest group held %s day%s', minn, case when minn = 1 then '' else 's' end)
                   when 'Too small to matter' then format('a %s gap between the end groups; it needs %s', round(abs(eff), 2), round(me, 2))
                   when 'Chart disagrees' then format('the scan said %s, the groups point the other way', round(p_rho, 2)) end;
  return jsonb_build_object('kind', 'groups', 'x', p_x, 'y', p_y, 'lag', p_lag, 'n', n, 'era', era, 'min_eff', round(me, 3),
    'from', d0, 'to', d1, 'context', ctx,
    'mode', case when nd <= 5 then 'values' when zr >= 0.3 then 'any' else 'quarters' end,
    'groups', groups, 'headline', headline, 'effect', round(eff, 3), 'effect_all', round(eff_all, 3), 'effect_post', round(eff_post, 3),
    'rule', rule, 'why', why);
end $$;

--
-- Name: discover_card_finish(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_card_finish(p_card jsonb) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare c jsonb := p_card; r jsonb; base numeric; pr numeric; adj jsonb := '[]'::jsonb; tang jsonb := '[]'::jsonb;
        days int; endd date; wh jsonb := c->'context'->'when';
begin
  if c->'context' is null then return c; end if;
  endd := (c->>'to')::date; days := endd - (c->>'from')::date + 1;
  if (c->>'lag')::int in (0, 1) and days >= 30 then
    base := (select rho from public.m_corr(c->>'x', c->>'y', days, endd, (c->>'lag')::int, true, null, null) limit 1);
  end if;
  for r in select * from jsonb_array_elements(c->'context'->'rows') loop
    if not (r->>'big')::boolean then continue; end if;
    pr := null;
    if base is not null then
      pr := (select rho from public.m_corr(c->>'x', c->>'y', days, endd, (c->>'lag')::int, true, r->>'metric', null) limit 1);
      adj := adj || jsonb_build_object('metric', r->>'metric', 'rho', round(base, 3), 'rho_ctrl', round(pr, 3));
    end if;
    -- cleared when holding it steady keeps at least half the link, same direction
    if pr is null or sign(pr) <> sign(base) or abs(pr) < 0.5 * abs(base) then tang := tang || to_jsonb(r->>'metric'); end if;
  end loop;
  -- the two sides fell at different times: anything that changed over that time could make the gap
  if wh is not null and abs(coalesce((wh->>'days_apart')::numeric, 0)) >= (case when (c->>'lag')::int = 7 then 14 else 60 end) then
    tang := tang || to_jsonb('when'::text);
  end if;
  return c || jsonb_build_object('adjust', adj, 'tangled', tang, 'rho_win', round(base, 3));
end $$;

--
-- Name: discover_cards_refresh(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_cards_refresh() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare c record; card jsonb; ctrl text; th text; rk numeric; n_show int; me numeric; ev jsonb;
begin
  delete from public.discover_cards;
  for c in select * from public.discover_candidates loop
    begin
      card := public.discover_card_finish(public.discover_card_build(c.x, c.target, c.lag, c.rho, c.rho_recent, c.n_recent));
    exception when others then
      card := jsonb_build_object('kind', 'groups', 'groups', '[]'::jsonb, 'rule', 'Could not draw', 'why', left(sqlerrm, 80));
    end;
    card := card || jsonb_build_object('rho', c.rho, 'q', c.q, 'n_scan', c.n, 'n_eff', c.n_eff, 'tested', c.tested,
      'rho_a', c.rho_a, 'rho_b', c.rho_b, 'rho_recent', c.rho_recent, 'n_recent', c.n_recent,
      'control', c.control, 'rho_partial', c.rho_partial,
      'window', case when c.lag = 7 and (card->>'since_era')::boolean then 'era' when c.lag = 7 then '6m' else 'all' end);
    ctrl := public.discover_control(c.x);
    th := case when c.x in ('stress_high_min', 'recovery_high_min') and c.target in ('hrv', 'rhr', 'sleep_avg_hr', 'recovery_index') then 'daytime_calm'
               else c.x || '>' || c.target end;
    me := coalesce((card->>'min_eff')::numeric, 1);
    rk := (case ctrl when 'yes' then 1 when 'partly' then 0.75 else 0.45 end)
        * least(abs(coalesce((card->>'effect')::numeric, 0)) / nullif(me, 0), 3)
        * (case when coalesce(c.n, 0) >= 300 then 1 when c.n >= 100 then 0.85 else 0.7 end)
        * (case when card->>'headline' = 'post' or (card->>'since_era')::boolean then 1.1 else 1 end)
        * (case when jsonb_array_length(coalesce(card->'tangled', '[]')) > 0 then 0.6 else 1 end);
    insert into public.discover_cards (id, x, y, lag, kind, status, rule, why, theme, ctrl, rank, card)
    values (c.x || '|' || c.target || '|' || c.lag, c.x, c.target, c.lag, coalesce(card->>'kind', 'groups'),
            case when card->>'rule' is null then 'show' else 'hidden' end, card->>'rule', card->>'why', th, ctrl, rk, card);
  end loop;
  update public.discover_cards d set status = 'hidden', rule = 'Same link, other timing', why = 'shown once, at its clearest timing'
   where status = 'show' and exists (select 1 from public.discover_cards o where o.status = 'show' and o.x = d.x and o.y = d.y and o.id <> d.id
                                      and (o.rank > d.rank or (o.rank = d.rank and o.id < d.id)));
  update public.discover_cards d set status = 'hidden', rule = 'Same theme', why = 'folded into one card about the same thing'
   where status = 'show' and exists (select 1 from public.discover_cards o where o.status = 'show' and o.theme = d.theme and o.id <> d.id
                                      and (o.rank > d.rank or (o.rank = d.rank and o.id < d.id)));
  update public.discover_cards d set related = (select count(*) from public.discover_cards o where o.theme = d.theme and o.id <> d.id and o.rule = 'Same theme')
   where status = 'show';
  ev := public.discover_event_card('hrv');
  if jsonb_array_length(ev->'episodes') >= 3 then
    insert into public.discover_cards (id, x, y, lag, kind, status, theme, ctrl, rank, card)
    values ('event|illness|hrv', 'illness', 'hrv', 0, 'event', 'show', 'event_illness', 'no', 0.9, ev);
  end if;
  select count(*) into n_show from public.discover_cards where status = 'show';
  return n_show;
end $$;

--
-- Name: discover_context(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_context(p_x text, p_y text) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare rows_ jsonb; wh jsonb;
begin
  with m as (
    select s.side, md.metric, avg(md.value) v, count(*) n
      from _side s join public.metric_daily md on md.day = s.day
     where md.metric in ('bedtime', 'wake_h', 'sleep_h', 'steps', 'stress_high_min', 'load') and md.metric not in (p_x, p_y)
     group by 1, 2
  ), sd as (select side, count(*) days from _side group by side
  ), p as (
    -- a factor counts only when it covers at least half of each side's days
    select metric, max(v) filter (where m.side = 'hi') hi, max(v) filter (where m.side = 'lo') lo,
           min(n) n, bool_and(n >= 0.5 * sd.days) covered
      from m join sd using (side) group by metric
  )
  select coalesce(jsonb_agg(jsonb_build_object('metric', p.metric, 'hi', round(p.hi::numeric, 3), 'lo', round(p.lo::numeric, 3),
           'diff', round((p.hi - p.lo)::numeric, 3), 'min', round(e.me, 3), 'big', abs(p.hi - p.lo) >= e.me)
           order by abs(p.hi - p.lo) / nullif(e.me, 0) desc), '[]'::jsonb)
    into rows_
    from p cross join lateral (select coalesce((select min_diff from public.discover_min_effect where metric = p.metric),
                                              (select 0.3 * stddev(value) from public.metric_daily where metric = p.metric), 1) me) e
   where p.hi is not null and p.lo is not null and p.n >= 5 and p.covered;
  select jsonb_build_object(
           'hi', to_char(to_timestamp(avg(extract(epoch from day)) filter (where side = 'hi')), 'YYYY-MM-DD'),
           'lo', to_char(to_timestamp(avg(extract(epoch from day)) filter (where side = 'lo')), 'YYYY-MM-DD'),
           'days_apart', round(((avg(extract(epoch from day)) filter (where side = 'hi')) - (avg(extract(epoch from day)) filter (where side = 'lo'))) / 86400))
    into wh from _side;
  return jsonb_build_object('rows', rows_, 'when', wh);
end $$;

--
-- Name: discover_control(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_control(p_key text) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when p_key in ('bedtime', 'nap_min', 'fed', 'hours_since_meal', 'start_h', 'at_home') then 'yes'
    when p_key in ('wake_h', 'sleep_h', 'recovery_high_min', 'stress_high_min') then 'partly'
    when p_key in ('energy_before', 'energy_after', 'energy_delta', 'flag_score', 'session_rpe', 'avg_set_rpe', 'max_set_rpe', 'perf_index') then 'no'
    when (select grp from public.metric_catalog where key = p_key) in ('Activity', 'Runs', 'Conditioning', 'Strength', 'Training load') then 'yes'
    else 'no' end
$$;

--
-- Name: discover_event_card(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_event_card(p_y text DEFAULT 'hrv'::text) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with e as (
    select t.id, t.start_day, coalesce(t.end_day, t.start_day) end_day
      from public.tags t where t.category = 'illness'
       and exists (select 1 from public.metric_daily m where m.metric = p_y and m.day between t.start_day - 35 and t.start_day - 8)
  ), b as (
    select e.id, avg(m.value) base, count(*) nb from e join public.metric_daily m on m.metric = p_y and m.day between e.start_day - 35 and e.start_day - 8 group by e.id
  ), d as (
    select e.id, e.start_day, e.end_day, b.base,
           (select jsonb_agg((select round((m.value - b.base)::numeric, 2) from public.metric_daily m where m.metric = p_y and m.day = e.start_day + o) order by o)
              from generate_series(-7, 21) o) diffs
      from e join b using (id) where b.nb >= 14
  )
  select jsonb_build_object('kind', 'event', 'y', p_y, 'tag', 'illness', 'min_eff', coalesce((select min_diff from public.discover_min_effect where metric = p_y), 3),
    'episodes', coalesce(jsonb_agg(jsonb_build_object('start', start_day, 'end', end_day, 'base', round(base::numeric, 1), 'diffs', diffs) order by start_day), '[]'::jsonb))
    from d
$$;

--
-- Name: discover_pairs(text, text, integer, date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_pairs(p_x text, p_y text, p_lag integer, p_start date, p_end date) RETURNS TABLE(day date, xv double precision, yv double precision, xb double precision, yd double precision)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $_$
declare s int; tx text; ty text;
begin
  -- the y-day shift is worked out first so the join is a plain hash join (as one SQL statement it took 17 s)
  select public.discover_timing(key, grp) into tx from public.metric_catalog where key = p_x;
  select public.discover_timing(key, grp) into ty from public.metric_catalog where key = p_y;
  s := case when p_lag = 7 then case when tx = 'morning' and ty = 'day' then 0 else 1 end else p_lag end;
  return query execute $q$
  with xw as materialized (
    select m.day + $3::int yday, m.value::float8 v,
           avg(m.value::float8) over w a7, count(m.value) over w c7,
           avg(m.value::float8) over w28 a28, count(m.value) over w28 c28
      from public.metric_daily m
     where m.metric = $1::text and m.day between $4::date - 45 and $5::date
    window w as (order by m.day range between interval '6 days' preceding and current row),
           w28 as (order by m.day range between interval '34 days' preceding and interval '7 days' preceding)
  ), yw as materialized (
    select m.day, m.value::float8 v,
           case when count(m.value) over w >= 14 then m.value::float8 - avg(m.value::float8) over w end d
      from public.metric_daily m
     where m.metric = $2::text and m.day between $4::date - 29 and $5::date
    window w as (order by m.day range between interval '28 days' preceding and interval '1 day' preceding)
  )
  select y.day,
         case when $6::int = 7 then xw.a7 else xw.v end,
         y.v,
         case when $6::int = 7 then xw.a7 - xw.a28 else xw.v end,
         y.d
    from xw join yw y on y.day = xw.yday
   where y.day between $4::date and $5::date and y.v is not null and y.d is not null
     and (case when $6::int = 7 then xw.a7 - xw.a28 else xw.v end) is not null
     and ($6::int <> 7 or (xw.c7 >= 5 and xw.c28 >= 14))
  $q$ using p_x, p_y, s, p_start, p_end, p_lag;
end $_$;

--
-- Name: discover_refresh(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_refresh(p_target text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  yg text; ctl text; e date; xs text[]; xs7 text[]; tested int; era_start date := coalesce((select start_day from public.tags where category = 'era' order by start_day desc limit 1), current_date - 365); r record;
  st date; mid date; a_rho float8; a_n int; b_rho float8; b_n int; r_rho float8; r_n int; p_rho float8; kept int := 0;
  xg text; fam numeric;
begin
  select grp into yg from public.metric_catalog where key = p_target;
  if yg is null or not exists (select 1 from public.discover_targets where target = p_target) then raise exception 'unknown target %', p_target; end if;
  select control into ctl from public.discover_targets where target = p_target;
  select max(day) into e from public.metric_daily where metric = p_target;
  if e is null then return 0; end if;
  select array_agg(key) into xs from public.metric_catalog where key <> p_target;
  select array_agg(key) into xs7 from public.metric_catalog m
   where key <> p_target and key not in ('acute_7d','chronic_28d','acwr','monotony','strain','bw_trend_7d','bw_trend_28d')
     and public.discover_allowed(key, m.grp, p_target, yg, 1);

  create temp table if not exists _dc (x text, lag int, n int, n_eff float8, rho float8, p float8, q float8) on commit drop;
  truncate _dc;
  insert into _dc (x, lag, n, n_eff, rho, p)
  select c.x, c.lag, c.n, c.n_eff, c.rho, (public.m_rho_stats(c.rho, c.n_eff)).p
    from public.m_corr_core(xs, p_target, 1100, e, array[0, 1], true, null, null) c
    join public.metric_catalog m on m.key = c.x
   where c.rho is not null and c.n >= 60 and public.discover_allowed(c.x, m.grp, p_target, yg, c.lag);
  if xs7 is not null then
    insert into _dc (x, lag, n, n_eff, rho, p)
    select c.x, 7, c.n, c.n_eff, c.rho, (public.m_rho_stats(c.rho, c.n_eff)).p
      from public.discover_roll_core(xs7, p_target, 1100, e) c where c.rho is not null and c.n >= 60;
  end if;
  select count(*) into tested from _dc;
  with o as (select x, lag, p, row_number() over (order by p desc) k from _dc where p is not null),
  b as (select x, lag, min(p * tested / (tested - k + 1)) over (order by k rows unbounded preceding) q from o)
  update _dc d set q = least(1, b.q) from b where b.x = d.x and b.lag = d.lag;

  delete from public.discover_candidates where target = p_target;
  for r in select d.*, m.grp from _dc d join public.metric_catalog m on m.key = d.x
            where q < 0.10 and n_eff >= 40 and (abs(rho) >= 0.15 or (abs(rho) >= 0.10 and n_eff >= 300))
            order by abs(rho) desc, m.sort limit 25 loop
    -- the same signal under another name (conditioning minutes / kcal / TRIMP / load): keep the first
    if exists (select 1 from public.discover_candidates c join public.metric_catalog m on m.key = c.x
                where c.target = p_target and c.lag = r.lag and m.grp = r.grp and abs(c.rho - r.rho) < 0.03) then continue; end if;
    select greatest(coalesce(mx.data_start, e - 1099), coalesce(my.data_start, e - 1099), e - 1099), mx.grp into st, xg
      from public.metric_catalog mx, public.metric_catalog my where mx.key = r.x and my.key = p_target;
    mid := st + (e - st) / 2;
    a_rho := null; a_n := null; b_rho := null; b_n := null; r_rho := null; r_n := null; p_rho := null;
    if r.lag = 7 then
      select k.rho, k.n into a_rho, a_n from public.discover_roll_core(array[r.x], p_target, mid - st + 1, mid) k limit 1;
      select k.rho, k.n into b_rho, b_n from public.discover_roll_core(array[r.x], p_target, e - mid, e) k limit 1;
      select k.rho, k.n into r_rho, r_n from public.discover_roll_core(array[r.x], p_target, e - era_start + 1, e) k limit 1;
    else
      select k.rho, k.n into a_rho, a_n from public.m_corr_core(array[r.x], p_target, mid - st + 1, mid, array[r.lag], true, null, null) k limit 1;
      select k.rho, k.n into b_rho, b_n from public.m_corr_core(array[r.x], p_target, e - mid, e, array[r.lag], true, null, null) k limit 1;
      select k.rho, k.n into r_rho, r_n from public.m_corr_core(array[r.x], p_target, e - era_start + 1, e, array[r.lag], true, null, null) k limit 1;
      if ctl is not null and ctl <> r.x then
        select k.rho into p_rho from public.m_corr_core(array[r.x], p_target, 1100, e, array[r.lag], true, ctl, null) k limit 1;
      end if;
    end if;
    if p_rho is not null and abs(p_rho) < 0.10 then continue; end if;
    if a_rho is not null and b_rho is not null and sign(a_rho) <> sign(r.rho) and sign(b_rho) <> sign(r.rho) then continue; end if;
    -- Oura's daytime stress and recovery minutes are read from heart rate: their pull on overnight heart measures is half-known
    fam := case when r.x in ('stress_high_min','recovery_high_min') and p_target in ('hrv','rhr','sleep_avg_hr','recovery_index') then 0.4
                when r.x in ('stress_high_min','recovery_high_min') and yg in ('Sleep','Recovery') then 0.55
                when r.x in ('hrv','rhr','sleep_avg_hr') and p_target in ('stress_high_min','recovery_high_min') then 0.5 else 1 end;
    insert into public.discover_candidates (target, x, lag, n, n_eff, rho, p, q, tested, rho_a, n_a, rho_b, n_b, rho_recent, n_recent, control, rho_partial, effect, score)
    values (p_target, r.x, r.lag, r.n, round(r.n_eff::numeric, 1), round(r.rho::numeric, 3), r.p, r.q, tested,
            round(a_rho::numeric, 3), a_n, round(b_rho::numeric, 3), b_n, round(r_rho::numeric, 3), r_n,
            case when p_rho is not null then ctl end, round(p_rho::numeric, 3),
            public.discover_bins(r.x, p_target, r.lag, st, e),
            round((abs(r.rho) * fam
              * sqrt(least(r.n_eff, 200) / 200.0)
              * case when coalesce(sign(a_rho), 0) = sign(r.rho) and coalesce(sign(b_rho), 0) = sign(r.rho) then 1 else 0.6 end
              * case when r_n >= 20 and sign(r_rho) = sign(r.rho) then 1.1 else 1 end
              * case when r.lag = 7 then 1.1 else 1 end
              * case when xg in ('Sessions','Body','Stress','Activity') and yg not in ('Activity','Stress') then 1.25
                     when xg in ('Strength','Runs','Conditioning','Training load') and yg in ('Sleep','Recovery') then 1.15
                     else 1 end)::numeric, 4));
    kept := kept + 1;
  end loop;
  return kept;
end $$;

--
-- Name: discover_refresh_all(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_refresh_all() RETURNS TABLE(target text, kept integer, ms integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare t text; t0 timestamptz; k int;
begin
  for t in select d.target from public.discover_targets d order by 1 loop
    t0 := clock_timestamp(); k := public.discover_refresh(t);
    target := t; kept := k; ms := (extract(epoch from clock_timestamp() - t0) * 1000)::int; return next;
  end loop;
end $$;

--
-- Name: discover_refresh_logged(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_refresh_logged() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare t text; k int; kept int := 0; bad text[] := '{}'; t0 timestamptz := clock_timestamp(); shown int;
begin
  for t in select target from public.discover_targets order by 1 loop
    begin
      k := public.discover_refresh(t); kept := kept + k;
    exception when others then bad := bad || (t || ': ' || left(sqlerrm, 80));
    end;
  end loop;
  delete from public.discover_candidates c
   where (select count(distinct b->>'x_hi') from jsonb_array_elements(c.effect->'bins') b) < 3;
  begin
    shown := public.discover_cards_refresh();
  exception when others then bad := bad || ('cards: ' || left(sqlerrm, 80));
  end;
  insert into public.sync_log (job, started_at, finished_at, ok, rows, detail)
  values ('discover_refresh', t0, clock_timestamp(), cardinality(bad) = 0, (select count(*) from public.discover_candidates),
          concat_ws('; ', case when shown is not null then shown || ' cards shown' end, case when cardinality(bad) > 0 then array_to_string(bad, '; ') end));
end $$;

--
-- Name: discover_roll_core(text[], text, integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_roll_core(p_xs text[], p_y text, p_days integer, p_end date) RETURNS TABLE(x text, n integer, n_eff double precision, rho double precision)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $_$
begin
  return query execute $q$
  with raw as (
    select m.metric, m.day, m.value::float8 v from public.metric_daily m
     where (m.metric = any($1::text[]) or m.metric = $2::text) and m.day between $4::date - $3::int - 70 and $4::date
  ), ty as (select public.discover_timing(key, grp) t from public.metric_catalog where key = $2::text),
  cat as (select key, public.discover_timing(key, grp) t from public.metric_catalog where key = any($1::text[])),
  xr as (
    select r.metric x, r.day, avg(v) over w7 x7, count(v) over w7 c7, avg(v) over w28 x28, count(v) over w28 c28
      from raw r where r.metric = any($1::text[])
    window w7 as (partition by r.metric order by r.day range between interval '6 days' preceding and current row),
           w28 as (partition by r.metric order by r.day range between interval '34 days' preceding and interval '7 days' preceding)
  ), xs as (
    select xr.x, xr.day + case when cat.t = 'morning' and (select t from ty) = 'day' then 0 else 1 end yday, xr.x7 - xr.x28 v
      from xr join cat on cat.key = xr.x where xr.c7 >= 5 and xr.c28 >= 14
  ), ys as (
    select s.day, s.v from (
      select r.day, case when count(v) over w >= 14 then v - avg(v) over w end v
        from raw r where r.metric = $2::text
      window w as (order by r.day range between interval '28 days' preceding and interval '1 day' preceding)) s
     where s.v is not null and s.day between $4::date - $3::int + 1 and $4::date
  ), pairs as (
    select xs.x, ys.day d, xs.v xv, ys.v yv from xs join ys on ys.day = xs.yday
  ), rk as (
    select p.x, p.d,
           rank() over (partition by p.x order by p.xv) + (count(*) over (partition by p.x, p.xv) - 1) / 2.0 rx,
           rank() over (partition by p.x order by p.yv) + (count(*) over (partition by p.x, p.yv) - 1) / 2.0 ry
      from pairs p
  ), lg as (
    select rk.*, lag(rx) over w prx, lag(ry) over w pry, d - lag(d) over w gap from rk window w as (partition by x order by d)
  ), agg as (
    select lg.x, count(*)::int n, corr(rx, ry) rxy,
           greatest(coalesce(corr(rx, prx) filter (where gap = 1), 0), 0) r1x,
           greatest(coalesce(corr(ry, pry) filter (where gap = 1), 0), 0) r1y
      from lg group by lg.x
  )
  select x, n, least(n, greatest(4, n * (1 - r1x * r1y) / (1 + r1x * r1y)))::float8, rxy from agg
  $q$ using p_xs, p_y, p_days, p_end;
end $_$;

--
-- Name: discover_timing(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_timing(p_key text, p_grp text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case when p_grp in ('Sleep', 'Recovery') and p_key <> 'nap_min' then 'morning' else 'day' end
$$;

--
-- Name: insight_charts_refresh(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.insight_charts_refresh() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
-- Redraws the chart of every Insights card (scheduled weekly; see the cron job at the end of this file).
-- Each card's text lives in insight_cards (written by Claude in the weekly review); each chart is one block below,
-- keyed by the card's slug. To add a chart for a new card, add a block (begin ... exception ... end) that builds the
-- chart JSON and updates that slug. Chart types the Hub draws: 'bars' (cats + series), 'lines' (x + series).
-- These two starter charts work for anyone with an Oura ring; replace or extend them as the athlete's insights grow.
declare c jsonb; done int := 0; bad text[] := '{}'; t0 timestamptz := clock_timestamp();
begin
  -- 1. Nights out: HRV that night and the second night vs the 7 nights before, per Oura tag.
  begin
    with ev as (
      select distinct case when tag = 'Late Meal' then 'Late meal' else tag end k, start_day d
        from tags where category = 'oura' and tag in ('Alcohol', 'Late Meal', 'Travel', 'Hotel', 'Sauna')
      union select 'Alcohol', start_day from tags where category = 'life' and tag ilike '%alcohol%'),
    h as (select day, value from metric_daily where metric = 'hrv'),
    e as (select k, d, (select avg(value) from h where day between d - 7 and d - 1) base,
                 (select value from h where day = d + 1) n1, (select value from h where day = d + 2) n2 from ev),
    g as (select k, count(*) filter (where n1 is not null and base is not null) n, avg(n1 - base) a1, avg(n2 - base) a2,
                 count(*) filter (where n1 < base) lower,
                 array_position(array['Alcohol', 'Late meal', 'Travel', 'Hotel', 'Sauna'], k) ord from e group by k)
    select jsonb_build_object('type', 'bars', 'zero', true, 'ylabel', 'HRV vs the 7 nights before (ms)', 'unit', 'ms',
      'cats', jsonb_agg(k order by ord), 'n', jsonb_agg(n order by ord),
      'notes', jsonb_agg(lower || ' of ' || n || ' nights lower' order by ord),
      'series', jsonb_build_array(
        jsonb_build_object('name', 'That night', 'values', jsonb_agg(round(a1::numeric, 1) order by ord)),
        jsonb_build_object('name', 'Second night', 'values', jsonb_agg(round(a2::numeric, 1) order by ord))))
      into c from g;
    update insight_cards set chart = c, chart_at = now() where slug = 'nights_out'; done := done + 1;
  exception when others then bad := bad || ('nights_out: ' || left(sqlerrm, 80)); end;

  -- 2. Weekday: HRV the night after each day of the week, past year, illness days left out.
  begin
    with ill as (select day from a_tag_days td join tags t on t.id = td.tag_id where t.category = 'illness'),
         x as (select extract(isodow from day - 1)::int o, value hrv from metric_daily
                where metric = 'hrv' and day > current_date - 365 and day not in (select day from ill)),
         g as (select o, avg(hrv) hrv, count(*) n from x group by o)
    select jsonb_build_object('type', 'bars', 'unit', 'ms', 'ylabel', 'HRV the night after (ms)',
      'cats', jsonb_agg((array['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'])[o] order by o), 'n', jsonb_agg(n order by o),
      'series', jsonb_build_array(jsonb_build_object('name', 'HRV the night after', 'values', jsonb_agg(round(hrv::numeric, 1) order by o))))
      into c from g;
    update insight_cards set chart = c, chart_at = now() where slug = 'weekday'; done := done + 1;
  exception when others then bad := bad || ('weekday: ' || left(sqlerrm, 80)); end;

  insert into sync_log (job, started_at, finished_at, ok, rows, detail)
  values ('insight_charts', t0, clock_timestamp(), cardinality(bad) = 0, done,
          case when cardinality(bad) > 0 then array_to_string(bad, '; ') else done || ' charts redrawn' end);
  return done;
end $$;

--
-- Name: m_before_after(text, date, text, integer, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_before_after(p_metric text, p_split date DEFAULT NULL::date, p_tag text DEFAULT NULL::text, p_days_each integer DEFAULT 28, p_exclude_tags text[] DEFAULT NULL::text[]) RETURNS TABLE(metric text, split date, mode text, n_before integer, n_after integer, median_before numeric, median_after numeric, change numeric, change_pct numeric, u numeric, z numeric, p numeric, verdict text)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_split date := coalesce(p_split, (select min(start_day) from public.tags where tag = p_tag));
  v_mode text;
begin
  if v_split is null then raise exception 'm_before_after: give p_split or an existing p_tag'; end if;
  foreach v_mode in array array['raw','trend_adjusted'] loop
    return query
    with s0 as (
      select ms.day, ms.value v, (ms.day >= v_split) aft, (ms.day - v_split)::float8 t
        from public.m_series(p_metric, v_split - p_days_each, v_split + p_days_each - 1, false) ms
       where ms.value is not null and ms.day not in (select public.m_tagged_days(p_exclude_tags))
    ), fit as (
      select regr_intercept(v, t) a, regr_slope(v, t) b from s0 where not aft
    ), s as (
      select s0.day, case when v_mode = 'raw' then s0.v else s0.v - (fit.a + fit.b * s0.t) end v, s0.aft
        from s0, fit
    ), r as (
      select s.*, rank() over (order by v) + (count(*) over (partition by v) - 1) / 2.0 rk from s
    ), agg as (
      select count(*) filter (where not aft)::int n1, count(*) filter (where aft)::int n2,
             sum(rk) filter (where not aft) r1,
             percentile_cont(0.5) within group (order by v) filter (where not aft) m1,
             percentile_cont(0.5) within group (order by v) filter (where aft) m2,
             (select coalesce(sum(t ^ 3 - t), 0) from (select count(*)::float8 t from s group by v) q) tie_term
        from r
    ), u as (
      select a.*, a.r1 - a.n1 * (a.n1 + 1) / 2.0 u1,
             sqrt(a.n1 * a.n2 / 12.0 * ((a.n1 + a.n2 + 1) - a.tie_term / nullif((a.n1 + a.n2) * (a.n1 + a.n2 - 1), 0))) sd
        from agg a
    )
    select p_metric, v_split, v_mode, u.n1, u.n2, round(u.m1::numeric, 3), round(u.m2::numeric, 3),
           round((u.m2 - u.m1)::numeric, 3),
           case when v_mode = 'raw' then round((100 * (u.m2 - u.m1) / nullif(abs(u.m1), 0))::numeric, 1) end,
           round(u.u1::numeric, 1),
           round(((u.n1 * u.n2 / 2.0 - u.u1) / nullif(u.sd, 0))::numeric, 2),
           round((2 * (1 - public.m_phi(abs((u.u1 - u.n1 * u.n2 / 2.0) / nullif(u.sd, 0)))))::numeric, 4),
           case when least(u.n1, u.n2) < 7 then 'too early to say'
                when 2 * (1 - public.m_phi(abs((u.u1 - u.n1 * u.n2 / 2.0) / nullif(u.sd, 0)))) < 0.05 then 'changed'
                else 'no clear change' end
      from u;
  end loop;
end $$;

--
-- Name: m_cache_age(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_cache_age() RETURNS TABLE(refreshed_at timestamp with time zone, rows integer)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select finished_at, sync_log.rows from public.sync_log where job = 'metric_refresh' and ok order by finished_at desc limit 1;
$$;

--
-- Name: m_corr(text, text, integer, date, integer, boolean, text, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_corr(p_x text, p_y text, p_days integer DEFAULT 365, p_end date DEFAULT NULL::date, p_lag integer DEFAULT 0, p_detrend boolean DEFAULT false, p_control text DEFAULT NULL::text, p_exclude_tags text[] DEFAULT NULL::text[]) RETURNS TABLE(x text, y text, lag integer, detrended boolean, control text, n integer, n_eff numeric, rho numeric, ci_lo numeric, ci_hi numeric, p numeric, verdict text)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select p_x, p_y, p_lag, p_detrend, p_control, coalesce(c.n, 0), round(c.n_eff::numeric, 1), round(c.rho::numeric, 3),
         round(s.ci_lo::numeric, 3), round(s.ci_hi::numeric, 3), round(s.p::numeric, 4),
         case when coalesce(c.n, 0) < 30 or c.rho is null then 'too early to say'
              when s.p < 0.05 and abs(c.rho) >= 0.3 then 'strict'
              when s.p < 0.05 or abs(c.rho) >= 2 / sqrt(c.n) then 'possible'
              else 'no link' end
    from (select 1) one
    left join public.m_corr_core(array[p_x], p_y, p_days, p_end, array[p_lag], p_detrend, p_control, p_exclude_tags) c on true
    left join lateral public.m_rho_stats(c.rho, c.n_eff) s on true;
$$;

--
-- Name: m_corr_core(text[], text, integer, date, integer[], boolean, text, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_corr_core(p_xs text[], p_y text, p_days integer, p_end date, p_lags integer[], p_detrend boolean, p_control text, p_exclude_tags text[]) RETURNS TABLE(x text, lag integer, n integer, n_eff double precision, rho double precision)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $_$
begin
  -- Dynamic SQL so every call gets a plan for its own arguments (the generic plan took 9-35 s for a scan).
  return query execute $q$
  with e as (
    select coalesce($4::date, (now() at time zone '__TIMEZONE__')::date) e,
           coalesce($4::date, (now() at time zone '__TIMEZONE__')::date) - $3::integer + 1 s,
           (select max(l) from unnest($5::integer[]) l) ml
  ), raw as (
    select m.metric, m.day, m.value::double precision v
      from public.metric_daily m, e
     where m.metric = any($1::text[] || $2::text || coalesce($7::text, $2::text)) and m.day between e.s - e.ml - 28 and e.e
  ), ser as (
    select metric, day,
           case when not $6::boolean then v
                when count(v) over w >= 14 then v - avg(v) over w end v
      from raw
    window w as (partition by metric order by day range between interval '28 days' preceding and interval '1 day' preceding)
  ), tagged as (
    select public.m_tagged_days($8::text[]) as day
  ), ys as (
    select s.day, s.v from ser s, e
     where s.metric = $2::text and s.day between e.s and e.e and s.v is not null
       and not exists (select 1 from tagged t where t.day = s.day)
  ), zs as (
    select s.day, s.v from ser s where s.metric = $7::text and s.v is not null
  ), xsh as (
    select s.metric x, l lag, s.day + l yday, s.v
      from ser s cross join unnest($5::integer[]) l
     where s.metric = any($1::text[]) and s.v is not null
       and not exists (select 1 from tagged t where t.day = s.day)
  ), pairs as (
    select xsh.x, xsh.lag, ys.day d, xsh.v xv, ys.v yv, zs.v zv
      from xsh
      join ys on ys.day = xsh.yday
      left join zs on zs.day = ys.day
     where ($7::text is null or zs.v is not null)
  ), rk as (
    select x, lag, d,
           rank() over (partition by x, lag order by xv) + (count(*) over (partition by x, lag, xv) - 1) / 2.0 rx,
           rank() over (partition by x, lag order by yv) + (count(*) over (partition by x, lag, yv) - 1) / 2.0 ry,
           rank() over (partition by x, lag order by zv) + (count(*) over (partition by x, lag, zv) - 1) / 2.0 rz
      from pairs
  ), lg as (
    select rk.*, lag(rx) over w prx, lag(ry) over w pry, d - lag(d) over w gap
      from rk window w as (partition by x, lag order by d)
  ), agg as (
    select x, lag, count(*)::int n,
           corr(rx, ry) rxy, corr(rx, rz) rxz, corr(ry, rz) ryz,
           greatest(coalesce(corr(rx, prx) filter (where gap = 1), 0), 0) r1x,
           greatest(coalesce(corr(ry, pry) filter (where gap = 1), 0), 0) r1y
      from lg group by x, lag
  )
  select x, lag, n,
         least(n, greatest(4, n * (1 - r1x * r1y) / (1 + r1x * r1y))) - case when $7::text is null then 0 else 1 end,
         case when $7::text is null then rxy
              else (rxy - rxz * ryz) / nullif(sqrt((1 - rxz ^ 2) * (1 - ryz ^ 2)), 0) end
    from agg
  $q$ using p_xs, p_y, p_days, p_end, p_lags, p_detrend, p_control, p_exclude_tags;
end $_$;

--
-- Name: m_holt(text, integer, integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_holt(p_metric text, p_horizon integer DEFAULT 30, p_days integer DEFAULT 180, p_end date DEFAULT NULL::date) RETURNS TABLE(day date, actual numeric, fitted numeric, lo80 numeric, hi80 numeric, is_forecast boolean, alpha numeric, beta numeric, n integer)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_end date := coalesce(p_end, (now() at time zone '__TIMEZONE__')::date);
  ys double precision[]; ds date[]; k integer;
  a double precision; b double precision; best_a double precision; best_b double precision; best_sse double precision;
  lvl double precision; trd double precision; prev double precision; sse double precision; f double precision; sd double precision;
  i integer; h integer; fit double precision[];
begin
  select array_agg(value order by s.day), array_agg(s.day order by s.day) into ys, ds
    from public.m_series(p_metric, v_end - p_days + 1, v_end) s where value is not null;
  k := coalesce(array_length(ys, 1), 0);
  if k < 30 then
    return query select null::date, null::numeric, null::numeric, null::numeric, null::numeric, null::boolean,
                        null::numeric, null::numeric, k;
    return;
  end if;
  best_sse := 'infinity';
  foreach a in array array[0.05,0.1,0.15,0.2,0.3,0.4,0.5,0.6,0.8]::float8[] loop
    foreach b in array array[0.01,0.02,0.05,0.1,0.2,0.3]::float8[] loop
      lvl := ys[1]; trd := (ys[least(8, k)] - ys[1]) / (least(8, k) - 1); sse := 0;
      for i in 2..k loop
        f := lvl + trd; sse := sse + (ys[i] - f) ^ 2;
        prev := lvl; lvl := a * ys[i] + (1 - a) * (lvl + trd); trd := b * (lvl - prev) + (1 - b) * trd;
      end loop;
      if sse < best_sse then best_sse := sse; best_a := a; best_b := b; end if;
    end loop;
  end loop;
  a := best_a; b := best_b; sd := sqrt(best_sse / (k - 1));
  lvl := ys[1]; trd := (ys[least(8, k)] - ys[1]) / (least(8, k) - 1); fit := array[ys[1]];
  for i in 2..k loop
    fit := fit || (lvl + trd);
    prev := lvl; lvl := a * ys[i] + (1 - a) * (lvl + trd); trd := b * (lvl - prev) + (1 - b) * trd;
  end loop;
  for i in 1..k loop
    return query select ds[i], round(ys[i]::numeric, 3), round(fit[i]::numeric, 3), null::numeric, null::numeric, false,
                        a::numeric, b::numeric, k;
  end loop;
  for h in 1..p_horizon loop
    f := lvl + h * trd;
    -- Holt prediction variance: sd^2 (1 + sum_{j<h} alpha^2 (1 + j beta)^2)
    return query select v_end + h, null::numeric, round(f::numeric, 3),
      round((f - 1.2816 * sd * sqrt(1 + (select coalesce(sum((a * (1 + j * b)) ^ 2), 0) from generate_series(1, h - 1) j)))::numeric, 3),
      round((f + 1.2816 * sd * sqrt(1 + (select coalesce(sum((a * (1 + j * b)) ^ 2), 0) from generate_series(1, h - 1) j)))::numeric, 3),
      true, a::numeric, b::numeric, k;
  end loop;
end $$;

--
-- Name: m_kpi(text, text, text, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_kpi(p_metric text, p_stat text DEFAULT 'avg7'::text, p_compare text DEFAULT 'normal90'::text, p_end date DEFAULT NULL::date) RETURNS TABLE(metric text, name text, unit text, stat text, compare text, value numeric, base numeric, base_sd numeric, change numeric, change_pct numeric, z numeric, verdict text, n integer, base_n integer)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with c as (select * from public.metric_catalog where key = p_metric),
  e as (select coalesce(p_end, (now() at time zone '__TIMEZONE__')::date) e,
               case when p_stat in ('avg28','sum28') then 28 when p_stat = 'latest' then 1 else 7 end w),
  daily as (
    select m.day, m.value from public.metric_daily m, e
     where m.metric = p_metric and m.day between e.e - 364 - e.w - 120 and e.e
  ),
  -- Running totals over a full calendar: the window for day t is total(t) - total(t - w), one pass instead of a day-by-day join.
  cal as (
    select t::date t,
           sum(coalesce(dd.s, 0)) over (order by t) cs, sum(coalesce(dd.k, 0)) over (order by t) ck, sum(coalesce(dd.r, 0)) over (order by t) cr
      from e cross join generate_series(e.e - 364 - e.w - 120, e.e, interval '1 day') t
      left join (select day, sum(value) s, count(value) k, count(*) r from daily group by day) dd on dd.day = t::date
  ),
  win as (
    select t, cs - lag(cs, e.w, 0::numeric) over (order by t) s, (ck - lag(ck, e.w, 0::numeric) over (order by t))::int k,
           cr - lag(cr, e.w, 0::numeric) over (order by t) r
      from cal, e
  ),
  st as (
    select win.t, case when win.k = 0 then null when p_stat like 'sum%' then win.s else win.s / win.k end v, win.k n
      from win, e where win.r > 0 and win.t >= e.e - 364 - e.w - 90
  ),
  cur as (
    select case when p_stat = 'latest' then (select d.value from daily d, e where d.day <= e.e order by d.day desc limit 1)
                else (select v from st, e where st.t = e.e) end v,
           (select n from st, e where st.t = e.e) n
  ),
  nrm as (select avg(v) mu, stddev_samp(v) sd, count(*)::int bn from st, e where st.t between e.e - e.w - 89 and e.e - e.w),
  ly as (select v from st, e where st.t = e.e - 364),
  b as (select case when p_compare = 'lastyear' then (select v from ly) else nrm.mu end base, nrm.sd, nrm.bn from nrm)
  select c.key, c.name, c.unit, p_stat, p_compare, round(cur.v, c.decimals), round(b.base, c.decimals), round(b.sd, c.decimals),
         round(cur.v - b.base, c.decimals), round(100 * (cur.v - b.base) / nullif(abs(b.base), 0), 1),
         round((cur.v - b.base) / nullif(b.sd, 0), 2),
         case when cur.v is null then 'no data'
              when b.base is null or b.bn < 14 then 'too early to say'
              when abs((cur.v - b.base) / nullif(b.sd, 0)) < 1 then 'normal'
              when c.higher_better is null then case when cur.v > b.base then 'high' else 'low' end
              when ((cur.v - b.base) > 0) = c.higher_better then 'better' else 'worse' end,
         coalesce(cur.n, 0), b.bn
    from c, cur, b;
$$;

--
-- Name: m_phi(double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_phi(x double precision) RETURNS double precision
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select 0.5 * (1 + erf(x / sqrt(2.0)));
$$;

--
-- Name: m_refresh(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_refresh() RETURNS TABLE(refreshed_at timestamp with time zone, rows bigint, ms integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare t0 timestamptz := clock_timestamp(); n bigint;
begin
  if (select relispopulated from pg_class where oid = 'public.metric_daily'::regclass) then
    refresh materialized view concurrently public.metric_daily;
  else
    refresh materialized view public.metric_daily;
  end if;
  select count(*) into n from public.metric_daily;
  insert into public.sync_log (job, started_at, finished_at, ok, rows, detail)
  values ('metric_refresh', t0, clock_timestamp(), true, n, null);
  return query select clock_timestamp(), n, (extract(epoch from clock_timestamp() - t0) * 1000)::int;
end $$;

--
-- Name: m_rho_stats(double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_rho_stats(p_rho double precision, p_n_eff double precision, OUT ci_lo double precision, OUT ci_hi double precision, OUT p double precision) RETURNS record
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select tanh(z - 1.96 * se), tanh(z + 1.96 * se), 2 * (1 - public.m_phi(abs(z) / se))
    from (select atanh(least(greatest(p_rho, -0.9999), 0.9999)) z,
                 case when p_n_eff > 3 then sqrt(1.06 / (p_n_eff - 3)) end se) q
   where p_rho is not null and p_n_eff > 3;
$$;

--
-- Name: m_scan(text, integer, date, boolean, integer, text[], text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_scan(p_target text, p_days integer DEFAULT 365, p_end date DEFAULT NULL::date, p_detrend boolean DEFAULT true, p_max_lag integer DEFAULT 3, p_exclude_tags text[] DEFAULT NULL::text[], p_groups text[] DEFAULT NULL::text[]) RETURNS TABLE(metric text, name text, grp text, best_lag integer, n integer, n_eff numeric, rho numeric, ci_lo numeric, ci_hi numeric, p numeric, q numeric, verdict text)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with xs as (
    select array_agg(key) k from public.metric_catalog
     where active and key <> p_target and (p_groups is null or grp = any(p_groups))
  ), c as (
    select c.*, s.ci_lo, s.ci_hi, s.p
      from xs, public.m_corr_core(xs.k, p_target, p_days, p_end, array(select generate_series(0, p_max_lag)),
                                  p_detrend, null, p_exclude_tags) c
      cross join lateral public.m_rho_stats(c.rho, c.n_eff) s
     where c.n >= 5
  ), ranked as (
    select c.*, row_number() over (order by c.p) k, count(*) over () m from c
  ), bh as (
    select r.*, least(1, min(r.p * r.m / r.k) over (order by r.k desc rows between unbounded preceding and current row)) qv
      from ranked r
  ), best as (
    select distinct on (b.x) b.* from bh b order by b.x, b.p, b.lag
  )
  select b.x, mc.name, mc.grp, b.lag, b.n, round(b.n_eff::numeric, 1), round(b.rho::numeric, 3),
         round(b.ci_lo::numeric, 3), round(b.ci_hi::numeric, 3), round(b.p::numeric, 4), round(b.qv::numeric, 4),
         case when b.n < 30 then 'too early to say'
              when b.qv < 0.05 and abs(b.rho) >= 0.3 then 'strict'
              when b.qv < 0.05 then 'possible'
              else 'no link' end
    from best b join public.metric_catalog mc on mc.key = b.x
   order by (b.n >= 30) desc, b.qv, abs(b.rho) desc;
$$;

--
-- Name: m_series(text, date, date, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_series(p_metric text, p_start date, p_end date, p_detrend boolean DEFAULT false) RETURNS TABLE(day date, value double precision)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with s as (
    select m.day, m.value::double precision v,
           avg(m.value::double precision) over w prior_mean,
           count(m.value) over w prior_n
      from public.metric_daily m
     where m.metric = p_metric and m.day between p_start - 28 and p_end
    window w as (order by m.day range between interval '28 days' preceding and interval '1 day' preceding)
  )
  select s.day, case when p_detrend then case when s.prior_n >= 14 then s.v - s.prior_mean end else s.v end
    from s where s.day between p_start and p_end;
$$;

--
-- Name: m_tagged_days(text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_tagged_days(p_tags text[]) RETURNS SETOF date
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select distinct day from public.a_tag_days
   where p_tags is not null and ('*' = any(p_tags) or tag = any(p_tags));
$$;

--
-- Name: m_threshold(text, text, numeric, integer, integer, date, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.m_threshold(p_x text, p_y text, p_threshold numeric, p_lag integer DEFAULT 0, p_days integer DEFAULT 365, p_end date DEFAULT NULL::date, p_exclude_tags text[] DEFAULT NULL::text[]) RETURNS TABLE(x text, y text, threshold numeric, lag integer, n_below integer, n_above integer, median_below numeric, median_above numeric, mean_below numeric, mean_above numeric, p numeric, verdict text)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  with e as (select coalesce(p_end, (now() at time zone '__TIMEZONE__')::date) e),
  s as (
    select (xs.value >= p_threshold) above, ys.value v
      from e, public.m_series(p_x, e.e - p_days + 1 - p_lag, e.e - p_lag) xs
      join public.m_series(p_y, (select e from e) - p_days + 1, (select e from e)) ys on ys.day = xs.day + p_lag
     where xs.value is not null and ys.value is not null
       and xs.day not in (select public.m_tagged_days(p_exclude_tags))
       and ys.day not in (select public.m_tagged_days(p_exclude_tags))
  ), r as (select s.*, rank() over (order by v) + (count(*) over (partition by v) - 1) / 2.0 rk from s),
  a as (
    select count(*) filter (where not above)::int n1, count(*) filter (where above)::int n2,
           sum(rk) filter (where not above) r1,
           percentile_cont(0.5) within group (order by v) filter (where not above) md1,
           percentile_cont(0.5) within group (order by v) filter (where above) md2,
           avg(v) filter (where not above) mn1, avg(v) filter (where above) mn2
      from r
  ), z as (
    select a.*, (a.r1 - a.n1 * (a.n1 + 1) / 2.0 - a.n1 * a.n2 / 2.0)
                / nullif(sqrt(a.n1 * a.n2 * (a.n1 + a.n2 + 1) / 12.0), 0) zz
      from a
  )
  select p_x, p_y, p_threshold, p_lag, n1, n2, round(md1::numeric, 3), round(md2::numeric, 3),
         round(mn1::numeric, 3), round(mn2::numeric, 3),
         round((2 * (1 - public.m_phi(abs(zz))))::numeric, 4),
         case when least(n1, n2) < 7 then 'too early to say'
              when 2 * (1 - public.m_phi(abs(zz))) < 0.05 then 'differs' else 'no clear difference' end
    from z;
$$;

--
-- Name: save_card_feedback(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_card_feedback(fb jsonb) RETURNS text
    LANGUAGE sql
    SET search_path TO 'public'
    AS $$
  insert into public.card_feedback as c (card_id, date, variant, rpe, energy_before, energy_after, body_flags,
    flag_region, flag_score, fed, fed_size, last_meal_time, last_meal_day, location, start_time, notes, saved_at, source, updated_at)
  values (fb->>'cardId', (fb->>'date')::date, fb->>'variant', (fb->>'rpe')::smallint,
    (fb->>'energyBefore')::smallint, (fb->>'energyAfter')::smallint, fb->>'bodyFlags', fb->>'flagRegion',
    (fb->>'flagScore')::smallint, fb->>'fed',
    case when fb->>'fed' = 'fed' and fb->>'fedSize' in ('snack','meal') then fb->>'fedSize' end, nullif(fb->>'lastMealTime', '')::time,
    case when fb->>'lastMealDay' in ('today','yesterday') then fb->>'lastMealDay' end, fb->>'location',
    nullif(fb->>'startTime', '')::time, fb->>'notes', (fb->>'savedAt')::timestamptz,
    coalesce(fb->>'source', 'card page'), now())
  on conflict (card_id) do update set date = excluded.date, variant = excluded.variant, rpe = excluded.rpe,
    energy_before = excluded.energy_before, energy_after = excluded.energy_after, body_flags = excluded.body_flags,
    flag_region = excluded.flag_region, flag_score = excluded.flag_score, fed = excluded.fed,
    -- a page that does not send fedSize must not wipe a size already saved
    fed_size = case when excluded.fed is distinct from 'fed' then null when fb ? 'fedSize' then excluded.fed_size else c.fed_size end,
    last_meal_time = excluded.last_meal_time, last_meal_day = excluded.last_meal_day, location = excluded.location,
    start_time = excluded.start_time, notes = excluded.notes, saved_at = excluded.saved_at, source = excluded.source,
    updated_at = now()
  returning c.card_id;
$$;

--
-- Name: save_injury_entry(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_injury_entry(e jsonb) RETURNS text
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $_$
declare sp text[];
begin
  if e->>'kind' = 'checkin' then
    if jsonb_typeof(e->'sleepPositions') = 'array' then
      select coalesce(array_agg(x), '{}') into sp from jsonb_array_elements_text(e->'sleepPositions') as t(x)
        where x in ('back','side','stomach','unsure');
    elsif coalesce(e->>'sleepPosition','') in ('back','side','stomach','unsure') then
      sp := array[e->>'sleepPosition'];
    end if;
    insert into injury_checkins as c (injury_id, date, day_n, phase, pain_rest, pain_worst, stiffness, vs_yesterday,
      range, drills, exercises, sessions, sleep_position, sleep_positions, red_flags, triggers, notes, saved_at, source, updated_at)
    values (e->>'injuryId', (e->>'date')::date, (e->>'dayN')::smallint, (e->>'phase')::smallint,
      (e->>'painRest')::smallint, (e->>'painWorst')::smallint, (e->>'stiffness')::smallint, e->>'vsYesterday',
      e->'range', e->'drills', e->'exercises', e->'sessions', coalesce(nullif(array_to_string(sp, '+'), ''), e->>'sleepPosition'), sp,
      coalesce((e->>'redFlags')::boolean, false),
      e->>'triggers', e->>'notes', (e->>'savedAt')::timestamptz, coalesce(e->>'source','injury tracker'), now())
    on conflict (injury_id, date) do update set day_n = excluded.day_n, phase = excluded.phase,
      pain_rest = excluded.pain_rest, pain_worst = excluded.pain_worst, stiffness = excluded.stiffness,
      vs_yesterday = excluded.vs_yesterday, range = excluded.range, drills = excluded.drills, exercises = excluded.exercises,
      sessions = excluded.sessions, sleep_position = excluded.sleep_position, sleep_positions = excluded.sleep_positions,
      red_flags = excluded.red_flags, triggers = excluded.triggers, notes = excluded.notes, saved_at = excluded.saved_at,
      source = excluded.source, updated_at = now();
    delete from rehab_exercise_log where injury_id = e->>'injuryId' and date = (e->>'date')::date;
    if jsonb_typeof(e->'exercises') = 'array' then
      insert into rehab_exercise_log (injury_id, date, seq, drill_id, session_start, session_minutes, time_of_day,
        step, sets, reps, hold_sec, unit, load, per_side, felt)
      select e->>'injuryId', (e->>'date')::date, x.n::smallint, x.v->>'drillId', s.st, s.mins,
        case when s.st is null then (case when x.v->>'time' in ('morning','midday','afternoon','evening') then x.v->>'time' end)
             when s.st < '11:00' then 'morning' when s.st < '14:00' then 'midday' when s.st < '18:00' then 'afternoon' else 'evening' end,
        (x.v->>'step')::smallint, (x.v->>'sets')::smallint, (x.v->>'reps')::numeric, (x.v->>'hold')::numeric,
        coalesce(nullif(x.v->>'unit',''), 'reps'),
        nullif(x.v->>'load',''), coalesce((x.v->>'perSide')::boolean, false), nullif(x.v->>'felt','')
      from jsonb_array_elements(e->'exercises') with ordinality as x(v, n)
      cross join lateral (select case when coalesce(x.v->>'start','') ~ '^\d{1,2}:\d{2}$' then (x.v->>'start')::time end as st,
        case when coalesce(x.v->>'minutes','') ~ '^\d{1,3}$' then (x.v->>'minutes')::smallint end as mins) s
      where coalesce(x.v->>'drillId','') <> '';
    end if;
    return 'checkin ' || (e->>'injuryId') || ' ' || (e->>'date');
  elsif e->>'kind' = 'report' then
    insert into injury_reports as r (report_id, region, side, data, reported_at, source, updated_at)
    values (e->>'reportId', e->>'region', e->>'side', e, (e->>'savedAt')::timestamptz, coalesce(e->>'source','injury tracker'), now())
    on conflict (report_id) do update set region = excluded.region, side = excluded.side, data = excluded.data,
      reported_at = excluded.reported_at, updated_at = now();
    return 'report ' || (e->>'reportId');
  elsif e->>'kind' = 'video' then
    insert into rehab_video_feedback as v (video_id, rating, note, saved_at, updated_at)
    values (e->>'videoId', e->>'rating', e->>'note', (e->>'savedAt')::timestamptz, now())
    on conflict (video_id) do update set rating = excluded.rating, note = excluded.note,
      saved_at = excluded.saved_at, updated_at = now();
    return 'video ' || (e->>'videoId');
  elsif e->>'kind' = 'pref' then
    if coalesce(e->>'pref','') not in ('keep','skip','none') then raise exception 'bad pref %', e->>'pref'; end if;
    insert into rehab_drill_prefs as p (drill_id, pref, saved_at, updated_at)
    values (e->>'drillId', e->>'pref', (e->>'savedAt')::timestamptz, now())
    on conflict (drill_id) do update set pref = excluded.pref, saved_at = excluded.saved_at, updated_at = now();
    return 'pref ' || (e->>'drillId') || ' ' || (e->>'pref');
  end if;
  raise exception 'unknown kind %', e->>'kind';
end $_$;

--
-- Name: save_rehab_analysis(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_rehab_analysis(a jsonb) RETURNS text
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  insert into rehab_daily_analysis as r (date, injury_id, status, headline, journal, recovery, training, next, written_at, author)
  values ((a->>'date')::date, a->>'injuryId', a->>'status', a->>'headline', a->>'journal', a->>'recovery',
    a->>'training', a->>'next', now(), coalesce(a->>'author', 'daily rehab routine'))
  on conflict (date, injury_id) do update set status = excluded.status, headline = excluded.headline,
    journal = excluded.journal, recovery = excluded.recovery, training = excluded.training, next = excluded.next,
    written_at = now(), author = excluded.author;
  return 'analysis ' || (a->>'injuryId') || ' ' || (a->>'date');
end $$;

--
-- Name: tag_from_oura(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tag_from_oura(d jsonb) RETURNS TABLE(tag text, start_day date, end_day date, effect_start date, effect_end date, note text, oura_id text)
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce(nullif(d->>'custom_name',''),
                  initcap(replace(replace(regexp_replace(d->>'tag_type_code','^tag_(generic_|sleep_)?',''),'latemeal','late_meal'),'_',' '))),
         (d->>'start_day')::date,
         nullif(d->>'end_day','')::date,
         (d->>'start_day')::date,
         coalesce(nullif(d->>'end_day','')::date, (d->>'start_day')::date) + 1,
         nullif(d->>'comment',''),
         d->>'id';
$$;

--
-- Name: tags_default_category(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tags_default_category() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if new.category is null or (new.source = 'oura' and new.category = 'life') then
    new.category := case when new.source = 'oura' then 'oura' else 'life' end;
  end if;
  return new;
end $$;

--
-- Name: tags_sync_oura(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tags_sync_oura() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.data_type = 'enhanced_tag' then
    insert into public.tags (tag, start_day, end_day, effect_start, effect_end, note, source, oura_id)
    select t.tag, t.start_day, t.end_day, t.effect_start, t.effect_end, t.note, 'oura', t.oura_id
      from public.tag_from_oura(new.data) t
    on conflict (oura_id) do update set tag = excluded.tag, start_day = excluded.start_day, end_day = excluded.end_day,
      effect_start = excluded.effect_start, effect_end = excluded.effect_end, note = excluded.note, updated_at = now();
  end if;
  return new;
end $$;

--
-- Name: bodyweight_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.bodyweight_log (
    id bigint NOT NULL,
    measured_at timestamp with time zone NOT NULL,
    weight_lb numeric(5,1) NOT NULL,
    context text DEFAULT 'other'::text NOT NULL,
    source text DEFAULT 'chat'::text NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT bodyweight_log_context_check CHECK ((context = ANY (ARRAY['morning_fasted'::text, 'post_workout'::text, 'other'::text]))),
    CONSTRAINT bodyweight_log_weight_lb_check CHECK (((weight_lb >= (80)::numeric) AND (weight_lb <= (400)::numeric)))
);

--
-- Name: a_bodyweight; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_bodyweight WITH (security_invoker='true') AS
 WITH r AS (
         SELECT ((bodyweight_log.measured_at AT TIME ZONE '__TIMEZONE__'::text))::date AS day,
            bodyweight_log.weight_lb,
            bodyweight_log.context
           FROM public.bodyweight_log
        ), d AS (
         SELECT r.day,
            (COALESCE(avg(r.weight_lb) FILTER (WHERE (r.context = 'morning_fasted'::text)), avg(r.weight_lb)))::numeric(5,1) AS weight_lb,
                CASE
                    WHEN bool_or((r.context = 'morning_fasted'::text)) THEN 'morning_fasted'::text
                    ELSE min(r.context)
                END AS context,
            count(*) AS readings
           FROM r
          GROUP BY r.day
        )
 SELECT day,
    weight_lb,
    context,
    readings,
    round(avg(weight_lb) OVER (ORDER BY day RANGE BETWEEN '6 days'::interval PRECEDING AND CURRENT ROW), 1) AS trend_7d,
    round(avg(weight_lb) OVER (ORDER BY day RANGE BETWEEN '27 days'::interval PRECEDING AND CURRENT ROW), 1) AS trend_28d
   FROM d;

--
-- Name: oura_documents; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.oura_documents (
    data_type text NOT NULL,
    id text NOT NULL,
    day date,
    data jsonb NOT NULL,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: a_daily_recovery; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_daily_recovery WITH (security_invoker='true') AS
 WITH daily AS (
         SELECT DISTINCT ON (o.data_type, o.day) o.data_type,
            o.day,
            o.data
           FROM public.oura_documents o
          WHERE ((o.data_type = ANY (ARRAY['daily_readiness'::text, 'daily_sleep'::text, 'daily_activity'::text, 'daily_stress'::text, 'daily_resilience'::text, 'daily_spo2'::text])) AND (o.day IS NOT NULL))
          ORDER BY o.data_type, o.day, ( SELECT count(*) AS count
                   FROM jsonb_each(o.data) e(key, value)
                  WHERE (e.value <> 'null'::jsonb)) DESC, o.id DESC
        ), ls AS (
         SELECT DISTINCT ON (oura_documents.day) oura_documents.day,
            oura_documents.data
           FROM public.oura_documents
          WHERE ((oura_documents.data_type = 'sleep'::text) AND ((oura_documents.data ->> 'type'::text) = 'long_sleep'::text))
          ORDER BY oura_documents.day, ((oura_documents.data ->> 'total_sleep_duration'::text))::integer DESC NULLS LAST
        ), naps AS (
         SELECT oura_documents.day,
            ((sum(((oura_documents.data ->> 'total_sleep_duration'::text))::integer))::numeric / 60.0) AS nap_min
           FROM public.oura_documents
          WHERE ((oura_documents.data_type = 'sleep'::text) AND ((oura_documents.data ->> 'type'::text) = ANY (ARRAY['late_nap'::text, 'sleep'::text, 'rest'::text])))
          GROUP BY oura_documents.day
        ), ow AS (
         SELECT oura_documents.day,
            sum((EXTRACT(epoch FROM (((oura_documents.data ->> 'end_datetime'::text))::timestamp with time zone - ((oura_documents.data ->> 'start_datetime'::text))::timestamp with time zone)) / 60.0)) AS other_activity_min,
            sum((EXTRACT(epoch FROM (((oura_documents.data ->> 'end_datetime'::text))::timestamp with time zone - ((oura_documents.data ->> 'start_datetime'::text))::timestamp with time zone)) / 60.0)) FILTER (WHERE ((oura_documents.data ->> 'intensity'::text) = ANY (ARRAY['moderate'::text, 'hard'::text]))) AS other_activity_mod_min
           FROM public.oura_documents
          WHERE ((oura_documents.data_type = 'workout'::text) AND (COALESCE((oura_documents.data ->> 'activity'::text), ''::text) <> 'running'::text))
          GROUP BY oura_documents.day
        ), tags AS (
         SELECT ((oura_documents.data ->> 'start_day'::text))::date AS day,
            array_agg(COALESCE((oura_documents.data ->> 'custom_name'::text), (oura_documents.data ->> 'tag_type_code'::text)) ORDER BY (oura_documents.data ->> 'start_time'::text)) AS tags
           FROM public.oura_documents
          WHERE (oura_documents.data_type = 'enhanced_tag'::text)
          GROUP BY ((oura_documents.data ->> 'start_day'::text))::date
        )
 SELECT d.day,
    ((dr.data ->> 'score'::text))::integer AS readiness,
    (((dr.data -> 'contributors'::text) ->> 'recovery_index'::text))::integer AS recovery_index,
    ((dr.data ->> 'temperature_deviation'::text))::numeric AS temp_dev,
    ((ds.data ->> 'score'::text))::integer AS sleep_score,
    ((ls.data ->> 'average_hrv'::text))::numeric AS hrv,
    ((ls.data ->> 'lowest_heart_rate'::text))::numeric AS rhr,
    ((ls.data ->> 'average_heart_rate'::text))::numeric AS sleep_avg_hr,
    ((ls.data ->> 'average_breath'::text))::numeric AS breath_rate,
    round((((ls.data ->> 'total_sleep_duration'::text))::numeric / (3600)::numeric), 2) AS sleep_h,
    round((((ls.data ->> 'deep_sleep_duration'::text))::numeric / (3600)::numeric), 2) AS deep_h,
    round((((ls.data ->> 'rem_sleep_duration'::text))::numeric / (3600)::numeric), 2) AS rem_h,
    ((ls.data ->> 'efficiency'::text))::integer AS sleep_efficiency,
    round((((ls.data ->> 'latency'::text))::numeric / (60)::numeric), 1) AS sleep_latency_min,
    round((EXTRACT(epoch FROM (((((ls.data ->> 'bedtime_start'::text))::timestamp with time zone AT TIME ZONE '__TIMEZONE__'::text) - '18:00:00'::interval))::time without time zone) / (3600)::numeric), 2) AS bedtime_h_after_6pm,
    round((EXTRACT(epoch FROM ((((ls.data ->> 'bedtime_end'::text))::timestamp with time zone AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) / (3600)::numeric), 2) AS wake_h,
    COALESCE(n.nap_min, (0)::numeric) AS nap_min,
    ((da.data ->> 'steps'::text))::integer AS steps,
    ((da.data ->> 'active_calories'::text))::integer AS active_cal,
    round(((((da.data ->> 'high_activity_time'::text))::numeric + ((da.data ->> 'medium_activity_time'::text))::numeric) / (60)::numeric), 0) AS mod_high_activity_min,
    round((((da.data ->> 'sedentary_time'::text))::numeric / (3600)::numeric), 1) AS sedentary_h,
    round((((st.data ->> 'stress_high'::text))::numeric / (60)::numeric), 0) AS stress_high_min,
    round((((st.data ->> 'recovery_high'::text))::numeric / (60)::numeric), 0) AS recovery_high_min,
    (st.data ->> 'day_summary'::text) AS stress_summary,
        CASE (rs.data ->> 'level'::text)
            WHEN 'limited'::text THEN 1
            WHEN 'adequate'::text THEN 2
            WHEN 'solid'::text THEN 3
            WHEN 'strong'::text THEN 4
            WHEN 'exceptional'::text THEN 5
            ELSE NULL::integer
        END AS resilience,
        CASE jsonb_typeof((sp.data -> 'spo2_percentage'::text))
            WHEN 'number'::text THEN (((sp.data -> 'spo2_percentage'::text))::text)::numeric
            WHEN 'object'::text THEN (((sp.data -> 'spo2_percentage'::text) ->> 'average'::text))::numeric
            ELSE NULL::numeric
        END AS spo2,
        CASE jsonb_typeof((sp.data -> 'breathing_disturbance_index'::text))
            WHEN 'number'::text THEN (((sp.data -> 'breathing_disturbance_index'::text))::text)::numeric
            WHEN 'object'::text THEN (((sp.data -> 'breathing_disturbance_index'::text) ->> 'average'::text))::numeric
            ELSE NULL::numeric
        END AS breathing_disturbance,
    round(COALESCE(ow.other_activity_min, (0)::numeric), 0) AS other_activity_min,
    round(COALESCE(ow.other_activity_mod_min, (0)::numeric), 0) AS other_activity_mod_min,
    t.tags
   FROM ((((((((((( SELECT DISTINCT daily.day
           FROM daily
          WHERE (daily.data_type = ANY (ARRAY['daily_readiness'::text, 'daily_sleep'::text, 'daily_activity'::text]))) d
     LEFT JOIN daily dr ON (((dr.data_type = 'daily_readiness'::text) AND (dr.day = d.day))))
     LEFT JOIN daily ds ON (((ds.data_type = 'daily_sleep'::text) AND (ds.day = d.day))))
     LEFT JOIN daily da ON (((da.data_type = 'daily_activity'::text) AND (da.day = d.day))))
     LEFT JOIN daily st ON (((st.data_type = 'daily_stress'::text) AND (st.day = d.day))))
     LEFT JOIN daily rs ON (((rs.data_type = 'daily_resilience'::text) AND (rs.day = d.day))))
     LEFT JOIN daily sp ON (((sp.data_type = 'daily_spo2'::text) AND (sp.day = d.day))))
     LEFT JOIN ls ON ((ls.day = d.day)))
     LEFT JOIN naps n ON ((n.day = d.day)))
     LEFT JOIN ow ON ((ow.day = d.day)))
     LEFT JOIN tags t ON ((t.day = d.day)));

--
-- Name: analytics_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.analytics_settings (
    key text NOT NULL,
    value numeric NOT NULL,
    note text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: garmin_activities; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.garmin_activities (
    activity_id bigint NOT NULL,
    activity_type text,
    name text,
    start_time_local timestamp without time zone,
    start_time_utc timestamp with time zone,
    duration_s double precision,
    moving_s double precision,
    distance_m double precision,
    avg_hr double precision,
    max_hr double precision,
    calories double precision,
    elevation_gain_m double precision,
    avg_speed_mps double precision,
    data jsonb NOT NULL,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL,
    fit_status text,
    fit_attempts smallint DEFAULT 0 NOT NULL
);

--
-- Name: garmin_streams; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.garmin_streams (
    activity_id bigint NOT NULL,
    start_utc timestamp with time zone NOT NULL,
    n integer NOT NULL,
    t integer[] NOT NULL,
    hr smallint[],
    speed_mps real[],
    distance_m real[],
    cadence smallint[],
    altitude_m real[],
    imported_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: hevy_workouts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hevy_workouts (
    id text NOT NULL,
    title text,
    routine_id text,
    description text,
    start_time timestamp with time zone,
    end_time timestamp with time zone,
    updated_at timestamp with time zone,
    created_at timestamp with time zone,
    deleted_at timestamp with time zone,
    data jsonb NOT NULL,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: run_types; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.run_types (
    activity_id bigint NOT NULL,
    run_type text NOT NULL,
    note text,
    set_by text DEFAULT 'claude'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT run_types_run_type_check CHECK ((run_type = ANY (ARRAY['easy'::text, 'long'::text, 'tempo'::text, 'intervals'::text, 'strides'::text, 'time trial'::text, 'hills'::text])))
);

--
-- Name: a_runs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_runs AS
 WITH cfg AS (
         SELECT (GREATEST((( SELECT analytics_settings.value
                   FROM public.analytics_settings
                  WHERE (analytics_settings.key = 'max_hr'::text)))::double precision, COALESCE(( SELECT max(garmin_activities.max_hr) AS max
                   FROM public.garmin_activities), (0)::double precision)))::numeric AS max_hr,
            ( SELECT analytics_settings.value
                   FROM public.analytics_settings
                  WHERE (analytics_settings.key = 'resting_hr'::text)) AS rest_hr
        ), smp AS (
         SELECT s_1.activity_id,
            u.t,
            u.hr,
            u.spd,
            LEAST(COALESCE((u.t - lag(u.t) OVER (PARTITION BY s_1.activity_id ORDER BY u.t)), 1), 10) AS dt,
            ((u.t)::numeric / (NULLIF(max(u.t) OVER (PARTITION BY s_1.activity_id), 0))::numeric) AS frac
           FROM public.garmin_streams s_1,
            LATERAL UNNEST(s_1.t, s_1.hr, s_1.speed_mps) u(t, hr, spd)
        ), smp2 AS (
         SELECT smp.activity_id,
            smp.t,
            smp.hr,
            smp.spd,
            smp.dt,
            smp.frac,
            avg(smp.hr) OVER (PARTITION BY smp.activity_id ORDER BY smp.t RANGE BETWEEN 58 FOLLOWING AND 62 FOLLOWING) AS hr_60_later
           FROM smp
        ), agg AS (
         SELECT smp2.activity_id,
            sum((((((smp2.dt)::numeric / 60.0) * h.r) * 0.64) * exp((1.92 * h.r)))) AS trimp,
            ((sum(smp2.dt) FILTER (WHERE ((smp2.hr)::numeric >= (0.87 * cfg_1.max_hr))))::numeric / 60.0) AS z4_5_min,
            ((sum(smp2.dt) FILTER (WHERE (((smp2.hr)::numeric >= (0.70 * cfg_1.max_hr)) AND ((smp2.hr)::numeric < (0.80 * cfg_1.max_hr)))))::numeric / 60.0) AS z2_min,
            avg((smp2.spd / (NULLIF(smp2.hr, 0))::double precision)) FILTER (WHERE ((smp2.frac >= 0.10) AND (smp2.frac <= 0.50) AND (smp2.spd > (1)::double precision))) AS ef1,
            avg((smp2.spd / (NULLIF(smp2.hr, 0))::double precision)) FILTER (WHERE ((smp2.frac > 0.50) AND (smp2.spd > (1)::double precision))) AS ef2,
            max(((smp2.hr)::numeric - smp2.hr_60_later)) FILTER (WHERE ((smp2.hr)::numeric >= (0.85 * cfg_1.max_hr))) AS hrr60
           FROM ((smp2
             CROSS JOIN cfg cfg_1)
             CROSS JOIN LATERAL ( SELECT GREATEST((0)::numeric, LEAST((1)::numeric, (((smp2.hr)::numeric - cfg_1.rest_hr) / NULLIF((cfg_1.max_hr - cfg_1.rest_hr), (0)::numeric)))) AS r) h)
          WHERE (smp2.hr IS NOT NULL)
          GROUP BY smp2.activity_id
        )
 SELECT a.activity_id,
    a.activity_type,
    a.name,
    (a.start_time_local)::date AS day,
    a.start_time_local,
    a.start_time_utc,
    (a.start_time_utc + make_interval(secs => a.duration_s)) AS end_utc,
    round(((a.duration_s / (60)::double precision))::numeric, 1) AS run_min,
    round(((a.distance_m / (1609.344)::double precision))::numeric, 2) AS miles,
    round((((a.duration_s / (60)::double precision) / NULLIF((a.distance_m / (1609.344)::double precision), (0)::double precision)))::numeric, 2) AS pace_min_per_mile,
    round((a.avg_hr)::numeric, 0) AS avg_hr,
    a.max_hr,
    round(((a.avg_hr / (cfg.max_hr)::double precision))::numeric, 3) AS avg_pct_max,
    round(agg.trimp, 0) AS trimp,
    round(agg.z4_5_min, 1) AS z4_5_min,
    round(agg.z2_min, 1) AS z2_min,
    round(((a.distance_m / NULLIF(((a.avg_hr * a.duration_s) / (60)::double precision), (0)::double precision)))::numeric, 3) AS m_per_beat,
    round(((((agg.ef1 - agg.ef2) / NULLIF(agg.ef1, (0)::double precision)) * (100)::double precision))::numeric, 1) AS decoupling_pct,
    round(agg.hrr60, 0) AS hrr60,
    round((GREATEST((1)::double precision, LEAST((10)::double precision, (((a.avg_hr / (cfg.max_hr)::double precision) - (0.5)::double precision) * (20)::double precision))))::numeric, 1) AS est_rpe,
    (EXISTS ( SELECT 1
           FROM public.hevy_workouts w
          WHERE ((w.deleted_at IS NULL) AND ((a.start_time_utc >= w.start_time) AND (a.start_time_utc <= w.end_time))))) AS inside_hevy_session,
    s.sport,
    round(((a.data ->> 'aerobicTrainingEffect'::text))::numeric, 1) AS te_aerobic,
    round(((a.data ->> 'anaerobicTrainingEffect'::text))::numeric, 1) AS te_anaerobic,
    round(((a.data ->> 'activityTrainingLoad'::text))::numeric, 0) AS garmin_load,
    lower(replace((a.data ->> 'trainingEffectLabel'::text), '_'::text, ' '::text)) AS te_label,
    round(((a.data ->> 'averageRunningCadenceInStepsPerMinute'::text))::numeric, 0) AS cadence_spm,
    round((26.8224 / NULLIF(((a.data ->> 'avgGradeAdjustedSpeed'::text))::numeric, (0)::numeric)), 2) AS gap_pace,
    ((a.data ->> 'lapCount'::text))::integer AS laps,
    round(((a.calories - COALESCE(((a.data ->> 'bmrCalories'::text))::double precision, (0)::double precision)))::numeric, 0) AS active_kcal,
        CASE
            WHEN (s.sport <> 'run'::text) THEN NULL::text
            ELSE COALESCE(rt.run_type,
            CASE
                WHEN (a.name ~* '(5k|10k|time trial|race|test)'::text) THEN 'time trial'::text
                WHEN ((a.distance_m < (1609.344)::double precision) AND (COALESCE(((a.data ->> 'lapCount'::text))::integer, 0) >= 6)) THEN 'strides'::text
                WHEN ((a.name ~* '(interval|repeat|hill|[0-9] *x *[0-9])'::text) OR (COALESCE(((a.data ->> 'lapCount'::text))::integer, 0) >= 6)) THEN 'intervals'::text
                WHEN (a.duration_s >= (3600)::double precision) THEN 'long'::text
                WHEN ((a.avg_hr / (cfg.max_hr)::double precision) >= (0.83)::double precision) THEN 'tempo'::text
                ELSE 'easy'::text
            END)
        END AS run_type,
    (rt.run_type IS NOT NULL) AS run_type_set
   FROM ((((public.garmin_activities a
     CROSS JOIN cfg)
     LEFT JOIN agg USING (activity_id))
     LEFT JOIN public.run_types rt ON ((rt.activity_id = a.activity_id)))
     CROSS JOIN LATERAL ( SELECT
                CASE
                    WHEN (a.activity_type ~ 'running'::text) THEN 'run'::text
                    WHEN (a.activity_type ~ '(cycling|biking|ride)'::text) THEN 'bike'::text
                    WHEN (a.activity_type ~ 'rowing'::text) THEN 'row'::text
                    ELSE 'other'::text
                END AS sport) s);

--
-- Name: exercise_patterns; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exercise_patterns (
    hevy_template_id text NOT NULL,
    title text NOT NULL,
    pattern text NOT NULL,
    lift_key text,
    is_main boolean DEFAULT false NOT NULL,
    unilateral boolean DEFAULT false NOT NULL,
    bodyweight boolean DEFAULT false NOT NULL,
    CONSTRAINT exercise_patterns_pattern_check CHECK ((pattern = ANY (ARRAY['squat'::text, 'hinge'::text, 'olympic'::text, 'press_vertical'::text, 'press_horizontal'::text, 'pull_vertical'::text, 'pull_horizontal'::text, 'single_leg'::text, 'carry'::text, 'core'::text, 'arms'::text, 'prehab'::text, 'warmup'::text, 'conditioning'::text])))
);

--
-- Name: hevy_sets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hevy_sets (
    workout_id text NOT NULL,
    exercise_index smallint NOT NULL,
    set_index smallint NOT NULL,
    exercise_title text,
    exercise_template_id text,
    superset_id smallint,
    exercise_notes text,
    set_type text,
    weight_kg double precision,
    weight_lb double precision GENERATED ALWAYS AS ((round(((weight_kg * (2.2046226)::double precision))::numeric, 1))::double precision) STORED,
    reps smallint,
    rpe real,
    distance_m double precision,
    duration_s double precision,
    custom_metric double precision
);

--
-- Name: a_strength_sets; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_strength_sets WITH (security_invoker='true') AS
 WITH ws AS (
         SELECT w_1.id,
            w_1.title,
            w_1.routine_id,
            w_1.description,
            w_1.start_time,
            w_1.end_time,
            w_1.updated_at,
            w_1.created_at,
            w_1.deleted_at,
            w_1.data,
            w_1.fetched_at,
            ((w_1.start_time AT TIME ZONE '__TIMEZONE__'::text))::date AS wday
           FROM public.hevy_workouts w_1
          WHERE ((w_1.deleted_at IS NULL) AND ((w_1.end_time - w_1.start_time) >= '00:05:00'::interval))
        ), bw AS (
         SELECT ws.id,
            COALESCE(( SELECT b.trend_7d
                   FROM public.a_bodyweight b
                  WHERE ((b.day <= ws.wday) AND (b.day > (ws.wday - 30)))
                  ORDER BY b.day DESC
                 LIMIT 1), ( SELECT analytics_settings.value
                   FROM public.analytics_settings
                  WHERE (analytics_settings.key = 'bodyweight_lb'::text))) AS bw
           FROM ws
        )
 SELECT w.id AS workout_id,
    w.wday AS day,
    s.exercise_index,
    s.set_index,
    s.exercise_title,
    s.exercise_template_id,
    COALESCE(p.pattern, 'unmapped'::text) AS pattern,
    p.lift_key,
    COALESCE(p.is_main, false) AS is_main,
    COALESCE(p.unilateral, false) AS unilateral,
    s.set_type,
    s.weight_lb,
    s.reps,
    s.rpe,
    s.duration_s,
    s.distance_m,
    ((s.set_type IS DISTINCT FROM 'warmup'::text) AND (COALESCE(p.pattern, ''::text) <> 'warmup'::text)) AS working,
    ((s.set_type IS DISTINCT FROM 'warmup'::text) AND (COALESCE(p.pattern, ''::text) <> 'warmup'::text) AND (s.rpe >= (7)::double precision)) AS hard,
    (COALESCE(s.weight_lb, (0)::double precision) + (
        CASE
            WHEN p.bodyweight THEN bw.bw
            ELSE (0)::numeric
        END)::double precision) AS load_lb,
        CASE
            WHEN (((s.reps >= 1) AND (s.reps <= 10)) AND (s.set_type IS DISTINCT FROM 'warmup'::text) AND ((COALESCE(s.weight_lb, (0)::double precision) + (
            CASE
                WHEN p.bodyweight THEN bw.bw
                ELSE (0)::numeric
            END)::double precision) > (0)::double precision)) THEN round((((COALESCE(s.weight_lb, (0)::double precision) + (
            CASE
                WHEN p.bodyweight THEN bw.bw
                ELSE (0)::numeric
            END)::double precision) * ((1)::double precision + (((s.reps)::double precision + COALESCE(((10)::double precision - s.rpe), (0)::double precision)) / (30.0)::double precision))))::numeric, 1)
            ELSE NULL::numeric
        END AS e1rm_lb
   FROM (((public.hevy_sets s
     JOIN ws w ON ((w.id = s.workout_id)))
     JOIN bw ON ((bw.id = w.id)))
     LEFT JOIN public.exercise_patterns p ON ((p.hevy_template_id = s.exercise_template_id)));

--
-- Name: card_feedback; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.card_feedback (
    card_id text NOT NULL,
    date date NOT NULL,
    variant text,
    rpe smallint,
    energy_before smallint,
    energy_after smallint,
    body_flags text,
    flag_region text,
    flag_score smallint,
    fed text,
    last_meal_time time without time zone,
    location text,
    start_time time without time zone,
    notes text,
    saved_at timestamp with time zone,
    source text DEFAULT 'card page'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    last_meal_day text,
    fed_size text,
    CONSTRAINT card_feedback_energy_after_check CHECK (((energy_after >= 1) AND (energy_after <= 5))),
    CONSTRAINT card_feedback_energy_before_check CHECK (((energy_before >= 1) AND (energy_before <= 5))),
    CONSTRAINT card_feedback_fed_size_check CHECK (((fed_size IS NULL) OR ((fed_size = ANY (ARRAY['snack'::text, 'meal'::text])) AND (NOT (fed IS DISTINCT FROM 'fed'::text))))),
    CONSTRAINT card_feedback_flag_score_check CHECK (((flag_score >= 0) AND (flag_score <= 10))),
    CONSTRAINT card_feedback_last_meal_day_check CHECK ((last_meal_day = ANY (ARRAY['today'::text, 'yesterday'::text]))),
    CONSTRAINT card_feedback_rpe_check CHECK (((rpe >= 1) AND (rpe <= 10)))
);

--
-- Name: COLUMN card_feedback.fed_size; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.card_feedback.fed_size IS 'When fed: snack or meal. Null when fasted, or on older fed rows where the size is unknown.';

--
-- Name: COLUMN card_feedback.last_meal_day; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.card_feedback.last_meal_day IS 'Day of the last meal before the session: today or yesterday. Null on older rows.';

--
-- Name: a_strength_sessions; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_strength_sessions AS
 WITH w AS (
         SELECT ((hevy_workouts.start_time AT TIME ZONE '__TIMEZONE__'::text))::date AS day,
            count(*) AS workouts,
            min(hevy_workouts.start_time) AS start_ts,
            max(hevy_workouts.end_time) AS end_ts,
            sum((EXTRACT(epoch FROM (hevy_workouts.end_time - hevy_workouts.start_time)) / 60.0)) AS strength_min
           FROM public.hevy_workouts
          WHERE ((hevy_workouts.deleted_at IS NULL) AND ((hevy_workouts.end_time - hevy_workouts.start_time) >= '00:05:00'::interval))
          GROUP BY (((hevy_workouts.start_time AT TIME ZONE '__TIMEZONE__'::text))::date)
        ), s AS (
         SELECT a_strength_sets.day,
            count(*) FILTER (WHERE a_strength_sets.working) AS working_sets,
            count(*) FILTER (WHERE a_strength_sets.hard) AS hard_sets,
            count(*) FILTER (WHERE (a_strength_sets.working AND (a_strength_sets.rpe IS NOT NULL))) AS rpe_sets,
            round((avg(a_strength_sets.rpe) FILTER (WHERE a_strength_sets.working))::numeric, 1) AS avg_set_rpe,
            max(a_strength_sets.rpe) FILTER (WHERE a_strength_sets.working) AS max_set_rpe,
            round((sum((COALESCE(a_strength_sets.weight_lb, (0)::double precision) * (COALESCE((a_strength_sets.reps)::integer, 0))::double precision)) FILTER (WHERE a_strength_sets.working))::numeric, 0) AS tonnage_lb,
            count(*) FILTER (WHERE (a_strength_sets.working AND a_strength_sets.is_main)) AS main_sets,
            count(*) FILTER (WHERE (a_strength_sets.pattern = 'unmapped'::text)) AS unmapped_sets
           FROM public.a_strength_sets
          GROUP BY a_strength_sets.day
        ), pat AS (
         SELECT x.day,
            jsonb_object_agg(x.pattern, x.n) AS hard_sets_by_pattern
           FROM ( SELECT a_strength_sets.day,
                    a_strength_sets.pattern,
                    count(*) FILTER (WHERE a_strength_sets.hard) AS n
                   FROM public.a_strength_sets
                  WHERE a_strength_sets.working
                  GROUP BY a_strength_sets.day, a_strength_sets.pattern) x
          GROUP BY x.day
        ), lift_day AS (
         SELECT a_strength_sets.day,
            COALESCE(a_strength_sets.lift_key, a_strength_sets.exercise_title) AS lift,
            max(a_strength_sets.e1rm_lb) AS top_e1rm
           FROM public.a_strength_sets
          WHERE ((a_strength_sets.e1rm_lb IS NOT NULL) AND (a_strength_sets.is_main OR (a_strength_sets.lift_key IS NOT NULL)))
          GROUP BY a_strength_sets.day, COALESCE(a_strength_sets.lift_key, a_strength_sets.exercise_title)
        ), rel AS (
         SELECT l.day,
            l.lift,
            l.top_e1rm,
            ( SELECT max(h.top_e1rm) AS max
                   FROM lift_day h
                  WHERE ((h.lift = l.lift) AND (h.day < l.day) AND (h.day >= (l.day - 56)))) AS prior_best
           FROM lift_day l
        ), perf AS (
         SELECT rel.day,
            round(avg((rel.top_e1rm / NULLIF(rel.prior_best, (0)::numeric))), 3) AS perf_index,
            jsonb_object_agg(rel.lift, rel.top_e1rm) AS top_e1rm_by_lift
           FROM rel
          GROUP BY rel.day
        )
 SELECT dd.day,
    COALESCE(w.workouts, (0)::bigint) AS workouts,
    (w.start_ts AT TIME ZONE '__TIMEZONE__'::text) AS start_local,
    (w.end_ts AT TIME ZONE '__TIMEZONE__'::text) AS end_local,
    w.end_ts,
    round(w.strength_min, 0) AS strength_min,
    s.working_sets,
    s.hard_sets,
    s.rpe_sets,
    s.avg_set_rpe,
    s.max_set_rpe,
    s.tonnage_lb,
    s.main_sets,
    s.unmapped_sets,
    pat.hard_sets_by_pattern,
    perf.top_e1rm_by_lift,
    perf.perf_index,
    f.rpe AS session_rpe,
    f.energy_before,
    f.energy_after,
    (f.energy_after - f.energy_before) AS energy_delta,
        CASE
            WHEN (f.body_flags = 'none'::text) THEN 'none'::text
            ELSE f.flag_region
        END AS body_flag_region,
    f.flag_score,
    f.fed,
    f.location,
    f.notes,
    round((EXTRACT(epoch FROM COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone)) / 3600.0), 2) AS start_h,
        CASE
            WHEN (f.last_meal_time IS NULL) THEN NULL::numeric
            WHEN (f.last_meal_day = 'yesterday'::text) THEN round(((EXTRACT(epoch FROM (COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) - f.last_meal_time)) / 3600.0) + (24)::numeric), 1)
            WHEN (f.last_meal_day = 'today'::text) THEN
            CASE
                WHEN (COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) >= f.last_meal_time) THEN round((EXTRACT(epoch FROM (COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) - f.last_meal_time)) / 3600.0), 1)
                ELSE NULL::numeric
            END
            ELSE round(((EXTRACT(epoch FROM (COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) - f.last_meal_time)) / 3600.0) + (
            CASE
                WHEN (COALESCE(f.start_time, ((w.start_ts AT TIME ZONE '__TIMEZONE__'::text))::time without time zone) < f.last_meal_time) THEN 24
                ELSE 0
            END)::numeric), 1)
        END AS hours_since_meal,
    f.last_meal_day,
        CASE f.last_meal_day
            WHEN 'yesterday'::text THEN true
            WHEN 'today'::text THEN false
            ELSE NULL::boolean
        END AS meal_prior_day
   FROM (((((( SELECT w_1.day
           FROM w w_1
        UNION
         SELECT card_feedback.date
           FROM public.card_feedback) dd
     LEFT JOIN w USING (day))
     LEFT JOIN s USING (day))
     LEFT JOIN pat USING (day))
     LEFT JOIN perf USING (day))
     LEFT JOIN public.card_feedback f ON ((f.date = dd.day)));

--
-- Name: a_daily_training; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_daily_training AS
 WITH cal AS (
         SELECT (d_1.d)::date AS day
           FROM generate_series(('2023-01-01'::date)::timestamp with time zone, (CURRENT_DATE)::timestamp with time zone, '1 day'::interval) d_1(d)
        ), r AS (
         SELECT a_runs.day,
            count(*) FILTER (WHERE (a_runs.sport = 'run'::text)) AS runs,
            sum(a_runs.run_min) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_min,
            sum(a_runs.miles) FILTER (WHERE (a_runs.sport = 'run'::text)) AS miles,
            sum(a_runs.trimp) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_trimp,
            sum(a_runs.z4_5_min) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_z4_5_min,
            sum(a_runs.run_min) FILTER (WHERE (NOT a_runs.inside_hevy_session)) AS run_min_outside,
            sum((a_runs.est_rpe * a_runs.run_min)) AS run_load_est,
            max(a_runs.avg_pct_max) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_max_avg_pct,
            sum(a_runs.run_min) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS cond_min
           FROM public.a_runs
          GROUP BY a_runs.day
        ), d AS (
         SELECT c.day,
            COALESCE(s.strength_min, (0)::numeric) AS strength_min,
            COALESCE(r.run_min, (0)::numeric) AS run_min,
            COALESCE(r.cond_min, (0)::numeric) AS cond_min,
            COALESCE(r.miles, (0)::numeric) AS miles,
            COALESCE(r.runs, (0)::bigint) AS runs,
            COALESCE(r.run_trimp, (0)::numeric) AS run_trimp,
            COALESCE(r.run_z4_5_min, (0)::numeric) AS run_z4_5_min,
            r.run_max_avg_pct,
            s.working_sets,
            COALESCE(s.hard_sets, (0)::bigint) AS hard_sets,
            s.tonnage_lb,
            s.main_sets,
            s.avg_set_rpe,
            s.hard_sets_by_pattern,
            s.perf_index,
            s.session_rpe,
            s.energy_before,
            s.energy_after,
            s.energy_delta,
            s.body_flag_region,
            s.flag_score,
            s.fed,
            s.location,
            s.start_h,
            s.hours_since_meal,
                CASE
                    WHEN (s.session_rpe IS NOT NULL) THEN 'card'::text
                    WHEN ((s.day IS NOT NULL) OR (r.day IS NOT NULL)) THEN 'estimated'::text
                    ELSE NULL::text
                END AS load_source,
            round(
                CASE
                    WHEN (s.session_rpe IS NOT NULL) THEN ((s.session_rpe)::numeric * (COALESCE(s.strength_min, (0)::numeric) + COALESCE(r.run_min_outside, (0)::numeric)))
                    ELSE ((COALESCE(s.avg_set_rpe, (6)::numeric) * COALESCE(s.strength_min, (0)::numeric)) + COALESCE(r.run_load_est, (0)::numeric))
                END, 0) AS load
           FROM ((cal c
             LEFT JOIN public.a_strength_sessions s ON ((s.day = c.day)))
             LEFT JOIN r ON ((r.day = c.day)))
        )
 SELECT day,
    strength_min,
    run_min,
    miles,
    runs,
    run_trimp,
    run_z4_5_min,
    run_max_avg_pct,
    working_sets,
    hard_sets,
    tonnage_lb,
    main_sets,
    avg_set_rpe,
    hard_sets_by_pattern,
    perf_index,
    session_rpe,
    energy_before,
    energy_after,
    energy_delta,
    body_flag_region,
    flag_score,
    fed,
    location,
    start_h,
    hours_since_meal,
    load_source,
    load,
    ((strength_min > (0)::numeric) OR (run_min > (0)::numeric) OR (cond_min > (0)::numeric)) AS trained,
    sum(load) OVER w7 AS acute_7d,
    round((sum(load) OVER w28 / 4.0), 0) AS chronic_weekly_28d,
    round((sum(load) OVER w7 / NULLIF((sum(load) OVER w28 / 4.0), (0)::numeric)), 2) AS acwr,
    round((avg(load) OVER w7 / NULLIF(stddev_pop(load) OVER w7, (0)::numeric)), 2) AS monotony,
    round(((sum(load) OVER w7 * avg(load) OVER w7) / NULLIF(stddev_pop(load) OVER w7, (0)::numeric)), 0) AS strain
   FROM d
  WINDOW w7 AS (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), w28 AS (ORDER BY day ROWS BETWEEN 27 PRECEDING AND CURRENT ROW);

--
-- Name: oura_heartrate; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.oura_heartrate (
    ts timestamp with time zone NOT NULL,
    source text NOT NULL,
    bpm smallint NOT NULL
);

--
-- Name: a_post_session_hr; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_post_session_hr WITH (security_invoker='true') AS
 WITH last_end AS (
         SELECT x.day,
            max(x.end_utc) AS end_utc
           FROM ( SELECT a_strength_sessions.day,
                    a_strength_sessions.end_ts AS end_utc
                   FROM public.a_strength_sessions
                UNION ALL
                 SELECT a_runs.day,
                    a_runs.end_utc
                   FROM public.a_runs) x
          GROUP BY x.day
        )
 SELECT l.day,
    l.end_utc,
    round(p.post_bpm, 1) AS post_bpm,
    round(b.base_bpm, 1) AS base_bpm,
    round((p.post_bpm - b.base_bpm), 1) AS post_hr_elevation,
    p.n AS post_samples
   FROM ((last_end l
     CROSS JOIN LATERAL ( SELECT avg(h.bpm) AS post_bpm,
            count(*) AS n
           FROM public.oura_heartrate h
          WHERE (((h.ts >= (l.end_utc + '00:20:00'::interval)) AND (h.ts <= (l.end_utc + '01:20:00'::interval))) AND (h.source = ANY (ARRAY['awake'::text, 'live'::text])))) p)
     CROSS JOIN LATERAL ( SELECT avg(h.bpm) AS base_bpm
           FROM public.oura_heartrate h
          WHERE ((h.ts >= (l.end_utc - '14 days'::interval)) AND (h.ts < ((((l.end_utc AT TIME ZONE '__TIMEZONE__'::text))::date)::timestamp without time zone AT TIME ZONE '__TIMEZONE__'::text)) AND (h.source = 'awake'::text) AND ((EXTRACT(hour FROM (h.ts AT TIME ZONE '__TIMEZONE__'::text)) >= (8)::numeric) AND (EXTRACT(hour FROM (h.ts AT TIME ZONE '__TIMEZONE__'::text)) <= (19)::numeric)))) b);

--
-- Name: a_recovery_baseline; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_recovery_baseline WITH (security_invoker='true') AS
 WITH b AS (
         SELECT r.day,
            r.readiness,
            r.recovery_index,
            r.temp_dev,
            r.sleep_score,
            r.hrv,
            r.rhr,
            r.sleep_avg_hr,
            r.breath_rate,
            r.sleep_h,
            r.deep_h,
            r.rem_h,
            r.sleep_efficiency,
            r.sleep_latency_min,
            r.bedtime_h_after_6pm,
            r.wake_h,
            r.nap_min,
            r.steps,
            r.active_cal,
            r.mod_high_activity_min,
            r.sedentary_h,
            r.stress_high_min,
            r.recovery_high_min,
            r.stress_summary,
            r.resilience,
            r.spo2,
            r.breathing_disturbance,
            r.other_activity_min,
            r.other_activity_mod_min,
            r.tags,
            avg(r.hrv) OVER w AS hrv_mean,
            stddev_samp(r.hrv) OVER w AS hrv_sd,
            avg(r.rhr) OVER w AS rhr_mean,
            stddev_samp(r.rhr) OVER w AS rhr_sd,
            avg(r.sleep_score) OVER w AS ss_mean,
            stddev_samp(r.sleep_score) OVER w AS ss_sd,
            avg(r.readiness) OVER w AS rd_mean,
            stddev_samp(r.readiness) OVER w AS rd_sd,
            avg(r.temp_dev) OVER w AS td_mean,
            stddev_samp(r.temp_dev) OVER w AS td_sd,
            avg(r.sleep_h) OVER w AS sh_mean,
            stddev_samp(r.sleep_h) OVER w AS sh_sd,
            avg(r.breath_rate) OVER w AS br_mean,
            stddev_samp(r.breath_rate) OVER w AS br_sd,
            avg(r.stress_high_min) OVER w AS stress_mean,
            stddev_samp(r.stress_high_min) OVER w AS stress_sd,
            count(r.hrv) OVER w AS baseline_n
           FROM public.a_daily_recovery r
          WINDOW w AS (ORDER BY r.day RANGE BETWEEN '90 days'::interval PRECEDING AND '1 day'::interval PRECEDING)
        ), z AS (
         SELECT b.day,
            b.readiness,
            b.recovery_index,
            b.temp_dev,
            b.sleep_score,
            b.hrv,
            b.rhr,
            b.sleep_avg_hr,
            b.breath_rate,
            b.sleep_h,
            b.deep_h,
            b.rem_h,
            b.sleep_efficiency,
            b.sleep_latency_min,
            b.bedtime_h_after_6pm,
            b.wake_h,
            b.nap_min,
            b.steps,
            b.active_cal,
            b.mod_high_activity_min,
            b.sedentary_h,
            b.stress_high_min,
            b.recovery_high_min,
            b.stress_summary,
            b.resilience,
            b.spo2,
            b.breathing_disturbance,
            b.other_activity_min,
            b.other_activity_mod_min,
            b.tags,
            b.hrv_mean,
            b.hrv_sd,
            b.rhr_mean,
            b.rhr_sd,
            b.ss_mean,
            b.ss_sd,
            b.rd_mean,
            b.rd_sd,
            b.td_mean,
            b.td_sd,
            b.sh_mean,
            b.sh_sd,
            b.br_mean,
            b.br_sd,
            b.stress_mean,
            b.stress_sd,
            b.baseline_n,
            round(((b.hrv - b.hrv_mean) / NULLIF(b.hrv_sd, (0)::numeric)), 2) AS hrv_z,
            round(((- (b.rhr - b.rhr_mean)) / NULLIF(b.rhr_sd, (0)::numeric)), 2) AS rhr_z,
            round((((b.sleep_score)::numeric - b.ss_mean) / NULLIF(b.ss_sd, (0)::numeric)), 2) AS sleep_z,
            round((((b.readiness)::numeric - b.rd_mean) / NULLIF(b.rd_sd, (0)::numeric)), 2) AS readiness_z,
            round(((- (b.temp_dev - b.td_mean)) / NULLIF(b.td_sd, (0)::numeric)), 2) AS temp_z,
            round(((b.sleep_h - b.sh_mean) / NULLIF(b.sh_sd, (0)::numeric)), 2) AS sleep_h_z,
            round(((- (b.breath_rate - b.br_mean)) / NULLIF(b.br_sd, (0)::numeric)), 2) AS breath_z,
            round(((- (b.stress_high_min - b.stress_mean)) / NULLIF(b.stress_sd, (0)::numeric)), 2) AS stress_z
           FROM b
        )
 SELECT day,
    readiness,
    recovery_index,
    temp_dev,
    sleep_score,
    hrv,
    rhr,
    sleep_avg_hr,
    breath_rate,
    sleep_h,
    deep_h,
    rem_h,
    sleep_efficiency,
    sleep_latency_min,
    bedtime_h_after_6pm,
    wake_h,
    nap_min,
    steps,
    active_cal,
    mod_high_activity_min,
    sedentary_h,
    stress_high_min,
    recovery_high_min,
    stress_summary,
    resilience,
    spo2,
    breathing_disturbance,
    other_activity_min,
    other_activity_mod_min,
    tags,
    hrv_mean,
    hrv_sd,
    rhr_mean,
    rhr_sd,
    ss_mean,
    ss_sd,
    rd_mean,
    rd_sd,
    td_mean,
    td_sd,
    sh_mean,
    sh_sd,
    br_mean,
    br_sd,
    stress_mean,
    stress_sd,
    baseline_n,
    hrv_z,
    rhr_z,
    sleep_z,
    readiness_z,
    temp_z,
    sleep_h_z,
    breath_z,
    stress_z,
    round((((COALESCE(hrv_z, (0)::numeric) + COALESCE(rhr_z, (0)::numeric)) + COALESCE(sleep_z, (0)::numeric)) / (NULLIF(((((hrv_z IS NOT NULL))::integer + ((rhr_z IS NOT NULL))::integer) + ((sleep_z IS NOT NULL))::integer), 0))::numeric), 2) AS recovery_z,
    count(*) FILTER (WHERE (hrv_z <= ('-1'::integer)::numeric)) OVER w7 AS hrv_bad_7d,
    count(*) FILTER (WHERE (rhr_z <= ('-1'::integer)::numeric)) OVER w7 AS rhr_bad_7d,
    count(*) FILTER (WHERE (sleep_z <= ('-1'::integer)::numeric)) OVER w7 AS sleep_bad_7d,
    count(*) FILTER (WHERE (readiness_z <= ('-1'::integer)::numeric)) OVER w7 AS readiness_bad_7d,
    count(*) FILTER (WHERE (temp_z <= ('-1'::integer)::numeric)) OVER w7 AS temp_bad_7d
   FROM z
  WINDOW w7 AS (ORDER BY day RANGE BETWEEN '6 days'::interval PRECEDING AND CURRENT ROW);

--
-- Name: a_fuel_sessions; Type: VIEW; Schema: public; Owner: -
--

-- One row per graded session with the food state beside what could explain a difference.
CREATE VIEW public.a_fuel_sessions with (security_invoker = true) as
select f.date as day, to_char(f.date, 'Dy') as weekday,
  case when f.fed = 'fasted' then 'fasted' when f.fed = 'fed' then coalesce(f.fed_size, 'fed, size unknown') end as food,
  s.hours_since_meal, s.start_h, s.strength_min, s.working_sets, s.hard_sets,
  s.session_rpe, s.avg_set_rpe, s.energy_before, s.energy_after, s.energy_delta, s.perf_index,
  r.sleep_h, r.recovery_z, f.notes
from public.card_feedback f
left join public.a_strength_sessions s on s.day = f.date
left join public.a_recovery_baseline r on r.day = f.date
where f.fed is not null;

--
-- Name: a_fuel_compare(integer, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.a_fuel_compare(p_days integer default 84, p_end date default current_date)
returns table (food text, sessions bigint, lifting_sessions bigint, session_rpe numeric, avg_set_rpe numeric,
  energy_before numeric, energy_after numeric, energy_delta numeric, perf_index numeric, perf_n bigint,
  sleep_h numeric, recovery_z numeric, start_h numeric, enough boolean)
language sql stable set search_path to 'public' as $function$
  select food, count(*), count(*) filter (where working_sets > 0), round(avg(session_rpe), 1), round(avg(avg_set_rpe), 1),
    round(avg(energy_before), 1), round(avg(energy_after), 1), round(avg(energy_delta), 1), round(avg(perf_index), 3), count(perf_index),
    round(avg(sleep_h), 1), round(avg(recovery_z), 2), round(avg(start_h), 1), count(*) >= 8 and food <> 'fed, size unknown'
  from a_fuel_sessions where day > p_end - p_days and day <= p_end group by food order by food;
$function$;
comment on function public.a_fuel_compare is 'Fasted vs snack vs meal: averages per group with sleep, recovery and start time beside them. enough = 8 or more sessions in the group.';

--
-- Name: a_day_pairs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_day_pairs WITH (security_invoker='true') AS
 SELECT t.day,
    t.strength_min,
    t.run_min,
    t.miles,
    t.runs,
    t.run_trimp,
    t.run_z4_5_min,
    t.run_max_avg_pct,
    t.working_sets,
    t.hard_sets,
    t.tonnage_lb,
    t.main_sets,
    t.avg_set_rpe,
    t.hard_sets_by_pattern,
    t.perf_index,
    t.session_rpe,
    t.energy_before,
    t.energy_after,
    t.energy_delta,
    t.body_flag_region,
    t.flag_score,
    t.fed,
    t.location,
    t.start_h,
    t.hours_since_meal,
    t.load_source,
    t.load,
    t.trained,
    t.acute_7d,
    t.chronic_weekly_28d,
    t.acwr,
    t.monotony,
    t.strain,
    r0.steps,
    r0.stress_high_min,
    r0.recovery_high_min,
    r0.other_activity_min,
    r0.other_activity_mod_min,
    r0.sedentary_h,
    r0.tags,
    r0.readiness AS readiness_in,
    r0.readiness_z AS readiness_z_in,
    r0.hrv_z AS hrv_z_in,
    r0.rhr_z AS rhr_z_in,
    r0.sleep_h AS sleep_h_in,
    r0.sleep_z AS sleep_z_in,
    r0.recovery_z AS recovery_z_in,
    r1.bedtime_h_after_6pm AS bedtime_after,
    r1.sleep_h AS sleep_h_after,
    r1.hrv_z AS hrv_z_after,
    r1.rhr_z AS rhr_z_after,
    r1.sleep_z AS sleep_z_after,
    r1.readiness_z AS readiness_z_after,
    r1.temp_z AS temp_z_after,
    r1.recovery_z AS recovery_z_after,
    r1.deep_h AS deep_h_after,
    r1.sleep_efficiency AS sleep_eff_after,
    r1.sleep_latency_min AS latency_after,
    (r1.hrv - r0.hrv) AS hrv_change,
    (r1.rhr - r0.rhr) AS rhr_change,
    r2.recovery_z AS recovery_z_2n,
    r2.hrv_z AS hrv_z_2n,
    ph.post_hr_elevation
   FROM ((((public.a_daily_training t
     LEFT JOIN public.a_recovery_baseline r0 ON ((r0.day = t.day)))
     LEFT JOIN public.a_recovery_baseline r1 ON ((r1.day = (t.day + 1))))
     LEFT JOIN public.a_recovery_baseline r2 ON ((r2.day = (t.day + 2))))
     LEFT JOIN public.a_post_session_hr ph ON ((ph.day = t.day)));

--
-- Name: injury_checkins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.injury_checkins (
    injury_id text NOT NULL,
    date date NOT NULL,
    day_n smallint,
    phase smallint,
    pain_rest smallint,
    pain_worst smallint,
    stiffness smallint,
    vs_yesterday text,
    range jsonb,
    drills jsonb,
    sleep_position text,
    red_flags boolean DEFAULT false NOT NULL,
    triggers text,
    notes text,
    saved_at timestamp with time zone,
    source text DEFAULT 'injury tracker'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    exercises jsonb,
    sleep_positions text[],
    sessions jsonb,
    CONSTRAINT injury_checkins_pain_rest_check CHECK (((pain_rest >= 0) AND (pain_rest <= 10))),
    CONSTRAINT injury_checkins_pain_worst_check CHECK (((pain_worst >= 0) AND (pain_worst <= 10))),
    CONSTRAINT injury_checkins_stiffness_check CHECK (((stiffness >= 0) AND (stiffness <= 10))),
    CONSTRAINT injury_checkins_vs_yesterday_check CHECK ((vs_yesterday = ANY (ARRAY['better'::text, 'same'::text, 'worse'::text])))
);

--
-- Name: a_injury_mornings; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_injury_mornings WITH (security_invoker='true') AS
 SELECT c.injury_id,
    c.date,
    c.day_n,
    c.phase,
    c.pain_rest,
    c.pain_worst,
    c.stiffness,
    c.vs_yesterday,
    c.range,
    c.sleep_position,
    c.red_flags,
    r.sleep_score,
    r.sleep_h,
    r.hrv,
    r.rhr,
    r.readiness,
    r.bedtime_h_after_6pm,
    r.stress_high_min
   FROM (public.injury_checkins c
     LEFT JOIN public.a_daily_recovery r ON ((r.day = c.date)));

--
-- Name: metric_catalog; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.metric_catalog (
    key text NOT NULL,
    name text NOT NULL,
    grp text NOT NULL,
    source text NOT NULL,
    unit text,
    agg text DEFAULT 'mean'::text NOT NULL,
    higher_better boolean,
    zero_fill boolean DEFAULT false NOT NULL,
    data_start date NOT NULL,
    decimals smallint DEFAULT 1 NOT NULL,
    description text,
    sort integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT metric_catalog_agg_check CHECK ((agg = ANY (ARRAY['sum'::text, 'mean'::text, 'max'::text, 'min'::text, 'last'::text]))),
    CONSTRAINT metric_catalog_source_check CHECK ((source = ANY (ARRAY['oura'::text, 'garmin'::text, 'hevy'::text, 'card'::text, 'bodyweight'::text, 'synthetic'::text])))
);

--
-- Name: a_metric_daily_core; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_metric_daily_core AS
 WITH d AS (
         SELECT (g.g)::date AS day
           FROM generate_series(('2023-01-01'::date)::timestamp with time zone, (((now() AT TIME ZONE '__TIMEZONE__'::text))::date)::timestamp with time zone, '1 day'::interval) g(g)
        ), lifts AS (
         SELECT a_strength_sets.day,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'bs'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_bs,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'dl'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_dl,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'bp'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_bp,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'sp'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_sp,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'pu'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_pu,
            max(a_strength_sets.e1rm_lb) FILTER (WHERE ((a_strength_sets.lift_key = 'cl'::text) AND (a_strength_sets.rpe >= (8)::double precision))) AS e1_cl,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'bs'::text)) AS top_bs,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'dl'::text)) AS top_dl,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'bp'::text)) AS top_bp,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'sp'::text)) AS top_sp,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'pu'::text)) AS top_pu,
            max(a_strength_sets.load_lb) FILTER (WHERE (a_strength_sets.lift_key = 'cl'::text)) AS top_cl
           FROM public.a_strength_sets
          WHERE a_strength_sets.working
          GROUP BY a_strength_sets.day
        ), runs AS (
         SELECT a_runs.day,
            count(*) AS n,
            sum(a_runs.miles) AS miles,
            sum(a_runs.run_min) AS mins,
            (sum(a_runs.run_min) / NULLIF(sum(a_runs.miles), (0)::numeric)) AS pace,
            (sum((a_runs.avg_hr * a_runs.run_min)) / NULLIF(sum(a_runs.run_min) FILTER (WHERE (a_runs.avg_hr IS NOT NULL)), (0)::numeric)) AS avg_hr,
            max(a_runs.max_hr) AS max_hr,
            (sum((a_runs.avg_pct_max * a_runs.run_min)) / NULLIF(sum(a_runs.run_min) FILTER (WHERE (a_runs.avg_pct_max IS NOT NULL)), (0)::numeric)) AS pct_max,
            sum(a_runs.z2_min) AS z2,
            sum(a_runs.z4_5_min) AS z45,
            sum(a_runs.trimp) AS trimp,
            avg(a_runs.m_per_beat) AS mpb,
            avg(a_runs.decoupling_pct) AS "dec",
            avg(a_runs.hrr60) AS hrr
           FROM public.a_runs
          WHERE (a_runs.sport = 'run'::text)
          GROUP BY a_runs.day
        ), cva AS (
         SELECT oura_documents.day,
            avg(((oura_documents.data ->> 'vascular_age'::text))::numeric) AS va
           FROM public.oura_documents
          WHERE (oura_documents.data_type = 'daily_cardiovascular_age'::text)
          GROUP BY oura_documents.day
        ), vo2 AS (
         SELECT oura_documents.day,
            avg(((oura_documents.data ->> 'vo2_max'::text))::numeric) AS v
           FROM public.oura_documents
          WHERE (oura_documents.data_type = 'vO2_max'::text)
          GROUP BY oura_documents.day
        ), bwset AS (
         SELECT analytics_settings.value AS bw
           FROM public.analytics_settings
          WHERE (analytics_settings.key = 'bodyweight_lb'::text)
        ), wide AS (
         SELECT d.day AS dd,
            r.day,
            r.readiness,
            r.recovery_index,
            r.temp_dev,
            r.sleep_score,
            r.hrv,
            r.rhr,
            r.sleep_avg_hr,
            r.breath_rate,
            r.sleep_h,
            r.deep_h,
            r.rem_h,
            r.sleep_efficiency,
            r.sleep_latency_min,
            r.bedtime_h_after_6pm,
            r.wake_h,
            r.nap_min,
            r.steps,
            r.active_cal,
            r.mod_high_activity_min,
            r.sedentary_h,
            r.stress_high_min,
            r.recovery_high_min,
            r.stress_summary,
            r.resilience,
            r.spo2,
            r.breathing_disturbance,
            r.other_activity_min,
            r.other_activity_mod_min,
            r.tags,
            t.strength_min AS t_strength_min,
            t.working_sets AS t_working_sets,
            t.hard_sets AS t_hard_sets,
            t.tonnage_lb AS t_tonnage,
            t.avg_set_rpe AS t_avg_rpe,
            t.perf_index AS t_perf,
            t.hard_sets_by_pattern AS hsp,
            t.load AS t_load,
            t.acute_7d AS t_acute,
            t.chronic_weekly_28d AS t_chronic,
            t.acwr AS t_acwr,
            t.monotony AS t_mono,
            t.strain AS t_strain,
            t.session_rpe AS t_srpe,
            t.energy_before AS t_eb,
            t.energy_after AS t_ea,
            t.energy_delta AS t_ed,
            t.fed AS t_fed,
            t.hours_since_meal AS t_hsm,
            t.location AS t_loc,
            t.start_h AS t_start,
            t.flag_score AS t_flag,
            s.max_set_rpe AS s_max_rpe,
            l_1.day,
            l_1.e1_bs,
            l_1.e1_dl,
            l_1.e1_bp,
            l_1.e1_sp,
            l_1.e1_pu,
            l_1.e1_cl,
            l_1.top_bs,
            l_1.top_dl,
            l_1.top_bp,
            l_1.top_sp,
            l_1.top_pu,
            l_1.top_cl,
            ru.n AS ru_n,
            ru.miles AS ru_miles,
            ru.mins AS ru_min,
            ru.pace AS ru_pace,
            ru.avg_hr AS ru_hr,
            ru.max_hr AS ru_max,
            ru.pct_max AS ru_pct,
            ru.z2 AS ru_z2,
            ru.z45 AS ru_z45,
            ru.trimp AS ru_trimp,
            ru.mpb AS ru_mpb,
            ru."dec" AS ru_dec,
            ru.hrr AS ru_hrr,
            b.weight_lb AS bw_w,
            b.trend_7d AS bw_7,
            b.trend_28d AS bw_28,
            c_1.va AS cva_va,
            v.v AS vo2_v,
            COALESCE(( SELECT b2.trend_7d
                   FROM public.a_bodyweight b2
                  WHERE (b2.day <= d.day)
                  ORDER BY b2.day DESC
                 LIMIT 1), ( SELECT bwset.bw
                   FROM bwset)) AS bw_ref
           FROM ((((((((d
             LEFT JOIN public.a_daily_recovery r ON ((r.day = d.day)))
             LEFT JOIN public.a_daily_training t ON ((t.day = d.day)))
             LEFT JOIN public.a_strength_sessions s ON ((s.day = d.day)))
             LEFT JOIN lifts l_1 ON ((l_1.day = d.day)))
             LEFT JOIN runs ru ON ((ru.day = d.day)))
             LEFT JOIN public.a_bodyweight b ON ((b.day = d.day)))
             LEFT JOIN cva c_1 ON ((c_1.day = d.day)))
             LEFT JOIN vo2 v ON ((v.day = d.day)))
        ), long AS (
         SELECT w.dd AS d,
            x.metric,
            x.v
           FROM (wide w(dd, day, readiness, recovery_index, temp_dev, sleep_score, hrv, rhr, sleep_avg_hr, breath_rate, sleep_h, deep_h, rem_h, sleep_efficiency, sleep_latency_min, bedtime_h_after_6pm, wake_h, nap_min, steps, active_cal, mod_high_activity_min, sedentary_h, stress_high_min, recovery_high_min, stress_summary, resilience, spo2, breathing_disturbance, other_activity_min, other_activity_mod_min, tags, t_strength_min, t_working_sets, t_hard_sets, t_tonnage, t_avg_rpe, t_perf, hsp, t_load, t_acute, t_chronic, t_acwr, t_mono, t_strain, t_srpe, t_eb, t_ea, t_ed, t_fed, t_hsm, t_loc, t_start, t_flag, s_max_rpe, day_1, e1_bs, e1_dl, e1_bp, e1_sp, e1_pu, e1_cl, top_bs, top_dl, top_bp, top_sp, top_pu, top_cl, ru_n, ru_miles, ru_min, ru_pace, ru_hr, ru_max, ru_pct, ru_z2, ru_z45, ru_trimp, ru_mpb, ru_dec, ru_hrr, bw_w, bw_7, bw_28, cva_va, vo2_v, bw_ref)
             CROSS JOIN LATERAL ( VALUES ('readiness'::text,(w.readiness)::numeric), ('hrv'::text,w.hrv), ('rhr'::text,w.rhr), ('sleep_avg_hr'::text,w.sleep_avg_hr), ('temp_dev'::text,round((w.temp_dev * __TEMP_FACTOR__), 2)), ('breath_rate'::text,w.breath_rate), ('recovery_index'::text,(w.recovery_index)::numeric), ('resilience'::text,(w.resilience)::numeric), ('spo2'::text,w.spo2), ('breathing_disturbance'::text,w.breathing_disturbance), ('vascular_age'::text,w.cva_va), ('vo2_max'::text,w.vo2_v), ('sleep_score'::text,(w.sleep_score)::numeric), ('sleep_h'::text,w.sleep_h), ('deep_h'::text,w.deep_h), ('rem_h'::text,w.rem_h), ('sleep_efficiency'::text,(w.sleep_efficiency)::numeric), ('sleep_latency_min'::text,w.sleep_latency_min), ('bedtime'::text,(w.bedtime_h_after_6pm - ((__BEDTIME_REF_HOUR__ - 18))::numeric)), ('wake_h'::text,w.wake_h), ('nap_min'::text,w.nap_min), ('steps'::text,(w.steps)::numeric), ('active_cal'::text,(w.active_cal)::numeric), ('mod_high_min'::text,w.mod_high_activity_min), ('sedentary_h'::text,w.sedentary_h), ('other_activity_min'::text,w.other_activity_min), ('stress_high_min'::text,w.stress_high_min), ('recovery_high_min'::text,w.recovery_high_min), ('stress_summary'::text,(
                        CASE w.stress_summary
                            WHEN 'restored'::text THEN 1
                            WHEN 'normal'::text THEN 2
                            WHEN 'stressful'::text THEN 3
                            ELSE NULL::integer
                        END)::numeric), ('strength_min'::text,w.t_strength_min), ('working_sets'::text,(w.t_working_sets)::numeric), ('hard_sets'::text,(w.t_hard_sets)::numeric), ('tonnage_lb'::text,w.t_tonnage), ('avg_set_rpe'::text,w.t_avg_rpe), ('max_set_rpe'::text,(w.s_max_rpe)::numeric), ('perf_index'::text,w.t_perf), ('hard_sets_squat'::text,((w.hsp ->> 'squat'::text))::numeric), ('hard_sets_hinge'::text,((w.hsp ->> 'hinge'::text))::numeric), ('hard_sets_single_leg'::text,((w.hsp ->> 'single_leg'::text))::numeric), ('hard_sets_press_h'::text,((w.hsp ->> 'press_horizontal'::text))::numeric), ('hard_sets_press_v'::text,((w.hsp ->> 'press_vertical'::text))::numeric), ('hard_sets_pull_h'::text,((w.hsp ->> 'pull_horizontal'::text))::numeric), ('hard_sets_pull_v'::text,((w.hsp ->> 'pull_vertical'::text))::numeric), ('hard_sets_olympic'::text,((w.hsp ->> 'olympic'::text))::numeric), ('e1rm_bs'::text,w.e1_bs), ('e1rm_dl'::text,w.e1_dl), ('e1rm_bp'::text,w.e1_bp), ('e1rm_sp'::text,w.e1_sp), ('e1rm_pu'::text,w.e1_pu), ('e1rm_cl'::text,w.e1_cl), ('top_bs'::text,(w.top_bs)::numeric), ('top_dl'::text,(w.top_dl)::numeric), ('top_bp'::text,(w.top_bp)::numeric), ('top_sp'::text,(w.top_sp)::numeric), ('top_pu'::text,(w.top_pu)::numeric), ('top_cl'::text,(w.top_cl)::numeric), ('e1rm_bw_bs'::text,(w.e1_bs / w.bw_ref)), ('e1rm_bw_dl'::text,(w.e1_dl / w.bw_ref)), ('e1rm_bw_bp'::text,(w.e1_bp / w.bw_ref)), ('e1rm_bw_sp'::text,(w.e1_sp / w.bw_ref)), ('e1rm_bw_pu'::text,(w.e1_pu / w.bw_ref)), ('runs'::text,(w.ru_n)::numeric), ('run_miles'::text,w.ru_miles), ('run_min'::text,w.ru_min), ('run_pace'::text,w.ru_pace), ('run_avg_hr'::text,w.ru_hr), ('run_max_hr'::text,(w.ru_max)::numeric), ('run_pct_max'::text,round((w.ru_pct * (100)::numeric), 1)), ('run_z2_min'::text,w.ru_z2), ('run_z45_min'::text,w.ru_z45), ('run_trimp'::text,w.ru_trimp), ('run_m_per_beat'::text,w.ru_mpb), ('run_decoupling'::text,w.ru_dec), ('run_hrr60'::text,w.ru_hrr), ('load'::text,w.t_load), ('acute_7d'::text,w.t_acute), ('chronic_28d'::text,w.t_chronic), ('acwr'::text,w.t_acwr), ('monotony'::text,w.t_mono), ('strain'::text,w.t_strain), ('session_rpe'::text,(w.t_srpe)::numeric), ('energy_before'::text,(w.t_eb)::numeric), ('energy_after'::text,(w.t_ea)::numeric), ('energy_delta'::text,(w.t_ed)::numeric), ('fed'::text,(
                        CASE w.t_fed
                            WHEN 'fed'::text THEN 1
                            WHEN 'fasted'::text THEN 0
                            ELSE NULL::integer
                        END)::numeric), ('hours_since_meal'::text,w.t_hsm), ('at_home'::text,(
                        CASE w.t_loc
                            WHEN 'home'::text THEN 1
                            WHEN 'gym'::text THEN 0
                            ELSE NULL::integer
                        END)::numeric), ('start_h'::text,w.t_start), ('flag_score'::text,(w.t_flag)::numeric), ('bodyweight'::text,(w.bw_w)::numeric), ('bw_trend_7d'::text,w.bw_7), ('bw_trend_28d'::text,w.bw_28)) x(metric, v))
        )
 SELECT l.d AS day,
    l.metric,
    COALESCE(l.v, (
        CASE
            WHEN c.zero_fill THEN 0
            ELSE NULL::integer
        END)::numeric) AS value
   FROM (long l
     JOIN public.metric_catalog c ON (((c.key = l.metric) AND c.active)))
  WHERE ((l.d >= c.data_start) AND (COALESCE(l.v, (
        CASE
            WHEN c.zero_fill THEN 0
            ELSE NULL::integer
        END)::numeric) IS NOT NULL));

--
-- Name: a_metric_daily_p5; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_metric_daily_p5 AS
 WITH d AS (
         SELECT (g.g)::date AS day
           FROM generate_series((coalesce((select min(garmin_activities.start_time_local)::date from public.garmin_activities), current_date))::timestamp with time zone, (((now() AT TIME ZONE '__TIMEZONE__'::text))::date)::timestamp with time zone, '1 day'::interval) g(g)
        ), r AS (
         SELECT a_runs.day,
            max(a_runs.te_aerobic) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_te_a,
            max(a_runs.te_anaerobic) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_te_an,
            sum(a_runs.garmin_load) FILTER (WHERE (a_runs.sport = 'run'::text)) AS run_gl,
            (sum((a_runs.cadence_spm * a_runs.run_min)) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.cadence_spm IS NOT NULL))) / NULLIF(sum(a_runs.run_min) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.cadence_spm IS NOT NULL))), (0)::numeric)) AS run_cad,
            (sum((a_runs.gap_pace * a_runs.miles)) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.gap_pace IS NOT NULL))) / NULLIF(sum(a_runs.miles) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.gap_pace IS NOT NULL))), (0)::numeric)) AS run_gap,
            sum(a_runs.miles) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.run_type = ANY (ARRAY['easy'::text, 'long'::text])))) AS run_easy,
            sum(a_runs.miles) FILTER (WHERE ((a_runs.sport = 'run'::text) AND (a_runs.run_type = ANY (ARRAY['tempo'::text, 'intervals'::text, 'time trial'::text, 'strides'::text, 'hills'::text])))) AS run_quality,
            count(*) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_n,
            sum(a_runs.run_min) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_min,
            (sum((a_runs.avg_hr * a_runs.run_min)) FILTER (WHERE ((a_runs.sport <> 'run'::text) AND (a_runs.avg_hr IS NOT NULL))) / NULLIF(sum(a_runs.run_min) FILTER (WHERE ((a_runs.sport <> 'run'::text) AND (a_runs.avg_hr IS NOT NULL))), (0)::numeric)) AS c_hr,
            ((sum((a_runs.avg_pct_max * a_runs.run_min)) FILTER (WHERE ((a_runs.sport <> 'run'::text) AND (a_runs.avg_pct_max IS NOT NULL))) * (100)::numeric) / NULLIF(sum(a_runs.run_min) FILTER (WHERE ((a_runs.sport <> 'run'::text) AND (a_runs.avg_pct_max IS NOT NULL))), (0)::numeric)) AS c_pct,
            sum(a_runs.trimp) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_trimp,
            sum(a_runs.garmin_load) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_gl,
            max(a_runs.te_aerobic) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_te,
            sum(a_runs.active_kcal) FILTER (WHERE (a_runs.sport <> 'run'::text)) AS c_kcal,
            sum(a_runs.garmin_load) AS gl_all
           FROM public.a_runs
          GROUP BY a_runs.day
        ), long AS (
         SELECT d.day,
            x.metric,
            x.v
           FROM ((d
             LEFT JOIN r USING (day))
             CROSS JOIN LATERAL ( VALUES ('run_te_aerobic'::text,r.run_te_a), ('run_te_anaerobic'::text,r.run_te_an), ('run_garmin_load'::text,r.run_gl), ('run_cadence'::text,round(r.run_cad, 0)), ('run_gap_pace'::text,round(r.run_gap, 2)), ('run_easy_miles'::text,r.run_easy), ('run_quality_miles'::text,r.run_quality), ('cond_sessions'::text,(r.c_n)::numeric), ('cond_min'::text,r.c_min), ('cond_avg_hr'::text,round(r.c_hr, 0)), ('cond_pct_max'::text,round(r.c_pct, 1)), ('cond_trimp'::text,r.c_trimp), ('cond_garmin_load'::text,r.c_gl), ('cond_te_aerobic'::text,r.c_te), ('cond_kcal'::text,r.c_kcal), ('garmin_load'::text,r.gl_all)) x(metric, v))
        )
 SELECT l.day,
    l.metric,
    COALESCE(l.v, (
        CASE
            WHEN c.zero_fill THEN 0
            ELSE NULL::integer
        END)::numeric) AS value
   FROM (long l
     JOIN public.metric_catalog c ON (((c.key = l.metric) AND c.active)))
  WHERE ((l.day >= c.data_start) AND (COALESCE(l.v, (
        CASE
            WHEN c.zero_fill THEN 0
            ELSE NULL::integer
        END)::numeric) IS NOT NULL));

--
-- Name: a_metric_daily; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_metric_daily AS
 SELECT a_metric_daily_core.day,
    a_metric_daily_core.metric,
    a_metric_daily_core.value
   FROM public.a_metric_daily_core
UNION ALL
 SELECT a_metric_daily_p5.day,
    a_metric_daily_p5.metric,
    a_metric_daily_p5.value
   FROM public.a_metric_daily_p5;

--
-- Name: rehab_exercise_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_exercise_log (
    injury_id text NOT NULL,
    date date NOT NULL,
    seq smallint NOT NULL,
    drill_id text NOT NULL,
    step smallint,
    sets smallint,
    reps numeric,
    unit text DEFAULT 'reps'::text NOT NULL,
    load text,
    per_side boolean DEFAULT false NOT NULL,
    felt text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    time_of_day text,
    hold_sec numeric,
    session_start time without time zone,
    session_minutes smallint,
    CONSTRAINT rehab_exercise_log_felt_check CHECK ((felt = ANY (ARRAY['easy'::text, 'right'::text, 'hard'::text, 'hurt'::text]))),
    CONSTRAINT rehab_exercise_log_step_check CHECK (((step >= 1) AND (step <= 4))),
    CONSTRAINT rehab_exercise_log_time_of_day_check CHECK ((time_of_day = ANY (ARRAY['morning'::text, 'midday'::text, 'afternoon'::text, 'evening'::text]))),
    CONSTRAINT rehab_exercise_log_unit_check CHECK ((unit = ANY (ARRAY['reps'::text, 'sec'::text, 'm'::text])))
);

--
-- Name: a_rehab_daily; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_rehab_daily WITH (security_invoker='true') AS
 SELECT injury_id,
    date,
    drill_id,
    max(step) AS top_step,
    min(step) AS low_step,
    sum((((COALESCE((sets)::integer, 1))::numeric * COALESCE(reps, (0)::numeric)) * COALESCE(
        CASE
            WHEN (unit = 'reps'::text) THEN hold_sec
            ELSE NULL::numeric
        END, (1)::numeric))) AS volume,
    sum(COALESCE((sets)::integer, 1)) AS sets,
    count(DISTINCT session_start) AS sessions,
    array_agg(DISTINCT session_start ORDER BY session_start) FILTER (WHERE (session_start IS NOT NULL)) AS session_starts,
    array_agg(DISTINCT time_of_day) FILTER (WHERE (time_of_day IS NOT NULL)) AS when_done,
    bool_or((felt = 'hurt'::text)) AS any_hurt,
    bool_or((felt = 'hard'::text)) AS any_hard
   FROM public.rehab_exercise_log
  GROUP BY injury_id, date, drill_id;

--
-- Name: rehab_drill_map; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_drill_map (
    injury_id text NOT NULL,
    drill_id text NOT NULL,
    name text,
    focus text NOT NULL,
    area text NOT NULL,
    phases smallint[] DEFAULT '{}'::smallint[] NOT NULL,
    dose text,
    CONSTRAINT rehab_drill_map_focus_check CHECK ((focus = ANY (ARRAY['direct'::text, 'supporting'::text, 'other'::text])))
);

--
-- Name: a_rehab_mix; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_rehab_mix WITH (security_invoker='true') AS
 WITH l AS (
         SELECT r.injury_id,
            r.date,
            r.drill_id,
            r.session_start,
            COALESCE((r.sets)::integer, 1) AS sets,
            r.step,
            r.felt,
            COALESCE(m.focus, 'other'::text) AS focus,
            COALESCE(m.area, 'Unmapped'::text) AS area,
            COALESCE(m.phases, '{}'::smallint[]) AS phases,
            c.phase
           FROM ((public.rehab_exercise_log r
             LEFT JOIN public.rehab_drill_map m ON (((m.injury_id = r.injury_id) AND (m.drill_id = r.drill_id))))
             LEFT JOIN public.injury_checkins c ON (((c.injury_id = r.injury_id) AND (c.date = r.date))))
        ), phase_areas AS (
         SELECT l2.injury_id,
            l2.date,
            array_agg(DISTINCT m.area ORDER BY m.area) AS areas
           FROM (( SELECT DISTINCT l_1.injury_id,
                    l_1.date,
                    l_1.phase
                   FROM l l_1) l2
             JOIN public.rehab_drill_map m ON (((m.injury_id = l2.injury_id) AND (m.focus = 'supporting'::text) AND (l2.phase = ANY (m.phases)))))
          GROUP BY l2.injury_id, l2.date
        )
 SELECT l.injury_id,
    l.date,
    max(l.phase) AS phase,
    GREATEST(count(DISTINCT l.session_start), (1)::bigint) AS sessions,
    min(l.session_start) AS first_start,
    max(l.session_start) AS last_start,
    round((EXTRACT(epoch FROM (max(l.session_start) - min(l.session_start))) / 3600.0), 1) AS span_h,
    count(*) AS entries,
    sum(l.sets) AS sets_total,
    sum(l.sets) FILTER (WHERE (l.focus = 'direct'::text)) AS direct_sets,
    sum(l.sets) FILTER (WHERE (l.focus = 'supporting'::text)) AS supporting_sets,
    sum(l.sets) FILTER (WHERE (l.focus = 'other'::text)) AS other_sets,
    round(((COALESCE(sum(l.sets) FILTER (WHERE (l.focus = 'direct'::text)), (0)::bigint))::numeric / (NULLIF(COALESCE(sum(l.sets) FILTER (WHERE (l.focus = ANY (ARRAY['direct'::text, 'supporting'::text]))), (0)::bigint), 0))::numeric), 2) AS direct_share,
    array_agg(DISTINCT l.area ORDER BY l.area) FILTER (WHERE (l.focus = 'supporting'::text)) AS support_areas_hit,
    ( SELECT ARRAY( SELECT unnest(pa.areas) AS unnest
                EXCEPT
                 SELECT DISTINCT l3.area
                   FROM l l3
                  WHERE ((l3.injury_id = l.injury_id) AND (l3.date = l.date) AND (l3.focus = 'supporting'::text))) AS "array") AS support_areas_missed,
    count(*) FILTER (WHERE (NOT (l.phase = ANY (l.phases)))) AS off_phase_entries,
    round(avg(l.step) FILTER (WHERE (l.focus = 'direct'::text)), 1) AS direct_avg_step,
    round(avg(l.step) FILTER (WHERE (l.focus = 'supporting'::text)), 1) AS supporting_avg_step,
    count(*) FILTER (WHERE (l.felt = 'hurt'::text)) AS hurt,
    count(*) FILTER (WHERE (l.felt = 'hard'::text)) AS hard,
    count(*) FILTER (WHERE (l.felt = 'easy'::text)) AS easy
   FROM (l
     LEFT JOIN phase_areas pa ON (((pa.injury_id = l.injury_id) AND (pa.date = l.date))))
  GROUP BY l.injury_id, l.date, pa.areas;

--
-- Name: a_rehab_progress; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_rehab_progress WITH (security_invoker='true') AS
 WITH l AS (
         SELECT r.injury_id,
            r.date,
            r.seq,
            r.drill_id,
            r.step,
            r.sets,
            r.reps,
            r.unit,
            r.load,
            r.per_side,
            r.felt,
            r.updated_at,
            r.time_of_day,
            r.hold_sec,
            r.session_start,
            r.session_minutes,
            (((COALESCE((r.sets)::integer, 1))::numeric * COALESCE(r.reps, (0)::numeric)) * COALESCE(
                CASE
                    WHEN (r.unit = 'reps'::text) THEN r.hold_sec
                    ELSE NULL::numeric
                END, (1)::numeric)) AS volume
           FROM public.rehab_exercise_log r
        )
 SELECT injury_id,
    date,
    session_start,
    session_minutes,
    time_of_day,
    drill_id,
    step,
    sets,
    reps,
    hold_sec,
    unit,
    load,
    per_side,
    felt,
    volume,
    lag(step) OVER w AS prev_step,
    lag(volume) OVER w AS prev_volume,
    first_value(step) OVER w AS first_step,
    first_value(volume) OVER w AS first_volume,
    count(*) OVER w AS times_logged
   FROM l
  WINDOW w AS (PARTITION BY injury_id, drill_id ORDER BY date, session_start NULLS FIRST, seq);

--
-- Name: a_rehab_response; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_rehab_response WITH (security_invoker='true') AS
 SELECT c0.injury_id,
    c0.date,
    m.sessions,
    m.span_h,
    m.sets_total,
    m.direct_sets,
    m.supporting_sets,
    m.direct_share,
    COALESCE(array_length(m.support_areas_hit, 1), 0) AS support_areas_hit_n,
    COALESCE(array_length(m.support_areas_missed, 1), 0) AS support_areas_missed_n,
    m.hurt,
    m.hard,
    c0.pain_worst,
    (c1.pain_worst - c0.pain_worst) AS d_worst,
    c0.stiffness,
    (c1.stiffness - c0.stiffness) AS d_stiff,
    ( SELECT sum((COALESCE(((c1.range ->> k.k))::numeric, NULL::numeric) - COALESCE(((c0.range ->> k.k))::numeric, NULL::numeric))) AS sum
           FROM unnest(ARRAY['lrot'::text, 'up'::text, 'tuck'::text]) k(k)
          WHERE ((c0.range ? k.k) AND (c1.range ? k.k))) AS d_range,
    c1.vs_yesterday AS next_vs,
    r.sleep_h AS night_sleep_h,
    r.hrv AS night_hrv,
    r.stress_high_min AS day_stress_min,
    round(((r.hrv - b.hrv_mean) / NULLIF(b.hrv_sd, (0)::numeric)), 2) AS night_hrv_z,
    round((r.sleep_h - b.sleep_mean), 2) AS night_sleep_vs_mean_h
   FROM ((((public.injury_checkins c0
     LEFT JOIN public.injury_checkins c1 ON (((c1.injury_id = c0.injury_id) AND (c1.date = (c0.date + 1)))))
     LEFT JOIN public.a_rehab_mix m ON (((m.injury_id = c0.injury_id) AND (m.date = c0.date))))
     LEFT JOIN public.a_daily_recovery r ON ((r.day = (c0.date + 1))))
     LEFT JOIN LATERAL ( SELECT avg(x.hrv) AS hrv_mean,
            stddev(x.hrv) AS hrv_sd,
            avg(x.sleep_h) AS sleep_mean
           FROM public.a_daily_recovery x
          WHERE ((x.day >= (c0.date - 90)) AND (x.day <= c0.date))) b ON (true));

--
-- Name: a_rehab_sessions; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_rehab_sessions WITH (security_invoker='true') AS
 SELECT injury_id,
    date,
    session_start,
    max(session_minutes) AS minutes,
    max(time_of_day) AS time_of_day,
    count(*) AS drills,
    sum(COALESCE((sets)::integer, 1)) AS sets,
    max(step) AS top_step,
    bool_or((felt = 'hurt'::text)) AS any_hurt
   FROM public.rehab_exercise_log
  GROUP BY injury_id, date, session_start;

--
-- Name: tags; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tags (
    id bigint NOT NULL,
    tag text NOT NULL,
    start_day date NOT NULL,
    end_day date,
    ongoing boolean DEFAULT false NOT NULL,
    effect_start date,
    effect_end date,
    note text,
    source text NOT NULL,
    oura_id text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    category text DEFAULT 'life'::text,
    CONSTRAINT tags_category_check CHECK ((category = ANY (ARRAY['life'::text, 'illness'::text, 'injury'::text, 'oura'::text, 'context'::text, 'era'::text]))),
    CONSTRAINT tags_source_check CHECK ((source = ANY (ARRAY['athlete'::text, 'oura'::text, 'claude'::text])))
);

--
-- Name: a_tag_days; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_tag_days WITH (security_invoker='true') AS
 SELECT t.id AS tag_id,
    t.tag,
    t.source,
    (g.g)::date AS day
   FROM public.tags t,
    LATERAL generate_series((COALESCE(t.effect_start, t.start_day))::timestamp with time zone, (COALESCE(t.effect_end, t.end_day,
        CASE
            WHEN t.ongoing THEN ((now() AT TIME ZONE '__TIMEZONE__'::text))::date
            ELSE t.start_day
        END))::timestamp with time zone, '1 day'::interval) g(g);

--
-- Name: a_weekly_summary; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.a_weekly_summary WITH (security_invoker='true') AS
 SELECT (date_trunc('week'::text, (day)::timestamp with time zone))::date AS week_start,
    count(*) FILTER (WHERE trained) AS training_days,
    count(*) FILTER (WHERE (strength_min > (0)::numeric)) AS strength_days,
    sum(runs) AS runs,
    round(sum(miles), 1) AS miles,
    sum(load) AS load,
    max(acwr) FILTER (WHERE (EXTRACT(isodow FROM day) = (7)::numeric)) AS acwr_sun,
    max(monotony) FILTER (WHERE (EXTRACT(isodow FROM day) = (7)::numeric)) AS monotony_sun,
    sum(hard_sets) AS hard_sets,
    sum(tonnage_lb) AS tonnage_lb,
    round(sum(run_z4_5_min), 0) AS run_z4_5_min,
    round(avg(session_rpe), 1) AS avg_session_rpe,
    round(avg(energy_before), 1) AS avg_energy_before,
    round(avg(energy_delta), 1) AS avg_energy_delta,
    round(avg(perf_index), 3) AS avg_perf_index,
    count(*) FILTER (WHERE ((body_flag_region IS NOT NULL) AND (body_flag_region <> 'none'::text))) AS body_flag_days,
    count(*) FILTER (WHERE (session_rpe IS NOT NULL)) AS graded_sessions,
    count(*) FILTER (WHERE (strength_min > (0)::numeric)) AS logged_sessions,
    round(avg(recovery_z_in), 2) AS recovery_z,
    round(avg(hrv_z_in), 2) AS hrv_z,
    round(avg(rhr_z_in), 2) AS rhr_z,
    round(avg(sleep_h_in), 2) AS sleep_h,
    count(*) FILTER (WHERE (recovery_z_in <= ('-1'::integer)::numeric)) AS poor_recovery_days,
    round(avg(steps), 0) AS avg_steps,
    round(avg(stress_high_min), 0) AS avg_stress_high_min,
    round((stddev_pop(bedtime_after) * (60)::numeric), 0) AS bedtime_sd_min
   FROM public.a_day_pairs p
  GROUP BY ((date_trunc('week'::text, (day)::timestamp with time zone))::date);

--
-- Name: agent_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.agent_jobs (
    id bigint NOT NULL,
    job text NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    requested_by text,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    result text,
    run_after timestamp with time zone,
    CONSTRAINT agent_jobs_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'done'::text, 'failed'::text])))
);

--
-- Name: agent_jobs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.agent_jobs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.agent_jobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: bodyweight_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.bodyweight_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.bodyweight_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: dash_dashboards; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dash_dashboards (
    id bigint NOT NULL,
    slug text NOT NULL,
    name text NOT NULL,
    grp text DEFAULT 'Dashboards'::text NOT NULL,
    sort integer DEFAULT 100 NOT NULL,
    pinned boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    CONSTRAINT dash_dashboards_grp_check CHECK (((length(grp) >= 1) AND (length(grp) <= 40))),
    CONSTRAINT dash_dashboards_name_check CHECK (((length(name) >= 1) AND (length(name) <= 60))),
    CONSTRAINT dash_dashboards_slug_check CHECK ((slug ~ '^[a-z0-9][a-z0-9-]{0,39}$'::text))
);

--
-- Name: dash_dashboards_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.dash_dashboards ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.dash_dashboards_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: dash_placements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dash_placements (
    dashboard_id bigint NOT NULL,
    widget_id bigint NOT NULL,
    section text NOT NULL,
    pos integer DEFAULT 0 NOT NULL,
    w smallint DEFAULT 6 NOT NULL,
    h smallint DEFAULT 2 NOT NULL,
    phone_pos integer DEFAULT 0 NOT NULL,
    CONSTRAINT dash_placements_h_check CHECK (((h >= 1) AND (h <= 6))),
    CONSTRAINT dash_placements_section_check CHECK ((section = ANY (ARRAY['kpi'::text, 'chart'::text]))),
    CONSTRAINT dash_placements_w_check CHECK (((w >= 2) AND (w <= 12)))
);

--
-- Name: dash_widget_versions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dash_widget_versions (
    widget_id bigint NOT NULL,
    version integer NOT NULL,
    kind text NOT NULL,
    title text NOT NULL,
    spec jsonb NOT NULL,
    changed_by text NOT NULL,
    changed_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: dash_widgets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dash_widgets (
    id bigint NOT NULL,
    kind text NOT NULL,
    title text NOT NULL,
    spec jsonb NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    created_by text NOT NULL,
    updated_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    CONSTRAINT dash_widgets_created_by_check CHECK ((created_by = ANY (ARRAY['athlete'::text, 'claude'::text]))),
    CONSTRAINT dash_widgets_kind_check CHECK ((kind = ANY (ARRAY['kpi'::text, 'trend'::text, 'forecast'::text, 'scatter'::text, 'rank'::text, 'before_after'::text, 'note'::text, 'matrix'::text, 'link'::text]))),
    CONSTRAINT dash_widgets_title_check CHECK (((length(title) >= 1) AND (length(title) <= 80))),
    CONSTRAINT dash_widgets_updated_by_check CHECK ((updated_by = ANY (ARRAY['athlete'::text, 'claude'::text])))
);

--
-- Name: dash_widgets_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.dash_widgets ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.dash_widgets_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: discover_candidates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_candidates (
    target text NOT NULL,
    x text NOT NULL,
    lag integer NOT NULL,
    n integer,
    n_eff numeric,
    rho numeric,
    p numeric,
    q numeric,
    tested integer,
    rho_a numeric,
    n_a integer,
    rho_b numeric,
    n_b integer,
    rho_recent numeric,
    n_recent integer,
    control text,
    rho_partial numeric,
    effect jsonb,
    score numeric,
    computed_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: discover_cards; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_cards (
    id text NOT NULL,
    x text,
    y text,
    lag integer,
    kind text NOT NULL,
    status text NOT NULL,
    rule text,
    why text,
    theme text,
    ctrl text,
    related integer DEFAULT 0 NOT NULL,
    rank numeric,
    card jsonb NOT NULL,
    computed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT discover_cards_kind_check CHECK ((kind = ANY (ARRAY['threshold'::text, 'groups'::text, 'week'::text, 'event'::text]))),
    CONSTRAINT discover_cards_status_check CHECK ((status = ANY (ARRAY['show'::text, 'hidden'::text])))
);

--
-- Name: discover_experiments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_experiments (
    id bigint NOT NULL,
    x text NOT NULL,
    y text NOT NULL,
    lag integer NOT NULL,
    op text NOT NULL,
    value numeric NOT NULL,
    title text NOT NULL,
    start_day date NOT NULL,
    days integer NOT NULL,
    status text DEFAULT 'running'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT discover_experiments_days_check CHECK ((days = ANY (ARRAY[7, 14, 21]))),
    CONSTRAINT discover_experiments_lag_check CHECK ((lag = ANY (ARRAY[0, 1]))),
    CONSTRAINT discover_experiments_op_check CHECK ((op = ANY (ARRAY['lt'::text, 'ge'::text]))),
    CONSTRAINT discover_experiments_status_check CHECK ((status = ANY (ARRAY['running'::text, 'cancelled'::text]))),
    CONSTRAINT discover_experiments_title_check CHECK (((length(title) >= 3) AND (length(title) <= 140)))
);

--
-- Name: discover_experiments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.discover_experiments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;

--
-- Name: discover_experiments_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.discover_experiments_id_seq OWNED BY public.discover_experiments.id;

--
-- Name: discover_known; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_known (
    x text NOT NULL,
    y text NOT NULL,
    lag integer NOT NULL,
    reason text NOT NULL
);

--
-- Name: discover_min_effect; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_min_effect (
    metric text NOT NULL,
    min_diff numeric NOT NULL,
    note text,
    CONSTRAINT discover_min_effect_min_diff_check CHECK ((min_diff > (0)::numeric))
);

--
-- Name: discover_seen; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_seen (
    x text NOT NULL,
    y text NOT NULL,
    lag integer NOT NULL,
    verdict text DEFAULT 'shown'::text NOT NULL,
    times integer DEFAULT 1 NOT NULL,
    last_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT discover_seen_verdict_check CHECK ((verdict = ANY (ARRAY['shown'::text, 'useless'::text, 'saved'::text])))
);

--
-- Name: discover_targets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discover_targets (
    target text NOT NULL,
    control text,
    why text
);

--
-- Name: exercise_map; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exercise_map (
    plan_name text NOT NULL,
    hevy_template_id text,
    custom_title text,
    exercise_type text,
    equipment text,
    muscle_group text,
    unilateral boolean DEFAULT false NOT NULL,
    skip boolean DEFAULT false NOT NULL,
    note text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: garmin_samples; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.garmin_samples WITH (security_invoker='true') AS
 SELECT s.activity_id,
    (s.start_utc + make_interval(secs => (u.t)::double precision)) AS ts,
    u.t AS sec,
    u.hr,
    u.speed_mps,
    u.distance_m,
    u.cadence,
    u.altitude_m
   FROM public.garmin_streams s,
    LATERAL UNNEST(s.t, s.hr, s.speed_mps, s.distance_m, s.cadence, s.altitude_m) u(t, hr, speed_mps, distance_m, cadence, altitude_m);

--
-- Name: hevy_exercise_templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hevy_exercise_templates (
    id text NOT NULL,
    title text NOT NULL,
    type text,
    primary_muscle_group text,
    secondary_muscle_groups text[],
    equipment text,
    is_custom boolean,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: hevy_routines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hevy_routines (
    date date NOT NULL,
    variant text NOT NULL,
    week_start date NOT NULL,
    routine_id text NOT NULL,
    folder_id bigint,
    title text,
    pushed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT hevy_routines_variant_check CHECK ((variant = ANY (ARRAY['home'::text, 'gym'::text])))
);

--
-- Name: injury_reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.injury_reports (
    report_id text NOT NULL,
    region text,
    side text,
    data jsonb NOT NULL,
    reported_at timestamp with time zone,
    status text DEFAULT 'new'::text NOT NULL,
    source text DEFAULT 'injury tracker'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT injury_reports_status_check CHECK ((status = ANY (ARRAY['new'::text, 'thread_opened'::text, 'dismissed'::text])))
);

--
-- Name: injury_rules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.injury_rules (
    injury_id text NOT NULL,
    region text NOT NULL,
    name text,
    status text NOT NULL,
    onset date,
    phase smallint,
    gates jsonb DEFAULT '[]'::jsonb NOT NULL,
    mindful jsonb DEFAULT '[]'::jsonb NOT NULL,
    training jsonb DEFAULT '{}'::jsonb NOT NULL,
    red_flags jsonb DEFAULT '[]'::jsonb NOT NULL,
    see_pt text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: insight_cards; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.insight_cards (
    slug text NOT NULL,
    rank integer DEFAULT 100 NOT NULL,
    mode text NOT NULL,
    horizon text NOT NULL,
    title text NOT NULL,
    what text NOT NULL,
    action text NOT NULL,
    sure text NOT NULL,
    sure_why text DEFAULT ''::text NOT NULL,
    caveat text,
    chart jsonb,
    chart_at timestamp with time zone,
    active boolean DEFAULT true NOT NULL,
    author text DEFAULT 'claude'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT insight_cards_mode_check CHECK ((mode = ANY (ARRAY['act'::text, 'think'::text]))),
    CONSTRAINT insight_cards_sure_check CHECK ((sure = ANY (ARRAY['Strong'::text, 'Good'::text, 'Early'::text])))
);

--
-- Name: insights; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.insights (
    id text NOT NULL,
    kind text DEFAULT 'correlation'::text NOT NULL,
    direction text,
    feature text,
    outcome text,
    first_seen date NOT NULL,
    last_seen date NOT NULL,
    times_seen integer DEFAULT 1 NOT NULL,
    n integer,
    window_days integer,
    spearman_rho numeric,
    rho_history jsonb DEFAULT '[]'::jsonb NOT NULL,
    status text DEFAULT 'candidate'::text NOT NULL,
    summary text,
    action text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT insights_kind_check CHECK ((kind = ANY (ARRAY['correlation'::text, 'pattern'::text, 'calibration'::text, 'note'::text]))),
    CONSTRAINT insights_status_check CHECK ((status = ANY (ARRAY['candidate'::text, 'confirmed'::text, 'weakening'::text, 'retired'::text, 'acted_on'::text])))
);

--
-- Name: lift_prs_reported; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lift_prs_reported (
    exercise text NOT NULL,
    load_lb numeric,
    added_lb numeric,
    reps integer DEFAULT 1 NOT NULL,
    pr_day date,
    when_text text,
    confidence text NOT NULL,
    note text,
    main boolean DEFAULT true NOT NULL,
    pattern text,
    source text DEFAULT 'interview'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lift_prs_reported_confidence_check CHECK ((confidence = ANY (ARRAY['High'::text, 'Medium'::text, 'Low'::text])))
);

--
-- Name: metric_daily; Type: MATERIALIZED VIEW; Schema: public; Owner: -
--

CREATE MATERIALIZED VIEW public.metric_daily AS
 SELECT day,
    metric,
    value
   FROM public.a_metric_daily
  WITH NO DATA;

--
-- Name: plan_weeks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.plan_weeks (
    week_start date NOT NULL,
    cycle smallint NOT NULL,
    week smallint NOT NULL,
    phase text NOT NULL,
    block text,
    kind text DEFAULT 'train'::text NOT NULL,
    theme text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT plan_weeks_kind_check CHECK ((kind = ANY (ARRAY['train'::text, 'intro'::text, 'test'::text, 'deload'::text, 'taper'::text])))
);

--
-- Name: programming_adjustments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.programming_adjustments (
    id bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    author text NOT NULL,
    kind text NOT NULL,
    trigger text NOT NULL,
    injury_id text,
    report_id text,
    week_start date,
    date date,
    summary text NOT NULL,
    evidence text,
    before jsonb,
    after jsonb,
    job_id bigint,
    reconciled_at timestamp with time zone,
    CONSTRAINT programming_adjustments_kind_check CHECK ((kind = ANY (ARRAY['applied'::text, 'proposed'::text, 'flag'::text])))
);

--
-- Name: programming_adjustments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.programming_adjustments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;

--
-- Name: programming_adjustments_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.programming_adjustments_id_seq OWNED BY public.programming_adjustments.id;

--
-- Name: rehab_content; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_content (
    key text NOT NULL,
    data jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

--
-- Name: rehab_daily_analysis; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_daily_analysis (
    date date NOT NULL,
    injury_id text NOT NULL,
    status text NOT NULL,
    headline text NOT NULL,
    journal text,
    recovery text,
    training text,
    next text,
    written_at timestamp with time zone DEFAULT now() NOT NULL,
    author text DEFAULT 'daily rehab routine'::text NOT NULL,
    CONSTRAINT rehab_daily_analysis_status_check CHECK ((status = ANY (ARRAY['improving'::text, 'holding'::text, 'mixed'::text, 'regressing'::text, 'flag'::text])))
);

--
-- Name: rehab_drill_prefs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_drill_prefs (
    drill_id text NOT NULL,
    pref text NOT NULL,
    saved_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rehab_drill_prefs_pref_check CHECK ((pref = ANY (ARRAY['keep'::text, 'skip'::text, 'none'::text])))
);

--
-- Name: rehab_video_feedback; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rehab_video_feedback (
    video_id text NOT NULL,
    rating text,
    note text,
    saved_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rehab_video_feedback_rating_check CHECK ((rating = ANY (ARRAY['good'::text, 'rejected'::text, 'unreviewed'::text])))
);

--
-- Name: sync_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sync_log (
    id bigint NOT NULL,
    job text NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    ok boolean,
    rows integer,
    detail text
);

--
-- Name: sync_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.sync_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.sync_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: tags_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.tags ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.tags_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

--
-- Name: weekly_plans; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.weekly_plans (
    week_start date NOT NULL,
    cycle smallint,
    week smallint,
    status text DEFAULT 'draft'::text NOT NULL,
    review_md text,
    changes jsonb DEFAULT '[]'::jsonb NOT NULL,
    plan_commit text,
    created_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    emailed_at timestamp with time zone,
    approved_at timestamp with time zone,
    pushed_at timestamp with time zone,
    sessions jsonb,
    hevy_folder_id bigint,
    athlete_note text,
    athlete_replied_at timestamp with time zone,
    scoreboard_notes jsonb,
    CONSTRAINT weekly_plans_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'approved'::text, 'changes_requested'::text, 'pushed'::text, 'skipped'::text]))),
    CONSTRAINT weekly_plans_week_start_check CHECK ((EXTRACT(isodow FROM week_start) = (1)::numeric))
);

--
-- Name: discover_experiments id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_experiments ALTER COLUMN id SET DEFAULT nextval('public.discover_experiments_id_seq'::regclass);

--
-- Name: programming_adjustments id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.programming_adjustments ALTER COLUMN id SET DEFAULT nextval('public.programming_adjustments_id_seq'::regclass);

--
-- Name: agent_jobs agent_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.agent_jobs
    ADD CONSTRAINT agent_jobs_pkey PRIMARY KEY (id);

--
-- Name: analytics_settings analytics_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.analytics_settings
    ADD CONSTRAINT analytics_settings_pkey PRIMARY KEY (key);

--
-- Name: bodyweight_log bodyweight_log_measured_at_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.bodyweight_log
    ADD CONSTRAINT bodyweight_log_measured_at_key UNIQUE (measured_at);

--
-- Name: bodyweight_log bodyweight_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.bodyweight_log
    ADD CONSTRAINT bodyweight_log_pkey PRIMARY KEY (id);

--
-- Name: card_feedback card_feedback_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.card_feedback
    ADD CONSTRAINT card_feedback_pkey PRIMARY KEY (card_id);

--
-- Name: dash_dashboards dash_dashboards_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_dashboards
    ADD CONSTRAINT dash_dashboards_pkey PRIMARY KEY (id);

--
-- Name: dash_dashboards dash_dashboards_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_dashboards
    ADD CONSTRAINT dash_dashboards_slug_key UNIQUE (slug);

--
-- Name: dash_placements dash_placements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_placements
    ADD CONSTRAINT dash_placements_pkey PRIMARY KEY (dashboard_id, widget_id);

--
-- Name: dash_widget_versions dash_widget_versions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_widget_versions
    ADD CONSTRAINT dash_widget_versions_pkey PRIMARY KEY (widget_id, version);

--
-- Name: dash_widgets dash_widgets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_widgets
    ADD CONSTRAINT dash_widgets_pkey PRIMARY KEY (id);

--
-- Name: discover_candidates discover_candidates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_candidates
    ADD CONSTRAINT discover_candidates_pkey PRIMARY KEY (target, x, lag);

--
-- Name: discover_cards discover_cards_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_cards
    ADD CONSTRAINT discover_cards_pkey PRIMARY KEY (id);

--
-- Name: discover_experiments discover_experiments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_experiments
    ADD CONSTRAINT discover_experiments_pkey PRIMARY KEY (id);

--
-- Name: discover_known discover_known_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_known
    ADD CONSTRAINT discover_known_pkey PRIMARY KEY (x, y, lag);

--
-- Name: discover_min_effect discover_min_effect_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_min_effect
    ADD CONSTRAINT discover_min_effect_pkey PRIMARY KEY (metric);

--
-- Name: discover_seen discover_seen_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_seen
    ADD CONSTRAINT discover_seen_pkey PRIMARY KEY (x, y, lag);

--
-- Name: discover_targets discover_targets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_targets
    ADD CONSTRAINT discover_targets_pkey PRIMARY KEY (target);

--
-- Name: exercise_map exercise_map_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exercise_map
    ADD CONSTRAINT exercise_map_pkey PRIMARY KEY (plan_name);

--
-- Name: exercise_patterns exercise_patterns_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exercise_patterns
    ADD CONSTRAINT exercise_patterns_pkey PRIMARY KEY (hevy_template_id);

--
-- Name: garmin_activities garmin_activities_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.garmin_activities
    ADD CONSTRAINT garmin_activities_pkey PRIMARY KEY (activity_id);

--
-- Name: garmin_streams garmin_streams_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.garmin_streams
    ADD CONSTRAINT garmin_streams_pkey PRIMARY KEY (activity_id);

--
-- Name: hevy_exercise_templates hevy_exercise_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hevy_exercise_templates
    ADD CONSTRAINT hevy_exercise_templates_pkey PRIMARY KEY (id);

--
-- Name: hevy_routines hevy_routines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hevy_routines
    ADD CONSTRAINT hevy_routines_pkey PRIMARY KEY (date, variant);

--
-- Name: hevy_sets hevy_sets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hevy_sets
    ADD CONSTRAINT hevy_sets_pkey PRIMARY KEY (workout_id, exercise_index, set_index);

--
-- Name: hevy_workouts hevy_workouts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hevy_workouts
    ADD CONSTRAINT hevy_workouts_pkey PRIMARY KEY (id);

--
-- Name: injury_checkins injury_checkins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.injury_checkins
    ADD CONSTRAINT injury_checkins_pkey PRIMARY KEY (injury_id, date);

--
-- Name: injury_reports injury_reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.injury_reports
    ADD CONSTRAINT injury_reports_pkey PRIMARY KEY (report_id);

--
-- Name: injury_rules injury_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.injury_rules
    ADD CONSTRAINT injury_rules_pkey PRIMARY KEY (injury_id);

--
-- Name: insight_cards insight_cards_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.insight_cards
    ADD CONSTRAINT insight_cards_pkey PRIMARY KEY (slug);

--
-- Name: insights insights_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.insights
    ADD CONSTRAINT insights_pkey PRIMARY KEY (id);

--
-- Name: lift_prs_reported lift_prs_reported_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lift_prs_reported
    ADD CONSTRAINT lift_prs_reported_pkey PRIMARY KEY (exercise);

--
-- Name: metric_catalog metric_catalog_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.metric_catalog
    ADD CONSTRAINT metric_catalog_pkey PRIMARY KEY (key);

--
-- Name: oura_documents oura_documents_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.oura_documents
    ADD CONSTRAINT oura_documents_pkey PRIMARY KEY (data_type, id);

--
-- Name: oura_heartrate oura_heartrate_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.oura_heartrate
    ADD CONSTRAINT oura_heartrate_pkey PRIMARY KEY (ts, source);

--
-- Name: plan_weeks plan_weeks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.plan_weeks
    ADD CONSTRAINT plan_weeks_pkey PRIMARY KEY (week_start);

--
-- Name: programming_adjustments programming_adjustments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.programming_adjustments
    ADD CONSTRAINT programming_adjustments_pkey PRIMARY KEY (id);

--
-- Name: rehab_content rehab_content_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_content
    ADD CONSTRAINT rehab_content_pkey PRIMARY KEY (key);

--
-- Name: rehab_daily_analysis rehab_daily_analysis_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_daily_analysis
    ADD CONSTRAINT rehab_daily_analysis_pkey PRIMARY KEY (date, injury_id);

--
-- Name: rehab_drill_map rehab_drill_map_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_drill_map
    ADD CONSTRAINT rehab_drill_map_pkey PRIMARY KEY (injury_id, drill_id);

--
-- Name: rehab_drill_prefs rehab_drill_prefs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_drill_prefs
    ADD CONSTRAINT rehab_drill_prefs_pkey PRIMARY KEY (drill_id);

--
-- Name: rehab_exercise_log rehab_exercise_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_exercise_log
    ADD CONSTRAINT rehab_exercise_log_pkey PRIMARY KEY (injury_id, date, seq);

--
-- Name: rehab_video_feedback rehab_video_feedback_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rehab_video_feedback
    ADD CONSTRAINT rehab_video_feedback_pkey PRIMARY KEY (video_id);

--
-- Name: run_types run_types_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run_types
    ADD CONSTRAINT run_types_pkey PRIMARY KEY (activity_id);

--
-- Name: sync_log sync_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sync_log
    ADD CONSTRAINT sync_log_pkey PRIMARY KEY (id);

--
-- Name: tags tags_oura_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tags
    ADD CONSTRAINT tags_oura_id_key UNIQUE (oura_id);

--
-- Name: tags tags_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tags
    ADD CONSTRAINT tags_pkey PRIMARY KEY (id);

--
-- Name: weekly_plans weekly_plans_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.weekly_plans
    ADD CONSTRAINT weekly_plans_pkey PRIMARY KEY (week_start);

--
-- Name: agent_jobs_pending; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX agent_jobs_pending ON public.agent_jobs USING btree (status, id);

--
-- Name: dash_placements_widget; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX dash_placements_widget ON public.dash_placements USING btree (widget_id);

--
-- Name: garmin_activities_type_start; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX garmin_activities_type_start ON public.garmin_activities USING btree (activity_type, start_time_local DESC);

--
-- Name: hevy_sets_template; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX hevy_sets_template ON public.hevy_sets USING btree (exercise_template_id);

--
-- Name: hevy_workouts_start; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX hevy_workouts_start ON public.hevy_workouts USING btree (start_time DESC);

--
-- Name: metric_daily_pk; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX metric_daily_pk ON public.metric_daily USING btree (metric, day);

--
-- Name: oura_documents_type_day; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oura_documents_type_day ON public.oura_documents USING btree (data_type, day);

--
-- Name: programming_adjustments_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX programming_adjustments_date ON public.programming_adjustments USING btree (date);

--
-- Name: programming_adjustments_open; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX programming_adjustments_open ON public.programming_adjustments USING btree (reconciled_at) WHERE (reconciled_at IS NULL);

--
-- Name: sync_log_job_started; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sync_log_job_started ON public.sync_log USING btree (job, started_at DESC);

--
-- Name: tags_days; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX tags_days ON public.tags USING btree (start_day, end_day);

--
-- Name: oura_documents oura_documents_tags; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER oura_documents_tags AFTER INSERT OR UPDATE ON public.oura_documents FOR EACH ROW EXECUTE FUNCTION public.tags_sync_oura();

--
-- Name: tags tags_category; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER tags_category BEFORE INSERT ON public.tags FOR EACH ROW EXECUTE FUNCTION public.tags_default_category();

--
-- Name: dash_placements dash_placements_dashboard_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_placements
    ADD CONSTRAINT dash_placements_dashboard_id_fkey FOREIGN KEY (dashboard_id) REFERENCES public.dash_dashboards(id) ON DELETE CASCADE;

--
-- Name: dash_placements dash_placements_widget_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_placements
    ADD CONSTRAINT dash_placements_widget_id_fkey FOREIGN KEY (widget_id) REFERENCES public.dash_widgets(id) ON DELETE CASCADE;

--
-- Name: dash_widget_versions dash_widget_versions_widget_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dash_widget_versions
    ADD CONSTRAINT dash_widget_versions_widget_id_fkey FOREIGN KEY (widget_id) REFERENCES public.dash_widgets(id) ON DELETE CASCADE;

--
-- Name: discover_experiments discover_experiments_x_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_experiments
    ADD CONSTRAINT discover_experiments_x_fkey FOREIGN KEY (x) REFERENCES public.metric_catalog(key);

--
-- Name: discover_experiments discover_experiments_y_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_experiments
    ADD CONSTRAINT discover_experiments_y_fkey FOREIGN KEY (y) REFERENCES public.metric_catalog(key);

--
-- Name: discover_min_effect discover_min_effect_metric_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_min_effect
    ADD CONSTRAINT discover_min_effect_metric_fkey FOREIGN KEY (metric) REFERENCES public.metric_catalog(key);

--
-- Name: discover_targets discover_targets_control_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_targets
    ADD CONSTRAINT discover_targets_control_fkey FOREIGN KEY (control) REFERENCES public.metric_catalog(key);

--
-- Name: discover_targets discover_targets_target_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discover_targets
    ADD CONSTRAINT discover_targets_target_fkey FOREIGN KEY (target) REFERENCES public.metric_catalog(key);

--
-- Name: garmin_streams garmin_streams_activity_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.garmin_streams
    ADD CONSTRAINT garmin_streams_activity_id_fkey FOREIGN KEY (activity_id) REFERENCES public.garmin_activities(activity_id) ON DELETE CASCADE;

--
-- Name: hevy_sets hevy_sets_workout_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hevy_sets
    ADD CONSTRAINT hevy_sets_workout_id_fkey FOREIGN KEY (workout_id) REFERENCES public.hevy_workouts(id) ON DELETE CASCADE;

--
-- Name: agent_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.agent_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: analytics_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.analytics_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: bodyweight_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.bodyweight_log ENABLE ROW LEVEL SECURITY;

--
-- Name: card_feedback; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.card_feedback ENABLE ROW LEVEL SECURITY;

--
-- Name: dash_dashboards coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.dash_dashboards FOR SELECT TO coach_dash USING ((deleted_at IS NULL));

--
-- Name: dash_placements coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.dash_placements FOR SELECT TO coach_dash USING (true);

--
-- Name: dash_widget_versions coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.dash_widget_versions FOR SELECT TO coach_dash USING (true);

--
-- Name: dash_widgets coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.dash_widgets FOR SELECT TO coach_dash USING (true);

--
-- Name: metric_catalog coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.metric_catalog FOR SELECT TO coach_dash USING (true);

--
-- Name: tags coach_dash_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY coach_dash_read ON public.tags FOR SELECT TO coach_dash USING (true);

--
-- Name: dash_dashboards; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dash_dashboards ENABLE ROW LEVEL SECURITY;

--
-- Name: dash_placements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dash_placements ENABLE ROW LEVEL SECURITY;

--
-- Name: dash_widget_versions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dash_widget_versions ENABLE ROW LEVEL SECURITY;

--
-- Name: dash_widgets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dash_widgets ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_candidates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_candidates ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_cards; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_cards ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_experiments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_experiments ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_known; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_known ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_min_effect; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_min_effect ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_seen; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_seen ENABLE ROW LEVEL SECURITY;

--
-- Name: discover_targets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.discover_targets ENABLE ROW LEVEL SECURITY;

--
-- Name: exercise_map; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exercise_map ENABLE ROW LEVEL SECURITY;

--
-- Name: exercise_patterns; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exercise_patterns ENABLE ROW LEVEL SECURITY;

--
-- Name: garmin_activities; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.garmin_activities ENABLE ROW LEVEL SECURITY;

--
-- Name: garmin_streams; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.garmin_streams ENABLE ROW LEVEL SECURITY;

--
-- Name: hevy_exercise_templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hevy_exercise_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: hevy_routines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hevy_routines ENABLE ROW LEVEL SECURITY;

--
-- Name: hevy_sets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hevy_sets ENABLE ROW LEVEL SECURITY;

--
-- Name: hevy_workouts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hevy_workouts ENABLE ROW LEVEL SECURITY;

--
-- Name: injury_checkins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.injury_checkins ENABLE ROW LEVEL SECURITY;

--
-- Name: injury_reports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.injury_reports ENABLE ROW LEVEL SECURITY;

--
-- Name: injury_rules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.injury_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: insight_cards; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.insight_cards ENABLE ROW LEVEL SECURITY;

--
-- Name: insights; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.insights ENABLE ROW LEVEL SECURITY;

--
-- Name: lift_prs_reported; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lift_prs_reported ENABLE ROW LEVEL SECURITY;

--
-- Name: metric_catalog; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.metric_catalog ENABLE ROW LEVEL SECURITY;

--
-- Name: oura_documents; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.oura_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: oura_heartrate; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.oura_heartrate ENABLE ROW LEVEL SECURITY;

--
-- Name: plan_weeks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.plan_weeks ENABLE ROW LEVEL SECURITY;

--
-- Name: programming_adjustments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.programming_adjustments ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_content; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_content ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_daily_analysis; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_daily_analysis ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_drill_map; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_drill_map ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_drill_prefs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_drill_prefs ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_exercise_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_exercise_log ENABLE ROW LEVEL SECURITY;

--
-- Name: rehab_video_feedback; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rehab_video_feedback ENABLE ROW LEVEL SECURITY;

--
-- Name: run_types; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.run_types ENABLE ROW LEVEL SECURITY;

--
-- Name: sync_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sync_log ENABLE ROW LEVEL SECURITY;

--
-- Name: tags; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.tags ENABLE ROW LEVEL SECURITY;

--
-- Name: weekly_plans; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.weekly_plans ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO coach_dash;

--
-- Name: FUNCTION a_correlations(p_days integer, p_end date, p_min_n integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.a_correlations(p_days integer, p_end date, p_min_n integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.a_correlations(p_days integer, p_end date, p_min_n integer) TO service_role;

--
-- Name: FUNCTION a_rehab_correlations(p_injury text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.a_rehab_correlations(p_injury text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.a_rehab_correlations(p_injury text) TO service_role;

--
-- Name: FUNCTION a_scoreboard(p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.a_scoreboard(p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.a_scoreboard(p_end date) TO service_role;

--
-- Name: FUNCTION a_seasonal_compare(p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.a_seasonal_compare(p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.a_seasonal_compare(p_end date) TO service_role;

--
-- Name: FUNCTION backup_restore_check(p_table text, p_rows jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_restore_check(p_table text, p_rows jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_restore_check(p_table text, p_rows jsonb) TO service_role;

--
-- Name: FUNCTION backup_table(p_table text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_table(p_table text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_table(p_table text) TO service_role;

--
-- Name: FUNCTION backup_tables(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.backup_tables() FROM PUBLIC;
GRANT ALL ON FUNCTION public.backup_tables() TO service_role;

--
-- Name: FUNCTION dash_actor(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_actor() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_actor() TO service_role;
GRANT ALL ON FUNCTION public.dash_actor() TO coach_dash;

--
-- Name: FUNCTION dash_card_week(p_week_start date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_card_week(p_week_start date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_card_week(p_week_start date) TO coach_dash;

--
-- Name: FUNCTION dash_check_spec(p_kind text, p_spec jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_check_spec(p_kind text, p_spec jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_check_spec(p_kind text, p_spec jsonb) TO service_role;
GRANT ALL ON FUNCTION public.dash_check_spec(p_kind text, p_spec jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_daily(p_from date, p_to date, p_metrics text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_daily(p_from date, p_to date, p_metrics text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_daily(p_from date, p_to date, p_metrics text[]) TO coach_dash;

--
-- Name: FUNCTION dash_day(p_day date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_day(p_day date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_day(p_day date) TO service_role;
GRANT ALL ON FUNCTION public.dash_day(p_day date) TO coach_dash;

--
-- Name: FUNCTION dash_discover(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_discover(p jsonb) FROM PUBLIC;

--
-- Name: FUNCTION dash_discover_card(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_discover_card(p jsonb) FROM PUBLIC;

--
-- Name: FUNCTION dash_discover_feed(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_discover_feed() FROM PUBLIC;

--
-- Name: FUNCTION dash_discover_feedback(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_discover_feedback(p jsonb) FROM PUBLIC;

--
-- Name: FUNCTION dash_experiment_cancel(p_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_experiment_cancel(p_id bigint) FROM PUBLIC;

--
-- Name: FUNCTION dash_experiment_start(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_experiment_start(p jsonb) FROM PUBLIC;

--
-- Name: FUNCTION dash_experiments(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_experiments() FROM PUBLIC;

--
-- Name: FUNCTION dash_health(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_health() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_health() TO service_role;
GRANT ALL ON FUNCTION public.dash_health() TO coach_dash;

--
-- Name: FUNCTION dash_insights(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_insights() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_insights() TO coach_dash;

--
-- Name: FUNCTION dash_lags(p_x text, p_y text, p_days integer, p_end date, p_detrend boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_lags(p_x text, p_y text, p_days integer, p_end date, p_detrend boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_lags(p_x text, p_y text, p_days integer, p_end date, p_detrend boolean) TO service_role;

--
-- Name: FUNCTION dash_link(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_link(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_link(p jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_list(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_list() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_list() TO service_role;
GRANT ALL ON FUNCTION public.dash_list() TO coach_dash;

--
-- Name: FUNCTION dash_load(p_slug text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_load(p_slug text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_load(p_slug text) TO service_role;
GRANT ALL ON FUNCTION public.dash_load(p_slug text) TO coach_dash;

--
-- Name: FUNCTION dash_marks(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_marks() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_marks() TO coach_dash;

--
-- Name: FUNCTION dash_metric_ok(p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_metric_ok(p_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_metric_ok(p_key text) TO service_role;
GRANT ALL ON FUNCTION public.dash_metric_ok(p_key text) TO coach_dash;

--
-- Name: FUNCTION dash_pairs(p_x text, p_y text, p_lag integer, p_days integer, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_pairs(p_x text, p_y text, p_lag integer, p_days integer, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_pairs(p_x text, p_y text, p_lag integer, p_days integer, p_end date) TO service_role;
GRANT ALL ON FUNCTION public.dash_pairs(p_x text, p_y text, p_lag integer, p_days integer, p_end date) TO coach_dash;

--
-- Name: FUNCTION dash_place_widget(p_slug text, p_widget bigint, p_pos integer, p_w integer, p_h integer, p_phone_pos integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_place_widget(p_slug text, p_widget bigint, p_pos integer, p_w integer, p_h integer, p_phone_pos integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_place_widget(p_slug text, p_widget bigint, p_pos integer, p_w integer, p_h integer, p_phone_pos integer) TO service_role;
GRANT ALL ON FUNCTION public.dash_place_widget(p_slug text, p_widget bigint, p_pos integer, p_w integer, p_h integer, p_phone_pos integer) TO coach_dash;

--
-- Name: FUNCTION dash_prs(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_prs(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_prs(p_from date, p_to date) TO coach_dash;

--
-- Name: FUNCTION dash_rehab_content(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_rehab_content() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_rehab_content() TO coach_dash;

--
-- Name: FUNCTION dash_rehab_save(e jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_rehab_save(e jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_rehab_save(e jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_rehab_state(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_rehab_state() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_rehab_state() TO coach_dash;

--
-- Name: FUNCTION dash_remove_widget(p_slug text, p_widget bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_remove_widget(p_slug text, p_widget bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_remove_widget(p_slug text, p_widget bigint) TO service_role;
GRANT ALL ON FUNCTION public.dash_remove_widget(p_slug text, p_widget bigint) TO coach_dash;

--
-- Name: FUNCTION dash_runs(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_runs(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_runs(p_from date, p_to date) TO coach_dash;

--
-- Name: FUNCTION dash_save_card_feedback(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_save_card_feedback(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_save_card_feedback(p jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_save_dashboard(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_save_dashboard(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_save_dashboard(p jsonb) TO service_role;
GRANT ALL ON FUNCTION public.dash_save_dashboard(p jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_save_layout(p_slug text, p_items jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_save_layout(p_slug text, p_items jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_save_layout(p_slug text, p_items jsonb) TO service_role;
GRANT ALL ON FUNCTION public.dash_save_layout(p_slug text, p_items jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_save_widget(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_save_widget(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_save_widget(p jsonb) TO service_role;
GRANT ALL ON FUNCTION public.dash_save_widget(p jsonb) TO coach_dash;

--
-- Name: FUNCTION dash_sessions(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_sessions(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_sessions(p_from date, p_to date) TO coach_dash;

--
-- Name: FUNCTION dash_trend(p_metric text, p_days integer, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_trend(p_metric text, p_days integer, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_trend(p_metric text, p_days integer, p_end date) TO service_role;
GRANT ALL ON FUNCTION public.dash_trend(p_metric text, p_days integer, p_end date) TO coach_dash;

--
-- Name: FUNCTION dash_weeks(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dash_weeks(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dash_weeks(p_from date, p_to date) TO coach_dash;

--
-- Name: FUNCTION discover_allowed(x text, xg text, y text, yg text, lag integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_allowed(x text, xg text, y text, yg text, lag integer) FROM PUBLIC;

--
-- Name: FUNCTION discover_bins(p_x text, p_y text, p_lag integer, p_start date, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_bins(p_x text, p_y text, p_lag integer, p_start date, p_end date) FROM PUBLIC;

--
-- Name: FUNCTION discover_card_build(p_x text, p_y text, p_lag integer, p_rho numeric, p_rho_recent numeric, p_n_recent integer, p_start date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_card_build(p_x text, p_y text, p_lag integer, p_rho numeric, p_rho_recent numeric, p_n_recent integer, p_start date) FROM PUBLIC;

--
-- Name: FUNCTION discover_card_finish(p_card jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_card_finish(p_card jsonb) FROM PUBLIC;

--
-- Name: FUNCTION discover_cards_refresh(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_cards_refresh() FROM PUBLIC;
GRANT ALL ON FUNCTION public.discover_cards_refresh() TO service_role;

--
-- Name: FUNCTION discover_context(p_x text, p_y text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_context(p_x text, p_y text) FROM PUBLIC;

--
-- Name: FUNCTION discover_control(p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_control(p_key text) FROM PUBLIC;

--
-- Name: FUNCTION discover_event_card(p_y text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_event_card(p_y text) FROM PUBLIC;

--
-- Name: FUNCTION discover_pairs(p_x text, p_y text, p_lag integer, p_start date, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_pairs(p_x text, p_y text, p_lag integer, p_start date, p_end date) FROM PUBLIC;

--
-- Name: FUNCTION discover_refresh(p_target text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_refresh(p_target text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.discover_refresh(p_target text) TO service_role;

--
-- Name: FUNCTION discover_refresh_all(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_refresh_all() FROM PUBLIC;
GRANT ALL ON FUNCTION public.discover_refresh_all() TO service_role;

--
-- Name: FUNCTION discover_refresh_logged(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_refresh_logged() FROM PUBLIC;

--
-- Name: FUNCTION discover_roll_core(p_xs text[], p_y text, p_days integer, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_roll_core(p_xs text[], p_y text, p_days integer, p_end date) FROM PUBLIC;

--
-- Name: FUNCTION discover_timing(p_key text, p_grp text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.discover_timing(p_key text, p_grp text) FROM PUBLIC;

--
-- Name: FUNCTION insight_charts_refresh(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.insight_charts_refresh() FROM PUBLIC;

--
-- Name: FUNCTION m_before_after(p_metric text, p_split date, p_tag text, p_days_each integer, p_exclude_tags text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_before_after(p_metric text, p_split date, p_tag text, p_days_each integer, p_exclude_tags text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_before_after(p_metric text, p_split date, p_tag text, p_days_each integer, p_exclude_tags text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_before_after(p_metric text, p_split date, p_tag text, p_days_each integer, p_exclude_tags text[]) TO coach_dash;

--
-- Name: FUNCTION m_cache_age(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_cache_age() FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_cache_age() TO service_role;

--
-- Name: FUNCTION m_corr(p_x text, p_y text, p_days integer, p_end date, p_lag integer, p_detrend boolean, p_control text, p_exclude_tags text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_corr(p_x text, p_y text, p_days integer, p_end date, p_lag integer, p_detrend boolean, p_control text, p_exclude_tags text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_corr(p_x text, p_y text, p_days integer, p_end date, p_lag integer, p_detrend boolean, p_control text, p_exclude_tags text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_corr(p_x text, p_y text, p_days integer, p_end date, p_lag integer, p_detrend boolean, p_control text, p_exclude_tags text[]) TO coach_dash;

--
-- Name: FUNCTION m_corr_core(p_xs text[], p_y text, p_days integer, p_end date, p_lags integer[], p_detrend boolean, p_control text, p_exclude_tags text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_corr_core(p_xs text[], p_y text, p_days integer, p_end date, p_lags integer[], p_detrend boolean, p_control text, p_exclude_tags text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_corr_core(p_xs text[], p_y text, p_days integer, p_end date, p_lags integer[], p_detrend boolean, p_control text, p_exclude_tags text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_corr_core(p_xs text[], p_y text, p_days integer, p_end date, p_lags integer[], p_detrend boolean, p_control text, p_exclude_tags text[]) TO coach_dash;

--
-- Name: FUNCTION m_holt(p_metric text, p_horizon integer, p_days integer, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_holt(p_metric text, p_horizon integer, p_days integer, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_holt(p_metric text, p_horizon integer, p_days integer, p_end date) TO service_role;
GRANT ALL ON FUNCTION public.m_holt(p_metric text, p_horizon integer, p_days integer, p_end date) TO coach_dash;

--
-- Name: FUNCTION m_kpi(p_metric text, p_stat text, p_compare text, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_kpi(p_metric text, p_stat text, p_compare text, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_kpi(p_metric text, p_stat text, p_compare text, p_end date) TO service_role;
GRANT ALL ON FUNCTION public.m_kpi(p_metric text, p_stat text, p_compare text, p_end date) TO coach_dash;

--
-- Name: FUNCTION m_phi(x double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_phi(x double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_phi(x double precision) TO service_role;
GRANT ALL ON FUNCTION public.m_phi(x double precision) TO coach_dash;

--
-- Name: FUNCTION m_refresh(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_refresh() FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_refresh() TO service_role;

--
-- Name: FUNCTION m_rho_stats(p_rho double precision, p_n_eff double precision, OUT ci_lo double precision, OUT ci_hi double precision, OUT p double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_rho_stats(p_rho double precision, p_n_eff double precision, OUT ci_lo double precision, OUT ci_hi double precision, OUT p double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_rho_stats(p_rho double precision, p_n_eff double precision, OUT ci_lo double precision, OUT ci_hi double precision, OUT p double precision) TO service_role;
GRANT ALL ON FUNCTION public.m_rho_stats(p_rho double precision, p_n_eff double precision, OUT ci_lo double precision, OUT ci_hi double precision, OUT p double precision) TO coach_dash;

--
-- Name: FUNCTION m_scan(p_target text, p_days integer, p_end date, p_detrend boolean, p_max_lag integer, p_exclude_tags text[], p_groups text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_scan(p_target text, p_days integer, p_end date, p_detrend boolean, p_max_lag integer, p_exclude_tags text[], p_groups text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_scan(p_target text, p_days integer, p_end date, p_detrend boolean, p_max_lag integer, p_exclude_tags text[], p_groups text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_scan(p_target text, p_days integer, p_end date, p_detrend boolean, p_max_lag integer, p_exclude_tags text[], p_groups text[]) TO coach_dash;

--
-- Name: FUNCTION m_series(p_metric text, p_start date, p_end date, p_detrend boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_series(p_metric text, p_start date, p_end date, p_detrend boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_series(p_metric text, p_start date, p_end date, p_detrend boolean) TO service_role;
GRANT ALL ON FUNCTION public.m_series(p_metric text, p_start date, p_end date, p_detrend boolean) TO coach_dash;

--
-- Name: FUNCTION m_tagged_days(p_tags text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_tagged_days(p_tags text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_tagged_days(p_tags text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_tagged_days(p_tags text[]) TO coach_dash;

--
-- Name: FUNCTION m_threshold(p_x text, p_y text, p_threshold numeric, p_lag integer, p_days integer, p_end date, p_exclude_tags text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.m_threshold(p_x text, p_y text, p_threshold numeric, p_lag integer, p_days integer, p_end date, p_exclude_tags text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.m_threshold(p_x text, p_y text, p_threshold numeric, p_lag integer, p_days integer, p_end date, p_exclude_tags text[]) TO service_role;
GRANT ALL ON FUNCTION public.m_threshold(p_x text, p_y text, p_threshold numeric, p_lag integer, p_days integer, p_end date, p_exclude_tags text[]) TO coach_dash;

--
-- Name: FUNCTION rls_auto_enable(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC;

--
-- Name: FUNCTION save_card_feedback(fb jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_card_feedback(fb jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_card_feedback(fb jsonb) TO service_role;

--
-- Name: FUNCTION save_injury_entry(e jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_injury_entry(e jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_injury_entry(e jsonb) TO service_role;

--
-- Name: FUNCTION save_rehab_analysis(a jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_rehab_analysis(a jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_rehab_analysis(a jsonb) TO service_role;

--
-- Name: FUNCTION tag_from_oura(d jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tag_from_oura(d jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.tag_from_oura(d jsonb) TO service_role;

--
-- Name: FUNCTION tags_default_category(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tags_default_category() FROM PUBLIC;

--
-- Name: FUNCTION tags_sync_oura(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tags_sync_oura() FROM PUBLIC;

--
-- Name: TABLE bodyweight_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.bodyweight_log TO service_role;

--
-- Name: TABLE a_bodyweight; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_bodyweight TO service_role;

--
-- Name: TABLE oura_documents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.oura_documents TO service_role;

--
-- Name: TABLE a_daily_recovery; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_daily_recovery TO service_role;

--
-- Name: TABLE analytics_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.analytics_settings TO service_role;

--
-- Name: TABLE garmin_activities; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.garmin_activities TO service_role;

--
-- Name: TABLE garmin_streams; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.garmin_streams TO service_role;

--
-- Name: TABLE hevy_workouts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.hevy_workouts TO service_role;

--
-- Name: TABLE run_types; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.run_types TO service_role;

--
-- Name: TABLE a_runs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_runs TO service_role;

--
-- Name: TABLE exercise_patterns; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.exercise_patterns TO service_role;

--
-- Name: TABLE hevy_sets; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.hevy_sets TO service_role;

--
-- Name: TABLE a_strength_sets; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_strength_sets TO service_role;

--
-- Name: TABLE card_feedback; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.card_feedback TO service_role;

--
-- Name: TABLE a_strength_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_strength_sessions TO service_role;

--
-- Name: TABLE a_daily_training; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_daily_training TO service_role;

--
-- Name: TABLE oura_heartrate; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.oura_heartrate TO service_role;

--
-- Name: TABLE a_post_session_hr; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_post_session_hr TO service_role;

--
-- Name: TABLE a_fuel_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_fuel_sessions TO service_role;


--
-- Name: FUNCTION a_fuel_compare(p_days integer, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.a_fuel_compare(p_days integer, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.a_fuel_compare(p_days integer, p_end date) TO service_role;


--
-- Name: TABLE a_recovery_baseline; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_recovery_baseline TO service_role;

--
-- Name: TABLE a_day_pairs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_day_pairs TO service_role;

--
-- Name: TABLE injury_checkins; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.injury_checkins TO service_role;

--
-- Name: TABLE a_injury_mornings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_injury_mornings TO service_role;

--
-- Name: TABLE metric_catalog; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.metric_catalog TO service_role;
GRANT SELECT ON TABLE public.metric_catalog TO coach_dash;

--
-- Name: TABLE a_metric_daily; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_metric_daily TO service_role;

--
-- Name: TABLE rehab_exercise_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_exercise_log TO service_role;

--
-- Name: TABLE a_rehab_daily; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_rehab_daily TO service_role;

--
-- Name: TABLE rehab_drill_map; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_drill_map TO service_role;

--
-- Name: TABLE a_rehab_mix; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_rehab_mix TO service_role;

--
-- Name: TABLE a_rehab_progress; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_rehab_progress TO service_role;

--
-- Name: TABLE a_rehab_response; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_rehab_response TO service_role;

--
-- Name: TABLE a_rehab_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_rehab_sessions TO service_role;

--
-- Name: TABLE tags; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.tags TO service_role;
GRANT SELECT ON TABLE public.tags TO coach_dash;

--
-- Name: TABLE a_tag_days; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_tag_days TO service_role;
GRANT SELECT ON TABLE public.a_tag_days TO coach_dash;

--
-- Name: TABLE a_weekly_summary; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.a_weekly_summary TO service_role;

--
-- Name: TABLE agent_jobs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.agent_jobs TO service_role;

--
-- Name: SEQUENCE agent_jobs_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.agent_jobs_id_seq TO service_role;

--
-- Name: TABLE dash_dashboards; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dash_dashboards TO service_role;
GRANT SELECT ON TABLE public.dash_dashboards TO coach_dash;

--
-- Name: TABLE dash_placements; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dash_placements TO service_role;
GRANT SELECT ON TABLE public.dash_placements TO coach_dash;

--
-- Name: TABLE dash_widget_versions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dash_widget_versions TO service_role;
GRANT SELECT ON TABLE public.dash_widget_versions TO coach_dash;

--
-- Name: TABLE dash_widgets; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dash_widgets TO service_role;
GRANT SELECT ON TABLE public.dash_widgets TO coach_dash;

--
-- Name: TABLE discover_candidates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_candidates TO service_role;

--
-- Name: TABLE discover_cards; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_cards TO service_role;

--
-- Name: TABLE discover_experiments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_experiments TO service_role;

--
-- Name: SEQUENCE discover_experiments_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.discover_experiments_id_seq TO service_role;

--
-- Name: TABLE discover_known; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_known TO service_role;

--
-- Name: TABLE discover_min_effect; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_min_effect TO service_role;

--
-- Name: TABLE discover_seen; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_seen TO service_role;

--
-- Name: TABLE discover_targets; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.discover_targets TO service_role;

--
-- Name: TABLE exercise_map; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.exercise_map TO service_role;

--
-- Name: TABLE garmin_samples; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.garmin_samples TO service_role;

--
-- Name: TABLE hevy_exercise_templates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.hevy_exercise_templates TO service_role;

--
-- Name: TABLE hevy_routines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.hevy_routines TO service_role;

--
-- Name: TABLE injury_reports; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.injury_reports TO service_role;

--
-- Name: TABLE injury_rules; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.injury_rules TO service_role;

--
-- Name: TABLE insight_cards; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.insight_cards TO service_role;

--
-- Name: TABLE insights; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.insights TO service_role;

--
-- Name: TABLE lift_prs_reported; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.lift_prs_reported TO service_role;

--
-- Name: TABLE metric_daily; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.metric_daily TO service_role;
GRANT SELECT ON TABLE public.metric_daily TO coach_dash;

--
-- Name: TABLE plan_weeks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.plan_weeks TO service_role;

--
-- Name: TABLE programming_adjustments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.programming_adjustments TO service_role;

--
-- Name: TABLE rehab_content; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_content TO service_role;

--
-- Name: TABLE rehab_daily_analysis; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_daily_analysis TO service_role;

--
-- Name: TABLE rehab_drill_prefs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_drill_prefs TO service_role;

--
-- Name: TABLE rehab_video_feedback; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rehab_video_feedback TO service_role;

--
-- Name: TABLE sync_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.sync_log TO service_role;

--
-- Name: SEQUENCE sync_log_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.sync_log_id_seq TO service_role;

--
-- Name: TABLE weekly_plans; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.weekly_plans TO service_role;

--
-- PostgreSQL database dump complete
--


-- Scheduled jobs (times are UTC; pick times after your morning wearable sync has usually landed).
-- Daily: scan for links between habits and recovery (leads for Claude's weekly review).
select cron.schedule('discover_refresh', '0 16 * * *', 'select public.discover_refresh_logged()');
-- Weekly: redraw the Insights charts before the weekly review.
select cron.schedule('insight_charts', '0 22 * * 6', 'select public.insight_charts_refresh()');

-- Which update files (worker/supabase/migrations/) this database has had. Empty at version 1.0. When an update file is
-- added, fold its change into this schema and insert its id here. See worker/supabase/migrations/README.md.
create table if not exists public.template_migrations (
  id text primary key,
  applied_at timestamptz not null default now()
);
alter table public.template_migrations enable row level security;
revoke all on public.template_migrations from anon, authenticated;
grant select, insert on public.template_migrations to service_role;
