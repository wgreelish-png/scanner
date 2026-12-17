/**
 * engine.js - PP-OCR det on a collector corner, then PP-OCRv6-tiny rec.
 *
 * ONNX Runtime Web (WASM) is loaded from /newscanplus/assets/vendor/ort/ (or the static host, core/static.js).
 * Models are the fp32 files in /newscanplus/assets/vendor/ocr/ (int8 does not execute: no ConvInteger in ort-web 1.22).
 * Colour order into both models is BGR, matching the lab's OpenCV path (scripts/ocr/engines.py).
 *
 * Works in the desktop worker and on the main thread. The worker's module-graph rewrites static
 * imports onto blob: URLs, so runtime assets are absolute paths in the browser and file URLs in
 * Node. Call loadOcr after core/cv.js setCv(); detection uses that OpenCV for contours and warps.
 *
 * loadOcr({threads=1}) -> {threads, charsetLength, detBytes, recBytes}
 *   Thread count is fixed for the life of the JS realm (WASM initialises once).
 * recognizeCorner(image, game) -> {text, number, conf, ms, nDet, skipped?}
 *   image: {data, width, height, channels?} RGBA (4) or RGB (3). game: layout key or tcgp:N.
 *   number is canonNumber (layouts.js). conf is the mean CTC peak of the line that produced it.
 *   skipped when the game has no OCR layout (generic, yugioh).
 */
import { cv, cvReady, pickSrc } from '../cv.js';
import { cropPixels, layoutFor, parseNumber, numberExact } from './layouts.js';
import { staticUrl } from '../static.js';

const PUBLIC = '/newscanplus/assets/vendor/';
const DET_NAME = 'ocr/ppocr_det.onnx';
const REC_NAME = 'ocr/ppocr_rec_tiny.onnx';

let runtime = null;
let loading = null;

function isNode() {
    return typeof process !== 'undefined' && process.release?.name === 'node';
}

function vendorFile(rel) {
    return new URL('../../../vendor/' + rel, import.meta.url);
}

let nodeOrtDir = null;

async function importOrt() {
    if (isNode()) {
        const { createRequire } = await import('node:module');
        const { existsSync } = await import('node:fs');
        const path = await import('node:path');
        const { pathToFileURL } = await import('node:url');
        const dirs = [
            process.env.NSP_NODE_MODULES,
            '/opt/nsp/node_modules',
            '/home/master/newscanplus-lab/node_modules',
        ].filter(Boolean);

        // Prefer native onnxruntime-node when installed (C++ / AVX-512 CPU execution provider).
        for (const dir of dirs) {
            const pkgPath = path.join(dir, 'onnxruntime-node', 'package.json');
            if (!existsSync(pkgPath)) continue;
            try {
                const ort = createRequire(pkgPath)('.');
                if (ort?.InferenceSession) return { ort, isNative: true };
            } catch {
                // fall through to other dirs or onnxruntime-web
            }
        }
        try {
            const ort = createRequire(import.meta.url)('onnxruntime-node');
            if (ort?.InferenceSession) return { ort, isNative: true };
        } catch {
            // onnxruntime-node not installed; fall back to onnxruntime-web
        }

        // The browser WASM bundle starts threaded workers from a blob: URL, which Node cannot import.
        // The node entry of the same package uses worker_threads and reads the wasm file from disk.
        let resolved = null;
        let lastErr = null;
        for (const dir of dirs) {
            const pkgPath = path.join(dir, 'onnxruntime-web', 'package.json');
            if (!existsSync(pkgPath)) continue;
            try {
                resolved = createRequire(pkgPath).resolve('.');
                break;
            } catch (err) {
                lastErr = err;
            }
        }
        if (!resolved) {
            try {
                resolved = createRequire(import.meta.url).resolve('onnxruntime-web');
            } catch (err) {
                lastErr = err;
            }
        }
        if (!resolved) {
            throw new Error(`Failed to resolve onnxruntime-web: ${lastErr?.message || lastErr}`);
        }
        const dir = new URL('./', pathToFileURL(resolved));
        nodeOrtDir = dir;
        return { ort: await import(new URL('ort.node.min.mjs', dir).href), isNative: false };
    }
    // Absolute: in the desktop worker this module runs from a blob: URL, which cannot resolve '/newscanplus/...'.
    return {
        ort: await import(new URL(staticUrl(PUBLIC + 'ort/ort.wasm.min.js'), self.location.origin).href),
        isNative: false,
    };
}

function wasmPaths() {
    if (isNode() && nodeOrtDir) {
        return {
            mjs: new URL('ort-wasm-simd-threaded.mjs', nodeOrtDir).href,
            wasm: new URL('ort-wasm-simd-threaded.wasm', nodeOrtDir).href,
        };
    }
    const origin = (typeof self !== 'undefined' && self.location && self.location.origin) || '';
    const abs = (rel) => (origin ? new URL(staticUrl(PUBLIC + rel), origin).href : staticUrl(PUBLIC + rel));
    return {
        mjs: abs('ort/ort-wasm-simd-threaded.js'),
        wasm: abs('ort/ort-wasm-simd-threaded.wasm'),
    };
}

