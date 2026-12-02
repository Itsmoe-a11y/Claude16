"use strict";

(() => {
  if (window.__claude16CookieBridgeInjected) return;
  window.__claude16CookieBridgeInjected = true;

  const host = String(location.hostname || "").toLowerCase();
  if (host !== "claude.ai" && !host.endsWith(".claude.ai")) return;

  let lastSentSignature = "";
  let hasForwardedSessionKey = false;

  function buildSignature(cookies) {
    return cookies
      .map((c) => `${c.domain || ""}|${c.name || ""}|${c.path || "/"}|${c.value || ""}`)
      .sort()
      .join(";");
  }

  function hasValidSessionKey(cookies) {
    return cookies.some((c) => c && c.name === "sessionKey" && typeof c.value === "string" && c.value.length > 0);
  }

  async function forwardCookies(cookies) {
    if (!Array.isArray(cookies) || cookies.length === 0) return false;

    const signature = `${location.href}::${buildSignature(cookies)}`;
    if (signature === lastSentSignature) {
      return hasValidSessionKey(cookies);
    }

    try {
      await browser.runtime.sendNativeMessage("claudeCookieBridge", {
        cookies,
        userAgent: navigator.userAgent,
        href: location.href
      });
      lastSentSignature = signature;
      if (hasValidSessionKey(cookies)) {
        hasForwardedSessionKey = true;
      }
      return hasForwardedSessionKey;
    } catch (_) {
      return false;
    }
  }

  async function requestAndForward() {
    try {
      const response = await browser.runtime.sendMessage({
        type: "claude16.getSessionCookies"
      });
      if (response && Array.isArray(response.cookies) && response.cookies.length > 0) {
        return await forwardCookies(response.cookies);
      }
    } catch (_) {
      // Ignore background wake-up or messaging errors.
    }
    return false;
  }

  browser.runtime.onMessage.addListener((message) => {
    if (!message || message.type !== "claude16.cookiesPush") return;
    if (Array.isArray(message.cookies) && message.cookies.length > 0) {
      void forwardCookies(message.cookies);
    }
  });

  let attempts = 0;
  const maxAttempts = 12;

  async function pollOnce() {
    attempts += 1;
    const done = await requestAndForward();
    if (!done && !hasForwardedSessionKey && attempts < maxAttempts) {
      setTimeout(() => {
        void pollOnce();
      }, 1000);
    }
  }

  void pollOnce();
})();
