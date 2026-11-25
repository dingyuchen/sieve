// Relays messages between content scripts / popup and the native handler
// (SafariWebExtensionHandler.swift), which reads rules from the App Group.

// Short: the app can change rules or the allowlist at any time, and the native side has
// no way to push invalidations. This only needs to cover one page load and its frames.
// Each native call is cheap (the native side keeps the parsed rule index in memory).
const CACHE_TTL_MS = 5 * 1000;
const CACHE_MAX_HOSTS = 200;
const replies = new Map(); // host -> { time, rules } (finished, capped at CACHE_MAX_HOSTS)
const pending = new Map(); // host -> Promise (in flight; always shared, never evicted)
let epoch = 0; // bumped when rules may have changed, so replies to older requests aren't kept

function native(message) {
  // Safari ignores the application id and routes to the containing app's extension handler.
  return browser.runtime.sendNativeMessage("application.id", message);
}

// Serialize permission reports so a revoked grant can't be overwritten by an older check.
let websiteAccessReport = Promise.resolve();
let nextWebsiteAccessCheck = 0;
function reportWebsiteAccess() {
  nextWebsiteAccessCheck = Date.now() + 60 * 60 * 1000;
  websiteAccessReport = websiteAccessReport.then(async () => {
    // Safari reports the granted all-hosts patterns through getAll().
    const { origins = [] } = await browser.permissions.getAll();
    const allWebsitesAllowed = origins.includes("<all_urls>") || origins.includes("*://*/*")
      || (origins.includes("http://*/*") && origins.includes("https://*/*"));
    await native({ action: "reportWebsiteAccess", allWebsitesAllowed });
  }).catch(() => {});
}

browser.permissions?.onAdded?.addListener(reportWebsiteAccess);
browser.permissions?.onRemoved?.addListener(reportWebsiteAccess);
reportWebsiteAccess();

function invalidate() {
  epoch++;
  replies.clear();
  pending.clear();
}

// Frames of one page that start together share a single native round trip; a reply is
// fresh for CACHE_TTL_MS from when it arrived.
function getRules(host) {
  const hit = replies.get(host);
  if (hit && Date.now() - hit.time < CACHE_TTL_MS) {
    // Most recently used goes last, so eviction drops the least recently used host; the
    // reply keeps its original time (the TTL still counts from when it arrived).
    replies.delete(host);
    replies.set(host, hit);
    return Promise.resolve(hit.rules);
  }
  const inFlight = pending.get(host);
  if (inFlight) return inFlight;
  const requestEpoch = epoch;
  const request = native({ action: "getRules", host })
    .then((rules) => {
      rules = rules || {};
      if (requestEpoch === epoch) {
        replies.delete(host); // re-insert as most recently used
        replies.set(host, { time: Date.now(), rules });
        if (replies.size > CACHE_MAX_HOSTS) replies.delete(replies.keys().next().value);
      }
      return rules;
    })
    .finally(() => {
      if (pending.get(host) === request) pending.delete(host); // failures aren't cached
    });
  pending.set(host, request);
  return request;
}

browser.runtime.onMessage.addListener((message) => {
  switch (message && message.action) {
    case "getRules":
      if (Date.now() >= nextWebsiteAccessCheck) reportWebsiteAccess();
      return getRules(message.host).catch(() => ({}));
    case "getSiteStatus":
      reportWebsiteAccess();
      return native({ action: "getSiteStatus", host: message.host });
    case "toggleSite":
      // Clear again once the toggle is saved: a frame may have fetched (and cached) the
      // old rules in between, and the popup reloads the tab right after this returns.
      invalidate();
      return native({ action: "toggleSite", host: message.host, allowlisted: message.allowlisted })
        .finally(invalidate);
    default:
      return undefined;
  }
});
