// Speech to text for a hub whose devices don't transcribe on their own (server/transcribe.ts
// calls it). Runs on the Mac mini: ffmpeg turns whatever arrives into 16 kHz mono, and
// whisper.cpp reads it. One recording at a time; nothing is kept once the reply is sent.
//   TRANSCRIBE_TOKEN=dev WHISPER_MODEL=~/rlog-hub/models/ggml-large-v3-turbo.bin \
//     WHISPER_VAD_MODEL=~/rlog-hub/models/ggml-silero-v5.1.2.bin deno task serve
//   curl -H 'Authorization: Bearer dev' --data-binary @note.m4a http://localhost:8791/transcribe
import { basename, join } from "node:path";

const token = Deno.env.get("TRANSCRIBE_TOKEN") ?? "";
const model = Deno.env.get("WHISPER_MODEL") ?? "";
const port = Number(Deno.env.get("PORT") ?? 8791);
const hosts = (Deno.env.get("HOST") ?? "127.0.0.1").split(",").map((h) => h.trim()).filter(Boolean);
/** A language code ("en"), or "auto" to let the model decide from the first seconds. */
const language = Deno.env.get("WHISPER_LANGUAGE") ?? "auto";
/**
 * A speech-detection model (ggml-silero), so only the stretches with a voice in them reach
 * Whisper. Without it a recording of a quiet room comes back as "Thank you."
 */
const vadModel = Deno.env.get("WHISPER_VAD_MODEL") ?? "";
const MAX_BYTES = 300 * 1024 * 1024;
/** The loudest moment of a recording, in dB below full scale, under which it counts as silent. */
const SILENCE_DB = -50;

if (!token) throw new Error("TRANSCRIBE_TOKEN is not set");
if (!model) throw new Error("WHISPER_MODEL is not set (a ggml model file)");
await Deno.stat(model);
if (vadModel) await Deno.stat(vadModel);
const modelName = basename(model).replace(/^ggml-|\.bin$/g, "");

class Unreadable extends Error {}

async function run(cmd: string, args: string[]): Promise<{ ok: boolean; out: string; err: string }> {
  const p = await new Deno.Command(cmd, { args, stdin: "null", stdout: "piped", stderr: "piped" }).output();
  const text = (b: Uint8Array) => new TextDecoder().decode(b);
  return { ok: p.success, out: text(p.stdout), err: text(p.stderr) };
}

/**
 * Whisper writes a note in brackets where it heard no speech ("[BLANK_AUDIO]", "(wind
 * blowing)"). Those go, so a silent recording comes back empty.
 */
export function clean(text: string): string {
  return text.replace(/\[[^\]\n]*\]|\([^)\n]*\)/g, " ").split("\n").map((l) => l.trim()).filter(Boolean).join(" ")
    .replace(/ {2,}/g, " ").trim();
}

async function transcribe(audio: Uint8Array): Promise<string> {
  const dir = await Deno.makeTempDir({ prefix: "rlog-transcribe-" });
  try {
    const src = join(dir, "in"), wav = join(dir, "in.wav");
    await Deno.writeFile(src, audio);
    const conv = await run("ffmpeg", ["-nostdin", "-loglevel", "error", "-i", src, "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav]);
    if (!conv.ok) throw new Unreadable(conv.err.trim().split("\n").at(-1) || "ffmpeg couldn't read it");
    // Given silence the model makes words up ("you", "Thank you."), so a recording with
    // nothing above a whisper's level is answered here. Noise without speech is the
    // speech detector's to catch.
    const vol = await run("ffmpeg", ["-nostdin", "-hide_banner", "-i", wav, "-af", "volumedetect", "-f", "null", "-"]);
    const peak = Number(vol.err.match(/max_volume: (-?[\d.]+) dB/)?.[1] ?? 0);
    if (peak < SILENCE_DB) return "";
    const w = await run("whisper-cli", ["-m", model, "-f", wav, "-l", language, "-np", "-nt", "-sns", ...(vadModel ? ["--vad", "-vm", vadModel] : [])]);
    if (!w.ok) throw new Error(`whisper-cli failed: ${w.err.trim().split("\n").at(-1)}`);
    return clean(w.out);
  } finally {
    await Deno.remove(dir, { recursive: true }).catch(() => {});
  }
}

// One at a time: the model wants the whole GPU, and the hub sends them in order anyway.
let tail: Promise<unknown> = Promise.resolve();
const serial = <T>(fn: () => Promise<T>): Promise<T> => {
  const next = tail.then(fn, fn);
  tail = next.catch(() => {});
  return next;
};

async function handle(req: Request): Promise<Response> {
  const { pathname } = new URL(req.url);
  if (pathname === "/health") return Response.json({ ok: true, model: modelName });
  if (req.headers.get("authorization") !== `Bearer ${token}`) return Response.json({ error: "unauthorized" }, { status: 401 });
  if (pathname !== "/transcribe" || req.method !== "POST") return Response.json({ error: "not found" }, { status: 404 });
  if (Number(req.headers.get("content-length") ?? 0) > MAX_BYTES) return Response.json({ error: "too large" }, { status: 413 });
  const audio = new Uint8Array(await req.arrayBuffer());
  if (!audio.byteLength) return Response.json({ error: "empty body" }, { status: 400 });
  if (audio.byteLength > MAX_BYTES) return Response.json({ error: "too large" }, { status: 413 });
  const started = Date.now();
  try {
    const text = await serial(() => transcribe(audio));
    const seconds = (Date.now() - started) / 1000;
    console.log(`${new Date().toISOString()} ${audio.byteLength} bytes -> ${text.length} characters in ${seconds.toFixed(1)} s`);
    return Response.json({ text, model: modelName, seconds });
  } catch (e) {
    console.error(`${new Date().toISOString()} failed: ${(e as Error).message}`);
    // 422: this file will never work, so the hub stops asking. 500: worth another try.
    return Response.json({ error: (e as Error).message }, { status: e instanceof Unreadable ? 422 : 500 });
  }
}

if (import.meta.main) {
  /** An address that isn't up yet (Tailscale before it connects) is retried, not fatal. */
  const listen = (hostname: string) => {
    try {
      Deno.serve({ port, hostname }, handle);
    } catch (e) {
      if (!(e instanceof Deno.errors.AddrNotAvailable)) throw e;
      console.log(`${hostname}:${port} isn't available yet; trying again in 30 s`);
      setTimeout(() => listen(hostname), 30_000);
    }
  };
  hosts.forEach(listen);
}