async function modelBytes(rel, envOverride = '') {
    if (isNode()) {
        const { readFile } = await import('node:fs/promises');
        const { fileURLToPath } = await import('node:url');
        const ov = envOverride && typeof process !== 'undefined' ? process.env?.[envOverride] : '';
        if (ov) return new Uint8Array(await readFile(ov));
        return new Uint8Array(await readFile(fileURLToPath(vendorFile(rel))));
    }
    const res = await fetch(new URL(staticUrl(PUBLIC + rel), self.location.origin).href);
    if (!res.ok) throw new Error(`OCR model ${rel} HTTP ${res.status}`);
    return new Uint8Array(await res.arrayBuffer());
}

function charsetFromOnnx(u8) {
    const key = [0x0a, 0x09, 0x63, 0x68, 0x61, 0x72, 0x61, 0x63, 0x74, 0x65, 0x72];
    let idx = -1;
    for (let i = 0; i + key.length < u8.length; i++) {
        let ok = true;
        for (let k = 0; k < key.length; k++) if (u8[i + k] !== key[k]) { ok = false; break; }
        if (ok) { idx = i; break; }
    }
    if (idx < 0) throw new Error('PP-OCR rec model has no character list');
    let p = idx + key.length;
    if (u8[p++] !== 0x12) throw new Error('PP-OCR charset field missing');
    let len = 0, shift = 0;
    for (;;) {
        const b = u8[p++];
        len |= (b & 0x7f) << shift;
        if ((b & 0x80) === 0) break;
        shift += 7;
    }
    const lines = new TextDecoder().decode(u8.subarray(p, p + len)).split('\n');
    if (lines.length && lines[lines.length - 1] === '') lines.pop();
    if (lines.length < 100) throw new Error('PP-OCR charset too short');
    return lines;
}

export async function loadOcr(opts = {}) {
    const threads = opts.threads ?? 1;
    if (runtime) {
        if (opts.threads != null && runtime.threads !== opts.threads) {
            throw new Error(`OCR already loaded with ${runtime.threads} thread(s); start a fresh worker to change it`);
        }
        return runtime.info;
    }
    if (!loading) {
        loading = (async () => {
            const ov = typeof globalThis !== 'undefined' ? globalThis.nspOvOcr : null;
            if (ov && typeof process !== 'undefined' && process.versions?.node) {
                const { existsSync } = await import('node:fs');
                const envThreads = process.env?.NSP_OCR_THREADS ? Number(process.env.NSP_OCR_THREADS) : 0;
                const wanted = opts.threads != null
                    ? Number(opts.threads)
                    : (Number.isFinite(envThreads) && envThreads > 0 ? envThreads : 2);
                const activeThreads = Math.max(1, Math.round(wanted || 2));
                const detCand = process.env?.NSP_OV_DET_MODEL
                    || (existsSync('/opt/nsp/models/ppocr_det.fp32.onnx') ? '/opt/nsp/models/ppocr_det.fp32.onnx' : '')
                    || process.env?.NSP_OCR_DET_MODEL
                    || vendorFile(DET_NAME).pathname;
                const recCand = process.env?.NSP_OV_REC_MODEL
                    || (existsSync('/opt/nsp/models/ppocr_rec_tiny_ascii.onnx') ? '/opt/nsp/models/ppocr_rec_tiny_ascii.onnx' : '')
                    || process.env?.NSP_OCR_REC_MODEL
                    || vendorFile(REC_NAME).pathname;
                if (existsSync(detCand) && existsSync(recCand)) {
                    const { readFile } = await import('node:fs/promises');
                    const [recBuf, ovRes] = await Promise.all([
                        readFile(recCand),
                        ov.create(detCand, recCand, activeThreads),
                    ]);
                    const recBytes = new Uint8Array(recBuf.buffer, recBuf.byteOffset, recBuf.byteLength);
                    const charset = charsetFromOnnx(recBytes);
                    runtime = {
                        ort: ovRes.ort,
                        det: ovRes.det,
                        rec: ovRes.rec,
                        charset,
                        threads: ovRes.threads,
                        info: {
                            threads: ovRes.threads,
                            backend: ovRes.backend,
                            charsetLength: charset.length,
                            detBytes: 0,
                            recBytes: recBytes.byteLength,
                        },
                    };
                    return runtime.info;
                }
            }
            const detPromise = modelBytes(DET_NAME, 'NSP_OCR_DET_MODEL');
            const recPromise = modelBytes(REC_NAME, 'NSP_OCR_REC_MODEL');
            const { ort, isNative } = await importOrt();
            if (ort.env) ort.env.logLevel = 'error';
            let sessionOpts;
            let activeThreads;
            if (isNative) {
                const envThreads = typeof process !== 'undefined' && process.env?.NSP_OCR_THREADS
                    ? Number(process.env.NSP_OCR_THREADS)
                    : 0;
                const wanted = opts.threads != null
                    ? Number(opts.threads)
                    : (Number.isFinite(envThreads) && envThreads > 0 ? envThreads : 1);
                activeThreads = Math.max(1, Math.round(wanted || 1));
                sessionOpts = {
                    executionProviders: ['cpu'],
                    intraOpNumThreads: activeThreads,
                    interOpNumThreads: 1,
                    graphOptimizationLevel: 'all',
                };
            } else {
                ort.env.wasm.numThreads = threads;
                ort.env.wasm.wasmPaths = wasmPaths();
                activeThreads = ort.env.wasm.numThreads;
                sessionOpts = { executionProviders: ['wasm'] };
            }
            const [detBytes, recBytes] = await Promise.all([detPromise, recPromise]);
            const [det, rec] = await Promise.all([
                ort.InferenceSession.create(detBytes, sessionOpts),
                ort.InferenceSession.create(recBytes, sessionOpts),
            ]);
            const charset = charsetFromOnnx(recBytes);
            runtime = {
                ort, det, rec, charset,
                threads: activeThreads,
                info: {
                    threads: activeThreads,
                    backend: isNative ? 'onnxruntime-node' : 'onnxruntime-web',
                    charsetLength: charset.length,
                    detBytes: detBytes.byteLength,
                    recBytes: recBytes.byteLength,
                },
            };
            return runtime.info;
        })().catch((err) => { loading = null; throw err; });
    }
    return loading;
}

