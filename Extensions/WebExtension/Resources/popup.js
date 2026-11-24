// Per-site protection toggle. The allowlist lives in the App Group and is merged into
// every Safari content blocker at load time, so toggling only requires a blocker reload.
(async () => {
  const hostEl = document.getElementById("host");
  const statusEl = document.getElementById("status");
  const button = document.getElementById("toggle");

  let host = "";
  let tabId; // the page this popup is about; only it is refreshed after a change
  try {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    host = new URL(tab.url).hostname;
    tabId = tab.id;
  } catch (e) {
    statusEl.textContent = "Sieve is not available on this page.";
    return;
  }
  if (!host) {
    statusEl.textContent = "Sieve is not available on this page.";
    return;
  }
  hostEl.textContent = host.replace(/^www\./, "");

  let shown = null; // the state on screen; a click asks for the opposite of it

  // Saved, but Safari hasn't applied it to every blocker yet; the app retries.
  function showNotApplied() {
    statusEl.textContent = "Saved, but Safari hasn't applied it yet. Open Sieve to finish.";
    statusEl.className = "status";
  }

  function render(allowlisted) {
    shown = allowlisted;
    statusEl.textContent = allowlisted ? "Protection is off for this site" : "Protection is on";
    statusEl.className = "status " + (allowlisted ? "off" : "on");
    button.textContent = allowlisted ? "Turn protection back on" : "Turn off on this site";
    button.className = allowlisted ? "resume" : "";
    button.disabled = false;
  }

  // Until the saved state is known the toggle stays disabled: guessing could undo an edit.
  button.disabled = true;
  try {
    const status = await browser.runtime.sendMessage({ action: "getSiteStatus", host });
    if (!status || status.error || typeof status.allowlisted !== "boolean") {
      throw new Error(status && status.error);
    }
    render(status.allowlisted);
    if (status.pending === true) showNotApplied();
  } catch (e) {
    statusEl.textContent = (e && e.message) || "Open the Sieve app once to finish setup.";
  }

  button.addEventListener("click", async () => {
    if (typeof shown !== "boolean") return;
    button.disabled = true;
    button.textContent = "Applying…";
    let result;
    try {
      result = await browser.runtime.sendMessage({ action: "toggleSite", host, allowlisted: !shown });
      if (!result || result.error || typeof result.allowlisted !== "boolean") {
        throw new Error((result && result.error) || "no reply");
      }
    } catch (e) {
      // The saved state is unknown now; keep the toggle off until the popup is reopened.
      shown = null;
      button.disabled = true;
      statusEl.textContent = "Could not update: " + e.message;
      button.textContent = "Reopen to try again";
      return;
    }
    render(result.allowlisted);
    if (Array.isArray(result.reloadFailures) && result.reloadFailures.length) {
      showNotApplied();
      return;
    }
    // Refresh the page this was about, if it still shows that site (the user may have
    // switched tabs or navigated during a slow reload). A convenience: failing to refresh
    // doesn't change what was saved.
    try {
      // The page checks its own host before reloading (see content.js).
      const reloaded = tabId !== undefined && (await browser.tabs.sendMessage(tabId, { action: "reloadIfHost", host }));
      if (reloaded !== true) throw new Error("not reloaded");
    } catch (e) {
      statusEl.textContent += " · Reload the page to see it.";
    }
  });
})();
