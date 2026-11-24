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
  const VISIBILITY_ATTRIBUTES = ["class", "style", "hidden"];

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
    const saved = new WeakMap();      // hidden element → its own inline display value
    const hiddenRefs = new Set();     // WeakRefs to hidden elements, so stop() reaches detached ones
    const refOf = new WeakMap();      // hidden element → its entry in hiddenRefs
    const wrapperChild = new WeakMap(); // hidden wrapper → the child it was hidden around
    const collapsed = new WeakMap();  // blocked element → elements hidden because of it
    const pendingFrames = new Set();  // frames with a web URL that have not fired load
    const lazySeen = new WeakSet();   // lazy frames that came into view since they were tracked
    const frameGen = new WeakMap();   // frame → generation, bumped each time it is (re)tracked
    let state = "waiting";            // waiting → active | stopped
    let queue = new Map();            // blocked element → recheck, while waiting for activate()
    let pageLoaded = false;
    let lazyObserver = null;
    let wrapperObserver = null;
    let ancestorObserver = null;
    let mutations = null;

    function hide(el) {
      if (saved.has(el)) return;
      saved.set(el, [el.style.getPropertyValue("display"), el.style.getPropertyPriority("display")]);
      if (typeof WeakRef === "function") {
        const ref = new WeakRef(el);
        refOf.set(el, ref);
        hiddenRefs.add(ref);
        // Drop entries for hidden elements the page has discarded and the engine collected.
        if (hiddenRefs.size % 256 === 0) for (const r of hiddenRefs) if (!r.deref()) hiddenRefs.delete(r);
      }
      el.style.setProperty("display", "none", "important");
      el.setAttribute("data-sieve-collapsed", "");
    }

    function show(el) {
      if (!saved.has(el)) return;  // never hidden, or already shown
      const [value, priority] = saved.get(el);
      if (value) el.style.setProperty("display", value, priority);
      else el.style.removeProperty("display");
      el.removeAttribute("data-sieve-collapsed");
      saved.delete(el);
      hiddenRefs.delete(refOf.get(el));
      refOf.delete(el);
      wrapperChild.delete(el);
    }

    // Shows every wrapper hidden around `node`, including ones another blocked element hid.
    function showWrappersAround(node) {
      for (let el = node.parentElement; el; el = el.parentElement) {
        if (wrapperChild.has(el)) show(el);
      }
    }

    // `recheck` confirms the element is still blocked when it was found before activate().
    function collapse(el, recheck) {
      if (state === "stopped" || !el.isConnected || collapsed.has(el)) return;
      if (state === "waiting") { queue.set(el, recheck); return; }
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
      for (let i = 1; i < chain.length; i++) watchWrapper(chain[i], chain[i - 1]);
      // A detached image can load a new source; the document never sees that load.
      if (el instanceof HTMLImageElement) el.addEventListener("load", onElementLoad);
      collapsed.set(el, chain);
    }

    function restore(el) {
      queue.delete(el);
      const chain = collapsed.get(el);
      if (!chain) return;
      collapsed.delete(el);
      el.removeEventListener("load", onElementLoad);
      chain.forEach(show);
      showWrappersAround(el);
    }

    const onElementLoad = (event) => restore(event.currentTarget);

    // A wrapper stays hidden only while it holds nothing visible besides the blocked element,
    // so watch for the page adding or revealing content in it.
    function watchWrapper(wrapper, child) {
      wrapperChild.set(wrapper, child);
      wrapperObserver ||= new MutationObserver(onWrapperMutations);
      wrapperObserver.observe(wrapper, {
        childList: true, subtree: true, characterData: true,
        attributes: true, attributeFilter: VISIBILITY_ATTRIBUTES,
      });
      // A class on an ancestor can reveal content inside too (`.show .fallback`). A separate
      // observer, so it cannot narrow the subtree options of a wrapper that is an ancestor.
      ancestorObserver ||= new MutationObserver(onAncestorMutations);
      for (let el = wrapper.parentElement; el; el = el.parentElement) {
        ancestorObserver.observe(el, { attributes: true, attributeFilter: VISIBILITY_ATTRIBUTES });
      }
    }

    function recheckWrapper(el, checked) {
      if (!wrapperChild.has(el) || checked.has(el)) return;
      checked.add(el);
      if (!onlyHolds(el, wrapperChild.get(el))) { show(el); showWrappersAround(el); }
    }

    function onWrapperMutations(records) {
      const checked = new Set();
      for (const record of records) {
        const start = record.target.nodeType === 1 ? record.target : record.target.parentElement;
        for (let el = start; el; el = el.parentElement) recheckWrapper(el, checked);
      }
    }

    function onAncestorMutations(records) {
      const checked = new Set();
      const targets = new Set(records.map((record) => record.target));
      for (const target of targets) {
        target.querySelectorAll("[data-sieve-collapsed]").forEach((el) => recheckWrapper(el, checked));
      }
    }

    function forgetFrame(frame) {
      pendingFrames.delete(frame);
      lazySeen.delete(frame);
      if (lazyObserver) lazyObserver.unobserve(frame);
    }

    const frameStillBlocked = (frame) => () => pendingFrames.has(frame) && frameLooksBlocked(frame);

    // `gen` is the generation a timer was set for; a frame tracked again since then (new src,
    // or removed and reinserted) has its own timer, so the stale one does nothing.
    function checkFrame(frame, gen = frameGen.get(frame)) {
      if (!pendingFrames.has(frame) || gen !== frameGen.get(frame)) return;
      if (!frame.isConnected) { forgetFrame(frame); return; }
      // A lazy frame below the fold has not been asked to load yet; judge it once it is in view.
      if ((frame.getAttribute("loading") || "").toLowerCase() === "lazy" && !lazySeen.has(frame)) {
        if (typeof IntersectionObserver !== "function") return;
        lazyObserver ||= new IntersectionObserver((entries) => {
          for (const entry of entries) {
            if (!entry.isIntersecting) continue;
            const frame = entry.target;
            const seenGen = frameGen.get(frame);
            lazyObserver.unobserve(frame);
            lazySeen.add(frame);
            setTimeout(() => checkFrame(frame, seenGen), graceMs);
          }
        });
        lazyObserver.observe(frame);
        return;
      }
      if (frameLooksBlocked(frame)) collapse(frame, frameStillBlocked(frame));
    }

    function trackFrame(frame) {
      if (!isWebURL(frame.src)) return;
      const gen = (frameGen.get(frame) || 0) + 1;
      frameGen.set(frame, gen);
      forgetFrame(frame);  // a new navigation: forget whether a lazy frame was in view
      pendingFrames.add(frame);
      // Before page load there is no need for a timer: window load waits for every frame
      // that is going to load, so whatever is still blank at that point was blocked.
      // After page load, a frame still blank after the grace period is treated as blocked.
      // WebKit shows no difference between a blocked frame and a slow one (same about:blank,
      // readyState and timing), so a legitimate frame slower than that is hidden until its
      // load event shows it again. Ad scripts add most ad frames after load, so these count.
      if (pageLoaded) setTimeout(() => checkFrame(frame, gen), graceMs);
    }

    function trackFramesIn(node) {
      if (node.nodeType !== 1) return;
      if (node.tagName === "IFRAME") trackFrame(node);
      else if (node.firstElementChild) node.querySelectorAll("iframe").forEach(trackFrame);
    }

    function onMutations(records) {
      let removed = false;
      for (const record of records) {
        if (record.type === "attributes") {
          if (record.target.tagName === "IFRAME") trackFrame(record.target);
          continue;
        }
        record.addedNodes.forEach(trackFramesIn);
        if (record.removedNodes.length) removed = true;
      }
      if (removed) for (const frame of pendingFrames) if (!frame.isConnected) forgetFrame(frame);
    }

    function onError(event) {
      const img = event.target;
      if (!(img instanceof HTMLImageElement)) return;
      const url = img.currentSrc || img.src;
      if (!isWebURL(url)) return;
      const stillBlocked = () => imageWasBlocked(img, url);
      // Wait for the page's own onerror handler, which may swap in a fallback image.
      setTimeout(() => {
        if (stillBlocked()) collapse(img, stillBlocked);
        // The page gave a collapsed image a new source, which failed in the ordinary way (it
        // reached the network): show it like any other broken image.
        else if ((img.currentSrc || img.src) === url) restore(img);
      }, 0);
    }

    function onLoad(event) {
      const el = event.target;
      if (el instanceof HTMLIFrameElement) forgetFrame(el);
      if (el instanceof HTMLImageElement || el instanceof HTMLIFrameElement) restore(el);
    }

    function onPageLoad() {
      pageLoaded = true;
      for (const frame of pendingFrames) checkFrame(frame);
    }

    document.addEventListener("error", onError, true);
    document.addEventListener("load", onLoad, true);
    mutations = new MutationObserver(onMutations);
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
      // Start collapsing, including anything found while waiting for the page's rules that is
      // still blocked now.
      activate() {
        if (state !== "waiting") return;
        state = "active";
        const found = queue;
        queue = new Map();
        for (const [el, recheck] of found) if (recheck()) collapse(el, recheck);
      },
      // Undo everything and stop watching (for example on an allowlisted site).
      stop() {
        state = "stopped";
        queue = new Map();
        document.removeEventListener("error", onError, true);
        document.removeEventListener("load", onLoad, true);
        window.removeEventListener("load", onPageLoad);
        mutations.disconnect();
        if (lazyObserver) lazyObserver.disconnect();
        if (wrapperObserver) wrapperObserver.disconnect();
        if (ancestorObserver) ancestorObserver.disconnect();
        pendingFrames.clear();
        for (const ref of hiddenRefs) { const el = ref.deref(); if (el) show(el); }
        hiddenRefs.clear();
      },
    };
  }

  return { watch };
})();

if (typeof module !== "undefined") module.exports = SieveCollapse;
