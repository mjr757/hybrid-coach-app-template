# Analytics Framework: training, recovery and everyday life

Generic version from the template. The views and functions are defined in `worker/supabase/schema.sql`;
strength and card-grade parts fill in once training is logged.
Used by the Saturday review (`routines/saturday_review.md`, section 4) and by coaching sessions.

## 1. What the athlete asked for
Every weekly review shows how the body handles training stress on top of everyday life, how well it
recovers from session to session, and how the athlete grades the sessions. It explains how training
moves the Oura metrics and how the Oura metrics move training. Oura evidence backs any material
change to next week. The review finds correlations and strategic insights instead of reading data back.
Over time it highlights weak and strong links between specific workouts (exercise, pattern,
intensity, volume, timing) and the health data.

## 2. The four questions every review answers
1. **Training → recovery.** What did this week's sessions do to the nights after them (HRV, RHR,
   sleep, readiness, temperature) and how long did recovery take (one night or two)?
2. **Recovery → training.** When the athlete went in recovered or not, how did the session go
   (session RPE, set RPE, energy, performance index, run efficiency)?
3. **Everyday life → recovery.** How much of the recovery picture is work, stress, steps, bedtime and
   sleep rather than training? (Life stress counts as load. The plan adapts to it, not the reverse.)
4. **Grading.** How did the athlete rate the sessions (session RPE, energy before/after, body flags)?
   Do the grades agree with the objective data? A grade that keeps disagreeing with the data is an
   insight too (see "calibration" in section 7).

## 3. Day convention (read this before any query)
- An Oura **day** is the morning you wake up. Sleep, HRV, RHR, readiness and temperature on day D
  describe the night **from D-1 to D**. Steps, stress and activity on day D are **during** day D.
- Training on day D is therefore judged by Oura day **D+1** ("the night after", `_after` columns) and
  **D+2** ("two nights after", `_2n`). Going-in state for a session on day D is Oura day D (`_in`).
- All times are the athlete's local time zone (set in `coach.config.json`).
- The ring is off during workouts. Session heart rate comes from the Garmin watch. The ring's first
  readings after a session give `post_hr_elevation`.

## 3b. Eras: when life resets the baseline
Some life changes move every recovery metric for months: a move, a new job, a new schedule, a long illness.
Mark the day it started with a tag of `category = 'era'` (the Discover scan and the cards use the latest
one). Then:
- **Do both reads, and say which is which.** (1) The plain trend over time, with no context; (2) recent
  values judged against the days since the era began. A value below the old normal is not automatically a
  problem.
- **Mixed windows.** The 90-day baseline (`a_recovery_baseline`, scoreboard) straddles the era start for 90
  days: say so when it decides a verdict, and compare with days since the start when it matters.
- **Seasonal and year-ago comparisons** compare the new era with the old one: read `season_adjusted` with that
  in mind.
- **Correlations and the ledger.** Windows that cross the start can show a step change as a "trend":
  detrend, or check that a pair holds inside the new era before treating it as current.

## 4. Database objects (Supabase, `public`, read-only views unless noted)
Every object is defined in the template's `worker/supabase/schema.sql`.

