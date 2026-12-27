// The conversation with the builder, as a page: the builder can change this like any other part
// of the site. It talks to the app, not to a server:
//   chat.call(name, args) -> promise     send { text } · sendTakes { text } · stop · restore { rev } ·
//                                        look { take } · keep · drop · newConversation · home · reload ·
//                                        close · setShowPage { on } · point · clearPointing · state
//   "point" closes the sheet; his next tap on the page picks an element, and the sheet reopens
//   with state.pointing set. The next send tells the builder what he pointed at.
//   window event "chat:state"            detail = the whole state, sent whenever anything changes
// A send only goes through just after a real touch in this sheet, one send per touch.
// Two views, one at a time: CHAT (turns, notes, the box) and HISTORY (the site's revisions).
// One button beside the box: a mic when the box is empty, send when it has words, stop while
// listening or while the builder works.
// If this page breaks, shake the phone: the app's own panel can put it back.
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; return n; };
const call = (name, args) => window.chat ? window.chat.call(name, args) : Promise.reject(new Error("Open this from the playground app."));

let state = { turns: [], revisions: [], working: false, activity: "", takes: null };
let view = "chat";
let listening = false;
let heardBefore = "";
let drawn = "";
let problem = "";

function clock(since) {
  const s = Math.max(Math.floor((Date.now() - new Date(since).getTime()) / 1000), 0);
  return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
}

function statusOf(turn) {
  const edits = turn.steps.filter((s) => ["site_write", "site_edit", "site_delete"].includes(s.tool)).length;
  const steps = turn.steps.length + (turn.steps.length === 1 ? " step, " : " steps, ") + edits + (edits === 1 ? " file change" : " file changes");
  if (turn.state !== "working") return steps;
  return [turn.asked_at ? clock(turn.asked_at) : "", state.activity || "starting", steps].filter(Boolean).join(" · ");
}

// The lists are rebuilt only when what they show has changed, so a scroll isn't interrupted.
function drawTurns() {
  const turns = $("turns");
  const atEnd = turns.scrollHeight - turns.scrollTop - turns.clientHeight < 80;
  turns.replaceChildren();
  if (!state.turns.length && !state.takes) turns.append(el("div", "empty", "Say what to build or change."));
  for (const turn of state.turns) {
    const box = el("div", "turn");
    box.append(el("div", "q", turn.question));
    if (turn.state === "working") { const s = el("div", "status live", statusOf(turn)); s.id = "live"; box.append(s); }
    else if (turn.steps.length) box.append(el("div", "status", statusOf(turn)));
    if (turn.answer) box.append(el("div", "a", turn.answer));
    if (turn.state === "failed") box.append(el("div", "status live", "Failed."));
    if (turn.state === "stopped") box.append(el("div", "status", "Stopped."));
    turns.append(box);
  }
  if (state.takes) {
    const box = el("div", "turn");
    box.append(el("div", "q", "×3  " + state.takes.text));
    for (const take of state.takes.takes) {
      box.append(el("div", "status" + (take.state === "working" ? " live" : ""), take.name.toUpperCase() + " · " + (take.state === "working" ? "working, " + take.steps + " steps" : take.state)));
      if (take.answer) box.append(el("div", "a", take.answer));
    }
    box.append(el("div", "status", "Close this, look at A, B and C on the page, then keep one."));
    turns.append(box);
  }
  if (atEnd) turns.scrollTop = turns.scrollHeight;
}

function drawHistory() {
  const history = $("history");
  history.replaceChildren();
  const fresh = el("button", "rev");
  fresh.append(el("div", "m", "Start a new conversation"), el("div", "t", "THE SITE STAYS AS IT IS"));
  fresh.addEventListener("click", () => { call("newConversation"); show("chat"); });
  history.append(fresh);
  state.revisions.forEach((rev, i) => {
    const row = el("button", "rev" + (i === 0 ? " now" : ""));
    row.append(el("div", "m", rev.message), el("div", "t", new Date(rev.time).toLocaleString() + (i === 0 ? " · NOW" : " · TAP TO RESTORE")));
    if (i > 0) row.addEventListener("click", () => call("restore", { rev: rev.rev }).catch(fail));
    history.append(row);
  });
}

