// Publishing a post as a pull request, against a stand-in for GitHub's API.
//   deno task test
import { assert, assertEquals } from "jsr:@std/assert@1.0.13";
import { createApp } from "./app.ts";
import { type GitHub, readBuild } from "./publish.ts";
import { localStorage } from "./storage.local.ts";

/** Enough of GitHub for publish.ts: one main branch with files, branches, pull requests, comments. */
function fakeGitHub(files: Record<string, string> = {}) {
  const state = {
    files: new Map(Object.entries(files)),
    refs: new Map<string, string>(),
    commits: [] as { sha: string; message: string; parents: string[]; tree: { path: string; sha?: string | null; content?: string }[] }[],
    prs: [] as { number: number; html_url: string; state: string; merged_at: string | null; title: string; head: { ref: string; sha: string } }[],
    comments: [] as { user: { login: string }; body: string }[],
    blobs: 0,
    calls: [] as string[],
  };
  const reply = (body: unknown, status = 200) => new Response(typeof body === "string" ? body : JSON.stringify(body), { status });
  let trees: { path: string }[][] = [];
  const fetcher = async (input: string | URL | Request, init?: RequestInit) => {
    const url = new URL(String(input));
    const path = url.pathname.replace("/repos/owner/blog", "");
    const method = init?.method ?? "GET";
    const body = init?.body ? JSON.parse(String(init.body)) : null;
    state.calls.push(`${method} ${path}`);
    assertEquals(new Headers(init?.headers).get("authorization"), "Bearer secret");
    if (method === "GET" && path === "") return reply({ default_branch: "master" });
    if (method === "GET" && path === "/git/ref/heads/master") return reply({ object: { sha: "tip" } });
    if (method === "GET" && path === "/git/commits/tip") return reply({ tree: { sha: "tree0" } });
    if (method === "GET" && path.startsWith("/contents/")) {
      const p = path.slice("/contents/".length);
      if (state.files.has(p)) return reply(state.files.get(p)!);
      const inside = [...state.files.keys()].filter((f) => f.startsWith(p + "/"));
      return inside.length ? reply(inside.map((f) => ({ name: f.split("/").at(-1), path: f, sha: "old" }))) : reply({ message: "Not Found" }, 404);
    }
    if (method === "POST" && path === "/git/blobs") return reply({ sha: `blob${++state.blobs}` }, 201);
    if (method === "POST" && path === "/git/trees") return reply({ sha: `tree${trees.push(body.tree)}` }, 201);
    if (method === "POST" && path === "/git/commits") {
      const sha = `commit${state.commits.length + 1}`;
      state.commits.push({ sha, message: body.message, parents: body.parents, tree: trees[Number(body.tree.slice(4)) - 1] });
      return reply({ sha }, 201);
    }
    if (method === "PATCH" && path.startsWith("/git/refs/heads/")) {
      const ref = path.slice("/git/refs/heads/".length);
      if (!state.refs.has(ref)) return reply({ message: "Reference does not exist" }, 422);
      assert(body.force);
      state.refs.set(ref, body.sha);
      for (const pr of state.prs) if (pr.head.ref === ref) pr.head.sha = body.sha;
      return reply({});
    }
    if (method === "POST" && path === "/git/refs") {
      state.refs.set(body.ref.replace("refs/heads/", ""), body.sha);
      return reply({}, 201);
    }
    if (method === "GET" && path === "/pulls") {
      const head = url.searchParams.get("head")!.replace("owner:", "");
      const want = url.searchParams.get("state");
      return reply(state.prs.filter((p) => p.head.ref === head && (want === "all" || p.state === want)).reverse());
    }
    if (method === "POST" && path === "/pulls") {
      const number = 60 + state.prs.length;
      const pr = { number, html_url: `https://github.com/owner/blog/pull/${number}`, state: "open", merged_at: null, title: body.title, head: { ref: body.head, sha: state.refs.get(body.head)! } };
      state.prs.push(pr);
      return reply(pr, 201);
    }
    if (method === "GET" && /^\/issues\/\d+\/comments$/.test(path)) return reply(state.comments);
    return await Promise.resolve(reply({ message: `unexpected ${method} ${path}` }, 500));
  };
  const github: GitHub = { repo: "owner/blog", token: () => Promise.resolve("secret"), fetch: fetcher as typeof fetch };
  return { state, github };
}

const NOTE = "11111111-2222-4333-8444-555555555555", A1 = "aaaaaaaa-0000-4000-8000-000000000001";
const at = "2026-12-01T10:00:00.000Z";

async function hub(github?: GitHub) {
  const app = createApp({ storage: await localStorage(await Deno.makeTempDir()), token: "t", readToken: "r", github });
  const call = async (method: string, path: string, body?: unknown, token = "t") => {
    const res = await app.fetch(new Request(`http://hub${path}`, {
      method,
      headers: { authorization: `Bearer ${token}` },
      body: body instanceof Uint8Array ? body as Uint8Array<ArrayBuffer> : body === undefined ? undefined : JSON.stringify(body),
    }));
    return { status: res.status, json: await res.json() };
  };
  return call;
}

