const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const vm = require('node:vm');

const runtime = path.resolve(__dirname, '../../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js');
const images = import(pathToFileURL(path.join(runtime, 'app/desk-images.js')));
const clone = value => JSON.parse(JSON.stringify(value));
const inner = [[90, 100], [230, 100], [230, 300], [90, 300]];
const holder = [[80, 85], [240, 85], [240, 315], [80, 315]];
const shifted = (quad, dx, dy = 0) => quad.map(([x, y]) => [x + dx, y + dy]);
const scale = (quad, factor) => quad.map(([x, y]) => [x * factor, y * factor]);
function result({ quad = inner, accepted = true, index = 0, solid = true, w = 320, h = 448 } = {}) {
  return { quad: solid ? clone(quad) : null, solid, w, h, frames: solid ? 1 : 0, stage: solid ? 'full' : '', tracked: false,
    ms: { total: 1 }, result: solid ? { accepted, confidence: 96, gap: 5, best: { i: index, d: 1, siblings: [], confidence: 96 } } : null };
}

async function flow({ enabled = true, sameArt = false, document, quadJpeg = () => '',
  scanFrame, shouldRetainFrame, onTentative, verifyLiveCapture = false, verificationReader,
  quadWarpRgba = () => null, proof = () => 'ok', prepare = false } = {}) {
  let clock = 0, motion = 'stable', scheduled, nextScan = result(), lastPaint = null;
  let nextOutline = { quad: clone(holder), w: 320, h: 448 };
  const scans = [], draws = [], shows = [], clears = [], reviewFrames = [], reviews = [], hints = [], finalizers = [];
  const video = { videoWidth: 1280, videoHeight: 1792 };
  const context = vm.createContext({ console, document, performance: { now: () => clock } });
  const pack = { cl: new Int32Array(sameArt ? [7, 7] : [-1, -1]), refs: [0, 1].map(i => [`p:${i + 1}`, `Card ${i}`, '1/2', 'T', 'Test', '', '', [{ primary: true, nm: 1 }]]) };
  const stubs = {
    '/core/motion.js': { createMotionGate: () => ({ update: () => ({ state: motion }) }), thumbFromImageData: image => image },
    '/core/overlay.js': { STATES: { SEARCHING: 'searching', MATCHED: 'matched', LOW: 'low', RETRY: 'retry' } },
    '/core/card-watch.js': {
      WATCH_SIZE: 96, lumaFromImageData: image => image,
      createCardWatcher() {
        let live;
        return { update(image) { live = image; }, validate(captured) { return proof(captured, live); } };
      },
    },
    '/app/video-frames.js': { createFrameReader: () => { throw new Error('The test must supply its frame reader'); } },
    '/core/setrank.js': { rankTies: (_pack, indices) => indices, setPenalty: () => 0 },
    '/app/desk-results.js': {
      candidatesFrom: (p, r) => [{ ref: p.refs[r.best.i][0], tuple: p.refs[r.best.i], confidence: 96 }],
      resolveScanCands: () => { throw new Error('The native scan opted out of upstream reranking'); }, applyResolvedToView() {}
    },
    '/app/desk-images.js': { quadJpeg, quadWarpRgba, measureWarpSharpness: (await images).measureWarpSharpness }
  };
  const modules = new Map();
  async function load(file) {
    if (modules.has(file)) return modules.get(file);
    const exports = Object.entries(stubs).find(([suffix]) => file.endsWith(suffix))?.[1];
    const module = exports
      ? new vm.SyntheticModule(Object.keys(exports), function () { for (const [key, value] of Object.entries(exports)) this.setExport(key, value); }, { context, identifier: file })
      : new vm.SourceTextModule(fs.readFileSync(file, 'utf8'), { context, identifier: file });
    modules.set(file, module);
    await module.link((specifier, parent) => load(path.resolve(path.dirname(parent.identifier), specifier)));
    return module;
  }
  const module = await load(path.join(runtime, 'app/quickscan.js')); await module.evaluate();
  const options = {
    video, pack, retainAcceptedBorder: enabled, resolveCandidates: false, shouldRetainFrame, onTentative,
    verifyLiveCapture, verificationReader, onHint: hint => hints.push(hint),
    overlay: { setSource() {}, clear() { clears.push(clock); lastPaint = null; }, draw(value) { lastPaint = clone(value); draws.push(lastPaint); } },
    backend: { kind: 'worker', quadEveryMs: 80, reset() {},
      async scan(source, options) {
        scans.push(clone(options));
        return scanFrame ? scanFrame(source, options, clone(nextScan)) : clone(nextScan);
      },
      async quad() { return clone(nextOutline); }
    },
    reader: { read: () => ({ data: new Uint8ClampedArray(16), width: 2, height: 2 }) },
    frame(_video, callback) { scheduled = callback; return () => {}; }, now: () => clock,
    onShow(value, reviewFrame, finalize) {
      shows.push(clone(value)); reviewFrames.push(reviewFrame); finalizers.push(finalize);
      if (prepare) {
        const review = finalize();
        reviews.push(review ? { thumb: review.thumb, frame: review.reviewFrame.source.card } : null);
      }
    }
  };
  let stop = module.namespace.startQuickScan(options);
  return { scans, draws, shows, clears, reviewFrames, reviews, hints, finalizers, video, stop: () => stop(),
    restart() { stop(); stop = module.namespace.startQuickScan(options); },
    set scan(value) { nextScan = value; }, set outline(value) { nextOutline = value; },
    async step(t, state = motion) { clock = t; motion = state; scheduled(); for (let i = 0; i < 5; i++) await Promise.resolve(); },
    get draw() { return lastPaint; }
  };
}

