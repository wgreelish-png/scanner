"use strict";
globalThis.ScanCompare = (() => {
  const {pins} = ScanBaseline;
  const {date:checkpointDate, files:checkpoint} = ScanCheckpoint;
  const allowed = new Set(["listed","waiting","blocked","invalid","limit","retrieved","unavailable","redacted"]);
  function update(rows, data, now) {
    const a = ScanScope.asset(data?.url);
    if (!a || !allowed.has(data.state)) return;
    const baseline = checkpoint[a.name];
    const old = rows[a.name];
    if (!old && Object.keys(rows).length >= 512) return;
    const fresh = data.state === "retrieved";
    if (fresh && (typeof data.hash !== "string" || !/^[0-9a-f]{64}$/.test(data.hash) || !Number.isInteger(data.size) ||
                  data.size < 1 || data.size > 12 * 1024 * 1024)) return;
    const previous = old?.hash ?? baseline?.hash;
    const first = !old && !baseline;
    const row = rows[a.name] = old || {name:a.name, firstObserved:now, pending:null};
    if (a.url !== row.url || (fresh && data.hash !== row.hash)) row.revision = (row.revision || 0) + 1;
    row.lastObserved = now;
    // A declaration or an in-flight request cannot erase a verified result.
    if (old && data.state === "listed" && old.hash && old.url === a.url) return;
    if (old && data.state === "waiting" && old.state === "retrieved" && old.url === a.url) return;
    row.url = a.url;
    row.version = a.version;
    row.state = data.state;
    row.observation = data.state === "listed" ? "declared" : data.state === "redacted" ? "path only" : "requested";
    if (first) row.pending = "First seen";
    if (fresh) {
      if (previous && previous !== data.hash) {
        row.pending = "Changed";
        row.priorHash = previous;
      } else if (!previous && row.ackURL && !row.pending) {
        row.pending = "Now checked";
      } else if (row.pending === "Version only") {
        row.pending = null;
      }
      row.hash = data.hash;
      row.size = data.size;
      row.verifiedURL = a.url;
      row.verifiedVersion = a.version;
      row.verifiedAt = now;
      row.versusCheckpoint = !baseline ? "Outside checkpoint" : data.hash === baseline.hash ? "Same" : "Different";
    } else {
      const knownVersion = baseline?.versions.includes(a.version) || row.verifiedVersion === a.version;
      if (row.pending === "Version only" && knownVersion) row.pending = null;
      if (!row.pending && previous && a.version && !knownVersion && row.ackURL !== a.url) {
        row.pending = "Version only";
      }
    }
  }
  function acknowledge(rows, ids) {
    for (const {name,hash,url,pending,revision} of ids) {
      const row = rows[name];
      if (row && row.revision === revision && row.hash === hash && row.url === url && row.pending === pending) {
        row.pending = null;
        row.ackURL = url;
      }
    }
  }
  function audit(rows) {
    return {
      schema:2, name:"Quick Scan Watch", builds:ScanBaseline.builds,
      note:"Alerts compare public script hashes with the last verified observation or the checkpoint. The iOS upstream pins are a separate comparison. A version-only alert awaits a hash comparison. Unseen paths have no observation in this history.",
      checkpointDate,
      checkpointFileCount:Object.keys(checkpoint).length,
      upstreamDate:ScanBaseline.date,
      modules:Object.values(rows).map(r=>{
        const pin = pins[r.name];
        // A previously verified hash can be compared with a newer app build offline.
        const versusPin = !pin ? "Outside pin" : !r.hash ? null : r.hash === pin.hash ? "Same" : "Different";
        return {...r, versusPin, checkpointSHA256:checkpoint[r.name]?.hash || null,
          checkpointVersions:checkpoint[r.name]?.versions || [], upstreamSHA256:pin?.hash || null,
          upstreamVersion:pin?.version || null, appEdited:pin?.adapted || false, iosFeature:pin?.feature || null};
      }).sort((a,b)=>a.name.localeCompare(b.name)),
      unseen:Object.keys(checkpoint).filter(k=>!rows[k]).sort(),
      unseenIOSPins:Object.keys(pins).filter(k=>!rows[k]).sort()
    };
  }
  return {update,acknowledge,audit};
})();
