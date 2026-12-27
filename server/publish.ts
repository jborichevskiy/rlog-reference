// Publishing a post: one commit on top of the blog's main branch, on the branch
// rlog/<slug>, and a pull request for it. All through GitHub's API, so the hub needs no
// git and no checkout. Publishing again replaces the branch's commit and keeps the PR.
// Nothing here merges or touches the main branch.
import { mayReplace, type Post, type PostImage } from "./blog.ts";

export interface GitHub {
  /** owner/name */
  repo: string;
  /** Read each time, so a new token needs no restart. */
  token: () => Promise<string>;
  fetch?: typeof fetch;
}

export class GitHubError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

async function api(gh: GitHub, method: string, path: string, body?: unknown, accept = "application/vnd.github+json") {
  const res = await (gh.fetch ?? fetch)(`https://api.github.com/repos/${gh.repo}${path}`, {
    method,
    headers: {
      authorization: `Bearer ${await gh.token()}`,
      accept,
      "x-github-api-version": "2022-11-28",
      "user-agent": "rlog-hub",
      ...(body === undefined ? {} : { "content-type": "application/json" }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(60_000),
  });
  if (!res.ok) {
    const text = await res.text();
    let message = text.slice(0, 200);
    try {
      message = JSON.parse(text).message ?? message;
    } catch { /* not JSON */ }
    throw new GitHubError(res.status, `GitHub ${res.status} on ${method} ${path.split("?")[0]}: ${message}`);
  }
  return res;
}

const json = async (gh: GitHub, method: string, path: string, body?: unknown) => await (await api(gh, method, path, body)).json();
/** null on 404. */
const maybe = <T>(p: Promise<T>): Promise<T | null> =>
  p.catch((e) => {
    if (e instanceof GitHubError && e.status === 404) return null;
    throw e;
  });

function base64(data: Uint8Array): string {
  let s = "";
  for (let i = 0; i < data.length; i += 0x8000) s += String.fromCharCode(...data.subarray(i, i + 0x8000));
  return btoa(s);
}

/** The name git gives a file's contents. */
async function blobSha(data: Uint8Array): Promise<string> {
  const head = new TextEncoder().encode(`blob ${data.length}\0`);
  const all = new Uint8Array(head.length + data.length);
  all.set(head);
  all.set(data, head.length);
  return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-1", all)), (b) => b.toString(16).padStart(2, "0")).join("");
}

export const postBranch = (slug: string) => `rlog/${slug}`;

export interface Published {
  /** False when the main branch already has exactly this post. */
  changed: boolean;
  branch: string;
  pr: { number: number; url: string } | null;
}

/** Throws PostRefused (blog.ts) for a post that was written or edited by hand on the main branch, unless `force`. */
export async function publishPost(
  gh: GitHub,
  post: Post,
  image: (img: PostImage) => Promise<Uint8Array>,
  opts: { title: string; force?: boolean },
): Promise<Published> {
  const branch = postBranch(post.slug);
  const main = String((await json(gh, "GET", "")).default_branch);
  const tip = String((await json(gh, "GET", `/git/ref/heads/${main}`)).object.sha);
  const baseTree = String((await json(gh, "GET", `/git/commits/${tip}`)).tree.sha);

  const old = await maybe(api(gh, "GET", `/contents/${post.path}?ref=${tip}`, undefined, "application/vnd.github.raw+json").then((r) => r.text()));
  const dir = `static/${post.slug}`;
  const there = (await maybe(json(gh, "GET", `/contents/${dir}?ref=${tip}`)) ?? []) as { name: string; path: string; sha: string }[];
  await mayReplace(old, post, { force: opts.force, photosExist: there.length > 0 });

  type Entry = { path: string; mode: "100644"; type: "blob"; sha?: string | null; content?: string };
  const tree: Entry[] = [];
  const wanted = new Set(post.images.map((img) => img.path));
  for (const img of post.images) {
    const data = await image(img);
    if (there.find((f) => f.path === img.path)?.sha === await blobSha(data)) continue;
    const blob = await json(gh, "POST", "/git/blobs", { content: base64(data), encoding: "base64" });
    tree.push({ path: img.path, mode: "100644", type: "blob", sha: String(blob.sha) });
  }
  for (const f of there) if (!wanted.has(f.path)) tree.push({ path: f.path, mode: "100644", type: "blob", sha: null });
  if (old !== post.markdown) tree.push({ path: post.path, mode: "100644", type: "blob", content: post.markdown });

  const open = async () => {
    const owner = gh.repo.split("/")[0];
    const prs = await json(gh, "GET", `/pulls?state=open&head=${owner}:${encodeURIComponent(branch)}&per_page=1`);
    return prs.length ? { number: Number(prs[0].number), url: String(prs[0].html_url) } : null;
  };
  if (!tree.length) return { changed: false, branch, pr: await open() };

  const newTree = await json(gh, "POST", "/git/trees", { base_tree: baseTree, tree });
  const commit = await json(gh, "POST", "/git/commits", {
    message: `${old == null ? "Add" : "Update"} ${opts.title}`,
    tree: newTree.sha,
    parents: [tip],
  });
  // The branch is only ever this one commit on top of main.
  const moved = await maybe(json(gh, "PATCH", `/git/refs/heads/${branch}`, { sha: commit.sha, force: true })).catch((e) => {
    if (e instanceof GitHubError && e.status === 422) return null; // no such branch yet
    throw e;
  });
  if (!moved) await json(gh, "POST", "/git/refs", { ref: `refs/heads/${branch}`, sha: commit.sha });

  let pr = await open();
  if (!pr) {
    const made = await json(gh, "POST", "/pulls", {
      title: opts.title,
      head: branch,
      base: main,
      body: `Published from the rlog note \`${post.note.slice(0, 8)}\`.`,
    });
    pr = { number: Number(made.number), url: String(made.html_url) };
  }
  return { changed: true, branch, pr };
}

export interface PostStatus {
  pr: { number: number; url: string; state: "open" | "merged" | "closed" } | null;
  /** Cloudflare's build of the PR's latest commit, from the comment its bot keeps on the PR. */
  build: "none" | "building" | "ready" | "failed";
  /** The built preview, once ready. */
  preview: string | null;
}

/** The newest pull request for a post and how its preview build is going. */
export async function postStatus(gh: GitHub, slug: string): Promise<PostStatus> {
  const owner = gh.repo.split("/")[0];
  const prs = await json(gh, "GET", `/pulls?state=all&head=${owner}:${encodeURIComponent(postBranch(slug))}&sort=created&direction=desc&per_page=1`);
  if (!prs.length) return { pr: null, build: "none", preview: null };
  const p = prs[0];
  const pr = { number: Number(p.number), url: String(p.html_url), state: p.merged_at ? "merged" as const : p.state === "open" ? "open" as const : "closed" as const };
  const comments = await json(gh, "GET", `/issues/${pr.number}/comments?per_page=100`) as { user: { login: string }; body: string }[];
  const bot = comments.findLast((c) => c.user.login.startsWith("cloudflare"));
  return { pr, ...readBuild(bot?.body ?? "", String(p.head.sha)) };
}

/** Reads Cloudflare Pages' PR comment. A comment about an older commit means the new build hasn't been picked up yet. */
export function readBuild(body: string, head: string): Pick<PostStatus, "build" | "preview"> {
  if (!body) return { build: "none", preview: null };
  const commit = body.match(/<code>([0-9a-f]{7,40})<\/code>/)?.[1];
  if (commit && !head.startsWith(commit)) return { build: "building", preview: null };
  if (/fail/i.test(body)) return { build: "failed", preview: null };
  const links = [...body.matchAll(/https:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*\.pages\.dev[^\s"'<>)]*/g)].map((m) => m[0]);
  if (!/success/i.test(body) || !links.length) return { build: "building", preview: null };
  // The branch's address stays the same from one build to the next; it comes after the per-build one.
  return { build: "ready", preview: links.at(-1)! };
}