function channelsOf(img) {
    if (img.channels) return img.channels;
    return (img.data.length / (img.width * img.height)) | 0;
}

function toBGR(img) {
    const w = img.width, h = img.height, ch = channelsOf(img);
    const src = img.data;
    const out = new Uint8Array(w * h * 3);
    for (let i = 0, p = 0; i < w * h; i++, p += ch) {
        out[i * 3] = src[p + 2];
        out[i * 3 + 1] = src[p + 1];
        out[i * 3 + 2] = src[p];
    }
    return out;
}

function drop(mats) {
    for (const m of mats) {
        try { m && m.delete && m.delete(); } catch { /* already gone */ }
    }
}

function detSize(w, h) {
    const minLimit = 64;
    const maxSide = 288;
    let ratio = 1;
    if (Math.min(h, w) < minLimit) ratio = (h < w ? minLimit / h : minLimit / w);
    if (Math.max(w, h) * ratio > maxSide) ratio = maxSide / Math.max(w, h);
    let rw = Math.round((w * ratio) / 32) * 32;
    let rh = Math.round((h * ratio) / 32) * 32;
    if (rw < 32) rw = 32;
    if (rh < 32) rh = 32;
    // Unify horizontal text strips onto 2 precompiled static OpenVINO shapes (288x64 or 288x96)
    // so multi-crop batches never split across aspect buckets or fall back to dynamic compilation.
    if (w > h && rw === 288) {
        rh = (w / h >= 2.6) ? 64 : 96;
    }
    return { rw, rh };
}

function pointInPoly(x, y, poly) {
    let inside = false;
    for (let i = 0, j = poly.length - 1; i < poly.length; j = i++) {
        const xi = poly[i][0], yi = poly[i][1], xj = poly[j][0], yj = poly[j][1];
        if ((yi > y) !== (yj > y) && x < ((xj - xi) * (y - yi)) / ((yj - yi) || 1e-9) + xi) inside = !inside;
    }
    return inside;
}

function boxScore(map, mw, pts) {
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    for (const [x, y] of pts) {
        if (x < minX) minX = x;
        if (y < minY) minY = y;
        if (x > maxX) maxX = x;
        if (y > maxY) maxY = y;
    }
    const mh = map.length / mw;
    const x0 = Math.max(0, Math.floor(minX));
    const y0 = Math.max(0, Math.floor(minY));
    const x1 = Math.min(mw - 1, Math.ceil(maxX));
    const y1 = Math.min(mh - 1, Math.ceil(maxY));
    if (x1 < x0 || y1 < y0) return 0;
    const poly = pts.map(([x, y]) => [x - x0, y - y0]);
    let sum = 0, n = 0;
    for (let y = y0; y <= y1; y++) {
        for (let x = x0; x <= x1; x++) {
            if (!pointInPoly(x + 0.5 - x0, y + 0.5 - y0, poly)) continue;
            sum += map[y * mw + x];
            n++;
        }
    }
    return n ? sum / n : 0;
}

function shoelace(pts) {
    let s = 0;
    for (let i = 0; i < pts.length; i++) {
        const j = (i + 1) % pts.length;
        s += pts[i][0] * pts[j][1] - pts[j][0] * pts[i][1];
    }
    return s;
}

function unclip(pts, ratio) {
    const area = Math.abs(shoelace(pts)) / 2;
    let peri = 0;
    for (let i = 0; i < pts.length; i++) {
        const j = (i + 1) % pts.length;
        peri += Math.hypot(pts[j][0] - pts[i][0], pts[j][1] - pts[i][1]);
    }
    if (peri < 1e-3) return pts;
    const dist = (area * ratio) / peri;
    const sign = shoelace(pts) >= 0 ? 1 : -1;
    const lines = pts.map((a, i) => {
        const b = pts[(i + 1) % pts.length];
        const dx = b[0] - a[0], dy = b[1] - a[1];
        const len = Math.hypot(dx, dy) || 1;
        const nx = (sign * dy) / len, ny = (sign * -dx) / len;
        const px = a[0] + nx * dist, py = a[1] + ny * dist;
        return { nx, ny, c: nx * px + ny * py };
    });
    const out = [];
    for (let i = 0; i < lines.length; i++) {
        const L1 = lines[(i + lines.length - 1) % lines.length];
        const L2 = lines[i];
        const det = L1.nx * L2.ny - L2.nx * L1.ny;
        if (Math.abs(det) < 1e-6) continue;
        out.push([(L1.c * L2.ny - L2.c * L1.ny) / det, (L1.nx * L2.c - L2.nx * L1.c) / det]);
    }
    return out.length >= 3 ? out : pts;
}

