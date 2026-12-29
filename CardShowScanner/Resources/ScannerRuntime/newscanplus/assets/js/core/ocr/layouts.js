/**
 * layouts.js - collector-corner crops and number parsers (lab reports/ocr.md round 2).
 *
 * Fractions are of the straightened card. The fit is `newscanplus-lab/data/ocr/corners.json`
 * (PP-OCRv4 det on clean 1000w scans, boxes whose recognition contained the catalog number).
 * Generic and Yu-Gi-Oh do not OCR: Yu-Gi-Oh's gold code was 0% (the detector locks the ATK line).
 * Its region is kept for corner NCC only.
 *
 * Game keys: layout names (pokemon, mtg, lorcana, onepiece, yugioh, generic) and the registry
 * keys from core/games.php (`tcgp:1`, `tcgp:3`, `tcgp:68`, `tcgp:71`, `tcgp:2`, `tcgp:85`, `tcgt:6`, `tcgt:7`).
 * `magic` is accepted as `mtg`.
 *
 * Exports
 *   OCR_W, OCR_H                         600x840 warp the corner is cropped from. Never the 200x280 hash warp.
 *   LAYOUTS, layoutFor(game) -> Layout|null
 *   cropPixels(img, region) -> {data, width, height, channels}
 *   normNumber, canonNumber, numberExact, numbersMatch, parseNumber, fractionsIn
 * Layout: { key, region:[x,y,w,h], ocr, numberRe }
 *   ocr false -> do not run the recogniser (yugioh). region null -> nothing (generic).
 */
export const OCR_W = 600;
export const OCR_H = 840;

const FRACTION_RE = String.raw`[0-9]{1,3}[0-9A-Za-z]?/[0-9]{2,3}|(?<![0-9])[0-9]{2}\s+[0-9]{2}(?![0-9])`;
const COLLECTOR_RE = String.raw`(?<![0-9])(?:(?<![A-Z])[0-9]{2}|[0-9]{3,4})(?![A-Z0-9])`;
const ONEPIECE_RE = String.raw`(?:PRB|OP|EB|ST)[0-9]{1,3}-[0-9]{1,3}|P-[0-9]{1,3}|(?<![A-Z])P[0-9]{1,3}-[0-9]{1,3}`;
const YUGIOH_RE = String.raw`[A-Z0-9]{2,10}-[A-Z0-9]{2,12}`;
const RIFTBOUND_RE = String.raw`[0-9]{1,3}[A-Za-z]?/[0-9]{2,3}|\b(?:R0[1-6][A-Za-z]?|T0[1-9])\b`;
const FAB_RE = String.raw`\b[A-Z]{3}[0-9]{3}\b`;
const SWU_RE = String.raw`[0-9]{1,3}/[0-9]{2,3}|(?<![0-9])[0-9]{3}(?![0-9])`;
const PALWORLD_RE = String.raw`\bEBP[0-9]{2}-[0-9]{3}(?:SR|UR|AR|P)?\b`;
const KPOP_RE = String.raw`\bKPDH[0-9]{2}-[A-Z]{1,4}-[0-9]{3}\b`;

