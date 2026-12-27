// Notes as blog posts: the Markdown that comes out, photo cleaning, and the checks
// before a file in the blog repo is replaced.
//   deno task test
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1.0.13";
import { join } from "node:path";
import { createApp } from "./app.ts";
import { gifWithoutLocation, jpegSize, jpegWithoutLocation, mp4WithoutLocation, pngWithoutLocation, parseFront, type Post, PostRefused, readStamp, renderPost, slugify, writePost } from "./blog.ts";
import { localStorage } from "./storage.local.ts";

const NOTE = "11111111-2222-4333-8444-555555555555";
const A1 = "aaaaaaaa-0000-4000-8000-000000000001", A2 = "bbbbbbbb-0000-4000-8000-000000000002";
const photo = (id: string, over = {}) => ({ id, kind: "photo", mime: "image/jpeg", present: true, preview: false, ...over });
const render = (text: string, title: string | null = "Outdoor Computing 101", atts = [photo(A1), photo(A2)]) =>
  renderPost({ id: NOTE, title, text }, atts, { slug: "outdoor-computing-101", today: "2026-12-18" });
const body = (p: Post) => p.markdown.slice(p.markdown.indexOf("\n---\n", 3) + 5);

Deno.test("post: front matter comes from the note, with its own lines kept", async () => {
  const p = await render(`---\nsubtitle: why and how\ntags:\n  - outdoors\ntitle: "Said \\"here\\""\nslug: ignored-here\n---\n\nHello.\n`);
  const head = p.markdown.slice(0, p.markdown.indexOf("\n---\n", 3));
  assertEquals(head.split("\n").slice(0, 6), ["---", 'title: "Said \\"here\\""', "date: 2026-12-18", "subtitle: why and how", "tags:", "  - outdoors"]);
  assert(/^rlog: 11111111-\S+ [0-9a-f]{16}$/.test(head.split("\n")[6]));
  assert(!p.markdown.includes("slug"));
  assertEquals(body(p), "Hello.\n");
  assertEquals(p.path, "content/posts/outdoor-computing-101.md");
  assertEquals(p.problems, []);
});

Deno.test("post: a note with no front matter gets its title and today's date; a date in it wins", async () => {
  assert((await render("Hello.")).markdown.startsWith('---\ntitle: "Outdoor Computing 101"\ndate: 2026-12-18\nrlog: '));
  assert((await render("---\ndate: 2026-11-13\n---\nHello.")).markdown.includes("\ndate: 2026-11-13\n"));
  // Untitled: the first line is the title, and a heading that repeats it is dropped.
  const p = await render("# A walk\n\nWe went out.", null);
  assert(p.markdown.includes('title: "A walk"'));
  assertEquals(body(p), "We went out.\n");
});

Deno.test("post: photos become figures on their own lines", async () => {
  const p = await render(
    `Before ![Flagstaff "Summit"](attachment:${A1}) after.\n![Photo](attachment:${A2.toUpperCase()} "no location")\n\n\n\nEnd.`,
  );
  assertEquals(body(p), [
    "Before",
    "",
    '{{<figure src="/outdoor-computing-101/aaaaaaaa.jpg" caption="Flagstaff \\"Summit\\"" alt="Flagstaff \\"Summit\\"">}}',
    "",
    "after.",
    "",
    '{{<figure src="/outdoor-computing-101/bbbbbbbb.jpg">}}',
    "",
    "End.",
    "",
  ].join("\n"));
  assertEquals(p.images, [
    { id: A1, path: "static/outdoor-computing-101/aaaaaaaa.jpg", location: true },
    { id: A2, path: "static/outdoor-computing-101/bbbbbbbb.jpg", location: false },
  ]);
});

Deno.test("post: a photo with no usable file is a problem, and HEIC uses its preview", async () => {
  const heic = photo(A1, { mime: "image/heic", preview: true });
  const waiting = photo(A2, { present: false });
  const p = await render(`![x](attachment:${A1})\n![y](attachment:${A2})\n![z](attachment:cccccccc-0000-4000-8000-000000000003)`, "T", [heic, waiting]);
  assertEquals(p.images.map((i) => i.path), ["static/outdoor-computing-101/aaaaaaaa.jpg"]);
  assertEquals(p.problems.length, 2);
  assert(p.markdown.includes("<!-- missing photo bbbbbbbb -->"));
});

