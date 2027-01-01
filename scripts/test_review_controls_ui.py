"""Run the shipped dashboard control handlers with a small in-memory DOM."""

from pathlib import Path
import shutil
import subprocess
import unittest


class ReviewControlsUI(unittest.TestCase):
    @unittest.skipUnless(shutil.which("node"), "Node.js is required for dashboard JavaScript")
    def test_control_confirmation_scope_and_recovery(self):
        page = Path(__file__).with_name("review_dashboard.html").read_text()
        self.assertIn('id="cancel-action" autofocus', page)
        script = page.split("<script>")[1].split("</script>")[0].rstrip()
        self.assertTrue(script.endswith("poll();"))
        run = subprocess.run(["node"], input=DOM + script.removesuffix("poll();") + CHECKS,
                             capture_output=True, text=True, timeout=15)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "done")


DOM = r"""
"use strict";
const assert = require("node:assert/strict");
class Node {
  constructor() { this.children = []; this.dataset = {}; this.style = {}; }
  setAttribute(k,v) { this[k] = v; }
  append(...nodes) { this.children.push(...nodes); }
  prepend(...nodes) { this.children.unshift(...nodes); }
  replaceChildren(...nodes) { this.children = nodes; }
  contains() { return false; }
  showModal() { this.open = true; }
  close() { this.open = false; }
}
const nodes = new Map();
const document = {
  getElementById(id) {
    if (!nodes.has(id)) nodes.set(id, new Node());
    return nodes.get(id);
  },
  createElement: () => new Node(), createElementNS: () => new Node(), querySelectorAll: () => []
};
const location = new URL("http://127.0.0.1:8765/");
const setTimeout = () => {}, clearTimeout = () => {};
"""

CHECKS = r"""
(async () => {
  const jobs = {all:"ready", compact:"ready", standard:"ready", large:"ready"};
  const live = {run:"first", token:"secret", jobs};
  const posts = [];
  let result = 202;
  const all = $("review-controls"), phones = $("phone-controls"), modal = $("confirm");
  const stop = group => group.children.find(b => b.className === "action stop");
  const kill = group => group.children.find(b => b.className === "action kill");
  const confirm = () => $("proceed").onclick();
  state = {status:"running", scope:"full", started:1, elapsed:5, expected:[], logs:{}, tail:[],
           devices:{compact:"iPhone 13 mini", standard:"iPhone 14 Pro", large:"iPhone 17 Pro Max"},
           scheduler:{mode:"auto", limit:3, active:["compact"], paused:["standard"], pausing:[], waiting:["large"]}};
  state.rows = Object.keys(state.devices).map(device => ({
    device, appearance:"dark", status:device === "large" ? "queued" : "running",
    confirmed:null, missing:[], errors:[], tests:[], saved:[], images:{}
  }));
  global.fetch = async (url, options) => {
    if (url === "/api/status") return {ok:true, json:async () => state};
    posts.push({url, options});
    return {status:result, json:async () => ({message:result === 202 ? "Requested" : "No longer active"})};
  };
  render();
  assert.ok(all.hidden && phones.hidden); // Older runners.
  state.controls = live;
  render();
  assert.equal(phones.children.length, 3);
  assert.ok(!kill(phones.children[2])); // Queued jobs can only be stopped.
  stop(phones.children[2]).onclick();
  assert.match($("consequence").textContent, /queued/);
  $("cancel-action").onclick();
  assert.ok(!modal.open);
  kill(all).onclick();
  assert.match($("question").textContent, /entire review/);
  assert.match($("consequence").textContent, /lose unfinished results/);
  state.controls = {...live, run:"next"};
  render();
  assert.ok(!modal.open);
  await confirm();
  assert.equal(posts.length, 0);

  // A paused phone can be stopped. A repeated click cannot send another request.
  state.controls = live;
  render();
  stop(phones.children[1]).onclick();
  assert.match($("question").textContent, /standard/);
  assert.match($("consequence").textContent, /iPhone 14 Pro/);
  assert.equal(posts.length, 0);
  const sent = confirm();
  assert.ok(stop(all).disabled);
  jobs.standard = "stopping";
  await Promise.all([sent, confirm()]);
  await new Promise(setImmediate);
  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, "/api/control");
  const options = posts[0].options;
  assert.equal(options.method, "POST");
  assert.equal(options.headers["X-Review-Token"], live.token);
  assert.deepEqual(JSON.parse(options.body), {run:"first", action:"stop", target:"standard"});
  assert.equal(phoneStatus(state.rows[1]), "stopping");
  assert.ok(stop(phones.children[1]).disabled);
  assert.ok(!kill(phones.children[1]).disabled);
  kill(phones.children[1]).onclick();
  await confirm();
  await new Promise(setImmediate);
  assert.deepEqual(JSON.parse(posts[1].options.body), {run:"first", action:"kill", target:"standard"});

  result = 409;
  kill(all).onclick();
  await confirm();
  await new Promise(setImmediate);
  assert.deepEqual(JSON.parse(posts[2].options.body), {run:"first", action:"kill", target:"all"});
  assert.equal($("control-note").textContent, "No longer active");
  state.controls = {...live, jobs:{all:"stopping"}};
  state.scheduler = null;
  render();
  assert.ok(phones.hidden && stop(all).disabled && !kill(all).disabled);
  assert.equal(phoneStatus(state.rows[0]), "stopping");
  state.controls = live;
  render();
  stop(all).onclick();
  global.fetch = async () => { throw new Error("disconnected"); };
  await poll();
  assert.ok(all.hidden && phones.hidden && !modal.open);
  assert.equal(posts.length, 3);
  state.controls = live;
  state.status = "interrupted";
  render();
  assert.ok(all.hidden && phones.hidden);
  console.log("done");
})().catch(e => { console.error(e); process.exitCode = 1; });
"""
