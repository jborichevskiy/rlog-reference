// The blog preview: `hugo serve`, drafts included, in the checkout the hub writes posts
// into. The hub starts it and starts it again if it stops, so there's one service to
// install. Needs --allow-run for the Hugo binary (deploy/install.sh adds it).
import { join } from "node:path";

/** The Hugo the blog's justfile pins, at <repo>/.bin/hugo-<version>. */
export async function pinnedHugo(repo: string): Promise<string | null> {
  const justfile = await Deno.readTextFile(join(repo, "justfile")).catch(() => "");
  const version = justfile.match(/^hugo_version := "(.+)"/m)?.[1];
  return version ? join(repo, ".bin", `hugo-${version}`) : null;
}

export async function servePreview(opts: { repo: string; previewURL: string; bind: string }) {
  const url = new URL(opts.previewURL);
  const hugo = await pinnedHugo(opts.repo);
  if (!hugo || !url.port) return console.log("blog preview not started: no pinned Hugo in the blog's justfile, or no port in BLOG_PREVIEW_URL");
  if ((await Deno.permissions.query({ name: "run", command: hugo })).state !== "granted") {
    return console.log(`blog preview not started: the hub isn't allowed to run ${hugo} (reinstall with deploy/install.sh)`);
  }
  const args = ["serve", "--buildDrafts", "--renderToMemory", "--bind", opts.bind, "--port", url.port, "--baseURL", `${url.origin}/`];
  // Hugo goes when the hub does, so a restarted hub finds the port free.
  let running: Deno.ChildProcess | null = null;
  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    Deno.addSignalListener(signal, () => {
      try {
        running?.kill();
      } catch { /* already gone */ }
      Deno.exit(0);
    });
  }
  while (true) {
    const began = Date.now();
    try {
      const child = running = new Deno.Command(hugo, { args, cwd: opts.repo, stdin: "null", stdout: "inherit", stderr: "inherit" }).spawn();
      console.log(`blog preview: hugo ${child.pid} serving ${url.origin}/`);
      const { code } = await child.status;
      console.log(`blog preview: hugo stopped (${code})`);
    } catch (e) {
      console.log(`blog preview: couldn't start hugo: ${(e as Error).message}`);
    }
    // Straight back up after a long run; a pause when it won't stay up (its address not there yet, the port taken).
    if (Date.now() - began < 60_000) await new Promise((r) => setTimeout(r, 30_000));
  }
}
