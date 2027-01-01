const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '../../CardShowScanner/Resources/TCGTrackingBridge.js'), 'utf8');
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
function harness({ denyCamera = false, cacheState = 'ok', beforePackReady, acquireCamera, playVideo,
  cameraConstraintsSupported = false, applyCameraConstraints, cameraSettings, cameraCapabilities, cameraDevices, cameraLabel,
  scanPhoto, createPhotoBitmap, videoSize, packRefs, recommend,
  videoFrameCallbacks = false, monotonicClock = true, canvasJPEG, previewPixels } = {}) {
  const messages = [], elements = [], events = new Map(), windowEvents = new Map(), trackEvents = new Map(), draws = [];
  let overlayDestroyed = 0;
  const packOptions = [], cameraTracks = [], cameraRequestOptions = [], cameraConstraintCalls = [], photoCalls = [], bitmaps = [], photoDraws = [];
  const timers = new Map(), frames = new Map(), videoFrames = new Map(); let scheduleID = 0;
  let captureOptions, scannerOptions, scannerStarts = 0, activeLoops = 0, cameraRequests = 0, stopped = 0, disposed = 0, packSets = 0, now = 0;
  const element = tag => {
    const e = { tag, style: {}, children: [], append(...items) { this.children.push(...items); }, setAttribute() {},
      remove() { this.removed = true; }, async play() { await playVideo?.(); },
      videoWidth: videoSize?.[0] ?? 1920, videoHeight: videoSize?.[1] ?? 1080,
      getContext() { return {
        drawImage(...args) { photoDraws.push({ args, tracksLive: cameraTracks.some(track => track.readyState === 'live') }); },
        getImageData: previewPixels
      }; } };
    if (tag === 'canvas' && canvasJPEG) e.toDataURL = canvasJPEG;
    if (tag === 'video') Object.assign(e, { readyState: 2, HAVE_CURRENT_DATA: 2, currentTime: 0 });
    if (tag === 'video') e.addEventListener = (type, handler) => { e[type] = handler; };
    if (tag === 'video' && videoFrameCallbacks) {
      e.requestVideoFrameCallback = fn => { const id = ++scheduleID; videoFrames.set(id, fn); return id; };
      e.cancelVideoFrameCallback = id => videoFrames.delete(id);
    }
    elements.push(e); return e;
  };
  const body = element('body');
  const document = { body, hidden: false, createElement: element,
    addEventListener(name, fn) { events.set(name, fn); }, removeEventListener(name) { events.delete(name); } };
  const backend = { setPack() { packSets++; }, dispose() { disposed++; },
    async scanImage(bitmap, options) {
      photoCalls.push({ bitmap, options: clean(options), tracksStopped: cameraTracks.every(track => track.readyState === 'ended') });
      try { return scanPhoto ? await scanPhoto(bitmap, options) : photoResult(); }
      finally { bitmap.close(); }
    } };

  const modules = {
    'core/pack.js': { async loadPack(game, progress, options) {
      packOptions.push(options);
      if (game !== 'tcgp:3') throw new Error('No downloadable pack is available for this game.');
      progress(1, 1, { downloaded: 0, total: 0, cache: cacheState, cachedHashShards: 1, cachedMetaShards: 1, storage: { persisted: false } });
      await beforePackReady?.();
      return { game, refs: packRefs ?? Array.from({ length: 8 }, (_, index) => tuple(123 + index)) };
    } },
    'app/desk-images.js': {
      thumbUrl: thumbnail => thumbnail.jpeg,
      quadJpeg: (source, quad, w, h, cap) => {
        assert.equal(source.tag, 'canvas');
        assert.equal(cap, 60_000);
        return 'data:image/jpeg;base64,/9j/2Q==';
      }
    },
    'app/desk-results.js': { candidatesFrom(pack, result, max) {
      return (result.mockCands || result.top || [result.best]).slice(0, max).map(row => ({
        tuple: pack.refs[row.i], ref: pack.refs[row.i]?.[0], confidence: row.confidence ?? result.confidence,
        printingState: row.printing?.state ?? result.best.printing?.state
      }));
    } },
    'app/scan-backends.js': { createBackend: async () => backend },
    'core/overlay.js': { createOverlay: () => ({ draw(options) { draws.push(options); }, clear() {}, setSource() {}, destroy() { overlayDestroyed++; } }) },
    'app/quickscan.js': { startQuickScan(options) { scannerStarts++; activeLoops++; scannerOptions = options; let active = true; return () => { if (active) { active = false; activeLoops--; stopped++; } }; } },
    'app/shared.js': { useScope(scope) { assert.equal(scope, 'price'); }, catalogDetail() {} }
  };
  const sandbox = { URL, console, document, AbortController,
    async createImageBitmap(canvas) {
      if (createPhotoBitmap) await createPhotoBitmap(canvas);
      const bitmap = { width: canvas.width, height: canvas.height, closed: false, close() { this.closed = true; } };
      bitmaps.push(bitmap); return bitmap;
    },
    performance: monotonicClock ? { now: () => now } : undefined,
    setTimeout(fn, delay) { const id = ++scheduleID; timers.set(id, { fn, delay }); return id; }, clearTimeout(id) { timers.delete(id); },
    requestAnimationFrame(fn) { const id = ++scheduleID; frames.set(id, fn); return id; }, cancelAnimationFrame(id) { frames.delete(id); },
    navigator: { mediaDevices: { async getUserMedia(options) {
      cameraRequests++; cameraRequestOptions.push(clean(options));
      if (denyCamera) throw Object.assign(new Error('Camera permission denied'), { name: 'NotAllowedError' });
      captureOptions = options; await acquireCamera?.(options);
      const track = { kind: 'video', readyState: 'live', fps: options.video.frameRate?.ideal ?? 30,
        requestedFacing: options.video.facingMode?.exact ?? options.video.facingMode?.ideal,
        requestedDeviceId: options.video.deviceId?.exact ?? options.video.deviceId?.ideal,
        stop() { this.readyState = 'ended'; stopped++; }, addEventListener(name, fn) { trackEvents.set(name, fn); },
        getSettings() { return cameraSettings ? cameraSettings(this) : { frameRate: this.fps }; } };
      if (cameraLabel) track.label = cameraLabel(track);
      if (cameraCapabilities) track.getCapabilities = () => cameraCapabilities(track);
      if (cameraConstraintsSupported || applyCameraConstraints) track.applyConstraints = async constraints => {
        cameraConstraintCalls.push({ track, constraints: clean(constraints) });
        await applyCameraConstraints?.(constraints, track);
        if (track.readyState !== 'ended' && Number.isFinite(constraints.frameRate?.ideal)) track.fps = constraints.frameRate.ideal;
      };
      cameraTracks.push(track);
      return { getTracks: () => [track], getVideoTracks: () => [track] };
    }, ...(cameraDevices ? { enumerateDevices: async () => cameraDevices(cameraTracks) } : {}) } },
    window: { addEventListener(name, fn) { windowEvents.set(name, fn); }, removeEventListener(name) { windowEvents.delete(name); }, webkit: { messageHandlers: { scanResult: { postMessage: m => messages.push(JSON.parse(JSON.stringify(m))) } } } }
  };
  if (recommend) {
    const handlers = sandbox.window.webkit.messageHandlers;
    handlers.cardShowReference = { postMessage: async body => body };
    handlers.cardShowCollector = { postMessage: async body => body };
  }
  const context = vm.createContext(sandbox);
  const script = new vm.Script(source, { importModuleDynamically: async specifier => {
    const prefix = '/newscanplus/assets/js/';
    const exports = specifier === '/features/review.js' && recommend ? { recommend }
      : specifier.startsWith(prefix) && modules[specifier.slice(prefix.length)];
    assert.ok(exports, specifier);
    const mod = new vm.SyntheticModule(Object.keys(exports), function () { for (const [k, v] of Object.entries(exports)) this.setExport(k, v); }, { context });
    await mod.link(() => {}); await mod.evaluate(); return mod;
  } });
  script.runInContext(context);
  return { bridge: sandbox.CardShowBridge, messages, elements, events, windowEvents, trackEvents, draws, document, timers, frames,
    flushTimers() { const pending = [...timers.values()]; timers.clear(); for (const timer of pending) timer.fn(); },
    flushFrames() { const pending = [...frames.values()]; frames.clear(); for (const frame of pending) frame(); },
    videoFrames,
    emitVideoFrame(metadata) { const pending = [...videoFrames.values()]; videoFrames.clear(); for (const fn of pending) fn(now, metadata); },
    get overlayDestroyed() { return overlayDestroyed; }, advance(ms) { now += ms; },
    packOptions, cameraTracks, cameraRequestOptions, cameraConstraintCalls, photoCalls, bitmaps, photoDraws, get activeLoops() { return activeLoops; }, get scannerOptions() { return scannerOptions; }, get scannerStarts() { return scannerStarts; }, get cameraRequests() { return cameraRequests; }, get captureOptions() { return captureOptions; }, get stopped() { return stopped; }, get disposed() { return disposed; }, get packSets() { return packSets; } };
}
const tuple = (id = 123, variants = [{ id: 10, label: 'Normal', nm: 1.25, primary: true }, { id: 11, label: 'Holofoil', nm: 2.5 }]) =>
  [`p:${id}`, `Sample ${id}`, '1/10', 'DEMO', 'Demo Set', '', 'https://cdn.tcgtracking.com/test.jpg', variants];
function photoResult({ accepted = true, score = 96, count = 1, printingState = 'ambiguous' } = {}) {
  return { cards: count ? [{ result: { accepted, confidence: score, gap: 3,
    best: { i: 0, d: 7, confidence: score, printing: { state: printingState } },
    top: Array.from({ length: 7 }, (_, i) => ({ i, confidence: score - i, d: 7 + i })) } }] : [], ms: { total: 44 } };
}
function settle(h, view) {
  h.scannerOptions.onShow(view);
  for (let i = 0; i < 2; i++) {
    h.advance(400);
    h.scannerOptions.onShow({ same: true, accepted: true, confidence: view.confidence });
  }
}
function removeObservedCard(h) {
  h.scannerOptions.onStats({ diagnostics: { solid: false } });
  h.advance(300); h.scannerOptions.onStats({ diagnostics: { solid: false } });
}
function clean(value) { return JSON.parse(JSON.stringify(value)); }
test('winner, candidate metadata and per-printing price/SKU survive', () => {
  const { bridge } = harness();
  const result = bridge.normalizeView({ ref: tuple(), confidence: 96, accepted: true, cands: [{ tuple: tuple(124), confidence: 75 }] });
  assert.equal(result.candidates.length, 2); assert.equal(result.candidates[0].ref, 'p:123');
  assert.equal(result.candidates[1].name, 'Sample 124');
  assert.equal(result.candidates[0].printings[1].marketPrice, 2.5);
  assert.equal(result.candidates[0].printings[1].skuID, '11');
});
test('same:true is a partial update, not a fresh card payload', () => {
  const { bridge } = harness();
  assert.deepEqual(clean(bridge.normalizeView({ same: true, accepted: true, confidence: 97 })), { kind: 'scan', same: true, accepted: true, confidence: 97 });
});
test('five-candidate limit and product deduplication', () => {
  const { bridge } = harness();
  const result = bridge.normalizeView({ ref: tuple(), cands: Array.from({ length: 12 }, (_, i) => ({ tuple: tuple(123 + i), confidence: 90 })) });
  assert.equal(result.candidates.length, 5); assert.equal(new Set(result.candidates.map(c => c.ref)).size, 5);
});
test('unknown prices remain null; unsafe image URLs are rejected', () => {
  const { bridge } = harness(); const card = tuple(123, [{ label: 'Normal', nm: null }]); card[6] = 'javascript:alert(1)';
  card[0] = 'u:123';
  const result = bridge.normalizeView({ ref: card });
  assert.equal(result.candidates[0].marketPrice, null); assert.equal(result.candidates[0].imageURL, null);
});
test('photo matches carry their exact artwork and use the documented fallback for TCGplayer products only', async t => {
  const artwork = [
    ['p:123', 'https://unexpected:credentials@catalog.example/private.jpg'],
    ['t:124', 'https://catalog.example/124.webp?variant=normal'],
    ['ts:125', '/catalog/images/custom-125.jpg'],
    ['u:126', 'https://catalog.example/local-126.jpg'],
    ['t:127', 'http://catalog.example/127.jpg']
  ];
  const packRefs = artwork.map(([ref, url], i) => {
    const card = tuple(123 + i); card[0] = ref; card[6] = url; return card;
  });
  const h = harness({ packRefs }); t.after(() => h.bridge.stop());
  const nonce = 'exact-photo-artwork';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  const scan = h.messages.find(message => message.kind === 'scan');
  assert.deepEqual(scan.candidates.map(({ ref, imageURL }) => [ref, imageURL]), [
    ['p:123', 'https://cdn.tcgtracking.com/product/123_200w.jpg'],
    ['t:124', artwork[1][1]], ['ts:125', 'https://tcgtracking.com/catalog/images/custom-125.jpg'],
    ['u:126', artwork[3][1]], ['t:127', null]
  ]);
});
test('invalid refs, numeric strings and nonfinite values are not trusted', () => {
  const { bridge } = harness(); const card = tuple(123, [{ label: 'Normal', nm: '0', id: 'not-a-sku' }]);
  const result = bridge.normalizeView({ ref: card, confidence: Infinity, accepted: 'true' });
  assert.equal(result.accepted, false); assert.equal(result.confidence, 0);
  assert.equal(result.candidates[0].marketPrice, null); assert.equal(result.candidates[0].skuID, null);
  card[0] = 'bad'; assert.equal(bridge.normalizeView({ ref: card }).candidates.length, 0);
});
test('ambiguous printing is explicitly carried to native confirmation', () => {
  const { bridge } = harness();
  assert.equal(bridge.normalizeView({ ref: tuple(), printing: { state: 'ambiguous' } }).candidates[0].requiresPrintingSelection, true);
});
test('camera bootstrap uses module interfaces and delivers scan/hide with nonce', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'test-nonce', game: 'tcgp:3' });
  const button = h.elements.find(e => e.tag === 'button'); await button.onclick();
  assert.equal(h.captureOptions.audio, false); assert.deepEqual(clean(h.captureOptions.video.facingMode), { exact: 'environment' });
  assert.ok(h.scannerOptions); assert.equal(button.hidden, true);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan'); assert.equal(h.messages.at(-1).nonce, 'test-nonce');
  h.scannerOptions.onHide(); assert.equal(h.messages.at(-1).kind, 'scan');
  h.bridge.releaseReview();
  removeObservedCard(h); assert.equal(h.messages.at(-1).kind, 'hide');
  h.bridge.stop(); assert.ok(h.stopped >= 2); assert.equal(h.disposed, 1);
  const count = h.messages.length; h.scannerOptions.onShow({ ref: tuple() }); assert.equal(h.messages.length, count);
});
test('automatic startup keeps page controls hidden while loading and waiting for playback', { timeout: 5000 }, async () => {
  const packEntered = deferred(), releasePack = deferred(), playEntered = deferred(), releasePlay = deferred();
  const h = harness({
    beforePackReady() { packEntered.resolve(); return releasePack.promise; },
    playVideo() { playEntered.resolve(); return releasePlay.promise; }
  });
  const startup = h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  await packEntered.promise;
  const button = h.elements.find(e => e.tag === 'button');
  const root = h.elements.find(e => e.tag === 'section'), hint = root.children.at(-1);
  assert.equal(button.hidden, true, 'native progress is the only startup control');
  assert.equal(hint.hidden, true, 'page status must not cover native camera UI');
  assert.equal(h.captureOptions, undefined, 'database loading remains before camera capture');
  releasePack.resolve();
  await playEntered.promise;
  assert.equal(button.hidden, true);
  assert.equal(hint.hidden, true);
  assert.equal(h.scannerStarts, 0, 'recognition waits for playback to finish');
  assert.equal(h.messages.some(m => m.event === 'scanner_ready'), false);
  releasePlay.resolve();
  await startup;
  assert.equal(h.scannerStarts, 1);
  assert.equal(h.messages.filter(m => m.event === 'scanner_ready').length, 1);
  assert.equal(button.hidden, true);
  assert.equal(hint.hidden, true);
  h.bridge.stop();
});
test('automatic startup failure exposes an enabled retry button', { timeout: 5000 }, async () => {
  const packEntered = deferred(), releasePack = deferred();
  const h = harness({ beforePackReady() { packEntered.resolve(); return releasePack.promise; } });
  const startup = h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  await packEntered.promise;
  const button = h.elements.find(e => e.tag === 'button');
  assert.equal(button.hidden, true);
  releasePack.reject(new Error('Saved database could not be opened'));
  await startup;
  assert.equal(button.hidden, false);
  assert.equal(button.disabled, false);
  assert.equal(button.textContent, 'Retry Scanner');
  assert.equal(h.scannerStarts, 0);
  assert.equal(h.messages.some(m => m.event === 'scanner_ready'), false);
  assert.match(h.messages.at(-1).message, /Saved database could not be opened/);
  h.bridge.stop();
});
for (const action of ['stop', 'background']) {
  test(`${action} during pending playback releases capture without starting recognition`, { timeout: 5000 }, async () => {
    const playEntered = deferred(), releasePlay = deferred();
    const h = harness({ playVideo() { playEntered.resolve(); return releasePlay.promise; } });
    const startup = h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
    await playEntered.promise;
    const video = h.elements.find(e => e.tag === 'video');
    assert.ok(video.srcObject, 'capture was acquired before playback completed');
    if (action === 'stop') h.bridge.stop();
    else { h.document.hidden = true; h.events.get('visibilitychange')(); }
    assert.equal(video.srcObject, null);
    assert.equal(h.stopped, 1, 'the acquired track stops before playback resolves');
    releasePlay.resolve();
    await startup;
    assert.equal(h.scannerStarts, 0);
    assert.equal(h.messages.some(m => m.event === 'video_playing' || m.event === 'scanner_ready'), false);
    assert.equal(h.messages.some(m => m.kind === 'scan'), false);
    assert.equal(video.srcObject, null);
    assert.equal(h.stopped, 1, 'late playback cannot reopen capture');
    if (action === 'background') h.bridge.stop();
  });
}
test('backgrounding releases camera and invalidates displayed recognition', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3' });
  await h.elements.find(e => e.tag === 'button').onclick();
  h.document.hidden = true; h.events.get('visibilitychange')();
  assert.ok(h.stopped >= 2); assert.equal(h.messages.at(-1).kind, 'hide');
  h.bridge.stop(); assert.equal(h.events.size, 0);
});
test('missing game pack produces retry state without a recognition result', async () => {
  const h = harness();
  await h.bridge.install({ nonce: 'n', game: 'unknown' });
  const button = h.elements.find(e => e.tag === 'button'); await button.onclick();
  assert.equal(button.disabled, false); assert.equal(button.textContent, 'Retry Scanner');
  assert.match(h.messages.at(-1).message, /No downloadable pack/);
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
});

test('camera denial is recoverable and never emits an inventory result', async () => {
  const h = harness({ denyCamera: true });
  await h.bridge.install({ nonce: 'n', game: 'tcgp:3' });
  const button = h.elements.find(e => e.tag === 'button'); await button.onclick();
  assert.equal(button.disabled, false); assert.equal(button.textContent, 'Retry Scanner');
  assert.match(h.messages.at(-1).message, /Camera permission denied/);
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.ok(h.disposed > 0);
});

test('diagnostics report startup stages, sampled timings and safe camera errors', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3' });
  await h.elements.find(e => e.tag === 'button').onclick();
  const diagnostics = () => h.messages.filter(m => m.kind === 'diagnostic');
  for (const event of ['bridge_ready', 'modules_ready', 'pack_ready', 'backend_ready', 'camera_requested', 'camera_acquired', 'video_playing', 'scanner_ready']) {
    assert.ok(diagnostics().some(m => m.event === event), event);
  }
  for (let i = 0; i < 20; i++) h.scannerOptions.onStats({ kind: 'worker', scanMs: 42, captureMs: 3, frames: 2 });
  const stats = diagnostics().filter(m => m.event === 'scan_stats');
  assert.equal(stats.length, 1); assert.equal(stats[0].scanMS, 42);
  const denied = harness({ denyCamera: true }); await denied.bridge.install({ nonce: 'n', game: 'tcgp:3' });
  await denied.elements.find(e => e.tag === 'button').onclick();
  const failure = denied.messages.find(m => m.kind === 'diagnostic' && m.event === 'startup_failed');
  assert.equal(failure.stage, 'camera'); assert.equal(failure.errorKind, 'NotAllowedError');
  assert.equal('message' in failure, false);
  settle(h, { ref: tuple(), confidence: 96, accepted: true });
  assert.ok(h.messages.some(m => m.kind === 'scan' && m.candidates[0].name === 'Sample 123'));
  assert.equal(JSON.stringify(diagnostics()).includes('Sample 123'), false);
});

test('review freezes full payload, including captured image, until explicitly released', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  assert.ok(h.scannerOptions, 'local scanner starts without a mock or website button');
  settle(h, { ref: tuple(), accepted: true, confidence: 96, thumb: 'data:image/jpeg;base64,/9j/AA==' });
  const first = h.messages.at(-1);
  assert.equal(first.capturedImageBase64, '/9j/AA==');
  const count = h.messages.length;
  settle(h, { ref: tuple(124), confidence: 99 });
  h.scannerOptions.onHide(); assert.equal(h.messages.length, count);
  h.bridge.resetRecognition();
  settle(h, { ref: tuple(124), confidence: 99 });
  assert.equal(h.messages.at(-1).candidates[0].ref, 'p:124');
});
test('recognition does not depend on the online catalog detail callback', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  assert.equal(h.scannerOptions.fetchDetails, null);
  assert.equal(h.scannerOptions.resolveCandidates, false);
});

test('saving waits for card removal instead of latching a duplicate frame', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.bridge.releaseReview();
  const count = h.messages.length;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count);
  removeObservedCard(h); assert.equal(h.messages.at(-1).kind, 'hide');
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan');
});

test('a different accepted card settles after saving without requiring an upstream hide', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  // The loop may see the replacement while native confirmation still owns A.
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 1);
  h.bridge.releaseReview();
  assert.equal(h.scannerStarts, 2, 'saving re-arms complete candidate snapshots');
  assert.equal(h.messages.filter(m => m.event === 'camera_acquired').length, 1, 'the same camera stream is retained');
  const count = h.messages.length;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count, 'repeat frames of the saved card stay blocked');
  h.scannerOptions.onShow({ ref: tuple(124), accepted: true, confidence: 96 });
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count, 'a replacement still requires the existing settling gate');
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  const deliveries = h.messages.slice(count).filter(m => m.kind === 'scan' || m.kind === 'hide');
  assert.deepEqual(deliveries.map(m => m.kind), ['hide', 'scan']);
  assert.equal(deliveries[1].candidates[0].ref, 'p:124');
  const savedCount = h.messages.length;
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, savedCount, 'the new review freezes after one delivery');
});

test('saved references, partial-only updates and weak guesses cannot release the saved-card wait', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.bridge.releaseReview();
  h.bridge.releaseReview();
  assert.equal(h.scannerStarts, 2, 'duplicate release does not reset the saved identity');
  const count = h.messages.length;
  h.scannerOptions.onHide();
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count, 'a transient hide is not proof the saved physical card was removed');
  for (let i = 0; i < 5; i++) {
    h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
    h.scannerOptions.onShow({ ref: tuple(124), accepted: false, confidence: 49 });
    h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  }
  assert.equal(h.messages.length, count);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count);
});

test('a different tentative card uses the normal slower settling gate after saving', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.bridge.releaseReview();
  const count = h.messages.length;
  h.scannerOptions.onShow({ ref: tuple(124), accepted: false, confidence: 90 });
  for (let i = 0; i < 3; i++) {
    h.advance(400); h.scannerOptions.onShow({ same: true, accepted: false, confidence: 90 });
  }
  assert.equal(h.messages.length, count, 'a tentative replacement cannot use the faster accepted gate');
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: false, confidence: 90 });
  const deliveries = h.messages.slice(count).filter(m => m.kind === 'scan' || m.kind === 'hide');
  assert.deepEqual(deliveries.map(m => m.kind), ['hide', 'scan']);
  assert.equal(deliveries[1].candidates[0].ref, 'p:124');
  assert.equal(deliveries[1].accepted, false);
  assert.equal(h.scannerStarts, 2, 'a settled different card needs no further loop reset');
  assert.equal(h.messages.filter(m => m.event === 'camera_acquired').length, 1);
});

