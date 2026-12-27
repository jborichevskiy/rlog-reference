// Opens the one pi-durable harness this machine runs, plus the conversation bookkeeping around it.
// Only the server imports this: pi-durable needs a single process owning the storage.
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import { openrouterProvider } from "@earendil-works/pi-ai/providers/openrouter";
import { createRegistry, Harness, type Conversation, type ConversationView, type LiveState } from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { join } from "node:path";
import { Build } from "./build.ts";
import { CHEAP, createRlogExtensions } from "./extension.ts";
import * as rlog from "./rlog.ts";
import * as site from "./site.ts";

export const ctx = BACKGROUND_CONTEXT;
export const MODEL = { provider: "openrouter", modelId: process.env.PI_MODEL ?? "z-ai/glm-5.3" };

// Which OpenRouter endpoints serve the chat model, in order of preference. Left to itself,
// OpenRouter picks the cheapest, which ran glm at about 65 tokens a second; these measured
// 160-260 (2026-11-23). `zdr` and `data_collection` hold every request, fallbacks included, to
// endpoints that keep no prompts and don't train on them. A provider's name alone can land on its
// priciest tier (parasail's only zero-retention one costs 3x fireworks/spot), so tiers are named.
// Amazon Bedrock was fastest but can't take the output limit the harness asks for.
const PROVIDERS = (process.env.PI_PROVIDERS ?? "fireworks/spot,nebius,parasail").split(",").map((p) => p.trim()).filter(Boolean);
const ROUTING = { ...(PROVIDERS.length ? { order: PROVIDERS } : {}), zdr: true, data_collection: "deny" as const };

// The builder's model, when it isn't the chat model, has its own preferred endpoints (PI_BUILD_PROVIDERS,
// e.g. amazon-bedrock for Claude), under the same zero-retention rule.
const BUILD_PROVIDERS = (process.env.PI_BUILD_PROVIDERS ?? "").split(",").map((p) => p.trim()).filter(Boolean);
const BUILD_ID = process.env.PI_BUILD_MODEL ?? MODEL.modelId;

export const models = createModels();
const openrouter = openrouterProvider(); // reads OPENROUTER_API_KEY
const catalog = openrouter.getModels.bind(openrouter);
// Existing durable conversations may still name a previous model. Apply the
// same retention policy to those requests and Workshop sweeps as to new chats.
openrouter.getModels = () => catalog().map((m) => ({
	...m, compat: { ...m.compat, openRouterRouting: m.id === MODEL.modelId ? ROUTING
		: { ...(m.id === BUILD_ID && BUILD_PROVIDERS.length ? { order: BUILD_PROVIDERS } : {}), zdr: true, data_collection: "deny" as const } },
}));
models.setProvider(openrouter);
// Playground conversations write code; they can have a model of their own.
const BUILD_MODEL = { provider: "openrouter", modelId: BUILD_ID };
for (const id of [MODEL.modelId, BUILD_MODEL.modelId, CHEAP]) {
	if (!models.getModel("openrouter", id)) throw new Error(`Unknown OpenRouter model: ${id}`);
}
const registry = createRegistry();
const { Search, Workshop } = createRlogExtensions(models);
registry.install(Search);
registry.install(Workshop); // after Search, so its playground `sql` replaces the read-only one
registry.install(Build);
// build: the playground's builder. Only its own tools: no search (it must not read the user's text).
// No mode has a shell or free file tools: every conversation reads text that came from outside
// (shared pages, transcripts), and a write anywhere on this machine is as good as a shell.
const MODES = { search: [Search], workshop: [Search, Workshop], build: [Build] };
export type Mode = keyof typeof MODES;
export const mode = (m: unknown): Mode => (m === "workshop" || m === "build" ? m : "search");
const modelFor = (m: Mode) => (m === "build" ? BUILD_MODEL : MODEL);
/** Whether the builder's model reads images: then the app sends it pictures of the page. */
export const buildSees = () => models.getModel("openrouter", BUILD_MODEL.modelId)?.input.includes("image") ?? false;
export const BUILD = BUILD_MODEL;
// Search must keep working even if the playground can't start (no git on this machine, say).
try {
	site.init();
} catch (e) {
	console.error("playground: couldn't prepare the site:", (e as Error).message);
}
// How hard the model thinks before it acts. Left unset, glm reasons for 10-20 s a step, which was
// most of an ask's time; search has the log in front of it and does fine on "low". Workshop
// conversations design things, so they keep the model's own default.
const SEARCH_THINKING = (process.env.PI_THINKING ?? "low") as "low" | "high" | "max" | "off";
if (!["low", "high", "max", "off"].includes(SEARCH_THINKING)) throw new Error("Invalid PI_THINKING");
const thinking = (mode: Mode) => (mode === "search" && SEARCH_THINKING !== "off" ? SEARCH_THINKING : undefined);