function orderClockwise(pts) {
    const s = pts.map((p) => [p[0], p[1]]).sort((a, b) => a[0] - b[0] || a[1] - b[1]);
    if (s.length < 4) return s;
    const left = s.slice(0, 2).sort((a, b) => a[1] - b[1]);
    const right = s.slice(-2).sort((a, b) => a[1] - b[1]);
    return [left[0], right[0], right[1], left[1]];
}

function rectPoints(rect) {
    return cv.RotatedRect.points(rect).map((p) => [p.x, p.y]);
}

function dist(a, b) {
    return Math.hypot(a[0] - b[0], a[1] - b[1]);
}

function rot90(bgr, w, h) {
    const out = new Uint8Array(w * h * 3);
    for (let r = 0; r < w; r++) {
        for (let c = 0; c < h; c++) {
            const s = (c * w + (w - 1 - r)) * 3;
            const d = (r * h + c) * 3;
            out[d] = bgr[s];
            out[d + 1] = bgr[s + 1];
            out[d + 2] = bgr[s + 2];
        }
    }
    return { data: out, width: h, height: w };
}

function detectLines(bgr, w, h) {
    const { rw, rh } = detSize(w, h);
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.prepDetTensor) {
        const input = ncv.prepDetTensor(bgr, w, h, rw, rh);
        if (input) return { input, rw, rh, owned: [], src: null, bgr, w, h };
    }
    if (ncv?.resizeImage) {
        const px = ncv.resizeImage(bgr, w, h, 3, rw, rh, 0);
        const plane = rw * rh;
        const input = new Float32Array(3 * plane);
        for (let i = 0; i < plane; i++) {
            input[i] = (px[i * 3] / 255 - 0.5) / 0.5;
            input[plane + i] = (px[i * 3 + 1] / 255 - 0.5) / 0.5;
            input[2 * plane + i] = (px[i * 3 + 2] / 255 - 0.5) / 0.5;
        }
        return { input, rw, rh, owned: [], src: null, bgr, w, h };
    }
    const owned = [];
    const src = new cv.Mat(h, w, cv.CV_8UC3);
    owned.push(src);
    src.data.set(bgr);
    const resized = new cv.Mat();
    owned.push(resized);
    cv.resize(src, resized, new cv.Size(rw, rh), 0, 0, cv.INTER_LINEAR);
    const plane = rw * rh;
    const input = new Float32Array(3 * plane);
    const px = resized.data;
    for (let i = 0; i < plane; i++) {
        input[i] = (px[i * 3] / 255 - 0.5) / 0.5;
        input[plane + i] = (px[i * 3 + 1] / 255 - 0.5) / 0.5;
        input[2 * plane + i] = (px[i * 3 + 2] / 255 - 0.5) / 0.5;
    }
    return { input, rw, rh, owned, src };
}

async function boxesFromMap(map, mw, mh, srcW, srcH) {
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.ocrBoxesFromMap) {
        return ncv.ocrBoxesFromMap(map, mw, mh, srcW, srcH);
    }
    const bin = new cv.Mat(mh, mw, cv.CV_8UC1);
    const dil = new cv.Mat();
    const kernel = new cv.Mat(2, 2, cv.CV_8UC1);
    const contours = new cv.MatVector();
    const hier = new cv.Mat();
    const scratch = [];
    try {
        kernel.data.set([1, 1, 1, 1]);
        const binData = bin.data;
        const nPx = mw * mh;
        for (let i = 0; i < nPx; i++) binData[i] = map[i] > 0.3 ? 255 : 0;
        cv.dilate(bin, dil, kernel);
        cv.findContours(dil, contours, hier, cv.RETR_LIST, cv.CHAIN_APPROX_SIMPLE);
        const found = [];
        const n = Math.min(contours.size(), 64);
        for (let i = 0; i < n; i++) {
            const c = contours.get(i);
            scratch.push(c);
            if (c.rows < 3) continue;
            const rect = cv.minAreaRect(c);
            const side = Math.min(rect.size.width, rect.size.height);
            if (side < 3) continue;
            const pts = rectPoints(rect);
            const score = boxScore(map, mw, pts);
            if (score < 0.5) continue;
            const grown = unclip(pts, 1.6);
            const gm = cv.matFromArray(grown.length, 1, cv.CV_32FC2, grown.flat());
            scratch.push(gm);
            const rect2 = cv.minAreaRect(gm);
            if (Math.min(rect2.size.width, rect2.size.height) < 5) continue;
            const box = orderClockwise(rectPoints(rect2)).map(([x, y]) => [
                Math.max(0, Math.min(srcW - 1, Math.round((x / mw) * srcW))),
                Math.max(0, Math.min(srcH - 1, Math.round((y / mh) * srcH))),
            ]);
            const bw = Math.hypot(box[0][0] - box[1][0], box[0][1] - box[1][1]);
            const bh = Math.hypot(box[0][0] - box[3][0], box[0][1] - box[3][1]);
            if (bw <= 3 || bh <= 3) continue;
            const cy = (box[0][1] + box[1][1] + box[2][1] + box[3][1]) / 4;
            found.push({ box, cy, score });
        }
        found.sort((a, b) => a.cy - b.cy);
        return found.length > 3 ? found.slice(-3) : found;
    } finally {
        drop([bin, dil, kernel, hier, ...scratch]);
        contours.delete();
    }
}