export const LAYOUTS = {
    pokemon: {
        key: 'pokemon',
        region: [0.0461, 0.9134, 0.282, 0.0815],
        altRegions: [[0.672, 0.9134, 0.282, 0.0815]], // pre-Sun & Moon (BW / XY and older): number at the bottom right
        ocr: true,
        kind: 'fraction',
        numberRe: FRACTION_RE,
    },
    mtg: {
        key: 'mtg',
        region: [0.02, 0.88, 0.55, 0.11],
        altRegions: [[0.02, 0.90, 0.72, 0.09]],
        ocr: true,
        kind: 'collector',
        numberRe: COLLECTOR_RE,
    },
    lorcana: {
        key: 'lorcana',
        region: [0.002, 0.905, 0.34, 0.095],
        altRegions: [
            [0.01, 0.90, 0.36, 0.095],
            [0.86, 0.75, 0.135, 0.245, 90],  // Landscape Location card scanned portrait (90° CCW): collector line on bottom-right edge
            [0.005, 0.005, 0.135, 0.245, -90], // Landscape Location card scanned portrait (90° CW): collector line on top-left edge
        ],
        ocr: true,
        kind: 'fraction',
        numberRe: FRACTION_RE,
    },
    riftbound: { key: 'riftbound', region: [0.02, 0.91, 0.45, 0.08], ocr: true, kind: 'riftbound', numberRe: RIFTBOUND_RE },
    onepiece: { key: 'onepiece', region: [0.73, 0.92, 0.24, 0.07], ocr: true, kind: 'onepiece', numberRe: ONEPIECE_RE },
    fab: { key: 'fab', region: [0.02, 0.91, 0.48, 0.08], ocr: true, kind: 'fab', numberRe: FAB_RE },
    swu: {
        key: 'swu',
        region: [0.70, 0.90, 0.295, 0.095],
        altRegions: [
            [0.80, 0.90, 0.195, 0.095],
            [0.855, 0.915, 0.14, 0.080, 'swu-inv'],
            [0.855, 0.915, 0.14, 0.080, 'swu-pos'],
            [0.880, 0.925, 0.095, 0.044, 'swu-fix-inv'],
            [0.895, 0.947, 0.065, 0.030, 'swu-fix-pos'],
            [0.895, 0.005, 0.100, 0.285, 90],  // Landscape Leader/Base scanned portrait (90° CCW): footer on top-right edge
            [0.005, 0.710, 0.100, 0.285, -90], // Landscape Leader/Base scanned portrait (90° CW): footer on bottom-left edge
        ],
        ocr: true,
        kind: 'swu',
        numberRe: SWU_RE,
    },
    palworld: { key: 'palworld', region: [0.02, 0.91, 0.38, 0.08], ocr: true, kind: 'palworld', numberRe: PALWORLD_RE },
    kpop: { key: 'kpop', region: [0.0, 0.72, 1.0, 0.28], altRegions: [[0.0, 0.80, 0.65, 0.20]], ocr: true, kind: 'kpop', numberRe: KPOP_RE },
    yugioh: {
        key: 'yugioh',
        region: [0.65, 0.696, 0.26, 0.032],
        altRegions: [
            [0.66, 0.704, 0.25, 0.032], // Standard modern set-code line
            [0.65, 0.715, 0.26, 0.034], // Classic / Series 1-8 under-art set-code line
            [0.65, 0.726, 0.26, 0.034], // Slightly lower classic set-code line
            [0.65, 0.736, 0.27, 0.034], // Lower under-art set-code line (watch/camera framing)
            [0.52, 0.703, 0.28, 0.032], // Link monster under-art set-code line (left of Link-Rating arrow)
            [0.52, 0.714, 0.28, 0.032], // Link monster lower set-code line
            [0.06, 0.892, 0.28, 0.034], // Pendulum monster bottom-left set-code line
            [0.06, 0.902, 0.28, 0.034], // Pendulum monster lower bottom-left set-code line
            [0.05, 0.922, 0.30, 0.045], // Pendulum monster low bottom-left set-code line
        ],
        nccRegion: [0.76, 0.915, 0.24, 0.085],
        ocr: true,
        kind: 'yugioh',
        numberRe: YUGIOH_RE,
    },
    grandarchive: {
        key: 'grandarchive',
        region: [0.01, 0.945, 0.42, 0.055],
        altRegions: [[0.01, 0.935, 0.48, 0.065]],
        ocr: true,
        kind: 'grandarchive',
    },
};

const ALIAS = {
    pokemon: 'pokemon', 'tcgp:3': 'pokemon', 'tcgp:85': 'pokemon', 'tcgt:6': 'pokemon', 'tcgt:7': 'pokemon',
    mtg: 'mtg', magic: 'mtg', 'tcgp:1': 'mtg',
    lorcana: 'lorcana', 'tcgp:71': 'lorcana',
    riftbound: 'riftbound', 'tcgp:89': 'riftbound',
    onepiece: 'onepiece', 'one-piece': 'onepiece', 'tcgp:68': 'onepiece',
    fab: 'fab', 'tcgp:62': 'fab',
    swu: 'swu', 'tcgp:79': 'swu',
    palworld: 'palworld', 'tcgp:91': 'palworld',
    kpop: 'kpop', 'tcgt:42163': 'kpop',
    yugioh: 'yugioh', 'yu-gi-oh': 'yugioh', ygo: 'yugioh', 'tcgp:2': 'yugioh',
    grandarchive: 'grandarchive', 'grand-archive': 'grandarchive', ga: 'grandarchive', 'tcgp:74': 'grandarchive',
};

