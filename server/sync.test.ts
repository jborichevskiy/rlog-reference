// Sync v2 on the hub: revisions, merging, tombstones, the change feed, media by hash.
//   deno task test
import { assert, assertEquals } from "jsr:@std/assert@1.0.13";
import { createApp } from "./app.ts";
import { merge, type Snapshot } from "./revisions.ts";
import { localStorage } from "./storage.local.ts";

const T = "test-token";

async function hub() {
  const dir = await Deno.makeTempDir();
  const storage = await localStorage(dir);
  const app = createApp({ storage, token: T });
  const call = async (method: string, path: string, body?: unknown) => {
    const init: RequestInit = { method, headers: { authorization: `Bearer ${T}` } };
    if (body instanceof Uint8Array) init.body = body as Uint8Array<ArrayBuffer>;
    else if (body !== undefined) {
      init.body = JSON.stringify(body);
      (init.headers as Record<string, string>)["content-type"] = "application/json";
    }
    const res = await app.fetch(new Request(`http://hub${path}`, init));
    return { status: res.status, json: await res.json() };
  };
  return { call, storage, dir };
}

const id = () => crypto.randomUUID();
const T0 = "2026-11-01T10:00:00.000Z", T1 = "2026-11-01T11:00:00.000Z", T2 = "2026-11-01T12:00:00.000Z";

Deno.test("merge: fields changed on one side each keep their change", () => {
  const base: Snapshot = { created_at: T0, updated_at: T0, lat: 1, lon: 2, h_accuracy: null, altitude: null, text: "a", transcript: "t", archived_at: null, kind: null, ended_at: null, distance_m: null, title: null, daily_date: null };
  const head = { ...base, updated_at: T1, archived_at: T1 }; // the inbox archived it
  const mine = { ...base, updated_at: T2, text: "a, edited" }; // the phone edited the note
  const r = merge(head, base, mine);
  assertEquals(r.state.text, "a, edited");
  assertEquals(r.state.archived_at, T1);
  assertEquals(r.state.updated_at, T2);
  assertEquals(r.conflicts, []);
  assert(r.changed);
});

Deno.test("merge: both changed the same field → incoming wins, flagged", () => {
  const base: Snapshot = { created_at: T0, updated_at: T0, lat: null, lon: null, h_accuracy: null, altitude: null, text: "a", transcript: null, archived_at: null, kind: null, ended_at: null, distance_m: null, title: null, daily_date: null };
  const r = merge({ ...base, text: "mac" }, base, { ...base, text: "phone" });
  assertEquals(r.state.text, "phone");
  assertEquals(r.conflicts, ["text"]);
});

Deno.test("merge: no common ancestor → newer updated_at wins whole", () => {
  const head: Snapshot = { created_at: T0, updated_at: T1, lat: null, lon: null, h_accuracy: null, altitude: null, text: "hub", transcript: null, archived_at: null, kind: null, ended_at: null, distance_m: null, title: null, daily_date: null };
  assertEquals(merge(head, null, { ...head, updated_at: T0, text: "old" }).changed, false);
  assertEquals(merge(head, null, { ...head, updated_at: T2, text: "new" }).state.text, "new");
});