function warpBox(prepOrSrc, box) {
    const cw = Math.max(2, Math.round(Math.max(dist(box[0], box[1]), dist(box[2], box[3]))));
    const ch = Math.max(2, Math.round(Math.max(dist(box[0], box[3]), dist(box[1], box[2]))));
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.warpPerspective && prepOrSrc && prepOrSrc.bgr) {
        const qf = new Float64Array([box[0][0], box[0][1], box[1][0], box[1][1], box[2][0], box[2][1], box[3][0], box[3][1]]);
        const data = ncv.warpPerspective(prepOrSrc.bgr, prepOrSrc.w, prepOrSrc.h, 3, qf, cw, ch, 3, 1, 0, 0, 0, 0, 2);
        if (ch * 1.0 / cw >= 1.5) return rot90(data, cw, ch);
        return { data, width: cw, height: ch };
    }
    const src = prepOrSrc?.src || prepOrSrc;
    const sp = cv.matFromArray(4, 1, cv.CV_32FC2, box.flat());
    const dp = cv.matFromArray(4, 1, cv.CV_32FC2, [0, 0, cw, 0, cw, ch, 0, ch]);
    const M = cv.getPerspectiveTransform(sp, dp);
    const dst = new cv.Mat();
    try {
        cv.warpPerspective(src, dst, M, new cv.Size(cw, ch), cv.INTER_CUBIC, cv.BORDER_REPLICATE, new cv.Scalar());
        const data = new Uint8Array(dst.data);
        if (ch * 1.0 / cw >= 1.5) return rot90(data, cw, ch);
        return { data, width: cw, height: ch };
    } finally {
        drop([sp, dp, M, dst]);
    }
}

function lumaMean(bgr, w, h) {
    let s = 0;
    for (let i = 0; i < w * h; i++) {
        const b = bgr[i * 3], g = bgr[i * 3 + 1], r = bgr[i * 3 + 2];
        s += 0.299 * r + 0.587 * g + 0.114 * b;
    }
    return s / (w * h);
}

function prepLine(line) {
    let { data, width, height } = line;
    if (lumaMean(data, width, height) < 118) {
        const inv = new Uint8Array(data.length);
        for (let i = 0; i < data.length; i++) inv[i] = 255 - data[i];
        data = inv;
    }
    let rw = Math.max(8, Math.ceil(48 * (width / Math.max(1, height))));
    if (rw > 1280) rw = 1280;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.resizeImage) {
        const out = ncv.resizeImage(data, width, height, 3, rw, 48, 0);
        if (out) return { data: out, width: rw, height: 48 };
    }
    const src = new cv.Mat(height, width, cv.CV_8UC3);
    const dst = new cv.Mat();
    try {
        src.data.set(data);
        cv.resize(src, dst, new cv.Size(rw, 48), 0, 0, cv.INTER_LINEAR);
        return { data: new Uint8Array(dst.data), width: rw, height: 48 };
    } finally {
        drop([src, dst]);
    }
}

function ctcDecode(logits, T, C, charset) {
    const chars = C >= charset.length + 2 ? charset.concat([' ']) : charset;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.ctcArgmax) {
        const { idx, prob } = ncv.ctcArgmax(logits, T, C);
        let prev = -1, text = '', conf = 0, n = 0;
        for (let t = 0; t < T; t++) {
            const best = idx[t];
            if (best !== 0 && best !== prev) {
                const ch = chars[best - 1];
                if (ch && ch !== 'blank') text += ch;
                conf += prob[t];
                n++;
            }
            prev = best;
        }
        return { text, conf: n ? conf / n : 0 };
    }
    // PP-OCRv6 tiny already returns probabilities. Softmax of those is almost uniform.
    let peekSum = 0, peekMax = -Infinity;
    for (let c = 0; c < C; c++) {
        const v = logits[c];
        if (v > peekMax) peekMax = v;
        peekSum += v;
    }
    const ready = peekMax <= 1.01 && peekSum > 0.5 && peekSum < 1.5;
    let prev = -1, text = '', conf = 0, n = 0;
    const row = ready ? null : new Float64Array(C);
    for (let t = 0; t < T; t++) {
        const base = t * C;
        let best = 0, bestP = -1;
        if (ready) {
            for (let c = 0; c < C; c++) {
                const p = logits[base + c];
                if (p > bestP) { bestP = p; best = c; }
            }
        } else {
            let m = -Infinity;
            for (let c = 0; c < C; c++) if (logits[base + c] > m) m = logits[base + c];
            let sum = 0;
            for (let c = 0; c < C; c++) { row[c] = Math.exp(logits[base + c] - m); sum += row[c]; }
            for (let c = 0; c < C; c++) {
                const p = row[c] / sum;
                if (p > bestP) { bestP = p; best = c; }
            }
        }
        if (best !== 0 && best !== prev) {
            const ch = chars[best - 1];
            if (ch && ch !== 'blank') text += ch;
            conf += bestP;
            n++;
        }
        prev = best;
    }
    return { text, conf: n ? conf / n : 0 };
}

