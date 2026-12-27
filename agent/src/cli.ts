// Terminal client for the rlog-pi server. No dependencies: run it anywhere with Node 24.
//   PI_SERVER_URL (default http://localhost:8787), PI_SERVER_TOKEN
//
//   /new [--workshop] [title]  start a new conversation (search-only unless --workshop)
//   /workshop      toggle workshop tools here    /list   list conversations
//   /switch <n>    switch conversation           /tables  show play.sqlite tables
//   /sync          sync rlog                     /compact  compact context
//   Ctrl-C while busy aborts the run; Ctrl-C when idle (or /quit) exits.
import * as readline from "node:readline/promises";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const URL_ = (process.env.PI_SERVER_URL ?? "http://localhost:8787").replace(/\/$/, "");
const TOKEN = process.env.PI_SERVER_TOKEN;
const dim = (s: string) => `\x1b[2m${s}\x1b[0m`;

// Remember the current conversation per server.
const STATE = join(homedir(), ".config", "rlog-pi", "client.json");
const state: Record<string, string> = (() => {
	try {
		return JSON.parse(readFileSync(STATE, "utf8"));
	} catch {
		return {};
	}
})();
function remember(id: string) {
	state[URL_] = id;
	mkdirSync(join(homedir(), ".config", "rlog-pi"), { recursive: true });
	writeFileSync(STATE, JSON.stringify(state, null, 2));
}

async function api(path: string, init: { method?: string; body?: unknown; signal?: AbortSignal } = {}): Promise<any> {
	const res = await fetch(URL_ + path, {
		method: init.method ?? (init.body ? "POST" : "GET"),
		headers: { ...(TOKEN ? { Authorization: `Bearer ${TOKEN}` } : {}), ...(init.body ? { "Content-Type": "application/json" } : {}) },
		body: init.body ? JSON.stringify(init.body) : undefined,
		signal: init.signal,
	});
	if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`);
	return path.endsWith("/events") ? res : res.json();
}

type Convo = { id: string; title: string; created_at: string; mode: string };
let convos: Convo[] = await api("/api/convos").catch((e) => {
	console.error(`can't reach ${URL_}: ${e.message}`);
	process.exit(1);
});
let convo = convos.find((c) => c.id === state[URL_]) ?? convos[0];

