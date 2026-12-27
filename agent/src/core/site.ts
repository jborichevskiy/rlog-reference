// The playground site: a folder of plain HTML, CSS and JS that the builder agent edits and the
// phone shows full screen. Every path the builder names goes through `sitePath`, which keeps it
// inside the folder. History is a git repository kept beside the folder, not in it, so nothing
// the builder writes can reach git's own files. It is never pushed; the nightly backup of
// workspace/ carries it.
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, sep } from "node:path";
import { kv, WORKSPACE } from "./rlog.ts";

export const SITE = process.env.RLOG_PI_SITE ?? join(WORKSPACE, "playground");
const GIT_DIR = `${SITE}.git`;
/** One file's limit. The site is hand-sized pages, not bundles or media. */
export const MAX_BYTES = 1_000_000;

/**
 * The absolute path of `path` inside the site. Paths are always relative to the site's root, so
 * "/index.html" and "index.html" are the same file. Rejected: "..", names starting with a dot,
 * and anything that reaches outside through a symbolic link.
 */
export function sitePath(path: string, root = SITE): string {
	if (typeof path !== "string" || path.includes("\0") || path.includes("\\")) throw new Error("Invalid path");
	const parts = path.split("/").filter((p) => p !== "" && p !== ".");
	if (!parts.length) throw new Error("Name a file inside the site, like apps/weather/index.html");
	for (const p of parts) {
		if (p === ".." || p.startsWith(".")) throw new Error(`Not allowed in a path: "${p}"`);
	}
	const abs = join(root, ...parts);
	// The nearest folder that exists must really be inside the site.
	let at = abs;
	while (!existsSync(at)) at = dirname(at);
	const real = realpathSync(at);
	const top = realpathSync(root);
	if (real !== top && !real.startsWith(top + sep)) throw new Error("Path leaves the site");
	return abs;
}

export type SiteFile = { path: string; bytes: number };

/** Every file in the site, by path. Dot files and symbolic links are left out. */
export function list(root = SITE): SiteFile[] {
	const out: SiteFile[] = [];
	const walk = (dir: string, prefix: string) => {
		for (const name of readdirSync(dir).sort()) {
			if (name.startsWith(".")) continue;
			const info = lstatSync(join(dir, name));
			if (info.isDirectory()) walk(join(dir, name), `${prefix}${name}/`);
			else if (info.isFile()) out.push({ path: prefix + name, bytes: info.size });
		}
	};
	walk(root, "");
	return out;
}

export function read(path: string, root = SITE): string {
	const abs = sitePath(path, root);
	if (!existsSync(abs) || !lstatSync(abs).isFile()) throw new Error(`No such file: ${path}`);
	return readFileSync(abs, "utf8");
}

/**
 * Refuses a file that would be dead on arrival, with the reason, so the builder fixes it in the
 * same turn: a script or JSON file that doesn't parse, or a page with script the browser's policy
 * will block. Nothing is run: node only parses.
 */
function check(path: string, content: string) {
	const kind = path.slice(path.lastIndexOf(".") + 1).toLowerCase();
	if (kind === "js" || kind === "mjs") {
		try {
			execFileSync(process.execPath, ["--check", "--input-type=module", "-"], { input: content, stdio: ["pipe", "ignore", "pipe"], timeout: 10_000 });
		} catch (e) {
			const said = String((e as { stderr?: Buffer }).stderr ?? "").split("\n").filter((l) => l && !l.startsWith("    at ") && !l.startsWith("Node.js")).slice(0, 6).join("\n");
			throw new Error(`Not written: ${path} has a syntax error.\n${said.replace("[stdin]", path)}`);
		}
	} else if (kind === "json") {
		try {
			JSON.parse(content);
		} catch (e) {
			throw new Error(`Not written: ${path} is not valid JSON. ${(e as Error).message}`);
		}
	} else if (kind === "html") {
		if (/<script(?![^>]*\bsrc\s*=)[^>]*>\s*\S/i.test(content)) throw new Error(`Not written: ${path} has an inline <script>. The browser blocks those here; put the code in a .js file and load it with <script src>.`);
		const handler = content.match(/<[a-z][^>]*\s(on[a-z]+)\s*=/i);
		if (handler) throw new Error(`Not written: ${path} has an inline ${handler[1]}="" handler. The browser blocks those here; use addEventListener in a .js file.`);
	}
}

