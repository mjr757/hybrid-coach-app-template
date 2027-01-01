// Checks workout_cards/cards.json for text that breaks the Hevy push or a standing rule.
// Run after every build: node workout_cards/check_cards.mjs (exits 1 on a problem).
// 1. Rest is one value per line ("rest 2:30"), never a range: Hevy has one timer per exercise
//    and the converter would take the first number while the note shows the range (a real lesson: one timer, one number).
// 2. Build-up rows carry no rest of their own (the lift's timer covers them; a second rest in the same Hevy note confuses).
// 3. Split jerks and the split-stance press are never per side: the athlete always leads with the same foot (edit the rule to match).
import { readFileSync } from "node:fs";
const { cards } = JSON.parse(readFileSync(new URL("./cards.json", import.meta.url), "utf8"));
const bad = [];
for (const c of cards) for (const [vn, v] of Object.entries(c.v ?? {})) for (const [title, rows] of v.sections) {
  if (/warm|mobility|cool/i.test(title)) continue;
  for (const [name, rx] of rows) {
    const where = `${c.date} ${vn} · ${name} · ${rx}`;
    if (/\brest\s+\d+(:\d\d)?\s*(s\s*)?(-|to)\s*\d/i.test(rx) || /\brest[^·]*\d+\s*-\s*\d+\s*s\b/i.test(rx)) bad.push(`rest range: ${where}`);
    if ((rx.match(/\brest\b/gi) ?? []).length > 1) bad.push(`more than one rest: ${where}`);
    if (/build-up/i.test(name) && /\brest\b/i.test(rx)) bad.push(`rest on a build-up row: ${where}`);
    if (/split jerk|split-stance/i.test(name) && /\d\s*\/\s*\d|each (leg|side)|both sides|per side/i.test(rx)) bad.push(`split jerk per side: ${where}`);
  }
}
if (bad.length) { console.error(bad.join("\n")); console.error(`${bad.length} problem(s)`); process.exit(1); }
console.log(`check_cards: ${cards.length} cards OK`);