function drawNotes() {
  const notes = $("notes");
  notes.replaceChildren();
  if (state.takes) return;
  if (state.sees) {
    const see = el("button", "", state.showPage ? "● WITH A PICTURE OF THE PAGE" : "○ NO PICTURE");
    see.addEventListener("click", () => call("setShowPage", { on: !state.showPage }));
    notes.append(see);
  }
  if (state.pointing) {
    const about = el("button", "hot", "ABOUT  " + String(state.pointing).slice(0, 24) + "  ×");
    about.addEventListener("click", () => call("clearPointing"));
    notes.append(about);
  } else if (!state.working) {
    const point = el("button", "", "⌖ POINT");
    point.addEventListener("click", () => call("point"));
    notes.append(point);
  }
  if (state.errors) notes.append(el("span", "hot", state.errors + (state.errors === 1 ? " PAGE ERROR" : " PAGE ERRORS")));
  if (!state.working && $("draft").value.trim()) {
    const triple = el("button", "", "×3 TAKES");
    triple.addEventListener("click", () => submit("sendTakes"));
    notes.append(triple);
  }
}

function mode() {
  if (listening || state.working) return "stop";
  return $("draft").value.trim() ? "send" : "mic";
}

function render() {
  const said = problem || state.problem || "";
  $("problem").hidden = !said;
  $("problem").textContent = said;
  $("tabChat").classList.toggle("on", view === "chat");
  $("tabHistory").classList.toggle("on", view === "history");
  $("turns").hidden = view !== "chat";
  $("history").hidden = view !== "history";
  $("notes").hidden = view !== "chat";
  document.querySelector("footer").hidden = view !== "chat" || !!state.takes;

  const now = JSON.stringify([state.turns, state.takes, state.revisions]);
  if (now !== drawn) { drawn = now; drawTurns(); drawHistory(); }
  const live = $("live");
  const last = state.turns[state.turns.length - 1];
  if (live && last) live.textContent = statusOf(last);
  drawNotes();
  $("go").className = mode();
}

function show(which) {
  view = which;
  render();
  if (which === "chat") {
    const end = () => { const t = $("turns"); t.scrollTop = t.scrollHeight; };
    end();
    requestAnimationFrame(end);
    setTimeout(end, 300);
  }
}

function fail(e) { problem = (e && e.message) || String(e); render(); }

// The page reloads when the site changes; what was being typed survives that.
function keep() { try { sessionStorage.setItem("draft", $("draft").value); } catch {} }

function grow() {
  const draft = $("draft");
  draft.style.height = "auto";
  draft.style.height = Math.min(draft.scrollHeight, 140) + "px";
}

function setDraft(text) { $("draft").value = text; keep(); grow(); render(); }

function submit(verb) {
  const text = $("draft").value.trim();
  if (!text) return;
  problem = "";
  setDraft("");
  call(verb, { text }).then(() => { if (verb === "sendTakes") call("close"); }).catch((e) => { setDraft(text); fail(e); });
}

// The mic: tap to dictate into the box, tap again to stop. The words can be fixed before sending.
async function startListening() {
  if (!window.native) return fail(new Error("Dictation needs the playground app."));
  listening = true;
  heardBefore = $("draft").value.trim();
  render();
  window.native.call("haptics.tap", { style: "light" }).catch(() => {});
  try { await window.native.call("dictation.start"); } catch (e) { listening = false; fail(e); }
}
async function stopListening() {
  listening = false;
  render();
  const heard = await window.native.call("dictation.stop").catch(() => null);
  if (heard) setDraft((heardBefore ? heardBefore + " " : "") + heard.text);
}

$("go").addEventListener("click", () => {
  if (listening) return stopListening();
  if (state.working) return call("stop").catch(fail);
  if ($("draft").value.trim()) return submit("send");
  startListening();
});
$("tabChat").addEventListener("click", () => show("chat"));
$("tabHistory").addEventListener("click", () => show("history"));
$("home").addEventListener("click", () => call("home"));
$("reload").addEventListener("click", () => call("reload"));
$("draft").addEventListener("input", () => { grow(); keep(); render(); });
addEventListener("native:dictation", (e) => { if (listening) setDraft((heardBefore ? heardBefore + " " : "") + e.detail.text); });
addEventListener("chat:state", (e) => { state = e.detail; render(); });
setInterval(() => { if (state.working && view === "chat") render(); }, 1000);

try { $("draft").value = sessionStorage.getItem("draft") || ""; } catch {}
grow();
render();
call("state").then((s) => { state = s; show("chat"); }).catch(fail);
