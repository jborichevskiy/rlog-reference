// A note as a post for the Hugo blog: one Markdown file under content/posts and its
// photos and videos under static/<slug>/. The same note always gives the same files.
//   deno task post "<note title or id>"
import { mkdir, readdir, readFile, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";

export interface PostNote {
  id: string;
  title: string | null;
  text: string | null;
}

export interface PostAttachment {
  id: string;
  kind: string;
  mime: string;
  present: boolean;
  preview: boolean;
  /** The file's size, where known. */
  bytes?: number | null;
  /** A video's size in pixels, where known (the hub reads it from the poster). */
  width?: number | null;
  height?: number | null;
}

export interface PostImage {
  /** The attachment it comes from. */
  id: string;
  /** Where it goes in the blog repo, e.g. static/my-post/1a2b3c4d.jpg. */
  path: string;
  /** False when the note marks the photo "no location". */
  location: boolean;
  /** True for the still that stands in for a video until it plays: the attachment's JPEG preview. */
  poster?: boolean;
}

export interface Post {
  note: string;
  slug: string;
  /** content/posts/<slug>.md */
  path: string;
  markdown: string;
  images: PostImage[];
  /** Things that came out wrong: a photo with no file, a slug that can't be used. */
  problems: string[];
}

// --- front matter -------------------------------------------------------------

export interface Front {
  /** The note's own front matter lines, as written, without the ones the export sets. */
  lines: string[];
  title: string | null;
  date: string | null;
  slug: string | null;
  body: string;
}

const OURS = new Set(["title", "date", "slug", "rlog"]);

/** Splits a leading `---` block off the note. Only top-level `key: value` lines are read. */
export function parseFront(text: string): Front {
  const front: Front = { lines: [], title: null, date: null, slug: null, body: text };
  const all = text.replace(/\r\n/g, "\n").split("\n");
  if (all[0]?.trim() !== "---") return { ...front, body: all.join("\n") };
  const end = all.findIndex((l, i) => i > 0 && l.trim() === "---");
  if (end < 0) return { ...front, body: all.join("\n") };
  let skipping = false;
  for (const line of all.slice(1, end)) {
    const m = line.match(/^([A-Za-z_][\w-]*):\s*(.*)$/);
    if (m && OURS.has(m[1])) {
      const value = unquote(m[2]);
      if (m[1] === "title") front.title = value || null;
      if (m[1] === "date") front.date = value || null;
      if (m[1] === "slug") front.slug = value || null;
      skipping = true; // and any indented lines under it
    } else if (m || !skipping || !/^\s/.test(line)) {
      skipping = false;
      if (line.trim()) front.lines.push(line.trimEnd());
    }
  }
  front.body = all.slice(end + 1).join("\n");
  return front;
}

function unquote(v: string): string {
  const s = v.trim();
  if (s.length >= 2 && s[0] === '"' && s.at(-1) === '"') {
    try {
      return String(JSON.parse(s));
    } catch { /* not JSON-style quoting; fall through */ }
  }
  if (s.length >= 2 && s[0] === "'" && s.at(-1) === "'") return s.slice(1, -1).replace(/''/g, "'");
  return s;
}

export function slugify(s: string): string {
  return s.normalize("NFKD").replace(/[\u0300-\u036f]/g, "").toLowerCase()
    .replace(/['’]/g, "").replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 80).replace(/-+$/, "");
}

export const validSlug = (s: string) => /^[a-z0-9][a-z0-9-]*$/.test(s) && s.length <= 80;

/** The title a post gets: the front matter's, the note's, else its first line. */
export function postTitle(note: PostNote, front = parseFront(note.text ?? "")): string {
  const first = front.body.split("\n").find((l) => l.trim())?.replace(/^#+\s*/, "").trim();
  return front.title ?? (note.title?.trim() || null) ?? first ?? "Untitled";
}

// --- body ---------------------------------------------------------------------

const EMBED = /!\[([^\]]*)\]\(attachment:([0-9a-fA-F-]{36})(?:\s+"([^"]*)")?\)/g;
const NO_LOCATION = /^no[ -]?(location|gps)$/i;
const EXT: Record<string, string> = {
  "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "video/mp4": "mp4", "video/webm": "webm",
};
const isVideo = (mime: string) => mime.startsWith("video/");
/** What a browser can show as it is. Anything else (HEIC) goes as its JPEG preview. */
export const servedAsIs = (mime: string) => mime in EXT;
/** Cloudflare Pages takes no file larger than this, and a build with one fails. */
export const MAX_FILE_BYTES = 25 * 1024 * 1024;

/** `today` is the post's date (YYYY-MM-DD) unless the note's front matter sets one. */
export async function renderPost(
  note: PostNote,
  attachments: PostAttachment[],
  opts: { slug: string; today: string },
): Promise<Post> {
  const front = parseFront(note.text ?? "");
  const title = postTitle(note, front);
  const { slug } = opts;
  const problems: string[] = [];
  const images = new Map<string, PostImage>();
  const byId = new Map(attachments.map((a) => [a.id.toLowerCase(), a]));

  const figure = (said: string, id: string, mark = ""): string => {
    // `![caption|400](…)` shows it 400 pixels wide, in the middle of the page;
    // `![caption|400|left](…)` keeps it at the left.
    const sized = said.match(/^(.*)\|\s*(\d{2,4})\s*(?:\|\s*(left)\s*)?$/i);
    const alt = sized ? sized[1] : said;
    const wide = sized ? Number(sized[2]) : null;
    const where = sized && !sized[3] ? ` position="center"` : "";
    const att = byId.get(id.toLowerCase());
    // A video's preview is only its poster, never the video.
    const ext = att && (EXT[att.mime] && att.present ? EXT[att.mime] : att.preview && !isVideo(att.mime) ? "jpg" : null);
    if (!att || att.kind !== "photo" || !ext) {
      problems.push(
        !att
          ? `photo ${id.slice(0, 8)} isn't attached to this note`
          : `photo ${id.slice(0, 8)} has no file on the hub that a browser can show yet`,
      );
      return `<!-- missing photo ${id.slice(0, 8)} -->`;
    }
    if (EXT[att.mime] && att.present && (att.bytes ?? 0) > MAX_FILE_BYTES) {
      problems.push(`${isVideo(att.mime) ? "video" : "photo"} ${id.slice(0, 8)} is ${Math.round(att.bytes! / 1024 / 1024)} MB, and the blog's host takes files up to 25 MB`);
    }
    const name = att.id.toLowerCase().slice(0, 8);
    const file = `${name}.${ext}`;
    // Marked once, a photo used twice loses its location both times.
    const location = !NO_LOCATION.test(mark.trim()) && (images.get(att.id)?.location ?? true);
    images.set(att.id, { id: att.id, path: `static/${slug}/${file}`, location });
    const caption = alt.trim() === "Photo" ? "" : alt.trim();
    const quoted = caption.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
    const words = caption ? ` caption="${quoted}" alt="${quoted}"` : "";
    if (!isVideo(att.mime)) return `{{<figure src="/${slug}/${file}"${wide ? ` style="width:${wide}px"` : ""}${where}${words}>}}`;
    // It plays like a GIF: at once, silently, over and over. The poster shows until it does.
    let still = "";
    if (att.preview) {
      images.set(`${att.id} poster`, { id: att.id, path: `static/${slug}/${name}.jpg`, location, poster: true });
      still = ` poster="/${slug}/${name}.jpg"`;
    }
    // The page shows a video at the size these give it, scaled down to fit.
    const [w, h] = att.width && att.height
      ? wide ? [wide, Math.round(wide * att.height / att.width)] : [att.width, att.height]
      : [wide, null];
    const size = (w ? ` width="${w}"` : "") + (h ? ` height="${h}"` : "");
    return `{{<video src="/${slug}/${file}"${still}${size}${where}${words}>}}`;
  };

  const out: string[] = [];
  const push = (line: string) => {
    // One blank line at most, outside code.
    if (line === "" && (out.length === 0 || out.at(-1) === "")) return;
    out.push(line);
  };
  let fence: string | null = null;
  let seenText = false;
  for (const raw of front.body.split("\n")) {
    const line = raw.trimEnd();
    const mark = line.match(/^\s*(`{3,}|~{3,})/)?.[1];
    if (fence) {
      out.push(line);
      if (mark && mark[0] === fence[0] && mark.length >= fence.length && line.trim() === mark) fence = null;
      continue;
    }
    if (mark) {
      fence = mark;
      seenText = true;
      out.push(line);
      continue;
    }
    // The title is in the front matter; a first heading that repeats it would show twice.
    if (!seenText && line.trim()) {
      seenText = true;
      if (/^#\s/.test(line) && line.replace(/^#\s+/, "").trim() === title) continue;
    }
    // A photo stands as its own block, wherever it was typed.
    let last = 0;
    for (const m of line.matchAll(EMBED)) {
      const before = prose(line.slice(last, m.index)).trimEnd();
      if (before.trim()) push(before);
      push("");
      push(figure(m[1], m[2], m[3]));
      push("");
      last = m.index + m[0].length;
    }
    const rest = prose(line.slice(last));
    if (last === 0) push(rest);
    else if (rest.trim()) push(rest.trimStart());
  }
  if (fence) out.push(fence);
  while (out.at(-1) === "") out.pop();

  const head = [
    `title: ${JSON.stringify(title)}`,
    `date: ${front.date ?? opts.today}`,
    ...front.lines,
  ];
  if (!out.length) problems.push("the note has no text");
  const unstamped = `---\n${head.join("\n")}\n---\n${out.join("\n")}\n`;
  return {
    note: note.id,
    slug,
    path: `content/posts/${slug}.md`,
    markdown: await stamp(unstamped, note.id),
    images: [...images.values()],
    problems,
  };
}

/** `[[Title]]` and `[[target|shown]]` become plain words, except inside `code`. */
function prose(s: string): string {
  return s.split(/(`+[^`]*`+)/).map((part, i) =>
    i % 2 ? part : part.replace(/\[\[([^\]|]+)(?:\|([^\]]+))?\]\]/g, (_, target, shown) => shown ?? target)
  ).join("");
}

// --- the stamp ------------------------------------------------------------------
// Each exported file says which note it came from and carries a hash of the rest of the
// file. An export only replaces a file whose stamp still matches, so a post that was
// written or edited by hand in the blog repo isn't overwritten without being asked.

const STAMP = /^rlog: (\S+) ([0-9a-f]{16})\n/m;

async function digest(s: string): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  return Array.from(d.slice(0, 8), (b) => b.toString(16).padStart(2, "0")).join("");
}

async function stamp(markdown: string, note: string): Promise<string> {
  const end = markdown.indexOf("\n---\n", 3) + 1;
  return markdown.slice(0, end) + `rlog: ${note} ${await digest(markdown)}\n` + markdown.slice(end);
}

export type StampState =
  | { kind: "none" } // not written by an export
  | { kind: "intact"; note: string }
  | { kind: "edited"; note: string }; // changed since it was exported

export async function readStamp(markdown: string): Promise<StampState> {
  const m = markdown.match(STAMP);
  if (!m) return { kind: "none" };
  const rest = markdown.slice(0, m.index) + markdown.slice(m.index! + m[0].length);
  return { kind: (await digest(rest)) === m[2] ? "intact" : "edited", note: m[1] };
}

// --- photos -------------------------------------------------------------------
// A photo goes to the blog as it is, metadata included. One marked "no location" in the
// note, `![caption](attachment:<id> "no location")`, has where it was taken removed: the
// GPS part of its EXIF, its XMP (which can repeat the coordinates) and the extra images
// an iPhone appends after the picture. Camera, dates, colour profile and orientation stay.
// A GIF loses its comments and XMP; its frames, timing and looping stay. An MP4 loses
// the metadata it carries beside its tracks (where an iPhone writes the place), and
// nothing else about it changes. A WebM can't be cleaned here, so one marked isn't published.

export function withoutLocation(data: Uint8Array, mime: string): Uint8Array<ArrayBuffer> {
  if (mime === "image/jpeg") return jpegWithoutLocation(data);
  if (mime === "image/png") return pngWithoutLocation(data);
  if (mime === "image/gif") return gifWithoutLocation(data);
  if (mime === "video/mp4") return mp4WithoutLocation(data);
  if (mime === "video/webm") throw new Error("a WebM can't have its location removed; use an MP4, or take the mark off");
  throw new Error(`can't publish ${mime}`);
}

const ascii = (b: Uint8Array, at: number, s: string) =>
  b.length >= at + s.length && [...s].every((ch, i) => b[at + i] === ch.charCodeAt(0));

function concat(parts: Uint8Array[]): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

export function jpegWithoutLocation(b: Uint8Array): Uint8Array<ArrayBuffer> {
  if (b[0] !== 0xff || b[1] !== 0xd8) throw new Error("not a JPEG");
  const kept: Uint8Array[] = [b.subarray(0, 2)];
  let i = 2;
  while (true) {
    if (i + 1 >= b.length) throw new Error("JPEG ends early");
    if (b[i] !== 0xff) throw new Error("bad JPEG marker");
    const marker = b[i + 1];
    if (marker === 0xff) { // padding
      i++;
      continue;
    }
    if (marker === 0xd9) { // end of image: anything after it is dropped
      kept.push(b.subarray(i, i + 2));
      break;
    }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      kept.push(b.subarray(i, i + 2));
      i += 2;
      continue;
    }
    if (i + 3 >= b.length) throw new Error("JPEG ends early");
    const len = (b[i + 2] << 8) | b[i + 3];
    let end = i + 2 + len;
    if (len < 2 || end > b.length) throw new Error("bad JPEG segment");
    if (marker === 0xda) {
      // Scan data runs to the next real marker (FF followed by anything but 00 or a restart).
      while (end + 1 < b.length && !(b[end] === 0xff && b[end + 1] !== 0x00 && b[end + 1] !== 0xff && !(b[end + 1] >= 0xd0 && b[end + 1] <= 0xd7))) end++;
      if (end + 1 >= b.length) { // no end marker: keep what's there and close it
        kept.push(b.subarray(i), new Uint8Array([0xff, 0xd9]));
        break;
      }
      kept.push(b.subarray(i, end));
    } else if (marker === 0xe1 && ascii(b, i + 4, "Exif\0\0")) {
      const seg = b.slice(i, end);
      dropGps(seg.subarray(10));
      kept.push(seg);
    } else if (marker === 0xe1 && (ascii(b, i + 4, "http://ns.adobe.com/xap/1.0/") || ascii(b, i + 4, "http://ns.adobe.com/xmp/extension/"))) {
      // XMP: dropped
    } else if (marker === 0xe2 && ascii(b, i + 4, "MPF\0")) {
      // The index of the appended images, which are dropped
    } else {
      kept.push(b.subarray(i, end));
    }
    i = end;
  }
  return concat(kept);
}

/** Takes the GPS directory out of EXIF data, in place: its values are zeroed and the entry pointing at it removed. */
function dropGps(tiff: Uint8Array) {
  if (tiff.length < 8) return;
  const little = tiff[0] === 0x49;
  const u16 = (at: number) => little ? tiff[at] | (tiff[at + 1] << 8) : (tiff[at] << 8) | tiff[at + 1];
  const u32 = (at: number) => little ? (u16(at) | (u16(at + 2) << 16)) >>> 0 : ((u16(at) << 16) | u16(at + 2)) >>> 0;
  const set16 = (at: number, v: number) => {
    tiff[at + (little ? 0 : 1)] = v & 0xff;
    tiff[at + (little ? 1 : 0)] = v >> 8;
  };
  const SIZE = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8];
  const dir = u32(4);
  if (dir + 2 > tiff.length) return;
  const count = u16(dir);
  const after = dir + 2 + count * 12; // the pointer to the next directory
  if (after + 4 > tiff.length) return;
  for (let n = 0; n < count; n++) {
    const at = dir + 2 + n * 12;
    if (u16(at) !== 0x8825) continue;
    const gps = u32(at + 8);
    if (gps + 2 <= tiff.length) {
      const entries = u16(gps);
      for (let g = 0; g < entries; g++) {
        const e = gps + 2 + g * 12;
        if (e + 12 > tiff.length) break;
        const bytes = (SIZE[u16(e + 2)] ?? 1) * u32(e + 4);
        const where = u32(e + 8);
        if (bytes > 4 && where + bytes <= tiff.length) tiff.fill(0, where, where + bytes);
        tiff.fill(0, e, e + 12);
      }
      set16(gps, 0);
    }
    tiff.copyWithin(at, at + 12, after + 4);
    tiff.fill(0, after + 4 - 12, after + 4);
    set16(dir, count - 1);
    return;
  }
}

