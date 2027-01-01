/**
 * Backups, weekly sign-out and sign-in alerts.
 *
 * Weekly backup: the Supabase free plan keeps no backups, so every Sunday at 1:00am local time the AgentCoach
 * copies each table that exists only in Supabase (public.backup_tables(): everything except data it can pull
 * again from Oura, Garmin and Hevy) to the private R2 bucket as weekly/<date>/<table>.json.gz, reads each
 * object back and test-restores it (public.backup_restore_check), writes a manifest, and keeps the newest
 * 4 weeks. One table per step to stay inside the Workers CPU limit.
 *
 * Cloudflare Access: every Sunday at 12:01am local time all sign-ins to the coach site are revoked, so
 * the next visit asks for Google again. Every 30 minutes the Access sign-in log is read; any denied sign-in,
 * or any sign-in by an email other than the athlete's, sends an alert email at once. Both need the secret
 * CF_ACCESS_API_TOKEN (Access: Apps and Policies Edit, Access: Organizations, Identity Providers, and Groups Edit,
 * Access: Audit Logs Read) and do nothing without it.
 */
import type { Db } from "./db";

// ---------- Backup ----------

export interface BackupState {
  date: string; // YYYY-MM-DD, the folder name
  tables: string[];
  i: number;
  results: RestoreCheck[];
  attempt: number;
}

export interface RestoreCheck {
  table: string;
  backup_rows: number;
  restored_rows: number;
  live_rows: number;
  only_in_backup: number;
  only_in_live: number;
  bytes?: number;
}

export const BACKUP_KEEP = 4;

export async function backupTableList(db: Db): Promise<string[]> {
  const rows = await db.rpc<string | { backup_tables: string }>("backup_tables", {});
  return rows.map((r) => (typeof r === "string" ? r : r.backup_tables)).filter(Boolean);
}

async function gzip(text: string): Promise<ArrayBuffer> {
  return new Response(new Blob([text]).stream().pipeThrough(new CompressionStream("gzip"))).arrayBuffer();
}

async function gunzip(body: ReadableStream): Promise<string> {
  return new Response(body.pipeThrough(new DecompressionStream("gzip"))).text();
}

/** Back up one table, read it back from R2 and test-restore it. Throws on any mismatch. */
export async function backupOneTable(db: Db, bucket: R2Bucket, date: string, table: string): Promise<RestoreCheck> {
  const res = await db.rpc<unknown>("backup_table", { p_table: table });
  const rows = res as unknown as unknown[];
  if (!Array.isArray(rows)) throw new Error(`${table}: backup_table did not return an array`);
  const key = `weekly/${date}/${table}.json.gz`;
  const body = await gzip(JSON.stringify(rows));
  await bucket.put(key, body, { httpMetadata: { contentType: "application/json", contentEncoding: "gzip" }, customMetadata: { rows: String(rows.length) } });

  // Read back what R2 actually holds, then restore that copy into a temporary table and compare.
  const obj = await bucket.get(key);
  if (!obj) throw new Error(`${table}: object missing right after writing it`);
  const back = JSON.parse(await gunzip(obj.body)) as unknown[];
  const check = (await db.rpc<unknown>("backup_restore_check", { p_table: table, p_rows: back })) as unknown as RestoreCheck;
  if (check.backup_rows !== rows.length || check.restored_rows !== rows.length) {
    throw new Error(`${table}: wrote ${rows.length} rows, restored ${check.restored_rows}`);
  }
  return { ...check, bytes: body.byteLength };
}

/** Write the manifest and delete week folders beyond the newest BACKUP_KEEP. Returns the folders deleted. */
export async function finishBackup(bucket: R2Bucket, s: BackupState): Promise<string[]> {
  const manifest = {
    date: s.date,
    finished_at: new Date().toISOString(),
    tables: s.results,
    total_rows: s.results.reduce((a, r) => a + r.backup_rows, 0),
    total_bytes: s.results.reduce((a, r) => a + (r.bytes ?? 0), 0),
  };
  await bucket.put(`weekly/${s.date}/manifest.json`, JSON.stringify(manifest, null, 1), { httpMetadata: { contentType: "application/json" } });

  const folders: string[] = [];
  let cursor: string | undefined;
  do {
    const l = await bucket.list({ prefix: "weekly/", delimiter: "/", cursor });
    folders.push(...l.delimitedPrefixes);
    cursor = l.truncated ? l.cursor : undefined;
  } while (cursor);
  // Only folders that hold a manifest count as complete copies; a failed run never pushes a good one out.
  const complete: string[] = [];
  for (const f of folders.sort()) if (await bucket.head(`${f}manifest.json`)) complete.push(f);
  const drop = complete.slice(0, Math.max(0, complete.length - BACKUP_KEEP));
  for (const f of drop) {
    let c: string | undefined;
    do {
      const l = await bucket.list({ prefix: f, cursor: c });
      if (l.objects.length) await bucket.delete(l.objects.map((o) => o.key));
      c = l.truncated ? l.cursor : undefined;
    } while (c);
  }
  return drop;
}

// ---------- Cloudflare Access ----------

const CF_API = "https://api.cloudflare.com/client/v4";

function accessToken(env: Env): string {
  // Trimmed: a space or line break pasted with the token makes Cloudflare answer "Authentication failed".
  const t = (env.CF_ACCESS_API_TOKEN ?? "").trim();
  if (!t) throw new Error("CF_ACCESS_API_TOKEN is not set");
  return t;
}