function captureChecks(overrides = {}) {
  const frozen = { getContext: () => ({ drawImage(video) { frozen.card = video.card; } }) };
  // The test uses small deterministic readbacks. The real crop is 200 × 280.
  const portrait = ({ sharp = true, clipped = false } = {}) => {
    const width = 100, height = 140, data = new Uint8ClampedArray(width * height * 4);
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      data.fill(sharp && (x % 2) && (y % 3) ? 240 : 0, i, i + 3);
      data[i + 3] = clipped && x === 0 ? 0 : 255;
    }
    return { width, height, data };
  };
  return {
    verifyLiveCapture: true, prepare: true,
    document: { createElement: () => frozen },
    verificationReader: { read: source => ({ width: 96, height: 80, card: source.card }) },
    proof: (captured, live) => captured.card === live.card ? 'ok' : 'departed',
    quadWarpRgba: () => portrait(), quadJpeg: source => source.card,
    portrait, ...overrides,
  };
}

test('footer detail contributes to the upstream sharpness score and malformed warps fail closed', async () => {
  const { measureWarpSharpness } = await images;
  const { portrait } = captureChecks();
  const flat = portrait({ sharp: false });
  assert.equal(measureWarpSharpness(flat), 0);
  assert.equal(measureWarpSharpness({ ...flat, data: flat.data.subarray(0, 20) }), null);
  const footer = portrait();
  footer.data.fill(0, 0, (footer.height - 34) * footer.width * 4);
  assert.ok(measureWarpSharpness(footer) > 180);
  assert.ok(measureWarpSharpness(footer) < measureWarpSharpness(portrait()));
});

test('verified Live uses a bounded 4K still and a single alpha-checked warp for review', async () => {
  const checks = captureChecks();
  let warps = 0;
  const h = await flow({ ...checks, quadWarpRgba(source) {
    assert.deepEqual([source.width, source.height], [2048, 1152]);
    warps++;
    return checks.portrait();
  } });
  try {
    Object.assign(h.video, { videoWidth: 3840, videoHeight: 2160, card: 'same frame' });
    await h.step(0);
    assert.equal(warps, 1);
    assert.deepEqual(h.reviews, [{ thumb: 'same frame', frame: 'same frame' }]);
  } finally { h.stop(); }
});

test('verified Live fails closed when it cannot freeze the frame', async () => {
  const h = await flow(captureChecks({ document: { createElement: () => ({ getContext: () => null }) } }));
  try {
    await h.step(0);
    assert.deepEqual(h.scans, []);
    assert.deepEqual(h.shows, []);
  } finally { h.stop(); }
});

test('verified Live fences slow completion and rejects replacement while the matcher is blocked', async () => {
  for (const scenario of ['age', 'replacement']) {
    let release;
    const h = await flow(captureChecks({ async scanFrame(_source, _options, match) {
      await new Promise(resolve => { release = resolve; });
      return match;
    } }));
    try {
      h.video.card = 'old frame';
      await h.step(0);
      if (scenario === 'replacement') h.video.card = 'different frame';
      await h.step(scenario === 'age' ? 751 : 420);
      release();
      for (let i = 0; i < 5; i++) await Promise.resolve();
      assert.deepEqual(h.reviews, scenario === 'age' ? [] : [null], scenario);
      assert.ok(h.finalizers.every(finalize => finalize() === null), 'a deferred client cannot reuse the frame');
    } finally { h.stop(); }
  }
});

test('verified Live checks the current card even after synchronous crop and JPEG work', async () => {
  const h = await flow(captureChecks({ quadJpeg(source) {
    h.video.card = 'card swapped while JPEG encoded';
    return source.card;
  } }));
  try {
    h.video.card = 'initial frame';
    await h.step(0);
    assert.deepEqual(h.reviews, [null]);
  } finally { h.stop(); }
});