const PNG_DROPPED = new Set(["eXIf", "tEXt", "zTXt", "iTXt"]);

export function pngWithoutLocation(b: Uint8Array): Uint8Array<ArrayBuffer> {
  const sig = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  if (!sig.every((v, i) => b[i] === v)) throw new Error("not a PNG");
  const kept: Uint8Array[] = [b.subarray(0, 8)];
  let i = 8;
  while (i + 12 <= b.length) {
    const len = ((b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3]) >>> 0;
    const type = String.fromCharCode(b[i + 4], b[i + 5], b[i + 6], b[i + 7]);
    const end = i + 12 + len;
    if (end > b.length) throw new Error("bad PNG chunk");
    if (!PNG_DROPPED.has(type)) kept.push(b.subarray(i, end));
    i = end;
    if (type === "IEND") break;
  }
  return concat(kept);
}

export function gifWithoutLocation(b: Uint8Array): Uint8Array<ArrayBuffer> {
  if (!ascii(b, 0, "GIF87a") && !ascii(b, 0, "GIF89a")) throw new Error("not a GIF");
  if (b.length < 13) throw new Error("GIF ends early");
  const table = (packed: number) => packed & 0x80 ? 3 * (1 << ((packed & 7) + 1)) : 0;
  /** The end of a run of sub-blocks starting at `at`: each a length byte and that many bytes, closed by a zero. */
  const subBlocks = (at: number) => {
    while (true) {
      if (at >= b.length) throw new Error("GIF ends early");
      const len = b[at];
      at += 1 + len;
      if (len === 0) return at;
    }
  };
  let i = 13 + table(b[10]);
  const kept: Uint8Array[] = [b.subarray(0, i)];
  while (true) {
    if (i >= b.length) { // no trailer: keep what's there and close it
      kept.push(new Uint8Array([0x3b]));
      break;
    }
    const start = i;
    if (b[i] === 0x3b) { // trailer: anything after it is dropped
      kept.push(b.subarray(i, i + 1));
      break;
    } else if (b[i] === 0x2c) { // an image: descriptor, colour table, code size, data
      if (i + 10 > b.length) throw new Error("GIF ends early");
      i = subBlocks(i + 10 + table(b[i + 9]) + 1);
      kept.push(b.subarray(start, i));
    } else if (b[i] === 0x21) {
      const label = b[i + 1];
      i = subBlocks(i + 2);
      const xmp = label === 0xff && ascii(b, start + 3, "XMP DataXMP");
      if (label !== 0xfe && !xmp) kept.push(b.subarray(start, i));
    } else {
      throw new Error("bad GIF block");
    }
  }
  return concat(kept);
}