Deno.test("hub: push, edit, merge, conflict, archive, delete, feed", async () => {
  const { call } = await hub();
  const cid = id();

  // A new capture gets its first revision.
  const a = await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T0, text: "milk", base_rev: null, device: "phone" });
  assertEquals(a.status, 200);
  const rev1 = a.json.rev;
  assert(rev1);

  // The inbox archives it; the phone, still on rev1, edits the note. Both survive.
  await call("POST", `/api/captures/${cid}/archive`, { archived: true });
  const b = await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T1, text: "milk, eggs", base_rev: rev1, device: "phone" });
  assertEquals(b.json.capture.text, "milk, eggs");
  assert(b.json.capture.archived_at, "archive from the inbox kept");
  assertEquals(b.json.conflicts, []);

  // A Mac and the phone both change the note from the same revision.
  const rev3 = b.json.rev;
  await call("POST", "/api/captures", { ...b.json.capture, id: cid, text: "from mac", base_rev: rev3, device: "mac" });
  const d = await call("POST", "/api/captures", { ...b.json.capture, id: cid, text: "from phone", updated_at: T2, base_rev: rev3, device: "phone" });
  assertEquals(d.json.capture.text, "from phone");
  assertEquals(d.json.conflicts, ["text"]);

  // Re-sending the same thing makes no new revision.
  const before = (await call("GET", `/api/captures/${cid}/revisions`)).json.revisions.length;
  await call("POST", "/api/captures", { ...d.json.capture, id: cid, base_rev: d.json.rev, device: "phone" });
  assertEquals((await call("GET", `/api/captures/${cid}/revisions`)).json.revisions.length, before);
  assertEquals(before, 5); // create, archive, edit, mac, phone

  // The feed: everything from 0, then nothing past the last seq.
  const f = await call("GET", "/api/changes?since=0");
  assertEquals(f.json.changes.length, 1);
  assertEquals(f.json.changes[0].text, "from phone");
  assertEquals((await call("GET", `/api/changes?since=${f.json.next}`)).json.changes, []);

  // Delete: a tombstone in the feed, gone from the list, and an edit can't revive it.
  await call("DELETE", `/api/captures/${cid}?device=phone`);
  const g = await call("GET", `/api/changes?since=${f.json.next}`);
  assertEquals(g.json.changes.map((c: { deleted: boolean }) => c.deleted), [true]);
  assertEquals(g.json.changes[0].text, null);
  assertEquals((await call("GET", "/api/captures")).json.captures, []);
  const h = await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T2, text: "back?", base_rev: d.json.rev });
  assertEquals(h.json.deleted, true);
  assertEquals((await call("GET", "/api/captures")).json.captures, []);
});

Deno.test("hub: old clients (no base_rev) keep last-write-wins", async () => {
  const { call } = await hub();
  const cid = id();
  await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T1, text: "now" });
  await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T0, text: "stale" });
  assertEquals((await call("GET", "/api/captures")).json.captures[0].text, "now");
  await call("POST", "/api/captures", { id: cid, created_at: T0, updated_at: T2, text: "newer" });
  assertEquals((await call("GET", "/api/captures")).json.captures[0].text, "newer");
});

Deno.test("hub: media stored once by hash; uploads and captions show in the feed", async () => {
  const { call, storage } = await hub();
  const c1 = id(), c2 = id(), a1 = id(), a2 = id();
  const photo = (att: string, caption?: string) => [{ id: att, kind: "photo", mime: "image/jpeg", bytes: 3, caption }];
  await call("POST", "/api/captures", { id: c1, created_at: T0, attachments: photo(a1), base_rev: null });
  await call("POST", "/api/captures", { id: c2, created_at: T1, attachments: photo(a2), base_rev: null });
  const seq0 = (await call("GET", "/api/changes?since=0")).json.next;

  const bytes = new Uint8Array([1, 2, 3]);
  const up1 = await call("PUT", `/api/captures/${c1}/attachments/${a1}`, bytes);
  const up2 = await call("PUT", `/api/captures/${c2}/attachments/${a2}`, bytes);
  assertEquals(up1.json.key, up2.json.key);
  assert(up1.json.key.startsWith("sha256/"));
  assertEquals(await storage.blobs.get(up1.json.key), bytes);

  // Both uploads moved their capture forward in the feed.
  const after = await call("GET", `/api/changes?since=${seq0}`);
  assertEquals(after.json.changes.map((c: { id: string }) => c.id).sort(), [c1, c2].sort());
  assert(after.json.changes.every((c: { attachments: { present: boolean }[] }) => c.attachments[0].present));

  // A caption arriving later does too.
  await call("POST", "/api/captures", { id: c1, created_at: T0, attachments: photo(a1, "a mug"), base_rev: null });
  const cap = await call("GET", `/api/changes?since=${after.json.next}`);
  assertEquals(cap.json.changes[0].attachments[0].caption, "a mug");

  // The model that wrote a caption is kept with it, and can arrive on its own.
  const att = async () => (await call("GET", "/api/changes?since=0")).json.changes
    .find((c: { id: string }) => c.id === c1).attachments[0];
  const labelled = (caption: string, caption_model?: string) => ({
    id: c1, created_at: T0, base_rev: null,
    attachments: [{ id: a1, kind: "photo", mime: "image/jpeg", bytes: 3, caption, caption_model }],
  });
  assertEquals((await att()).caption_model, null);
  await call("POST", "/api/captures", labelled("a mug", "model-a"));
  assertEquals((await att()).caption_model, "model-a");
  await call("POST", "/api/captures", labelled("a red mug", "model-b"));
  assertEquals([(await att()).caption, (await att()).caption_model], ["a red mug", "model-b"]);
  // An app that doesn't know about models: the same caption keeps its model, a new one drops it.
  await call("POST", "/api/captures", labelled("a red mug"));
  assertEquals((await att()).caption_model, "model-b");
  await call("POST", "/api/captures", labelled("a blue mug"));
  assertEquals([(await att()).caption, (await att()).caption_model], ["a blue mug", null]);

  // Deleting one capture keeps the shared file for the other.
  await call("DELETE", `/api/captures/${c1}`);
  assertEquals(await storage.blobs.get(up1.json.key), bytes);
  await call("DELETE", `/api/captures/${c2}`);
  assertEquals(await storage.blobs.get(up1.json.key), null);
});

