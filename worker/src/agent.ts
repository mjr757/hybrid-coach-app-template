import { Agent } from "agents";
import { Db } from "./db";
import {
  OURA_AUTHORIZE_URL, OURA_DOC_TYPES, OURA_SCOPES, OuraError, type OuraTokens,
  exchangeToken, fetchCollection, fetchSingle, toDocRow, toHeartrateRows,
} from "./oura";
import { parseFitRecords, unzipFirst } from "./fit";
import { type GarminToken, GarminError, downloadActivityZip, garminToken, searchActivities, toActivityRow } from "./garmin";
import {
  type HevyWorkout, createCustomTemplate, createFolder, createRoutine, findWorkoutId, getWorkout, listTemplates,
  listWorkouts, toSetRows, toWorkoutRow, updateRoutine, workoutEvents,
} from "./hevy";
import { type Card, type MapEntry, buildRoutines } from "./routine";
import { page } from "./pages";
import { sendMail } from "./mail";
import type { ScoreRow } from "./scoreboard";
import { type WeekRow, ackEmail, changeEmail, coachEmail, dayName, linkSig, parseReply, weekLabel, weeklyEmail } from "./weekly";
import { addDays, errorText, localNow, randomToken, safeEqual } from "./util";
import { type AccessLogEntry, type BackupState, backupOneTable, backupTableList, finishBackup, revokeAccessSessions, suspiciousSignIns } from "./security";

/** How far back the first Oura import goes. */
const DOC_BACKFILL_DAYS = 3 * 365; // daily documents
const HR_BACKFILL_DAYS = 365; // heart-rate samples (larger)
const DOC_WINDOW_DAYS = 90;
const HR_WINDOW_DAYS = 2; // keeps each step small (Workers Free CPU limit)
const GARMIN_BACKFILL_DAYS = 3 * 365;
const GARMIN_WINDOW_DAYS = 90;
const GARMIN_RETRY_MIN = [15, 60, 180];

type BackfillStep = {
  phase: "docs" | "hr";
  typeIdx: number;
  cursor: string; // YYYY-MM-DD, window start
  until: string; // YYYY-MM-DD, stop date (exclusive)
  rows: number; // rows written so far for this type/phase
  attempt: number;
};

/**
 * The AgentCoach: one Durable Object instance ("main") that owns schedules,
 * OAuth tokens and sync state. Reached only through the Worker's own routes.
 */
export class AgentCoach extends Agent<Env> {
  private get db() {
    return new Db(this.env.SUPABASE_URL, this.env.SUPABASE_SECRET_KEY);
  }

  async onStart() {
    this.sql`CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)`;
    // One clock for everything: every 30 minutes (UTC). tick() decides what's due in local time.
    await this.schedule("*/30 * * * *", "tick", {});
    // First wake after Garmin support ships: import Garmin history.
    if (!this.kvGet("garmin_backfill")) await this.startGarminBackfill();
    // Pick up any activity files not yet unpacked.
    await this.schedule(5, "fitNext", {});
    // First wake after Hevy support ships: import Hevy history.
    if (!this.kvGet("hevy_backfill_done")) await this.schedule(7, "hevySync", {});
  }

  // ---------- Hevy (API key; webhook on workout save + 5pm catch-up) ----------
  private async hevyWebhook(request: Request): Promise<Response> {
    const expected = this.env.HEVY_WEBHOOK_TOKEN;
    if (!expected) return new Response("Webhook not configured", { status: 503 });
    const raw = request.headers.get("Authorization") ?? "";
    const got = raw.replace(/^Bearer\s+/i, "").trim();
    const text = (await request.text()).slice(0, 65536);
    if (!got || !(await safeEqual(got, expected))) {
      // Record the rejection without the header value: only its shape, to diagnose setup mistakes.
      const shape = raw ? `header length ${raw.length}${/^Bearer\s/i.test(raw) ? ", Bearer prefix" : ""}` : "no Authorization header";
      await this.db.log("hevy_webhook", false, 0, `rejected (${shape}) | ${text.slice(0, 200)}`);
      return new Response("Unauthorized", { status: 401 });
    }
    let body: unknown = null;
    try {
      body = JSON.parse(text);
    } catch {
      /* not JSON: fall back to the events feed */
    }
    const id = findWorkoutId(body);
    // Answer fast (Hevy wants 200 within 5 seconds); do the work in a scheduled step.
    if (id) await this.schedule(1, "hevySyncOne", { id, note: text.slice(0, 300) });
    else await this.schedule(1, "hevySync", { note: text.slice(0, 300) });
    return new Response("ok");
  }

  private async saveWorkout(w: HevyWorkout): Promise<number> {
    await this.db.upsert("hevy_workouts", [toWorkoutRow(w)], "id");
    await this.db.delete("hevy_sets", `workout_id=eq.${encodeURIComponent(w.id)}`); // exercises may have changed
    const sets = toSetRows(w);
    return sets.length ? this.db.upsert("hevy_sets", sets, "workout_id,exercise_index,set_index") : 0;
  }

  async hevySyncOne(p: { id: string; note?: string }) {
    const started = new Date();
    try {
      const n = await this.saveWorkout(await getWorkout(this.env.HEVY_API_KEY, p.id));
      await this.db.log("hevy_webhook", true, n, `workout ${p.id} | ${p.note ?? ""}`, started);
      await this.queueMetricRefresh();
    } catch (e) {
      await this.db.log("hevy_webhook", false, 0, `workout ${p.id}: ${errorText(e)} | ${p.note ?? ""}`, started);
      await this.schedule(120, "hevySync", {}); // fall back to the events feed
    }
  }

  /** First run: import all workouts. After that: apply updates and deletes since the last run. */
  async hevySync(p: { note?: string; page?: number } = {}) {
    const started = new Date();
    const key = this.env.HEVY_API_KEY;
    let sets = 0;
    let workouts = 0;
    try {
      if (!this.kvGet("hevy_backfill_done")) {
        let page = p.page ?? 1;
        for (let i = 0; i < 5; i++, page++) {
          const res = await listWorkouts(key, page);
          for (const w of res.workouts) {
            sets += await this.saveWorkout(w);
            workouts++;
          }
          if (page >= res.page_count || !res.workouts.length) {
            this.kvSet("hevy_backfill_done", true);
            this.kvSet("hevy_since", started.toISOString());
            await this.db.log("hevy_backfill", true, sets, `${workouts} workouts (last page ${page})`, started);
            return;
          }
        }
        await this.db.log("hevy_backfill", true, sets, `${workouts} workouts, continuing at page ${page}`, started);
        await this.schedule(3, "hevySync", { page });
        return;
      }

      const since = this.kvGet<string>("hevy_since") ?? "1970-01-01T00:00:00Z";
      for (let page = 1; page <= 10; page++) {
        const res = await workoutEvents(key, since, page);
        for (const ev of res.events) {
          if (ev.type === "updated") {
            sets += await this.saveWorkout(ev.workout);
            workouts++;
          } else if (ev.type === "deleted") {
            await this.db.update("hevy_workouts", `id=eq.${encodeURIComponent(ev.id)}`, {
              deleted_at: ev.deleted_at ?? new Date().toISOString(),
            });
            await this.db.delete("hevy_sets", `workout_id=eq.${encodeURIComponent(ev.id)}`);
            workouts++;
          }
        }
        if (page >= res.page_count || !res.events.length) break;
      }
      // Overlap by 5 minutes so nothing saved during this run is missed.
      this.kvSet("hevy_since", new Date(started.getTime() - 5 * 60 * 1000).toISOString());
      await this.db.log("hevy_sync", true, sets, `${workouts} workout events${p.note ? ` | ${p.note}` : ""}`, started);
      if (sets || workouts) await this.queueMetricRefresh();
    } catch (e) {
      await this.db.log("hevy_sync", false, sets, errorText(e), started);
    }
  }

