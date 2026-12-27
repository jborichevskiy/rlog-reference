// Export a note to a checkout of the blog as a Hugo post.
//   deno task post "<note title or id>" [--repo <path>] [--force] [--dry]
// Reads the hub from CAPTURE_URL and CAPTURE_TOKEN (server/.env) and writes to BLOG_REPO,
// or ~/Code/blog. --force replaces a post file that was edited by hand.
import { join } from "node:path";
import { type Post, PostRefused, writePost } from "./blog.ts";

const args = Deno.args.filter((a) => !a.startsWith("--"));
const flag = (name: string) => Deno.args.includes(`--${name}`);
const repoAt = Deno.args.indexOf("--repo");
const repo = repoAt >= 0
  ? Deno.args[repoAt + 1]
  : Deno.env.get("BLOG_REPO") ?? join(Deno.env.get("HOME") ?? ".", "Code", "blog");
const want = args.filter((a) => a !== repo).join(" ").trim();
const base = (Deno.env.get("CAPTURE_URL") ?? "http://localhost:8787").replace(/\/+$/, "");
const token = Deno.env.get("CAPTURE_TOKEN") ?? "";

function fail(message: string): never {
  console.error(message);
  Deno.exit(1);
}

async function hub(path: string, method = "GET"): Promise<Response> {
  const res = await fetch(base + path, { method, headers: { authorization: `Bearer ${token}` } }).catch((e) =>
    fail(`can't reach the hub at ${base}: ${e.message}`)
  );
  if (res.status === 404 && path.endsWith("/find?q=" + encodeURIComponent(want))) fail(`the hub at ${base} doesn't export posts yet; deploy it first`);
  if (!res.ok) fail(`${method} ${path}: ${res.status} ${await res.text()}`);
  return res;
}

if (!want) fail('usage: deno task post "<note title or id>" [--repo <path>] [--force] [--dry]');

const { notes } = await (await hub(`/api/notes/find?q=${encodeURIComponent(want)}`)).json() as {
  notes: { id: string; title: string; updated_at: string }[];
};
if (!notes.length) fail(`no note titled or starting with "${want}"`);
if (notes.length > 1) {
  fail(`${notes.length} notes match; use an id:\n` + notes.map((n) => `  ${n.id.slice(0, 8)}  ${n.title}`).join("\n"));
}

const post = await (await hub(`/api/notes/${notes[0].id}/post`, "POST")).json() as Post;
for (const p of post.problems) console.error(`! ${p}`);

if (flag("dry")) {
  console.log(post.markdown);
  for (const img of post.images) console.log(`# ${img.path}${img.location ? "" : " (no location)"}`);
  Deno.exit(0);
}

try {
  const { written, removed } = await writePost(
    repo,
    post,
    async (img) => {
      const query = [img.location ? "" : "location=0", img.poster ? "poster=1" : ""].filter(Boolean).join("&");
      return new Uint8Array(await (await hub(`/api/notes/${post.note}/post/images/${img.id}${query ? "?" + query : ""}`)).arrayBuffer());
    },
    { force: flag("force") },
  );
  for (const f of written) console.log(`wrote    ${f}`);
  for (const f of removed) console.log(`removed  ${f}`);
  if (!written.length && !removed.length) console.log("nothing changed");
  console.log(`${repo}\n/posts/${post.slug}/`);
} catch (e) {
  if (e instanceof PostRefused) fail(`${e.message}${flag("force") ? "" : "\n(--force replaces it)"}`);
  throw e;
}
