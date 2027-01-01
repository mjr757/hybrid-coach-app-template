// Local checks for the weekly email: reply parsing, rendering, MIME. Usage: node scripts/test-weekly.mjs <cards.json>
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);
const { build } = createRequire(require.resolve("wrangler/package.json"))("esbuild"); // comes with wrangler
// Bundle the Worker's TypeScript first (esbuild comes with wrangler), so its imports resolve in Node.
const load = async (f) => {
  const { outputFiles } = await build({ entryPoints: [join(here, "../src", f)], bundle: true, write: false, external: ["cloudflare:*"], format: "esm", platform: "node" });
  return import(`data:text/javascript;base64,${Buffer.from(outputFiles[0].contents).toString("base64")}`);
};
const w = await load("weekly.ts"), mail = await load("mail.ts");

let fails = 0;
const check = (name, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) fails++; console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : ` -> ${JSON.stringify(got)}`}`); };
const d = (t) => w.parseReply(t)?.decision ?? null;
check("approve", d("approve"), "approve");
check("Approved!", d("Approved!\n\nOn Sun, Nov 29 Hybrid Coach wrote:\n> plan"), "approve");
check("looks good", d("Looks good"), "approve");
check("yes", d("yes"), "approve");
check("change request", d("Traveling Wed-Thu, hotel gym only"), "changes");
check("approve with note = changes", d("approve but move Friday run to Saturday"), "changes");
check("approve + thanks line = changes", d("approve\nalso swap Tue/Wed"), "changes");
check("quoted only", d("> approve"), null);
// Gmail wraps the quote header onto two lines
check("wrapped header approve", d("Approve\n\nOn Wed, Jan 2, 2030 at 7:00 AM Hybrid Coach <coach@example.com>\nwrote:\n\n> Week 1"), "approve");
check("header wrapped on 3 lines", d("yes\n\nOn Wed, Jan 2, 2030 at 7:00 AM Hybrid Coach\n<coach@example.com>\nwrote:\n> x"), "approve");
check("wrapped header keeps change note", w.parseReply("Swap Tue and Wed\n\nOn Sun, Nov 29, 2026 at 9:00 AM Hybrid Coach <coach@example.com>\nwrote:\n> x")?.note, "Swap Tue and Wed");
check("'On Friday' sentence is not a header", w.parseReply("On Friday I travel\nhotel gym only")?.note, "On Friday I travel\nhotel gym only");
check("note text", w.parseReply("Swap Tue and Wed please\nThanks\n\nOn Sun wrote:\n> x")?.note, "Swap Tue and Wed please\nThanks");
check("week label", w.weekLabel({ week: 2, week_start: "2026-12-07" }), "Week 2 (Dec 7 – Dec 13)");
check("week label pre-cycle", w.weekLabel({ week: 0, week_start: "2026-11-23" }), "Week of Nov 23 – Nov 29");

const cards = JSON.parse(readFileSync(process.argv[2], "utf8").replace(/^﻿/, "")).cards.filter((c) => c.week === 1);
const row = { week_start: "2026-11-30", cycle: 1, week: 1, status: "draft", review_md: "## This week\nNo training data yet.\n\n**Recovery trends**: steady.\n- item one\n- item two", changes: [{ date: "2026-12-01", slot: "Run", after: "Intervals on the bike", why: "bad weather" }], sessions: cards, emailed_at: null, approved_at: null, pushed_at: null, athlete_note: null, created_by: "test" };
const e = w.weeklyEmail(row, { plan: "https://coach.example/plan?w=2026-11-30&s=x", hub: "https://coach.example/app" });
check("subject", e.subject, "Review: Weekly Plan Draft · Week 1 (Nov 30 – Dec 6)");
check("text has 3pm note", e.text.includes("No reply by 3:00pm"), true);
check("html has a separate Approve button", e.html.includes("&amp;do=approve") && e.html.includes(">Approve</a>"), true);
check("html has a separate Request changes button", e.html.includes("&amp;do=changes") && e.html.includes(">Request changes</a>"), true);
check("html links the Hub, not cards or tracker", e.html.includes("https://coach.example/app") && !e.html.includes("Workout cards") && !e.html.includes("Injury tracker"), true);
check("text has both links", e.text.includes("do=approve") && e.text.includes("do=changes"), true);
const ack = w.ackEmail(row, "changes", false);
check("ack names the check times", ack.text.includes("hourly from 10am"), true);
const ce = w.coachEmail(row, "Saw your reply.", "https://coach.example/app");
check("coach email threads under the Sunday email", ce.subject, "Re: Review: Weekly Plan Draft · Week 1 (Nov 30 – Dec 6)");
const { raw } = mail.buildMime("coach@example.com", "Hybrid Coach", { to: "me@example.com", ...e });
check("mime encodes subject", /Subject: =\?UTF-8\?B\?/.test(raw), true);
check("mime has both parts", raw.includes("text/plain") && raw.includes("text/html"), true);
writeFileSync(join(here, "../.preview-weekly-email.html"), e.html);
console.log(fails ? `${fails} failed` : "all passed");
process.exit(fails ? 1 : 0);
