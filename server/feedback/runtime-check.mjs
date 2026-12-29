import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { Miniflare, Response } from 'miniflare';

// Run the Worker, SQLite Durable Object, and fetch validation inside workerd.
// Intercept only outbound HTTP, so the test cannot contact a live repository.
test('workerd rejects redirects, delivers a queued report and returns the same receipt on retry', async t => {
  const name = 'fixture/PokeDen-Feedback';
  const repo = 'https://api.github.com/repos/' + name;
  const calls = [];
  let issue;
  let redirect = true;
  const worker = new Miniflare({
    modules: true,
    script: readFileSync(new URL('worker.mjs', import.meta.url), 'utf8'),
    compatibilityDate: '2025-06-01',
    host: '127.0.0.1',
    durableObjects: { RECEIPTS: { className: 'FeedbackReceipt', useSQLite: true } },
    ratelimits: {
      FEEDBACK_LIMIT: { namespace_id: '15401', simple: { limit: 60, period: 60 } },
      SUBMISSION_LIMIT: { namespace_id: '15402', simple: { limit: 6, period: 60 } }
    },
    bindings: { GITHUB_REPOSITORY: name, GITHUB_TOKEN: 'synthetic-token' },
    outboundService: async request => {
      calls.push(request.url);
      if (request.url === repo) {
        if (redirect) return Response.redirect('https://elsewhere.example/', 302);
        return Response.json({ id: 42, full_name: name, private: true, visibility: 'private', has_issues: true });
      }
      if (request.method === 'POST' && request.url === repo + '/issues') {
        issue = { ...await request.json(), number: 12, state: 'open', repository_url: repo };
        return Response.json(issue, { status: 201 });
      }
      if (request.url === repo + '/issues/12') return Response.json(issue);
      return new Response(null, { status: 404 });
    }
  });
  t.after(() => worker.dispose());
  const url = 'https://local.test/v1/feedback';
  const id = crypto.randomUUID().toUpperCase();
  const headers = { 'Content-Type': 'application/json', Authorization: 'Bearer ' + crypto.randomUUID().toUpperCase() };
  const body = JSON.stringify({ id, screen: 'Scanner', kind: 'Bug', summary: 'Sample report' });
  const send = () => worker.dispatchFetch(url, { method: 'POST', headers, body });
  const failure = await send();
  assert.equal(failure.status, 503);
  assert.deepEqual(calls, [repo]);
  assert.equal((await failure.json()).code, 'github_repository');
  redirect = false;
  for (const status of [201, 200]) {
    const response = await send();
    assert.equal(response.status, status);
    assert.deepEqual(await response.json(), { number: 12, state: 'open' });
  }
  issue.state = 'closed';
  const closed = await worker.dispatchFetch(url + '/' + id, { headers });
  assert.deepEqual(await closed.json(), { number: 12, state: 'closed' });
  assert.equal(calls.filter(call => call === repo + '/issues').length, 1);
});