  // ---------- small key-value store in the agent's own SQLite ----------
  private kvGet<T>(k: string): T | undefined {
    const rows = this.sql<{ v: string }>`SELECT v FROM kv WHERE k = ${k}`;
    return rows.length ? (JSON.parse(rows[0]!.v) as T) : undefined;
  }
  private kvSet(k: string, v: unknown) {
    this.sql`INSERT INTO kv (k, v) VALUES (${k}, ${JSON.stringify(v)})
             ON CONFLICT(k) DO UPDATE SET v = excluded.v`;
  }
  private kvDel(k: string) {
    this.sql`DELETE FROM kv WHERE k = ${k}`;
  }

  // ---------- HTTP (forwarded by the Worker for /oauth/* and /admin/*) ----------
  async onRequest(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const p = url.pathname;
    try {
      if (p === "/oauth/oura/start" && request.method === "GET") return this.ouraStart();
      if (p === "/oauth/oura/callback" && request.method === "GET") return await this.ouraCallback(url);
      if (p === "/webhooks/hevy" && request.method === "POST") return await this.hevyWebhook(request);
      if (p === "/jobs/poke") {
        // Harmless to call: it only runs jobs already queued in Supabase (agent_jobs).
        await this.schedule(1, "runJobs", {});
        return new Response(null, { status: 204 });
      }
      if (p === "/plan") return await this.planPage(request, url);
      if (p.startsWith("/admin/")) return await this.admin(request, p);
    } catch (e) {
      // The details go to the logs, never to the page (it may be opened by anyone holding a link).
      const ref = randomToken(6);
      console.error("request failed", ref, p, e);
      await this.db.log("request_error", false, 0, `${ref} ${p}: ${errorText(e)}`);
      return page("Error", `<h1>Something went wrong</h1><p>Nothing was changed. Reference ${escapeHtml(ref)}.</p>`, 500);
    }
    return new Response("Not found", { status: 404 });
  }

  private ouraStart(): Response {
    // Connect-once lock: once an Oura account is linked, this link stops working.
    // Reconnecting requires POST /admin/oura/reset with the admin token.
    if (this.kvGet<OuraTokens>("oura_tokens")) {
      return page("Oura", `<h1>Already connected</h1><p>Oura is already linked. Nothing to do.</p>`, 409);
    }
    const state = randomToken(24);
    this.kvSet("oura_oauth_state", { state, exp: Date.now() + 10 * 60 * 1000 });
    const q = new URLSearchParams({
      response_type: "code",
      client_id: this.env.OURA_CLIENT_ID,
      redirect_uri: `${this.env.PUBLIC_BASE_URL}/oauth/oura/callback`,
      scope: OURA_SCOPES.join(" "),
      state,
    });
    return Response.redirect(`${OURA_AUTHORIZE_URL}?${q}`, 302);
  }

  private async ouraCallback(url: URL): Promise<Response> {
    const saved = this.kvGet<{ state: string; exp: number }>("oura_oauth_state");
    const state = url.searchParams.get("state") ?? "";
    const code = url.searchParams.get("code");
    const err = url.searchParams.get("error");
    if (err) return page("Oura", `<h1>Not connected</h1><p>Oura said: ${escapeHtml(err)}.</p>`, 400);
    if (!saved || saved.exp < Date.now() || !code || !(await safeEqual(state, saved.state))) {
      return page("Oura", `<h1>Link expired</h1><p>Open the connect link again.</p>`, 400);
    }
    if (this.kvGet<OuraTokens>("oura_tokens")) {
      return page("Oura", `<h1>Already connected</h1><p>Oura is already linked.</p>`, 409);
    }
    this.kvDel("oura_oauth_state");
    const tokens = await exchangeToken({
      grant_type: "authorization_code",
      code,
      redirect_uri: `${this.env.PUBLIC_BASE_URL}/oauth/oura/callback`,
      client_id: this.env.OURA_CLIENT_ID,
      client_secret: this.env.OURA_CLIENT_SECRET,
    });
    this.kvSet("oura_tokens", tokens);
    await this.db.log("oura_connect", true, 0, "Oura linked");
    await this.startBackfill();
    return page("Oura", `<div class="kicker">Done</div><h1>Oura connected</h1>
<p>Your history is importing in the background (several minutes). You can close this page.</p>`);
  }

  // ---------- Oura tokens ----------
  private async ouraToken(forceRefresh = false): Promise<string> {
    const t = this.kvGet<OuraTokens>("oura_tokens");
    if (!t) throw new Error("Oura is not connected");
    if (!forceRefresh && t.expires_at > Date.now()) return t.access_token;
    const fresh = await exchangeToken({
      grant_type: "refresh_token",
      refresh_token: t.refresh_token,
      client_id: this.env.OURA_CLIENT_ID,
      client_secret: this.env.OURA_CLIENT_SECRET,
    });
    this.kvSet("oura_tokens", fresh); // keep the newest refresh token (it may rotate)
    return fresh.access_token;
  }

  /** Run an Oura call, refreshing the token once on 401. */
  private async withOura<T>(fn: (token: string) => Promise<T>): Promise<T> {
    try {
      return await fn(await this.ouraToken());
    } catch (e) {
      if (e instanceof OuraError && e.status === 401) return fn(await this.ouraToken(true));
      throw e;
    }
  }

  private async syncDocs(type: string, start: string, end: string): Promise<number> {
    const docs = await this.withOura((t) => fetchCollection(t, type, { start_date: start, end_date: end }));
    if (!docs.length) return 0;
    return this.db.upsert("oura_documents", docs.map((d) => toDocRow(type, d)), "data_type,id");
  }

  private async syncHeartrate(start: string, end: string): Promise<number> {
    const samples = await this.withOura((t) =>
      fetchCollection(t, "heartrate", { start_datetime: `${start}T00:00:00Z`, end_datetime: `${end}T00:00:00Z` }),
    );
    const rows = toHeartrateRows(samples);
    return rows.length ? this.db.upsert("oura_heartrate", rows, "ts,source", true) : 0;
  }

  // ---------- Backfill: small chained steps so each run stays under the CPU limit ----------
  private async startBackfill() {
    const today = localNow(this.env.TIMEZONE).date;
    // Profile and ring info first (single small calls).
    try {
      const info = await this.withOura((t) => fetchSingle(t, "personal_info"));
      const rings = await this.withOura((t) => fetchCollection(t, "ring_configuration", {}));
      await this.db.upsert("oura_documents", [
        { data_type: "personal_info", id: "me", day: null, data: info, fetched_at: new Date().toISOString() },
        ...rings.map((r) => toDocRow("ring_configuration", r)),
      ], "data_type,id");
    } catch (e) {
      await this.db.log("oura_backfill", false, 0, `profile: ${errorText(e)}`);
    }
    const step: BackfillStep = {
      phase: "docs", typeIdx: 0, cursor: addDays(today, -DOC_BACKFILL_DAYS), until: addDays(today, 2), rows: 0, attempt: 0,
    };
    this.kvSet("oura_backfill", { started: new Date().toISOString(), done: false });
    await this.schedule(2, "backfillStep", step);
  }

