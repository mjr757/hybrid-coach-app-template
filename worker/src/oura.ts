/** Oura API v2 (OAuth2). Docs: https://cloud.ouraring.com/v2/docs */
export const OURA_AUTHORIZE_URL = "https://cloud.ouraring.com/oauth/authorize";
export const OURA_TOKEN_URL = "https://api.ouraring.com/oauth/token";
const API = "https://api.ouraring.com/v2/usercollection";

export const OURA_SCOPES = [
  "email", "personal", "daily", "heartrate", "workout", "tag",
  "session", "spo2", "ring_configuration", "stress", "heart_health",
];

/** Date-ranged document collections (start_date / end_date). */
export const OURA_DOC_TYPES = [
  "daily_sleep", "sleep", "daily_readiness", "daily_activity", "daily_spo2",
  "daily_stress", "daily_resilience", "daily_cardiovascular_age", "vO2_max",
  "workout", "session", "enhanced_tag", "sleep_time", "rest_mode_period",
] as const;

export type OuraTokens = { access_token: string; refresh_token: string; expires_at: number };

export async function exchangeToken(body: Record<string, string>): Promise<OuraTokens & { raw_refresh?: string }> {
  const res = await fetch(OURA_TOKEN_URL, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams(body),
  });
  if (!res.ok) throw new Error(`Oura token ${res.status}: ${(await res.text()).slice(0, 300)}`);
  const j = (await res.json()) as { access_token: string; refresh_token?: string; expires_in?: number };
  return {
    access_token: j.access_token,
    refresh_token: j.refresh_token ?? body.refresh_token ?? "",
    // Default to 1 day if Oura omits expires_in; refresh 5 minutes early.
    expires_at: Date.now() + ((j.expires_in ?? 86400) - 300) * 1000,
  };
}

export class OuraError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

/** Fetch every page of a collection. */
export async function fetchCollection(
  token: string,
  type: string,
  params: Record<string, string>,
): Promise<Record<string, unknown>[]> {
  const out: Record<string, unknown>[] = [];
  let next: string | undefined;
  for (let page = 0; page < 20; page++) {
    const q = new URLSearchParams(params);
    if (next) q.set("next_token", next);
    const res = await fetch(`${API}/${type}?${q}`, { headers: { Authorization: `Bearer ${token}` } });
    if (!res.ok) throw new OuraError(res.status, `Oura ${type} ${res.status}: ${(await res.text()).slice(0, 200)}`);
    const j = (await res.json()) as { data?: Record<string, unknown>[]; next_token?: string | null };
    out.push(...(j.data ?? []));
    next = j.next_token ?? undefined;
    if (!next) break;
  }
  return out;
}

/** Single-object endpoints (personal_info). */
export async function fetchSingle(token: string, type: string): Promise<Record<string, unknown>> {
  const res = await fetch(`${API}/${type}`, { headers: { Authorization: `Bearer ${token}` } });
  if (!res.ok) throw new OuraError(res.status, `Oura ${type} ${res.status}: ${(await res.text()).slice(0, 200)}`);
  return (await res.json()) as Record<string, unknown>;
}

/** Turn an Oura document into an oura_documents row. */
export function toDocRow(type: string, doc: Record<string, unknown>) {
  const s = (k: string) => (typeof doc[k] === "string" ? (doc[k] as string) : undefined);
  const day = s("day") ?? s("bedtime_start")?.slice(0, 10) ?? s("start_datetime")?.slice(0, 10) ??
    s("timestamp")?.slice(0, 10) ?? s("start_day") ?? null;
  const id = s("id") ?? `${type}:${day ?? crypto.randomUUID()}`;
  return { data_type: type, id, day, data: doc, fetched_at: new Date().toISOString() };
}

export function toHeartrateRows(samples: Record<string, unknown>[]) {
  return samples
    .filter((x) => typeof x.timestamp === "string" && typeof x.bpm === "number")
    .map((x) => ({ ts: x.timestamp as string, source: String(x.source ?? "unknown"), bpm: x.bpm as number }));
}
