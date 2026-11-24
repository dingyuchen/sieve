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
  // jsdom can't compute ::before / ::after styles; `w.pseudoContent` (id → content) stands in.
  const computed = w.getComputedStyle.bind(w);
  w.pseudoContent = {};
  w.getComputedStyle = (el, pseudo) => (pseudo ? { content: w.pseudoContent[el.id] || "none" } : computed(el));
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

test("an image that recovers before activate is not collapsed on activate", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  const img = w.document.getElementById("ad");
  fail(w, "ad");
  await tick();
  Object.defineProperty(img, "naturalWidth", { value: 300 });  // a retry succeeded
  img.dispatchEvent(new w.Event("load"));
  c.activate();
  assert.deepEqual(collapsed(w), []);
});

test("a wrapper hidden for one image is shown again when another image in it loads", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="wrap"><img id="a" src="https://ads.example/a.png"><img id="b" src="https://ads.example/b.png"></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  fail(w, "b");
  await tick();
  assert.deepEqual(collapsed(w), ["wrap", "a", "b"]);
  w.document.getElementById("a").dispatchEvent(new w.Event("load"));
  assert.deepEqual(collapsed(w), ["b"]);
});

test("a collapsed wrapper is shown again when the page adds content to it", async () => {
  const w = await load(PAGE);
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  w.document.getElementById("inner").appendChild(w.document.createTextNode("Late content"));
  await tick();
  assert.deepEqual(collapsed(w), ["link", "ad"]);
  w.document.getElementById("inner").appendChild(w.document.createElement("script"));
  await tick();
  assert.deepEqual(collapsed(w), ["link", "ad"]);
});

test("stop restores collapsed elements the page had detached", async () => {
  const w = await load(PAGE);
  const c = w.SieveCollapse.watch();
  c.activate();
  fail(w, "ad");
  await tick();
  const outer = w.document.getElementById("outer");
  outer.remove();
  c.stop();
  w.document.body.appendChild(outer);
  assert.deepEqual(collapsed(w), []);
  assert.equal(outer.style.display, "");
});

test("a collapsed wrapper is shown again when the page reveals a fallback or fills in text", async () => {
  const html = `<!doctype html><head><style>.off { display: none; }</style></head><body><p>Text</p>
    <div id="w1"><img id="a" src="https://ads.example/a.png"><span id="fallback" class="off">Image unavailable</span></div>
    <div id="w2"><img id="b" src="https://ads.example/b.png"> </div></body>`;
  const w = await load(html);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  fail(w, "b");
  await tick();
  assert.deepEqual(collapsed(w), ["w1", "a", "w2", "b"]);
  w.document.getElementById("fallback").classList.remove("off");
  w.document.getElementById("w2").lastChild.data = "Loading…";
  await tick();
  assert.deepEqual(collapsed(w), ["a", "b"]);
});

test("a collapsed image that loads a new source while detached is shown again", async () => {
  const w = await load(PAGE);
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  const img = w.document.getElementById("ad");
  const outer = w.document.getElementById("outer");
  outer.remove();
  img.src = "https://site.example/house-ad.png";
  img.dispatchEvent(new w.Event("load"));  // fires while detached, so the document never sees it
  w.document.getElementById("article").appendChild(outer);
  assert.deepEqual(collapsed(w), []);
});

test("a lazy frame is judged only after it comes into view", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const observed = new Set();
  let callback = null;
  w.IntersectionObserver = class {
    constructor(cb) { callback = cb; }
    observe(el) { observed.add(el); }
    unobserve(el) { observed.delete(el); }
    disconnect() { observed.clear(); }
  };
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const add = (id) => {
    const f = w.document.createElement("iframe");
    f.id = id;
    f.setAttribute("loading", "lazy");
    f.src = `https://example.org/${id}`;
    Object.defineProperty(f, "contentWindow", { value: { location: { href: "about:blank" } } });
    w.document.body.appendChild(f);
    return f;
  };
  // jsdom fires load for every frame; WebKit never does for a blocked one, so swallow it.
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  const blocked = add("blocked");
  const slow = add("slow");
  await tick(40);
  assert.deepEqual(collapsed(w), []);  // off screen: not judged yet
  assert.equal(observed.size, 2);

  callback([blocked, slow].map((target) => ({ target, isIntersecting: true })));
  await tick();
  slow.dispatchEvent(new w.CustomEvent("load"));  // loads within the grace period
  await tick(40);
  assert.deepEqual(collapsed(w), ["blocked"]);
  assert.equal(observed.size, 0);
});