test('verified Live never crops fused geometry and retries with a fresh full crop', async () => {
  const h = await flow(captureChecks());
  try {
    h.video.card = 'initial fused frame';
    h.scan = { ...result(), frames: 3 };
    await h.step(0);
    assert.deepEqual(h.reviews, [null]);
    assert.equal(h.scans[0].bestCrop, true);
    h.video.card = 'current verified frame';
    h.scan = result();
    await h.step(180);
    assert.deepEqual(h.scans[1], { reset: true, bestCrop: true, retainAcceptedBorder: false });
    assert.deepEqual(h.reviews, [null, { thumb: 'current verified frame', frame: 'current verified frame' }]);
    assert.equal(h.finalizers[0](), null);
  } finally { h.stop(); }
});

test('verified Live bounds crop retries, keeps manual fallback available and recovers with a sharp frame', async () => {
  const checks = captureChecks();
  let state = 'clipped';
  const h = await flow({ ...checks, quadWarpRgba: () => checks.portrait({ clipped: state === 'clipped', sharp: state !== 'blur' }) });
  try {
    h.video.card = 'same card in frame';
    for (const at of [0, 180, 360, 540, 990]) await h.step(at);
    assert.deepEqual(h.scans.map(s => s.bestCrop === true), [true, true, true, true, false]);
    assert.deepEqual(h.reviews, [null, null, null, null, null]);
    assert.ok(h.hints.includes('Center the full card in the frame'));
    state = 'blur';
    await h.step(1440);
    assert.equal(h.reviews.at(-1), null);
    await h.step(1640);
    assert.ok(h.hints.includes('Hold steady while the camera focuses'));
    state = 'sharp';
    await h.step(1890);
    assert.deepEqual(h.reviews.at(-1), { thumb: h.video.card, frame: h.video.card });
  } finally { h.stop(); }
});

test('the clean tentative hook sees flipping leads before onShow and crops only its own selected still', async () => {
  const frozen = { getContext: () => ({ drawImage(video) { frozen.card = video.card; } }) };
  const seen = [], thumbs = [];
  let blockScan = false, unblock;
  const h = await flow({
    document: { createElement: () => frozen },
    async scanFrame(_source, _options, match) {
      if (blockScan) await new Promise(resolve => { unblock = resolve; });
      return match;
    },
    quadJpeg(source) { thumbs.push(source.card); return 'data:image/jpeg;base64,Y2FyZA=='; },
    onTentative(raw, capture) {
      if (!raw) { seen.push(null); return; }
      seen.push([raw.best.i, capture.reset]);
      assert.equal(capture.makeView().ref[0], `p:${raw.best.i + 1}`);
      if (seen.length === 2) capture.makeThumb();
    },
  });
  try {
    h.scan = result({ accepted: false, index: 0 });
    h.video.card = 'first still';
    await h.step(0);
    h.scan = result({ accepted: false, index: 1 });
    h.video.card = 'second still';
    await h.step(120);
    assert.deepEqual(seen, [[0, true], [1, false]]);
    assert.deepEqual(h.shows, [], 'normal onShow requires consecutive matches for one lead');
    assert.deepEqual(thumbs, ['second still']);

    blockScan = true;
    await h.step(240);
    await h.step(245, 'moving');
    unblock();
    for (let i = 0; i < 5; i++) await Promise.resolve();
    assert.deepEqual(seen, [[0, true], [1, false], null], 'movement rejects the in-flight frame');
    assert.deepEqual(thumbs, ['second still']);
  } finally { h.stop(); }
});

test('the JPEG follows the recognized still and retries on a partial update without replacing tag evidence', async () => {
  const frozen = { getContext: () => ({ drawImage(video) { frozen.card = video.card; } }) };
  const cropped = [];
  let requestTagFrame = false;
  const h = await flow({
    document: { createElement: () => frozen },
    shouldRetainFrame: () => requestTagFrame,
    async scanFrame(source, options, match) {
      assert.equal(source, frozen);
      const card = source.card;
      await Promise.resolve();
      h.video.card = 'next card passing the lens';
      if (options.retainFrame) match.frameSource = { card };
      return match;
    },
    quadJpeg(source, quad, w, height) {
      assert.deepEqual(clone(quad), inner);
      assert.deepEqual([w, height], [320, 448]);
      cropped.push(source.card);
      return cropped.length === 1 ? '' : 'data:image/jpeg;base64,Y2FyZA==';
    }
  });
  try {
    Object.assign(h.video, { videoWidth: 3840, videoHeight: 2160, card: 'first scan' });
    await h.step(0);
    assert.equal(h.shows[0].thumb, '');
    assert.equal(h.reviewFrames[0], undefined);
    assert.deepEqual([frozen.width, frozen.height], [3840, 2160]);
    h.video.card = 'settled scan';
    requestTagFrame = true;
    await h.step(400);
    assert.equal(h.shows.at(-1).same, true);
    assert.equal(h.shows.at(-1).thumb, 'data:image/jpeg;base64,Y2FyZA==');
    assert.equal(h.reviewFrames.at(-1).source.card, 'settled scan');
    await h.step(800);
    assert.deepEqual(cropped, ['first scan', 'settled scan']);
    assert.equal(h.shows.at(-1).thumb, undefined, 'a good accepted thumbnail is not re-encoded each scan');
  } finally { h.stop(); }
  assert.deepEqual([frozen.width, frozen.height, frozen.readyState], [0, 0, 0]);
});