Deno.test("post: note links become plain words; code is left alone", async () => {
  const p = await render("See [[Supine Computing]] and [[2026-11-14|that day]], not `[[this]]`.\n\n```\n[[nor this]]   \n\n\n![Photo](attachment:" + A1 + ")\n```\n\n- [ ] task\n> [!NOTE]\n> callout");
  assertEquals(body(p), "See Supine Computing and that day, not `[[this]]`.\n\n```\n[[nor this]]\n\n\n![Photo](attachment:" + A1 + ")\n```\n\n- [ ] task\n> [!NOTE]\n> callout\n");
  assertEquals(p.images, []);
});

Deno.test("post: the same note gives the same file, and the stamp notices an edit", async () => {
  const a = await render("Hello."), b = await render("Hello.");
  assertEquals(a.markdown, b.markdown);
  assertEquals(await readStamp(a.markdown), { kind: "intact", note: NOTE });
  assertEquals(await readStamp(a.markdown.replace("Hello.", "Hello!")), { kind: "edited", note: NOTE });
  assertEquals(await readStamp("---\ntitle: x\n---\nby hand\n"), { kind: "none" });
});

Deno.test("slugify and parseFront edges", () => {
  assertEquals(slugify("  Café: it’s 32 hours — on the Zephyr!  "), "cafe-its-32-hours-on-the-zephyr");
  assertEquals(slugify("…"), "");
  assertEquals(parseFront("---\nnot closed\ntext").body, "---\nnot closed\ntext");
  assertEquals(parseFront("---\ntitle: 'It''s'\n---\nx").title, "It's");
});

// --- photos -------------------------------------------------------------------

const seg = (marker: number, payload: number[]) => [0xff, marker, (payload.length + 2) >> 8, (payload.length + 2) & 0xff, ...payload];
const chars = (s: string) => [...s].map((ch) => ch.charCodeAt(0));
const has = (b: Uint8Array, s: string) => new TextDecoder("latin1").decode(b).includes(s);

/** A JPEG whose EXIF has Make, Orientation and a GPS directory (one inline value, one stored apart). */
function jpeg(orientation: number, little = false): Uint8Array {
  const n16 = (v: number) => little ? [v & 0xff, v >> 8] : [v >> 8, v & 0xff];
  const n32 = (v: number) => little ? [...n16(v & 0xffff), ...n16(v >>> 16)] : [...n16(v >>> 16), ...n16(v & 0xffff)];
  const entry = (tag: number, type: number, count: number, value: number[]) => [...n16(tag), ...n16(type), ...n32(count), ...value];
  // Layout: header 8 | IFD0 at 8 (3 entries: 2+36+4 = 42) | "Apple\0" at 50 | GPS IFD at 56 (2 entries: 30) | rationals at 86
  const tiff = [
    ...(little ? [0x49, 0x49] : [0x4d, 0x4d]), ...n16(42), ...n32(8),
    ...n16(3),
    ...entry(0x010f, 2, 6, n32(50)),
    ...entry(0x0112, 3, 1, [...n16(orientation), 0, 0]),
    ...entry(0x8825, 4, 1, n32(56)),
    ...n32(0),
    ...chars("Apple\0"),
    ...n16(2),
    ...entry(0x0001, 2, 2, chars("N\0\0\0")),
    ...entry(0x0002, 5, 3, n32(86)),
    ...n32(0),
    ...chars("LATITUDE-SECRET-24-bytes"),
  ];
  return new Uint8Array([
    0xff, 0xd8,
    ...seg(0xe0, chars("JFIF\0")),
    ...seg(0xe1, [...chars("Exif\0\0"), ...tiff]),
    ...seg(0xe1, chars("http://ns.adobe.com/xap/1.0/\0XMP-SECRET")),
    ...seg(0xe2, chars("ICC_PROFILE\0profile")),
    ...seg(0xe2, chars("MPF\0pointers")),
    ...seg(0xfe, chars("a comment")),
    ...seg(0xdb, [1, 2, 3]),
    ...seg(0xda, [1, 2]), 0x11, 0xff, 0x00, 0x22, 0xff, 0xd0, 0x33, // scan data with a stuffed FF and a restart
    0xff, 0xd9,
    ...chars("GAINMAP-SECRET"),
  ]);
}

