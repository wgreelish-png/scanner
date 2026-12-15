const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const source = fs.readFileSync(path.resolve(__dirname, '../../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/core/pack.js'), 'utf8');
const BASE = '/newscanplus/packs/';
const game = 'tcgp:3';
const manifestPath = 'pokemon/manifest-1.json';

// Keep the store across VM contexts, representing a persistent database across page reloads.
function indexedDBStore({ writesFail = false } = {}) {
  const values = new Map(), writes = [];
  const db = {
    createObjectStore() {},
    transaction(_store, mode) {
      const tx = {};
      const written = [];
      if (mode === 'readwrite') writes.push(written);
      const request = action => {
        const req = {};
        queueMicrotask(() => {
          try { req.result = action(); req.onsuccess?.(); }
          catch (error) { req.error = tx.error = error; req.onerror?.(); tx.onerror?.(); }
          queueMicrotask(() => tx.oncomplete?.());
        });
        return req;
      };
      tx.objectStore = () => ({
        get: key => request(() => values.has(key) ? structuredClone(values.get(key)) : undefined),
        getAllKeys: () => request(() => [...values.keys()]),
        put: (value, key) => request(() => {
          written.push(key);
          if (typeof writesFail === 'function' ? writesFail(key) : writesFail) throw new Error('Storage full');
          values.set(key, structuredClone(value));
        }),
        delete: key => request(() => values.delete(key))
      });
      return tx;
    }
  };
  return { values, writes, open() {
    const req = {};
    queueMicrotask(() => { req.result = db; req.onupgradeneeded?.(); req.onsuccess?.(); });
    return req;
  } };
}
function fixture(version = 1) {
  const versionManifest = `pokemon/manifest-${version}.json`;
  const bin = new ArrayBuffer(196), view = new DataView(bin);
  new Uint8Array(bin, 0, 4).set(Buffer.from('NSPS'));
  view.setUint32(4, 2, true); view.setUint32(8, 1, true); view.setUint32(16, 321, true);
  view.setInt32(188, -1, true); view.setInt32(192, -1, true);
  const refs = [['p:123', 'Test card', '1', 'SET', 'Test set', '', '', []]];
  const meta = { k: 321, refs };
  const manifest = { v: 2, shards: [{ group_id: 1, hash: `hash-${version}`, meta: `meta-${version}`, bytes: bin.byteLength, meta_bytes: JSON.stringify(meta).length }] };
  return new Map([
    [BASE + 'index.json', { games: { [game]: { v2: { manifest: versionManifest } } } }],
    [BASE + versionManifest, manifest],
    [BASE + `pokemon/hash-${version}.bin`, bin],
    [BASE + `pokemon/meta-${version}.json.gz`, meta]
  ]);
}
async function page(store, files, { offline = false, native = null, nativeWritesFail = false, nativeReadsFail = false, nativeWritesDrop = false, beforeNativeRead, beforeNativeWrite, gameKey = game, staticBase, websiteOrigin, failOnce = new Set() } = {}) {
  const calls = [], localCalls = [], progress = [];
  const token = '01234567-89ab-cdef-0123-456789abcdef';
  const context = vm.createContext({
    console, TextDecoder, TextEncoder, Uint8Array, Uint32Array, Int32Array, DataView, ArrayBuffer,
    Blob, Response, DecompressionStream, indexedDB: store,
    navigator: { storage: { persisted: async () => false, persist: async () => false } },
    setTimeout, clearTimeout, AbortController,
    ...(native ? { location: { origin: 'http://127.0.0.1:18764' }, CardShowNativeCache: { token } } : { location: { origin: websiteOrigin } }),
    async fetch(url, options = {}) {
      if (String(url).startsWith('/scanner-cache/')) {
        const call = { url, method: options.method || 'GET', prune: options.headers['X-Scanner-Prune'], previousManifest: options.headers['X-Scanner-Previous-Manifest'] };
        localCalls.push(call);
        assert.equal(options.headers['X-Scanner-Cache'], token);
        const parsed = new URL(url, 'http://127.0.0.1:18764'), key = parsed.searchParams.get('key');
        if (parsed.pathname.endsWith('/keys')) return new Response(JSON.stringify([...native.keys()]));
        if (options.method === 'PUT') {
          await beforeNativeWrite?.(key);
          if (typeof nativeWritesFail === 'function' ? nativeWritesFail(key) : nativeWritesFail) return new Response('', { status: 507 });
          if (call.previousManifest !== undefined) {
            assert.ok(key.startsWith('cur:'), 'compare-and-set is only used for complete markers');
            const current = native.has(key) ? JSON.parse(new TextDecoder().decode(native.get(key).subarray(1))) : null;
            if (current !== JSON.parse(decodeURIComponent(call.previousManifest))) {
              call.status = 409;
              return new Response('', { status: 409 });
            }
          }
          if (!(typeof nativeWritesDrop === 'function' ? nativeWritesDrop(key) : nativeWritesDrop)) native.set(key, new Uint8Array(options.body).slice());
          return new Response(null, { status: 204 });
        }
        if (options.method === 'DELETE') { native.delete(key); return new Response(null, { status: 204 }); }
        await beforeNativeRead?.(key);
        if (typeof nativeReadsFail === 'function' ? nativeReadsFail(key, native.has(key)) : nativeReadsFail) return new Response('', { status: 500 });
        return native.has(key) ? new Response(native.get(key).slice()) : new Response('', { status: 404 });
      }
      calls.push(url);
      if (offline) throw new TypeError('Offline');
      if (failOnce.delete(url)) return new Response('', { status: 503 });
      const file = files.get(staticBase && url.startsWith(staticBase) ? BASE + url.slice(staticBase.length) : url);
      if (!file) return new Response('', { status: 404 });
      return new Response(file instanceof ArrayBuffer ? file.slice(0) : JSON.stringify(file));
    }
  });
  const module = new vm.SourceTextModule(source, { context });
  await module.link(async () => {
    const dependency = new vm.SyntheticModule(['staticUrl'], function () { this.setExport('staticUrl', value => staticBase ?? value); }, { context });
    return dependency;
  });
  await module.evaluate();
  return { calls, localCalls, progress,
    prepare: () => module.namespace.prepareCachedPackUpdate(gameKey),
    load: options => module.namespace.loadPack(gameKey, (loaded, total, stats) => progress.push({ ...stats }), options) };
}