Deno.test("hub: data from before v2 gets a first revision and hashed files", async () => {
  const dir = await Deno.makeTempDir();
  const storage = await localStorage(dir);
  // Bring the schema up, then plant a v1-style row and file underneath it.
  await createApp({ storage, token: T }).fetch(new Request("http://hub/api/health"));
  const cid = id(), aid = id(), oldKey = `captures/${cid}/${aid}.jpg`;
  await storage.db.batch([
    { sql: `INSERT INTO captures (id, created_at, updated_at, text, received_at) VALUES (?, ?, ?, 'old', ?)`, args: [cid, T0, T0, T0] },
    { sql: `INSERT INTO attachments (id, capture_id, kind, mime, bytes, blob_key, present) VALUES (?, ?, 'photo', 'image/jpeg', 3, ?, 1)`, args: [aid, cid, oldKey] },
  ]);
  await storage.blobs.put(oldKey, new Uint8Array([9, 9, 9]));

  const app = createApp({ storage, token: T }); // a restart runs the backfill
  const res = await app.fetch(new Request("http://hub/api/changes?since=0", { headers: { authorization: `Bearer ${T}` } }));
  const { changes } = await res.json();
  assertEquals(changes.length, 1);
  assert(changes[0].rev);
  assert(changes[0].attachments[0].blob_key.startsWith("sha256/"));
  assertEquals(await storage.blobs.get(oldKey), null);
  assertEquals(await storage.blobs.get(changes[0].attachments[0].blob_key), new Uint8Array([9, 9, 9]));
});

