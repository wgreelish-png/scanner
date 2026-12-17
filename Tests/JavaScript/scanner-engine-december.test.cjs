const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const runtime = path.join(__dirname, '../../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js');

async function loadRuntime(file, globals, exportsFor) {
    const context = vm.createContext({ console, performance: { now: () => 0 }, ...globals });
    const modules = new Map();
    function dependency(specifier) {
        if (!modules.has(specifier)) {
            const values = exportsFor(specifier);
            assert.ok(values, `Unexpected import ${specifier}`);
            modules.set(specifier, new vm.SyntheticModule(Object.keys(values), function () {
                for (const [key, value] of Object.entries(values)) this.setExport(key, value);
            }, { context }));
        }
        return modules.get(specifier);
    }
    const module = new vm.SourceTextModule(fs.readFileSync(path.join(runtime, file), 'utf8'), {
        context,
        async importModuleDynamically(specifier) {
            const imported = dependency(specifier);
            if (imported.status === 'unlinked') await imported.link(() => {});
            if (imported.status === 'linked') await imported.evaluate();
            return imported;
        },
    });
    await module.link(dependency);
    await module.evaluate();
    return module.namespace;
}

test('a rejected high-gap stage widens and returns a copy of the winning December hash', async () => {
    const pack = { game: 'tcgp:1', n: 2, flags: Uint8Array.of(1, 0) };
    const quads = Array.from({ length: 5 }, (_, i) => [[i, 0], [50, 0], [50, 70], [i, 70]]);
    const cands = quads.map((quad, base) => ({ base, quad, support: 0.93 }));
    const matches = [];
    const queries = [];
    const modules = {
        '../core/cv.js': { cv: {} },
        '../core/detect.js': {
            detectCandidates: () => ({ present: true, raw: 5, rejected: 0, quads, cands, ms: { lsd: 0 } }),
            fastQuad: () => null,
            trackCandidates: () => null,
        },
        '../core/warp.js': {
            warpCard: (_mat, quad) => ({ base: quad[0][0], delete() {} }),
            warpCardPair: () => { throw new Error('Unexpected paired warp'); },
        },
        '../core/hash.js': {
            bh1Query(card) {
                const query = { lo: new Uint32Array(36).fill(100 + card.base), hi: new Uint8Array(36).fill(4) };
                queries.push(query);
                return query;
            },
        },
        '../core/quality.js': { glareScore: () => 0 },
        '../core/geom.js': { cornerDrift: () => 0, polyArea: () => 3000, quadAspect: () => 0.7 },
        '../core/localmatch.js': {
            GAP_MIN: 1.5,
            matchFrames(activePack, frames) {
                assert.equal(activePack.game, pack.game);
                assert.equal(activePack.flags, pack.flags);
                const count = frames[0].length;
                matches.push(count);
                return {
                    accepted: count === 5, gap: 8, confidence: 98,
                    best: { i: count === 5 ? 1 : 0, d: 6, frame: 0, cand: count - 1 }, top: [],
                };
            },
        },
    };
    const { createScanEngine } = await loadRuntime('app/scan-engine.js', {}, name => modules[name]);
    const engine = createScanEngine();
    try {
        engine.setPack(pack);
        const out = engine.scanMat({ cols: 100, rows: 150 });
        assert.deepEqual(matches, [1, 4, 5]);
        assert.equal(queries.length, 5, 'stages reuse their typed hashes');
        assert.equal(out.result.accepted, true);
        assert.equal(out.result.best.i, 1);
        assert.equal(out.diagnostics.scanStage, 'full');
        assert.equal(out.diagnostics.solid, true);
        assert.equal(out.result.query.lo[0], 104);
        assert.equal(out.result.query.hi[0], 4);
        out.result.query.lo[0] = 0;
        out.result.query.hi[0] = 0;
        assert.equal(queries[4].lo[0], 104);
        assert.equal(queries[4].hi[0], 4);
    } finally {
        engine.dispose();
    }
});

class Canvas {
    constructor(width, height) {
        this.width = width;
        this.height = height;
    }
    getContext() {
        return {
            drawImage: source => { this.pixel = source.pixel; },
            getImageData: (_x, _y, width, height) => ({ width, height, data: Uint8ClampedArray.of(this.pixel, 0, 0, 255) }),
        };
    }
}