/**
 * An MP4's metadata sits in `udta` and `meta` boxes inside `moov`, beside the tracks.
 * Each is renamed `free`, which players skip, so no byte moves and nothing that points
 * into the file needs changing.
 */
export function mp4WithoutLocation(b: Uint8Array): Uint8Array<ArrayBuffer> {
  if (!ascii(b, 4, "ftyp")) throw new Error("not an MP4");
  const out = new Uint8Array(b);
  const u32 = (at: number) => ((out[at] << 24) | (out[at + 1] << 16) | (out[at + 2] << 8) | out[at + 3]) >>> 0;
  /** Calls `each` with every box between `from` and `to`: its type, where it starts and where its contents do. */
  const boxes = (from: number, to: number, each: (type: string, at: number, inside: number, end: number) => void) => {
    let at = from;
    while (at + 8 <= to) {
      let size = u32(at), head = 8;
      if (size === 1) { // a 64-bit size follows the type
        if (at + 16 > to || u32(at + 8) !== 0) throw new Error("bad MP4 box");
        size = u32(at + 12);
        head = 16;
      } else if (size === 0) size = to - at; // runs to the end
      if (size < head || at + size > to) throw new Error("bad MP4 box");
      each(String.fromCharCode(out[at + 4], out[at + 5], out[at + 6], out[at + 7]), at, at + head, at + size);
      at += size;
    }
  };
  const free = (at: number) => out.set([0x66, 0x72, 0x65, 0x65], at + 4);
  boxes(0, out.length, (type, _at, inside, end) => {
    if (type !== "moov") return;
    boxes(inside, end, (type, at, inside, end) => {
      if (type === "udta" || type === "meta") free(at);
      if (type === "trak") boxes(inside, end, (type, at) => { if (type === "udta" || type === "meta") free(at); });
    });
  });
  return out;
}

