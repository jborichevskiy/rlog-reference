// Browsing history → the hub's `visits` table.
//   deno task history            read the browsers, then send what the hub doesn't have
//   deno task history --local    read only; send nothing
//   ./install.sh                 run it every 5 minutes (a LaunchAgent, with --quiet)
//
// Each run copies every visit into an archive of its own first
// (~/Library/Application Support/rlog-collector/history.db), because browsers delete
// history after about 90 days and the hub may be unreachable. Sending is a separate step
// from that archive, so a failed run loses nothing and the next one catches up.
//
// A row sent by mistake (the archive's `keep` changed since) is taken back from the hub the same way.
//
// To add a browser (Safari on a Mac signed in to iCloud, for the phone's history), write
// a function like `brave` that returns Visit rows and add it to SOURCES. `device` is
// where the page was opened; `collector` is this machine and only keeps ids apart.
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";

interface Visit {
  /** Stable across runs and unique across machines, browsers and profiles. */
  id: string;
  ts: string;
  url: string;
  title: string | null;
  device: string;
  browser: string;
  profile: string;
  duration_s: number | null;
  /** 0 for a row the hub shouldn't get: a redirect hop, a reload, a frame inside a page. */
  keep: number;
}

const HOME = Deno.env.get("HOME")!;
const DIR = Deno.env.get("RLOG_COLLECTOR_DIR") ?? join(HOME, "Library/Application Support/rlog-collector");
const COLLECTOR = Deno.env.get("RLOG_DEVICE") ?? Deno.hostname().replace(/\.local$/, "");
/** Each run rereads this much, since a visit's title and duration are filled in late. */
const OVERLAP_MS = 2 * 86_400_000;
/** For the scheduled run: say something only when there was something new, or a problem. */
const QUIET = Deno.args.includes("--quiet");
const stamp = () => (QUIET ? new Date().toISOString() + " " : "");

await Deno.mkdir(join(DIR, "snapshots"), { recursive: true });
const archive = new DatabaseSync(join(DIR, "history.db"));
archive.exec(`
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS visits (
  id TEXT PRIMARY KEY, ts TEXT NOT NULL, url TEXT NOT NULL, title TEXT, device TEXT NOT NULL,
  browser TEXT NOT NULL, profile TEXT NOT NULL, duration_s REAL, keep INTEGER NOT NULL,
  sent INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS visits_ts ON visits(ts);
CREATE INDEX IF NOT EXISTS visits_unsent ON visits(sent) WHERE sent = 0;
`);
// Raise when the rule for `keep` changes: the next run rereads everything the browsers still
// have, so old rows get the new answer. 1: keep the page a redirect lands on, not its first hop.
const RULES = 1;
const rules = Number((archive.prepare("PRAGMA user_version").get() as { user_version: number }).user_version);

/** Names for other devices a browser syncs visits in from: { "<sync id>": "iphone" }. */
const deviceNames: Record<string, string> = await Deno.readTextFile(join(DIR, "devices.json"))
  .then(JSON.parse, () => ({}));

async function exists(path: string) {
  return await Deno.stat(path).then(() => true, () => false);
}

/** Visits since `sinceMs` from every Brave profile. */
async function brave(sinceMs: (profile: string) => number): Promise<Visit[]> {
  const root = join(HOME, "Library/Application Support/BraveSoftware/Brave-Browser");
  const out: Visit[] = [];
  if (!(await exists(root))) return out;
  for await (const entry of Deno.readDir(root)) {
    const file = join(root, entry.name, "History");
    if (!entry.isDirectory || !(await exists(file))) continue;
    // Brave holds a lock on the file while it runs, so read a copy.
    const copy = await Deno.makeTempFile({ prefix: "rlog-history-" });
    try {
      await Deno.copyFile(file, copy);
      // The first copy of each profile is kept whole, in case this reader missed something.
      const snapshot = join(DIR, "snapshots", `brave-${entry.name}.sqlite`);
      if (!(await exists(snapshot))) await Deno.copyFile(copy, snapshot);
      const db = new DatabaseSync(copy, { readOnly: true });
      // Times are microseconds since 1601, too big for a JS number until divided.
      // 0x20000000 marks the last visit of a redirect chain, the page that was shown. (0x10000000
      // is the first: for a t.co link that is the shortener, not the page.) 3, 4: frames; 8: reload.
      const rows = db.prepare(`
        SELECT v.id, v.visit_time / 1000 - 11644473600000 AS ms, u.url, u.title,
               v.visit_duration / 1000000.0 AS duration_s, v.originator_cache_guid AS origin,
               (v.transition & 0x20000000) != 0 AND (v.transition & 0xff) NOT IN (3, 4, 8) AS keep
        FROM visits v JOIN urls u ON u.id = v.url
        WHERE v.visit_time / 1000 - 11644473600000 >= ? ORDER BY v.visit_time`).all(sinceMs(entry.name));
      db.close();
      for (const r of rows as Record<string, string | number | null>[]) {
        const origin = r.origin ? String(r.origin) : null;
        out.push({
          id: `brave:${COLLECTOR}:${entry.name}:${r.id}:${r.ms}`,
          ts: new Date(Number(r.ms)).toISOString(),
          url: String(r.url),
          title: r.title ? String(r.title) : null,
          device: origin ? deviceNames[origin] ?? `sync:${origin}` : COLLECTOR,
          browser: "brave",
          profile: entry.name,
          duration_s: r.duration_s ? Number(r.duration_s) : null,
          keep: Number(r.keep),
        });
      }
    } finally {
      await Deno.remove(copy);
    }
  }
  return out;
}