export const harness = await Harness.open(
	await openNodeSqliteStorage(join(rlog.DATA, "pi.sqlite")),
	// No `env`: conversations get no file system or shell, so a tool that wants one has nothing to run in.
	{ models, registry, settings: { toolExecution: "parallel", extensions: MODES.search } },
	ctx,
);
harness.resume();

// Conversation ids are numbers at runtime; keep them as strings in our tables.
export const sid = (id: unknown) => String(id);
const toId = (s: string) => (/^\d+$/.test(s) ? Number(s) : s) as any;

/** `updated_at` is when it was last asked something; null if never. */
export type ConvoRow = { id: string; title: string; created_at: string; mode: Mode; updated_at: string | null };
export function convos(): ConvoRow[] {
	return rlog.db.prepare("SELECT * FROM convos ORDER BY created_at").all() as ConvoRow[];
}

const convoColumns = new Set(rlog.db.prepare("PRAGMA table_info(convos)").all().map(c => c.name));
if (!convoColumns.has("mode")) {
	rlog.db.exec("ALTER TABLE convos ADD COLUMN mode TEXT DEFAULT 'search'");
	// Conversations from before modes existed had every tool; keep it that way.
	rlog.db.exec("UPDATE convos SET mode='workshop'");
	for (const c of convos()) await (await harness.conversation(toId(c.id), ctx))?.configure({ extensions: MODES.workshop }, ctx);
}

// Titles the server or the CLI made up; the first question replaces them.
const DEFAULT_TITLE = /^(main|chat \d+)$/;

/** Records that a conversation was just asked `text`, and names it after its first question. */
export function asked(id: string, text: string) {
	rlog.db.prepare("UPDATE convos SET updated_at=? WHERE id=?").run(new Date().toISOString(), id);
	const row = rlog.db.prepare("SELECT title FROM convos WHERE id=?").get(id) as { title: string } | undefined;
	if (row && DEFAULT_TITLE.test(row.title) && text.trim()) {
		rlog.db.prepare("UPDATE convos SET title=? WHERE id=?").run(text.trim().slice(0, 60), id);
	}
}

/** The root conversation is "main"; it's created on first use. */
export async function conversation(id?: string): Promise<Conversation> {
	if (id) {
		const c = await harness.conversation(toId(id), ctx);
		if (c) return c;
	}
	const root = await harness.root(ctx, { agent: { model: MODEL, thinkingLevel: thinking("search") } });
	rlog.db.prepare("INSERT OR IGNORE INTO convos(id,title,created_at) VALUES(?,?,?)").run(sid(root.id), "main", new Date().toISOString());
	return root;
}

export async function createConvo(title: string, mode: Mode): Promise<ConvoRow> {
	const c = await harness.createConversation({ ownership: { kind: "ownerless" }, agent: { model: modelFor(mode), thinkingLevel: thinking(mode), extensions: MODES[mode] } }, ctx);
	const row: ConvoRow = { id: sid(c.id), title, created_at: new Date().toISOString(), mode, updated_at: null };
	rlog.db.prepare("INSERT INTO convos(id,title,created_at,mode) VALUES(?,?,?,?)").run(row.id, row.title, row.created_at, row.mode);
	return row;
}

export async function setMode(id: string, mode: Mode) {
	const was = convos().find((c) => c.id === id)?.mode;
	await (await conversation(id)).configure({ extensions: MODES[mode], thinkingLevel: thinking(mode) ?? null, ...(mode === "build" || was === "build" ? { model: modelFor(mode) } : {}) }, ctx);
	rlog.db.prepare("UPDATE convos SET mode=? WHERE id=?").run(mode, id);
}

// Takes: one request answered three ways at once. Each take is a playground conversation of its
// own, working in its own copy of the site (site.rootFor), with a different angle on the request.
const ANGLES: Record<site.TakeName, string> = {
	a: "the most direct, plain version that does exactly what was asked",
	b: "a bolder, more visual version: push the layout, the type and the motion",
	c: "a different idea of what would serve the request: surprise him, while still doing what he asked",
};
type TakeState = { text: string; convos: Record<site.TakeName, string> };
const takeState = (): TakeState | undefined => {
	const stored = rlog.kv.get("takes");
	return stored && site.hasTakes() ? JSON.parse(stored) : undefined;
};

