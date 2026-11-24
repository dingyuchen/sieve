// Collapses elements whose content was blocked, so a blocked ad does not leave an empty box.
// Safari content blockers (and the DNS tunnel) stop the request, but the <img> or <iframe>
// keeps its width and height. WebKit leaves two reliable traces that this script looks for:
//   - A blocked image fires `error` and never gets a Resource Timing entry. A 404 does get
//     one, so ordinary broken images are left alone. Once the page's timing buffer is full
//     (250 entries, which long pages like techradar.com reach), new 404s get no entry either,
//     so images are no longer collapsed.
//   - A blocked frame never navigates. It keeps its initial about:blank document, which the
//     parent can read, and never fires `load`. A frame that loaded cross-origin throws instead.
// It also collapses empty ad placeholders. Sites reserve room for an ad (a min-height, so the
// page doesn't jump when it arrives); when the ad's script is blocked, nothing ever fills it.
// Only elements marked as ad slots count, and only while they show nothing.
// Runs in the content-script world (the DOM is shared with the page).

// eslint-disable-next-line no-unused-vars
const SieveCollapse = (() => {
  // How long a frame added after page load may take to start loading before it counts as blocked.
  const FRAME_GRACE_MS = 3000;
  // How many otherwise empty wrappers around a blocked element are collapsed with it.
  const MAX_WRAPPERS = 3;
  const INVISIBLE_TAGS = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "LINK", "META", "BR"]);

  const isWebURL = (url) => /^https?:/i.test(url || "");

  const TIMING_BUFFER_SIZE = 250;
  let timingBufferFull = false;
  try {
    globalThis.performance.addEventListener("resourcetimingbufferfull", () => { timingBufferFull = true; });
  } catch (e) {
    // No event: the entry count below still tells.
  }

  function imageWasBlocked(img, url) {
    if ((img.currentSrc || img.src) !== url) return false;  // the page swapped in a fallback
    if (img.naturalWidth > 0) return false;
    const perf = globalThis.performance;
    if (!perf || typeof perf.getEntriesByName !== "function") return false;
    if (perf.getEntriesByName(url).length > 0) return false;  // it reached the network: a 404
    // With the buffer full, a 404 gets no entry either, so a missing one proves nothing.
    if (timingBufferFull) return false;
    if (typeof perf.getEntriesByType === "function" && perf.getEntriesByType("resource").length >= TIMING_BUFFER_SIZE) return false;
    return true;
  }

  function frameLooksBlocked(frame) {
    if (!isWebURL(frame.src) || frame.hasAttribute("srcdoc")) return false;
    try {
      const win = frame.contentWindow;
      return !!win && win.location.href === "about:blank";
    } catch (e) {
      return false;  // cross-origin, so it loaded something
    }
  }

  function isHidden(el) {
    if (INVISIBLE_TAGS.has(el.tagName) || el.hasAttribute("data-sieve-collapsed")) return true;
    return getComputedStyle(el).display === "none";
  }

  // True when `parent` shows nothing besides `child`: no text and no other visible element.
  function onlyHolds(parent, child) {
    for (const node of parent.childNodes) {
      if (node === child) continue;
      if (node.nodeType === 3 && node.data.trim()) return false;
      if (node.nodeType === 1 && !isHidden(node)) return false;
    }
    return true;
  }

  // --- Ad placeholders ---
  const AD_TOKENS = new Set(["ad", "ads", "advert", "adverts", "advertisement", "advertisements", "advertising",
    "adslot", "adunit", "adcontainer", "adbox", "adwrapper", "adholder", "adplaceholder", "adspace", "dfp"]);
  const AD_ATTRIBUTES = ["data-ad", "data-ad-slot", "data-ad-unit", "data-adunit", "data-ad-unit-path",
    "data-ad-client", "data-ad-type", "data-google-query-id"];
  // Cheap selector to narrow the elements isAdSlot() looks at.
  const AD_DATA_ATTRIBUTES = ["data-type", "data-widget-type", "data-module", "data-component"];
  const AD_PREFILTER = ['[id*="ad" i]', '[class*="ad" i]', '[id*="dfp" i]', '[class*="dfp" i]', '[aria-label="advertisement" i]',
    ...AD_DATA_ATTRIBUTES.flatMap((name) => [`[${name}="ad" i]`, `[${name}="ads" i]`]),
    ...AD_ATTRIBUTES.map((name) => `[${name}]`)].join(", ");
  // An "Advertisement" label (text or ::before) doesn't count as something to show.
  const AD_LABEL = /\b(advertisements?|advertising|adverts?|ads?|sponsored|anzeige|werbung|publicit[ée]|publicidad|pubblicit[àa])\b/gi;
  const FORM_CONTROLS = new Set(["BUTTON", "INPUT", "SELECT", "TEXTAREA"]);
  // A placeholder is a container. These show (or load) something themselves; a blocked image or
  // frame is collapsed by the checks above instead. A link is never one either: a footer's
  // "Advertising" link is marked like an ad slot and its only text looks like an ad label.
  const REPLACED_TAGS = new Set(["IMG", "PICTURE", "IFRAME", "VIDEO", "AUDIO", "CANVAS", "OBJECT", "EMBED", "INPUT", "SELECT", "TEXTAREA", "BUTTON", "A"]);

  const tokensOf = (s) => s.replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase().split(/[^a-z0-9]+/);
  const sized = (node, min) => { const r = node.getBoundingClientRect(); return r.width > min && r.height > min; };

  // Marked as an ad slot by its id, class, ARIA label or data attributes (`data-widget-type="ads"`).
  function isAdSlot(el) {
    if (el === document.body || el === document.documentElement || REPLACED_TAGS.has(el.tagName)) return false;
    const id = el.id || "";
    if (/^(div-gpt-ad|google_ads_)/i.test(id)) return true;
    if (el.tagName === "INS" && el.classList.contains("adsbygoogle")) return true;
    if (/^\s*advertisement\s*$/i.test(el.getAttribute("aria-label") || "")) return true;
    for (const attr of el.attributes) {
      if (AD_ATTRIBUTES.includes(attr.name)) return true;
      if (attr.name.startsWith("data-") && /^(ad|ads|advert|advertisement)$/i.test(attr.value.trim())) return true;
    }
    const cls = typeof el.className === "string" ? el.className : "";  // an SVG's is an object
    return [id, cls].some((s) => s && tokensOf(s).some((token) => AD_TOKENS.has(token)));
  }

  function textOf(el) {
    if (typeof el.innerText === "string") return el.innerText;
    let text = "";
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!INVISIBLE_TAGS.has(node.parentElement.tagName)) text += node.data + " ";
    }
    return text;
  }

  function textHeight(el) {
    const range = document.createRange();
    range.selectNodeContents(el);
    return typeof range.getBoundingClientRect === "function" ? range.getBoundingClientRect().height : Infinity;
  }

  function frameShows(frame) {
    try {
      const doc = frame.contentDocument;
      if (!doc) return true;  // sandboxed or cross-origin: it can't be seen into, not empty
      return !!doc.body && (doc.body.children.length > 0 || doc.body.textContent.trim() !== "");
    } catch (e) {
      return true;  // cross-origin: it loaded something
    }
  }

  // Whether an ad placeholder shows anything besides an "Advertisement" label.
  function placeholderHasContent(el) {
    const text = textOf(el);
    if (text.replace(AD_LABEL, "").replace(/[\s\p{P}]+/gu, "")) return true;
    // An ad label only counts as empty inside reserved space: in a 420px slot it is a small line,
    // while a heading such as <h1 id="advertising">Advertising</h1> is all text.
    if (text.trim() && textHeight(el) >= el.getBoundingClientRect().height / 2) return true;
    for (const pseudo of ["::before", "::after"]) {
      const content = getComputedStyle(el, pseudo).content;
      if (content && content !== "none" && content !== "normal" && content.replace(/["'\s]/g, "").replace(AD_LABEL, "")) return true;
    }
    for (const node of [el, ...el.querySelectorAll("*")].slice(0, 300)) {
      if (node !== el && (INVISIBLE_TAGS.has(node.tagName) || node.hasAttribute("data-sieve-collapsed"))) continue;
      const tag = node.localName;
      // An image or frame still loading (a lazy one below the fold, say) may show something.
      if (tag === "img") { if (!node.complete || (node.naturalWidth > 2 && sized(node, 2))) return true; continue; }
      if (tag === "iframe") { if ((isWebURL(node.src) || frameShows(node)) && sized(node, 2)) return true; continue; }
      if (["video", "audio", "canvas", "svg", "object", "embed"].includes(tag)) { if (sized(node, 16)) return true; continue; }
      if (FORM_CONTROLS.has(node.tagName)) return true;
      if (tag === "a" && node.hasAttribute("href") && node.textContent.trim()) return true;
      const style = getComputedStyle(node);
      if (style.display === "none") continue;
      for (const image of [style.backgroundImage, style.maskImage, style.webkitMaskImage]) {
        if (image && image !== "none" && sized(node, 4)) return true;
      }
    }
    return false;
  }

  function watch(options = {}) {
    const graceMs = options.frameGraceMs ?? FRAME_GRACE_MS;
    const saved = new WeakMap();      // element → its own inline display value
    const collapsed = new WeakMap();  // blocked element → elements hidden because of it
    const pendingFrames = new Set();  // frames with a web URL that have not fired load
    const lazySeen = new WeakSet();
    let state = "waiting";            // waiting → active | stopped
    let queue = [];
    let pageLoaded = false;
    let lazyObserver = null;
    let mutations = null;
    const placeholderTimers = new WeakSet();

    function hide(el) {
      if (el.hasAttribute("data-sieve-collapsed")) return;
      saved.set(el, [el.style.getPropertyValue("display"), el.style.getPropertyPriority("display")]);
      el.style.setProperty("display", "none", "important");
      el.setAttribute("data-sieve-collapsed", "");
    }

    function show(el) {
      const [value, priority] = saved.get(el) || ["", ""];
      if (value) el.style.setProperty("display", value, priority);
      else el.style.removeProperty("display");
      el.removeAttribute("data-sieve-collapsed");
      saved.delete(el);
    }

    function collapse(el) {
      if (state === "stopped" || !el.isConnected || collapsed.has(el)) return;
      if (state === "waiting") { queue.push(el); return; }
      const chain = [el];
      let node = el;
      for (let i = 0; i < MAX_WRAPPERS; i++) {
        const parent = node.parentElement;
        if (!parent || parent === document.body || parent === document.documentElement) break;
        if (!onlyHolds(parent, node)) break;
        chain.push(parent);
        node = parent;
      }
      chain.forEach(hide);
      collapsed.set(el, chain);
    }

    function restore(el) {
      const chain = collapsed.get(el);
      if (!chain) return;
      collapsed.delete(el);
      chain.forEach(show);
    }

    // Ad placeholders are judged once the page had the grace period to fill them.
    function considerPlaceholders(root) {
      if (state === "stopped" || root.nodeType !== 1) return;
      const found = root.matches(AD_PREFILTER) ? [root] : [];
      found.push(...root.querySelectorAll(AD_PREFILTER));
      for (const el of found) {
        if (placeholderTimers.has(el) || !isAdSlot(el)) continue;
        placeholderTimers.add(el);
        setTimeout(() => {
          placeholderTimers.delete(el);
          // Still marked (a filter rule may strip an ad class), shown, taking up room, showing nothing.
          if (el.isConnected && isAdSlot(el) && el.getClientRects().length > 0 && sized(el, 20) && !placeholderHasContent(el)) collapse(el);
        }, graceMs);
      }
    }

    function checkFrame(frame) {
      if (!pendingFrames.has(frame) || !frame.isConnected) return;
      // A lazy frame below the fold has not been asked to load yet; judge it once it is in view.
      if ((frame.getAttribute("loading") || "").toLowerCase() === "lazy" && !lazySeen.has(frame)) {
        if (typeof IntersectionObserver !== "function") return;
        lazyObserver ||= new IntersectionObserver((entries) => {
          for (const entry of entries) {
            if (!entry.isIntersecting) continue;
            lazyObserver.unobserve(entry.target);
            lazySeen.add(entry.target);
            setTimeout(() => checkFrame(entry.target), graceMs);
          }
        });
        lazyObserver.observe(frame);
        return;
      }
      if (frameLooksBlocked(frame)) collapse(frame);
    }

    function trackFrame(frame) {
      if (!isWebURL(frame.src)) return;
      pendingFrames.add(frame);
      // Before page load there is no need for a timer: window load waits for every frame
      // that is going to load, so whatever is still blank at that point was blocked.
      if (pageLoaded) setTimeout(() => checkFrame(frame), graceMs);
    }

    function trackFramesIn(node) {
      if (node.nodeType !== 1) return;
      if (node.tagName === "IFRAME") trackFrame(node);
      else if (node.firstElementChild) node.querySelectorAll("iframe").forEach(trackFrame);
    }

    function onError(event) {
      const img = event.target;
      if (!(img instanceof HTMLImageElement)) return;
      const url = img.currentSrc || img.src;
      if (!isWebURL(url)) return;
      // Wait for the page's own onerror handler, which may swap in a fallback image.
      setTimeout(() => { if (imageWasBlocked(img, url)) collapse(img); }, 0);
    }

    function onLoad(event) {
      const el = event.target;
      if (el instanceof HTMLIFrameElement) pendingFrames.delete(el);
      if (el instanceof HTMLImageElement || el instanceof HTMLIFrameElement) {
        queue = queue.filter((queued) => queued !== el);  // it loaded after all
        restore(el);
      }
    }

    function onPageLoad() {
      pageLoaded = true;
      for (const frame of pendingFrames) checkFrame(frame);
      if (document.body) considerPlaceholders(document.body);
    }

    document.addEventListener("error", onError, true);
    document.addEventListener("load", onLoad, true);
    mutations = new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === "attributes") { if (record.target.tagName === "IFRAME") trackFrame(record.target); }
        else {
          record.addedNodes.forEach(trackFramesIn);
          if (pageLoaded) record.addedNodes.forEach(considerPlaceholders);
        }
      }
    });
    mutations.observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["src"] });
    if (document.readyState === "complete") {
      pageLoaded = true;
      document.querySelectorAll("iframe").forEach(trackFrame);
      if (document.body) considerPlaceholders(document.body);
    } else {
      window.addEventListener("load", onPageLoad, { once: true });
      // Frames parsed before this script ran (rare at document_start).
      document.querySelectorAll("iframe").forEach(trackFrame);
    }

    return {
      // Start collapsing, including anything found while waiting for the page's rules.
      activate() {
        if (state !== "waiting") return;
        state = "active";
        const found = queue;
        queue = [];
        found.forEach(collapse);
      },
      // Undo everything and stop watching (for example on an allowlisted site).
      stop() {
        state = "stopped";
        queue = [];
        document.removeEventListener("error", onError, true);
        document.removeEventListener("load", onLoad, true);
        window.removeEventListener("load", onPageLoad);
        mutations.disconnect();
        if (lazyObserver) lazyObserver.disconnect();
        pendingFrames.clear();
        document.querySelectorAll("[data-sieve-collapsed]").forEach((el) => { if (saved.has(el)) show(el); });
      },
    };
  }

  return { watch };
})();

if (typeof module !== "undefined") module.exports = SieveCollapse;