| Object | Grain | What it holds |
|---|---|---|
| `analytics_settings` (table) | key | bodyweight_lb, max_hr, resting_hr, baseline_days, bad_z. Update the rows when facts change |
| `exercise_patterns` (table) | Hevy template | pattern (squat, hinge, olympic, press_vertical, press_horizontal, pull_vertical, pull_horizontal, single_leg, carry, core, arms, prehab, warmup, conditioning), main-lift key (bs fs dl cl sp pp bp pu), unilateral, bodyweight. **Add a row whenever the plan adds a new Hevy exercise** (`unmapped_sets` > 0 in `a_strength_sessions` means one is missing) |
| `a_daily_recovery` | Oura day | readiness, recovery index, temp deviation, sleep score, HRV, lowest RHR, sleep HR, breathing rate, sleep/deep/REM hours, efficiency, latency, bedtime (hours after 6pm), wake time, naps, steps, active calories, sedentary hours, high-stress and high-recovery minutes, resilience (1-5), SpO2, breathing disturbance, Oura non-run activity minutes, tags |
| `a_recovery_baseline` | Oura day | the above plus 90-day rolling mean/SD (day itself excluded) and **z-scores oriented so negative = worse** (`hrv_z`, `rhr_z`, `sleep_z`, `readiness_z`, `temp_z`, `sleep_h_z`, `breath_z`, `stress_z`), `recovery_z` (mean of HRV, RHR and sleep z) and bad-day counts over the last 7 days (`*_bad_7d`; 4+ = trend flag) |
| `a_strength_sets` | Hevy set | pattern, lift key, working/hard flags, load incl. bodyweight (7-day bodyweight trend on or before the day, else `analytics_settings.bodyweight_lb`), e1RM (RPE-adjusted Epley, 1-10 reps). Ignores workouts under 5 minutes |
| `bodyweight_log` (table) | reading | measured_at, weight_lb, context (`morning_fasted`, `post_workout`, `other`), source, note. Insert every weight the athlete reports (chat, card notes) |
| `a_bodyweight` | local day | weight_lb (morning-fasted reading wins, else the day's mean), context, readings, trend_7d, trend_28d |
| `a_strength_sessions` | training day | strength minutes, working/hard sets, average/max set RPE, tonnage, main-lift sets, hard sets by pattern, top e1RM by lift, **perf_index**, card grade (session RPE, energy before/after/delta, body flag, fed/fasted (snack or meal is in `a_fuel_sessions`), hours since meal, last meal day and `meal_prior_day` (true when the last meal was the day before; hours add 24), location, start hour, notes). Includes graded card days with no Hevy workout |
| `a_runs` | Garmin activity (every sport) | minutes, miles, pace (min/mile), avg/max HR, %max, TRIMP, minutes at 87%+ max, Zone 2 minutes, metres per beat, decoupling %, HRR60, estimated RPE;  also `sport` (run, bike, row, other: only `run` is a run), `run_type` (easy, long, tempo, intervals, strides, time trial, hills; worked out from name, laps and %max, overridden by a row in `run_types`), Garmin aerobic/anaerobic training effect, Garmin load and label, cadence, grade-adjusted pace, laps, active kcal. `a_daily_training` counts runs, miles and run minutes for `sport = 'run'` only; load still counts every session |
| `a_daily_training` | calendar day | everything trained that day, **load** (session RPE x minutes), load source (card or estimated), 7-day acute load, 28-day chronic weekly load, ACWR, monotony, strain |
| `a_post_session_hr` | training day | Oura HR 20-80 min after the last session vs. the prior 14 days' daytime awake HR |
| `a_day_pairs` | calendar day | **the core table**: day D training + day D life + going-in state (`_in`) + night after (`_after`) + two nights after (`_2n`) |
| `a_scoreboard(p_end)` (function) | metric | **the email scoreboard**: the 7 days ending p_end vs. the previous 90 days for readiness, HRV, resting HR, sleep hours, training load, cumulative stress and bedtime consistency. Returns the 7-day value, 90-day mean, % vs mean, oriented z, normal range (mean ± 1 SD of your 7-day averages), verdict and tone. The Worker calls it when it builds the Sunday email |
| `a_seasonal_compare(p_end)` (function) | metric × window | **same weeks last year**: for HRV, resting HR, readiness, sleep hours, bedtime, cumulative stress and moderate/high activity minutes, the mean over the 7 and 28 days ending p_end, the same days 364 and 728 days earlier (weekdays line up), `vs_last_year`, `this_vs_prior90` (this window minus the 90 days before it), `last_vs_prior90` (the same for last year = the usual seasonal drift) and `season_adjusted` (the difference, oriented so negative = worse than the season explains), with day counts |
| `a_weekly_summary` | Monday week | the week-over-week scoreboard (training days, runs, miles, load, ACWR, monotony, hard sets, tonnage, hard-run minutes, average session RPE, energy, perf_index, body-flag days, graded vs. logged sessions, recovery/HRV/RHR z, sleep hours, poor-recovery days, steps, stress, bedtime spread) |
| `a_correlations(p_days, p_end, p_min_n)` (function) | feature x outcome | n, Pearson r, **Spearman rho**, slope, outcome mean when the feature is above vs. below its mean, strength label, noise check |
| `insights` (table, written by the routine) | finding | the insights ledger (section 8) |
| `metric_catalog` (table) | metric | 92 metrics: key, name, group, source, unit, roll-up (`agg`), `higher_better`, `zero_fill` (a day with no session = 0), `data_start` (earlier days are missing, not 0), decimals, description. Add a row (and a line in `a_metric_daily`) for every new metric |
| `tags` (table) / `a_tag_days` | tag / tag x day | life events, Oura app tags (synced by trigger from `oura_documents`, source `oura`) and context periods; `effect_start`/`effect_end` = the days the tag explains (Oura tags: their day and the next morning), `ongoing` for open periods. **Mirrors `athlete_profile/10_life_events.csv`; add new events to both until the Saturday review reads `tags`** |
| `a_metric_daily` / `metric_daily` (materialized cache) | day x metric | one value per day per metric (long format) from the views above. Sleep and recovery on the morning you wake, training on its local day. The view takes ~4 s, so **call `select m_refresh()` before reading `metric_daily`** (the Phase 4 app will call it after each sync); `m_cache_age()` says when it was last rebuilt |
| `m_corr(x, y, days, end, lag, detrend, control, exclude_tags)` | pair | Spearman rho of x on day d vs y on day d+lag; n, effective n (lag-1 autocorrelation), 95% CI, p, verdict (strict / possible / no link / too early to say). `detrend` = each value minus its prior 28-day mean; `control` = partial rank correlation on a third metric (same day as y); `exclude_tags` = tag names or `{*}` |
| `m_scan(target, days, end, detrend, max_lag, exclude_tags, groups)` | metric | "what moves this metric": every metric at lags 0..max_lag, Benjamini-Hochberg q over all tests, strongest lag per metric |
| `m_before_after(metric, split, tag, days_each, exclude_tags)` | mode | before vs after a date or a tag's first day: medians, Mann-Whitney U, z (positive = after higher), p; `raw` and `trend_adjusted` (residuals from the before-period line; overstates the change when the before-period trend is steep) |
| `m_threshold(x, y, threshold, lag, days, end, exclude_tags)` | split | y when x ≥ threshold vs below: medians, means, Mann-Whitney p |
| `m_holt(metric, horizon, days, end)` | day | Holt linear trend (no season) fitted to the last `days`, history + forecast with an 80% band |
| `m_kpi(metric, stat, compare, end)` | KPI | `stat` avg7 / avg28 / sum7 / sum28 / latest vs `normal90` (the same statistic over the 90 windows before) or `lastyear` (the same window 364 days earlier); value, base, SD, change, %, z, verdict (normal / better / worse / high / low / too early to say) |
| `discover_candidates` (table, written daily by `discover_refresh_logged()`, pg_cron `discover_refresh`, daily) | outcome x predictor x lag | Hub Discover. For each outcome in `discover_targets` (22: overnight heart, sleep stages, latency, temperature, session RPE/energy, performance, run efficiency, daytime stress/recovery, steps) every metric is tested same day / day before (`m_corr_core`, detrended) and as a 7-day mean vs the 4 weeks before (`discover_roll_core`, lag code 7). Pairs that are true by construction are never tested (`discover_allowed`: composite scores, y before x, the same night's sleep and heart measures, same-group pairs, training x training except rolling load, activity counters x training, `discover_known` incl. the ledger's stress → HRV and hard runs → HRV). Kept: BH q < 0.10 across that outcome's tests, n_eff >= 40, abs(rho) >= 0.15 (>= 0.10 with n_eff >= 300), not reversed in both halves of its own history, still >= 0.10 with sleep length held constant for deep/REM; near-duplicate predictors collapsed. Stores halves, since-the-latest-era rho, partial rho, dose-response bands (`discover_bins`: Y minus its prior-28-day mean across five bands of X) and a score that favours cross-domain, controllable and week-level links and down-weights Oura's daytime stress/recovery minutes against overnight heart measures (half-known). `discover_seen` keeps what was shown, saved or marked not useful |
| `discover_cards` (table, rebuilt after each daily scan by `discover_cards_refresh()`) / `dash_discover_feed()` | card | Discover v2. Each scanned link becomes one card drawn the way that fits it, in raw units: **threshold** (Y flat on one side of an X value, different past it: deciles of X, best split with the smaller side 30+ days and at most 40%, flat bigger side, step >= the minimum effect, same sign as the scan), **groups** (with vs without / by value / quarters, before vs since the era start; headline is "since <era>" when that gap is >= the minimum and twice the all-era gap), **week** (7-day links: weekly averages, weeks above vs below the median since the era start, or the last 6 months, with the pre-era split for comparison; under 12 weeks = "early signal"), **event** (`discover_event_card`: HRV days -7..21 around each illness tag vs days -35..-8). Rules (hidden with the reason, shown on the page): gap below `discover_min_effect` (per metric, else 0.3 SD of Y), any group under 10 days (8 since the era start), chart direction disagrees with the scan, same pair at another lag, same theme (daytime stress/recovery minutes vs hrv/rhr/sleep_avg_hr/recovery_index is one theme). Rank = control weight (yes 1, partly 0.75, no 0.45 from `discover_control`) x effect/minimum (cap 3) x sample factor x 1.1 for since-era cards. |
| `discover_experiments` / `dash_experiment_start`, `dash_experiment_cancel`, `dash_experiments()` | test | "Test it": a daily rule on X (under / at least a value, X the athlete controls or partly controls) for 7, 14 or 21 days, at most 3 running. Result once the last outcome day is in: Y on the days the rule was kept vs the 14 days before the start, and the same comparison a year earlier (season), judged against the minimum effect |
| `discover_context` / `discover_card_finish` / `dash_discover_card(p)` | context, redraw | Every card compares its two sides on bedtime, wake time, total sleep, steps, cumulative stress and training load (a factor counts only when it covers half of each side's days) and on when the days fell; a gap at least the metric's minimum effect is flagged. Same-day and next-day cards re-run the link holding each flagged factor steady (`m_corr` with a control, over the card's dates); a factor is cleared if the link keeps the same sign and at least half its strength. Uncleared factors (and days falling 60+ days apart, 14+ for week cards) make the card Tangled: rank x0.6. Week cards can't be adjusted (too few weeks), so any flagged factor tangles them. `dash_discover_card` redraws one scanned pair for window era / 6m / 1y / all and timing 0 / 1 / 7; it reports the window's own correlation, and its How sure says the chance check covers only the scan's view. |
| `insight_cards` (table, Claude writes) / `insight_charts_refresh()` (pg_cron `insight_charts` Sat 22:00 UTC) / `dash_insights()` | insight | Hub Explore > **Insights**. Each row: slug, rank, mode (`act` = Do this, `think` = Think about it), horizon in plain words, title, what, action, how sure (Strong/Good/Early) and why, caveat, chart JSON. The refresh redraws every chart from `metric_daily` and `tags` (illness +3 days and the night after travel/alcohol/hotel/late meal left out of habit reads) and logs `sync_log` job `insight_charts`; the Saturday review (step 6b) checks the words against them, adds and retires insights. The template starts with two example cards (nights out, weekday) and their chart blocks; Claude writes the rest from a full-history review. The Discover scan keeps running as leads for Claude only. |
| `dash_link(p)` / `discover_bins(x, y, lag, start, end)` | band | Dose-response for any pair: five bands of X (or none + four bands when X is mostly zero), median and middle half of Y vs its usual, raw typical Y, Spearman on the same footing. Widget kind `link` |
| `injury_checkins` (table, from the injury tracker) | injury x morning | pain at rest and worst (24 h), stiffness, better/same/worse, range checks (0-4), drill responses, `exercises` (the day's drills), sleep position (`sleep_positions` multi-select ; older rows `sleep_position` incl. 'mixed'), red flags, triggers, notes |
| `rehab_exercise_log` (table, from the injury tracker) | injury x day x session x drill | drill_id, `session_start` and `session_minutes` (sessions added with time and duration), `time_of_day` derived from the start, progression step 1-4, sets, reps (unit reps/sec; m only on old rows), `hold_sec` per rep, load, per side, felt |
| `a_rehab_daily` | injury x day x drill | top and low step, total volume (sets x reps x hold, or sets x seconds), sets, sessions and their start times, any hurt or hard |
| `a_rehab_sessions` | injury x day x session | start, minutes, drills, sets, top step, any hurt |
| `rehab_drill_map` (table, generated from `tracker_data.json`) | injury x drill | focus direct/supporting/other, area, phases prescribed |
| `a_rehab_mix` | injury x day | sessions and spread, direct / supporting / other sets, direct share, supporting areas hit and missed for the phase, off-phase drills, average step by focus, felt counts |
| `a_rehab_response` | injury x journal day | the day's mix next to next-morning changes in worst pain, stiffness and range, and the night between (sleep vs mean, HRV z, stress) |
| `a_rehab_correlations(injury_id)` (function) | feature x outcome | Pearson r, n, next-morning change above vs below the median, for rehab and recovery features |
| `rehab_daily_analysis` (table, written by the daily rehab routine) | day x injury | Claude's daily read shown on the tracker's Review tab: status (improving/holding/mixed/regressing/flag), headline, journal, recovery, training, next. Write with `save_rehab_analysis(jsonb)`; instructions `routines/daily_rehab_analysis.md` |
| `a_rehab_progress` | logged drill | each log next to the previous and first log of that drill: step and volume change, times logged |
| `a_injury_mornings` | injury x morning | each check-in next to the night before (sleep score and hours, HRV, RHR, readiness, bedtime, stress). Same day convention: the check-in date is the Oura day of the night before |

## 5. Metric definitions (added to `athlete_profile/06_data_sources.md`)
| Metric | Definition | Read it as |
|---|---|---|
| z-score | (value - 90-day mean) / 90-day SD, sign flipped for RHR, temperature, breathing rate and stress | 0 = normal for you; -1 = a clearly worse day; -2 = rare |
| recovery_z | mean of HRV z, RHR z and sleep-score z | one number for "how recovered", night by night |
| Load | session RPE (card) x session minutes (Foster sRPE). Without a card grade: average set RPE (default 6) x strength minutes + estimated run RPE x run minutes | the stress of a day, in one unit across lifting and running |
| Acute / chronic | 7-day load sum / 28-day load sum ÷ 4 | this week vs. what you are used to |
| ACWR | acute ÷ chronic | 0.8-1.3 normal; > 1.5 a spike; < 0.8 a drop (deload or missed days) |
| Monotony | 7-day mean load ÷ 7-day SD | > 2.0 = every day feels the same; strain rises faster |
| Strain | 7-day load x monotony | weekly stress that accounts for sameness |
| TRIMP | Banister: Σ minutes x HRR x 0.64e^(1.92 HRR), HRR from resting and max HR in `analytics_settings` | heart-rate cost of a run |
| Hard-run minutes | minutes at 87%+ of max HR | the intensity that costs a night of recovery (section 9) |
| Metres per beat | distance ÷ (avg HR x minutes) | aerobic efficiency; rising at the same pace = fitter |
| Decoupling | drop in speed/HR from the first to the second half of a run, % | > 5% on a steady run = aerobic base or fatigue limit. Ignore on intervals |
| HRR60 | largest 60 s heart-rate drop starting at 85%+ of max | faster drop = better recovery between efforts |
| Post-session HR elevation | Oura bpm 20-80 min after the session minus your normal daytime bpm | how hard the session hit the system; should shrink as fitness rises |
| perf_index | mean over the day's lifts of top e1RM ÷ best e1RM for that lift in the prior 56 days | 1.00 = matched recent best; < 0.97 = under par; > 1.02 = progressing |
| Energy delta | energy after - energy before (1-5) | positive = the session gave energy; negative = it took it |
| Hard sets by pattern | working sets at RPE 7+ per movement pattern per day/week | which patterns drive recovery cost |

## 6. Weekly analysis protocol (the routine follows this order)
1. **Data check.** `sync_log` for the week; count Oura days, Hevy sessions, graded cards and Garmin runs. Cross-check Oura `workout` documents (non-walking) against Garmin and Hevy: one with no match is a sync gap to name and ask about, not a missing session. Never report "no training" while any of the three has a session.
   Say what is missing. Never treat missing data as a bad day.
2. **Scoreboard.** `select * from a_weekly_summary order by week_start desc limit 5`. Compare this week
   with the previous 3. Report direction and size, not the raw numbers.
3. **Session by session.** `a_day_pairs` for the 7 days: for each training day, the going-in state,
   the load, the grade, and what the night after and two nights after did. Find the hardest-hit night
   and say what caused it (training, stress, bedtime, travel, tag). Nights listed in
   `athlete_profile/10_life_events.csv` (alcohol, late nights, travel, illness the athlete reported)
   are attributed to that event and left out of training-recovery reads and plan changes.
4. **Recovery lag.** For hard days (load in the top quarter, or 5+ hard-run minutes), the number of
   nights until `recovery_z` is back above -0.5. Compare with the cycle average.
5. **Grading.** Session RPE vs. prescribed RPE on the cards; energy before vs. `recovery_z_in`; body
   flags and where they cluster (pattern, weekday). Flag calibration gaps (section 7).
6. **Correlations.** Run `a_correlations(42, <saturday>)` and `a_correlations(84, <saturday>)`. Keep pairs
   with `confidence = 'likely real'` in **both** windows, or in 42 days plus the ledger. Read Spearman rho.
7. **Ledger.** Update `insights` (section 8). Promote, weaken or retire findings.
8. **Decide** (section 10), then write the review section (section 11).

Useful queries:
```sql
-- this week's days
select day, trained, load, load_source, hard_sets, hard_sets_by_pattern, run_z4_5_min, session_rpe,
       energy_before, energy_delta, perf_index, body_flag_region, recovery_z_in, recovery_z_after,
       recovery_z_2n, hrv_z_after, sleep_h_after, bedtime_after, stress_high_min, steps, post_hr_elevation
from a_day_pairs where day between :monday and :sunday order by day;

-- pattern-level effect on the night after (strength days, this cycle)
select k.pattern, count(*) filter (where (p.hard_sets_by_pattern->>k.pattern)::int > 0) as days_with,
       round(avg(p.recovery_z_after) filter (where (p.hard_sets_by_pattern->>k.pattern)::int > 0), 2) as rec_with,
       round(avg(p.recovery_z_after) filter (where coalesce((p.hard_sets_by_pattern->>k.pattern)::int, 0) = 0), 2) as rec_without
from a_day_pairs p cross join (select distinct pattern from exercise_patterns) k
where p.strength_min > 0 and p.day >= date '<cycle start>' group by 1 order by 1;

-- recovery lag after hard days
with hard as (select day from a_day_pairs where day >= :since and (run_z4_5_min >= 5 or load >= (select percentile_cont(0.75) within group (order by load) from a_day_pairs where trained and day >= :since)))
select h.day, min(r.day - h.day) as nights_to_recover
from hard h join a_recovery_baseline r on r.day > h.day and r.day <= h.day + 4 and r.recovery_z > -0.5
group by 1 order by 1;
```

## 7. Reading correlations honestly
- **Strength** (|Spearman rho|): < 0.1 none, 0.1-0.3 weak, 0.3-0.5 moderate, ≥ 0.5 strong.
- **Noise check:** |rho| ≥ 2/√n ("likely real", about the 95% level). Below it: "could be noise".
- **Many tests:** each run checks 200-400 pairs, so 10-20 will pass by chance. A pair becomes a
  finding only when it passes in two windows (42 and 84 days) or in two reviews in a row, **and** it has a
  plausible mechanism. One week's pass is a "candidate" and is mentioned only if it matters for next week.
- **Sample size:** call anything with < 20 training days an "early read". Pattern- and exercise-level
  links need roughly 8-12 weeks (each pattern shows up 1-2 times a week).
- **Confounders to name when relevant:** Oura's sleep score includes timing, so bedtime vs. sleep score
  is partly built in; steps include runs; weekday effects (training days share weekdays with work days);
  illness and travel (Oura tags, temperature); the week's phase (test, accumulation, intensification, taper).
- **Language:** "goes with" or "tends to follow", never "causes", unless a change in the plan was
  followed by the predicted change in the data (that is the closest we get to an experiment).
- **Calibration:** when the grade and the data disagree repeatedly (e.g., RPE 8+ but recovery fine the
  night after, or "energy 4" on mornings with recovery_z < -1), record a `calibration` insight. It
  changes how much weight the review gives that signal.

## 8. Insights ledger (`public.insights`)
- One row per finding. `id` = `direction:feature:outcome` for correlations, or a short slug for patterns.
- Each review: upsert every pair that passed the noise check in either window. Increase `times_seen`,
  set `last_seen`, append `{week, rho, n}` to `rho_history`, update `spearman_rho`, `n`, `window_days`.
- Status: `candidate` (passed once) → `confirmed` (passed in both windows or 2+ reviews, with a
  mechanism) → `acted_on` (the plan changed because of it; write the change in `action`) →
  `weakening` (failed the last 2 reviews) → `retired` (failed 4 reviews or the reason is gone).
- The review reports **what changed in the ledger** (new, confirmed, weakening), not the whole table.

## 10. When Oura data justifies a change (ties to `athlete_profile/00_coaching_rules.md`)
Single nights never change the plan. Evidence needs a trend plus a training signal:
| Evidence | Action (small = coach decides; big = proposed, `changes_requested`) |
|---|---|
| Trend flag (any metric 4+ bad days in 7) **and** perf_index < 0.97 or session RPE ≥ 1 above prescribed on 2+ sessions | Hold loads next week (small) |
| Weekly recovery_z ≤ -0.5 **and** ACWR > 1.3 | Cut accessory volume 20-30%, keep main lifts (small) |
| ACWR > 1.5 | No volume increase next week (small) |
| Monotony > 2.0 for 2 weeks | Make easy days easier (keep hard days hard) (small) |
| A confirmed pattern link (e.g., heavy hinge → recovery_z_after ≤ -0.5, two windows) | Move that session to before a rest or easy day, or cut its hard sets (big if it re-orders slots) |
| Recovery lag 2+ nights after the same slot for 3 weeks running | Lighten that slot or add an easy day after it (big if structural) |
| Life-driven dip (stress/bedtime explain the drop; training load normal) | Keep the plan. Say so, and give one life-side lever (bedtime) |
| Weekly recovery_z ≥ +0.3 **and** perf_index ≥ 1.0 **and** RPE at or below prescribed | Consider a small volume or intensity bump (small) |
| Temperature trend flag + illness tag | Ask the athlete; the athlete decides (rules: illness exception) |
| Garmin: metres per beat falling 3 weeks at the same pace, or decoupling rising | Running slows first: easier runs, more Zone 2 (small) |
Every change states the evidence in one line: the metric trend, the training signal, and the ledger finding.

## 10b. Bodyweight
Read weight as a slow trend, never a single reading: use `a_bodyweight.trend_7d` and `trend_28d`. Post-workout readings run 1-3 lb under a morning-fasted one (sweat), so compare like with like and prefer morning-fasted. Ordinary day-to-day noise is about ±2 lb.
Questions to answer once there are 4+ weeks of readings (state n and say "not enough data yet" until then):
- **Strength:** e1RM and relative strength (e1RM / trend_7d) per main lift. A rising e1RM with flat weight is the goal; strength stalling while weight falls points to under-eating.
- **Runs:** pace and HR at the same effort (metres per beat, decoupling) against the 28-day weight trend.
- **Recovery:** trend_7d drops of more than about 1.5 lb in a week against HRV, resting HR and sleep (dehydration, under-fuelling, illness).
Body composition is not a goal (`04_body_structure.md`): mention weight only when it explains a training or recovery signal, or once a month as a one-line trend.

## 10c. Fasted, snack or meal
The card's food field is Fasted / Snack / Meal. Snack = something small (a banana, rice cakes); meal = a full plate.
`card_feedback.fed` stays fed/fasted and `fed_size` holds snack or meal. Fed rows with no size stay "size unknown":
never guess from the clock; ask the athlete. `last_meal_time` is when they last ate anything, so a snack resets
`hours_since_meal`. The food field describes the start of the card's main session, not a run later that day.
- `a_fuel_sessions`: one row per graded session (food, card RPE, set RPE, energy before/after, perf_index, sleep, recovery z, start time).
- `a_fuel_compare(days, end)`: averages per group; `enough` = 8+ sessions in that group.

**Reading it honestly.** The athlete chooses the food, so the groups differ before the food does anything: if heavy days
tend to be fed and recovery days fasted, that alone makes fed sessions look harder.
- Compare like with like: the same weekday slot or the same lift, similar sleep and start time. Leave recovery days out.
- Lead with performance (reps and load at a given RPE, run pace at a given effort) and energy change. Card RPE alone proves nothing here.
- Leave early `perf_index` values out: until a lift has a few weeks of history they mostly show the ramp back up.
- Call it early until the same direction shows in two windows (42 and 84 days) or two reviews in a row; then add an `insights` row.
- If it stays unclear after about 8 sessions per group, propose a simple test: same weekday slot, alternate snack and fasted for 6-8 weeks (the athlete's OK first).

## 11. Review section: "Body and recovery" (inside `review_md`)
Order and limits (about 250 words of the review):
1. **Headline** (1-2 sentences): how the body handled the week, in plain words.
2. **Scoreboard**. Put the line `[[scoreboard]]` on its own
   where it belongs (right after the headline). The AgentCoach replaces it with the scoreboard from
   `a_scoreboard(<Saturday>)`: for each metric a verdict ("Worse than normal"), the % vs the 90-day
   mean, a plain-English sentence ("You slept 7.0 hours a night, 12.5% less than your 90-day average of
   8.0 hours…") and a range bar (mean line, shaded normal range, dot for the past 7 days; the number always grows left
   to right, so for lower-is-better metrics like resting HR, stress and bedtime spread, better is on the left). **Never type
   the scoreboard numbers yourself.** Optional context goes in `weekly_plans.scoreboard_notes`, one short
   sentence per metric key (readiness, hrv, rhr, sleep_h, load, stress_h, bedtime_sd), e.g.
   `{"load": "Mostly from one long run."}`. Everything else in the review stays Markdown
   headings, bullets, numbered lists, bold and italics only (no tables).
2b. **Same weeks last year** (1 bullet, from `a_seasonal_compare`): whether this week's recovery is
   what the season usually brings or beyond it, e.g. "HRV is 2 ms under your 90-day average, but the same
   weeks last year fell 5 ms: seasonal, and you're doing better than last winter." HRV and resting HR
   usually follow the seasons (in many people HRV is lowest in winter); check the athlete's own years first.
3. **Insights** (3-5 bullets max): each one = what we saw → what it likely means → what we do. Mix of
   training → recovery, recovery → training, life → recovery. Mark early reads.
4. **Your grades** (1-2 bullets): how the grades tracked the data; any calibration note.
5. **What we're learning about you** 2-4 plain-English bullets: the pattern in everyday words, how sure (solid / likely / early), and "Use it:" with what the athlete does about it. No rho, n or ledger terms in the email (they stay in `insights`). Skip when nothing useful changed. Call Oura's daytime stress "cumulative stress" (Oura's label).
6. **Evidence for next week's changes:** one line per change (or "no change: data supports the plan").
Rules: no daily number lists, no repeating Oura scores the athlete already sees. Numbers appear only as
evidence (SD, n, rho, %). Before training data exists: baselines, life → recovery, run-based reads only.

## 13. Review section: "Injury and rehab" (inside `review_md`, only while an injury is active)
The athlete's morning check-ins on the injury tracker give the weekly review more
context. About 120 words per active injury, before "Body and recovery":
1. **Where it stands:** the trend in words (for example "worst pain 5 → 2 over a week; overhead
   reach back to 3/4"), the phase, which return gates are met.
2. **What helped, what didn't:** from `a_rehab_progress`, drills moving up (higher step, or more volume at the same step), holding or stepping back, summarized by body area; drills logged "hurt"; triggers named.
3. **Life link:** sleep position, sleep score, bedtime or stress vs. next-morning pain from
   `a_injury_mornings`, only when it shows in the mornings (under 10 mornings = early read).
4. **Recommendations:** the next step for drills that felt easy two sessions running; supporting drills from the library for areas that are stuck or that the notes call tight.
5. **What it changes next week:** the Mindful callouts and swaps by day, and when the restricted
   movements are expected back.
Rules: movement is medicine (adapt, never remove training); warning signs override everything (tell the athlete
to get seen); a check-in gap is not a good or bad sign, just say it is missing.

