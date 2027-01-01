// Usage: node test_routine.mjs <routine.ts> <cards.json> <week>
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [, , mod, cardsPath, weekArg] = process.argv;
const { buildRoutines } = await import(pathToFileURL(mod).href);
const data = JSON.parse(readFileSync(cardsPath, "utf8").replace(/^﻿/, ""));
const week = Number(weekArg);
// Fake map: everything mapped except known note rows.
const map = { get: (n) => ({ plan_name: n, hevy_template_id: "X", unilateral: false, skip: /^home cap$/i.test(n) }) };
const LB = 2.2046226;
for (const card of data.cards.filter((c) => c.week === week)) {
  for (const r of buildRoutines(card, map)) {
    console.log(`\n== ${r.title}`);
    for (const e of r.exercises) {
      const s = e.sets;
      const fmt = (x) => `${x.type === "warmup" ? "w:" : ""}${x.weight_kg ? Math.round(x.weight_kg * LB) + "lb " : ""}${x.reps ?? ""}${x.rep_range ? "-" + x.rep_range.end : ""}${x.duration_seconds ? x.duration_seconds + "s" : ""}${x.distance_meters ? x.distance_meters + "m" : ""}`;
      console.log(`  ${e.superset_id !== null ? "ss" + e.superset_id + " " : ""}${e.plan_name} | ${s.length} sets [${s.map(fmt).join(", ")}] rest ${e.rest_seconds ?? "-"}`);
    }
    const n = r.notes.split("\n").filter((l) => l.startsWith("Home cap") || l.startsWith("Not in"));
    if (n.length) console.log("  notes:", n.join(" | "));
  }
}
