"""Run the shipped dashboard control handlers with a small in-memory DOM."""

from pathlib import Path
import shutil
import subprocess
import unittest


@unittest.skipUnless(shutil.which("node"), "Node.js is required for dashboard JavaScript")
class ReviewControlsUI(unittest.TestCase):
    def run_checks(self, checks):
        page = Path(__file__).with_name("review_dashboard.html").read_text()
        self.assertIn('id="cancel-action" autofocus', page)
        self.assertIn('id="parallel" type="button" role="switch"', page)
        script = page.split("<script>")[1].split("</script>")[0].rstrip()
        self.assertTrue(script.endswith("poll();"))
        run = subprocess.run(["node"], input=DOM + script.removesuffix("poll();") + SETUP + checks + FINISH,
                             capture_output=True, text=True, timeout=15)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "done")

    def test_control_confirmation_scope_and_recovery(self):
        self.run_checks(CHECKS)

    def test_parallel_switch_for_current_review_only(self):
        self.run_checks(PARALLEL)

    def test_picker_scopes_exact_phones_and_duplicate_start_protection(self):
        self.run_checks(PICKER)

    def test_retry_uses_only_the_original_run_and_recovers_from_rejected_starts(self):
        self.run_checks(RETRY)

    def test_retry_uses_each_phones_own_capture_plan(self):
        self.run_checks(RETRY_SCREENS)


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

SETUP = r"""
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
"""

RETRY = r"""
  const panel = $("retry-panel"), button = $("retry-failed");
  const launcher = {run:"previous", token:"local-token", retry_count:5};
  state.launcher = launcher;
  for (const status of ["running", "paused", "stopping", "queued"]) {
    state.status = status;
    render();
    assert.ok(panel.hidden); // Partial failure counts cannot launch a retry.
  }
  state.status = "failed";
  for (const count of [undefined, 0, -1, 1.5, "2"]) {
    state.launcher = {...launcher, retry_count:count};
    render();
    assert.ok(panel.hidden);
  }
  state.launcher = launcher;
  render();
  assert.ok(!panel.hidden && !button.disabled);
  assert.equal($("retry-label").textContent, "Retry failed tests (5)");
  const stale = button.onclick;
  state.launcher = {...launcher, run:"next"};
  render();
  await stale();
  assert.equal(posts.length, 0);
  let refreshed = 0;
  global.fetch = async (url, options) => {
    if (url === "/api/status") {
      refreshed++;
      return {ok:true, json:async () => result === 202 ?
        {...state, started:2, status:"running", launcher:null, retry_of:"next"} : state};
    }
    if (url === "/api/phones") return {ok:true, json:async () => ({
      phones:{compact:["iPhone 13 mini@27.0"],standard:[],large:[]}, scopes:{quick:150}
    })};
    posts.push({url, options});
    return {ok:result === 202, json:async () => ({message:"The original run is unavailable."})};
  };
  await choosePhones();
  assert.ok(!$("picker").hidden && !panel.hidden);
  result = 409;
  const attempt = button.onclick();
  assert.ok(button.disabled && $("choose-phones").disabled && $("picker").hidden);
  await Promise.all([attempt, button.onclick(), choosePhones()]);
  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, "/api/retry");
  assert.equal(posts[0].options.method, "POST");
  assert.equal(posts[0].options.headers["X-Review-Token"], "local-token");
  assert.deepEqual(JSON.parse(posts[0].options.body), {run:"next"});
  assert.equal($("retry-error").textContent, "The original run is unavailable.");
  assert.ok(!button.disabled && !$("choose-phones").disabled);
  result = 202;
  await button.onclick();
  assert.equal(posts.length, 2);
  assert.equal(refreshed, 2);
  assert.ok(panel.hidden && $("retry-error").hidden);
  assert.equal($("heading").textContent, "Full review · Retry");
  assert.equal($("retry-source").textContent, "Retry of next");
  assert.equal(state.status, "running");
  state = {status:"idle", launcher:null};
  render();
  assert.ok($("retry-source").hidden);
"""

RETRY_SCREENS = r"""
  state.retry_of = "previous";
  state.expected = ["01-setup", "02-settings", "03-preview"];
  state.rows[0].expected = ["02-settings", "03-preview"];
  state.rows[0].confirmed = 1;
  state.rows[1].expected = ["01-setup"];
  state.rows[1].confirmed = 1;
  // Third row has no override and must still show the complete original plan.
  state.rows[2].confirmed = 0;
  render();
  assert.equal($("captures").children[0], "2");
  assert.equal($("captures").children[1].textContent, " / 6");
  assert.equal($("capture-summary").textContent, "6 planned for this retry");
  const captures = $("runs").children.map(row => row.children[3]);
  assert.deepEqual(captures.map(c => c.textContent), ["1 / 2", "1 / 1", "0 / 3"]);
  assert.deepEqual(captures.map(c => c.children[0].children[0].style.width), ["50%", "100%", "0%"]);
  const listed = () => $("items").children.map(item => item.children[0].textContent);
  tab = "screens";
  details(state.rows[0]);
  assert.deepEqual(listed(), ["02-settings", "03-preview"]);
  state.rows[0].expected = ["03-preview"];
  details(state.rows[0]);
  assert.deepEqual(listed(), ["03-preview"]);
  $("runs").children[1].onclick();
  tab = "screens";
  details(state.rows[1]);
  assert.deepEqual(listed(), ["01-setup"]);
"""

