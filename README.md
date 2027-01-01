# Hybrid Coach (template)

A blank template for running Claude as your own strength and conditioning coach: an interview that builds
your athlete profile, block-periodized programming written as workout cards, weekly reviews of your
wearable and lifting data, injury tracking, and (optionally) a Cloudflare Worker that pulls Oura, Garmin and
Hevy data into Supabase, emails a weekly plan for approval, pushes workouts to Hevy and serves a personal data
dashboard (the "Hub").

It contains no one's personal data. Every profile file is a blank stub, the training plan is a made-up
4-week sample dated 2030, and the database starts empty.

## What's here

| Path | What it is |
|---|---|
| `STARTER_KIT.md` | The method: Claude's role, the interview (Topics 0-9), coaching rules, program design, metrics, interfaces, rollout. Start here. |
| `SETUP.md` | Step-by-step setup for the automated parts (accounts, database, Worker, secrets, routines). |
| `coach/` | The coaching project Claude works in: `CLAUDE.md`, blank `athlete_profile/`, `programming/`, `workout_cards/`, `injuries/`, `routines/`, `coaching_methodology/`, `design_system/`, `integrations/system_map/`. |
| `worker/` | The Cloudflare Worker ("AgentCoach") and the Supabase schema. Optional. |
| `CHANGELOG.md` | What changed in each version and how to upgrade a setup that's already running. |
| `coach.config.example.json` | Your identifiers (domain, time zone, units, project URL). Copied to `coach.config.json`, which git ignores. |
| `configure.mjs` | Fills your config into `worker/wrangler.jsonc` and `worker/build/schema.sql` + `seed.sql`. |

## Three ways to use it

1. **Coaching only (free, no code).** Open Claude in the `coach/` folder, give it `STARTER_KIT.md`, and say
   "Read this starter kit and set up my coaching project. Then interview me one topic at a time." You get a
   profile, a cycle plan and workout cards. Log in whatever app you like and paste results into sessions.
2. **Coaching + database.** Add a Supabase project and the Supabase connector in Claude so reviews read your
   data directly (SETUP steps 1-2).
3. **Full automation.** Everything in `SETUP.md`: data pulls, the Sunday plan email with Approve, Hevy pushes,
   weekly backups, the injury tracker and the Hub.

## Make it yours

- **Name.** The dashboard is called "Hub" by default. Set `app_name` in `coach.config.json` to anything (or
  skip the Hub entirely: nothing else depends on it).
- **Look.** `coach/design_system/` ships a plain starter theme (light and dark, one font, one accent). Interview
  Topic 9 replaces it with your own colors and type.
- **Units and time zone.** `timezone`, `temperature_unit` (F or C) and `bedtime_reference` (the bedtime you
  measure against) in `coach.config.json`.
- **Eras.** Big life changes (a move, a new job, a new schedule) can reset your recovery baseline. Add a tag with
  category `era` in the `tags` table and the dashboard compares recent data with the latest era.

## Privacy

Keep your copy of this repository **private**: once you fill it in, it holds health data. Secrets never go in
files or chat; set each one with `npx wrangler secret put <NAME>`. The Worker sits behind Cloudflare Access
(your Google account only).

## Disclaimers

- **Not medical advice.** This is for healthy adults and does not diagnose, treat or replace a doctor or
  physical therapist. See the note at the top of `STARTER_KIT.md`.
- **No connection to the companies it works with.** This is an independent project. It is not affiliated with,
  sponsored by or endorsed by Anthropic (Claude), Oura, Garmin, Hevy, Supabase, Cloudflare, Google, GitHub or any
  other company named here. Their names are trademarks of their owners and are used only to say what this connects to.
- **Your accounts, your terms.** You sign up for each service yourself and are responsible for its terms and costs.
- **No warranty.** It is provided as is, under the MIT license.

## License

MIT, see `LICENSE`. Parts made by others keep their own licenses, listed in `THIRD_PARTY_NOTICES.md`.