  async backfillStep(step: BackfillStep) {
    const today = localNow(this.env.TIMEZONE).date;
    const windowDays = step.phase === "docs" ? DOC_WINDOW_DAYS : HR_WINDOW_DAYS;
    const end = minDate(addDays(step.cursor, windowDays), step.until);
    const label = step.phase === "docs" ? OURA_DOC_TYPES[step.typeIdx]! : "heartrate";
    let next: BackfillStep | null;
    try {
      const n = step.phase === "docs"
        ? await this.syncDocs(label, step.cursor, end)
        : await this.syncHeartrate(step.cursor, end);
      next = { ...step, cursor: end, rows: step.rows + n, attempt: 0 };
    } catch (e) {
      if (e instanceof OuraError && (e.status === 400 || e.status === 404)) {
        // Collection not available for this account or range: skip the type.
        await this.db.log("oura_backfill", false, step.rows, `${label}: skipped (${errorText(e)})`);
        next = { ...step, cursor: step.until };
      } else if (step.attempt < 3) {
        await this.schedule(60 * (step.attempt + 1), "backfillStep", { ...step, attempt: step.attempt + 1 });
        return;
      } else {
        await this.db.log("oura_backfill", false, step.rows, `${label} ${step.cursor}: ${errorText(e)}`);
        next = { ...step, cursor: end, attempt: 0 }; // give up on this window, keep going
      }
    }

    if (next.cursor >= next.until) {
      // Finished this type.
      await this.db.log("oura_backfill", true, next.rows, `${label} done`);
      if (next.phase === "docs" && next.typeIdx + 1 < OURA_DOC_TYPES.length) {
        next = { ...next, typeIdx: next.typeIdx + 1, cursor: addDays(today, -DOC_BACKFILL_DAYS), rows: 0 };
      } else if (next.phase === "docs") {
        next = { phase: "hr", typeIdx: 0, cursor: addDays(today, -HR_BACKFILL_DAYS), until: addDays(today, 1), rows: 0, attempt: 0 };
      } else {
        this.kvSet("oura_backfill", { ...this.kvGet<object>("oura_backfill"), done: true, finished: new Date().toISOString() });
        return;
      }
    }
    await this.schedule(2, "backfillStep", next);
  }

  // ---------- Garmin (Personal API key -> 24h bearer token) ----------
  private async garminBearer(): Promise<string> {
    const cached = this.kvGet<GarminToken>("garmin_token");
    if (cached && cached.expires_at > Date.now()) return cached.access_token;
    const t = await garminToken(this.env.GARMIN_API_KEY);
    this.kvSet("garmin_token", t);
    return t.access_token;
  }

  private async syncGarmin(start: string, end: string): Promise<number> {
    let acts: Record<string, unknown>[];
    try {
      acts = await searchActivities(await this.garminBearer(), start, end);
    } catch (e) {
      // A cached token Garmin no longer accepts: drop it and try once with a fresh one.
      if (!(e instanceof GarminError && (e.status === 401 || e.status === 403))) throw e;
      this.kvDel("garmin_token");
      acts = await searchActivities(await this.garminBearer(), start, end);
    }
    const rows = acts.map(toActivityRow).filter((r) => r.activity_id !== null);
    return rows.length ? this.db.upsert("garmin_activities", rows, "activity_id") : 0;
  }

  private async startGarminBackfill() {
    const today = localNow(this.env.TIMEZONE).date;
    this.kvSet("garmin_backfill", { started: new Date().toISOString(), done: false });
    await this.schedule(2, "garminBackfillStep", {
      cursor: addDays(today, -GARMIN_BACKFILL_DAYS), until: addDays(today, 1), rows: 0, attempt: 0,
    });
  }

  async garminBackfillStep(s: { cursor: string; until: string; rows: number; attempt: number }) {
    const end = minDate(addDays(s.cursor, GARMIN_WINDOW_DAYS), s.until);
    try {
      // Garmin's date range is inclusive, so stop one day before the next window starts.
      const n = await this.syncGarmin(s.cursor, addDays(end, -1));
      s = { ...s, cursor: end, rows: s.rows + n, attempt: 0 };
    } catch (e) {
      if (s.attempt < 3) {
        await this.schedule(60 * (s.attempt + 1), "garminBackfillStep", { ...s, attempt: s.attempt + 1 });
        return;
      }
      await this.db.log("garmin_backfill", false, s.rows, `${s.cursor}: ${errorText(e)}`);
      s = { ...s, cursor: end, attempt: 0 };
    }
    if (s.cursor >= s.until) {
      await this.db.log("garmin_backfill", true, s.rows, "activities done");
      this.kvSet("garmin_backfill", { ...this.kvGet<object>("garmin_backfill"), done: true, finished: new Date().toISOString() });
      await this.schedule(3, "fitNext", {});
      return;
    }
    await this.schedule(2, "garminBackfillStep", s);
  }

  /** Unpack one activity file per run (keeps each run small), then chain to the next. */
  async fitNext() {
    const lock = this.kvGet<number>("fit_running");
    if (lock && Date.now() - lock < 10 * 60 * 1000) return; // another chain is working
    this.kvSet("fit_running", Date.now());
    let pending: { activity_id: number; fit_attempts: number }[] = [];
    try {
      pending = await this.db.select<{ activity_id: number; fit_attempts: number }>(
        "garmin_activities",
        "fit_status=is.null&fit_attempts=lt.3&select=activity_id,fit_attempts&order=start_time_local.desc&limit=1",
      );
      if (!pending.length) return;
      const { activity_id: id } = pending[0]!;
      const zip = await downloadActivityZip(await this.garminBearer(), id);
      const samples = parseFitRecords(await unzipFirst(zip));
      if (samples.length) {
        const t0 = Date.parse(samples[0]!.ts);
        await this.db.upsert("garmin_streams", [{
          activity_id: id,
          start_utc: samples[0]!.ts,
          n: samples.length,
          t: samples.map((s) => Math.round((Date.parse(s.ts) - t0) / 1000)),
          hr: samples.map((s) => s.hr),
          speed_mps: samples.map((s) => s.speed_mps),
          distance_m: samples.map((s) => s.distance_m),
          cadence: samples.map((s) => s.cadence),
          altitude_m: samples.map((s) => s.altitude_m),
          imported_at: new Date().toISOString(),
        }], "activity_id");
      }
      await this.db.update("garmin_activities", `activity_id=eq.${id}`, { fit_status: samples.length ? "ok" : "empty" });
      await this.db.log("garmin_fit", true, samples.length, `activity ${id}`);
    } catch (e) {
      const p = pending[0];
      if (p) {
        const attempts = p.fit_attempts + 1;
        await this.db.update("garmin_activities", `activity_id=eq.${p.activity_id}`, {
          fit_attempts: attempts, ...(attempts >= 3 ? { fit_status: "failed" } : {}),
        }).catch(() => {});
        await this.db.log("garmin_fit", false, 0, `activity ${p.activity_id}: ${errorText(e)}`);
      }
      this.kvDel("fit_running");
      await this.schedule(30, "fitNext", {});
      return;
    } finally {
      if (!pending.length) this.kvDel("fit_running");
    }
    this.kvDel("fit_running");
    await this.schedule(3, "fitNext", {});
  }

