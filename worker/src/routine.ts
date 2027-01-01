/**
 * Turns a workout card (from workout_cards/cards.json in the coaching repo) into Hevy routines.
 * Structured fields (sets, reps, load, time, distance, rest, supersets) are parsed from the card text;
 * the full prescription is always copied into the exercise notes so nothing is lost.
 */

export type CardRow = [string, string];
export type CardSection = [string, CardRow[], string | null];
export type Card = {
  date: string; week: number; name: string; loc: string; purpose?: string; draft?: boolean;
  /** Label for the second version when it isn't the usual gym (e.g. "Hotel"). */
  alt?: string;
  v: { home?: { min?: number; sections: CardSection[] }; gym?: { min?: number; sections: CardSection[] } };
};
export type MapEntry = { plan_name: string; hevy_template_id: string | null; unilateral: boolean; skip: boolean };
export type PlannedSet = {
  type: "warmup" | "normal"; weight_kg: number | null; reps: number | null;
  distance_meters: number | null; duration_seconds: number | null; rep_range: { start: number; end: number } | null;
};
export type PlannedExercise = {
  plan_name: string; exercise_template_id: string | null; superset_id: number | null;
  rest_seconds: number | null; notes: string; sets: PlannedSet[];
};
export type PlannedRoutine = { variant: "home" | "gym"; title: string; notes: string; exercises: PlannedExercise[]; unmapped: string[] };

const SKIP_SECTIONS = /^your feedback/i;
const WARMUP_SECTION = /^warm-?up/i;
const COOLDOWN_SECTION = /^post-workout mobility/i;

/**
 * Warm-up and cool-down rows become one Hevy item each. The drill list is in the row name, so it
 * goes into the notes; the item itself is one of five generic exercises (keys in exercise_map).
 */
export function warmupKey(sectionTitle: string, rowName: string): string {
  if (COOLDOWN_SECTION.test(sectionTitle)) return "Cool-down mobility";
  if (/^neck routine/i.test(rowName)) return "Warm-up: neck routine";
  if (/^empty bar/i.test(rowName)) return "Warm-up: empty bar drills";
  if (/\b(cal|bike|row|run|jog|push-up|pull-apart|swing|walk|bridge|thrust|press|face pull)\b/i.test(rowName)) return "Warm-up: circuit";
  return "Warm-up: mobility";
}

/** "2 rounds, ~5 min" -> 2 sets of 150 s; "3 min" -> 1 set of 180 s; "2 sets" -> 2 sets. */
export function parseWarmupDose(rx: string): { sets: number; seconds: number | null } {
  const n = Number(rx.match(/(\d+)\s*(?:rounds?|sets?)\b/i)?.[1] ?? 1);
  const min = rx.match(/~?\s*(\d+)(?:\s*-\s*(\d+))?\s*min\b/i);
  const total = min ? Number(min[2] ?? min[1]) * 60 : null;
  return { sets: Math.min(Math.max(n, 1), 6), seconds: total !== null ? Math.round(total / Math.max(n, 1)) : null };
}
const LB_TO_KG = 1 / 2.2046226;
const DAY = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

/** Card row name without the A1/B2 superset prefix. */
export function planName(raw: string): { name: string; group: string | null } {
  // Superset labels are A1-A4, B1-B4, ... ; "C2 bike" is the Concept2 bike, not superset C2.
  const m = raw.match(/^([A-Z])([1-4])\s+(?!bike\b)(.*)$/);
  return m ? { name: m[3]!.trim(), group: m[1]! } : { name: raw.trim(), group: null };
}

export function parseRest(rx: string): number | null {
  const m = rx.match(/rest\s+(\d+):(\d{2})/i);
  if (m) return Number(m[1]) * 60 + Number(m[2]);
  const s = rx.match(/rest\s+(\d+)\s*s\b/i);
  if (s) return Number(s[1]);
  if (/no rest/i.test(rx)) return 0;
  return null;
}

