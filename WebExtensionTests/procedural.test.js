const { test } = require("node:test");
const assert = require("node:assert/strict");
const { JSDOM } = require("jsdom");
const fs = require("node:fs");
const path = require("node:path");

const source = fs.readFileSync(path.join(__dirname, "../Extensions/WebExtension/Resources/procedural.js"), "utf8");

function load(html) {
  const dom = new JSDOM(html, { runScripts: "outside-only" });
  dom.window.eval(source + "\nwindow.SieveProcedural = SieveProcedural;");
  return dom.window;
}

const HTML = `<!doctype html><body>
  <div class="feed">
    <article id="a1"><span class="label">Sponsored</span><p>Buy now</p></article>
    <article id="a2"><span class="label">News</span><p>Story</p></article>
    <div id="wrap"><div><div class="ad-slot" id="slot"></div></div></div>
  </div></body>`;

// Arrays come from the jsdom realm; copy into this realm before deepEqual.
const ids = (nodes) => Array.from(nodes, (n) => n.id);

test("parse splits prefix and operators, keeping native :has", () => {
  const w = load(HTML);
  const r = w.SieveProcedural.parse("article:has(> .label):has-text(Sponsored) > p");
  assert.equal(r.prefix, "article:has(> .label)");
  assert.equal(r.steps[0].op, "has-text");
  assert.equal(r.steps[1].css, " > p");
});

test(":has-text with plain text and regex", () => {
  const w = load(HTML);
  const P = w.SieveProcedural;
  assert.deepEqual(ids(P.execute(P.parse("article:has-text(Sponsored)"))), ["a1"]);
  assert.deepEqual(ids(P.execute(P.parse("article:-abp-contains(/^news/i)"))), ["a2"]);
  assert.deepEqual(ids(P.execute(P.parse("article:has-text(/^Story/)"))), []);
  assert.deepEqual(ids(P.execute(P.parse("article:contains(/News/)"))), ["a2"]);
});

test(":upward by count and by selector", () => {
  const w = load(HTML);
  const P = w.SieveProcedural;
  assert.deepEqual(ids(P.execute(P.parse(".ad-slot:upward(2)"))), ["wrap"]);
  assert.deepEqual(ids(P.execute(P.parse(".label:has-text(Sponsored):upward(article)"))), ["a1"]);
});

test("procedural :has and :if-not", () => {
  const w = load(HTML);
  const P = w.SieveProcedural;
  assert.deepEqual(ids(P.execute(P.parse("article:has(.label:has-text(Sponsored))"))), ["a1"]);
  assert.deepEqual(ids(P.execute(P.parse("article:if-not(.label:has-text(Sponsored))"))), ["a2"]);
  assert.deepEqual(ids(P.execute(P.parse("article:has(.label:watch-attr(class))"))), ["a1", "a2"]);
});

test(":min-text-length, and an invalid threshold skips the whole rule", async () => {
  const w = load(HTML);
  const P = w.SieveProcedural;
  assert.deepEqual(ids(P.execute(P.parse("article:min-text-length(15)"))), ["a1"]);
  assert.deepEqual(ids(P.execute(P.parse("article:min-text-length(0)"))), ["a1", "a2"]);
  assert.throws(() => P.parse("article:min-text-length(abc)"));
  assert.throws(() => P.parse("article:min-text-length(\u0301 5)"));
  assert.throws(() => P.parse("article:if-not(.label:has(p:min-text-length(x)))"));
  // Inside :if-not, an invalid threshold must not turn into "matches everything", even when
  // an earlier step matches nothing and the threshold is never reached.
  P.run([
    "article:if-not(:min-text-length(abc)):remove()",
    "article:if-not(:min-text-length(\u03011))",
    "article:if-not(.missing:has-text(x):min-text-length(\u03015)):remove()",
  ]);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(w.document.querySelectorAll("article").length, 2);
  assert.equal(w.document.querySelector("[data-sieve-hidden]"), null);
});

test("unknown operator steps match nothing", () => {
  const w = load(HTML);
  const rule = { prefix: "article", steps: [{ op: "unknown" }] };
  assert.deepEqual(ids(w.SieveProcedural.execute(rule)), []);
});

test("unimplemented operators leave prefix matches visible", async () => {
  const w = load(HTML);
  w.SieveProcedural.run(["#a1:others()", "#a2:matches-property(foo)"]);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(w.document.querySelector("[data-sieve-hidden]"), null);
});

test(":xpath and :remove()", async () => {
  const w = load(HTML);
  const P = w.SieveProcedural;
  assert.deepEqual(ids(P.execute(P.parse(":xpath(//article[@id='a2'])"))), ["a2"]);
  P.run(["article:has-text(Sponsored):remove()", ".ad-slot"]);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(w.document.getElementById("a1"), null);
  assert.equal(w.document.getElementById("slot").style.display, "none");
});

test("hides elements added after start", async () => {
  const w = load(HTML);
  w.SieveProcedural.run(["article:has-text(Promoted)"]);
  const el = w.document.createElement("article");
  el.textContent = "Promoted";
  w.document.querySelector(".feed").appendChild(el);
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(el.style.display, "none");
});
