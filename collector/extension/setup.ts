// Writes extension/config.json, which tells the extension where the hub is:
//   deno task extension
// The hub is RLOG_URL and RLOG_TOKEN, or the one in server/.env, as for history.ts, and the
// device name is the same as its, so a page's text and its visits say the same computer.
// Then load this folder in the browser: Extensions → Developer mode → Load unpacked.
// After running this again, press the extension's reload button there.
const env = await Deno.readTextFile(new URL("../../server/.env", import.meta.url)).catch(() => "");
const file = Object.fromEntries(env.split("\n").map((l) => l.match(/^(\w+)=(.*)$/)?.slice(1) ?? []).filter((p) => p.length));
const hub = (Deno.env.get("RLOG_URL") ?? file.CAPTURE_URL)?.replace(/\/$/, "");
const token = Deno.env.get("RLOG_TOKEN") ?? file.CAPTURE_TOKEN;
if (!hub || !token) {
  console.error("no hub set: RLOG_URL and RLOG_TOKEN, or CAPTURE_URL and CAPTURE_TOKEN in server/.env");
  Deno.exit(1);
}
const device = Deno.env.get("RLOG_DEVICE") ?? Deno.hostname().replace(/\.local$/, "");
const out = new URL("config.json", import.meta.url);
await Deno.writeTextFile(out, JSON.stringify({ hub, token, device }, null, 2) + "\n", { mode: 0o600 });
console.log(`wrote ${out.pathname}: pages go to ${hub} as "${device}"`);
