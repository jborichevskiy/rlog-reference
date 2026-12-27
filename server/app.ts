// The Hono app. The entry point (dev.ts, for the hub and local dev) picks a Storage
// adapter and hands it in.
import { Hono } from "npm:hono@4.13.13";
import type { Context, Next } from "npm:hono@4.13.13";
import { getCookie, setCookie } from "npm:hono@4.13.13/cookie";
import type { Db, Row, SqlValue, Stmt, Storage } from "./storage.ts";
import { renderInbox, searchWords, type InboxCapture } from "./inbox.html.ts";
import { type Field, FIELDS, merge, OPTIONAL, type Snapshot, snapshot } from "./revisions.ts";
import { type Post, type PostImage, PostRefused, parseFront, postTitle, jpegSize, renderPost, servedAsIs, slugify, validSlug, withoutLocation, writePost } from "./blog.ts";
import { type GitHub, GitHubError, postStatus, publishPost } from "./publish.ts";
import { stat } from "node:fs/promises";
import { join } from "node:path";

// ---------------------------------------------------------------------------
// Schema. Append-only list; each entry runs once, tracked in `meta`.

const MIGRATIONS: string[][] = [
  [
    `CREATE TABLE IF NOT EXISTS captures (
      id TEXT PRIMARY KEY,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      lat REAL, lon REAL, h_accuracy REAL, altitude REAL,
      text TEXT,
      transcript TEXT,
      received_at TEXT NOT NULL
    )`,
    `CREATE INDEX IF NOT EXISTS captures_created_at ON captures(created_at)`,
    `CREATE TABLE IF NOT EXISTS attachments (
      id TEXT PRIMARY KEY,
      capture_id TEXT NOT NULL,
      kind TEXT NOT NULL,
      mime TEXT NOT NULL,
      bytes INTEGER,
      duration_s REAL,
      blob_key TEXT NOT NULL,
      present INTEGER NOT NULL DEFAULT 0
    )`,
    `CREATE INDEX IF NOT EXISTS attachments_capture ON attachments(capture_id)`,
    `CREATE UNIQUE INDEX IF NOT EXISTS attachments_blob_key ON attachments(blob_key)`,
    `CREATE TABLE IF NOT EXISTS locations (
      id TEXT PRIMARY KEY,
      ts TEXT NOT NULL,
      lat REAL NOT NULL, lon REAL NOT NULL,
      h_accuracy REAL, altitude REAL, speed REAL, course REAL
    )`,
    `CREATE INDEX IF NOT EXISTS locations_ts ON locations(ts)`,
  ],
  [`ALTER TABLE captures ADD COLUMN archived_at TEXT`],
  // Model-written photo description, made on the phone so every copy gets it.
  [`ALTER TABLE attachments ADD COLUMN caption TEXT`],
  // Sync v2: revisions, a change counter devices pull by, tombstones, media named by hash.
  // `backfill` gives existing captures their first revision and moves files to their hash.
  [
    `CREATE TABLE IF NOT EXISTS revisions (
      seq INTEGER PRIMARY KEY,
      id TEXT NOT NULL UNIQUE,
      capture_id TEXT NOT NULL,
      base TEXT,
      device TEXT,
      received_at TEXT NOT NULL,
      data TEXT,
      conflicts TEXT
    )`,
    `CREATE INDEX IF NOT EXISTS revisions_capture ON revisions(capture_id, seq)`,
    `ALTER TABLE captures ADD COLUMN rev TEXT`,
    `ALTER TABLE captures ADD COLUMN seq INTEGER`,
    `ALTER TABLE captures ADD COLUMN deleted_at TEXT`,
    `CREATE INDEX IF NOT EXISTS captures_seq ON captures(seq)`,
    `ALTER TABLE attachments ADD COLUMN sha256 TEXT`,
    // Two attachments with the same bytes now share one file.
    `DROP INDEX IF EXISTS attachments_blob_key`,
    `CREATE INDEX IF NOT EXISTS attachments_blob_key ON attachments(blob_key)`,
    `INSERT OR IGNORE INTO meta (key, value) VALUES ('seq', '0')`,
  ],
  // Photos brought in from a photo library keep where they came from (`source`), when
  // they were taken, and the file's own metadata (EXIF and the rest, as JSON). The file
  // is the original, so a JPEG `preview` sits beside one a browser can't show (HEIC).
  // `deleted_at` is a tombstone for one attachment removed from a capture that stays.
  [
    `ALTER TABLE attachments ADD COLUMN source TEXT`,
    `ALTER TABLE attachments ADD COLUMN taken_at TEXT`,
    `ALTER TABLE attachments ADD COLUMN meta TEXT`,
    `ALTER TABLE attachments ADD COLUMN preview_key TEXT`,
    `ALTER TABLE attachments ADD COLUMN deleted_at TEXT`,
  ],
  // Which model wrote the caption. NULL for captions from before this, or from an app
  // that doesn't say.
  [`ALTER TABLE attachments ADD COLUMN caption_model TEXT`],
  // Tracks: a capture of kind "track" is an enhanced-location recording, and the
  // breadcrumbs taken during it carry its id.
  [
    `ALTER TABLE captures ADD COLUMN kind TEXT`,
    `ALTER TABLE captures ADD COLUMN ended_at TEXT`,
    `ALTER TABLE captures ADD COLUMN distance_m REAL`,
    `ALTER TABLE locations ADD COLUMN track_id TEXT`,
    `CREATE INDEX IF NOT EXISTS locations_track ON locations(track_id, ts)`,
  ],
  [
    `ALTER TABLE captures ADD COLUMN title TEXT`,
    `ALTER TABLE captures ADD COLUMN daily_date TEXT`,
    `CREATE UNIQUE INDEX daily_notes ON captures(daily_date) WHERE daily_date IS NOT NULL`,
    `CREATE TABLE note_receipts (digest TEXT PRIMARY KEY, recovery_id TEXT)`,
  ],
  // Browsing history: one row per page visit, sent by a collector on each computer
  // (collector/history.ts). Like locations, it sits beside captures and never enters
  // the change feed, so the apps don't see it. `device` is where the page was opened,
  // which for visits a browser synced in from elsewhere isn't the collecting machine.
  [
    `CREATE TABLE visits (
      id TEXT PRIMARY KEY,
      ts TEXT NOT NULL,
      url TEXT NOT NULL,
      title TEXT,
      device TEXT NOT NULL,
      browser TEXT NOT NULL,
      duration_s REAL,
      received_at TEXT NOT NULL
    )`,
    `CREATE INDEX visits_ts ON visits(ts)`,
  ],
  // Notes exported to the blog (blog.ts). A post's address is settled the first time
  // and stays when the note's title changes; `published_date` is for when publishing exists.
  [
    `CREATE TABLE posts (
      note_id TEXT PRIMARY KEY,
      slug TEXT NOT NULL UNIQUE,
      created_at TEXT NOT NULL,
      published_date TEXT
    )`,
  ],
  // The text of pages that were opened, sent by the browser extension (collector/extension),
  // one row per address with the latest text. `page_text` is the search index and holds the
  // text itself; its rowid is the page's id. Joined to visits by URL when searching.
  [
    `CREATE TABLE pages (
      id INTEGER PRIMARY KEY,
      url TEXT NOT NULL UNIQUE,
      title TEXT,
      hash TEXT NOT NULL,
      chars INTEGER NOT NULL,
      device TEXT NOT NULL,
      first_at TEXT NOT NULL,
      captured_at TEXT NOT NULL
    )`,
    `CREATE VIRTUAL TABLE page_text USING fts5(title, text, tokenize = "unicode61 remove_diacritics 2")`,
    `CREATE INDEX visits_url ON visits(url)`,
  ],
];