test('additional TCG packs keep their own cached marker and permit staged maintenance', async () => {
  for (const gameKey of ['tcgp:68', 'tcgp:71', 'tcgp:85', 'tcgp:86', 'tcgp:89']) {
    const files = fixture(), index = files.get(BASE + 'index.json');
    index.games = { [gameKey]: index.games[game] };
    const store = indexedDBStore(), native = new Map();
    const loaded = await (await page(store, files, { native, gameKey })).load({ cacheFirst: true });
    assert.equal(loaded.game, gameKey);
    assert.ok(native.has('cur:' + gameKey));
    assert.equal(native.has('cur:' + game), false);
    const maintenance = await page(store, files, { native, gameKey });
    const result = await maintenance.prepare();
    assert.equal(result.status, 'upToDate');
    assert.equal(result.downloadedBytes, 0);
    const reopened = await page(store, files, { native, gameKey, offline: true });
    const cached = await reopened.load({ cacheFirst: true });
    assert.equal(cached.game, gameKey);
    assert.equal(reopened.calls.length, 0);
  }
});

test('a complete saved v2 pack reopens in a new page with zero network requests', async () => {
  const store = indexedDBStore(), files = fixture();
  const first = await page(store, files);
  const downloaded = await first.load({ cacheFirst: true });
  assert.equal(downloaded.n, 1); assert.equal(first.calls.length, 4);
  assert.equal(store.values.get('cur:' + game), manifestPath, 'complete marker commits before load resolves');
  assert.ok(first.progress.at(-1).downloaded > 0);
  const reopened = await page(store, files, { offline: true });
  const saved = await reopened.load({ cacheFirst: true });
  assert.equal(saved.refs[0][0], 'p:123'); assert.equal(reopened.calls.length, 0);
  assert.equal(reopened.progress.at(-1).downloaded, 0);
  assert.equal(reopened.progress.at(-1).cachedHashShards, 1);
  assert.equal(reopened.progress.at(-1).cachedMetaShards, 1);
});

