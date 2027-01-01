import { Db } from "./db";
import { accessMeta } from "./security";
import { addDays, errorText, escapeHtml, randomToken } from "./util";

/** The app's name (manifest, page title, menu brand): wrangler var APP_NAME, "Hub" if unset. */
const appNameOf = (env: Env) => (env as Env & { APP_NAME?: string }).APP_NAME?.trim() || "Hub";
import PAGE from "./app_page.html";
import REHAB_PAGE from "./rehab_page.html";
import INTER from "./fonts/inter.woff2";

// The font is served from here (not Google) so the page loads nothing from outside. SIL OFL 1.1: src/fonts/Inter-LICENSE.txt.
const FONTS: Record<string, ArrayBuffer> = { "inter.woff2": INTER };

/**
 * Data dashboard at /app.
 *
 * Security (health data, never public):
 * - Cloudflare Access already guards the whole site. On top of that, every /app request must carry a valid
 *   Access token (Cf-Access-Jwt-Assertion): RS256 signature against the team's published keys, this site's
 *   audience tag, not expired, and the one allowed email. Anything else gets 403 and nothing runs.
 * - The database is reached with SUPABASE_DASH_JWT, a token whose role is coach_dash: it reads the metric cache,
 *   the catalog and tags, runs the statistics functions, and writes only through the dash_save_* functions.
 *   The secret key is never used here, so a bug on this path cannot read raw tables or change training data.
 * - Only the named queries below run. The page sends a name and parameters; every parameter is checked here
 *   (and again in the database). No SQL, table names or filters come from the browser.
 * - Writes need a same-origin POST with the X-Coach header (blocks cross-site form posts).
 * - Errors show a reference only; details go to sync_log (request_error).
 * - Workout cards (KV plan cards + weekly_plans via dash_card_week, feedback via
 *   dash_save_card_feedback) and the rehab tracker at /app/rehab (the /rehab page in a same-origin frame, its API on
 *   /app/rehab/api/* through dash_rehab_state / dash_rehab_save), all behind the same Access check and coach_dash role.
 * - Explore: every chart kind and the dose-response "link" (dash_link). Its first tab is
 *   Insights (dash_insights): Claude-written insights from the whole history, charts redrawn in the database every
 *   Saturday. The Discover scan (pg_cron, daily) still runs, as leads for Claude only; the Hub no longer reads it.
 */

// ---------------------------------------------------------------- parameter checks
type Check = (v: unknown) => unknown; // returns the clean value or throws

const bad = (what: string): never => {
  throw new ParamError(what);
};
class ParamError extends Error {}

const metric: Check = (v) => (typeof v === "string" && /^[a-z0-9_]{1,40}$/.test(v) ? v : bad("metric"));
const slug: Check = (v) => (typeof v === "string" && /^[a-z0-9][a-z0-9-]{0,39}$/.test(v) ? v : bad("slug"));
const date: Check = (v) => (typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v) && !isNaN(Date.parse(v)) ? v : bad("date"));
const bool: Check = (v) => (typeof v === "boolean" ? v : bad("boolean"));
const int = (lo: number, hi: number): Check => (v) => (Number.isInteger(v) && (v as number) >= lo && (v as number) <= hi ? v : bad(`number ${lo}-${hi}`));
const oneOf = (...xs: string[]): Check => (v) => (typeof v === "string" && xs.includes(v) ? v : bad(`one of ${xs.join(", ")}`));
const text = (max: number): Check => (v) => (typeof v === "string" && v.length <= max ? v : bad(`text up to ${max}`));
const texts = (maxN: number, max: number): Check => (v) =>
  Array.isArray(v) && v.length <= maxN && v.every((x) => typeof x === "string" && x.length <= max) ? v : bad("list of text");
const metrics = (maxN: number): Check => (v) =>
  Array.isArray(v) && v.length >= 1 && v.length <= maxN && v.every((x) => typeof x === "string" && /^[a-z0-9_]{1,40}$/.test(x)) ? v : bad("list of metrics");
const obj = (maxBytes: number): Check => (v) =>
  v && typeof v === "object" && !Array.isArray(v) && JSON.stringify(v).length <= maxBytes ? v : bad("object");
const arr = (maxN: number, maxBytes: number): Check => (v) =>
  Array.isArray(v) && v.length <= maxN && JSON.stringify(v).length <= maxBytes ? v : bad("list");