test('an unavailable snapshot never crops a later live frame for the recognized card', async () => {
  const h = await flow({
    document: { createElement: () => ({ getContext: () => null }) },
    quadJpeg() { assert.fail('live camera pixels no longer belong to this recognition'); }
  });
  try {
    await h.step(0);
    assert.equal(h.shows[0].ref[0], 'p:1');
    assert.equal(h.shows[0].thumb, '');
  } finally { h.stop(); }
});

test('an accepted scan replaces its tentative thumbnail and the next distinct card uses its own image', async () => {
  const frozen = { getContext: () => ({ drawImage(video) { frozen.card = video.card; } }) };
  const h = await flow({
    document: { createElement: () => frozen },
    quadJpeg: source => source.card
  });
  try {
    h.scan = result({ accepted: false });
    h.video.card = 'provisional image';
    await h.step(0);
    await h.step(120);
    assert.equal(h.shows.at(-1).thumb, 'provisional image');
    h.scan = result({ accepted: true });
    h.video.card = 'accepted image';
    await h.step(240);
    assert.equal(h.shows.at(-1).thumb, 'accepted image');
    h.scan = result({ index: 1 });
    h.video.card = 'second card image';
    await h.step(660);
    assert.equal(h.shows.at(-1).ref[0], 'p:2');
    assert.equal(h.shows.at(-1).thumb, 'second card image');
  } finally { h.stop(); }
});

test('neither preview reader touches pixels while the camera has only metadata or zero intrinsic dimensions', async () => {
  const { createGrabber } = await import(path.join(runtime, 'core/frame.js'));
  const { createFrameReader } = await import(path.join(runtime, 'app/video-frames.js'));
  const video = { videoWidth: 640, videoHeight: 480, width: 640, height: 480, readyState: 1 };
  const grabber = createGrabber(video);
  const reader = createFrameReader();
  try {
    function assertNoFrame() {
      assert.equal(reader.read(video, 320, true), null);
      assert.equal(grabber.grab(true), null);
      assert.equal(grabber.grabSmall(), null);
    }
    assertNoFrame();
    video.readyState = 4;
    video.videoWidth = 0;
    assertNoFrame();
  } finally { grabber.dispose(); }
});

for (const [label, nextIndex] of [['duplicate', 0], ['same-art reprint', 1]]) {
  test(`rearming after absence restores a full payload for a ${label} before the old art hold expires`, async () => {
    const h = await flow({ sameArt: true });
    try {
      const camera = h.video;
      await h.step(0);
      assert.equal(h.shows[0].same, false);
      h.scan = result({ solid: false });
      await h.step(400); await h.step(900);
      h.scan = result({ index: nextIndex });
      await h.step(1400);
      assert.equal(h.shows.at(-1).same, true, 'the old accepted-art hold otherwise emits an unusable partial update');
      const before = h.shows.length;
      h.restart(); await h.step(1401);
      assert.equal(h.video, camera);
      assert.equal(h.shows.length, before + 1);
      assert.equal(h.shows.at(-1).same, false);
      assert.equal(h.shows.at(-1).ref[0], `p:${nextIndex + 1}`);
    } finally { h.stop(); }
  });
}

test('brief movement keeps the accepted inner outline searching, then requests a fresh border retry', async () => {
  const h = await flow();
  try {
    await h.step(0); await h.step(10);
    assert.equal(h.draw.state, 'matched');
    await h.step(100, 'moving'); await h.step(180, 'moving');
    assert.equal(h.draw.state, 'searching', 'old acceptance never keeps green while moving');
    assert.deepEqual(h.draw.quad, inner, 'the nested holder does not replace the accepted card during the retry');
    h.scan = result({ quad: shifted(inner, 2) });
    await h.step(450, 'stable');
    assert.deepEqual(h.scans[1], { reset: true, retainAcceptedBorder: true });
    await h.step(460, 'stable');
    assert.equal(h.draw.state, 'matched', 'green returns only after a new accepted scan');
  } finally { h.stop(); }
});