test('actual no-solid samples re-arm an identical copy after the saved-card loop reset', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.bridge.releaseReview();
  const deliveries = () => h.messages.filter(m => m.kind === 'scan' || m.kind === 'hide');
  const count = deliveries().length;
  const starts = h.scannerStarts;
  h.scannerOptions.onStats({ diagnostics: { solid: false } });
  h.advance(200); h.scannerOptions.onStats({ diagnostics: { solid: false } });
  assert.equal(deliveries().length, count);
  h.scannerOptions.onStats(borderStats());
  h.advance(400); h.scannerOptions.onStats({ diagnostics: { solid: false } });
  h.advance(299); h.scannerOptions.onStats({ diagnostics: { solid: false } });
  assert.equal(deliveries().length, count, 'brief misses do not release a saved card');
  h.advance(1); h.scannerOptions.onStats({ diagnostics: { solid: false } });
  assert.equal(h.messages.at(-1).kind, 'hide');
  assert.equal(h.scannerStarts, starts + 1, 'verified absence clears upstream same-art state');
  h.scannerOptions.onStats({ diagnostics: { solid: false } });
  assert.equal(h.scannerStarts, starts + 1, 'one physical boundary rearms the loop only once');
  assert.equal(h.messages.filter(m => m.event === 'camera_acquired').length, 1, 'rearming retains the authorized camera');
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan');
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 2);
});

test('native frozen recognition identity survives a restarted camera before save completes', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'first', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  await h.bridge.install({ nonce: 'restarted', game: 'tcgp:3', autoStart: true });
  h.bridge.releaseReview('p:123');
  const count = h.messages.length;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.length, count, 'a saved native review cannot be presented again after restart');
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan');
  assert.equal(h.messages.at(-1).nonce, 'restarted');
  assert.equal(h.messages.at(-1).candidates[0].ref, 'p:124');
});

 test('a corrected first guess must settle before presenting candidates', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onShow({ ref: tuple(123), accepted: true, confidence: 95 });
  h.advance(400);
  h.scannerOptions.onShow({ ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 97 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 98 });
  assert.equal(h.messages.at(-1).candidates[0].ref, 'p:124');
});
test('low confidence and removed cards cannot open a stale review', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onShow({ ref: tuple(), accepted: false, confidence: 30 });
  for (let i = 0; i < 6; i++) { h.advance(400); h.scannerOptions.onShow({ same: true, accepted: false, confidence: 30 }); }
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  h.scannerOptions.onHide();
  h.advance(800); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 98 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).candidates[0].ref, 'p:124');
});
test('stable ambiguous results remain selectable after a longer settling period', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onShow({ ref: tuple(), accepted: false, confidence: 65, cands: [{ tuple: tuple(124), confidence: 60 }] });
  for (let i = 0; i < 3; i++) { h.advance(400); h.scannerOptions.onShow({ same: true, accepted: false, confidence: 65 }); }
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: false, confidence: 65 });
  assert.equal(h.messages.at(-1).accepted, false);
  assert.equal(h.messages.at(-1).candidates.length, 2);
});

function observeNearTie(h, indices, { score = 62, runnerScore = 32, distance = 7, gap = 0.65, hint, reset = false,
  frame, prepareReview, thumbnail = () => '', extra = [] } = {}) {
  const loop = h.scannerOptions;
  const [lead, runner] = indices;
  loop.onStats(borderStats());
  loop.onTentative({ confidence: score, hint, top: [{ i: lead, d: distance }, { i: runner, d: distance + gap }] }, {
    reset, reviewFrame: frame, prepareReview, makeThumb: thumbnail,
    makeView: () => ({ ref: tuple(123 + lead), confidence: score, accepted: false,
      cands: [{ tuple: tuple(123 + runner), confidence: runnerScore }, ...extra] }),
  });
}

test('a repeated solid near tie opens explicit review even when the lead keeps flipping', async t => {
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce: 'near-tie', game: 'tcgp:3', autoStart: true, priceTagCaptureEnabled: true });
  const scans = () => h.messages.filter(message => message.kind === 'scan');
  let thumbnails = 0;
  const thumbnail = () => { thumbnails++; return 'data:image/jpeg;base64,c3RpbGw='; };
  const source = { width: 1200, height: 1200 };
  const frame = { source, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 };
  observeNearTie(h, [0, 1], { reset: true, thumbnail });
  h.advance(400); observeNearTie(h, [1, 0], { thumbnail });
  h.advance(449); observeNearTie(h, [0, 1], { thumbnail });
  assert.equal(scans().length, 0);
  assert.equal(thumbnails, 0, 'no JPEG encoded while evidence is still accumulating');
  assert.equal(h.scannerOptions.shouldRetainFrame(), true);
  h.advance(1); observeNearTie(h, [1, 0], { thumbnail, frame });
  assert.equal(scans().length, 1);
  assert.equal(scans()[0].accepted, false);
  assert.deepEqual(scans()[0].candidates.map(row => row.ref), ['p:124', 'p:123']);
  assert.equal(scans()[0].capturedImageBase64, 'c3RpbGw=');
  assert.equal(scans()[0].priceTagImageBase64, '/9j/2Q==');
  assert.equal(h.photoDraws[0].args[0], source);
  assert.equal(thumbnails, 1);
  assert.equal(h.activeLoops, 0);
  assert.equal(manualSuggestions(h).length, 0);

  h.bridge.releaseReview('p:123');
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  for (const pair of [[0, 1], [1, 0], [0, 1]]) {
    h.advance(450); observeNearTie(h, pair);
  }
  assert.equal(scans().length, 1, 'either lead remains suppressed for the held physical card');
  removeObservedCard(h);
  for (const pair of [[1, 0], [0, 1], [1, 0]]) {
    h.advance(450); observeNearTie(h, pair);
  }
  assert.equal(scans().length, 2, 'confirmed absence permits a fresh physical copy of the same card');
  assert.equal(h.cameraRequests, 1);
});

test('weak, wide and changing Live candidates still use manual search', async t => {
  for (const kind of ['weak', 'wide', 'poor distance', 'changing']) {
    await t.test(kind, async t => {
      const h = harness(); t.after(() => h.bridge.stop());
      await h.bridge.install({ nonce: kind, game: 'tcgp:3', autoStart: true });
      for (let i = 0; i <= 8; i++) {
        observeNearTie(h, kind === 'changing' ? [0, 1 + i % 2] : [0, 1], {
          score: kind === 'weak' ? 49 : 62,
          gap: kind === 'wide' ? 2 : 0.65,
          distance: kind === 'poor distance' ? 14 : 7,
          thumbnail() { assert.fail('an unsettled attempt must never crop a thumbnail'); },
        });
        await Promise.resolve();
        h.advance(500);
      }
      assert.equal(h.messages.filter(message => message.kind === 'scan').length, 0);
      assert.equal(manualSuggestions(h).length, 1);
    });
  }
});

test('a Live motion reset, missing frame or retired loop clears prior near-tie evidence', async t => {
  for (const action of ['motion', 'missing', 'restart']) {
    await t.test(action, async t => {
      const h = harness(); t.after(() => h.bridge.stop());
      await h.bridge.install({ nonce: action, game: 'tcgp:3', autoStart: true });
      const loop = h.scannerOptions;
      const scans = () => h.messages.filter(message => message.kind === 'scan');
      observeNearTie(h, [0, 1]);
      h.advance(450); observeNearTie(h, [1, 0]);
      if (action === 'missing') loop.onTentative(null);
      if (action === 'restart') h.bridge.resetRecognition();
      h.advance(450); observeNearTie(h, [0, 1], { reset: action === 'motion' });
      assert.equal(scans().length, 0);
      h.advance(450); observeNearTie(h, [1, 0]);
      assert.equal(scans().length, 0);
      h.advance(450); observeNearTie(h, [0, 1]);
      assert.equal(scans().length, 1);
    });
  }
});

const weakMatch = { score: 23, runnerScore: 19, distance: 14.85, gap: 0.12 };
function repeatWeakPair(h, options = {}) {
  for (let i = 0; i < 5; i++) {
    if (i) h.advance(500);
    observeNearTie(h, i % 2 ? [1, 0] : [0, 1], { ...weakMatch, ...options });
  }
  return manualSuggestions(h).at(-1)?.comparisonID;
}

test('weak Live comparison is opt-in, frame-bound, and returns exactly two uninflated choices once', async t => {
  let pluginCalls = 0;
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==', recommend: () => { pluginCalls++; } });
  t.after(() => h.bridge.stop());
  const nonce = 'weak-live-compare';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, compareWeakMatches: true, priceTagCaptureEnabled: true });
  const loop = h.scannerOptions;
  const source = { width: 1200, height: 1200 };
  const frame = { source, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 };
  let thumbnails = 0;
  for (let i = 0; i < 5; i++) {
    if (i) h.advance(i === 4 ? 499 : 500);
    observeNearTie(h, i % 2 ? [1, 0] : [0, 1], { ...weakMatch, thumbnail: () => { thumbnails++; return ''; } });
  }
  assert.equal(manualSuggestions(h).length, 0, 'both the sample count and the elapsed time must pass');
  assert.equal(loop.shouldRetainFrame(), true);
  assert.equal(thumbnails, 0);
  h.advance(1);
  observeNearTie(h, [1, 0], { ...weakMatch, frame, extra: [{ tuple: tuple(125), confidence: 14 }],
    thumbnail: () => { thumbnails++; return 'data:image/jpeg;base64,c3RpbGw='; } });
  const [prompt] = manualSuggestions(h);
  assert.ok(Number.isSafeInteger(prompt.comparisonID) && prompt.comparisonID > 0);
  assert.deepEqual(prompt, { kind: 'manualSearchSuggested', comparisonID: prompt.comparisonID, nonce });
  assert.equal(h.activeLoops, 0);
  assert.equal(h.bridge.comparePossibleMatches('old-page', prompt.comparisonID), false);
  assert.equal(h.bridge.comparePossibleMatches(nonce, String(prompt.comparisonID)), false);
  assert.equal(h.bridge.comparePossibleMatches(nonce, prompt.comparisonID + 1), false);
  const reply = h.bridge.comparePossibleMatches(nonce, prompt.comparisonID);
  assert.equal(reply.kind, 'scan');
  assert.equal(reply.nonce, nonce);
  assert.equal(reply.comparisonID, prompt.comparisonID);
  assert.equal(reply.accepted, false);
  assert.equal(reply.same, false);
  assert.equal(reply.confidence, 23);
  assert.deepEqual(clean(reply.candidates.map(row => [row.ref, row.confidence])), [['p:124', 23], ['p:123', 19]]);
  assert.equal(reply.capturedImageBase64, 'c3RpbGw=');
  assert.equal(reply.priceTagImageBase64, '/9j/2Q==');
  assert.equal(h.photoDraws[0].args[0], source);
  assert.equal(thumbnails, 1);
  assert.equal(h.bridge.comparePossibleMatches(nonce, prompt.comparisonID), false);
  await Promise.resolve();
  assert.equal(pluginCalls, 0);
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 0, 'only the explicit RPC returns the choices');

  h.bridge.releaseReview('p:123');
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  repeatWeakPair(h);
  assert.equal(manualSuggestions(h).length, 1, 'comparison cannot reopen while waiting for physical removal');
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 0);
  removeObservedCard(h);
  assert.ok(repeatWeakPair(h) > prompt.comparisonID, 'confirmed absence permits a fresh weak comparison');
});

test('disabling price-tag capture drops a frozen weak comparison tag for the current prompt', async t => {
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
  t.after(() => h.bridge.stop());
  const nonce = 'weak-price-tag-opt-out';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, compareWeakMatches: true, priceTagCaptureEnabled: true });
  const source = { width: 1200, height: 1200 };
  const frame = { source, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 };
  const id = repeatWeakPair(h, { frame });
  assert.ok(id > 0);
  assert.equal(h.photoDraws.length, 1);
  assert.equal(h.bridge.setPriceTagCapture(false, nonce), true);
  assert.equal(h.bridge.setPriceTagCapture(true, nonce), true);
  assert.equal(h.bridge.comparePossibleMatches(nonce, id).priceTagImageBase64, undefined);
});

test('weak comparison rejects poor or unstable evidence and keeps the four-second manual fallback', async t => {
  const cases = {
    'disabled': {}, 'far match': { distance: 15.01 }, 'zero confidence': { score: 0 },
    'wide pair': { gap: 0.51 }, 'glare': { hint: 'tilt' }, 'changes': {}, 'motion': {},
  };
  for (const [name, options] of Object.entries(cases)) {
    await t.test(name, async t => {
      const h = harness(); t.after(() => h.bridge.stop());
      await h.bridge.install({ nonce: name, game: 'tcgp:3', autoStart: true, compareWeakMatches: name !== 'disabled' });
      for (let i = 0; i <= 8; i++) {
        if (i) h.advance(500);
        observeNearTie(h, [0, name === 'changes' ? 1 + i % 2 : 1], { ...weakMatch, ...options,
          reset: name === 'motion' && i % 3 === 0,
          thumbnail() { assert.fail('manual fallback does not save a tentative JPEG'); } });
        await Promise.resolve();
        if (i < 8) assert.equal(manualSuggestions(h).length, 0);
      }
      assert.deepEqual(manualSuggestions(h), [{ kind: 'manualSearchSuggested', nonce: name }]);
      assert.ok(!h.messages.some(message => message.kind === 'scan'));
    });
  }
});

test('weak comparison cannot outlive the prompt, scanner session or expiry', async t => {
  for (const action of ['decline', 'manual', 'reset', 'new page', 'cooling', 'background', 'photo', 'stop', 'expire']) {
    await t.test(action, async t => {
      const h = harness(); t.after(() => h.bridge.stop());
      const config = { nonce: 'comparison-lifecycle', game: 'tcgp:3', autoStart: true, compareWeakMatches: true };
      await h.bridge.install(config);
      const id = repeatWeakPair(h);
      assert.ok(id > 0);
      switch (action) {
        case 'decline': h.bridge.resumeAfterManualSearchPrompt(); break;
        case 'manual': h.bridge.suspendForManualSearch(config.nonce); break;
        case 'reset': h.bridge.resetRecognition(); break;
        case 'new page': {
          await h.bridge.install(config);
          const replacement = repeatWeakPair(h);
          assert.ok(replacement > id, 'a prior ID cannot address a newly installed prompt even with the same nonce');
          break;
        }
        case 'cooling': h.bridge.setResourceMode('cooling', config.nonce); break;
        case 'background': h.document.hidden = true; h.events.get('visibilitychange')(); break;
        case 'photo': h.bridge.setCaptureMode('photo', config.nonce); break;
        case 'stop': h.bridge.stop(); break;
        case 'expire':
          h.advance(15000);
          h.flushTimers();
          assert.deepEqual(h.messages.filter(m => m.kind === 'comparisonExpired').map(m => m.comparisonID), [id]);
          break;
      }
      assert.equal(h.bridge.comparePossibleMatches(config.nonce, id), false);
      assert.ok(!h.messages.some(message => message.kind === 'scan'));
      if (action === 'decline') {
        repeatWeakPair(h);
        assert.equal(manualSuggestions(h).length, 1, 'Keep Scanning still honors the existing attempt cooldown');
        assert.equal(h.activeLoops, 1);
      }
      if (action === 'expire') {
        h.bridge.resumeAfterManualSearchPrompt();
        assert.equal(h.activeLoops, 1, 'a stale comparison can fall back to Keep Scanning');
      }
    });
  }
});

test('tentative card names and prices never flash over the live camera', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.overlay.draw({ state: 'matched', quad: [1, 2], label: { name: 'Wrong guess', price: 100 } });
  assert.equal(h.draws.at(-1).label, null);
  assert.equal(h.draws.at(-1).state, 'matched');
  h.bridge.stop(); assert.equal(h.overlayDestroyed, 1);
  assert.equal(h.windowEvents.size, 0);
});
test('a camera interruption offers retry and releases its resources', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.trackEvents.get('ended')();
  const button = h.elements.find(e => e.tag === 'button');
  assert.equal(button.textContent, 'Retry Scanner'); assert.equal(button.hidden, false);
  assert.equal(h.overlayDestroyed, 1); assert.ok(h.stopped >= 2);
  await button.onclick(); assert.equal(button.hidden, true);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan');
});
test('a rejected scanner operation stops the loop and offers explicit retry', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.windowEvents.get('unhandledrejection')({ reason: new TypeError('private details') });
  assert.equal(h.elements.find(e => e.tag === 'button').textContent, 'Retry Scanner');
  assert.equal(h.messages.some(m => JSON.stringify(m).includes('private details')), false);
  assert.equal(h.overlayDestroyed, 1);
});

test('a slow frame restarts settling without losing the candidate payload', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onShow({ ref: tuple(), accepted: true, confidence: 96 });
  h.advance(2000); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
  for (let i = 0; i < 2; i++) { h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 }); }
  assert.equal(h.messages.at(-1).candidates[0].ref, 'p:123');
});

test('camera startup prefers a saved database and reports actual cache use', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  assert.equal(h.packOptions[0].cacheFirst, true);
  const ready = h.messages.find(m => m.event === 'pack_ready');
  assert.equal(ready.downloadedBytes, 0); assert.equal(ready.cachedShards, 2);
  assert.equal(ready.cacheSource, 'cache'); assert.equal(ready.cacheState, 'ok');
  assert.ok(h.messages.some(m => m.kind === 'status' && m.message === 'Using saved game database'));
  assert.equal(h.messages.some(m => m.kind === 'status' && m.message.startsWith('Downloading database')), false);
  await h.bridge.refreshDatabase();
  assert.equal(h.packOptions[1].cacheFirst, false, 'only explicit updates check remote versions');
});
test('cache failures are visible and explicit updates cannot discard a held review', async () => {
  const h = harness({ cacheState: 'failed' });
  await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  assert.ok(h.messages.some(m => m.event === 'pack_cache_warning' && m.cacheState === 'failed'));
  assert.ok(h.messages.some(m => m.kind === 'status' && m.message.includes('could not be saved')));
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  await h.bridge.refreshDatabase();
  assert.equal(h.packOptions.length, 1);
});

const borderStats = (overrides = {}) => ({
  kind: 'worker', scanMs: 42, captureMs: 1, frames: 1, stage: 'one', tracked: false,
  diagnostics: { solid: true, tracked: false, scanStage: 'one', rawQuads: 7, rejectedQuads: 2,
    candidateQuads: 3, selectedBase: 1, quadSource: 'selected', quadAspect: 0.716,
    quadArea: 0.4, quadSupport: 0.97, matchDistance: 4.125, matchGap: 3.25 },
  ...overrides
});
test('border diagnostics forward only bounded scalars and sample frame quality every five seconds', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  let qualityReads = 0;
  const stats = borderStats({ frameQuality() { qualityReads++; return { meanLuma: 31.12345, lumaStd: 12.5, solid: false, image: 'private-image' }; } });
  for (let i = 0; i < 10; i++) h.scannerOptions.onStats(stats);
  assert.equal(qualityReads, 1);
  const first = h.messages.filter(m => m.event === 'scan_stats');
  assert.equal(first.length, 1);
  assert.equal(first[0].solid, true, 'quality sampling cannot replace detection metadata');
  assert.equal(first[0].quadSource, 'selected'); assert.equal(first[0].quadAspect, 0.716);
  assert.equal(first[0].candidateQuads, 3); assert.equal(first[0].selectedBase, 1);
  assert.equal(first[0].meanLuma, 31.123); assert.equal(first[0].lumaStd, 12.5);
  assert.equal(JSON.stringify(first).includes('private-image'), false);
  h.advance(5000); h.scannerOptions.onStats(stats);
  assert.equal(qualityReads, 2);
  assert.equal(h.messages.filter(m => m.event === 'scan_stats').length, 2);
});
test('malformed oversized and nonfinite diagnostic values never cross the bridge', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onStats({ kind: 'private-kind', scanMs: Infinity, captureMs: -1, frames: 1.5, stage: 'private-stage', tracked: 'true', diagnostics: {
    solid: 'true', tracked: 1, scanStage: 'private-stage', quadSource: 'private-source',
    rawQuads: 1000001, rejectedQuads: -1, candidateQuads: 1.5, selectedBase: '1',
    quadAspect: 1.01, quadArea: -0.1, quadSupport: Infinity, meanLuma: 256, lumaStd: 129,
    matchDistance: NaN, matchGap: 101, ref: 'p:123', image: 'private-image', token: 'private-token'
  } });
  assert.equal(h.messages.filter(m => m.event === 'scan_stats').length, 0);
  h.scannerOptions.onStats(null); h.scannerOptions.onStats([]);
  h.scannerOptions.onStats(borderStats({ frameQuality() { throw new Error('private failure'); } }));
  assert.equal(h.messages.filter(m => m.event === 'scan_stats').length, 1);
  assert.equal(JSON.stringify(h.messages.filter(m => m.kind === 'diagnostic')).includes('private'), false);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan', 'diagnostic failures cannot interrupt recognition');
});
test('issue marker uses the newest stats even when their sampled log was suppressed', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onStats(borderStats());
  h.advance(1000);
  h.scannerOptions.onStats(borderStats({ diagnostics: { solid: false, scanStage: 'none', rawQuads: 0, rejectedQuads: 0, candidateQuads: 0, quadSource: 'none' }, stage: '', frames: 0 }));
  h.advance(25);
  const stopped = h.stopped, disposed = h.disposed;
  assert.equal(h.bridge.markScanIssue('top_loader'), true);
  const marker = h.messages.at(-1);
  assert.equal(marker.event, 'scan_issue'); assert.equal(marker.issueReason, 'top_loader');
  assert.equal(marker.sampleAgeMS, 25); assert.equal(marker.solid, false);
  assert.equal(marker.quadSource, 'none'); assert.equal(marker.candidateQuads, 0);
  assert.equal(h.messages.filter(m => m.event === 'scan_stats').length, 1);
  assert.equal(h.stopped, stopped); assert.equal(h.disposed, disposed);
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 0);
});
test('recognition snapshot and issue markers retain frozen review geometry', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onStats(borderStats());
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  const frozen = h.messages.at(-1);
  const snapshot = h.messages.find(m => m.event === 'recognition_snapshot');
  assert.equal(snapshot.quadArea, 0.4); assert.equal(snapshot.selectedBase, 1); assert.equal(snapshot.sampleAgeMS, 800);
  h.advance(1000);
  h.scannerOptions.onStats(borderStats({ diagnostics: { solid: true, quadSource: 'selected', quadArea: 0.8, selectedBase: 0 }, stage: 'full' }));
  assert.equal(h.bridge.markScanIssue('wrong_border'), true);
  const marker = h.messages.at(-1);
  assert.equal(marker.quadArea, 0.4); assert.equal(marker.selectedBase, 1); assert.equal(marker.sampleAgeMS, 1800);
  assert.equal(marker.scanStage, 'one');
  settle(h, { ref: tuple(124), accepted: true, confidence: 99 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 1);
  assert.deepEqual(h.messages.find(m => m.kind === 'scan'), frozen, 'marking an issue neither changes nor releases a held review');
});
test('issue marker reports missing or stale metadata without inventing current geometry', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  assert.equal(h.bridge.markScanIssue('dark_card'), true);
  assert.deepEqual(h.messages.at(-1), { kind: 'diagnostic', event: 'scan_issue', issueReason: 'dark_card', nonce: 'n' });
  h.scannerOptions.onStats(borderStats()); h.advance(15001);
  assert.equal(h.bridge.markScanIssue('top_loader'), true);
  assert.deepEqual(h.messages.at(-1), { kind: 'diagnostic', event: 'scan_issue', issueReason: 'top_loader', sampleAgeMS: 15001, nonce: 'n' });
  h.advance(900000); assert.equal(h.bridge.markScanIssue('wrong_border'), true);
  assert.equal(h.messages.at(-1).sampleAgeMS, 600000);
  assert.equal('quadArea' in h.messages.at(-1), false);
});
test('issue markers reject unknown reasons and cannot start an absent or stopped camera', async () => {
  const h = harness();
  assert.equal(h.bridge.markScanIssue('top_loader'), false);
  await h.bridge.install({ nonce: 'n', game: 'tcgp:3' });
  assert.equal(h.bridge.markScanIssue('top_loader'), false);
  await h.elements.find(e => e.tag === 'button').onclick();
  let count = h.messages.length;
  for (const reason of ['private-reason', 'top_loader\nprivate', '', null, 1, {}, ['top_loader']]) assert.equal(h.bridge.markScanIssue(reason), false);
  assert.equal(h.messages.length, count);
  assert.equal(h.bridge.markScanIssue('top_loader'), true);
  h.bridge.stop(); count = h.messages.length;
  assert.equal(h.bridge.markScanIssue('top_loader'), false); assert.equal(h.messages.length, count);
});