/** A named query: the database function (or table read) and its parameters. Optional parameters end in "?". */
interface Named {
  fn: string;
  table?: string; // fixed read of a table instead of a function
  params: Record<string, [string, Check]>; // page name -> [database argument, check]
  write?: boolean;
  local?: (env: Env, args: Record<string, unknown>) => Promise<unknown>; // answered here (plan cards in KV), may call the database
}

const OPT = "?";
const Q: Record<string, Named> = {
  list: { fn: "dash_list", params: {} },
  load: { fn: "dash_load", params: { slug: ["p_slug", slug] } },
  catalog: {
    fn: "",
    table: "metric_catalog?select=key,name,grp,source,unit,agg,higher_better,data_start,decimals,description,sort&active=is.true&order=sort",
    params: {},
  },
  tags: { fn: "", table: "tags?select=tag,start_day,end_day,ongoing,effect_start,effect_end,source&order=start_day.desc&limit=500", params: {} },
  kpi: {
    fn: "m_kpi",
    params: {
      metric: ["p_metric", metric],
      stat: ["p_stat", oneOf("avg7", "avg28", "sum7", "sum28", "latest")],
      compare: ["p_compare", oneOf("normal90", "lastyear")],
      ["end" + OPT]: ["p_end", date],
    },
  },
  trend: { fn: "dash_trend", params: { metric: ["p_metric", metric], days: ["p_days", int(7, 1100)], ["end" + OPT]: ["p_end", date] } },
  forecast: {
    fn: "m_holt",
    params: { metric: ["p_metric", metric], horizon: ["p_horizon", int(1, 60)], days: ["p_days", int(30, 1100)], ["end" + OPT]: ["p_end", date] },
  },
  pairs: {
    fn: "dash_pairs",
    params: { x: ["p_x", metric], y: ["p_y", metric], lag: ["p_lag", int(0, 1)], days: ["p_days", int(14, 1100)], ["end" + OPT]: ["p_end", date] },
  },
  rank: {
    fn: "m_scan",
    params: {
      target: ["p_target", metric],
      days: ["p_days", int(30, 1100)],
      detrend: ["p_detrend", bool],
      max_lag: ["p_max_lag", int(0, 1)],
      ["groups" + OPT]: ["p_groups", texts(12, 40)],
      ["exclude_tags" + OPT]: ["p_exclude_tags", texts(50, 60)],
      ["end" + OPT]: ["p_end", date],
    },
  },
  corr: {
    fn: "m_corr",
    params: {
      x: ["p_x", metric],
      y: ["p_y", metric],
      days: ["p_days", int(30, 1100)],
      lag: ["p_lag", int(0, 1)],
      detrend: ["p_detrend", bool],
      ["control" + OPT]: ["p_control", metric],
      ["exclude_tags" + OPT]: ["p_exclude_tags", texts(50, 60)],
      ["end" + OPT]: ["p_end", date],
    },
  },
  before_after: {
    fn: "m_before_after",
    params: {
      metric: ["p_metric", metric],
      ["split" + OPT]: ["p_split", date],
      ["tag" + OPT]: ["p_tag", text(60)],
      days_each: ["p_days_each", int(7, 180)],
      ["exclude_tags" + OPT]: ["p_exclude_tags", texts(50, 60)],
    },
  },
  day: { fn: "dash_day", params: { day: ["p_day", date] } },
  // Phase 5: timeline marks and the five training tables (read-only, definer functions that return only shown columns).
  marks: { fn: "dash_marks", params: {} },
  sessions: { fn: "dash_sessions", params: { from: ["p_from", date], to: ["p_to", date] } },
  runs: { fn: "dash_runs", params: { from: ["p_from", date], to: ["p_to", date] } },
  prs: { fn: "dash_prs", params: { from: ["p_from", date], to: ["p_to", date] } },
  weeks: { fn: "dash_weeks", params: { from: ["p_from", date], to: ["p_to", date] } },
  daily: { fn: "dash_daily", params: { from: ["p_from", date], to: ["p_to", date], metrics: ["p_metrics", metrics(16)] } },
  health: { fn: "dash_health", params: {} },
  // Phase 6: workout cards and the plan. Cards come from the week's weekly_plans sessions (what Hevy gets, with the
  // Saturday review's changes) and fall back to the plan cards in KV; feedback comes from card_feedback.
  cards_week: { fn: "dash_card_week", params: { start: ["p_week_start", date] }, local: cardsWeek },
  cycle: { fn: "", params: {}, local: cycleInfo },
  // Explore: Y across five bands of X (same day, next day, or the past 7 days); the database checks the spec.
  link: { fn: "dash_link", params: { spec: ["p", obj(300)] } },

  // Writes: the only changes the dashboard can make, all into its own tables.
  save_widget: { fn: "dash_save_widget", params: { widget: ["p", obj(4000)] }, write: true },
  save_layout: { fn: "dash_save_layout", params: { slug: ["p_slug", slug], items: ["p_items", arr(200, 20000)] }, write: true },
  remove_widget: { fn: "dash_remove_widget", params: { slug: ["p_slug", slug], widget_id: ["p_widget", int(1, 2 ** 31)] }, write: true },
  place_widget: {
    fn: "dash_place_widget",
    params: {
      slug: ["p_slug", slug],
      widget_id: ["p_widget", int(1, 2 ** 31)],
      pos: ["p_pos", int(0, 1000)],
      w: ["p_w", int(2, 12)],
      h: ["p_h", int(1, 6)],
      phone_pos: ["p_phone_pos", int(0, 1000)],
    },
    write: true,
  },
  save_dashboard: { fn: "dash_save_dashboard", params: { dashboard: ["p", obj(1000)] }, write: true },
  save_card: { fn: "dash_save_card_feedback", params: { fb: ["p", obj(4000)] }, write: true },
  // Insights: Claude-written insights with charts the database redraws weekly (replaced Discover).
  insights: { fn: "dash_insights", params: {} },
};

