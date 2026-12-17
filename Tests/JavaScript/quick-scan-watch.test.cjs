"use strict";

const assert = require("node:assert/strict");
const {execFileSync} = require("node:child_process");
const { createHash } = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const root = path.join(__dirname, "../../tools/quick-scan-watch/extension");
const assetRoot = "https://tcgtracking.com/newscanplus/assets/";
const observed = "2026-12-15T20:00:00Z";
const hashA = "a".repeat(64), hashB = "b".repeat(64);

function load(context = vm.createContext({URL})) {
  for (const file of ["baseline.js", "checkpoint.js", "scope.js", "compare.js"]) {
    vm.runInContext(fs.readFileSync(path.join(root,file),"utf8"), context, {filename:file});
  }
  return context;
}

function url(name, version) { return assetRoot + name + "?v=" + version; }
function retrieved(url, hash) { return {url, hash, size: 4321, state:"retrieved"}; }

test("December 15 checkpoint retains all verified fingerprints and route aliases", () => {
  const {ScanCheckpoint, ScanScope} = load();
  const names = Object.keys(ScanCheckpoint.files).sort();
  assert.equal(ScanCheckpoint.date, "2026-12-15");
  assert.equal(names.length, 96);
  const entries = names.map(name => {
    const {hash, versions} = ScanCheckpoint.files[name];
    return [name, hash, [...versions].sort()];
  });
  const digest = createHash("sha256").update(JSON.stringify(entries)).digest("hex");
  assert.equal(digest, "fca77e1e79a8a684f24a5c2c01ee04782150d3c5eafab12f5d1e3c2b8925919f");
  let aliases = 0;
  for (const [name, entry] of Object.entries(ScanCheckpoint.files)) {
    for (const version of entry.versions) {
      assert.equal(ScanScope.asset(url(name,version))?.version, version, `${name} ${version}`);
      aliases++;
    }
  }
  assert.equal(aliases, 102);
});

test("the generated iOS comparison exactly mirrors the released scanner manifest", () => {
  const {ScanScope, ScanBaseline} = load();
  const runtime = JSON.parse(fs.readFileSync(path.join(__dirname, "../../CardShowScanner/Resources/ScannerRuntime/manifest.json")));
  assert.match(ScanBaseline.builds, /^[1-9]\d*$/);
  assert.equal(ScanBaseline.date, runtime.retrieved);
  assert.equal(Object.keys(ScanBaseline.pins).length, runtime.files.length);
  for (const file of runtime.files) {
    const {name, version} = ScanScope.asset(file.url);
    const pin = ScanBaseline.pins[name];
    assert.deepEqual(Object.keys(pin).sort(), ["adapted","feature","hash","version"]);
    assert.equal(file.path, "/newscanplus/assets/" + name);
    assert.equal(pin.version, version);
    assert.equal(pin.hash, file.upstream_sha256 ?? file.sha256);
    assert.equal(pin.feature, file.feature);
    assert.equal(pin.adapted, Object.hasOwn(file, "adaptation") || Object.hasOwn(file, "upstream_sha256"));
  }
  execFileSync(process.execPath, [path.join(root, "../sync-baseline.cjs"), ScanBaseline.builds, "--check"]);
});

test("all 96 checkpoint matches produce zero alerts and retain independent iOS results", () => {
  const {ScanCheckpoint, ScanBaseline, ScanCompare} = load();
  const rows = {};
  for (const [name, entry] of Object.entries(ScanCheckpoint.files)) {
    for (const version of entry.versions) {
      const resource = url(name,version);
      ScanCompare.update(rows, {url:resource,state:"listed"}, observed);
      assert.equal(rows[name].pending,null,`known alias ${name} ${version}`);
      ScanCompare.update(rows, retrieved(resource,entry.hash), observed);
      assert.equal(rows[name].pending,null);
      assert.equal(rows[name].versusCheckpoint,"Same");
    }
  }
  const audit = ScanCompare.audit(rows);
  assert.equal(audit.checkpointDate,"2026-12-15");
  assert.equal(audit.checkpointFileCount,96);
  assert.equal(audit.modules.length,96);
  assert.equal(audit.unseen.length,0);
  assert.equal(audit.builds, ScanBaseline.builds);
  const pinned = Object.keys(ScanBaseline.pins);
  const unseenPins = pinned.filter(name=>!ScanCheckpoint.files[name]).sort();
  assert.deepEqual(Array.from(audit.unseenIOSPins), unseenPins);
  assert.equal(audit.modules.filter(row=>row.versusPin==="Outside pin").length, 96 - (pinned.length - unseenPins.length));
  for (const row of audit.modules) {
    const pin = ScanBaseline.pins[row.name];
    assert.equal(row.versusPin, pin ? (pin.hash === row.hash ? "Same" : "Different") : "Outside pin");
    assert.equal(row.iosFeature,pin?.feature ?? null);
    assert.equal(row.upstreamSHA256,pin?.hash ?? null);
    assert.equal(row.appEdited,pin?.adapted ?? false);
    assert.equal(row.checkpointSHA256,ScanCheckpoint.files[row.name].hash);
  }
});