Deno.test("hub: library photos keep source, taken_at, meta and a preview", async () => {
  const { call, storage } = await hub();
  const cid = id(), aid = id();
  const meta = { exif: { LensModel: "iPhone 18 Pro back camera" }, tiff: { Model: "iPhone 18 Pro" }, width: 4032 };
  const att = { id: aid, kind: "photo", mime: "image/heic", bytes: 3, source: "photos-library", taken_at: "2026-11-19T09:30:00Z", meta };
  await call("POST", "/api/captures", { id: cid, created_at: T0, attachments: [att], base_rev: null });
  const heic = new Uint8Array([4, 5, 6]), jpeg = new Uint8Array([7, 8, 9]);
  await call("PUT", `/api/captures/${cid}/attachments/${aid}`, heic);
  const pre = await call("PUT", `/api/captures/${cid}/attachments/${aid}/preview`, jpeg);
  assertEquals(pre.status, 200);

  const a = (await call("GET", "/api/changes?since=0")).json.changes[0].attachments[0];
  assertEquals(a.source, "photos-library");
  assertEquals(a.taken_at, "2026-11-19T09:30:00.000Z");
  assertEquals(a.meta, meta);
  assertEquals(a.preview_key, pre.json.key);
  assertEquals((await call("GET", "/api/captures")).json.captures[0].attachments[0].meta, meta);

  // The preview is served as a JPEG, the original as what it is.
  const get = (key: string) => createApp({ storage, token: T }).fetch(new Request(`http://hub/media/${key}`, { headers: { authorization: `Bearer ${T}` } }));
  assertEquals((await get(pre.json.key)).headers.get("content-type"), "image/jpeg");
  assertEquals((await get(a.blob_key)).headers.get("content-type"), "image/heic");

  // A later push without them (an older app, or a caption arriving) changes nothing.
  await call("POST", "/api/captures", { id: cid, created_at: T0, attachments: [{ id: aid, kind: "photo", mime: "image/heic", caption: "a fern" }], base_rev: null });
  const b = (await call("GET", "/api/changes?since=0")).json.changes[0].attachments[0];
  assertEquals([b.source, b.caption, b.meta], ["photos-library", "a fern", meta]);

  assertEquals((await call("POST", "/api/captures", { id: id(), created_at: T0, attachments: [{ ...att, id: id(), meta: "nope" }] })).status, 400);
});

Deno.test("hub: one photo deleted from a capture that stays", async () => {
  const { call, storage } = await hub();
  const cid = id(), other = id(), a1 = id(), a2 = id(), a3 = id();
  const photo = (i: string) => ({ id: i, kind: "photo", mime: "image/jpeg", bytes: 3 });
  await call("POST", "/api/captures", { id: cid, created_at: T0, attachments: [photo(a1), photo(a2)], base_rev: null });
  await call("POST", "/api/captures", { id: other, created_at: T1, attachments: [photo(a3)], base_rev: null });
  const one = new Uint8Array([1, 1, 1]), two = new Uint8Array([2, 2, 2]);
  const up1 = await call("PUT", `/api/captures/${cid}/attachments/${a1}`, one);
  const up2 = await call("PUT", `/api/captures/${cid}/attachments/${a2}`, two);
  await call("PUT", `/api/captures/${other}/attachments/${a3}`, two); // same bytes as a2
  const pre = await call("PUT", `/api/captures/${cid}/attachments/${a1}/preview`, new Uint8Array([3, 3, 3]));
  const seq = (await call("GET", "/api/changes?since=0")).json.next;

  const del = await call("DELETE", `/api/captures/${cid}/attachments/${a1}?device=phone`);
  assertEquals(del.json.blobs_deleted, 2); // its file and its preview
  assertEquals(await storage.blobs.get(up1.json.key), null);
  assertEquals(await storage.blobs.get(pre.json.key), null);

  // Devices learn of it from the feed; the capture and its other photo are untouched.
  const f = (await call("GET", `/api/changes?since=${seq}`)).json.changes;
  assertEquals(f.length, 1);
  assertEquals(f[0].deleted, false);
  assertEquals(f[0].attachments.map((a: { id: string }) => a.id), [a2]);
  assertEquals(f[0].deleted_attachments, [a1]);
  assertEquals((await call("GET", "/api/captures")).json.captures.find((c: { id: string }) => c.id === cid).attachments.length, 1);

  // A device that hasn't heard yet can't bring it back, by push or by upload.
  const again = await call("POST", "/api/captures", { id: cid, created_at: T0, attachments: [photo(a1), photo(a2)], base_rev: null });
  assertEquals(again.json.capture.attachments.map((a: { id: string }) => a.id), [a2]);
  assertEquals((await call("PUT", `/api/captures/${cid}/attachments/${a1}`, one)).json.deleted, true);
  assertEquals(await storage.blobs.get(up1.json.key), null);

  // A file shared with another capture's photo stays until the last one goes.
  await call("DELETE", `/api/captures/${cid}/attachments/${a2}`);
  assertEquals(await storage.blobs.get(up2.json.key), two);
  await call("DELETE", `/api/captures/${other}/attachments/${a3}`);
  assertEquals(await storage.blobs.get(up2.json.key), null);
  // Twice is fine.
  assertEquals((await call("DELETE", `/api/captures/${other}/attachments/${a3}`)).status, 200);
});

