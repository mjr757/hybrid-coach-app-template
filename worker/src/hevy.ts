/** Hevy public API (Hevy Pro). Spec: https://api.hevyapp.com/docs/ */
const BASE = "https://api.hevyapp.com/v1";

export class HevyError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

async function get<T>(apiKey: string, path: string, params: Record<string, string | number> = {}): Promise<T> {
  const q = new URLSearchParams(Object.entries(params).map(([k, v]) => [k, String(v)]));
  const res = await fetch(`${BASE}${path}${q.size ? `?${q}` : ""}`, {
    headers: { "api-key": apiKey, Accept: "application/json" },
  });
  if (!res.ok) throw new HevyError(res.status, `Hevy ${path} ${res.status}: ${(await res.text()).slice(0, 200)}`);
  return (await res.json()) as T;
}

export type HevySet = {
  index: number; type: string; weight_kg: number | null; reps: number | null; distance_meters: number | null;
  duration_seconds: number | null; rpe: number | null; custom_metric: number | null;
};
export type HevyExercise = {
  index: number; title: string; notes: string | null; exercise_template_id: string; superset_id: number | null; sets: HevySet[];
};
export type HevyWorkout = {
  id: string; title: string; routine_id: string | null; description: string | null; start_time: string;
  end_time: string; updated_at: string; created_at: string; exercises: HevyExercise[];
};
type EventsPage = {
  page: number; page_count: number;
  events: ({ type: "updated"; workout: HevyWorkout } | { type: "deleted"; id: string; deleted_at?: string })[];
};

export function getWorkout(apiKey: string, id: string) {
  return get<HevyWorkout>(apiKey, `/workouts/${encodeURIComponent(id)}`);
}

/** One page (max 10) of all workouts, newest first. */
export function listWorkouts(apiKey: string, page: number) {
  return get<{ page: number; page_count: number; workouts: HevyWorkout[] }>(apiKey, "/workouts", { page, pageSize: 10 });
}

/** One page (max 10) of updates and deletes since an ISO time. */
export function workoutEvents(apiKey: string, since: string, page: number) {
  return get<EventsPage>(apiKey, "/workouts/events", { since, page, pageSize: 10 });
}

async function send<T>(apiKey: string, method: "POST" | "PUT", path: string, body: unknown): Promise<T> {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: { "api-key": apiKey, "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  if (!res.ok) throw new HevyError(res.status, `Hevy ${method} ${path} ${res.status}: ${text.slice(0, 300)}`);
  if (!text) return {} as T;
  try {
    return JSON.parse(text) as T;
  } catch {
    // Some Hevy endpoints (custom exercise create) answer with the bare new id as plain text.
    return { id: text.trim().replace(/^"|"$/g, "") } as T;
  }
}

export type HevyTemplate = {
  id: string; title: string; type: string; primary_muscle_group: string;
  secondary_muscle_groups: string[]; equipment: string; is_custom: boolean;
};

export function listTemplates(apiKey: string, page: number) {
  return get<{ page: number; page_count: number; exercise_templates: HevyTemplate[] }>(apiKey, "/exercise_templates", { page, pageSize: 100 });
}

export async function createCustomTemplate(apiKey: string, ex: {
  title: string; exercise_type: string; equipment_category: string; muscle_group: string; other_muscles?: string[];
}): Promise<string> {
  const r = await send<{ id: number | string }>(apiKey, "POST", "/exercise_templates", { exercise: { other_muscles: [], ...ex } });
  return String(r.id);
}

export async function createFolder(apiKey: string, title: string): Promise<number> {
  const r = await send<{ id?: number; routine_folder?: { id: number } }>(apiKey, "POST", "/routine_folders", { routine_folder: { title } });
  const id = r.id ?? r.routine_folder?.id;
  if (id === undefined) throw new Error(`Hevy folder create: no id in ${JSON.stringify(r).slice(0, 200)}`);
  return id;
}

export type RoutineSet = {
  type: "warmup" | "normal" | "failure" | "dropset"; weight_kg: number | null; reps: number | null;
  distance_meters: number | null; duration_seconds: number | null; rep_range?: { start: number; end: number } | null;
};
export type RoutineExercise = {
  exercise_template_id: string; superset_id: number | null; rest_seconds: number | null; notes: string | null; sets: RoutineSet[];
};
export type RoutineBody = { title: string; folder_id: number | null; notes: string; exercises: RoutineExercise[] };

export async function createRoutine(apiKey: string, routine: RoutineBody): Promise<string> {
  const r = await send<{ routine?: { id: string } | { id: string }[] }>(apiKey, "POST", "/routines", { routine });
  const ro = Array.isArray(r.routine) ? r.routine[0] : r.routine;
  if (!ro?.id) throw new Error(`Hevy routine create: no id in ${JSON.stringify(r).slice(0, 200)}`);
  return ro.id;
}

/** PUT cannot change the folder, so folder_id is left out. */
export async function updateRoutine(apiKey: string, id: string, routine: RoutineBody): Promise<void> {
  const { folder_id: _f, ...rest } = routine;
  await send(apiKey, "PUT", `/routines/${encodeURIComponent(id)}`, { routine: rest });
}

export function toWorkoutRow(w: HevyWorkout) {
  return {
    id: w.id, title: w.title, routine_id: w.routine_id, description: w.description,
    start_time: w.start_time, end_time: w.end_time, updated_at: w.updated_at, created_at: w.created_at,
    deleted_at: null, data: w, fetched_at: new Date().toISOString(),
  };
}

export function toSetRows(w: HevyWorkout) {
  return w.exercises.flatMap((e) =>
    e.sets.map((s) => ({
      workout_id: w.id,
      exercise_index: e.index,
      set_index: s.index,
      exercise_title: e.title,
      exercise_template_id: e.exercise_template_id,
      superset_id: e.superset_id,
      exercise_notes: e.notes,
      set_type: s.type,
      weight_kg: s.weight_kg,
      reps: s.reps,
      rpe: s.rpe,
      distance_m: s.distance_meters,
      duration_s: s.duration_seconds,
      custom_metric: s.custom_metric,
    })),
  );
}

/** Find a workout id in a webhook body, whatever its exact shape. */
export function findWorkoutId(body: unknown): string | null {
  const seen = new Set<unknown>();
  const walk = (v: unknown): string | null => {
    if (!v || typeof v !== "object" || seen.has(v)) return null;
    seen.add(v);
    for (const [k, x] of Object.entries(v as Record<string, unknown>)) {
      if (/^workout_?id$/i.test(k) && typeof x === "string") return x;
    }
    for (const x of Object.values(v as Record<string, unknown>)) {
      const r = walk(x);
      if (r) return r;
    }
    return null;
  };
  return walk(body);
}