test("same-v changes alert against checkpoint, then against the most recently verified bytes", () => {
  const {ScanCheckpoint, ScanBaseline, ScanCompare} = load();
  const name = "js/core/frame.js", entry = ScanCheckpoint.files[name], resource = url(name,entry.versions[0]);
  const rows = {};
  // A future iOS baseline can move independently of the fixed December alert checkpoint.
  const ios = hashA;
  ScanBaseline.pins[name].hash = ios;
  ScanCompare.update(rows, retrieved(resource,ios), observed);
  assert.equal(rows[name].pending,"Changed");
  assert.equal(rows[name].versusCheckpoint,"Different");
  assert.equal(ScanCompare.audit(rows).modules[0].versusPin,"Same");
  assert.equal(rows[name].priorHash,entry.hash);
  const old = ScanCompare.audit(rows).modules[0];
  ScanCompare.acknowledge(rows,[old]);
  assert.equal(rows[name].pending,null);
  ScanCompare.update(rows, retrieved(resource,ios), observed);
  assert.equal(rows[name].pending,null);
  ScanCompare.update(rows, retrieved(resource,hashB), observed);
  assert.equal(rows[name].priorHash,ios);
  assert.equal(rows[name].pending,"Changed");
  ScanCompare.update(rows, retrieved(resource,ios), observed);
  ScanCompare.acknowledge(rows,[old]);
  assert.equal(rows[name].pending,"Changed");
});

test("an unknown version awaits verification, even on a previously web-only module", () => {
  const {ScanCheckpoint, ScanCompare} = load();
  const name = "js/app/mobile.js", entry = ScanCheckpoint.files[name];
  const resource = url(name,"2050000000");
  const rows = {};
  ScanCompare.update(rows,{url:resource,state:"waiting"},observed);
  assert.equal(rows[name].pending,"Version only");
  assert.equal(rows[name].hash,undefined);
  ScanCompare.update(rows,retrieved(resource,entry.hash),observed);
  assert.equal(rows[name].pending,null);
  assert.equal(rows[name].versusCheckpoint,"Same");

  const differing = {};
  ScanCompare.update(differing,{url:resource,state:"blocked"},observed);
  assert.equal(differing[name].pending,"Version only");
  ScanCompare.update(differing,retrieved(resource,hashA),observed);
  assert.equal(differing[name].pending,"Changed");
  assert.equal(differing[name].priorHash,entry.hash);
});

test("paths absent from checkpoint alert, preserve saved acknowledgement, and report confirmed bytes", () => {
  const {ScanCompare, ScanBaseline} = load();
  const name = "js/app/future-feature.js", resource = url(name,"25"), rows = {};
  ScanCompare.update(rows,{url:resource,state:"listed"},observed);
  assert.equal(rows[name].pending,"First seen");
  ScanCompare.acknowledge(rows,[ScanCompare.audit(rows).modules[0]]);
  assert.equal(rows[name].pending,null);
  ScanCompare.update(rows,retrieved(resource,hashA),observed);
  assert.equal(rows[name].pending,"Now checked");
  assert.equal(rows[name].versusCheckpoint,"Outside checkpoint");
  const audit = ScanCompare.audit(rows);
  assert.equal(audit.unseen.length,96);
  assert.equal(audit.unseenIOSPins.length,Object.keys(ScanBaseline.pins).length);
  assert.equal(audit.modules[0].checkpointSHA256,null);
  assert.equal(audit.modules[0].upstreamSHA256,null);
});