// Every change to a capture takes the next number. Use NEXT_SEQ first, then SEQ, in one batch.
const NEXT_SEQ: Stmt = { sql: `UPDATE meta SET value = CAST(value AS INTEGER) + 1 WHERE key = 'seq'` };
const SEQ = `(SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'seq')`;

/** The extension stops at half of this; the rest is room for another sender. */
const MAX_PAGE_CHARS = 400_000;

/** Pages that get an excerpt in one search of visits. */
const EXCERPTS = 500;

const blobKey = (sha: string) => `sha256/${sha.slice(0, 2)}/${sha}`;

async function sha256(data: Uint8Array<ArrayBuffer>): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", data));
  return Array.from(d, (b) => b.toString(16).padStart(2, "0")).join("");
}

// UUIDv8: first 128 bits of the namespaced SHA-256, with version and variant set.
export async function dailyID(day: string) {
  const h = await sha256(new TextEncoder().encode("rlog.daily.v1/" + day));
  const variant = (8 | (parseInt(h[16]!, 16) & 3)).toString(16);
  return `${h.slice(0,8)}-${h.slice(8,12)}-8${h.slice(13,16)}-${variant}${h.slice(17,20)}-${h.slice(20,32)}`;
}

/** Statements that record a revision and make it the capture's current state. */
function revise(id: string, state: Snapshot | null, opts: { base: string | null; device: string; conflicts?: Field[] }): Stmt[] {
  const rev = crypto.randomUUID();
  const now = new Date().toISOString();
  const stmts: Stmt[] = [NEXT_SEQ, {
    sql: `INSERT INTO revisions (seq, id, capture_id, base, device, received_at, data, conflicts)
          VALUES (${SEQ}, ?, ?, ?, ?, ?, ?, ?)`,
    args: [rev, id, opts.base, opts.device, now, state && JSON.stringify(state),
      opts.conflicts?.length ? JSON.stringify(opts.conflicts) : null],
  }];
  if (!state) {
    // A tombstone: the row stays so devices pulling learn it's gone.
    stmts.push({
      sql: `UPDATE captures SET rev = ?, seq = ${SEQ}, deleted_at = ?, received_at = ?,
              lat = NULL, lon = NULL, h_accuracy = NULL, altitude = NULL, text = NULL, transcript = NULL,
              title = NULL, archived_at = NULL, ended_at = NULL, distance_m = NULL
            WHERE id = ?`,
      args: [rev, now, now, id],
    });
  } else {
    stmts.push({
      sql: `INSERT INTO captures
              (id, created_at, updated_at, ${FIELDS.join(", ")}, received_at, rev, seq)
            VALUES (?, ?, ?, ${FIELDS.map(() => "?").join(", ")}, ?, ?, ${SEQ})
            ON CONFLICT(id) DO UPDATE SET
              updated_at = excluded.updated_at,
              ${FIELDS.map((f) => `${f} = excluded.${f}`).join(", ")},
              received_at = excluded.received_at, rev = excluded.rev, seq = excluded.seq`,
      args: [id, state.created_at, state.updated_at, ...FIELDS.map((f) => state[f]), now, rev],
    });
  }
  return stmts;
}

/** Marks a capture changed (an attachment arrived or got a caption) without a new revision. */
const touch = (id: string): Stmt[] => [NEXT_SEQ, { sql: `UPDATE captures SET seq = ${SEQ} WHERE id = ?`, args: [id] }];

/**
 * One-time work for data from before sync v2, safe to re-run: a first revision for each
 * capture, and media moved to files named by their hash.
 */
async function backfill({ db, blobs }: Storage) {
  const bare = await db.query(`SELECT * FROM captures WHERE rev IS NULL ORDER BY created_at`);
  if (bare.length) {
    await db.batch(bare.flatMap((r) => revise(String(r.id), snapshot(r), { base: null, device: "hub" })));
    console.log(`backfill: first revision for ${bare.length} captures`);
  }
  const unhashed = await db.query(`SELECT id, blob_key FROM attachments WHERE present = 1 AND sha256 IS NULL`);
  let moved = 0;
  for (const a of unhashed) {
    const oldKey = String(a.blob_key);
    const data = await blobs.get(oldKey);
    if (!data) continue;
    const sha = await sha256(data);
    const key = blobKey(sha);
    if (!(await blobs.get(key))) await blobs.put(key, data);
    await db.query(`UPDATE attachments SET sha256 = ?, blob_key = ? WHERE id = ?`, [sha, key, String(a.id)]);
    if (oldKey !== key) await blobs.delete(oldKey);
    moved++;
  }
  if (moved) console.log(`backfill: ${moved} media files renamed to their hash`);
}

async function migrate(db: Db) {
  await db.query(`CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`);
  const rows = await db.query(`SELECT value FROM meta WHERE key = 'schema_version'`);
  const current = rows.length ? Number(rows[0].value) : 0;
  for (let v = current; v < MIGRATIONS.length; v++) {
    await db.batch([
      ...MIGRATIONS[v].map((sql) => ({ sql })),
      {
        sql: `INSERT INTO meta (key, value) VALUES ('schema_version', ?)
              ON CONFLICT(key) DO UPDATE SET value = excluded.value`,
        args: [String(v + 1)],
      },
    ]);
  }
}

// ---------------------------------------------------------------------------
// Validation helpers. Hand-rolled to keep dependencies at zero.

class BadRequest extends Error {}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function uuid(v: unknown, field: string): string {
  if (typeof v !== "string" || !UUID_RE.test(v)) throw new BadRequest(`${field}: expected UUID`);
  return v.toLowerCase();
}

/** Normalizes to `toISOString()` form so timestamps compare correctly as strings. */
function isoTime(v: unknown, field: string): string {
  const d = typeof v === "string" || typeof v === "number" ? new Date(v) : null;
  if (!d || isNaN(d.getTime())) throw new BadRequest(`${field}: expected ISO 8601 timestamp`);
  return d.toISOString();
}

function num(v: unknown, field: string): number | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== "number" || !Number.isFinite(v)) throw new BadRequest(`${field}: expected number`);
  return v;
}

function str(v: unknown, field: string): string | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== "string") throw new BadRequest(`${field}: expected string`);
  return v;
}

/** A JSON object, kept as its text. Anything else is refused. */
function jsonObject(v: unknown, field: string): string | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== "object" || Array.isArray(v)) throw new BadRequest(`${field}: expected object`);
  return JSON.stringify(v);
}

const parseMeta = (v: unknown) => (v == null ? null : JSON.parse(String(v)) as Record<string, unknown>);

const EXT_BY_MIME: Record<string, string> = {
  "audio/mp4": "m4a",
  "audio/m4a": "m4a",
  "audio/x-m4a": "m4a",
  "image/jpeg": "jpg",
  "image/heic": "heic",
  "image/png": "png",
  "image/gif": "gif",
  "video/mp4": "mp4",
  "video/webm": "webm",
};

// ---------------------------------------------------------------------------

export interface AppOptions {
  storage: Storage;
  /** Shared secret for the bearer header and the inbox cookie. */
  token: string;
  /** Optional second secret that can only read (GET/HEAD): API, media, inbox. */
  readToken?: string;
  /**
   * Where notes are previewed as blog posts: a checkout of the blog on this machine with
   * `hugo serve` running in it (deploy/install-preview.sh), and the address that serves.
   */
  blog?: { repo: string; previewURL: string };
  /** The blog's repository on GitHub and a token for it, for publishing posts as pull requests. */
  github?: GitHub;
}

type Access = "write" | "read" | null;

const COOKIE = "capture_token";