test('a previously cached V2 pack gains December groups and flags without rewriting shard bytes', async () => {
  const files = fixture(), store = indexedDBStore(), gameKey = 'tcgp:68';
  const metadata = files.get(BASE + 'pokemon/meta-1.json.gz');
  metadata.refs[0][1] = 'Monkey.D.Luffy - OP01-001 (Luffy Deck)';
  const original = files.get(BASE + 'pokemon/hash-1.bin');
  new DataView(original).setInt32(192, 99, true); // Printing group computed by an older pack builder.
  store.values.set('cur:' + gameKey, manifestPath);
  store.values.set('M:' + manifestPath, files.get(BASE + manifestPath));
  store.values.set('h:pokemon/hash-1', original);
  store.values.set('m:pokemon/meta-1', metadata);
  const migrated = await page(store, files, { gameKey, offline: true, native: new Map() });
  const result = await migrated.load({ cacheFirst: true });
  assert.equal(result.format, 2);
  assert.equal(result.pg[0], 1659083027); // CRC31 of the normalized 'monkey.d.luffy'.
  assert.equal(result.flags[0], 1, 'One Piece deck border alternative');
  assert.equal(result.cl[0], -1, 'the art cluster has separate storage');
  assert.equal(new DataView(original).getInt32(192, true), 99);
  assert.deepEqual(migrated.calls, []);
});

test('only the website switches shard retries from its CDN to its own pack route', async () => {
  const cdn = 'https://nsp-static.tcgtracking.com/packs/', shard = 'pokemon/hash-1.bin';
  for (const native of [null, new Map()]) {
    const scanner = await page(indexedDBStore(), fixture(), { native, staticBase: cdn,
      websiteOrigin: 'https://tcgtracking.com', failOnce: new Set([cdn + shard]) });
    assert.equal((await scanner.load()).n, 1);
    assert.deepEqual(scanner.calls.filter(url => url.endsWith(shard)), [cdn + shard, (native ? cdn : BASE) + shard]);
  }
});

test('a failed web shard batch stays scannable, preserves the old complete marker, and recovers from memory', async () => {
  let unavailable = false;
  const store = indexedDBStore({ writesFail: key => unavailable && /^[hm]:/.test(key) });
  await (await page(store, fixture())).load();
  const scanner = await page(store, fixture(2));
  unavailable = true;
  assert.equal((await scanner.load()).n, 1);
  assert.equal(scanner.progress.at(-1).cache, 'failed');
  assert.equal(store.values.get('cur:' + game), manifestPath);
  assert.ok(store.writes.some(batch => batch.length === 2 && batch.includes('h:pokemon/hash-2') && batch.includes('m:pokemon/meta-2')));
  unavailable = false;
  scanner.calls.length = 0;
  await scanner.load();
  assert.deepEqual(scanner.calls, [BASE + 'index.json']);
  assert.equal(scanner.progress.at(-1).cache, 'ok');
  assert.equal(store.values.get('cur:' + game), 'pokemon/manifest-2.json');
  const offline = await page(store, fixture(2), { offline: true });
  assert.equal((await offline.load({ cacheFirst: true })).n, 1);
  assert.deepEqual(offline.calls, []);
});

test('an explicit update checks the index while reusing unchanged shards', async () => {
  const store = indexedDBStore(), files = fixture();
  await (await page(store, files)).load({ cacheFirst: true });
  const update = await page(store, files);
  await update.load({ cacheFirst: false });
  assert.deepEqual(update.calls, [BASE + 'index.json']);
  assert.equal(update.progress.at(-1).downloaded, 0);
});

