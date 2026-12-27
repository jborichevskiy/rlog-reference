// rlog HTTP client + a local SQLite mirror so the agent can query freely.
// Read-only for v1: we only GET from the rlog hub and never write back.
import { DatabaseSync } from "node:sqlite";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// The rlog hub, e.g. http://localhost:8788 on the Mac mini.
export const BASE = process.env.RLOG_URL?.replace(/\/$/, "");
const TOKEN = process.env.RLOG_TOKEN ?? process.env.CAPTURE_TOKEN;
const ROOT = fileURLToPath(new URL("../..", import.meta.url));
export const DATA = process.env.RLOG_PI_DATA ?? join(ROOT, "data");
// Where the agent may freely create files (notes, HTML pages, scripts).
export const WORKSPACE = process.env.RLOG_PI_WORKSPACE ?? join(ROOT, "workspace");
mkdirSync(DATA, { recursive: true });
mkdirSync(WORKSPACE, { recursive: true });

async function api(path: string): Promise<Response> {
	if (!BASE) throw new Error("RLOG_URL not set");
	if (!TOKEN) throw new Error("RLOG_TOKEN not set");
	const res = await fetch(BASE + path, { signal: AbortSignal.timeout(8000), headers: { Authorization: `Bearer ${TOKEN}` } });
	if (!res.ok) throw new Error(`GET ${path} -> ${res.status}: ${await res.text()}`);
	return res;
}

export const db = new DatabaseSync(join(DATA, "rlog.sqlite"));
db.exec(`
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS captures (
  id TEXT PRIMARY KEY, created_at TEXT, updated_at TEXT, lat REAL, lon REAL, h_accuracy REAL, altitude REAL,
  text TEXT, transcript TEXT, archived_at TEXT, received_at TEXT, source TEXT DEFAULT 'phone'
);
CREATE TABLE IF NOT EXISTS attachments (
  id TEXT PRIMARY KEY, capture_id TEXT, kind TEXT, mime TEXT, bytes INTEGER, duration_s REAL, blob_key TEXT, present INTEGER,
  caption TEXT -- model-written description of the photo, from the Mac's local model via rlog
);
CREATE TABLE IF NOT EXISTS locations (
  id TEXT PRIMARY KEY, ts TEXT, lat REAL, lon REAL, h_accuracy REAL, altitude REAL, speed REAL, course REAL
);
CREATE TABLE IF NOT EXISTS location_days (day TEXT PRIMARY KEY, fetched_at TEXT, n INTEGER);
CREATE INDEX IF NOT EXISTS attachments_capture ON attachments(capture_id);
-- Views: living query results ("shopping list") that conversations keep updated. Derived data lives here, not in rlog.
CREATE TABLE IF NOT EXISTS views (
  name TEXT PRIMARY KEY, description TEXT, recipe TEXT, body TEXT, updated_at TEXT
);
CREATE TABLE IF NOT EXISTS view_items (
  view TEXT, capture_id TEXT, note TEXT, done INTEGER DEFAULT 0, added_at TEXT, PRIMARY KEY (view, capture_id)
);
CREATE TABLE IF NOT EXISTS convos (id TEXT PRIMARY KEY, title TEXT, created_at TEXT);
CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT);
`);

function transaction<T>(run: () => T): T {
	db.exec("BEGIN IMMEDIATE");
	try {
		const result = run();
		db.exec("COMMIT");
		return result;
	} catch (error) {
		db.exec("ROLLBACK");
		throw error;
	}
}

function columns(table: string) {
	return new Set(db.prepare(`PRAGMA table_info(${table})`).all().map((c) => c.name));
}

// Only rebuild the derived index. The same file stores local conversation metadata.
transaction(() => {
	for (const [table, fields] of Object.entries({
		captures: ["kind", "title", "daily_date", "ended_at", "distance_m REAL", "rev", "seq INTEGER"],
		attachments: ["source", "taken_at", "meta", "preview_key", "caption_model", "sha256"],
		locations: ["track_id"],
	})) {
		const have = columns(table);
		for (const field of fields) {
			const [name, type = "TEXT"] = field.split(" ");
			if (!have.has(name)) {
				db.exec(`ALTER TABLE ${table} ADD COLUMN ${name} ${type}`);
				if (table === "locations") db.exec("DELETE FROM location_days");
			}
		}
	}
	const fts = columns("captures_fts");
	if (!fts.has("title") || !fts.has("daily_date")) {
		db.exec(`DROP TABLE IF EXISTS captures_fts;
			CREATE VIRTUAL TABLE captures_fts USING fts5(id UNINDEXED, text, transcript, caption, title, daily_date);`);
		for (const { id } of db.prepare("SELECT id FROM captures").all()) reindex(String(id));
	}
});