/** A JPEG's width and height in pixels, or null if they can't be read. */
export function jpegSize(b: Uint8Array): { width: number; height: number } | null {
  if (b[0] !== 0xff || b[1] !== 0xd8) return null;
  let i = 2;
  while (i + 9 < b.length) {
    if (b[i] !== 0xff) return null;
    const marker = b[i + 1];
    if (marker === 0xff) { i++; continue; }
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) { i += 2; continue; }
    // A start of frame, of any kind but the tables that share its range.
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      return { height: (b[i + 5] << 8) | b[i + 6], width: (b[i + 7] << 8) | b[i + 8] };
    }
    if (marker === 0xda || marker === 0xd9) return null;
    i += 2 + ((b[i + 2] << 8) | b[i + 3]);
  }
  return null;
}

// --- writing into the blog repo ---------------------------------------------------

export class PostRefused extends Error {}

const exists = (p: string) => stat(p).then(() => true, () => false);

/**
 * Whether an export may take the place of what's there: `old` is the post file's text
 * (null if there's none) and `photosExist` says static/<slug>/ is there. Throws PostRefused.
 */
export async function mayReplace(old: string | null, post: Post, opts: { force?: boolean; photosExist: boolean }) {
  if (old != null) {
    const state = await readStamp(old);
    if (state.kind !== "none" && state.note !== post.note) {
      throw new PostRefused(`${post.path} is another note's post (${state.note.slice(0, 8)})`);
    }
    if (state.kind === "none" && !opts.force) throw new PostRefused(`${post.path} already exists and wasn't made from a note`);
    if (state.kind === "edited" && !opts.force) throw new PostRefused(`${post.path} was edited in the blog repo since it was last exported`);
  } else if (!opts.force && opts.photosExist) {
    throw new PostRefused(`static/${post.slug}/ already exists and isn't this post's`);
  }
}

