import test from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

test("legacy mirror, incremental notes and durable Ask", async (t) => {
	const dir = mkdtempSync(join(tmpdir(), "rlog-test-"));
	t.after(() => rmSync(dir, { recursive: true }));
	Object.assign(process.env, {
		RLOG_PI_DATA: dir, RLOG_PI_WORKSPACE: join(dir, "work"), RLOG_URL: "http://hub.test",
		RLOG_TOKEN: "test-read", OPENROUTER_API_KEY: "mock", PI_LOG_DAYS: "7", PI_LOG_CHARS: "1024",
	});
	const legacy = new DatabaseSync(join(dir, "rlog.sqlite"));
	legacy.exec(`CREATE TABLE captures(id TEXT PRIMARY KEY, created_at TEXT, updated_at TEXT, lat REAL, lon REAL,
		h_accuracy REAL, altitude REAL, text TEXT, transcript TEXT, archived_at TEXT, received_at TEXT, source TEXT);
		CREATE VIRTUAL TABLE captures_fts USING fts5(id UNINDEXED, text, transcript, caption);
		INSERT INTO captures(id,text) VALUES ('old','legacy');
		CREATE TABLE kv(k TEXT PRIMARY KEY, v TEXT);
		INSERT INTO kv VALUES ('unrelated','preserved');`);
	legacy.close();

	const now = new Date().toISOString();
	const base = { created_at: now, updated_at: now, deleted: false, attachments: [] };
	const capture = { ...base, id: "abcdef01", seq: 1, transcript: "ferry", attachments: [
		{ id: "photo", kind: "photo", mime: "image/jpeg", caption: "gull", sha256: "hash", present: true },
	] };
	const note = { ...base, id: "01234567", seq: 2, rev: "r2", kind: "note", title: "Harbor",
		daily_date: "2026-11-04", created_at: "2020-01-01T00:00:00Z", text: "# ferry pier" };
	const track = { ...base, id: "track", seq: 3, kind: "track", distance_m: 123, ended_at: now };
	const long = { ...base, id: "large", seq: 4, kind: "note", text: "telescope ".repeat(200) };
	let fail = true;
	let updates = false;
	let calls = 0;
	const requests: any[] = [];
	const visitQueries: string[] = [];
	t.mock.method(globalThis, "fetch", async (url: string, options: RequestInit) => {
		const u = new URL(url);
		if (u.host !== "hub.test") {
			// Exercise the actual Pi provider and streaming response, without a network call.
			requests.push(JSON.parse(String(options.body)));
			const delta = { role: "assistant", content: "- ferry [[abcdef01]] [[01234567]]" };
			const chunk = { id: "mock", object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason: "stop" }] };
			return new Response(`data: ${JSON.stringify(chunk)}\n\ndata: [DONE]\n\n`, { headers: { "content-type": "text/event-stream" } });
		}
		assert.equal(new Headers(options.headers).get("authorization"), "Bearer test-read");
		assert.equal(options.method ?? "GET", "GET");
		if (u.pathname === "/api/health") return Response.json({ notes: 1 });
		if (u.pathname === "/api/visits") {
			visitQueries.push(u.search);
			const page = { url: "https://xkcd.com/3338/", title: "xkcd: Internet Friends", device: "mbp", browser: "brave" };
			return Response.json({ visits: u.searchParams.get("q") === "nothing" ? [] : [
				{ ...page, ts: "2026-12-17T17:20:00.000Z", duration_s: 100 },
				{ ...page, ts: "2026-12-17T17:05:17.526Z", duration_s: 80 },
				{ ...page, ts: "2026-12-17T17:00:00.000Z", url: "https://example.com/", title: null, duration_s: null },
			] });
		}
		assert.equal(u.pathname, "/api/changes");
		assert.equal(u.searchParams.get("notes"), "1");
		calls++;
		switch (u.searchParams.get("since")) {
			case "0": return Response.json({ changes: [capture, note], next: 2, more: true });
			case "2": return fail ? new Response("offline", { status: 503 }) :
				Response.json({ changes: [track, long], next: 4, more: false });
			case "4": if (updates) return Response.json({ changes: [
				{ ...note, seq: 5, text: "revised", title: "Dock" },
				{ ...capture, seq: 6, attachments: [] },
				{ ...long, seq: 7, deleted: true },
			], next: 7, more: false });
		}
		return Response.json({ changes: [], next: Number(u.searchParams.get("since")), more: false });
	});

	const r = await import("../src/core/rlog.ts");
	const pi = await import("../src/core/agent.ts");
	t.after(async () => { await pi.harness.close(pi.ctx); r.db.close(); });
	const { setTimeZone } = await import("../src/core/extension.ts");
	const match = (term: string) => r.db.prepare("SELECT id FROM captures_fts WHERE captures_fts MATCH ? ORDER BY id").all(term).map(row => row.id);
	assert.deepEqual(match("legacy"), ["old"]);
	await assert.rejects(r.sync(), /503/);
	assert.deepEqual(match("legacy"), ["old"]);
	assert.equal(r.kv.get("notes_seq"), undefined);
	fail = false;
	calls = 0;
	await Promise.all([r.sync(), r.sync()]);
	assert.equal(calls, 2);
	assert.equal(r.kv.get("notes_seq"), "4");
	assert.equal(r.kv.get("unrelated"), "preserved");
	assert.deepEqual(match("legacy"), []);
	assert.deepEqual(match("ferry"), [note.id, capture.id]);
	assert.deepEqual(match("gull"), [capture.id]);
	assert.deepEqual(match("harb*"), [note.id]);
	assert.deepEqual(match('"2026-11-04"'), [note.id]);
	assert.equal(r.db.prepare("SELECT distance_m FROM captures WHERE kind='track'").get()?.distance_m, 123);
	assert.equal(r.db.prepare("SELECT sha256 FROM attachments").get()?.sha256, "hash");

	const row = await pi.createConvo("test", "search");
	const c = await pi.conversation(row.id);
	const agent = await c.agent(pi.ctx);
	assert.deepEqual(agent.tools.map(t => t.name).sort(), ["rlog_read", "rlog_search", "rlog_visits", "sql"]);
	const run = async (name: string, args: object) => {
		const tool = agent.tools.find(t => t.name === name)!;
		return JSON.stringify(await (tool.execute as Function)(args));
	};
	assert.match(await run("rlog_search", { query: "Harbor" }), /ferry pier/);
	assert.match(await run("rlog_search", { query: "telescope" }), /large/);
	assert.match(await run("rlog_read", { where: "c.daily_date='2026-11-04'" }), /Harbor/);
	await assert.rejects(run("sql", { sql: "DELETE FROM captures" }), /readonly/i);
	// Browsing history comes live from the hub; repeat visits to a page fold into one line.
	const pages = await run("rlog_visits", { query: " xkcd ", from: "2026-12-17", to: "2026-12-18T08:00:00", limit: 9999 });
	assert.equal(visitQueries[0], "?q=xkcd&from=2026-12-17T00%3A00%3A00.000Z&to=2026-12-18T08%3A00%3A00.000Z&limit=500");
	assert.match(pages, /3 visits\\n2026-12-17T17:20:00.000Z xkcd: Internet Friends <https:\/\/xkcd.com\/3338\/> on mbp, 3 min, x2\\n2026-12-17T17:00:00.000Z \(untitled\) <https:\/\/example.com\/> on mbp"/);
	assert.match(await run("rlog_visits", { query: "nothing" }), /No matching visits/);
	assert.equal(visitQueries[1], "?q=nothing&limit=50");
	await assert.rejects(run("rlog_visits", { from: "last tuesday" }), /from: expected an ISO UTC time/);
	setTimeZone(row.id, "Pacific/Honolulu");
	const sub = await c.submit({ type: "input", content: "ferry?" }, pi.ctx);
	assert.equal((await sub.wait(pi.ctx)).status, "done");
	assert.equal(requests.length, 1);
	const prompt = JSON.stringify(requests[0].messages);
	for (const term of ["Pacific/Honolulu", "ferry pier", "Harbor", "gull", "distance_m: 123"]) assert.ok(prompt.includes(term), term);
	assert.ok(!prompt.includes("telescope"));
	assert.equal(requests[0].provider.zdr, true);
	assert.equal(requests[0].provider.data_collection, "deny");
	assert.match((await pi.turns(row.id))[0].answer, /\[\[abcdef01\]\] \[\[01234567\]\]/);

	await pi.setMode(row.id, "workshop");
	const workshop = await c.agent(pi.ctx);
	assert.deepEqual(workshop.tools.map(t => t.name).sort(), ["rlog_day", "rlog_read", "rlog_search", "rlog_sweep", "rlog_visits", "sql"]);
	assert.match(workshop.tools.find(t => t.name === "sql")!.description, /rlog.captures.*daily_date/);
	const p = r.play();
	assert.throws(() => p.exec("DELETE FROM rlog.captures"), /readonly/i);
	p.close();
	updates = true;
	await r.sync();
	assert.deepEqual(match("harbor OR pier OR gull OR telescope"), []);
	assert.deepEqual(match("dock"), [note.id]);
	assert.equal((await r.sync()).changed, 0);
	assert.equal(pi.convos().find(c => c.id === row.id)?.mode, "workshop");
	assert.equal((await pi.turns(row.id)).length, 1);
});
