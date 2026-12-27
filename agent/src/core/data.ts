// What the playground may ask of the hub. The page calls /data/… on its own origin and never
// holds a hub token; this forwards the requests listed in RULES and refuses everything else, so
// a route added to the hub later stays closed until it is listed here. Reads go out with the
// read-only token, writes with RLOG_WRITE_TOKEN (without one, writes are refused).
//
// The builder agent sees the same routes through `shape`, with every piece of free text replaced
// by its size: text someone else wrote (a shared page, a transcript) never reaches the model that
// writes the page's code.
import { BASE } from "./rlog.ts";
import * as store from "./store.ts";

const READ_TOKEN = process.env.RLOG_TOKEN ?? process.env.CAPTURE_TOKEN;
const WRITE_TOKEN = process.env.RLOG_WRITE_TOKEN;
/** The name the hub's revisions give every write that came through here. */
export const DEVICE = "playground";
const UUID = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
const MAX_BODY = 1_000_000;
// Writes a minute, over everything: a page stuck in a loop can't flood the hub.
const WRITES_PER_MINUTE = 60;

type Rule = { method: "GET" | "POST"; path: RegExp; doc: string; hub: (m: RegExpMatchArray) => string; about: string };
// Not here on purpose: every DELETE, attachment uploads, and the notes' post / preview / publish
// routes (publishing puts text on the public internet).
const RULES: Rule[] = [
	{ method: "GET", path: /^\/captures$/, doc: "/captures", hub: () => "/api/captures", about: "?before=&limit= → { captures, next_before }: captures and tracks, newest first, with attachments" },
	{ method: "GET", path: /^\/changes$/, doc: "/changes", hub: () => "/api/changes", about: "?since=&limit=&notes=1 → { changes, next, more }: everything changed after `since`, oldest change first; notes=1 includes notes" },
	{ method: "GET", path: new RegExp(`^/captures/(${UUID})/revisions$`), doc: "/captures/:id/revisions", hub: (m) => `/api/captures/${m[1]}/revisions`, about: "→ { revisions }: every past state of one capture" },
	{ method: "GET", path: /^\/locations$/, doc: "/locations", hub: () => "/api/locations", about: "?from=&to=&track= (ISO UTC) → { locations }: GPS points, oldest first, 20000 at most a call; page by `from`" },
	{ method: "GET", path: /^\/visits$/, doc: "/visits", hub: () => "/api/visits", about: "?from=&to=&q=&device=&limit= → { visits }: browsing history, newest first" },
	{ method: "GET", path: /^\/media\/(sha256\/[0-9a-f]{2}\/[0-9a-f]{64})$/, doc: "/media/:blob_key", hub: (m) => `/media/${m[1]}`, about: "a photo or recording by an attachment's blob_key or preview_key; use as <img src> or <audio src>" },
	{ method: "POST", path: /^\/captures$/, doc: "/captures", hub: () => "/api/captures", about: "create or edit a capture: { id (new UUID), created_at, text, lat?, lon?, base_rev (the rev being edited) }" },
	{ method: "POST", path: /^\/notes$/, doc: "/notes", hub: () => "/api/notes", about: "create or edit a note: as /captures, with kind 'note', title?, daily_date?" },
	{ method: "POST", path: new RegExp(`^/captures/(${UUID})/archive$`), doc: "/captures/:id/archive", hub: (m) => `/api/captures/${m[1]}/archive`, about: "{ archived: true | false }" },
];

/** The routes, one line each, for the builder's prompt. */
export const ROUTES = RULES.map((r) => `${r.method} /data${r.doc} ${r.about}`).join("\n");

const json = (status: number, body: unknown) => Response.json(body, { status });
let writes: number[] = [];

/**
 * Answers one request from the page. `path` is what follows /data, `search` the query string with
 * its "?" (or ""). The reply is the hub's, passed through.
 */
export async function forward(method: string, path: string, search: string, headers: { range?: string }, body?: Uint8Array): Promise<Response> {
	const rule = RULES.find((r) => r.method === method && r.path.test(path));
	if (!rule) return json(403, { error: "not allowed from the playground" });
	if (!BASE || !READ_TOKEN) return json(503, { error: "the hub isn't configured" });
	const url = BASE + rule.hub(path.match(rule.path)!) + search;
	if (method === "GET") {
		return fetch(url, { headers: { Authorization: `Bearer ${READ_TOKEN}`, ...(headers.range ? { Range: headers.range } : {}) }, signal: AbortSignal.timeout(30_000) });
	}
	if (!WRITE_TOKEN) return json(403, { error: "writes are off (no RLOG_WRITE_TOKEN)" });
	const now = Date.now();
	writes = writes.filter((t) => now - t < 60_000);
	if (writes.length >= WRITES_PER_MINUTE) return json(429, { error: "too many writes; wait a minute" });
	if (!body || body.byteLength > MAX_BODY) return json(413, { error: "body missing or too large" });
	let data: any;
	try {
		data = JSON.parse(new TextDecoder().decode(body));
	} catch {
		return json(400, { error: "invalid JSON" });
	}
	if (!data || typeof data !== "object" || Array.isArray(data)) return json(400, { error: "expected an object" });
	// Every write is marked, so the hub's revisions show what the playground did.
	data.device = DEVICE;
	// Files go up by another route, which isn't open; a capture made here has none.
	delete data.attachments;
	writes.push(now);
	return fetch(url, { method: "POST", headers: { Authorization: `Bearer ${WRITE_TOKEN}`, "Content-Type": "application/json" }, body: JSON.stringify(data), signal: AbortSignal.timeout(30_000) });
}

