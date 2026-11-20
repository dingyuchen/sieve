// Relays messages between content scripts / popup and the native handler
// (SafariWebExtensionHandler.swift), which reads rules from the App Group.

const CACHE_TTL_MS = 60 * 1000;
const cache = new Map(); // host -> { time, rules }

function native(message) {
  // Safari ignores the application id and routes to the containing app's extension handler.
  return browser.runtime.sendNativeMessage("application.id", message);
}

async function getRules(host) {
  const hit = cache.get(host);
  if (hit && Date.now() - hit.time < CACHE_TTL_MS) return hit.rules;
  const rules = (await native({ action: "getRules", host })) || {};
  cache.set(host, { time: Date.now(), rules });
  if (cache.size > 200) cache.delete(cache.keys().next().value);
  return rules;
}

browser.runtime.onMessage.addListener((message) => {
  switch (message && message.action) {
    case "getRules":
      return getRules(message.host).catch(() => ({}));
    case "getSiteStatus":
      return native({ action: "getSiteStatus", host: message.host });
    case "toggleSite":
      cache.clear();
      return native({ action: "toggleSite", host: message.host });
    default:
      return undefined;
  }
});