Deno.test("photos: no location takes out GPS, XMP and trailing images, and keeps the rest", () => {
  for (const little of [false, true]) {
    const out = jpegWithoutLocation(jpeg(6, little));
    assert(!has(out, "SECRET") && !has(out, "MPF"));
    assert(has(out, "ICC_PROFILE") && has(out, "JFIF") && has(out, "Apple") && has(out, "a comment"));
    assertEquals([...out.slice(-9)], [0x11, 0xff, 0x00, 0x22, 0xff, 0xd0, 0x33, 0xff, 0xd9]);
    // EXIF now has two entries, Make and Orientation, then the end-of-directory pointer.
    const t = out.subarray(out.findIndex((_, i) => has(out.subarray(i, i + 6), "Exif\0\0")) + 6);
    const u16 = (at: number) => little ? t[at] | (t[at + 1] << 8) : (t[at] << 8) | t[at + 1];
    assertEquals([u16(8), u16(10), u16(22), u16(30)], [2, 0x010f, 0x0112, 6]);
    assertEquals([...t.subarray(34, 38)], [0, 0, 0, 0]);
    assertEquals(jpegWithoutLocation(out), out);
  }
});

Deno.test("photos: a PNG marked no location loses its text and EXIF chunks", () => {
  const chunk = (type: string, data: string) => [0, 0, 0, data.length, ...chars(type), ...chars(data), 9, 9, 9, 9];
  const png = new Uint8Array([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    ...chunk("IHDR", "hdr"), ...chunk("eXIf", "SECRET1"), ...chunk("iCCP", "profile"), ...chunk("tEXt", "SECRET2"),
    ...chunk("IDAT", "pixels"), ...chunk("IEND", ""), ...chars("SECRET3"),
  ]);
  const out = pngWithoutLocation(png);
  assert(!has(out, "SECRET"));
  assert(has(out, "IHDR") && has(out, "iCCP") && has(out, "pixels") && has(out, "IEND"));
});

// --- writing into the blog repo ---------------------------------------------------

async function blogRepo() {
  const repo = await Deno.makeTempDir();
  await Deno.mkdir(join(repo, "content", "posts"), { recursive: true });
  return repo;
}
const bytes = (s: string) => () => Promise.resolve(new TextEncoder().encode(s));

Deno.test("post: a GIF goes as it is, and one too large for the blog's host is a problem", async () => {
  const gif = photo(A1, { mime: "image/gif", bytes: 3_000_000 });
  const p = await render(`![It moves](attachment:${A1})`, "T", [gif]);
  assertEquals(body(p), '{{<figure src="/outdoor-computing-101/aaaaaaaa.gif" caption="It moves" alt="It moves">}}\n');
  assertEquals(p.images.map((i) => i.path), ["static/outdoor-computing-101/aaaaaaaa.gif"]);
  assertEquals(p.problems, []);
  const big = await render(`![x](attachment:${A1})`, "T", [photo(A1, { mime: "image/gif", bytes: 31 * 1024 * 1024 })]);
  assertEquals(big.problems, ["photo aaaaaaaa is 31 MB, and the blog's host takes files up to 25 MB"]);
});

Deno.test("post: a width after the caption sizes the picture or video", async () => {
  const tall = photo(A2, { mime: "video/mp4", preview: true, width: 1170, height: 2532 });
  const p = await render(`![Photo|400](attachment:${A1})\n![Home screen | 300](attachment:${A1})\n![Recording|400|left](attachment:${A2})\n![a|b](attachment:${A1})`, "T", [photo(A1), tall]);
  assertEquals(body(p).split("\n").filter(Boolean), [
    '{{<figure src="/outdoor-computing-101/aaaaaaaa.jpg" style="width:400px" position="center">}}',
    '{{<figure src="/outdoor-computing-101/aaaaaaaa.jpg" style="width:300px" position="center" caption="Home screen" alt="Home screen">}}',
    '{{<video src="/outdoor-computing-101/bbbbbbbb.mp4" poster="/outdoor-computing-101/bbbbbbbb.jpg" width="400" height="866" caption="Recording" alt="Recording">}}',
    '{{<figure src="/outdoor-computing-101/aaaaaaaa.jpg" caption="a|b" alt="a|b">}}',
  ]);
});