test("query exceptions are exact and add no extra query parameters", () => {
  const {ScanScope} = load();
  const manifest = JSON.parse(fs.readFileSync(path.join(root,"manifest.json"),"utf8"));
  assert.deepEqual(manifest.permissions, ["storage"]);
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(ScanScope.quick("https://tcgtracking.com/newscanplus/quick"), true);
  assert.equal(ScanScope.quick("https://tcgtracking.com/newscanplus/quickly"), false);
  for (const invalid of ["https://example.org/newscanplus/assets/js/app/quickscan.js", "https://tcgtracking.com/api/account.js",
    "https://guest:secret@tcgtracking.com/newscanplus/assets/js/app/quickscan.js", assetRoot + "js/app/quickscan.js?token=abc"]) {
    assert.equal(ScanScope.asset(invalid), null, invalid);
  }
  for (const version of ["20261029gate","20261204hires","20261020set3","20261020lock"]) {
    const base = assetRoot + "js/app/quickscan.js";
    assert.equal(ScanScope.asset(base + "?v=" + version)?.version, version);
    for (const invalid of ["?V="+version, "?v="+version.toUpperCase(), "?v="+version+"x", "?v="+version+"&x=abc", "?v="+version+"&v=7", "?v="+version.slice(0,7)+"%31f"]) {
      assert.equal(ScanScope.asset(base+invalid),null,invalid);
    }
  }
});

test("background uses a checkpoint history without mutating prior-version storage", async () => {
  let receiver;
  const stored = {rows:{"historic.js":{pending:"Changed"}}};
  const context = vm.createContext({URL,chrome:{
    runtime:{getURL:(p)=>"chrome-extension://w/"+p,onMessage:{addListener:r=>{receiver=r;}}},
    storage:{local:{get:async k=>({[k]:stored[k]}),set:async value=>Object.assign(stored,value)}},
    action:{setBadgeText:async()=>{},setBadgeBackgroundColor:async()=>{}}
  }});
  context.importScripts = (...files)=>files.forEach(f=>vm.runInContext(fs.readFileSync(path.join(root,f),"utf8"),context,{filename:f}));
  vm.runInContext(fs.readFileSync(path.join(root,"background.js"),"utf8"),context,{filename:"background.js"});
  assert.equal(typeof receiver,"function");
  const name = "js/app/mobile.js", sampled = context.ScanCheckpoint.files[name];
  const post = (message,sender) => new Promise(resolve=>receiver(message,sender,resolve));
  const row = {...retrieved(url(name,sampled.versions[0]),sampled.hash), source:"arbitrary script body"};
  const response = await post({op:"observe",items:[row]},
    {url:"https://tcgtracking.com/newscanplus/quick",frameId:0});
  assert.equal(response.ok,true);
  assert.equal(stored.rows["historic.js"].pending,"Changed");
  assert.equal(stored["rows:2026-12-15"][name].pending,null);
  assert.equal(stored["rows:2026-12-15"][name].source,undefined);
  const audit = await post({op:"report"},{url:"chrome-extension://w/popup.html"});
  assert.equal(audit.modules.length,1);
  assert.equal(audit.modules[0].name,name);
});

function popupHarness(getAudit, getSession = () => null) {
  class Element {
    children = [];
    listeners = {};
    classList = {toggle() {}};
    append(...nodes) { this.children.push(...nodes); }
    replaceChildren(...nodes) { this.children = nodes; }
    addEventListener(event, listener) { this.listeners[event] = listener; }
    setAttribute() {}
  }
  const selectors = new Map();
  const element = (id) => {
    if (!selectors.has(id)) selectors.set(id,new Element());
    return selectors.get(id);
  };
  const review = new Element(), all = new Element();
  review.dataset = {view:"pending"}; all.dataset = {view:"all"};
  const context = load(vm.createContext({URL, document:{getElementById:element,querySelectorAll:()=>[review,all],createElement:()=>new Element()},
    setInterval() {}, chrome:{tabs:{query:async()=>[{id:7}], sendMessage:async()=>getSession()},runtime:{sendMessage:async()=>getAudit()}}}));
  function start() {
    vm.runInContext(fs.readFileSync(path.join(root,"popup.js"),"utf8"), context, {filename:"popup.js"});
    return new Promise(resolve=>setImmediate(resolve));
  }
  return {context, element, all, start};
}

