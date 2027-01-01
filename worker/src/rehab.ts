/**
 * The injury tracker lives in the Hub (/app, Rehab section; served by dash.ts from rehab_page.html in a same-origin frame).
 * - /rehab and /rehab/ (any query) redirect to /app?sec=rehab, so a short bookmark lands there.
 * - /rehab/api/* answers 410: saves go only through the Hub.
 * - Everything is behind Cloudflare Access anyway.
 */

const HEADERS = { "cache-control": "no-store", "x-robots-tag": "noindex", "x-content-type-options": "nosniff" };

/** Handles /rehab and /rehab/*. Returns null for other paths. */
export async function handleRehab(request: Request, _env: Env): Promise<Response | null> {
  const p = new URL(request.url).pathname;
  if (p !== "/rehab" && !p.startsWith("/rehab/")) return null;
  if (p.startsWith("/rehab/api/")) {
    return new Response(JSON.stringify({ error: "The injury tracker moved to the Hub: open /app, then Rehab." }), {
      status: 410, headers: { ...HEADERS, "content-type": "application/json" },
    });
  }
  if (p === "/rehab" || p === "/rehab/") return new Response(null, { status: 302, headers: { ...HEADERS, location: "/app?sec=rehab" } });
  return new Response("Not found", { status: 404, headers: HEADERS });
}
