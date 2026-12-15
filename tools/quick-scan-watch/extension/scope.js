"use strict";
globalThis.ScanScope = (() => {
  const site = "https://tcgtracking.com";
  const cdn = "https://nsp-static.tcgtracking.com";
  const knownReleaseKeys = new Set(["20261029gate", "20261204hires", "20261020set3", "20261020lock"]);
  const standardVersion = /^(?:\d{1,13}|[0-9a-f]{16,64}|\d+\.\d+(?:\.\d+)?(?:-[a-z0-9.-]+)?)$/i;
  function quick(value) {
    try {
      const u = new URL(value);
      return u.origin === site && /^\/newscanplus\/quick\/?$/.test(u.pathname);
    } catch { return false; }
  }
  function asset(value, base = site) {
    if (typeof value !== "string" || value.length > 700 || !value || value.includes("\\")) return null;
    let u;
    try { u = new URL(value, base); } catch { return null; }
    if (u.username || u.password || ![site, cdn].includes(u.origin)) return null;
    // Only the public cache key is eligible. Never replay arbitrary URL parameters.
    const version = u.search.startsWith("?v=") ? u.search.slice(3) : "";
    if (u.search && !standardVersion.test(version) && !knownReleaseKeys.has(version)) return null;
    u.hash = "";
    const path = u.pathname;
    let name;
    if (path.startsWith("/newscanplus/assets/")) name = path.slice(20);
    else if (u.origin === cdn && /^\/(?:js|vendor)\//.test(path)) name = path.slice(1);
    else if (u.origin === cdn && path.startsWith("/assets/")) name = path.slice(8);
    else return null;
    // Preserve directories so same-named files stay distinct. Reject odd archive paths.
    if (name.length > 235 || !/\.m?js$/i.test(name) ||
        name.split("/").some(p => !/^[a-zA-Z0-9_@-][a-zA-Z0-9_@.-]{0,119}$/.test(p) ||
        p.endsWith(".") || /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(p))) return null;
    return {url: u.href, name, version};
  }
  async function digest(bytes) {
    const hash = await crypto.subtle.digest("SHA-256", bytes);
    return Array.from(new Uint8Array(hash), n => n.toString(16).padStart(2,"0")).join("");
  }
  return {quick, asset, digest};
})();
