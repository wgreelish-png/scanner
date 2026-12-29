const { test } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');

const variantModule = import(pathToFileURL(path.resolve(__dirname,
  '../../CardShowScanner/Resources/ScannerRuntime/features/variants.js')));
const WIDTH = 200;
const HEIGHT = 280;
const PLAIN = 'p:10001';
const STAMPED = 'p:10002';

function cardArtwork(stamp) {
  const rgba = new Uint8ClampedArray(WIDTH * HEIGHT * 4);
  for (let y = 0; y < HEIGHT; y++) {
    for (let x = 0; x < WIDTH; x++) {
      const i = (y * WIDTH + x) * 4;
      const texture = 100 + 25 * Math.sin(x * 0.27) + 25 * Math.cos(y * 0.33) + 10 * Math.sin((x + y) * 0.56);
      const emblem = stamp && x >= stamp.left && x < stamp.right && y >= stamp.top && y < stamp.bottom
        && ((x >>> 2) + (y >>> 2)) % 2 === 0;
      rgba[i] = emblem ? 248 : texture + 16;
      rgba[i + 1] = emblem ? 238 : texture;
      rgba[i + 2] = emblem ? 220 : texture + 25;
      rgba[i + 3] = 255;
    }
  }
  return rgba;
}

function jpegURL(marker) {
  // Valid SOF header for the module's size checks. The test supplies synthetic
  // decoded pixels in place of the browser's JPEG decoder and canvas.
  const jpeg = Buffer.from([
    0xff, 0xd8, 0xff, 0xe0, 0, 3, marker,
    0xff, 0xc0, 0, 17, 8, 1, 24, 0, 200, 3, 1, 17, 0, 2, 17, 0, 3, 17, 0, 0xff, 0xd9,
  ]);
  return 'data:image/jpeg;base64,' + jpeg.toString('base64');
}

function browser(t, images) {
  const image = globalThis.Image;
  const document = globalThis.document;
  t.after(() => { globalThis.Image = image; globalThis.document = document; });
  globalThis.Image = class {
    set src(url) {
      if (!url) return;
      this.data = images.get(url);
      this.naturalWidth = WIDTH;
      this.naturalHeight = HEIGHT;
      queueMicrotask(() => this.data ? this.onload?.() : this.onerror?.());
    }
  };
  globalThis.document = {
    createElement(name) {
      assert.equal(name, 'canvas');
      let data;
      return { getContext() {
        return {
          drawImage(source) { data = source.data; },
          getImageData() { return { data: new Uint8ClampedArray(data) }; },
        };
      } };
    },
  };
}

function candidate(ref, name, number = '173', d = 4, abbr = 'SVP', group = 'SV: Scarlet & Violet Promo Cards') {
  return Object.freeze({
    ref, d, confidence: 84, printingState: 'ambiguous',
    tuple: Object.freeze([ref, name, number, abbr, group, 'Promo', null,
      Object.freeze([{ label: 'Holofoil', id: ref.slice(2), nm: 4.25, primary: true }])]),
  });
}

function fixture(t, { sameImages = false } = {}) {
  const plain = candidate(PLAIN, 'Eevee - 173');
  const stamped = candidate(STAMPED, 'Eevee - 173 (Pokémon Center Exclusive)', '173', 4.3);
  const other = candidate('p:10003', 'Eevee - 182', '182');
  const plainPixels = cardArtwork();
  const stampedPixels = sameImages ? plainPixels : cardArtwork({ left: 140, right: 173, top: 140, bottom: 163 });
  const artwork = new Map([[PLAIN, jpegURL(1)], [STAMPED, jpegURL(2)]]);
  browser(t, new Map([[artwork.get(PLAIN), plainPixels], [artwork.get(STAMPED), stampedPixels]]));
  const requested = [];
  const getArtwork = async ref => { requested.push(ref); return artwork.get(ref) ?? null; };
  return { plain, stamped, other, plainPixels, stampedPixels, artwork, requested, getArtwork };
}

test('same-set Pokémon Center stamp promotes the Eevee reference while preserving both printed choices', async t => {
  const { refineVariants, supportsVariants } = await variantModule;
  const { plain, stamped, other, artwork, getArtwork, requested } = fixture(t);
  const original = Object.freeze([plain, other, stamped]);
  const pack = { game: 'tcgp:3' };
  assert.equal(supportsVariants({ game: 'tcgt:6' }, original), false);
  assert.equal(supportsVariants(pack, [plain, other]), false);
  assert.equal(supportsVariants(pack, original), true);
  const result = await refineVariants({ pack, candidates: original,
    thumb: artwork.get(STAMPED), getArtwork, mode: 'photo' });
  assert.deepEqual(requested, [PLAIN, STAMPED]);
  assert.deepEqual(result, [stamped, plain, other]);
  assert.strictEqual(result[0], stamped);
  assert.strictEqual(result[1], plain);
});