test('retention expires from the accepted scan time and repeated outlines cannot extend it', async () => {
  const h = await flow();
  try {
    await h.step(0); await h.step(10);
    for (const t of [100, 200, 300, 400, 500, 600, 650]) await h.step(t, 'moving');
    assert.deepEqual(h.draw.quad, inner);
    await h.step(701, 'moving'); await h.step(710, 'moving');
    assert.notDeepEqual(h.draw.quad, inner, 'expiry releases the original pose despite compatible holder observations');
    await h.step(720, 'stable');
    assert.equal(h.scans.at(-1).retainAcceptedBorder, false);
  } finally { h.stop(); }
});

test('normal outline tracking is unchanged when border retention is disabled', async () => {
  const h = await flow({ enabled: false });
  try {
    await h.step(0); await h.step(10); await h.step(100, 'moving'); await h.step(200, 'moving');
    assert.notDeepEqual(h.draw.quad, inner);
    assert.equal(h.draw.state, 'searching');
    await h.step(450, 'stable');
    assert.deepEqual(h.scans[1], { reset: true, retainAcceptedBorder: false });
  } finally { h.stop(); }
});

test('outline coordinates from a smaller frame retain the same inner pose without scaling confusion', async () => {
  const h = await flow();
  try {
    await h.step(0); await h.step(10);
    h.outline = { quad: scale(holder, 0.25), w: 80, h: 112 };
    await h.step(100, 'moving'); await h.step(200, 'moving');
    assert.deepEqual(h.draw.quad, inner); assert.equal(h.draw.state, 'searching');
    await h.step(450, 'stable');
    assert.equal(h.scans[1].retainAcceptedBorder, true);
  } finally { h.stop(); }
});

test('large translation, rotation and frame-aspect changes release the old border before the next scan', async () => {
  const angle = Math.PI / 4, cx = 160, cy = 200;
  const rotated = inner.map(([x, y]) => [cx + (x - cx) * Math.cos(angle) - (y - cy) * Math.sin(angle), cy + (x - cx) * Math.sin(angle) + (y - cy) * Math.cos(angle)]);
  for (const outline of [{ quad: shifted(inner, 130), w: 320, h: 448 }, { quad: rotated, w: 320, h: 448 }, { quad: holder, w: 320, h: 180 }]) {
    const h = await flow();
    try {
      await h.step(0); await h.step(10); h.outline = outline;
      await h.step(100, 'moving'); await h.step(200, 'moving'); await h.step(450, 'stable');
      assert.equal(h.scans[1].retainAcceptedBorder, false);
    } finally { h.stop(); }
  }
});

test('camera dimension changes and confirmed no-card scans clear retention', async () => {
  const changed = await flow();
  try {
    await changed.step(0); await changed.step(10); changed.video.videoHeight = 720;
    await changed.step(100, 'moving'); await changed.step(450, 'stable');
    assert.equal(changed.scans[1].retainAcceptedBorder, false);
  } finally { changed.stop(); }
  const removed = await flow();
  try {
    await removed.step(0); await removed.step(10); await removed.step(100, 'moving');
    removed.scan = result({ solid: false });
    await removed.step(450, 'stable'); await removed.step(460, 'moving');
    assert.notDeepEqual(removed.draw?.quad, inner, 'a no-card scan releases the held geometry immediately');
    removed.scan = result(); await removed.step(1000, 'stable');
    assert.equal(removed.scans.at(-1).retainAcceptedBorder, false);
  } finally { removed.stop(); }
});

test('an unaccepted replacement and stopping cannot retain the previous accepted card', async () => {
  const h = await flow();
  await h.step(0); await h.step(10); await h.step(100, 'moving');
  h.scan = result({ accepted: false, quad: shifted(inner, 3), index: 1 });
  await h.step(450, 'stable'); await h.step(500, 'moving');
  h.scan = result({ index: 1 }); await h.step(550, 'stable');
  assert.equal(h.scans.at(-1).retainAcceptedBorder, false);
  h.stop();
  const draws = h.draws.length; await h.step(600, 'moving');
  assert.equal(h.draws.length, draws);
});

test('a newly accepted identity replaces rather than retaining the previous card pose', async () => {
  const h = await flow();
  try {
    await h.step(0); await h.step(10); await h.step(100, 'moving');
    const replacement = shifted(inner, 30);
    h.scan = result({ index: 1, quad: replacement });
    await h.step(450, 'stable'); await h.step(470, 'moving');
    assert.deepEqual(h.draw.quad, replacement); assert.equal(h.draw.state, 'searching');
  } finally { h.stop(); }
});