test('missing or corrupt cached shards are repaired without treating them as complete', async () => {
  for (const damage of ['missing', 'truncated', 'checksum']) {
    const store = indexedDBStore(), files = fixture();
    await (await page(store, files)).load({ cacheFirst: true });
    const key = 'h:pokemon/hash-1';
    if (damage === 'missing') store.values.delete(key);
    if (damage === 'truncated') store.values.set(key, new ArrayBuffer(2));
    if (damage === 'checksum') {
      const data = store.values.get(key); new DataView(data).setUint32(16, 999, true);
    }
    const repaired = await page(store, files);
    assert.equal((await repaired.load({ cacheFirst: true })).n, 1);
    assert.ok(repaired.calls.includes(BASE + 'pokemon/hash-1.bin'), damage);
    assert.ok(repaired.progress.at(-1).downloaded > 0, damage);
  }
});

test('failed persistent writes stay usable for this load and report the cache failure', async () => {
  const store = indexedDBStore({ writesFail: true });
  const first = await page(store, fixture());
  assert.equal((await first.load({ cacheFirst: true })).n, 1);
  assert.equal(first.progress.at(-1).cache, 'failed');
  assert.equal(store.values.size, 0);
});

test('cached-first accepts an older complete v2 marker even without the cached index', async () => {
  const store = indexedDBStore(), files = fixture();
  await (await page(store, files)).load({ cacheFirst: true });
  store.values.delete('index');
  const reopened = await page(store, files, { offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).n, 1);
  assert.equal(reopened.calls.length, 0);
});

test('legacy v1 packs also reopen without network or changing their saved schema', async () => {
  const store = indexedDBStore();
  const bin = new ArrayBuffer(184), view = new DataView(bin);
  new Uint8Array(bin, 0, 4).set(Buffer.from('NSPK'));
  view.setUint32(4, 1, true); view.setUint32(8, 1, true); view.setUint32(12, 7, true);
  view.setInt32(180, -1, true);
  const refs = [['p:123', 'Legacy card', '1', 'SET', 'Test set', '', '', []]];
  const files = new Map([
    [BASE + 'index.json', { games: { [game]: { ver: 7, bin: 'legacy.bin', meta: 'legacy.json', bin_bytes: 184, meta_bytes: 100 } } }],
    [BASE + 'legacy.bin', bin], [BASE + 'legacy.json', { refs }]
  ]);
  assert.equal((await (await page(store, files)).load({ cacheFirst: true })).format, 1);
  const reopened = await page(store, files, { offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).refs[0][1], 'Legacy card');
  assert.equal(reopened.calls.length, 0);
  assert.equal(reopened.progress.at(-1).cachedHashShards, 1);
  const native = new Map();
  const migrated = await page(store, files, { native, offline: true });
  assert.equal((await migrated.load({ cacheFirst: true })).format, 1);
  assert.equal(migrated.calls.length, 0);
  const nativeOnly = await page(unavailableIndexedDB(), files, { native, offline: true });
  assert.equal((await nativeOnly.load({ cacheFirst: true })).refs[0][1], 'Legacy card');
  assert.equal(nativeOnly.calls.length, 0);
  assert.equal((await nativeOnly.prepare()).status, 'skipped', 'automatic V2 maintenance must preserve legacy formats');
  assert.equal(nativeOnly.calls.length, 0, 'a legacy database does not trigger an automatic migration download');
});

test('cached legacy Magic tuples produce printing groups and all applicable catalog flags', async () => {
  const store = indexedDBStore(), gameKey = 'tcgp:1';
  const bin = new ArrayBuffer(184), header = new DataView(bin);
  new Uint8Array(bin, 0, 4).set(Buffer.from('NSPK'));
  header.setUint32(4, 1, true); header.setUint32(8, 1, true); header.setInt32(180, -1, true);
  const refs = [['p:42', 'Sol Ring [Foil]', '42', 'SLD', 'Art Series: Example']];
  store.values.set('index', { games: { [gameKey]: { ver: 7 } } });
  store.values.set(gameKey + '@7', { bin, refs });
  const scanner = await page(store, new Map(), { gameKey, offline: true });
  const pack = await scanner.load({ cacheFirst: true });
  assert.equal(pack.pg[0], 711769945); // CRC31 of 'sol ring'.
  assert.equal(pack.flags[0], 2 | 4 | 8);
  assert.equal(pack.cl[0], -1);
  assert.deepEqual(scanner.calls, []);
});