export function layoutFor(game) {
    const key = ALIAS[String(game || '').trim().toLowerCase()];
    return key ? LAYOUTS[key] : null;
}

function rotatePixels90(img, dir) {
    const { data, width: w, height: h, channels: ch } = img;
    const out = new Uint8Array(w * h * ch);
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            const dx = dir > 0 ? (h - 1 - y) : y;
            const dy = dir > 0 ? x : (w - 1 - x);
            const si = (y * w + x) * ch;
            const di = (dy * h + dx) * ch;
            for (let c = 0; c < ch; c++) out[di + c] = data[si + c];
        }
    }
    return { data: out, width: h, height: w, channels: ch };
}

function enhanceSwuLuma(sub, cw, chh, ch, { invert = true, gamma = 1.05, sharp = 0.7, scale = 2, pad = 8 }) {
    const sorted = Float32Array.from(sub).sort();
    const lo = sorted[Math.floor(sorted.length * 0.20)];
    const hi = sorted[Math.floor(sorted.length * 0.99)];
    const span = Math.max(15, hi - lo);
    const norm = new Float32Array(cw * chh);
    for (let i = 0; i < cw * chh; i++) {
        let t = Math.max(0, Math.min(1, (sub[i] - lo) / span));
        if (gamma !== 1.0) t = Math.pow(t, gamma);
        norm[i] = (invert ? (1 - t) : t) * 255;
    }
    const sh = new Float32Array(cw * chh);
    for (let y = 0; y < chh; y++) {
        for (let x = 0; x < cw; x++) {
            let v = norm[y * cw + x];
            if (sharp > 0) {
                let s = 0, c = 0;
                for (let dy = -1; dy <= 1; dy++) {
                    for (let dx = -1; dx <= 1; dx++) {
                        const yy = Math.max(0, Math.min(chh - 1, y + dy));
                        const xx = Math.max(0, Math.min(cw - 1, x + dx));
                        s += norm[yy * cw + xx];
                        c++;
                    }
                }
                v = v + sharp * (v - s / c);
            }
            sh[y * cw + x] = Math.max(0, Math.min(255, v));
        }
    }
    const uw = Math.round(cw * scale);
    const uh = Math.round(chh * scale);
    const pw = uw + 2 * pad;
    const ph = uh + 2 * pad;
    const bg = invert ? 255 : 0;
    const out = new Uint8Array(pw * ph * ch);
    for (let y = 0; y < ph; y++) {
        const fy0 = (y - pad + 0.5) / scale - 0.5;
        for (let x = 0; x < pw; x++) {
            const fx0 = (x - pad + 0.5) / scale - 0.5;
            let v = bg;
            if (y >= pad && y < pad + uh && x >= pad && x < pad + uw) {
                const ix0 = Math.max(0, Math.min(cw - 1, Math.floor(fx0)));
                const ix1 = Math.min(cw - 1, ix0 + 1);
                const iy0 = Math.max(0, Math.min(chh - 1, Math.floor(fy0)));
                const iy1 = Math.min(chh - 1, iy0 + 1);
                const fx = Math.max(0, Math.min(1, fx0 - ix0));
                const fy = Math.max(0, Math.min(1, fy0 - iy0));
                v = (sh[iy0 * cw + ix0] * (1 - fx) + sh[iy0 * cw + ix1] * fx) * (1 - fy)
                    + (sh[iy1 * cw + ix0] * (1 - fx) + sh[iy1 * cw + ix1] * fx) * fy;
            }
            const p = Math.max(0, Math.min(255, Math.round(v)));
            const o = (y * pw + x) * ch;
            out[o] = p;
            if (ch > 1) out[o + 1] = p;
            if (ch > 2) out[o + 2] = p;
            if (ch === 4) out[o + 3] = 255;
        }
    }
    return { data: out, width: pw, height: ph, channels: ch };
}

/**
 * Isolate & contrast-enhance tiny white-on-black SWU bottom-right collector digits
 * (e.g. Hyperspace / Hyperspace Foil 3-digit footers beside `IC27-EN`) so PP-OCRv4 det+rec
 * resolves them reliably on 600x840 webcam warps.
 */