async function backendHarness({ worker = false, bitmap = false } = {}) {
  const messages = [], engineOptions = [];
  const engine = { setPack() {}, setAllow() {}, reset() {}, dispose() {},
    scanMat(_mat, options) { engineOptions.push(clone(options)); return { ms: { total: 1 } }; } };
  const video = { videoWidth: 640, videoHeight: 896, readyState: 4 };
  const frame = { data: new Uint8ClampedArray(4), width: 1, height: 1 };
  class FakeWorker {
    postMessage(message) {
      messages.push(message);
      Promise.resolve().then(() => this.onmessage?.({ data: message.type === 'init'
        ? { type: 'ready', bitmap } : { type: message.type, seq: message.seq, scan: { ms: { total: 1 } } } }));
    }
    terminate() {}
  }
  const context = vm.createContext({ console, performance: { now: () => 0 },
    Worker: worker ? FakeWorker : undefined, createImageBitmap: async () => ({ width: 640, height: 896, close() {} }),
    setTimeout(fn, milliseconds) { if (milliseconds === 0) Promise.resolve().then(fn); return 0; }, clearTimeout() {} });
  const exports = {
    './shared.js': { versioned: value => value, importMap: () => ({}) },
    './video-frames.js': { createFrameReader: () => ({ read: () => frame }) },
    '../core/cv.js': { pickSrc: () => 'test-cv', cvReady: async () => {} },
    '../core/pack.js': { buildPackFlags: (_game, refs) => new Uint8Array(refs.length) },
    '../core/frame.js': { createGrabber: () => ({ grab: () => ({ mat: {} }), release() {}, dispose() {} }) },
    './scan-engine.js': { createScanEngine: () => engine }
  };
  const modules = new Map();
  async function stub(specifier) {
    if (modules.has(specifier)) return modules.get(specifier);
    assert.ok(exports[specifier], specifier);
    const values = exports[specifier];
    const mod = new vm.SyntheticModule(Object.keys(values), function () { for (const [key, value] of Object.entries(values)) this.setExport(key, value); }, { context });
    modules.set(specifier, mod); await mod.link(() => {}); await mod.evaluate(); return mod;
  }
  const mod = new vm.SourceTextModule(fs.readFileSync(path.join(runtime, 'app/scan-backends.js'), 'utf8'), {
    context, importModuleDynamically: specifier => stub(specifier)
  });
  await mod.link(specifier => stub(specifier)); await mod.evaluate();
  return { backend: await mod.namespace.createBackend(), messages, engineOptions, video };
}

test('main-thread fallback forwards the border-retry flag and defaults it off', async () => {
  const h = await backendHarness();
  try {
    await h.backend.scan(h.video, { reset: true, retainAcceptedBorder: true });
    await h.backend.scan(h.video, { reset: true });
    assert.deepEqual(h.engineOptions, [{ reset: true, bestCrop: false, retainAcceptedBorder: true }, { reset: true, bestCrop: false, retainAcceptedBorder: false }]);
  } finally { h.backend.dispose(); }
});

test('both bitmap and RGBA worker transports forward the retry flag', async () => {
  for (const bitmap of [false, true]) {
    const h = await backendHarness({ worker: true, bitmap });
    try {
      await h.backend.scan(h.video, { reset: true, retainAcceptedBorder: true });
      await h.backend.scan(h.video, { reset: true });
      const scans = h.messages.filter(message => message.type === 'scan');
      assert.equal(scans.length, 2); assert.equal(scans[0].retainAcceptedBorder, true); assert.equal(scans[1].retainAcceptedBorder, false);
      assert.equal(!!scans[0].bitmap, bitmap); assert.equal(!!scans[0].image, !bitmap);
    } finally { h.backend.dispose(); }
  }
});

