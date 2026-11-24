const { test } = require("node:test");
const assert = require("node:assert/strict");
const { JSDOM } = require("jsdom");
const fs = require("node:fs");
const path = require("node:path");

const source = fs.readFileSync(path.join(__dirname, "../Extensions/WebExtension/Resources/collapse.js"), "utf8");

// `timed` lists URLs that reached the network (have a Resource Timing entry), like a 404.
async function load(html, { timed = [] } = {}) {
  const dom = new JSDOM(html, { runScripts: "outside-only", url: "https://site.example/" });
  const w = dom.window;
  await new Promise((resolve) => (w.document.readyState === "complete" ? resolve() : w.addEventListener("load", resolve)));
  w.performance.getEntriesByName = (name) => (timed.includes(name) ? [{ name }] : []);
  // jsdom can't compute ::before / ::after styles.
  const computed = w.getComputedStyle.bind(w);
  w.getComputedStyle = (el, pseudo) => (pseudo ? { content: "none" } : computed(el));
  w.eval(source + "\nwindow.SieveCollapse = SieveCollapse;");
  return w;
}

const tick = (ms = 5) => new Promise((resolve) => setTimeout(resolve, ms));
const fail = (w, id) => w.document.getElementById(id).dispatchEvent(new w.Event("error"));
const collapsed = (w) => Array.from(w.document.querySelectorAll("[data-sieve-collapsed]"), (el) => el.id);

const PAGE = `<!doctype html><body>
  <section id="article"><p>Story text</p>
    <div id="outer" style="min-height: 250px"><div id="inner"><a id="link"><img id="ad" src="https://ads.example/banner.png"></a><script></script></div></div>
  </section>
  <img id="broken" src="https://site.example/missing.png">
</body>`;

test("a blocked image collapses with its empty wrappers, stopping at visible content", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  c.activate();
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), ["outer", "inner", "link", "ad"]);
  assert.equal(w.document.getElementById("ad").style.getPropertyPriority("display"), "important");
  assert.equal(w.document.getElementById("article").hasAttribute("data-sieve-collapsed"), false);
});

test("an image that reached the network (a 404) is left alone", async () => {
  const w = await load(PAGE, { timed: ["https://site.example/missing.png"] });
  w.SieveCollapse.watch().activate();
  fail(w, "broken");
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("an image whose onerror swaps in a fallback is left alone", async () => {
  const w = await load(PAGE);
  w.SieveCollapse.watch().activate();
  const img = w.document.getElementById("ad");
  img.addEventListener("error", () => { img.src = "https://site.example/fallback.png"; });
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("nothing collapses before activate, and queued elements collapse on activate", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), []);
  c.activate();
  assert.deepEqual(collapsed(w), ["outer", "inner", "link", "ad"]);
});

test("stop (allowlisted site) discards queued elements and restores styles", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  fail(w, "ad");
  await tick();
  c.stop();
  assert.deepEqual(collapsed(w), []);

  const w2 = await load(PAGE);
  const c2 = w2.SieveCollapse.watch();
  c2.activate();
  fail(w2, "ad");
  await tick();
  c2.stop();
  assert.deepEqual(collapsed(w2), []);
  assert.equal(w2.document.getElementById("outer").style.minHeight, "250px");
  assert.equal(w2.document.getElementById("outer").style.display, "");
});

