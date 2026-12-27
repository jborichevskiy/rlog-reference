// The hub, and local dev: SQLite file + blobs on disk.
//   CAPTURE_TOKEN=dev deno task dev
import { createApp } from "./app.ts";
import { localStorage } from "./storage.local.ts";
import { servePreview } from "./preview.ts";

const dataDir = Deno.env.get("DATA_DIR") ?? "./.data";
const port = Number(Deno.env.get("PORT") ?? 8787);
// Addresses to listen on, comma-separated. Unset means every interface, which suits local
// dev. The hub sets localhost and its Tailscale address, so it isn't reachable from
// whatever network the machine happens to be on.
const hosts = (Deno.env.get("HOST") ?? "0.0.0.0").split(",").map((h) => h.trim()).filter(Boolean);

// Blog preview: a checkout of the blog with `hugo serve` in it, and where that's served.
const blogRepo = Deno.env.get("BLOG_REPO"), previewURL = Deno.env.get("BLOG_PREVIEW_URL");

// Publishing: the blog's repository on GitHub (owner/name) and a file with GITHUB_TOKEN=… for it.
const githubRepo = Deno.env.get("BLOG_GITHUB_REPO"), tokenFile = Deno.env.get("BLOG_TOKEN_FILE");

const app = createApp({
  storage: await localStorage(dataDir),
  token: Deno.env.get("CAPTURE_TOKEN") ?? "",
  readToken: Deno.env.get("CAPTURE_READ_TOKEN") || undefined,
  blog: blogRepo && previewURL ? { repo: blogRepo, previewURL } : undefined,
  github: githubRepo && tokenFile
    ? {
      repo: githubRepo,
      token: async () => (await Deno.readTextFile(tokenFile)).match(/^GITHUB_TOKEN=(\S+)/m)?.[1] ?? "",
    }
    : undefined,
});

/** An address that isn't up yet (Tailscale before it connects) is retried, not fatal. */
function listen(hostname: string) {
  try {
    Deno.serve({ port, hostname }, app.fetch);
  } catch (e) {
    if (!(e instanceof Deno.errors.AddrNotAvailable)) throw e;
    console.log(`${hostname}:${port} isn't available yet; trying again in 30 s`);
    setTimeout(() => listen(hostname), 30_000);
  }
}
hosts.forEach(listen);

// The preview listens where the hub does when that's one address beyond localhost (the
// hub's Tailscale one), else on localhost.
if (blogRepo && previewURL) {
  const outside = hosts.filter((h) => h !== "127.0.0.1" && h !== "localhost" && h !== "0.0.0.0");
  servePreview({ repo: blogRepo, previewURL, bind: outside.at(-1) ?? "127.0.0.1" });
}
