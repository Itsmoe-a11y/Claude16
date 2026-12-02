"use strict";

const WATCHED_COOKIE_NAMES = new Set([
  "sessionKey",
  "cf_clearance",
  "lastActiveOrg"
]);

function normalizeCookie(cookie) {
  return {
    name: String(cookie.name || ""),
    value: String(cookie.value || ""),
    domain: String(cookie.domain || ""),
    path: String(cookie.path || "/"),
    secure: Boolean(cookie.secure),
    httpOnly: Boolean(cookie.httpOnly),
    expirationDate: typeof cookie.expirationDate === "number" ? cookie.expirationDate : null
  };
}

async function collectClaudeCookies(storeId) {
  const byKey = new Map();

  const queries = [
    { domain: "claude.ai" },
    { url: "https://claude.ai/" }
  ];
  if (storeId && storeId !== "firefox-default") {
    queries.push({ domain: "claude.ai", storeId });
    queries.push({ url: "https://claude.ai/", storeId });
  }

  for (const query of queries) {
    try {
      const list = await browser.cookies.getAll(query);
      if (!Array.isArray(list)) continue;
      for (const c of list) {
        if (!c || !c.name) continue;
        const domain = String(c.domain || "");
        if (domain && !domain.toLowerCase().includes("claude.ai")) continue;
        const path = String(c.path || "/");
        const key = `${domain}|${c.name}|${path}`;
        const existing = byKey.get(key);
        if (!existing || (c.value && !existing.value)) {
          byKey.set(key, normalizeCookie(c));
        } else if (c.value) {
          byKey.set(key, normalizeCookie(c));
        }
      }
    } catch (_) {
      // Ignore individual cookie store query failures.
    }
  }

  return {
    cookies: Array.from(byKey.values()),
    userAgent: navigator.userAgent
  };
}

browser.runtime.onMessage.addListener((message, sender) => {
  if (!message || message.type !== "claude16.getSessionCookies") {
    return undefined;
  }
  const storeId = sender && sender.tab ? sender.tab.cookieStoreId : undefined;
  return collectClaudeCookies(storeId);
});

browser.cookies.onChanged.addListener(async (changeInfo) => {
  try {
    if (!changeInfo || !changeInfo.cookie) return;
    if (changeInfo.removed && changeInfo.cause === "overwrite") return;

    const cookie = changeInfo.cookie;
    const domain = String(cookie.domain || "").toLowerCase();
    if (!domain.includes("claude.ai")) return;
    if (!WATCHED_COOKIE_NAMES.has(cookie.name)) return;

    const payload = await collectClaudeCookies(cookie.storeId);
    if (!payload.cookies.length) return;

    let tabs = [];
    try {
      tabs = await browser.tabs.query({
        active: true,
        url: ["*://*.claude.ai/*", "*://claude.ai/*"]
      });
    } catch (_) {
      tabs = [];
    }

    if (!Array.isArray(tabs) || tabs.length === 0) {
      try {
        tabs = await browser.tabs.query({
          url: ["*://*.claude.ai/*", "*://claude.ai/*"]
        });
      } catch (_) {
        tabs = [];
      }
    }

    for (const tab of tabs) {
      if (!tab || typeof tab.id !== "number") continue;
      browser.tabs
        .sendMessage(tab.id, {
          type: "claude16.cookiesPush",
          cookies: payload.cookies,
          userAgent: payload.userAgent
        })
        .catch(() => {});
    }
  } catch (_) {
    // Ignore transient cookie listener errors.
  }
});