Deno.test("post: a video becomes a video shortcode with its poster and size", async () => {
  const mp4 = photo(A1, { mime: "video/mp4", preview: true, width: 1280, height: 720 });
  const webm = photo(A2, { mime: "video/webm" });
  const p = await render(`![The demo](attachment:${A1} "no location")\n![Photo](attachment:${A2})`, "T", [mp4, webm]);
  assertEquals(body(p), [
    '{{<video src="/outdoor-computing-101/aaaaaaaa.mp4" poster="/outdoor-computing-101/aaaaaaaa.jpg" width="1280" height="720" caption="The demo" alt="The demo">}}',
    "",
    '{{<video src="/outdoor-computing-101/bbbbbbbb.webm">}}',
    "",
  ].join("\n"));
  assertEquals(p.images, [
    { id: A1, path: "static/outdoor-computing-101/aaaaaaaa.mp4", location: false },
    { id: A1, path: "static/outdoor-computing-101/aaaaaaaa.jpg", location: false, poster: true },
    { id: A2, path: "static/outdoor-computing-101/bbbbbbbb.webm", location: true },
  ]);
  assertEquals(p.problems, []);
  // The poster alone isn't the video.
  const waiting = await render(`![x](attachment:${A1})`, "T", [{ ...mp4, present: false }]);
  assertEquals([waiting.images, waiting.problems.length], [[], 1]);
});

Deno.test("videos: an MP4 marked no location has its metadata boxes freed, in place", () => {
  const box = (type: string, ...inside: Uint8Array[]) => {
    const size = 8 + inside.reduce((n, p) => n + p.length, 0);
    const out = new Uint8Array(size);
    out.set([size >>> 24, (size >>> 16) & 255, (size >>> 8) & 255, size & 255]);
    out.set([...type].map((ch) => ch.charCodeAt(0)), 4);
    let at = 8;
    for (const p of inside) { out.set(p, at); at += p.length; }
    return out;
  };
  const text = (s: string) => new TextEncoder().encode(s);
  const file = (...parts: Uint8Array[]) => box("", ...parts).slice(8);
  const mp4 = file(
    box("ftyp", text("isom")),
    box("moov", box("mvhd", text("time")), box("trak", box("tkhd", text("t")), box("udta", text("name"))), box("udta", box("\xa9xyz", text("+40.0150-105.2705/"))), box("meta", text("keys"))),
    box("mdat", text("udta meta frames")),
  );
  const clean = mp4WithoutLocation(mp4);
  assertEquals(clean.length, mp4.length);
  const types = (b: Uint8Array) => new TextDecoder("latin1").decode(b).match(/ftyp|moov|mvhd|trak|tkhd|udta|meta|free|mdat/g);
  assertEquals(types(mp4), ["ftyp", "moov", "mvhd", "trak", "tkhd", "udta", "udta", "meta", "mdat", "udta", "meta"]);
  assertEquals(types(clean), ["ftyp", "moov", "mvhd", "trak", "tkhd", "free", "free", "free", "mdat", "udta", "meta"]);
  let threw = false;
  try { mp4WithoutLocation(text("not an mp4 at all")); } catch { threw = true; }
  assert(threw);
});

Deno.test("videos: a poster's size is read from its JPEG", () => {
  const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0, 4, 1, 2, 0xff, 0xc0, 0, 11, 8, 2, 0xd0, 5, 0, 1, 1, 0x11, 0, 0xff, 0xd9]);
  assertEquals(jpegSize(jpeg), { width: 1280, height: 720 });
  assertEquals(jpegSize(new Uint8Array([1, 2, 3])), null);
});

Deno.test("photos: a GIF marked no location loses its comments and XMP, and keeps its frames and looping", () => {
  const bytes = (...parts: (number[] | string)[]) =>
    new Uint8Array(parts.flatMap((p) => typeof p === "string" ? [...p].map((ch) => ch.charCodeAt(0)) : p));
  const head = bytes("GIF89a", [2, 0, 2, 0, 0x80, 0, 0], [0, 0, 0, 255, 255, 255]); // 2x2, a 2-colour table
  const loop = bytes([0x21, 0xff, 11], "NETSCAPE2.0", [3, 1, 0, 0, 0]);
  const comment = bytes([0x21, 0xfe, 9], "at home !", [0]);
  const xmp = bytes([0x21, 0xff, 11], "XMP DataXMP", [5], "<gps>", [0]);
  const frame = (delay: number) =>
    bytes([0x21, 0xf9, 4, 0, delay, 0, 0, 0], [0x2c, 0, 0, 0, 0, 2, 0, 2, 0, 0], [2, 2, 0x4c, 0x01, 0]);
  const end = bytes([0x3b]);
  const gif = bytes([...head], [...loop], [...comment], [...frame(10)], [...xmp], [...frame(20)], [...end], "after the end");
  assertEquals(gifWithoutLocation(gif), bytes([...head], [...loop], [...frame(10)], [...frame(20)], [...end]));
  // One cut short still closes.
  assertEquals(gifWithoutLocation(bytes([...head], [...frame(10)])), bytes([...head], [...frame(10)], [...end]));
  let threw = false;
  try { gifWithoutLocation(bytes("not a gif at all")); } catch { threw = true; }
  assert(threw);
});

