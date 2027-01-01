# AgentCoach (Cloudflare Worker)

The automation half of the template. Setup steps are in `../SETUP.md`; this file is a map of the code.

| File | What it does |
|---|---|
| `src/index.ts` | Routes: `/`, `/privacy`, `/terms`, `/oauth/oura/*`, `/webhooks/hevy`, `/plan` (signed Approve page), `/rehab` (redirects to the Hub's Rehab), `/app` (the Hub), `/jobs/poke`, `/icons/*`, inbound email |
| `src/agent.ts` | The Durable Object "main": a 30-minute tick in your `TIMEZONE` that runs pulls, emails, pushes, backups and queued `agent_jobs` |
| `src/oura.ts`, `src/garmin.ts`, `src/hevy.ts` | Data pulls (Oura OAuth, Garmin Personal API with retries, Hevy webhook + catch-up) and FIT file unpacking |
| `src/routine.ts` | Turns a workout card into Hevy routines (build-ups, top sets, back-offs, supersets, notes) |
| `src/weekly.ts`, `src/scoreboard.ts` | Sunday plan email, Approve / Request changes, reply handling, the recovery scoreboard |
| `src/security.ts` | Cloudflare Access sign-out, sign-in log watch and alerts |
| `src/dash.ts`, `src/app_page.html` | The Hub: Access token check on every request, named queries only, the single-page app |
| `src/rehab.ts`, `src/rehab_page.html` | Injury tracker, served inside the Hub (built from `../coach/injuries/tracker_page.html` by `scripts/build-rehab-page.mjs`) |
| `supabase/schema.sql`, `supabase/seed.sql` | The whole database with placeholders; `node ../configure.mjs` renders them into `build/` |
| `supabase/migrations/` | Numbered update files for a database that's already running (see its README and `../CHANGELOG.md`) |

Scripts (run from this folder): `new-dash-key.mjs` (the Hub's database key), `build-icons.mjs` (home-screen
icons from a logo), `build-rehab-page.mjs`, `week-sessions-sql.mjs` (a week of cards as SQL for
`weekly_plans`), `preview-routines.mjs` (see what Hevy would get), `test-weekly.mjs`, `new-secret.ps1`
(Windows: store a random secret without printing it).

```bash
npm install
```
```bash
npx tsc --noEmit
```
```bash
npx wrangler deploy
```

`wrangler.jsonc` is generated from `wrangler.template.jsonc` by `node ../configure.mjs`; edit the template,
not the output. Secrets are never in either file.