const manualSuggestions = h => h.messages.filter(m => m.kind === 'manualSearchSuggested');
async function observeSolidCard(h, milliseconds = 500) {
  h.advance(milliseconds); h.scannerOptions.onStats(borderStats()); await Promise.resolve();
}
async function waitOnCard(h) {
  h.scannerOptions.onStats(borderStats());
  for (let i = 0; i < 8; i++) await observeSolidCard(h);
}
test('manual search is offered after four seconds of observed card presence, never empty camera time', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.advance(20000);
  h.scannerOptions.onStats({ diagnostics: { solid: false } }); await Promise.resolve();
  assert.equal(manualSuggestions(h).length, 0);
  h.scannerOptions.onStats(borderStats());
  for (let i = 0; i < 7; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 0);
  await observeSolidCard(h, 499); assert.equal(manualSuggestions(h).length, 0);
  await observeSolidCard(h, 1);
  assert.deepEqual(manualSuggestions(h), [{ kind: 'manualSearchSuggested', nonce: 'n' }]);
  for (let i = 0; i < 10; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 1, 'one offer for the same unresolved card');
});
test('brief movement retains the four-second attempt but sustained absence starts another', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  const outline = { quad: [[0, 0], [70, 0], [70, 100], [0, 100]], state: 'searching' };
  h.scannerOptions.overlay.draw(outline);
  for (let i = 0; i < 4; i++) await observeSolidCard(h);
  h.scannerOptions.onHide(); h.advance(800); h.scannerOptions.overlay.draw(outline);
  await observeSolidCard(h, 700); await observeSolidCard(h, 500);
  assert.equal(manualSuggestions(h).length, 1, 'short tracking loss does not restart the clock');
  h.bridge.resumeAfterManualSearchPrompt();
  h.scannerOptions.onHide(); h.advance(1200);
  h.scannerOptions.overlay.draw(outline);
  for (let i = 0; i < 7; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 1);
  await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 2, 'a later physical attempt can offer search');
});
test('a pending manual prompt blocks scan/hide delivery and Keep Scanning does not nag for the same attempt', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  await waitOnCard(h);
  const count = h.messages.length;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.scannerOptions.onHide();
  assert.equal(h.messages.length, count, 'the popup cannot race a new confirmation sheet');
  h.bridge.resumeAfterManualSearchPrompt();
  assert.equal(h.scannerStarts, 2, 'Keep Scanning rearms full candidate payloads after suppressed same:true results');
  assert.equal(h.messages.filter(m => m.event === 'camera_acquired').length, 1, 'resuming uses the existing camera stream');
  for (let i = 0; i < 8; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 1);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.at(-1).kind, 'scan', 'recognition resumes after the explicit choice');
});
test('a settled recognition wins over a timeout queued by the same scan callback', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onStats(borderStats());
  for (let i = 0; i < 6; i++) await observeSolidCard(h);
  h.advance(200); h.scannerOptions.onShow({ ref: tuple(), accepted: true, confidence: 96 });
  h.advance(400); h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  h.advance(400); h.scannerOptions.onStats(borderStats());
  h.scannerOptions.onShow({ same: true, accepted: true, confidence: 96 });
  await Promise.resolve();
  assert.equal(manualSuggestions(h).length, 0);
  assert.equal(h.messages.at(-1).kind, 'scan');
});
test('held confirmation and saved-card removal wait never trigger manual search', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onStats(borderStats());
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  for (let i = 0; i < 12; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 0);
  h.bridge.releaseReview();
  for (let i = 0; i < 12; i++) await observeSolidCard(h);
  assert.equal(manualSuggestions(h).length, 0);
  removeObservedCard(h); await waitOnCard(h);
  assert.equal(manualSuggestions(h).length, 1);
});
test('reset, background and stop cancel queued timeout work and clear prior prompt state', async () => {
  for (const action of ['reset', 'background', 'stop']) {
    const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true });
    h.scannerOptions.onStats(borderStats());
    for (let i = 0; i < 7; i++) await observeSolidCard(h);
    h.advance(500); h.scannerOptions.onStats(borderStats());
    if (action === 'reset') h.bridge.resetRecognition();
    else if (action === 'background') { h.document.hidden = true; h.events.get('visibilitychange')(); }
    else h.bridge.stop();
    await Promise.resolve();
    assert.equal(manualSuggestions(h).length, 0, action);
    if (action === 'reset') {
      await waitOnCard(h); assert.equal(manualSuggestions(h).length, 1, 'explicit Scan Next starts a fresh attempt');
    }
  }
});

test('steady border preference reaches scanning and can change without reopening the camera', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true, steadyCardBorder: true });
  assert.equal(h.scannerOptions.retainAcceptedBorder, true);
  h.bridge.setSteadyCardBorder(false);
  assert.equal(h.scannerOptions.retainAcceptedBorder, false);
  assert.equal(h.messages.filter(m => m.event === 'camera_acquired').length, 1);
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  h.bridge.setSteadyCardBorder(true);
  assert.equal(h.scannerOptions.retainAcceptedBorder, false, 'changing a preference cannot interrupt a frozen review');
  h.bridge.releaseReview();
  h.bridge.setSteadyCardBorder(true);
  assert.equal(h.scannerOptions.retainAcceptedBorder, true);
  const count = h.messages.filter(m => m.kind === 'scan').length;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, count, 'changing the preference does not re-add the saved card');
  h.bridge.stop();
});

test('border retry diagnostics retain booleans without copying candidate or image data', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true, steadyCardBorder: true });
  h.scannerOptions.onStats({ diagnostics: { borderRetry: true, borderRetained: false, image: 'PRIVATE_IMAGE', ref: 'PRIVATE_CARD' } });
  const event = h.messages.find(m => m.event === 'border_retry');
  assert.equal(event.borderRetry, true); assert.equal(event.borderRetained, false);
  assert.equal(JSON.stringify(event).includes('PRIVATE_'), false);
  const count = h.messages.filter(m => m.event === 'border_retry').length;
  h.scannerOptions.onStats({ diagnostics: { borderRetry: 'true', borderRetained: 'PRIVATE_BOOL' } });
  assert.equal(h.messages.filter(m => m.event === 'border_retry').length, count);
  h.bridge.stop();
});

test('manual entry keeps the camera, document, pack and backend warm and retires old worker callbacks', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'warm', game: 'tcgp:3', autoStart: true });
  const oldLoop = h.scannerOptions, root = h.elements.find(e => e.tag === 'section');
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  const scans = () => h.messages.filter(m => m.kind === 'scan').length;
  const before = scans(), disposed = h.disposed, cameras = h.cameraRequests;
  assert.equal(h.bridge.suspendForManualSearch('warm'), true);
  oldLoop.onShow({ ref: tuple(999), accepted: true, confidence: 96 });
  oldLoop.onHide();
  assert.equal(scans(), before);
  await h.bridge.resumeAfterManualSearch('warm');
  assert.equal(h.packOptions.length, 1); assert.equal(h.cameraRequests, cameras);
  assert.equal(h.disposed, disposed); assert.equal(root.removed, undefined);
  // A result already in flight from the retired loop cannot contaminate the
  // fresh settling window, even once the manual screen has been dismissed.
  oldLoop.onShow({ ref: tuple(999), accepted: true, confidence: 96 });
  const messageCount = h.messages.length;
  oldLoop.onHide(); oldLoop.onHint('Retired worker hint'); oldLoop.overlay.draw({ quad: [[0, 0]] });
  assert.equal(h.messages.length, messageCount);
  assert.equal(scans(), before);
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(scans(), before + 1); assert.equal(h.messages.at(-1).candidates[0].ref, 'p:124');
  h.bridge.stop();
});

test('opening manual entry during pack startup defers camera and resumes without loading the pack twice', async () => {
  const pack = deferred(), entered = deferred();
  const h = harness({ beforePackReady: () => { entered.resolve(); return pack.promise; } });
  const startup = h.bridge.install({ nonce: 'early', game: 'tcgp:3', autoStart: true });
  await entered.promise;
  h.bridge.suspendForManualSearch('early'); pack.resolve(); await startup;
  assert.equal(h.cameraRequests, 0); assert.equal(h.scannerStarts, 0);
  await h.bridge.resumeAfterManualSearch('early');
  assert.equal(h.packOptions.length, 1); assert.equal(h.cameraRequests, 1); assert.equal(h.scannerStarts, 1);
  h.bridge.stop();
});

test('a pause carried into installation prevents initial camera startup until manual dismissal', async () => {
  const h = harness();
  await h.bridge.install({ nonce: 'initial', game: 'tcgp:3', autoStart: true, manualSearchSuspended: true });
  assert.equal(h.cameraRequests, 0); assert.equal(h.packOptions.length, 1);
  await h.bridge.resumeAfterManualSearch('initial');
  assert.equal(h.packOptions.length, 1); assert.equal(h.scannerStarts, 1);
  h.bridge.stop();
});

test('a rapid manual open and dismissal while playback is pending retires the old capture then resumes once', async () => {
  for (const abort of [false, true]) {
    const video = deferred(), entered = deferred(); let plays = 0;
    const h = harness({ playVideo: () => { if (++plays === 1) { entered.resolve(); return video.promise; } } });
    const startup = h.bridge.install({ nonce: 'playback', game: 'tcgp:3', autoStart: true });
    await entered.promise;
    h.bridge.suspendForManualSearch('playback');
    await h.bridge.resumeAfterManualSearch('playback');
    if (abort) video.reject(Object.assign(new Error('Retired playback'), { name: 'AbortError' }));
    else video.resolve();
    await startup;
    assert.equal(h.packOptions.length, 1); assert.equal(h.cameraRequests, 2); assert.equal(h.scannerStarts, 1);
    h.bridge.stop();
  }
});

test('background and terminal stop while manual entry is open cannot warm-resume capture', async () => {
  for (const action of ['background', 'stop']) {
    const h = harness(); await h.bridge.install({ nonce: 'retired', game: 'tcgp:3', autoStart: true });
    h.bridge.suspendForManualSearch('retired');
    if (action === 'background') { h.document.hidden = true; h.events.get('visibilitychange')(); }
    else h.bridge.stop();
    const starts = h.scannerStarts, cameras = h.cameraRequests;
    assert.equal(await h.bridge.resumeAfterManualSearch('retired'), action === 'background');
    assert.equal(h.scannerStarts, starts); assert.equal(h.cameraRequests, cameras);
    if (action === 'background') h.bridge.stop();
  }
});

test('manual dismissal while WebKit is still hidden defers one warm resume until visibility returns', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'visible', game: 'tcgp:3', autoStart: true });
  h.bridge.suspendForManualSearch('visible');
  h.document.hidden = true; h.events.get('visibilitychange')();
  assert.equal(await h.bridge.resumeAfterManualSearch('visible'), true);
  assert.equal(h.cameraRequests, 1);
  h.document.hidden = false; h.events.get('visibilitychange')();
  // Startup uses asynchronous module interfaces, so observe its ready event.
  for (let i = 0; i < 100 && h.scannerStarts < 2; i++) await new Promise(resolve => setImmediate(resolve));
  assert.equal(h.packOptions.length, 1); assert.equal(h.cameraRequests, 2); assert.equal(h.scannerStarts, 2);
  h.events.get('visibilitychange')(); assert.equal(h.scannerStarts, 2);
  h.bridge.suspendForManualSearch('visible'); h.document.hidden = true; h.events.get('visibilitychange')();
  await h.bridge.resumeAfterManualSearch('visible');
  const visible = h.events.get('visibilitychange'); h.bridge.stop(); h.document.hidden = false; visible();
  assert.equal(h.cameraRequests, 2); assert.equal(h.scannerStarts, 2, 'A terminal stop cancels deferred visibility resume');
});

test('old document transitions and failed startup cannot silently restart a replacement or failed camera', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'new', game: 'tcgp:3', autoStart: true });
  const starts = h.scannerStarts;
  assert.equal(h.bridge.suspendForManualSearch('old'), false);
  assert.equal(await h.bridge.resumeAfterManualSearch('old'), false);
  assert.equal(h.scannerStarts, starts); h.bridge.stop();
  const failed = harness({ denyCamera: true });
  await failed.bridge.install({ nonce: 'failed', game: 'tcgp:3', autoStart: true });
  failed.bridge.suspendForManualSearch('failed');
  assert.equal(await failed.bridge.resumeAfterManualSearch('failed'), false);
  assert.equal(failed.cameraRequests, 1);
  assert.equal(failed.elements.find(e => e.tag === 'button').textContent, 'Retry Scanner');
  failed.bridge.stop();
});

async function waitForScannerStarts(h, count) {
  for (let i = 0; i < 100 && h.scannerStarts < count; i++) await new Promise(resolve => setImmediate(resolve));
  assert.equal(h.scannerStarts, count);
}

async function waitForCameraReady(h, count) {
  for (let i = 0; i < 100 && h.messages.filter(message => message.event === 'scanner_ready').length < count; i++) await new Promise(resolve => setImmediate(resolve));
  assert.equal(h.messages.filter(message => message.event === 'scanner_ready').length, count);
}

test('normal resource mode preserves the default scheduler; reduced mode bounds all frame work with cancellation', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'resources', game: 'tcgp:3', autoStart: true });
  assert.equal(Object.hasOwn(h.scannerOptions, 'frame'), false);
  assert.equal(h.bridge.setResourceMode('reduced', 'resources'), true);
  assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1);
  const schedule = h.scannerOptions.frame; let ticks = 0;
  const cancel = schedule({}, () => ticks++);
  assert.deepEqual([...h.timers.values()].filter(timer => timer.delay !== 5000).map(timer => timer.delay), [200]);
  assert.equal(ticks, 0); h.flushTimers(); assert.equal(ticks, 0);
  h.flushFrames(); assert.equal(ticks, 1); cancel();
  const cancelBeforeTimer = schedule({}, () => ticks++); cancelBeforeTimer(); h.flushTimers(); h.flushFrames();
  const cancelBeforeFrame = schedule({}, () => ticks++); h.flushTimers(); cancelBeforeFrame(); h.flushFrames();
  assert.equal(ticks, 1);
  h.bridge.setResourceMode('normal', 'resources');
  assert.equal(Object.hasOwn(h.scannerOptions, 'frame'), false);
  assert.equal(h.cameraRequests, 1); h.bridge.stop();
});

test('initial cooling defers database/backend/camera startup and only foreground cooling recovery can start it', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'initial-heat', game: 'tcgp:3', autoStart: true, resourceMode: 'cooling' });
  assert.equal(h.cameraRequests, 0); assert.equal(h.packOptions.length, 0); assert.equal(h.scannerStarts, 0);
  assert.match(h.messages.at(-1).message, /Cooling down/);
  h.bridge.setResourceMode('normal', 'initial-heat', false);
  assert.equal(h.cameraRequests, 0); assert.equal(h.packOptions.length, 0);
  h.bridge.setResourceMode('normal', 'initial-heat', true);
  await waitForScannerStarts(h, 1);
  assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1); h.bridge.stop();
});

test('cooling releases capture but retains the frozen review and saved-card identity across warm recovery', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'held-heat', game: 'tcgp:3', autoStart: true });
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  const scans = () => h.messages.filter(message => message.kind === 'scan').length;
  const oldLoop = h.scannerOptions, stopped = h.stopped;
  h.bridge.setResourceMode('cooling', 'held-heat');
  assert.ok(h.stopped > stopped); assert.equal(h.disposed, 0); assert.equal(scans(), 1);
  oldLoop.onShow({ ref: tuple(124), accepted: true, confidence: 96 }); oldLoop.onHide();
  assert.equal(scans(), 1);
  h.bridge.setResourceMode('reduced', 'held-heat'); await waitForCameraReady(h, 2);
  assert.equal(h.scannerStarts, 1, 'Cooling recovery cannot restart recognition under a frozen review');
  assert.equal(h.activeLoops, 0);
  assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0);
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(scans(), 1, 'A frozen review still owns recognition after cooling');
  h.bridge.releaseReview();
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(scans(), 2, 'Saving releases the original held identity, allowing a different physical card');
  h.bridge.stop();
});

test('late camera acquisition while cooling stops its tracks before playback without discarding the loaded database', async () => {
  for (const rejected of [false, true]) {
    const camera = deferred(), entered = deferred(); let requests = 0;
    const h = harness({ acquireCamera: () => { if (++requests === 1) { entered.resolve(); return camera.promise; } } });
    const startup = h.bridge.install({ nonce: 'acquiring-heat', game: 'tcgp:3', autoStart: true });
    await entered.promise; h.bridge.setResourceMode('cooling', 'acquiring-heat');
    if (rejected) camera.reject(Object.assign(new Error('Native permission deferred by cooling'), { name: 'NotAllowedError' }));
    else camera.resolve();
    await startup;
    assert.equal(h.stopped, rejected ? 0 : 1); assert.equal(h.scannerStarts, 0); assert.equal(h.disposed, 0);
    assert.equal(h.messages.filter(message => message.event === 'startup_failed').length, 0);
    h.bridge.setResourceMode('normal', 'acquiring-heat'); await waitForScannerStarts(h, 1);
    assert.equal(h.packOptions.length, 1); assert.equal(h.cameraRequests, 2); h.bridge.stop();
  }
});

test('cooling during pending playback treats its known AbortError as a pause and resumes once', async () => {
  const playback = deferred(), entered = deferred(); let plays = 0;
  const h = harness({ playVideo: () => { if (++plays === 1) { entered.resolve(); return playback.promise; } } });
  const startup = h.bridge.install({ nonce: 'playing-heat', game: 'tcgp:3', autoStart: true });
  await entered.promise; h.bridge.setResourceMode('cooling', 'playing-heat');
  playback.reject(Object.assign(new Error('Retired thermal playback'), { name: 'AbortError' })); await startup;
  assert.equal(h.disposed, 0); assert.equal(h.scannerStarts, 0);
  assert.equal(h.messages.filter(message => message.event === 'startup_failed').length, 0);
  h.bridge.setResourceMode('normal', 'playing-heat'); await waitForScannerStarts(h, 1);
  assert.equal(h.packOptions.length, 1); h.bridge.stop();
});

test('manual, reset, refresh, visibility and terminal stop cannot bypass cooling or explicit suspension', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'intent-heat', game: 'tcgp:3', autoStart: true });
  h.bridge.suspendForManualSearch('intent-heat'); h.bridge.setResourceMode('cooling', 'intent-heat');
  h.bridge.resetRecognition(); h.bridge.refreshDatabase(); h.bridge.setSteadyCardBorder(true);
  h.bridge.resumeAfterManualSearchPrompt();
  assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1);
  h.bridge.setResourceMode('normal', 'intent-heat'); assert.equal(h.scannerStarts, 1);
  await h.bridge.resumeAfterManualSearch('intent-heat'); await waitForScannerStarts(h, 2);
  h.bridge.setResourceMode('cooling', 'intent-heat');
  await h.bridge.resumeAfterManualSearch('intent-heat'); assert.equal(h.cameraRequests, 2);
  h.document.hidden = true; h.events.get('visibilitychange')();
  h.bridge.setResourceMode('normal', 'intent-heat'); assert.equal(h.cameraRequests, 2);
  const visible = h.events.get('visibilitychange'); h.bridge.stop(); h.document.hidden = false; visible();
  assert.equal(h.bridge.setResourceMode('normal', 'intent-heat'), false);
  assert.equal(h.cameraRequests, 2);
});

test('resource updates validate their fixed mode and document nonce before changing capture', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'validated-heat', game: 'tcgp:3', autoStart: true });
  const stopped = h.stopped;
  assert.equal(h.bridge.setResourceMode('cooling', 'old'), false);
  assert.equal(h.bridge.setResourceMode('untrusted', 'validated-heat'), false);
  assert.equal(h.bridge.setResourceMode('cooling', 'validated-heat', 'false'), false);
  assert.equal(h.stopped, stopped); assert.equal(h.scannerStarts, 1); h.bridge.stop();
});

test('cooling recovery preserves an unresolved manual-search prompt until its existing decision is made', async () => {
  const h = harness(); await h.bridge.install({ nonce: 'prompt-heat', game: 'tcgp:3', autoStart: true });
  await waitOnCard(h); assert.equal(manualSuggestions(h).length, 1);
  h.bridge.setResourceMode('cooling', 'prompt-heat');
  h.bridge.setResourceMode('normal', 'prompt-heat'); await waitForCameraReady(h, 2);
  assert.equal(h.scannerStarts, 1, 'Cooling recovery cannot restart recognition under the unresolved prompt');
  assert.equal(h.activeLoops, 0);
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 0);
  h.bridge.resumeAfterManualSearchPrompt();
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 1); h.bridge.stop();
});

const cameraWorkloads = h => h.messages.filter(message => message.event === 'camera_workload');
const finishCameraWork = () => new Promise(resolve => setImmediate(resolve));

// With delivery diagnostics off, only the preview monitor needs a timer.
async function previewTicks(h, count, playing = true) {
  const video = h.elements.find(element => element.tag === 'video');
  for (let i = 0; i < count; i++) {
    h.advance(500);
    if (playing) video.currentTime += 0.5;
    h.flushTimers();
    await finishCameraWork();
  }
}

test('preview sharpness hints change only with the image and never gate the shutter', async () => {
  for (const captureMode of ['live', 'photo']) {
    const nonce = 'preview-quality';
    let detailed = true;
    const samples = [];
    const h = harness({ previewPixels(x, y, width, height) {
      samples.push(width * height);
      const data = new Uint8ClampedArray(width * height * 4);
      for (let i = 0; i < width * height; i++) {
        const value = detailed ? (Math.floor((i % width) / 3) % 2) * 255 : 128;
        data.set([value, value, value, 255], 4 * i);
      }
      return { data, width, height };
    } });
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode, previewAssist: true, diagnosticsEnabled: false });
    await previewTicks(h, 6);
    detailed = false;
    await previewTicks(h, 6);
    const hints = h.messages.filter(m => m.kind === 'preview');
    assert.deepEqual(hints.map(m => m.quality).filter(q => q !== 'unknown'), ['clear', 'steady']);
    assert.ok(samples.length > 1 && samples.length <= 12);
    assert.ok(samples.every(size => size > 0 && size <= 65536), 'Samples should stay small on mini devices');
    assert.equal(h.cameraRequests, 1, 'A static subject with advancing frames is not a frozen camera');
    assert.equal(h.photoCalls.length, 0);
    if (captureMode === 'photo') {
      assert.equal(await h.bridge.capturePhoto(nonce), true);
      assert.equal(h.photoCalls.length, 1);
      assert.equal(photoStates(h).at(-1), 'ready');
    }
    h.bridge.stop();
    assert.equal(h.timers.size, 0);
  }
});

