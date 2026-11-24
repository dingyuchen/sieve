// Applies advanced rules to the page. Runs at document_start in every frame.
(() => {
  if (window.__sieveContentLoaded) return;
  window.__sieveContentLoaded = true;

  const host = location.hostname;
  if (!host || !/^https?:$/.test(location.protocol)) return;

  // The popup asks the page to refresh itself after a protection change; checking the host
  // here, in the page, means a tab that navigated elsewhere meanwhile isn't refreshed.
  if (window === window.top) {
    browser.runtime.onMessage.addListener((message) => {
      if (!message || message.action !== "reloadIfHost") return undefined;
      if (location.hostname !== message.host) return Promise.resolve(false);
      location.reload();
      return Promise.resolve(true);
    });
  }

  // Start watching for blocked images and frames now, so none are missed while the rules
  // load; nothing is collapsed until the rules confirm the site is not allowlisted.
  const collapser = SieveCollapse.watch();

  browser.runtime
    .sendMessage({ action: "getRules", host })
    .then(apply)
    .catch(() => collapser.stop());

  function apply(rules) {
    // Only a reply carrying the page's rules says the site isn't allowlisted. Errors and
    // unreadable settings come back as {}, which must not turn collapsing on.
    if (rules && !rules.allowlisted && Array.isArray(rules.css)) collapser.activate();
    else collapser.stop();
    if (!rules || rules.allowlisted) return;
    const scriptlets = rules.scriptlets || [];
    const scripts = rules.scripts || [];
    const code = SieveScriptlets.build(scriptlets);
    if (code) injectPageScript(code);
    // Raw JS rules only come from the user's own (trusted) rules; each runs in its own
    // <script> so one syntax error cannot break the others.
    for (const source of scripts) injectPageScript(`try { ${source}\n} catch (e) {}`);
    const css = (rules.css || []).filter((c) => !/\{\s*remove\s*:\s*true\s*;?\s*\}/.test(c));
    if (css.length) injectStyle(css.join("\n"));

    const procedural = (rules.procedural || []).slice();
    // AdGuard `#$#selector { remove: true; }` rules remove elements instead of styling them.
    for (const c of rules.css || []) {
      const m = /^(.*)\{\s*remove\s*:\s*true\s*;?\s*\}\s*$/.exec(c);
      if (m) procedural.push(m[1].trim() + ":remove()");
    }
    if (procedural.length) SieveProcedural.run(procedural);
  }

  // Scriptlets must run in the page's JavaScript world, not the isolated content-script
  // world, so they are injected as an inline <script>. Pages with a strict CSP can block this.
  function injectPageScript(code) {
    const script = document.createElement("script");
    script.textContent = code;
    (document.head || document.documentElement).appendChild(script);
    script.remove();
  }

  function injectStyle(text) {
    const style = document.createElement("style");
    style.setAttribute("data-sieve", "");
    style.textContent = text;
    const attach = () => (document.head || document.documentElement).appendChild(style);
    if (document.documentElement) attach();
    else document.addEventListener("DOMContentLoaded", attach, { once: true });
  }
})();