Deno.test("write: files land, unchanged ones are left, dropped photos are removed", async () => {
  const repo = await blogRepo();
  const first = await render(`![a](attachment:${A1})\n![b](attachment:${A2})`);
  assertEquals((await writePost(repo, first, bytes("img"))).written.length, 3);
  assertEquals(await Deno.readTextFile(join(repo, first.path)), first.markdown);
  assertEquals(await writePost(repo, first, bytes("img")), { written: [], removed: [] });
  const second = await render(`![a](attachment:${A1})`);
  assertEquals(await writePost(repo, second, bytes("img")), {
    written: ["content/posts/outdoor-computing-101.md"],
    removed: ["static/outdoor-computing-101/bbbbbbbb.jpg"],
  });
});

Deno.test("write: a hand-edited or hand-written post is only replaced when forced", async () => {
  const repo = await blogRepo();
  const post = await render("Hello.");
  const file = join(repo, post.path);
  await writePost(repo, post, bytes(""));
  await Deno.writeTextFile(file, post.markdown.replace("Hello.", "Hello, edited."));
  await assertRejects(() => writePost(repo, post, bytes("")), PostRefused, "edited in the blog repo");
  await writePost(repo, post, bytes(""), { force: true });
  assertEquals(await Deno.readTextFile(file), post.markdown);

  await Deno.writeTextFile(file, "---\ntitle: by hand\n---\n");
  await assertRejects(() => writePost(repo, post, bytes("")), PostRefused, "wasn't made from a note");

  // Another note's post is never replaced, forced or not.
  const other = await renderPost({ id: A1, title: "x", text: "Other." }, [], { slug: post.slug, today: "2026-12-18" });
  await Deno.writeTextFile(file, other.markdown);
  await assertRejects(() => writePost(repo, post, bytes(""), { force: true }), PostRefused, "another note's post");
  const elsewhere = await Deno.makeTempDir();
  await assertRejects(() => writePost(elsewhere, post, bytes("")), PostRefused, "isn't the blog");
});

// --- through the hub ------------------------------------------------------------

Deno.test("hub: a note exports with a settled address and a cleaned photo", async () => {
  const T = "t";
  const app = createApp({ storage: await localStorage(await Deno.makeTempDir()), token: T, readToken: "r" });
  const call = async (method: string, path: string, body?: unknown, token = T) => {
    const init: RequestInit = { method, headers: { authorization: `Bearer ${token}` } };
    if (body instanceof Uint8Array) init.body = body as Uint8Array<ArrayBuffer>;
    else if (body !== undefined) init.body = JSON.stringify(body);
    return await app.fetch(new Request(`http://hub${path}`, init));
  };
  const at = "2026-12-01T10:00:00.000Z";
  const note = (id: string, title: string, text: string, attachments: unknown[] = []) =>
    call("POST", "/api/notes", { id, kind: "note", created_at: at, updated_at: at, title, text, attachments, base_rev: null });

  await note(NOTE, "A Walk", `Out.\n![Photo](attachment:${A1})`, [{ id: A1, kind: "photo", mime: "image/jpeg", bytes: 1 }]);
  await call("PUT", `/api/captures/${NOTE}/attachments/${A1}`, jpeg(6));

  const found = await (await call("GET", "/api/notes/find?q=a%20walk", undefined, "r")).json();
  assertEquals(found.notes.map((n: { id: string }) => n.id), [NOTE]);
  assertEquals((await (await call("GET", "/api/notes/find?q=1111")).json()).notes.length, 1);

  assertEquals((await call("POST", `/api/notes/${NOTE}/post`, undefined, "r")).status, 403);
  const post = await (await call("POST", `/api/notes/${NOTE}/post`)).json();
  assertEquals(post.slug, "a-walk");
  assertEquals(post.problems, []);
  assert(post.markdown.includes('{{<figure src="/a-walk/aaaaaaaa.jpg">}}'));

  const image = async (query = "") => new Uint8Array(await (await call("GET", `/api/notes/${NOTE}/post/images/${A1}${query}`)).arrayBuffer());
  assertEquals(await image(), jpeg(6));
  assert(!has(await image("?location=0"), "SECRET"));

  // Renaming the note keeps the address; `slug:` moves it; another note can't take it.
  const rev = (await (await call("GET", "/api/changes?notes=1&since=0")).json()).changes[0].rev;
  await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: "2026-12-02T10:00:00.000Z", title: "A Long Walk", text: "Out.", base_rev: rev });
  const again = await (await call("POST", `/api/notes/${NOTE}/post`)).json();
  assertEquals(again.slug, "a-walk");
  assert(again.markdown.includes('title: "A Long Walk"'));

  await note(A2, "A walk", "Second.");
  assertEquals((await call("POST", `/api/notes/${A2}/post`)).status, 409);
  const rev2 = (await (await call("GET", "/api/changes?notes=1&since=0")).json()).changes.find((ch: { id: string }) => ch.id === A2).rev;
  await call("POST", "/api/notes", { id: A2, kind: "note", created_at: at, updated_at: "2026-12-02T10:00:00.000Z", title: "A walk", text: "---\nslug: second-walk\n---\nSecond.", base_rev: rev2 });
  assertEquals((await (await call("POST", `/api/notes/${A2}/post`)).json()).slug, "second-walk");
  assertEquals((await call("POST", `/api/notes/${A1}/post`)).status, 404);
});

