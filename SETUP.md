# Setup

Everything here is optional beyond step 0. Do the steps in order; each one says what it unlocks. Plan on
an afternoon for the whole thing, spread over a few days (some steps wait on emails or a domain).

Ground rules:
- **Secrets never go in files, commits or chat.** Each one is set at a hidden prompt with
  `npx wrangler secret put <NAME>` from the `worker/` folder. `coach.config.json` holds identifiers only.
- **Keep your repository private.** It will hold your health data once you fill it in.
- Claude can do most of the typing. Where a step says "you", it needs your account, browser or password.

## 0. Your copy and the interview (free)

1. Create your own **private** GitHub repository and copy this template into it (GitHub's "Use this
   template", or download and push). Start with fresh history.
2. Open Claude where it can work on files (for example Claude Code in the desktop app) in the `coach/`
   folder. Say: "Read ../STARTER_KIT.md and coach/CLAUDE.md, set up my coaching project, then interview me
   one topic at a time."
3. Topic 0 decides how much of the system you want. If it's "coaching only", stop here: you'll get a profile,
   a training cycle in `programming/cycle01_plan.json` and workout cards.

Build the cards any time the plan changes:
```bash
node coach/workout_cards/build_cards.mjs
```
```bash
node coach/workout_cards/check_cards.mjs
```

## 1. Config file

```bash
cp coach.config.example.json coach.config.json
```
Fill in what you know now and the rest as you go: `app_name` (the dashboard's name, default "Hub"),
`worker_name`, `domain` (e.g. `coach.yourdomain.com`), `coach_email` (e.g. `coach@yourdomain.com`), `timezone`
(an IANA name such as `America/Denver`), `temperature_unit` (`F` or `C`), `bedtime_reference` (the bedtime you
want sleep timing measured against, 18:00-23:59). Then:
```bash
node configure.mjs
```
It writes `worker/wrangler.jsonc` and `worker/build/schema.sql` + `seed.sql` (all git-ignored). Run it again
after every config change.

## 2. Supabase: the database (free plan)

1. Sign up at supabase.com, create a project (pick the region nearest you), save the database password in a
   password manager.
2. Project Settings: note the project URL (put it in `supabase_url`) and the **publishable** key
   (`supabase_publishable_key`). Under API Keys create a **secret** key (`sb_secret_...`); keep it in your
   password manager for step 9.
3. In Database > Extensions, make sure **pg_cron** is enabled.
4. Run `node configure.mjs`, then open the SQL editor and run `worker/build/schema.sql` once on the empty
   project, then `worker/build/seed.sql`. (Or ask Claude to run them through the Supabase connector.)
5. In Claude, add the **Supabase connector** and sign in. This is how Claude reads your data in sessions and
   how the weekly review routine writes your plan.
6. Change the starter settings to your numbers, e.g.
   `update analytics_settings set value = 172 where key = 'bodyweight_lb';` (also `max_hr` and `resting_hr`).
7. After your first wearable backfill (step 6), set where each metric's history starts:
   `update metric_catalog set data_start = (select min(day) from oura_documents) where source = 'oura';`
   (Claude can do this and the Garmin/Hevy equivalents.)

Security model: row-level security is on everywhere with no policies, so the public API keys see nothing.
The Worker uses the secret key; the Hub uses a separate read-only role (`coach_dash`). Any table you add later
needs RLS left on and `grant select on <table> to service_role` so the weekly backup includes it.

Note: the free plan pauses a project after about a week with no activity (daily wearable pulls keep it awake)
and keeps **no backups** of its own; the Worker's weekly R2 backup (step 9) is your copy.

## 3. Cloudflare account and Wrangler (free)

1. Sign up at dash.cloudflare.com. Copy your **Account ID** into `cloudflare_account_id`.
2. Install Node.js LTS, then in `worker/`:
   ```bash
   npm install
   ```
   ```bash
   npx wrangler login
   ```
3. Create the KV namespace that holds your cards and paste its id into `kv_namespace_id`:
   ```bash
   npx wrangler kv namespace create PLAN
   ```
4. Create the private backup bucket (R2; you may need to enable R2 on the account first, the free tier
   covers this) and put its name in `r2_bucket`:
   ```bash
   npx wrangler r2 bucket create hybrid-coach-backups
   ```

## 4. Domain and email (about $10-12 a year)

Needed for the Worker's address, the Sunday email and replying "approve" by email.
1. Cloudflare > Domain Registration: buy a domain (or move one you own onto Cloudflare).
2. Email > **Email Routing**: enable it, add your personal inbox as a **destination address** and click the
   verification link. The Worker can only email verified addresses.
3. After the first deploy (step 10), add a routing rule: `coach@yourdomain.com` > Send to a Worker > your
   Worker. Replies to the plan email then reach the Worker.

## 5. Cloudflare Access: lock the site to your Google account (free)

The Worker serves your health data, so put the whole hostname behind Access before connecting anything.
1. Zero Trust > Settings > Authentication: add **Google** as a login method (it walks you through a Google
   Cloud OAuth client).
2. Access > Applications > Add a self-hosted app for your `domain`, all paths. Policy: Allow, your Gmail only,
   require the Google login method. Session length 1 week.
3. Add a second self-hosted app on the same domain for the paths that must stay public, with a **Bypass**
   policy for everyone: `/webhooks/hevy` (Hevy's servers; checked by a token), `/privacy` and `/terms` (Oura's
   app listing), `/icons` (home-screen icons).
4. Create an account API token for the Worker's Sunday sign-out and sign-in alerts, with **Access: Apps and
   Policies Edit**, **Access: Organizations, Identity Providers, and Groups Edit**, **Access: Audit Logs
   Read**. Keep it for step 9 (`CF_ACCESS_API_TOKEN`). Note its expiry date.

## 6. Oura (needs an active Oura membership)

1. At developer.ouraring.com create an application: website `https://<domain>/`, privacy
   `https://<domain>/privacy`, terms `https://<domain>/terms`, redirect URI
   `https://<domain>/oauth/oura/callback`, all scopes required.
2. Put the **Client ID** in `oura_client_id`. The **Client Secret** is set in step 9 (`OURA_CLIENT_SECRET`).
3. After the deploy, open `https://<domain>/oauth/oura/start` once and approve. The Worker backfills up to 3
   years of daily data and 12 months of heart rate in small steps (watch `sync_log`).

## 7. Garmin (runs and conditioning)

1. At connect.garmin.com (web): Account settings > **Personal API Key** > create one with the longest expiry.
2. It's shown once: it goes straight into step 9 as `GARMIN_API_KEY`. Write down the expiry date.

## 8. Hevy (lifting log; Hevy Pro needed for the API)

1. hevy.com > Settings > Developer: generate an API key (`HEVY_API_KEY`, step 9).
2. Make a random webhook token (`HEVY_WEBHOOK_TOKEN`, step 9). On Windows, `worker/scripts/new-secret.ps1`
   stores a random value without printing it; elsewhere `openssl rand -hex 32` piped into `wrangler secret put`.
3. After the deploy, in Hevy's developer settings set the webhook URL to `https://<domain>/webhooks/hevy` with
   the token as the Authorization header.
4. Exercise names in your plan map to Hevy exercises through the `exercise_map` table, which starts empty.
   Ask Claude to build it from your plan (`hevy_templates_sync` mirrors Hevy's library; `hevy_create_customs`
   creates the ones Hevy lacks). Unmapped names appear as "Not in Hevy yet" in the routine notes.

## 9. Secrets

From `worker/`, one at a time (each prompts with hidden input):

| Name | What it is |
|---|---|
| `SUPABASE_SECRET_KEY` | Supabase secret key (`sb_secret_...`), step 2 |
| `ALERT_TO` | Your verified inbox (step 4): plan emails and alerts go here |
| `APPROVE_LINK_SECRET` | Any long random string: signs the Approve, plan and rehab links |
| `OURA_CLIENT_SECRET` | Step 6 |
| `GARMIN_API_KEY` | Step 7 |
| `HEVY_API_KEY`, `HEVY_WEBHOOK_TOKEN` | Step 8 |
| `CF_ACCESS_API_TOKEN` | Step 5 |
| `ACCESS_ALLOWED_EMAIL` | Optional: the Google account allowed in, if not the same as `ALERT_TO` |
| `SUPABASE_DASH_JWT` | The Hub's key, made by `node scripts/new-dash-key.mjs` (step 11) |
| `ADMIN_TOKEN` | Optional. Leave unset: the admin routes stay off |

```bash
npx wrangler secret put SUPABASE_SECRET_KEY
```

## 10. Deploy

```bash
node configure.mjs
```
From `worker/`:
```bash
npx tsc --noEmit
```
```bash
npx wrangler deploy
```
Then load your cards into KV (rerun after every card rebuild):
```bash
npx wrangler kv key put cards --path ../coach/workout_cards/cards.json --binding PLAN --remote
```
Finish step 4.3 (email routing to the Worker), step 6.3 (Oura approve) and step 8.3 (Hevy webhook).

What then runs on its own, in your time zone: Oura pulls each morning until sleep lands plus refreshes during
the day; Garmin pulls with retries; Hevy by webhook plus a daily catch-up; Sunday 9:00am plan email (Approve /
Request changes); Sunday 3:00pm push to Hevy if not yet pushed; Sunday 12:01am sign-out of every Access
session; sign-in log check every 30 minutes with an alert email; Sunday 1:00am backup to R2 (newest 4 weeks
kept). Everything logs to the `sync_log` table. To run a job now, insert it into `agent_jobs` (for example
`insert into agent_jobs (job, payload) values ('oura_sync', '{}')`) and open `https://<domain>/jobs/poke`, or
wait for the 30-minute tick.

## 11. The Hub (optional dashboard)

1. Supabase > Project Settings > JWT Keys > copy the **Legacy JWT Secret**.
2. From `worker/`, run `node scripts/new-dash-key.mjs`. It reads the secret from the clipboard (or a masked
   paste), signs a 1-year key for the read-only role, tests it, and stores it as `SUPABASE_DASH_JWT`.
   Note the renewal date.
3. Deploy and open `https://<domain>/app`. On a phone: Share > Add to Home Screen.
4. Rename it with `app_name` in `coach.config.json`, rerun `node configure.mjs`, deploy. Replace the icon with
   `node scripts/build-icons.mjs <your-logo.png>` (square, 512 px or more).

The Hub reads only the metric cache, catalog and tags, and writes only through checked functions. Claude can
add charts for you as rows (`select dash_save_widget(...)`), no deploy needed.

## 12. Claude routines (the coaching brain)

Create these at claude.ai/code > Routines, with this repository and the Supabase connector attached. Paste the
prompt from each file; adjust the times to your week.

| Routine | When | Instructions |
|---|---|---|
| Saturday review | Saturday evening | `coach/routines/saturday_review.md`: reviews the week and writes next week's plan into `weekly_plans` (the Sunday email sends it) |
| Sunday reply check | Hourly, Sunday 10am-3pm | `coach/routines/sunday_reply_check.md`: acts on your reply to the plan email |
| Daily rehab + midweek check | Daily, early morning | `coach/routines/daily_rehab_analysis.md`: analyzes rehab while an injury is active and makes small midweek swaps |

## 13. Upkeep

### Upgrading to a newer template version
Your copy doesn't change when the template does. To pick up a newer version: read `CHANGELOG.md` from your
version on, copy over the Worker and doc changes you want (keep your own edits to the coaching files), rerun
`node configure.mjs`, apply any new database update files (`worker/supabase/migrations/README.md`), then
deploy. Or give Claude the changelog and ask it to do the upgrade with you.

### Routine upkeep

- Garmin key, the Access API token and the Hub key each expire (about a year). Ask Claude to keep reminders.
- Check `sync_log` after any change for failures (`request_error`, `app_denied`, `garmin_%`).
- After changing `coach/injuries/tracker_data.json`: `node coach/injuries/build_tracker.mjs`, then run
  `coach/injuries/rehab_content.sql`, `injury_rules.sql` and `rehab_drill_map.sql` in Supabase (no deploy). After changing
  `coach/injuries/tracker_page.html`: from `worker/`, `node scripts/build-rehab-page.mjs`, then deploy.