test('tap to refocus uses the mounted camera, preserves its FPS limit and ignores stale taps', async () => {
  for (const captureMode of ['live', 'photo']) {
    const nonce = 'user-focus';
    const h = harness({ cameraConstraintsSupported: true, cameraCapabilities: () => ({ focusMode: ['continuous'] }) });
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode, resourceMode: 'reduced', previewAssist: true });
    await finishCameraWork();
    const before = h.cameraConstraintCalls.length;
    assert.equal(h.bridge.refocusCamera(0.5, 0.25, 'stale'), false);
    assert.equal(h.cameraConstraintCalls.length, before);
    assert.equal(h.bridge.refocusCamera(0.5, 0.25, nonce), true);
    await finishCameraWork();
    const requests = h.cameraConstraintCalls.slice(before);
    assert.ok(requests.some(({ constraints }) => constraints.advanced?.some(option => option.focusMode === 'continuous')));
    for (const { constraints, track } of requests) {
      assert.equal(track, h.cameraTracks[0]);
      assert.deepEqual(constraints.frameRate, { ideal: 10, max: 10 });
    }
    assert.ok(h.messages.some(m => m.kind === 'cameraEvent' && m.cameraAction === 'refocus_applied'));
    assert.equal(h.cameraRequests, 1);
    h.bridge.stop();
    assert.equal(h.bridge.refocusCamera(0.5, 0.5, nonce), false);
  }
});

test('taps on a cropped preview request the corresponding sensor point only when supported', async () => {
  const h = harness({ videoSize: [1600, 1200], cameraConstraintsSupported: true,
    cameraCapabilities: () => ({ focusMode: ['continuous'], pointsOfInterest: true }) });
  await h.bridge.install({ nonce: 'sensor-point', game: 'tcgp:3', autoStart: true, previewAssist: true });
  const video = h.elements.find(e => e.tag === 'video');
  Object.assign(video, { clientWidth: 300, clientHeight: 600,
    getBoundingClientRect: () => ({ left: 12, top: 20, width: 300, height: 600 }) });
  video.click({ clientX: 12, clientY: 170 });
  await finishCameraWork();
  assert.deepEqual(h.cameraConstraintCalls.at(-1).constraints.advanced[0].pointsOfInterest, [{ x: 0.3125, y: 0.25 }]);
  assert.ok(!JSON.stringify(h.messages).includes('0.3125'));
  h.bridge.stop();
});

test('unsupported tap to focus leaves the current photo usable', async () => {
  const h = harness();
  const nonce = 'fixed-focus';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', previewAssist: true });
  h.bridge.refocusCamera(0.5, 0.5, nonce);
  await finishCameraWork();
  assert.ok(h.messages.some(m => m.kind === 'cameraEvent' && m.cameraAction === 'refocus_unsupported'));
  assert.equal(h.cameraRequests, 1);
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoCalls.length, 1);
  h.bridge.stop();
});

test('a rejected single-shot request reports only camera direction and keeps Live running', async () => {
  const nonce = 'focus-rejected';
  const h = harness({
    cameraLabel: () => 'Private camera label',
    cameraSettings: () => ({ facingMode: 'user', deviceId: 'private-device-id' }),
    cameraCapabilities: () => ({ focusMode: ['single-shot'] }),
    applyCameraConstraints(constraints) {
      if (constraints.advanced) throw new Error('Private camera error');
    }
  });
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, cameraFacing: 'user', previewAssist: true });
  await finishCameraWork();
  assert.equal(h.bridge.refocusCamera(0.25, 0.75, nonce), true);
  await finishCameraWork();
  assert.ok(h.cameraConstraintCalls.some(({ constraints }) => constraints.advanced?.[0]?.focusMode === 'single-shot'));
  assert.deepEqual(h.messages.find(m => m.cameraAction === 'refocus_failed'), {
    nonce, kind: 'cameraEvent', cameraAction: 'refocus_failed', captureMode: 'live',
    requestedFacing: 'user', detectedFacing: 'user'
  });
  assert.doesNotMatch(JSON.stringify(h.messages), /private/i);
  assert.equal(h.cameraRequests, 1);
  assert.equal(h.activeLoops, 1);
  h.bridge.stop();
});

test('a frozen preview retries the selected side once and does not loop or reload the database', async () => {
  for (const captureMode of ['live', 'photo']) {
    const h = harness({ cameraSettings: track => ({ facingMode: track.requestedFacing }) });
    await h.bridge.install({ nonce: 'frozen', game: 'tcgp:3', autoStart: true, captureMode,
      cameraFacing: 'user', previewAssist: true, diagnosticsEnabled: false });
    await previewTicks(h, 7, false);
    assert.equal(h.cameraRequests, 1);
    await previewTicks(h, 3, false);
    assert.deepEqual(h.cameraTracks.map(t => [t.requestedFacing, t.readyState]), [['user', 'ended'], ['user', 'live']]);
    assert.equal(h.activeLoops, captureMode === 'live' ? 1 : 0);
    if (captureMode === 'photo') assert.equal(photoStates(h).at(-1), 'framing');
    assert.equal(h.packOptions.length, 1);
    await previewTicks(h, 20, false);
    assert.equal(h.cameraRequests, 2);
    assert.ok(h.messages.some(m => m.event === 'camera_interrupted'));
    assert.equal(h.messages.find(m => m.cameraAction === 'recovery_failed').cameraFailure, 'playback');
    assert.equal(h.activeLoops, 0);
    assert.ok(h.cameraTracks.every(t => t.readyState === 'ended'));
    h.bridge.stop();
  }
});

test('presented frames outrank the media clock and sustained playback rearms recovery', async () => {
  const h = harness({ videoFrameCallbacks: true });
  await h.bridge.install({ nonce: 'render-stall', game: 'tcgp:3', autoStart: true, previewAssist: true, diagnosticsEnabled: false });
  async function playFrames() {
    for (let i = 0; i < 22; i++) {
      h.emitVideoFrame({ presentedFrames: i });
      await previewTicks(h, 1, false);
    }
  }
  await playFrames();
  assert.equal(h.cameraRequests, 1, 'A playing camera with a stationary playhead is healthy');
  await previewTicks(h, 8);
  assert.equal(h.cameraRequests, 2, 'An advancing playhead alone can hide a stalled display');
  await playFrames();
  assert.ok(h.messages.some(m => m.cameraAction === 'recovered'));
  await previewTicks(h, 8);
  assert.equal(h.cameraRequests, 3, 'A later interruption gets its own retry after stable playback');
  h.bridge.stop();
  assert.equal(h.videoFrames.size, 0);
  assert.equal(h.timers.size, 0);
});

test('a timed out recovery stops late camera tracks and offers a manual retry', async () => {
  const wait = deferred();
  let count = 0;
  const h = harness({ acquireCamera() { if (++count === 2) return wait.promise; } });
  await h.bridge.install({ nonce: 'late-restart', game: 'tcgp:3', autoStart: true, previewAssist: true, diagnosticsEnabled: false });
  await previewTicks(h, 8, false);
  assert.equal(h.cameraRequests, 2);
  assert.ok([...h.timers.values()].some(t => t.delay === 6000));
  h.advance(6000); h.flushTimers();
  await finishCameraWork();
  assert.ok(h.messages.some(m => m.cameraAction === 'recovery_failed'));
  assert.ok(h.messages.some(m => m.event === 'startup_failed' && m.stage === 'camera'));
  wait.resolve();
  await finishCameraWork();
  assert.ok(h.cameraTracks.every(t => t.readyState === 'ended'));
  assert.equal(h.activeLoops, 0);
  h.bridge.stop();
});

test('a paused or retired preview cannot refocus or trigger camera recovery', async () => {
  for (const action of ['manual', 'review', 'background', 'cooling', 'stop']) {
    const nonce = 'paused-preview';
    const h = harness({ cameraConstraintsSupported: true, cameraCapabilities: () => ({ focusMode: ['continuous'] }) });
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, previewAssist: true, diagnosticsEnabled: false });
    await previewTicks(h, 2);
    switch (action) {
      case 'manual': h.bridge.suspendForManualSearch(nonce); break;
      case 'review': settle(h, { ref: tuple(), accepted: true, confidence: 96 }); break;
      case 'background': h.document.hidden = true; h.events.get('visibilitychange')(); break;
      case 'cooling': h.bridge.setResourceMode('cooling', nonce); break;
      case 'stop': h.bridge.stop(); break;
    }
    assert.equal(h.bridge.refocusCamera(0.5, 0.5, nonce), false, action);
    await previewTicks(h, 12, false);
    assert.equal(h.cameraRequests, 1, action);
    assert.equal(h.messages.some(m => m.event === 'camera_interrupted'), false, action);
    assert.equal(h.activeLoops, 0, action);
    h.bridge.stop();
    assert.equal(h.timers.size, 0);
  }
});

test('the live and photo camera buttons switch in place and can retarget the current lens', async () => {
  for (const captureMode of ['live', 'photo']) {
    const nonce = 'switch-in-place';
    const h = harness({
      cameraDevices: () => [
        { kind: 'videoinput', deviceId: 'rear-id', label: 'Rückseite' },
        { kind: 'videoinput', deviceId: 'front-id', label: 'Vorderseite' }
      ],
      cameraSettings: t => ({ facingMode: t.requestedFacing, deviceId: t.requestedDeviceId })
    });
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode,
      rearCameraLabels: ['Rückseite'], frontCameraLabels: ['Vorderseite'], preferredPhotoCameraLabel: 'Rückseite' });
    assert.equal(h.bridge.selectCamera('user', 'stale'), false);
    assert.equal(h.bridge.selectCamera('unknown', nonce), false);
    for (const [side, id] of [['user', 'front-id'], ['environment', 'rear-id'], ['environment', 'rear-id']]) {
      const old = h.cameraTracks.at(-1);
      assert.equal(h.bridge.selectCamera(side, nonce), true);
      assert.equal(old.readyState, 'ended');
      assert.equal(h.bridge.selectCamera('user', nonce), false, 'Ignore repeated taps while opening');
      await finishCameraWork();
      const request = h.cameraRequestOptions.at(-1);
      assert.deepEqual(request.video.facingMode, { exact: side });
      assert.deepEqual(request.video.deviceId, { exact: id });
      assert.equal(h.cameraTracks.filter(t => t.readyState === 'live').length, 1);
      assert.equal(h.activeLoops, captureMode === 'live' ? 1 : 0);
      if (captureMode === 'photo') assert.equal(photoStates(h).at(-1), 'framing');
    }
    assert.equal(h.packOptions.length, 1);
    assert.equal(h.packSets, 1);
    assert.equal(h.cameraRequests, 4);
    if (captureMode === 'photo') {
      assert.equal(await h.bridge.capturePhoto(nonce), true);
      assert.equal(h.bridge.selectCamera('user', nonce), false, 'A match must stay on screen');
    }
    assert.equal(h.bridge.suspendForManualSearch(nonce), true);
    assert.equal(h.bridge.selectCamera('user', nonce), false);
    h.bridge.stop();
    assert.equal(h.bridge.selectCamera('user', nonce), false);
  }
});
const focusRequests = h => h.cameraConstraintCalls.filter(({ constraints }) =>
  constraints.advanced?.some(option => option.focusMode === 'continuous'));
const lensHistory = h => h.messages.filter(message => message.event === 'video_playing').map(message => message.photoLens);

test('generic Live and Photo requests never show or scan the opposite camera', async () => {
  for (const captureMode of ['live', 'photo']) {
    for (const cameraFacing of [undefined, 'user']) {
      const wrong = cameraFacing === 'user' ? 'environment' : 'user';
      let plays = 0;
      const h = harness({
        cameraSettings: () => ({ facingMode: wrong, deviceId: 'private-wrong-camera' }),
        playVideo() { plays++; }
      });
      await h.bridge.install({ nonce: 'wrong-camera', game: 'tcgp:3', autoStart: true, captureMode, cameraFacing });
      assert.deepEqual(h.cameraRequestOptions.map(r => r.video.facingMode), [{ exact: cameraFacing ?? 'environment' }]);
      assert.equal(h.cameraTracks[0].readyState, 'ended');
      assert.equal(plays, 0, 'A wrong-facing track must be stopped before video.play()');
      assert.equal(h.scannerStarts, 0);
      assert.ok(!photoStates(h).includes('framing'));
      assert.ok(h.messages.some(m => m.event === 'startup_failed' && m.stage === 'camera'));
      assert.ok(!JSON.stringify(h.messages).includes('private-wrong-camera'));
      h.bridge.stop();
    }
  }
});

test('capabilities identify a front-only track when settings and labels are absent', async () => {
  const h = harness({ cameraCapabilities: () => ({ facingMode: ['user'] }) });
  await h.bridge.install({ nonce: 'front-only', game: 'tcgp:3', autoStart: true });
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  assert.equal(h.scannerStarts, 0);
  assert.ok(h.messages.some(m => m.event === 'startup_failed' && m.stage === 'camera'));
  h.bridge.stop();
});

test('an unavailable camera side never falls back to an unrequested side or logs device details', async () => {
  for (const cameraFacing of ['environment', 'user']) {
    const h = harness({
      acquireCamera() {
        throw Object.assign(new Error('Cannot find device private-lens-34'), {
          name: 'OverconstrainedError', constraint: 'facingMode'
        });
      }
    });
    await h.bridge.install({ nonce: 'no-such-lens', game: 'tcgp:3', autoStart: true, captureMode: 'photo', cameraFacing });
    assert.deepEqual(h.cameraRequestOptions.map(r => r.video.facingMode), [{ exact: cameraFacing }]);
    assert.equal(photoStates(h).at(-1), 'failed');
    assert.equal(h.cameraTracks.length, 0);
    assert.ok(!JSON.stringify(h.messages).includes('private-lens-34'));
    h.bridge.stop();
  }
});

test('tag checks keep working when WebKit needs an exact rear device instead of exact facingMode', async () => {
  const label = 'Caméra arrière principale', deviceId = 'private-wide';
  for (const captureMode of ['live', 'photo']) {
    const nonce = 'tagged-rear';
    const h = harness({
      cameraDevices: () => [
        { kind: 'videoinput', label: 'Front', deviceId: 'private-front' },
        { kind: 'videoinput', label, deviceId }
      ],
      acquireCamera({ video }) {
        if (video.facingMode?.exact === 'environment') {
          throw Object.assign(new Error('private-lens'), { name: 'OverconstrainedError', constraint: 'facingMode' });
        }
      },
      cameraSettings: track => ({ deviceId: track.requestedDeviceId, facingMode: track.requestedFacing }),
      canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==',
      scanPhoto() {
        const result = photoResult();
        result.cards[0].quad = [[225, 140], [1010, 140], [1010, 915], [225, 915]];
        return { ...result, w: 1920, h: 1080 };
      }
    });
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode, priceTagCaptureEnabled: true,
      previewAssist: true, rearCameraLabels: [label], frontCameraLabels: ['Front'], preferredPhotoCameraLabel: label });
    assert.equal(h.cameraRequests, captureMode === 'photo' ? 3 : 2);
    const fallback = h.cameraRequestOptions.at(-1);
    assert.equal(fallback.audio, false);
    assert.equal(fallback.video.facingMode, undefined);
    assert.deepEqual(fallback.video.deviceId, { exact: deviceId });
    assert.deepEqual(fallback.video.frameRate, { ideal: 30 });
    assert.equal(h.cameraTracks.length, 1);
    assert.equal(h.messages.filter(m => m.event === 'scanner_ready').length, 1);
    assert.equal(h.messages.some(m => m.cameraAction === 'unavailable'), false);
    if (captureMode === 'photo') {
      assert.equal(await h.bridge.capturePhoto(nonce), true);
    } else {
      assert.equal(h.activeLoops, 1);
      const loop = h.scannerOptions;
      loop.onShow({ ref: tuple(), accepted: true, confidence: 96 });
      h.advance(400); loop.onShow({ same: true, accepted: true, confidence: 96 });
      h.advance(400); loop.onShow({ same: true, accepted: true, confidence: 96 }, {
        source: { width: 1200, height: 900 }, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 });
    }
    assert.deepEqual(h.messages.filter(m => m.kind === 'scan').map(m => m.priceTagImageBase64), ['/9j/2Q==']);
    assert.doesNotMatch(JSON.stringify(h.messages), /private|Caméra/);
    h.bridge.stop();
  }
});

test('rear device fallback rejects ambiguous discovery, mismatched tracks and late camera changes', async () => {
  const label = 'private-rear', deviceId = 'private-requested';
  const back = { kind: 'videoinput', deviceId, label };
  for (const scenario of ['ambiguous', 'unknown', 'wrong-id', 'front', 'late-front', 'denied']) {
    let plays = 0;
    const h = harness({
      cameraDevices: () => scenario === 'ambiguous' ? [back, { ...back, deviceId: 'other' }] : [back],
      acquireCamera({ video }) {
        if (video.facingMode) throw Object.assign(new Error(label), { name: 'NotFoundError' });
        if (scenario === 'denied') throw Object.assign(new Error(deviceId), { name: 'NotAllowedError' });
      },
      cameraSettings() {
        if (scenario === 'unknown') return {};
        if (scenario === 'wrong-id') return { deviceId: 'private-other', facingMode: 'environment' };
        return { deviceId, facingMode: scenario === 'front' || plays ? 'user' : 'environment' };
      },
      playVideo() { plays++; }
    });
    await h.bridge.install({ nonce: scenario, game: 'tcgp:3', autoStart: true, previewAssist: true, rearCameraLabels: [label] });
    assert.equal(h.cameraRequests, scenario === 'ambiguous' ? 1 : 2);
    assert.equal(plays, scenario === 'late-front' ? 1 : 0);
    assert.equal(h.scannerStarts, 0);
    assert.ok(h.cameraTracks.every(t => t.readyState === 'ended'));
    assert.equal(h.messages.find(m => m.cameraAction === 'unavailable').cameraFailure,
      scenario === 'ambiguous' ? 'not_found' : scenario === 'denied' ? 'permission' : 'wrong_facing');
    assert.doesNotMatch(JSON.stringify(h.messages), /private/);
    h.bridge.stop();
  }
});

test('camera failures expose a fixed reason only, distinguish playback and never retry a denied request', async () => {
  for (const [name, expected, playback] of [
    ['NotAllowedError', 'permission'], ['SecurityError', 'permission'], ['NotReadableError', 'busy'],
    ['AbortError', 'busy'], ['OverconstrainedError', 'constraints'], ['NotFoundError', 'not_found'],
    ['private-error', 'unknown'], ['NotAllowedError', 'playback', true]
  ]) {
    const fail = () => { throw Object.assign(new Error('private message'), { name, constraint: 'facingMode' }); };
    const h = harness({
      acquireCamera: playback ? undefined : fail, playVideo: playback ? fail : undefined,
      cameraDevices: () => [{ kind: 'videoinput', deviceId: 'private-id', label: 'private-label' }]
    });
    await h.bridge.install({ nonce: 'reason', game: 'tcgp:3', autoStart: true, previewAssist: true,
      rearCameraLabels: ['private-label'] });
    assert.equal(h.cameraRequests, ['constraints', 'not_found'].includes(expected) ? 2 : 1, name);
    assert.equal(h.messages.find(m => m.cameraAction === 'unavailable').cameraFailure, expected);
    assert.equal(h.messages.filter(m => m.cameraFailure).length, 1);
    assert.equal(h.scannerStarts, 0);
    assert.doesNotMatch(JSON.stringify(h.messages), /private/);
    h.bridge.stop();
  }
});

test('an unspecified constraint failure relaxes FPS once without changing the selected side', async () => {
  for (const cameraFacing of ['environment', 'user']) {
    const h = harness({ acquireCamera({ video }) {
      if (video.frameRate.max) throw Object.assign(new Error('unsupported'), { name: 'OverconstrainedError' });
    } });
    await h.bridge.install({ nonce: 'fps-only', game: 'tcgp:3', autoStart: true, cameraFacing, resourceMode: 'reduced' });
    assert.deepEqual(h.cameraRequestOptions.map(r => r.video.frameRate), [{ ideal: 10, max: 10 }, { ideal: 10 }]);
    assert.ok(h.cameraRequestOptions.every(r => r.video.facingMode.exact === cameraFacing));
    assert.equal(h.activeLoops, 1);
    h.bridge.stop();
  }
});

test('a timed out device-only rear retry releases its late stream without starting recognition', { timeout: 5000 }, async () => {
  const entered = deferred(), release = deferred();
  const h = harness({
    cameraDevices: () => [{ kind: 'videoinput', label: 'Back', deviceId: 'rear-device' }],
    acquireCamera({ video }) {
      if (video.facingMode) throw Object.assign(new Error(), { name: 'OverconstrainedError', constraint: 'facingMode' });
      entered.resolve();
      return release.promise;
    }
  });
  const startup = h.bridge.install({ nonce: 'late-lens', game: 'tcgp:3', autoStart: true, previewAssist: true,
    rearCameraLabels: ['Back'] });
  await entered.promise;
  h.advance(6000); h.flushTimers();
  await startup;
  assert.equal(h.cameraRequests, 2);
  assert.equal(h.elements.find(e => e.tag === 'button').textContent, 'Retry Scanner');
  release.resolve(); await finishCameraWork();
  assert.deepEqual(h.cameraTracks.map(t => t.readyState), ['ended']);
  assert.equal(h.scannerStarts, 0);
  h.bridge.stop();
});

test('a localized wrong-facing track without settings is replaced by a same-side device after permission', async () => {
  const front = 'Caméra avant intégrée', rear = 'Caméra arrière principale';
  const deviceId = 'private-correct-lens';
  for (const captureMode of ['live', 'photo']) {
    for (const cameraFacing of ['environment', 'user']) {
      const [wanted, wrong] = cameraFacing === 'user' ? [front, rear] : [rear, front];
      const played = [];
      const h = harness({
        cameraLabel: track => track.requestedDeviceId === deviceId ? wanted : wrong,
        cameraDevices: tracks => tracks.length ? [
          { kind: 'audioinput', deviceId: 'microphone', label: wanted },
          { kind: 'videoinput', deviceId: 'wrong-lens', label: wrong },
          { kind: 'videoinput', deviceId, label: wanted }
        ] : [],
        playVideo() { played.push(h.cameraTracks.at(-1).label); }
      });
      await h.bridge.install({ nonce: 'localized-devices', game: 'tcgp:3', autoStart: true, captureMode,
        cameraFacing, frontCameraLabels: [front], rearCameraLabels: [rear] });
      assert.deepEqual(h.cameraRequestOptions.map(r => r.video.deviceId), [undefined, { exact: deviceId }]);
      assert.deepEqual(h.cameraRequestOptions.map(r => r.video.facingMode), [{ exact: cameraFacing }, { exact: cameraFacing }]);
      assert.deepEqual(h.cameraTracks.map(track => track.readyState), ['ended', 'live']);
      assert.deepEqual(played, [wanted]);
      assert.equal(h.activeLoops, captureMode === 'live' ? 1 : 0);
      if (captureMode === 'photo') assert.equal(photoStates(h).at(-1), 'framing');
      assert.ok([front, rear, deviceId, 'wrong-lens'].every(value => !JSON.stringify(h.messages).includes(value)));
      h.bridge.stop();
    }
  }
});

test('a mislabeled replacement cannot loop or relax the requested direction', async () => {
  let attempts = 0;
  const h = harness({
    acquireCamera() {
      // Bound the mock so a regression in the retry loop fails the assertion instead of hanging the runner.
      if (++attempts > 3) throw Object.assign(new Error('Unexpected extra attempt'), { name: 'NotAllowedError' });
    },
    cameraDevices: tracks => tracks.length ? [{ kind: 'videoinput', deviceId: 'claimed-rear', label: 'Back lens' }] : [],
    cameraSettings: track => ({ facingMode: 'user', deviceId: track.requestedDeviceId ?? 'unexpected-front' })
  });
  await h.bridge.install({ nonce: 'bad-replacement', game: 'tcgp:3', autoStart: true, rearCameraLabels: ['Back lens'] });
  assert.ok(attempts >= 2 && attempts <= 3, 'A verified replacement can be tried at most once with one generic fallback');
  assert.equal(h.cameraRequestOptions.filter(r => r.video.deviceId?.exact === 'claimed-rear').length, 1);
  for (const request of h.cameraRequestOptions) assert.deepEqual(request.video.facingMode, { exact: 'environment' });
  assert.ok(h.cameraTracks.every(track => track.readyState === 'ended'));
  assert.equal(h.activeLoops, 0);
  assert.equal(lensHistory(h).length, 0);
  assert.ok(h.messages.some(m => m.event === 'startup_failed'));
  h.bridge.stop();
});