// The agent's own database. It owns the schema completely; the mirror is attached read-only as `rlog`,
// so re-syncs never clobber its work. Views moved here from the mirror (one-time copy).
export const PLAY = join(WORKSPACE, "play.sqlite");
export function play(): DatabaseSync {
	const p = new DatabaseSync(PLAY);
	p.exec(`ATTACH 'file:${join(DATA, "rlog.sqlite")}?mode=ro' AS rlog`);
	return p;
}
{
	const p = play();
	if (!p.prepare("SELECT 1 FROM main.sqlite_master WHERE name='views'").get()) {
		p.exec("CREATE TABLE views AS SELECT * FROM rlog.views; CREATE TABLE view_items AS SELECT * FROM rlog.view_items;");
	}
	p.close();
}

export const kv = {
	get: (k: string) => (db.prepare("SELECT v FROM kv WHERE k=?").get(k) as { v: string } | undefined)?.v,
	set: (k: string, v: string) => db.prepare("INSERT INTO kv(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v").run(k, v),
};

function reindex(id: string) {
	const c = db.prepare("SELECT text, transcript, title, daily_date FROM captures WHERE id=?").get(id) as any;
	const caps = (db.prepare("SELECT group_concat(caption, ' | ') AS c FROM attachments WHERE capture_id=?").get(id) as any)?.c ?? "";
	db.prepare("DELETE FROM captures_fts WHERE id=?").run(id);
	if (c) db.prepare("INSERT INTO captures_fts(id,text,transcript,caption,title,daily_date) VALUES(?,?,?,?,?,?)").run(id, c.text ?? "", c.transcript ?? "", caps, c.title ?? "", c.daily_date ?? "");
}

const fields = ["created_at", "updated_at", "lat", "lon", "h_accuracy", "altitude", "text", "transcript",
	"archived_at", "kind", "title", "daily_date", "ended_at", "distance_m", "rev", "seq"];
const saveEntry = db.prepare(`INSERT INTO captures(id,${fields.join(",")}) VALUES(?,${fields.map(() => "?").join(",")})
	ON CONFLICT(id) DO UPDATE SET ${fields.map((f) => f + "=excluded." + f).join(",")}`);

function upsertCapture(c: any) {
	saveEntry.run(c.id, ...fields.map((f) => c[f] ?? null));
	const atts: any[] = c.attachments ?? [];
	for (const a of atts) {
		// The Mac captions photos and the caption syncs with them; a post without one keeps what's here.
		db.prepare(`INSERT INTO attachments(id,capture_id,kind,mime,bytes,duration_s,blob_key,present,caption,source,taken_at,meta,preview_key,caption_model,sha256)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET kind=excluded.kind, mime=excluded.mime, bytes=excluded.bytes, duration_s=excluded.duration_s,
      blob_key=excluded.blob_key, present=excluded.present, sha256=excluded.sha256,
      caption_model=CASE WHEN excluded.caption IS NULL THEN attachments.caption_model ELSE excluded.caption_model END,
      caption=COALESCE(excluded.caption, attachments.caption),
      source=excluded.source, taken_at=excluded.taken_at, meta=excluded.meta, preview_key=excluded.preview_key`).run(
			a.id, c.id, a.kind, a.mime, a.bytes ?? null, a.duration_s ?? null, a.blob_key ?? null, a.present ? 1 : 0, a.caption ?? null,
			a.source ?? null, a.taken_at ?? null, a.meta ? JSON.stringify(a.meta) : null, a.preview_key ?? null,
			a.caption == null ? null : (a.caption_model ?? null), a.sha256 ?? null,
		);
	}
	// A photo deleted from a capture that stays is no longer in the hub's list.
	const keep = new Set(atts.map((a) => a.id));
	for (const { id } of db.prepare("SELECT id FROM attachments WHERE capture_id=?").all(c.id) as { id: string }[]) {
		if (!keep.has(id)) db.prepare("DELETE FROM attachments WHERE id=?").run(id);
	}
	reindex(c.id);
}

function removeEntry(id: string) {
	db.prepare("DELETE FROM attachments WHERE capture_id=?").run(id);
	db.prepare("DELETE FROM captures_fts WHERE id=?").run(id);
	db.prepare("DELETE FROM captures WHERE id=?").run(id);
}

type SyncResult = { total: number; changed: number };
let syncing: Promise<SyncResult> | undefined;

export function sync(): Promise<SyncResult> {
	return syncing ??= pull().finally(() => { syncing = undefined; });
}