test('the worker sends the explicit retry flag to the engine for both frame formats', async () => {
  const replies = [], engineOptions = [];
  const self = { location: { origin: 'https://local.test' }, postMessage(message) { replies.push(message); } };
  class Canvas {
    constructor(width, height) { this.width = width; this.height = height; }
    getContext() { return { drawImage() {}, getImageData: () => ({ width: this.width, height: this.height, data: new Uint8ClampedArray(this.width * this.height * 4) }) }; }
  }
  const engine = { scanRGBA(_image, options) { engineOptions.push(clone(options)); return { ms: {} }; } };
  const context = vm.createContext({ console, self, URL, OffscreenCanvas: Canvas, performance: { now: () => 0 },
    fetch: async () => ({ ok: true, text: async () => '' }) });
  const values = { createModuleLoader: () => async specifier => specifier.endsWith('/core/cv.js')
    ? { setCv() {}, settle: async () => ({}) } : { createScanEngine: () => engine } };
  const graph = new vm.SyntheticModule(Object.keys(values), function () { for (const [key, value] of Object.entries(values)) this.setExport(key, value); }, { context });
  await graph.link(() => {}); await graph.evaluate();
  const script = new vm.Script(fs.readFileSync(path.join(runtime, 'app/quickscan-worker.js'), 'utf8'), {
    importModuleDynamically: async () => graph
  });
  script.runInContext(context);
  async function send(message) {
    const count = replies.length; self.onmessage({ data: message });
    for (let i = 0; i < 100 && replies.length === count; i++) await new Promise(setImmediate);
    assert.ok(replies.length > count, 'worker reply'); assert.notEqual(replies.at(-1).type, 'error', JSON.stringify(replies.at(-1)));
  }
  await send({ type: 'init', map: {}, cvUrl: 'test-cv' });
  await send({ type: 'scan', seq: 1, reset: true, retainAcceptedBorder: true, image: { data: new Uint8ClampedArray(4), width: 1, height: 1 } });
  await send({ type: 'scan', seq: 2, reset: true, retainAcceptedBorder: true, bitmap: { width: 1, height: 1, close() {} } });
  await send({ type: 'scan', seq: 3, reset: true, image: { data: new Uint8ClampedArray(4), width: 1, height: 1 } });
  assert.deepEqual(engineOptions, [{ reset: true, bestCrop: false, retainAcceptedBorder: true }, { reset: true, bestCrop: false, retainAcceptedBorder: true }, { reset: true, bestCrop: false, retainAcceptedBorder: false }]);
});

async function engineHarness() {
  let clock = 0;
  const config = { trackPresent: true, fullPresent: true, trackAccepted: true, fullAccepted: true, cardIndex: 0 };
  const calls = { track: [], full: [], matches: [] };
  const context = vm.createContext({ console, performance: { now: () => clock } });
  function detection(quad, tracked) {
    return { present: tracked ? config.trackPresent : config.fullPresent, tracked, raw: 1, rejected: 0,
      quads: [quad], support: [0.9], cands: [{ quad, base: 0, support: 0.9 }], ms: { lsd: 0 } };
  }
  function card(mat, quad) {
    return { query: { lo: new Uint32Array(1), hi: new Uint8Array(1),
      accepted: quad[0][0] === 92 ? config.trackAccepted : config.fullAccepted, index: config.cardIndex }, delete() {} };
  }
  const stubs = {
    '../core/cv.js': { cv: {} },
    '../core/detect.js': {
      detectCandidates(mat, options) { calls.full.push({ mat, options: clone(options) }); return detection(clone(inner), false); },
      trackCandidates(_mat, seeds, options) { calls.track.push({ seeds: clone(seeds), options: clone(options) }); return config.trackPresent ? detection(shifted(inner, 2), true) : null; },
      fastQuad: () => null
    },
    '../core/warp.js': { warpCard: card, warpCardPair: (mat, quad) => [card(mat, quad), card(mat, quad)] },
    '../core/hash.js': { bh1Query: image => image.query },
    '../core/quality.js': { glareScore: () => 0 },
    '../core/localmatch.js': { GAP_MIN: 1.5,
      matchFrames(_pack, frames) {
        calls.matches.push(clone(frames));
        const frame = frames.length - 1, query = frames[frame][0];
        return { accepted: query.accepted, gap: query.accepted ? 5 : 0, hint: 'retry', confidence: query.accepted ? 96 : 40,
          best: { i: query.index, frame, cand: 0, d: 1, match_pct: 99, confidence: 96, siblings: [] }, top: [] };
      }
    }
  };
  const modules = new Map();
  const file = path.join(runtime, 'app/scan-engine.js');
  const module = new vm.SourceTextModule(fs.readFileSync(file, 'utf8'), { context, identifier: file });
  await module.link(async specifier => {
    if (modules.has(specifier)) return modules.get(specifier);
    const exports = stubs[specifier];
    const dependency = exports ? new vm.SyntheticModule(Object.keys(exports), function () {
      for (const [key, value] of Object.entries(exports)) this.setExport(key, value);
    }, { context }) : new vm.SourceTextModule(fs.readFileSync(path.resolve(path.dirname(file), specifier), 'utf8'), { context });
    modules.set(specifier, dependency); await dependency.link(() => {}); return dependency;
  });
  await module.evaluate();
  const engine = module.namespace.createScanEngine();
  const pack = { n: 2, lo: new Uint32Array(), hi: new Uint8Array(), cl: new Int32Array([-1, -1]) };
  engine.setPack(pack);
  return { engine, config, calls, pack,
    scan(t, options = {}, dimensions = { cols: 320, rows: 448 }) { clock = t; return engine.scanMat(dimensions, options); }
  };
}