async function cf<T>(env: Env, path: string, init: RequestInit = {}): Promise<T> {
  const token = accessToken(env);
  const res = await fetch(`${CF_API}/accounts/${env.CF_ACCOUNT_ID}${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", ...(init.headers ?? {}) },
  });
  const body = (await res.json().catch(() => ({}))) as { success?: boolean; result?: T; errors?: { code?: number; message?: string }[] };
  if (!res.ok || body.success === false) {
    const why = (body.errors ?? []).map((e) => `${e.code ?? ""} ${e.message ?? ""}`.trim()).join("; ").slice(0, 200);
    // On an authentication error, say whether Cloudflare accepts the token at all (never logs the token).
    const check = res.status === 400 || res.status === 401 || res.status === 403 ? ` | ${await verifyToken(env, token)}` : "";
    throw new Error(`Cloudflare ${path.split("?")[0]} ${res.status}: ${why}${check}`);
  }
  return body.result as T;
}

/** Token check for the log: tries the account-token and user-token verify endpoints. */
async function verifyToken(env: Env, token: string): Promise<string> {
  const out: string[] = [`token length ${token.length}`];
  for (const [label, url] of [["account token", `${CF_API}/accounts/${env.CF_ACCOUNT_ID}/tokens/verify`], ["user token", `${CF_API}/user/tokens/verify`]] as const) {
    try {
      const r = await fetch(url, { headers: { Authorization: `Bearer ${token}` } });
      const b = (await r.json().catch(() => ({}))) as { success?: boolean; result?: { status?: string; expires_on?: string } };
      out.push(`${label}: ${b.success ? `${b.result?.status ?? "ok"}${b.result?.expires_on ? ` until ${b.result.expires_on.slice(0, 10)}` : ""}` : `rejected (${r.status})`}`);
    } catch (e) {
      out.push(`${label}: ${String(e).slice(0, 60)}`);
    }
  }
  return out.join(", ");
}

/** Access applications that cover this site (the whole-site app and any path apps under it). */
async function siteApps(env: Env): Promise<{ id: string; name: string; domain: string }[]> {
  const host = new URL(env.PUBLIC_BASE_URL).host;
  const apps = await cf<{ id: string; name: string; domain?: string; type?: string }[]>(env, "/access/apps?per_page=100");
  return apps
    .filter((a) => a.type === "self_hosted" && (a.domain === host || (a.domain ?? "").startsWith(`${host}/`)))
    .map((a) => ({ id: a.id, name: a.name, domain: a.domain ?? "" }));
}

/** Sign everyone out: revoke all Access tokens for this site's applications. */
export async function revokeAccessSessions(env: Env): Promise<string> {
  const apps = await siteApps(env);
  if (!apps.length) throw new Error("no Access application found for this site");
  for (const a of apps) await cf(env, `/access/apps/${a.id}/revoke_tokens`, { method: "POST" });
  // Revoking the app tokens alone is not enough: Cloudflare's own "global session" would quietly issue a new
  // one without going back to Google. Revoking the user ends that session too, so the next visit goes to Google.
  const email = (env.ACCESS_ALLOWED_EMAIL || env.ALERT_TO).trim().toLowerCase();
  await cf(env, "/access/organizations/revoke_user", { method: "POST", body: JSON.stringify({ email }) });
  return `revoked sign-ins for ${apps.length} Access app(s) (${apps.map((a) => a.domain).join(", ")}) and the user's Cloudflare session`;
}

export interface AccessLogEntry {
  user_email?: string;
  email?: string;
  ip_address?: string;
  country?: string;
  app_domain?: string;
  allowed?: boolean;
  action?: string;
  connection?: string;
  created_at?: string;
}

/** Sign-in attempts between two times that are not the athlete signing in successfully. */
export async function suspiciousSignIns(env: Env, since: string, until: string): Promise<AccessLogEntry[]> {
  const allowed = (env.ACCESS_ALLOWED_EMAIL || env.ALERT_TO).trim().toLowerCase();
  const q = new URLSearchParams({ since, until, direction: "asc", limit: "1000" });
  const rows = await cf<AccessLogEntry[]>(env, `/access/logs/access_requests?${q}`);
  return (rows ?? []).filter((r) => {
    const who = (r.user_email ?? r.email ?? "").trim().toLowerCase();
    return r.allowed === false || (who !== "" && who !== allowed);
  });
}

// ---------- Access identity for the dashboard (/app) ----------

/** Team sign-in domain and the audience tags of the site's Access apps, read from the Cloudflare API. */
export async function accessMeta(env: Env): Promise<{ team: string; auds: string[] }> {
  const org = await cf<{ auth_domain?: string }>(env, "/access/organizations");
  const host = new URL(env.PUBLIC_BASE_URL).host;
  const apps = await cf<{ domain?: string; type?: string; aud?: string }[]>(env, "/access/apps?per_page=100");
  // Only the whole-site app: bypass paths (/webhooks/hevy, /privacy, /terms) never reach /app.
  const auds = apps.filter((a) => a.type === "self_hosted" && a.domain === host && a.aud).map((a) => a.aud!);
  if (!org.auth_domain || !auds.length) throw new Error("Access organization or site app not found");
  return { team: org.auth_domain, auds };
}