/** First load in pounds: "~135-155 lb" -> 135, "+25 lb" / "~+40-55 lb added" -> 25 / 40, "(~250 lb)" -> 250. */
export function parseLoadLb(rx: string): number | null {
  if (/@\s*(?:the\s+)?(?:empty\s+)?bar\b/i.test(rx)) return 45; // "@ bar to 75 lb": start with the empty bar
  const m = rx.match(/[~+]*\s*(\d{2,3})(?:\s*(?:-|to)\s*[~+]*\d{2,3})?\s*lb\b/i);
  return m ? Number(m[1]) : null;
}

type Dose = { sets: number; reps: number | null; repEnd: number | null; seconds: number | null; meters: number | null };
const WORD_REPS: Record<string, number> = { single: 1, double: 2, triple: 3 };

/** Sets x reps / time / distance. Returns null when the text has no recognizable dose. */
export function parseDose(rx: string): Dose | null {
  const d = (sets: number, reps: number | null, extra: Partial<Dose> = {}): Dose =>
    ({ sets, reps, repEnd: null, seconds: null, meters: null, ...extra });
  let m: RegExpMatchArray | null;
  // Leading "N x ..." first ("2 x 2 @ 85% of the top single" is 2 sets of 2, not a single).
  // Sets are kept to 1-15 so loads like "95 x3" are never read as sets.
  const lead = rx.match(/^\s*(\d{1,2})\s*x\s*(.*)$/i);
  if (lead && Number(lead[1]) <= 15) {
    const sets = Number(lead[1]);
    const rest = lead[2]!;
    if ((m = rest.match(/^(\d+)\s*(yd|m)\b/i))) return d(sets, null, { meters: Math.round(Number(m[1]) * (m[2]!.toLowerCase() === "yd" ? 0.9144 : 1)) });
    if ((m = rest.match(/^(\d+)\s*s\b/i))) return d(sets, null, { seconds: Number(m[1]) });
    if ((m = rest.match(/^(\d+):(\d{2})\b/))) return d(sets, null, { seconds: Number(m[1]) * 60 + Number(m[2]) });
    if ((m = rest.match(/^(\d+)(?:\s*-\s*(\d+))?/))) return d(sets, Number(m[1]), { repEnd: m[2] ? Number(m[2]) : null });
  }
  // Top sets: "Build to a top set of 5", "Build to a smooth triple", "top single".
  if ((m = rx.match(/top set of (\d+)/i))) return d(1, Number(m[1]));
  if ((m = rx.match(/\b(?:top|smooth|heavy)\s+(single|double|triple)\b/i))) return d(1, WORD_REPS[m[1]!.toLowerCase()]!);
  if ((m = rx.match(/^\s*(?:(?:build|work) up to |build to )?(?:a\s+)?(single|double|triple)\b/i))) return d(1, WORD_REPS[m[1]!.toLowerCase()]!);
  // EMOM: "EMOM 6: 2 reps @ ...", "EMOM 6: 2 + 2 @ ..."
  if ((m = rx.match(/EMOM\s+(\d+)\s*:\s*(\d+)/i))) return d(Number(m[1]), Number(m[2]));
  // A single attempt or timed block: "~325 lb" (attempts), "10 min".
  if ((m = rx.match(/^\s*(\d+)\s*min\b/i))) return d(1, null, { seconds: Number(m[1]) * 60 });
  return null;
}

/** "bar x10, 135 x5, ~175 lb x5, bodyweight x5, +25 x3" -> warm-up sets (pounds; added load for pull-ups). */
export function parseBuildUp(rx: string): PlannedSet[] {
  const out: PlannedSet[] = [];
  for (const m of rx.matchAll(/\b(bar|bodyweight|[~+]*\s*\d{2,3})(?:\s*lb)?\s*x\s*(\d+)/gi)) {
    const tok = m[1]!.toLowerCase();
    const lb = tok === "bar" ? 45 : tok === "bodyweight" ? null : Number(tok.replace(/[^\d]/g, ""));
    out.push({ type: "warmup", weight_kg: lb === null ? null : round(lb * LB_TO_KG), reps: Number(m[2]), distance_meters: null, duration_seconds: null, rep_range: null });
  }
  return out;
}