test("a collapsed image whose replacement source fails in the ordinary way is shown again", async () => {
  const w = await load(PAGE, { timed: ["https://site.example/missing.png"] });
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), ["outer", "inner", "link", "ad"]);
  w.document.getElementById("ad").src = "https://site.example/missing.png";  // a 404
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("a collapsed wrapper is shown again when an ancestor class reveals a fallback", async () => {
  const html = `<!doctype html><head><style>.fallback { display: none; } .show .fallback { display: block; }</style></head>
    <body><p>Text</p><section id="sec"><div id="wrap"><img id="a" src="https://ads.example/a.png"><span class="fallback">Image unavailable</span></div></section></body>`;
  const w = await load(html);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["sec", "wrap", "a"]);
  w.document.body.classList.add("show");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a lazy frame reinserted with a new source is judged again only once in view", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const observed = new Set();
  let callback = null;
  w.IntersectionObserver = class {
    constructor(cb) { callback = cb; }
    observe(el) { observed.add(el); }
    unobserve(el) { observed.delete(el); }
    disconnect() { observed.clear(); }
  };
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 20 }).activate();
  const frame = w.document.createElement("iframe");
  frame.id = "frame";
  frame.setAttribute("loading", "lazy");
  frame.src = "https://example.org/first";
  Object.defineProperty(frame, "contentWindow", { value: { location: { href: "about:blank" } } });
  w.document.body.appendChild(frame);
  await tick(30);
  callback([{ target: frame, isIntersecting: true }]);  // in view: its grace timer starts
  frame.remove();
  await tick();
  frame.src = "https://example.org/second";
  w.document.body.appendChild(frame);  // back, but off screen
  await tick(60);
  assert.deepEqual(collapsed(w), []);
  assert.equal(observed.has(frame), true);
});

function fakeIntersectionObserver(w) {
  const io = { observed: new Set(), callback: null };
  w.IntersectionObserver = class {
    constructor(cb) { io.callback = cb; }
    observe(el) { io.observed.add(el); }
    unobserve(el) { io.observed.delete(el); }
    disconnect() { io.observed.clear(); }
  };
  return io;
}

function blankFrame(w, id, src, attrs = {}) {
  const f = w.document.createElement("iframe");
  f.id = id;
  for (const [k, v] of Object.entries(attrs)) f.setAttribute(k, v);
  f.src = src;
  Object.defineProperty(f, "contentWindow", { value: { location: { href: "about:blank" } } });
  return f;
}

test("a frame verdict queued before activate is void once the page gives the frame a new source", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  const c = w.SieveCollapse.watch({ frameGraceMs: 10 });
  const frame = blankFrame(w, "frame", "https://ads.example/frame.html");
  w.document.body.appendChild(frame);
  await tick(30);  // judged blocked and queued while the rules are pending
  frame.setAttribute("loading", "lazy");
  frame.src = "https://site.example/fallback.html";
  await tick();
  c.activate();
  assert.deepEqual(collapsed(w), []);
});

test("a collapsed lazy frame given a new source is shown so it can come into view", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const io = fakeIntersectionObserver(w);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = blankFrame(w, "frame", "https://ads.example/frame.html", { loading: "lazy" });
  w.document.body.appendChild(frame);
  await tick(30);
  io.callback([{ target: frame, isIntersecting: true }]);
  await tick(30);
  assert.deepEqual(collapsed(w), ["frame"]);
  frame.src = "https://site.example/fallback.html";
  await tick();
  assert.deepEqual(collapsed(w), []);
  await tick(30);  // after the grace period it waits to come into view again
  assert.deepEqual(collapsed(w), []);
  assert.equal(io.observed.has(frame), true);
});

test("restoring keeps a display value the page set while the element was hidden", async () => {
  const w = await load(PAGE);
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  const outer = w.document.getElementById("outer");
  outer.style.display = "grid";
  await tick();
  w.document.getElementById("ad").dispatchEvent(new w.Event("load"));
  assert.equal(outer.style.display, "grid");
  assert.equal(w.document.getElementById("ad").style.display, "");
});