const ISO = /^\d{4}-\d\d-\d\d([T ]\d\d:\d\d(:\d\d(\.\d+)?)?(Z|[+-]\d\d:?\d\d)?)?$/;
const HEX = /^[0-9a-fA-F-]{6,64}$/;
const BLOB = /^(sha256|pending)\/[0-9a-f/-]{1,80}$/;
// Fields whose values are short labels a program chose, not words a person wrote.
const LABELS = new Set(["kind", "mime", "source", "device", "browser", "caption_model", "status"]);
const LABEL = /^[A-Za-z0-9._/+:-]{1,48}$/;
const KEY = /^[A-Za-z0-9_{}.-]{1,40}$/;
const SHOWN = 3;

/**
 * `value` with its shape kept and its words removed. Numbers, booleans and null stay. A string
 * stays only if it is a time, an id, a file key, or a short label in a field known to hold one;
 * any other string becomes "<text N chars, M lines>". An array keeps its first few items and its
 * length. Anything not recognised is hidden, so a new field on the hub is hidden by default.
 */
export function redact(value: unknown, key = ""): unknown {
	if (value === null || typeof value === "number" || typeof value === "boolean") return value;
	if (typeof value === "string") {
		if (ISO.test(value) || HEX.test(value) || BLOB.test(value)) return value;
		if (LABELS.has(key) && LABEL.test(value)) return value;
		return `<text ${value.length} chars, ${value.split("\n").length} lines>`;
	}
	if (Array.isArray(value)) {
		const out = value.slice(0, SHOWN).map((v) => redact(v, key));
		if (value.length > SHOWN) out.push(`<${value.length - SHOWN} more, ${value.length} in all>`);
		return out;
	}
	if (typeof value === "object") {
		const out: Record<string, unknown> = {};
		let hidden = 0;
		for (const [k, v] of Object.entries(value)) {
			if (KEY.test(k)) out[k] = redact(v, k);
			else hidden++;
		}
		if (hidden) out["<other keys>"] = hidden;
		return out;
	}
	return `<${typeof value}>`;
}

/** What a GET /data route returns, for the builder: real structure and sizes, no text. */
export async function shape(pathAndQuery: string, maxChars = 6000): Promise<string> {
	if (pathAndQuery === "/store" || pathAndQuery.startsWith("/store?")) return JSON.stringify(store.keys(new URLSearchParams(pathAndQuery.split("?")[1] ?? "").get("prefix") ?? ""), null, 1);
	if (pathAndQuery.startsWith("/store/")) {
		const value = store.get(decodeURIComponent(pathAndQuery.slice("/store/".length)));
		if (value === undefined) return "null (nothing stored under that key)";
		const out = JSON.stringify(redact(JSON.parse(value)), null, 1);
		return out.length > maxChars ? `${out.slice(0, maxChars)}\n… (cut)` : out;
	}
	const at = pathAndQuery.indexOf("?");
	const path = (at < 0 ? pathAndQuery : pathAndQuery.slice(0, at)).replace(/^\/data(?=\/)/, "");
	const search = at < 0 ? "" : pathAndQuery.slice(at);
	if (path.startsWith("/media/")) throw new Error("Media is a file, not JSON; the page loads it with <img> or <audio>.");
	const res = await forward("GET", path, search, {});
	const body = await res.text();
	// An error from the hub can quote what was sent to it, so only its status is passed on.
	if (!res.ok) throw new Error(`GET /data${path} -> ${res.status}${res.status === 403 ? " (not an allowed route)" : ""}`);
	let data: unknown;
	try {
		data = JSON.parse(body);
	} catch {
		throw new Error("The reply wasn't JSON");
	}
	const out = JSON.stringify(redact(data), null, 1);
	return out.length > maxChars ? `${out.slice(0, maxChars)}\n… (cut at ${maxChars} of ${out.length} characters)` : out;
}