test('plain Eevee pixels demote the stamped lead using the same vendor stamp rule', async t => {
  const { refineVariants } = await variantModule;
  const { plain, stamped, plainPixels, getArtwork } = fixture(t);
  const result = await refineVariants({ pack: { game: 'tcgp:3' }, candidates: [stamped, plain], getArtwork,
    thumb: { width: WIDTH, height: HEIGHT, data: plainPixels }, mode: 'live' });
  assert.deepEqual(result, [plain, stamped]);
});

test('Twilight Masquerade lower-left stamp comparison only demotes the stamped lead with plain evidence', async t => {
  const { refineVariants } = await variantModule;
  const plain = candidate(PLAIN, 'Teal Mask Ogerpon ex', '025/167', 4.3, 'TWM', 'SV06: Twilight Masquerade');
  const stamped = candidate(STAMPED, 'Teal Mask Ogerpon ex (Twilight Masquerade Stamped)', '025/167', 4, 'MISC', 'Miscellaneous Cards & Products');
  const plainPixels = cardArtwork();
  const stampedPixels = cardArtwork({ left: 22, right: 53, top: 132, bottom: 148 });
  const faintStamp = Uint8ClampedArray.from(plainPixels, (value, i) => value * 0.92 + stampedPixels[i] * 0.08);
  const artwork = new Map([[PLAIN, jpegURL(1)], [STAMPED, jpegURL(2)]]);
  browser(t, new Map([[artwork.get(PLAIN), plainPixels], [artwork.get(STAMPED), stampedPixels]]));
  const candidates = Object.freeze([stamped, plain]);
  const input = { pack: { game: 'tcgp:3' }, candidates, mode: 'photo', getArtwork: async ref => artwork.get(ref) };
  const proposed = await refineVariants({ ...input, thumb: { width: WIDTH, height: HEIGHT, data: faintStamp } });
  assert.strictEqual(proposed[0], plain);
  assert.strictEqual(proposed[1], stamped);
  assert.strictEqual(await refineVariants({ ...input, thumb: artwork.get(STAMPED) }), candidates);
});

test('a vendor same-product rainbow finish suggestion leaves the native printing and SKU unchanged', async t => {
  const { refineVariants, supportsVariants } = await variantModule;
  const { resolvePokemonVariant } = await import(pathToFileURL(path.resolve(__dirname,
    '../../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/app/variants/pokemon.js')));
  const normal = Object.freeze({ label: 'Normal', id: '701', nm: 3.25, primary: true });
  const holofoil = Object.freeze({ label: 'Holofoil', id: '702', nm: 6.45 });
  const base = candidate(PLAIN, 'Eevee - 173');
  const lead = Object.freeze({ ...base, tuple: Object.freeze([...base.tuple.slice(0, 7), Object.freeze([normal, holofoil])]) });
  const alternate = candidate(STAMPED, 'Eevee - 173', '173', 4.3, 'PRE', 'Prismatic Evolutions');
  const plainPixels = cardArtwork();
  const rainbow = plainPixels.slice();
  const bands = [[255, 0, 0], [0, 255, 255], [0, 0, 255]];
  for (let y = 40; y < 120; y++) {
    for (let x = 30; x < 170; x++) rainbow.set(bands[Math.min(2, Math.floor((x - 30) / 45))], (y * WIDTH + x) * 4);
  }
  const evidence = resolvePokemonVariant({ scanRgba: rainbow, candidates: [{ ref: lead.ref, name: lead.tuple[1], variants: lead.tuple[7] }],
    refImages: new Map([[lead.ref, { rgba: plainPixels, w: WIDTH, h: HEIGHT }]]) });
  assert.equal(evidence?.reason, 'pokemon_art_rainbow');
  assert.equal(evidence.printing, 'Holofoil');
  assert.equal(evidence.variantId, '702');

  const artwork = jpegURL(1);
  browser(t, new Map([[artwork, plainPixels]]));
  const candidates = Object.freeze([lead, alternate]);
  const pack = { game: 'tcgp:3' };
  assert.equal(supportsVariants(pack, candidates), true);
  const unchanged = await refineVariants({ pack, candidates, mode: 'photo', getArtwork: async () => artwork,
    thumb: { width: WIDTH, height: HEIGHT, data: rainbow } });
  assert.strictEqual(unchanged, candidates);
  assert.strictEqual(unchanged[0].tuple[7][0], normal);
  assert.strictEqual(unchanged[0].tuple[7][1], holofoil);
});

