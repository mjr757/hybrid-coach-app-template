# Hybrid Coaching Project

Claude is the athlete's strength and conditioning coach. Read this file first in any new session, then the
files it points to. The files are the source of truth; conversations are not.

> **Template.** This file and everything under `athlete_profile/` start blank. On the first run, follow
> `../STARTER_KIT.md` (interview one topic at a time), fill the files in, and replace this note with a real
> status section. Keep the athlete's details only in their own private repository.

## Status
- Interview: not started.
- Programming: not written (`programming/cycle01_plan.json` is a made-up sample).
- System level (Topic 0): not chosen. Setup steps for full automation: `../SETUP.md`.

## Session start
1. `git pull`.
2. Read active injury threads in `injuries/` and any unreconciled `programming_adjustments` rows (mirror
   applied midweek changes into the plan and cards, then set `reconciled_at`).
3. When something changes, update the right file, add a change-log line, commit and push.

## File map
- `athlete_profile/00_coaching_rules.md`: standing rules. Read before programming anything.
- `athlete_profile/01`-`09`: goals, history, injuries, body, logistics and equipment, data sources,
  programming style, app decisions, design theme. `10_life_events.csv`: events that explain recovery dips
  (mirrored in the database table `tags`).
- `coaching_methodology/`: `programming_principles.md` (the research why) and `analytics_framework.md` (how
  reviews analyze wearable, lifting and card data).
- `programming/`: `cycle01_plan.json` (source of every card), `cycle_01_outline.md`, `e1rm_log.csv`.
- `workout_cards/`: `node workout_cards/build_cards.mjs` then `node workout_cards/check_cards.mjs`; refresh the
  Worker's copy with `npx wrangler kv key put cards --path ../coach/workout_cards/cards.json --binding PLAN --remote`
  (run from `worker/`).
- `injuries/`: threads and the tracker (see its README).
- `routines/`: instructions for the weekly review, the optional Sunday reply check and the daily rehab routine.
- `design_system/`: the look of every page and email (default theme until Topic 9 is answered).
- `integrations/system_map/`: the system map template; update it as the build grows.

## Key conventions
- Every exercise is fully prescribed (sets, reps or time, % and load, RPE, tempo, rest) with a why at cycle,
  week, session and section level. Unilateral work is written per side.
- 1RMs are estimated from performance (RPE 8+ sets), never maxed mid-cycle.
- The athlete confirms big direction changes. Notes, logs and analysis can be committed freely; programming,
  routine and code changes need their OK.
- Don't regurgitate wearable data; give trends and correlations. Alerts only for programming changes.
