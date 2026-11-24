// Collapses elements whose content was blocked, so a blocked ad does not leave an empty box.
// Safari content blockers (and the DNS tunnel) stop the request, but the <img> or <iframe>
// keeps its width and height. WebKit leaves two reliable traces that this script looks for:
//   - A blocked image fires `error` and never gets a Resource Timing entry. A 404 does get
//     one, so ordinary broken images are left alone. Safari's timing buffer keeps only a
//     page's first entries, so a PerformanceObserver records the rest.
//   - A blocked frame never navigates. It keeps its initial about:blank document, which the
//     parent can read, and never fires `load`. A frame that loaded cross-origin throws instead.
// Runs in the content-script world (the DOM is shared with the page).
// Known limitation: elements inside shadow roots are not watched (their error events and
// mutations don't reach the document), so a blocked ad there keeps its box as before.

// eslint-disable-next-line no-unused-vars
const SieveCollapse = (() => {
  // How long a frame added after page load may take to start loading before it counts as blocked.
  const FRAME_GRACE_MS = 3000;
  // How many otherwise empty wrappers around a blocked element are collapsed with it.
  const MAX_WRAPPERS = 3;
  const INVISIBLE_TAGS = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "LINK", "META", "BR", "SOURCE", "TRACK"]);
  const VISIBILITY_ATTRIBUTES = ["class", "style", "hidden"];
  // The attributes of an image or a <picture> <source> that choose what is fetched.
  const SOURCE_ATTRIBUTES = ["srcset", "sizes", "media", "type"];
  // Frame attributes that start a new navigation or change when it happens.
  const FRAME_ATTRIBUTES = ["src", "srcdoc", "loading"];
  // Image URLs remembered from Resource Timing, beyond what Safari's own buffer keeps.
  const MAX_REMEMBERED = 5000;

  const isWebURL = (url) => /^https?:/i.test(url || "");


  // Resource Timing names leave out the fragment (`icons.svg#play` is fetched as `icons.svg`).
  const withoutFragment = (url) => url.split("#")[0];

  // Called only for frames that have not fired load since they were tracked.
  function frameLooksBlocked(frame) {
    if (!isWebURL(frame.src) || frame.hasAttribute("srcdoc")) return false;
    try {
      const win = frame.contentWindow;
      return !!win && win.location.href === "about:blank";
    } catch (e) {
      // Cross-origin, so it loaded something; unless a sandbox without allow-same-origin
      // makes even the blank document unreadable. Then not having fired load is the signal.
      const sandbox = frame.getAttribute("sandbox");
      return sandbox !== null && !/(^|\s)allow-same-origin(\s|$)/i.test(sandbox);
    }
  }

  function isHidden(el) {
    if (INVISIBLE_TAGS.has(el.tagName) || el.hasAttribute("data-sieve-collapsed")) return true;
    return getComputedStyle(el).display === "none";
  }

  const CONTROL_TAGS = new Set(["BUTTON", "SUMMARY", "LABEL", "SELECT", "TEXTAREA", "INPUT", "DETAILS"]);
  // Elements that show something of their own: media draws itself (a <video>'s fallback image
  // is not what it shows), and a hidden modal <dialog> would leave the page inert.
  const SELF_CONTAINED_TAGS = new Set(["VIDEO", "AUDIO", "OBJECT", "CANVAS", "DIALOG"]);
  const CONTROL_ROLES = /^(button|checkbox|menuitem|menuitemcheckbox|menuitemradio|option|radio|switch|tab|slider|combobox|link|textbox|searchbox|treeitem|gridcell)$/i;
  const EDITABLE = '[contenteditable]:not([contenteditable="false"])';
  const TOP_LAYER = "dialog, [popover]";

  // Native controls, interactive roles, focusable and labelled elements. A plain link is not
  // one: a link around a blocked image is the classic ad markup.
  function isControl(el) {
    // role can list fallbacks ("switch checkbox"), so any of its tokens counts.
    const roles = (el.getAttribute("role") || "").split(/\s+/);
    return CONTROL_TAGS.has(el.tagName) || roles.some((role) => CONTROL_ROLES.test(role))
      || el.hasAttribute("tabindex") || el.hasAttribute("aria-label") || el.hasAttribute("aria-labelledby");
  }

  // True when `parent` shows nothing besides `child`: no text, no other visible element, no
  // background or mask image and no ::before / ::after content (an icon on a link, say).
  function onlyHolds(parent, child) {
    // A background image is a CSS placeholder; a mask draws a shape (a logo) from the
    // wrapper's own colour.
    const style = getComputedStyle(parent);
    for (const image of [style.backgroundImage, style.maskImage, style.webkitMaskImage]) {
      if (image && image !== "none") return false;
    }
    for (const pseudo of ["::before", "::after"]) {
      const content = getComputedStyle(parent, pseudo).content;
      if (content && content !== "none" && content !== "normal") return false;
    }
    for (const node of parent.childNodes) {
      if (node === child) continue;
      if (node.nodeType === 3 && node.data.trim()) return false;
      if (node.nodeType !== 1) continue;
      if (!isHidden(node)) return false;
      // A closed dialog or popover is hidden now, but shows in the top layer once opened;
      // inside a collapsed wrapper it couldn't (and a modal one would leave the page inert).
      if (node.matches(TOP_LAYER) || node.querySelector(TOP_LAYER)) return false;
    }
    return true;
  }

  // Shadow roots, closed ones included where Safari offers the extension API for it.
  function hasShadowRoot(el) {
    if (el.shadowRoot) return true;
    try {
      const dom = typeof browser !== "undefined" ? browser.dom : undefined;
      return !!(dom && typeof dom.openOrClosedShadowRoot === "function" && dom.openOrClosedShadowRoot(el));
    } catch (e) {
      return false;
    }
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
    const collapsedSource = new WeakMap(); // collapsed image → the source that was blocked
    const frameGen = new WeakMap();   // frame → generation, bumped each time it is (re)tracked
    const observedGen = new WeakMap(); // lazy frame → the generation it is being observed for
    const observedAt = new WeakMap(); // lazy frame → when that observation started
    let state = "waiting";            // waiting → active | stopped
    let queue = new Map();            // blocked element → recheck, while waiting for activate()
    let pageLoaded = false;
    let lazyObserver = null;
    let wrapperObserver = null;
    let ancestorObserver = null;
    let mutations = null;

    // Every image request that reached the network, as Resource Timing reports it.
    const reached = new Set();
    let timingObserver = null;
    if (typeof PerformanceObserver === "function") {
      try {
        timingObserver = new PerformanceObserver((list) => remember(list.getEntries()));
        timingObserver.observe({ type: "resource", buffered: true });
      } catch (e) {
        timingObserver = null;
      }
    }

    function remember(entries) {
      for (const entry of entries) {
        if (entry.initiatorType !== "img") continue;
        const name = withoutFragment(entry.name);
        reached.delete(name);
        reached.add(name);
        if (reached.size > MAX_REMEMBERED) reached.delete(reached.values().next().value);
      }
    }

    function reachedNetwork(fullURL) {
      const url = withoutFragment(fullURL);
      const perf = globalThis.performance;
      if (perf && typeof perf.getEntriesByName === "function" && perf.getEntriesByName(url).length) return true;
      if (!timingObserver) return false;
      remember(timingObserver.takeRecords());  // entries queued but not yet delivered
      return reached.has(url);
    }

    function imageWasBlocked(img, url) {
      if ((img.currentSrc || img.src) !== url) return false;  // the page swapped in a fallback
      if (img.naturalWidth > 0) return false;
      return !reachedNetwork(url);
    }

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
      // Put back the page's value only if ours is still in place: the page may have set its
      // own display since, and that one wins.
      if (el.style.getPropertyValue("display") === "none" && el.style.getPropertyPriority("display") === "important") {
        if (value) el.style.setProperty("display", value, priority);
        else el.style.removeProperty("display");
      }
      el.removeAttribute("data-sieve-collapsed");
      saved.delete(el);
      hiddenRefs.delete(refOf.get(el));
      refOf.delete(el);
      if (wrapperChild.delete(el)) scheduleRewatch();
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
      // In an editor the user must still see a broken image to replace or delete it.
      if (el.closest(EDITABLE) || el.ownerDocument.designMode === "on") return;
      if (state === "waiting") { queue.set(el, recheck); return; }
      const chain = [el];
      let node = el;
      for (let i = 0; i < MAX_WRAPPERS; i++) {
        const parent = node.parentElement;
        if (!parent || parent === document.body || parent === document.documentElement) break;
        // A web component can render its own content from a shadow root (closed ones can't be
        // seen), so its light DOM says nothing about whether it is empty.
        if (hasShadowRoot(parent) || parent.tagName.includes("-")) break;
        // A control (an icon-only button, say) still does something with nothing to show.
        if (isControl(parent) || SELF_CONTAINED_TAGS.has(parent.tagName)) break;
        if (!onlyHolds(parent, node)) break;
        chain.push(parent);
        node = parent;
      }
      chain.forEach(hide);
      for (let i = 1; i < chain.length; i++) watchWrapper(chain[i], chain[i - 1]);
      // A detached image can load or fail with a new source; the document never sees that.
      if (el instanceof HTMLImageElement) {
        el.addEventListener("load", onElementLoad);
        el.addEventListener("error", onElementError);
        collapsedSource.set(el, sourceOf(el));
      }
      collapsed.set(el, chain);
    }

    function restore(el) {
      queue.delete(el);
      const chain = collapsed.get(el);
      if (!chain) return;
      collapsed.delete(el);
      el.removeEventListener("load", onElementLoad);
      el.removeEventListener("error", onElementError);
      chain.forEach(show);
      showWrappersAround(el);
    }

    // A detached image's load and error never reach the document's listeners.
    const onElementLoad = (event) => restore(event.currentTarget);
    const onElementError = (event) => { if (!event.currentTarget.isConnected) onError(event); };

    // A wrapper stays hidden only while it holds nothing visible besides the blocked element,
    // so watch for the page adding or revealing content in it.
    function watchWrapper(wrapper, child) {
      if (wrapperChild.has(wrapper)) return;  // already hidden and watched for another element
      wrapperChild.set(wrapper, child);
      observeWrapper(wrapper);
    }

    function observeWrapper(wrapper) {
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

    // Observers can't drop single nodes, so whenever a hidden wrapper is shown again, removed,
    // moved or put back, rebuild the registrations from the hidden wrappers now in the document
    // (records already queued are handled first). With none left, nothing stays registered.
    let rewatchScheduled = false;
    function scheduleRewatch() {
      if (rewatchScheduled || state === "stopped" || typeof WeakRef !== "function") return;
      rewatchScheduled = true;
      queueMicrotask(() => {
        rewatchScheduled = false;
        if (state === "stopped") return;
        const insideRecords = wrapperObserver ? wrapperObserver.takeRecords() : [];
        const ancestorRecords = ancestorObserver ? ancestorObserver.takeRecords() : [];
        stopWatchingWrappers();
        for (const ref of hiddenRefs) {
          const el = ref.deref();
          if (el && el.isConnected && wrapperChild.has(el)) observeWrapper(el);
        }
        if (insideRecords.length) onWrapperMutations(insideRecords);
        if (ancestorRecords.length) onAncestorMutations(ancestorRecords);
      });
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
      // Only the wrappers hidden right now, rather than a query over the whole subtree.
      for (const ref of Array.from(hiddenRefs)) {
        const el = ref.deref();
        if (!el || !wrapperChild.has(el)) continue;
        for (const target of targets) {
          if (target.contains(el)) { recheckWrapper(el, checked); break; }
        }
      }
    }

    // Observers can't drop single nodes, so drop them all once no wrapper is hidden.
    function stopWatchingWrappers() {
      if (wrapperObserver) wrapperObserver.disconnect();
      if (ancestorObserver) ancestorObserver.disconnect();
      wrapperObserver = null;
      ancestorObserver = null;
    }

    const isLazy = (el) => (el.getAttribute("loading") || "").toLowerCase() === "lazy";

    function forgetFrame(frame) {
      pendingFrames.delete(frame);
      lazySeen.delete(frame);
      if (lazyObserver) lazyObserver.unobserve(frame);
    }

    // Tied to the frame's generation: a verdict queued before activate() is void once the page
    // gave the frame a new source.
    const frameStillBlocked = (frame, gen) => () =>
      pendingFrames.has(frame) && frameGen.get(frame) === gen && frameLooksBlocked(frame);

    // `gen` is the generation a timer was set for; a frame tracked again since then (new src,
    // or removed and reinserted) has its own timer, so the stale one does nothing.
    function checkFrame(frame, gen = frameGen.get(frame)) {
      if (!pendingFrames.has(frame) || gen !== frameGen.get(frame)) return;
      if (!frame.isConnected) { forgetFrame(frame); return; }
      // A lazy frame below the fold has not been asked to load yet; judge it once it is in view.
      if (isLazy(frame) && !lazySeen.has(frame)) {
        if (typeof IntersectionObserver !== "function") return;
        lazyObserver ||= new IntersectionObserver((entries) => {
          for (const entry of entries) {
            if (!entry.isIntersecting) continue;
            const frame = entry.target;
            const seenGen = observedGen.get(frame);
            // An entry queued for an earlier source or observation says nothing about this one.
            if (seenGen !== frameGen.get(frame) || !pendingFrames.has(frame)) continue;
            if (typeof entry.time === "number" && entry.time < (observedAt.get(frame) ?? 0)) continue;
            lazyObserver.unobserve(frame);
            lazySeen.add(frame);
            setTimeout(() => checkFrame(frame, seenGen), graceMs);
          }
        });
        observedGen.set(frame, gen);
        observedAt.set(frame, performance.now());
        lazyObserver.observe(frame);
        return;
      }
      if (frameLooksBlocked(frame)) collapse(frame, frameStillBlocked(frame, gen));
    }

    function trackFrame(frame) {
      const gen = (frameGen.get(frame) || 0) + 1;
      frameGen.set(frame, gen);
      forgetFrame(frame);  // a new navigation: forget whether a lazy frame was in view
      queue.delete(frame);
      // A hidden lazy frame never comes into view, so it would never load: show it and judge
      // the new source afresh. (Other frames load while hidden, and their load shows them.)
      // This holds for any new source, srcdoc and blob: included.
      if (isLazy(frame)) restore(frame);
      // Only a web URL can be blocked, so only those need a verdict.
      if (!isWebURL(frame.src) || frame.hasAttribute("srcdoc")) return;
      pendingFrames.add(frame);
      // Before page load there is no need for a timer: window load waits for every frame
      // that is going to load, so whatever is still blank at that point was blocked.
      // After page load, a frame still blank after the grace period is treated as blocked.
      // WebKit shows no difference between a blocked frame and a slow one (same about:blank,
      // readyState and timing), so a legitimate frame slower than that is hidden until its
      // load event shows it again. Ad scripts add most ad frames after load, so these count.
      if (pageLoaded) setTimeout(() => checkFrame(frame, gen), graceMs);
    }

    function onAdded(node) {
      if (node.nodeType !== 1) return;
      if (node.tagName === "IFRAME") trackFrame(node);
      else if (node.firstElementChild) node.querySelectorAll("iframe").forEach(trackFrame);
      if (hiddenRefs.size === 0) return;  // nothing hidden, so nothing can have moved
      // Collapsed elements the page moved, or detached and put back.
      const moved = Array.from(node.querySelectorAll("[data-sieve-collapsed]"));
      if (node.hasAttribute("data-sieve-collapsed")) moved.push(node);
      let movedWrapper = false;
      const checked = new Set();
      for (const el of moved) {
        // A recycled image may have been given a new source while it was detached.
        if (el.tagName === "IMG") sourceChanged(el);
        if (wrapperChild.has(el)) { movedWrapper = true; recheckWrapper(el, checked); }
      }
      // Its ancestors are watched where it used to be; watch its new ones instead.
      if (movedWrapper) scheduleRewatch();
    }

    function onMutations(records) {
      let removed = false;
      for (const record of records) {
        if (record.type === "attributes") {
          const target = record.target;
          // A new source, or a lazy frame switched to eager (it may load now): judge it afresh.
          if (target.tagName === "IFRAME" && FRAME_ATTRIBUTES.includes(record.attributeName)) {
            // A loading change starts no navigation: only a frame still waiting to load needs
            // judging afresh (one that loaded would never fire load again to be shown).
            if (record.attributeName !== "loading" || pendingFrames.has(target)) trackFrame(target);
          }
          else if (target.tagName === "IMG") sourceChanged(target);
          else if (target.tagName === "SOURCE" && target.parentElement && target.parentElement.tagName === "PICTURE") {
            target.parentElement.querySelectorAll("img").forEach(sourceChanged);
          }
          continue;
        }
        // A <source> added to or removed from a <picture> can change the image it shows.
        if (record.target.tagName === "PICTURE") record.target.querySelectorAll("img").forEach(sourceChanged);
        record.addedNodes.forEach(onAdded);
        if (record.removedNodes.length) removed = true;
        // A hidden wrapper left the document: stop watching it and its old ancestors.
        if (wrapperObserver) {
          for (const node of record.removedNodes) {
            if (node.nodeType === 1 && (node.hasAttribute("data-sieve-collapsed") || node.querySelector("[data-sieve-collapsed]"))) {
              scheduleRewatch();
              break;
            }
          }
        }
      }
      if (removed) for (const frame of pendingFrames) if (!frame.isConnected) forgetFrame(frame);
    }

    // A hidden lazy image is never in view, so it would never fetch a new source: show it, and
    // judge the new source when it loads or fails. (Other images load while hidden.)
    function sourceChanged(img) {
      if (collapsed.has(img) && isLazy(img) && sourceOf(img) !== collapsedSource.get(img)) restore(img);
    }

    // Everything that picks an image's source: src, srcset and any <picture> <source>.
    function sourceOf(img) {
      const parts = [img.getAttribute("src"), img.getAttribute("srcset"), img.getAttribute("sizes")];
      if (img.parentElement && img.parentElement.tagName === "PICTURE") {
        for (const source of img.parentElement.querySelectorAll("source")) {
          for (const name of SOURCE_ATTRIBUTES) parts.push(source.getAttribute(name));
        }
      }
      return parts.join("\n");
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
    mutations.observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: [...FRAME_ATTRIBUTES, ...SOURCE_ATTRIBUTES] });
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
        stopWatchingWrappers();
        if (timingObserver) timingObserver.disconnect();
        pendingFrames.clear();
        for (const ref of hiddenRefs) { const el = ref.deref(); if (el) show(el); }
        hiddenRefs.clear();
      },
    };
  }

  return { watch };
})();

if (typeof module !== "undefined") module.exports = SieveCollapse;
