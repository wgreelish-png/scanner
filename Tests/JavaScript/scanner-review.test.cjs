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

test('one local Vision pass receives bounded collector crops and can break a photo tie', async t => {
  const { recommend } = await registry;
  const original = { Image: global.Image, ImageData: global.ImageData, document: global.document };
  t.after(() => Object.assign(global, original));
  let crops = 0, calls = 0;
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
    async readCollector(jpeg) { calls++; assert.equal(jpeg,'Y3JvcHM='); return ['002/130']; }
  };
  assert.equal(await recommend(input), 'p:2');
  assert.equal(crops, 2);
  assert.equal(calls, 1);
});

test('the review registry isolates failures, rejects invented candidates and abstains on conflicting results', async () => {
  const { recommend } = await registry;
  const candidates = pair('001/130', '002/130', '003/130');
  const controller = new AbortController();
  const input = { pack:{game:'tcgp:3'}, candidates, signal:controller.signal, thumb:'data:image/jpeg;base64,AA==' };
  const vote = candidate => ({
    available: () => true,
    load: async () => ({ supports: () => true, refine: () => [candidate] })
  });
  const broken = { available: () => true, load: async () => { throw new Error('offline'); } };
  assert.equal(await recommend(input, [vote(candidates[1]), broken]), 'p:2');
  assert.equal(await recommend(input, [vote(candidates[1]), vote(candidates[2])]), null);
  assert.equal(await recommend(input, [vote({ref:'p:999'})]), null);
  assert.equal(await recommend(input, [broken]), null);
  controller.abort();
  assert.equal(await recommend(input, [vote(candidates[1])]), null);
});