// ---------------------------------------------------------------- plan cards (KV "cards" = workout_cards/cards.json)
interface PlanCard { id: string; date: string; week: number; [k: string]: unknown }
interface PlanFile { cycle: unknown; weeks: { week: number; start: string; end: string; [k: string]: unknown }[]; cards: PlanCard[] }
let PLANF: { data: PlanFile; at: number } | null = null;
async function planFile(env: Env): Promise<PlanFile> {
  if (PLANF && Date.now() - PLANF.at < 60_000) return PLANF.data;
  const raw = await env.PLAN.get("cards");
  if (!raw) throw new Error("plan cards missing in KV");
  const data = JSON.parse(raw.replace(/^\uFEFF/, "")) as PlanFile;
  PLANF = { data, at: Date.now() };
  return data;
}

async function cardsWeek(env: Env, args: Record<string, unknown>): Promise<unknown> {
  const start = args.p_week_start as string;
  if (new Date(start + "T00:00:00Z").getUTCDay() !== 1) bad("start must be a Monday");
  const end = addDays(start, 6);
  const [plan, db] = await Promise.all([
    planFile(env),
    run(env, Q.cards_week!, { p_week_start: start }) as Promise<{ plan: { status: string; sessions: PlanCard[]; [k: string]: unknown } | null; feedback: unknown[] }>,
  ]);
  const weekRows = new Map((db.plan?.sessions ?? []).filter((c) => c && typeof c.date === "string").map((c) => [c.date, c]));
  const cards = [];
  for (let d = start; d <= end; d = addDays(d, 1)) {
    const w = weekRows.get(d);
    const p = plan.cards.find((c) => c.date === d);
    if (w) cards.push({ ...w, src: "week" });
    else if (p) cards.push({ ...p, src: "plan" });
  }
  const { sessions: _s, ...weekPlan } = db.plan ?? ({} as Record<string, unknown>);
  return {
    start, cards, feedback: db.feedback,
    plan: db.plan ? weekPlan : null,
    week: plan.weeks.find((w) => w.start === start) ?? null,
    first: plan.cards[0]?.date ?? null, last: plan.cards[plan.cards.length - 1]?.date ?? null,
  };
}

async function cycleInfo(env: Env): Promise<unknown> {
  const plan = await planFile(env);
  return { cycle: plan.cycle, weeks: plan.weeks, first: plan.cards[0]?.date ?? null, last: plan.cards[plan.cards.length - 1]?.date ?? null };
}