test('rejecting a remembered photo lens retries the requested side without the stale hint', async () => {
  const oldID = 'private-old-lens', newID = 'private-replacement-lens';
  let attempt = 0;
  const h = harness({
    acquireCamera() { attempt++; },
    cameraSettings: track => ({
      facingMode: track.requestedDeviceId === oldID ? 'user' : 'environment',
      deviceId: attempt <= 2 ? oldID : newID
    })
  });
  const nonce = 'changed-affinity';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  for (let i = 0; i < 2; i++) {
    assert.equal(await h.bridge.capturePhoto(nonce), true);
    assert.equal(await h.bridge.retakePhoto(nonce), true);
    assert.equal(photoStates(h).at(-1), 'framing');
  }
  assert.deepEqual(h.cameraRequestOptions.map(r => r.video.deviceId),
    [undefined, { ideal: oldID }, undefined, { ideal: newID }]);
  for (const request of h.cameraRequestOptions) assert.deepEqual(request.video.facingMode, { exact: 'environment' });
  assert.deepEqual(h.cameraTracks.map(track => track.readyState), ['ended', 'ended', 'ended', 'live']);
  assert.equal(lensHistory(h).length, 3);
  assert.ok([oldID, newID].every(value => !JSON.stringify(h.messages).includes(value)));
  h.bridge.stop();
});

test('an explicit front choice survives retakes, manual search and mode changes until a new rear installation', async () => {
  const frontID = 'private-front-camera', rearID = 'private-rear-camera';
  const nonce = 'chosen-front';
  const h = harness({
    cameraDevices: () => [{ kind: 'videoinput', deviceId: rearID, label: 'Preferred physical rear' }],
    cameraSettings: track => ({ facingMode: track.requestedFacing,
      deviceId: track.requestedFacing === 'user' ? frontID : rearID })
  });
  const config = { game: 'tcgp:3', autoStart: true, captureMode: 'photo', preferredPhotoCameraLabel: 'Preferred physical rear' };
  await h.bridge.install({ ...config, nonce, cameraFacing: 'user' });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.bridge.suspendForManualSearch(nonce), true);
  assert.equal(await h.bridge.resumeAfterManualSearch(nonce), true);
  assert.equal(h.bridge.setCaptureMode('live', nonce), true);
  assert.equal(h.activeLoops, 1);
  assert.equal(h.bridge.setCaptureMode('photo', nonce), true);
  await finishCameraWork();
  assert.equal(h.activeLoops, 0);
  assert.equal(photoStates(h).at(-1), 'framing');
  for (const request of h.cameraRequestOptions) {
    assert.deepEqual(request.video.facingMode, { exact: 'user' });
    assert.equal(request.video.deviceId, undefined, 'A front preview must not inherit the rear lens or its affinity');
    assert.equal(request.audio, false);
  }
  await h.bridge.install({ ...config, nonce: 'chosen-back', cameraFacing: 'environment' });
  const current = h.cameraRequestOptions.at(-1);
  assert.deepEqual(current.video.facingMode, { exact: 'environment' });
  assert.deepEqual(current.video.deviceId, { exact: rearID });
  assert.equal(h.cameraTracks.filter(track => track.readyState === 'live').length, 1);
  assert.equal(await h.bridge.capturePhoto(nonce), false, 'Stale controls cannot capture the new preview');
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.ok([frontID, rearID, config.preferredPhotoCameraLabel].every(value => !JSON.stringify(h.messages).includes(value)));
  h.bridge.stop();
});

test('switching during camera acquisition retires the previous request and keeps one live preview', { timeout: 5000 }, async () => {
  const started = deferred(), release = deferred();
  const h = harness({
    acquireCamera(options) {
      if (options.video.facingMode.exact === 'user') { started.resolve(); return release.promise; }
    },
    cameraSettings: track => ({ facingMode: track.requestedFacing })
  });
  const config = { game: 'tcgp:3', autoStart: true, captureMode: 'live' };
  const old = h.bridge.install({ ...config, nonce: 'old-side', cameraFacing: 'user' });
  await started.promise;
  await h.bridge.install({ ...config, nonce: 'current-side' });
  release.resolve(); await old;
  assert.equal(h.cameraRequests, 2);
  assert.deepEqual(h.cameraTracks.map(t => [t.requestedFacing, t.readyState]), [['environment', 'live'], ['user', 'ended']]);
  assert.equal(h.activeLoops, 1);
  assert.deepEqual(h.messages.filter(m => m.event === 'video_playing').map(m => m.nonce), ['current-side']);
  assert.equal(h.bridge.setResourceMode('cooling', 'old-side'), false);
  assert.equal(h.activeLoops, 1);
  h.bridge.stop();
  assert.ok(h.cameraTracks.every(track => track.readyState === 'ended'));
});

test('photo capture prefers one exact native rear lens label and keeps that lens on retake', async () => {
  const nativeLabel = 'Caméra arrière principale';
  const deviceId = 'physical-rear-trusted';
  const h = harness({ cameraDevices: () => [
    { kind: 'videoinput', deviceId: 'rear-virtual', label: 'Caméra arrière' },
    { kind: 'videoinput', deviceId: 'rear-wider', label: nativeLabel + ' large' },
    { kind: 'audioinput', deviceId: 'microphone', label: nativeLabel },
    { kind: 'videoinput', deviceId, label: nativeLabel }
  ], cameraSettings: track => ({ frameRate: track.fps, deviceId: track.requestedDeviceId, facingMode: 'environment' }) });
  const nonce = 'preferred-lens';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', preferredPhotoCameraLabel: nativeLabel });
  assert.equal(h.cameraRequests, 1);
  assert.deepEqual(h.cameraRequestOptions[0].video.deviceId, { exact: deviceId });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(photoStates(h).at(-1), 'ready');
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.cameraRequests, 2);
  assert.deepEqual(h.cameraRequestOptions[1].video.deviceId, { exact: deviceId });
  assert.deepEqual(lensHistory(h), ['native_preferred', 'native_preferred']);
  assert.ok(!JSON.stringify(h.messages).includes(nativeLabel));
  assert.ok(!JSON.stringify(h.messages).includes(deviceId));
  h.bridge.stop();
});

test('ambiguous native photo lens labels fall back to rear capture and affinity to the playing track', async () => {
  const nativeLabel = 'Caméra arrière principale';
  const h = harness({ cameraDevices: () => [
    { kind: 'videoinput', deviceId: 'candidate-1', label: nativeLabel },
    { kind: 'videoinput', deviceId: 'candidate-2', label: nativeLabel }
  ], cameraSettings: track => ({ frameRate: track.fps, deviceId: 'observed-rear', facingMode: 'environment' }) });
  const nonce = 'ambiguous-lens';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', preferredPhotoCameraLabel: nativeLabel });
  assert.equal(h.cameraRequests, 1);
  assert.equal(h.cameraRequestOptions[0].video.deviceId, undefined);
  assert.deepEqual(h.cameraRequestOptions[0].video.facingMode, { exact: 'environment' });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.cameraRequests, 2);
  assert.deepEqual(h.cameraRequestOptions[1].video.deviceId, { ideal: 'observed-rear' });
  assert.deepEqual(lensHistory(h), ['system_selected', 'previous_rear']);
  h.bridge.stop();
});

test('a named photo camera reported as front-facing is stopped before a generic rear preview opens', async () => {
  const nativeLabel = 'Caméra arrière principale';
  const wrongID = 'misreported-front', rearID = 'available-rear';
  const h = harness({
    cameraDevices: () => [{ kind: 'videoinput', deviceId: wrongID, label: nativeLabel }],
    cameraSettings: track => track.requestedDeviceId === wrongID
      ? { frameRate: track.fps, deviceId: wrongID, facingMode: 'user' }
      : { frameRate: track.fps, deviceId: rearID, facingMode: 'environment' }
  });
  const nonce = 'incorrect-named-lens';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', preferredPhotoCameraLabel: nativeLabel });
  assert.deepEqual(h.cameraRequestOptions.map(request => request.video.deviceId), [{ exact: wrongID }, undefined]);
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.deepEqual(h.cameraRequestOptions[2].video.deviceId, { ideal: rearID });
  h.bridge.stop();
});

test('a lens revealed by permission replaces the generic camera before photo framing', async () => {
  const nativeLabel = 'Caméra arrière principale', deviceId = 'wide-back-after-permission';
  for (const captureMode of ['photo', 'live']) {
    const h = harness({ cameraDevices: tracks => [
      { kind: 'videoinput', deviceId: tracks.length ? deviceId : '', label: tracks.length ? nativeLabel : '' }
    ], cameraSettings: track => ({ frameRate: track.fps, deviceId: track.requestedDeviceId ?? 'generic-back', facingMode: 'environment' }) });
    const nonce = 'first-photo-lens';
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode, preferredPhotoCameraLabel: nativeLabel });
    if (captureMode === 'live') {
      assert.equal(h.cameraRequests, 1);
      assert.equal(h.activeLoops, 1);
      assert.equal(h.bridge.setCaptureMode('photo', nonce), true);
      await waitForCameraReady(h, 2);
    }
    assert.equal(h.cameraRequests, 2);
    assert.equal(h.cameraRequestOptions[0].video.deviceId, undefined);
    assert.deepEqual(h.cameraRequestOptions[1].video.deviceId, { exact: deviceId });
    assert.equal(h.cameraTracks[0].readyState, 'ended');
    assert.equal(h.cameraTracks[1].readyState, 'live');
    assert.equal(h.activeLoops, 0);
    assert.equal(photoStates(h).filter(state => state === 'framing').length, 1);
    assert.equal(photoStates(h).at(-1), 'framing');
    h.bridge.stop();
  }
});

test('a generic live restart cannot replace the saved photo lens affinity', async () => {
  const photoRear = 'observed-photo-rear', liveRear = 'other-live-rear';
  let acquisitions = 0;
  const h = harness({
    acquireCamera() { acquisitions++; },
    cameraSettings: track => ({ frameRate: track.fps, facingMode: 'environment',
      deviceId: track.requestedDeviceId ?? (acquisitions === 1 ? photoRear : liveRear) })
  });
  const nonce = 'photo-affinity-mode';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(h.bridge.setCaptureMode('live', nonce), true);
  assert.equal(h.cameraRequests, 1);
  assert.equal(h.activeLoops, 1);
  h.bridge.setResourceMode('normal', nonce, false);
  h.bridge.setResourceMode('normal', nonce, true);
  await waitForCameraReady(h, 2);
  assert.equal(h.cameraRequestOptions[1].video.deviceId, undefined);

  assert.equal(h.bridge.setCaptureMode('photo', nonce), true);
  await waitForCameraReady(h, 3);
  assert.deepEqual(h.cameraRequestOptions[2].video.deviceId, { ideal: photoRear });
  assert.equal(h.cameraTracks[1].readyState, 'ended');
  assert.equal(h.activeLoops, 0);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.deepEqual(lensHistory(h), ['system_selected', undefined, 'previous_rear']);
  h.bridge.stop();
});

test('backgrounding stops the provisional camera while its private lens list is still pending', { timeout: 5000 }, async () => {
  const lookupEntered = deferred(), releaseLookup = deferred();
  const nativeLabel = 'Caméra arrière principale', deviceId = 'approved-physical-lens';
  const matched = [{ kind: 'videoinput', label: nativeLabel, deviceId }];
  let lookups = 0;
  const h = harness({ cameraDevices() {
    if (++lookups === 1) return [];
    if (lookups === 2) { lookupEntered.resolve(); return releaseLookup.promise; }
    return matched;
  }, cameraSettings: track => ({ frameRate: track.fps, deviceId: track.requestedDeviceId, facingMode: 'environment' }) });
  const nonce = 'pending-lens-lookup';
  const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', preferredPhotoCameraLabel: nativeLabel });
  await lookupEntered.promise;
  assert.equal(h.cameraTracks[0].readyState, 'live');
  assert.ok(!photoStates(h).includes('framing'));
  h.bridge.setResourceMode('normal', nonce, false);
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  await startup;
  assert.equal(h.cameraRequests, 1, 'The inactive camera does not wait for its old enumeration');
  assert.ok(!photoStates(h).includes('framing'));

  h.bridge.setResourceMode('normal', nonce, true);
  await waitForCameraReady(h, 1); await finishCameraWork();
  assert.equal(h.cameraRequests, 2);
  assert.deepEqual(h.cameraRequestOptions[1].video.deviceId, { exact: deviceId });
  assert.equal(photoStates(h).at(-1), 'framing');
  releaseLookup.resolve(matched); await finishCameraWork();
  assert.equal(h.cameraRequests, 2, 'A late enumeration cannot replace the current camera');
  h.bridge.stop();
});

test('photo preview focuses after playing and reopens the same rear lens across matches and manual search', { timeout: 5000 }, async () => {
  const playing = deferred(), finishFirstPlayback = deferred();
  let plays = 0;
  const rearID = 'private-rear-lens';
  const h = harness({ cameraConstraintsSupported: true,
    cameraSettings: track => ({ frameRate: track.fps, facingMode: 'environment', deviceId: rearID }),
    cameraCapabilities: () => ({ focusMode: ['continuous', 'single-shot'] }),
    playVideo() { if (++plays === 1) { playing.resolve(); return finishFirstPlayback.promise; } }
  });
  const nonce = 'photo-focus';
  const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', resourceMode: 'reduced' });
  await playing.promise;
  assert.equal(h.cameraRequestOptions[0].video.deviceId, undefined);
  assert.equal(focusRequests(h).length, 0, 'Focus constraints wait for video playback');
  finishFirstPlayback.resolve(); await startup; await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.deepEqual(focusRequests(h).map(({ track }) => track), [h.cameraTracks[0]]);
  assert.deepEqual(focusRequests(h)[0].constraints.frameRate, { ideal: 10, max: 10 });

  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(photoStates(h).at(-1), 'ready');
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  assert.equal(h.bridge.suspendForManualSearch(nonce), true);
  assert.equal(await h.bridge.resumeAfterManualSearch(nonce), true);
  assert.equal(h.cameraRequests, 1, 'Manual search cannot restart capture behind a reviewed photo');

  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  await finishCameraWork();
  assert.equal(h.cameraRequests, 2);
  assert.equal(h.bridge.suspendForManualSearch(nonce), true);
  assert.equal(h.cameraTracks[1].readyState, 'ended');
  assert.equal(await h.bridge.resumeAfterManualSearch(nonce), true);
  await finishCameraWork();
  assert.equal(h.cameraRequests, 3);
  for (const request of h.cameraRequestOptions.slice(1)) {
    assert.deepEqual(request.video.deviceId, { ideal: rearID });
    assert.deepEqual(request.video.facingMode, { exact: 'environment' });
    assert.deepEqual(request.video.frameRate, { ideal: 10, max: 10 });
    assert.equal(request.audio, false);
  }
  assert.deepEqual(focusRequests(h).map(({ track }) => track), h.cameraTracks);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.deepEqual(lensHistory(h), ['system_selected', 'previous_rear', 'previous_rear']);
  assert.equal(h.scannerStarts, 0);
  assert.equal(h.packOptions.length, 1);
  assert.ok(!JSON.stringify(h.messages).includes(rearID), 'The private camera identifier stays in the bridge');
  h.bridge.stop();
});

test('live review and manual search reapply focus only when recognition can resume', async () => {
  const h = harness({ cameraConstraintsSupported: true, cameraCapabilities: () => ({ focusMode: ['continuous'] }) });
  const nonce = 'live-focus';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true });
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 0, 'The initial live camera keeps its existing settings');
  assert.deepEqual(lensHistory(h), [undefined]);

  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 0, 'Showing the matched card does not refocus');
  h.bridge.releaseReview(); h.bridge.releaseReview();
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 1, 'Only the real return requests autofocus');

  h.bridge.suspendForManualSearch(nonce);
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 1);
  await h.bridge.resumeAfterManualSearch(nonce);
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 2);

  await waitOnCard(h);
  assert.equal(manualSuggestions(h).length, 1);
  assert.equal(focusRequests(h).length, 2);
  h.bridge.resumeAfterManualSearchPrompt();
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 3);
  assert.equal(h.cameraRequests, 1, 'Live review and manual entry reuse the streaming camera');
  assert.ok(focusRequests(h).every(({ track }) => track === h.cameraTracks[0]));
  h.bridge.stop();
});

test('optional autofocus rejection leaves photo framing, capped FPS and capture available', async () => {
  const h = harness({ cameraCapabilities: () => ({ focusMode: ['continuous'] }),
    applyCameraConstraints(constraints) {
      if (constraints.advanced?.length) throw Object.assign(new Error('Focus not supported'), {
        name: 'OverconstrainedError', constraint: 'focusMode'
      });
    }
  });
  const nonce = 'focus-fallback';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', resourceMode: 'reduced' });
  await finishCameraWork();
  assert.equal(focusRequests(h).length, 1, 'Unsupported focus does not enter a retry loop');
  assert.ok(h.cameraConstraintCalls.some(({ constraints }) => !constraints.advanced && constraints.frameRate?.max === 10));
  assert.equal(h.cameraTracks[0].fps, 10);
  assert.equal(h.cameraRequests, 1);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoCalls.length, 1);
  assert.equal(photoStates(h).at(-1), 'ready');
  assert.equal(h.messages.some(message => message.event === 'startup_failed'), false);
  h.bridge.stop();
});

test('a missing remembered rear lens retries with generic rear capture while permission failures stay terminal', async () => {
  const lensID = 'private-prior-rear-id', lensLabel = 'Private Native Camera Label';
  const replacementID = 'private-new-rear-id';
  for (const failure of [
    { name: 'NotFoundError', retries: true },
    { name: 'OverconstrainedError', constraint: 'deviceId', retries: true },
    { name: 'NotAllowedError', retries: false }
  ]) {
    let attempts = 0;
    const h = harness({ cameraSettings: track => ({ frameRate: track.fps, facingMode: 'environment',
      deviceId: attempts === 1 ? lensID : replacementID }),
      acquireCamera() {
        if (++attempts === 2) throw Object.assign(new Error(`Camera unavailable: ${lensLabel} ${lensID}`), failure);
      }
    });
    const nonce = 'lens-fallback';
    await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', resourceMode: 'reduced' });
    assert.equal(await h.bridge.capturePhoto(nonce), true);
    assert.equal(await h.bridge.retakePhoto(nonce), true);
    assert.deepEqual(h.cameraRequestOptions[1].video.deviceId, { ideal: lensID });
    assert.equal(h.cameraRequests, failure.retries ? 3 : 2, failure.name);
    if (failure.retries) {
      const fallback = h.cameraRequestOptions[2];
      assert.equal(fallback.video.deviceId, undefined);
      assert.deepEqual(fallback.video.facingMode, { exact: 'environment' });
      assert.deepEqual(fallback.video.frameRate, { ideal: 10, max: 10 });
      assert.equal(fallback.audio, false);
      assert.equal(photoStates(h).at(-1), 'framing');
      assert.deepEqual(lensHistory(h), ['system_selected', 'different_rear']);
    } else assert.equal(photoStates(h).at(-1), 'failed');
    const messages = JSON.stringify(h.messages);
    assert.ok([lensLabel, lensID, replacementID].every(value => !messages.includes(value)),
      'Raw browser errors cannot expose the private lens in status or diagnostics');
    h.bridge.stop();
  }
});

test('backgrounding retires an outstanding autofocus change and the fresh photo preview can focus', { timeout: 5000 }, async () => {
  const focusEntered = deferred(), releaseFocus = deferred();
  let focusCount = 0;
  const h = harness({ cameraCapabilities: () => ({ focusMode: ['continuous'] }),
    async applyCameraConstraints(constraints) {
      if (constraints.advanced?.length && ++focusCount === 1) { focusEntered.resolve(); await releaseFocus.promise; }
    }
  });
  const nonce = 'background-focus';
  const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  await focusEntered.promise;
  await waitForCameraReady(h, 1);
  h.bridge.setResourceMode('normal', nonce, false);
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  assert.equal(await h.bridge.capturePhoto(nonce), false);
  assert.equal(h.photoCalls.length, 0);
  h.bridge.setResourceMode('reduced', nonce, true);
  await waitForCameraReady(h, 2); await finishCameraWork();
  assert.deepEqual(focusRequests(h).map(({ track }) => track), h.cameraTracks);
  assert.equal(h.cameraTracks[1].fps, 10);
  const workloadMessages = cameraWorkloads(h).length;
  releaseFocus.resolve(); await startup; await finishCameraWork();
  assert.equal(cameraWorkloads(h).length, workloadMessages, 'Retired focus must not publish camera state for the new preview');
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoCalls.length, 1);
  h.bridge.stop();
});

test('camera acquisition bounds actual frame-rate requests without changing resolution or normal recognition scheduling', async () => {
  for (const [mode, fps] of [['normal', 30], ['reduced', 10]]) {
    const h = harness({ cameraConstraintsSupported: true });
    await h.bridge.install({ nonce: mode, game: 'tcgp:3', autoStart: true, resourceMode: mode });
    await finishCameraWork();
    assert.deepEqual(clean(h.captureOptions.video.frameRate), { ideal: fps, max: fps });
    assert.deepEqual(clean(h.captureOptions.video.width), { ideal: 1920 });
    assert.deepEqual(clean(h.captureOptions.video.height), { ideal: 1080 });
    assert.equal(Object.hasOwn(h.scannerOptions, 'frame'), mode === 'reduced');
    const applied = cameraWorkloads(h).at(-1);
    assert.equal(applied.constraintState, 'applied'); assert.equal(applied.cameraFPS, fps);
    assert.equal(applied.targetFPS, fps); assert.equal(applied.captureState, 'live');
    assert.equal(applied.processingActive, true); assert.equal(h.activeLoops, 1);
    h.bridge.stop();
  }
});

test('a frozen native review stops all recognition callbacks and stays stopped across resource changes', async () => {
  const h = harness({ cameraConstraintsSupported: true });
  await h.bridge.install({ nonce: 'review-load', game: 'tcgp:3', autoStart: true });
  const oldLoop = h.scannerOptions;
  settle(h, { ref: tuple(), accepted: true, confidence: 96 });
  assert.equal(h.activeLoops, 0); const starts = h.scannerStarts;
  const stats = h.messages.filter(message => message.event === 'scan_stats').length;
  const draws = h.draws.length;
  oldLoop.onStats({ kind: 'worker', scanMs: 20 }); oldLoop.onHint('Late hidden work');
  oldLoop.onShow({ ref: tuple(999), accepted: true, confidence: 96 });
  oldLoop.overlay.draw({ quad: [[0, 0]] });
  assert.equal(h.messages.filter(message => message.event === 'scan_stats').length, stats);
  assert.equal(h.draws.length, draws);
  h.bridge.setResourceMode('reduced', 'review-load'); await finishCameraWork();
  assert.equal(h.cameraTracks[0].fps, 10); assert.equal(h.activeLoops, 0);
  h.bridge.setResourceMode('normal', 'review-load');
  await finishCameraWork();
  assert.equal(h.scannerStarts, starts); assert.equal(h.activeLoops, 0);
  assert.equal(h.cameraTracks[0].fps, 30); assert.equal(cameraWorkloads(h).at(-1).processingActive, false);
  assert.equal(cameraWorkloads(h).at(-1).captureState, 'review');
  assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1);
  h.bridge.releaseReview(); assert.equal(h.activeLoops, 1);
  settle(h, { ref: tuple(124), accepted: true, confidence: 96 });
  assert.deepEqual(h.messages.filter(message => message.kind === 'scan').map(message => message.candidates[0].ref), ['p:123', 'p:124']);
  h.bridge.stop();
});

test('a pending manual-search prompt stops work until the existing decision resumes scanning', async () => {
  const h = harness({ cameraConstraintsSupported: true });
  await h.bridge.install({ nonce: 'prompt-load', game: 'tcgp:3', autoStart: true });
  await waitOnCard(h); await finishCameraWork();
  assert.equal(manualSuggestions(h).length, 1); assert.equal(h.activeLoops, 0);
  assert.equal(h.cameraTracks[0].fps, 30); const starts = h.scannerStarts;
  h.bridge.setResourceMode('reduced', 'prompt-load'); await finishCameraWork();
  assert.equal(h.scannerStarts, starts); assert.equal(h.activeLoops, 0);
  assert.equal(h.cameraTracks[0].fps, 10);
  assert.equal(cameraWorkloads(h).at(-1).captureState, 'prompt');
  h.bridge.resumeAfterManualSearchPrompt(); await finishCameraWork();
  assert.equal(h.activeLoops, 1); assert.equal(h.cameraTracks[0].fps, 10);
  assert.equal(manualSuggestions(h).length, 1); assert.equal(h.cameraRequests, 1);
  h.bridge.stop();
});

