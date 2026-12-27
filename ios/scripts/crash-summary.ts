// Prints the gist of an .ips crash report: what killed the app and the crashed thread's frames.
//   deno run --allow-read scripts/crash-summary.ts crashes/<time>/reports/rlog-….ips
const text = Deno.readTextFileSync(Deno.args[0]);
const split = text.indexOf("\n");
const head = JSON.parse(text.slice(0, split));
const r = JSON.parse(text.slice(split + 1));
const images = r.usedImages ?? [];
console.log(`${head.app_name} ${head.app_version} (${head.build_version}) · ${head.timestamp} · ${head.os_version}`);
console.log(`role ${r.procRole} · up ${r.procLaunch} → ${r.captureTime}`);
const e = r.exception ?? {};
console.log(`exception ${e.type} ${e.signal ?? ""} ${e.subtype ?? ""} codes ${e.codes ?? ""}`);
if (r.termination) console.log(`termination ${r.termination.namespace} ${r.termination.indicator ?? ""} ${(r.termination.reasons ?? []).join(" ")}`);
for (const [k, v] of Object.entries(r.asi ?? {})) console.log(`${k}: ${(v as string[]).join(" | ")}`);
if (r.lastExceptionBacktrace) { console.log("\nlast exception backtrace:"); frames(r.lastExceptionBacktrace); }
const t = (r.threads ?? []).find((t: any) => t.triggered) ?? r.threads?.[r.faultingThread ?? 0];
if (t) { console.log(`\ncrashed thread${t.queue ? " · " + t.queue : ""}${t.name ? " · " + t.name : ""}:`); frames(t.frames); }
function frames(list: any[]) {
  list.slice(0, 40).forEach((f, i) => {
    const image = images[f.imageIndex]?.name ?? "?";
    const where = f.sourceFile ? ` (${f.sourceFile}:${f.sourceLine})` : "";
    console.log(`${String(i).padStart(2)} ${image.padEnd(22)} ${f.symbol ?? "0x" + f.imageOffset.toString(16)}${f.symbol ? " + " + f.symbolLocation : ""}${where}`);
  });
}