/**
 * Puts a post's files into a checkout of the blog. Refuses (PostRefused) when the post
 * file there belongs to another note, and, unless `force`, when it wasn't written by an
 * export or was edited since. Photos the post no longer uses are removed.
 */
export async function writePost(
  repo: string,
  post: Post,
  image: (img: PostImage) => Promise<Uint8Array>,
  opts: { force?: boolean } = {},
): Promise<{ written: string[]; removed: string[] }> {
  if (!validSlug(post.slug)) throw new PostRefused(`"${post.slug}" can't be a post's address`);
  if (!(await exists(join(repo, "content", "posts")))) throw new PostRefused(`${repo} isn't the blog: no content/posts`);
  const file = join(repo, post.path);
  const dir = join(repo, "static", post.slug);
  const old = await readFile(file, "utf8").catch(() => null);
  await mayReplace(old, post, { force: opts.force, photosExist: await exists(dir) });

  const written: string[] = [];
  const removed: string[] = [];
  const wanted = new Set(post.images.map((img) => img.path.split("/").at(-1)!));
  if (post.images.length) await mkdir(dir, { recursive: true });
  for (const img of post.images) {
    const data = await image(img);
    const target = join(repo, img.path);
    const had = await readFile(target).catch(() => null);
    if (had && had.length === data.length && had.every((v, i) => v === data[i])) continue;
    await writeFile(target, data);
    written.push(img.path);
  }
  for (const name of await readdir(dir).catch(() => [] as string[])) {
    if (wanted.has(name)) continue;
    await rm(join(dir, name), { recursive: true });
    removed.push(`static/${post.slug}/${name}`);
  }
  if (!post.images.length) await rm(dir, { recursive: true, force: true });
  if (old !== post.markdown) {
    await writeFile(file, post.markdown);
    written.push(post.path);
  }
  return { written, removed };
}