function transformSwuFooter(crop, mode) {
    const { width: W, height: H, data, channels: ch = 4 } = crop;
    const L = new Float32Array(W * H);
    for (let i = 0; i < W * H; i++) {
        const o = i * ch;
        L[i] = ch === 1 ? data[o] : (0.299 * data[o] + 0.587 * data[o + 1] + 0.114 * data[o + 2]);
    }
    if (mode === 'swu-fix-inv') return enhanceSwuLuma(L, W, H, ch, { invert: true, gamma: 1.2, sharp: 1.2, scale: 2, pad: 8 });
    if (mode === 'swu-fix-pos') return enhanceSwuLuma(L, W, H, ch, { invert: false, gamma: 1.0, sharp: 0.6, scale: 2, pad: 8 });
    const bh = Math.max(10, Math.round(H * 0.25));
    const bw = Math.max(18, Math.round(W * 0.34));
    let bestScore = -1e9;
    let bx = Math.round((W - bw) * 0.5);
    let by = Math.round((H - bh) * 0.5);
    const margin = 3;
    for (let y0 = margin; y0 + bh + margin <= H; y0++) {
        for (let x0 = margin; x0 + bw + margin <= W; x0++) {
            let bgSum = 0, bgN = 0, topMax = 0, rightMax = 0, botMax = 0;
            for (let x = x0; x < x0 + bw; x++) {
                const tv = L[(y0 - 2) * W + x];
                const bv = L[(y0 + bh + 1) * W + x];
                bgSum += tv + bv;
                bgN += 2;
                if (tv > topMax) topMax = tv;
                if (bv > botMax) botMax = bv;
            }
            for (let y = y0; y < y0 + bh; y++) {
                const lv = L[y * W + (x0 - 2)];
                const rv = L[y * W + (x0 + bw + 1)];
                bgSum += lv + rv;
                bgN += 2;
                if (rv > rightMax) rightMax = rv;
            }
            const bg = bgSum / bgN;
            if (bg > 95) continue;
            let stroke = 0, maxL = 0, hiCnt = 0;
            for (let y = y0; y < y0 + bh; y++) {
                const row = y * W;
                for (let x = x0 + 1; x < x0 + bw - 1; x++) {
                    const v = L[row + x];
                    if (v > maxL) maxL = v;
                    if (v > bg + 22) hiCnt++;
                    stroke += Math.abs(L[row + x + 1] - L[row + x - 1]);
                }
            }
            const contrast = maxL - bg;
            if (contrast < 18 || hiCnt < 8) continue;
            const meanStroke = stroke / ((bw - 2) * bh);
            const borderPen = Math.max(0, topMax - bg - 30) * 0.5
                + Math.max(0, rightMax - bg - 30) * 0.5
                + Math.max(0, botMax - bg - 30) * 0.3;
            const sc = meanStroke * 2.2 + Math.min(contrast, 110) * 0.25 - bg * 0.35 - borderPen;
            if (sc > bestScore) { bestScore = sc; bx = x0; by = y0; }
        }
    }
    const x0 = Math.max(0, bx - 4);
    const y0 = Math.max(0, by - 4);
    const x1 = Math.min(W, bx + bw + 4);
    const y1 = Math.min(H, by + bh + 4);
    const cw = x1 - x0;
    const chh = y1 - y0;
    const sub = new Float32Array(cw * chh);
    for (let y = 0; y < chh; y++) {
        for (let x = 0; x < cw; x++) sub[y * cw + x] = L[(y0 + y) * W + (x0 + x)];
    }
    if (mode === 'swu-inv') return enhanceSwuLuma(sub, cw, chh, ch, { invert: true, gamma: 1.05, sharp: 0.7, scale: 2, pad: 8 });
    return enhanceSwuLuma(sub, cw, chh, ch, { invert: false, gamma: 1.6, sharp: 0.7, scale: 2.2, pad: 8 });
}