// Stage all pages before writing. A failed page leaves both the last usable
// mirror and its cursor intact. Legacy mirrors start from zero exactly once.
async function pull(): Promise<SyncResult> {
	const key = "notes_seq";
	const initial = kv.get("notes_hub") === BASE ? kv.get(key) : undefined;
	if (initial === undefined) {
		const health = await (await api("/api/health")).json() as { notes?: number };
		if (!health.notes) throw new Error("Hub does not advertise note sync");
	}
	let since = Number(initial ?? 0);
	const changes = new Map<string, any>();
	for (;;) {
		const page = await (await api(`/api/changes?notes=1&since=${since}&limit=200`)).json() as {
			changes: any[]; next: number; more: boolean;
		};
		if (!Array.isArray(page.changes) || typeof page.more !== "boolean" ||
			!Number.isSafeInteger(page.next) || page.next < since || (page.more && page.next === since)) {
			throw new Error("Invalid hub change page");
		}
		let last = since;
		for (const row of page.changes) {
			if (!row.id || typeof row.deleted !== "boolean" || !Number.isSafeInteger(row.seq) ||
				row.seq <= last || row.seq > page.next || !Array.isArray(row.attachments)) throw new Error("Invalid hub entry");
			last = row.seq;
			changes.set(row.id, row);
		}
		if (last !== page.next) throw new Error("Invalid hub cursor");
		since = page.next;
		if (!page.more) break;
	}
	return transaction(() => {
		if (initial === undefined) {
			for (const { id } of db.prepare("SELECT id FROM captures").all()) {
				if (!changes.has(String(id))) removeEntry(String(id));
			}
		}
		for (const c of changes.values()) {
			if (c.deleted) removeEntry(c.id);
			else upsertCapture(c);
		}
		kv.set(key, String(since));
		kv.set("notes_hub", BASE!);
		kv.set("last_sync", new Date().toISOString());
		return { total: Number(db.prepare("SELECT count(*) n FROM captures").get()!.n), changed: changes.size };
	});
}

/** Locations for one UTC day, cached. Today is always refetched. */
export async function locationsForDay(day: string): Promise<any[]> {
	const today = new Date().toISOString().slice(0, 10);
	const cached = db.prepare("SELECT 1 FROM location_days WHERE day=?").get(day);
	if (!cached || day >= today) {
		const from = `${day}T00:00:00.000Z`;
		const to = new Date(Date.parse(from) + 86400000).toISOString();
		const { locations } = (await (await api(`/api/locations?from=${from}&to=${to}`)).json()) as { locations: any[] };
		transaction(() => {
			const ins = db.prepare("INSERT INTO locations(id,ts,lat,lon,h_accuracy,altitude,speed,course,track_id) VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET track_id=excluded.track_id");
			for (const l of locations) ins.run(l.id, l.ts, l.lat, l.lon, l.h_accuracy ?? null, l.altitude ?? null, l.speed ?? null, l.course ?? null, l.track_id ?? null);
			db.prepare("INSERT INTO location_days(day,fetched_at,n) VALUES(?,?,?) ON CONFLICT(day) DO UPDATE SET fetched_at=excluded.fetched_at, n=excluded.n").run(day, new Date().toISOString(), locations.length);
		});
	}
	return db.prepare("SELECT * FROM locations WHERE ts >= ? AND ts < ? ORDER BY ts").all(`${day}T00`, `${day}T99`) as any[];
}

export type Visit = { ts: string; url: string; title: string | null; device: string; browser: string; duration_s: number | null };

/**
 * Browsing history, newest first, straight from the hub: visits aren't in the change feed, so
 * the mirror has none and this needs the hub in reach. Every word of `q` must be in the title or URL.
 */
export async function visits(opts: { q?: string; from?: string; to?: string; limit?: number }): Promise<Visit[]> {
	const p = new URLSearchParams();
	for (const [k, v] of Object.entries(opts)) if (v !== undefined && v !== "") p.set(k, String(v));
	return ((await (await api(`/api/visits?${p}`)).json()) as { visits: Visit[] }).visits;
}

/** Compact one-line-ish rendering of a capture for the model. */
export function fmtCapture(c: any): string {
	const atts = db.prepare("SELECT id, kind, caption, source, taken_at FROM attachments WHERE capture_id=? ORDER BY kind, taken_at, id").all(c.id) as any[];
	const parts = [
		`[${c.id}] ${c.kind ?? "capture"} ${c.created_at}${c.lat != null ? ` @${(+c.lat).toFixed(4)},${(+c.lon).toFixed(4)}` : ""}${c.archived_at ? " (archived)" : ""}`,
		c.daily_date ? `  daily_date: ${c.daily_date}` : "",
		c.title ? `  title: ${c.title}` : "",
		c.kind === "note" ? `  edited: ${c.updated_at}` : "",
		c.kind === "track" ? `  ended_at: ${c.ended_at ?? "ongoing"} distance_m: ${c.distance_m ?? "unknown"}` : "",
		c.text ? `  text: ${c.text}` : "",
		c.transcript ? `  transcript: ${c.transcript}` : "",
		...atts.map((a) => `  ${a.kind} ${a.id}${a.taken_at ? ` taken ${a.taken_at}` : ""}${a.source ? ` (from ${a.source})` : ""}${a.caption ? `: ${a.caption}` : " (no caption yet)"}`),
	];
	return parts.filter(Boolean).join("\n");
}
