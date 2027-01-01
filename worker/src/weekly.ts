import type { Card } from "./routine";
import { S, esc, mdToHtml, shell } from "./mail";
import { SCOREBOARD_MARKER, type ScoreRow, scoreboardHtml, scoreboardText } from "./scoreboard";
import { addDays } from "./util";

export type WeekRow = {
  week_start: string; cycle: number | null; week: number | null; status: string; review_md: string | null;
  changes: { date?: string; slot?: string; before?: string; after?: string; why?: string }[] | null;
  sessions: Card[] | null; emailed_at: string | null; approved_at: string | null; pushed_at: string | null;
  athlete_note: string | null; created_by: string | null;
  scoreboard_notes?: Record<string, string> | null;
};

/** The review with the scoreboard placed at the [[scoreboard]] line (or first, when the review has no such line). */
function reviewParts(row: WeekRow, board: ScoreRow[]) {
  const review = row.review_md?.trim() ?? "";
  const notes = row.scoreboard_notes ?? null;
  const html = board.length ? scoreboardHtml(board, notes) : "";
  const text = board.length ? scoreboardText(board, notes) : "";
  if (!review) return { html: html || null, text: text || null };
  const hasMarker = review.split("\n").some((l) => l.trim() === SCOREBOARD_MARKER);
  let reviewHtml = mdToHtml(review);
  let reviewText = review;
  if (hasMarker) {
    reviewHtml = reviewHtml.replace(new RegExp(`<p style="[^"]*">${SCOREBOARD_MARKER.replace(/[[\]]/g, "\\$&")}</p>`), html);
    reviewText = review.split("\n").map((l) => (l.trim() === SCOREBOARD_MARKER ? text : l)).join("\n");
  } else if (html) {
    reviewHtml = `${html}\n${reviewHtml}`;
    reviewText = `${text}\n\n${review}`;
  }
  return { html: reviewHtml, text: reviewText };
}

const MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const DOW = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const md = (d: string) => { const x = new Date(`${d}T12:00:00Z`); return `${MON[x.getUTCMonth()]} ${x.getUTCDate()}`; };
export const dayName = (d: string) => DOW[new Date(`${d}T12:00:00Z`).getUTCDay()]!;
export const dayLabel = (d: string) => `${dayName(d)}, ${md(d)}`;

export function weekLabel(row: Pick<WeekRow, "week" | "week_start">): string {
  const range = `${md(row.week_start)} – ${md(addDays(row.week_start, 6))}`;
  return row.week && row.week > 0 ? `Week ${row.week} (${range})` : `Week of ${range}`;
}

/** Signature for the Approve page link: HMAC-SHA256(secret, week_start), base64url, 32 chars. */
export async function linkSig(secret: string, weekStart: string): Promise<string> {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`plan:${weekStart}`)));
  return btoa(String.fromCharCode(...mac)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "").slice(0, 32);
}

function sessionLines(cards: Card[]) {
  return [...cards].sort((a, b) => a.date.localeCompare(b.date)).map((c) => {
    const rest = /rest/i.test(c.loc);
    const min = c.v?.home?.min ?? c.v?.gym?.min;
    const meta = rest ? "Rest" : `${c.loc}${min ? ` · about ${min} min` : ""}`;
    return { day: dayLabel(c.date), name: c.name, meta, purpose: c.purpose ?? "" };
  });
}

/** The Sunday 9am email. */
export function weeklyEmail(row: WeekRow, links: { plan: string; hub: string }, board: ScoreRow[] = []) {
  const label = weekLabel(row);
  const rv = reviewParts(row, board);
  const subject = `Review: Weekly Plan Draft · ${label}`;
  const sessions = sessionLines(row.sessions ?? []);
  const changes = (row.changes ?? []).filter((c) => c && (c.after || c.why));
  const pushed = !!row.pushed_at;
  const needsYou = row.status === "changes_requested" && !row.athlete_note;

  const text = [
    `${label}${row.cycle ? ` · Cycle ${row.cycle}` : ""}`,
    "",
    rv.text || "No Saturday review this week. This is the plan as written.",
    "",
    changes.length ? "CHANGES" : "CHANGES: none, plan as written.",
    ...changes.map((c) => `- ${c.date ? dayLabel(c.date) + ": " : ""}${c.slot ? c.slot + ": " : ""}${c.after ?? ""}${c.why ? ` (${c.why})` : ""}`),
    "",
    "THE WEEK",
    ...sessions.map((s) => `- ${s.day}: ${s.name} · ${s.meta}`),
    "",
    ...(pushed ? ["This week is already in Hevy."] : [`Approve: ${links.plan}&do=approve`, `Request changes: ${links.plan}&do=changes`]),
    "Or reply to this email: \"approve\", or write what you want changed. Replies are read hourly from 10am until the 3pm push.",
    pushed ? "" : "No reply by 3:00pm: the plan goes to Hevy as written.",
    "",
    `Hub: ${links.hub}`,
  ].join("\n");

  const html = shell(
    `<p style="${S.kicker}">Weekly plan draft${row.cycle ? ` · Cycle ${row.cycle}` : ""}</p>
<p style="${S.title}">${esc(label)}</p>
${needsYou ? `<p style="${S.note}"><strong>Needs your approval:</strong> the review proposes a bigger change. It is not in the plan until you approve it in a session.</p>` : ""}
<p style="${S.h3}">Review</p>
${rv.html ?? `<p style="${S.p}">No Saturday review this week. This is the plan as written.</p>`}
<p style="${S.h3}">Changes</p>
${changes.length ? `<ul style="${S.list}">${changes.map((c) => `<li style="${S.li}">${c.date ? `<strong>${esc(dayLabel(c.date))}</strong> · ` : ""}${c.slot ? esc(c.slot) + ": " : ""}${esc(c.after ?? "")}${c.why ? ` <span style="${S.muted}">${esc(c.why)}</span>` : ""}</li>`).join("")}</ul>` : `<p style="${S.p}">None. Plan as written.</p>`}
<p style="${S.h3}">The week</p>
${sessions.map((s) => `<div style="${S.row}"><strong>${esc(s.day)}</strong> · ${esc(s.name)}<br><span style="${S.muted}">${esc(s.meta)}${s.purpose ? ` · ${esc(s.purpose)}` : ""}</span></div>`).join("")}
<div style="margin-top:20px">
${pushed ? `<p style="${S.p}">This week is already in Hevy.</p>` : `<a href="${links.plan}&amp;do=approve" style="${S.btn}">Approve</a><a href="${links.plan}&amp;do=changes" style="${S.btn2}">Request changes</a>`}<a href="${links.hub}" style="${S.btn2}">Open the Hub</a>
</div>`,
    `${pushed ? "" : "No reply by 3:00pm: the plan goes to Hevy as written. "}Reply <strong>approve</strong>, or write what you want changed; replies are read hourly from 10am until the 3:00pm push.`,
  );
  return { subject, text, html };
}