test("wrapper collapsing stops at custom elements and shadow hosts", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d1"><ad-card id="card"><img id="a" src="https://ads.example/a.png"></ad-card></div>
    <div id="d2"><div id="host"><img id="b" src="https://ads.example/b.png"></div></div></body>`);
  w.document.getElementById("host").attachShadow({ mode: "open" }).innerHTML = "<button>Close</button><slot></slot>";
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  fail(w, "b");
  await tick();
  assert.deepEqual(collapsed(w), ["a", "b"]);
});

test("an image whose timing entry is past Safari's buffer is still recognised as a 404", async () => {
  const w = await load(PAGE);  // the buffer has no entries at all, as when it is full
  const queued = [{ name: "https://site.example/missing.png", initiatorType: "img" }];
  let deliver = null;
  w.PerformanceObserver = class {
    constructor(cb) { deliver = cb; }
    observe() {}
    disconnect() {}
    takeRecords() { return queued.splice(0); }
  };
  w.SieveCollapse.watch().activate();
  fail(w, "broken");  // its entry is queued, not delivered yet
  fail(w, "ad");      // blocked: no entry anywhere
  await tick();
  assert.deepEqual(collapsed(w), ["outer", "inner", "link", "ad"]);
  assert.equal(typeof deliver, "function");
});

test("a wrapper with ::before or ::after content is kept", async () => {
  const w = await load(PAGE);
  w.pseudoContent.link = '"\\25B6"';  // a play icon on the link
  w.SieveCollapse.watch().activate();
  fail(w, "ad");
  await tick();
  assert.deepEqual(collapsed(w), ["ad"]);
});

test("a 404 whose URL has a fragment is recognised by its timing entry", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="wrap"><img id="icon" src="https://site.example/missing.svg#play" alt="Play"></div></body>`,
    { timed: ["https://site.example/missing.svg"] });
  w.SieveCollapse.watch().activate();
  fail(w, "icon");
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("a collapsed lazy image given a new source is shown so it can load", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="w1"><img id="a" loading="lazy" src="https://ads.example/a.png"></div>
    <div id="w2"><picture id="pic"><source id="s" srcset="https://ads.example/b.webp"><img id="b" loading="lazy" src="https://ads.example/b.png"></picture></div>
    <div id="w3"><img id="c" src="https://ads.example/c.png"></div></body>`);
  w.SieveCollapse.watch().activate();
  for (const id of ["a", "b", "c"]) fail(w, id);
  await tick();
  assert.deepEqual(collapsed(w), ["w1", "a", "w2", "pic", "b", "w3", "c"]);
  w.document.getElementById("a").src = "https://site.example/a.png";
  w.document.getElementById("s").srcset = "https://site.example/b.webp";
  w.document.getElementById("c").src = "https://site.example/c.png";  // not lazy: loads while hidden
  await tick();
  assert.deepEqual(collapsed(w), ["w3", "c"]);
});

test("a sandboxed frame whose blank document can't be read collapses only if it never loads", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const add = (id) => {
    const f = w.document.createElement("iframe");
    f.id = id;
    f.setAttribute("sandbox", "allow-scripts");
    f.src = `https://example.org/${id}`;
    Object.defineProperty(f, "contentWindow", { get() { throw new w.DOMException("Blocked", "SecurityError"); } });
    w.document.body.appendChild(f);
    return f;
  };
  add("blocked");
  const loaded = add("loaded");
  await tick();
  loaded.dispatchEvent(new w.Event("load"));
  await tick(40);
  assert.deepEqual(collapsed(w), ["blocked"]);
});

test("a collapsed lazy image recycled with a new source while detached is shown again", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><ul id="list"><li id="row"><img id="a" loading="lazy" src="https://ads.example/a.png"></li></ul></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["list", "row", "a"]);
  const row = w.document.getElementById("row");
  const img = w.document.getElementById("a");
  row.remove();
  await tick();  // the removal is observed first
  img.src = "https://site.example/photo.png";
  w.document.getElementById("list").appendChild(row);
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("a wrapper with a background image is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="outer"><a id="link" style="background-image: url(https://site.example/placeholder.png)"><img id="a" src="https://ads.example/a.png"></a></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a collapsed lazy <picture> is shown again when the page replaces its <source>", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="wrap"><picture id="pic"><source id="s" srcset="https://ads.example/a.webp"><img id="a" loading="lazy" src="https://ads.example/a.png"></picture></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["wrap", "pic", "a"]);
  const replacement = w.document.createElement("source");
  replacement.srcset = "https://site.example/a.webp";
  w.document.getElementById("s").replaceWith(replacement);
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("wrappers still hidden stay watched after another wrapper is shown again", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="w1"><img id="a" src="https://ads.example/a.png"></div>
    <div id="w2"><img id="b" src="https://ads.example/b.png"></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  fail(w, "b");
  await tick();
  assert.deepEqual(collapsed(w), ["w1", "a", "w2", "b"]);
  w.document.getElementById("a").dispatchEvent(new w.Event("load"));  // w1 shown: registrations rebuilt
  await tick();
  assert.deepEqual(collapsed(w), ["w2", "b"]);
  w.document.getElementById("w2").append("Late content");
  await tick();
  assert.deepEqual(collapsed(w), ["b"]);
});

test("a collapsed wrapper the page moves is watched under its new ancestors", async () => {
  const html = `<!doctype html><head><style>.fallback { display: none; } .show .fallback { display: block; }</style></head>
    <body><p>Text</p><section id="old"><p>Old</p><div id="slot"><img id="a" src="https://ads.example/a.png"><span class="fallback">Unavailable</span></div></section>
    <section id="new"><p>New</p></section></body>`;
  const w = await load(html);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["slot", "a"]);
  w.document.getElementById("new").appendChild(w.document.getElementById("slot"));
  await tick();
  w.document.getElementById("new").classList.add("show");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a collapsed image recycled with a source that 404s while detached is shown again", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><ul id="list"><li><p>Caption</p><div id="card"><img id="a" src="https://ads.example/a.png"></div></li></ul></body>`,
    { timed: ["https://site.example/gone.png"] });
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["card", "a"]);
  const card = w.document.getElementById("card");
  const img = w.document.getElementById("a");
  card.remove();
  img.src = "https://site.example/gone.png";
  img.dispatchEvent(new w.Event("error"));  // fires while detached: the document never sees it
  await tick();
  w.document.querySelector("li").appendChild(card);
  await tick();
  assert.deepEqual(collapsed(w), []);
});

