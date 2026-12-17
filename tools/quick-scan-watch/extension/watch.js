(() => {
  "use strict";
  if (!ScanScope.quick(location.href)) return;

  const MiB = 1024 * 1024;
  const seen = new Map(), latest = new Map(), dirty = new Map(), queue = [];
  let current = 0, saved = 0, bytesRead = 0, timer, truncated = false, disconnected = false;
  const start = performance.now() + 900;
  function metadata(r) {
    const {source, ...rest} = r;
    return {...rest, exportable: typeof source === "string"};
  }
  function flush() {
    clearTimeout(timer);
    timer = null;
    if (!dirty.size || disconnected) return;
    const items = Array.from(dirty.values(), metadata);
    dirty.clear();
    try {
      chrome.runtime.sendMessage({op:"observe", items}).then(
        result => { if (!result?.ok) disconnected = true; },
        () => { disconnected = true; }
      );
    } catch { disconnected = true; }
  }
  function report(r) {
    if (latest.get(r.name) !== r) return;
    dirty.set(r.name, r);
    timer ??= setTimeout(flush, 100);
  }

  // Only revalidate URLs already seen in Resource Timing. A declaration alone never triggers a GET.
  function observe(value, requested) {
    if (disconnected || !ScanScope.quick(location.href)) return;
    let a = ScanScope.asset(value, document.baseURI);
    if (!a && typeof value === "string" && value.includes("?") && !value.includes("\\")) {
      // An unfamiliar query might be private. Surface the path without storing or requesting the URL.
      try {
        const u = new URL(value, document.baseURI);
        u.search = u.hash = "";
        a = ScanScope.asset(u.href);
      } catch { return; }
      if (!a || latest.has(a.name)) return;
      if (seen.size >= 160) { truncated = true; return; }
      const pathOnly = {...a, state:"redacted"};
      seen.set("redacted:" + a.url, pathOnly);
      latest.set(a.name, pathOnly);
      report(pathOnly);
      return;
    }
    if (!a) return;
    let r = seen.get(a.url);
    if (r && (!requested || r.state !== "listed")) return;
    if (!r) {
      if (seen.size >= 160) { truncated = true; return; }
      r = {...a, state:"listed"};
      seen.set(a.url, r);
    }
    if (!requested && latest.has(a.name) && latest.get(a.name).state !== "redacted") return;
    latest.set(a.name, r);
    if (requested) {
      r.state = "waiting";
      queue.push(r);
      setTimeout(pump, Math.max(start - performance.now(), 0));
    }
    report(r);
  }
  function pump() {
    while (current < 2 && queue.length && !disconnected) {
      const r = queue.shift();
      current++;
      check(r).catch(() => { r.state = "unavailable"; }).finally(() => {
        report(r);
        current--;
        setTimeout(pump, 75);
      });
    }
  }
  async function check(r) {
    if (bytesRead >= 32 * MiB) { r.state = "limit"; return; }
    if (!ScanScope.quick(location.href)) { r.state = "unavailable"; return; }
    const abort = new AbortController();
    const timeout = setTimeout(() => abort.abort(), 15000);
    try {
      const res = await fetch(r.url, {method:"GET", cache:"no-cache", credentials:"omit",
        redirect:"error", referrerPolicy:"no-referrer", mode:"cors", signal:abort.signal});
      r.http = res.status;
      if (res.status !== 200) {
        r.state = [401,403,429].includes(res.status) ? "blocked" : "unavailable";
        return;
      }
      if (!res.body || !/^(?:application|text)\/(?:x-)?(?:java|ecma)script(?:\s*;|$)/i.test(res.headers.get("content-type") || "")) {
        r.state = "invalid";
        return;
      }
      const reader = res.body.getReader(), parts = [];
      let size = 0;
      for (;;) {
        const {done, value} = await reader.read();
        if (done) break;
        bytesRead += value.length;
        size += value.length;
        if (size > 12 * MiB || bytesRead > 32 * MiB) { r.state = "limit"; return; }
        parts.push(value);
      }
      const bytes = new Uint8Array(size);
      let offset = 0;
      for (const part of parts) { bytes.set(part, offset); offset += part.length; }
      let source;
      try { source = new TextDecoder("utf-8", {fatal:true, ignoreBOM:true}).decode(bytes); }
      catch { r.state = "invalid"; return; }
      if (!source.trim() || /^\s*</.test(source) || source.includes("\0")) {
        r.state = "invalid";
        return;
      }
      r.hash = await ScanScope.digest(bytes);
      r.size = size;
      if (saved + size <= 22 * MiB) { r.source = source; saved += size; }
      r.state = "retrieved";
    } finally {
      clearTimeout(timeout);
      abort.abort();
    }
  }

  function tag(el) {
    if (el.localName === "script") {
      if (el.src) observe(el.src, false);
      if (el.type === "importmap") {
        try {
          const map = JSON.parse(el.textContent);
          for (const group of [map.imports, ...Object.values(map.scopes || {})])
            for (const target of Object.values(group || {})) observe(target, false);
        } catch { /* Ignore malformed or unfinished import maps. */ }
      }
    } else if (el.localName === "link" && (el.relList.contains("modulepreload") ||
                (el.relList.contains("preload") && el.as === "script"))) {
      observe(el.href, false);
    }
  }
  function inspect(root) {
    tag(root);
    root.querySelectorAll?.("script,link").forEach(tag);
  }
  const changes = new MutationObserver(events => {
    for (const e of events) {
      if (e.type === "attributes" || e.target.localName === "script") tag(e.target);
      for (const node of e.addedNodes) if (node.nodeType === 1) inspect(node);
    }
  });
  changes.observe(document, {subtree:true, childList:true, attributes:true, attributeFilter:["src","href","type","rel","as"]});
  inspect(document);
  const resources = new PerformanceObserver(list => {
    for (const item of list.getEntries()) observe(item.name, true);
  });
  resources.observe({type:"resource", buffered:true});
  for (const item of performance.getEntriesByType("resource")) observe(item.name, true);
  addEventListener("pagehide", flush);

  chrome.runtime.onMessage.addListener((m, sender, respond) => {
    if (sender.url !== chrome.runtime.getURL("popup.html") || !ScanScope.quick(location.href)) return;
    if (m?.op === "session") {
      flush();
      respond({rows:Array.from(seen.values(), metadata), busy:queue.length + current, truncated, disconnected});
    } else if (m?.op === "sources") {
      const wanted = new Set(m.urls);
      respond({files:Array.from(seen.values()).filter(r=>wanted.has(r.url) && r.state==="retrieved" && r.source)});
    }
  });
})();