Deno.test("hub: a track is a capture with an end and a length; its points carry its id", async () => {
  const { call } = await hub();
  const tid = id();

  // The phone starts a track, then ends it.
  const a = await call("POST", "/api/captures", { id: tid, created_at: T0, updated_at: T0, kind: "track", base_rev: null, device: "phone" });
  assertEquals(a.json.capture.kind, "track");
  assertEquals(a.json.capture.ended_at, null);
  const b = await call("POST", "/api/captures", {
    id: tid, created_at: T0, updated_at: T1, kind: "track", ended_at: T1, distance_m: 5230.5, base_rev: a.json.rev, device: "phone",
  });
  assertEquals(b.json.capture.distance_m, 5230.5);

  // An app from before tracks edits the note: it sends none of the track fields, and they stay.
  const c = await call("POST", "/api/captures", { id: tid, created_at: T0, updated_at: T2, text: "ridge loop", base_rev: b.json.rev, device: "mac" });
  assertEquals(c.json.capture.text, "ridge loop");
  assertEquals(c.json.capture.kind, "track");
  assertEquals(c.json.capture.ended_at, T1);
  assertEquals(c.json.capture.distance_m, 5230.5);
  // The same from an app with no base revision at all.
  const d = await call("POST", "/api/captures", { id: tid, created_at: T0, updated_at: "2026-11-01T13:00:00.000Z", text: "ridge loop!" });
  assertEquals(d.json.capture.kind, "track");
  assertEquals((await call("GET", "/api/captures")).json.captures[0].distance_m, 5230.5);

  // Points: some on the track, one not.
  const pts = [
    { id: id(), ts: T0, lat: 1, lon: 2, track_id: tid },
    { id: id(), ts: T1, lat: 1.001, lon: 2, track_id: tid },
    { id: id(), ts: T2, lat: 1.002, lon: 2 },
  ];
  assertEquals((await call("POST", "/api/locations", pts)).json.count, 3);
  const all = (await call("GET", "/api/locations")).json.locations;
  assertEquals(all.map((p: { track_id: string | null }) => p.track_id), [tid, tid, null]);
  assertEquals((await call("GET", `/api/locations?track=${tid}`)).json.locations.length, 2);
});

const daily = { id: "8fa8ca90-4ed7-85fd-a4c7-3a77f8dac611", created_at: T0,
  kind: "note", daily_date: "2026-12-12", title: "Plans", text: "first" };

for (const scenario of ["offline older", "offline newer", "concurrent", "deleted"]) {
  Deno.test("notes: " + scenario + " preserves both bodies on retry", async () => {
    const { call } = await hub();
    const push = async (data: object) => (await call("POST", "/api/notes", { ...daily, ...data })).json;
    const base = await push({ text: "draft" });
    assert(base.note_received);
    await push({ base_rev: base.rev, updated_at: T1 });
    if (scenario === "deleted") await call("DELETE", "/api/captures/" + daily.id);
    const edit = { text: "second", updated_at: scenario === "offline older" ? T0 : T2,
      base_rev: scenario.startsWith("offline") ? null : base.rev };
    const result = await push(edit);
    assert(result.note_received);
    assertEquals(result.recovery.daily_date, null);
    assert(result.recovery.title.startsWith("Recovery copy"));
    if (scenario === "deleted") {
      assert(result.capture.deleted);
      assertEquals(result.recovery.text, "second");
      const history = (await call("GET", "/api/captures/" + daily.id + "/revisions")).json;
      assert(history.revisions.some((r: {data?: Snapshot}) => r.data?.text === "first"));
    } else {
      assertEquals([result.capture.text, result.recovery.text].sort(), ["first", "second"]);
      await push({ text: "third", base_rev: result.rev });
    }
    const retry = await push(edit);
    assertEquals(retry.recovery.id, result.recovery.id);
    if (scenario !== "deleted") assertEquals(retry.capture.text, "third");
    assertEquals((await call("GET", "/api/changes?notes=1")).json.changes.length, 2);
    assertEquals((await call("GET", "/api/changes")).json.changes.length, 0);
    assertEquals((await call("GET", "/api/captures")).json.captures.length, 0);
  });
}