function ctcDecodeArgmax(idxArr, probArr, offset, T, chars) {
    let prev = -1, text = '', conf = 0, n = 0;
    for (let t = 0; t < T; t++) {
        const best = Number(idxArr[offset + t]);
        if (best !== 0 && best !== prev) {
            const ch = chars[best - 1];
            if (ch && ch !== 'blank') text += ch;
            conf += probArr[offset + t];
            n++;
        }
        prev = best;
    }
    return { text, conf: n ? conf / n : 0 };
}

async function recognizeLinesOnce(lines) {
    if (!lines.length) return [];
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    let n = 0, maxW = 0, batch = null;
    if (ncv?.prepRecBatch) {
        const pb = ncv.prepRecBatch(lines);
        n = pb.n;
        maxW = pb.maxW;
        batch = pb.batch;
        if (!n) return [];
    } else {
        const prepped = lines.map(prepLine).filter((l) => l.width >= 2 && l.height >= 2);
        if (!prepped.length) return [];
        for (const l of prepped) if (l.width > maxW) maxW = l.width;
        if (maxW % 8) maxW += 8 - (maxW % 8);
        n = prepped.length;
        batch = new Float32Array(n * 3 * 48 * maxW);
        for (let i = 0; i < n; i++) {
            const { data, width } = prepped[i];
            for (let y = 0; y < 48; y++) {
                for (let x = 0; x < width; x++) {
                    const p = (y * width + x) * 3;
                    for (let c = 0; c < 3; c++) {
                        batch[((i * 3 + c) * 48 + y) * maxW + x] = (data[p + c] / 255 - 0.5) / 0.5;
                    }
                }
            }
        }
    }
    const { ort, rec, charset } = runtime;
    const tensor = new ort.Tensor('float32', batch, [n, 3, 48, maxW]);
    const out = await rec.run({ [rec.inputNames[0]]: tensor });
    if (rec.outputNames.length >= 2 && out.idx && out.prob) {
        const idxT = out.idx;
        const probT = out.prob;
        const T = idxT.dims[idxT.dims.length - 1];
        const chars = (out._C != null && out._C < charset.length + 2) ? charset : charset.concat([' ']);
        const linesOut = [];
        for (let i = 0; i < n; i++) {
            linesOut.push(ctcDecodeArgmax(idxT.data, probT.data, i * T, T, chars));
        }
        return linesOut;
    }
    const pred = out[rec.outputNames[0]];
    const dims = pred.dims;
    const logits = pred.data;
    const linesOut = [];
    if (dims[0] === n) {
        const T = dims[1], C = dims[2];
        for (let i = 0; i < n; i++) linesOut.push(ctcDecode(logits.subarray(i * T * C, (i + 1) * T * C), T, C, charset));
    } else if (dims.length === 3 && dims[1] === n) {
        const T = dims[0], C = dims[2];
        for (let i = 0; i < n; i++) {
            const slice = new Float32Array(T * C);
            for (let t = 0; t < T; t++) slice.set(logits.subarray((t * n + i) * C, (t * n + i + 1) * C), t * C);
            linesOut.push(ctcDecode(slice, T, C, charset));
        }
    } else {
        linesOut.push(ctcDecode(logits, dims[dims.length - 2], dims[dims.length - 1], charset));
    }
    return linesOut;
}

async function recognizeLines(lines) {
    if (!lines || !lines.length) return [];
    const maxChunk = 12;
    const runChunked = async (arr) => {
        if (arr.length <= maxChunk) return recognizeLinesOnce(arr);
        const res = [];
        for (let i = 0; i < arr.length; i += maxChunk) {
            const sub = await recognizeLinesOnce(arr.slice(i, i + maxChunk));
            for (const x of sub) res.push(x);
        }
        return res;
    };
    // Native prepRecBatch clamps max width to 320px; keeping all lines together preserves
    // right-edge CTC padding on dense multi-line crops (e.g. WOTC Pokemon bottom-right).
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.prepRecBatch) return runChunked(lines);
    if (lines.length < 4) return recognizeLinesOnce(lines);
    // Prevent one wide copyright/fallback line from padding 10+ short collector lines up to W=576/1280.
    let minW = Infinity, maxW = 0;
    const estW = new Int32Array(lines.length);
    for (let i = 0; i < lines.length; i++) {
        const l = lines[i];
        const h = Math.max(1, l?.height | 0);
        const w = Math.max(1, l?.width | 0);
        const rw = Math.max(4, Math.round((w * 48) / h));
        estW[i] = rw;
        if (rw < minW) minW = rw;
        if (rw > maxW) maxW = rw;
    }
    if (maxW < 384 || minW > 224) return runChunked(lines);
    const narrow = [], narrowIdx = [];
    const wide = [], wideIdx = [];
    for (let i = 0; i < lines.length; i++) {
        if (estW[i] <= 288) { narrow.push(lines[i]); narrowIdx.push(i); }
        else { wide.push(lines[i]); wideIdx.push(i); }
    }
    if (!narrow.length || !wide.length) return runChunked(lines);
    const out = new Array(lines.length);
    const rN = await runChunked(narrow);
    for (let i = 0; i < narrowIdx.length; i++) out[narrowIdx[i]] = rN[i];
    const rW = await runChunked(wide);
    for (let i = 0; i < wideIdx.length; i++) out[wideIdx[i]] = rW[i];
    return out;
}