test('manual entry pauses recognition while keeping the preview smooth and reuses database on return', async () => {
  const h = harness({ cameraConstraintsSupported: true });
  await h.bridge.install({ nonce: 'manual-load', game: 'tcgp:3', autoStart: true });
  const video = h.elements.find(element => element.tag === 'video'), stream = video.srcObject;
  h.bridge.suspendForManualSearch('manual-load'); await finishCameraWork();
  assert.equal(h.activeLoops, 0); assert.equal(video.srcObject, stream);
  assert.equal(h.cameraTracks[0].readyState, 'live'); assert.equal(h.cameraTracks[0].fps, 30);
  h.bridge.setResourceMode('reduced', 'manual-load'); await finishCameraWork();
  assert.equal(h.activeLoops, 0); assert.equal(h.cameraTracks[0].fps, 10);
  await h.bridge.resumeAfterManualSearch('manual-load'); await finishCameraWork();
  assert.equal(h.activeLoops, 1); assert.equal(h.cameraTracks[0].fps, 10);
  assert.equal(video.srcObject, stream); assert.equal(h.cameraRequests, 1);
  assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0);
  h.bridge.stop();
});

test('camera constraints are serialized with one latest pending target and no stale applied announcement', async () => {
  const first = deferred(); let entered = 0, active = 0, peak = 0;
  const h = harness({ applyCameraConstraints: async () => {
    peak = Math.max(peak, ++active);
    try { if (++entered === 1) await first.promise; } finally { active--; }
  } });
  await h.bridge.install({ nonce: 'serial-load', game: 'tcgp:3', autoStart: true });
  assert.equal(h.cameraConstraintCalls.length, 1);
  h.bridge.setResourceMode('reduced', 'serial-load'); h.bridge.suspendForManualSearch('serial-load');
  assert.equal(h.cameraConstraintCalls.length, 1, 'Readiness changes cannot launch concurrent operations');
  first.resolve(); await finishCameraWork();
  assert.equal(peak, 1);
  assert.deepEqual(h.cameraConstraintCalls.map(call => call.constraints.frameRate.ideal), [30, 10]);
  assert.equal(h.cameraTracks[0].fps, 10); assert.equal(h.activeLoops, 0);
  const applied = cameraWorkloads(h).filter(message => message.constraintState === 'applied');
  assert.deepEqual(applied.map(message => [message.captureState, message.targetFPS]), [['manual', 10]]);
  h.bridge.stop();
});

test('manual, review and prompt transitions reuse the successful preview rate without reconfiguring the camera', async () => {
  for (const [mode, fps] of [['normal', 30], ['reduced', 10]]) {
    const h = harness({ cameraConstraintsSupported: true });
    await h.bridge.install({ nonce: 'smooth', game: 'tcgp:3', autoStart: true, resourceMode: mode });
    await finishCameraWork();
    assert.equal(h.cameraConstraintCalls.length, 1);
    settle(h, { ref: tuple(), accepted: true, confidence: 96 }); await finishCameraWork();
    assert.equal(h.activeLoops, 0); assert.equal(h.cameraTracks[0].fps, fps);
    assert.equal(cameraWorkloads(h).at(-1).captureState, 'review');
    assert.equal(cameraWorkloads(h).at(-1).processingActive, false);
    for (let i = 0; i < 5; i++) {
      h.bridge.suspendForManualSearch('smooth');
      assert.equal(h.activeLoops, 0); assert.equal(h.cameraTracks[0].fps, fps);
      await h.bridge.resumeAfterManualSearch('smooth');
    }
    await finishCameraWork();
    assert.equal(h.activeLoops, 1); assert.equal(h.cameraTracks[0].fps, fps);
    await waitOnCard(h); await finishCameraWork();
    assert.equal(h.activeLoops, 0); assert.equal(h.cameraTracks[0].fps, fps);
    assert.equal(cameraWorkloads(h).at(-1).captureState, 'prompt');
    h.bridge.resumeAfterManualSearchPrompt(); await finishCameraWork();
    assert.equal(h.activeLoops, 1); assert.equal(h.cameraTracks[0].fps, fps);
    assert.equal(h.cameraConstraintCalls.length, 1, 'Only changing presentation or processing state must not reconfigure the same track');
    assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0);
    h.bridge.stop();
  }
});

test('cooling recovery reacquires a smooth preview without resuming an unresolved review or prompt', async () => {
  for (const [mode, fps] of [['normal', 30], ['reduced', 10]]) {
    for (const state of ['review', 'prompt']) {
      const h = harness({ cameraConstraintsSupported: true });
      await h.bridge.install({ nonce: 'held-preview', game: 'tcgp:3', autoStart: true, resourceMode: mode });
      if (state === 'review') settle(h, { ref: tuple(), accepted: true, confidence: 96 });
      else await waitOnCard(h);
      assert.equal(h.activeLoops, 0);
      h.bridge.setResourceMode('cooling', 'held-preview');
      assert.equal(h.cameraTracks[0].readyState, 'ended');
      h.bridge.setResourceMode(mode, 'held-preview'); await waitForCameraReady(h, 2); await finishCameraWork();
      assert.deepEqual(clean(h.captureOptions.video.frameRate), { ideal: fps, max: fps });
      assert.equal(h.cameraTracks[1].fps, fps); assert.equal(h.activeLoops, 0);
      assert.equal(cameraWorkloads(h).at(-1).captureState, state);
      assert.equal(cameraWorkloads(h).at(-1).processingActive, false);
      assert.equal(h.cameraRequests, 2); assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0);
      if (state === 'review') h.bridge.releaseReview(); else h.bridge.resumeAfterManualSearchPrompt();
      await finishCameraWork();
      assert.equal(h.activeLoops, 1); assert.equal(h.cameraTracks[1].fps, fps);
      assert.equal(h.cameraConstraintCalls.length, 2, 'A replacement stream needs its own successful target; releasing its sheet does not');
      h.bridge.stop();
    }
  }
});

test('a rejected rate change cannot reuse an earlier successful target or mask another failure', async () => {
  let attempts = 0;
  const h = harness({ applyCameraConstraints: async () => {
    if ([2, 3].includes(++attempts)) throw new Error('PRIVATE_CAMERA_ERROR');
  } });
  await h.bridge.install({ nonce: 'rate-failure', game: 'tcgp:3', autoStart: true }); await finishCameraWork();
  h.bridge.setResourceMode('reduced', 'rate-failure'); await finishCameraWork();
  assert.equal(cameraWorkloads(h).at(-1).constraintState, 'failed');
  h.bridge.setResourceMode('normal', 'rate-failure'); await finishCameraWork();
  assert.equal(cameraWorkloads(h).at(-1).constraintState, 'failed');
  h.bridge.suspendForManualSearch('rate-failure'); await finishCameraWork();
  assert.deepEqual(h.cameraConstraintCalls.map(call => call.constraints.frameRate.ideal), [30, 10, 30, 30]);
  assert.equal(cameraWorkloads(h).at(-1).constraintState, 'applied');
  assert.equal(h.cameraTracks[0].fps, 30); assert.equal(h.activeLoops, 0);
  assert.equal(JSON.stringify(cameraWorkloads(h)).includes('PRIVATE_CAMERA_ERROR'), false);
  h.bridge.stop();
});

test('cooling immediately retires capture and a hung old constraint cannot block or mutate the replacement stream', async () => {
  const oldOperation = deferred(); let calls = 0;
  const h = harness({ applyCameraConstraints: async () => { if (++calls === 1) await oldOperation.promise; } });
  await h.bridge.install({ nonce: 'retired-load', game: 'tcgp:3', autoStart: true });
  const oldTrack = h.cameraTracks[0];
  h.bridge.setResourceMode('cooling', 'retired-load');
  assert.equal(oldTrack.readyState, 'ended'); assert.equal(h.activeLoops, 0);
  assert.equal(cameraWorkloads(h).at(-1).captureState, 'stopped');
  h.bridge.setResourceMode('reduced', 'retired-load'); await waitForCameraReady(h, 2); await finishCameraWork();
  const newTrack = h.cameraTracks[1]; assert.equal(newTrack.fps, 10); assert.equal(h.activeLoops, 1);
  const before = cameraWorkloads(h).length;
  oldOperation.resolve(); await finishCameraWork();
  assert.equal(cameraWorkloads(h).length, before, 'A stopped-track callback cannot announce its obsolete target');
  assert.equal(newTrack.fps, 10); assert.equal(h.cameraTracks.length, 2);
  h.bridge.stop();
});

test('unsupported and rejected camera limits stay observable without claiming lower effective capture', async () => {
  for (const failure of ['unsupported', 'failed']) {
    const h = harness({ cameraSettings: () => ({ frameRate: 30 }),
      ...(failure === 'failed' ? { applyCameraConstraints: async () => { throw new Error('PRIVATE_CAMERA_ERROR'); } } : {}) });
    await h.bridge.install({ nonce: failure, game: 'tcgp:3', autoStart: true, resourceMode: 'reduced' });
    await finishCameraWork();
    const event = cameraWorkloads(h).at(-1);
    assert.equal(event.constraintState, failure); assert.equal(event.targetFPS, 10); assert.equal(event.cameraFPS, 30);
    assert.equal(event.processingActive, true); assert.equal(h.activeLoops, 1);
    assert.equal(cameraWorkloads(h).some(message => message.constraintState === 'applied'), false);
    assert.equal(JSON.stringify(cameraWorkloads(h)).includes('PRIVATE_CAMERA_ERROR'), false);
    h.bridge.stop();
  }
});

test('camera facts are finite bounded scalars and terminal stop invalidates pending constraint work', async () => {
  const pending = deferred();
  const h = harness({ applyCameraConstraints: () => pending.promise, cameraSettings: () => ({ frameRate: NaN, deviceId: 'PRIVATE_ID' }) });
  await h.bridge.install({ nonce: 'bounded-load', game: 'tcgp:3', autoStart: true });
  assert.equal(cameraWorkloads(h).some(message => Object.hasOwn(message, 'cameraFPS')), false);
  h.bridge.stop(); const count = h.messages.length;
  pending.resolve(); await finishCameraWork();
  assert.equal(h.messages.length, count); assert.equal(h.activeLoops, 0);
  assert.equal(h.cameraTracks[0].readyState, 'ended');
  assert.equal(JSON.stringify(cameraWorkloads(h)).includes('PRIVATE_ID'), false);
});

test('only a rejected acquisition frame-rate maximum gets one ideal-only compatibility retry', async () => {
  let attempts = 0; const requested = [];
  const h = harness({ cameraSettings: () => ({ frameRate: 60 }), acquireCamera: options => {
    requested.push(clean(options));
    if (++attempts === 1) throw Object.assign(new Error('Unsupported camera maximum'), { name: 'OverconstrainedError', constraint: 'frameRate' });
  } });
  await h.bridge.install({ nonce: 'compatible-rate', game: 'tcgp:3', autoStart: true, resourceMode: 'reduced' });
  assert.equal(h.cameraRequests, 2); assert.equal(h.activeLoops, 1);
  assert.deepEqual(requested[0].video.frameRate, { ideal: 10, max: 10 });
  assert.deepEqual(requested[1].video.frameRate, { ideal: 10 });
  assert.deepEqual(requested[1].video.width, requested[0].video.width);
  assert.deepEqual(requested[1].video.height, requested[0].video.height);
  assert.equal(cameraWorkloads(h).at(-1).cameraFPS, 60);
  assert.equal(cameraWorkloads(h).at(-1).constraintState, 'unsupported'); h.bridge.stop();
  for (const [name, constraint] of [['OverconstrainedError', 'width'], ['NotAllowedError', 'frameRate'], ['NotReadableError', 'frameRate']]) {
    const failed = harness({ acquireCamera: () => { throw Object.assign(new Error('Camera cannot start'), { name, constraint }); } });
    await failed.bridge.install({ nonce: name, game: 'tcgp:3', autoStart: true });
    assert.equal(failed.cameraRequests, 1); assert.equal(failed.scannerStarts, 0);
    assert.equal(failed.messages.filter(message => message.event === 'startup_failed').length, 1); failed.bridge.stop();
  }
});

test('cooling or terminal stop during unsupported camera acquisition cannot trigger its compatibility retry', async () => {
  for (const action of ['cooling', 'stop']) {
    const gate = deferred(), entered = deferred();
    const h = harness({ acquireCamera: async () => { entered.resolve(); await gate.promise;
      throw Object.assign(new Error('Unsupported camera maximum'), { name: 'OverconstrainedError', constraint: 'frameRate' });
    } });
    const startup = h.bridge.install({ nonce: 'retired-fallback', game: 'tcgp:3', autoStart: true });
    await entered.promise;
    if (action === 'cooling') h.bridge.setResourceMode('cooling', 'retired-fallback');
    else h.bridge.stop();
    gate.resolve(); await startup;
    assert.equal(h.cameraRequests, 1); assert.equal(h.scannerStarts, 0);
    assert.equal(h.messages.filter(message => message.event === 'startup_failed').length, 0);
    if (action === 'cooling') h.bridge.stop();
  }
});


const photoStates = h => h.messages.filter(message => message.kind === 'photoState').map(message => message.photoState);

async function waitForPhotoPlayback(h, count = 1) {
  for (let attempt = 0; attempt < 100; attempt++) {
    if (h.messages.filter(message => message.event === 'video_playing').length >= count) return;
    await finishCameraWork();
  }
  assert.fail(`Photo playback ${count} did not start`);
}

test('price tag capture is opt-in and crops only the frame that settles live review', async () => {
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
  const nonce = 'price-tag-live';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true });
  const loop = h.scannerOptions;
  const source = { width: 1200, height: 900 };
  const frame = { source, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 };
  assert.equal(loop.shouldRetainFrame(), false);
  assert.equal(h.bridge.setPriceTagCapture(true, 'old-page'), false);
  assert.equal(h.bridge.setPriceTagCapture(true, nonce), true);
  loop.onShow({ ref: tuple(), accepted: true, confidence: 96 });
  h.advance(400); loop.onShow({ same: true, accepted: true, confidence: 96 });
  assert.equal(loop.shouldRetainFrame(), true);
  assert.equal(h.photoDraws.length, 0);
  h.advance(400); loop.onShow({ same: true, accepted: true, confidence: 96 }, frame);
  assert.equal(h.photoDraws.length, 1);
  const [image, x, y, w, height] = h.photoDraws[0].args;
  assert.equal(image, source);
  assert.ok(x > 300 && y < 150 && x + w > 870 && height < 400,
    'Crop covers the holder overhang around the upper-right card corner');
  assert.equal(h.messages.find(message => message.kind === 'scan').priceTagImageBase64, '/9j/2Q==');
  assert.ok(h.messages.filter(message => message.kind === 'diagnostic').every(message => !('priceTagImageBase64' in message)));
  h.bridge.stop();
});

test('photo price tag crop uses the same frozen photo and disabling capture omits it', async () => {
  const quad = [[225, 140], [1010, 140], [1010, 915], [225, 915]];
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==',
    scanPhoto: async () => {
      const result = photoResult();
      result.cards[0].quad = quad;
      return { ...result, w: 1920, h: 1080 };
    } });
  const nonce = 'price-tag-photo';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', priceTagCaptureEnabled: true });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoDraws.length, 2);
  assert.equal(h.photoDraws[1].args[0].tag, 'canvas');
  assert.equal(h.photoDraws[1].tracksLive, false);
  assert.equal(h.messages.filter(message => message.kind === 'scan').at(-1).priceTagImageBase64, '/9j/2Q==');

  assert.equal(h.bridge.setPriceTagCapture(false, nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoDraws.length, 3, 'On-device capture only draws its still, with no JPEG for upload');
  assert.equal(h.messages.filter(m => m.kind === 'scan').at(-1).capturedImageBase64, undefined);
  assert.equal(h.messages.filter(message => message.kind === 'scan').at(-1).priceTagImageBase64, undefined);
  h.bridge.stop();
});

test('photo mode scans one bounded frozen frame with camera stopped and retains a warm backend for the next photo', async () => {
  const h = harness({ cameraConstraintsSupported: true, videoSize: [4000, 3000] });
  await h.bridge.install({ nonce: 'photo', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(h.activeLoops, 0); assert.equal(h.scannerStarts, 0); assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto('wrong'), false);
  assert.equal(await h.bridge.capturePhoto('photo'), true);
  assert.equal(h.photoDraws[0].tracksLive, true, 'Pixels are copied before capture is stopped');
  assert.deepEqual(h.photoDraws[0].args.slice(1), [0, 0, 2048, 1536]);
  assert.equal(h.photoCalls.length, 1); assert.equal(h.photoCalls[0].tracksStopped, true);
  assert.deepEqual(h.photoCalls[0].options, { maxCards: 1 }); assert.equal(h.bitmaps[0].closed, true);
  assert.equal(h.activeLoops, 0); assert.equal(h.scannerStarts, 0); assert.equal(h.cameraTracks[0].readyState, 'ended');
  const result = h.messages.find(message => message.kind === 'scan');
  assert.equal(result.accepted, true); assert.equal(result.confidence, 96); assert.equal(result.candidates.length, 5);
  assert.equal(result.candidates[0].requiresPrintingSelection, true);
  assert.equal(result.candidates[0].printings[1].skuID, '11'); assert.equal(photoStates(h).at(-1), 'ready');
  const beforeRelease = h.cameraRequests; h.bridge.releaseReview('p:123');
  assert.equal(h.cameraRequests, beforeRelease); assert.equal(h.activeLoops, 0);
  assert.equal(await h.bridge.retakePhoto('photo'), true);
  assert.equal(photoStates(h).at(-1), 'framing'); assert.equal(h.cameraRequests, 2);
  h.bridge.releaseReview('p:123');
  assert.equal(photoStates(h).at(-1), 'framing', 'A late release of the previous review cannot change a new framing phase');
  assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0); assert.equal(h.packSets, 1); assert.equal(h.activeLoops, 0);
  assert.equal(await h.bridge.capturePhoto('photo'), true);
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 2);
  assert.ok(h.messages.filter(message => message.kind === 'hide').length >= 2, 'Every explicit photo begins a fresh recognition episode');
  h.bridge.stop();
});

test('photo shutter waits for two fresh frames and the playback settling interval on every preview', async t => {
  const h = harness({ videoFrameCallbacks: true });
  t.after(() => h.bridge.stop());
  const nonce = 'fresh-photo-frames';
  const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', diagnosticsEnabled: false });
  await waitForPhotoPlayback(h);
  assert.notEqual(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), false);

  h.advance(240);
  h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.24 });
  assert.notEqual(photoStates(h).at(-1), 'framing', 'Elapsed time and a single frame cannot enable the shutter');
  assert.equal(await h.bridge.capturePhoto(nonce), false);
  assert.equal(h.photoDraws.length, 0);
  h.advance(35);
  h.emitVideoFrame({ presentedFrames: 2, mediaTime: 0.275 });
  await startup;
  await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), true);

  const retake = h.bridge.retakePhoto(nonce);
  await waitForPhotoPlayback(h, 2);
  h.advance(30);
  h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.03 });
  h.advance(35);
  h.emitVideoFrame({ presentedFrames: 2, mediaTime: 0.065 });
  assert.notEqual(photoStates(h).at(-1), 'framing', 'Two frames immediately after replay still need time to settle');
  assert.equal(await h.bridge.capturePhoto(nonce), false);
  h.advance(175);
  h.emitVideoFrame({ presentedFrames: 3, mediaTime: 0.24 });
  assert.equal(await retake, true);
  await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.photoCalls.length, 2);
});

test('stopping, backgrounding, manual search and switching to Live retire pending photo shutter frames', async t => {
  for (const action of ['stop', 'background', 'manual', 'live']) {
    const h = harness({ videoFrameCallbacks: true });
    t.after(() => h.bridge.stop());
    const nonce = `retired-photo-frames-${action}`;
    const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', diagnosticsEnabled: false });
    await waitForPhotoPlayback(h);
    h.advance(30);
    h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.03 });
    const staleFrame = [...h.videoFrames.values()][0];
    const staleTimers = [...h.timers.values()];
    assert.equal(typeof staleFrame, 'function');
    if (action === 'stop') h.bridge.stop();
    if (action === 'background') {
      h.document.hidden = true;
      h.events.get('visibilitychange')();
    }
    if (action === 'manual') assert.equal(h.bridge.suspendForManualSearch(nonce), true);
    if (action === 'live') assert.equal(h.bridge.setCaptureMode('live', nonce), true);
    await startup;
    assert.equal(h.cameraTracks[0].readyState, action === 'live' ? 'live' : 'ended');
    assert.equal(h.videoFrames.size, 0);
    assert.equal(h.timers.size, 0);
    h.advance(3000);
    staleFrame(3000, { presentedFrames: 100, mediaTime: 3 });
    for (const timer of staleTimers) timer.fn();
    await finishCameraWork();
    assert.notEqual(photoStates(h).at(-1), 'framing');
    assert.equal(await h.bridge.capturePhoto(nonce), false);
    assert.equal(h.photoCalls.length, 0);

    if (action === 'live') assert.equal(h.activeLoops, 1);
    if (action === 'stop' || action === 'live') continue;
    let resume;
    if (action === 'background') {
      h.document.hidden = false;
      h.events.get('visibilitychange')();
    } else {
      resume = h.bridge.resumeAfterManualSearch(nonce);
    }
    await waitForPhotoPlayback(h, 2);
    h.advance(240);
    staleFrame(3300, { presentedFrames: 200, mediaTime: 3.3 });
    h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.24 });
    assert.equal(await h.bridge.capturePhoto(nonce), false, 'An ended stream cannot lend a frame to its replacement');
    h.advance(35);
    h.emitVideoFrame({ presentedFrames: 2, mediaTime: 0.275 });
    await resume;
    await finishCameraWork();
    assert.equal(photoStates(h).at(-1), 'framing');
    assert.equal(await h.bridge.capturePhoto(nonce), true);
    assert.equal(h.packOptions.length, 1);
  }
});

test('stalled photo frame callbacks require proof that the video itself advanced', async t => {
  for (const playing of [false, true]) {
    const h = harness({ videoFrameCallbacks: true });
    t.after(() => h.bridge.stop());
    const nonce = `stalled-photo-${playing}`;
    const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', diagnosticsEnabled: false });
    await waitForPhotoPlayback(h);
    const video = h.elements.find(element => element.tag === 'video');
    assert.equal(await h.bridge.capturePhoto(nonce), false);
    if (playing) video.currentTime = 0.8;
    h.advance(2000);
    h.flushTimers();
    await finishCameraWork();
    assert.equal(photoStates(h).at(-1), playing ? 'framing' : 'failed');
    assert.equal(await h.bridge.capturePhoto(nonce), playing);
    h.bridge.stop();
    await startup;
    assert.equal(h.videoFrames.size, 0);
    assert.equal(h.timers.size, 0);
  }
});

test('photo preview without frame callbacks permits capture only after playback has current pixels', async t => {
  for (const readyState of [1, 2]) {
    const played = deferred(), release = deferred();
    const h = harness({ playVideo: () => { played.resolve(); return release.promise; } });
    t.after(() => h.bridge.stop());
    const nonce = `legacy-photo-playback-${readyState}`;
    const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', diagnosticsEnabled: false });
    await played.promise;
    assert.equal(await h.bridge.capturePhoto(nonce), false);
    h.elements.find(element => element.tag === 'video').readyState = readyState;
    release.resolve();
    await waitForPhotoPlayback(h);
    if (readyState === 1) {
      assert.notEqual(photoStates(h).at(-1), 'framing', 'Playback with metadata alone has no pixels to copy');
      h.advance(1200);
      h.flushTimers();
    }
    await startup;
    assert.equal(photoStates(h).at(-1), readyState === 2 ? 'framing' : 'failed');
    assert.equal(h.videoFrames.size, 0);
    assert.equal(h.timers.size, 0);
    assert.equal(await h.bridge.capturePhoto(nonce), readyState === 2);
  }
});