test('legacy replacements preserve earlier bytes when a download is invalid or a write fails', async () => {
  const bin = new ArrayBuffer(184), header = new DataView(bin);
  new Uint8Array(bin, 0, 4).set(Buffer.from('NSPK'));
  header.setUint32(4, 1, true); header.setUint32(8, 1, true);
  const refs = [['p:42', 'Test card', '42', 'SET', 'Test set']];
  for (const failure of ['invalid', 'storage']) {
    const store = indexedDBStore({ writesFail: key => failure === 'storage' && key === game + '@8' });
    store.values.set(game + '@7', { bin, refs });
    const scanner = await page(store, new Map([
      [BASE + 'index.json', { games: { [game]: { ver: 8, bin: 'legacy.bin', meta: 'legacy.json', bin_bytes: 184, meta_bytes: 100 } } }],
      [BASE + 'legacy.bin', bin], [BASE + 'legacy.json', { refs: failure === 'invalid' ? [] : refs }]
    ]));
    if (failure === 'invalid') await assert.rejects(scanner.load(), /meta mismatch/);
    else {
      assert.equal((await scanner.load()).n, 1);
      assert.equal(scanner.progress.at(-1).cache, 'failed');
    }
    assert.deepEqual(store.values.get(game + '@7'), { bin, refs });
    assert.equal(store.values.has(game + '@8'), false);
  }
});

function unavailableIndexedDB() {
  return { open() {
    const request = {};
    queueMicrotask(() => { request.error = new Error('WebKit storage unavailable'); request.onerror?.(); });
    return request;
  } };
}

test('native app cache survives fresh pages with IndexedDB unavailable and zero remote downloads', async () => {
  const native = new Map(), files = fixture();
  const first = await page(unavailableIndexedDB(), files, { native });
  assert.equal((await first.load({ cacheFirst: true })).n, 1);
  assert.equal(first.calls.length, 4);
  assert.equal(first.progress.at(-1).cacheBackend, 'native');
  assert.equal(first.progress.at(-1).cache, 'ok');
  assert.equal(first.progress.at(-1).storage.persisted, true);
  assert.ok(native.has('cur:' + game));
  const firstCommit = first.localCalls.find(call => call.method === 'PUT' && new URL(call.url, 'http://127.0.0.1:18764').searchParams.get('key') === 'cur:' + game);
  assert.equal(firstCommit.previousManifest, encodeURIComponent('null'), 'the first complete marker expects an absent selection');
  assert.ok(first.localCalls.filter(call => call !== firstCommit).every(call => call.previousManifest === undefined));
  const reopened = await page(unavailableIndexedDB(), files, { native, offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).refs[0][0], 'p:123');
  assert.equal(reopened.calls.length, 0);
  assert.equal(reopened.progress.at(-1).downloaded, 0);
  assert.equal(reopened.progress.at(-1).cachedHashShards, 1);
  assert.ok(reopened.localCalls.length > 0, 'reads travel only to app storage');
});

test('an existing website database migrates to native app storage without redownloading', async () => {
  const legacy = indexedDBStore(), native = new Map(), files = fixture();
  await (await page(legacy, files)).load({ cacheFirst: true });
  const migrated = await page(legacy, files, { native, offline: true });
  assert.equal((await migrated.load({ cacheFirst: true })).n, 1);
  assert.equal(migrated.calls.length, 0);
  assert.ok(native.has('h:pokemon/hash-1'));
  const reopened = await page(unavailableIndexedDB(), files, { native, offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).n, 1);
  assert.equal(reopened.calls.length, 0);
});