// --- live events -------------------------------------------------------------
const blockText = (m: any): string =>
	typeof m?.content === "string" ? m.content : (m?.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join("");

let watch: AbortController | undefined;
let settle: ((e: any) => void) | undefined; // resolves the input we're waiting on

async function attach(c: Convo) {
	watch?.abort();
	convo = c;
	remember(c.id);
	const ac = new AbortController();
	watch = ac;
	const res: Response = await api(`/api/convos/${c.id}/events`, { signal: ac.signal });
	// Rebuild the in-flight message from every change kind (start blocks can carry text, `block`/`message` replace),
	// then print only the tail we haven't shown yet. message_end does the same with the committed entry.
	let blocks: string[] = [];
	let printed = 0;
	const flush = (full: string) => {
		if (full.length > printed) process.stdout.write(full.slice(printed));
		printed = Math.max(printed, full.length);
	};
	const render = (e: any) => {
		if (e.type === "message_start") {
			blocks = Array.isArray(e.message.content) ? e.message.content.map((b: any) => (b.type === "text" ? b.text : "")) : [];
			printed = 0;
			if (e.message.role === "assistant") flush(blocks.join(""));
		} else if (e.type === "message_update") {
			for (const ch of e.changes) {
				if (ch.type === "message") blocks = ch.message.content.map((b: any) => (b.type === "text" ? b.text : ""));
				else if (ch.type === "text_delta") blocks[ch.contentIndex] = (blocks[ch.contentIndex] ?? "") + ch.delta;
				else if ("block" in ch) blocks[ch.contentIndex] = ch.block.type === "text" ? ch.block.text : "";
			}
			flush(blocks.join(""));
		} else if (e.type === "message_end") {
			const m = e.entry?.model?.[0];
			if (m?.role === "assistant") {
				flush(blockText(m));
				if (printed) process.stdout.write("\n");
			}
			blocks = [];
			printed = 0;
		} else if (e.type === "tool_execution_start") {
			process.stdout.write(dim(`  ↳ ${e.toolName} ${JSON.stringify(e.args).slice(0, 160)}\n`));
		} else if (e.type === "tool_execution_update" && e.output?.append) {
			process.stdout.write(dim(`    ${e.output.append.trimEnd().split("\n").join("\n    ")}\n`));
		} else if (e.type === "tool_execution_end" && e.entry) {
			const r = blockText(e.entry.model?.[0]).trim();
			if (r) process.stdout.write(dim(`    ${r.split("\n")[0].slice(0, 160)}${r.includes("\n") ? " …" : ""}\n`));
		} else if (e.type === "task_failed") {
			process.stdout.write("\n[task failed]\n");
		} else if (e.type === "settled") {
			settle?.(e);
		}
	};
	void (async () => {
		const decoder = new TextDecoder();
		let buf = "";
		try {
			for await (const chunk of res.body as any) {
				buf += decoder.decode(chunk, { stream: true });
				let i;
				while ((i = buf.indexOf("\n\n")) >= 0) {
					const frame = buf.slice(0, i);
					buf = buf.slice(i + 2);
					const data = frame.split("\n").filter((l) => l.startsWith("data: ")).map((l) => l.slice(6)).join("\n");
					if (data) render(JSON.parse(data));
				}
			}
		} catch (e) {
			if (!ac.signal.aborted) console.log(dim(`\n[event stream lost: ${(e as Error).message}]`));
		}
	})();
}

async function printHistory(c: Convo) {
	for (const m of await api(`/api/convos/${c.id}/history?n=6`)) console.log(dim(`${m.role}: ${m.text.slice(0, 400)}`));
}

// --- repl --------------------------------------------------------------------
const health = await api("/api/health");
await attach(convo);
console.log(dim(`rlog-pi · ${URL_} · ${health.model} · conversation "${convo.title}" (${convo.mode}) · /help`));
await printHistory(convo);

const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
let busy = false;
rl.on("SIGINT", async () => {
	if (busy) {
		process.stdout.write(dim("\n[aborting]\n"));
		await api(`/api/convos/${convo.id}/abort`, { method: "POST", body: {} }).catch(() => {});
	} else quit();
});
function quit() {
	watch?.abort();
	rl.close();
	process.exit(0);
}

// Iterating the interface queues lines typed while a run is going, instead of dropping them.
rl.setPrompt("\n> ");
rl.prompt();
for await (const raw of rl) {
	const line = raw.trim();
	if (!line) {
		rl.prompt();
		continue;
	}
	if (line.startsWith("/")) {
		const [cmd, ...rest] = line.slice(1).split(" ");
		const arg = rest.join(" ").trim();
		try {
			if (cmd === "quit" || cmd === "exit") quit();
			else if (cmd === "help") console.log("/new [--workshop] [title]  /workshop  /list  /switch <n>  /tables  /sync  /compact  /quit");
			else if (cmd === "new") {
				const mode = /(^|\s)--workshop\b/.test(arg) ? "workshop" : "search";
				const title = arg.replace(/(^|\s)--workshop\b/, "").trim() || undefined;
				const c: Convo = await api("/api/convos", { body: { title, mode } });
				await attach(c);
				console.log(dim(`new conversation "${c.title}" (${c.mode})`));
			} else if (cmd === "workshop") {
				const r = await api(`/api/convos/${convo.id}/mode`, { body: { mode: convo.mode === "workshop" ? "search" : "workshop" } });
				convo.mode = r.mode;
				console.log(dim(`this conversation is now in ${r.mode} mode`));
			} else if (cmd === "list") {
				convos = await api("/api/convos");
				convos.forEach((c, i) => console.log(`${c.id === convo.id ? "*" : " "} ${i + 1}. ${c.title}  ${dim(`${c.mode} · ${c.created_at.slice(0, 16)}`)}`));
			} else if (cmd === "switch") {
				convos = await api("/api/convos");
				const c = convos[Number(arg) - 1];
				if (!c) console.log("no such conversation");
				else {
					await attach(c);
					console.log(dim(`switched to "${c.title}" (${c.mode})`));
					await printHistory(c);
				}
			} else if (cmd === "tables") {
				for (const t of await api("/api/tables")) console.log(`${t.name}  ${dim(`${t.rows} rows`)}`);
			} else if (cmd === "sync") console.log((await api("/api/sync", { body: {} })).result);
			else if (cmd === "compact") await api(`/api/convos/${convo.id}/compact`, { body: { instructions: arg } });
			else console.log("unknown command");
		} catch (e) {
			console.log(`error: ${(e as Error).message}`);
		}
		rl.prompt();
		continue;
	}
	busy = true;
	try {
		const done = new Promise<any>((r) => (settle = r));
		const { submissionId } = await api(`/api/convos/${convo.id}/messages`, { body: { text: line } });
		let s = await done;
		while (s.submissionId !== submissionId) s = await new Promise<any>((r) => (settle = r));
		if (s.status !== "done") console.log(dim(`[${s.status}${s.reason ? `: ${s.reason}` : ""}${s.detail ? ` ${s.detail}` : ""}]`));
	} catch (e) {
		console.log(`error: ${(e as Error).message}`);
	} finally {
		busy = false;
		settle = undefined;
	}
	rl.prompt();
}
