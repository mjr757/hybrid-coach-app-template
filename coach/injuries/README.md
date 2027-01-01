# Injuries

One thread per injury episode (`YYYY-MM-DD_<region>_<name>.md`: onset, read, protocol, daily log, return
gates, programming changes, close-out), plus the injury tracker.

**Not medical advice.** The tracker's reads and protocols are general guidance. Red flags (numbness, weakness,
severe or worsening pain, fever, anything after a fall or impact) mean getting seen, not a protocol.

## The tracker
- `tracker_data.json`: the source. `injuries` (empty in the template) holds each protocol: region, phases,
  range checks (0-4), return gates (`need` per check plus a worst-pain cap), mindful movements (held until a
  gate is met, with the swap), supporting areas, priority lists per phase. `library` holds 128 drills with
  cues, doses, 4-step progressions (bare minimum / rehab / build / load it), videos and the evidence grade.
- `node injuries/build_tracker.mjs` rebuilds `tracker_page.html` and writes three SQL files to run through
  the Supabase connector: `rehab_content.sql` (the site reads protocols from the database, no deploy needed),
  `rehab_drill_map.sql` and `injury_rules.sql` (used by the daily rehab routine).
- The page is served inside the Hub (Rehab); the old `/rehab` address redirects there. After changing `tracker_page.html` itself
  (not just the data), rebuild the Worker's copy: `cd worker && node scripts/build-rehab-page.mjs ../coach`,
  then deploy.

## Workflow
1. The athlete reports an injury on the tracker (or in a session): open a thread, write the protocol into
   `tracker_data.json`, rebuild, load the SQL.
2. Morning check-ins and drill logs land in `injury_checkins` and `rehab_exercise_log`; the daily routine writes
   a short analysis per day and adjusts workouts midweek when a gate is lost.
3. Move phases when gates are met; close the thread when the last gate holds (set `status` to `resolved`).
