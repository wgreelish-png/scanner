"use strict";
const el = id => document.getElementById(id);
const send = message => chrome.runtime.sendMessage(message);
const tabs = document.querySelectorAll("[data-view]");
let view = "pending", model, busy = false, reading = false, stamp = "";
const labels = {
  retrieved:"Checked", listed:"Declared only", waiting:"Checking…", redacted:"Query omitted",
  blocked:"Blocked", unavailable:"Unavailable", invalid:"Invalid response", limit:"Size limit"
};
const failed = r => ["blocked","unavailable","invalid","limit","redacted"].includes(r.state);
function show(id, text) {
  if (el(id).textContent !== text) el(id).textContent = text;
}
function node(tag, text, className) {
  const n = document.createElement(tag);
  n.textContent = text;
  if (className) n.className = className;
  return n;
}
// Only list URLs declared in this tab. A saved hash from another version
// cannot verify the current response, including modules used inside workers.
function unverifiedIOSVersions(audit, observed) {
  const pins = new Map(audit.modules.filter(r=>r.upstreamSHA256).map(r=>[r.name,r.upstreamVersion]));
  const missing = [];
  for (const row of observed) {
    if (row.state !== "listed") continue;
    const asset = ScanScope.asset(row.url);
    if (asset && pins.has(asset.name)) {
      missing.push({name:asset.name, version:asset.version, url:asset.url, versionDiffersFromPin:asset.version !== pins.get(asset.name)});
    }
  }
  return missing.sort((a,b)=>Number(b.versionDiffersFromPin) - Number(a.versionDiffersFromPin) || a.url.localeCompare(b.url));
}
function render() {
  if (!model) return;
  const {audit, session, pending} = model;
  const rows = audit.modules;
  const available = session?.rows.filter(r=>r.exportable).length || 0;
  const errors = session?.rows.filter(failed).length || 0;
  const checked = session?.rows.filter(r=>r.state==="retrieved").length || 0;
  const declared = session?.rows.filter(r=>r.state==="listed").length || 0;
  let status = "Open Quick Scan or reload it to start watching.";
  if (session) {
    status = session.disconnected ? "Reload Quick Scan to reconnect the watcher."
      : session.truncated ? "Reached 160 URLs in this tab. Coverage is partial."
      : session.busy ? checked + " checked · " + session.busy + " checking in this tab…"
      : !session.rows.length ? "Watching this tab for scanner scripts…"
      : [checked+" checked in this tab", errors && errors+" unavailable", declared && declared+" declared only"].filter(Boolean).join(" · ");
  }
  el("status").classList.toggle("warn", Boolean(errors || session?.truncated || session?.disconnected));
  show("status", status);
  show("baselineInfo","Alerts use the last verified copy or the "+audit.checkpointDate+" checkpoint. All tracked shows Build "+audit.builds+" iOS pins.");
  show("count", String(pending.length));
  show("total", String(rows.length));
  for (const tab of tabs) tab.setAttribute("aria-pressed", String(tab.dataset.view === view));
  const list = el("list");
  const visible = view === "pending" ? pending : rows;
  const signature = JSON.stringify([view,visible.map(r=>[r.name,r.state,r.revision,r.pending,r.versusCheckpoint,r.versusPin])]);
  if (stamp !== signature) {
    stamp = signature;
    const items = visible.map(r=>{
      const article = document.createElement("article");
      const label = document.createElement("div");
      const last = r.name.lastIndexOf("/");
      const dir = last < 0 ? "" : r.name.slice(0,last)+" · ";
      label.append(node("strong",r.name.slice(last+1)),node("small",dir+labels[r.state]));
      if (view === "all") {
        const verdict = r.versusPin === "Same" ? "Matches iOS pin" : "Differs from iOS pin";
        const ios = !r.upstreamSHA256 ? "No iOS pin"
          : !r.hash ? "iOS comparison unverified"
          : r.state === "retrieved" ? verdict : "Last verified copy " + verdict[0].toLowerCase() + verdict.slice(1);
        label.append(node("small",ios));
      }
      const tag = r.pending || (failed(r) ? "Unchecked" : r.state !== "retrieved" ? "Unverified"
        : r.versusCheckpoint === "Same" ? "Matches checkpoint" : r.versusCheckpoint === "Different" ? "Differs from checkpoint" : "Outside checkpoint");
      article.append(label,node("span",tag,"tag"+(r.pending === "First seen"?" new":r.pending?" flag":"")));
      article.title = r.url + (r.hash ? "\nLast verified SHA-256 " + r.hash : "");
      return article;
    });
    if (!items.length) items.push(node("p", !rows.length ? "No scripts observed yet."
      : rows.some(failed) ? "No pending changes. Some checks are incomplete." : "No changes waiting for review."));
    list.replaceChildren(...items);
  }
  show("hint",available ? "ZIP includes the report and "+available+" verified script"+(available===1?"":"s")+" from this tab."
    : "Report only. Keep Quick Scan open to save verified scripts.");
  const missing = unverifiedIOSVersions(audit, session?.rows || []);
  el("missing").hidden = !missing.length;
  if (missing.length) {
    const different = missing.filter(r=>r.versionDiffersFromPin).length;
    show("missingTitle",missing.length+" declared iOS script"+(missing.length===1?"":"s")+" awaiting capture");
    show("missingPriority",different ? different+" with a different URL version "+(different===1?"appears":"appear")+" first." : "");
    show("missingURLs",missing.map(r=>r.url).join("\n"));
  }
  show("save",available ? "Save review ZIP" : "Save report ZIP");
  el("save").disabled = busy || !rows.length || !!session?.busy;
  el("ack").disabled = busy || !pending.length || !!session?.busy;
  el("ack").textContent = pending.length ? "Mark "+pending.length+" reviewed" : "Mark reviewed";
}
async function refresh() {
  if (busy || reading) return;
  reading = true;
  try {
    const [tab] = await chrome.tabs.query({active:true,currentWindow:true});
    const session = tab ? await chrome.tabs.sendMessage(tab.id,{op:"session"},{frameId:0}).catch(()=>null) : null;
    const audit = await send({op:"report"});
    if (!audit?.modules) throw new Error();
    if (busy) return;
    model = {audit,session,tabId:tab?.id,pending:audit.modules.filter(r=>r.pending)};
    render();
  } catch {
    show("status","Couldn’t read history. Reopen the extension.");
    el("save").disabled = el("ack").disabled = true;
  } finally { reading = false; }
}

