import { test } from 'node:test';
import assert from 'node:assert/strict';
import { webcrypto } from 'node:crypto';
import worker, { FeedbackReceipt } from './worker.mjs';

globalThis.crypto ??= webcrypto;
const url = 'https://example.test/v1/feedback';
const name = 'fixture/private-board';
const repo = 'https://api.github.com/repos/' + name;
const id = '2b1097f4-d778-41b6-8f68-96fc70bf3568';
const token = '60e03d1b-02e4-4018-8189-9a99e1ef3017';
const report = { id, screen: 'Scanner', kind: 'Bug', summary: 'Missing card' };
const jpeg = btoa('\xff\xd8\xffmock\xff\xd9');

function fixture(t) {
  const calls = [];
  const objects = new Map();
  const settings = {
    limited: false, loseCreate: false, searchReady: false, issue: null, screenshot: null,
    details: { id: 3, full_name: name, private: true, visibility: 'private', has_issues: true, default_branch: 'main' }
  };
  const env = {
    GITHUB_TOKEN: 'fake-server-token',
    GITHUB_REPOSITORY: name,
    FEEDBACK_LIMIT: { limit: () => ({ success: !settings.limited }) },
    SUBMISSION_LIMIT: { limit: () => ({ success: !settings.submissionsLimited }) },
    RECEIPTS: {
      idFromName: id => id,
      get(id) {
        if (!objects.has(id)) {
          let pending = Promise.resolve();
          const data = new Map();
          const receipt = new FeedbackReceipt({
            blockConcurrencyWhile(task) { return pending = pending.then(task); },
            storage: { get: key => structuredClone(data.get(key)), put: (key, value) => data.set(key, structuredClone(value)) }
          }, env);
          objects.set(id, { data, fetch: (href, init) => receipt.fetch(new Request(href, init)) });
        }
        return objects.get(id);
      }
    }
  };
  t.mock.method(globalThis, 'fetch', async (href, init) => {
    const body = init.body && JSON.parse(init.body);
    calls.push({ href, ...init, body });
    if (settings.githubError && init.method === settings.githubError.method) {
      return Response.json({ message: 'Internal error not for the phone' }, settings.githubError);
    }
    if (href === repo) return Response.json(settings.details);
    if (href === repo + '/issues' && init.method === 'POST') {
      settings.issue = { ...body, number: 7, state: 'open', repository_url: repo };
      if (settings.loseCreate) throw new Error('Simulated lost response');
      return Response.json(settings.issue, { status: 201 });
    }
    if (href === repo + '/issues/7') return Response.json(settings.issue);
    if (href.startsWith('https://api.github.com/search/issues?')) {
      return Response.json({ items: settings.searchReady ? [settings.issue] : [] });
    }
    if (href === repo + '/contents/feedback-screenshots/' + id + '.jpg' && init.method === 'PUT') {
      if (settings.screenshot) return Response.json({}, { status: 422 });
      settings.screenshot = body.content;
      return Response.json({}, { status: 201 });
    }
    if (href.endsWith('.jpg?ref=main')) return Response.json({ type: 'file', content: settings.screenshot });
    throw new Error('Unexpected GitHub request');
  });
  const send = (payload, bearer = token, target = url) => worker.fetch(new Request(target, {
    method: payload ? 'POST' : 'GET', body: payload && JSON.stringify(payload),
    headers: { authorization: 'Bearer ' + bearer, 'content-type': 'application/json' }
  }), env);
  return { calls, settings, env, objects, send, lookup: (bearer, key = id) => send(undefined, bearer, url + '/' + key) };
}

test('concurrent duplicates share one receipt and only its secret can read the current status', async t => {
  const { calls, send, settings, lookup, objects } = fixture(t);
  const responses = await Promise.all([send(report), send({ ...report, id: id.toUpperCase() })]);
  assert.deepEqual(responses.map(r => r.status).sort(), [200, 201]);
  for (const r of responses) assert.deepEqual(await r.json(), { number: 7, state: 'open' });
  assert.equal(calls.filter(c => c.method === 'POST').length, 1);
  assert.ok(calls.every(c => c.headers.Authorization === 'Bearer fake-server-token' && c.redirect === 'manual'));
  assert.doesNotMatch(JSON.stringify(objects.get(id).data.get('receipt')), new RegExp(token + '|Missing card'));
  const before = calls.length;
  assert.equal((await lookup(crypto.randomUUID())).status, 404);
  assert.equal((await lookup(token, crypto.randomUUID())).status, 404);
  assert.equal((await send({ ...report, kind: 'Idea' })).status, 409);
  assert.equal(calls.length, before);
  settings.issue.state = 'closed';
  assert.deepEqual(await (await lookup()).json(), { number: 7, state: 'closed' });
  settings.issue.body = 'Unrelated';
  assert.equal((await lookup()).status, 503);
});