  async garminSync(p: { days: number; kind: string; attempt?: number }) {
    const started = new Date();
    const today = localNow(this.env.TIMEZONE).date;
    const attempt = p.attempt ?? 0;
    try {
      const n = await this.syncGarmin(addDays(today, -p.days), today);
      await this.db.log(`garmin_${p.kind}`, true, n, attempt ? `attempt ${attempt + 1}` : "", started);
      await this.queueMetricRefresh();
      await this.schedule(3, "fitNext", {});
    } catch (e) {
      // Garmin outages have lasted minutes to hours: try again in 15 min, 1 h and 3 h before giving up.
      const wait = GARMIN_RETRY_MIN[attempt];
      const next = wait ? `; retry in ${wait} min` : "; giving up";
      await this.db.log(`garmin_${p.kind}`, false, 0, `attempt ${attempt + 1}: ${errorText(e)}${next}`, started);
      if (wait) await this.schedule(wait * 60, "garminSync", { ...p, attempt: attempt + 1 });
    }
  }

  // ---------- Job queue (public.agent_jobs) ----------
  async runJobs() {
    const lock = this.kvGet<number>("jobs_running");
    if (lock && Date.now() - lock < 10 * 60 * 1000) return;
    this.kvSet("jobs_running", Date.now());
    let more = false;
    try {
      const now = encodeURIComponent(new Date().toISOString());
      const jobs = await this.db.select<{ id: number; job: string; payload: Record<string, unknown> }>(
        "agent_jobs", `status=eq.pending&or=(run_after.is.null,run_after.lte.${now})&select=id,job,payload&order=id.asc&limit=2`,
      );
      const j = jobs[0];
      if (!j) return;
      more = jobs.length > 1;
      await this.db.update("agent_jobs", `id=eq.${j.id}`, { status: "running", started_at: new Date().toISOString() });
      try {
        const result = await this.runJob(j.job, j.payload ?? {});
        await this.db.update("agent_jobs", `id=eq.${j.id}`, { status: "done", finished_at: new Date().toISOString(), result: result.slice(0, 4000) });
      } catch (e) {
        await this.db.update("agent_jobs", `id=eq.${j.id}`, { status: "failed", finished_at: new Date().toISOString(), result: errorText(e) });
      }
      more = true; // check again for anything queued meanwhile
    } finally {
      this.kvDel("jobs_running");
    }
    if (more) await this.schedule(2, "runJobs", {});
  }

  private async runJob(job: string, p: Record<string, unknown>): Promise<string> {
    switch (job) {
      case "hevy_templates_sync": return this.jobHevyTemplates(Number(p.page ?? 1));
      case "hevy_create_customs": return this.jobHevyCustoms();
      case "hevy_push_week": return this.jobHevyPushWeek(String(p.week_start ?? ""), p.variants as string[] | undefined);
      case "hevy_sync": await this.hevySync({ note: "job" }); return "hevy sync ran (see sync_log)";
      case "garmin_sync": await this.garminSync({ days: Number(p.days ?? 3), kind: "job" }); return "garmin sync ran (see sync_log)";
      case "oura_sync": await this.dailySync(localNow(this.env.TIMEZONE).date, "job"); return "oura sync ran (see sync_log)";
      case "weekly_email": return this.sendWeeklyDraft({ week_start: String(p.week_start ?? ""), force: p.force === true,
        scoreboard_end: typeof p.scoreboard_end === "string" ? p.scoreboard_end : undefined,
        subject_tag: typeof p.subject_tag === "string" ? p.subject_tag : undefined });
      case "auto_push_week": return this.autoPushWeek({ week_start: String(p.week_start ?? "") });
      case "programming_change": return this.jobProgrammingChange(String(p.week_start ?? ""), String(p.date ?? ""), String(p.summary ?? ""));
      case "coach_email": return this.jobCoachEmail(String(p.week_start ?? ""), String(p.body ?? ""));
      case "backup_now": await this.backupStart({ date: localNow(this.env.TIMEZONE).date }); return "backup started (see sync_log job backup)";
      case "access_signout": return revokeAccessSessions(this.env);
      case "access_watch": await this.accessWatch(); return "sign-in log checked (see sync_log job access_watch)";
      case "load_week": return (await this.prepareWeek(String(p.week_start ?? ""), p.replace === true)) ? "week loaded" : "no cards for that week";
      default: throw new Error(`Unknown job ${job}`);
    }
  }

  /** Mirror Hevy's exercise library (5 pages per run, then continues as a new job). */
  private async jobHevyTemplates(startPage: number): Promise<string> {
    let page = startPage;
    let n = 0;
    for (let i = 0; i < 5; i++, page++) {
      const res = await listTemplates(this.env.HEVY_API_KEY, page);
      const rows = res.exercise_templates.map((t) => ({
        id: t.id, title: t.title, type: t.type, primary_muscle_group: t.primary_muscle_group,
        secondary_muscle_groups: t.secondary_muscle_groups ?? [], equipment: t.equipment, is_custom: t.is_custom,
        fetched_at: new Date().toISOString(),
      }));
      if (rows.length) n += await this.db.upsert("hevy_exercise_templates", rows, "id");
      if (page >= res.page_count || !rows.length) return `${n} templates (done at page ${page} of ${res.page_count})`;
    }
    await this.db.insert("agent_jobs", { job: "hevy_templates_sync", payload: { page }, requested_by: "agent" });
    return `${n} templates so far; continuing from page ${page}`;
  }

  /** Create custom Hevy exercises for map rows that have a custom_title but no template id. */
  private async jobHevyCustoms(): Promise<string> {
    const rows = await this.db.select<{ custom_title: string; exercise_type: string; equipment: string; muscle_group: string }>(
      "exercise_map", "hevy_template_id=is.null&custom_title=not.is.null&skip=eq.false&select=custom_title,exercise_type,equipment,muscle_group&limit=200",
    );
    // One Hevy exercise per custom title, even when several plan rows share it.
    const titles = new Map(rows.map((r) => [r.custom_title, r]));
    const done: string[] = [];
    let n = 0;
    for (const [title, r] of titles) {
      if (n++ >= 10) break; // keep each run small; a follow-up job finishes the rest
      // Reuse a custom exercise that already exists in Hevy with this title (re-runs never duplicate).
      const enc = encodeURIComponent(title);
      const found = await this.db.select<{ id: string }>("hevy_exercise_templates", `title=eq.${enc}&is_custom=eq.true&select=id&limit=1`);
      const id = found[0]?.id ?? await createCustomTemplate(this.env.HEVY_API_KEY, {
        title, exercise_type: r.exercise_type ?? "weight_reps",
        equipment_category: r.equipment ?? "other", muscle_group: r.muscle_group ?? "other",
      });
      if (!found[0]) {
        await this.db.upsert("hevy_exercise_templates", [{
          id, title, type: r.exercise_type, primary_muscle_group: r.muscle_group, secondary_muscle_groups: [],
          equipment: r.equipment, is_custom: true, fetched_at: new Date().toISOString(),
        }], "id");
      }
      await this.db.update("exercise_map", `custom_title=eq.${enc}`, { hevy_template_id: id, updated_at: new Date().toISOString() });
      done.push(`${title}=${id}${found[0] ? " (existing)" : ""}`);
    }
    if (titles.size > 10) await this.db.insert("agent_jobs", { job: "hevy_create_customs", requested_by: "agent" });
    return `${done.length} custom exercises: ${done.join(", ")}`;
  }