test('a native marker published during website migration wins over the older website selection', async () => {
  const legacy = indexedDBStore(), native = new Map();
  await (await page(legacy, fixture())).load({ cacheFirst: true });
  await (await page(unavailableIndexedDB(), fixture(2), { native })).load({ cacheFirst: true });
  const selected = native.get('cur:' + game).slice();
  native.delete('cur:' + game);
  let published = false;
  const migrated = await page(legacy, fixture(2), { native, offline: true,
    beforeNativeWrite: key => {
      if (key === 'cur:' + game && !published) { published = true; native.set(key, selected); }
    } });
  assert.equal((await migrated.load({ cacheFirst: true })).ver, 'pokemon/manifest-2.json');
  assert.equal(migrated.progress.at(-1).cache, 'ok');
  assert.equal(migrated.calls.length, 0);
  assert.deepEqual(native.get('cur:' + game), selected);
  const rejected = migrated.localCalls.find(call => call.status === 409);
  assert.ok(rejected, 'read-through migration must compare against an absent native marker');
  assert.equal(rejected.previousManifest, encodeURIComponent('null'));
});

test('native corrupt data is repaired with the original shard validation', async () => {
  const native = new Map(), files = fixture();
  await (await page(unavailableIndexedDB(), files, { native })).load({ cacheFirst: true });
  native.set('h:pokemon/hash-1', new Uint8Array([1, 0, 0]));
  const repaired = await page(unavailableIndexedDB(), files, { native });
  assert.equal((await repaired.load({ cacheFirst: true })).n, 1);
  assert.ok(repaired.calls.includes(BASE + 'pokemon/hash-1.bin'));
  assert.ok(repaired.progress.at(-1).downloaded > 0);
});

test('native write failure preserves scanning but never claims the database was saved', async () => {
  const native = new Map();
  const failed = await page(unavailableIndexedDB(), fixture(), { native, nativeWritesFail: true });
  assert.equal((await failed.load({ cacheFirst: true })).n, 1);
  assert.equal(failed.progress.at(-1).cache, 'failed');
  assert.equal(failed.progress.at(-1).storage.persisted, false);
  assert.equal(native.size, 0);
});

test('a failed replacement marker preserves the last complete native database', async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(1), { native })).load({ cacheFirst: true });
  const update = await page(unavailableIndexedDB(), fixture(2), { native, nativeWritesFail: key => key === 'cur:' + game });
  assert.equal((await update.load({ cacheFirst: false })).n, 1);
  assert.equal(update.progress.at(-1).cache, 'failed');
  assert.ok(native.has('h:pokemon/hash-1'), 'previous complete pack must not be pruned');
  const reopened = await page(unavailableIndexedDB(), fixture(2), { native, offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).ver, 'pokemon/manifest-1.json');
  assert.equal(reopened.calls.length, 0);
});

for (const phase of ['path selection', 'shard loading']) test(`a stopped cached scanner cannot replace a newer automatically published complete marker during ${phase}`, async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
  let reachedRead, resumeRead;
  const reading = new Promise(resolve => { reachedRead = resolve; });
  const resumed = new Promise(resolve => { resumeRead = resolve; });
  const stopped = await page(unavailableIndexedDB(), fixture(), { native, offline: true,
    beforeNativeRead: async key => {
      if (key === (phase === 'path selection' ? 'index' : 'h:pokemon/hash-1')) { reachedRead(); await resumed; }
    } });
  const pending = stopped.load({ cacheFirst: true });
  await reading;
  try {
    const update = await page(unavailableIndexedDB(), fixture(2), { native });
    const result = await update.prepare();
    assert.equal(result.status, 'updated');
    // Native maintenance publishes only after verifying the staged records.
    native.set('cur:' + game, new Uint8Array([0, ...Buffer.from(JSON.stringify(result.proposedManifestPath))]));
  } finally { resumeRead(); }
  assert.equal((await pending).ver, manifestPath, 'the old in-memory pack remains usable');
  assert.equal(stopped.progress.at(-1).cache, 'failed');
  assert.equal(stopped.progress.at(-1).storage.persisted, false);
  assert.equal(JSON.parse(new TextDecoder().decode(native.get('cur:' + game).subarray(1))), 'pokemon/manifest-2.json');
  const rejected = stopped.localCalls.find(call => call.status === 409);
  assert.ok(rejected, 'native rejects the stale complete-marker publication');
  assert.equal(JSON.parse(decodeURIComponent(rejected.previousManifest)), manifestPath);
  assert.equal(stopped.localCalls.filter(call => call.method === 'DELETE').length, 0, 'a rejected publication must never prune');
  assert.ok(native.has('h:pokemon/hash-2')); assert.ok(native.has('m:pokemon/meta-2'));
  const reopened = await page(unavailableIndexedDB(), fixture(2), { native, offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).ver, 'pokemon/manifest-2.json');
  assert.equal(reopened.calls.length, 0);
});