test('photo review handoff starts one warm camera while dismissal repeats the request', async () => {
  const playing = deferred(), finishPlayback = deferred();
  let playCount = 0;
  const h = harness({ playVideo() {
    if (++playCount === 2) { playing.resolve(); return finishPlayback.promise; }
  } });
  const nonce = 'photo-fast-review';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  await h.bridge.capturePhoto(nonce);
  const still = h.elements.find(element => element.tag === 'section').children[0].children[2];
  assert.equal(h.cameraTracks[0].readyState, 'ended', 'Camera stays off during capture processing and review');
  const firstResume = h.bridge.retakePhoto(nonce);
  await playing.promise;
  assert.equal(await h.bridge.retakePhoto(nonce), true, 'The later dismissal acknowledges the pending preview');
  assert.equal(h.cameraRequests, 2, 'A repeated handoff does not acquire a second camera');
  assert.equal(await h.bridge.capturePhoto(nonce), false, 'A photo cannot be taken before warm playback is ready');
  assert.equal(still.hidden, false, 'The frozen photo covers the pending preview');
  assert.equal(h.photoCalls.length, 1);
  assert.equal(h.messages.filter(message => message.event === 'modules_ready').length, 1);
  assert.equal(h.messages.filter(message => message.event === 'backend_ready').length, 1);
  finishPlayback.resolve();
  assert.equal(await firstResume, true);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(still.hidden, true);
  assert.equal(still.width, 1, 'The old pixels are released once the new preview plays');
  assert.equal(h.scannerStarts, 0);
  await h.bridge.capturePhoto(nonce);
  assert.equal(h.photoCalls.length, 2, 'An explicit next shutter can independently scan the same card');
  h.bridge.stop();
});

test('photo and warm retake use the same full-bleed surface until new pixels arrive', async t => {
  const h = harness({ videoFrameCallbacks: true, videoSize: [3840, 2160] });
  t.after(() => h.bridge.stop());
  const nonce = 'warm-full-bleed';
  const startup = h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true,
    captureMode: 'photo', diagnosticsEnabled: false });
  await waitForPhotoPlayback(h);
  const [video, , still] = h.elements.find(element => element.tag === 'section').children[0].children;
  for (const property of ['inset:0', 'width:100%', 'height:100%', 'object-fit:cover', 'object-position:center']) {
    assert.ok(video.style.cssText.split(';').includes(property));
    assert.ok(still.style.cssText.split(';').includes(property));
  }
  const retiredFrame = [...h.videoFrames.values()][0];
  h.advance(225);
  h.emitVideoFrame({ presentedFrames: 1 });
  h.advance(35);
  h.emitVideoFrame({ presentedFrames: 2 });
  await startup;

  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(photoStates(h).at(-1), 'ready');
  assert.ok(h.messages.some(message => message.kind === 'scan'));
  assert.equal(still.hidden, false);
  assert.deepEqual(h.photoDraws[0].args, [video, 0, 0, 2048, 1152], 'Full-bleed display keeps the complete captured image');
  assert.equal(h.photoCalls[0].bitmap.width, 2048);
  assert.equal(h.photoCalls[0].bitmap.height, 1152);

  const retake = h.bridge.retakePhoto(nonce);
  await waitForPhotoPlayback(h, 2);
  assert.equal(still.hidden, false, 'Playback can start before the replacement has delivered its first frame');
  retiredFrame(500, { presentedFrames: 20 });
  assert.equal(still.hidden, false, 'An old frame cannot uncover the preview');
  video.readyState = 1;
  h.advance(40);
  h.emitVideoFrame({ presentedFrames: 1 });
  assert.equal(still.hidden, false, 'Frame notification without current pixels cannot uncover the preview');
  assert.equal(await h.bridge.capturePhoto(nonce), false);

  video.readyState = 2;
  h.advance(40);
  h.emitVideoFrame({ presentedFrames: 2 });
  assert.equal(still.hidden, true, 'First fresh video pixels replace the old still');
  assert.equal(still.width, 1);
  assert.equal(await h.bridge.capturePhoto(nonce), false, 'Showing preview does not skip the shutter focus gate');
  h.advance(150);
  h.emitVideoFrame({ presentedFrames: 3 });
  assert.equal(await retake, true);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.activeLoops, 0);
});

test('restored photo review retires an in-flight reframe and only later returns to camera', async () => {
  const requested = deferred(), allowAcquisition = deferred();
  let requestCount = 0;
  const h = harness({ acquireCamera() {
    if (++requestCount === 2) { requested.resolve(); return allowAcquisition.promise; }
  } });
  const nonce = 'photo-undo-review';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  await h.bridge.capturePhoto(nonce);
  const pending = h.bridge.retakePhoto(nonce);
  await requested.promise;
  assert.equal(h.bridge.holdPhotoReview('old-document'), false);
  assert.equal(h.bridge.holdPhotoReview(nonce), true);
  assert.equal(photoStates(h).at(-1), 'ready');
  allowAcquisition.resolve();
  await pending;
  assert.ok(h.cameraTracks.every(track => track.readyState === 'ended'));
  assert.equal(photoStates(h).at(-1), 'ready', 'The old camera completion cannot overtake the restored review');
  assert.equal(h.messages.filter(message => message.kind === 'scan').length, 1);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.cameraRequests, 3);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.scannerStarts, 0);
  h.bridge.stop();
});

test('photo review can queue one camera reframe while hidden and resumes without live recognition', async () => {
  const h = harness();
  const nonce = 'photo-review-resume';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(photoStates(h).at(-1), 'ready');
  assert.equal(h.cameraRequests, 1);

  h.document.hidden = true;
  h.events.get('visibilitychange')();
  assert.equal(await h.bridge.retakePhoto(nonce), true, 'Review dismissal records intent while the document is hidden');
  assert.equal(await h.bridge.retakePhoto(nonce), true, 'Repeating the intent is harmless');
  assert.equal(h.cameraRequests, 1);
  assert.equal(await h.bridge.capturePhoto(nonce), false, 'Reframe does not trigger the shutter');

  h.document.hidden = false;
  h.events.get('visibilitychange')();
  await finishCameraWork();
  assert.equal(h.cameraRequests, 2);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.photoCalls.length, 1);
  assert.equal(h.scannerStarts, 0);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.cameraRequests, 2, 'The ready preview is left mounted');
  h.bridge.stop();
});

test('photo mode selected while hidden starts its preview on visibility without a second selection', async () => {
  const h = harness();
  const nonce = 'photo-mode-resume';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true });
  const liveStarts = h.scannerStarts;
  h.document.hidden = true;
  h.events.get('visibilitychange')();
  assert.equal(h.bridge.setCaptureMode('photo', nonce), true);
  assert.equal(h.cameraRequests, 1);
  assert.equal(h.activeLoops, 0);
  h.document.hidden = false;
  h.events.get('visibilitychange')();
  await finishCameraWork();
  assert.equal(h.cameraRequests, 2);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.scannerStarts, liveStarts);
  assert.equal(h.photoCalls.length, 0);
  h.bridge.stop();
});