test("an intersection entry queued for a frame's earlier source is ignored", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const io = fakeIntersectionObserver(w);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = blankFrame(w, "frame", "https://example.org/first", { loading: "lazy" });
  w.document.body.appendChild(frame);
  await tick(30);
  assert.equal(io.observed.has(frame), true);
  frame.src = "https://example.org/second";  // recycled for an off-screen item
  await tick();
  io.callback([{ target: frame, isIntersecting: true }]);  // queued while it showed the first
  await tick(60);
  assert.deepEqual(collapsed(w), []);
  assert.equal(io.observed.has(frame), true);  // waits to come into view again
});

test("wrapper collapsing stops at controls such as an icon-only button", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d1"><button id="share"><img id="a" src="https://ads.example/share.png"></button></div>
    <div id="d2"><span id="fav" role="button"><img id="b" src="https://ads.example/fav.png"></span></div>
    <div id="d3"><a id="labelled" href="/x" aria-label="Profile"><img id="c" src="https://ads.example/c.png"></a></div>
    <div id="d4"><a id="ad" href="https://ads.example/click"><img id="d" src="https://ads.example/d.png"></a></div></body>`);
  w.SieveCollapse.watch().activate();
  for (const id of ["a", "b", "c", "d"]) fail(w, id);
  await tick();
  assert.deepEqual(collapsed(w), ["a", "b", "c", "d4", "ad", "d"]);
});

test("a collapsed wrapper removed and put back is watched under its ancestors again", async () => {
  const html = `<!doctype html><head><style>.fallback { display: none; } .show .fallback { display: block; }</style></head>
    <body><p>Text</p><section id="sec"><p>Feed</p><div id="slot"><img id="a" src="https://ads.example/a.png"><span class="fallback">Unavailable</span></div></section></body>`;
  const w = await load(html);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  const slot = w.document.getElementById("slot");
  slot.remove();
  await tick();
  w.document.getElementById("sec").appendChild(slot);
  await tick();
  w.document.getElementById("sec").classList.add("show");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a blocked fallback image inside a <video> does not hide the video", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="player"><video id="v" controls><source src="https://site.example/clip.mp4"><img id="a" src="https://ads.example/poster.png"></video></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a lazy frame switched to eager loading is judged without waiting to come into view", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const io = fakeIntersectionObserver(w);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = blankFrame(w, "frame", "https://ads.example/frame.html", { loading: "lazy" });
  w.document.body.appendChild(frame);
  await tick(30);
  assert.deepEqual(collapsed(w), []);
  frame.setAttribute("loading", "eager");
  await tick(40);
  assert.deepEqual(collapsed(w), ["frame"]);
  assert.equal(io.observed.has(frame), false);
});

test("an intersection entry older than the current observation is ignored", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const io = fakeIntersectionObserver(w);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = blankFrame(w, "frame", "https://example.org/first", { loading: "lazy" });
  w.document.body.appendChild(frame);
  await tick(30);
  const earlier = w.performance.now() - 1000;  // from an observation of its earlier source
  frame.src = "https://example.org/second";
  await tick(30);  // observed again for the new source
  assert.equal(io.observed.has(frame), true);
  io.callback([{ target: frame, isIntersecting: true, time: earlier }]);
  await tick(40);
  assert.deepEqual(collapsed(w), []);
  assert.equal(io.observed.has(frame), true);
});

test("nothing is collapsed inside an editor, and focusable custom links are kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d1"><div id="editor" contenteditable="true"><img id="a" src="https://ads.example/a.png"></div></div>
    <div id="d2"><span id="link" role="link" tabindex="0"><img id="b" src="https://ads.example/b.png"></span></div>
    <div id="d3"><div id="tile" tabindex="0"><img id="c" src="https://ads.example/c.png"></div></div></body>`);
  w.SieveCollapse.watch().activate();
  for (const id of ["a", "b", "c"]) fail(w, id);
  await tick();
  assert.deepEqual(collapsed(w), ["b", "c"]);
});