function transformPokeFooter(crop, mode) {
    const { width: W, height: H, data, channels: ch = 4 } = crop;
    const L = new Float32Array(W * H);
    for (let i = 0; i < W * H; i++) {
        const o = i * ch;
        L[i] = ch === 1 ? data[o] : (0.299 * data[o] + 0.587 * data[o + 1] + 0.114 * data[o + 2]);
    }
    const sorted = Float32Array.from(L).sort();
    const lo = sorted[Math.floor(sorted.length * 0.05)];
    const hi = sorted[Math.floor(sorted.length * 0.98)];
    const span = Math.max(15, hi - lo);
    const invert = mode === 'poke-inv';
    const norm = new Float32Array(W * H);
    for (let i = 0; i < W * H; i++) {
        const t = Math.max(0, Math.min(1, (L[i] - lo) / span));
        norm[i] = (invert ? (1 - t) : t) * 255;
    }
    const out = new Uint8Array(W * H * ch);
    for (let y = 0; y < H; y++) {
        for (let x = 0; x < W; x++) {
            let v = norm[y * W + x];
            let s = 0, c = 0;
            for (let dy = -1; dy <= 1; dy++) {
                for (let dx = -1; dx <= 1; dx++) {
                    const yy = Math.max(0, Math.min(H - 1, y + dy));
                    const xx = Math.max(0, Math.min(W - 1, x + dx));
                    s += norm[yy * W + xx];
                    c++;
                }
            }
            v = v + 0.7 * (v - s / c);
            const p = Math.max(0, Math.min(255, Math.round(v)));
            const o = (y * W + x) * ch;
            out[o] = p;
            if (ch > 1) out[o + 1] = p;
            if (ch > 2) out[o + 2] = p;
            if (ch === 4) out[o + 3] = 255;
        }
    }
    return { data: out, width: W, height: H, channels: ch };
}

export function cropPixels(img, region) {
    const width = img.width, height = img.height;
    const [x, y, rw, rh, mode] = region;
    const x0 = Math.max(0, Math.min(width - 1, Math.round(width * x)));
    const y0 = Math.max(0, Math.min(height - 1, Math.round(height * y)));
    const x1 = Math.max(x0 + 1, Math.min(width, Math.round(width * (x + rw))));
    const y1 = Math.max(y0 + 1, Math.min(height, Math.round(height * (y + rh))));
    const w = x1 - x0, h = y1 - y0;
    let ch, out;
    if (typeof img.warpRoi === 'function') {
        ch = img.channels || 3;
        out = img.warpRoi(x0, y0, w, h);
    } else {
        ch = img.channels || (img.data.length / (width * height)) | 0;
        out = new Uint8Array(w * h * ch);
        const src = img.data;
        for (let row = 0; row < h; row++) {
            const s = ((y0 + row) * width + x0) * ch;
            out.set(src.subarray(s, s + w * ch), row * w * ch);
        }
    }
    const crop = { data: out, width: w, height: h, channels: ch };
    if (mode === 90 || mode === -90) return rotatePixels90(crop, mode);
    if (typeof mode === 'string' && mode.startsWith('swu-')) return transformSwuFooter(crop, mode);
    if (typeof mode === 'string' && mode.startsWith('poke-')) return transformPokeFooter(crop, mode);
    return crop;
}

// Lowercase t / i only: the recogniser reads the pre-M15 copyright-line "107/249" as "t07/249".
const CONFUSABLE = { O: '0', o: '0', I: '1', l: '1', '|': '1', t: '1', i: '1' };

function touchesDigit(ch) {
    return !!ch && (ch === '/' || ch === '-' || (ch >= '0' && ch <= '9'));
}

const NORM_CACHE_MAX = 8192;
const normNumCache = new Map();
const canonNumCache = new Map();

/** O/0 and l/I/|/t/i -> 1 only when the character touches a digit, slash, or hyphen. Set-code letters stay letters. */
export function normNumber(text) {
    const key = String(text || '');
    if (key.length <= 48) {
        const hit = normNumCache.get(key);
        if (hit !== undefined) return hit;
    }
    // Replace newlines with '#' only when two digit/confusable runs would otherwise merge across lines ("so1\n045/199", "tendril\n160/271").
    const spaced = key.replace(/([0-9OolIti|])\s*\n+\s*(?=[0-9OolIti|])/g, '$1#');
    const chars = [...spaced.replace(/\s+/g, '')];
    for (let i = 0; i < chars.length; i++) {
        const repl = CONFUSABLE[chars[i]];
        if (!repl) continue;
        // "t07/249" is a misread 107. A letter at the end of a word ("Coast 20", "tendril 160", "BaICLO1") is not that misread.
        if ((chars[i] === 't' || chars[i] === 'l' || chars[i] === 'i' || chars[i] === 'o' || chars[i] === 'I' || (chars[i] === 'O' && !/[Pp]/.test(chars[i - 1] || ''))) && /[A-Za-z]/.test(chars[i - 1] || '')) continue;
        if (touchesDigit(chars[i - 1]) || touchesDigit(chars[i + 1])) chars[i] = repl;
    }
    const out = chars.join('').toUpperCase();
    if (key.length <= 48) {
        if (normNumCache.size >= NORM_CACHE_MAX) normNumCache.clear();
        normNumCache.set(key, out);
    }
    return out;
}

