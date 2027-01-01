// Builds every workout card from the cycle plan: workout_cards/cards.json, workout_cards/<year>/YYYY-MM-DD.md, and the data
// between /*DATA_START*/ and /*DATA_END*/ in workout_cards/cards_page.html.
// Usage: node workout_cards/build_cards.mjs [programming/cycle01_plan.json]
import { readFileSync, writeFileSync, mkdirSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const planPath = process.argv[2] || "programming/cycle01_plan.json";
const P = JSON.parse(readFileSync(join(root, planPath), "utf8").replace(/^﻿/, ""));
const dot = "·", nd = "–";
const cap = Number(P.homeCap);
const dayKeys = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"];
let sets = 3, sun = "", maxTok = 0;

const isObj = (o) => o !== null && typeof o === "object" && !Array.isArray(o);
const has = (o, n) => isObj(o) && Object.prototype.hasOwnProperty.call(o, n);
const str = (v) => (v === null || v === undefined ? "" : String(v));
const truthy = (v) => !(v === null || v === undefined || v === "" || v === false || v === 0);
function pick(v, i) {
  if (Array.isArray(v)) { if (v.length === 0) return null; return v[Math.min(i, v.length - 1)]; }
  return v === undefined ? null : v;
}
const num = (k, pct) => Math.floor(Number(P.est[k]) * pct / 100 / 5) * 5;
function load(k, pct) {
  if (k === "pu") { const a = Math.floor((Number(P.est.pu) * pct / 100 - Number(P.est.bw)) / 5) * 5; return a <= 0 ? "bodyweight" : `+${a} lb`; }
  return `~${num(k, pct)} lb`;
}
function expand(s) {
  if (s === null || s === undefined) return null;
  s = String(s).split("{sets}").join(String(sets)).split("{sun}").join(String(sun));
  return s.replace(/\{(\w+):([\d.]+)\}/g, (_, k, p) => {
    const pc = parseFloat(p);
    if (["bs", "dl", "fs"].includes(k)) { const n = num(k, pc); if (n > maxTok) maxTok = n; }
    return load(k, pc);
  });
}
const merge = (item, ov) => Object.assign({}, item, ov || {});
const row = (a, b) => [str(a), str(b)];

function renderItem(it, i, variant) {
  maxTok = 0; let capNum = 0;
  const ex = expand(pick(it.ex, i));
  const k = str(it.k);
  let s = null; if (has(it, "s") && it.s !== null) s = pick(it.s, i);
  let main;
  if (s !== null && Array.isArray(s)) {
    const pct = Number(s[2]);
    main = `${s[0]} x ${s[1]} @ ${pct}% of ${P.names[k]} 1RM (${load(k, pct)})`;
    if (["bs", "dl", "fs"].includes(k)) capNum = num(k, pct);
  } else if (s !== null) main = expand(s);
  else main = expand(pick(it.rx, i));
  if (maxTok > capNum) capNum = maxTok;
  const parts = [];
  if (truthy(main)) parts.push(main);
  const rpe = pick(it.rpe, i); if (truthy(rpe) && String(rpe).toLowerCase() !== "see sets") parts.push(`RPE ${rpe}`);
  const t = pick(it.tempo, i); if (truthy(t)) parts.push(`tempo ${t}`);
  const r = pick(it.rest, i); if (truthy(r)) { if (/^no rest/i.test(String(r))) parts.push(String(r)); else parts.push(`rest ${r}`); }
  const n = expand(pick(it.note, i)); if (truthy(n)) parts.push(n);
  if (variant === "home" && capNum > cap) parts.push(`above the ${cap} lb home cap: do it at the gym, or use ${cap} lb with a 3 s pause`);
  return row(ex, parts.join(` ${dot} `));
}
const inWeeks = (o, w) => (o.weeks || []).map((x) => parseInt(x, 10)).includes(w);

function secRows(sec, i, w, variant) {
  let items;
  if (has(sec, "ref")) { const [a, b] = sec.ref.split("."); items = P.acc[a][b]; } else items = sec.items;
  const rows = [];
  for (const it of items || []) {
    if (has(it, "weeks") && !inWeeks(it, w)) continue;
    if (has(it, "only") && it.only !== variant) continue;
    let m = merge(it, has(it, variant) ? it[variant] : null);
    if (variant === "gym" && has(sec, "gym")) {
      const key = str(pick(it.ex, i));
      if (has(sec.gym, key)) m = merge(m, sec.gym[key]);
    }
    rows.push(renderItem(m, i, variant));
  }
  return rows;
}
// A warm-up or mobility row may carry a third element: the weeks it applies to (e.g. [1] or [2,3,...]); no third element = every week.
const rowsFrom = (arr, w) => (arr || []).filter((r) => !Array.isArray(r[2]) || r[2].map((x) => parseInt(x, 10)).includes(w)).map((r) => row(r[0], r[1]));
const secOut = (t, rows, why) => [t, rows, why === undefined ? null : why];

const ymd = (d) => d.toISOString().slice(0, 10);
const addDays = (d, n) => new Date(d.getTime() + n * 86400000);
const MON = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
const DOW = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const md = (d) => `${MON[d.getUTCMonth()].slice(0, 3)} ${d.getUTCDate()}`;
const rng = (a, b, year) => `${md(a)} ${nd} ${md(b)}` + (year ? `, ${b.getUTCFullYear()}` : "");
const start = new Date(P.meta.start + "T00:00:00Z");

const cards = [], weeks = [];
for (const wk of P.weeks) {
  const w = parseInt(wk.w, 10), b = P.blocks[wk.block];
  let i = 0; const bw = (b.weeks || []).map((x) => parseInt(x, 10)); bw.forEach((x, idx) => { if (x === w) i = idx; });
  sets = parseInt(wk.sets, 10); sun = str(wk.sun);
  const ws = addDays(start, 7 * (w - 1)), we = addDays(ws, 6);
  weeks.push({ week: w, range: rng(ws, we, true), start: ymd(ws), end: ymd(we), phase: `${wk.phase} phase`, theme: wk.theme ?? null, why: wk.why ?? null, draft: !!wk.draft });
  for (let d = 0; d < 7; d++) {
    const dk = dayKeys[d], base = P.days[dk], date = ymd(addDays(ws, d));
    const card = { id: date, date, week: w, name: base.name ?? null, draft: !!wk.draft };
    if (has(base, "static") && !has(b.days, dk)) {
      const st = base.static; card.loc = base.loc ?? null; card.purpose = st.purpose ?? null; card.why = st.why ?? null;
      const secs = st.sections.map((sec) => secOut(sec.t, secRows(sec, 0, w, "home"), sec.why));
      card.v = { home: { min: base.min ?? null, sections: secs } };
    } else {
      const bd = b.days[dk];
      card.loc = has(bd, "loc") ? pick(bd.loc, i) : (base.loc ?? null);
      card.purpose = expand(pick(bd.purpose, i)); card.why = pick(bd.why, i);
      if (has(bd, "name")) card.name = bd.name;
      if (has(bd, "alt")) card.alt = bd.alt;
      const min = has(bd, "min") ? pick(bd.min, i) : (base.min ?? null);
      const minGym = has(bd, "minGym") ? bd.minGym : has(bd, "min") ? min : has(base, "minGym") ? base.minGym : min;
      const v = {};
      const vars = has(bd, "variants") ? [].concat(bd.variants) : ["home", "gym"];
      for (const variant of vars) {
        const secs = [];
        let warm = base.warm; if (variant === "gym" && has(bd, "warmGym")) warm = bd.warmGym; else if (has(bd, "warm")) warm = bd.warm;
        const warmWhy = has(bd, "warmWhy") ? bd.warmWhy : base.warmWhy;
        if (truthy(warm) && warm.length !== 0) secs.push(secOut("Warm-up", rowsFrom(warm, w), warmWhy));
        for (const sec of bd.sections) {
          if (has(sec, "weeks") && !inWeeks(sec, w)) continue;
          if (has(sec, "only") && sec.only !== variant) continue;
          const rows = secRows(sec, i, w, variant);
          if (rows.length === 0) continue;
          const why = has(sec, "why") ? pick(sec.why, i) : has(sec, "ref") ? P.accWhy[dk] : "";
          secs.push(secOut(sec.t, rows, why));
        }
        let mob = base.mob; if (variant === "gym" && has(bd, "mobGym")) mob = bd.mobGym; else if (has(bd, "mob")) mob = bd.mob;
        const mobWhy = has(bd, "mobWhy") ? bd.mobWhy : "Optional. Targets the areas today's session loaded most.";
        if (truthy(mob) && mob.length !== 0) secs.push(secOut("Post-workout mobility", rowsFrom(mob, w), mobWhy));
        v[variant] = { min: variant === "gym" ? minGym : min, sections: secs };
      }
      card.v = v;
    }
    cards.push(card);
  }
}

const phases = P.phases.map((ph) => {
  const pw = ph.weeks.map((x) => parseInt(x, 10));
  const a = addDays(start, 7 * (pw[0] - 1)), z = addDays(start, 7 * (pw[pw.length - 1] - 1) + 6);
  const wl = pw.length > 1 ? `weeks ${pw[0]}-${pw[pw.length - 1]}` : `week ${pw[0]}`;
  const rows = pw.map((x) => {
    const wo = weeks.find((q) => q.week === x); const s0 = addDays(start, 7 * (x - 1));
    return [`Wk ${x} ${dot} ${rng(s0, addDays(s0, 6), false)}`, wo ? wo.theme : null, x];
  });
  return { label: `${ph.name} ${dot} ${wl} ${dot} ${rng(a, z, false)}`, why: ph.why ?? null, rows };
});
const data = { cycle: { range: P.meta.range.split(" - ").join(` ${nd} `), why: [].concat(P.cycleWhy), phases }, weeks, cards };
const json = JSON.stringify(data);
writeFileSync(join(root, "workout_cards/cards.json"), json);

const line = (r) => `- ${r[0]}${truthy(r[1]) ? ` ${dot} ${r[1]}` : ""}`;
for (const c of cards) {
  const d = new Date(c.date + "T00:00:00Z");
  const wo = weeks.find((q) => q.week === c.week);
  const L = [];
  L.push(`**${DOW[d.getUTCDay()]}, ${MON[d.getUTCMonth()]} ${d.getUTCDate()}, ${d.getUTCFullYear()}**${c.draft ? " (DRAFT: loads use pre-test estimates)" : ""}`);
  L.push(`Cycle ${P.meta.cycle} ${dot} ${c.week === 0 ? "Intro week" : `Week ${c.week} of ${P.meta.weeks}`} (${wo.range}) ${dot} ${wo.phase}`);
  const h = c.v.home, g = c.v.gym;
  const time = g ? `home ${h.min} min / ${c.alt ? String(c.alt).toLowerCase() : "gym"} ${g.min} min` : `${h.min} min`;
  L.push(`Location: ${c.loc} ${dot} Gym/home swap ready: ${g ? "yes" : "no"} ${dot} Estimated time: ${time}`);
  L.push("", `**${c.name}**`, `Purpose: ${str(c.purpose)}`, `Why this session: ${str(c.why)}`, "");
  for (const s of h.sections) {
    L.push(`### ${s[0]}`); if (truthy(s[2])) L.push(`_Why: ${s[2]}_`);
    for (const r of s[1]) L.push(line(r));
    L.push("");
  }
  if (g) {
    const diff = g.sections.filter((gs) => {
      const hs = h.sections.find((x) => String(x[0]).toLowerCase() === String(gs[0]).toLowerCase());
      return !hs || JSON.stringify(hs[1]) !== JSON.stringify(gs[1]);
    });
    if (diff.length > 0) {
      const alt = c.alt ? String(c.alt) : "Gym";
      L.push(`## ${alt} version (sections that differ from home)`);
      for (const s of diff) { L.push(`### ${s[0]} (${alt.toLowerCase()})`); for (const r of s[1]) L.push(line(r)); L.push(""); }
    }
  }
  if (c.loc !== "Rest") {
    L.push("### Your feedback");
    for (const t of ["Session RPE (1-10): __", "Energy before / after (1-5): __ / __", "Body flags: No body flags today | {region} {0-10}", `Food before: {fasted | snack | meal} ${dot} last ate {today | yesterday} {h:mm}`, "Location: {home | gym | hotel}", "Start time: {h:mm}", "Notes (optional, top sets welcome): __"]) L.push(`- ${t}`);
    L.push("");
  }
  const dir = join(root, "workout_cards", String(d.getUTCFullYear()));
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, `${c.date}.md`), L.join("\n"));
}

const page = join(root, "workout_cards/cards_page.html");
let html = readFileSync(page, "utf8");
const m1 = "/*DATA_START*/", m2 = "/*DATA_END*/";
const p1 = html.indexOf(m1), p2 = html.indexOf(m2);
if (p1 < 0 || p2 < p1) throw new Error("Data markers not found in cards_page.html");
html = html.slice(0, p1 + m1.length) + json + html.slice(p2);
writeFileSync(page, html);
console.log(`Built ${cards.length} cards across ${weeks.length} weeks; page data ${Math.round(json.length / 1024)} KB`);
