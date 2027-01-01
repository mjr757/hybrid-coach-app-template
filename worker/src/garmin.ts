/**
 * Garmin Connect Personal API (read-only, pull-only).
 * Paths and auth follow Garmin's official client: github.com/garmin/connect-personal-api-python
 */
const BASE = "https://personal.connectapi.garmin.com";
const TOKEN_PATH = "/personalapitoken-service/personal-api/personal-api-key/token";

export type GarminToken = { access_token: string; expires_at: number };

export class GarminError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

/** Garmin's gateway answers 5xx (mostly 504 on the token call) now and then; a retry seconds later usually works. */
const RETRY_DELAYS_MS = [3000, 10000];

/** fetch() with retries on 5xx, 429 and network errors. The last response (or error) is returned as is. */
async function fetchRetry(url: string, init: RequestInit): Promise<Response> {
  for (let i = 0; ; i++) {
    try {
      const res = await fetch(url, init);
      if (i >= RETRY_DELAYS_MS.length || (res.status < 500 && res.status !== 429)) return res;
      await res.body?.cancel();
    } catch (e) {
      if (i >= RETRY_DELAYS_MS.length) throw e;
    }
    await new Promise((r) => setTimeout(r, RETRY_DELAYS_MS[i]));
  }
}

/** Exchange the personal API key for a bearer JWT (valid about 24 hours). */
export async function garminToken(apiKey: string): Promise<GarminToken> {
  const res = await fetchRetry(`${BASE}${TOKEN_PATH}`, {
    method: "POST",
    headers: { Accept: "*/*", Authorization: `ApiKey ${apiKey}` },
  });
  if (!res.ok) throw new GarminError(res.status, `Garmin token ${res.status}: ${(await res.text()).slice(0, 200)}`);
  const jwt = (await res.text()).trim();
  let exp = Date.now() / 1000 + 20 * 3600;
  try {
    const part = jwt.split(".")[1]!.replace(/-/g, "+").replace(/_/g, "/");
    exp = Number(JSON.parse(atob(part + "=".repeat((4 - (part.length % 4)) % 4))).exp) || exp;
  } catch {
    /* keep default */
  }
  // Renew an hour early.
  return { access_token: jwt, expires_at: (exp - 3600) * 1000 };
}

async function get(token: string, path: string, params: Record<string, string | number> = {}): Promise<unknown> {
  const q = new URLSearchParams(Object.entries(params).map(([k, v]) => [k, String(v)]));
  const res = await fetchRetry(`${BASE}${path}${q.size ? `?${q}` : ""}`, {
    headers: { Accept: "application/json", Authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw new GarminError(res.status, `Garmin ${path} ${res.status}: ${(await res.text()).slice(0, 200)}`);
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

/** Activities whose start date is in [startDate, endDate] (inclusive), all pages. */
export async function searchActivities(token: string, startDate: string, endDate: string) {
  const out: Record<string, unknown>[] = [];
  for (let start = 0; start < 2000; start += 100) {
    const page = (await get(token, "/activitylist-service/activities/search/activities", {
      start, limit: 100, startDate, endDate,
    })) as Record<string, unknown>[] | null;
    if (!page?.length) break;
    out.push(...page);
    if (page.length < 100) break;
  }
  return out;
}

/** Download the original activity file (a ZIP containing the .FIT). */
export async function downloadActivityZip(token: string, activityId: number): Promise<Uint8Array> {
  const res = await fetchRetry(`${BASE}/download-service/files/activity/${activityId}`, {
    headers: {
      Accept: "application/zip, application/x-zip-compressed, application/octet-stream",
      Authorization: `Bearer ${token}`,
    },
  });
  if (!res.ok) throw new GarminError(res.status, `Garmin download ${activityId} ${res.status}`);
  const buf = new Uint8Array(await res.arrayBuffer());
  if (!buf.length) throw new Error(`Garmin download ${activityId}: empty file`);
  return buf;
}

/** Map an activity summary to a garmin_activities row (full JSON kept in `data`). */
export function toActivityRow(a: Record<string, unknown>) {
  const num = (k: string) => (typeof a[k] === "number" ? (a[k] as number) : null);
  const str = (k: string) => (typeof a[k] === "string" ? (a[k] as string) : null);
  const type = (a.activityType as { typeKey?: string } | undefined)?.typeKey ?? null;
  const gmt = str("startTimeGMT");
  return {
    activity_id: num("activityId"),
    activity_type: type,
    name: str("activityName"),
    start_time_local: str("startTimeLocal"),
    start_time_utc: gmt ? `${gmt.replace(" ", "T")}Z` : null,
    duration_s: num("duration"),
    moving_s: num("movingDuration"),
    distance_m: num("distance"),
    avg_hr: num("averageHR"),
    max_hr: num("maxHR"),
    calories: num("calories"),
    elevation_gain_m: num("elevationGain"),
    avg_speed_mps: num("averageSpeed"),
    data: a,
    fetched_at: new Date().toISOString(),
  };
}