test('engine retries recent accepted coordinates with fresh current-frame matching and no fused history', async () => {
  const h = await engineHarness();
  const first = h.scan(0); assert.equal(first.result.accepted, true);
  const retried = h.scan(100, { reset: true, retainAcceptedBorder: true });
  assert.equal(retried.diagnostics.borderRetry, true); assert.equal(retried.diagnostics.borderRetained, true);
  assert.equal(retried.result.accepted, true); assert.equal(retried.tracked, true); assert.equal(retried.frames, 1);
  assert.equal(h.calls.full.length, 1, 'a freshly revalidated tracked card does not pay for unrelated full search');
  assert.equal(h.calls.matches.at(-1).length, 1, 'motion reset carries no prior image/hash votes');
  assert.deepEqual(h.calls.track[0], { seeds: [inner], options: { drift: 0.04 } });
  h.engine.dispose();
});

test('engine retention accepts the 650ms boundary but not expired, rewound or resized frames', async () => {
  for (const [time, dimensions, expected] of [[650, { cols: 320, rows: 448 }, true], [651, { cols: 320, rows: 448 }, false],
    [-1, { cols: 320, rows: 448 }, false], [100, { cols: 640, rows: 896 }, false]]) {
    const h = await engineHarness(); h.scan(0);
    const out = h.scan(time, { reset: true, retainAcceptedBorder: true }, dimensions);
    assert.equal(out.diagnostics.borderRetry === true, expected);
    assert.equal(h.calls.track.length, expected ? 1 : 0);
    h.engine.dispose();
  }
});

test('engine rejection or failed refit immediately searches the same frame normally', async () => {
  for (const changes of [{ trackAccepted: false }, { trackPresent: false }]) {
    const h = await engineHarness(); h.scan(0); Object.assign(h.config, changes);
    const out = h.scan(100, { reset: true, retainAcceptedBorder: true });
    assert.equal(out.diagnostics.borderRetry, true); assert.equal(out.diagnostics.borderRetained, false);
    assert.equal(out.tracked, false); assert.equal(out.result.accepted, true);
    assert.equal(h.calls.full.length, 2, 'fallback searches the current frame rather than waiting for another video frame');
    assert.equal(out.frames, 1); h.engine.dispose();
  }
});

test('a different freshly matched card cannot validate the previous accepted border preference', async () => {
  const h = await engineHarness(); h.scan(0); h.config.cardIndex = 1;
  const out = h.scan(100, { reset: true, retainAcceptedBorder: true });
  assert.equal(out.diagnostics.borderRetry, true); assert.equal(out.diagnostics.borderRetained, false);
  assert.equal(out.result.best.i, 1); assert.equal(h.calls.full.length, 2);
  assert.equal(out.tracked, false, 'replacement identification comes from normal search'); h.engine.dispose();
});

test('blank and ambiguous frames discard the accepted seed instead of extending its lifetime', async () => {
  for (const changes of [{ trackPresent: false, fullPresent: false }, { trackAccepted: false, fullAccepted: false }]) {
    const h = await engineHarness(); h.scan(0); Object.assign(h.config, changes);
    const failed = h.scan(100, { reset: true, retainAcceptedBorder: true });
    assert.equal(failed.result?.accepted === true, false);
    Object.assign(h.config, { trackPresent: true, fullPresent: true, trackAccepted: true, fullAccepted: true });
    const later = h.scan(200, { reset: true, retainAcceptedBorder: true });
    assert.equal(later.diagnostics.borderRetry, undefined, 'a failed attempt cannot keep an earlier accepted seed alive');
    h.engine.dispose();
  }
});

test('hard reset, pack replacement, allow-mask changes and disposal clear geometry retention', async () => {
  for (const action of [h => h.engine.reset(), h => h.engine.setPack(h.pack), h => h.engine.setAllow(new Uint8Array([1, 1])), h => h.engine.dispose()]) {
    const h = await engineHarness(); h.scan(0); action(h);
    const out = h.scan(100, { reset: true, retainAcceptedBorder: true });
    assert.equal(out.diagnostics.borderRetry, undefined); assert.equal(h.calls.track.length, 0); h.engine.dispose();
  }
});

test('engine keeps the original full-reset behavior unless retention is explicitly requested', async () => {
  const h = await engineHarness(); h.scan(0);
  const out = h.scan(100, { reset: true });
  assert.equal(out.diagnostics.borderRetry, undefined); assert.equal(h.calls.track.length, 0); assert.equal(h.calls.full.length, 2);
  h.engine.dispose();
});
