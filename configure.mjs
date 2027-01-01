// Fills the template's placeholders from coach.config.json:
//   worker/wrangler.template.jsonc -> worker/wrangler.jsonc
//   worker/supabase/schema.sql, seed.sql -> worker/build/schema.sql, seed.sql (run these once on a new Supabase project)
// Usage: node configure.mjs [path to config]   (default coach.config.json)
import { readFileSync, writeFileSync, mkdirSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));
const cfgPath = process.argv[2] ?? join(root, "coach.config.json");
const c = JSON.parse(readFileSync(cfgPath, "utf8"));
const need = (k) => { if (!c[k] && c[k] !== "") throw new Error(`coach.config.json: "${k}" is missing`); return String(c[k]); };

// Time zone must be a real IANA name, or every "today" in the database and Worker is wrong.
try { new Intl.DateTimeFormat("en-US", { timeZone: need("timezone") }); } catch { throw new Error(`timezone "${c.timezone}" is not an IANA time zone (e.g. America/New_York)`); }
const unit = need("temperature_unit").toUpperCase();
if (!["F", "C"].includes(unit)) throw new Error('temperature_unit must be "F" or "C"');
const m = /^(\d{1,2}):(\d{2})$/.exec(need("bedtime_reference"));
if (!m || +m[1] < 18 || +m[1] > 23 || +m[2] > 59) throw new Error('bedtime_reference must be a time between "18:00" and "23:59"');
const refHour = +m[1] + +m[2] / 60;
const h12 = +m[1] - 12, label = `${h12}${+m[2] ? ":" + m[2] : ""}pm`;
for (const k of ["app_name", "domain", "coach_email"]) if (/["\\<>]/.test(need(k))) throw new Error(`${k} has a character that isn't allowed`);

const sql = {
  __TIMEZONE__: c.timezone,
  __TEMP_FACTOR__: unit === "F" ? "1.8" : "1",
  __TEMP_UNIT__: unit === "F" ? "°F" : "°C",
  __TEMP_ILL__: unit === "F" ? "+0.9 °F" : "+0.5 °C",
  __BEDTIME_REF_HOUR__: String(Math.round(refHour * 100) / 100),
  __BEDTIME_REF_LABEL__: label,
  __DATA_START__: new Date().toISOString().slice(0, 10),
};
const wr = {
  __WORKER_NAME__: need("worker_name"), __DOMAIN__: need("domain"), __APP_NAME__: need("app_name"), __TIMEZONE__: c.timezone,
  __SUPABASE_URL__: need("supabase_url"), __SUPABASE_PUBLISHABLE_KEY__: need("supabase_publishable_key"),
  __OURA_CLIENT_ID__: need("oura_client_id"), __COACH_EMAIL__: need("coach_email"),
  __CLOUDFLARE_ACCOUNT_ID__: need("cloudflare_account_id"), __KV_NAMESPACE_ID__: need("kv_namespace_id"), __R2_BUCKET__: need("r2_bucket"),
};
const fill = (text, map, file) => {
  for (const [k, v] of Object.entries(map)) text = text.split(k).join(v);
  const left = text.match(/__[A-Z0-9_]+__/g)?.filter((x) => x !== "__APP_NAME__");
  if (left?.length) throw new Error(`${file}: placeholders left: ${[...new Set(left)].join(", ")}`);
  return text;
};
const w = join(root, "worker");
writeFileSync(join(w, "wrangler.jsonc"), fill(readFileSync(join(w, "wrangler.template.jsonc"), "utf8"), wr, "wrangler.jsonc"));
mkdirSync(join(w, "build"), { recursive: true });
for (const f of ["schema.sql", "seed.sql"]) writeFileSync(join(w, "build", f), fill(readFileSync(join(w, "supabase", f), "utf8"), sql, f));
// Database update files for an existing project (worker/supabase/migrations/README.md).
const mig = join(w, "supabase", "migrations");
mkdirSync(join(w, "build", "migrations"), { recursive: true });
const migs = readdirSync(mig).filter((f) => /^\d{4}_.+\.sql$/.test(f)).sort();
for (const f of migs) writeFileSync(join(w, "build", "migrations", f), fill(readFileSync(join(mig, f), "utf8"), sql, `migrations/${f}`));
console.log(`Wrote worker/wrangler.jsonc, worker/build/schema.sql, worker/build/seed.sql and ${migs.length} update file(s) in worker/build/migrations/.`);
if (Object.values(wr).some((v) => v === "")) console.log("Some IDs are still empty; that's fine until the step in SETUP.md that needs them.");