  /** Push one planned week (weekly_plans.sessions = cards) to Hevy as routines in a week folder. */
  private async jobHevyPushWeek(weekStart: string, onlyVariants?: string[]): Promise<string> {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(weekStart)) throw new Error("payload.week_start (YYYY-MM-DD) is required");
    const [plan] = await this.db.select<{ week: number; sessions: Card[] | null; hevy_folder_id: number | null }>(
      "weekly_plans", `week_start=eq.${weekStart}&select=week,sessions,hevy_folder_id`,
    );
    if (!plan?.sessions?.length) throw new Error(`No sessions saved for week ${weekStart}`);
    const mapRows = await this.db.select<MapEntry>("exercise_map", "select=plan_name,hevy_template_id,unilateral,skip");
    const map = new Map(mapRows.map((m) => [m.plan_name, m]));
    const key = this.env.HEVY_API_KEY;

    let folderId = plan.hevy_folder_id;
    if (!folderId) {
      const end = addDays(weekStart, 6);
      folderId = await createFolder(key, `Cycle 1 · Week ${plan.week} (${weekStart.slice(5)} to ${end.slice(5)})`);
      await this.db.update("weekly_plans", `week_start=eq.${weekStart}`, { hevy_folder_id: folderId });
    }
    const existing = await this.db.select<{ date: string; variant: string; routine_id: string }>(
      "hevy_routines", `week_start=eq.${weekStart}&select=date,variant,routine_id`,
    );
    const have = new Map(existing.map((r) => [`${r.date}|${r.variant}`, r.routine_id]));

