// Server-rendered inbox. Plain HTML/CSS, no build step — this is the file to iterate on.

export interface InboxAttachment {
  id: string;
  kind: "audio" | "photo";
  mime: string;
  bytes: number | null;
  duration_s: number | null;
  blob_key: string;
  present: boolean;
  caption: string | null;
  /** The model that wrote the caption, when the app said. */
  caption_model: string | null;
  /** Where the photo came from when it wasn't taken in rlog, e.g. "photos-library". */
  source: string | null;
  taken_at: string | null;
  /** The file's own metadata (EXIF and the rest). */
  meta: Record<string, unknown> | null;
  /** A JPEG to show when the file itself is one browsers can't (HEIC). */
  preview_key: string | null;
}

export interface InboxCapture {
  id: string;
  created_at: string;
  updated_at: string;
  lat: number | null;
  lon: number | null;
  h_accuracy: number | null;
  altitude: number | null;
  text: string | null;
  transcript: string | null;
  archived_at: string | null;
  /** "track" for an enhanced-location recording; its end (null while recording) and length. */
  kind: string | null;
  ended_at: string | null;
  distance_m: number | null;
  attachments: InboxAttachment[];
}

const esc = (s: string) =>
  s.replace(/[&<>"']/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[ch]!);

/** Words of a search, matched as case-insensitive substrings (ASCII). */
export function searchWords(q: string | undefined): string[] {
  return (q ?? "").split(/\s+/).filter(Boolean).slice(0, 8);
}

export interface InboxView {
  q: string;
  archived: boolean;
  /** False for the read-only token: no archive buttons. */
  canWrite: boolean;
}

/** Escapes `text` and marks every case-insensitive occurrence of a search word. */
function highlight(text: string, words: string[]) {
  if (!words.length) return esc(text);
  const re = new RegExp(`(${words.map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|")})`, "gi");
  return text.split(re).map((part, i) => (i % 2 ? `<mark>${esc(part)}</mark>` : esc(part))).join("");
}

const mediaUrl = (key: string) => `/media/${key.split("/").map(encodeURIComponent).join("/")}`;

function fmtDuration(s: number | null) {
  if (s == null) return "";
  const m = Math.floor(s / 60);
  return `${m}:${String(Math.round(s % 60)).padStart(2, "0")}`;
}

/** Bitmap icons; rows of [x, width] runs, drawn crisp in currentColor. */
function pixel(rows: [number, number][][], w: number, size: number) {
  const rects = rows.flatMap((runs, y) => runs.map(([x, rw]) => `<rect x="${x}" y="${y}" width="${rw}" height="1"/>`));
  const h = (size * rows.length) / w;
  return `<svg width="${size}" height="${h}" viewBox="0 0 ${w} ${rows.length}" shape-rendering="crispEdges" fill="currentColor" aria-hidden="true">${
    rects.join("")
  }</svg>`;
}

const ICON = {
  wave: pixel([[[2, 1]], [[2, 1], [4, 1]], [[0, 1], [2, 1], [4, 1], [6, 1]], [[0, 1], [2, 1], [4, 1], [6, 1]], [[2, 1], [4, 1]], [[2, 1]]], 7, 14),
  photo: pixel([[[0, 7]], [[0, 1], [6, 1]], [[0, 1], [3, 1], [6, 1]], [[0, 1], [2, 3], [6, 1]], [[0, 1], [1, 5], [6, 1]], [[0, 7]]], 7, 14),
  // Same grid as PixelIcon.search on the phone.
  search: pixel([[[2, 3]], [[1, 1], [5, 1]], [[0, 1], [6, 1]], [[0, 1], [6, 1]], [[0, 1], [6, 1]], [[1, 1], [5, 1]], [[2, 3], [6, 1]], [[7, 2]], [[7, 2]], [[9, 2]], [[9, 2]]], 11, 18),
  loc: pixel([[[10, 2]], [[8, 4]], [[6, 6]], [[4, 7]], [[2, 9]], [[0, 10]], [[5, 5]], [[5, 4]], [[5, 4]], [[5, 3]], [[5, 2]], [[5, 1]]], 12, 13),
};

/** "TRACK · 5.2 km · 1h 20m", or "TRACK · RECORDING" until it ends. */
function trackLine(c: InboxCapture) {
  if (!c.ended_at) return "TRACK · RECORDING";
  const min = Math.round((Date.parse(c.ended_at) - Date.parse(c.created_at)) / 60000);
  const time = min >= 60 ? `${Math.floor(min / 60)}h ${String(min % 60).padStart(2, "0")}m` : `${min}m`;
  const km = c.distance_m == null ? "" : ` · ${(c.distance_m / 1000).toFixed(c.distance_m < 10000 ? 2 : 1)} km`;
  return `TRACK${km} · ${time}`;
}

function renderCapture(c: InboxCapture, view: InboxView, words: string[]) {
  const audio = c.attachments.filter((a) => a.kind === "audio");
  const photos = c.attachments.filter((a) => a.kind === "photo");
  const loc = c.lat != null && c.lon != null
    ? `<a class="loc" href="https://maps.apple.com/?ll=${c.lat},${c.lon}&q=rlog" target="_blank" rel="noopener">${
      c.lat.toFixed(4)
    }, ${c.lon.toFixed(4)}${c.h_accuracy != null ? ` · ±${Math.round(c.h_accuracy)} m` : ""}</a>`
    : `<span>no location</span>`;

  const pendingTag = `<span class="tag pending">↑ pending</span>`;
  return `<article id="c-${c.id}">
  <header>
    <time datetime="${c.created_at}">${c.created_at}</time>
    <span class="meta">${loc}</span>
  </header>
  <div class="card">
  ${c.kind === "track" ? `<p class="caption"><span>${trackLine(c)}</span></p>` : ""}
  ${c.transcript ? `<p class="body">${highlight(c.transcript, words)}</p>` : ""}
  ${c.text ? `<p class="body${c.transcript ? " note" : ""}">${highlight(c.text, words)}</p>` : ""}
  ${
    audio.map((a) =>
      a.present
        ? `<div class="audio"><audio controls preload="metadata" src="${mediaUrl(a.blob_key)}"></audio></div>`
        : ""
    ).join("")
  }
  ${
    photos.length
      ? `<div class="photos">${
        photos.map((a) =>
          a.present
            ? `<a href="${mediaUrl(a.preview_key ?? a.blob_key)}" target="_blank"><img loading="lazy" src="${mediaUrl(a.preview_key ?? a.blob_key)}" alt="${esc(a.caption ?? "")}" title="${esc(a.caption ?? "")}"></a>`
            : `<div class="thumb">pending</div>`
        ).join("")
      }</div>`
      : ""
  }
  ${
    // While searching, show the captions that matched, so it's clear why a photo-only capture is here.
    photos.filter((a) => a.caption && words.some((w) => a.caption!.toLowerCase().includes(w.toLowerCase())))
      .map((a) => `<p class="caption">${ICON.photo}<span>${highlight(a.caption!, words)}</span></p>`).join("")
  }
  <div class="facts">
    ${audio.map((a) => `<span>${ICON.wave}${fmtDuration(a.duration_s)}</span>`).join("")}
    ${photos.length ? `<span>${ICON.photo}${photos.length}</span>` : ""}
    ${c.lat != null ? `<span>${ICON.loc}</span>` : ""}
    <span class="grow"></span>
    ${audio.some((a) => !a.present) || photos.some((a) => !a.present) ? pendingTag : ""}
    ${
    view.canWrite
      ? `<button class="act" data-id="${c.id}" data-archive="${c.archived_at ? "0" : "1"}">${
        c.archived_at ? "Unarchive" : "Archive"
      }</button>`
      : ""
  }
  </div>
  </div>
</article>`;
}

function href(view: InboxView, extra: Record<string, string> = {}) {
  const p = new URLSearchParams();
  if (view.q) p.set("q", view.q);
  if (view.archived) p.set("archived", "1");
  for (const [k, v] of Object.entries(extra)) p.set(k, v);
  const s = p.toString();
  return s ? `/?${s}` : "/";
}

export function renderInbox(captures: InboxCapture[], nextBefore: string | null, view: InboxView) {
  const words = searchWords(view.q);
  const title = view.archived ? "Archived" : "Inbox";
  const count = view.q ? `${captures.length}${nextBefore ? "+" : ""} match${captures.length === 1 ? "" : "es"}` : `${captures.length} shown`;
  const empty = view.q ? "No matches." : view.archived ? "Nothing archived." : "Nothing captured yet.";
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>rlog ${title.toLowerCase()}</title>
<link rel="stylesheet" href="https://unpkg.com/leaflet@1.9.4/dist/leaflet.css">
<script src="https://unpkg.com/leaflet@1.9.4/dist/leaflet.js"></script>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=JetBrains+Mono:wght@300;400;500;700&display=swap">
<style>
  /* rlog design language: Paper/Ink, JetBrains Mono, teal/ochre/pink accents. Mirrors ios/rlog/Design/Theme.swift. */
  :root {
    --bg: #E8E1D3; --fg: #161212; --fg-rgb: 22,18,18; --muted: #5A514C; --surface: #DED6C6;
    --teal: #3E9E8C; --ochre: #E3A73B; --pink: #E2456B; --lilac: #9B7BEA; --ink: #161212;
    color-scheme: light;
  }
  @media (prefers-color-scheme: dark) {
    :root { --bg: #161212; --fg: #E8E1D3; --fg-rgb: 232,225,211; --muted: #A39A8F; --surface: #221C1C; color-scheme: dark; }
  }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--fg);
    font: 14px/1.5 "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace; }
  a { color: inherit; }
  main { max-width: 720px; margin: 0 auto; padding: 32px 20px 48px; }
  h1 { font-size: 40px; font-weight: 300; letter-spacing: -0.03em; line-height: 1; margin: 0 0 24px;
    display: flex; justify-content: space-between; align-items: flex-end; gap: 12px; }
  h1 small, .label { font-size: 10px; font-weight: 400; letter-spacing: .13em; text-transform: uppercase; color: var(--muted); }
  h1 small { padding-bottom: 4px; }
  .day { display: flex; align-items: center; gap: 8px; margin: 28px 0 10px; }
  .day::after { content: ""; flex: 1; border-top: 1px solid rgba(var(--fg-rgb), .2); }
  article { margin-bottom: 14px; scroll-margin-top: 16px; }
  article header { display: flex; justify-content: space-between; gap: 12px; flex-wrap: wrap;
    font-size: 11px; font-weight: 500; letter-spacing: .06em; margin-bottom: 6px; }
  time { font-variant-numeric: tabular-nums; }
  .meta, .loc { color: rgba(var(--fg-rgb), .55); font-weight: 400; text-decoration: none; font-variant-numeric: tabular-nums; }
  .loc:hover { color: var(--fg); }
  .card { background: var(--surface); border-radius: 10px; padding: 12px 14px; display: flex; flex-direction: column; gap: 10px; }
  .body { white-space: pre-wrap; margin: 0; overflow-wrap: anywhere; }
  .body.note { color: var(--muted); }
  .audio audio { width: 100%; max-width: 420px; height: 36px; display: block; accent-color: var(--fg); }
  .photos { display: flex; gap: 6px; flex-wrap: wrap; }
  .photos img, .thumb { width: 112px; height: 112px; object-fit: cover; border-radius: 10px; display: block;
    background: rgba(var(--fg-rgb), .08); }
  .thumb { display: grid; place-items: center; font-size: 10px; letter-spacing: .1em; text-transform: uppercase; color: var(--muted);
    border: 1.5px dashed rgba(var(--fg-rgb), .45); background: none; }
  .facts { display: flex; align-items: center; gap: 14px; font-size: 12px; font-variant-numeric: tabular-nums; }
  .facts span { display: inline-flex; align-items: center; gap: 6px; }
  .facts .grow { flex: 1; }
  .tag { font-size: 9px; font-weight: 700; letter-spacing: .12em; text-transform: uppercase; padding: 4px 7px; border-radius: 5px; color: var(--ink); }
  .tag.pending { background: var(--ochre); }
  .empty { color: var(--muted); padding: 48px 0; }
  .tools { display: flex; flex-direction: column; gap: 10px; margin-bottom: 20px; }
  .search { display: flex; align-items: center; gap: 10px; height: 48px; padding: 0 6px 0 14px;
    border: 1.5px solid var(--fg); border-radius: 14px; }
  .search input { flex: 1; min-width: 0; height: 100%; border: 0; background: none; color: var(--fg); font: inherit; font-size: 15px; outline: none; }
  .search input::placeholder { color: var(--muted); }
  .search input::-webkit-search-cancel-button { display: none; }
  .search a { display: grid; place-items: center; width: 40px; height: 40px; text-decoration: none; font-size: 20px; color: var(--muted); }
  .tabs { display: flex; gap: 6px; }
  .tabs a { text-decoration: none; padding: 6px 10px; border-radius: 6px; border: 1px solid rgba(var(--fg-rgb), .3);
    font-size: 10px; letter-spacing: .1em; text-transform: uppercase; }
  .tabs a.on { background: var(--fg); color: var(--bg); border-color: var(--fg); }
  mark { background: var(--ochre); color: var(--ink); border-radius: 2px; }
  .caption { margin: 0; display: flex; gap: 8px; align-items: baseline; font-size: 12px; color: var(--muted); }
  .caption svg { flex: none; }
  .act { font: inherit; font-size: 10px; font-weight: 500; letter-spacing: .1em; text-transform: uppercase; color: var(--fg);
    background: none; border: 1px solid rgba(var(--fg-rgb), .35); border-radius: 6px; min-height: 32px; padding: 0 10px; cursor: pointer; }
  .act:hover { border-color: var(--fg); }
  .act:disabled { opacity: .5; cursor: default; }
  .gone { display: flex; align-items: center; gap: 12px; font-size: 11px; letter-spacing: .1em; text-transform: uppercase;
    color: var(--muted); padding: 10px 14px; border: 1.5px dashed rgba(var(--fg-rgb), .35); border-radius: 10px; }
  nav { margin: 28px 0 0; }
  nav a { display: inline-flex; align-items: center; min-height: 44px; padding: 0 18px; border: 1.5px solid var(--fg);
    border-radius: 8px; text-decoration: none; font-size: 11px; font-weight: 500; letter-spacing: .08em; text-transform: uppercase; }
  nav a:hover { background: var(--surface); }
  #map { height: 340px; border-radius: 10px; margin-bottom: 10px; background: var(--surface); }
  /* Quiet the basemap so the trails carry the color. */
  #map .leaflet-tile-pane { filter: grayscale(1) sepia(.25) contrast(.9) brightness(1.02); }
  @media (prefers-color-scheme: dark) {
    #map .leaflet-tile-pane { filter: grayscale(1) invert(1) sepia(.2) contrast(.85) brightness(.9); }
  }
  .leaflet-container { font: inherit; background: var(--surface); }
  .leaflet-tooltip { font: 11px "JetBrains Mono", ui-monospace, monospace; background: var(--fg); color: var(--bg);
    border: 0; border-radius: 6px; box-shadow: none; }
  .leaflet-tooltip::before { display: none; }
  .leaflet-control-attribution { background: transparent !important; font-size: 9px; }
  .map-bar { display: flex; gap: 8px 14px; flex-wrap: wrap; align-items: center; font-size: 11px; color: var(--muted); margin-bottom: 8px; }
  .map-bar #range { display: inline-flex; gap: 6px; }
  .map-bar #range a { text-decoration: none; padding: 4px 8px; border-radius: 5px; border: 1px solid rgba(var(--fg-rgb), .3);
    letter-spacing: .08em; text-transform: uppercase; font-size: 10px; color: var(--fg); }
  .map-bar #range a.on { background: var(--fg); color: var(--bg); border-color: var(--fg); }
  .legend { display: inline-flex; align-items: center; gap: 5px; margin-right: 8px; }
  .legend i { width: 14px; height: 4px; border-radius: 1px; display: inline-block; }
</style>
</head>
<body>
<main>
  <h1>${title} <small>${count}</small></h1>
  <div class="tools">
    <form class="search" action="/" method="get" role="search">
      ${ICON.search}
      <input type="search" name="q" value="${esc(view.q)}" placeholder="Search your logs…" autocomplete="off" aria-label="Search">
      ${view.archived ? `<input type="hidden" name="archived" value="1">` : ""}
      ${view.q ? `<a href="${href({ ...view, q: "" })}" aria-label="Clear">×</a>` : ""}
    </form>
    <div class="tabs">
      <a href="${href({ ...view, archived: false })}"${view.archived ? "" : ` class="on"`}>Inbox</a>
      <a href="${href({ ...view, archived: true })}"${view.archived ? ` class="on"` : ""}>Archived</a>
    </div>
  </div>
  ${view.q ? "" : `<div id="map"></div>
  <div class="map-bar"><span id="range"></span><span id="legend"></span></div>`}
  ${captures.length ? captures.map((c) => renderCapture(c, view, words)).join("\n") : `<p class="empty">${empty}</p>`}
  ${nextBefore ? `<nav><a href="${href(view, { before: nextBefore })}">Older →</a></nav>` : ""}
</main>
<script>
  // Archive/unarchive in place. The card collapses to a line with UNDO, since it no
  // longer belongs on this tab.
  document.addEventListener("click", async (e) => {
    const btn = e.target.closest("button[data-archive]");
    if (!btn) return;
    const article = btn.closest("article");
    const set = async (archived) => {
      const res = await fetch("/api/captures/" + btn.dataset.id + "/archive", {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ archived }),
      });
      if (!res.ok) throw new Error("HTTP " + res.status);
    };
    const archive = btn.dataset.archive === "1";
    btn.disabled = true;
    try {
      await set(archive);
    } catch (err) {
      btn.disabled = false;
      btn.textContent = "Failed — retry";
      return;
    }
    const card = article.innerHTML;
    article.innerHTML = '<div class="gone">' + (archive ? "Archived" : "Moved to inbox") +
      ' <button class="act">Undo</button></div>';
    article.querySelector("button").addEventListener("click", async (ev) => {
      ev.target.disabled = true;
      try { await set(!archive); article.innerHTML = card; } catch { ev.target.disabled = false; ev.target.textContent = "Failed — retry"; }
    });
  });

  // Breadcrumb map: one polyline per local day, plus a pin per capture on this page.
  if (document.getElementById("map")) (async () => {
    const pins = ${
    JSON.stringify(
      captures.filter((c) => c.lat != null && c.lon != null).map((c) => ({
        id: c.id, lat: c.lat, lon: c.lon, t: c.created_at, label: (c.text ?? c.transcript ?? "").slice(0, 80),
      })),
    ).replace(/</g, "\\u003c")
  };
    const params = new URLSearchParams(location.search);
    const days = Math.max(1, Number(params.get("days")) || 7);
    const range = document.getElementById("range");
    range.innerHTML = [1, 7, 30, 365].map((d) => {
      const p = new URLSearchParams(params); p.set("days", d);
      return '<a href="?' + p + '"' + (d === days ? ' class="on"' : "") + '>' + (d === 1 ? "today" : d + "d") + '</a>';
    }).join(" ");

    const map = L.map("map", { zoomControl: false });
    L.tileLayer("https://tile.openstreetmap.org/{z}/{x}/{y}.png", {
      maxZoom: 19, attribution: "&copy; OpenStreetMap",
    }).addTo(map);
    map.setView([0, 0], 2);

    const from = new Date(); from.setHours(0, 0, 0, 0); from.setDate(from.getDate() - (days - 1));
    const res = await fetch("/api/locations?from=" + encodeURIComponent(from.toISOString()));
    const { locations } = res.ok ? await res.json() : { locations: [] };

    const byDay = new Map();
    for (const p of locations) {
      const key = new Date(p.ts).toLocaleDateString(undefined, { month: "short", day: "numeric" });
      if (!byDay.has(key)) byDay.set(key, []);
      byDay.get(key).push([p.lat, p.lon]);
    }
    const colors = ["#3E9E8C", "#E2456B", "#E3A73B", "#9B7BEA", "#2A1517", "#5A514C", "#161212"];
    const bounds = L.latLngBounds([]);
    const legend = [];
    [...byDay.entries()].forEach(([day, pts], i) => {
      const color = colors[i % colors.length];
      L.polyline(pts, { color, weight: 4, opacity: 0.8 }).bindTooltip(day + " · " + pts.length + " pts").addTo(map);
      pts.forEach((p) => bounds.extend(p));
      legend.push('<span class="legend"><i style="background:' + color + '"></i>' + day + '</span>');
    });
    for (const c of pins) {
      L.circleMarker([c.lat, c.lon], { radius: 6, color: "#E8E1D3", weight: 2, fillColor: "#161212", fillOpacity: 1 })
        .bindTooltip(new Date(c.t).toLocaleString() + (c.label ? " — " + c.label.replace(/</g, "&lt;") : ""))
        .on("click", () => document.getElementById("c-" + c.id)?.scrollIntoView({ behavior: "smooth" }))
        .addTo(map);
      bounds.extend([c.lat, c.lon]);
    }
    document.getElementById("legend").innerHTML =
      (legend.length ? legend.join(" ") : "no breadcrumbs in range") + " · " + locations.length + " pts";
    if (bounds.isValid()) map.fitBounds(bounds, { padding: [24, 24], maxZoom: 16 });
  })();

  // Render times in the viewer's timezone and insert day headers.
  const dayFmt = new Intl.DateTimeFormat("en-US", { weekday: "short", month: "short", day: "numeric", year: "numeric" });
  const timeFmt = new Intl.DateTimeFormat("en-US", { hour: "numeric", minute: "2-digit", hour12: true });
  const today = dayFmt.format(new Date());
  const yesterday = dayFmt.format(new Date(Date.now() - 864e5));
  let lastDay = null;
  for (const t of document.querySelectorAll("article time")) {
    const d = new Date(t.getAttribute("datetime"));
    t.textContent = timeFmt.format(d);
    t.title = d.toString();
    const day = dayFmt.format(d);
    if (day !== lastDay) {
      const h = document.createElement("div");
      h.className = "day label";
      h.textContent = day === today ? "Today" : day === yesterday ? "Yesterday" : day;
      t.closest("article").before(h);
      lastDay = day;
    }
  }
</script>
</body>
</html>`;
}