test("a frame that stays on about:blank collapses after the grace period; a load restores it", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="slot"></div></body>`);
  // jsdom moves every frame to its src and fires load. WebKit leaves a blocked frame on a
  // readable about:blank and never fires load, so imitate that.
  let swallow = true;
  w.addEventListener("load", (e) => { if (swallow && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = w.document.createElement("iframe");
  frame.id = "frame";
  frame.src = "https://ads.example/frame.html";
  Object.defineProperty(frame, "contentWindow", { value: { location: { href: "about:blank" } } });
  w.document.getElementById("slot").appendChild(frame);
  await tick(40);
  assert.deepEqual(collapsed(w), ["slot", "frame"]);

  swallow = false;
  frame.dispatchEvent(new w.Event("load"));
  assert.deepEqual(collapsed(w), []);
});

test("a frame that loaded, a lazy frame and a frame without a web URL are left alone", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const add = (id, attrs) => {
    const f = w.document.createElement("iframe");
    f.id = id;
    for (const [k, v] of Object.entries(attrs)) f.setAttribute(k, v);
    Object.defineProperty(f, "contentWindow", { value: { location: { href: "about:blank" } } });
    w.document.body.appendChild(f);
    return f;
  };
  const loaded = add("loaded", { src: "https://video.example/embed" });
  add("lazy", { src: "https://video.example/lazy", loading: "lazy" });
  add("blank", {});
  add("srcdoc", { src: "https://ads.example/x", srcdoc: "<p>hi</p>" });
  await tick();
  loaded.dispatchEvent(new w.Event("load"));
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

// jsdom has no layout: give elements a size from their inline height / min-height, and none
// while they (or an ancestor) are display: none.
function withLayout(w) {
  const rendered = (el) => { for (let e = el; e; e = e.parentElement) if (w.getComputedStyle(e).display === "none") return false; return true; };
  const height = (el) => {
    if (!rendered(el)) return 0;
    const own = parseFloat(el.style.height) || parseFloat(el.style.minHeight) || 0;
    return Math.max(own, Array.from(el.children).reduce((sum, c) => sum + height(c), 0));
  };
  w.Element.prototype.getBoundingClientRect = function () { const h = height(this); return { top: 0, left: 0, width: h ? 300 : 0, height: h }; };
  w.Element.prototype.getClientRects = function () { return rendered(this) ? [this.getBoundingClientRect()] : []; };
  // Text is one 30px line.
  w.Range.prototype.getBoundingClientRect = function () { return { top: 0, left: 0, width: 300, height: this.toString().trim() ? 30 : 0 }; };
}

// Markup from webmd.com and techradar.com, where blocked ad scripts leave these empty.
test("empty ad placeholders collapse after the grace period, with their wrappers", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="webmd"><div id="hp-ad-container" style="min-height: 250px"></div><style>#hp-ad-container { min-width: 300px; }</style></div>
    <div id="techradar" data-widget-type="ads" class="clear-both widget widget-no-data" style="height: 420px"><div data-type="ads"></div></div>
    <div id="labelled" class="adSlot" style="min-height: 90px"><span>Advertisement</span></div></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 20 }).activate();
  await tick(5);
  assert.deepEqual(collapsed(w), []);  // the page may still fill them
  await tick(40);
  assert.deepEqual(collapsed(w), ["webmd", "hp-ad-container", "techradar", "labelled"]);
});

test("ad placeholders that show something, and unmarked empty boxes, are kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="story" class="ad-container" style="min-height: 250px"><p>Story continues below</p></div>
    <div id="spacer" class="hero-spacer" style="min-height: 250px"></div>
    <div id="header" class="site-header shadow add-to-cart adv-search chatgpt-box" style="min-height: 250px"></div>
    <div id="ad-with-button" class="ad-slot" style="min-height: 90px"><button>Close</button></div></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

test("an ad placeholder found before activate collapses on activate", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="slot" class="ad-unit" style="min-height: 250px"></div></body>`);
  withLayout(w);
  const c = w.SieveCollapse.watch({ frameGraceMs: 10 });
  await tick(30);
  assert.deepEqual(collapsed(w), []);
  c.activate();
  assert.deepEqual(collapsed(w), ["slot"]);
});

test("ad placeholders added after page load are judged too", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="feed"></div></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const slot = w.document.createElement("div");
  slot.id = "div-gpt-ad-1234";
  slot.style.minHeight = "250px";
  w.document.getElementById("feed").appendChild(slot);
  await tick(40);
  assert.deepEqual(collapsed(w), ["feed", "div-gpt-ad-1234"]);
});

// From techradar.com: lazy hero images carry an anti-adblock class (`block-image-ads`) that a
// filter rule removes later. Neither the images nor a container holding one still loading count.
test("images marked with an ad class, and placeholders holding a loading image, are kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="card"><img id="hero" class="hero-image block-image-ads" loading="lazy" src="https://cdn.example/hero.jpg" style="height: 200px"></div>
    <div id="slot" class="ad-slot" style="min-height: 250px"><img id="lazy" loading="lazy" src="https://cdn.example/promo.jpg"></div>
    <div id="cleaned" class="block-image-ads" style="min-height: 250px"></div></body>`);
  withLayout(w);
  Object.defineProperty(w.document.getElementById("hero"), "complete", { value: false });
  Object.defineProperty(w.document.getElementById("lazy"), "complete", { value: false });
  w.SieveCollapse.watch({ frameGraceMs: 20 }).activate();
  await tick(5);
  w.document.getElementById("cleaned").className = "";  // the filter rule strips the class
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

test("an 'Advertising' link, or a slot holding one, is kept; dfp and data-module slots are found", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <footer><a id="link" class="footer-advertising" href="/advertise" style="min-height: 40px">Advertising</a></footer>
    <div id="links" class="ad-links" style="min-height: 40px"><a href="/advertise">Advertising</a></div>
    <div id="dfp-top" style="min-height: 90px"></div>
    <div id="module" data-module="ads" style="min-height: 90px"></div></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  await tick(40);
  assert.deepEqual(collapsed(w), ["dfp-top", "module"]);
});

test("an image that loads before activate is not collapsed on activate", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  fail(w, "ad");
  await tick();
  w.document.getElementById("ad").dispatchEvent(new w.Event("load"));  // a fallback loaded
  c.activate();
  assert.deepEqual(collapsed(w), []);
});

test("a heading or paragraph whose text is 'Advertising' is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <h1 id="advertising" style="min-height: 40px">Advertising</h1>
    <p class="ad-note" style="min-height: 30px">Ads</p></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

test("images are not collapsed once the timing buffer is full", async () => {
  const w = await load(PAGE);
  w.performance.getEntriesByType = () => new Array(250).fill({});  // a long page filled it
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("an ad-marked container holding a frame that can't be seen into is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="preview" class="ad-preview" style="min-height: 250px"><iframe id="f" sandbox srcdoc="<p>Creative</p>" style="height: 250px"></iframe></div></body>`);
  withLayout(w);
  Object.defineProperty(w.document.getElementById("f"), "contentDocument", { value: null });
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

test("an ad-marked container holding a visible audio player is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="promo" class="sponsored-ad" style="min-height: 90px"><audio id="player" controls src="https://site.example/episode.mp3" style="height: 54px"></audio></div></body>`);
  withLayout(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});
