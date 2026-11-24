// Collapses elements whose content was blocked, so a blocked ad does not leave an empty box.
// Safari content blockers (and the DNS tunnel) stop the request, but the <img> or <iframe>
// keeps its width and height. WebKit leaves two reliable traces that this script looks for:
//   - A blocked image fires `error` and never gets a Resource Timing entry. A 404 does get
//     one, so ordinary broken images are left alone.
//   - A blocked frame never navigates. It keeps its initial about:blank document, which the
//     parent can read, and never fires `load`. A frame that loaded cross-origin throws instead.
// Runs in the content-script world (the DOM is shared with the page).

// eslint-disable-next-line no-unused-vars
const SieveCollapse = (() => {
  // How long a frame added after page load may take to start loading before it counts as blocked.
  const FRAME_GRACE_MS = 3000;
  // How many otherwise empty wrappers around a blocked element are collapsed with it.
  const MAX_WRAPPERS = 3;
  const INVISIBLE_TAGS = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "LINK", "META", "BR"]);

  const isWebURL = (url) => /^https?:/i.test(url || "");

  function imageWasBlocked(img, url) {
    if ((img.currentSrc || img.src) !== url) return false;  // the page swapped in a fallback
    if (img.naturalWidth > 0) return false;
    const perf = globalThis.performance;
    if (!perf || typeof perf.getEntriesByName !== "function") return false;
    return perf.getEntriesByName(url).length === 0;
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
      if (el instanceof HTMLImageElement || el instanceof HTMLIFrameElement) restore(el);
    }

    function onPageLoad() {
      pageLoaded = true;
      for (const frame of pendingFrames) checkFrame(frame);
    }

    document.addEventListener("error", onError, true);
    document.addEventListener("load", onLoad, true);
    mutations = new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === "attributes") { if (record.target.tagName === "IFRAME") trackFrame(record.target); }
        else record.addedNodes.forEach(trackFramesIn);
      }
    });
    mutations.observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["src"] });
    if (document.readyState === "complete") {
      pageLoaded = true;
      document.querySelectorAll("iframe").forEach(trackFrame);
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
