// The long-running process (on the Mac mini): owns the pi harness, syncs rlog on a timer,
// and serves conversations to any number of clients over HTTP + server-sent events.
//
//   GET  /api/health                      no auth
//   GET  /api/convos                      list           POST /api/convos {title?, mode?}  create
//   GET  /api/convos/:id/history?n=       recent messages (the CLI)
//   GET  /api/convos/:id/turns            the whole conversation as turns {question, steps, answer, state}
//   GET  /api/convos/:id/events           SSE: agent events (agent.eventRelay) + {type:"settled"} when an input finishes
//   POST /api/convos/:id/messages {text, image?}  submit; returns {submissionId} right away. `image` is a base64
//                                         JPEG of the page, for a playground conversation whose model reads images
//   POST /api/convos/:id/abort            POST /api/convos/:id/mode {mode}   POST /api/convos/:id/compact {instructions?}
//   POST /api/sync                        GET  /api/tables
//   GET  /api/site/revisions              POST /api/site/restore {rev}      the playground site's history
//   POST /api/site/chat/reset             puts the site's chat page back as it shipped
//   GET  /api/site/takes                  POST /api/site/takes {text}       one request answered three ways
//   POST /api/site/takes/keep {take}      POST /api/site/takes/drop
// The playground site itself is served by play.ts on its own port, with its own token.
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import * as agent from "./core/agent.ts";
import { setTimeZone, syncMirror } from "./core/extension.ts";
import * as rlog from "./core/rlog.ts";
import * as site from "./core/site.ts";
import { servePlayground } from "./play.ts";

const PORT = Number(process.env.PORT ?? 8787);
const TOKEN = process.env.PI_SERVER_TOKEN;
// Without a token, only listen on localhost.
// Addresses to listen on, comma-separated. On the mini: localhost and its Tailscale address.
const HOSTS = (process.env.HOST ?? (TOKEN ? "0.0.0.0" : "127.0.0.1")).split(",").map((h) => h.trim()).filter(Boolean);
const SYNC_MINUTES = Number(process.env.SYNC_MINUTES ?? 5);
if (!Number.isFinite(SYNC_MINUTES) || SYNC_MINUTES < 0) throw new Error("Invalid SYNC_MINUTES");
const log = (...a: unknown[]) => console.log(new Date().toISOString(), ...a);
// Builder turns a day, takes included (each counts three). The chat is a page the builder can
// rewrite, so a page that learned to prompt itself stops here.
const BUILD_DAILY = Number(process.env.PI_BUILD_DAILY ?? 150);
function spend(turns: number): boolean {
	const day = new Date().toISOString().slice(0, 10);
	const [was, n] = (rlog.kv.get("build_turns") ?? "").split(" ");
	const used = was === day ? Number(n) : 0;
	if (used + turns > BUILD_DAILY) return false;
	rlog.kv.set("build_turns", `${day} ${used + turns}`);
	return true;
}

// Open SSE responses per conversation, so "settled" reaches everyone watching.
const listeners = new Map<string, Set<ServerResponse>>();
const send = (res: ServerResponse, data: unknown) => res.write(`data: ${JSON.stringify(data)}\n\n`);
const broadcast = (id: string, data: unknown) => listeners.get(id)?.forEach((res) => send(res, data));

function json(res: ServerResponse, status: number, body: unknown) {
	res.writeHead(status, { "Content-Type": "application/json" });
	res.end(JSON.stringify(body));
}

async function body(req: IncomingMessage): Promise<any> {
	let s = "";
	for await (const chunk of req) s += chunk;
	return s ? JSON.parse(s) : {};
}

