const { test } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');

const features = path.resolve(__dirname, '../../CardShowScanner/Resources/ScannerRuntime/features');
const collector = import(pathToFileURL(path.join(features, 'collector.js')));
const registry = import(pathToFileURL(path.join(features, 'review.js')));
const pair = (...numbers) => numbers.map((n, i) => ({
  ref: 'p:' + (i + 1), confidence: 97 - i, tuple: ['p:' + (i + 1), 'Sample', n, 'TST']
}));

function diagnosticsWithoutTiming(events) {
  return events.map(({ elapsedMS, ...event }) => {
    assert.ok(Number.isInteger(elapsedMS) && elapsedMS >= 0);
    return event;
  });
}

test('collector recognition proposes the unique matching ref across six December layouts', async () => {
  const { collectorChoice, supportsCollector } = await collector;
  for (const [game, n1, n2, line] of [
    ['tcgp:3', '001/130', '002/130', '002/130'],
    ['tcgp:1', '101', '102', 'C 0102'],
    ['tcgp:68', 'OP07-102', 'OP07-107', 'OP07-107'],
    ['tcgp:91', 'EBP01-001', 'EBP01-022', 'EBP01-022'],
    ['tcgp:62', 'WTR001', 'WTR002', 'WTR002'],
    ['tcgp:79', '001/252', '002/252', '002/252'],
  ]) {
    const candidates = pair(n1, n2);
    assert.equal(supportsCollector({game}, candidates, true), true, game);
    assert.equal(collectorChoice(game, candidates, [line]), 'p:2', game);
    assert.equal(collectorChoice(game, candidates, [n1, n2]), null, 'conflicting crops '+game);
    assert.equal(collectorChoice(game, candidates, ['unreadable']), null);
  }
});

test('collector abstains on unknown layouts, unrelated strong hits and same-number alternatives', async () => {
  const { collectorChoice, supportsCollector } = await collector;
  const candidates = pair('173', '173');
  const game = 'tcgp:3';
  assert.equal(supportsCollector({game}, candidates, false), false);
  assert.equal(collectorChoice(game, candidates, ['173/200']), null);
  const unrelated = pair('003/130', '002/130');
  unrelated[1].tuple[1] = 'Different card';
  assert.equal(supportsCollector({game}, unrelated, true), false);
  assert.equal(supportsCollector({game:'custom'}, unrelated, false), false);
});

test('one offline Vision pass resolves a photo tie and never brings a Magic printing in from the pack', async t => {
  const { recommend } = await registry;
  const original = { Image: global.Image, ImageData: global.ImageData, document: global.document, fetch: global.fetch };
  t.after(() => Object.assign(global, original));
  const diagnostics = [];
  let crops = 0, calls = 0, requests = 0;
  global.fetch = async () => { requests++; throw new Error('Offline'); };
  global.Image = class {
    naturalWidth = 600;
    naturalHeight = 840;
    async decode() {}
  };
  global.ImageData = class {
    constructor(data, w, h) { assert.equal(data.length, w*h*4); }
  };
  global.document = { createElement: () => ({
    getContext: () => ({
      drawImage() {},
      getImageData: (x,y,width,height) => ({width, height, data: new Uint8ClampedArray(width*height*4)}),
      putImageData() { crops++; }
    }),
    toDataURL() { return 'data:image/jpeg;base64,Y3JvcHM='; }
  })};
  const input = {
    mode: 'photo', pack: { game: 'tcgp:3' }, thumb: 'data:image/jpeg;base64,Y2FyZA==',
    candidates: pair('001/130', '002/130'), signal: new AbortController().signal,
    onDiagnostic: event => diagnostics.push(event),
    async readCollector(jpeg) { calls++; assert.equal(jpeg,'Y3JvcHM='); return ['002/130']; }
  };
  assert.equal(await recommend(input), 'p:2');
  assert.equal(crops, 2);
  assert.equal(calls, 1);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics.splice(0)), [
    { plugin: 'collector', decision: 'suggested', candidateIndex: 1 },
    { plugin: 'variants', decision: 'unavailable' },
  ]);

  assert.equal(await recommend({ ...input, readCollector: async () => ['001/130', '002/130'] }), null);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics.splice(0)), [
    { plugin: 'collector', decision: 'conflict' }, { plugin: 'variants', decision: 'unavailable' },
  ]);
  assert.equal(await recommend({ ...input, readCollector: async () => [] }), null);
  assert.equal(await recommend({ ...input, readCollector: async () => null }), null);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), [
    { plugin: 'collector', decision: 'unchanged' }, { plugin: 'variants', decision: 'unavailable' },
    { plugin: 'collector', decision: 'unavailable' }, { plugin: 'variants', decision: 'unavailable' },
  ]);

  const displayed = pair('101', '102');
  const packOnly = ['p:45', 'Sample', '045', 'DMR'];
  const magic = { ...input, candidates: displayed, pack: { game: 'tcgp:1', refs: [...displayed.map(c => c.tuple), packOnly] },
    readCollector: async () => ['C 0045'] };
  diagnostics.length = 0;
  assert.equal(await recommend(magic), null);
  assert.deepEqual(displayed.map(c => c.ref), ['p:1', 'p:2']);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), [
    { plugin: 'collector', decision: 'unchanged' }, { plugin: 'variants', decision: 'unavailable' },
  ]);
  assert.equal(requests, 0);
});

