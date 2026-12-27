// Serves the playground site to the phone, on its own port and with its own token, apart from the
// agent's API: code the builder wrote runs on this origin, and must not be able to drive the agent.
//
//   GET  /login?token=    sets the cookie the web view keeps, then goes to /
//   GET  /data/…  POST /data/…   the user's data, through the list in core/data.ts
//   GET  /store           the keys of the playground's own storage (?prefix=)
//   GET | PUT | DELETE /store/<key>   one named JSON value (core/store.ts)
//   GET  anything else    a file from the site, or from one of the open takes when the
//                         cookie `take` names it (the app sets that to show a take)
//
// It listens on localhost only. The phone reaches it through `tailscale serve`, which adds the
// HTTPS a web view needs before it allows the camera, the microphone or motion.
// Every reply carries a policy that keeps the page to this origin: it can't load or send anything
// elsewhere, and only script files from the site run (no inline script, so text from a capture
// that ends up in the page as HTML still can't run).
import { timingSafeEqual } from "node:crypto";
import { existsSync, lstatSync, readFileSync } from "node:fs";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { extname } from "node:path";
import { Readable } from "node:stream";
import * as data from "./core/data.ts";
import * as store from "./core/store.ts";
import { hasTakes, isTake, SITE, sitePath, takeRoot } from "./core/site.ts";

const PORT = Number(process.env.PLAY_PORT ?? 8789);
const TOKEN = process.env.PLAY_TOKEN;
const COOKIE = "play";

export const POLICY = [
	"default-src 'none'", "script-src 'self'", "style-src 'self' 'unsafe-inline'", "img-src 'self' data: blob:",
	"media-src 'self' blob:", "font-src 'self' data:", "connect-src 'self'", "worker-src 'self'", "manifest-src 'self'",
	"base-uri 'none'", "form-action 'self'", "frame-ancestors 'none'",
].join("; ");
const HEADERS = {
	"Content-Security-Policy": POLICY,
	"X-Content-Type-Options": "nosniff",
	"Referrer-Policy": "no-referrer",
	"Cache-Control": "no-store",
};
const TYPES: Record<string, string> = {
	".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".mjs": "text/javascript; charset=utf-8",
	".css": "text/css; charset=utf-8", ".json": "application/json; charset=utf-8", ".svg": "image/svg+xml",
	".txt": "text/plain; charset=utf-8", ".png": "image/png", ".jpg": "image/jpeg", ".webmanifest": "application/manifest+json",
};

function reply(res: ServerResponse, status: number, body: string | Uint8Array, headers: Record<string, string> = {}) {
	res.writeHead(status, { ...HEADERS, "Content-Type": "text/plain; charset=utf-8", ...headers });
	res.end(body);
}

const same = (a: string, b: string) => a.length === b.length && timingSafeEqual(Buffer.from(a), Buffer.from(b));

const cookie = (req: IncomingMessage, name: string) =>
	req.headers.cookie?.split(";").map((c) => c.trim().split("=")).find(([k]) => k === name)?.[1];

function allowed(req: IncomingMessage): boolean {
	const bearer = req.headers.authorization?.startsWith("Bearer ") ? req.headers.authorization.slice(7) : undefined;
	return [bearer, cookie(req, COOKIE)].some((t) => t !== undefined && same(t, TOKEN!));
}

async function read(req: IncomingMessage, max: number): Promise<Uint8Array | undefined> {
	const chunks: Buffer[] = [];
	let size = 0;
	for await (const chunk of req) {
		size += chunk.length;
		if (size > max) return undefined;
		chunks.push(chunk);
	}
	return Buffer.concat(chunks);
}

