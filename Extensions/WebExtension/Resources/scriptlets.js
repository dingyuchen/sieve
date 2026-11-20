// Scriptlet library: small functions run in the page's JavaScript world to neutralise
// ad/anti-adblock code (the technique used by uBlock Origin and AdGuard).
//
// Each scriptlet is serialised with Function.prototype.toString() and injected, so it
// must be self-contained: it may only use its arguments and the helper object `H`.
// Both uBO names (`set`, `aopr`, `json-prune`, ...) and AdGuard names are accepted.

// eslint-disable-next-line no-unused-vars
const SieveScriptlets = (() => {
  function sieveHelpers() {
    const INVALID = {};
    const NEVER = /(?!)/;

    function toRegex(s) {
      if (s === undefined || s === null || s === "" || s === "*") return /^/;
      const m = /^\/(.+)\/([gimsuy]*)$/.exec(s);
      if (m) {
        try { return new RegExp(m[1], m[2].replace("g", "")); } catch (e) { return NEVER; }
      }
      return new RegExp(String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
    }

    // "" matches everything; a leading "!" negates.
    function needle(s) {
      if (s === undefined || s === null || s === "") return { test: () => true };
      let negate = false;
      if (s.startsWith("!")) { negate = true; s = s.slice(1); }
      const re = toRegex(s);
      return { test: (x) => re.test(String(x)) !== negate };
    }

    function delayMatches(spec, ms) {
      if (spec === undefined || spec === null || spec === "") return true;
      let negate = false;
      if (spec.startsWith("!")) { negate = true; spec = spec.slice(1); }
      return (Number(spec) === Number(ms)) !== negate;
    }

    function constant(v) {
      switch (v) {
        case "undefined": return undefined;
        case "false": return false;
        case "true": return true;
        case "null": return null;
        case "noopFunc": return function () {};
        case "trueFunc": return function () { return true; };
        case "falseFunc": return function () { return false; };
        case "throwFunc": return function () { throw new Error("Sieve"); };
        case "noopPromiseResolve": return function () { return Promise.resolve(); };
        case "emptyArr": case "[]": return [];
        case "emptyObj": case "{}": return {};
        case "": case "emptyStr": case "''": return "";
        case "yes": case "no": case "on": case "off": return v;
      }
      if (/^-?\d+$/.test(v) && Math.abs(Number(v)) <= 32767) return Number(v);
      return INVALID;
    }

    // Walks `a.b.c` from `root`, waiting (via setters) for missing intermediate
    // objects to be assigned, then calls onLeaf(owner, "c").
    function trapChain(root, chain, onLeaf) {
      const dot = chain.indexOf(".");
      if (dot === -1) { onLeaf(root, chain); return; }
      const prop = chain.slice(0, dot);
      const rest = chain.slice(dot + 1);
      const current = root[prop];
      if (current !== null && (typeof current === "object" || typeof current === "function")) {
        trapChain(current, rest, onLeaf);
        return;
      }
      let stored = current;
      try {
        Object.defineProperty(root, prop, {
          configurable: true,
          enumerable: true,
          get() { return stored; },
          set(v) {
            stored = v;
            if (v !== null && (typeof v === "object" || typeof v === "function")) trapChain(v, rest, onLeaf);
          },
        });
      } catch (e) { /* non-configurable */ }
    }

    function walkPath(obj, path, onLast) {
      const segs = path.split(".");
      let found = false;
      const walk = (o, i) => {
        if (o === null || typeof o !== "object") return;
        const s = segs[i];
        const keys = s === "[]" || s === "*" ? Object.keys(o) : [s];
        for (const k of keys) {
          if (!Object.prototype.hasOwnProperty.call(o, k)) continue;
          if (i === segs.length - 1) { found = true; if (onLast) onLast(o, k); } else walk(o[k], i + 1);
        }
      };
      walk(obj, 0);
      return found;
    }

    function prune(obj, path) { return walkPath(obj, path, (o, k) => { delete o[k]; }); }
    function hasPath(obj, path) { return walkPath(obj, path, null); }

    // Runs fn now, on DOMContentLoaded, and (throttled) on DOM mutations.
    function observe(fn) {
      let scheduled = false;
      const schedule = () => {
        if (scheduled) return;
        scheduled = true;
        setTimeout(() => { scheduled = false; fn(); }, 50);
      };
      const start = () => {
        fn();
        new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true, attributes: true });
      };
      if (document.documentElement) start(); else document.addEventListener("DOMContentLoaded", start, { once: true });
      document.addEventListener("DOMContentLoaded", fn, { once: true });
    }

    function conditions(spec) {
      const conds = [];
      spec = (spec || "").trim();
      if (!spec || spec === "*") return conds;
      for (const part of spec.split(/\s+/)) {
        const i = part.indexOf(":");
        if (i > 0 && /^[a-zA-Z]+$/.test(part.slice(0, i))) conds.push([part.slice(0, i), toRegex(part.slice(i + 1))]);
        else conds.push(["url", toRegex(part)]);
      }
      return conds;
    }

    function matchesConditions(conds, details) {
      return conds.every(([k, re]) => details[k] !== undefined && re.test(String(details[k])));
    }

    return { INVALID, toRegex, needle, delayMatches, constant, trapChain, prune, hasPath, observe, conditions, matchesConditions };
  }

  const LIBRARY = {
    "set-constant": function (H, chain, raw) {
      if (!chain) return;
      const value = H.constant(raw);
      if (value === H.INVALID) return;
      H.trapChain(window, chain, (owner, prop) => {
        try {
          Object.defineProperty(owner, prop, { configurable: true, get: () => value, set: () => {} });
        } catch (e) { /* ignore */ }
      });
    },

    "abort-on-property-read": function (H, chain) {
      if (!chain) return;
      H.trapChain(window, chain, (owner, prop) => {
        try {
          Object.defineProperty(owner, prop, {
            configurable: true,
            get() { throw new ReferenceError("Sieve: aborted"); },
            set() {},
          });
        } catch (e) { /* ignore */ }
      });
    },

    "abort-on-property-write": function (H, chain) {
      if (!chain) return;
      H.trapChain(window, chain, (owner, prop) => {
        let value = owner[prop];
        try {
          Object.defineProperty(owner, prop, {
            configurable: true,
            get() { return value; },
            set() { throw new ReferenceError("Sieve: aborted"); },
          });
        } catch (e) { /* ignore */ }
      });
    },

    "abort-current-script": function (H, chain, search) {
      if (!chain) return;
      const re = search ? H.toRegex(search) : null;
      const self = document.currentScript;
      const check = () => {
        const s = document.currentScript;
        if (!(s instanceof HTMLScriptElement) || s === self) return;
        if (re) {
          const text = (s.src ? s.src + "\n" : "") + (s.textContent || "");
          if (!re.test(text)) return;
        }
        throw new ReferenceError("Sieve: aborted");
      };
      H.trapChain(window, chain, (owner, prop) => {
        const desc = Object.getOwnPropertyDescriptor(owner, prop);
        let value = owner[prop];
        try {
          Object.defineProperty(owner, prop, {
            configurable: true,
            get() { check(); return desc && desc.get ? desc.get.call(this) : value; },
            set(v) { check(); if (desc && desc.set) desc.set.call(this, v); else value = v; },
          });
        } catch (e) { /* ignore */ }
      });
    },

    "prevent-setTimeout": function (H, needle, delay) {
      const n = H.needle(needle);
      window.setTimeout = new Proxy(window.setTimeout, {
        apply(target, thisArg, args) {
          const [cb, ms] = args;
          const text = typeof cb === "function" ? cb.toString() : String(cb);
          if (n.test(text) && H.delayMatches(delay, ms)) return Reflect.apply(target, thisArg, [function () {}, ms]);
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "prevent-setInterval": function (H, needle, delay) {
      const n = H.needle(needle);
      window.setInterval = new Proxy(window.setInterval, {
        apply(target, thisArg, args) {
          const [cb, ms] = args;
          const text = typeof cb === "function" ? cb.toString() : String(cb);
          if (n.test(text) && H.delayMatches(delay, ms)) return Reflect.apply(target, thisArg, [function () {}, ms]);
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "adjust-setTimeout": function (H, needle, delay, boost) {
      const n = H.needle(needle);
      const d = delay === undefined || delay === "" ? 1000 : delay;
      const factor = Math.min(50, Math.max(0.001, Number(boost) || 0.05));
      window.setTimeout = new Proxy(window.setTimeout, {
        apply(target, thisArg, args) {
          const text = typeof args[0] === "function" ? args[0].toString() : String(args[0]);
          if (n.test(text) && (d === "*" || Number(args[1]) === Number(d))) args[1] = Number(args[1]) * factor;
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "adjust-setInterval": function (H, needle, delay, boost) {
      const n = H.needle(needle);
      const d = delay === undefined || delay === "" ? 1000 : delay;
      const factor = Math.min(50, Math.max(0.001, Number(boost) || 0.05));
      window.setInterval = new Proxy(window.setInterval, {
        apply(target, thisArg, args) {
          const text = typeof args[0] === "function" ? args[0].toString() : String(args[0]);
          if (n.test(text) && (d === "*" || Number(args[1]) === Number(d))) args[1] = Number(args[1]) * factor;
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "prevent-fetch": function (H, props) {
      const conds = H.conditions(props);
      window.fetch = new Proxy(window.fetch, {
        apply(target, thisArg, args) {
          const details = {};
          try {
            const [input, init] = args;
            if (input instanceof Request) { details.url = input.url; details.method = input.method; } else { details.url = String(input); }
            if (init && typeof init === "object") Object.assign(details, init);
          } catch (e) { /* ignore */ }
          if (!H.matchesConditions(conds, details)) return Reflect.apply(target, thisArg, args);
          return Promise.resolve(new Response("", { status: 200, statusText: "OK" }));
        },
      });
    },

    "prevent-xhr": function (H, props) {
      const conds = H.conditions(props);
      const blocked = new WeakSet();
      const open = XMLHttpRequest.prototype.open;
      const send = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (method, url) {
        if (H.matchesConditions(conds, { method: String(method), url: String(url) })) blocked.add(this);
        return open.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function () {
        if (!blocked.has(this)) return send.apply(this, arguments);
        const xhr = this;
        try {
          Object.defineProperties(xhr, {
            readyState: { value: 4, configurable: true },
            status: { value: 200, configurable: true },
            statusText: { value: "OK", configurable: true },
            responseText: { value: "", configurable: true },
            response: { value: "", configurable: true },
          });
        } catch (e) { /* ignore */ }
        setTimeout(() => {
          for (const type of ["readystatechange", "load", "loadend"]) xhr.dispatchEvent(new Event(type));
        }, 1);
      };
    },

    "json-prune": function (H, toRemove, required) {
      const paths = (toRemove || "").split(/\s+/).filter(Boolean);
      const req = (required || "").split(/\s+/).filter(Boolean);
      if (!paths.length) return;
      const process = (obj) => {
        try {
          if (req.length && !req.every((p) => H.hasPath(obj, p))) return obj;
          for (const p of paths) H.prune(obj, p);
        } catch (e) { /* ignore */ }
        return obj;
      };
      JSON.parse = new Proxy(JSON.parse, {
        apply(target, thisArg, args) { return process(Reflect.apply(target, thisArg, args)); },
      });
      Response.prototype.json = new Proxy(Response.prototype.json, {
        apply(target, thisArg, args) { return Reflect.apply(target, thisArg, args).then(process); },
      });
    },

    "remove-attr": function (H, attrs, selector) {
      const names = (attrs || "").split(/\s*\|\s*/).filter(Boolean);
      if (!names.length) return;
      const sel = selector || names.map((n) => "[" + n + "]").join(",");
      H.observe(() => {
        try {
          // Only touch elements that need it: every write is a mutation that re-triggers the observer.
          for (const el of document.querySelectorAll(sel)) {
            for (const n of names) if (el.hasAttribute(n)) el.removeAttribute(n);
          }
        } catch (e) { /* invalid selector */ }
      });
    },

    "remove-class": function (H, classes, selector) {
      const names = (classes || "").split(/\s*\|\s*/).filter(Boolean);
      if (!names.length) return;
      const sel = selector || names.map((n) => "." + CSS.escape(n)).join(",");
      H.observe(() => {
        try {
          for (const el of document.querySelectorAll(sel)) {
            const present = names.filter((n) => el.classList.contains(n));
            if (present.length) el.classList.remove(...present);
          }
        } catch (e) { /* invalid selector */ }
      });
    },

    "prevent-addEventListener": function (H, type, handler) {
      const t = H.needle(type);
      const h = H.needle(handler);
      EventTarget.prototype.addEventListener = new Proxy(EventTarget.prototype.addEventListener, {
        apply(target, thisArg, args) {
          let text = "";
          try { text = String(args[1] && (args[1].handleEvent || args[1])); } catch (e) { /* ignore */ }
          if (t.test(String(args[0])) && h.test(text)) return undefined;
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "prevent-eval-if": function (H, needle) {
      const n = H.needle(needle);
      window.eval = new Proxy(window.eval, {
        apply(target, thisArg, args) {
          if (n.test(String(args[0]))) return undefined;
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "prevent-window-open": function (H, needle) {
      const n = H.needle(needle);
      const decoy = () => ({
        closed: false, opener: window, close() {}, focus() {}, blur() {}, postMessage() {},
        document: { write() {}, writeln() {}, open() {}, close() {} }, location: { href: "" },
      });
      window.open = new Proxy(window.open, {
        apply(target, thisArg, args) {
          if (n.test(String(args[0] || ""))) return decoy();
          return Reflect.apply(target, thisArg, args);
        },
      });
    },

    "set-local-storage-item": function (H, key, value) {
      if (!key) return;
      try {
        if (value === "$remove$") { localStorage.removeItem(key); return; }
        const v = H.constant(value);
        if (v === H.INVALID) return;
        localStorage.setItem(key, typeof v === "object" ? JSON.stringify(v) : String(v));
      } catch (e) { /* storage disabled */ }
    },

    log: function (H, ...args) { console.log("[Sieve scriptlet]", ...args); },
    noop: function () {},
  };

  const ALIASES = {
    "set": "set-constant", "set-constant": "set-constant",
    "aopr": "abort-on-property-read", "abort-on-property-read": "abort-on-property-read",
    "aopw": "abort-on-property-write", "abort-on-property-write": "abort-on-property-write",
    "acs": "abort-current-script", "acis": "abort-current-script",
    "abort-current-script": "abort-current-script", "abort-current-inline-script": "abort-current-script",
    "nostif": "prevent-setTimeout", "no-setTimeout-if": "prevent-setTimeout",
    "setTimeout-defuser": "prevent-setTimeout", "prevent-setTimeout": "prevent-setTimeout",
    "nosiif": "prevent-setInterval", "no-setInterval-if": "prevent-setInterval",
    "setInterval-defuser": "prevent-setInterval", "prevent-setInterval": "prevent-setInterval",
    "nano-stb": "adjust-setTimeout", "nano-setTimeout-booster": "adjust-setTimeout", "adjust-setTimeout": "adjust-setTimeout",
    "nano-sib": "adjust-setInterval", "nano-setInterval-booster": "adjust-setInterval", "adjust-setInterval": "adjust-setInterval",
    "no-fetch-if": "prevent-fetch", "prevent-fetch": "prevent-fetch",
    "no-xhr-if": "prevent-xhr", "prevent-xhr": "prevent-xhr",
    "json-prune": "json-prune",
    "ra": "remove-attr", "remove-attr": "remove-attr",
    "rc": "remove-class", "remove-class": "remove-class",
    "aeld": "prevent-addEventListener", "addEventListener-defuser": "prevent-addEventListener",
    "prevent-addEventListener": "prevent-addEventListener",
    "noeval-if": "prevent-eval-if", "prevent-eval-if": "prevent-eval-if",
    "nowoif": "prevent-window-open", "no-window-open-if": "prevent-window-open",
    "window.open-defuser": "prevent-window-open", "prevent-window-open": "prevent-window-open",
    "set-local-storage-item": "set-local-storage-item",
    "log": "log", "noop": "noop",
  };

  function resolve(name) {
    return ALIASES[name] || null;
  }

  // Builds the page-world source for a list of {name, args} calls.
  function build(calls) {
    const used = new Set();
    const invocations = [];
    for (const call of calls || []) {
      const name = resolve(call.name);
      if (!name) continue;
      used.add(name);
      invocations.push(`try { L[${JSON.stringify(name)}](H, ...${JSON.stringify(call.args || [])}); } catch (e) {}`);
    }
    if (!invocations.length) return "";
    const lib = [...used].map((n) => `${JSON.stringify(n)}: ${LIBRARY[n].toString()}`).join(",\n");
    return `(function () {\nconst H = (${sieveHelpers.toString()})();\nconst L = {\n${lib}\n};\n${invocations.join("\n")}\n})();`;
  }

  return { build, resolve, LIBRARY };
})();

if (typeof module !== "undefined") module.exports = SieveScriptlets;
