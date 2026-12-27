//   deno task test
import { assertEquals } from "jsr:@std/assert@1.0.13";
import { blocked, entry, SITES } from "./blocklist.js";

Deno.test("blocklist: what is read and what never is", () => {
  const read = [
    "https://en.wikipedia.org/wiki/Lentil",
    "https://www.nytimes.com/2026/12/01/dining/soup.html",
    "https://github.com/denoland/deno/issues/1",
    "https://news.ycombinator.com/item?id=1",
    "https://docs.google.com/document/d/abc/edit",
    "https://www.reddit.com/r/cooking/comments/abc/soup/",
    "https://example.com/blog/login-flows-explained",
    "https://x.com/someone/status/1",
  ];
  for (const url of read) assertEquals(blocked(url), null, url);
  const never: [string, string][] = [
    ["chrome://extensions", "not a web page"],
    ["http://localhost:8000/", "private network"],
    ["http://192.168.1.1/admin", "private network"],
    ["http://[::1]:3000/", "private network"],
    ["http://mini.tail1234.ts.net/", "private network"],
    ["http://nas/", "private network"],
    ["https://mail.google.com/mail/u/0/", "on the built-in list"],
    ["https://secure.chase.com/web/auth/dashboard", "on the built-in list"],
    ["https://discord.com/channels/@me", "on the built-in list"],
    ["https://github.com/settings/tokens", "on the built-in list"],
    ["https://www.usbank.com/", "looks like a bank"],
    ["https://login.example.com/", "looks like signing in or paying"],
    ["https://example.com/account/login?next=/", "looks like signing in or paying"],
    ["https://shop.example.com/checkout/", "looks like signing in or paying"],
  ];
  for (const [url, why] of never) assertEquals(blocked(url), why, url);
  // A part of a site is that path and what is under it, not every path that starts the same.
  assertEquals(blocked("https://github.com/settingsfoo"), null);
  assertEquals(blocked("https://discord.com/blog/hello"), null);
});

Deno.test("blocklist: the lists from settings", () => {
  const lists = { never: ["Example.com", "https://www.news.site/private/"], always: ["bankrate.com", "example.com"] };
  assertEquals(blocked("https://sub.example.com/a", lists), "on your list");
  assertEquals(blocked("https://news.site/private/x", lists), "on your list");
  assertEquals(blocked("https://news.site/public", lists), null);
  assertEquals(blocked("https://www.bankrate.com/mortgages/", lists), null);
  assertEquals(blocked("https://www.bankrate.com/mortgages/"), "looks like a bank");
  // Nothing in settings opens up the private network.
  assertEquals(blocked("http://localhost/", { always: ["localhost"] }), "private network");
  assertEquals(entry("not a site"), null);
  assertEquals(entry("https://www.Example.com/"), { host: "example.com", path: "" });
  for (const site of SITES) assertEquals(Boolean(entry(site)), true, site);
});