/** Exact-match key: case, O/0, l/1, and leading zeros on each numeric run. */
export function canonNumber(text) {
    const key = String(text || '');
    if (key.length <= 48) {
        const hit = canonNumCache.get(key);
        if (hit !== undefined) return hit;
    }
    const out = normNumber(key).split(/([^0-9]+)/).map((part) => (/^[0-9]+$/.test(part) ? String(parseInt(part, 10)) : part)).join('');
    if (key.length <= 48) {
        if (canonNumCache.size >= NORM_CACHE_MAX) canonNumCache.clear();
        canonNumCache.set(key, out);
    }
    return out;
}

export function numberExact(ocrText, gt) {
    const got = canonNumber(ocrText);
    const want = canonNumber(gt);
    if (!got || !want) return false;
    if (got === want) return true;
    let start = 0;
    while (start <= got.length) {
        const i = got.indexOf(want, start);
        if (i < 0) return false;
        const before = i > 0 ? got[i - 1] : '';
        const after = i + want.length < got.length ? got[i + want.length] : '';
        const digit = (c) => c >= '0' && c <= '9';
        if ((!before || !digit(before)) && (!after || !digit(after))) return true;
        start = i + 1;
    }
    return false;
}

/** Basic Energy promos print `MEE 003` / `SVE 003` for the same number as `003`. */
function stripEnergyPrefix(s) {
    return String(s || '').trim().replace(/^(?:MEE|SVE)\s*(?=\d)/i, '');
}

/** Same collector number. A fraction matches a plain number by its numerator ('017/030' ~ '17'). */
export function numbersMatch(a, b) {
    const rawA = stripEnergyPrefix(a).replace(/^SWS(\d{3})$/i, 'SWSH$1'), rawB = stripEnergyPrefix(b).replace(/^SWS(\d{3})$/i, 'SWSH$1');
    const gemRe = /^(0[1-9]|[12][0-9])\s+(0[1-9]|[12][0-9])$/;
    if (gemRe.test(rawA) || gemRe.test(rawB)) {
        return rawA.replace(/\s+/g, ' ') === rawB.replace(/\s+/g, ' ');
    }
    const x = canonNumber(rawA), y = canonNumber(rawB);
    if (!x || !y) return false;
    if (x === y) return true;
    // Double-sided token numbers like "25 // 1" vs single-sided "25" do not share a single-face number,
    // except Flesh and Blood 6-char set+number codes ("HVY004" vs "HVY002 // HVY004").
    if (rawA.includes('//') !== rawB.includes('//')) {
        const split = rawA.includes('//') ? rawA : rawB;
        const single = rawA.includes('//') ? rawB : rawA;
        const fabCode = /^[A-Z]{3}\d{3}$/i;
        const parts = split.split('//').map((p) => p.trim());
        if (fabCode.test(single) && parts.length >= 2 && parts.every((p) => fabCode.test(p))) {
            const sc = canonNumber(single);
            return parts.some((p) => canonNumber(p) === sc);
        }
        return false;
    }
    if (x.includes('/') === y.includes('/')) return false;
    const num = (s) => (s.includes('/') ? s.slice(0, s.indexOf('/')) : s);
    return num(x) === num(y);
}

/** Every fraction in the text, canonical ('006/012' -> '6/12'), including ones bestFraction rejects as noise. */
export function fractionsIn(text) {
    return [...new Set((normNumber(text).match(new RegExp(FRACTION_RE, 'g')) || []).map(canonNumber))];
}