/** Builds the database arguments for one named query, or throws ParamError. Exported for tests. */
export function buildCall(name: unknown, p: unknown): { q: Named; args: Record<string, unknown> } {
  if (typeof name !== "string" || !Object.hasOwn(Q, name)) bad("query name");
  const q = Q[name as string]!;
  const given = (p ?? {}) as Record<string, unknown>;
  if (typeof given !== "object" || Array.isArray(given)) bad("parameters");
  const known = new Set(Object.keys(q.params).map((k) => k.replace(/\?$/, "")));
  for (const k of Object.keys(given)) if (!known.has(k)) bad(`unknown parameter ${k}`);
  const args: Record<string, unknown> = {};
  for (const [key, [dbName, check]] of Object.entries(q.params)) {
    const optional = key.endsWith(OPT);
    const k = key.replace(/\?$/, "");
    const v = given[k];
    if (v === undefined || v === null) {
      if (!optional) bad(`missing ${k}`);
      args[dbName] = null;
      continue;
    }
    try {
      args[dbName] = check(v);
    } catch (e) {
      throw new ParamError(`${k}: ${(e as Error).message}`);
    }
  }
  return { q, args };
}

// ---------------------------------------------------------------- Access token check
interface Jwk { kid: string; kty: string; n: string; e: string; alg?: string }
let META: { team: string; auds: string[]; at: number } | null = null;
let CERTS: { keys: Jwk[]; at: number } | null = null;

const b64urlBytes = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));
const b64urlJson = (s: string) => JSON.parse(new TextDecoder().decode(b64urlBytes(s)));

async function meta(env: Env): Promise<{ team: string; auds: string[] }> {
  if (META && Date.now() - META.at < 6 * 3600_000) return META;
  const cached = await env.PLAN.get<{ team: string; auds: string[] }>("access_meta", "json");
  if (cached?.team && cached.auds?.length) {
    META = { ...cached, at: Date.now() };
    return META;
  }
  const m = await accessMeta(env);
  await env.PLAN.put("access_meta", JSON.stringify(m), { expirationTtl: 6 * 3600 });
  META = { ...m, at: Date.now() };
  return META;
}

async function certs(team: string, force = false): Promise<Jwk[]> {
  if (!force && CERTS && Date.now() - CERTS.at < 3600_000) return CERTS.keys;
  const r = await fetch(`https://${team}/cdn-cgi/access/certs`);
  if (!r.ok) throw new Error(`Access certs ${r.status}`);
  CERTS = { keys: ((await r.json()) as { keys: Jwk[] }).keys, at: Date.now() };
  return CERTS.keys;
}