PICKER = r"""
  const launcher = {run:"previous", token:"only-this-dashboard"};
  state.status = "failed";
  state.launcher = launcher;
  const inventory = {phones:{compact:["iPhone 13 mini@26.2"], standard:["iPhone 16 Pro@27.0"], large:[]},
                     scopes:{quick:150,full:150,scanner:5}};
  global.fetch = async (url, options) => {
    if (url === "/api/status") return {ok:true, json:async () => state};
    assert.equal(options.headers["X-Review-Token"], launcher.token);
    if (url === "/api/phones") return {ok:true, json:async () => inventory};
    assert.equal(url, "/api/start");
    posts.push(JSON.parse(options.body));
    return {ok:result===202, json:async () => ({message:"Review changed"})};
  };
  render();
  assert.ok(!$("choose-phones").hidden);
  await $("choose-phones").onclick();
  assert.ok($("start-review").disabled && $("pick-large").disabled);
  assert.equal($("pick-standard").children[1].textContent, "iPhone 16 Pro · iOS 27.0");
  $("cancel-picker").onclick();
  assert.ok($("picker").hidden && !posts.length);
  await choosePhones();
  $("pick-compact").value = "iPhone 13 mini@26.2";
  $("pick-compact").onchange();
  assert.match($("picker-summary").textContent, /1 phone · 300 screenshots/);
  assert.ok($("picker-scheduling").hidden);
  $("review-scope").value = "scanner";
  $("pick-standard").value = "iPhone 16 Pro@27.0";
  $("pick-standard").onchange();
  assert.match($("picker-summary").textContent, /2 phones · 10 screenshots/);
  assert.ok(!$("picker-scheduling").hidden);
  $("picker-parallel").checked = false;
  result = 409;
  await $("start-review").onclick();
  assert.ok(!$("start-review").disabled);
  assert.equal($("picker-error").textContent, "Review changed");
  result = 202;
  await Promise.all([$("start-review").onclick(), $("start-review").onclick()]);
  assert.equal(posts.length, 2);
  assert.deepEqual(posts[1], {run:"previous", scope:"scanner",
    phones:["iPhone 13 mini@26.2","iPhone 16 Pro@27.0"], parallel:false});
  assert.ok($("picker").hidden);
  await choosePhones();
  state.status = "running";
  state.launcher = null;
  render();
  assert.ok($("picker").hidden && $("choose-phones").hidden);
"""

CHECKS = r"""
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
"""

PARALLEL = r"""
  const toggle = $("parallel");
  state.controls = live;
  render();
  assert.ok(toggle.hidden); // Older runner or fixed serial limit.
  const sample = state.scheduler;
  state.scheduler = null;
  state.controls = {...live, parallel:true};
  render();
  assert.ok(!toggle.hidden && !$("scheduler").hidden);
  state.scheduler = sample;
  render();
  assert.equal(toggle["aria-checked"], "true");
  assert.equal($("parallel-state").textContent, "On");
  const stale = toggle.onclick;
  state.controls = {...live, parallel:true, run:"next"};
  render();
  await stale();
  assert.equal(posts.length, 0);
  const sent = toggle.onclick();
  assert.ok(!modal.open && toggle.disabled && stop(all).disabled);
  state.controls.parallel = false;
  await Promise.all([sent, toggle.onclick()]);
  await new Promise(setImmediate);
  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, "/api/control");
  assert.equal(posts[0].options.method, "POST");
  assert.equal(posts[0].options.headers["X-Review-Token"], live.token);
  assert.deepEqual(JSON.parse(posts[0].options.body), {run:"next", target:"all", action:"serial"});
  assert.equal(toggle["aria-checked"], "false");
  assert.equal($("parallel-state").textContent, "Off");
  assert.match($("schedule-mode").textContent, /Switching to one phone/);
  state.scheduler = {...sample, mode:"serial", limit:1};
  render();
  assert.equal($("schedule-mode").textContent, "One phone at a time");
  details(state.rows[1]);
  assert.match($("activity").textContent, /next in line/);
  state.scheduler = {...state.scheduler, paused:[], pausing:["standard"]};
  details(state.rows[1]);
  assert.match($("activity").textContent, /one phone/);
  result = 409;
  await toggle.onclick();
  await new Promise(setImmediate);
  assert.equal($("control-note").textContent, "No longer active");
  assert.ok(!toggle.disabled && toggle["aria-checked"] === "false");
  result = 202;
  const retry = toggle.onclick();
  state.controls.parallel = true;
  state.scheduler = sample;
  await retry;
  await new Promise(setImmediate);
  assert.deepEqual(JSON.parse(posts[2].options.body), {run:"next", target:"all", action:"auto"});
  assert.equal(toggle["aria-checked"], "true");
  assert.match($("schedule-mode").textContent, /Automatic/);
  state.controls.jobs.all = "stopping";
  render();
  assert.ok(toggle.hidden);
  state.controls.jobs.all = "ready";
  state.status = "interrupted";
  render();
  assert.ok(toggle.hidden);
  state.status = "running";
  global.fetch = async () => { throw new Error("disconnected"); };
  await poll();
  assert.ok(toggle.hidden && $("scheduler").hidden);
"""

FINISH = r"""
  console.log("done");
})().catch(e => { console.error(e); process.exitCode = 1; });
"""