test("wrapper collapsing stops at <dialog>, and nothing collapses in designMode", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d1"><dialog id="preview" open><img id="a" src="https://ads.example/a.png"></dialog></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);

  const w2 = await load(`<!doctype html><body><p>Text</p><div id="d"><img id="b" src="https://ads.example/b.png"></div></body>`);
  w2.document.designMode = "on";
  w2.SieveCollapse.watch().activate();
  fail(w2, "b");
  await tick();
  assert.deepEqual(collapsed(w2), []);
});

test("a collapsed lazy frame reused for srcdoc or a blob: URL is shown again", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  const io = fakeIntersectionObserver(w);
  w.addEventListener("load", (e) => { if (e.isTrusted && e.target !== w.document) e.stopImmediatePropagation(); }, true);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frames = ["one", "two"].map((id) => {
    const f = blankFrame(w, id, `https://ads.example/${id}`, { loading: "lazy" });
    w.document.body.appendChild(f);
    return f;
  });
  await tick(30);
  io.callback(frames.map((target) => ({ target, isIntersecting: true })));
  await tick(30);
  assert.deepEqual(collapsed(w), ["one", "two"]);
  frames[0].setAttribute("srcdoc", "<p>Preview</p>");
  frames[1].src = "blob:https://site.example/1234";
  await tick(30);
  assert.deepEqual(collapsed(w), []);
});

test("switching a loaded sandboxed frame to eager loading leaves it alone", async () => {
  const w = await load(`<!doctype html><body><p>Text</p></body>`);
  fakeIntersectionObserver(w);
  w.SieveCollapse.watch({ frameGraceMs: 10 }).activate();
  const frame = w.document.createElement("iframe");
  frame.id = "embed";
  frame.setAttribute("sandbox", "allow-scripts");
  frame.setAttribute("loading", "lazy");
  frame.src = "https://video.example/embed";
  Object.defineProperty(frame, "contentWindow", { get() { throw new w.DOMException("Blocked", "SecurityError"); } });
  w.document.body.appendChild(frame);
  await tick();
  frame.dispatchEvent(new w.Event("load"));  // it loaded
  frame.setAttribute("loading", "eager");
  await tick(40);
  assert.deepEqual(collapsed(w), []);
});

test("a control whose role lists fallbacks is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d"><span id="toggle" role="switch checkbox"><img id="a" src="https://ads.example/a.png"></span></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a wrapper that draws a logo with a CSS mask is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="d"><a id="logo" href="/"><img id="a" src="https://ads.example/a.png"></a></div></body>`);
  const computed = w.getComputedStyle;
  w.getComputedStyle = (el, pseudo) => {
    const style = computed(el, pseudo);
    return el.id === "logo" && !pseudo ? { display: style.display, webkitMaskImage: "url(\"logo.svg\")" } : style;
  };
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});

test("a wrapper holding a closed dialog or popover is kept", async () => {
  const w = await load(`<!doctype html><body><p>Text</p>
    <div id="w1"><img id="a" src="https://ads.example/a.png"><dialog id="lightbox"><p>Zoom</p></dialog></div>
    <div id="w2"><img id="b" src="https://ads.example/b.png"><div hidden><div id="menu" popover>Menu</div></div></div></body>`);
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  fail(w, "b");
  await tick();
  assert.deepEqual(collapsed(w), ["a", "b"]);
});

test("wrapper collapsing stops at a closed shadow root the extension API reveals", async () => {
  const w = await load(`<!doctype html><body><p>Text</p><div id="d"><div id="widget"><img id="a" src="https://ads.example/a.png"></div></div></body>`);
  const widget = w.document.getElementById("widget");
  widget.attachShadow({ mode: "closed" });
  w.browser = { dom: { openOrClosedShadowRoot: (el) => (el === widget ? {} : null) } };
  w.SieveCollapse.watch().activate();
  fail(w, "a");
  await tick();
  assert.deepEqual(collapsed(w), ["a"]);
});