/** Returns the signed-in email if the Access token is valid for this site and the allowed person; else null. */
export async function verifyAccess(request: Request, env: Env): Promise<{ email: string } | { denied: string }> {
  const token = request.headers.get("cf-access-jwt-assertion");
  if (!token) return { denied: "no Access token" };
  const parts = token.split(".");
  if (parts.length !== 3) return { denied: "malformed token" };
  let header: { kid?: string; alg?: string }, claims: { aud?: string | string[]; exp?: number; nbf?: number; iss?: string; email?: string };
  try {
    header = b64urlJson(parts[0]!);
    claims = b64urlJson(parts[1]!);
  } catch {
    return { denied: "malformed token" };
  }
  if (header.alg !== "RS256" || !header.kid) return { denied: "unexpected algorithm" };
  const m = await meta(env);
  let key = (await certs(m.team)).find((k) => k.kid === header.kid);
  if (!key && CERTS && Date.now() - CERTS.at > 60_000) key = (await certs(m.team, true)).find((k) => k.kid === header.kid);
  if (!key) return { denied: "unknown signing key" };
  const pub = await crypto.subtle.importKey("jwk", { kty: key.kty, n: key.n, e: key.e, alg: "RS256", ext: true }, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
  const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", pub, b64urlBytes(parts[2]!), new TextEncoder().encode(`${parts[0]}.${parts[1]}`));
  if (!ok) return { denied: "bad signature" };
  const now = Math.floor(Date.now() / 1000);
  if (!claims.exp || claims.exp < now - 30) return { denied: "expired" };
  if (claims.nbf && claims.nbf > now + 30) return { denied: "not yet valid" };
  if (claims.iss !== `https://${m.team}`) return { denied: "wrong issuer" };
  const auds = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
  if (!auds.some((a) => a && m.auds.includes(a))) return { denied: "wrong audience" };
  const allowed = (env.ACCESS_ALLOWED_EMAIL || env.ALERT_TO || "").trim().toLowerCase();
  if (!allowed || (claims.email ?? "").toLowerCase() !== allowed) return { denied: "not the allowed account" };
  return { email: claims.email! };
}

// ---------------------------------------------------------------- database (coach_dash role)
async function run(env: Env, q: Named, args: Record<string, unknown>): Promise<unknown> {
  const headers = {
    apikey: env.SUPABASE_PUBLISHABLE_KEY,
    Authorization: `Bearer ${env.SUPABASE_DASH_JWT}`,
    "Content-Type": "application/json",
  };
  const url = q.table ? `${env.SUPABASE_URL}/rest/v1/${q.table}` : `${env.SUPABASE_URL}/rest/v1/rpc/${q.fn}`;
  const res = q.table ? await fetch(url, { headers }) : await fetch(url, { method: "POST", headers, body: JSON.stringify(args) });
  const body = await res.text();
  if (!res.ok) {
    // Database checks (dash_check_spec etc.) raise P0001 with a plain message the page can show.
    let msg = "";
    try {
      const j = JSON.parse(body) as { code?: string; message?: string };
      if (j.code === "P0001" && j.message) msg = j.message.slice(0, 120);
    } catch {}
    if (msg) throw new ParamError(msg);
    throw new Error(`rpc ${q.fn || "table"} ${res.status}: ${body.slice(0, 300)}`);
  }
  return body ? JSON.parse(body) : null;
}

// ---------------------------------------------------------------- HTTP
const CSP = [
  "default-src 'none'",
  "script-src 'unsafe-inline'",
  "style-src 'unsafe-inline'",
  "img-src 'self' data:",
  "font-src 'self'",
  "connect-src 'self'",
  "manifest-src 'self'",
  "frame-src 'self'",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'none'",
].join("; ");

// The rehab tracker inside the Hub (/app/rehab, shown in a frame on the Rehab section). Same page as /rehab, with
// its API pointed at /app/rehab/api (Access-checked, coach_dash role), the Hub's own fonts, and its top bar hidden
// because the Hub's second column carries its tabs. YouTube players are the only outside content.
const REHAB_CSP = [
  "default-src 'none'",
  "script-src 'unsafe-inline'",
  "style-src 'unsafe-inline'",
  "font-src 'self'",
  "img-src 'self' https://i.ytimg.com data:",
  "frame-src https://www.youtube-nocookie.com",
  "connect-src 'self'",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'self'",
].join("; ");

/** Rewrites the /rehab page for the Hub. Throws if the page changed shape (caught by the tests). Exported for tests. */
export function hubRehabPage(page: string, data: unknown, appName = "Hub"): string {
  let h = page;
  const sub = (a: string | RegExp, b: string) => {
    if (typeof a === "string" ? !h.includes(a) : !a.test(h)) throw new Error(`rehab page: ${String(a).slice(0, 60)} not found`);
    h = h.replace(a, () => b);
  };
  sub('API="/rehab/api/"', 'API="/app/rehab/api/"');
  sub('headers:{"content-type":"application/json"}', 'headers:{"content-type":"application/json","x-coach":"1"},credentials:"same-origin"');
  sub(/<link rel="manifest"[^>]*>/, "");
  sub(/<link rel="preconnect" href="https:\/\/fonts\.googleapis\.com">/, "");
  sub(/<link rel="preconnect" href="https:\/\/fonts\.gstatic\.com" crossorigin>/, "");
  sub(/<link rel="stylesheet" href="https:\/\/fonts\.googleapis\.com[^>]*>/, "");
  sub("<title>Injury Tracker</title>", `<title>Rehab · ${appName}</title><style>
@font-face{font-family:Inter;src:url(/app/fonts/inter.woff2) format("woff2");font-weight:100 900;font-display:swap}
.bar{display:none!important}body::before{display:none!important}.wrap{max-width:760px!important}
</style><script>try{var t=parent.document.documentElement.dataset.theme;if(t)document.documentElement.dataset.theme=t}catch(e){}</script>`);
  if (data) sub(/\/\*DATA_START\*\/[\s\S]*?\/\*DATA_END\*\//, `/*DATA_START*/${JSON.stringify(data).replace(/</g, "\\u003c")}/*DATA_END*/`);
  return h;
}

const REHAB_Q: Record<string, Named> = {
  content: { fn: "dash_rehab_content", params: {} },
  state: { fn: "dash_rehab_state", params: {} },
  save: { fn: "dash_rehab_save", params: {} },
};

/** The entry check the old /rehab/api/entry made (the database checks again). Exported for tests. */
export function rehabEntryOk(e: Record<string, unknown>): boolean {
  return (
    (e.kind === "checkin" && typeof e.injuryId === "string" && /^[\w-]{1,60}$/.test(e.injuryId) && typeof e.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(e.date)) ||
    (e.kind === "report" && typeof e.reportId === "string" && /^[\w-]{1,40}$/.test(e.reportId)) ||
    (e.kind === "video" && typeof e.videoId === "string" && /^[\w-]{1,60}$/.test(e.videoId) && ["good", "rejected", "unreviewed"].includes(String(e.rating))) ||
    (e.kind === "pref" && typeof e.drillId === "string" && /^[\w-]{1,60}$/.test(e.drillId) && ["keep", "skip", "none"].includes(String(e.pref)))
  );
}

const HEADERS = {
  "cache-control": "no-store",
  "x-robots-tag": "noindex, nofollow",
  "referrer-policy": "no-referrer",
  "x-content-type-options": "nosniff",
  "permissions-policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=()",
  "cross-origin-opener-policy": "same-origin",
};

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...HEADERS, "content-type": "application/json" } });