test('the review registry isolates failures, rejects invented candidates and abstains on conflicting results', async () => {
  const { recommend } = await registry;
  const candidates = pair('001/130', '002/130', '003/130');
  const controller = new AbortController();
  const input = { pack:{game:'tcgp:3'}, candidates, signal:controller.signal, thumb:'data:image/jpeg;base64,AA==' };
  const vote = (id, candidate) => ({
    id,
    available: () => true,
    load: async () => ({ supports: () => true, refine: () => [candidate] })
  });
  const broken = { id: 'variants', available: () => true, load: async () => { throw new Error('offline'); } };
  const diagnostics = [];
  input.onDiagnostic = event => diagnostics.push(event);
  const collectorVote = vote('collector', candidates[1]);
  assert.equal(await recommend(input, [collectorVote, broken]), 'p:2');
  assert.equal(await recommend(input, [collectorVote, vote('variants', candidates[2])]), null);
  assert.equal(await recommend(input, [vote('collector', {ref:'p:999'})]), null);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), [
    { plugin: 'collector', decision: 'suggested', candidateIndex: 1 },
    { plugin: 'variants', decision: 'error' },
    { plugin: 'collector', decision: 'conflict', candidateIndex: 1 },
    { plugin: 'variants', decision: 'conflict', candidateIndex: 2 },
    { plugin: 'collector', decision: 'error' },
  ]);
  assert.equal(await recommend({ ...input, onDiagnostic() { throw new Error('observer failure'); } }, [collectorVote]), 'p:2');
  controller.abort();
  assert.equal(diagnostics.length, 5, 'aborting a completed review does not emit more diagnostics');
});

test('the review registry reports unsupported or missing input without running recognition', async () => {
  const { recommend } = await registry;
  const diagnostics = [];
  const input = { pack: {game:'tcgp:3'}, candidates: pair('001/130', '002/130'), signal: new AbortController().signal,
    onDiagnostic: event => diagnostics.push(event) };
  const feature = (id, supported) => ({ id, available: () => true, load: async () => ({ supports: () => supported,
    refine() { assert.fail('Missing image or unsupported match never reaches recognition'); } }) });
  assert.equal(await recommend(input, [feature('collector', false), feature('variants', true)]), null);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), [
    { plugin: 'collector', decision: 'unsupported' }, { plugin: 'variants', decision: 'missing_input' },
  ]);
});

test('timeout logs a pending plugin once while preserving the completed plugin outcome', async () => {
  const { recommend } = await registry;
  const candidates = pair('001/130', '002/130');
  const controller = new AbortController();
  const diagnostics = [];
  let release, start, timedOut = false;
  const pending = new Promise(resolve => { release = resolve; });
  const began = new Promise(resolve => { start = resolve; });
  const feature = (id, refine) => ({ id, available: () => true, load: async () => ({ supports: () => true, refine }) });
  const check = recommend({ pack: {game:'tcgp:3'}, candidates, signal: controller.signal, thumb: 'data:image/jpeg;base64,AA==',
    didTimeout: () => timedOut, onDiagnostic: event => diagnostics.push(event) }, [
    feature('collector', () => [candidates[1]]),
    feature('variants', () => { start(); return pending; }),
  ]);
  await began;
  await new Promise(resolve => setImmediate(resolve));
  timedOut = true;
  controller.abort();
  const expected = [
    { plugin: 'collector', decision: 'suggested', candidateIndex: 1 }, { plugin: 'variants', decision: 'timeout' },
  ];
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), expected, 'diagnostics are available before abort returns');
  assert.equal(await check, null);
  release([candidates[1]]);
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), expected);
});

test('cancellation during dependency loading reports once without invoking the late plugin', async () => {
  const { recommend } = await registry;
  const controller = new AbortController();
  const diagnostics = [];
  let resume, called = 0;
  const check = recommend({ pack: {game:'tcgp:3'}, candidates: pair('001/130', '002/130'), signal: controller.signal,
    thumb: 'data:image/jpeg;base64,AA==', onDiagnostic: event => diagnostics.push(event) }, [
    { id: 'collector', available: () => true, load: () => new Promise(resolve => { resume = resolve; }) },
  ]);
  controller.abort();
  const expected = [{ plugin: 'collector', decision: 'cancelled' }];
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), expected);
  assert.equal(await check, null);
  resume({ supports() { called++; } });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(called, 0);
  assert.deepEqual(diagnosticsWithoutTiming(diagnostics), expected);
});