function bestFraction(text, game = '') {
    const raw = String(text || '');
    if (game === 'tcgt:6') {
        const gemClean = raw.replace(
            /(?<![0-9A-Za-z])([0-9OoIl|zZsS]{4})\s*\/\s*([0-9OoIl|zZsS]{2})[0-9A-Za-z]?(?![0-9])/,
            (_, num, den) => {
                const fix = (s) => s.replace(/[Oo]/g, '0').replace(/[Il|]/g, '1').replace(/[zZ]/g, '2').replace(/[sS]/g, '5');
                return `${fix(num)}/${fix(den)}`;
            },
        );
        const gemFrac = gemClean.match(/(?<![0-9A-Za-z])(0[1-9]|[12][0-9])(0[1-9]|[12][0-9])\s*\/\s*(?:0[1-9]|[12][0-9])(?![0-9])/);
        if (gemFrac) return `${gemFrac[1]} ${gemFrac[2]}`;
    }
    const gemMatch = raw.match(/(?<![0-9A-Za-z/©])(0[1-9]|[12][0-9])[ \t]+(0[1-9]|[12][0-9])(?![0-9A-Za-z/])/);
    const lorPromo = raw.match(/(?<![0-9A-Za-z])([0-9]{1,3})\s*\/\s*P[1-9]\b/i);
    const n = normNumber(raw);
    const fracs = n.match(/[0-9]{1,3}[A-Z]?\/[0-9]{2,3}/g) || [];
    let best = '', score = -999;
    for (const frac of fracs) {
        const [num, den] = frac.split('/');
        const ni = parseInt(num, 10), di = parseInt(den, 10);
        let s = (di >= 20 && di <= 999) ? 25 : -15;
        if (ni >= 1 && ni <= 500) s += 8;
        if (di <= 12 && ni <= 12) s -= 12;
        if (s > score) { best = frac; score = s; }
    }
    if (best && score >= 15) return canonNumber(best);
    // The slash between two 3-digit numbers is often read as the digit 1 ("167/182" -> "1671182").
    if (!fracs.length) {
        const glued = n.match(/(?<![0-9])([0-9]{3})1([0-9]{3})(?![0-9])/);
        if (glued) {
            const ni = parseInt(glued[1], 10);
            const di = parseInt(glued[2], 10);
            if (ni >= 1 && ni <= 350 && di >= 50 && di <= 350 && ni <= di + 50) return canonNumber(`${glued[1]}/${glued[2]}`);
        }
    }
    if (lorPromo) return canonNumber(lorPromo[1]);
    if (gemMatch) return `${gemMatch[1]} ${gemMatch[2]}`;
    return '';
}

function bestRiftbound(text) {
    const raw = String(text || '').toUpperCase();
    const starFrac = raw.match(/\b([0-9]{1,3})\*\s*\/\s*([0-9]{2,3})\b/);
    if (starFrac) return `${parseInt(starFrac[1], 10)}*/${parseInt(starFrac[2], 10)}`;
    const frac = bestFraction(text);
    if (frac) return frac;
    const m = raw.match(/\b(R0[1-6][A-C]?|T0[1-9])\b/);
    return m ? m[1] : '';
}

function bestFab(text) {
    const raw = String(text || '').toUpperCase();
    const m = raw.match(/\b([A-Z]{3}[0-9O]{3})\b/);
    if (!m) return '';
    return m[1].slice(0, 3) + m[1].slice(3).replace(/O/g, '0');
}

function bestSwu(text) {
    const frac = bestFraction(text);
    if (frac) return frac;
    const raw = String(text || '');
    // Strip SWU set+lang tokens ("IC27-EN", "C27-N", "SOR-EN") so truncated "C27" is never
    // misread as an MTG Common rarity number. Hyperspace / Foil footers print a bare 3-digit number.
    const stripped = raw
        .replace(/(?<![A-Za-z0-9])[A-Za-z0-9]{1,5}\s*[-·•*.,:;]?\s*(?:EN|DE|FR|IT|ES|SP)(?![A-Za-z])/gi, ' ')
        .replace(/\b[A-Za-z]?[0-9]{2}\s*[-·•*.,:;]\s*[EN]\b/gi, ' ');
    const n = normNumber(stripped.replace(/\s+/g, '#'));
    const nums = [...n.matchAll(/(?<![0-9])([0-9]{3})(?![0-9])/g)]
        .map((m) => m[1])
        .filter((d) => !/^(?:19|20)[0-9]{2}$/.test(d));
    return nums.length ? canonNumber(nums[nums.length - 1]) : '';
}