const manifest = (name: string) => JSON.stringify({
  name, short_name: name, display: "standalone", start_url: "/app", scope: "/app",
  background_color: "#2563eb", theme_color: "#2563eb",
  // PNGs from scripts/build-icons.mjs, served outside Access by src/icons.ts (phones fetch them without the sign-in).
  icons: [
    { src: "/icons/icon-192.png", sizes: "192x192", type: "image/png", purpose: "any" },
    { src: "/icons/icon-512.png", sizes: "512x512", type: "image/png", purpose: "any" },
    { src: "/icons/icon-maskable-512.png", sizes: "512x512", type: "image/png", purpose: "maskable" },
  ],
});
const ICON = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" fill="#2563eb"/><path d="M8 38 H20 L25 26 L32 46 L38 18 L44 38 H56" stroke="#fff" stroke-width="5" fill="none" stroke-linecap="round" stroke-linejoin="round"/></svg>`;

function deniedPage(): Response {
  return new Response(
    `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Sign in</title><body style="font-family:Helvetica,Arial,sans-serif;max-width:520px;margin:40px auto;padding:0 16px"><h1>Sign in again</h1><p>This page needs your sign-in. Reload to sign in with Google.</p></body>`,
    { status: 403, headers: { ...HEADERS, "content-type": "text/html; charset=utf-8", "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'" } },
  );
}

