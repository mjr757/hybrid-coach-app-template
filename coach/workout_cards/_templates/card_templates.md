# Workout Card Templates

Card, week and cycle layouts. Real cards are saved one file per date as `workout_cards/YYYY/YYYY-MM-DD.md` and also feed the workout card page. Placeholders in {braces}.

## 1. Daily workout card

**{Weekday}, {Month D, YYYY}**
Cycle {n} · Week {w} of {weeks} ({week start} – {week end}) · {Phase} phase
Location: {each location the athlete uses} · Swap version ready: {yes/no, only with several locations} · Estimated time: {min}

**{Session name}**
Purpose: {one line}
Why this session: {how it builds on last week, what trends/feedback changed it}

Every section carries a one-line "Why" (why this exercise, rep range and load). Every exercise row states sets x reps (or time/distance), % of 1RM with the estimated load, RPE, tempo if relevant, rest, and cues; finishers and conditioning too (format, movements, reps, loads, pace or RPE, cap). Cards are generated from `programming/cycleNN_plan.json` by `workout_cards/build_cards.mjs`.

### Warm-up ({min})
- {mobility or prehab specific to the day}
- {3-4 priming exercises x rounds}

### Main lift
- {Lift} · {%} of 1RM (est. 1RM {lb}) · {sets} x {reps} @ {lb} · rest {m:ss} · tempo {x-x-x} · RPE {n}

### Secondary lift
- {Lift} · {%} of 1RM · {sets} x {reps} @ {lb}

### Accessory (fixed sets and reps, RPE-guided)
- {Movement} {sets} x {reps}/{reps} each side (unilateral movements are labeled and done on both sides)

### Finisher / metcon
- {format, movements, time cap; running distance or loop if running}

### Post-workout mobility (optional, 10-15 min)
- {routine specific to the day}

### Your feedback
- Session RPE (1-10): __
- Energy before / after (1-5): __ / __
- Body flags: No body flags today | {region} {0-10}
- Food before: {fasted | snack | meal} · last ate {today | yesterday} {h:mm} (snack = something small, like a banana; hours since eating = start time minus the time they last ate, plus 24 when it was yesterday)
- Location: {each location the athlete uses}
- Start time: {h:mm}
- Notes (optional): __

Auto-filled from the lifting app when available: start time, duration, location, session RPE (average of set RPE).

## 2. Week view

**{Week start} – {Week end}** · Cycle {n} · Week {w} of {weeks} · {Phase}
Weekly intent: {what this week builds, what is heavy/light, where runs sit}

| Day | Date | Session | Location | Minutes |
|---|---|---|---|---|

## 3. Cycle summary

**Cycle {n}: {start} – {end}**

| Phase | Weeks | Dates | Week-by-week intent (one line each, e.g., "Same as {date} + 5%") |
|---|---|---|---|
