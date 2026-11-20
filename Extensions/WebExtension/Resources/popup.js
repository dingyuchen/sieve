// Per-site protection toggle. The allowlist lives in the App Group and is merged into
// every Safari content blocker at load time, so toggling only requires a blocker reload.
(async () => {
  const hostEl = document.getElementById("host");
  const statusEl = document.getElementById("status");
  const button = document.getElementById("toggle");

  let host = "";
  try {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    host = new URL(tab.url).hostname;
  } catch (e) {
    statusEl.textContent = "Sieve is not available on this page.";
    return;
  }
  if (!host) {
    statusEl.textContent = "Sieve is not available on this page.";
    return;
  }
  hostEl.textContent = host.replace(/^www\./, "");

  function render(allowlisted) {
    statusEl.textContent = allowlisted ? "Protection is off for this site" : "Protection is on";
    statusEl.className = "status " + (allowlisted ? "off" : "on");
    button.textContent = allowlisted ? "Turn protection back on" : "Turn off on this site";
    button.className = allowlisted ? "resume" : "";
    button.disabled = false;
  }

  try {
    const status = await browser.runtime.sendMessage({ action: "getSiteStatus", host });
    render(Boolean(status && status.allowlisted));
  } catch (e) {
    statusEl.textContent = "Open the Sieve app once to finish setup.";
  }

  button.addEventListener("click", async () => {
    button.disabled = true;
    button.textContent = "Applying…";
    try {
      const result = await browser.runtime.sendMessage({ action: "toggleSite", host });
      if (result && result.error) throw new Error(result.error);
      render(Boolean(result && result.allowlisted));
      const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
      if (tab && tab.id !== undefined) browser.tabs.reload(tab.id);
    } catch (e) {
      statusEl.textContent = "Could not update: " + e.message;
      button.disabled = false;
    }
  });
})();