export function write(path: string, content: string, root = SITE) {
	if (Buffer.byteLength(content) > MAX_BYTES) throw new Error(`Too large: a file is at most ${MAX_BYTES} bytes`);
	check(path, content);
	const abs = sitePath(path, root);
	mkdirSync(dirname(abs), { recursive: true });
	// Checked again now that the folders exist.
	writeFileSync(sitePath(path, root), content);
}

export function remove(path: string, root = SITE) {
	const abs = sitePath(path, root);
	if (!existsSync(abs) || !lstatSync(abs).isFile()) throw new Error(`No such file: ${path}`);
	rmSync(abs);
}

// Takes: three builders answer one request at once, each in its own copy of the whole site, kept
// beside the site (so not served as part of it and not in its history). The user looks at each copy
// and keeps one, which then becomes the site.
const TAKES = `${SITE}.takes`;
export const TAKE_NAMES = ["a", "b", "c"] as const;
export type TakeName = (typeof TAKE_NAMES)[number];
export const isTake = (name: unknown): name is TakeName => TAKE_NAMES.includes(name as TakeName);
export const takeRoot = (name: TakeName) => join(TAKES, name);
export const hasTakes = () => existsSync(TAKES);

/** Where a conversation's file tools work: its take's copy while the takes are open, else the site. */
export function rootFor(conversationId: unknown): string {
	const name = kv.get(`take:${conversationId}`);
	return isTake(name) && existsSync(takeRoot(name)) ? takeRoot(name) : SITE;
}

export function makeTakes() {
	dropTakes();
	for (const name of TAKE_NAMES) cpSync(SITE, takeRoot(name), { recursive: true });
}

export function dropTakes() {
	rmSync(TAKES, { recursive: true, force: true });
}

/** Makes one take the site, as one revision, and throws the others away. */
export function keepTake(name: TakeName, message: string): string | null {
	if (!existsSync(takeRoot(name))) throw new Error("No such take");
	commit("before takes");
	for (const entry of readdirSync(SITE)) rmSync(join(SITE, entry), { recursive: true, force: true });
	cpSync(takeRoot(name), SITE, { recursive: true });
	dropTakes();
	return commit(message);
}

