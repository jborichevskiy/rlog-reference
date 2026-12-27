// Reads the text of the page in this tab and hands it to background.js, which sends it to the hub.
// It runs in every page, so it does as little as it can:
//   - nothing until the page has loaded, been visible, and been still for SETTLE;
//   - then one read of the text, in the browser's idle time;
//   - one more when the tab is left, for what loaded or changed since, and only if the text differs;
//   - again SETTLE after the address changes without a load (a single-page app).
// A tab that is opened in the background and never looked at is never read.
(() => {
  if (window.top !== window) return;
  if (document.contentType !== "text/html" && document.contentType !== "application/xhtml+xml") return;

  const SETTLE = 3000;
  /** Characters kept of one page. A long article is 30,000 to 60,000. */
  const MAX = 200_000;
  /** A page whose text takes longer than this to read is read once per address. */
  const SLOW_MS = 50;
  /** Under this there is nothing worth searching for: an empty app shell, an image. */
  const MIN = 80;
  /** A page that asks for a password or a card is skipped whatever its address. */
  const SENSITIVE = 'input[type="password"], input[autocomplete^="cc-"]';

  let timer = 0;
  /** The address last read, the text sent for it, and whether reading it was slow. */
  let last = { url: "", text: "", slow: false };
  /** What background.js said about an address: may it be read? */
  let asked = { url: "", ok: false };
  let dead = false;

  /** null when the extension was reloaded or removed under this page: stop for good. */
  async function tell(message) {
    try {
      return await chrome.runtime.sendMessage(message);
    } catch {
      dead = true;
      clearTimeout(timer);
      return null;
    }
  }

  async function read() {
    if (dead || !document.body) return;
    const url = location.href;
    if (last.url === url && last.slow) return;
    if (asked.url !== url) asked = { url, ok: Boolean((await tell({ ask: url }))?.ok) };
    if (!asked.ok || location.href !== url || document.querySelector(SENSITIVE)) return;

    const began = performance.now();
    // innerText is what the page shows: no scripts, styles, hidden parts or what was typed into fields.
    let text = document.body.innerText;
    const slow = performance.now() - began > SLOW_MS;
    text = text.slice(0, MAX * 2).replace(/[ \t\u00a0]+/g, " ").replace(/ ?\n[ \n]*/g, "\n").trim().slice(0, MAX);
    const same = last.url === url && last.text === text;
    last = { url, text, slow };
    if (text.length < MIN || same) return;
    await tell({ page: { url, title: document.title, text, ts: new Date().toISOString() } });
  }

  function soon() {
    clearTimeout(timer);
    if (dead || document.hidden) return;
    timer = setTimeout(() => requestIdleCallback(read, { timeout: 10_000 }), SETTLE);
  }

  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) {
      // Back to a page that was read already: the read on leaving it again is enough.
      if (last.url !== location.href) soon();
    } else if (last.url === location.href) {
      clearTimeout(timer);
      read();
    } else {
      // Left before it was ever read: it wasn't looked at for long enough to count.
      clearTimeout(timer);
    }
  });
  // background.js says when this tab's address changed without a load.
  chrome.runtime.onMessage.addListener((message) => {
    if (message?.moved && location.href !== last.url) soon();
  });
  soon();
})();