test('identical reference art, offline artwork, and non-product candidates retain the original order', async t => {
  const { refineVariants } = await variantModule;
  const { plain, stamped, plainPixels, artwork, getArtwork } = fixture(t, { sameImages: true });
  const candidates = [plain, stamped];
  const decisions = [];
  const inputs = { pack: { game: 'tcgp:3' }, candidates, mode: 'photo',
    thumb: { width: WIDTH, height: HEIGHT, data: plainPixels }, reportDecision: decision => decisions.push(decision) };
  assert.strictEqual(await refineVariants({ ...inputs, getArtwork }), candidates);
  assert.strictEqual(await refineVariants({ ...inputs,
    getArtwork: async ref => ref === PLAIN ? artwork.get(PLAIN) : 'https://example.test/card.jpg' }), candidates);
  assert.strictEqual(await refineVariants({ ...inputs, thumb: { width: 1, height: 1 }, getArtwork }), candidates);
  assert.strictEqual(await refineVariants({ ...inputs, getArtwork: async () => { throw new Error('offline'); } }), candidates);
  assert.deepEqual(decisions, ['unavailable', 'missing_input', 'error']);
  const custom = [plain, candidate('t:10002', 'Eevee (Pokémon Center Exclusive)')];
  const customRequests = [];
  assert.strictEqual(await refineVariants({ ...inputs, candidates: custom,
    getArtwork: async ref => { customRequests.push(ref); return artwork.get(ref); } }), custom);
  assert.deepEqual(customRequests, []);
});

test('cancellation during artwork lookup returns the original order before a pending request settles', async t => {
  const { refineVariants } = await variantModule;
  const { plain, stamped, stampedPixels, artwork } = fixture(t);
  const candidates = [plain, stamped];
  const controller = new AbortController();
  let started, release;
  const lookupStarted = new Promise(resolve => { started = resolve; });
  const waiting = new Promise(resolve => { release = resolve; });
  const result = refineVariants({ pack: { game: 'tcgp:3' }, candidates, signal: controller.signal, mode: 'photo',
    thumb: { width: WIDTH, height: HEIGHT, data: stampedPixels },
    async getArtwork(ref) { started(); await waiting; return artwork.get(ref); } });
  await lookupStarted;
  controller.abort();
  try { assert.strictEqual(await result, candidates); }
  finally { release(); }
});

test('Magic checks its high-resolution collector symbol only on the settled scan', async t => {
  const { refineVariants } = await variantModule;
  const { getArtwork, requested } = fixture(t, { sameImages: true });
  const previous = globalThis.nspNativeCv;
  t.after(() => {
    if (previous === undefined) delete globalThis.nspNativeCv;
    else globalThis.nspNativeCv = previous;
  });
  const reads = [];
  globalThis.nspNativeCv = { detectMtgCollectorStar(_rgba, w, h) { reads.push([w, h]); return null; } };
  const candidates = [candidate(PLAIN, 'Island', '12', 4, 'DMR', 'Dominaria Remastered'),
    candidate(STAMPED, 'Island (Surge Foil)', '12', 4.3, 'DMR', 'Dominaria Remastered')];
  const input = { mode: 'photo', pack: { game: 'tcgp:1' }, getArtwork, candidates };
  const data = cardArtwork();
  await refineVariants({ ...input, thumb: { width: 1000, height: 1400, data } });
  assert.deepEqual(reads, [[857, 1200]]);
  assert.deepEqual(requested, [PLAIN, STAMPED]);
  await refineVariants({ ...input, thumb: { width: 200, height: 280, data } });
  assert.equal(reads.length, 1);
});

test('December game modules avoid inferring rare variants from incomplete evidence', async () => {
  const runtime = path.resolve(__dirname, '../../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js');
  const load = file => import(pathToFileURL(path.join(runtime, file)));
  const { setPenalty } = await load('core/setrank.js');
  const { pokemonBasicEnergyType, isSwshSeamCombReverse } = await load('app/variants/pokemon.js');
  const { resolveOnePieceVariant } = await load('app/variants/onepiece.js');
  const { detectMtgCollectorStar } = await load('app/variants/mtg.js');
  assert.ok(setPenalty(['p:1', 'Island (Surge Foil)']) > setPenalty(['p:2', 'Island']));
  assert.ok(setPenalty(['p:1', 'Island', '1', 'WHO', 'Doctor Who']) > setPenalty(['p:2', 'Island']));
  assert.equal(pokemonBasicEnergyType('Basic Water Energy - 003'), 'water');
  assert.equal(pokemonBasicEnergyType('Double Colorless Energy'), '');
  assert.equal(pokemonBasicEnergyType('Pikachu (Water Energy Pattern)'), '');
  const signal = { t4: 3, tTrim: 3, ratio: 4.6, score: 15 };
  assert.equal(isSwshSeamCombReverse(signal), true);
  assert.equal(isSwshSeamCombReverse({ ...signal, score: 14.9 }), false);
  assert.equal(detectMtgCollectorStar(cardArtwork(), 200, 280), null);
  assert.equal(resolveOnePieceVariant({ scanRgba: cardArtwork(),
    candidates: [{ ref: PLAIN, name: 'Sabo' }, { ref: STAMPED, name: 'Sabo (Pirate Foil)' }],
    refImages: null }), null);
});