    const out: string[] = [];
    const unmapped = new Set<string>();
    for (const card of [...plan.sessions].sort((a, b) => a.date.localeCompare(b.date))) {
      for (const r of buildRoutines(card, map)) {
        if (onlyVariants && !onlyVariants.includes(r.variant)) continue;
        r.unmapped.forEach((u) => unmapped.add(u));
        if (!r.exercises.length) continue;
        const body = {
          title: r.title, folder_id: folderId, notes: r.notes,
          // Hevy's PUT rejects rep_range: null, so the field is only sent when there is a range.
          exercises: r.exercises.map(({ plan_name: _p, ...e }) => ({
            ...e,
            exercise_template_id: e.exercise_template_id!,
            sets: e.sets.map(({ rep_range, ...s }) => (rep_range ? { ...s, rep_range } : s)),
          })),
        };
        const prior = have.get(`${card.date}|${r.variant}`);
        let id: string;
        if (prior) {
          await updateRoutine(key, prior, body);
          id = prior;
        } else {
          id = await createRoutine(key, body);
        }
        await this.db.upsert("hevy_routines", [{
          date: card.date, variant: r.variant, week_start: weekStart, routine_id: id, folder_id: folderId,
          title: r.title, pushed_at: new Date().toISOString(),
        }], "date,variant");
        out.push(`${prior ? "updated" : "created"} ${r.title}`);
      }
    }
    await this.db.update("weekly_plans", `week_start=eq.${weekStart}`, { pushed_at: new Date().toISOString() });
    return `${out.length} routines in folder ${folderId}: ${out.join("; ")}${unmapped.size ? ` | NOT MAPPED: ${[...unmapped].join(", ")}` : ""}`;
  }

  // ---------- Weekly plan: Sunday 9am email, approval, 3pm push ----------
  private async getWeek(weekStart: string): Promise<WeekRow | undefined> {
    const [row] = await this.db.select<WeekRow>("weekly_plans", `week_start=eq.${weekStart}&select=*`);
    return row;
  }

  /** The plan's cards for a week, from KV (workout_cards/cards.json uploaded by Claude after each rebuild). */
  private async planCards(weekStart: string): Promise<Card[]> {
    const raw = await this.env.PLAN.get("cards");
    if (!raw) return [];
    const all = (JSON.parse(raw.replace(/^﻿/, "")) as { cards: Card[] }).cards;
    const end = addDays(weekStart, 6);
    return all.filter((c) => c.date >= weekStart && c.date <= end);
  }

  /** Make sure next week's row exists and has sessions; fill from the plan when the review didn't. */
  private async prepareWeek(weekStart: string, replace = false): Promise<WeekRow | undefined> {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(weekStart)) throw new Error("week_start (YYYY-MM-DD) is required");
    const row = await this.getWeek(weekStart);
    if (row?.sessions?.length && !replace) return row;
    const cards = await this.planCards(weekStart);
    if (!cards.length) return row;
    await this.db.upsert("weekly_plans", [{
      week_start: weekStart, cycle: row?.cycle ?? 1, week: cards[0]!.week, sessions: cards,
      status: row?.status ?? "draft", created_by: row?.created_by ?? "agentcoach: plan as written",
      updated_at: new Date().toISOString(),
    }], "week_start");
    return this.getWeek(weekStart);
  }

  async sendWeeklyDraft(p: { week_start: string; force?: boolean; scoreboard_end?: string; subject_tag?: string }): Promise<string> {
    const row = await this.prepareWeek(p.week_start);
    if (!row) { await this.db.log("email_weekly", false, 0, `no plan for ${p.week_start}`); return "no plan for that week"; }
    if (row.emailed_at && !p.force) return `already emailed ${row.emailed_at}`;
    const sig = await linkSig(this.env.APPROVE_LINK_SECRET, row.week_start);
    const plan = `${this.env.PUBLIC_BASE_URL}/plan?w=${row.week_start}&s=${sig}`;
    // Scoreboard: the 7 days ending the Saturday before the week (same window the Saturday review used).
    // A test send may pass scoreboard_end (YYYY-MM-DD) to use another window.
    const scoreEnd = p.scoreboard_end && /^\d{4}-\d{2}-\d{2}$/.test(p.scoreboard_end) ? p.scoreboard_end : addDays(row.week_start, -2);
    let board: ScoreRow[] = [];
    try {
      board = await this.db.rpc<ScoreRow>("a_scoreboard", { p_end: scoreEnd });
    } catch (e) {
      await this.db.log("email_weekly", false, 0, `scoreboard skipped: ${String(e).slice(0, 300)}`);
    }
    const m = weeklyEmail(row, { plan, hub: `${this.env.PUBLIC_BASE_URL}/app` }, board);
    // Test sends may pass subject_tag so the mail client starts a new thread
    // (appended at the end, so reply parsing of "Weekly Plan Draft · Week N" still works).
    const tag = p.subject_tag?.replace(/[\r\n]/g, " ").trim().slice(0, 60);
    if (tag) m.subject = `${m.subject} · ${tag}`;
    const id = await sendMail(this.env, { to: this.env.ALERT_TO, replyTo: this.env.COACH_FROM, ...m });
    await this.db.update("weekly_plans", `week_start=eq.${row.week_start}`, { emailed_at: new Date().toISOString() });
    this.kvSet(`weekly_msg_${row.week_start}`, id);
    await this.db.log("email_weekly", true, 1, `${m.subject}`);
    return `sent: ${m.subject}`;
  }

  /** Push the week if nobody has yet (Sunday 3pm, or right after Approve). */
  async autoPushWeek(p: { week_start: string; force?: boolean }): Promise<string> {
    const row = await this.prepareWeek(p.week_start);
    if (!row?.sessions?.length) return "nothing to push";
    if (row.status === "skipped") return "week skipped";
    if (row.pushed_at && !p.force) return `already pushed ${row.pushed_at}`;
    const r = await this.jobHevyPushWeek(row.week_start);
    await this.db.update("weekly_plans", `week_start=eq.${row.week_start}`, { status: "pushed", updated_at: new Date().toISOString() });
    await this.db.log("hevy_auto_push", true, 0, r.slice(0, 500));
    return r;
  }

  /** The athlete's answer, from the plan page or an email reply. */
  private async decide(weekStart: string, decision: "approve" | "changes", note: string, via: string) {
    const now = new Date().toISOString();
    const row = await this.getWeek(weekStart);
    if (!row) throw new Error(`no plan for ${weekStart}`);
    let pushedNow = false;
    if (decision === "approve") {
      await this.db.update("weekly_plans", `week_start=eq.${weekStart}`, {
        status: "approved", approved_at: now, athlete_replied_at: now, updated_at: now,
      });
      if (!row.pushed_at && row.sessions?.length) { await this.autoPushWeek({ week_start: weekStart }); pushedNow = true; }
      else if (row.pushed_at) await this.db.update("weekly_plans", `week_start=eq.${weekStart}`, { status: "pushed" });
    } else {
      await this.db.update("weekly_plans", `week_start=eq.${weekStart}`, {
        status: "changes_requested", athlete_note: note.slice(0, 4000), athlete_replied_at: now, updated_at: now,
      });
    }
    await this.db.log("weekly_reply", true, 0, `${weekStart} ${decision} via ${via}`);
    const fresh = (await this.getWeek(weekStart)) ?? row;
    const m = ackEmail(fresh, decision, pushedNow);
    await sendMail(this.env, { to: this.env.ALERT_TO, inReplyTo: this.kvGet<string>(`weekly_msg_${weekStart}`), ...m });
    return { row: fresh, pushedNow };
  }

  /** Inbound mail to coach@ (called by the Worker's email handler). Returns false to forward it to the inbox. */
  async inboundEmail(msg: { from: string; subject: string; text: string }): Promise<boolean> {
    if (msg.from.toLowerCase() !== this.env.ALERT_TO.toLowerCase()) return false;
    const wk = msg.subject.match(/Weekly Plan Draft.*?Week (\d+)/i);
    const wkOf = msg.subject.match(/Weekly Plan Draft.*?Week of (\w{3}) (\d{1,2})/i);
    if (!wk && !wkOf) return false;
    let weekStart: string | undefined;
    if (wk) {
      const [r] = await this.db.select<{ week_start: string }>("weekly_plans", `week=eq.${wk[1]}&select=week_start&order=week_start.desc&limit=1`);
      weekStart = r?.week_start;
    } else {
      const [r] = await this.db.select<{ week_start: string }>("weekly_plans", `select=week_start,emailed_at&emailed_at=not.is.null&order=emailed_at.desc&limit=1`);
      weekStart = r?.week_start;
    }
    const parsed = parseReply(msg.text);
    if (!weekStart || !parsed) return false;
    await this.decide(weekStart, parsed.decision, parsed.note, "email reply");
    return true;
  }

  /** /plan?w=YYYY-MM-DD&s=sig: review the week and approve or request changes (link from the Sunday email). */
  private async planPage(request: Request, url: URL): Promise<Response> {
    let w = url.searchParams.get("w") ?? "", s = url.searchParams.get("s") ?? "";
    let form: URLSearchParams | null = null;
    if (request.method === "POST") {
      form = new URLSearchParams(await request.text());
      w = form.get("w") ?? w; s = form.get("s") ?? s;
    }
    if (!/^\d{4}-\d{2}-\d{2}$/.test(w) || !(await safeEqual(s, await linkSig(this.env.APPROVE_LINK_SECRET, w)))) {
      return page("Plan", `<h1>Link not valid</h1><p>Open the link from the latest Sunday email.</p>`, 403);
    }
    if (localNow(this.env.TIMEZONE).date > addDays(w, 6)) {
      return page("Plan", `<h1>This week is over</h1><p>Approvals close when the week ends.</p>`, 410);
    }
    const row = await this.getWeek(w);
    if (!row) return page("Plan", `<h1>No plan yet</h1><p>The plan for this week isn't ready.</p>`, 404);
    const label = weekLabel(row);
    const doParam = url.searchParams.get("do");
    // "Approve" button in the email: approve on open (the whole site sits behind Cloudflare Access,
    // so mail scanners can't reach this link; the signature still has to match).
    if (!form && doParam === "approve" && request.method === "GET") {
      if (row.status === "approved" || row.pushed_at) {
        return page("Approved", `<div class="kicker">Approved</div><h1>${escapeHtml(label)}</h1><p>${row.pushed_at ? "Already in Hevy." : "Already approved."}</p>`, 200, true);
      }
      const { pushedNow } = await this.decide(w, "approve", "", "email button");
      return page("Approved", `<div class="kicker">Approved</div><h1>${escapeHtml(label)}</h1><p>${pushedNow ? "It's in Hevy now: open the week folder in the app." : "It was already in Hevy."}</p><p>A confirmation is in your inbox.</p>`, 200, true);
    }
    if (form) {
      const action = form.get("action");
      if (action === "approve") {
        const { pushedNow } = await this.decide(w, "approve", "", "plan page");
        return page("Approved", `<div class="kicker">Approved</div><h1>${escapeHtml(label)}</h1><p>${pushedNow ? "It's in Hevy now: open the week folder in the app." : "It was already in Hevy."}</p><p>A confirmation is in your inbox.</p>`, 200, true);
      }
      if (action === "changes") {
        const note = (form.get("note") ?? "").trim();
        if (!note) return page("Plan", `<h1>Say what to change</h1><p>Go back and write the change you want.</p>`, 400, true);
        await this.decide(w, "changes", note, "plan page");
        return page("Changes saved", `<div class="kicker">Saved</div><h1>${escapeHtml(label)}</h1><p>Claude picks this up at the next Sunday check (hourly from 10am, in your time zone), acts on it then, and emails you what changed. If a change isn't in by 3:00pm, the plan goes to Hevy so Monday is ready, and the change follows as an update.</p>`, 200, true);
      }
    }
    const sessions = [...(row.sessions ?? [])].sort((a, b) => a.date.localeCompare(b.date))
      .map((c) => `<p><strong>${escapeHtml(dayName(c.date))}</strong> · ${escapeHtml(c.name)}<br><span class="kicker">${escapeHtml(c.loc)}</span></p>`).join("");
    const state = row.pushed_at ? "Already in Hevy." : row.status === "approved" ? "Approved." : "Not approved yet. No answer by 3:00pm Sunday sends it to Hevy as written.";
    const changesForm = `<h2>Request changes</h2>
<form method="post" action="/plan"><input type="hidden" name="w" value="${w}"><input type="hidden" name="s" value="${escapeHtml(s)}">
<label for="note">What should change?</label><textarea id="note" name="note" rows="5" placeholder="For example: traveling Wed-Thu, hotel gym only"${doParam === "changes" ? " autofocus" : ""}></textarea>
<button class="btn2" name="action" value="changes" type="submit">Send changes</button></form>`;
    // "Request changes" button in the email: only the change form, no Approve button next to it.
    if (doParam === "changes") {
      return page("Request changes", `<div class="kicker">Weekly plan</div><h1>${escapeHtml(label)}</h1><p>${escapeHtml(state)}</p>${changesForm}<h2>The week</h2>${sessions}`, 200, true);
    }
    return page("Plan", `<div class="kicker">Weekly plan</div><h1>${escapeHtml(label)}</h1><p>${escapeHtml(state)}</p>
<h2>The week</h2>${sessions}
<form method="post" action="/plan"><input type="hidden" name="w" value="${w}"><input type="hidden" name="s" value="${escapeHtml(s)}">
<button class="btn" name="action" value="approve" type="submit">Approve${row.pushed_at ? "" : " and send to Hevy"}</button></form>
<h2>Request changes</h2>
<form method="post" action="/plan"><input type="hidden" name="w" value="${w}"><input type="hidden" name="s" value="${escapeHtml(s)}">
<label for="note">What should change?</label><textarea id="note" name="note" rows="5" placeholder="For example: traveling Wed-Thu, hotel gym only"></textarea>
<button class="btn2" name="action" value="changes" type="submit">Send changes</button></form>`, 200, true);
  }

  /** Claude queues this after reading a Sunday reply (payload: week_start, body = Markdown). */
  private async jobCoachEmail(weekStart: string, body: string): Promise<string> {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(weekStart) || !body.trim()) throw new Error("week_start and body are required");
    const row = await this.getWeek(weekStart);
    if (!row) throw new Error(`no plan for ${weekStart}`);
    const m = coachEmail(row, body.slice(0, 8000), `${this.env.PUBLIC_BASE_URL}/app`);
    await sendMail(this.env, { to: this.env.ALERT_TO, replyTo: this.env.COACH_FROM, inReplyTo: this.kvGet<string>(`weekly_msg_${weekStart}`), ...m });
    await this.db.log("coach_email", true, 1, m.subject);
    return `sent: ${m.subject}`;
  }

  /** Claude queues this after changing a day (payload: week_start, date, summary; optional run_after = 5pm). */
  private async jobProgrammingChange(weekStart: string, date: string, summary: string): Promise<string> {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || !summary.trim()) throw new Error("date and summary are required");
    const pushed = await this.jobHevyPushWeek(weekStart);
    const m = changeEmail(date, summary, `${this.env.PUBLIC_BASE_URL}/app`);
    await sendMail(this.env, { to: this.env.ALERT_TO, replyTo: this.env.COACH_FROM, ...m });
    await this.db.log("email_change", true, 1, m.subject);
    return `${m.subject} | ${pushed.slice(0, 300)}`;
  }

  // ---------- Security: weekly R2 backup, Sunday sign-out, intruder alert (src/security.ts) ----------
  async backupStart(p: { date: string }) {
    try {
      const tables = await backupTableList(this.db);
      if (!tables.length) throw new Error("backup_tables() returned no tables");
      await this.schedule(1, "backupStep", { date: p.date, tables, i: 0, results: [], attempt: 0 } satisfies BackupState);
    } catch (e) {
      await this.backupFailed(p.date, `start: ${errorText(e)}`);
    }
  }

  async backupStep(s: BackupState) {
    const table = s.tables[s.i]!;
    try {
      const r = await backupOneTable(this.db, this.env.BACKUPS, s.date, table);
      const next: BackupState = { ...s, i: s.i + 1, results: [...s.results, r], attempt: 0 };
      if (next.i < next.tables.length) return void (await this.schedule(2, "backupStep", next));
      const dropped = await finishBackup(this.env.BACKUPS, next);
      const rows = next.results.reduce((a, x) => a + x.backup_rows, 0);
      const kb = Math.round(next.results.reduce((a, x) => a + (x.bytes ?? 0), 0) / 1024);
      const drift = next.results.filter((x) => x.only_in_backup || x.only_in_live).map((x) => `${x.table} ${x.only_in_backup}/${x.only_in_live}`);
      await this.db.log("backup", true, rows,
        `weekly/${s.date}: ${next.tables.length} tables, ${rows} rows, ${kb} KB gzip; every table read back and test-restored` +
        (drift.length ? `; changed since copy (backup/live): ${drift.join(", ")}` : "") +
        (dropped.length ? `; removed ${dropped.join(", ")}` : ""));
    } catch (e) {
      if (s.attempt < 2) {
        await this.db.log("backup", false, 0, `weekly/${s.date} ${table} attempt ${s.attempt + 1}: ${errorText(e)}; retry in 15 min`);
        return void (await this.schedule(900, "backupStep", { ...s, attempt: s.attempt + 1 }));
      }
      await this.backupFailed(s.date, `${table}: ${errorText(e)}`);
    }
  }

  private async backupFailed(date: string, why: string) {
    await this.db.log("backup", false, 0, `weekly/${date} FAILED: ${why}`);
    await sendMail(this.env, {
      to: this.env.ALERT_TO,
      subject: "Alert: Weekly Backup Failed",
      text: `The weekly backup of your Supabase data to R2 did not finish (${date}).\n\n${why}\n\nThe last good weeks are still in the bucket. Run it again by queuing the job backup_now.`,
      html: `<p>The weekly backup of your Supabase data to R2 did not finish (${escapeHtml(date)}).</p><p>${escapeHtml(why)}</p><p>The last good weeks are still in the bucket. Run it again by queuing the job <code>backup_now</code>.</p>`,
    });
  }

  async accessSignOut() {
    try {
      await this.db.log("access_signout", true, 0, await revokeAccessSessions(this.env));
    } catch (e) {
      await this.db.log("access_signout", false, 0, errorText(e));
    }
  }

  /** Reads the Access sign-in log since the last check; emails at once on any sign-in that isn't the athlete's. */
  async accessWatch() {
    const until = new Date().toISOString();
    const since = this.kvGet<string>("access_watch_until") ?? new Date(Date.now() - 60 * 60 * 1000).toISOString();
    try {
      const bad = await suspiciousSignIns(this.env, since, until);
      this.kvSet("access_watch_until", until);
      this.kvDel("access_watch_failures");
      if (bad.length) {
        await this.sendIntruderAlert(bad);
        await this.db.log("access_watch", false, bad.length, `ALERT sent: ${bad.length} sign-in attempt(s) not by the athlete`);
      }
    } catch (e) {
      const n = (this.kvGet<number>("access_watch_failures") ?? 0) + 1;
      this.kvSet("access_watch_failures", n);
      await this.db.log("access_watch", false, 0, `attempt ${n}: ${errorText(e)}`);
      // If the log can't be read for 3 hours, say so: a silent watchdog is worse than none.
      if (n === 6) {
        await sendMail(this.env, {
          to: this.env.ALERT_TO,
          subject: "Alert: Sign-in Monitor Not Working",
          text: `The coach site has not been able to read the Cloudflare Access sign-in log for 3 hours.\n\n${errorText(e)}`,
          html: `<p>The coach site has not been able to read the Cloudflare Access sign-in log for 3 hours.</p><p>${escapeHtml(errorText(e))}</p>`,
        });
      }
    }
  }

  private async sendIntruderAlert(rows: AccessLogEntry[]) {
    const fmt = (t?: string) => (t ? new Date(t).toLocaleString("en-US", { timeZone: this.env.TIMEZONE }) : "?");
    const lines = rows.slice(0, 50).map((r) =>
      `${fmt(r.created_at)} · ${r.user_email ?? r.email ?? "unknown"} · ${r.allowed === false ? "DENIED" : "ALLOWED"} · IP ${r.ip_address ?? "?"} ${r.country ?? ""} · ${r.app_domain ?? ""}`);
    await sendMail(this.env, {
      to: this.env.ALERT_TO,
      subject: "Alert: Sign-in Attempt on Your Coach Site",
      text: `Someone other than you tried to sign in to ${new URL(this.env.PUBLIC_BASE_URL).host}.\n\n${lines.join("\n")}\n\nIf any line says ALLOWED, open Cloudflare Zero Trust > Access > Applications now, revoke sessions and check the policy.`,
      html: `<p>Someone other than you tried to sign in to ${new URL(this.env.PUBLIC_BASE_URL).host}.</p><ul>${lines.map((l) => `<li>${escapeHtml(l)}</li>`).join("")}</ul><p>If any line says ALLOWED, open Cloudflare Zero Trust &gt; Access &gt; Applications now, revoke sessions and check the policy.</p>`,
    });
  }

  // ---------- Daily schedule (all times local, in env.TIMEZONE) ----------
  async tick() {
    await this.schedule(3, "runJobs", {}); // pick up any queued jobs
    const { date, minutes } = localNow(this.env.TIMEZONE);
    const slot = minutes - (minutes % 30);

    // Sunday: 9am plan email for the coming week; 3pm push to Hevy if nobody has.
    if (new Date(`${date}T12:00:00Z`).getUTCDay() === 0) {
      const nextMonday = addDays(date, 1);
      if (slot === 540) await this.schedule(1, "sendWeeklyDraft", { week_start: nextMonday });
      if (slot === 900) await this.schedule(1, "autoPushWeek", { week_start: nextMonday });
    }

    // Garmin: first run imports history; then 10:30am (after morning sessions), 5pm and a 2am catch-up sweep.
    if (!this.kvGet("garmin_backfill")) await this.startGarminBackfill();
    else if (slot === 630) await this.schedule(1, "garminSync", { days: 2, kind: "morning" });
    else if (slot === 1020) await this.schedule(1, "garminSync", { days: 3, kind: "daily" });
    else if (slot === 120) await this.schedule(1, "garminSync", { days: 7, kind: "sweep" });

    // Hevy catch-up at 5pm (webhooks cover the rest). Offset off the top of the hour, as Hevy asks.
    if (slot === 1020 && this.kvGet("hevy_backfill_done")) await this.schedule(97, "hevySync", {});

    // Security: Access sign-in log every 30 minutes; Sunday 12:01am sign-out; Sunday 1:00am backup to R2.
    if (this.env.CF_ACCESS_API_TOKEN) await this.schedule(20, "accessWatch", {});
    if (new Date(`${date}T12:00:00Z`).getUTCDay() === 0) {
      if (slot === 0 && this.env.CF_ACCESS_API_TOKEN) await this.schedule(60, "accessSignOut", {});
      if (slot === 60 && this.kvGet<string>("backup_started") !== date) {
        this.kvSet("backup_started", date);
        await this.schedule(5, "backupStart", { date });
      }
    }

    if (!this.kvGet<OuraTokens>("oura_tokens")) return;
    const morningDone = this.kvGet<string>("oura_morning_done") === date;

    // From 5:30am, every 30 minutes until last night's sleep and readiness are in (give up at noon).
    if (!morningDone && minutes >= 330 && minutes < 720) {
      await this.dailySync(date, "morning");
      const have = await this.db.select<{ data_type: string }>(
        "oura_documents",
        `day=eq.${date}&data_type=in.(daily_sleep,daily_readiness)&select=data_type`,
      );
      if (new Set(have.map((r) => r.data_type)).size === 2) this.kvSet("oura_morning_done", date);
      return;
    }
    // Refreshes at noon, 5pm and 10pm to pick up activity, tags and workouts.
    if ([720, 1020, 1320].includes(slot)) await this.dailySync(date, "refresh");
  }

  private async dailySync(today: string, kind: string) {
    const started = new Date();
    let rows = 0;
    const failures: string[] = [];
    for (const type of OURA_DOC_TYPES) {
      try {
        rows += await this.syncDocs(type, addDays(today, -3), addDays(today, 1));
      } catch (e) {
        failures.push(`${type}: ${errorText(e)}`);
      }
    }
    await this.db.log(`oura_${kind}`, failures.length === 0, rows, failures.join(" | "), started);
    await this.queueMetricRefresh();
    // Heart rate in its own run to keep each one small.
    await this.schedule(5, "heartrateSync", { start: addDays(today, -1), end: addDays(today, 1) });
  }

  async heartrateSync(p: { start: string; end: string }) {
    const started = new Date();
    try {
      const n = await this.syncHeartrate(p.start, p.end);
      await this.db.log("oura_heartrate", true, n, "", started);
    } catch (e) {
      await this.db.log("oura_heartrate", false, 0, errorText(e), started);
    }
  }

  // ---------- Dashboard metric cache (metric_daily) ----------
  /** Rebuild the dashboard's metric cache shortly after new data lands; several syncs in a row share one rebuild. */
  private async queueMetricRefresh() {
    const queued = this.kvGet<number>("metric_refresh_queued");
    if (queued && Date.now() - queued < 5 * 60_000) return;
    this.kvSet("metric_refresh_queued", Date.now());
    await this.schedule(120, "metricRefresh", {});
  }

  async metricRefresh() {
    this.kvDel("metric_refresh_queued");
    const started = new Date();
    try {
      await this.db.rpc("m_refresh", {}); // logs its own sync_log row (job metric_refresh)
    } catch (e) {
      await this.db.log("metric_refresh", false, 0, errorText(e), started);
    }
  }

  // ---------- Admin (Bearer ADMIN_TOKEN) ----------
  private async admin(request: Request, p: string): Promise<Response> {
    const expected = this.env.ADMIN_TOKEN;
    if (!expected) return new Response("Admin disabled", { status: 503 });
    const got = (request.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    if (!got || !(await safeEqual(got, expected))) return new Response("Unauthorized", { status: 401 });

    if (p === "/admin/status" && request.method === "GET") {
      const t = this.kvGet<OuraTokens>("oura_tokens");
      return Response.json({
        oura: { connected: !!t, token_expires: t ? new Date(t.expires_at).toISOString() : null },
        backfill: this.kvGet("oura_backfill") ?? null,
        morning_done: this.kvGet("oura_morning_done") ?? null,
        schedules: (await this.listSchedules()).map((s) => ({ callback: s.callback, type: s.type, next: new Date(s.time * 1000).toISOString() })),
      });
    }
    if (request.method !== "POST") return new Response("Method not allowed", { status: 405 });
    if (p === "/admin/oura/sync") {
      await this.dailySync(localNow(this.env.TIMEZONE).date, "manual");
      return Response.json({ ok: true });
    }
    if (p === "/admin/oura/backfill") {
      await this.startBackfill();
      return Response.json({ ok: true, started: true });
    }
    if (p === "/admin/oura/reset") {
      this.kvDel("oura_tokens");
      return Response.json({ ok: true, note: "Oura unlinked; /oauth/oura/start works again." });
    }
    return new Response("Not found", { status: 404 });
  }
}

function minDate(a: string, b: string) {
  return a < b ? a : b;
}

function escapeHtml(s: string) {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
}