Deno.test("publish: a note becomes one commit on rlog/<slug> and a pull request; again updates it", async () => {
  const { state, github } = fakeGitHub();
  const call = await hub(github);
  const first = await call("POST", "/api/notes", {
    id: NOTE, kind: "note", created_at: at, updated_at: at, title: "A Walk", base_rev: null,
    text: `Out.\n![Photo](attachment:${A1})`, attachments: [{ id: A1, kind: "photo", mime: "image/png", bytes: 1 }],
  });

  // The photo's file hasn't arrived: nothing is published.
  const early = await call("POST", `/api/notes/${NOTE}/publish`);
  assertEquals(early.status, 422);
  assertEquals(state.calls, []);
  assertEquals((await call("POST", `/api/notes/${NOTE}/publish`, undefined, "r")).status, 403);

  await call("PUT", `/api/captures/${NOTE}/attachments/${A1}`, new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
  const out = await call("POST", `/api/notes/${NOTE}/publish`);
  assertEquals(out.json, { slug: "a-walk", changed: true, branch: "rlog/a-walk", pr: { number: 60, url: "https://github.com/owner/blog/pull/60" } });
  assertEquals(state.refs.get("rlog/a-walk"), "commit1");
  assertEquals([state.commits[0].message, state.commits[0].parents], ["Add A Walk", ["tip"]]);
  assertEquals(state.commits[0].tree.map((e) => e.path), ["static/a-walk/aaaaaaaa.png", "content/posts/a-walk.md"]);
  const markdown = state.commits[0].tree[1].content!;
  assert(markdown.includes('{{<figure src="/a-walk/aaaaaaaa.png">}}'));
  assertEquals(state.prs[0].title, "A Walk");

  // Edited and published again: the same branch and pull request, a new single commit on main.
  await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: "2026-12-02T10:00:00.000Z", title: "A Walk", text: "Out and back.", base_rev: first.json.rev });
  const again = await call("POST", `/api/notes/${NOTE}/publish`);
  assertEquals([again.json.changed, again.json.pr.number, state.prs.length], [true, 60, 1]);
  assertEquals([state.refs.get("rlog/a-walk"), state.commits[1].parents], ["commit2", ["tip"]]);
  // The date is the day of the first publish, whenever it's exported after.
  const date = markdown.match(/^date: (.*)$/m)![1];
  assert(state.commits[1].tree.at(-1)!.content!.includes(`date: ${date}\n`));

  // Status: the pull request, and the build once Cloudflare's comment is about this commit.
  assertEquals((await call("GET", `/api/notes/${NOTE}/post`, undefined, "r")).json, { slug: "a-walk", pr: { number: 60, url: "https://github.com/owner/blog/pull/60", state: "open" }, build: "none", preview: null });
  state.comments.push({ user: { login: "cloudflare-workers-and-pages[bot]" }, body: "<code>commit2</code> ✅ Deploy successful! <a href='https://abc123.blog.pages.dev'>x</a> <a href='https://post-a-walk.blog.pages.dev'>y</a>" });
  const status = (await call("GET", `/api/notes/${NOTE}/post`)).json;
  assertEquals([status.build, status.preview], ["ready", "https://post-a-walk.blog.pages.dev"]);
});

Deno.test("publish: once merged, an unchanged note has nothing to publish and a changed one updates the post", async () => {
  const { state, github } = fakeGitHub();
  const call = await hub(github);
  const first = await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: at, title: "A Walk", text: "Out.", base_rev: null });
  await call("POST", `/api/notes/${NOTE}/publish`);
  // Merge it: main now has the file, with a photo left over from an earlier version.
  state.files.set("content/posts/a-walk.md", state.commits[0].tree[0].content!);
  state.files.set("static/a-walk/gone.jpg", "x");
  state.prs[0].state = "closed";
  state.prs[0].merged_at = at;
  state.files.delete("static/a-walk/gone.jpg");

  assertEquals((await call("POST", `/api/notes/${NOTE}/publish`)).json, { slug: "a-walk", changed: false, branch: "rlog/a-walk", pr: null });
  assertEquals(state.commits.length, 1);

  state.files.set("static/a-walk/gone.jpg", "x");
  await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: "2026-12-02T10:00:00.000Z", title: "A Walk", text: "Out, revised.", base_rev: first.json.rev });
  const out = await call("POST", `/api/notes/${NOTE}/publish`);
  assertEquals([out.json.changed, out.json.pr.number], [true, 61]);
  assertEquals(state.commits[1].message, "Update A Walk");
  assertEquals(state.commits[1].tree.map((e) => [e.path, e.sha === null]), [["static/a-walk/gone.jpg", true], ["content/posts/a-walk.md", false]]);
});

Deno.test("publish: a post edited or written by hand on GitHub is refused unless forced", async () => {
  const { state, github } = fakeGitHub({ "content/posts/a-walk.md": "---\ntitle: by hand\n---\n" });
  const call = await hub(github);
  await call("POST", "/api/notes", { id: NOTE, kind: "note", created_at: at, updated_at: at, title: "A Walk", text: "Out.", base_rev: null });
  const refused = await call("POST", `/api/notes/${NOTE}/publish`);
  assertEquals([refused.status, state.commits.length], [409, 0]);
  assert(refused.json.error.includes("wasn't made from a note"));
  assertEquals((await call("POST", `/api/notes/${NOTE}/publish?force=1`)).json.changed, true);

  const none = await hub();
  assertEquals((await none("POST", `/api/notes/${NOTE}/publish`)).status, 501);
});

Deno.test("publish: Cloudflare's comment is read for the build's state", () => {
  const head = "e37b6f0aaaaaaaa";
  assertEquals(readBuild("", head), { build: "none", preview: null });
  assertEquals(readBuild("<code>e37b6f0</code> Build in progress... [View logs](https://dash.cloudflare.com/x)", head), { build: "building", preview: null });
  assertEquals(readBuild("<code>0000000</code> Deploy successful! https://a.b.pages.dev", head), { build: "building", preview: null });
  assertEquals(readBuild("<code>e37b6f0</code> Deploy failed", head), { build: "failed", preview: null });
  assertEquals(readBuild("<code>e37b6f0</code> Deploy successful! <a href='https://1a2b.b.pages.dev'>", head), { build: "ready", preview: "https://1a2b.b.pages.dev" });
});