async function loadBackend(mode, calls) {
    const cv = { pickSrc: () => 'local-cv', cvReady: async () => {}, setCv() {}, settle: async () => ({}) };
    const engine = () => ({
        setPack(pack) { calls.livePacks.push(pack); },
        setAllow() {},
        scanRGBA(image) {
            calls.livePixels.push(image.data[0]);
            return { ms: {} };
        },
        scanMat(mat) { return this.scanRGBA(mat); },
        dispose() {},
    });
    const modules = {
        '../core/cv.js': cv,
        '../core/frame.js': {
            createGrabber(source) {
                const frame = new Canvas(source.videoWidth ?? source.width, source.videoHeight ?? source.height);
                return {
                    grab(retainFrame) {
                        const ctx = frame.getContext();
                        ctx.drawImage(source);
                        return { mat: ctx.getImageData(0, 0, frame.width, frame.height), frameSource: retainFrame ? frame : null };
                    },
                    release() {},
                    dispose() {},
                };
            },
        },
        '../core/pack.js': {
            buildPackFlags(game, refs) { calls.builtFlags.push({ game, refs }); return Uint8Array.of(2, 0); },
        },
        './shared.js': { versioned: url => url, importMap: () => ({}) },
        './scan-engine.js': { createScanEngine: engine },
        './image-scan.js': {
            createImageScanner: () => ({
                setPack(pack) { calls.photoPacks.push(pack); },
                setAllow(allow) { calls.photoAllows.push(allow); },
                dispose() {},
            }),
            scanImagePasses(_scanner, image) { return { ms: {}, pixel: image.data[0] }; },
        },
        './image-ocr.js': {
            refineWithOcr(_out, image, meta, pack, allow) { calls.ocr.push({ pixel: image.data[0], meta, pack, allow }); },
        },
        './video-frames.js': await loadRuntime('app/video-frames.js', { OffscreenCanvas: Canvas }, () => null),
    };
    class Worker {
        constructor() {
            const self = { location: { origin: 'https://local.test' }, postMessage: data => this.onmessage({ data }) };
            const graph = { createModuleLoader: () => async specifier => {
                const name = specifier.split('/').at(-1);
                const mod = name === 'cv.js' ? cv : modules[`./${name}`];
                assert.ok(mod, `Unexpected worker dependency ${specifier}`);
                return mod;
            } };
            this.ready = loadRuntime('app/quickscan-worker.js', {
                self, URL, OffscreenCanvas: mode === 'bitmap' ? Canvas : undefined,
                fetch: async () => ({ ok: true, text: async () => '' }),
            }, specifier => specifier.endsWith('module-graph.js') ? graph : null).then(() => self);
        }
        postMessage(message, transfer) {
            if (message.type === 'pack' || message.type === 'allow' || message.type === 'scan' && message.image) {
                message = structuredClone(message, { transfer });
            }
            this.ready.then(self => self.onmessage({ data: message }));
        }
        terminate() {}
    }
    const { createBackend } = await loadRuntime('app/scan-backends.js', {
        Worker: mode === 'main' ? undefined : Worker,
        OffscreenCanvas: Canvas,
        document: { createElement: () => new Canvas(0, 0) },
        setTimeout, clearTimeout,
        createImageBitmap: async (source, resize) => {
            calls.bitmaps.push(resize ? [resize.resizeWidth, resize.resizeHeight] : null);
            return {
                width: resize?.resizeWidth ?? source.videoWidth ?? source.width,
                height: resize?.resizeHeight ?? source.videoHeight ?? source.height,
                pixel: source.pixel,
                close() {},
            };
        },
    }, name => modules[name]);
    const backend = await createBackend();
    assert.equal(backend.kind, mode === 'main' ? 'main' : 'worker');
    return backend;
}

test('worker and main scan Canvas and Video with identical flags, photo set locks and same-frame retention', async t => {
    for (const mode of ['main', 'bitmap', 'rgba']) {
        await t.test(mode, async () => {
            const calls = { livePacks: [], livePixels: [], photoPacks: [], photoAllows: [], builtFlags: [], bitmaps: [], ocr: [] };
            const backend = await loadBackend(mode, calls);
            const refs = [['printing-a', 'Alternate Art'], ['printing-b', 'Base']];
            const pack = { game: 'tcgp:68', n: 2, lo: Uint32Array.of(20, 40), hi: Uint8Array.of(4, 8), cl: Int32Array.of(1, 2, 1, 2), refs };
            const video = { videoWidth: 1920, videoHeight: 1080, readyState: 4, pixel: 61 };
            const canvas = Object.assign(new Canvas(1080, 1920), { pixel: 79 });
            try {
                backend.setPack(pack);
                const live = await backend.scan(video);
                assert.equal(live.frameSource, undefined);
                const retained = await backend.scan(canvas, { retainFrame: true });
                assert.equal(retained.frameSource.pixel, 79);
                assert.equal(await backend.scan({ ...video, readyState: 1 }), null);
                assert.deepEqual(calls.livePixels, [61, 79]);
                assert.deepEqual(calls.bitmaps, mode === 'bitmap' ? [[1280, 720], [720, 1280]] : []);

                const meta = { refs };
                const allow = Uint8Array.of(1, 0);
                backend.setMeta(meta);
                backend.setAllow(allow);
                const photo = await backend.scanImage({ width: 1, height: 1, pixel: 171, close() {} });
                assert.equal(photo.pixel, 171);
                assert.equal(calls.ocr.length, 1);
                assert.equal(calls.ocr[0].pixel, 171);
                assert.deepEqual([...calls.ocr[0].allow], [1, 0]);
                assert.deepEqual([...calls.photoAllows[0]], [1, 0]);

                assert.deepEqual(calls.builtFlags, [{ game: pack.game, refs }]);
                for (const active of [calls.livePacks[0], calls.photoPacks[0], calls.ocr[0].pack]) {
                    assert.equal(active.game, pack.game);
                    assert.deepEqual([...active.flags], [2, 0]);
                    assert.deepEqual([...active.lo], [20, 40]);
                }
                assert.deepEqual([...pack.lo], [20, 40], 'worker transfer keeps the original pack usable');

                const newFlags = Uint8Array.of(0, 1);
                backend.setPack({ ...pack, game: 'tcgp:1', flags: newFlags });
                await backend.scanImage({ width: 1, height: 1, pixel: 181, close() {} });
                assert.equal(calls.photoPacks[1].game, 'tcgp:1');
                assert.deepEqual([...calls.photoPacks[1].flags], [0, 1]);
                assert.equal(calls.ocr[1].allow, null);
                assert.deepEqual([...newFlags], [0, 1]);
                assert.equal(calls.builtFlags.length, 1, 'valid supplied flags are preserved');
            } finally {
                backend.dispose();
            }
        });
    }
});