async function save({audit,session,tabId}) {
  const observed = (session?.rows || []).map(r=>({...r}));
  const urls = observed.filter(r=>r.exportable).map(r=>r.url);
  const entries = [], used = new Set(), encoder = new TextEncoder();
  if (urls.length) {
    const {files} = await chrome.tabs.sendMessage(tabId,{op:"sources",urls},{frameId:0});
    const byURL = new Map(files.map(f=>[f.url,f]));
    for (const r of observed.filter(r=>r.exportable)) {
      const file = byURL.get(r.url), a = ScanScope.asset(r.url);
      if (!file || !a || r.name !== a.name || file.hash !== r.hash) throw new Error();
      const bytes = encoder.encode(file.source);
      if (r.size !== bytes.length || await ScanScope.digest(bytes) !== r.hash) throw new Error();
      const u = new URL(a.url);
      let path = "scanner/"+u.hostname+"/"+(a.version ? "v-"+a.version : "unversioned")+u.pathname;
      if (used.has(path.toLowerCase())) path = "alternate/"+entries.length+"/"+path;
      used.add(path.toLowerCase());
      r.archivePath = path;
      entries.push({path,bytes});
    }
  }
  const report = {...audit,exportedAt:new Date().toISOString(),tabAttached:!!session,
    truncated:!!session?.truncated,disconnected:!!session?.disconnected,currentTab:observed,
    unverifiedIOSVersions:unverifiedIOSVersions(audit,observed)};
  entries.push({path:"report.json",bytes:encoder.encode(JSON.stringify(report,null,2)+"\n")});
  const manifest = ["host,path,v,observation,verification,http_status,saved_file,bytes,sha256"];
  for (const r of observed) {
    const u = new URL(r.url);
    manifest.push([u.hostname,u.pathname,r.version,r.state==="listed"?"declared":r.state==="redacted"?"path only":"requested",
      r.state,r.http,r.archivePath,r.size,r.hash].map(x=>'"'+String(x??"").replaceAll('"','""')+'"').join(","));
  }
  entries.push({path:"manifest.csv",bytes:encoder.encode(manifest.join("\r\n")+"\r\n")});
  const url = URL.createObjectURL(QuickZip.build(entries));
  const link = document.createElement("a");
  link.href = url;
  link.download = "QuickScan-review-"+report.exportedAt.slice(0,19).replaceAll(":","-")+".zip";
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(()=>URL.revokeObjectURL(url),30000);
  show("result","Download requested. Review the ZIP before sharing.");
}
async function act(action) {
  if (busy || !model) return;
  busy = true;
  render();
  show("result","");
  try {
    if (action === "ack") {
      const ids = model.pending.map(({name,url,hash,pending,revision})=>({name,url,hash,pending,revision}));
      const reply = await send({op:"acknowledge",ids});
      if (!reply?.ok) throw new Error();
      show("result","Review saved. Future changes will still be flagged.");
    } else {
      show("result","Verifying export…");
      await save(model);
    }
  } catch { show("result","Couldn’t finish. Keep the same tab open and retry."); }
  finally { busy = false; refresh(); }
}
for (const tab of tabs) tab.addEventListener("click",()=>{view=tab.dataset.view;render();});
el("save").addEventListener("click",()=>act("save"));
el("ack").addEventListener("click",()=>act("ack"));
refresh();
setInterval(refresh,1800);