const SOURCES = { brave };

const save = archive.prepare(`
  INSERT INTO visits (id, ts, url, title, device, browser, profile, duration_s, keep)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(id) DO UPDATE SET title = excluded.title, duration_s = excluded.duration_s, keep = excluded.keep,
    -- A row that stops being kept stays marked as sent until the hub has dropped it.
    sent = CASE WHEN excluded.keep THEN 0 ELSE sent END
  WHERE title IS NOT excluded.title OR duration_s IS NOT excluded.duration_s OR keep IS NOT excluded.keep`);
const newest = archive.prepare(`SELECT max(ts) AS ts FROM visits WHERE browser = ? AND profile = ?`);

for (const [browser, read] of Object.entries(SOURCES)) {
  const visits = await read((profile) => {
    const last = (newest.get(browser, profile) as { ts: string | null }).ts;
    return last && rules >= RULES ? Date.parse(last) - OVERLAP_MS : 0;
  });
  let changed = 0;
  archive.exec("BEGIN");
  for (const v of visits) {
    changed += Number(save.run(v.id, v.ts, v.url, v.title, v.device, v.browser, v.profile, v.duration_s, v.keep).changes);
  }
  archive.exec("COMMIT");
  if (!QUIET || changed) console.log(`${stamp()}${browser}: read ${visits.length} visits, ${changed} new or changed`);
}

archive.exec(`PRAGMA user_version = ${RULES}`);

const total = archive.prepare(
  `SELECT count(*) AS n, min(ts) AS first, max(ts) AS last, sum(keep) AS kept, sum(keep AND NOT sent) AS unsent,
          sum(sent AND NOT keep) AS stray FROM visits`,
).get() as Record<string, number | string>;
if (!QUIET) {
  console.log(
    `archive: ${total.n} visits, ${total.first} to ${total.last}; ${total.kept} for the hub, ${total.unsent} not sent yet` +
      (Number(total.stray) ? `, ${total.stray} to take back` : ""),
  );
}

// ---------------------------------------------------------------------------
// Sending. RLOG_URL and RLOG_TOKEN, or the hub in server/.env.

async function hub(): Promise<{ url?: string; token?: string }> {
  const env = await Deno.readTextFile(new URL("../server/.env", import.meta.url)).catch(() => "");
  const file = Object.fromEntries(env.split("\n").map((l) => l.match(/^(\w+)=(.*)$/)?.slice(1) ?? []).filter((p) => p.length));
  return {
    url: (Deno.env.get("RLOG_URL") ?? file.CAPTURE_URL)?.replace(/\/$/, ""),
    token: Deno.env.get("RLOG_TOKEN") ?? file.CAPTURE_TOKEN,
  };
}

if (!Deno.args.includes("--local") && Number(total.unsent) + Number(total.stray) > 0) {
  const { url, token } = await hub();
  if (!url || !token) {
    console.log(stamp() + "no hub set (RLOG_URL, RLOG_TOKEN); kept locally");
    Deno.exit(0);
  }
  const next = archive.prepare(
    `SELECT id, ts, url, title, device, browser, duration_s FROM visits WHERE keep AND NOT sent ORDER BY ts LIMIT 1000`,
  );
  const stray = archive.prepare(`SELECT id FROM visits WHERE sent AND NOT keep ORDER BY ts LIMIT 1000`);
  const mark = archive.prepare(`UPDATE visits SET sent = ? WHERE id = ?`);
  const counts = { POST: 0, DELETE: 0 };
  /** Sends batches until `next` runs dry, marking each as it lands. */
  async function drain(method: "POST" | "DELETE", next: () => Record<string, unknown>[], body: (rows: Record<string, unknown>[]) => unknown) {
    for (let batch = next(); batch.length; batch = next()) {
      const res = await fetch(`${url}/api/visits`, {
        method,
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: JSON.stringify(body(batch)),
        signal: AbortSignal.timeout(30_000),
      }).catch((e) => e as Error);
      if (res instanceof Error || !res.ok) {
        // An older hub answers 404 to either method.
        const old = !(res instanceof Error) && (res.status === 404 || res.status === 405);
        const why = res instanceof Error ? res.message : old ? `this hub has no ${method} /api/visits yet` : `${res.status} ${await res.text()}`;
        console.log(`${stamp()}sent ${counts.POST}, took back ${counts.DELETE}, then stopped: ${why}. The rest stays in the archive for the next run.`);
        Deno.exit(res instanceof Error || old ? 0 : 1);
      }
      archive.exec("BEGIN");
      for (const v of batch) mark.run(method === "POST" ? 1 : 0, String(v.id));
      archive.exec("COMMIT");
      counts[method] += batch.length;
    }
  }
  await drain("POST", () => next.all(), (rows) => rows);
  await drain("DELETE", () => stray.all(), (rows) => rows.map((r) => r.id));
  console.log(`${stamp()}sent ${counts.POST}${counts.DELETE ? `, took back ${counts.DELETE}` : ""} to ${url}`);
}