/** FNV-1a of the crop pixels. Same pick + same pixels replay without Paddle. */
function ocrCacheKey(image, game) {
    const data = image?.data;
    const w = image?.width | 0;
    const h = image?.height | 0;
    if (!data || !w || !h || data.length < w * h) return '';
    let hash = 2166136261;
    for (let i = 0; i < data.length; i++) {
        hash ^= data[i];
        hash = Math.imul(hash, 16777619);
    }
    const pick = globalThis.nspOcrPickId || '';
    return `${pick}|${game}|${w}x${h}|${(hash >>> 0).toString(16)}`;
}

function ocrCacheHit(key) {
    const cache = globalThis.nspOcrCache;
    if (!key || !cache || typeof cache !== 'object') return null;
    const hit = cache[key];
    if (!hit || typeof hit !== 'object') return null;
    return { text: hit.text || '', number: hit.number || '', conf: Number(hit.conf) || 0, ms: 0, nDet: hit.nDet || 0, skipped: !!hit.skipped, cached: true };
}

function ocrCacheStore(key, result) {
    const cache = globalThis.nspOcrCache;
    if (!key || !cache || typeof cache !== 'object' || !result) return;
    cache[key] = {
        text: result.text || '',
        number: result.number || '',
        conf: Number(result.conf) || 0,
        nDet: result.nDet || 0,
        skipped: !!result.skipped,
    };
    if (typeof globalThis.nspOcrCacheNote === 'function') globalThis.nspOcrCacheNote();
}

export async function recognizeCorner(image, game) {
    const layout = layoutFor(game);
    if (!layout || !layout.ocr) return { text: '', number: '', conf: 0, ms: 0, nDet: 0, skipped: true };
    const hasCache = Boolean(globalThis.nspOcrCache && typeof globalThis.nspOcrCache === 'object');
    const cacheKey = hasCache ? ocrCacheKey(image, game) : '';
    const cached = cacheKey ? ocrCacheHit(cacheKey) : null;
    if (cached) return cached;
    await loadOcr();
    if (!cv && typeof document !== 'undefined') await cvReady(pickSrc());
    if (!cv) throw new Error('OpenCV is not ready (setCv before recognizeCorner)');
    const t0 = performance.now();
    const w = image.width, h = image.height;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    let bgr, prep;
    if (ncv?.prepDetTensor) {
        const { rw, rh } = detSize(w, h);
        const pd = ncv.prepDetTensor(image.data, w, h, channelsOf(image), rw, rh);
        bgr = pd.bgr;
        prep = { input: pd.input, rw, rh, owned: [], src: null, bgr, w, h };
    } else {
        bgr = toBGR(image);
        prep = detectLines(bgr, w, h);
    }
    let crops = [];
    let nDet = 0;
    try {
        const { ort, det } = runtime;
        const tensor = new ort.Tensor('float32', prep.input, [1, 3, prep.rh, prep.rw]);
        const out = await det.run({ [det.inputNames[0]]: tensor });
        const pred = out[det.outputNames[0]];
        const mh = pred.dims[pred.dims.length - 2];
        const mw = pred.dims[pred.dims.length - 1];
        const boxes = await boxesFromMap(pred.data, mw, mh, w, h);
        nDet = boxes.length;
        for (const b of boxes) {
            const crop = warpBox(prep, b.box);
            if (crop && crop.width >= 2 && crop.height >= 2) crops.push(crop);
        }
    } finally {
        drop(prep.owned);
    }
    if (!crops.length) crops = [{ data: bgr, width: w, height: h }];
    const recs = await recognizeLines(crops);
    const text = recs.map((r) => r.text).filter((t) => t && t.trim()).join('\n');
    const number = parseNumber(text, typeof game === 'string' ? game : layout);
    let conf = 0;
    if (number) {
        const hit = recs.filter((r) => numberExact(r.text, number));
        const used = hit.length ? hit : recs;
        conf = used.reduce((s, r) => s + r.conf, 0) / used.length;
    }
    const result = { text, number, conf, ms: performance.now() - t0, nDet, skipped: false };
    if (cacheKey) ocrCacheStore(cacheKey, result);
    return result;
}

// Direct-to-REC fast path for tight single-line strips (YGO set codes, OP corner, YGO edition):
// skips DBNet detection completely (DET = 0ms) and feeds crops directly into batched REC.
// Callers verify candidate/edition hit and fall back to recognizeCorner(sBatch) on miss.
export async function recognizeDirectBatch(images, game) {
    if (!Array.isArray(images) || !images.length) return [];
    const layout = layoutFor(game);
    if (!layout || !layout.ocr) {
        return images.map(() => ({ text: '', number: '', conf: 0, ms: 0, nDet: 0, skipped: true }));
    }
    await loadOcr();
    const t0 = performance.now();
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    const lines = [];
    const lineIdx = [];
    for (let i = 0; i < images.length; i++) {
        const im = images[i];
        if (!im?.data || im.width < 2 || im.height < 2) continue;
        const ch = channelsOf(im);
        if (ncv?.prepRecBatch && (ch === 3 || ch === 4)) {
            lines.push({ data: im.data, width: im.width, height: im.height, channels: ch, rgb: true });
        } else {
            lines.push({ data: toBGR(im), width: im.width, height: im.height });
        }
        lineIdx.push(i);
    }
    const results = images.map(() => ({ text: '', number: '', conf: 0, ms: 0, nDet: 0, skipped: false }));
    if (!lines.length) return results;
    const recs = await recognizeLines(lines);
    const msPer = (performance.now() - t0) / Math.max(1, images.length);
    for (let k = 0; k < lineIdx.length; k++) {
        const r = recs[k];
        const text = String(r?.text || '').trim();
        const number = parseNumber(text, typeof game === 'string' ? game : layout);
        const conf = number ? (r?.conf || 0) : 0;
        results[lineIdx[k]] = { text, number, conf, ms: msPer, nDet: 0, skipped: false };
    }
    return results;
}

