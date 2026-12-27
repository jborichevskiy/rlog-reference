// The toolbar popup and the settings page: is this site read, pause, and the two lists.
const $ = (id) => document.getElementById(id);
const lines = (text) => text.split("\n").map((l) => l.trim()).filter(Boolean);

const saved = await chrome.storage.local.get(["paused", "never", "always", "status"]);
$("paused").checked = Boolean(saved.paused);
$("never").value = (saved.never ?? []).join("\n");
$("always").value = (saved.always ?? []).join("\n");
$("paused").onchange = () => chrome.storage.local.set({ paused: $("paused").checked }).then(site);
for (const id of ["never", "always"]) $(id).onchange = () => chrome.storage.local.set({ [id]: lines($(id).value) }).then(site);

function status(s = {}) {
  const ago = s.sentAt ? Math.round((Date.now() - s.sentAt) / 60_000) : null;
  const sent = ago == null ? "Nothing sent yet" : ago < 1 ? "Last sent just now" : ago < 90 ? `Last sent ${ago} min ago` : `Last sent ${new Date(s.sentAt).toLocaleString()}`;
  $("status").textContent = s.error ? `${s.waiting} waiting: ${s.error}` : sent;
  $("status").className = s.error ? "bad" : "dim";
}
status(saved.status);
chrome.storage.onChanged.addListener((changes) => {
  if (changes.status) status(changes.status.newValue);
  if (changes.never && document.activeElement !== $("never")) $("never").value = (changes.never.newValue ?? []).join("\n");
});

/** The tab this popup was opened over. As the settings page there is none worth showing. */
async function site() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (!tab?.url || !/^https?:/.test(tab.url)) return;
  const host = new URL(tab.url).hostname.replace(/^www\./, "");
  const answer = await chrome.runtime.sendMessage({ ask: tab.url });
  $("site").hidden = false;
  $("host").textContent = host;
  $("verdict").textContent = answer.ok ? "This page is read." : `Not read: ${answer.why}.`;
  $("forget").hidden = !answer.ok && answer.why === "on your list";
  $("forget").onclick = async () => {
    $("forget").disabled = true;
    const done = await chrome.runtime.sendMessage({ forget: host });
    await site();
    $("forget").disabled = false;
    $("verdict").textContent = done.error ?? `Not read from now on. ${done.count} of its pages removed from the hub.`;
  };
}
site();