test("upgrade corrects a saved iOS mismatch in All tracked without reopening a reviewed alert", async () => {
  const {context, element, all, start} = popupHarness(()=>audit);
  const name = "js/core/frame.js", sampled = context.ScanCheckpoint.files[name], rows = {};
  context.ScanBaseline.pins[name].hash = sampled.hash; // The new build has adopted these verified bytes.
  context.ScanCompare.update(rows,retrieved(url(name,sampled.versions[0]),sampled.hash),observed);
  rows[name].versusPin = "Different"; // Stored by version 1.1 against the previous iOS build.
  rows[name].ackURL = rows[name].url;
  const before = JSON.stringify(rows);
  const audit = context.ScanCompare.audit(rows);
  assert.equal(audit.modules[0].versusPin, "Same");
  assert.equal(audit.modules[0].appEdited, true);
  assert.equal(JSON.stringify(rows), before);
  await start();
  assert.equal(element("count").textContent,"0");
  assert.equal(element("list").children[0].textContent,"No changes waiting for review.");
  all.listeners.click();
  const row = element("list").children[0];
  assert.equal(row.children[1].textContent,"Matches checkpoint");
  assert.ok(row.children[0].children.some(child=>child.textContent === "Matches iOS pin"));
});

test("popup lists declared public iOS scripts and prioritizes changed URL versions across worker capture gaps", async () => {
  const script = "js/app/scan-engine.js", other = "js/app/mobile.js";
  const {context, element, start} = popupHarness(()=>audit, ()=>session);
  const known = context.ScanBaseline.pins[script];
  const current = url(script, "1999999999");
  const rows = {};
  const session = {rows: [
    {url:current,state:"listed"}, {url:url(script,known.version),state:"listed"},
    {url:url(other,"1999999999"),state:"listed"}, {url:current+"&token=private",state:"listed"}
  ]};
  // This module was verified on a previous visit; its old hash is still available in history.
  context.ScanCompare.update(rows,retrieved(url(script,known.version),known.hash),observed);
  context.ScanCompare.update(rows,{url:current,state:"listed"},observed);
  const audit = context.ScanCompare.audit(rows);
  await start();
  assert.equal(element("missing").hidden,false);
  assert.equal(element("missingTitle").textContent,"2 declared iOS scripts awaiting capture");
  assert.equal(element("missingURLs").textContent,current+"\n"+url(script,known.version));
  assert.deepEqual(JSON.parse(JSON.stringify(context.unverifiedIOSVersions(audit,session.rows))),[
    {name:script,version:"1999999999",url:current,versionDiffersFromPin:true},
    {name:script,version:known.version,url:url(script,known.version),versionDiffersFromPin:false}
  ]);
  session.rows[0] = retrieved(current,hashA);
  session.rows[1] = retrieved(url(script,known.version),known.hash);
  await vm.runInContext("refresh()",context);
  assert.equal(element("missing").hidden,true);
});

test("ZIP export stores UTF-8 names and bytes and rejects unsafe or duplicate paths", async () => {
  const context = vm.createContext({Blob, TextEncoder});
  vm.runInContext(fs.readFileSync(path.join(root,"zip.js"),"utf8"), context, {filename:"zip.js"});
  const {build} = context.QuickZip;
  const filename = "scripts/Pokémon.js";
  const bytes = new TextEncoder().encode("123456789");
  const archive = build([{path:filename, bytes}]);
  assert.equal(archive.type,"application/zip");
  const output = Buffer.from(await archive.arrayBuffer());
  assert.equal(output.readUInt32LE(0),0x04034b50);
  assert.equal(output.readUInt16LE(6),0x0800);
  assert.equal(output.readUInt32LE(14),0xcbf43926);
  const nameLength = output.readUInt16LE(26);
  assert.equal(output.subarray(30,30 + nameLength).toString(),filename);
  assert.equal(output.subarray(30 + nameLength,30 + nameLength + bytes.length).toString(),"123456789");
  assert.equal(output.readUInt32LE(output.length - 22),0x06054b50);
  assert.throws(()=>build([{path:"../script.js",bytes}]), {name:"TypeError"});
  assert.throws(()=>build([{path:filename,bytes},{path:filename.toLowerCase(),bytes}]), {name:"TypeError"});
});