export async function recognizeCornersBatch(images, game) {
    if (!Array.isArray(images) || !images.length) return [];
    if (images.length === 1) return [await recognizeCorner(images[0], game)];
    const layout = layoutFor(game);
    if (!layout || !layout.ocr) {
        return images.map(() => ({ text: '', number: '', conf: 0, ms: 0, nDet: 0, skipped: true }));
    }
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (!ncv?.prepDetBatch) {
        const out = [];
        for (const img of images) out.push(await recognizeCorner(img, game));
        return out;
    }
    const hasCache = Boolean(globalThis.nspOcrCache && typeof globalThis.nspOcrCache === 'object');
    const results = new Array(images.length);
    const cacheKeys = new Array(images.length);
    const pending = [];
    for (let i = 0; i < images.length; i++) {
        const key = hasCache ? ocrCacheKey(images[i], game) : '';
        cacheKeys[i] = key;
        const hit = key ? ocrCacheHit(key) : null;
        if (hit) results[i] = hit;
        else pending.push(i);
    }
    if (!pending.length) return results;
    await loadOcr();
    if (!cv && typeof document !== 'undefined') await cvReady(pickSrc());
    if (!cv) throw new Error('OpenCV is not ready (setCv before recognizeCornersBatch)');

    const t0 = performance.now();
    const groups = new Map();
    for (const idx of pending) {
        const img = images[idx];
        const { rw, rh } = detSize(img.width, img.height);
        const gk = `${rw}x${rh}`;
        let g = groups.get(gk);
        if (!g) { g = { rw, rh, idxs: [] }; groups.set(gk, g); }
        g.idxs.push(idx);
    }

    const { ort, det } = runtime;
    const allLines = [];
    const itemMeta = [];
    for (const g of groups.values()) {
        const B = g.idxs.length;
        const gImgs = g.idxs.map((idx) => images[idx]);
        const pd = ncv.prepDetBatch(gImgs, g.rw, g.rh);
        const tensor = new ort.Tensor('float32', pd.input, [B, 3, g.rh, g.rw]);
        const out = await det.run({ [det.inputNames[0]]: tensor });
        const pred = out[det.outputNames[0]];
        const mh = pred.dims[pred.dims.length - 2];
        const mw = pred.dims[pred.dims.length - 1];
        if (typeof ncv.ocrDetToRecLines === 'function') {
            const ws = gImgs.map((im) => im.width);
            const hs = gImgs.map((im) => im.height);
            const fused = ncv.ocrDetToRecLines(pred.data, B, mh, mw, pd.bgrs, ws, hs);
            let off = 0;
            for (let b = 0; b < B; b++) {
                const start = allLines.length;
                const cnt = fused.counts[b];
                for (let k = 0; k < cnt; k++) allLines.push(fused.lines[off++]);
                itemMeta.push({ idx: g.idxs[b], start, count: cnt, nDet: fused.nDets[b] });
            }
        } else {
            const mapPlane = mh * mw;
            for (let b = 0; b < B; b++) {
                const idx = g.idxs[b];
                const img = images[idx];
                const bgr = pd.bgrs[b];
                const slice = pred.data.subarray(b * mapPlane, (b + 1) * mapPlane);
                const boxes = await boxesFromMap(slice, mw, mh, img.width, img.height);
                const prepObj = { bgr, w: img.width, h: img.height };
                const start = allLines.length;
                for (const bx of boxes) {
                    const crop = warpBox(prepObj, bx.box);
                    if (crop && crop.width >= 2 && crop.height >= 2) allLines.push(crop);
                }
                if (allLines.length === start) {
                    allLines.push({ data: bgr, width: img.width, height: img.height });
                }
                itemMeta.push({ idx, start, count: allLines.length - start, nDet: boxes.length });
            }
        }
    }

    const allRecs = await recognizeLines(allLines);
    const totalMs = performance.now() - t0;
    const perMs = totalMs / Math.max(1, itemMeta.length);
    for (const m of itemMeta) {
        const recs = allRecs.slice(m.start, m.start + m.count);
        const text = recs.map((r) => r.text).filter((t) => t && t.trim()).join('\n');
        const number = parseNumber(text, typeof game === 'string' ? game : layout);
        let conf = 0;
        if (number) {
            const hit = recs.filter((r) => numberExact(r.text, number));
            const used = hit.length ? hit : recs;
            conf = used.reduce((s, r) => s + r.conf, 0) / used.length;
        }
        const res = { text, number, conf, ms: perMs, nDet: m.nDet, skipped: false };
        if (cacheKeys[m.idx]) ocrCacheStore(cacheKeys[m.idx], res);
        results[m.idx] = res;
    }
    return results;
}

export async function recognizeCard(card, game) {
    const layout = layoutFor(game);
    if (!layout || !layout.ocr) return recognizeCorner(card, game);
    return recognizeCorner(cropPixels(card, layout.region), game);
}