test('redirects, token problems and rejected writes return only stable, retryable categories', async t => {
  const { send, calls, settings, env } = fixture(t);
  for (const [method, status, code, headers] of [
    ['GET', 302, 'github_repository', { Location: 'https://elsewhere.example/' }],
    ['GET', 401, 'github_auth'],
    ['GET', 404, 'github_repository'],
    ['GET', 503, 'github_unavailable'],
    ['POST', 403, 'github_access'],
    ['POST', 403, 'github_rate_limit', { 'X-RateLimit-Remaining': '0' }],
    ['POST', 422, 'github_issue']
  ]) {
    settings.githubError = { method, status, headers };
    const response = await send(report);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: 'Feedback unavailable', code });
  }
  assert.ok(calls.every(call => call.href.startsWith(repo) && call.redirect === 'manual'));
  settings.githubError = undefined;
  env.GITHUB_TOKEN += '\n';
  env.GITHUB_REPOSITORY += '\n';
  assert.equal((await send(report)).status, 201);
  assert.ok(calls.every(call => call.headers.Authorization === 'Bearer fake-server-token'));
});

test('literal text and a fixed private screenshot link never publish credentials or activate mentions', async t => {
  const { send, settings, calls } = fixture(t);
  const response = await send({
    ...report, screen: '@team <a> #1', screenshot: jpeg,
    summary: 'note\n```\n@owner <img src=x>', diagnostics: 'log for @user'
  });
  assert.equal(response.status, 201);
  assert.equal(settings.screenshot, jpeg);
  assert.equal(calls[1].body.branch, 'main');
  assert.ok(settings.issue.body.includes('/blob/main/feedback-screenshots/' + id + '.jpg'));
  assert.ok(settings.issue.body.includes('log for'));
  assert.equal(settings.issue.body.match(/```/g).length, 4);
  assert.doesNotMatch(JSON.stringify(settings.issue), new RegExp('@|<img|fake-server-token|' + token));
});

test('a lost issue response reconciles by marker, never by making another issue', async t => {
  const { send, settings, calls } = fixture(t);
  settings.loseCreate = true;
  assert.equal((await (await send(report)).json()).code, 'receipt_pending');
  assert.equal((await send(report)).status, 503);
  settings.searchReady = true;
  assert.deepEqual(await (await send(report)).json(), { number: 7, state: 'open' });
  assert.equal(calls.filter(c => c.method === 'POST').length, 1);
});

test('an existing upload can only be reused for identical bytes', async t => {
  const { settings, send, calls } = fixture(t);
  settings.screenshot = 'different';
  assert.equal((await send({ ...report, screenshot: jpeg })).status, 503);
  assert.ok(!calls.some(c => c.method === 'POST'));
  settings.screenshot = jpeg;
  assert.equal((await send({ ...report, screenshot: jpeg })).status, 201);
});

test('malformed, oversized or rate-limited requests stop before reaching GitHub', async t => {
  const { send, settings, calls, lookup } = fixture(t);
  for (const fields of [
    { id: '../escape' }, { kind: 'invalid' }, { screen: 'a'.repeat(129) }, { summary: 'a'.repeat(6001) },
    { diagnostics: 'é'.repeat(8001) }, { screenshot: btoa('not a jpeg') },
    { screenshot: btoa('\xff\xd8\xff' + 'a'.repeat(512000) + '\xff\xd9') }, { repository: 'another/board' }
  ]) assert.equal((await send({ ...report, ...fields })).status, 400);
  assert.equal((await send({ ...report, summary: 'x'.repeat(1024 * 1024) })).status, 413);
  assert.equal((await send(report, 'wrong')).status, 401);
  assert.equal((await send(report, id)).status, 400);
  settings.submissionsLimited = true;
  assert.equal((await send(report)).status, 429);
  settings.limited = true;
  assert.equal((await lookup()).status, 429);
  assert.equal(calls.length, 0);
});

test('the Swift report format gives a readable board title and accepts uppercase UUIDs', async t => {
  const { send, lookup, settings } = fixture(t);
  const submitted = await send({
    ...report, id: id.toUpperCase(),
    summary: 'PokeDen Collectibles beta feedback\nVersion 1.0 (154) · iOS 18\nArea: Scanning\n\nWhat happened\nMissing Poké Ball pattern\nMore notes'
  }, token.toUpperCase());
  assert.equal(submitted.status, 201);
  assert.equal(settings.issue.title, '[Bug] Scanner — Missing Poké Ball pattern');
  assert.deepEqual(await (await lookup(token.toUpperCase(), id.toUpperCase())).json(), { number: 7, state: 'open' });
});

test('fails closed for missing configuration, public and mismatched repositories', async t => {
  const { send, settings, env, calls } = fixture(t);
  settings.details.private = false;
  assert.equal((await send(report)).status, 503);
  settings.details.private = true;
  settings.details.full_name = 'different/board';
  assert.equal((await send(report)).status, 503);
  env.GITHUB_TOKEN = '';
  assert.equal((await send(report)).status, 503);
  assert.deepEqual(calls.map(c => c.method), ['GET', 'GET']);
});