export async function startTakes(text: string) {
	await dropTakes();
	site.commit("before takes");
	site.makeTakes();
	const convos = {} as TakeState["convos"];
	for (const name of site.TAKE_NAMES) {
		const row = await createConvo(`take ${name.toUpperCase()}: ${text.slice(0, 40)}`, "build");
		rlog.kv.set(`take:${row.id}`, name);
		convos[name] = row.id;
	}
	rlog.kv.set("takes", JSON.stringify({ text, convos } satisfies TakeState));
	for (const name of site.TAKE_NAMES) {
		const note = `(You are making take ${name.toUpperCase()} of three. Two other builders are answering this same request right now, each in their own copy of the site. Your angle: ${ANGLES[name]}. The user will look at all three and keep one. End with one short sentence on what is distinct about yours.)`;
		await (await conversation(convos[name])).submit({ type: "input", content: `${text}\n\n${note}` }, ctx);
	}
}

/** The open takes and how far each has got; null when there are none. */
export async function takes() {
	const state = takeState();
	if (!state) return null;
	return {
		text: state.text,
		takes: await Promise.all(site.TAKE_NAMES.map(async (name) => {
			const last = (await turns(state.convos[name])).at(-1);
			return { name, state: last?.state ?? "working", steps: last?.steps.length ?? 0, answer: last?.answer ?? "" };
		})),
	};
}

async function endTakes(state: TakeState) {
	for (const id of Object.values(state.convos)) {
		await (await conversation(id)).abort(ctx).catch(() => {});
		rlog.kv.set(`take:${id}`, "");
	}
	rlog.kv.set("takes", "");
}

export async function keepTake(name: site.TakeName) {
	const state = takeState();
	if (!state) throw new Error("No takes are open");
	await endTakes(state);
	return site.keepTake(name, `take ${name.toUpperCase()}: ${state.text}`);
}

export async function dropTakes() {
	const state = takeState();
	if (state) await endTakes(state);
	site.dropTakes();
}