Deno.test("notes: omitted metadata, independent edits and invalid daily IDs", async () => {
  const { call } = await hub();
  assertEquals((await call("POST", "/api/notes", { ...daily, id: id() })).status, 400);
  const a = (await call("POST", "/api/notes", daily)).json;
  await call("POST", "/api/notes", { ...daily, base_rev: a.rev, title: "new" });
  for (const base_rev of [a.rev, null]) {
    const b = (await call("POST", "/api/captures", { id: daily.id, created_at: T0,
      base_rev, updated_at: T2, text: "older app" })).json;
    assertEquals(b.capture.title, "new");
    assertEquals(b.capture.daily_date, daily.daily_date);
    assertEquals(b.capture.kind, "note");
    assertEquals(b.capture.text, "older app");
    assertEquals(b.recovery, null);
  }
});

Deno.test("notes: lost acknowledgement followed by deletion recovers exactly once", async () => {
  const { call } = await hub();
  const push = async () => (await call("POST", "/api/notes", daily)).json;
  await push();
  await call("DELETE", "/api/captures/" + daily.id);
  const retry = await push();
  assertEquals(retry.recovery.text, daily.text);
  assertEquals((await push()).recovery.id, retry.recovery.id);
});

Deno.test("notes: deleting a linked capture keeps the embedded bytes", async () => {
  const { call, storage } = await hub();
  const source = id(), original = id(), embedded = id();
  const photo = (id: string) => [{ id, kind: "photo", mime: "image/jpeg" }];
  const bytes = new Uint8Array([3, 1, 4]);
  await call("POST", "/api/captures", { id: source, created_at: T0, attachments: photo(original) });
  await call("POST", "/api/notes", { ...daily, attachments: photo(embedded) });
  const first = await call("PUT", `/api/captures/${source}/attachments/${original}`, bytes);
  const second = await call("PUT", `/api/captures/${daily.id}/attachments/${embedded}`, bytes);
  assertEquals(first.json.key, second.json.key);
  await call("DELETE", "/api/captures/" + source);
  assertEquals(await storage.blobs.get(second.json.key), bytes);
});

Deno.test("visits: kept beside captures, resent ones update, searchable by word and time", async () => {
  const { call } = await hub();
  const v = (n: number, ts: string, url: string, title: string | null, device = "mbp") =>
    ({ id: `brave:mbp:Default:${n}`, ts, url, title, device, browser: "brave", duration_s: 12.5 });
  const sent = [
    v(1, T0, "https://example.com/events/film-night", "Film night at the Roxy"),
    v(2, T1, "https://example.com/100%_off", null),
    v(3, T2, "https://mail.example.com/inbox", "Inbox", "iphone"),
  ];
  assertEquals((await call("POST", "/api/visits", sent)).json.count, 3);
  // The title arrived after the first send.
  await call("POST", "/api/visits", [{ ...sent[1], title: "Sale" }]);
  const all = (await call("GET", "/api/visits")).json.visits;
  assertEquals(all.map((r: { title: string }) => r.title), ["Inbox", "Sale", "Film night at the Roxy"]);
  const find = async (query: string) => (await call("GET", `/api/visits?${query}`)).json.visits.length;
  assertEquals(await find("q=roxy+film"), 1);
  assertEquals(await find("q=100%25_"), 1);
  assertEquals(await find("q=%25"), 1);
  assertEquals(await find(`from=${T1}`), 2);
  assertEquals(await find("device=iphone"), 1);
  assertEquals(await find("limit=1"), 1);
  assertEquals((await call("POST", "/api/visits", [{ ...sent[0], url: "" }])).status, 400);
  // A collector takes back a row; an id the hub never had is not an error.
  assertEquals((await call("DELETE", "/api/visits", [sent[2].id, "brave:mbp:Default:99"])).json.count, 2);
  assertEquals(await find(""), 2);
  assertEquals(await find("device=iphone"), 0);
  assertEquals((await call("DELETE", "/api/visits", [""])).status, 400);
  // Nothing reaches the capture feed.
  assertEquals((await call("GET", "/api/captures")).json.captures, []);
});