const roundTo5 = (lb: number) => Math.round(lb / 5) * 5;

function round(kg: number) {
  return Math.round(kg * 10000) / 10000;
}

export function buildRoutines(card: Card, map: Map<string, MapEntry>): PlannedRoutine[] {
  if (/rest/i.test(card.loc) || !card.v) return [];
  // Push every version the card has (home and gym when both exist, e.g. "Either" or "Gym preferred").
  const variants: ("home" | "gym")[] =
    card.v.home && card.v.gym ? ["home", "gym"] : card.v.gym ? ["gym"] : ["home"];
  const d = new Date(`${card.date}T12:00:00Z`);
  const label = `W${card.week} ${DAY[d.getUTCDay()]} ${card.date.slice(5).replace("-", "/")}`;

  return variants.map((variant) => {
    const v = card.v[variant] ?? card.v.home!;
    const altLabel = card.alt?.trim() || "Gym";
    const exercises: PlannedExercise[] = [];
    const unmapped: string[] = [];
    const noteLines: string[] = [];
    const groups = new Map<string, number>();

    let lastTopLb: number | null = null; // expected top-set load of the most recent main lift
    for (const [title, rows] of v.sections) {
      if (SKIP_SECTIONS.test(title)) continue;
      for (const [rawName, rx] of rows) {
        const groupKey = (g: string) => `${title}|${g}`; // A1/A2 labels restart in each section
        // Warm-up and cool-down rows: a generic item with the drills in the notes.
        if (WARMUP_SECTION.test(title) || COOLDOWN_SECTION.test(title)) {
          const key = warmupKey(title, rawName);
          const w = map.get(key);
          if (!w?.hevy_template_id || w.skip) {
            noteLines.push(`${title}: ${rawName}${rx ? ` · ${rx}` : ""}`);
            continue;
          }
          const dose = parseWarmupDose(rx);
          const cool = COOLDOWN_SECTION.test(title);
          exercises.push({
            plan_name: key,
            exercise_template_id: w.hevy_template_id,
            superset_id: null,
            rest_seconds: null,
            notes: `${cool ? "Optional. " : ""}${rawName}${rx ? ` · ${rx}` : ""}`,
            sets: Array.from({ length: dose.sets }, () => ({
              type: cool ? "normal" as const : "warmup" as const, weight_kg: null, reps: null,
              distance_meters: null, duration_seconds: dose.seconds, rep_range: null,
            })),
          });
          continue;
        }

        const { name, group } = planName(rawName);
        const entry = map.get(name);
        const prev = exercises[exercises.length - 1];

        // Build-up rows become warm-up sets on the lift above them.
        if (/build-up/i.test(name) && prev) {
          prev.sets = [...parseBuildUp(rx), ...prev.sets];
          prev.notes += `\nBuild-up: ${rx}`;
          continue;
        }
        // Test-day attempts become working singles on the test lift above them.
        if (/^attempt \d/i.test(name) && prev) {
          const lb = parseLoadLb(rx);
          prev.sets.push({ type: "normal", weight_kg: lb !== null ? round(lb * LB_TO_KG) : null, reps: 1, distance_meters: null, duration_seconds: null, rep_range: null });
          prev.notes += `\n${name}: ${rx}`;
          continue;
        }
        if (entry?.skip) {
          noteLines.push(`${name}: ${rx}`);
          continue;
        }
        if (!entry?.hevy_template_id) {
          unmapped.push(name);
          noteLines.push(`Not in Hevy yet: ${name} · ${rx}`);
          continue;
        }

        // "Warm-ups: ..." (test days) or "... · Build: 95 x3, ..." carry their own warm-up list.
        let main = rx;
        let warm: PlannedSet[] = [];
        const wu = rx.match(/^warm-?ups?:\s*(.*?)(?:\s*·\s*rest.*)?$/i);
        if (wu) {
          warm = parseBuildUp(wu[1]!);
          main = "";
        } else {
          const b = rx.split(/\bBuild:\s*/i);
          if (b.length > 1) {
            main = b[0]!;
            warm = parseBuildUp(b[1]!.split(".")[0]!);
            // "... Then 2 x 2 @ 85% of the top single" after the build list: keep it as back-off sets.
            const after = b[1]!.match(/then\s+(\d+\s*x\s*\d+\s*@\s*\d{2,3}%\s*of the top (?:single|set))/i);
            if (after) main = `${main.replace(/[\s·]+$/, "")}, then ${after[1]}`;
          }
        }

        // "single @ 90% (~315 lb), then 2 x 2 @ 80% (~280 lb)": each part is its own group of sets.
        const working: PlannedSet[] = [];
        const parts = main ? main.split(/,?\s*then\s+(?=\d+\s*x|a?\s*(?:single|double|triple)\b)/i) : [];
        for (const part of parts) {
          const dose = parseDose(part);
          let lb = parseLoadLb(part);
          // Back-off "@ 90% of top set" without a load: 90% of the expected top set, to 5 lb.
          // Carries and weighted hangs state their load in the name ("Farmer carry, 50 lb DBs", "16 kg", "+25 lb").
          if (lb === null && /carry|dead hang/i.test(name)) {
            const nm = name.match(/\+?(\d{2,3})\s*(lb|kg)\b/i);
            if (nm) lb = nm[2]!.toLowerCase() === "kg" ? Math.round(Number(nm[1]) * 2.2046226) : Number(nm[1]);
          }
          const pctTop = part.match(/@\s*(\d{2,3})%\s*of (?:your |the )?(?:top set|top single|it)\b/i);
          if (lb === null && pctTop && lastTopLb) lb = roundTo5((lastTopLb * Number(pctTop[1])) / 100);
          if (/top set of|(top|smooth|heavy|a) (single|double|triple)/i.test(part) && lb !== null) lastTopLb = lb;
          const set: PlannedSet = {
            type: "normal",
            weight_kg: lb !== null ? round(lb * LB_TO_KG) : null,
            reps: dose?.reps ?? null,
            distance_meters: dose?.meters ?? null,
            duration_seconds: dose?.seconds ?? null,
            rep_range: dose?.reps && dose.repEnd ? { start: dose.reps, end: dose.repEnd } : null,
          };
          for (let s = 0; s < (dose?.sets ?? 1); s++) working.push({ ...set });
        }
        let superset: number | null = null;
        if (group) {
          const k = groupKey(group);
          if (!groups.has(k)) groups.set(k, groups.size);
          superset = groups.get(k)!;
        }
        const perSide = entry.unilateral || /\d\s*\/\s*\d/.test(rx) ? " (reps or time per side; do both sides)" : "";
        exercises.push({
          plan_name: name,
          exercise_template_id: entry.hevy_template_id,
          superset_id: superset,
          rest_seconds: parseRest(rx),
          notes: `${title}${perSide}: ${rx}`,
          sets: [...warm, ...working],
        });
      }
    }

    const notes = [
      card.purpose ?? "",
      `Card: ${card.name} · ${variant === "gym" ? altLabel.toLowerCase() : "home"} version${card.draft ? " · DRAFT loads (pre-test estimates)" : ""}`,
      ...noteLines,
    ].filter(Boolean).join("\n");
    const suffix = variants.length > 1 ? ` · ${variant === "gym" ? altLabel : "Home"}` : "";
    return { variant, title: `${label} · ${card.name}${suffix}`, notes, exercises, unmapped };
  });
}