export const blockText = (m: any): string =>
	typeof m?.content === "string" ? m.content : (m?.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join("");

/** Every entry of a conversation, oldest first. */
async function entries(id: string): Promise<any[]> {
	const c = await conversation(id);
	const out: any[] = [];
	let cursor: Parameters<Conversation["entries"]>[2];
	do {
		const page = await c.entries({ order: "ascending" }, 500, cursor, ctx);
		out.push(...page.items);
		cursor = page.next;
	} while (cursor);
	return out;
}

export async function history(id: string, n = 6) {
	return (await entries(id))
		.filter((e) => e.kind === "pi.user" || e.kind === "pi.assistant")
		.slice(-n)
		.map((e) => ({ role: e.kind === "pi.user" ? "you" : "pi", text: blockText(e.model?.[0]).trim() }))
		.filter((m) => m.text);
}

/**
 * Turns each new value of a conversation's view into the events the clients read:
 * message_start / message_update (the answer as it streams), message_end, tool_execution_start /
 * _update / _end, task_failed. pi-durable 1.5 dropped its own event stream for this view; the
 * apps and the CLI still speak events, so the server derives them. Starts from `first`: what is
 * already there is not replayed.
 */
export function eventRelay(first: ConversationView) {
	let last = Math.max(Number(first.before ?? 0), ...first.entries.map((e) => Number(e.id)));
	let streamed: string | undefined;
	let failed = (first.docs["pi.live"] as LiveState | undefined)?.runFailure !== undefined;
	const shown = new Map<string, number>(); // tool call id → characters of running output sent
	return (view: ConversationView): unknown[] => {
		const out: unknown[] = [];
		const live = view.docs["pi.live"] as LiveState | undefined;
		for (const e of view.entries as readonly any[]) {
			if (Number(e.id) <= last) continue;
			last = Number(e.id);
			const m = e.model?.[0];
			if (e.kind === "pi.assistant") {
				out.push({ type: "message_end", entry: e });
				streamed = undefined;
				for (const b of m?.content ?? []) {
					if (b.type === "toolCall") out.push({ type: "tool_execution_start", toolCallId: b.id, toolName: b.name, args: b.arguments });
				}
			} else if (e.kind === "pi.tool-result") {
				shown.delete(m?.toolCallId);
				out.push({ type: "tool_execution_end", toolCallId: m?.toolCallId, entry: e });
			}
		}
		const message = live?.generation?.message;
		if (message) {
			const now = JSON.stringify(message);
			if (streamed === undefined) out.push({ type: "message_start", message });
			else if (now !== streamed) out.push({ type: "message_update", changes: [{ type: "message", message }] });
			streamed = now;
		}
		for (const slot of live?.tools ?? []) {
			const sent = shown.get(slot.callId) ?? 0;
			if (slot.output && slot.output.length > sent) {
				out.push({ type: "tool_execution_update", toolCallId: slot.callId, output: { append: slot.output.slice(sent) } });
				shown.set(slot.callId, slot.output.length);
			}
		}
		const failure = live?.runFailure;
		// STOP ends a run without an answer too; that isn't an error.
		if (failure && !failed && failure.reason !== "aborted") out.push({ type: "task_failed", reason: failure.reason, detail: failure.detail });
		failed = failure !== undefined;
		return out;
	};
}

export function playTables() {
	const p = rlog.play();
	const rows = (p.prepare("SELECT name FROM main.sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%'").all() as any[]).map((r) => ({
		name: r.name as string,
		rows: (p.prepare(`SELECT count(*) n FROM "${r.name}"`).get() as any).n as number,
	}));
	p.close();
	return rows;
}

/** One question and what the agent did with it, as every client shows it. */
export type Turn = {
	question: string;
	/** Tool calls in order; `detail` is the part worth showing (a search's query). */
	steps: { id: string; tool: string; detail: string | null }[];
	answer: string;
	/** done · stopped (aborted, or ended without an answer) · failed · working (still running) */
	state: "done" | "stopped" | "failed" | "working";
	asked_at: string | null;
};

const stepDetail = (tool: string, args: any): string | null => {
	const q = (tool === "rlog_search" || tool === "rlog_visits") && typeof args?.query === "string" ? args.query : null;
	return q && q.length > 40 ? `${q.slice(0, 40)}…` : q;
};

/** The conversation as turns: a user message starts one, assistant messages add steps and the answer. */
export async function turns(id: string): Promise<Turn[]> {
	const out: (Turn & { stop?: string })[] = [];
	const watch = await (await conversation(id)).watch(ctx, { min: 1 });
	const busy = (watch.value.docs["pi.live"] as LiveState | undefined)?.run !== undefined;
	await watch.stop();
	for (const e of await entries(id)) {
		const m = e.model?.[0];
		if (e.kind === "pi.user") {
			const question = blockText(m).trim();
			if (question) out.push({ question, steps: [], answer: "", state: "working", asked_at: m?.timestamp ? new Date(m.timestamp).toISOString() : null });
		} else if (e.kind === "pi.assistant" && out.length) {
			const t = out[out.length - 1];
			for (const b of m?.content ?? []) if (b.type === "toolCall") t.steps.push({ id: b.id, tool: b.name, detail: stepDetail(b.name, b.arguments) });
			const text = blockText(m).trim();
			// Text written before a tool call is narration; the last message's text is the answer.
			if (text && m.stopReason !== "toolUse") t.answer = text;
			t.stop = m.stopReason;
		}
	}
	return out.map(({ stop, ...t }, i) => ({
		...t,
		state: stop === "stop" ? (t.answer ? "done" : "stopped")
			: stop === "aborted" ? "stopped"
			: stop === "error" ? "failed"
			// Mid-run: only the last turn can still be going, and only while a run is; otherwise it was cut off.
			: i === out.length - 1 && busy ? "working" : "stopped",
	}));
}

// One-time backfill for conversations from before `updated_at`: when they were last asked
// something, and a real title in place of a made-up one.
if (!convoColumns.has("updated_at")) {
	rlog.db.exec("ALTER TABLE convos ADD COLUMN updated_at TEXT");
	for (const c of convos()) {
		const ts = await turns(c.id).catch(() => [] as Turn[]);
		if (!ts.length) continue;
		const last = ts.at(-1)!.asked_at ?? c.created_at;
		rlog.db.prepare("UPDATE convos SET updated_at=? WHERE id=?").run(last, c.id);
		if (DEFAULT_TITLE.test(c.title)) rlog.db.prepare("UPDATE convos SET title=? WHERE id=?").run(ts[0].question.slice(0, 60), c.id);
	}
}