export async function handle(req: IncomingMessage, res: ServerResponse) {
	const url = new URL(req.url ?? "/", "http://x");
	const method = req.method ?? "GET";
	if (url.pathname === "/login") {
		if (!same(url.searchParams.get("token") ?? "", TOKEN!)) return reply(res, 401, "bad token");
		const secure = req.headers["x-forwarded-proto"] === "https" ? "; Secure" : "";
		return reply(res, 302, "", { Location: "/", "Set-Cookie": `${COOKIE}=${TOKEN}; HttpOnly; SameSite=Strict; Path=/; Max-Age=34560000${secure}` });
	}
	if (!allowed(req)) return reply(res, 401, "unauthorized");

	if (url.pathname === "/data" || url.pathname.startsWith("/data/")) {
		// A write must come from the page itself, not from a form or script somewhere else.
		const origin = req.headers.origin;
		if (method !== "GET" && origin && URL.parse(origin)?.host !== req.headers.host) return reply(res, 403, "wrong origin");
		const body = method === "GET" ? undefined : await read(req, 1_000_000);
		const hub = await data.forward(method, url.pathname.slice("/data".length), url.search, { range: req.headers.range }, body);
		const headers: Record<string, string> = {};
		for (const name of ["content-type", "content-length", "content-range", "accept-ranges"]) {
			const value = hub.headers.get(name);
			// fetch has already undone any compression, so the hub's length would be wrong then.
			if (value && !(name === "content-length" && hub.headers.get("content-encoding"))) headers[name] = value;
		}
		res.writeHead(hub.status, { ...HEADERS, ...headers });
		if (!hub.body) return void res.end();
		Readable.fromWeb(hub.body as any).on("error", () => res.destroy()).pipe(res);
		return;
	}

	if (url.pathname === "/store" || url.pathname.startsWith("/store/")) {
		const jsonType = { "Content-Type": "application/json; charset=utf-8" };
		if (url.pathname === "/store" || url.pathname === "/store/") {
			return method === "GET" ? reply(res, 200, JSON.stringify({ keys: store.keys(url.searchParams.get("prefix") ?? "") }), jsonType) : reply(res, 405, "method not allowed");
		}
		let key = "";
		try {
			key = decodeURIComponent(url.pathname.slice("/store/".length));
		} catch {}
		if (!store.validKey(key)) return reply(res, 400, "key: letters, digits and . _ : - (120 at most)");
		if (method === "GET") {
			const value = store.get(key);
			return value === undefined ? reply(res, 404, "null", jsonType) : reply(res, 200, value, jsonType);
		}
		const origin = req.headers.origin;
		if (origin && URL.parse(origin)?.host !== req.headers.host) return reply(res, 403, "wrong origin");
		if (method === "DELETE") {
			store.remove(key);
			return reply(res, 200, "{\"ok\":true}", jsonType);
		}
		if (method !== "PUT") return reply(res, 405, "method not allowed");
		const body = await read(req, store.MAX_VALUE);
		if (!body) return reply(res, 413, "too large");
		try {
			store.set(key, new TextDecoder().decode(body));
		} catch {
			return reply(res, 400, "the body must be JSON");
		}
		return reply(res, 200, "{\"ok\":true}", jsonType);
	}

	if (method !== "GET" && method !== "HEAD") return reply(res, 405, "method not allowed");
	let file: string;
	try {
		const path = decodeURIComponent(url.pathname);
		const take = cookie(req, "take");
		file = sitePath(path.endsWith("/") ? `${path}index.html` : path, isTake(take) && hasTakes() ? takeRoot(take) : SITE);
	} catch {
		return reply(res, 404, "not found");
	}
	if (existsSync(file) && lstatSync(file).isDirectory()) return reply(res, 302, "", { Location: `${url.pathname}/` });
	if (!existsSync(file) || !lstatSync(file).isFile()) return reply(res, 404, "not found");
	reply(res, 200, method === "HEAD" ? "" : readFileSync(file), { "Content-Type": TYPES[extname(file).toLowerCase()] ?? "application/octet-stream" });
}

export function servePlayground(log: (...a: unknown[]) => void) {
	if (!TOKEN) return log("playground: not served (no PLAY_TOKEN)");
	const server = createServer((req, res) => {
		handle(req, res).catch((e) => {
			log("playground error", req.method, req.url, e);
			if (!res.headersSent) reply(res, 500, "error");
			else res.end();
		});
	});
	server.listen(PORT, "127.0.0.1", () => log(`playground on http://127.0.0.1:${PORT}`));
	return server;
}