/** Handles /app and /app/*. Returns null for other paths. */
export async function handleApp(request: Request, env: Env): Promise<Response | null> {
  const url = new URL(request.url);
  const p = url.pathname;
  if (p !== "/app" && !p.startsWith("/app/")) return null;
  const db = new Db(env.SUPABASE_URL, env.SUPABASE_SECRET_KEY); // logging only

  const who = await verifyAccess(request, env).catch((e) => ({ denied: `check failed: ${errorText(e)}` }));
  if ("denied" in who) {
    await db.log("app_denied", false, 0, `${who.denied} | ${request.method} ${p} | ${request.headers.get("cf-connecting-ip") ?? ""}`);
    return p.startsWith("/app/api/") ? json({ error: "Sign in again" }, 403) : deniedPage();
  }

  if (request.method === "GET") {
    if (p === "/app" || p === "/app/") {
      // Fill in the app name and time zone.
      const page = PAGE.replaceAll("__APP_NAME__", escapeHtml(appNameOf(env))).replaceAll("__TIMEZONE__", env.TIMEZONE);
      return new Response(page, { headers: { ...HEADERS, "content-type": "text/html; charset=utf-8", "content-security-policy": CSP } });
    }
    if (p === "/app/rehab" && env.SUPABASE_DASH_JWT) {
      // Content from Supabase rehab_content when present, else the copy bundled at the last build (as /rehab does).
      let data: unknown = null;
      try {
        data = await run(env, REHAB_Q.content!, {});
      } catch (err) {
        await db.log("request_error", false, 0, `/app/rehab content read failed, bundled copy used: ${errorText(err)}`);
      }
      return new Response(hubRehabPage(REHAB_PAGE, data, escapeHtml(appNameOf(env))), {
        headers: { ...HEADERS, "content-type": "text/html; charset=utf-8", "content-security-policy": REHAB_CSP, "x-frame-options": "SAMEORIGIN" },
      });
    }
    if (p === "/app/rehab/api/state" && env.SUPABASE_DASH_JWT) {
      try {
        return json(await run(env, REHAB_Q.state!, {}));
      } catch (e) {
        const ref = randomToken(6);
        await db.log("request_error", false, 0, `${ref} /app/rehab/api/state: ${errorText(e)}`);
        return json({ error: `Something went wrong (reference ${ref})` }, 500);
      }
    }
    if (p === "/app/manifest.webmanifest") return new Response(manifest(appNameOf(env)), { headers: { ...HEADERS, "content-type": "application/manifest+json" } });
    const font = p.startsWith("/app/fonts/") ? FONTS[p.slice(11)] : undefined;
    if (font) return new Response(font, { headers: { ...HEADERS, "content-type": "font/woff2", "cache-control": "private, max-age=2592000, immutable" } });
    if (p === "/app/icon.svg") return new Response(ICON, { headers: { ...HEADERS, "content-type": "image/svg+xml" } });
    return new Response("Not found", { status: 404, headers: HEADERS });
  }

  if (request.method !== "POST" || (p !== "/app/api" && p !== "/app/rehab/api/entry")) return new Response("Not found", { status: 404, headers: HEADERS });
  if (request.headers.get("x-coach") !== "1") return json({ error: "Missing header" }, 400);
  const origin = request.headers.get("origin");
  if (origin && origin !== new URL(env.PUBLIC_BASE_URL).origin) return json({ error: "Wrong origin" }, 403);
  if (!env.SUPABASE_DASH_JWT || !env.SUPABASE_PUBLISHABLE_KEY) return json({ error: "The dashboard key is not set up yet" }, 503);

  if (p === "/app/rehab/api/entry") {
    const text = await request.text();
    if (text.length > 20000) return json({ error: "too large" }, 413);
    let e: Record<string, unknown>;
    try {
      e = JSON.parse(text);
    } catch {
      return json({ error: "not JSON" }, 400);
    }
    if (!e || typeof e !== "object" || Array.isArray(e) || !rehabEntryOk(e)) return json({ error: "not a valid entry" }, 400);
    try {
      await run(env, REHAB_Q.save!, { e });
      return json({ ok: true });
    } catch (err) {
      const ref = randomToken(6);
      await db.log("request_error", false, 0, `${ref} /app/rehab/api/entry: ${errorText(err)}`);
      return json({ error: `Something went wrong (reference ${ref})` }, 500);
    }
  }

  const raw = await request.text();
  if (raw.length > 64_000) return json({ error: "Request too large" }, 413);
  let body: { calls?: unknown };
  try {
    body = JSON.parse(raw);
  } catch {
    return json({ error: "Not JSON" }, 400);
  }
  const calls = Array.isArray(body.calls) ? body.calls : null;
  if (!calls || calls.length < 1 || calls.length > 30) return json({ error: "Send 1-30 calls" }, 400);

  // Each call answers on its own: one bad widget never blanks the dashboard.
  const results = await Promise.all(
    calls.map(async (c: { q?: unknown; p?: unknown }) => {
      try {
        const { q, args } = buildCall(c?.q, c?.p);
        if (q.write && calls.length !== 1) throw new ParamError("send a write on its own");
        return { ok: true, data: q.local ? await q.local(env, args) : await run(env, q, args) };
      } catch (e) {
        if (e instanceof ParamError) return { ok: false, error: e.message };
        const ref = randomToken(6);
        console.error("app query failed", ref, e);
        await db.log("request_error", false, 0, `${ref} /app/api ${String((c as { q?: unknown })?.q).slice(0, 30)}: ${errorText(e)}`);
        return { ok: false, error: `Something went wrong (reference ${ref})` };
      }
    }),
  );
  return json({ results });
}
