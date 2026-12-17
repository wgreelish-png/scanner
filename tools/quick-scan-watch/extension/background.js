"use strict";
importScripts("baseline.js","checkpoint.js","scope.js","compare.js");
const historyKey = "rows:" + ScanCheckpoint.date;
let queue=Promise.resolve();
function serial(fn) {
  const next=queue.then(fn,fn);
  queue=next.catch(()=>{});
  return next;
}
async function handle(m,sender) {
  const isPopup=sender.url === chrome.runtime.getURL("popup.html");
  const {[historyKey]:rows = {}}=await chrome.storage.local.get(historyKey);
  if (m?.op === "observe" && sender.frameId === 0 && ScanScope.quick(sender.url)) {
    for (const item of m.items.slice(0,256)) ScanCompare.update(rows,item,new Date().toISOString());
  } else if (m?.op === "acknowledge" && isPopup) {
    ScanCompare.acknowledge(rows,m.ids);
  } else if (m?.op === "report" && isPopup) {
    return ScanCompare.audit(rows);
  } else return {error:true};
  await chrome.storage.local.set({[historyKey]:rows});
  const all=Object.values(rows);
  const pending=all.filter(r=>r.pending).length;
  const blocked=all.some(r=>["blocked","invalid","unavailable","limit","redacted"].includes(r.state));
  await chrome.action.setBadgeBackgroundColor({color:pending?"#AB4313":"#68528C"});
  await chrome.action.setBadgeText({text:pending?String(pending):blocked?"?":""});
  return {ok:true};
}
chrome.runtime.onMessage.addListener((m,sender,respond)=>{
  serial(()=>handle(m,sender)).then(respond,()=>respond({error:true}));
  return true;
});