test('photo review dismissed through manual search reframes after the picker exits', async () => {
  const h = harness();
  const nonce = 'photo-picker-resume';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.equal(h.bridge.suspendForManualSearch(nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(h.cameraRequests, 1, 'The suspended picker still owns the screen');
  assert.equal(await h.bridge.resumeAfterManualSearch(nonce), true);
  assert.equal(h.cameraRequests, 2);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.scannerStarts, 0);
  h.bridge.stop();
});

test('a missing or weak photo result leaves capture off and offers a retake without fabricating confidence', async () => {
  for (const result of [photoResult({ count: 0 }), photoResult({ accepted: false, score: 49 })]) {
    const h = harness({ scanPhoto: async () => result });
    await h.bridge.install({ nonce: 'no-photo-match', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
    assert.equal(await h.bridge.capturePhoto('no-photo-match'), true);
    assert.equal(photoStates(h).at(-1), 'noMatch'); assert.equal(h.activeLoops, 0);
    assert.equal(h.messages.some(message => message.kind === 'scan'), false); assert.equal(h.cameraRequests, 1);
    h.bridge.releaseReview(); await finishCameraWork(); assert.equal(h.cameraRequests, 1);
    h.bridge.stop();
  }
  const h = harness({ scanPhoto: async () => photoResult({ accepted: false, score: 64 }) });
  await h.bridge.install({ nonce: 'guess-photo', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  await h.bridge.capturePhoto('guess-photo');
  const guess = h.messages.find(message => message.kind === 'scan');
  assert.equal(guess.accepted, false); assert.equal(guess.confidence, 64);
  h.bridge.stop();
});

test('manual search cancels an in-flight photo, rejects double capture and does not restart capture behind its result', async () => {
  const gate = deferred();
  const h = harness({ scanPhoto: async () => { await gate.promise; return photoResult(); } });
  await h.bridge.install({ nonce: 'photo-manual', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  const capture = h.bridge.capturePhoto('photo-manual'); await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'processing'); assert.equal(h.photoCalls.length, 1);
  assert.equal(await h.bridge.capturePhoto('photo-manual'), false);
  assert.equal(await h.bridge.retakePhoto('photo-manual'), false);
  assert.equal(h.bridge.suspendForManualSearch('photo-manual'), true);
  assert.equal(h.disposed, 1, 'An in-flight image worker is retired when manual entry cancels it');
  gate.resolve(); assert.equal(await capture, false);
  assert.equal(h.messages.some(message => message.kind === 'scan'), false); assert.equal(h.bitmaps[0].closed, true);
  await h.bridge.resumeAfterManualSearch('photo-manual');
  assert.equal(h.cameraRequests, 1); assert.equal(photoStates(h).at(-1), 'failed');
  assert.equal(await h.bridge.retakePhoto('photo-manual'), true); assert.equal(h.cameraRequests, 2);
  assert.equal(h.packOptions.length, 1); assert.equal(h.packSets, 2, 'Only the replacement backend receives a pack copy');
  h.bridge.stop();
});

test('manual entry while framing stops photo capture and restores only its framing preview using the same database', async () => {
  const h = harness();
  await h.bridge.install({ nonce: 'photo-frame', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  h.bridge.suspendForManualSearch('photo-frame');
  assert.equal(h.cameraTracks[0].readyState, 'ended'); assert.equal(h.activeLoops, 0);
  await h.bridge.resumeAfterManualSearch('photo-frame');
  assert.equal(h.cameraRequests, 2); assert.equal(photoStates(h).at(-1), 'framing'); assert.equal(h.packOptions.length, 1);
  await h.bridge.capturePhoto('photo-frame'); h.bridge.suspendForManualSearch('photo-frame');
  await h.bridge.resumeAfterManualSearch('photo-frame');
  assert.equal(h.cameraRequests, 2); assert.equal(photoStates(h).at(-1), 'ready');
  assert.equal(h.disposed, 0, 'An already-finished photo keeps its warm backend during manual entry'); h.bridge.stop();
});

test('switching mode or disposing during bitmap creation closes the abandoned image without sending it to recognition', async () => {
  for (const action of ['live', 'stop']) {
    const gate = deferred(); const h = harness({ createPhotoBitmap: async () => { await gate.promise; } });
    await h.bridge.install({ nonce: 'photo-bitmap', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
    const capture = h.bridge.capturePhoto('photo-bitmap'); await finishCameraWork();
    if (action === 'live') h.bridge.setCaptureMode('live', 'photo-bitmap'); else h.bridge.stop();
    const scans = h.messages.filter(message => message.kind === 'scan').length;
    gate.resolve(); assert.equal(await capture, false); await finishCameraWork();
    assert.equal(h.bitmaps[0].closed, true); assert.equal(h.photoCalls.length, 0);
    assert.equal(h.messages.filter(message => message.kind === 'scan').length, scans);
    if (action === 'live') { assert.equal(h.activeLoops, 1); assert.equal(h.packOptions.length, 1); h.bridge.stop(); }
  }
});

test('critical heat and background cancel an in-flight still and cannot auto-restart its camera on recovery', async () => {
  for (const action of ['cooling', 'background']) {
    const gate = deferred(); const h = harness({ scanPhoto: async () => { await gate.promise; return photoResult(); } });
    await h.bridge.install({ nonce: 'photo-pressure', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
    const capture = h.bridge.capturePhoto('photo-pressure'); await finishCameraWork();
    h.bridge.setResourceMode(action === 'cooling' ? 'cooling' : 'normal', 'photo-pressure', action !== 'background');
    assert.equal(h.disposed, 1, 'Critical heat or backgrounding retires active photo processing');
    gate.resolve(); assert.equal(await capture, false);
    h.bridge.setResourceMode('reduced', 'photo-pressure', true); await finishCameraWork();
    assert.equal(h.messages.some(message => message.kind === 'scan'), false); assert.equal(h.cameraRequests, 1);
    assert.equal(photoStates(h).at(-1), 'failed');
    assert.equal(await h.bridge.retakePhoto('photo-pressure'), true); assert.equal(h.cameraRequests, 2);
    assert.equal(h.cameraTracks[1].fps, 10); assert.equal(h.activeLoops, 0); h.bridge.stop();
  }
});

test('a restored photo result initializes its backend without camera acquisition until explicit retake', async () => {
  for (const state of ['ready', 'noMatch', 'failed']) {
    const h = harness();
    await h.bridge.install({ nonce: 'photo-restored', game: 'tcgp:3', autoStart: true, captureMode: 'photo', photoReviewState: state });
    assert.equal(h.cameraRequests, 0); assert.equal(photoStates(h).at(-1), state); assert.equal(h.activeLoops, 0);
    h.bridge.releaseReview('p:123'); await finishCameraWork(); assert.equal(h.cameraRequests, 0);
    assert.equal(await h.bridge.retakePhoto('photo-restored'), true);
    assert.equal(h.cameraRequests, 1); assert.equal(h.packOptions.length, 1); assert.equal(h.activeLoops, 0); h.bridge.stop();
  }
});

test('photo errors are fixed messages, release bounded bitmaps and leave a retryable camera-off state', async () => {
  const h = harness({ scanPhoto: async () => { throw new Error('PRIVATE_IMAGE_CONTENT'); } });
  await h.bridge.install({ nonce: 'photo-failure', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(await h.bridge.capturePhoto('photo-failure'), true);
  assert.equal(photoStates(h).at(-1), 'failed'); assert.equal(h.bitmaps[0].closed, true);
  assert.equal(h.cameraTracks[0].readyState, 'ended'); assert.equal(JSON.stringify(h.messages).includes('PRIVATE_IMAGE_CONTENT'), false);
  assert.equal(h.bridge.setCaptureMode('bad', 'photo-failure'), false);
  assert.equal(h.bridge.setCaptureMode('live', 'stale'), false);
  assert.equal(await h.bridge.retakePhoto('photo-failure'), true);
  assert.equal(h.packOptions.length, 1); assert.equal(h.disposed, 0); h.bridge.stop();
});

const deliveryEvents = h => h.messages.filter(message => message.event === 'camera_delivery');

test('camera delivery aggregates compositor frame-counter deltas without confusing the requested camera rate', async () => {
  const h = harness({ videoFrameCallbacks: true, cameraSettings: () => ({ frameRate: 10 }) });
  await h.bridge.install({ nonce: 'delivery', game: 'tcgp:3', autoStart: true });
  assert.equal(h.videoFrames.size, 1); assert.equal(deliveryEvents(h).length, 0);
  h.emitVideoFrame({ presentedFrames: 10 });
  h.advance(5000); h.emitVideoFrame({ presentedFrames: 310 });
  assert.equal(deliveryEvents(h).length, 0, 'Frame callbacks retain counters only, never write per-frame logs');
  h.flushTimers();
  let event = deliveryEvents(h).at(-1);
  assert.equal(event.deliveryState, 'measured'); assert.equal(event.captureMode, 'live');
  assert.equal(event.deliveredFrames, 300); assert.equal(event.frameWindowMS, 5000);
  assert.equal(event.deliveredFPS, 60); assert.equal(event.windowMS, 5000); assert.equal(event.cameraOnMS, 5000);
  assert.equal(h.photoDraws.length, 0, 'Measuring frames must not copy or process images');
  h.advance(5000); h.emitVideoFrame({ presentedFrames: 460 }); h.flushTimers();
  event = deliveryEvents(h).at(-1);
  assert.equal(event.deliveredFrames, 150); assert.equal(event.frameWindowMS, 5000); assert.equal(event.deliveredFPS, 30);
  h.advance(1000); h.emitVideoFrame({ presentedFrames: 520 }); h.bridge.stop();
  event = deliveryEvents(h).at(-1);
  assert.equal(event.windowMS, 1000); assert.equal(event.cameraOnMS, 1000); assert.equal(event.deliveredFrames, 60);
  assert.equal(deliveryEvents(h).reduce((sum, row) => sum + row.cameraOnMS, 0), 11000);
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
});

test('unsupported or unavailable delivery counters keep camera-on timing without inventing a measured preview rate', async () => {
  const h = harness({ cameraSettings: () => ({ frameRate: 120 }) });
  await h.bridge.install({ nonce: 'no-delivery-counter', game: 'tcgp:3', autoStart: true });
  h.advance(5000); h.flushTimers();
  const event = deliveryEvents(h).at(-1);
  assert.equal(event.deliveryState, 'unavailable'); assert.equal(event.cameraOnMS, 5000);
  for (const field of ['deliveredFrames', 'frameWindowMS', 'deliveredFPS']) assert.equal(Object.hasOwn(event, field), false);
  h.bridge.stop();

  const malformed = harness({ videoFrameCallbacks: true });
  await malformed.bridge.install({ nonce: 'invalid-delivery-counter', game: 'tcgp:3', autoStart: true });
  malformed.emitVideoFrame({ presentedFrames: NaN, deviceId: 'PRIVATE_CAMERA' });
  malformed.advance(5000); malformed.flushTimers();
  assert.equal(deliveryEvents(malformed).at(-1).deliveryState, 'unavailable');
  assert.equal(JSON.stringify(deliveryEvents(malformed)).includes('PRIVATE_CAMERA'), false);
  malformed.emitVideoFrame({ presentedFrames: 100 });
  malformed.advance(5000); malformed.emitVideoFrame({ presentedFrames: 250 }); malformed.flushTimers();
  assert.equal(deliveryEvents(malformed).at(-1).deliveredFPS, 30);
  malformed.bridge.stop();
});

test('photo framing delivery stops at capture and a stale callback cannot add camera-off dwell or enter a later stream', async () => {
  const h = harness({ videoFrameCallbacks: true });
  const startup = h.bridge.install({ nonce: 'photo-delivery', game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  await waitForPhotoPlayback(h);
  h.advance(500); h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.5 });
  h.advance(2000); h.emitVideoFrame({ presentedFrames: 61, mediaTime: 2.5 });
  await startup;
  await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'framing');
  const stale = [...h.videoFrames.values()][0];
  assert.equal(await h.bridge.capturePhoto('photo-delivery'), true);
  const first = deliveryEvents(h).at(-1);
  assert.equal(first.captureMode, 'photo'); assert.equal(first.cameraOnMS, 2500);
  assert.equal(first.deliveredFrames, 60); assert.equal(first.frameWindowMS, 2000);
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  const events = deliveryEvents(h).length;
  h.advance(30000); stale(0, { presentedFrames: 999999 });
  assert.equal(deliveryEvents(h).length, events); assert.equal(h.videoFrames.size, 0);
  const retake = h.bridge.retakePhoto('photo-delivery');
  await waitForPhotoPlayback(h, 2);
  h.advance(500); h.emitVideoFrame({ presentedFrames: 1001, mediaTime: 0.5 });
  h.advance(1000); h.emitVideoFrame({ presentedFrames: 1031, mediaTime: 1.5 });
  assert.equal(await retake, true);
  await finishCameraWork();
  assert.equal(photoStates(h).at(-1), 'framing');
  h.bridge.stop();
  assert.equal(deliveryEvents(h).at(-1).deliveredFrames, 30);
  assert.equal(deliveryEvents(h).at(-1).cameraOnMS, 1500);
  assert.equal(deliveryEvents(h).reduce((sum, row) => sum + row.cameraOnMS, 0), 4000);
});

test('counter rollback and thermal/background teardown reset delivery observations and fence old timer callbacks', async () => {
  const h = harness({ videoFrameCallbacks: true });
  await h.bridge.install({ nonce: 'delivery-teardown', game: 'tcgp:3', autoStart: true });
  h.emitVideoFrame({ presentedFrames: 1000 }); h.advance(1000); h.emitVideoFrame({ presentedFrames: 4 });
  h.advance(4000); h.flushTimers();
  assert.equal(deliveryEvents(h).at(-1).deliveryState, 'pending');
  assert.equal(Object.hasOwn(deliveryEvents(h).at(-1), 'deliveredFPS'), false);
  h.advance(1000); h.emitVideoFrame({ presentedFrames: 34 });
  const staleFrame = [...h.videoFrames.values()][0], staleTimer = [...h.timers.values()][0].fn;
  h.bridge.setResourceMode('cooling', 'delivery-teardown');
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  const count = deliveryEvents(h).length;
  h.advance(60000); staleFrame(0, { presentedFrames: 999 }); staleTimer();
  assert.equal(deliveryEvents(h).length, count); assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  h.bridge.setResourceMode('reduced', 'delivery-teardown'); await waitForCameraReady(h, 2);
  h.emitVideoFrame({ presentedFrames: 1 }); h.advance(1000); h.emitVideoFrame({ presentedFrames: 11 });
  h.document.hidden = true; h.events.get('visibilitychange')();
  assert.equal(deliveryEvents(h).at(-1).cameraOnMS, 1000);
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  h.bridge.stop();
});

test('delivery measurement without a monotonic clock reports unavailable rather than substituting wall time', async () => {
  const h = harness({ videoFrameCallbacks: true, monotonicClock: false });
  await h.bridge.install({ nonce: 'no-monotonic-delivery', game: 'tcgp:3', autoStart: true });
  const event = deliveryEvents(h).at(-1);
  assert.equal(event.deliveryState, 'unavailable'); assert.equal(event.captureMode, 'live');
  for (const field of ['windowMS', 'cameraOnMS', 'frameWindowMS', 'deliveredFPS', 'deliveredFrames']) {
    assert.equal(Object.hasOwn(event, field), false);
  }
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  h.bridge.stop();
});

test('delivery diagnostic opt-out cancels observers without a final log and re-enable starts a fresh current-stream window', async () => {
  const h = harness({ videoFrameCallbacks: true });
  await h.bridge.install({ nonce: 'delivery-optout', game: 'tcgp:3', autoStart: true, diagnosticsEnabled: false });
  assert.equal(h.cameraRequests, 1); assert.equal(h.activeLoops, 1);
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0); assert.equal(deliveryEvents(h).length, 0);
  h.advance(5000);
  assert.equal(h.bridge.setDeliveryDiagnostics(true, 'old-document'), false);
  assert.equal(h.bridge.setDeliveryDiagnostics('true', 'delivery-optout'), false);
  assert.equal(h.videoFrames.size, 0);
  assert.equal(h.bridge.setDeliveryDiagnostics(true, 'delivery-optout'), true);
  h.emitVideoFrame({ presentedFrames: 200 });
  h.advance(5000); h.emitVideoFrame({ presentedFrames: 350 }); h.flushTimers();
  assert.equal(deliveryEvents(h).at(-1).cameraOnMS, 5000);
  assert.equal(deliveryEvents(h).at(-1).deliveredFPS, 30);
  const staleFrame = [...h.videoFrames.values()][0], staleTimer = [...h.timers.values()][0].fn;
  const count = deliveryEvents(h).length;
  h.advance(1000);
  assert.equal(h.bridge.setDeliveryDiagnostics(false, 'delivery-optout'), true);
  assert.equal(deliveryEvents(h).length, count, 'Disable must discard, not flush, its partial window');
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  h.advance(60000); staleFrame(0, { presentedFrames: 9999 }); staleTimer();
  assert.equal(deliveryEvents(h).length, count); assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  assert.equal(h.bridge.setDeliveryDiagnostics(true, 'delivery-optout'), true);
  h.emitVideoFrame({ presentedFrames: 12000 });
  h.advance(1000); h.emitVideoFrame({ presentedFrames: 12030 }); h.bridge.stop();
  assert.equal(deliveryEvents(h).at(-1).cameraOnMS, 1000);
  assert.equal(deliveryEvents(h).at(-1).deliveredFrames, 30);
  assert.equal(deliveryEvents(h).reduce((sum, row) => sum + row.cameraOnMS, 0), 6000);
  assert.equal(h.bridge.setDeliveryDiagnostics(true, 'delivery-optout'), false);
  assert.equal(h.cameraRequests, 1, 'Changing diagnostic preference must not restart capture or recognition');
});

test('re-enabling delivery diagnostics while photo capture is off never opens the camera or records its idle dwell', async () => {
  const h = harness({ videoFrameCallbacks: true });
  const startup = h.bridge.install({ nonce: 'photo-optout', game: 'tcgp:3', autoStart: true, captureMode: 'photo', diagnosticsEnabled: false });
  await waitForPhotoPlayback(h);
  h.advance(35); h.emitVideoFrame({ presentedFrames: 1, mediaTime: 0.035 });
  h.advance(220); h.emitVideoFrame({ presentedFrames: 7, mediaTime: 0.255 });
  await startup;
  await finishCameraWork();
  assert.equal(await h.bridge.capturePhoto('photo-optout'), true);
  assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  h.advance(30000);
  assert.equal(h.bridge.setDeliveryDiagnostics(true, 'photo-optout'), true);
  assert.equal(h.cameraRequests, 1); assert.equal(h.videoFrames.size, 0); assert.equal(h.timers.size, 0);
  assert.equal(deliveryEvents(h).length, 0);
  const retake = h.bridge.retakePhoto('photo-optout');
  await waitForPhotoPlayback(h, 2);
  h.emitVideoFrame({ presentedFrames: 5, mediaTime: 0 });
  h.advance(1000); h.emitVideoFrame({ presentedFrames: 35, mediaTime: 1 });
  assert.equal(await retake, true);
  await finishCameraWork();
  assert.equal(h.cameraRequests, 2); assert.equal(h.videoFrames.size, 1);
  h.bridge.stop();
  assert.equal(deliveryEvents(h).at(-1).cameraOnMS, 1000);
  assert.equal(deliveryEvents(h).at(-1).deliveredFPS, 30);
});

const reviewTick = () => new Promise(resolve => setImmediate(resolve));
const reviewView = () => ({
  ref: tuple(), accepted: true, confidence: 96, thumb: 'data:image/jpeg;base64,YQ==',
  cands: [{ tuple: tuple(124, [{ id: 15, label: 'Holofoil', nm: 29, primary: true }]), confidence: 84 }]
});

test('review diagnostics report each decision once without private content and respect opting out', async t => {
  for (const diagnosticsEnabled of [true, false]) {
    const h = harness({ recommend: input => {
      const vote = { plugin: 'collector', decision: 'suggested', elapsedMS: 39, candidateIndex: 1, text: 'PRIVATE' };
      input.onDiagnostic?.({ ...vote, plugin: 'PRIVATE' });
      input.onDiagnostic?.({ ...vote, decision: 'PRIVATE' });
      input.onDiagnostic?.({ ...vote, candidateIndex: 99 });
      input.onDiagnostic?.(vote);
      input.onDiagnostic?.(vote);
      return 'p:124';
    }});
    t.after(() => h.bridge.stop());
    await h.bridge.install({ nonce: 'n', game: 'tcgp:3', autoStart: true, diagnosticsEnabled });
    settle(h, reviewView());
    await reviewTick();
    const events = h.messages.filter(m => ['recognition_plugin', 'recognition_review'].includes(m.event));
    assert.equal(h.messages.find(m => m.kind === 'scan').candidates[0].ref, 'p:124');
    assert.equal(events.length, diagnosticsEnabled ? 2 : 0);
    if (!diagnosticsEnabled) continue;
    assert.deepEqual({ ...events[0] }, {
      nonce: 'n', kind: 'diagnostic', event: 'recognition_plugin', captureMode: 'live',
      plugin: 'collector', decision: 'suggested', elapsedMS: 39, candidateIndex: 1
    });
    assert.equal(events[1].decision, 'promoted');
    assert.equal(events[1].candidateIndex, 1);
    assert.ok(Number.isInteger(events[1].elapsedMS));
    assert.doesNotMatch(JSON.stringify(events), /PRIVATE|p:12|base64/);
  }
});

test('live review plugins use the refreshed crop and keep the correct product, confidence, and removal guard', async t => {
  const calls = [];
  const h = harness({ recommend: async input => {
    calls.push([input.mode, input.thumb, await input.getArtwork('p:124'), await input.readCollector('crop')]);
    return 'p:124';
  }});
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce: 'check', game: 'tcgp:3', autoStart: true });
  h.scannerOptions.onShow(reviewView());
  h.advance(400);
  h.scannerOptions.onShow({ same: true, accepted: true, confidence: 98, thumb: 'data:image/jpeg;base64,Yg==' });
  h.advance(400);
  h.scannerOptions.onShow({ same: true, accepted: true, confidence: 97 });
  await reviewTick();
  assert.deepEqual(clean(calls), [['live', 'data:image/jpeg;base64,Yg==', {nonce:'check',ref:'p:124'}, {nonce:'check',jpeg:'crop'}]]);
  const scan = h.messages.find(m => m.kind === 'scan');
  assert.deepEqual(scan.candidates.map(c => c.ref), ['p:124','p:123']);
  assert.equal(scan.candidates[0].skuID, '15');
  assert.equal(scan.candidates[0].marketPrice, 29);
  assert.equal(scan.confidence, 84);
  assert.equal(scan.accepted, false);
  assert.equal(scan.candidates[0].requiresPrintingSelection, true);
  assert.equal(scan.capturedImageBase64, 'Yg==');
  h.bridge.releaseReview('p:124');
  settle(h, reviewView());
  await reviewTick();
  assert.equal(calls.length, 1, 'the original hash still identifies this physical card');
  removeObservedCard(h);
  settle(h, reviewView());
  await reviewTick();
  assert.equal(calls.length, 2);
});

test('a stalled optional plugin falls back to the original settled live result exactly once', async t => {
  const late = deferred();
  const h = harness({ recommend: () => late.promise });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce:'n', game:'tcgp:3', autoStart:true });
  settle(h, reviewView());
  await reviewTick();
  h.flushTimers();
  await reviewTick();
  late.resolve('p:124');
  await reviewTick();
  const scans = h.messages.filter(m => m.kind === 'scan');
  assert.deepEqual(scans.map(m=>m.candidates[0].ref), ['p:123']);
  assert.equal(scans[0].accepted, true);
  assert.deepEqual(h.messages.filter(m => m.event === 'recognition_review').map(m => m.decision), ['timeout']);
});

test('manual search cancels a pending live suggestion and suppresses stale results', async t => {
  let signal;
  const late = deferred();
  const h = harness({ recommend: input => { signal = input.signal; return late.promise; } });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce:'n', game:'tcgp:3', autoStart:true });
  settle(h, reviewView());
  await reviewTick();
  assert.ok(h.bridge.suspendForManualSearch('n'));
  assert.ok(signal.aborted);
  late.resolve('p:124');
  await reviewTick();
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.deepEqual(h.messages.filter(m => m.event === 'recognition_review').map(m => m.decision), ['cancelled']);
  await h.bridge.resumeAfterManualSearch('n');
  assert.equal(h.activeLoops, 1);
});

test('photo review uses the captured still and can only promote an existing candidate', async t => {
  for (const suggestion of ['p:124', 'p:999']) {
    let input;
    const h = harness({ recommend: context => { input = context; return suggestion; } });
    t.after(() => h.bridge.stop());
    await h.bridge.install({ nonce:'n', game:'tcgp:3', autoStart:true, captureMode:'photo' });
    assert.ok(await h.bridge.capturePhoto('n'));
    const scan = h.messages.find(m => m.kind === 'scan');
    assert.equal(input.mode, 'photo');
    assert.ok(input.photo.source.width > 0);
    assert.equal(scan.candidates[0].ref, suggestion === 'p:124' ? suggestion : 'p:123');
    assert.equal(scan.candidates.length, 5);
    assert.equal(scan.accepted, suggestion !== 'p:124');
  }
});

test('Live and close-match review wait for verified pixels and use that same frame for the tag', async t => {
  for (const tentative of [false, true]) {
    const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
    t.after(() => h.bridge.stop());
    await h.bridge.install({ nonce: 'fresh', game: 'tcgp:3', autoStart: true, priceTagCaptureEnabled: true });
    const loop = h.scannerOptions, source = { width: 1200, height: 1200 };
    const reviewFrame = { source, quad: [[300, 200], [870, 200], [870, 950], [300, 950]], w: 1200, h: 1200 };
    assert.equal(loop.verifyLiveCapture, true);
    let calls = 0;
    const prepareReview = () => ++calls === 1 ? null : { thumb: 'data:image/jpeg;base64,ZnJlc2g=', reviewFrame };
    const observe = () => tentative ? observeNearTie(h, [0, 1], { prepareReview, thumbnail: () => assert.fail('stale thumbnail') }) :
      loop.onShow({ ref: tuple(), confidence: 96, accepted: true, thumb: 'data:image/jpeg;base64,b2xk' }, {}, prepareReview);
    observe(); h.advance(450); observe();
    assert.equal(calls, 0);
    h.advance(450); observe();
    assert.equal(calls, 1);
    assert.equal(h.messages.some(m => m.kind === 'scan'), false);
    assert.equal(h.photoDraws.length, 0);
    h.advance(300); observe();
    const scan = h.messages.find(m => m.kind === 'scan');
    assert.equal(scan.capturedImageBase64, 'ZnJlc2g=');
    assert.equal(scan.priceTagImageBase64, '/9j/2Q==');
    assert.equal(h.photoDraws[0].args[0], source);
    assert.equal(h.activeLoops, 0);
  }
});

test('a delayed backend absence cannot re-arm the same saved card', async t => {
  const h = harness();
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce: 'delayed', game: 'tcgp:3', autoStart: true });
  const card = { ref: tuple(), confidence: 96, accepted: true };
  settle(h, card);
  h.bridge.releaseReview('p:123');
  for (let i = 0; i < 2; i++) {
    h.advance(350);
    h.scannerOptions.onStats({ evidenceCurrent: false, diagnostics: { solid: false } });
  }
  settle(h, card);
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 1);
  removeObservedCard(h);
  settle(h, card);
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 2);
});

function binderPocket(index, score = 96) {
  const x = (index % 5) * 200, y = Math.floor(index / 5) * 250;
  const card = photoResult({ score, accepted: score >= 90 }).cards[0];
  return { ...card, quad: [[x, y], [x + 180, y], [x + 180, y + 240], [x, y + 240]] };
}

test('Binder Scan returns one ordered page, preserves identical cards and re-arms normal Photo Scan', async t => {
  const nonce = 'binder';
  const h = harness({ scanPhoto: (_, { maxCards }) => maxCards === 1 ? photoResult() :
    { w: 1000, h: 1000, cards: [{ ...binderPocket(0), thumb: { jpeg: 'data:image/jpeg;base64,/9j/AA==' } },
      binderPocket(1, 48), { ...binderPocket(2, 75), thumb: { jpeg: 'data:image/png;base64,abc=' } }, { ...binderPocket(3), quad: null }] } });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
  assert.equal(await h.bridge.captureBinderPage('stale'), false);
  const page = await h.bridge.captureBinderPage(nonce);
  assert.equal(page.kind, 'binderPage');
  assert.equal(page.nonce, nonce);
  assert.equal(page.cards.length, 2);
  assert.equal(page.cards[0].capturedImageBase64, '/9j/AA==');
  assert.equal(page.cards[1].capturedImageBase64, '/9j/2Q==');
  for (const card of page.cards) {
    assert.equal(card.nonce, nonce);
    assert.equal(card.candidates[0].ref, 'p:123');
    assert.equal(card.candidates[0].requiresPrintingSelection, true);
    assert.equal(card.candidates.length, 5);
    assert.equal(card.priceTagImageBase64, undefined);
  }
  assert.equal(page.cards[1].accepted, false);
  assert.deepEqual(clean(page.cards[1].quad), binderPocket(2).quad, 'filtered candidates keep their own positions');
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.equal(h.photoCalls[0].tracksStopped, true);
  assert.equal(h.bitmaps[0].closed, true);
  assert.equal(await h.bridge.captureBinderPage(nonce), false);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(await h.bridge.capturePhoto(nonce), true);
  assert.deepEqual(h.photoCalls.map(c => c.options.maxCards), [20, 1]);
  assert.equal(h.messages.filter(m => m.kind === 'scan').length, 1);
});

test('Binder inventory can skip tags for one local page and still read the next single photo', async t => {
  const nonce = 'binder-inventory';
  const h = harness({
    canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==',
    scanPhoto: (_, { maxCards }) => {
      if (maxCards > 1) return { w: 1000, h: 1000, cards: [binderPocket(0), binderPocket(1)] };
      const result = photoResult();
      result.cards[0].quad = [[225, 140], [1010, 140], [1010, 915], [225, 915]];
      return { ...result, w: 1920, h: 1080 };
    }
  });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', priceTagCaptureEnabled: true });
  assert.equal(await h.bridge.captureBinderPage('stale', true), false);
  for (const flag of [undefined, false, 1, 'true']) assert.equal(await h.bridge.captureBinderPage(nonce, flag), false);
  assert.equal(h.bridge.prepareHostedPhoto(nonce, true, false), false);
  assert.equal(h.photoCalls.length, 0);

  const page = await h.bridge.captureBinderPage(nonce, true);
  assert.equal(page.kind, 'binderPage');
  assert.equal(page.cards.length, 2);
  assert.ok(page.cards.every(card => card.capturedImageBase64 && !('priceTagImageBase64' in card)));
  assert.equal(h.photoDraws.length, 2, 'One freeze, one bounded overview and no sticker crop');
  assert.equal(h.photoDraws.filter(d => d.args[0].tag === 'video').length, 1);
  assert.equal(h.photoDraws[1].args.length, 5, 'the overview uses the entire frozen canvas');
  assert.equal(h.photoDraws[1].args[3], 1024);
  assert.equal(page.preview, '/9j/2Q==');
  assert.deepEqual([page.w, page.h], [1000, 1000]);
  assert.deepEqual(clean(page.cards.map(card => card.quad)), [binderPocket(0).quad, binderPocket(1).quad]);
  assert.ok(page.cards.every(card => card.preview === undefined));
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.equal(h.bridge.prepareHostedPhoto(nonce, true, true), false);

  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(await h.bridge.captureBinderPage(nonce), false, 'Each page requires a new opt-in');
  assert.equal(await h.bridge.capturePhoto(nonce, true), true);
  assert.deepEqual(h.photoCalls.map(call => call.options.maxCards), [20, 1]);
  const single = h.messages.find(m => m.kind === 'scan');
  assert.equal(single.priceTagImageBase64, '/9j/2Q==');
  assert.equal(single.capturedImageBase64, undefined);
});

test('Binder inventory pages cannot be reused for upload or delivered after interruption', async t => {
  const nonce = 'binder-local-only', pending = deferred();
  const result = { w: 1000, h: 1000, cards: [binderPocket(0)] };
  let call = 0;
  const h = harness({ scanPhoto: () => call++ === 0 ? result : pending.promise });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', priceTagCaptureEnabled: true });
  assert.equal((await h.bridge.captureBinderPage(nonce, true)).cards.length, 1);
  assert.equal(h.bridge.setPriceTagCapture(false, nonce), true);
  assert.equal(h.bridge.prepareHostedPhoto(nonce, true, true), false, 'Turning tags off cannot expose an earlier page');
  assert.equal(h.bridge.setPriceTagCapture(true, nonce), true);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  const inflight = h.bridge.captureBinderPage(nonce, true);
  await finishCameraWork();
  assert.equal(call, 2);
  assert.equal(await h.bridge.captureBinderPage(nonce, true), false);
  h.bridge.setResourceMode('cooling', nonce, true);
  pending.resolve(result);
  assert.equal(await inflight, false);
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.ok(h.bitmaps.every(bitmap => bitmap.closed));
});

test('Binder Scan respects the tag switch, card cap and interrupted page ownership', async t => {
  const nonce = 'page', pending = deferred();
  const result = { w: 1000, h: 1000, cards: Array.from({ length: 22 }, (_, i) => binderPocket(i)) };
  let call = 0;
  const h = harness({ scanPhoto: () => [result, null, pending.promise][call++] });
  t.after(() => h.bridge.stop());
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', priceTagCaptureEnabled: true });
  assert.equal(await h.bridge.captureBinderPage(nonce), false);
  assert.equal(call, 0);
  h.bridge.setPriceTagCapture(false, nonce);
  assert.equal((await h.bridge.captureBinderPage(nonce)).cards.length, 20);
  await h.bridge.retakePhoto(nonce);
  assert.equal((await h.bridge.captureBinderPage(nonce)).cards.length, 0);
  assert.equal(photoStates(h).includes('noMatch'), false);
  await h.bridge.retakePhoto(nonce);
  const inflight = h.bridge.captureBinderPage(nonce);
  await finishCameraWork();
  assert.equal(call, 3);
  h.bridge.setResourceMode('cooling', nonce, true);
  pending.resolve(result);
  assert.equal(await inflight, false);
  assert.equal(h.messages.some(m => m.kind === 'scan'), false);
  assert.equal(h.bitmaps.every(b => b.closed), true);
});

test('an explicit hosted shutter prepares a bounded single or Binder JPEG without matching or delivering a scan', async t => {
  for (const binder of [false, true]) {
    await t.test(binder ? 'binder' : 'single', async t => {
      const sizes = [];
      const h = harness({ videoSize: [4032, 3024], canvasJPEG(type, quality) {
        sizes.push([this.width, this.height, type, quality]);
        return 'data:image/jpeg;base64,/9j/2Q==';
      } });
      t.after(() => h.bridge.stop());
      const nonce = 'hosted-local-preview';
      await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
      assert.equal(h.bridge.prepareHostedPhoto('old-page', binder, false), false);
      assert.equal(h.bridge.prepareHostedPhoto(nonce, 'binder', false), false);
      assert.equal(h.bridge.prepareHostedPhoto(nonce, binder, true), false, 'reuse never takes another photograph');
      assert.equal(h.photoDraws.length, 0);
      const reply = h.bridge.prepareHostedPhoto(nonce, binder, false);
      assert.deepEqual(clean(reply), { kind: 'hostedPhoto', nonce, binder, jpeg: '/9j/2Q==' });
      assert.deepEqual(sizes, [binder ? [2048, 1536, 'image/jpeg', 0.87] : [1600, 1200, 'image/jpeg', 0.87]]);
      assert.equal(h.photoDraws.length, 1);
      assert.equal(h.photoDraws[0].args[0].tag, 'video');
      assert.equal(h.photoDraws[0].tracksLive, true, 'freeze before closing the camera');
      assert.ok(h.cameraTracks.every(track => track.readyState === 'ended'));
      assert.deepEqual(h.photoCalls, []);
      assert.equal(h.messages.some(m => m.kind === 'scan'), false);
      assert.equal(h.bridge.prepareHostedPhoto(nonce, binder, false), false, 'one capture per preview');
      assert.equal(h.bridge.prepareHostedPhoto(nonce, binder, true), false, 'hosted still is not a Hybrid local result');
      assert.equal(await h.bridge.retakePhoto(nonce), true);
      assert.equal(h.cameraRequests, 2);
    });
  }
});

test('Hybrid reuses the exact local still in ready and no-match states without opening the camera', async t => {
  for (const state of ['single match', 'single no match', 'binder no match']) {
    await t.test(state, async t => {
      const binder = state.startsWith('binder');
      const h = harness({ scanPhoto: () => photoResult({ count: state === 'single match' ? 1 : 0 }),
        canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
      t.after(() => h.bridge.stop());
      const nonce = 'hybrid-local-preview';
      await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
      if (binder) assert.deepEqual(clean((await h.bridge.captureBinderPage(nonce)).cards), []);
      else assert.equal(await h.bridge.capturePhoto(nonce, true), true);
      const scans = h.messages.filter(m => m.kind === 'scan');
      assert.equal(scans.length, state === 'single match' ? 1 : 0);
      if (scans.length) assert.equal(scans[0].capturedImageBase64, '/9j/2Q==');
      const oldCount = h.messages.length;
      const frozenContainer = h.photoDraws[0].args[0];
      assert.equal(frozenContainer.tag, 'video');
      assert.equal(h.bridge.prepareHostedPhoto(nonce, !binder, true), false, 'Binder and a single still cannot be confused');
      const reply = h.bridge.prepareHostedPhoto(nonce, binder, true);
      assert.deepEqual(clean(reply), { kind: 'hostedPhoto', nonce, binder, jpeg: '/9j/2Q==' });
      assert.equal(h.messages.length, oldCount, 'local result and photo state remain unchanged');
      assert.equal(h.cameraRequests, 1);
      assert.equal(h.photoDraws.filter(d => d.args[0].tag === 'video').length, 1);
      assert.equal(h.photoCalls.length, 1);
      await h.bridge.retakePhoto(nonce);
      assert.equal(h.bridge.prepareHostedPhoto(nonce, binder, true), false, 'a new preview cannot reuse the old still');
    });
  }
});

test('hosted preparation rejects invalid bytes and local stills retired by privacy or lifecycle changes', async t => {
  for (const action of ['oversize', 'wrong format', 'price tags', 'background', 'cooling', 'manual search']) {
    await t.test(action, async t => {
      const h = harness({
        canvasJPEG: () => action === 'oversize' ? 'data:image/jpeg;base64,' + 'a'.repeat(800_001)
          : action === 'wrong format' ? 'data:image/png;base64,YWJj' : 'data:image/jpeg;base64,/9j/2Q==',
        scanPhoto: () => photoResult({ count: 0 }),
      });
      t.after(() => h.bridge.stop());
      const nonce = 'invalid-hosted';
      await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo' });
      if (action === 'oversize' || action === 'wrong format') {
        assert.equal(h.bridge.prepareHostedPhoto(nonce, false, false), false);
        assert.ok(h.cameraTracks.every(track => track.readyState === 'ended'));
        assert.equal(h.photoCalls.length, 0);
        assert.equal(await h.bridge.retakePhoto(nonce), true);
        return;
      }
      await h.bridge.capturePhoto(nonce);
      if (action === 'price tags') {
        assert.equal(h.bridge.setPriceTagCapture(true, nonce), true);
        assert.equal(h.bridge.prepareHostedPhoto(nonce, false, true), false);
        assert.equal(h.bridge.setPriceTagCapture(false, nonce), true);
      } else if (action === 'background') {
        h.document.hidden = true; h.events.get('visibilitychange')();
      } else if (action === 'cooling') h.bridge.setResourceMode('cooling', nonce, true);
      else h.bridge.suspendForManualSearch(nonce);
      assert.equal(h.bridge.prepareHostedPhoto(nonce, false, true), false);
      assert.equal(h.cameraRequests, 1);
    });
  }
});

test('a refused hosted shutter can re-acknowledge the existing preview without reopening the camera', async t => {
  const h = harness({ canvasJPEG: () => 'data:image/jpeg;base64,/9j/2Q==' });
  t.after(() => h.bridge.stop());
  const nonce = 'hosted-disabled-by-tags';
  await h.bridge.install({ nonce, game: 'tcgp:3', autoStart: true, captureMode: 'photo', priceTagCaptureEnabled: true });
  assert.equal(h.bridge.prepareHostedPhoto(nonce, false, false), false);
  assert.equal(h.photoDraws.length, 0);
  assert.equal(await h.bridge.retakePhoto(nonce), true);
  assert.equal(photoStates(h).at(-1), 'framing');
  assert.equal(h.cameraRequests, 1);
  assert.equal(h.cameraTracks[0].readyState, 'live');
});
