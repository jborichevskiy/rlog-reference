// Decides which pages content.js may read, and sends what it reads to the hub's /api/pages.
// A page waits in the extension's storage until the hub has it, so one read away from
// home is sent later. The hub's address and token come from config.json (`deno task extension`).
import { blocked, entry } from "./blocklist.js";

/** Pages waiting at most; past it the oldest go. */
const MAX_WAITING = 300;
const BATCH = 10;
/** After the hub couldn't be reached, wait for the next alarm instead of trying on every page. */
const RETRY_MIN = 2;

/** { hub, token, device }, or null when config.json isn't there yet. */
const config = fetch(chrome.runtime.getURL("config.json")).then((r) => r.json()).then(
  (c) => (c?.hub && c?.token ? { ...c, hub: c.hub.replace(/\/$/, "") } : null),
  () => null,
);

/** { paused, never, always } from the panel; read again after it changes. */
let settings;
async function load() {
  return settings ??= { paused: false, never: [], always: [], ...(await chrome.storage.local.get(["paused", "never", "always"])) };
}
chrome.storage.onChanged.addListener((changes) => {
  if (changes.paused || changes.never || changes.always) settings = undefined;
});

/** Why a page isn't read, or null for one that is. */
async function why(url, tab) {
  const c = await config;
  if (!c) return "no hub set (run `deno task extension`)";
  if (tab?.incognito) return "private window";
  const s = await load();
  if (s.paused) return "paused";
  return blocked(url, s);
}

// Everything that touches the waiting list runs one at a time.
let chain = Promise.resolve();
const inTurn = (fn) => (chain = chain.catch(() => {}).then(fn));
const key = (url) => "q:" + url;
let retryAt = 0;

async function keep(page, tab) {
  if (await why(page.url, tab)) return;
  await inTurn(async () => {
    const { queue = [] } = await chrome.storage.local.get("queue");
    const next = queue.filter((u) => u !== page.url).concat(page.url);
    const dropped = next.splice(0, Math.max(0, next.length - MAX_WAITING));
    await chrome.storage.local.set({ [key(page.url)]: page, queue: next });
    if (dropped.length) await chrome.storage.local.remove(dropped.map(key));
  });
  await flush();
}

async function note(error, waiting) {
  const { status = {} } = await chrome.storage.local.get("status");
  await chrome.storage.local.set({ status: { ...status, error, waiting, ...(error ? {} : { sentAt: Date.now() }) } });
  await chrome.action.setBadgeText({ text: error ? "!" : "" });
}

function hub(c, method, body) {
  return fetch(`${c.hub}/api/pages`, {
    method,
    headers: { authorization: `Bearer ${c.token}`, "content-type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(15_000),
  }).catch((e) => e);
}

function flush() {
  return inTurn(async () => {
    const c = await config;
    if (!c || Date.now() < retryAt) return;
    let { queue = [] } = await chrome.storage.local.get("queue");
    while (queue.length) {
      const urls = queue.slice(0, BATCH);
      const stored = await chrome.storage.local.get(urls.map(key));
      const pages = urls.map((u) => stored[key(u)]).filter(Boolean).map((p) => ({ ...p, device: c.device }));
      const res = pages.length ? await hub(c, "POST", pages) : null;
      // A batch the hub refuses as malformed or too big would be refused every time: let it go.
      if (res && !res.ok && res.status !== 400 && res.status !== 413) {
        retryAt = Date.now() + RETRY_MIN * 60_000;
        const what = res instanceof Error ? "couldn't reach the hub" : res.status === 404 ? "this hub has no /api/pages yet" : `the hub answered ${res.status}`;
        return note(what, queue.length);
      }
      queue = queue.slice(urls.length);
      await chrome.storage.local.set({ queue });
      await chrome.storage.local.remove(urls.map(key));
    }
    await note(null, 0);
  });
}

/** Adds a site to the never list, and takes its pages back from the hub and the waiting list. */
async function forget(site) {
  const e = entry(site);
  if (!e) return { error: "not a site" };
  const s = await load();
  if (!s.never.includes(e.host)) await chrome.storage.local.set({ never: [...s.never, e.host] });
  await inTurn(async () => {
    const { queue = [] } = await chrome.storage.local.get("queue");
    const mine = (u) => blocked(u, { never: [e.host] }) === "on your list";
    await chrome.storage.local.set({ queue: queue.filter((u) => !mine(u)) });
    await chrome.storage.local.remove(queue.filter(mine).map(key));
  });
  const c = await config;
  if (!c) return { error: "no hub set" };
  const res = await hub(c, "DELETE", { host: e.host });
  if (res instanceof Error || !res.ok) return { error: "added to the list, but the hub couldn't be reached to remove its pages" };
  return { count: (await res.json()).count };
}

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (message?.ask) why(message.ask, sender.tab).then((reason) => reply({ ok: !reason, why: reason }));
  else if (message?.page && sender.tab) keep(message.page, sender.tab).then(() => reply({}), () => reply({}));
  else if (message?.forget) forget(message.forget).then(reply, (e) => reply({ error: String(e) }));
  else return false;
  return true;
});

// An address that changes without a load: tell the page, which reads itself again.
chrome.tabs.onUpdated.addListener((id, change) => {
  if (change.url) chrome.tabs.sendMessage(id, { moved: true }).catch(() => {});
});

const alarm = () => chrome.alarms.create("flush", { periodInMinutes: RETRY_MIN });
chrome.runtime.onInstalled.addListener(alarm);
chrome.runtime.onStartup.addListener(alarm);
chrome.alarms.onAlarm.addListener(() => {
  retryAt = 0;
  flush();
});