Deno.test("hub: a previewed note is written to the blog checkout and follows the note", async () => {
  const repo = await blogRepo();
  const app = createApp({ storage: await localStorage(await Deno.makeTempDir()), token: "t", blog: { repo, previewURL: "http://127.0.0.1:1/" } });
  const call = (method: string, path: string, body?: unknown) =>
    app.fetch(new Request(`http://hub${path}`, {
      method,
      headers: { authorization: "Bearer t" },
      body: body instanceof Uint8Array ? body as Uint8Array<ArrayBuffer> : body === undefined ? undefined : JSON.stringify(body),
    }));
  const at = "2026-12-01T10:00:00.000Z";
  const file = join(repo, "content", "posts", "a-walk.md");
  const settled = async (want: (text: string) => boolean) => {
    for (let i = 0; i < 100; i++) {
      const text = await Deno.readTextFile(file).catch(() => "");
      if (want(text)) return text;
      await new Promise((r) => setTimeout(r, 10));
    }
    throw new Error("the preview never caught up");
  };

  const first = await (await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: at, title: "A Walk", text: "Out.", base_rev: null })).json();
  // Not previewed yet, so nothing is written.
  await new Promise((r) => setTimeout(r, 30));
  assertEquals(await Deno.readTextFile(file).catch(() => null), null);

  const preview = await (await call("POST", `/api/notes/${NOTE}/preview`)).json();
  assertEquals([preview.url, preview.written, preview.running], ["http://127.0.0.1:1/posts/a-walk/", ["content/posts/a-walk.md"], false]);

  // An edit, with a photo whose file arrives after it.
  await call("POST", "/api/notes", {
    id: NOTE, kind: "note", created_at: at, updated_at: "2026-12-02T10:00:00.000Z", title: "A Walk", base_rev: first.rev,
    text: `Out and back.\n![Photo](attachment:${A1})`, attachments: [{ id: A1, kind: "photo", mime: "image/jpeg", bytes: 1 }],
  });
  await settled((t) => t.includes("Out and back.") && t.includes("missing photo"));
  await call("PUT", `/api/captures/${NOTE}/attachments/${A1}`, jpeg(1));
  await settled((t) => t.includes("figure src"));
  assertEquals(await Deno.readFile(join(repo, "static", "a-walk", "aaaaaaaa.jpg")), jpeg(1));

  // A hand edit in the checkout stops the following until forced.
  await Deno.writeTextFile(file, (await Deno.readTextFile(file)).replace("Out and back.", "Edited here."));
  assertEquals((await call("POST", `/api/notes/${NOTE}/preview`)).status, 409);
  assertEquals((await call("POST", `/api/notes/${NOTE}/preview?force=1`)).status, 200);

  const none = createApp({ storage: await localStorage(await Deno.makeTempDir()), token: "t" });
  assertEquals((await none.fetch(new Request(`http://hub/api/notes/${NOTE}/preview`, { method: "POST", headers: { authorization: "Bearer t" } }))).status, 501);
});