test('automatic maintenance skips an uninitialized native cache without remote requests', async () => {
  const native = new Map(), update = await page(unavailableIndexedDB(), fixture(), { native });
  const result = await update.prepare();
  assert.equal(result.status, 'skipped');
  assert.equal(update.calls.length, 0);
  assert.equal(native.size, 0);
});

test('automatic maintenance checks fresh index without rewriting active index or complete marker', async () => {
  const native = new Map(), files = fixture();
  await (await page(unavailableIndexedDB(), files, { native })).load({ cacheFirst: true });
  const before = new Map([...native].map(([key, value]) => [key, value.slice()]));
  const update = await page(unavailableIndexedDB(), files, { native });
  const result = await update.prepare();
  assert.equal(result.status, 'upToDate');
  assert.equal(result.downloadedBytes, 0); assert.equal(result.cachedShards, 2);
  assert.equal(result.proposedManifestPath, manifestPath); assert.equal(result.previousManifestPath, manifestPath);
  assert.deepEqual(update.calls, [BASE + 'index.json']);
  assert.deepEqual(native, before, 'check must not mutate active cache metadata or records');
  assert.equal(update.localCalls.filter(call => call.method !== 'GET').length, 0);
});

test('automatic maintenance stages changed sets only and never publishes or prunes', async () => {
  function files(version) {
    const files = fixture(version), old = fixture(1);
    files.get(BASE + `pokemon/manifest-${version}.json`).shards.push({
      group_id: 2, hash: 'hash-shared', meta: 'meta-shared', bytes: 196, meta_bytes: 100
    });
    files.set(BASE + 'pokemon/hash-shared.bin', old.get(BASE + 'pokemon/hash-1.bin'));
    files.set(BASE + 'pokemon/meta-shared.json.gz', old.get(BASE + 'pokemon/meta-1.json.gz'));
    return files;
  }
  const native = new Map();
  await (await page(unavailableIndexedDB(), files(1), { native })).load({ cacheFirst: true });
  const oldIndex = native.get('index').slice(), oldMarker = native.get('cur:' + game).slice();
  const update = await page(unavailableIndexedDB(), files(2), { native });
  const result = await update.prepare();
  assert.equal(result.status, 'updated'); assert.ok(result.downloadedBytes > 0);
  assert.equal(result.cachedShards, 2);
  assert.equal(result.previousManifestPath, manifestPath); assert.equal(result.proposedManifestPath, 'pokemon/manifest-2.json');
  assert.deepEqual(update.calls, [BASE + 'index.json', BASE + 'pokemon/manifest-2.json',
    BASE + 'pokemon/hash-2.bin', BASE + 'pokemon/meta-2.json.gz']);
  assert.deepEqual(native.get('index'), oldIndex); assert.deepEqual(native.get('cur:' + game), oldMarker);
  assert.ok(native.has('M:pokemon/manifest-1.json')); assert.ok(native.has('h:pokemon/hash-1'));
  assert.equal(update.localCalls.filter(call => call.method === 'DELETE').length, 0);
  assert.ok(!update.localCalls.some(call => call.method === 'PUT' && /key=(?:cur|index)/.test(call.url)));
  const reopened = await page(unavailableIndexedDB(), files(2), { native, offline: true });
  assert.equal((await reopened.load({ cacheFirst: true })).ver, manifestPath, 'only native publication can activate staged data');
  assert.equal(reopened.calls.length, 0);
});

test('automatic maintenance rejects offline cached-index fallback and preserves active records', async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
  const before = new Map([...native].map(([key, value]) => [key, value.slice()]));
  const update = await page(unavailableIndexedDB(), fixture(2), { native, offline: true });
  await assert.rejects(update.prepare(), /Offline/);
  assert.deepEqual(native, before);
});

