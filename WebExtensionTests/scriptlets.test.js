const { test } = require("node:test");
const assert = require("node:assert/strict");
const { JSDOM } = require("jsdom");
const SieveScriptlets = require("../Extensions/WebExtension/Resources/scriptlets.js");

// Runs the generated page-world code inside a fresh jsdom window.
function page(calls, html = "<!doctype html><html><head></head><body></body></html>") {
  const dom = new JSDOM(html, { runScripts: "outside-only" });
  const code = SieveScriptlets.build(calls);
  dom.window.eval(code);
  return dom.window;
}

test("unknown scriptlets produce no code", () => {
  assert.equal(SieveScriptlets.build([{ name: "trusted-replace-xhr-response", args: [] }]), "");
});

test("aliases resolve across uBO and AdGuard names", () => {
  assert.equal(SieveScriptlets.resolve("aopr"), "abort-on-property-read");
  assert.equal(SieveScriptlets.resolve("no-setTimeout-if"), "prevent-setTimeout");
  assert.equal(SieveScriptlets.resolve("abort-current-inline-script"), "abort-current-script");
});

test("set-constant sets nested values, including ones assigned later", () => {
  const w = page([
    { name: "set", args: ["ads.enabled", "false"] },
    { name: "set-constant", args: ["config.player.adsEnabled", "noopFunc"] },
  ]);
  w.eval("window.ads = { enabled: true }");
  assert.equal(w.eval("ads.enabled"), false);
  w.eval("window.config = {}; config.player = { adsEnabled: true }");
  assert.equal(w.eval("typeof config.player.adsEnabled"), "function");
});

// Note: jsdom runs pages in a Node vm context whose global ignores accessors defined
// from inside it, so these tests use nested chains (top-level works in real browsers).
test("abort-on-property-read throws on access", () => {
  const w = page([{ name: "aopr", args: ["site.adblockDetector"] }]);
  w.eval("window.site = { adblockDetector: () => true }");
  assert.throws(() => w.eval("site.adblockDetector"), /aborted/);
});

test("abort-current-script only aborts matching scripts", () => {
  const w = page([{ name: "acis", args: ["app.track", "adblock"] }]);
  w.eval("window.app = { track: 1 }");
  const run = (text) => {
    const s = w.document.createElement("script");
    s.textContent = text;
    Object.defineProperty(w.document, "currentScript", { configurable: true, get: () => s });
    try { return w.eval(text); } finally { delete w.document.currentScript; }
  };
  assert.equal(run("app.track"), 1);
  assert.throws(() => run("/* adblock */ app.track"), /aborted/);
});

test("json-prune removes ad fields when required props exist", () => {
  const w = page([{ name: "json-prune", args: ["playerResponse.adPlacements [].ad", "playerResponse"] }]);
  const out = w.eval(`JSON.stringify(JSON.parse('{"playerResponse":{"adPlacements":[1],"video":"x"}}'))`);
  assert.equal(out, '{"playerResponse":{"video":"x"}}');
  const untouched = w.eval(`JSON.stringify(JSON.parse('{"adPlacements":[1]}'))`);
  assert.equal(untouched, '{"adPlacements":[1]}');
  const arr = w.eval(`JSON.stringify(JSON.parse('[{"ad":1,"id":2}]'))`);
  assert.equal(arr, '[{"ad":1,"id":2}]', "required prop missing → no change");
});

test("prevent-setTimeout neutralises matching callbacks only", async () => {
  const w = page([{ name: "nostif", args: ["adblock", ""] }]);
  w.eval("window.hits = []; setTimeout(function adblockCheck() { hits.push('ad') }, 0); setTimeout(function () { hits.push('ok') }, 0);");
  await new Promise((r) => setTimeout(r, 30));
  assert.deepEqual(Array.from(w.eval("hits")), ["ok"]);
});

test("prevent-addEventListener filters by type and handler text", () => {
  const w = page([{ name: "aeld", args: ["click", "popunder"] }]);
  w.eval("window.n = 0; document.addEventListener('click', function popunder() { n += 10 }); document.addEventListener('click', function () { n += 1 }); document.dispatchEvent(new Event('click'))");
  assert.equal(w.eval("n"), 1);
});

test("remove-class strips classes from matching elements", async () => {
  const w = page([{ name: "rc", args: ["blur|locked", "body"] }], "<!doctype html><html><body class='blur locked keep'></body></html>");
  await new Promise((r) => setTimeout(r, 80));
  assert.equal(w.document.body.className, "keep");
});

test("prevent-window-open returns a decoy for matching URLs", () => {
  const w = page([{ name: "nowoif", args: ["popads"] }]);
  w.open = w.open || (() => null);
  const decoy = w.eval("window.open('https://popads.net/x')");
  assert.equal(decoy.closed, false);
});