// MTG collector line: modern "M 0375" (rarity letter + number); 2015-2019 "008/016 R" (number / set size: the
// numerator is the collector number); else the last 2-4 digit run that is not a year. The set-code token before
// the language ("J22 · EN", "M21 • EN") is dropped first: normNumber joins lines, and its digits read as a number.
const SET_LANG_RE = /(?<![A-Za-z0-9])[A-Za-z0-9]{2,5}\s*[·•*.,:;-]?\s*(?:EN|DE|FR|IT|ES|SP|PT|JA|JP|KO|KR|RU|CS|CT|PH|ZHS|ZHT)(?![A-Za-z])/g;
// Rarity-led modern line whose set code was not read ("M 0375 EN", or a planeswalker loyalty
// digit merged in: "4 M 0375 EN"). Exactly 4 digits, so a bare set size ("016 EN") still abstains.
const RARITY_LED_LANG_RE = /(?<![A-Za-z0-9])[MRULC]\s*([0-9]{4})\s*[·•*.,:;-]?\s*(?:EN|DE|FR|IT|ES|SP|PT|JA|JP|KO|KR|RU|CS|CT|PH|ZHS|ZHT)(?![A-Za-z])/;

function bestCollector(text) {
    const year = /^(?:19|20)[0-9]{2}$/;
    const led = String(text || '').match(RARITY_LED_LANG_RE);
    if (led && !year.test(led[1])) return canonNumber(led[1]);
    // Normalize punctured/confusable rarity-led runs ("c.0109", "c0oB9", "091/27sU") before stripping set+lang.
    const raw = String(text || '')
        .replace(SET_LANG_RE, '#')
        .replace(/(?<![A-Za-z0-9])([MRULC])[\s.,:;-]+(?=[0O0-9][0-9OolIti|BbSs]{1,3})/gi, '$1')
        .replace(/(?<=[0-9OolIti])[Bb](?=[0-9OolIti])/g, '8')
        .replace(/(?<=[0-9OolIti])[sS](?=[0-9OolItiA-Za-z])/g, '5')
        .replace(/\s*\/\s*/g, '/')
        .replace(/\s+/g, '#');
    const n = normNumber(raw);
    // A rarity letter glued to a 4-digit year ("c 2022" from the copyright line) is not a collector number.
    const rarity = [...n.matchAll(/(?<![A-Z0-9])[MRULC](?:0+([0-9]{2,3})|([1-9][0-9]{1,3}))(?![A-Z0-9])/g)]
        .map((m) => m[1] || m[2])
        .filter((d) => !year.test(d));
    if (rarity.length) return canonNumber(rarity[rarity.length - 1]);
    const frac = [...n.matchAll(/(?<![0-9])([0-9]{1,4})\/([0-9]{1,4})(?![0-9])/g)];
    if (frac.length) return canonNumber(frac[frac.length - 1][1]);
    const nums = [...n.matchAll(new RegExp(COLLECTOR_RE, 'g'))].map((m) => m[0]).filter((m) => !year.test(m));
    return nums.length ? canonNumber(nums[nums.length - 1]) : '';
}

function bestOnePiece(text) {
    const n = normNumber(text);
    const hits = [];
    for (const m of n.matchAll(new RegExp(ONEPIECE_RE, 'g'))) {
        let code = m[0];
        if (/^P[0-9]/.test(code)) code = 'O' + code;
        hits.push(code);
    }
    if (!hits.length) return '';
    hits.sort((a, b) => b.length - a.length);
    return canonNumber(hits[0]);
}

function bestCode(text, source) {
    const all = normNumber(text).match(new RegExp(source, 'g')) || [];
    if (!all.length) return '';
    all.sort((a, b) => b.length - a.length);
    return canonNumber(all[0]);
}

/** Catalog-comparable collector number, or '' when the text has none. */
export function parseNumber(text, game) {
    const layout = typeof game === 'string' || game == null ? layoutFor(game) : game;
    if (!layout) return '';
    if (layout.kind === 'fraction') return bestFraction(text, typeof game === 'string' ? game : '');
    if (layout.kind === 'riftbound') return bestRiftbound(text);
    if (layout.kind === 'fab') return bestFab(text);
    if (layout.kind === 'swu') return bestSwu(text);
    if (layout.kind === 'collector') return bestCollector(text);
    if (layout.kind === 'onepiece') return bestOnePiece(text);
    if (layout.kind === 'yugioh') return bestCode(text, YUGIOH_RE);
    if (layout.kind === 'palworld') return bestCode(text, PALWORLD_RE);
    if (layout.kind === 'kpop') return bestCode(text, KPOP_RE);
    if (layout.kind === 'grandarchive') {
        const m = String(text || '').toUpperCase().match(/\bEN\s*[-–—·•.]?\s*([0-9OolI]{1,4})\b/);
        if (m) return canonNumber(m[1].replace(/[Oo]/g, '0').replace(/[lI]/g, '1'));
        return '';
    }
    return '';
}
