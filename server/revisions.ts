// Edits to a capture, as revisions. Every write to a capture becomes a row in `revisions`
// holding the capture's full state after it; rows are never changed. `captures` is the
// latest revision of each, plus a change counter (`seq`) that devices pull by.
//
// A device sends the revision its edit started from (`base_rev`). If the hub has moved on
// since, the edit is merged field by field: a field only the device changed takes the
// device's value, a field only the hub changed keeps the hub's, and a field both changed
// differently takes the device's (it arrived last) and is recorded as a conflict.

/** The fields an edit can change. `created_at` is fixed when a capture is made. */
export const FIELDS = [
  "lat", "lon", "h_accuracy", "altitude", "text", "transcript", "archived_at",
  // A track (an enhanced-location recording): `kind` is "track", `ended_at` is null while
  // it's still recording, `distance_m` is its length. Its points are the `locations` rows
  // whose `track_id` is the capture's id.
  "kind", "ended_at", "distance_m", "title", "daily_date",
] as const;
/** Fields newer than some clients. A push that leaves one out doesn't change it. */
export const OPTIONAL: readonly Field[] = ["kind", "ended_at", "distance_m", "title", "daily_date"];
export type Field = typeof FIELDS[number];

export type Snapshot = { created_at: string; updated_at: string } & Record<Field, string | number | null>;

export type MergeResult = {
  state: Snapshot;
  /** Fields both sides changed to different values; the incoming value won. */
  conflicts: Field[];
  /** False when the result is the head unchanged: no new revision needed. */
  changed: boolean;
};

const later = (a: string, b: string) => (a > b ? a : b);

/**
 * `head` is the hub's current state (null for a new capture). `base` is the state the
 * device started from: a snapshot when it named a revision the hub knows, null when it
 * named none (a device that hasn't pulled yet, or an old client).
 */
export function merge(head: Snapshot | null, base: Snapshot | null, incoming: Snapshot): MergeResult {
  if (!head) return { state: incoming, conflicts: [], changed: true };

  let state: Snapshot;
  const conflicts: Field[] = [];
  if (!base) {
    // No common ancestor: the newer edit by its device clock wins outright, as v1 did.
    if (incoming.updated_at <= head.updated_at) return { state: head, conflicts, changed: false };
    state = { ...incoming, created_at: head.created_at };
  } else {
    state = { ...head, updated_at: later(head.updated_at, incoming.updated_at) };
    for (const f of FIELDS) {
      const mine = incoming[f], theirs = head[f], was = base[f];
      if (mine === was || mine === theirs) continue; // device didn't change it, or both agree
      if (theirs !== was) conflicts.push(f); // both changed it, differently
      state[f] = mine;
    }
  }
  const changed = FIELDS.some((f) => state[f] !== head[f]);
  return { state: changed ? state : head, conflicts, changed };
}

export function snapshot(row: Record<string, unknown>): Snapshot {
  const s = { created_at: String(row.created_at), updated_at: String(row.updated_at) } as Snapshot;
  for (const f of FIELDS) s[f] = (row[f] ?? null) as string | number | null;
  return s;
}
