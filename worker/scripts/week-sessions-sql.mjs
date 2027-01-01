// Usage: node week_sql.mjs <cards.json> <week> <week_start> <out.sql>
// Writes an upsert of that week's cards into public.weekly_plans.sessions.
import { readFileSync, writeFileSync } from "node:fs";

const [, , cardsPath, weekArg, weekStart, outPath] = process.argv;
const data = JSON.parse(readFileSync(cardsPath, "utf8").replace(/^﻿/, ""));
const week = Number(weekArg);
const cards = data.cards.filter((c) => c.week === week);
const json = JSON.stringify(cards);
if (json.includes("$cards$")) throw new Error("delimiter clash");
const sql = `insert into weekly_plans (week_start, cycle, week, status, sessions, created_by, updated_at)
values (date '${weekStart}', 1, ${week}, 'draft', $cards$${json}$cards$::jsonb, 'session', now())
on conflict (week_start) do update set sessions = excluded.sessions, cycle = 1, week = ${week}, updated_at = now()
returning week_start, week, jsonb_array_length(sessions) as days;`;
writeFileSync(outPath, sql);
console.log(`week ${week}: ${cards.length} cards, ${sql.length} bytes -> ${outPath}`);