export function createApp({ storage, token, readToken, blog, github }: AppOptions) {
  if (!token) throw new Error("CAPTURE_TOKEN is not set");
  if (readToken === token) throw new Error("CAPTURE_READ_TOKEN must differ from CAPTURE_TOKEN");
  const { db, blobs } = storage;

  // Migrate once per isolate; every request awaits the same promise.
  let ready: Promise<void> | null = null;
  const ensureReady = () => (ready ??= migrate(db).then(() => backfill(storage)).catch((e) => {
    ready = null;
    throw e;
  }));

  const app = new Hono();

  app.onError((err, c) => {
    if (err instanceof BadRequest) return c.json({ error: err.message }, 400);
    console.error(err);
    return c.json({ error: "internal error" }, 500);
  });

  app.use("*", async (_c, next) => {
    await ensureReady();
    await next();
  });

  const accessFor = (secret: string | undefined): Access => {
    if (!secret) return null;
    if (secret === token) return "write";
    if (readToken && secret === readToken) return "read";
    return null;
  };

  const access = (c: Context): Access => {
    const header = c.req.header("authorization");
    const bearer = header?.startsWith("Bearer ") ? header.slice("Bearer ".length) : undefined;
    return accessFor(bearer) ?? accessFor(getCookie(c, COOKIE));
  };

  const requireAuth = async (c: Context, next: Next) => {
    const a = access(c);
    if (!a) return c.json({ error: "unauthorized" }, 401);
    const reading = c.req.method === "GET" || c.req.method === "HEAD";
    if (a === "read" && !reading) return c.json({ error: "read-only token" }, 403);
    await next();
  };

  // --- public ---------------------------------------------------------------

  app.get("/api/health", (c) => c.json({ ok: true, time: new Date().toISOString(), notes: 1, visits: 1, posts: 1, pages: 1 }));

  app.get("/login", (c) => {
    const given = c.req.query("token");
    if (!accessFor(given)) return c.text("bad token", 401);
    setCookie(c, COOKIE, given!, {
      httpOnly: true,
      secure: new URL(c.req.url).protocol === "https:",
      sameSite: "Lax",
      path: "/",
      maxAge: 60 * 60 * 24 * 400,
    });
    return c.redirect("/");
  });

  // --- authed ---------------------------------------------------------------

  app.use("/api/*", requireAuth);
  app.use("/media/*", requireAuth);

  // Writes that read before they write run one at a time, so two pushes can't merge
  // against the same head.
  let queue: Promise<unknown> = Promise.resolve();
  const serial = <T>(fn: () => Promise<T>): Promise<T> => {
    const run = queue.then(fn, fn);
    queue = run.catch(() => {});
    return run;
  };

  /** Deletes a file no attachment points at any more, as its own file or its preview. */
  const dropUnused = async (key: string) => {
    const used = await db.query(`SELECT 1 FROM attachments WHERE blob_key = ? OR preview_key = ? LIMIT 1`, [key, key]);
    if (used.length) return false;
    await blobs.delete(key);
    return true;
  };

  const headOf = async (id: string) => (await db.query(`SELECT * FROM captures WHERE id = ?`, [id]))[0];

  /** A capture as devices see it: its state, revision, change number and attachments. */
  const captureOut = async (id: string) => {
    const r = await headOf(id);
    if (!r) return null;
    const atts = await db.query(
      `SELECT id, kind, mime, bytes, duration_s, blob_key, present, caption, caption_model, sha256,
              source, taken_at, meta, preview_key, deleted_at
       FROM attachments WHERE capture_id = ? ORDER BY kind, taken_at, id`,
      [id],
    );
    return {
      id, ...snapshot(r), rev: r.rev, seq: r.seq, deleted: r.deleted_at != null,
      attachments: atts.filter((a) => a.deleted_at == null).map(({ deleted_at: _, ...a }) => ({
        ...a, id: String(a.id), present: Number(a.present) === 1, meta: parseMeta(a.meta),
      })),
      // Attachments removed from this capture: a device that still has one drops it.
      deleted_attachments: atts.filter((a) => a.deleted_at != null).map((a) => String(a.id)),
    };
  };

  // Push one capture. Send `base_rev` (the revision the edit started from, null if none
  // yet) to get a 3-way merge; without it, the newer `updated_at` wins as in v1.
  // The reply carries the merged result for the device to adopt.
  app.on("POST", ["/api/captures", "/api/notes"], async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    const id = uuid(body.id, "id");
    const createdAt = isoTime(body.created_at, "created_at");
    const incoming: Snapshot = {
      created_at: createdAt,
      updated_at: isoTime(body.updated_at ?? body.created_at, "updated_at"),
      lat: num(body.lat, "lat"), lon: num(body.lon, "lon"),
      h_accuracy: num(body.h_accuracy, "h_accuracy"), altitude: num(body.altitude, "altitude"),
      text: str(body.text, "text"), transcript: str(body.transcript, "transcript"),
      archived_at: body.archived_at == null ? null : isoTime(body.archived_at, "archived_at"),
      kind: str(body.kind, "kind"),
      title: str(body.title, "title"), daily_date: str(body.daily_date, "daily_date"),
      ended_at: body.ended_at == null ? null : isoTime(body.ended_at, "ended_at"),
      distance_m: num(body.distance_m, "distance_m"),
    };
    // An app from before tracks doesn't send these; its edit leaves them as they were.
    const unsent = OPTIONAL.filter((f) => !(f in body));
    const baseRev = body.base_rev == null ? null : str(body.base_rev, "base_rev");
    const device = str(body.device, "device") ?? "unknown";

    const atts = body.attachments ?? [];
    if (!Array.isArray(atts)) throw new BadRequest("attachments: expected array");
    const parsed = atts.map((a, i) => {
      const kind = str(a?.kind, `attachments[${i}].kind`);
      if (kind !== "audio" && kind !== "photo") throw new BadRequest(`attachments[${i}].kind: audio|photo`);
      const mime = str(a.mime, `attachments[${i}].mime`)?.toLowerCase();
      if (!mime || !EXT_BY_MIME[mime]) throw new BadRequest(`attachments[${i}].mime: unsupported ${mime}`);
      return {
        id: uuid(a.id, `attachments[${i}].id`), kind, mime,
        bytes: num(a.bytes, `attachments[${i}].bytes`),
        duration_s: num(a.duration_s, `attachments[${i}].duration_s`),
        caption: str(a.caption, `attachments[${i}].caption`),
        caption_model: str(a.caption_model, `attachments[${i}].caption_model`),
        source: str(a.source, `attachments[${i}].source`),
        taken_at: a.taken_at == null ? null : isoTime(a.taken_at, `attachments[${i}].taken_at`),
        meta: jsonObject(a.meta, `attachments[${i}].meta`),
      };
    });

    return await serial(async () => {
      const head = await headOf(id);
      const note = incoming.kind === "note" || head?.kind === "note";
      if (c.req.path === "/api/notes" && !note) throw new BadRequest("expected note");
      if (head && note && (head.kind !== "note" || ("kind" in body && incoming.kind !== "note"))) {
        throw new BadRequest("cannot change note kind");
      }
      // Hash the request before filling omitted fields from a possibly newer head.
      // A lost response followed by another device's edit must never replay a write.
      // A deletion after a lost acknowledgement requires a new recovery receipt.
      const digest = note ? await sha256(new TextEncoder().encode(
        JSON.stringify([id, baseRev, device, incoming, unsent, parsed, !!head?.deleted_at])
      )) : null;
      if (digest) {
        const receipt = (await db.query("SELECT recovery_id FROM note_receipts WHERE digest = ?", [digest]))[0];
        if (receipt) {
          const out = await captureOut(id);
          return c.json({ ok: true, id, rev: out?.rev, capture: out, deleted: out?.deleted,
            recovery: receipt.recovery_id ? await captureOut(String(receipt.recovery_id)) : null,
            attachments: out?.attachments ?? [], note_received: true });
        }
      }
      // A base the hub doesn't know (or none) means no common ancestor.
      const baseRow = baseRev && head
        ? (await db.query(`SELECT data FROM revisions WHERE id = ? AND capture_id = ?`, [baseRev, id]))[0]
        : undefined;
      const base: Snapshot | null = baseRow?.data ? JSON.parse(String(baseRow.data)) : null;
      // Revisions from before a field existed don't have it.
      if (base) for (const f of FIELDS) base[f] ??= null;
      for (const f of unsent) incoming[f] = base ? base[f] : head ? snapshot(head)[f] : null;
      const day = incoming.daily_date;
      if (day != null) {
        if (!note || typeof day !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(day) ||
            !Number.isFinite(Date.parse(day)) || new Date(day).toISOString().slice(0, 10) !== day ||
            id !== await dailyID(day)) throw new BadRequest("invalid daily note");
      }
      if (note && head && day !== head.daily_date) throw new BadRequest("daily date is fixed");

      const recovery = (source: Snapshot) => ({
        ...source, daily_date: null, archived_at: null,
        title: "Recovery copy · " + (source.title || source.daily_date || "Untitled"),
        created_at: new Date().toISOString(), updated_at: new Date().toISOString(),
      });
      const receipt = (copy: string | null): Stmt => ({
        sql: "INSERT INTO note_receipts VALUES (?, ?)", args: [digest, copy],
      });
      if (head?.deleted_at) {
        // Never resurrect a deleted row. Save offline writing before acknowledging it.
        const copy = note ? crypto.randomUUID() : null;
        if (copy) await db.batch([...revise(copy, recovery(incoming), { base: null, device }), receipt(copy)]);
        return c.json({ ok: true, id, deleted: true, capture: await captureOut(id), attachments: [],
          note_received: note, recovery: copy ? await captureOut(copy) : null });
      }
      const result = merge(head ? snapshot(head) : null, base, incoming);
      if (note && head && !base && head.text !== incoming.text) result.conflicts.push("text");
      const copy = note && result.conflicts.includes("text") ? crypto.randomUUID() : null;

      const stmts: Stmt[] = result.changed
        ? revise(id, result.state, { base: baseRev, device, conflicts: result.conflicts })
        : [];

      if (copy) {
        const losing = result.state.text === incoming.text ? snapshot(head!) : incoming;
        stmts.push(...revise(copy, recovery(losing), { base: null, device }));
      }
      if (note) stmts.push(receipt(copy));

      // Attachments are added, and a caption can arrive later; either counts as a change.
      // Where a photo came from is set when it's added. One deleted here stays deleted.
      const known = new Map(
        (await db.query(`SELECT id, capture_id, caption, caption_model, deleted_at FROM attachments WHERE capture_id = ?`, [id]))
          .map((r) => [String(r.id), r]),
      );
      let attsChanged = false;
      for (const a of parsed) {
        const k = known.get(a.id);
        if (!k) {
          attsChanged = true;
          stmts.push({
            // The file's key is set when it's uploaded and its hash is known.
            sql: `INSERT OR IGNORE INTO attachments
                    (id, capture_id, kind, mime, bytes, duration_s, blob_key, caption, caption_model,
                     source, taken_at, meta)
                  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
            args: [a.id, id, a.kind, a.mime, a.bytes, a.duration_s, `pending/${a.id}`, a.caption,
              a.caption == null ? null : a.caption_model, a.source, a.taken_at, a.meta],
          });
        } else if (k.deleted_at != null) {
          continue;
        } else if (a.caption != null && a.caption !== k.caption) {
          // A new caption takes its model with it; from an app that doesn't name one,
          // the old model no longer applies.
          attsChanged = true;
          stmts.push({
            sql: `UPDATE attachments SET caption = ?, caption_model = ? WHERE id = ? AND capture_id = ?`,
            args: [a.caption, a.caption_model, a.id, id],
          });
        } else if (a.caption != null && a.caption_model != null && a.caption_model !== k.caption_model) {
          attsChanged = true;
          stmts.push({
            sql: `UPDATE attachments SET caption_model = ? WHERE id = ? AND capture_id = ?`,
            args: [a.caption_model, a.id, id],
          });
        }
      }
      if (attsChanged && !result.changed) stmts.push(...touch(id));
      if (stmts.length) await db.batch(stmts);
      if (note) refreshPreview(id);

      const out = await captureOut(id);
      const ids = new Set(parsed.map((a) => a.id));
      return c.json({
        ok: true, id, rev: out?.rev, seq: out?.seq, conflicts: result.conflicts, capture: out,
        note_received: note, recovery: copy ? await captureOut(copy) : null,
        // Which attachments the hub already has the file for, so the device can skip them.
        attachments: (out?.attachments ?? []).filter((a) => ids.has(a.id))
          .map((a) => ({ id: a.id, present: a.present })),
      });
    });
  });

  // The file for an attachment. Stored once under its sha256, however many attachments share it.
  app.put("/api/captures/:id/attachments/:attId", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const attId = uuid(c.req.param("attId"), "attId");
    const body = new Uint8Array(await c.req.arrayBuffer());
    if (body.byteLength === 0) throw new BadRequest("empty body");
    const sha = await sha256(body);
    return await serial(async () => {
      const rows = await db.query(`SELECT present, deleted_at FROM attachments WHERE id = ? AND capture_id = ?`, [attId, id]);
      if (!rows.length) {
        // Metadata must arrive first (POST /api/captures). Client should retry after posting it.
        return c.json({ error: "unknown attachment; POST capture metadata first" }, 409);
      }
      // Deleted from another device while this upload was on its way: nothing to keep.
      if (rows[0].deleted_at != null) return c.json({ ok: true, id: attId, deleted: true });
      const key = blobKey(sha);
      if (!(await blobs.get(key))) await blobs.put(key, body);
      await db.batch([
        { sql: `UPDATE attachments SET present = 1, bytes = ?, sha256 = ?, blob_key = ? WHERE id = ?`, args: [body.byteLength, sha, key, attId] },
        ...(Number(rows[0].present) === 1 ? [] : touch(id)),
      ]);
      refreshPreview(id);
      return c.json({ ok: true, id: attId, bytes: body.byteLength, key, sha256: sha });
    });
  });

  // A JPEG a browser can show, for an attachment whose own file it can't (HEIC).
  // The inbox uses it; the original stays the attachment's file.
  app.put("/api/captures/:id/attachments/:attId/preview", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const attId = uuid(c.req.param("attId"), "attId");
    const body = new Uint8Array(await c.req.arrayBuffer());
    if (body.byteLength === 0) throw new BadRequest("empty body");
    const key = blobKey(await sha256(body));
    return await serial(async () => {
      const rows = await db.query(`SELECT preview_key, deleted_at FROM attachments WHERE id = ? AND capture_id = ?`, [attId, id]);
      if (!rows.length) return c.json({ error: "unknown attachment; POST capture metadata first" }, 409);
      if (rows[0].deleted_at != null) return c.json({ ok: true, id: attId, deleted: true });
      if (!(await blobs.get(key))) await blobs.put(key, body);
      const old = rows[0].preview_key == null ? null : String(rows[0].preview_key);
      await db.query(`UPDATE attachments SET preview_key = ? WHERE id = ?`, [key, attId]);
      if (old && old !== key) await dropUnused(old);
      refreshPreview(id);
      return c.json({ ok: true, id: attId, key });
    });
  });

  // Removes one attachment from a capture that stays. Its row becomes a tombstone that
  // devices pull; its files go unless another attachment shares them. 200 even if absent.
  app.delete("/api/captures/:id/attachments/:attId", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const attId = uuid(c.req.param("attId"), "attId");
    return await serial(async () => {
      const rows = await db.query(
        `SELECT blob_key, preview_key, deleted_at FROM attachments WHERE id = ? AND capture_id = ?`, [attId, id]);
      if (!rows.length || rows[0].deleted_at != null) return c.json({ ok: true, id: attId, blobs_deleted: 0 });
      await db.batch([
        {
          sql: `UPDATE attachments SET deleted_at = ?, present = 0, blob_key = ?, preview_key = NULL,
                  caption = NULL, caption_model = NULL, meta = NULL, sha256 = NULL WHERE id = ?`,
          args: [new Date().toISOString(), `deleted/${attId}`, attId],
        },
        ...touch(id),
      ]);
      let deleted = 0;
      for (const key of [rows[0].blob_key, rows[0].preview_key]) {
        if (key != null && await dropUnused(String(key))) deleted++;
      }
      return c.json({ ok: true, id: attId, blobs_deleted: deleted });
    });
  });

  app.post("/api/locations", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (!Array.isArray(body)) throw new BadRequest("expected JSON array");
    if (body.length > 1000) throw new BadRequest("max 1000 locations per request");
    const stmts: Stmt[] = body.map((p, i) => {
      const lat = num(p?.lat, `[${i}].lat`);
      const lon = num(p?.lon, `[${i}].lon`);
      if (lat === null || lon === null) throw new BadRequest(`[${i}]: lat/lon required`);
      return {
        sql: `INSERT OR IGNORE INTO locations (id, ts, lat, lon, h_accuracy, altitude, speed, course, track_id)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        args: [
          uuid(p.id, `[${i}].id`), isoTime(p.ts, `[${i}].ts`), lat, lon,
          num(p.h_accuracy, `[${i}].h_accuracy`), num(p.altitude, `[${i}].altitude`),
          num(p.speed, `[${i}].speed`), num(p.course, `[${i}].course`),
          p.track_id == null ? null : uuid(p.track_id, `[${i}].track_id`),
        ] as SqlValue[],
      };
    });
    await db.batch(stmts);
    return c.json({ ok: true, count: stmts.length });
  });

  // Deletes a capture everywhere: a tombstone revision that devices pull, and its files.
  // The earlier revisions stay, so the text can still be found in history.
  app.delete("/api/captures/:id", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const device = c.req.query("device") ?? "unknown";
    return await serial(async () => {
      const head = await headOf(id);
      if (!head || head.deleted_at) return c.json({ ok: true, id, blobs_deleted: 0 });
      const atts = await db.query(`SELECT id, blob_key, preview_key FROM attachments WHERE capture_id = ?`, [id]);
      await db.batch([
        { sql: `DELETE FROM attachments WHERE capture_id = ?`, args: [id] },
        ...revise(id, null, { base: String(head.rev), device }),
      ]);
      let deleted = 0;
      for (const key of new Set(atts.flatMap((a) => [a.blob_key, a.preview_key]).filter((k) => k != null).map(String))) {
        if (await dropUnused(key)) deleted++;
      }
      return c.json({ ok: true, id, blobs_deleted: deleted });
    });
  });

  // Archive/unarchive from the inbox: a revision like any other, so devices pull it.
  app.post("/api/captures/:id/archive", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (typeof body.archived !== "boolean") throw new BadRequest("archived: expected boolean");
    return await serial(async () => {
      const head = await headOf(id);
      if (!head || head.deleted_at) return c.json({ error: "not found" }, 404);
      const now = new Date().toISOString();
      const state = { ...snapshot(head), archived_at: body.archived ? now : null, updated_at: now };
      await db.batch(revise(id, state, { base: String(head.rev), device: "inbox" }));
      return c.json({ ok: true, id, archived_at: state.archived_at });
    });
  });

  // What changed since a device last pulled: the current state of each capture whose
  // `seq` is past `since`, oldest change first. Deleted ones come as `deleted: true`.
  app.get("/api/changes", async (c) => {
    const since = Number(c.req.query("since") ?? 0);
    if (!Number.isInteger(since) || since < 0) throw new BadRequest("since: expected integer");
    const limit = Math.min(Math.max(Number(c.req.query("limit")) || 100, 1), 500);
    const includeNotes = c.req.query("notes") === "1";
    const rows = await db.query(`SELECT id FROM captures WHERE seq > ?
      AND (? OR kind IS NOT 'note') ORDER BY seq LIMIT ?`, [since, Number(includeNotes), limit]);
    const changes = [];
    for (const r of rows) changes.push(await captureOut(String(r.id)));
    const last = changes.length ? Number(changes[changes.length - 1]!.seq) : since;
    return c.json({ changes, next: last, more: rows.length === limit });
  });

  // A capture's revisions, newest first.
  app.get("/api/captures/:id/revisions", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const rows = await db.query(
      `SELECT seq, id, base, device, received_at, data, conflicts FROM revisions WHERE capture_id = ? ORDER BY seq DESC`,
      [id],
    );
    return c.json({
      revisions: rows.map((r) => ({
        ...r,
        data: r.data == null ? null : JSON.parse(String(r.data)),
        conflicts: r.conflicts == null ? [] : JSON.parse(String(r.conflicts)),
      })),
    });
  });
  // Sending a visit again updates its title and duration, which a browser fills in late.
  app.post("/api/visits", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (!Array.isArray(body)) throw new BadRequest("expected JSON array");
    if (body.length > 1000) throw new BadRequest("max 1000 visits per request");
    const now = new Date().toISOString();
    const need = (v: unknown, field: string, max: number) => {
      const s = str(v, field);
      if (!s || s.length > max) throw new BadRequest(`${field}: expected 1 to ${max} characters`);
      return s;
    };
    const stmts: Stmt[] = body.map((v, i) => ({
      sql: `INSERT INTO visits (id, ts, url, title, device, browser, duration_s, received_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET title = excluded.title, duration_s = excluded.duration_s`,
      args: [
        need(v?.id, `[${i}].id`, 200), isoTime(v?.ts, `[${i}].ts`), need(v?.url, `[${i}].url`, 8000),
        str(v?.title, `[${i}].title`), need(v?.device, `[${i}].device`, 100),
        need(v?.browser, `[${i}].browser`, 100), num(v?.duration_s, `[${i}].duration_s`), now,
      ] as SqlValue[],
    }));
    await db.batch(stmts);
    return c.json({ ok: true, count: stmts.length });
  });

  // For a collector to take back rows it shouldn't have sent. Ids the hub doesn't have are fine.
  app.delete("/api/visits", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (!Array.isArray(body)) throw new BadRequest("expected JSON array of ids");
    if (body.length > 1000) throw new BadRequest("max 1000 ids per request");
    const ids = body.map((v, i) => {
      const id = str(v, `[${i}]`);
      if (!id || id.length > 200) throw new BadRequest(`[${i}]: expected 1 to 200 characters`);
      return id;
    });
    await db.batch(ids.map((id) => ({ sql: `DELETE FROM visits WHERE id = ?`, args: [id] })));
    return c.json({ ok: true, count: ids.length });
  });

  // Newest first. Every word of `q` must be in the title, the URL or the page's text
  // (there as the start of a word). With `q`, a visit whose page's text has any of the words
  // carries an `excerpt` around them, each match between \u0002 and \u0003: the newest
  // EXCERPTS pages only, since making one means reading the page's text again.
  app.get("/api/visits", async (c) => {
    const from = c.req.query("from") ? isoTime(c.req.query("from"), "from") : "0000";
    const to = c.req.query("to") ? isoTime(c.req.query("to"), "to") : "9999";
    const where = ["ts >= ?", "ts < ?"];
    const args: SqlValue[] = [from, to];
    const terms: string[] = [];
    for (const word of (c.req.query("q") ?? "").split(/\s+/).filter(Boolean)) {
      const like = `%${word.replace(/[\\%_]/g, "\\$&")}%`;
      // A word with no letter or digit in it would be an empty search of the text.
      const text = /[\p{L}\p{N}]/u.test(word) ? `"${word.replaceAll('"', '""')}"*` : null;
      where.push(
        `(title LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\'` +
          (text ? ` OR url IN (SELECT url FROM pages WHERE id IN (SELECT rowid FROM page_text WHERE page_text MATCH ?)))` : `)`),
      );
      args.push(like, like);
      if (text) args.push(text);
      if (text) terms.push(text);
    }
    const device = c.req.query("device");
    if (device) {
      where.push("device = ?");
      args.push(device);
    }
    const limit = Math.min(Math.max(Number(c.req.query("limit")) || 200, 1), 5000);
    const rows = await db.query(
      `SELECT id, ts, url, title, device, browser, duration_s FROM visits
       WHERE ${where.join(" AND ")} ORDER BY ts DESC LIMIT ?`,
      [...args, limit],
    );
    if (!terms.length) return c.json({ visits: rows });
    const urls = [...new Set(rows.map((r) => String(r.url)))].slice(0, EXCERPTS);
    const excerpts = new Map(
      (urls.length
        ? await db.query(
          `SELECT p.url, snippet(page_text, 1, char(2), char(3), '…', 40) AS excerpt
           FROM page_text JOIN pages p ON p.id = page_text.rowid
           WHERE page_text MATCH ? AND page_text.rowid IN (SELECT id FROM pages WHERE url IN (${urls.map(() => "?").join(",")}))`,
          [`text : (${terms.join(" OR ")})`, ...urls],
        )
        : []).map((r) => [String(r.url), String(r.excerpt).replace(/\s+/g, " ")]),
    );
    return c.json({ visits: rows.map((r) => ({ ...r, excerpt: excerpts.get(String(r.url)) ?? null })) });
  });

  // The text of pages, from the browser extension. One row per URL: sending a page again
  // replaces its text, and when the text is the same only the time changes.
  app.post("/api/pages", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (!Array.isArray(body)) throw new BadRequest("expected JSON array");
    if (body.length > 50) throw new BadRequest("max 50 pages per request");
    const pages = new Map<string, { url: string; title: string | null; text: string; device: string; ts: string }>();
    for (const [i, p] of body.entries()) {
      const url = str(p?.url, `[${i}].url`), text = str(p?.text, `[${i}].text`), device = str(p?.device, `[${i}].device`);
      if (!url || url.length > 8000) throw new BadRequest(`[${i}].url: expected 1 to 8000 characters`);
      if (!text || text.length > MAX_PAGE_CHARS) throw new BadRequest(`[${i}].text: expected 1 to ${MAX_PAGE_CHARS} characters`);
      if (!device || device.length > 100) throw new BadRequest(`[${i}].device: expected 1 to 100 characters`);
      // The last one wins when a request has a page twice.
      pages.set(url, { url, title: str(p?.title, `[${i}].title`), text, device, ts: isoTime(p?.ts, `[${i}].ts`) });
    }
    const urls = [...pages.keys()];
    const had = new Map(
      (urls.length ? await db.query(`SELECT url, hash FROM pages WHERE url IN (${urls.map(() => "?").join(",")})`, urls) : [])
        .map((r) => [String(r.url), String(r.hash)]),
    );
    const stmts: Stmt[] = [];
    let changed = 0;
    for (const p of pages.values()) {
      const hash = await sha256(new TextEncoder().encode(p.text));
      stmts.push({
        sql: `INSERT INTO pages (url, title, hash, chars, device, first_at, captured_at) VALUES (?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT(url) DO UPDATE SET title = excluded.title, hash = excluded.hash, chars = excluded.chars,
                device = excluded.device, captured_at = excluded.captured_at`,
        args: [p.url, p.title, hash, p.text.length, p.device, p.ts, p.ts],
      });
      if (had.get(p.url) === hash) continue;
      changed++;
      stmts.push(
        { sql: `DELETE FROM page_text WHERE rowid = (SELECT id FROM pages WHERE url = ?)`, args: [p.url] },
        { sql: `INSERT INTO page_text (rowid, title, text) SELECT id, ?, ? FROM pages WHERE url = ?`, args: [p.title, p.text, p.url] },
      );
    }
    await db.batch(stmts);
    return c.json({ ok: true, count: pages.size, changed });
  });

  // One page's text; `page` is null for a page the hub has no text for.
  app.get("/api/pages", async (c) => {
    const rows = await db.query(
      `SELECT p.url, p.title, p.device, p.chars, p.first_at, p.captured_at, t.text
       FROM pages p JOIN page_text t ON t.rowid = p.id WHERE p.url = ?`,
      [c.req.query("url") ?? ""],
    );
    return c.json({ page: rows[0] ?? null });
  });

  // Takes pages back: `urls` by address, `host` for a whole site and its subdomains.
  app.delete("/api/pages", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    const urls: unknown[] = Array.isArray(body?.urls) ? body.urls : [];
    const host = str(body?.host, "host")?.toLowerCase();
    if (urls.length > 1000) throw new BadRequest("max 1000 urls per request");
    if (!urls.length && !host) throw new BadRequest("expected urls or host");
    if (host && !/^[a-z0-9.-]+$/.test(host)) throw new BadRequest("host: expected a domain name");
    const where = [
      ...urls.map((u, i) => (str(u, `urls[${i}]`), "url = ?")),
      // The host ends at the first /, : (a port), ? or #; LIKE alone can't say that.
      ...(host ? [`(url LIKE ? OR url LIKE ?) AND instr('/:?#', substr(url || '/', length(?) + instr(url, ?), 1))`] : []),
    ].join(" OR ");
    const args = [
      ...(urls as string[]),
      ...(host ? [`http%://${host}%`, `http%://%.${host}%`, host, host] : []),
    ];
    const gone = await db.query(`SELECT id FROM pages WHERE ${where}`, args);
    const ids = gone.map((r) => Number(r.id));
    await db.batch(ids.flatMap((id) => [
      { sql: `DELETE FROM page_text WHERE rowid = ?`, args: [id] },
      { sql: `DELETE FROM pages WHERE id = ?`, args: [id] },
    ]));
    return c.json({ ok: true, count: ids.length });
  });

  app.delete("/api/locations", async (c) => {
    const body = await c.req.json().catch(() => {
      throw new BadRequest("invalid JSON");
    });
    if (!Array.isArray(body)) throw new BadRequest("expected JSON array of ids");
    const ids = body.map((v, i) => uuid(v, `[${i}]`));
    await db.batch(ids.map((id) => ({ sql: `DELETE FROM locations WHERE id = ?`, args: [id] })));
    return c.json({ ok: true, count: ids.length });
  });

  // --- blog posts -------------------------------------------------------------

  /** Notes by exact title or the start of an id, for picking one to export. */
  app.get("/api/notes/find", async (c) => {
    const q = c.req.query("q")?.trim() ?? "";
    if (!q) throw new BadRequest("q: expected a title or id");
    const rows = await db.query(
      `SELECT id, title, text, updated_at FROM captures
       WHERE kind = 'note' AND deleted_at IS NULL AND (title = ? COLLATE NOCASE OR id LIKE ? ESCAPE '\\')
       ORDER BY updated_at DESC LIMIT 20`,
      [q, /^[0-9a-f-]{4,36}$/i.test(q) ? q.toLowerCase() + "%" : ""],
    );
    return c.json({
      notes: rows.map((r) => ({
        id: String(r.id),
        title: postTitle({ id: String(r.id), title: r.title as string | null, text: r.text as string | null }),
        updated_at: r.updated_at,
      })),
    });
  });

  const postAttachments = async (id: string) => {
    const found = (await db.query(
      `SELECT id, kind, mime, bytes, present, blob_key, preview_key FROM attachments WHERE capture_id = ? AND deleted_at IS NULL`,
      [id],
    )).map((a) => ({
      id: String(a.id), kind: String(a.kind), mime: String(a.mime), present: Number(a.present) === 1,
      preview: a.preview_key != null, blob_key: String(a.blob_key), preview_key: a.preview_key as string | null,
      bytes: a.bytes == null ? null : Number(a.bytes),
      width: null as number | null, height: null as number | null,
    }));
    // A video's size comes from its poster, which is one of its frames.
    for (const a of found) {
      if (!a.mime.startsWith("video/") || !a.preview_key) continue;
      const poster = await blobs.get(a.preview_key);
      const size = poster && jpegSize(poster);
      if (size) [a.width, a.height] = [size.width, size.height];
    }
    return found;
  };

  /** The note as a post. The first call settles the post's address; `slug:` in the note's front matter changes it. */
  const exportNote = (id: string): Promise<{ post: Post } | { status: 404 | 409; error: string }> =>
    serial(async () => {
      const head = await headOf(id);
      if (!head || head.deleted_at != null || head.kind !== "note") return { status: 404, error: "no such note" };
      const note = { id, title: head.title as string | null, text: head.text as string | null };
      const front = parseFront(note.text ?? "");
      const problems: string[] = [];
      const saved = (await db.query(`SELECT slug, published_date FROM posts WHERE note_id = ?`, [id]))[0];
      let slug = saved ? String(saved.slug) : slugify(postTitle(note, front)) || `note-${id.slice(0, 8)}`;
      if (front.slug && validSlug(front.slug)) slug = front.slug;
      else if (front.slug) problems.push(`slug "${front.slug}" can't be used: lowercase letters, digits and hyphens only`);
      if (!saved || saved.slug !== slug) {
        const taken = await db.query(`SELECT note_id FROM posts WHERE slug = ? AND note_id != ?`, [slug, id]);
        if (taken.length) return { status: 409, error: `another note already has the address "${slug}"` };
        await db.query(
          `INSERT INTO posts (note_id, slug, created_at) VALUES (?, ?, ?)
           ON CONFLICT(note_id) DO UPDATE SET slug = excluded.slug`,
          [id, slug, new Date().toISOString()],
        );
      }
      // The hub's own calendar day.
      const now = new Date();
      const today = saved?.published_date != null
        ? String(saved.published_date)
        : `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}-${String(now.getDate()).padStart(2, "0")}`;
      const post = await renderPost(note, await postAttachments(id), { slug, today });
      return { post: { ...post, problems: [...problems, ...post.problems] } };
    });

  /**
   * One of a post's photos or videos as it goes to the blog, or null if the hub has no
   * file for it. `poster` asks for a video's still instead of the video.
   */
  const postImage = async (id: string, attId: string, location: boolean, poster = false) => {
    const att = (await postAttachments(id)).find((a) => a.id.toLowerCase() === attId.toLowerCase() && a.kind === "photo");
    if (!att) return null;
    const video = att.mime.startsWith("video/");
    if (poster && !video) return null;
    if (video && !poster && !att.present) return null;
    const own = !poster && att.present && servedAsIs(att.mime);
    const key = own ? att.blob_key : att.preview_key;
    const data = key ? await blobs.get(key) : null;
    if (!data) return null;
    const mime = own ? att.mime : "image/jpeg";
    return { mime, data: location ? data : withoutLocation(data, mime) };
  };

  app.post("/api/notes/:id/post", async (c) => {
    const r = await exportNote(uuid(c.req.param("id"), "id"));
    return "post" in r ? c.json(r.post) : c.json({ error: r.error }, r.status);
  });

  // `?location=0` removes where the photo was taken; `?poster=1` gives a video's still.
  app.get("/api/notes/:id/post/images/:attId", async (c) => {
    const attId = uuid(c.req.param("attId"), "attId");
    try {
      const img = await postImage(uuid(c.req.param("id"), "id"), attId, c.req.query("location") !== "0", c.req.query("poster") === "1");
      if (!img) return c.text("not found", 404);
      return new Response(img.data, { headers: { "content-type": img.mime, "cache-control": "no-store" } });
    } catch (e) {
      return c.json({ error: `photo ${attId.slice(0, 8)}: ${(e as Error).message}` }, 422);
    }
  });

  /** Writes the note's post into the preview checkout, where `hugo serve` picks it up. */
  let previews: Promise<unknown> = Promise.resolve();
  const writePreview = (id: string, force: boolean) => {
    const run = previews.then(() => writePreviewNow(id, force));
    previews = run.catch(() => {});
    return run;
  };
  const writePreviewNow = async (id: string, force: boolean) => {
    const r = await exportNote(id);
    if (!("post" in r)) return r;
    const { post } = r;
    const image = async (img: PostImage) => {
      const found = await postImage(id, img.id, img.location, img.poster);
      if (!found) throw new PostRefused(`photo ${img.id.slice(0, 8)} has no file on the hub`);
      return found.data;
    };
    try {
      const files = await writePost(blog!.repo, post, image, { force });
      return { post, files };
    } catch (e) {
      if (e instanceof PostRefused) return { status: 409 as const, error: e.message };
      throw e;
    }
  };

  /**
   * After a note or one of its photos changes: if the note's post is in the preview
   * checkout, write it again, so the page in the browser follows the note.
   */
  const refreshPreview = (id: string) => {
    if (!blog) return;
    (async () => {
      const saved = (await db.query(`SELECT slug FROM posts WHERE note_id = ?`, [id]))[0];
      if (!saved) return;
      const there = await stat(join(blog.repo, "content", "posts", `${saved.slug}.md`)).then(() => true, () => false);
      if (!there) return;
      const r = await writePreview(id, false);
      if ("error" in r) console.log(`preview of ${id.slice(0, 8)} not updated: ${r.error}`);
    })().catch((e) => console.error("preview", e));
  };

  // Put the note's post in the preview checkout and say where to look at it. From then
  // on it follows the note. `?force=1` replaces a post file that was edited by hand.
  app.post("/api/notes/:id/preview", async (c) => {
    if (!blog) return c.json({ error: "this hub has no blog preview (BLOG_REPO, BLOG_PREVIEW_URL)" }, 501);
    const r = await writePreview(uuid(c.req.param("id"), "id"), c.req.query("force") === "1");
    if (!("post" in r)) return c.json({ error: r.error }, r.status);
    const base = blog.previewURL.replace(/\/+$/, "");
    const running = await fetch(base + "/", { signal: AbortSignal.timeout(3000) }).then((res) => res.ok, () => false);
    return c.json({
      url: `${base}/posts/${r.post.slug}/`,
      slug: r.post.slug,
      problems: r.post.problems,
      ...r.files,
      // False when nothing answers at the preview address: the files are written but there's nothing to look at.
      running,
    });
  });

  // Publish the note: a pull request on the blog's repository with the post and its
  // photos. Again later, it updates the same pull request. The post's date is the day it
  // was first published. `?force=1` replaces a post that was edited by hand on GitHub.
  app.post("/api/notes/:id/publish", async (c) => {
    if (!github) return c.json({ error: "this hub can't publish (BLOG_GITHUB_REPO, BLOG_TOKEN_FILE)" }, 501);
    const id = uuid(c.req.param("id"), "id");
    const first = await exportNote(id);
    if (!("post" in first)) return c.json({ error: first.error }, first.status);
    const now = new Date();
    const today = `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}-${String(now.getDate()).padStart(2, "0")}`;
    await db.query(`UPDATE posts SET published_date = COALESCE(published_date, ?) WHERE note_id = ?`, [today, id]);
    const r = await exportNote(id);
    if (!("post" in r)) return c.json({ error: r.error }, r.status);
    const { post } = r;
    if (post.problems.length) return c.json({ error: post.problems[0], problems: post.problems }, 422);
    const head = await headOf(id);
    const title = postTitle({ id, title: head.title as string | null, text: head.text as string | null });
    try {
      const out = await publishPost(github, post, async (img) => {
        const found = await postImage(id, img.id, img.location, img.poster);
        if (!found) throw new PostRefused(`photo ${img.id.slice(0, 8)} has no file on the hub`);
        return found.data;
      }, { title, force: c.req.query("force") === "1" });
      return c.json({ slug: post.slug, ...out });
    } catch (e) {
      if (e instanceof PostRefused) return c.json({ error: e.message }, 409);
      if (e instanceof GitHubError) return c.json({ error: e.message }, 502);
      throw e;
    }
  });

  // Where a note stands as a post: its address, and its pull request and preview build if published.
  app.get("/api/notes/:id/post", async (c) => {
    const id = uuid(c.req.param("id"), "id");
    const saved = (await db.query(`SELECT slug FROM posts WHERE note_id = ?`, [id]))[0];
    if (!saved || !github) return c.json({ slug: saved ? String(saved.slug) : null, pr: null, build: "none", preview: null });
    try {
      return c.json({ slug: String(saved.slug), ...(await postStatus(github, String(saved.slug))) });
    } catch (e) {
      if (e instanceof GitHubError) return c.json({ error: e.message }, 502);
      throw e;
    }
  });

  app.get("/api/captures", async (c) => {
    const { captures, nextBefore } = await feed(db, c.req.query("before"), c.req.query("limit"));
    return c.json({ captures, next_before: nextBefore });
  });

  app.get("/api/locations", async (c) => {
    const from = c.req.query("from") ? isoTime(c.req.query("from"), "from") : "0000";
    const to = c.req.query("to") ? isoTime(c.req.query("to"), "to") : "9999";
    // `track` narrows it to one track's points.
    const track = c.req.query("track") ? uuid(c.req.query("track"), "track") : null;
    const rows = await db.query(
      `SELECT id, ts, lat, lon, h_accuracy, altitude, speed, course, track_id FROM locations
       WHERE ts >= ? AND ts < ? ${track ? "AND track_id = ?" : ""} ORDER BY ts LIMIT 20000`,
      track ? [from, to, track] : [from, to],
    );
    return c.json({ locations: rows });
  });

  app.get("/media/*", async (c) => {
    const key = decodeURIComponent(c.req.path.slice("/media/".length));
    const rows = await db.query(`SELECT mime FROM attachments WHERE blob_key = ? AND present = 1`, [key]);
    // Previews are always JPEG.
    const preview = rows.length ? [] : await db.query(`SELECT 1 FROM attachments WHERE preview_key = ? LIMIT 1`, [key]);
    if (!rows.length && !preview.length) return c.text("not found", 404);
    const data = await blobs.get(key);
    if (!data) return c.text("not found", 404);
    return rangeResponse(c.req.header("range"), data, rows.length ? String(rows[0].mime) : "image/jpeg");
  });

  // --- inbox ----------------------------------------------------------------

  app.get("/", async (c) => {
    if (!access(c)) {
      return c.html(`<!doctype html><meta name=viewport content="width=device-width">
        <p style="font-family:system-ui;padding:2rem">Not logged in. Visit <code>/login?token=…</code> once.</p>`, 401);
    }
    const q = c.req.query("q")?.trim() ?? "";
    const archived = c.req.query("archived") === "1";
    const { captures, nextBefore } = await feed(db, c.req.query("before"), c.req.query("limit"), { q, archived });
    return c.html(renderInbox(captures, nextBefore, { q, archived, canWrite: access(c) === "write" }));
  });

  return app;
}

