import { S, esc } from "./mail";

/** One row of public.a_scoreboard(p_end): the past 7 days vs. the previous 90 days for one metric. */
export type ScoreRow = {
  sort: number; grp: string; metric: string; label: string; unit: string;
  direction: "higher" | "lower" | "neutral";
  past7: number | null; mean90: number | null; sd90: number | null; pct: number | null; z: number | null;
  range_lo: number | null; range_hi: number | null; verdict: string; tone: "good" | "normal" | "watch" | "bad";
  past_days: number; base_windows: number;
  period_start: string; period_end: string; base_start: string; base_end: string;
};

/** Where the review asks for the scoreboard. If the line is missing, it goes first in the review. */
export const SCOREBOARD_MARKER = "[[scoreboard]]";

const TONE: Record<ScoreRow["tone"], string> = { good: "#1f7a3a", normal: "#374151", watch: "#9a6a00", bad: "#b42318" };
const FC = "font:12px/1.3 Inter,'Segoe UI',Helvetica,Arial,sans-serif;";

const n = (v: number | string | null | undefined) => (v === null || v === undefined ? null : Number(v));

/** A metric's value in its own unit, e.g. "58 ms", "7.3 h", "±39 min". */
function fmt(r: ScoreRow, v: number | null, withUnit = true): string {
  if (v === null || Number.isNaN(v)) return "–";
  switch (r.metric) {
    case "readiness": return `${Math.round(v)}`;
    case "hrv": return `${Math.round(v)}${withUnit ? " ms" : ""}`;
    case "rhr": return `${v.toFixed(1)}${withUnit ? " bpm" : ""}`;
    case "sleep_h": return `${v.toFixed(1)}${withUnit ? " h" : ""}`;
    case "stress_h": return `${v.toFixed(1)}${withUnit ? " h" : ""}`;
    case "bedtime_sd": return `±${Math.round(v)}${withUnit ? " min" : ""}`;
    case "load": return `${Math.round(v)}`;
    default: return `${Math.round(v * 10) / 10}`;
  }
}

function pctText(p: number) { return `${Math.abs(p).toFixed(1)}%`; }

function rangeClause(r: ScoreRow, past: number, lo: number, hi: number): string {
  if (r.metric === "load") return past > hi ? "That is above your usual range." : past < lo ? "That is below your usual range." : "That is still inside your usual range.";
  return past < lo ? "That is below your normal range." : past > hi ? "That is above your normal range." : "That is inside your normal range.";
}

/** The plain-English sentence for one row. Numbers come from the database only. */
export function sentence(r: ScoreRow, note?: string): string {
  const past = n(r.past7), mean = n(r.mean90), p = n(r.pct), lo = n(r.range_lo), hi = n(r.range_hi);
  if (past === null || mean === null || p === null || lo === null || hi === null || r.verdict === "Not enough data") {
    return "Not enough data in the past 7 days to compare.";
  }
  const up = past >= mean;
  const hl = up ? "higher" : "lower";
  const ml = up ? "more" : "less";
  const P = `<strong>${pctText(p)} ${hl}</strong>`;
  const PM = `<strong>${pctText(p)} ${ml}</strong>`;
  const rc = rangeClause(r, past, lo, hi);
  let s: string;
  switch (r.metric) {
    case "readiness": s = `Your readiness averaged ${fmt(r, past)}, ${P} than your 90-day average of ${fmt(r, mean)}. ${rc}`; break;
    case "hrv": s = `Your HRV averaged ${fmt(r, past)}, ${P} than your 90-day average of ${fmt(r, mean)}. ${rc}`; break;
    case "rhr": {
      const sign = r.tone === "good" ? "this is a good sign" : r.tone === "normal" ? "this is about normal" : "this points to extra strain";
      s = `Your resting heart rate averaged ${fmt(r, past)}, ${P} than your 90-day average of ${fmt(r, mean)}. Lower is better, so ${sign}.`;
      break;
    }
    case "sleep_h": {
      const mins = Math.round(Math.abs(past - mean) * 60);
      const extra = mins >= 10 ? ` That is about ${mins} minutes a night ${up ? "extra" : "short"}.` : "";
      s = `You slept ${fmt(r, past, false)} hours a night, ${PM} than your 90-day average of ${fmt(r, mean, false)} hours.${extra} ${rc}`;
      break;
    }
    case "load": s = `Your training load was ${fmt(r, past)}, ${P} than your 90-day weekly average of ${fmt(r, mean)}. ${rc}`; break;
    case "stress_h": s = `You spent ${fmt(r, past, false)} hours a day in high stress, ${PM} than your 90-day average of ${fmt(r, mean, false)} hours. Less is better. ${rc}`; break;
    case "bedtime_sd": s = `Your bedtimes varied by about ${fmt(r, past, false)} minutes, ${PM} than your usual ${fmt(r, mean, false)} minutes. ${rc}`; break;
    default: s = `${esc(r.label)} was ${fmt(r, past)}, ${P} than your 90-day average of ${fmt(r, mean)}. ${rc}`;
  }
  return note ? `${s} ${esc(note)}` : s;
}

/** Ten cells from -2.5 to +2.5 SD (0.5 each). The number always grows left to right, so for lower-is-better
 *  metrics (resting HR, stress, bedtime spread) better is on the left; for the rest better is on the right.
 *  Normal range = cells 3-6; mean = left edge of cell 5. Borders only, so it shows in every mail app. */