/** "Update: Programming Change" email. */
export function changeEmail(date: string, summary: string, hubUrl: string) {
  const subject = `Update: Programming Change · ${dayLabel(date)}`;
  const text = `${dayLabel(date)}\n\n${summary}\n\nHevy has the updated routine.\nHub: ${hubUrl}`;
  const html = shell(
    `<p style="${S.kicker}">Programming change</p><p style="${S.title}">${esc(dayLabel(date))}</p>${mdToHtml(summary)}
<p style="${S.p}">Hevy has the updated routine.</p><a href="${hubUrl}" style="${S.btn2}">Open the Hub</a>`,
    "Alerts only come for programming changes.",
  );
  return { subject, text, html };
}

/** Short confirmation after a reply or a button on the plan page. */
export function ackEmail(row: WeekRow, decision: "approve" | "changes", pushedNow: boolean) {
  const label = weekLabel(row);
  const lines = decision === "approve"
    ? [pushedNow ? `Approved. ${label} is in Hevy now.` : `Approved. ${label} was already in Hevy.`]
    : [`Got your reply for ${label}. Claude picks it up at the next Sunday check (hourly from 10am until the 3pm push), acts on it then, and emails you what changed.`,
       "If a change isn't in by 3:00pm, the plan goes to Hevy so Monday is ready, and the change follows as an update."];
  return {
    subject: `Re: Review: Weekly Plan Draft · ${label}`,
    text: lines.join("\n\n"),
    html: shell(lines.map((l) => `<p style="${S.p}">${esc(l)}</p>`).join(""), "Hybrid Coach"),
  };
}

/** Read a reply: the first line decides. "approve", "yes", "looks good"... = approve; anything else = changes. */
export function parseReply(body: string): { decision: "approve" | "changes"; note: string } | null {
  const own: string[] = [];
  const lines = body.replace(/\r/g, "").split("\n");
  // The quote header ("On Wed, Jan 2, 2030 at 7:00 AM Hybrid Coach <coach@…> wrote:") is often wrapped
  // onto 2-3 lines by the mail app, so join a line starting with "On " with up to two following lines.
  const quoteHeaderAt = (i: number) => {
    if (/^On .+wrote:\s*$/.test(lines[i]!)) return true; // one line, as before
    if (!/^On\s/.test(lines[i]!)) return false;
    for (let k = i + 1; k < Math.min(lines.length, i + 3); k++) {
      const joined = lines.slice(i, k + 1).map((l) => l.trim()).join(" ");
      // Wrapped: needs a date or time in it, so a sentence like "On Friday I travel" plus a later line isn't cut.
      if (/^On\s.+\swrote:\s*$/.test(joined) && /\d/.test(joined)) return true;
    }
    return false;
  };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!;
    if (/^>/.test(line) || quoteHeaderAt(i) || /^-{2,}\s*Original Message/i.test(line) || /^From:\s/.test(line)) break;
    own.push(line);
  }
  const note = own.join("\n").trim().slice(0, 4000);
  if (!note) return null;
  const first = note.split("\n").find((l) => l.trim())!.trim();
  // Only a plain approval approves; "approve but move Friday" is a change request (the note keeps the words).
  const onlyLine = note.split("\n").filter((l) => l.trim()).length === 1;
  const approve = onlyLine && /^(approve[ds]?|approved|yes|y|ok|okay|looks good|lgtm|good to go|go|sounds good|👍)[\s.!]*$/iu.test(first);
  return { decision: approve ? "approve" : "changes", note };
}

/** Claude's own email about a reply (job "coach_email"): threaded under the Sunday email. Markdown body. */
export function coachEmail(row: WeekRow, body: string, hubUrl: string) {
  const label = weekLabel(row);
  return {
    subject: `Re: Review: Weekly Plan Draft · ${label}`,
    text: `${body}\n\nHub: ${hubUrl}`,
    html: shell(`${mdToHtml(body)}<a href="${hubUrl}" style="${S.btn2}">Open the Hub</a>`, "Hybrid Coach"),
  };
}