test('automatic partial downloads keep the previous complete database and global index', async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
  const marker = native.get('cur:' + game).slice(), index = native.get('index').slice();
  const files = fixture(2); files.delete(BASE + 'pokemon/meta-2.json.gz');
  const update = await page(unavailableIndexedDB(), files, { native });
  await assert.rejects(update.prepare(), /404/);
  assert.deepEqual(native.get('cur:' + game), marker); assert.deepEqual(native.get('index'), index);
  assert.ok(native.has('h:pokemon/hash-1')); assert.ok(native.has('m:pokemon/meta-1'));
  assert.equal(update.localCalls.filter(call => call.method === 'DELETE').length, 0);
});

test('automatic updates require durable native writes rather than a usable session-only pack', async () => {
  for (const mode of ['rejected', 'discarded']) {
    const native = new Map();
    await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
    const marker = native.get('cur:' + game).slice();
    const update = await page(unavailableIndexedDB(), fixture(2), { native,
      nativeWritesFail: mode === 'rejected' && (key => key === 'h:pokemon/hash-2'),
      nativeWritesDrop: mode === 'discarded' && (key => key === 'h:pokemon/hash-2') });
    await assert.rejects(update.prepare());
    assert.deepEqual(native.get('cur:' + game), marker, mode);
    assert.ok(native.has('h:pokemon/hash-1'));
    assert.equal(update.localCalls.filter(call => call.method === 'DELETE').length, 0);
  }
});

test('automatic updates fail closed on native read failure and do not trust unreadable staged manifests', async () => {
  for (const phase of ['existing', 'staged']) {
    const native = new Map();
    await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
    const marker = native.get('cur:' + game).slice();
    const update = await page(unavailableIndexedDB(), fixture(2), { native,
      nativeReadsFail: (key, present) => phase === 'existing' ? key === 'h:pokemon/hash-1' : key === 'M:pokemon/manifest-2.json' && present });
    await assert.rejects(update.prepare());
    assert.deepEqual(native.get('cur:' + game), marker, phase);
    if (phase === 'existing') assert.equal(update.calls.length, 0);
  }
});

test('automatic maintenance rejects an invalid new manifest path without changing active metadata', async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(), { native })).load({ cacheFirst: true });
  const before = new Map([...native].map(([key, value]) => [key, value.slice()]));
  const files = fixture(2);
  files.get(BASE + 'index.json').games[game].v2.manifest = '../other/manifest.json';
  const update = await page(unavailableIndexedDB(), files, { native });
  await assert.rejects(update.prepare(), /Invalid pack manifest path/);
  assert.deepEqual(update.calls, [BASE + 'index.json']);
  assert.deepEqual(native, before);
});

test('native V2 pruning is explicitly guarded while ordinary corrupt-manifest repair is not pruning', async () => {
  const native = new Map();
  await (await page(unavailableIndexedDB(), fixture(1), { native })).load({ cacheFirst: true });
  const update = await page(unavailableIndexedDB(), fixture(2), { native });
  await update.load({ cacheFirst: false });
  const pruned = update.localCalls.filter(call => call.method === 'DELETE');
  assert.ok(pruned.length > 0);
  assert.ok(pruned.every(call => call.prune === '1'), 'only guarded removal may clean obsolete native V2 data');
  assert.ok(update.localCalls.filter(call => call.method !== 'DELETE').every(call => call.prune === undefined));

  // A corrupt same-key manifest is an explicit repair operation; it must not
  // masquerade as obsolete-data cleanup and be protected as a live reference.
  native.set('M:pokemon/manifest-2.json', new Uint8Array([0, ...Buffer.from('{"v":0}')]));
  const repaired = await page(unavailableIndexedDB(), fixture(2), { native });
  await repaired.load({ cacheFirst: false });
  const repair = repaired.localCalls.find(call => call.method === 'DELETE' &&
    new URL(call.url, 'http://127.0.0.1:18764').searchParams.get('key') === 'M:pokemon/manifest-2.json');
  assert.ok(repair, 'invalid current manifest must be removed before refetch');
  assert.equal(repair.prune, undefined);
});