// ---------------------------------------------------------------------------

/**
 * Newest first. The API passes no filter (the agent mirrors everything); the inbox
 * passes `archived` (show only archived, or only not) and an optional search, where every
 * word must appear in the note, transcript or a photo caption.
 */
async function feed(db: Db, beforeQ?: string, limitQ?: string, filter?: { q?: string; archived: boolean }) {
  const before = beforeQ ? isoTime(beforeQ, "before") : "9999";
  const limit = Math.min(Math.max(Number(limitQ) || 50, 1), 200);
  const where = ["created_at < ?", "deleted_at IS NULL", "kind IS NOT 'note'"];
  const args: SqlValue[] = [before];
  if (filter) where.push(filter.archived ? "archived_at IS NOT NULL" : "archived_at IS NULL");
  for (const w of searchWords(filter?.q)) {
    const like = `%${w.replace(/[\\%_]/g, (ch) => "\\" + ch)}%`;
    where.push(`(text LIKE ? ESCAPE '\\' OR transcript LIKE ? ESCAPE '\\' OR EXISTS (
      SELECT 1 FROM attachments a WHERE a.capture_id = captures.id AND a.caption LIKE ? ESCAPE '\\'))`);
    args.push(like, like, like);
  }
  const caps = await db.query(
    `SELECT id, created_at, updated_at, lat, lon, h_accuracy, altitude, text, transcript, archived_at,
       kind, ended_at, distance_m, received_at
     FROM captures WHERE ${where.join(" AND ")} ORDER BY created_at DESC LIMIT ?`,
    [...args, limit],
  );
  const ids = caps.map((r) => String(r.id));
  const atts = ids.length
    ? await db.query(
      `SELECT id, capture_id, kind, mime, bytes, duration_s, blob_key, present, caption, caption_model,
              source, taken_at, meta, preview_key
       FROM attachments
       WHERE capture_id IN (${ids.map(() => "?").join(",")}) AND deleted_at IS NULL ORDER BY kind, taken_at, id`,
      ids,
    )
    : [];
  const byCapture = new Map<string, Row[]>();
  for (const a of atts) {
    const list = byCapture.get(String(a.capture_id)) ?? [];
    list.push(a);
    byCapture.set(String(a.capture_id), list);
  }
  const captures: InboxCapture[] = caps.map((r) => ({
    id: String(r.id),
    created_at: String(r.created_at),
    updated_at: String(r.updated_at),
    lat: r.lat as number | null,
    lon: r.lon as number | null,
    h_accuracy: r.h_accuracy as number | null,
    altitude: r.altitude as number | null,
    text: r.text as string | null,
    transcript: r.transcript as string | null,
    archived_at: r.archived_at as string | null,
    kind: r.kind as string | null,
    ended_at: r.ended_at as string | null,
    distance_m: r.distance_m as number | null,
    attachments: (byCapture.get(String(r.id)) ?? []).map((a) => ({
      id: String(a.id),
      kind: String(a.kind) as "audio" | "photo",
      mime: String(a.mime),
      bytes: a.bytes as number | null,
      duration_s: a.duration_s as number | null,
      blob_key: String(a.blob_key),
      present: Number(a.present) === 1,
      caption: a.caption as string | null,
      caption_model: a.caption_model as string | null,
      source: a.source as string | null,
      taken_at: a.taken_at as string | null,
      meta: parseMeta(a.meta),
      preview_key: a.preview_key as string | null,
    })),
  }));
  const nextBefore = caps.length === limit ? captures[captures.length - 1].created_at : null;
  return { captures, nextBefore };
}

/** Safari won't play <audio> unless the server honors Range requests. */
function rangeResponse(range: string | undefined, data: Uint8Array<ArrayBuffer>, mime: string): Response {
  const size = data.byteLength;
  const headers: Record<string, string> = {
    "content-type": mime,
    "accept-ranges": "bytes",
    "cache-control": "private, max-age=31536000, immutable",
  };
  const m = range?.match(/^bytes=(\d*)-(\d*)$/);
  if (!m || (m[1] === "" && m[2] === "")) {
    return new Response(data, { headers: { ...headers, "content-length": String(size) } });
  }
  let start: number, end: number;
  if (m[1] === "") {
    start = Math.max(size - Number(m[2]), 0); // suffix range: last N bytes
    end = size - 1;
  } else {
    start = Number(m[1]);
    end = m[2] === "" ? size - 1 : Math.min(Number(m[2]), size - 1);
  }
  if (start >= size || start > end) {
    return new Response(null, { status: 416, headers: { ...headers, "content-range": `bytes */${size}` } });
  }
  return new Response(data.slice(start, end + 1), {
    status: 206,
    headers: {
      ...headers,
      "content-range": `bytes ${start}-${end}/${size}`,
      "content-length": String(end - start + 1),
    },
  });
}