function git(...args: string[]): string {
	return execFileSync("git", [
		"--git-dir", GIT_DIR, "--work-tree", SITE,
		// No hooks, no filters from outside, a fixed author.
		"-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "commit.gpgsign=false",
		"-c", "user.name=playground", "-c", "user.email=playground@localhost",
		...args,
	], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: { PATH: process.env.PATH ?? "/usr/bin:/bin", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null", GIT_TERMINAL_PROMPT: "0" } }).trim();
}

/** Records the site as it is now. Returns the new revision, or null when nothing changed. */
export function commit(message: string): string | null {
	git("add", "-A");
	if (!git("status", "--porcelain")) return null;
	git("commit", "-q", "-m", message.replace(/\s+/g, " ").trim().slice(0, 200) || "change");
	return head();
}

export function head(): string | null {
	try {
		return git("rev-parse", "HEAD");
	} catch {
		return null;
	}
}

export type Revision = { rev: string; time: string; message: string };

export function revisions(n = 50): Revision[] {
	if (!head()) return [];
	return git("log", `-n${Math.min(Math.max(Math.trunc(n) || 50, 1), 500)}`, "--format=%H%x1f%cI%x1f%s").split("\n").filter(Boolean).map((line) => {
		const [rev, time, message] = line.split("\x1f");
		return { rev, time, message };
	});
}

/**
 * Makes the site what it was at `rev`, as a new revision on top: history is only ever added to,
 * so a restore can itself be undone. Unrecorded changes are recorded first.
 */
export function restore(rev: string): string | null {
	if (!/^[0-9a-f]{7,40}$/.test(rev)) throw new Error("Invalid revision");
	const full = git("rev-parse", "--verify", `${rev}^{commit}`);
	commit("before restore");
	git("read-tree", "-u", "--reset", full);
	return commit(`restore ${full.slice(0, 7)}`);
}

// The conversation with the builder is itself a page of the site, at /chat/, so the builder can
// change it. These are the files it starts from, and goes back to when it has been broken.
const CHAT: Record<string, string> = Object.fromEntries(["index.html", "chat.css", "chat.js"].map((name) =>
	[`chat/${name}`, readFileSync(new URL(`./seed/${name === "index.html" ? "chat.html" : name}`, import.meta.url), "utf8")]));

/** Puts the chat page back as it shipped, as a revision. */
export function resetChat(): string | null {
	commit("before chat reset");
	for (const file of list()) if (file.path.startsWith("chat/")) remove(file.path);
	for (const [path, content] of Object.entries(CHAT)) write(path, content);
	return commit("chat page reset");
}

/** Creates the folder, its first pages and its history on first use. */
export function init() {
	mkdirSync(SITE, { recursive: true });
	if (!existsSync(GIT_DIR)) execFileSync("git", ["init", "-q", "--bare", GIT_DIR]);
	if (!list().length) for (const [path, content] of Object.entries(SEED)) write(path, content);
	if (!head()) commit("start");
	// A site from before the chat was a page gets one.
	if (!existsSync(join(SITE, "chat/index.html"))) {
		for (const [path, content] of Object.entries(CHAT)) write(path, content);
		commit("add the chat page");
	}
}

// The first site: a home screen that lists apps.json, and one app that proves the data arrives.
const SEED: Record<string, string> = {
	"index.html": `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>playground</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<main class="home">
  <div id="apps" class="grid"></div>
</main>
<script src="/home.js"></script>
</body>
</html>
`,
	"home.js": `// The home screen: one tile for each app in apps.json.
const grid = document.getElementById("apps");
fetch("/apps.json").then((r) => r.json()).then((apps) => {
  for (const app of apps) {
    const a = document.createElement("a");
    a.className = "tile";
    a.href = "/apps/" + app.id + "/";
    const icon = document.createElement("div");
    icon.className = "icon";
    icon.textContent = app.icon || app.name.slice(0, 1);
    const name = document.createElement("div");
    name.className = "name";
    name.textContent = app.name;
    a.append(icon, name);
    grid.append(a);
  }
});
`,
	"apps.json": `[
  { "id": "recent", "name": "Recent", "icon": "≡" }
]
`,
	"style.css": `:root {
  --paper: #E8E1D3; --ink: #161212; --muted: #5A514C; --surface: #DED6C6;
  --teal: #3E9E8C; --ochre: #E3A73B; --pink: #E2456B;
}
@media (prefers-color-scheme: dark) {
  :root { --paper: #161212; --ink: #E8E1D3; --muted: #A39A8F; --surface: #221C1C; }
}
* { box-sizing: border-box; }
html, body { margin: 0; min-height: 100%; background: var(--paper); color: var(--ink); }
body {
  font: 15px/1.45 ui-monospace, "SF Mono", Menlo, monospace;
  padding: env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left);
  -webkit-text-size-adjust: 100%;
}
a { color: inherit; text-decoration: none; }
.home { padding: 28px 20px; }
.grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 22px 12px; }
.tile { display: flex; flex-direction: column; align-items: center; gap: 6px; }
.icon {
  width: 60px; height: 60px; border-radius: 14px; background: var(--surface);
  display: grid; place-items: center; font-size: 26px; font-weight: 300;
}
.name { font-size: 11px; color: var(--muted); text-align: center; }
.back { display: inline-block; padding: 14px 20px; color: var(--muted); }
.list { padding: 0 20px 40px; }
.row { padding: 12px 0; border-top: 1px solid var(--surface); }
.row .when { font-size: 11px; color: var(--muted); }
`,
	"apps/recent/index.html": `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>Recent</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<a class="back" href="/">‹ home</a>
<div id="list" class="list"></div>
<script src="app.js"></script>
</body>
</html>
`,
	"apps/recent/app.js": `// The latest captures, to show that data reaches the page.
const list = document.getElementById("list");
fetch("/data/captures?limit=30").then((r) => r.json()).then(({ captures }) => {
  for (const c of captures) {
    const row = document.createElement("div");
    row.className = "row";
    const when = document.createElement("div");
    when.className = "when";
    when.textContent = new Date(c.created_at).toLocaleString();
    const body = document.createElement("div");
    body.textContent = (c.text || c.transcript || "(" + (c.kind || "capture") + ")").slice(0, 200);
    row.append(when, body);
    list.append(row);
  }
}).catch((e) => { list.textContent = "Couldn't load: " + e.message; });
`,
};