Deno.test("pages: the text of a page is found through its visits, replaced when sent again, and taken back", async () => {
  const { call } = await hub();
  const visit = (n: number, url: string, title: string) =>
    ({ id: `brave:mbp:Default:${n}`, ts: T0, url, title, device: "mbp", browser: "brave", duration_s: 1 });
  await call("POST", "/api/visits", [
    visit(1, "https://example.com/soup", "Dinner ideas"),
    visit(2, "https://shop.example.com/pots", "Pots"),
    visit(3, "https://notexample.com/", "Other"),
  ]);
  const page = (url: string, text: string, title = "t") => ({ url, title, text, device: "mbp", ts: T1 });
  const sent = await call("POST", "/api/pages", [
    page("https://example.com/soup", "Simmer the lentils with crème fraîche and cumin."),
    page("https://shop.example.com/pots", "Cast iron, enamelled."),
    page("https://notexample.com/", "Cast away."),
  ]);
  assertEquals([sent.json.count, sent.json.changed], [3, 3]);
  const find = async (q: string) =>
    (await call("GET", `/api/visits?q=${encodeURIComponent(q)}`)).json.visits.map((v: { url: string }) => v.url).sort();
  assertEquals(await find("lentil"), ["https://example.com/soup"]);
  // A word each from the title and the text; accents and case don't matter.
  assertEquals(await find("dinner CREME"), ["https://example.com/soup"]);
  assertEquals(await find("cast"), ["https://notexample.com/", "https://shop.example.com/pots"]);
  // Words are only words: a quote or AND is no search syntax.
  assertEquals(await find('"lentils'), ["https://example.com/soup"]);
  assertEquals(await find("lentils AND"), ["https://example.com/soup"]);
  assertEquals(await find("lentils NOT"), []);
  // A search says where in the page it matched; a visit found by its title alone has nothing to show.
  const hits = (await call("GET", "/api/visits?q=dinner+lentil")).json.visits;
  assertEquals(hits[0].excerpt, "Simmer the \u0002lentils\u0003 with crème fraîche and cumin.");
  assertEquals((await call("GET", "/api/visits?q=pots")).json.visits[0].excerpt, null);
  assertEquals("excerpt" in (await call("GET", "/api/visits")).json.visits[0], false);
  // The same text again changes nothing; new text replaces the old.
  assertEquals((await call("POST", "/api/pages", [page("https://example.com/soup", "Simmer the lentils with crème fraîche and cumin.")])).json.changed, 0);
  assertEquals((await call("POST", "/api/pages", [page("https://example.com/soup", "Now a page about bread.")])).json.changed, 1);
  assertEquals(await find("lentil"), []);
  assertEquals(await find("bread"), ["https://example.com/soup"]);
  const got = await call("GET", "/api/pages?url=" + encodeURIComponent("https://example.com/soup"));
  assertEquals([got.json.page.text, got.json.page.first_at, got.json.page.chars], ["Now a page about bread.", T1, 23]);
  assertEquals((await call("GET", "/api/pages?url=nope")).json, { page: null });
  assertEquals((await call("POST", "/api/pages", [page("https://example.com/x", "")])).status, 400);
  // A whole site goes with its subdomains, and a site whose name only ends the same stays.
  assertEquals((await call("DELETE", "/api/pages", { host: "example.com" })).json.count, 2);
  assertEquals(await find("cast"), ["https://notexample.com/"]);
  assertEquals((await call("DELETE", "/api/pages", { urls: ["https://notexample.com/", "https://gone.example/"] })).json.count, 1);
  assertEquals(await find("cast"), []);
  assertEquals((await call("DELETE", "/api/pages", {})).status, 400);
});
