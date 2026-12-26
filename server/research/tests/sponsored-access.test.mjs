import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createResearchHandler } from '../src/research.mjs';
import { configurationFromEnvironment, createResearchServer } from '../src/server.mjs';

const ownerToken = 'synthetic-research-owner-000000000000000';
const firstToken = 'ab'.repeat(32);
const secondToken = 'cd'.repeat(32);
const betaKey = 'synthetic-upstream-beta-credential';
const identifier = token => createHash('sha256').update(token).digest('hex');
const entry = (name, token, limit = 10) => `${name}:${identifier(token)}:${limit}`;
const firstEntry = entry('tester-a', firstToken);
const secondEntry = entry('tester-b', secondToken);
const config = {
  deviceToken: ownerToken, shipperID: '123', apiKey: betaKey, syncIndex: false,
  sponsoredAccess: 'authorized', sponsoredTokens: `${firstEntry},${secondEntry}`,
};

const health = '/api/v1/health';
const graded = '/api/v1/research/3/42/101';
const opportunities = '/api/v1/opportunities/3/42/101';
const cert = '/api/v1/psa/cert/00012345';

function get(handle, path, token, clientIP = '192.0.2.1') {
  return handle(new Request(`https://research.example.test${path}`, {
    headers: token === undefined ? {} : { Authorization: `Bearer ${token}` },
  }), { clientIP });
}

test('guest bearer has graded and activity scopes and cannot call the owner certificate adapter', async () => {
  const upstream = [], certificates = [];
  const handle = createResearchHandler({ ...config,
    fetchImpl: async (url, options) => {
      upstream.push({ url, headers: new Headers(options.headers) });
      const research = url.endsWith('/research');
      const product = { product_id: 101, name: 'Synthetic card', ...(research ? { variants: {} } : { skus: {} }) };
      const response = Response.json({
        meta: { schema_version: '2.0', status: 'in_testing', category_id: 3, group_id: 42 },
        products: { 101: product },
      });
      Object.defineProperty(response, 'url', { value: url });
      return response;
    },
    psaLookup: async certificateNumber => {
      certificates.push(certificateNumber);
      return { certificateNumber, grader: 'PSA', grade: '9', name: 'Synthetic card', source: 'Test fixture' };
    },
  });
  const guestHealth = await get(handle, health, firstToken);
  assert.equal(guestHealth.status, 200);
  assert.deepEqual(await guestHealth.json(), {
    status: 'ok', service: 'card-show-research', version: 1,
    researchConfigured: true, opportunitiesConfigured: true, psaConfigured: false,
  });
  for (const path of [graded, opportunities]) {
    const response = await get(handle, path, firstToken);
    assert.equal(response.status, 200);
    assert.equal((await response.json()).product.product_id, 101);
  }
  assert.equal(upstream.length, 2);
  for (const { headers } of upstream) {
    assert.equal(headers.get('X-Api-Key'), betaKey);
    assert.equal(headers.get('Authorization'), null);
  }

  for (const path of [cert, '/api/v1/psa/cert/invalid', '/api/v1/inventory']) {
    const denied = await get(handle, path, firstToken);
    assert.equal(denied.status, 403);
    assert.equal((await denied.json()).error.code, 'scope_denied');
  }
  assert.deepEqual(certificates, []);
  assert.equal((await (await get(handle, health, ownerToken)).json()).psaConfigured, true);
  assert.equal((await get(handle, cert, ownerToken)).status, 200);
  assert.deepEqual(certificates, ['00012345']);
});

test('guest quota follows the token across networks and stays independent behind one proxy', async () => {
  let clock = 1_800_000_000_000;
  const handle = createResearchHandler({ ...config, now: () => clock, maxRequestsPerMinute: 1,
    sponsoredTokens: `${entry('tester-a', firstToken, 1)},${entry('tester-b', secondToken, 2)}` });
  assert.equal((await get(handle, health, firstToken)).status, 200);
  const limited = await get(handle, health, firstToken, '198.51.100.2');
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get('Retry-After'), '60');
  assert.equal((await get(handle, health, secondToken)).status, 200);
  assert.equal((await get(handle, health, secondToken)).status, 200);
  assert.equal((await get(handle, health, secondToken)).status, 429);
  assert.equal((await get(handle, health, ownerToken)).status, 200);
  clock += 60_000;
  assert.equal((await get(handle, health, firstToken)).status, 200);
});

test('a restarted roster revokes one bearer without changing other credentials', async () => {
  const previous = createResearchHandler(config);
  assert.equal((await get(previous, health, firstToken)).status, 200);
  const updated = createResearchHandler({ ...config, sponsoredTokens: secondEntry });
  for (const rejected of [firstToken, identifier(secondToken), 'tester-b']) {
    const response = await get(updated, health, rejected);
    assert.equal(response.status, 401);
    const body = await response.json();
    assert.equal(body.error.code, 'unauthorized');
    assert.equal(JSON.stringify(body).includes(rejected), false);
  }
  assert.equal((await get(updated, health, secondToken)).status, 200);
  assert.equal((await get(updated, health, ownerToken)).status, 200);
  const ownerOnly = createResearchHandler({ deviceToken: ownerToken });
  assert.equal((await get(ownerOnly, health, secondToken)).status, 401);
  assert.equal((await get(ownerOnly, health, ownerToken)).status, 200);
});

test('sponsored configuration fails closed on ambiguity, bad limits and missing operator opt-in', () => {
  const badRosters = [
    '', `${firstEntry},`, `${firstEntry},${entry('tester-a', secondToken)}`, `${firstEntry},${entry('other-name', firstToken)}`,
    entry('owner', secondToken), entry('guest', ownerToken), entry('Test', secondToken),
    entry('tester-c', secondToken, 0), entry('tester-c', secondToken, 61), entry('tester-c', secondToken, '01'),
    `tester-c:${identifier(firstToken).toUpperCase()}:10`, `${firstEntry}\n`, `tester-c:${identifier(firstToken)}:10:psa`,
    Array.from({ length: 33 }, (_, index) => entry(`tester-${index}`, `synthetic-token-${index}`)).join(','),
  ];
  for (const sponsoredTokens of badRosters) assert.throws(() => createResearchHandler({ ...config, sponsoredTokens }));
  for (const sponsoredAccess of ['', 'disabled', 'true', 'Authorized']) {
    assert.throws(() => createResearchHandler({ ...config, sponsoredAccess }));
  }
  assert.throws(() => createResearchHandler({ ...config, apiKey: undefined }));
  assert.doesNotThrow(() => createResearchHandler({ deviceToken: ownerToken, sponsoredAccess: 'disabled' }));
});

test('HTTP wrapper wires the operator roster from server configuration', async () => {
  const environment = { RESEARCH_DEVICE_TOKEN: ownerToken, TCG_BETA_SHIPPER_ID: '123', TCG_BETA_API_KEY: betaKey,
    RESEARCH_SPONSORED_ACCESS: 'authorized', RESEARCH_SPONSORED_TOKENS: firstEntry };
  assert.throws(() => createResearchServer(configurationFromEnvironment({ ...environment, RESEARCH_SPONSORED_ACCESS: undefined })));
  const server = createResearchServer(configurationFromEnvironment(environment));
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  try {
    const base = `http://127.0.0.1:${server.address().port}`;
    const response = await fetch(base + health, { headers: { Authorization: `Bearer ${firstToken}` } });
    assert.equal(response.status, 200);
    assert.equal((await response.json()).psaConfigured, false);
  } finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
});
