// Which pages are never read. `blocked(url, …)` gives the reason, or null for a page to keep.
// Three layers, most general first: anything that isn't the public web, addresses that look
// like signing in or paying, and a list of sites for mail, messages, money, health and passwords.
// A page with a password or card field is skipped too, by the reader itself (content.js).
//
// An entry is a site, which covers its subdomains ("chase.com"), or a site and the start of
// a path ("github.com/settings"). The lists in the extension's settings use the same form.

export const SITES = `
# mail
mail.google.com outlook.live.com outlook.office.com outlook.office365.com mail.proton.me
app.fastmail.com mail.yahoo.com mail.aol.com icloud.com app.hey.com mail.zoho.com app.tuta.com
mail.superhuman.com

# messages
web.whatsapp.com web.telegram.org messenger.com messages.google.com voice.google.com
chat.google.com app.slack.com discord.com/channels teams.microsoft.com teams.live.com
chat.beeper.com app.element.io chat.reddit.com reddit.com/message instagram.com/direct
x.com/messages twitter.com/messages linkedin.com/messaging facebook.com/messages bsky.app/messages

# accounts and signing in
accounts.google.com myaccount.google.com passwords.google.com contacts.google.com
login.microsoftonline.com login.live.com account.microsoft.com appleid.apple.com account.apple.com
account.proton.me okta.com auth0.com duosecurity.com id.me login.gov
github.com/login github.com/sessions github.com/settings

# passwords
1password.com bitwarden.com lastpass.com dashlane.com keepersecurity.com pass.proton.me

# money
chase.com wellsfargo.com citi.com capitalone.com americanexpress.com discover.com pnc.com
truist.com td.com ally.com sofi.com hsbc.com schwab.com fidelity.com vanguard.com etrade.com
interactivebrokers.com robinhood.com wealthfront.com betterment.com coinbase.com kraken.com
gemini.com binance.com binance.us paypal.com venmo.com cash.app wise.com revolut.com monzo.com
mercury.com brex.com ramp.com dashboard.stripe.com plaid.com pay.google.com wallet.google.com
intuit.com creditkarma.com experian.com equifax.com transunion.com irs.gov ssa.gov

# health
healthcare.gov myhealth.va.gov followmyhealth.com athenahealth.com onemedical.com kp.org
questdiagnostics.com labcorp.com teladoc.com
`.split("\n").filter((line) => !line.startsWith("#")).join(" ").split(/\s+/).filter(Boolean);

/** A part of the host's name that marks a sign-in, payment or mail page: login.example.com. */
const LABELS = new Set(
  ("login signin signon sso auth oauth account accounts secure pay payments checkout billing wallet " +
    "id identity password passwords vault webmail mail mychart banking").split(" "),
);
/** The same for a part of the path: example.com/account/login. */
const PATH = /(^|\/)(log-?in|sign-?in|sign_in|signup|sign-up|log-?out|oauth2?|sso|checkout|payments?|billing|password|reset-password|2fa|mfa)(\/|\.|$)/i;
/** Names that are only ever a home or office network, or this computer. */
const PRIVATE = /(^|\.)(localhost|local|internal|lan|home|test|invalid|home\.arpa|ts\.net)$/;

/**
 * "Example.com/Path " → { host: "example.com", path: "/Path" }; null for a line that isn't one.
 * @param {string} line
 */
export function entry(line) {
  const m = line.trim().replace(/^https?:\/\//i, "").replace(/^www\./i, "").match(/^([a-z0-9.-]+\.[a-z0-9-]+)(\/[^?#\s]*)?$/i);
  return m ? { host: m[1].toLowerCase(), path: m[2] && m[2] !== "/" ? m[2] : "" } : null;
}

/** @param {string[]} list @param {string} host @param {string} path */
function has(list, host, path) {
  return list.some((line) => {
    const e = entry(line);
    return e && (host === e.host || host.endsWith("." + e.host)) &&
      (!e.path || path === e.path || path.startsWith(e.path.replace(/\/?$/, "/")));
  });
}

/**
 * Why this page is never read, or null. `never` and `always` are the lists from settings;
 * `always` wins over everything here except the rule for what isn't the public web.
 * @param {string} url
 * @param {{ never?: string[], always?: string[] }} [lists]
 * @returns {string | null}
 */
export function blocked(url, { never = [], always = [] } = {}) {
  let u;
  try {
    u = new URL(url);
  } catch {
    return "not an address";
  }
  if (u.protocol !== "https:" && u.protocol !== "http:") return "not a web page";
  const host = u.hostname.toLowerCase().replace(/\.$/, "");
  // An address by number, a name with no dot, or a private name: a router, a dev server, the hub.
  if (/^[\d.]+$/.test(host) || host.startsWith("[") || !host.includes(".") || PRIVATE.test(host)) return "private network";
  if (has(never, host, u.pathname)) return "on your list";
  if (has(always, host, u.pathname)) return null;
  if (has(SITES, host, u.pathname)) return "on the built-in list";
  const labels = host.split(".");
  // "bank" anywhere in the name: usbank.com, bankofamerica.com, a .bank address.
  if (host.includes("bank") || host.includes("creditunion")) return "looks like a bank";
  if (labels.slice(0, -1).some((l) => LABELS.has(l))) return "looks like signing in or paying";
  if (PATH.test(u.pathname)) return "looks like signing in or paying";
  return null;
}