async function events(id: string, req: IncomingMessage, res: ServerResponse) {
	res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive" });
	const convo = await agent.conversation(id);
	const watch = await convo.watch(agent.ctx);
	const relay = agent.eventRelay(watch.value);
	watch.start(async (call) => {
		if (call.kind === "value") for (const e of relay(call.value)) send(res, e);
	});
	// Sends the headers too, so a client knows it's watching before it submits.
	res.write(": connected\n\n");
	const set = listeners.get(id) ?? new Set();
	set.add(res);
	listeners.set(id, set);
	const ping = setInterval(() => res.write(": ping\n\n"), 25_000);
	req.on("close", () => {
		clearInterval(ping);
		set.delete(res);
		void watch.stop();
	});
}

async function route(req: IncomingMessage, res: ServerResponse) {
	const url = new URL(req.url ?? "/", "http://x");
	const path = url.pathname;
	if (path === "/api/health") return json(res, 200, { ok: true, model: agent.MODEL.modelId, build: { model: agent.BUILD.modelId, images: agent.buildSees() } });
	if (TOKEN && req.headers.authorization !== `Bearer ${TOKEN}`) return json(res, 401, { error: "unauthorized" });

	if (path === "/api/convos" && req.method === "GET") {
		await agent.conversation(); // make sure "main" exists
		return json(res, 200, agent.convos());
	}
	if (path === "/api/convos" && req.method === "POST") {
		const b = await body(req);
		return json(res, 200, await agent.createConvo(b.title || `chat ${agent.convos().length + 1}`, agent.mode(b.mode)));
	}
	if (path === "/api/sync" && req.method === "POST") return json(res, 200, { result: await syncMirror() });
	if (path === "/api/tables") return json(res, 200, agent.playTables());
	if (path === "/api/site/revisions" && req.method === "GET") return json(res, 200, site.revisions(Number(url.searchParams.get("n") ?? 50)));
	if (path === "/api/site/restore" && req.method === "POST") return json(res, 200, { rev: site.restore(String((await body(req)).rev ?? "")) ?? site.head() });

	if (path === "/api/site/chat/reset" && req.method === "POST") return json(res, 200, { rev: site.resetChat() ?? site.head() });
	if (path === "/api/site/takes" && req.method === "GET") return json(res, 200, await agent.takes());
	if (path === "/api/site/takes" && req.method === "POST") {
		const text = String((await body(req)).text ?? "").trim();
		if (!text) return json(res, 400, { error: "say what to build" });
		if (!spend(3)) return json(res, 429, { error: `The builder's daily limit (${BUILD_DAILY} turns) is used up.` });
		await agent.startTakes(text);
		return json(res, 200, await agent.takes());
	}
	if (path === "/api/site/takes/keep" && req.method === "POST") {
		const take = (await body(req)).take;
		if (!site.isTake(take)) return json(res, 400, { error: "take: a, b or c" });
		return json(res, 200, { rev: (await agent.keepTake(take)) ?? site.head() });
	}
	if (path === "/api/site/takes/drop" && req.method === "POST") {
		await agent.dropTakes();
		return json(res, 200, { ok: true });
	}

	const m = path.match(/^\/api\/convos\/([^/]+)\/(\w+)$/);
	if (!m) return json(res, 404, { error: "not found" });
	const [, id, action] = m;
	if (!agent.convos().some((c) => c.id === id)) return json(res, 404, { error: "no such conversation" });

	if (action === "events") return events(id, req, res);
	if (action === "history") return json(res, 200, await agent.history(id, Number(url.searchParams.get("n") ?? 6)));
	if (action === "turns") return json(res, 200, await agent.turns(id));
	if (req.method !== "POST") return json(res, 405, { error: "method not allowed" });
	const b = await body(req);
	const convo = await agent.conversation(id);
	if (action === "messages") {
		const text = String(b.text ?? "");
		// While takes are open the site is about to be replaced by one of them.
		if (convo && agent.convos().find((c) => c.id === id)?.mode === "build" && (await agent.takes())) {
			return json(res, 409, { error: "Keep or drop the three takes first." });
		}
		if (agent.convos().find((c) => c.id === id)?.mode === "build" && !spend(1)) {
			return json(res, 429, { error: `The builder's daily limit (${BUILD_DAILY} turns) is used up.` });
		}
		setTimeZone(id, b.time_zone);
		// Refresh on demand as well as on the timer. If the hub is unreachable
		// the last successful mirror and its timestamp remain usable.
		await backgroundSync();
		// A picture of the page as the user sees it, when the builder's model can look at one.
		const image = typeof b.image === "string" && b.image.length < 3_000_000 && /^[A-Za-z0-9+/=]+$/.test(b.image) ? b.image : undefined;
		const seen = image && agent.buildSees() && agent.convos().find((c) => c.id === id)?.mode === "build";
		const content = seen ? [{ type: "text" as const, text }, { type: "image" as const, data: image, mimeType: "image/jpeg" }] : text;
		const sub = await convo.submit({ type: "input", content }, agent.ctx);
		agent.asked(id, text);
		// Answer right away; the outcome goes out over SSE, so long runs don't hit HTTP timeouts.
		// A playground turn ends by recording the site, whatever became of the turn, so each
		// question is one step that can be undone. `rev` is set when the site changed.
		const record = () => {
			if (agent.convos().find((c) => c.id === id)?.mode !== "build") return undefined;
			try {
				return site.commit(`${id}: ${text}`) ?? undefined;
			} catch (e) {
				log("site commit failed:", (e as Error).message);
				return undefined;
			}
		};
		void sub.wait(agent.ctx).then(
			(s: any) => broadcast(id, { type: "settled", submissionId: sub.id, status: s.status, reason: s.reason, detail: s.detail, rev: record() }),
			(e) => broadcast(id, { type: "settled", submissionId: sub.id, status: "error", reason: String(e?.message ?? e), rev: record() }),
		);
		return json(res, 200, { submissionId: sub.id });
	}
	if (action === "abort") {
		await convo.abort(agent.ctx);
		return json(res, 200, { ok: true });
	}
	if (action === "mode") {
		await agent.setMode(id, agent.mode(b.mode));
		return json(res, 200, { mode: agent.convos().find((c) => c.id === id)?.mode });
	}
	if (action === "compact") {
		await convo.compact(b.instructions || undefined, agent.ctx);
		return json(res, 200, { ok: true });
	}
	return json(res, 404, { error: "not found" });
}

