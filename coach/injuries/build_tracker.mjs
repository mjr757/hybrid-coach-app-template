// Injects injuries/tracker_data.json into injuries/tracker_page.html (between the DATA markers).
// Run: node injuries/build_tracker.mjs, then rebuild the Worker's copy (worker: node scripts/build-rehab-page.mjs) and load rehab_content.sql.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
const here = dirname(fileURLToPath(import.meta.url));
const data = JSON.parse(readFileSync(join(here, "tracker_data.json"), "utf8"));
const lib = new Set(data.library.map((v) => v.id));
for (const inj of data.injuries) for (const p of inj.phases) for (const b of p.blocks) for (const d of b.drills)
  if (!lib.has(d)) throw new Error(`${inj.id} phase ${p.n}: drill "${d}" is not in the library`);
// Priority lists: per phase, ranked tiers of drills with a why and a plan; alt = swaps if the athlete marks one Not for me.
for (const inj of data.injuries) for (const [n, pr] of Object.entries(inj.priority || {})) {
  if (n === "updated" || n === "order") continue;
  if (!inj.phases.some((p) => String(p.n) === n)) throw new Error(`${inj.id}: priority for unknown phase ${n}`);
  for (const t of pr.tiers) for (const x of t.items) for (const d of [x.drill, ...(x.alt || [])])
    if (!lib.has(d)) throw new Error(`${inj.id} priority phase ${n}: drill "${d}" is not in the library`);
}
// Order rule: within each group, stage never goes down (1 release, 2 mobility, 3 activation, 4 strength;
// an item's own `stage` overrides the drill's), and every `after` drill in the same or an earlier group comes first.
const byId = new Map(data.library.map((v) => [v.id, v]));
for (const inj of data.injuries) for (const [n, pr] of Object.entries(inj.priority || {})) {
  if (n === "updated" || n === "order") continue;
  const seen = [];
  for (const t of pr.tiers) {
    let last = 0;
    const ids = t.items.map((x) => x.drill);
    for (const x of t.items) {
      const v = byId.get(x.drill), st = x.stage ?? v.stage;
      if (!st) throw new Error(`${inj.id} phase ${n}: ${x.drill} has no stage`);
      if (st < last) throw new Error(`${inj.id} phase ${n} ${t.id}: ${x.drill} (stage ${st}) comes after a stage ${last} drill`);
      last = st;
      for (const a of v.after || []) if (ids.includes(a) && !seen.includes(a))
        throw new Error(`${inj.id} phase ${n} ${t.id}: ${x.drill} must come after ${a}`);
      seen.push(x.drill);
    }
    for (const x of t.items) for (const a of x.alt || []) if (!byId.get(a).stage) throw new Error(`${a} has no stage`);
  }
}
for (const v of data.library) for (const k of ["url", "backup"]) if (v[k] && !v[k].startsWith("https://")) throw new Error(`${v.id}: ${k} must be https`);
const page = join(here, "tracker_page.html");
const html = readFileSync(page, "utf8");
const json = JSON.stringify(data).replace(/</g, "\\u003c");
const out = html.replace(/\/\*DATA_START\*\/[\s\S]*?\/\*DATA_END\*\//, () => `/*DATA_START*/${json}/*DATA_END*/`);
if (out === html && !html.includes(json)) throw new Error("DATA markers not found");
writeFileSync(page, out);
// Full refresh of the coach site's copy (Supabase rehab_content): run this SQL through the Supabase connector.
const compact = JSON.stringify(data);
const TAG = "$" + "rc" + "$";
if (compact.includes(TAG)) throw new Error("content contains the SQL quote tag");
writeFileSync(join(here, "rehab_content.sql"), "insert into public.rehab_content (key, data, updated_at) values ('tracker', " + TAG + compact + TAG + "::jsonb, now())\non conflict (key) do update set data = excluded.data, updated_at = now();\n");
console.log(`tracker_page.html: ${data.injuries.length} injuries, ${data.library.length} library drills, ${data.techniques.length} techniques`);
// Drill map for the daily analysis: for each injury, every library drill tagged direct (its main
// region is the injured area), supporting (listed in the injury's `supports`, with that area) or other
// (anything else, with its main region), plus the protocol phases it appears in. Run injuries/rehab_drill_map.sql
// through the Supabase connector after each build; the daily rehab routine reads public.rehab_drill_map.
const cap = (x) => String(x || "").replace(/^./, (c) => c.toUpperCase());
const rows = [];
for (const inj of data.injuries) {
  const region = String(inj.region || "").toLowerCase();
  for (const v of data.library) {
    const sup = (inj.supports || []).find((x) => x.drills.includes(v.id));
    const focus = sup ? "supporting" : (v.regions || [])[0] === region ? "direct" : "other";
    const area = focus === "direct" ? inj.region : sup ? sup.area : cap((v.regions || [])[0] || "general");
    const phases = inj.phases.filter((p) => p.blocks.some((b) => b.drills.includes(v.id))).map((p) => p.n);
    rows.push({ injury_id: inj.id, drill_id: v.id, name: v.name, focus, area, phases, dose: v.dose || null });
  }
}
const MT = "$" + "dm" + "$";
const mapJson = JSON.stringify(rows);
if (mapJson.includes(MT)) throw new Error("drill map contains the SQL quote tag");
writeFileSync(join(here, "rehab_drill_map.sql"),
  "begin;\ndelete from public.rehab_drill_map;\ninsert into public.rehab_drill_map (injury_id, drill_id, name, focus, area, phases, dose)\n" +
  "select x->>'injury_id', x->>'drill_id', x->>'name', x->>'focus', x->>'area', array(select jsonb_array_elements_text(x->'phases'))::smallint[], x->>'dose'\n" +
  "from jsonb_array_elements(" + MT + mapJson + MT + "::jsonb) x;\ncommit;\n");
console.log(`rehab_drill_map.sql: ${rows.length} rows`);


// injury_rules.sql: one row per injury with the rules the daily routine needs to adjust workouts midweek
// (gates, be-mindful list, training fine/hold, red flags, see-PT note). Run it through the Supabase connector
// after each build, with rehab_drill_map.sql. Table: public.injury_rules.
const q = (v) => v == null ? "null" : "'" + String(v).replace(/'/g, "''") + "'";
const jq = (v) => q(JSON.stringify(v ?? null)) + "::jsonb";
const ruleRows = data.injuries.map((i) => `(${q(i.id)}, ${q(i.region)}, ${q(i.name)}, ${q(i.status)}, ${i.onset ? q(i.onset) : "null"}, ${i.phase ?? "null"}, ${jq(i.gates ?? [])}, ${jq(i.mindful ?? [])}, ${jq(i.training ?? {})}, ${jq(i.redFlags ?? [])}, ${q(i.seePt)}, now())`);
writeFileSync(join(here, "injury_rules.sql"),
  "insert into public.injury_rules (injury_id, region, name, status, onset, phase, gates, mindful, training, red_flags, see_pt, updated_at) values\n" +
  ruleRows.join(",\n") +
  "\non conflict (injury_id) do update set region = excluded.region, name = excluded.name, status = excluded.status, onset = excluded.onset, phase = excluded.phase, gates = excluded.gates, mindful = excluded.mindful, training = excluded.training, red_flags = excluded.red_flags, see_pt = excluded.see_pt, updated_at = now();\n");
console.log(`injury_rules.sql: ${ruleRows.length} injuries`);
