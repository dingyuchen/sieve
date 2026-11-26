// Procedural cosmetic filtering: selectors Safari's CSS engine cannot evaluate, such as
//   div.post:has-text(Sponsored)         .ad:upward(2)          .x:-abp-contains(/^Ad$/)
//   :xpath(//div[@data-ad])               .banner:remove()       .card:matches-css(position: fixed)
// Runs in the content-script world (the DOM is shared with the page).

// eslint-disable-next-line no-unused-vars
const SieveProcedural = (() => {
  const OPERATORS = new Set([
    "has-text", "-abp-contains", "contains", "upward", "nth-ancestor", "xpath", "matches-css",
    "matches-css-before", "matches-css-after", "min-text-length", "remove", "matches-attr",
    "matches-path", "has", "-abp-has", "if", "if-not", "matches-media", "watch-attr",
  ]);
  // Operators whose argument is itself a procedural selector.
  const NESTED = new Set(["has", "-abp-has", "if", "if-not"]);
  const escapeRegex = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const proceduralOperators = [...OPERATORS].filter((op) => op !== "has").map(escapeRegex);
  const proceduralOperatorPattern = new RegExp(":(?:" + proceduralOperators.join("|") + ")\\(");

  function toRegex(s) {
    const m = /^\/(.+)\/([imsu]*)$/.exec(s);
    if (m) {
      try { return new RegExp(m[1], m[2]); } catch (e) { return /(?!)/; }
    }
    return new RegExp(escapeRegex(s));
  }

  function hasProceduralOperator(text) {
    return proceduralOperatorPattern.test(text);
  }

  // Splits a selector into a CSS prefix followed by operator / CSS steps. Nested selectors
  // are parsed too. Throws if an argument is invalid, so the caller skips the whole rule:
  // skipping only a step could turn a surrounding :if-not() into "matches everything".
  function parse(selector) {
    const steps = [];
    let prefix = null;
    let buf = "";
    let parens = 0;
    let brackets = 0;
    let quote = null;
    const flush = () => {
      if (prefix === null) prefix = buf.trim();
      else if (buf.trim()) steps.push({ css: buf });
      buf = "";
    };
    for (let i = 0; i < selector.length; ) {
      const c = selector[i];
      if (quote) {
        buf += c;
        if (c === "\\" && i + 1 < selector.length) { buf += selector[i + 1]; i += 2; continue; }
        if (c === quote) quote = null;
        i++;
        continue;
      }
      if (c === '"' || c === "'") { quote = c; buf += c; i++; continue; }
      if (c === "[") brackets++;
      else if (c === "]") brackets--;
      else if (c === "(") parens++;
      else if (c === ")") parens--;
      if (c === ":" && parens === 0 && brackets === 0) {
        const m = /^:([a-z-]+)\(/.exec(selector.slice(i));
        if (m && OPERATORS.has(m[1])) {
          let j = i + m[0].length;
          let depth = 1;
          for (; j < selector.length; j++) {
            const d = selector[j];
            if (d === "\\") { j++; continue; }
            if (d === "(") depth++;
            else if (d === ")" && --depth === 0) break;
          }
          if (depth !== 0) return null;
          const arg = selector.slice(i + m[0].length, j);
          const native = (m[1] === "has" || m[1] === "-abp-has") && !hasProceduralOperator(arg);
          if (native) {
            buf += ":has(" + arg + ")";
          } else {
            flush();
            if (m[1] === "min-text-length" && !/^\s*\d+\s*$/.test(arg)) {
              throw new Error("invalid :min-text-length threshold");
            }
            steps.push({ op: m[1], arg, sub: NESTED.has(m[1]) ? parse(arg) : undefined });
          }
          i = j + 1;
          continue;
        }
      }
      buf += c;
      i++;
    }
    flush();
    return { prefix, steps, remove: steps.some((s) => s.op === "remove") };
  }

  function queryFrom(root, selector) {
    if (!selector) return null;
    if (root === document) return Array.from(document.querySelectorAll(selector));
    return Array.from(root.querySelectorAll(":scope " + selector));
  }

  function allElements(nodes, root) {
    if (nodes) return nodes;
    return Array.from((root === document ? document : root).querySelectorAll("*"));
  }

  function applyCssStep(nodes, css, root) {
    const sel = css.trim();
    const base = nodes || [root === document ? document.documentElement : root];
    const out = new Set();
    for (const n of base) {
      if (/^[+~]/.test(sel)) {
        const rest = sel.slice(1).trim();
        for (let s = n.nextElementSibling; s; s = s.nextElementSibling) {
          if (s.matches(rest)) out.add(s);
          if (sel[0] === "+") break;
        }
      } else {
        for (const e of n.querySelectorAll(":scope " + sel)) out.add(e);
      }
    }
    return Array.from(out);
  }

  function applyOperator(nodes, step, root) {
    const { op, arg } = step;
    switch (op) {
      case "has-text":
      case "-abp-contains":
      case "contains": {
        const re = toRegex(arg);
        return allElements(nodes, root).filter((el) => re.test(el.textContent || ""));
      }
      case "min-text-length": {
        const n = Number(arg);  // a whole number: parse() rejects anything else
        return allElements(nodes, root).filter((el) => (el.textContent || "").length >= n);
      }
      case "upward":
      case "nth-ancestor": {
        const out = new Set();
        for (const el of nodes || []) {
          let target = null;
          if (/^\d+$/.test(arg)) {
            target = el;
            for (let n = Number(arg); n > 0 && target; n--) target = target.parentElement;
          } else if (el.parentElement) {
            target = el.parentElement.closest(arg);
          }
          if (target) out.add(target);
        }
        return Array.from(out);
      }
      case "xpath": {
        const out = new Set();
        for (const ctx of nodes || [document]) {
          const result = document.evaluate(arg, ctx, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
          for (let i = 0; i < result.snapshotLength; i++) {
            const n = result.snapshotItem(i);
            if (n instanceof Element) out.add(n);
          }
        }
        return Array.from(out);
      }
      case "matches-css":
      case "matches-css-before":
      case "matches-css-after": {
        const idx = arg.indexOf(":");
        if (idx < 0) return [];
        const prop = arg.slice(0, idx).trim();
        const value = arg.slice(idx + 1).trim();
        const re = /^\/.+\/[imsu]*$/.test(value) ? toRegex(value) : new RegExp("^" + value.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*") + "$");
        const pseudo = op === "matches-css-before" ? "::before" : op === "matches-css-after" ? "::after" : null;
        return allElements(nodes, root).filter((el) => re.test(getComputedStyle(el, pseudo).getPropertyValue(prop)));
      }
      case "matches-attr": {
        const m = /^"?(.+?)"?(?:="?(.*?)"?)?$/.exec(arg);
        if (!m) return [];
        const nameRe = toRegex(m[1]);
        const valueRe = m[2] !== undefined ? toRegex(m[2]) : null;
        return allElements(nodes, root).filter((el) =>
          Array.from(el.attributes).some((a) => nameRe.test(a.name) && (!valueRe || valueRe.test(a.value))));
      }
      case "matches-path":
        return toRegex(arg).test(location.pathname + location.search) ? nodes : [];
      case "matches-media":
        return window.matchMedia(arg).matches ? nodes : [];
      case "has":
      case "-abp-has":
      case "if": {
        const sub = step.sub;
        if (!sub) return [];
        return allElements(nodes, root).filter((el) => execute(sub, el).length > 0);
      }
      case "if-not": {
        const sub = step.sub;
        if (!sub) return [];
        return allElements(nodes, root).filter((el) => execute(sub, el).length === 0);
      }
      case "remove": // The caller removes the matched elements.
      case "watch-attr": // Watching attributes does not narrow the match.
        return nodes;
      default:
        return [];
    }
  }

  function execute(rule, root = document) {
    let nodes = queryFrom(root, rule.prefix);
    for (const step of rule.steps) {
      nodes = step.css !== undefined ? applyCssStep(nodes, step.css, root) : applyOperator(nodes, step, root);
      if (nodes && nodes.length === 0) return [];
    }
    return nodes || [];
  }

  function run(selectors) {
    const rules = [];
    for (const s of selectors) {
      try {
        const r = parse(s);
        if (r) rules.push(r);
      } catch (e) { /* skip malformed rule */ }
    }
    if (!rules.length) return;

    const applyAll = () => {
      for (const rule of rules) {
        let nodes;
        try { nodes = execute(rule); } catch (e) { continue; }
        for (const el of nodes) {
          if (!(el instanceof Element)) continue;
          if (rule.remove) el.remove();
          else if (!el.hasAttribute("data-sieve-hidden")) {
            el.style.setProperty("display", "none", "important");
            el.setAttribute("data-sieve-hidden", "");
          }
        }
      }
    };

    let scheduled = false;
    const schedule = () => {
      if (scheduled) return;
      scheduled = true;
      setTimeout(() => { scheduled = false; applyAll(); }, 100);
    };
    const start = () => {
      applyAll();
      new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true, characterData: true });
    };
    if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", start, { once: true });
    else start();
  }

  return { run, parse, execute, operators: [...OPERATORS] };
})();

if (typeof module !== "undefined") module.exports = SieveProcedural;