function bar(r: ScoreRow): string {
  // a_scoreboard returns z oriented so that positive = better; undo that for lower-is-better metrics.
  const zo = n(r.z);
  const z = zo === null ? null : r.direction === "lower" ? -zo : zo;
  const pos = z === null ? -1 : Math.max(0, Math.min(9, Math.floor((z + 2.5) / 0.5)));
  const color = TONE[r.tone] ?? TONE.normal;
  const cells = Array.from({ length: 10 }, (_, i) => {
    const bg = i >= 3 && i <= 6 ? "#e4e4e4" : "#f6f6f6";
    const border = i === 3 ? "border-left:2px solid #7d8794;" : i === 5 ? "border-left:3px solid #111827;" : "";
    const right = i === 6 ? "border-right:2px solid #7d8794;" : "";
    const dot = i === pos ? `<div style="width:13px;height:13px;border-radius:7px;background:${color};border:2px solid #ffffff;margin:0 auto;"></div>` : "&nbsp;";
    return `<td style="width:10%;height:18px;padding:2px 0;background-color:${bg};${border}${right}text-align:center;vertical-align:middle;">${dot}</td>`;
  }).join("");
  const left = r.direction === "neutral" ? "lighter" : r.direction === "lower" ? "better" : "worse";
  const rightLbl = r.direction === "neutral" ? "heavier" : r.direction === "lower" ? "worse" : "better";
  const lo = n(r.range_lo), hi = n(r.range_hi);
  const range = r.metric === "bedtime_sd" ? `±${Math.round(lo ?? 0)}–${Math.round(hi ?? 0)} min` : `${fmt(r, lo, false)}–${fmt(r, hi)}`;
  return `<table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;border-collapse:collapse;table-layout:fixed;"><tr>${cells}</tr></table>
<table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;border-collapse:collapse;margin-top:2px;"><tr>
<td style="${FC}color:#7d8794;text-align:left;width:22%;vertical-align:top;">${left}</td>
<td style="${FC}color:#374151;text-align:center;vertical-align:top;"><strong style="color:#111827;">mean ${fmt(r, n(r.mean90))}</strong><br><span style="color:#5b6472;">normal ${range}</span></td>
<td style="${FC}color:#7d8794;text-align:right;width:22%;vertical-align:top;">${rightLbl}</td></tr></table>`;
}

function chip(r: ScoreRow): string {
  const p = n(r.pct);
  if (p === null) return "";
  const sign = p > 0 ? "+" : p < 0 ? "−" : "";
  const hint = r.direction === "lower" ? (r.metric === "bedtime_sd" ? " · steadier is better" : r.metric === "stress_h" ? " · less is better" : " · lower is better") : "";
  return `<span style="display:inline-block;margin-left:6px;padding:1px 6px;border:1px solid #bbbbbb;background:#fafafa;${FC}color:#111827;">${sign}${Math.abs(p).toFixed(1)}% vs mean${hint}</span>`;
}

const MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const md = (d: string) => { const x = new Date(`${d}T12:00:00Z`); return `${MON[x.getUTCMonth()]} ${x.getUTCDate()}`; };

/** The scoreboard block for the HTML email. */
export function scoreboardHtml(rows: ScoreRow[], notes: Record<string, string> | null = null): string {
  if (!rows.length) return "";
  const r0 = rows[0]!;
  const sorted = [...rows].sort((a, b) => a.sort - b.sort);
  let grp = "";
  const parts: string[] = [];
  parts.push(`<p style="margin:0 0 4px;${S.p}"><strong>Scoreboard</strong> <span style="${FC}color:#5b6472;">past 7 days (${md(r0.period_start)} – ${md(r0.period_end)}) vs. your previous 90 days · dark line = your mean · shaded = your normal range · dot = past 7 days</span></p>`);
  for (const r of sorted) {
    if (r.grp !== grp) {
      grp = r.grp;
      parts.push(`<p style="margin:16px 0 2px;font:600 12px Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#5b6472;">${esc(grp)}</p>`);
    }
    const color = TONE[r.tone] ?? TONE.normal;
    parts.push(`<div style="padding:10px 0 12px;border-top:1px solid #dfe3e8;">
<p style="margin:0 0 6px;font:15px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#111827;"><strong>${esc(r.label)}:</strong> <strong style="color:${color};">${esc(r.verdict)}</strong>${chip(r)}</p>
<p style="margin:0 0 8px;font:15px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#374151;">${sentence(r, notes?.[r.metric])}</p>
${r.verdict === "Not enough data" ? "" : bar(r)}</div>`);
  }
  return parts.join("\n");
}

/** The scoreboard for the plain-text email. */
export function scoreboardText(rows: ScoreRow[], notes: Record<string, string> | null = null): string {
  if (!rows.length) return "";
  const r0 = rows[0]!;
  const lines = [`SCOREBOARD (past 7 days ${md(r0.period_start)} – ${md(r0.period_end)} vs. your previous 90 days)`];
  for (const r of [...rows].sort((a, b) => a.sort - b.sort)) {
    const p = n(r.pct);
    const pc = p === null ? "" : ` (${p > 0 ? "+" : p < 0 ? "−" : ""}${Math.abs(p).toFixed(1)}% vs mean)`;
    lines.push(`- ${r.label}: ${r.verdict}${pc}. ${sentence(r, notes?.[r.metric]).replace(/<[^>]+>/g, "")}`);
  }
  return lines.join("\n");
}