const servers = new Set<ReturnType<typeof createServer>>();
/** One listener per address. An address that isn't up yet (Tailscale before it connects) is retried. */
function listen(host: string) {
	const server = createServer((req, res) => {
		route(req, res).catch((e) => {
			log("error", req.method, req.url, e);
			if (!res.headersSent) json(res, 500, { error: String(e?.message ?? e) });
			else res.end();
		});
	});
	server.requestTimeout = 0; // SSE streams stay open
	server.on("error", (e: NodeJS.ErrnoException) => {
		if (e.code !== "EADDRNOTAVAIL") throw e;
		servers.delete(server);
		log(`${host}:${PORT} isn't available yet; trying again in 30 s`);
		setTimeout(() => listen(host), 30_000).unref();
	});
	servers.add(server);
	server.listen(PORT, host, () => log(`rlog-pi server on http://${host}:${PORT} · ${agent.MODEL.modelId}${TOKEN ? "" : " · no PI_SERVER_TOKEN, localhost only"}`));
}
HOSTS.forEach(listen);
servePlayground(log);

async function backgroundSync() {
	try {
		log("sync:", await syncMirror());
	} catch (e) {
		log("sync failed:", (e as Error).message);
	}
}
if (SYNC_MINUTES > 0) {
	void backgroundSync();
	setInterval(backgroundSync, SYNC_MINUTES * 60_000);
}

async function shutdown() {
	log("shutting down");
	for (const server of servers) server.close();
	await agent.harness.close(agent.ctx);
	process.exit(0);
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
