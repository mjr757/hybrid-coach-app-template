/** Minimal Supabase (PostgREST) client using the secret key. Server-side only. */
export class Db {
  constructor(
    private url: string,
    private secretKey: string,
  ) {}

  private headers(extra: Record<string, string> = {}): HeadersInit {
    // New-style secret keys go in the apikey header only (not as a Bearer JWT).
    return { apikey: this.secretKey, "Content-Type": "application/json", ...extra };
  }

  /** Insert or update rows; `onConflict` is the comma-separated primary key. */
  async upsert(table: string, rows: object[], onConflict: string, ignoreDuplicates = false): Promise<number> {
    let written = 0;
    for (let i = 0; i < rows.length; i += 500) {
      const chunk = rows.slice(i, i + 500);
      const res = await fetch(`${this.url}/rest/v1/${table}?on_conflict=${onConflict}`, {
        method: "POST",
        headers: this.headers({
          Prefer: `resolution=${ignoreDuplicates ? "ignore" : "merge"}-duplicates,return=minimal`,
        }),
        body: JSON.stringify(chunk),
      });
      if (!res.ok) throw new Error(`Supabase upsert ${table} ${res.status}: ${(await res.text()).slice(0, 300)}`);
      written += chunk.length;
    }
    return written;
  }

  /** PATCH rows matching a PostgREST filter, e.g. "activity_id=eq.123". */
  async update(table: string, filter: string, patch: object): Promise<void> {
    const res = await fetch(`${this.url}/rest/v1/${table}?${filter}`, {
      method: "PATCH",
      headers: this.headers({ Prefer: "return=minimal" }),
      body: JSON.stringify(patch),
    });
    if (!res.ok) throw new Error(`Supabase update ${table} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }

  /** DELETE rows matching a PostgREST filter (required, never unfiltered). */
  async delete(table: string, filter: string): Promise<void> {
    if (!filter) throw new Error("Refusing an unfiltered delete");
    const res = await fetch(`${this.url}/rest/v1/${table}?${filter}`, {
      method: "DELETE",
      headers: this.headers({ Prefer: "return=minimal" }),
    });
    if (!res.ok) throw new Error(`Supabase delete ${table} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }

  async insert(table: string, row: object): Promise<void> {
    const res = await fetch(`${this.url}/rest/v1/${table}`, {
      method: "POST",
      headers: this.headers({ Prefer: "return=minimal" }),
      body: JSON.stringify(row),
    });
    if (!res.ok) throw new Error(`Supabase insert ${table} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }

  /** Simple GET with PostgREST query string, e.g. "data_type=eq.daily_sleep&day=eq.2026-11-16&select=id". */
  async select<T = Record<string, unknown>>(table: string, query: string): Promise<T[]> {
    const res = await fetch(`${this.url}/rest/v1/${table}?${query}`, { headers: this.headers() });
    if (!res.ok) throw new Error(`Supabase select ${table} ${res.status}: ${(await res.text()).slice(0, 300)}`);
    return (await res.json()) as T[];
  }

  /** Call a SQL function through PostgREST (POST /rest/v1/rpc/<fn>) with named arguments. */
  async rpc<T = Record<string, unknown>>(fn: string, args: object): Promise<T[]> {
    const res = await fetch(`${this.url}/rest/v1/rpc/${fn}`, { method: "POST", headers: this.headers(), body: JSON.stringify(args) });
    if (!res.ok) throw new Error(`Supabase rpc ${fn} ${res.status}: ${(await res.text()).slice(0, 300)}`);
    return (await res.json()) as T[];
  }

  /** Best-effort job log; never throws. */
  async log(job: string, ok: boolean, rows: number, detail = "", startedAt = new Date()): Promise<void> {
    try {
      await this.insert("sync_log", {
        job,
        ok,
        rows,
        detail: detail.slice(0, 1000),
        started_at: startedAt.toISOString(),
        finished_at: new Date().toISOString(),
      });
    } catch (e) {
      console.error("sync_log write failed", e);
    }
  }
}
