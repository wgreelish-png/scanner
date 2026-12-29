/**
 * variants/onepiece.js — Dedicated single-image Base vs Reprint & Foil sibling disambiguator for One Piece (tcgp:68).
 *
 * Implements targeted subhash & structural alignment regions for resolving same-card-number One Piece
 * base vs reprint printings (`PRB-01`, `PRB-02`, `ST15+`, `SD01`, `LT-01`, `ST-31..36`, `OP-RP`, `OP-DD`, `OP-PR`):
 *   - R1  [0.960, 0.082, 0.025, 0.150]: Top-right vertical border artist credit + paintbrush/pencil icon
 *         (Era 1 OP01..OP05 / ST01..ST12 has paintbrush at y=0.086..0.103 and shifts artist name down;
 *          Era 2/3 PRB-01, PRB-02, ST15+ removes paintbrush icon and shifts artist name up).
 *   - R2a [0.960, 0.650, 0.025, 0.030]: Bottom-right vertical border "EN" block icon
 *         (y=0.656..0.680 above MADE IN JAPAN; dark ink on PRB-02, ST-21..ST-36, OP10+,
 *          pure white on OP01..OP09, PRB-01, ST-01..ST-20).
 *   - R3b [0.912, 0.932, 0.035, 0.028]: Block number devil-fruit circle (① vs ④ on ST-31..ST-36).
 *   - R4a [0.775, 0.730, 0.155, 0.105]: SD01 / LT-01 deck emblem stamp (Luffy/Ace/Koby/Zoro Deck).
 *   - R4b [0.600, 0.614, 0.310, 0.122]: Pre-Release / Release Event / Serial gold stamp.
 *   - R6a [0.070, 0.600, 0.860, 0.210] & R6b [0.200, 0.820, 0.600, 0.150]:
 *         Effect text box & Name/Trait bar subhash + stroke density + anisotropy
 *         (post-errata OP-RP, OP-DD Demo Deck, OP-PR stamps, and JP vs EN text box diffs).
 */

import { cv } from '../../core/cv.js';
import { numbersMatch } from '../../core/ocr/layouts.js';
import {
    findVariant,
    baseCardName,
    resizeArea200,
    extractReprintFeatures,
    dgVote,
    subhashDist,
} from './common.js';

export const GAME_KEY = 'tcgp:68';

export const ONEPIECE_ROIS = {
    // R1: Top-right vertical border artist credit + paintbrush icon (y=0.086..0.103)
    R1_ARTIST:      [0.960, 0.082, 0.025, 0.150],
    R1_PAINTBRUSH:  [0.956, 0.086, 0.030, 0.020],
    // R2a: Bottom-right vertical border "EN" block icon (y=0.656..0.680) + copyright tail
    // R2b: Vertical "NOT FOR SALE DEMO" on the right border. The letters often sit
    // just left of the old 2.3% strip, so the wide companion covers x 0.94..0.99, y 0.28..0.66.
    R2A_EN_ICON:    [0.960, 0.650, 0.025, 0.030],
    R2B_DEMO_TEXT:  [0.94, 0.28, 0.05, 0.38],
    R2B_DEMO_INK:   [0.955, 0.32, 0.035, 0.36],
    R2_COPYRIGHT:   [0.955, 0.640, 0.032, 0.280],
    // R3b: Bottom-right block number circle (① vs ④) + card number box
    R3B_BLOCK_NUM:  [0.912, 0.932, 0.035, 0.028],
    R3_CARD_ID:     [0.730, 0.920, 0.220, 0.050],
    // R4: Straw Hat / Deck emblem just above the effect box, plus the lower deck stamp,
    // Pre-Release / Release Event gold stamp zones
    R4_HAT_STAMP:   [0.755, 0.505, 0.165, 0.072],
    R4A_DECK_STAMP: [0.775, 0.730, 0.155, 0.105],
    R4B_PRE_STAMP:  [0.600, 0.614, 0.310, 0.122],
    R4C_RE_STAMP:   [0.655, 0.535, 0.265, 0.065],
    R4D_RE_LOW:     [0.655, 0.790, 0.265, 0.065],
    R4E_LEFT_STAMP: [0.080, 0.510, 0.450, 0.095],
    // R6a & R6b: Effect text box & Name/Trait bar (JP vs EN stroke density + errata diffs)
    R6A_TEXTBOX:    [0.070, 0.600, 0.860, 0.210],
    R6B_NAME_BAR:   [0.200, 0.820, 0.600, 0.150],
};

export const OP_PROMO_STAMP_RE = /\b(?:Judge Pack|Event Pack|Winner|Participation|Tournament|Championship|Finalist|Treasure Cup|Gold Stamped|Store 2-on-2|Offline Regional|Online Regional|(?:1st|2nd|3rd|4th|5th)\s+Anniversary|Pre-?Release)\b/i;
export const OP_RELEASE_EVENT_RE = /\b(?:Release Event|Pre-?Release|Judge Pack)\b/i;
export const OP_SUPER_PRE_RE = /\bSuper\s+Pre-?Release\b/i;
export const OP_DEMO_DECK_RE = /\b(?:Demo Deck|One Piece Demo Deck)\b/i;
export const OP_DECK_STAMP_RE = /\b(?:Set Sail Deck Set|Learn Together Deck Set)\b|\((?:Luffy|Ace|Zoro|Nami|Koby|Sabo|Shanks|Buggy|Blackbeard|Sanji|Law|Kid)\s+Deck\)/i;
export const OP_DASH_PACK_RE = /\bDash Pack\b/i;

/**
 * Resize an RGBA or RGB image to canonical 600x840 RGB (`INTER_AREA` when shrinking, `INTER_CUBIC` when enlarging).
 * Falls back to pure JS bilinear resize when OpenCV (`cv`) is not initialized in the current thread.
 */
export function toWarp600(img) {
    if (img.width === 600 && img.height === 840 && img.channels === 3) return img;
    const sw = img.width, sh = img.height;
    const ch = img.channels || (img.data.length === sw * sh * 4 ? 4 : 3);
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.resizeImage && sw > 0 && sh > 0) {
        const mode = (sw > 600 && sh > 840) ? 1 : 2; // 1=INTER_AREA, 2=INTER_CUBIC
        const out = ncv.resizeImage(img.data, sw, sh, ch, 600, 840, mode, 3);
        if (out) return { data: out, width: 600, height: 840, channels: 3 };
    }
    if (cv?.Mat && sw > 0 && sh > 0) {
        let src = null, rgb = null, dst = null;
        try {
            src = new cv.Mat(sh, sw, ch === 4 ? cv.CV_8UC4 : cv.CV_8UC3);
            src.data.set(img.data);
            rgb = new cv.Mat();
            if (ch === 4) cv.cvtColor(src, rgb, cv.COLOR_RGBA2RGB);
            else src.copyTo(rgb);
            dst = new cv.Mat();
            const interp = (sw > 600 && sh > 840) ? cv.INTER_AREA : cv.INTER_CUBIC;
            cv.resize(rgb, dst, new cv.Size(600, 840), 0, 0, interp);
            return { data: new Uint8Array(dst.data), width: 600, height: 840, channels: 3 };
        } catch {
            // fall through to JS bilinear resize
        } finally {
            src?.delete(); rgb?.delete(); dst?.delete();
        }
    }
    const W = 600, H = 840;
    const out = new Uint8Array(W * H * 3);
    const d = img.data;
    for (let y = 0; y < H; y++) {
        const fy = ((y + 0.5) * sh) / H - 0.5;
        const y0 = Math.max(0, Math.min(sh - 1, Math.floor(fy)));
        const y1 = Math.min(sh - 1, y0 + 1);
        const wy = Math.max(0, fy - y0);
        for (let x = 0; x < W; x++) {
            const fx = ((x + 0.5) * sw) / W - 0.5;
            const x0 = Math.max(0, Math.min(sw - 1, Math.floor(fx)));
            const x1 = Math.min(sw - 1, x0 + 1);
            const wx = Math.max(0, fx - x0);
            const i00 = (y0 * sw + x0) * ch, i01 = (y0 * sw + x1) * ch;
            const i10 = (y1 * sw + x0) * ch, i11 = (y1 * sw + x1) * ch;
            const di = (y * W + x) * 3;
            for (let c = 0; c < 3; c++) {
                const v0 = d[i00 + c] * (1 - wx) + d[i01 + c] * wx;
                const v1 = d[i10 + c] * (1 - wx) + d[i11 + c] * wx;
                out[di + c] = Math.round(v0 * (1 - wy) + v1 * wy);
            }
        }
    }
    return { data: out, width: W, height: H, channels: 3 };
}

function rotateRgba90(img, cw = true) {
    const sw = img.width, sh = img.height;
    const ch = img.channels || (img.data.length === sw * sh * 4 ? 4 : 3);
    const dw = sh, dh = sw;
    const out = new Uint8Array(dw * dh * ch);
    for (let y = 0; y < sh; y++) {
        for (let x = 0; x < sw; x++) {
            const dx = cw ? (sh - 1 - y) : y;
            const dy = cw ? x : (sw - 1 - x);
            const si = (y * sw + x) * ch;
            const di = (dy * dw + dx) * ch;
            for (let c = 0; c < ch; c++) out[di + c] = img.data[si + c];
        }
    }
    return { data: out, width: dw, height: dh, channels: ch, _noRot: true };
}

/**
 * Trim solid-black outer scanner margins (<= 10% per side) before warping a scan to 600x840.
 * Never trims dark-bordered cards: requires >= 85% near-black pixels along the edge.
 */
export function trimScanBlackMargins(img) {
    if (!img?.data || !img.width || !img.height) return img;
    const { data, width: W, height: H } = img;
    const ch = img.channels || (data.length === W * H * 4 ? 4 : 3);
    if (W < 100 || H < 140) return img;
    const isDarkCol = (x) => {
        let dark = 0, n = 0;
        for (let y = 0; y < H; y += 2) {
            const o = (y * W + x) * ch;
            if (data[o] <= 32 && data[o + 1] <= 32 && data[o + 2] <= 32) dark++;
            n++;
        }
        return n > 0 && dark / n >= 0.85;
    };
    const isDarkRow = (y) => {
        let dark = 0, n = 0;
        for (let x = 0; x < W; x += 2) {
            const o = (y * W + x) * ch;
            if (data[o] <= 32 && data[o + 1] <= 32 && data[o + 2] <= 32) dark++;
            n++;
        }
        return n > 0 && dark / n >= 0.85;
    };
    const maxX = Math.floor(W * 0.10), maxY = Math.floor(H * 0.10);
    let x0 = 0, x1 = W, y0 = 0, y1 = H;
    while (x0 < maxX && isDarkCol(x0)) x0++;
    while (x1 - 1 > W - maxX && isDarkCol(x1 - 1)) x1--;
    while (y0 < maxY && isDarkRow(y0)) y0++;
    while (y1 - 1 > H - maxY && isDarkRow(y1 - 1)) y1--;
    if (x0 === 0 && x1 === W && y0 === 0 && y1 === H) return img;
    const nw = x1 - x0, nh = y1 - y0;
    if (nw < W * 0.80 || nh < H * 0.80) return img;
    const out = new Uint8Array(nw * nh * ch);
    for (let y = 0; y < nh; y++) {
        out.set(data.subarray(((y0 + y) * W + x0) * ch, ((y0 + y) * W + x1) * ch), y * nw * ch);
    }
    return { data: out, width: nw, height: nh, channels: ch };
}

const opFeatMemo = new WeakMap();

/**
 * Extract 600x840 grayscale + high-pass (hp1, hp3) + stroke anisotropy + 200x280 reprint features for One Piece.
 */
export function extractOnePieceFeatures(img, opts = null) {
    const canMemo = !opts && img?.data && typeof img.data === 'object';
    if (canMemo) {
        const hit = opFeatMemo.get(img.data);
        if (hit && hit.rawW === img.width && hit.rawH === img.height) return hit;
    }
    const srcImg = opts?.trimBlackEdges ? trimScanBlackMargins(img) : img;
    const w600 = toWarp600(srcImg);
    const W = 600, H = 840, N = W * H;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    let gray, hp1, hp3, strokeR6a, strokeR6b;
    if (ncv?.opExtract600) {
        const ext = ncv.opExtract600(w600.data);
        gray = ext.gray;
        hp1 = ext.hp1;
        hp3 = ext.hp3;
        strokeR6a = ext.strokeR6a;
        strokeR6b = ext.strokeR6b;
    } else {
        gray = new Float32Array(N);
        const d = w600.data;
        for (let i = 0; i < N; i++) {
            gray[i] = 0.299 * d[i * 3] + 0.587 * d[i * 3 + 1] + 0.114 * d[i * 3 + 2];
        }
        hp1 = boxHighPass(gray, W, H, 2);
        hp3 = boxHighPass(gray, W, H, 5);
        strokeR6a = computeTextStrokeStats(hp1, W, H, ONEPIECE_ROIS.R6A_TEXTBOX);
        strokeR6b = computeTextStrokeStats(hp1, W, H, ONEPIECE_ROIS.R6B_NAME_BAR);
    }

    let f200Rgba = opts?.preRgba200 && opts.preRgba200.length === 200 * 280 * 4 ? opts.preRgba200 : null;
    if (!f200Rgba) {
        const ch = img.channels || (img.data.length === img.width * img.height * 4 ? 4 : 3);
        let rgba;
        if (ch === 4) {
            rgba = img.data;
        } else {
            rgba = new Uint8Array(img.width * img.height * 4);
            for (let i = 0, j = 0; i < img.data.length; i += 3, j += 4) {
                rgba[j] = img.data[i];
                rgba[j + 1] = img.data[i + 1];
                rgba[j + 2] = img.data[i + 2];
                rgba[j + 3] = 255;
            }
        }
        f200Rgba = resizeArea200(rgba, img.width, img.height);
    }
    const f200 = extractReprintFeatures(f200Rgba, 200, 280, { mtg: false });
    const _rotAlts = (!img._noRot && img.width > img.height)
        ? [extractOnePieceFeatures(rotateRgba90(img, true)), extractOnePieceFeatures(rotateRgba90(img, false))]
        : null;

    const feat = { w600, gray, hp1, hp3, strokeR6a, strokeR6b, f200, W, H, rawW: img.width, rawH: img.height, _rotAlts };
    if (canMemo) opFeatMemo.set(img.data, feat);
    return feat;
}

function textboxPanelStats(feat) {
    const g = feat.gray;
    let sumL = 0, whiteCnt = 0, n = 0;
    for (let y = 550; y < 690; y++) {
        const row = y * 600;
        for (let x = 60; x < 540; x++) {
            const v = g[row + x];
            sumL += v;
            if (v >= 175) whiteCnt++;
            n++;
        }
    }
    return { meanL: n > 0 ? sumL / n : 0, whiteFrac: n > 0 ? whiteCnt / n : 0 };
}

function computeTextStrokeStats(hp1, W, H, roiNorm) {
    const [x0, y0, x1, y1] = roiToPx(roiNorm, W, H);
    let gxSum = 0, gySum = 0, highEdgeCount = 0, n = 0;
    for (let y = y0 + 1; y < y1 - 1; y += 2) {
        const row = y * W;
        for (let x = x0 + 1; x < x1 - 1; x += 2) {
            const gx = Math.abs(hp1[row + x + 1] - hp1[row + x - 1]);
            const gy = Math.abs(hp1[row + W + x] - hp1[row - W + x]);
            gxSum += gx;
            gySum += gy;
            if (gx + gy > 24) highEdgeCount++;
            n++;
        }
    }
    return {
        density: n > 0 ? highEdgeCount / n : 0,
        anisotropy: gySum > 0 ? gxSum / gySum : 1,
        meanGrad: n > 0 ? (gxSum + gySum) / n : 0,
    };
}

function boxHighPass(gray, W, H, r) {
    const tmp = new Float32Array(W * H);
    const out = new Float32Array(W * H);
    const invW = 1 / (2 * r + 1);
    for (let y = 0; y < H; y++) {
        const row = y * W;
        let sum = 0;
        for (let k = -r; k <= r; k++) sum += gray[row + Math.max(0, Math.min(W - 1, k))];
        tmp[row] = sum * invW;
        for (let x = 1; x < W; x++) {
            sum += gray[row + Math.min(W - 1, x + r)] - gray[row + Math.max(0, x - r - 1)];
            tmp[row + x] = sum * invW;
        }
    }
    // Row-major vertical sliding window: bit-for-bit identical accumulation per column without stride-W cache misses.
    const colSum = new Float64Array(W);
    for (let k = -r; k <= r; k++) {
        const rowOff = Math.max(0, Math.min(H - 1, k)) * W;
        for (let x = 0; x < W; x++) colSum[x] += tmp[rowOff + x];
    }
    for (let x = 0; x < W; x++) out[x] = gray[x] - colSum[x] * invW;
    for (let y = 1; y < H; y++) {
        const addOff = Math.min(H - 1, y + r) * W;
        const subOff = Math.max(0, y - r - 1) * W;
        const rowOff = y * W;
        for (let x = 0; x < W; x++) {
            const s = colSum[x] + tmp[addOff + x] - tmp[subOff + x];
            colSum[x] = s;
            out[rowOff + x] = gray[rowOff + x] - s * invW;
        }
    }
    return out;
}

function roiToPx([rx, ry, rw, rh], W = 600, H = 840) {
    const x0 = Math.max(0, Math.round(rx * W));
    const y0 = Math.max(0, Math.round(ry * H));
    const x1 = Math.min(W, Math.round((rx + rw) * W));
    const y1 = Math.min(H, Math.round((ry + rh) * H));
    return [x0, y0, x1, y1];
}

const normPatchCache600 = new WeakMap();

function extractNormPatch(plane, W, H, [x0, y0, x1, y1], dy = 0, dx = 0, cacheOwner = null) {
    let pMap = null;
    let pKey = '';
    if (cacheOwner) {
        pMap = normPatchCache600.get(plane);
        if (!pMap) {
            pMap = new Map();
            normPatchCache600.set(plane, pMap);
        }
        pKey = `${x0},${y0},${x1},${y1},${dy},${dx}`;
        const hit = pMap.get(pKey);
        if (hit) return hit;
    }
    const bw = x1 - x0, bh = y1 - y0;
    const stride = (bw * bh > 9000) ? 2 : 1;
    const w = Math.ceil(bw / stride), h = Math.ceil(bh / stride), n = w * h;
    const out = new Float32Array(n);
    let sum = 0, k = 0;
    const lastY = y0 + (h - 1) * stride;
    const lastX = x0 + (w - 1) * stride;
    if (y0 + dy >= 0 && lastY + dy < H && x0 + dx >= 0 && lastX + dx < W) {
        for (let y = y0; y < y1; y += stride) {
            let idx = (y + dy) * W + (x0 + dx);
            for (let c = 0; c < w; c++, idx += stride) {
                const v = plane[idx];
                out[k++] = v;
                sum += v;
            }
        }
    } else {
        for (let y = y0; y < y1; y += stride) {
            const yy = Math.max(0, Math.min(H - 1, y + dy)) * W;
            for (let x = x0; x < x1; x += stride) {
                const xx = Math.max(0, Math.min(W - 1, x + dx));
                const v = plane[yy + xx];
                out[k++] = v;
                sum += v;
            }
        }
    }
    const mean = sum / n;
    let sq = 0;
    for (let i = 0; i < n; i++) {
        const d = out[i] - mean;
        out[i] = d;
        sq += d * d;
    }
    const std = Math.sqrt(sq / n) || 1;
    const invStd = 1 / std;
    for (let i = 0; i < n; i++) out[i] *= invStd;
    const res = { out, mean, std };
    if (pMap) pMap.set(pKey, res);
    return res;
}

const alignCache600 = new WeakMap();
const alignRefCache600 = new WeakMap();

function getAlignRefPatch(rHp1, W, x0, y0, x1, y1, stride) {
    let map = alignRefCache600.get(rHp1);
    if (!map) {
        map = new Map();
        alignRefCache600.set(rHp1, map);
    }
    const key = `${x0},${y0},${x1},${y1},${stride}`;
    let hit = map.get(key);
    if (hit) return hit;
    const rw = Math.ceil((x1 - x0) / stride);
    const rh = Math.ceil((y1 - y0) / stride);
    const n = rw * rh;
    const rBuf = new Float32Array(n);
    let sR = 0, k = 0;
    for (let y = y0; y < y1; y += stride) {
        let idx = y * W + x0;
        for (let c = 0; c < rw; c++, idx += stride) {
            const v = rHp1[idx];
            rBuf[k++] = v;
            sR += v;
        }
    }
    const mR = sR / n;
    let nR = 0;
    for (let i = 0; i < n; i++) {
        const b = rBuf[i] - mR;
        rBuf[i] = b;
        nR += b * b;
    }
    hit = { rBuf, nR, rw, rh, n };
    map.set(key, hit);
    return hit;
}

function alignRegion600(qFeat, rFeat, pxBox, dyMax = 9, dxMax = 6, step = 3) {
    const [x0, y0, x1, y1] = pxBox;
    let rMap = alignCache600.get(qFeat);
    if (!rMap) {
        rMap = new WeakMap();
        alignCache600.set(qFeat, rMap);
    }
    let keyMap = rMap.get(rFeat);
    if (!keyMap) {
        keyMap = new Map();
        rMap.set(rFeat, keyMap);
    }
    const cacheKey = `${x0},${y0},${x1},${y1},${dyMax},${dxMax},${step}`;
    const cached = keyMap.get(cacheKey);
    if (cached) return cached;
    const W = 600, H = 840;
    const natAlign = globalThis.nspNativeNcc?.align600;
    if (typeof natAlign === 'function') {
        const r = natAlign(qFeat.hp1, rFeat.hp1, W, H, x0, y0, x1, y1, dyMax, dxMax, step);
        const res = { dy: r.dy, dx: r.dx, corr: r.best };
        keyMap.set(cacheKey, res);
        return res;
    }
    const bw = x1 - x0, bh = y1 - y0;
    const stride = (bw * bh > 8000) ? 3 : ((bw * bh > 2500) ? 2 : 1);
    const qHp1 = qFeat.hp1;
    const { rBuf, nR, rw, rh, n } = getAlignRefPatch(rFeat.hp1, W, x0, y0, x1, y1, stride);
    const lastY = y0 + (rh - 1) * stride;
    const lastX = x0 + (rw - 1) * stride;
    const invN = 1 / n;

    function fastCorr(dy, dx) {
        let sQ = 0, sQ2 = 0, dot = 0, k = 0;
        if (y0 + dy >= 0 && lastY + dy < H && x0 + dx >= 0 && lastX + dx < W) {
            for (let row = 0; row < rh; row++) {
                let qOff = (y0 + dy + row * stride) * W + (x0 + dx);
                for (let col = 0; col < rw; col++, k++, qOff += stride) {
                    const qv = qHp1[qOff];
                    sQ += qv;
                    sQ2 += qv * qv;
                    dot += qv * rBuf[k];
                }
            }
        } else {
            for (let row = 0; row < rh; row++) {
                const qy = Math.max(0, Math.min(H - 1, y0 + row * stride + dy)) * W;
                for (let col = 0; col < rw; col++, k++) {
                    const qx = Math.max(0, Math.min(W - 1, x0 + col * stride + dx));
                    const qv = qHp1[qy + qx];
                    sQ += qv;
                    sQ2 += qv * qv;
                    dot += qv * rBuf[k];
                }
            }
        }
        const nQ = Math.max(0, sQ2 - sQ * sQ * invN);
        return dot / (Math.sqrt(nQ * nR) + 1e-6);
    }

    let bestCorr = -1e9, bdy = 0, bdx = 0;
    for (let dy = -dyMax; dy <= dyMax; dy += step) {
        for (let dx = -dxMax; dx <= dxMax; dx += step) {
            const corr = fastCorr(dy, dx);
            if (corr > bestCorr) {
                bestCorr = corr;
                bdy = dy;
                bdx = dx;
            }
        }
    }
    const cdy = bdy, cdx = bdx;
    for (let dy = cdy - 2; dy <= cdy + 2; dy++) {
        for (let dx = cdx - 2; dx <= cdx + 2; dx++) {
            const corr = fastCorr(dy, dx);
            if (corr > bestCorr) {
                bestCorr = corr;
                bdy = dy;
                bdx = dx;
            }
        }
    }
    const res = { dy: bdy, dx: bdx, corr: bestCorr };
    keyMap.set(cacheKey, res);
    return res;
}

/**
 * Difference-guided vote on a specific ROI between two reference candidates A (base) and B (reprint).
 * Positive return value favors B; negative favors A.
 */
export function roiDiffVote600(qFeat, aFeat, bFeat, roiNorm, anchorNorm = null, dyRange = 12, dxRange = 8, { allowPresence = false, minMaxStd = 0 } = {}) {
    const W = 600, H = 840;
    const pxBox = roiToPx(roiNorm, W, H);
    const anchorBox = anchorNorm ? roiToPx(anchorNorm, W, H) : pxBox;

    const alA = alignRegion600(qFeat, aFeat, anchorBox, dyRange, dxRange, 2);
    const alB = alignRegion600(qFeat, bFeat, anchorBox, dyRange, dxRange, 2);
    const alBA = alignRegion600(bFeat, aFeat, anchorBox, 8, 6, 2);

    let voteSum = 0, weightSum = 0;
    let fitASum = 0, fitBSum = 0;
    let diffSum = 0;
    let rawAStd = 0, rawBStd = 0, rawQStd = 0;

    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.roiDiffVote600) {
        const nr = ncv.roiDiffVote600(
            qFeat.hp1, qFeat.hp3, qFeat.gray,
            aFeat.hp1, aFeat.hp3, aFeat.gray,
            bFeat.hp1, bFeat.hp3, bFeat.gray,
            pxBox[0], pxBox[1], pxBox[2], pxBox[3],
            alA.dy, alA.dx, alB.dy, alB.dx, alBA.dy, alBA.dx,
        );
        voteSum = nr.voteSum;
        weightSum = 1.0;
        fitASum = nr.fitASum;
        fitBSum = nr.fitBSum;
        diffSum = nr.diffSum;
        rawAStd = nr.rawAStd;
        rawBStd = nr.rawBStd;
        rawQStd = nr.rawQStd;
    } else {
        for (const planeName of ['hp1', 'hp3', 'gray']) {
            const pA = extractNormPatch(aFeat[planeName], W, H, pxBox, 0, 0, aFeat);
            const pB_aligned = extractNormPatch(bFeat[planeName], W, H, pxBox, alBA.dy, alBA.dx, bFeat);
            const pB_raw = extractNormPatch(bFeat[planeName], W, H, pxBox, 0, 0, bFeat);
            const qA = extractNormPatch(qFeat[planeName], W, H, pxBox, alA.dy, alA.dx, qFeat);
            const qB = extractNormPatch(qFeat[planeName], W, H, pxBox, alB.dy, alB.dx, qFeat);

            const n = pA.out.length;
            let cA = 0, cB = 0, abDiffAligned = 0, abDiffRaw = 0;
            let sa = 0, sb = 0, dab = 0;
            for (let i = 0; i < n; i++) {
                const va = pA.out[i];
                const vbAl = pB_aligned.out[i];
                const vbRaw = pB_raw.out[i];
                const qa = qA.out[i], qb = qB.out[i];
                cA += qa * va;
                cB += qb * vbRaw;
                const dAl = Math.abs(va - vbAl);
                const dRaw = Math.abs(va - vbRaw);
                abDiffAligned += dAl;
                abDiffRaw += dRaw;
                const dUse = Math.min(dAl, dRaw);
                if (dUse > 0.38) {
                    const w = dUse * dUse;
                    sa += Math.abs(qa - va) * dUse;
                    sb += Math.abs(qb - vbRaw) * dUse;
                    dab += w;
                }
            }
            fitASum += cA / n;
            fitBSum += cB / n;
            diffSum += Math.min(abDiffAligned, abDiffRaw) / n;

            const v = dab > 0 ? (sa - sb) / dab : 0;
            const pw = planeName === 'hp1' ? 0.45 : (planeName === 'hp3' ? 0.35 : 0.20);
            voteSum += v * pw;
            weightSum += pw;
        }
        const rawA = extractNormPatch(aFeat.gray, W, H, pxBox, 0, 0);
        const rawB = extractNormPatch(bFeat.gray, W, H, pxBox, alBA.dy, alBA.dx);
        const rawQ = extractNormPatch(qFeat.gray, W, H, pxBox, Math.round((alA.dy + alB.dy) / 2), Math.round((alA.dx + alB.dx) / 2));
        rawAStd = rawA.std;
        rawBStd = rawB.std;
        rawQStd = rawQ.std;
    }

    const stdDiffAB = Math.abs(rawAStd - rawBStd);
    const maxStdAB = Math.max(rawAStd, rawBStd);
    let inkVote = 0;
    if (stdDiffAB > 4.0 && maxStdAB >= minMaxStd) {
        const dStdA = Math.abs(rawQStd - rawAStd);
        const dStdB = Math.abs(rawQStd - rawBStd);
        inkVote = (dStdA - dStdB) / (stdDiffAB + 4.0);
    }

    const fitA = fitASum / 3;
    const fitB = fitBSum / 3;
    const fitDiff = fitB - fitA;
    const diffStrength = diffSum / 3 + stdDiffAB / 40;
    const presenceWouldThrow = Boolean(allowPresence && stdDiffAB > 4.0);
    const presenceBox = presenceWouldThrow && Math.min(rawAStd, rawBStd) < 14.0 && maxStdAB >= minMaxStd;
    const combinedVote = presenceBox
        ? 0.50 * Math.max(-1, Math.min(1, inkVote)) + 0.35 * fitDiff + 0.15 * (voteSum / weightSum)
        : 0.50 * (voteSum / weightSum) + 0.35 * fitDiff + 0.15 * Math.max(-1, Math.min(1, inkVote));

    return {
        vote: combinedVote,
        fitDiff,
        fitA,
        fitB,
        inkVote,
        presenceBox,
        presenceWouldThrow,
        maxStdAB,
        diffStrength,
        alA,
        alB,
        alBA,
    };
}

/**
 * Column luma spread of vertical "NOT FOR SALE DEMO" ink. The letters sit inside
 * `R2B_DEMO_INK` (within the wider right border). A flat catalog border stays under ~2.5.
 */
function demoBorderStroke(feat) {
    const g = feat?.gray;
    if (!g) return 0;
    const W = 600, H = 840;
    const [rx, ry, rw, rh] = ONEPIECE_ROIS.R2B_DEMO_INK;
    const x0 = Math.round(rx * W), x1 = Math.round((rx + rw) * W);
    const y0 = Math.round(ry * H), y1 = Math.round((ry + rh) * H);
    let sumSd = 0, cols = 0;
    for (let x = x0; x < x1; x++) {
        let s = 0, s2 = 0, c = 0;
        for (let y = y0; y < y1; y++) {
            const v = g[y * W + x];
            s += v;
            s2 += v * v;
            c++;
        }
        if (!c) continue;
        const mean = s / c;
        sumSd += Math.sqrt(Math.max(0, s2 / c - mean * mean));
        cols++;
    }
    return cols ? sumSd / cols : 0;
}

/**
 * Lock onto the vertical copyright text column (y=0.68..0.92, x=0.956..0.992) inside the bright
 * right border, then measure ink directly above "EN" (y=0.540..0.640) where promo cards print
 * vertical "NOT FOR SALE" (e.g. Store 2-on-2 / Tournament promos vs PRB02 Reprints).
 */
function rightBorderNotForSaleStats(feat) {
    const rgb = feat?.w600?.data;
    if (!rgb) return null;
    const W = 600, H = 840;
    const lum = (x, y) => {
        const o = (y * W + x) * 3;
        return 0.299 * rgb[o] + 0.587 * rgb[o + 1] + 0.114 * rgb[o + 2];
    };
    let bestX = -1, bestCpyEdge = -1;
    const cpyY0 = Math.round(0.68 * H), cpyY1 = Math.round(0.92 * H);
    for (let x = Math.round(0.956 * W); x <= Math.round(0.992 * W); x++) {
        let sum = 0, edge = 0, n = 0;
        let prev = lum(x, cpyY0);
        for (let y = cpyY0; y < cpyY1; y++) {
            const v = lum(x, y);
            sum += v;
            edge += Math.abs(v - prev);
            prev = v;
            n++;
        }
        if (sum / n >= 175 && edge / n > bestCpyEdge) {
            bestCpyEdge = edge / n;
            bestX = x;
        }
    }
    if (bestX < 0) return null;
    const y0 = Math.round(0.540 * H), y1 = Math.round(0.640 * H);
    let edge = 0, dark = 0, n = 0;
    for (let x = Math.max(0, bestX - 2); x <= Math.min(W - 1, bestX + 2); x++) {
        let prev = lum(x, y0);
        for (let y = y0; y < y1; y++) {
            const v = lum(x, y);
            edge += Math.abs(v - prev);
            prev = v;
            if (v < 185) dark++;
            n++;
        }
    }
    return { bestX, cpyEdge: bestCpyEdge, nfsEdge: n ? edge / n : 0, darkFrac: n ? dark / n : 0 };
}

/**
 * Self-anchored top-right vertical border paintbrush detector on a 600x840 scan or feature object.
 * Finds the bright right-border column (default x in [548..596], y in [35..170]; callers can
 * narrow xMin to 572 for canonical catalog JPEGs) and classifies Era-1's 2 vertical ink runs
 * ([8..20px] paintbrush icon + [2..10px] gap + [>=16px] artist credit) vs Era-2's single run
 * ([>=18px] artist credit only).
 */
export function detectTopRightPaintbrush(scanRgba600, xMin = 548, xMax = 596) {
    const W = 600, H = 840;
    let gray = scanRgba600?.gray;
    if (!gray) {
        const buf = scanRgba600?.data || scanRgba600;
        if (!buf || buf.length < W * H * 3) return { ok: false, hasBrush: false, noBrush: false };
        const ch = buf.length >= W * H * 4 ? 4 : 3;
        gray = new Float32Array(W * H);
        for (let y = 30; y < 200; y++) {
            for (let x = Math.max(0, xMin - 3); x < W; x++) {
                const idx = y * W + x;
                const o = idx * ch;
                gray[idx] = 0.299 * buf[o] + 0.587 * buf[o + 1] + 0.114 * buf[o + 2];
            }
        }
    }
    let bestX = -1, bestE = -1;
    for (let x = xMin; x <= xMax; x++) {
        let m = 0, e = 0;
        for (let y = 35; y < 170; y++) {
            const v = gray[y * W + x];
            m += v;
            e += Math.abs(v - gray[(y - 1) * W + x]);
        }
        if (m / 135 >= 150 && e > bestE) {
            bestE = e;
            bestX = x;
        }
    }
    if (bestX < 0 || bestE / 135 < 4.0) return { ok: false, hasBrush: false, noBrush: false };
    const vals = [];
    for (let y = 30; y < 200; y++) vals.push(gray[y * W + bestX]);
    vals.sort((a, b) => a - b);
    const bg = vals[Math.floor(vals.length * 0.75)];
    if (bg < 165) return { ok: false, hasBrush: false, noBrush: false };
    const thr = bg - Math.max(32, bg * 0.22);
    const ys = [];
    for (let y = 30; y < 200; y++) {
        let minV = 255;
        const rx0 = Math.max(0, bestX - 3), rx1 = Math.min(W - 1, bestX + 3);
        for (let x = rx0; x <= rx1; x++) {
            const v = gray[y * W + x];
            if (v < minV) minV = v;
        }
        if (minV < thr) ys.push(y);
    }
    const runs = [];
    for (const y of ys) {
        if (!runs.length || y > runs[runs.length - 1][1] + 2) runs.push([y, y]);
        else runs[runs.length - 1][1] = y;
    }
    const sig = runs.filter(([a, b]) => (b - a + 1) >= 4);
    const hasBrush = sig.length >= 2
        && (sig[0][1] - sig[0][0] + 1) >= 8 && (sig[0][1] - sig[0][0] + 1) <= 20
        && (sig[1][0] - sig[0][1]) >= 2 && (sig[1][0] - sig[0][1]) <= 10
        && (sig[1][1] - sig[1][0] + 1) >= 16;
    const noBrush = sig.length === 1 && (sig[0][1] - sig[0][0] + 1) >= 18;
    return { ok: true, hasBrush, noBrush, bestX, bg, edge: bestE / 135, sig };
}

// Only move the scan's measurement when the same neutral scanner fill
// surrounds both sides. A plain white card border alone must never qualify.
function topScannerPadding(feat) {
    const g = feat.gray;
    if (!g || feat.rawW < 400 || g[0] < 220 || g[0] > 250) return 0;
    const fill = g[0];
    for (const x of [0, 599]) {
        let flat = 0;
        for (let y = 40; y < 800; y += 4) if (Math.abs(g[y * 600 + x] - fill) <= 2) flat++;
        if (flat < 180) return 0;
    }
    for (let y = 0; y < 42; y++) {
        let changed = 0;
        for (let x = 0; x < 600; x += 2) if (Math.abs(g[y * 600 + x] - fill) > 3) changed++;
        if (changed >= 24) return y >= 8 ? y : 0;
    }
    return 0;
}

/**
 * Top white border nautical-map pattern stats (y=0.004..0.026, x=0.16..0.64):
 * Character Pirate Foil / Jolly Roger Foil cards print map lines & letters across the top border
 * (sd ~13, edge ~4.6) whereas plain Reprints are flat white (sd ~0-3, edge < 1).
 */
function topBorderMapStats(feat, scan = false) {
    const rgb = feat?.w600?.data;
    if (!rgb) return null;
    const W = 600, H = 840;
    const x0 = Math.round(0.16 * W), x1 = Math.round(0.64 * W);
    const offset = scan ? topScannerPadding(feat) : 0;
    const y0 = offset + Math.round(0.004 * H), y1 = offset + Math.round(0.026 * H);
    let sum = 0, sum2 = 0, edge = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1 - 1; x++) {
            const o = (y * W + x) * 3;
            const l1 = 0.299 * rgb[o] + 0.587 * rgb[o + 1] + 0.114 * rgb[o + 2];
            const l2 = 0.299 * rgb[o + 3] + 0.587 * rgb[o + 4] + 0.114 * rgb[o + 5];
            sum += l1;
            sum2 += l1 * l1;
            edge += Math.abs(l1 - l2);
            n++;
        }
    }
    if (!n) return null;
    const mean = sum / n;
    return { mean, sd: Math.sqrt(Math.max(0, sum2 / n - mean * mean)), edge: edge / n };
}

/**
 * White fraction inside R4_HAT_STAMP: detects Bandai's white "SAMPLE" watermark
 * landing across the right-side stamp slot on one catalog JPEG while the other is clean.
 */
function hatSampleWhiteFrac(feat) {
    const rgb = feat?.w600?.data;
    if (!rgb) return 0;
    const W = 600, H = 840;
    const roi = ONEPIECE_ROIS.R4_HAT_STAMP;
    const x0 = Math.round(roi[0] * W), y0 = Math.round(roi[1] * H);
    const x1 = Math.min(W, Math.round((roi[0] + roi[2]) * W));
    const y1 = Math.min(H, Math.round((roi[1] + roi[3]) * H));
    let n = 0, w = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const o = (y * W + x) * 3;
            const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
            n++;
            if (r >= 220 && g >= 220 && b >= 220 && Math.max(r, g, b) - Math.min(r, g, b) <= 28) w++;
        }
    }
    return n > 0 ? w / n : 0;
}

/**
 * Set Sail / deck-stamp pixels the SAMPLE watermark does not paint: the right-side
 * straw-hat or flame, and Namule's left effect-box flame.
 */
function deckEmblemCount(feat) {
    const rgb = feat?.w600?.data;
    if (!rgb) return 0;
    const W = 600, H = 840;
    const bands = [
        [0.74, 0.52, 0.92, 0.83],
        [0.12, 0.55, 0.20, 0.58],
    ];
    let n = 0;
    for (const [x0n, y0n, x1n, y1n] of bands) {
        const x0 = Math.round(x0n * W), x1 = Math.round(x1n * W);
        const y0 = Math.round(y0n * H), y1 = Math.round(y1n * H);
        const leftFlame = x0n < 0.3;
        for (let y = y0; y < y1; y++) {
            for (let x = x0; x < x1; x++) {
                const o = (y * W + x) * 3;
                const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
                const yel = r > 185 && g > 155 && b < 145 && r - b > 40 && g - b > 30;
                const red = leftFlame
                    ? (r > 180 && g < 100 && b < 110 && r > g + 70)
                    : (r > 175 && g < 115 && b < 130 && r > g + 50);
                if (yel || red) n++;
            }
        }
    }
    return n;
}

/**
 * Yellow straw-hat pixel fraction in the lower hat band [0.75, 0.565, 0.92, 0.625]
 * (below the SAMPLE watermark, above the yellow lower border).
 */
function lowerHatYellowFrac(feat) {
    const rgb = feat?.w600?.data;
    if (!rgb) return 0;
    const W = 600, H = 840;
    const x0 = Math.round(0.75 * W), x1 = Math.round(0.92 * W);
    const y0 = Math.round(0.565 * H), y1 = Math.round(0.625 * H);
    let cnt = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const o = (y * W + x) * 3;
            const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
            if (r >= 180 && g >= 145 && b <= 80 && (r - b) >= 110) cnt++;
            n++;
        }
    }
    return n > 0 ? cnt / n : 0;
}

function blur3Box(a, w, h) {
    const o = new Float32Array(w * h);
    for (let y = 1; y < h - 1; y++) {
        const r = y * w;
        for (let x = 1; x < w - 1; x++) {
            const i = r + x;
            o[i] = (
                a[i - w - 1] + a[i - w] + a[i - w + 1]
                + a[i - 1] + a[i] + a[i + 1]
                + a[i + w - 1] + a[i + w] + a[i + w + 1]
            ) / 9;
        }
    }
    return o;
}

function corrF32(a, b) {
    const n = a.length;
    let sa = 0, sb = 0;
    for (let i = 0; i < n; i++) { sa += a[i]; sb += b[i]; }
    const ma = sa / n, mb = sb / n;
    let num = 0, va = 0, vb = 0;
    for (let i = 0; i < n; i++) {
        const da = a[i] - ma, db = b[i] - mb;
        num += da * db;
        va += da * da;
        vb += db * db;
    }
    return (va > 1e-6 && vb > 1e-6) ? num / Math.sqrt(va * vb) : 0;
}

function alignNoSample(qFeat, uFeat) {
    const W = 600, H = 840;
    const hpQ = qFeat.hp1, hpU = uFeat.hp1;
    let bestC = -9, bdx = 0, bdy = 0;
    const score = (dx, dy) => {
        let dot = 0, nQ = 0, nU = 0;
        for (let y = 560; y < 810; y += 3) {
            const ry = y * W;
            const qy = Math.max(0, Math.min(H - 1, y + dy)) * W;
            for (let x = 60; x < 540; x += 3) {
                const qx = Math.max(0, Math.min(W - 1, x + dx));
                const a = hpQ[qy + qx], b = hpU[ry + x];
                dot += a * b; nQ += a * a; nU += b * b;
            }
        }
        return dot / (Math.sqrt(nQ * nU) + 1e-6);
    };
    for (let dy = -12; dy <= 12; dy += 2) {
        for (let dx = -12; dx <= 12; dx += 2) {
            const c = score(dx, dy);
            if (c > bestC) { bestC = c; bdx = dx; bdy = dy; }
        }
    }
    const cdx = bdx, cdy = bdy;
    for (let dy = cdy - 2; dy <= cdy + 2; dy++) {
        for (let dx = cdx - 2; dx <= cdx + 2; dx++) {
            const c = score(dx, dy);
            if (c > bestC) { bestC = c; bdx = dx; bdy = dy; }
        }
    }
    return bestC >= 0.15 ? { dx: bdx, dy: bdy, corr: bestC } : { dx: 0, dy: 0, corr: bestC };
}

/**
 * Locate a localized promo/anniversary stamp (`|unstamped - stamped|`) on an otherwise
 * identical catalog pair (wholeMad < 3.0) and test the scan at both the catalog slot and
 * its horizontal mirror (since Bandai mocks sometimes place 3rd Anniversary on the opposite side).
 * Aligns on the SAMPLE-free lower card (effect box / footer) before local fine alignment so
 * the catalog SAMPLE watermark cannot hijack alignment onto adjacent artwork edges.
 */
function detectLocalizedPromoStamp(qFeat, aFeat, bFeat, bIsPromo) {
    const W = 600, H = 840;
    const uFeat = bIsPromo ? aFeat : bFeat;
    const sFeat = bIsPromo ? bFeat : aFeat;
    const gQ = qFeat?.gray, hpQ = qFeat?.hp3, hp1Q = qFeat?.hp1;
    const gU = uFeat?.gray, hpU = uFeat?.hp3, hp1U = uFeat?.hp1;
    const gS = sFeat?.gray, hpS = sFeat?.hp3;
    if (!gQ || !hpQ || !hp1Q || !gU || !hpU || !hp1U || !gS || !hpS) return null;

    const sat = new Float64Array((W + 1) * (H + 1));
    for (let y = 0; y < H; y++) {
        let row = 0;
        const innerY = y >= 24 && y < H - 24;
        for (let x = 0; x < W; x++) {
            const i = y * W + x;
            let v = 0;
            if (innerY && x >= 24 && x < W - 24) {
                const d = Math.abs(gU[i] - gS[i]);
                if (d > 14) v = d;
            }
            row += v;
            sat[(y + 1) * (W + 1) + (x + 1)] = sat[y * (W + 1) + (x + 1)] + row;
        }
    }

    const bw = 176, bh = 72;
    let bestSum = 0, bx = 0, by = 0;
    for (let y = 24; y <= H - 24 - bh; y += 4) {
        for (let x = 24; x <= W - 24 - bw; x += 4) {
            const s = sat[(y + bh) * (W + 1) + (x + bw)]
                - sat[y * (W + 1) + (x + bw)]
                - sat[(y + bh) * (W + 1) + x]
                + sat[y * (W + 1) + x];
            if (s > bestSum) { bestSum = s; bx = x; by = y; }
        }
    }
    const total = sat[H * (W + 1) + W];
    const frac = total > 0 ? bestSum / total : 0;
    if (bestSum < 40000 || frac < 0.65) return null;

    const tMag = new Float32Array(bw * bh);
    for (let yy = 0; yy < bh; yy++) {
        for (let xx = 0; xx < bw; xx++) {
            const i = (by + yy) * W + (bx + xx);
            tMag[yy * bw + xx] = Math.abs(hpS[i] - hpU[i]);
        }
    }
    const tBlur = blur3Box(tMag, bw, bh);
    const al = alignNoSample(qFeat, uFeat);

    const scoreSlot = (sx, sy, wide) => {
        const ax0 = Math.max(4, sx - 24), ay0 = Math.max(4, sy - 24);
        const ax1 = Math.min(W - 4, sx + bw + 24), ay1 = Math.min(H - 4, sy + bh + 24);
        const aw = ax1 - ax0, ah = ay1 - ay0;
        let adx = al.dx, ady = al.dy;
        if (aw >= 40 && ah >= 40 && al.corr >= 0.15) {
            let bestAl = -9;
            for (let dy = al.dy - 4; dy <= al.dy + 4; dy++) {
                for (let dx = al.dx - 4; dx <= al.dx + 4; dx++) {
                    if (ax0 + dx < 0 || ax1 + dx >= W || ay0 + dy < 0 || ay1 + dy >= H) continue;
                    let dot = 0, nQ = 0, nU = 0;
                    for (let yy = 0; yy < ah; yy += 2) {
                        const qr = (ay0 + dy + yy) * W + (ax0 + dx);
                        const ur = (ay0 + yy) * W + ax0;
                        for (let xx = 0; xx < aw; xx += 2) {
                            const a = hp1Q[qr + xx], b = hp1U[ur + xx];
                            dot += a * b; nQ += a * a; nU += b * b;
                        }
                    }
                    const c = dot / (Math.sqrt(nQ * nU) + 1e-6);
                    if (c > bestAl) { bestAl = c; adx = dx; ady = dy; }
                }
            }
        }

        let bestDk = -9, bestEx = -9, bestDkW = -9;
        let bdx = adx, bdy = ady, bdxW = adx, bdyW = ady;
        const qEx = new Float32Array(bw * bh), qDk = new Float32Array(bw * bh);
        const evalAt = (dx, dy, isWide) => {
            if (sx + dx < 4 || sx + dx + bw >= W - 4 || sy + dy < 4 || sy + dy + bh >= H - 4) return;
            let k = 0;
            for (let yy = 0; yy < bh; yy++) {
                const qr = (sy + dy + yy) * W + (sx + dx);
                const ax = sx + (dx - adx), ay = sy + (dy - ady);
                for (let xx = 0; xx < bw; xx++) {
                    const qv = hpQ[qr + xx];
                    const av = (ax + xx >= 0 && ax + xx < W && ay + yy >= 0 && ay + yy < H)
                        ? hpU[(ay + yy) * W + (ax + xx)] : 0;
                    qEx[k] = Math.max(0, Math.abs(qv) - 1.40 * Math.abs(av));
                    qDk[k] = Math.max(0, -qv - 1.30 * Math.max(0, -av));
                    k++;
                }
            }
            const cEx = corrF32(blur3Box(qEx, bw, bh), tBlur);
            const cDk = corrF32(blur3Box(qDk, bw, bh), tBlur);
            if (!isWide) {
                if (cDk > bestDk) { bestDk = cDk; bdx = dx; bdy = dy; }
                if (cEx > bestEx) bestEx = cEx;
            } else if (cDk > bestDkW) {
                bestDkW = cDk; bdxW = dx; bdyW = dy;
            }
        };
        const dyMin = wide ? -12 : -4, dyMax = wide ? 8 : 4;
        const dxMin = wide ? -8 : -4, dxMax = wide ? 8 : 4;
        for (let dy = ady + dyMin; dy <= ady + dyMax; dy += 2) {
            for (let dx = adx + dxMin; dx <= adx + dxMax; dx += 2) evalAt(dx, dy, false);
        }
        for (let dy = ady - 16; dy <= ady + 16; dy += 3) {
            for (let dx = adx - 16; dx <= adx + 16; dx += 3) evalAt(dx, dy, true);
        }
        return { bestDk, bestEx, bestDkW };
    };

    const cat = scoreSlot(bx, by, false);
    const mirX = W - bw - bx;
    const mir = Math.abs(mirX - bx) >= 24 ? scoreSlot(mirX, by, true) : { bestDk: 0, bestEx: 0, bestDkW: 0 };

    const catHit = cat.bestDk >= 0.175 || cat.bestEx >= 0.275 || cat.bestDkW >= 0.275;
    const mirHit = mir.bestDk >= 0.23 || mir.bestEx >= 0.295 || mir.bestDkW >= 0.325;
    if (catHit || mirHit) {
        const vote = bIsPromo ? 0.45 : -0.45;
        return {
            vote,
            rawScore: vote * 2.0,
            totalWeight: 2.0,
            activeSignals: [`OP_promo_stamp:${vote >= 0 ? '+' : ''}${vote.toFixed(2)}(catDk=${cat.bestDk.toFixed(2)},catW=${cat.bestDkW.toFixed(2)},mirDk=${mir.bestDk.toFixed(2)})`],
        };
    }
    // Catalogs differ inside the 176x72 stamp window, but the scan does not carry that stamp.
    if (bestSum >= 40000 && frac >= 0.65) return { empty: true };
    return null;
}

/**
 * SAMPLE-immune physical gold-foil stamp detector for Release Event / Anniversary pairs
 * whose catalogs are otherwise identical (`wholeMad < 3.0`, both sharing any SAMPLE watermark).
 * Locates the tight stamp box from |rgb(S) - rgb(U)| (canceling SAMPLE), aligns on the
 * SAMPLE-free lower card, and requires BOTH:
 *   1. Letter-stroke geometry: horizontal-only high-pass (`hpx`, blind to horizontal borders)
 *      on smooth-in-U pixels (masking out artwork & SAMPLE vertical edges) correlates with the
 *      pure stamp template `sHpx - uHpx` across both full banner and split halves (tolerating
 *      ±2-3° camera tilt & slight factory foil-die kerning shifts).
 *   2. Gold-foil material: SAMPLE-filtered relative warmth gain `dW` on the aligned stamp mask
 *      vs immediate vertical background ring.
 */
function detectGoldFoilStamp(qFeat, aFeat, bFeat, bIsRe, catalogHasStampDiff = false) {
    const W = 600, H = 840;
    const uFeat = bIsRe ? aFeat : bFeat;
    const sFeat = bIsRe ? bFeat : aFeat;
    const qRgb = qFeat?.w600?.data, uRgb = uFeat?.w600?.data, sRgb = sFeat?.w600?.data;
    const gQ = qFeat?.gray, gU = uFeat?.gray, gS = sFeat?.gray;
    const hp1Q = qFeat?.hp1, hp1U = uFeat?.hp1;
    if (!qRgb || !uRgb || !sRgb || !gQ || !gU || !gS || !hp1Q || !hp1U) return null;

    // 1. Locate tight stamp bounding box from |rgb(S) - rgb(U)| (cancels shared SAMPLE watermark)
    const sat = new Float64Array((W + 1) * (H + 1));
    for (let y = 0; y < H; y++) {
        let row = 0;
        const inY = y >= 24 && y < H - 24;
        for (let x = 0; x < W; x++) {
            let v = 0;
            if (inY && x >= 24 && x < W - 24) {
                const o = (y * W + x) * 3;
                const d = Math.abs(sRgb[o] - uRgb[o]) + Math.abs(sRgb[o + 1] - uRgb[o + 1]) + Math.abs(sRgb[o + 2] - uRgb[o + 2]);
                if (d > 48) v = d;
            }
            row += v;
            sat[(y + 1) * (W + 1) + (x + 1)] = sat[y * (W + 1) + (x + 1)] + row;
        }
    }
    const winW = 220, winH = 155;
    let bestSum = 0, bx = 0, by = 0;
    for (let y = 24; y <= H - 24 - winH; y += 4) {
        for (let x = 24; x <= W - 24 - winW; x += 4) {
            const sm = sat[(y + winH) * (W + 1) + (x + winW)]
                - sat[y * (W + 1) + (x + winW)]
                - sat[(y + winH) * (W + 1) + x]
                + sat[y * (W + 1) + x];
            if (sm > bestSum) { bestSum = sm; bx = x; by = y; }
        }
    }
    const total = sat[H * (W + 1) + W];
    const frac = total > 0 ? bestSum / total : 0;
    if (bestSum < 80000 || frac < 0.55) return null;

    let x0 = bx + winW, x1 = bx, y0 = by + winH, y1 = by, cnt = 0;
    for (let y = by; y < by + winH; y++) {
        for (let x = bx; x < bx + winW; x++) {
            const o = (y * W + x) * 3;
            const d = Math.abs(sRgb[o] - uRgb[o]) + Math.abs(sRgb[o + 1] - uRgb[o + 1]) + Math.abs(sRgb[o + 2] - uRgb[o + 2]);
            if (d > 55) {
                cnt++;
                if (x < x0) x0 = x;
                if (x > x1) x1 = x;
                if (y < y0) y0 = y;
                if (y > y1) y1 = y;
            }
        }
    }
    if (cnt < 80) return null;

    // 2. Align query to unstamped catalog on SAMPLE-free lower card (y=515..810), then refine below stamp
    const alignBox = (rx0, ry0, rx1, ry1, step, dx, dy) => {
        let dot = 0, nQ = 0, nU = 0;
        for (let y = ry0; y < ry1; y += step) {
            const qy = Math.max(0, Math.min(H - 1, y + dy)) * W;
            const uy = y * W;
            for (let x = rx0; x < rx1; x += step) {
                const qx = Math.max(0, Math.min(W - 1, x + dx));
                const a = hp1Q[qy + qx], b = hp1U[uy + x];
                dot += a * b; nQ += a * a; nU += b * b;
            }
        }
        return dot / (Math.sqrt(nQ * nU) + 1e-6);
    };
    let glCorr = -9, bdx = 0, bdy = 0;
    for (let dy = -20; dy <= 20; dy += 2) {
        for (let dx = -20; dx <= 20; dx += 2) {
            const c = alignBox(45, 515, 555, 810, 4, dx, dy);
            if (c > glCorr) { glCorr = c; bdx = dx; bdy = dy; }
        }
    }
    const cdx = bdx, cdy = bdy;
    for (let dy = cdy - 2; dy <= cdy + 2; dy++) {
        for (let dx = cdx - 2; dx <= cdx + 2; dx++) {
            const c = alignBox(45, 515, 555, 810, 3, dx, dy);
            if (c > glCorr) { glCorr = c; bdx = dx; bdy = dy; }
        }
    }
    if (glCorr < 0.15) return null;

    const ax0 = Math.max(12, x0 - 30), ax1 = Math.min(W - 12, x1 + 30);
    const ay0 = Math.min(H - 80, Math.max(500, y1 + 4)), ay1 = Math.min(H - 12, ay0 + 90);
    let alDx = bdx, alDy = bdy, bestAnc = -9;
    for (let dy = bdy - 6; dy <= bdy + 6; dy++) {
        for (let dx = bdx - 6; dx <= bdx + 6; dx++) {
            const c = alignBox(ax0, ay0, ax1, ay1, 2, dx, dy);
            if (c > bestAnc) { bestAnc = c; alDx = dx; alDy = dy; }
        }
    }

    // 3. Compute horizontal-only vertical-stroke high-pass (`hpx`) strictly inside local stamp region
    const padX = 24, padY = 20;
    const lx0 = Math.max(5, Math.min(x0 - 2, x0 + alDx - padX));
    const lx1 = Math.min(W - 6, Math.max(x1 + 2, x1 + alDx + padX));
    const ly0 = Math.max(2, Math.min(y0 - 2, y0 + alDy - padY));
    const ly1 = Math.min(H - 3, Math.max(y1 + 2, y1 + alDy + padY));
    const lw = lx1 - lx0 + 1, lh = ly1 - ly0 + 1;
    const computeLocalHpx = (gray) => {
        const out = new Float32Array(lw * lh);
        for (let yy = 0; yy < lh; yy++) {
            const y = ly0 + yy;
            const r0 = (y - 1) * W, r1 = y * W, r2 = (y + 1) * W;
            const dstRow = yy * lw;
            for (let xx = 0; xx < lw; xx++) {
                const x = lx0 + xx;
                const c = (gray[r0 + x] + gray[r1 + x] + gray[r2 + x]) / 3;
                let m = 0;
                for (let k = -4; k <= 4; k++) {
                    m += gray[r0 + x + k] + gray[r1 + x + k] + gray[r2 + x + k];
                }
                out[dstRow + xx] = c - m / 27;
            }
        }
        return out;
    };
    const qH = computeLocalHpx(gQ);
    const uH = computeLocalHpx(gU);
    const sH = computeLocalHpx(gS);

    // 4. Smooth-U masked full-banner and split-half letter-stroke correlation
    const scoreBox = (rx0, ry0, rx1, ry1, centerDx, centerDy, radX, radY) => {
        // Pre-pack smooth-U template points for fast inner loop
        const ptsX = [], ptsY = [], ptsT = [];
        let nT = 0;
        for (let y = ry0; y <= ry1; y++) {
            const ur = (y - ly0) * lw;
            for (let x = rx0; x <= rx1; x++) {
                const ui = ur + (x - lx0);
                if (x - 1 < lx0 || x + 1 > lx1) continue;
                if (Math.abs(uH[ui]) >= 5.0 || Math.abs(uH[ui - 1]) >= 6.0 || Math.abs(uH[ui + 1]) >= 6.0) continue;
                const t = sH[ui] - uH[ui];
                ptsX.push(x); ptsY.push(y); ptsT.push(t);
                nT += t * t;
            }
        }
        const nPts = ptsX.length;
        if (nPts < 60 || nT < 100) return { abs: 0, signed: 0, dx: centerDx, dy: centerDy };
        let bestAbs = 0, bestSigned = 0, bestDx = centerDx, bestDy = centerDy;
        for (let dy = centerDy - radY; dy <= centerDy + radY; dy++) {
            if (ry0 + dy < ly0 || ry1 + dy > ly1) continue;
            for (let dx = centerDx - radX; dx <= centerDx + radX; dx++) {
                if (rx0 + dx < lx0 || rx1 + dx > lx1) continue;
                let dot = 0, nQ = 0;
                for (let p = 0; p < nPts; p++) {
                    const qv = qH[(ptsY[p] + dy - ly0) * lw + (ptsX[p] + dx - lx0)];
                    dot += qv * ptsT[p];
                    nQ += qv * qv;
                }
                const c = dot / (Math.sqrt(nQ * nT) + 1e-6);
                const ac = Math.abs(c);
                if (ac > bestAbs) {
                    bestAbs = ac; bestSigned = c; bestDx = dx; bestDy = dy;
                }
            }
        }
        return { abs: bestAbs, signed: bestSigned, dx: bestDx, dy: bestDy };
    };

    const full = scoreBox(x0, y0, x1, y1, alDx, alDy, 10, 8);
    if (full.abs < 0.17) return null;

    const midX = (x0 + x1) >> 1;
    const h1 = scoreBox(x0, y0, midX, y1, alDx, alDy, 10, 8);
    const h2 = scoreBox(midX, y0, x1, y1, h1.dx, h1.dy, 5, 4);
    const avgHalf = 0.5 * (h1.abs + h2.abs);
    if (avgHalf < 0.22) return null;

    // 5. SAMPLE-filtered relative gold-foil warmth & dark-foil luminance drop on aligned stamp mask vs vertical ring
    let wQIn = 0, wUIn = 0, nIn = 0, wQOut = 0, wUOut = 0, nOut = 0;
    let gQIn = 0, gUIn = 0, gQOut = 0, gUOut = 0;
    const fdx = full.dx, fdy = full.dy;
    const wy0 = Math.max(4, y0 - 12), wy1 = Math.min(H - 5, y1 + 12);
    const wx0 = Math.max(4, x0 - 6), wx1 = Math.min(W - 5, x1 + 6);
    for (let y = wy0; y <= wy1; y++) {
        const qy = y + fdy;
        if (qy < 2 || qy >= H - 2) continue;
        for (let x = wx0; x <= wx1; x++) {
            const qx = x + fdx;
            if (qx < 2 || qx >= W - 2) continue;
            const ui = y * W + x;
            const uo = ui * 3, qo = (qy * W + qx) * 3;
            // Skip bright neutral-white SAMPLE pixels in U so watermark washout cannot mimic gold warmth
            if (gU[ui] > 195 && Math.abs(uRgb[uo] - uRgb[uo + 2]) < 22) continue;
            const d = (Math.abs(sRgb[uo] - uRgb[uo]) + Math.abs(sRgb[uo + 1] - uRgb[uo + 1]) + Math.abs(sRgb[uo + 2] - uRgb[uo + 2])) / 3;
            const wu = (uRgb[uo] + uRgb[uo + 1]) * 0.5 - uRgb[uo + 2];
            const wq = (qRgb[qo] + qRgb[qo + 1]) * 0.5 - qRgb[qo + 2];
            if (d > 22) {
                wQIn += wq; wUIn += wu; gQIn += gQ[qy * W + qx]; gUIn += gU[ui]; nIn++;
            } else if (y < y0 - 2 || y > y1 + 2) {
                wQOut += wq; wUOut += wu; gQOut += gQ[qy * W + qx]; gUOut += gU[ui]; nOut++;
            }
        }
    }
    if (nIn <= 30 || nOut <= 30) return null;
    const dW = (wQIn / nIn - wQOut / nOut) - (wUIn / nIn - wUOut / nOut);
    const dL = (gQIn / nIn - gQOut / nOut) - (gUIn / nIn - gUOut / nOut);
    const minGl = catalogHasStampDiff ? 0.28 : 0.20;
    if (glCorr < minGl) return null;
    const minHalf = Math.min(h1.abs, h2.abs);
    const goldPass = full.signed >= 0.20 && avgHalf >= 0.26 && minHalf >= 0.15 && dW >= 16.0;
    // Metallic gold foil stamps (Release Event / 3rd Anniversary) reflect dark black under flatbed
    // or diffuse overhead illumination (dW <= 0, dL <= -22), while preserving strong letter strokes.
    // Guard against anti-correlated unstamped art (full.signed < 0) and low global alignment.
    const darkFoilPass = glCorr >= 0.34 && dL <= -22.0 && full.abs >= 0.28 && avgHalf >= 0.34 && minHalf >= 0.20
        && (full.signed >= -0.10 || (dL <= -25.0 && avgHalf >= 0.36));
    const strongSignedPass = glCorr >= 0.30 && full.signed >= 0.30 && avgHalf >= 0.35 && minHalf >= 0.20
        && (dW >= 8.0 || dL <= -18.0);
    if (!goldPass && !darkFoilPass && !strongSignedPass) return null;

    const vote = bIsRe ? 0.45 : -0.45;
    return {
        vote,
        rawScore: vote * 2.0,
        totalWeight: 2.0,
        activeSignals: [`OP_gold_foil_stamp:${vote >= 0 ? '+' : ''}${vote.toFixed(2)}(full=${full.signed.toFixed(2)},half=${avgHalf.toFixed(2)},dW=${dW.toFixed(1)},dL=${dL.toFixed(1)},al=${glCorr.toFixed(2)})`],
    };
}

/**
 * Super Pre-Release (ST-01..ST-04) left-side gold stamp check.
 * Super Pre-Release catalog JPEGs have no SAMPLE watermark while the unstamped Starter Deck /
 * Revision Pack catalogs carry a large white SAMPLE across y=0.45..0.60, which drags down
 * unstamped structural fit. Comparing relative gold warmth `(R+G)/2 - B` of the SP gold-letter
 * mask against its immediate non-gold ring is invariant to camera white balance and ignores SAMPLE.
 */
/**
 * Measure vertical text stroke energy of the "EN" icon sitting immediately above "BANDAI MADE IN JAPAN"
 * on the right outer border of a 600x840 One Piece card.
 * Anchors dynamically on the bright border column (x=548..594) and the top of "BANDAI" so wider white
 * scanner borders (e.g. 789x1055 uploads) and vertical black frame borders never corrupt EN detection,
 * while blurry webcam photos (where BANDAI itself is unresolvable: bandaiMean < 12) abstain cleanly.
 */
function measureEnAboveBandai(feat) {
    const gray = feat?.gray;
    if (!gray || gray.length < 600 * 840) return null;
    const W = 600, H = 840;
    let bestX = 583, bestColE = -1;
    for (let x = 548; x <= 594; x++) {
        let s = 0, s2 = 0;
        for (let y = 515; y < 548; y++) {
            const v = gray[y * W + x];
            s += v; s2 += v * v;
        }
        const m = s / 33;
        const st = Math.sqrt(Math.max(0, s2 / 33 - m * m));
        if (m < 120 || st > 22) continue;
        let hJump = 0;
        for (let y = 515; y < 545; y++) {
            hJump += Math.abs(gray[y * W + Math.max(0, x - 3)] - gray[y * W + Math.min(W - 1, x + 3)]);
        }
        if (hJump / 30 > 35) continue;
        let vE = 0;
        for (let y = 605; y < 705; y++) vE += Math.abs(gray[y * W + x] - gray[(y - 2) * W + x]);
        if (vE > bestColE) { bestColE = vE; bestX = x; }
    }
    if (bestColE < 0) return { bestX, bandaiMean: 0, bandaiTop: 580, enPeak: 0, quietRef: 0, ratio: 0 };
    const x0 = Math.max(545, bestX - 3), x1 = Math.min(597, bestX + 4);
    const span = x1 - x0;
    const rowE = new Float32Array(H);
    for (let y = 500; y < 715; y++) {
        let s = 0;
        const r0 = y * W, r2 = (y - 2) * W;
        for (let x = x0; x < x1; x++) s += Math.abs(gray[r0 + x] - gray[r2 + x]);
        rowE[y] = s / span;
    }
    let bandaiSum = 0;
    for (let y = 615; y < 690; y++) bandaiSum += rowE[y];
    const bandaiMean = bandaiSum / 75;
    let bandaiTop = 580, quietRun = 0;
    for (let y = 640; y >= 550; y--) {
        if (rowE[y] < Math.max(4, bandaiMean * 0.38)) {
            quietRun++;
            if (quietRun >= 5) { bandaiTop = y + 5; break; }
        } else {
            quietRun = 0;
        }
    }
    let enPeak = 0;
    const ey0 = Math.max(505, bandaiTop - 32), ey1 = Math.max(505, bandaiTop - 10);
    for (let y = ey0; y <= ey1; y++) {
        let s = 0;
        for (let yy = y; yy < y + 12; yy++) s += rowE[yy];
        s /= 12;
        if (s > enPeak) enPeak = s;
    }
    let quietRef = 0;
    const qy0 = Math.max(502, bandaiTop - 60), qy1 = Math.max(506, bandaiTop - 36);
    for (let y = qy0; y < qy1; y++) quietRef += rowE[y];
    quietRef /= (qy1 - qy0);
    return {
        bestX,
        bandaiMean,
        bandaiTop,
        enPeak,
        quietRef,
        ratio: (enPeak - quietRef) / Math.max(bandaiMean - quietRef, 4),
    };
}

/**
 * Measure outer border gold warmth & yellow fraction on a 600x840 One Piece card
 * (used to distinguish Gold DON!! cards from plain black/white-bordered DON!! cards).
 */
function measureOuterBorderGold(feat) {
    const rgb = feat?.w600?.data;
    if (!rgb || rgb.length < 600 * 840 * 3) return null;
    const W = 600, H = 840;
    const strips = [
        [18, 582, 4, 24],
        [18, 582, 816, 836],
        [4, 24, 40, 800],
        [576, 596, 40, 800],
    ];
    let sumW = 0, yelCnt = 0, n = 0;
    for (const [x0, x1, y0, y1] of strips) {
        for (let y = y0; y < y1; y += 2) {
            for (let x = x0; x < x1; x += 2) {
                const o = (y * W + x) * 3;
                const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
                const lum = 0.299 * r + 0.587 * g + 0.114 * b;
                if (lum < 85) continue;
                const w = 0.5 * (r + g) - b;
                sumW += w;
                if (r > 130 && g > 100 && w >= 40 && r - b >= 45 && g - b >= 20) yelCnt++;
                n++;
            }
        }
    }
    return n >= 100 ? { meanW: sumW / n, yelFrac: yelCnt / n } : null;
}

/**
 * Super Pre-Release gold foil stamp detector (left art above effect box, y=0.46..0.62, x=0.05..0.55).
 * Revision Pack catalogs carry a large white SAMPLE across y=0.45..0.60, which drags down
 * unstamped structural fit. Compares BOTH gold warmth (against clean background above the stamp
 * band so metallic foil halos don't self-subtract) AND horizontal serif-letter stroke excess
 * (so dark-angled metallic bronze stamps under diffuse phone lighting are never falsely demoted).
 */
function detectSuperPreGoldStamp(qFeat, aFeat, bFeat, bIsRe) {
    const W = 600, H = 840;
    const spFeat = bIsRe ? bFeat : aFeat;
    const unFeat = bIsRe ? aFeat : bFeat;
    const spRgb = spFeat?.w600?.data, unRgb = unFeat?.w600?.data, qRgb = qFeat?.w600?.data;
    const spG = spFeat?.gray, unG = unFeat?.gray, qG = qFeat?.gray;
    const hp1Q = qFeat?.hp1, hp1Sp = spFeat?.hp1;
    if (!spRgb || !unRgb || !qRgb || !spG || !unG || !qG || !hp1Q || !hp1Sp) return null;

    // 1. Find the tight 24px horizontal band in y=420..520 (0.50..0.62*H) where SP-only gold concentrates
    const rowGold = new Int32Array(H);
    for (let y = 420; y < 520; y++) {
        let c = 0;
        for (let x = 35; x < 330; x++) {
            const o = (y * W + x) * 3;
            const sr = spRgb[o], sg = spRgb[o + 1], sb = spRgb[o + 2];
            const ur = unRgb[o], ug = unRgb[o + 1], ub = unRgb[o + 2];
            const spGold = sr > 150 && sg > 110 && (sr - sb) >= 45 && (sg - sb) >= 22 && sr >= sg - 15;
            const unGold = ur > 150 && ug > 110 && (ur - ub) >= 45 && (ug - ub) >= 22 && ur >= ug - 15;
            if (spGold && !unGold) c++;
        }
        rowGold[y] = c;
    }
    let bandY = 460, bestBandSum = 0;
    for (let y = 420; y <= 496; y++) {
        let s = 0;
        for (let yy = y; yy < y + 24; yy++) s += rowGold[yy];
        if (s > bestBandSum) { bestBandSum = s; bandY = y; }
    }
    if (bestBandSum < 220) return null;

    const maskX = [], maskY = [];
    let gx0 = 330, gx1 = 35, gy0 = bandY + 24, gy1 = bandY;
    for (let y = bandY; y < bandY + 24; y++) {
        for (let x = 35; x < 330; x++) {
            const o = (y * W + x) * 3;
            const sr = spRgb[o], sg = spRgb[o + 1], sb = spRgb[o + 2];
            const ur = unRgb[o], ug = unRgb[o + 1], ub = unRgb[o + 2];
            const spGold = sr > 150 && sg > 110 && (sr - sb) >= 45 && (sg - sb) >= 22 && sr >= sg - 15;
            const unGold = ur > 150 && ug > 110 && (ur - ub) >= 45 && (ug - ub) >= 22 && ur >= ug - 15;
            if (spGold && !unGold) {
                maskX.push(x); maskY.push(y);
                if (x < gx0) gx0 = x;
                if (x > gx1) gx1 = x;
                if (y < gy0) gy0 = y;
                if (y > gy1) gy1 = y;
            }
        }
    }
    const nMask = maskX.length;
    if (nMask < 220) return null;

    // 2. Align query to SP catalog on lower card (y=560..810)
    let bestC = -9, bdx = 0, bdy = 0;
    for (let dy = -14; dy <= 14; dy += 2) {
        for (let dx = -14; dx <= 14; dx += 2) {
            let dot = 0, nQ = 0, nS = 0;
            for (let y = 560; y < 810; y += 4) {
                const qy = Math.max(0, Math.min(H - 1, y + dy)) * W, sy = y * W;
                for (let x = 60; x < 540; x += 4) {
                    const qx = Math.max(0, Math.min(W - 1, x + dx));
                    const vq = hp1Q[qy + qx], vs = hp1Sp[sy + x];
                    dot += vq * vs; nQ += vq * vq; nS += vs * vs;
                }
            }
            const c = dot / (Math.sqrt(nQ * nS) + 1e-6);
            if (c > bestC) { bestC = c; bdx = dx; bdy = dy; }
        }
    }
    // Vanilla characters (blank cream effect box) yield poor lower-card alignment; reset to (0,0) and widen local search
    const alignOk = bestC >= 0.35;
    const baseDx = alignOk ? bdx : 0;
    const baseDy = alignOk ? bdy : 0;
    const sRadX = alignOk ? 8 : 20;
    const sRadY = alignOk ? 8 : 20;

    // 3. Measure gold warmth on mask vs clean background ABOVE the stamp band (gy0-30..gy0-8)
    let maxGoldFrac = -1, bestWarmQ = 0, bestDx = baseDx, bestDy = baseDy;
    for (let dy = baseDy - sRadY; dy <= baseDy + sRadY; dy += 3) {
        for (let dx = baseDx - sRadX; dx <= baseDx + sRadX; dx += 3) {
            let qGold = 0, wQ = 0;
            for (let i = 0; i < nMask; i++) {
                const qx = Math.max(0, Math.min(W - 1, maskX[i] + dx));
                const qy = Math.max(0, Math.min(H - 1, maskY[i] + dy));
                const qo = (qy * W + qx) * 3;
                const qr = qRgb[qo], qg = qRgb[qo + 1], qb = qRgb[qo + 2];
                wQ += (qr + qg) * 0.5 - qb;
                if (qr > 125 && qg > 90 && (qr - qb) >= 35 && (qg - qb) >= 18) qGold++;
            }
            const frac = qGold / nMask;
            if (frac > maxGoldFrac) {
                maxGoldFrac = frac;
                bestWarmQ = wQ / nMask;
                bestDx = dx; bestDy = dy;
            }
        }
    }

    let wSp = 0;
    for (let i = 0; i < nMask; i++) {
        const so = (maskY[i] * W + maskX[i]) * 3;
        wSp += (spRgb[so] + spRgb[so + 1]) * 0.5 - spRgb[so + 2];
    }
    const meanWSp = wSp / nMask;

    // Clean background strip immediately ABOVE the stamp band (immune to gold halo inside stamp bbox)
    let wBgQ = 0, wBgSp = 0, nBg = 0;
    const bgY0 = Math.max(4, gy0 - 30), bgY1 = Math.max(bgY0 + 4, gy0 - 8);
    const bgX0 = Math.max(4, gx0), bgX1 = Math.min(W - 5, gx1);
    for (let y = bgY0; y <= bgY1; y += 2) {
        for (let x = bgX0; x <= bgX1; x += 2) {
            const qx = Math.max(0, Math.min(W - 1, x + bestDx));
            const qy = Math.max(0, Math.min(H - 1, y + bestDy));
            const qo = (qy * W + qx) * 3, so = (y * W + x) * 3;
            wBgQ += (qRgb[qo] + qRgb[qo + 1]) * 0.5 - qRgb[qo + 2];
            wBgSp += (spRgb[so] + spRgb[so + 1]) * 0.5 - spRgb[so + 2];
            nBg++;
        }
    }
    if (nBg < 30) return null;
    const contrastQ = bestWarmQ - (wBgQ / nBg);
    const contrastSp = meanWSp - (wBgSp / nBg);

    // 4. Horizontal serif-letter stroke excess in the 24px stamp strip (polarity-invariant for dark-bronze metallic foil!)
    const hStroke = (gray, y0, h, sx0, sx1) => {
        let s = 0, n = 0;
        const yEnd = Math.min(H - 1, y0 + h);
        const xEnd = Math.min(W - 3, sx1);
        for (let y = Math.max(0, y0); y < yEnd; y++) {
            const r = y * W;
            for (let x = Math.max(2, sx0); x < xEnd; x++) {
                s += Math.abs(2 * gray[r + x] - gray[r + x - 2] - gray[r + x + 2]);
                n++;
            }
        }
        return n ? s / n : 0;
    };
    const eUn = hStroke(unG, bandY, 24, gx0, gx1);
    const eUnAb = hStroke(unG, bandY - 26, 20, gx0, gx1);
    const unNet = Math.max(0, eUn - eUnAb);
    let bestQNet = -99, bestEQ = 0, bestEQAb = 0;
    for (let qy = Math.max(400, bandY - 28); qy <= Math.min(510, bandY + 18); qy += 3) {
        for (let dx = -24; dx <= 20; dx += 6) {
            const qx0 = Math.max(20, gx0 + dx), qx1 = Math.min(350, gx1 + dx);
            const eq = hStroke(qG, qy, 24, qx0, qx1);
            const eqA = hStroke(qG, qy - 26, 20, qx0, qx1);
            const net = eq - eqA;
            if (net > bestQNet) { bestQNet = net; bestEQ = eq; bestEQAb = eqA; }
        }
    }

    const goldPresent = contrastSp >= 25 && (
        (contrastQ / contrastSp >= 0.42 && contrastQ >= 22)
        || (maxGoldFrac >= 0.55 && contrastQ >= 14)
    );
    const darkFoilPresent = bestQNet >= 13.5 && bestEQ >= bestEQAb * 3.0 && bestQNet >= unNet + 6.5;

    if (goldPresent || darkFoilPresent) {
        const vote = bIsRe ? 0.45 : -0.45;
        return {
            vote,
            rawScore: vote * 2.0,
            totalWeight: 2.0,
            dedicatedSignal: 'R4e_super_pre',
            activeSignals: [`R4e_super_pre_gold:${vote >= 0 ? '+' : ''}${vote.toFixed(2)}(cQ=${contrastQ.toFixed(1)},gf=${maxGoldFrac.toFixed(2)},sNet=${bestQNet.toFixed(1)},unNet=${unNet.toFixed(1)})`],
        };
    }

    // Only declare absent when BOTH gold contrast AND dark-foil stroke excess are clearly absent
    const ratio = contrastSp >= 25 ? contrastQ / contrastSp : 1;
    if (contrastSp >= 25 && ratio <= 0.30 && contrastQ < 18 && maxGoldFrac < 0.35 && bestQNet < Math.max(10.0, unNet + 3.0)) {
        const vote = bIsRe ? -0.45 : 0.45;
        return {
            vote,
            rawScore: vote * 2.0,
            totalWeight: 2.0,
            dedicatedSignal: 'R4e_super_pre',
            activeSignals: [`R4e_super_pre_absent:${vote >= 0 ? '+' : ''}${vote.toFixed(2)}(cQ=${contrastQ.toFixed(1)},gf=${maxGoldFrac.toFixed(2)},sNet=${bestQNet.toFixed(1)})`],
        };
    }
    return null;
}

/** Mean absolute luma on the 200×280 catalog warp. Identical SAMPLE JPEGs sit near 2. */
export function catalogWholeMad(aFeat, bFeat) {
    const a = aFeat?.f200?.rgba;
    const b = bFeat?.f200?.rgba;
    if (!a || !b || a.length !== b.length || a.length < 200 * 280 * 4) return 99;
    let s = 0;
    const n = (a.length / 4) | 0;
    for (let i = 0; i < a.length; i += 4) {
        const la = 0.299 * a[i] + 0.587 * a[i + 1] + 0.114 * a[i + 2];
        const lb = 0.299 * b[i] + 0.587 * b[i + 1] + 0.114 * b[i + 2];
        s += Math.abs(la - lb);
    }
    return s / n;
}

// Dense, unfiltered luma NCC. Unlike the small hp1 shifts used for ink
// differences, the bottom-right ID can be displaced by a whole border.
function shiftedPatch(q, ref, width, box, dxMin, dxMax, dyMin, dyMax) {
    const { rBuf, nR, rw, rh, n } = getAlignRefPatch(ref, width, ...box, 1);
    if (nR < n) return null;
    let best = null;
    for (let dy = dyMin; dy <= dyMax; dy++) {
        for (let dx = dxMin; dx <= dxMax; dx++) {
            let sum = 0, sq = 0, dot = 0, k = 0;
            for (let j = 0; j < rh; j++) {
                const start = (box[1] + dy + j) * width + box[0] + dx;
                for (let i = start; i < start + rw; i++) {
                    const v = q[i];
                    sum += v;
                    sq += v * v;
                    dot += v * rBuf[k++];
                }
            }
            const variance = sq - sum * sum / n;
            if (variance < n) continue;
            const corr = dot / Math.sqrt(variance * nR);
            if (!best || corr > best.corr) best = { dx, dy, corr, sd: Math.sqrt(variance / n) };
        }
    }
    return best;
}

function sameOpNumber(a, b) {
    const num = String(a?.number || '').trim().toUpperCase();
    return !!num && num === String(b?.number || '').trim().toUpperCase();
}

function sameOpSet(a, b) {
    const key = a?.group_abbr && b?.group_abbr ? 'group_abbr' : 'group_name';
    return !!a?.[key] && a[key] === b?.[key];
}

function opArtLuma(feat) {
    const rgba = feat?.f200?.rgba;
    if (rgba?.length !== 200 * 280 * 4) return null;
    const g = new Float32Array(200 * 280);
    for (let i = 0; i < g.length; i++) g[i] = 0.299 * rgba[i * 4] + 0.587 * rgba[i * 4 + 1] + 0.114 * rgba[i * 4 + 2];
    return g;
}

function opArtScores(qFeat, aFeat, bFeat) {
    const [q, a, b] = [qFeat, aFeat, bFeat].map(opArtLuma);
    if (!q || !a || !b) return null;
    const score = (x, y) => shiftedPatch(x, y, 200, [22, 40, 178, 125], -8, 8, -8, 8)?.corr;
    const qa = score(q, a), qb = score(q, b), ab = score(a, b);
    return [qa, qb, ab].every(Number.isFinite) ? { qa, qb, ab } : null;
}

const OP_ALT_SUFFIX = /\s*\(Alternate Art\)$/i;
const OP_TEXTURED_SUFFIX = /\s*\(Textured Foil\)$/i;
const STAR_BOX = [526, 782, 538, 793];

// Only the literal base / Alternate Art pair, never Manga, SP, promotional
// or cross-set siblings that happen to share the normalized card name.
function altRegularPair(a, b) {
    if (!sameOpNumber(a, b) || !sameOpSet(a, b)) return false;
    const alt = OP_ALT_SUFFIX.test(a.name) ? a : b;
    const plain = alt === a ? b : a;
    return !!plain.name && OP_ALT_SUFFIX.test(alt.name) && alt.name.replace(OP_ALT_SUFFIX, '') === plain.name
        && !/\b(?:manga|promo|foil|reprint|alternate art|wanted poster|parallel)\b|\(SP\)/i.test(plain.name);
}

function prbStarPair(a, b) {
    if (!sameOpNumber(a, b)) return false;
    const star = OP_TEXTURED_SUFFIX.test(a.name) ? a : b;
    const plain = star === a ? b : a;
    return !!plain.name && OP_TEXTURED_SUFFIX.test(star.name) && star.name.replace(OP_TEXTURED_SUFFIX, '') === plain.name
        && /^PRB-?01\b/i.test(star.group_abbr || star.group_name)
        && /^(?:OP|EB|ST)-?\d+\b/i.test(plain.group_abbr || plain.group_name)
        && !OP_RELEASE_EVENT_RE.test(plain.group_name);
}

function rarityStarVote(q, a, b, starIsB) {
    if (!(q.rawW >= 400 && a.rawW >= 300 && b.rawW >= 300)) return 0;
    const star = starIsB ? b : a, plain = starIsB ? a : b;
    const sd = (f, dy = 0, dx = 0) => extractNormPatch(f.gray, 600, 840, STAR_BOX, dy, dx).std;
    if (sd(star) < 40 || sd(plain) > 6) return 0;
    const anchor = shiftedPatch(q.gray, star.gray, 600, [483, 792, 566, 808], -38, 34, -62, 32);
    if (!anchor || anchor.corr < 0.60 || anchor.sd < 18) return 0;
    const { dx, dy } = anchor;
    const scanSd = sd(q, dy, dx);
    // Dark strokes only count as presence if they actually resemble the star.
    const present = scanSd >= 20 && shiftedPatch(q.gray, star.gray, 600, STAR_BOX, dx - 2, dx + 2, dy - 2, dy + 2)?.corr >= 0.65;
    if (!present && scanSd > 6) return 0;
    return present === starIsB ? 0.65 : -0.65;
}

/**
 * Score a pair of One Piece candidates (A = base/c0, B = reprint candidate) across all specialized regions
 * and dedicated Release Event / Demo Deck phases.
 * Nearly identical catalog images (Sengoku ST19-002 vs its PRB SAMPLE, wholeMad 2.3) abstain.
 */
export function compareOnePiecePair(qFeat, aFeat, bFeat, metaA = null, metaB = null) {
    if (qFeat?._rotAlts?.length && aFeat?.hp1) {
        let best = qFeat, bestCorr = -9;
        for (const cand of [qFeat, ...qFeat._rotAlts]) {
            let dot = 0, nQ = 0, nA = 0;
            for (let y = 40; y < 800; y += 8) {
                const row = y * 600;
                for (let x = 40; x < 560; x += 8) {
                    const qv = cand.hp1[row + x], av = aFeat.hp1[row + x];
                    dot += qv * av; nQ += qv * qv; nA += av * av;
                }
            }
            const c = dot / (Math.sqrt(nQ * nA) + 1e-6);
            if (c > bestCorr) { bestCorr = c; best = cand; }
        }
        qFeat = best;
    }

    const anchorTopRight  = [0.910, 0.060, 0.082, 0.200];
    const anchorBotRight  = [0.850, 0.620, 0.142, 0.350];
    const anchorCardId    = [0.720, 0.905, 0.250, 0.070];
    const anchorStamp     = [0.720, 0.700, 0.230, 0.160];
    const anchorReStamp   = [0.550, 0.500, 0.400, 0.200];
    const anchorLeftStamp = [0.050, 0.580, 0.450, 0.220];
    const anchorText      = [0.060, 0.580, 0.880, 0.240];

    let _r1, _r1Brush, _r2a, _r2bDemo, _r2Cpy, _r3b, _r6a, _r6b, _dg200, _bhtDiff;
    let presenceTriggered = false;
    const getR1 = () => (_r1 !== undefined ? _r1 : (_r1 = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R1_ARTIST, anchorTopRight, 12, 14)));
    const getR1Brush = () => {
        if (_r1Brush !== undefined) return _r1Brush;
        const r = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R1_PAINTBRUSH, anchorTopRight, 12, 14, { allowPresence: true, minMaxStd: 16.0 });
        if (r.presenceWouldThrow) presenceTriggered = true;
        return (_r1Brush = r);
    };
    const getR2a = () => {
        if (_r2a !== undefined) return _r2a;
        const r2a = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R2A_EN_ICON, anchorBotRight, 12, 8, { allowPresence: true, minMaxStd: 13.5 });
        if (r2a.presenceWouldThrow) presenceTriggered = true;
        if (r2a.presenceBox) {
            const eA = measureEnAboveBandai(aFeat);
            const eB = measureEnAboveBandai(bFeat);
            const eQ = measureEnAboveBandai(qFeat);
            if (eA && eB && eQ) {
                const catDiff = Math.abs(eA.ratio - eB.ratio);
                r2a.enRatioGain = eB.ratio - eA.ratio;
                r2a.bandaiMean = eQ.bandaiMean;
                if (catDiff >= 0.40 && eQ.bandaiMean >= 12.0) {
                    const dA = Math.abs(eQ.ratio - eA.ratio);
                    const dB = Math.abs(eQ.ratio - eB.ratio);
                    const enVote = Math.max(-1, Math.min(1, (dA - dB) / (catDiff + 0.15)));
                    r2a.inkVote = enVote;
                    r2a.vote = enVote * 0.65;
                    if (Math.abs(enVote) >= 0.45) {
                        if (enVote > 0) r2a.fitB = Math.max(r2a.fitB, 0.55);
                        else r2a.fitA = Math.max(r2a.fitA, 0.55);
                        r2a.fitDiff = r2a.fitB - r2a.fitA;
                    }
                } else if (eQ.bandaiMean < 9.0 && Math.max(r2a.fitA, r2a.fitB) < 0.55) {
                    // Blurry scan (e.g. soft webcam photo where BANDAI MADE IN JAPAN itself is unresolvable):
                    // abstain on R2A_EN_ICON instead of hallucinating "no EN" from low patch std.
                    r2a.presenceBox = false;
                    r2a.inkVote = 0;
                    r2a.vote = 0;
                    r2a.diffStrength = 0;
                }
            }
        }
        return (_r2a = r2a);
    };
    const getR2bDemo = () => {
        if (_r2bDemo !== undefined) return _r2bDemo;
        const r = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R2B_DEMO_TEXT, anchorBotRight, 12, 10, { allowPresence: true, minMaxStd: 12.0 });
        if (r.presenceWouldThrow) presenceTriggered = true;
        return (_r2bDemo = r);
    };
    const getR2Cpy = () => (_r2Cpy !== undefined ? _r2Cpy : (_r2Cpy = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R2_COPYRIGHT, anchorBotRight, 12, 8)));
    const getR3b = () => (_r3b !== undefined ? _r3b : (_r3b = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R3B_BLOCK_NUM, anchorCardId, 10, 8)));
    let _r3Id, _r4Hat, _r4Deck, _r4Pre, _r4cRe, _r4dReLow, _r4eLeft;
    const getR3Id    = () => (_r3Id    !== undefined ? _r3Id    : (_r3Id    = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R3_CARD_ID, anchorCardId, 10, 8)));
    const getR4Hat   = () => (_r4Hat   !== undefined ? _r4Hat   : (_r4Hat   = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4_HAT_STAMP, [0.680, 0.450, 0.280, 0.180], 12, 8)));
    const getR4Deck  = () => (_r4Deck  !== undefined ? _r4Deck  : (_r4Deck  = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4A_DECK_STAMP, anchorStamp, 12, 8)));
    const getR4Pre   = () => (_r4Pre   !== undefined ? _r4Pre   : (_r4Pre   = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4B_PRE_STAMP, [0.56, 0.58, 0.38, 0.18], 12, 8)));
    const getR4cRe   = () => (_r4cRe   !== undefined ? _r4cRe   : (_r4cRe   = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4C_RE_STAMP, anchorReStamp, 12, 8)));
    const getR4dReLow = () => (_r4dReLow !== undefined ? _r4dReLow : (_r4dReLow = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4D_RE_LOW, anchorStamp, 12, 8)));
    const getR4eLeft = () => (_r4eLeft !== undefined ? _r4eLeft : (_r4eLeft = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R4E_LEFT_STAMP, anchorLeftStamp, 12, 8)));
    const getR6a = () => (_r6a !== undefined ? _r6a : (_r6a = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R6A_TEXTBOX, anchorText, 10, 8)));
    const getR6b = () => (_r6b !== undefined ? _r6b : (_r6b = roiDiffVote600(qFeat, aFeat, bFeat, ONEPIECE_ROIS.R6B_NAME_BAR, [0.18, 0.80, 0.64, 0.17], 22, 8)));
    const getDg200 = () => (_dg200 !== undefined ? _dg200 : (_dg200 = dgVote(qFeat.f200.dg, aFeat.f200.dg, bFeat.f200.dg, 30)));
    const getBhtDiff = () => (_bhtDiff !== undefined ? _bhtDiff : (_bhtDiff = subhashDist(qFeat.f200.bht, aFeat.f200.bht) - subhashDist(qFeat.f200.bht, bFeat.f200.bht)));

    const textA = metaA ? `${metaA.name || ''} ${metaA.group_name || ''} ${metaA.group_abbr || ''}` : '';
    const textB = metaB ? `${metaB.name || ''} ${metaB.group_name || ''} ${metaB.group_abbr || ''}` : '';
    const isRePair = (textA || textB) ? (OP_RELEASE_EVENT_RE.test(textA) !== OP_RELEASE_EVENT_RE.test(textB)) : false;
    const isDemoPair = (textA || textB) ? (OP_DEMO_DECK_RE.test(textA) !== OP_DEMO_DECK_RE.test(textB)) : false;
    const isDeckStampPair = (textA || textB) ? (OP_DECK_STAMP_RE.test(textA) !== OP_DECK_STAMP_RE.test(textB)) : false;
    const isDashPackPair = (textA || textB) ? (OP_DASH_PACK_RE.test(textA) !== OP_DASH_PACK_RE.test(textB)) : false;
    const aPromoStamp = OP_PROMO_STAMP_RE.test(textA);
    const bPromoStamp = OP_PROMO_STAMP_RE.test(textB);
    const isPromoStampPair = (textA || textB) ? (aPromoStamp !== bPromoStamp) : false;
    const bothPromoStamps = aPromoStamp && bPromoStamp;
    const pairRegions = {
        get r1() { return getR1(); },
        get r1Brush() { return getR1Brush(); },
        get r2a() { return getR2a(); },
        get r2bDemo() { return getR2bDemo(); },
        get presenceTriggered() { return presenceTriggered; },
        get r2Cpy() { return getR2Cpy(); },
        get r3b() { return getR3b(); },
        get r3Id() { return getR3Id(); },
        get r4Hat() { return getR4Hat(); },
        get r4Deck() { return getR4Deck(); },
        get r4Pre() { return getR4Pre(); },
        get r4cRe() { return getR4cRe(); },
        get r4dReLow() { return getR4dReLow(); },
        get r4eLeft() { return getR4eLeft(); },
        get r6a() { return getR6a(); },
        get r6b() { return getR6b(); },
        get dg200() { return getDg200(); },
        get bhtDiff() { return getBhtDiff(); },
    };

    const dedicated = (dedicatedSignal, vote) => ({
        vote, rawScore: vote * 2, totalWeight: 2, dedicatedSignal,
        activeSignals: [`${dedicatedSignal}:${vote.toFixed(2)}`], regions: pairRegions,
    });
    if (prbStarPair(metaA, metaB)) {
        const starIsB = OP_TEXTURED_SUFFIX.test(metaB.name);
        const vote = rarityStarVote(qFeat, aFeat, bFeat, starIsB);
        if (vote) return dedicated('R3_rarity_star', vote);
        // Never promote a plain OP/EB/ST card to PRB01 (Textured Foil) via R1_artist/paintbrush glare alone.
        if (starIsB) return { vote: 0, rawScore: 0, totalWeight: 0, activeSignals: [], regions: pairRegions };
    }
    if (altRegularPair(metaA, metaB)) {
        const art = opArtScores(qFeat, aFeat, bFeat);
        if (art && art.ab <= 0.30 && Math.max(art.qa, art.qb) >= 0.55 && Math.abs(art.qa - art.qb) >= 0.35) {
            return dedicated('OP_art_verified', art.qb > art.qa ? 0.65 : -0.65);
        }
    }

    // Dedicated Phase: Gold DON!! vs plain DON!! outer border gold warmth
    if (/\bDON!!/i.test(textA) && /\bDON!!/i.test(textB) && (/\(Gold\)/i.test(textA) !== /\(Gold\)/i.test(textB))) {
        const bA = measureOuterBorderGold(aFeat);
        const bB = measureOuterBorderGold(bFeat);
        const bQ = measureOuterBorderGold(qFeat);
        if (bA && bB && bQ && Math.abs(bA.meanW - bB.meanW) >= 50 && Math.abs(bA.yelFrac - bB.yelFrac) >= 0.50) {
            const dA = Math.abs(bQ.meanW - bA.meanW) / 100 + Math.abs(bQ.yelFrac - bA.yelFrac);
            const dB = Math.abs(bQ.meanW - bB.meanW) / 100 + Math.abs(bQ.yelFrac - bB.yelFrac);
            if (Math.abs(dA - dB) >= 0.40) {
                const vote = dB < dA ? 0.45 : -0.45;
                return {
                    vote,
                    rawScore: vote * 2.0,
                    totalWeight: 2.0,
                    activeSignals: [`DON_border_gold:${vote >= 0 ? '+' : ''}${vote.toFixed(2)}(wQ=${bQ.meanW.toFixed(1)},wA=${bA.meanW.toFixed(1)},wB=${bB.meanW.toFixed(1)})`],
                    regions: pairRegions,
                };
            }
        }
    }

    // Dedicated Phase: Release Event / Pre-Release Stamp Detector
    // When comparing a Release Event / Pre-Release printing against a non-Release-Event printing,
    // the distinguishing feature on the card is the gold "Release Event" / "Pre-Release" /
    // "2nd Anniversary" / "Super Pre-Release" stamp (right-side R4C/R4B/R4D or left-side R4E).
    if (isRePair) {
        const bIsRe = OP_RELEASE_EVENT_RE.test(textB);
        const isSuperPre = OP_SUPER_PRE_RE.test(textA) || OP_SUPER_PRE_RE.test(textB);
        // Super Pre-Release gold stamps live exclusively on the left (R4E_LEFT_STAMP); the
        // unstamped ST-01..04 / Revision Pack catalogs carry a SAMPLE watermark whose "LE"
        // otherwise inflates R4C_RE_STAMP on the right and blocks demotion of unstamped scans.
        if (isSuperPre) {
            const spHit = detectSuperPreGoldStamp(qFeat, aFeat, bFeat, bIsRe);
            if (spHit) {
                return { ...spHit, regions: pairRegions };
            }
            // In the gold-pixel dead zone, abstain rather than falling through to R4e_left_stamp
            // (unstamped ST-01..04 catalogs carry a SAMPLE watermark that biases left-stamp correlation).
            return {
                vote: 0,
                rawScore: 0,
                totalWeight: 0,
                activeSignals: ['R4e_super_pre_abstain'],
                regions: pairRegions,
            };
        }
        const stampCandidates = isSuperPre
            ? [{ name: 'R4e_left_stamp', res: getR4eLeft() }]
            : [
                { name: 'R4c_re_stamp', res: getR4cRe() },
                { name: 'R4e_left_stamp', res: getR4eLeft() },
                { name: 'R4b_pre_stamp', res: getR4Pre() },
                { name: 'R4d_re_low', res: getR4dReLow() },
            ].sort((x, y) => y.res.diffStrength - x.res.diffStrength);
        const bestStamp = stampCandidates[0];

        // On identical-artwork Release Event / Anniversary catalog pairs (wholeMad < 3.0), check
        // the SAMPLE-immune physical gold-foil stamp detector in BOTH directions (promotes genuine
        // stamped scans even when foil reflections or left/right slot placement weaken R4c/R4e,
        // and protects stamped leads from false demotion). Skip short-circuiting when bestStamp
        // has a clear catalog stamp difference and strongly fits the unstamped base printing.
        const bestStampHasDiff = bestStamp.res.diffStrength >= 0.22;
        const bestStampStronglyUnstamped = bestStamp.res.diffStrength >= 0.40 && (bIsRe
            ? ((bestStamp.res.fitA >= 0.50 && bestStamp.res.fitDiff <= -0.08)
                || (bestStamp.res.fitB < 0.38 && bestStamp.res.fitDiff <= -0.05))
            : ((bestStamp.res.fitB >= 0.50 && bestStamp.res.fitDiff >= 0.08)
                || (bestStamp.res.fitA < 0.38 && bestStamp.res.fitDiff >= 0.05)));
        if (!isSuperPre && !bestStampStronglyUnstamped && catalogWholeMad(aFeat, bFeat) < 3.0
            && (qFeat.rawW || 0) >= 300 && (aFeat.rawW || 0) >= 300 && (bFeat.rawW || 0) >= 300) {
            const foilHit = detectGoldFoilStamp(qFeat, aFeat, bFeat, bIsRe, bestStampHasDiff);
            if (foilHit) {
                return { ...foilHit, regions: pairRegions };
            }
        }

        if (bestStamp.res.diffStrength < 0.22) {
            const demoteVote = bIsRe ? -0.35 : 0.35;
            return {
                vote: demoteVote,
                rawScore: demoteVote,
                totalWeight: 1.0,
                activeSignals: [`RE_identical_catalog:${demoteVote >= 0 ? '+' : ''}${demoteVote.toFixed(2)}`],
                regions: pairRegions,
            };
        }

        const sv = bestStamp.res.vote;
        const fd = bestStamp.res.fitDiff;
        let reVote = 0.55 * sv + 0.45 * fd;
        if (bIsRe) {
            if (bestStamp.res.fitB < 0.48 || fd < 0.10) {
                reVote = Math.min(0, reVote);
            }
        } else if (fd > 0.04 || bestStamp.res.fitA < 0.42) {
            reVote = Math.max(reVote, 0.28 + fd);
        }
        return {
            vote: reVote,
            rawScore: reVote * bestStamp.res.diffStrength * 2.0,
            totalWeight: bestStamp.res.diffStrength * 2.0,
            activeSignals: [`${bestStamp.name}:${reVote >= 0 ? '+' : ''}${reVote.toFixed(2)}(ds=${bestStamp.res.diffStrength.toFixed(2)},fitA=${bestStamp.res.fitA.toFixed(2)},fitB=${bestStamp.res.fitB.toFixed(2)})`],
            regions: pairRegions,
        };
    }

    // Straw Hat / Deck emblem: Set Sail Deck Set and Learn Together Deck Set vs the unstamped main set.
    // The main-set catalog SAMPLE watermark corrupts the text box, so the stamp ROIs decide.
    let skipDeckHatRoi = false;
    if (isDeckStampPair) {
        const r2a = getR2a();
        if (r2a.presenceBox && Math.abs(r2a.inkVote) >= 0.45 && r2a.diffStrength >= 0.55 && r2a.fitDiff * Math.sign(r2a.inkVote) >= 0.04) {
            return {
                vote: r2a.vote,
                rawScore: r2a.vote * 2.0,
                totalWeight: 2.0,
                activeSignals: [`R2a_en_icon:${r2a.vote >= 0 ? '+' : ''}${r2a.vote.toFixed(2)}(ds=${r2a.diffStrength.toFixed(2)},ink=${r2a.inkVote.toFixed(2)})`],
                regions: pairRegions,
            };
        }
        const bIsDeck = OP_DECK_STAMP_RE.test(textB);
        const _r4Hat = getR4Hat();
        const _r4Deck = getR4Deck();
        const stampCandidates = [
            { name: 'R4_hat_stamp', res: _r4Hat },
            { name: 'R4a_deck_stamp', res: _r4Deck },
        ].sort((x, y) => y.res.diffStrength - x.res.diffStrength);
        let bestStamp = stampCandidates[0];
        // SAMPLE letters across the booster art inflate R4_HAT_STAMP (ds 0.88–1.27) and
        // hide the Set Sail flame in R4A_DECK_STAMP. Keep the hat ROI when that flame
        // box is quiet (the synthetic Gan.Fall / Rifle / Nami stamps live only there).
        const fitDeck = bIsDeck ? _r4Deck.fitB : _r4Deck.fitA;
        const deckAgrees = (res) => Math.abs(res.vote) >= 0.08
            && Math.abs(_r4Deck.vote) >= 0.08
            && Math.sign(res.vote) === Math.sign(_r4Deck.vote);
        const trustDeckRoi = _r4Deck.diffStrength >= 0.45 && (deckAgrees(r2a) || deckAgrees(getR1Brush()) || fitDeck < 0.25);
        if (bestStamp.name === 'R4_hat_stamp' && trustDeckRoi) {
            bestStamp = { name: 'R4a_deck_stamp', res: _r4Deck };
        }
        const cA = deckEmblemCount(aFeat);
        const cB = deckEmblemCount(bFeat);
        const hi = Math.max(cA, cB);
        const lo = Math.min(cA, cB);
        const catalogsDiffer = hi >= 160 && (lo <= 40 ? hi - lo >= 160 : hi >= lo * 4 + 120);
        const wfA = hatSampleWhiteFrac(aFeat);
        const wfB = hatSampleWhiteFrac(bFeat);
        const sampleAsymmetricHat = Math.max(wfA, wfB) >= 0.15 && Math.min(wfA, wfB) <= 0.04;
        // When neither catalog has a deck emblem and one side carries a white SAMPLE watermark
        // across the right stamp slot (e.g. OP11 Nami vs unstamped LT01 Nami), both R4_HAT_STAMP
        // and R4A_DECK_STAMP are watermark noise — skip them and let the multi-region vote decide.
        if (!catalogsDiffer && sampleAsymmetricHat) {
            skipDeckHatRoi = true;
        }
        if (!skipDeckHatRoi && bestStamp.res.diffStrength < 0.22) {
            const demoteVote = bIsDeck ? -0.35 : 0.35;
            return {
                vote: demoteVote,
                rawScore: demoteVote,
                totalWeight: 1.0,
                activeSignals: [`deck_identical_catalog:${demoteVote >= 0 ? '+' : ''}${demoteVote.toFixed(2)}`],
                regions: pairRegions,
            };
        }
        if (!skipDeckHatRoi) {
            const sv = bestStamp.res.vote;
            const fd = bestStamp.res.fitDiff;
            let deckVote = 0.55 * sv + 0.45 * fd;
            if (bIsDeck) {
                if (bestStamp.res.fitB < 0.48 || fd < 0.10) deckVote = Math.min(0, deckVote);
            } else if (fd > 0.04 || (bestStamp.res.fitA < 0.25 && sv > 0.02)) {
                // A faint or slightly shifted genuine stamp still correlates with A and votes against B.
                // Only boost the demotion when the scan has near-zero stamp correlation and the pixel
                // vote actually prefers the unstamped card.
                deckVote = Math.max(deckVote, 0.24 + Math.max(-0.08, fd));
            }
            // Hat correlation still clinging to the emblem catalog while the scan has no
            // straw-hat / flame pixels: SAMPLE, not the stamp, made that ROI loud.
            if (bestStamp.name === 'R4_hat_stamp') {
                const cQ = deckEmblemCount(qFeat);
                const scanIsPlain = cQ <= Math.max(40, lo + 30) && cQ <= hi * 0.25;
                if (catalogsDiffer && scanIsPlain) {
                    const emblemIsB = cB > cA;
                    const hatPrefersEmblem = emblemIsB ? bestStamp.res.vote > 0.05 : bestStamp.res.vote < -0.05;
                    if (hatPrefersEmblem) {
                        const emblemVote = emblemIsB ? -0.55 : 0.55;
                        return {
                            vote: emblemVote,
                            rawScore: emblemVote * 2.0,
                            totalWeight: 2.0,
                            activeSignals: [`R4a_deck_stamp:${emblemVote >= 0 ? '+' : ''}${emblemVote.toFixed(2)}(emblem Q=${cQ} A=${cA} B=${cB})`],
                            regions: pairRegions,
                        };
                    }
                }
                // Lower straw-hat band [0.75, 0.565, 0.92, 0.625] sits below SAMPLE and above the
                // yellow lower border: demote the emblem printing even when R4_hat_stamp abstains.
                const hA = lowerHatYellowFrac(aFeat);
                const hB = lowerHatYellowFrac(bFeat);
                const hQ = lowerHatYellowFrac(qFeat);
                if (((hA >= 0.12 && hB <= 0.02) || (hB >= 0.12 && hA <= 0.02)) && hQ <= 0.05) {
                    const emblemVote = hB >= 0.12 ? -0.55 : 0.55;
                    return {
                        vote: emblemVote,
                        rawScore: emblemVote * 2.0,
                        totalWeight: 2.0,
                        activeSignals: [`R4_hat_lower_yellow:${emblemVote >= 0 ? '+' : ''}${emblemVote.toFixed(2)}(hQ=${hQ.toFixed(3)},hA=${hA.toFixed(3)},hB=${hB.toFixed(3)})`],
                        regions: pairRegions,
                    };
                }
            }
            return {
                vote: deckVote,
                rawScore: deckVote * bestStamp.res.diffStrength * 2.0,
                totalWeight: bestStamp.res.diffStrength * 2.0,
                activeSignals: [`${bestStamp.name}:${deckVote >= 0 ? '+' : ''}${deckVote.toFixed(2)}(ds=${bestStamp.res.diffStrength.toFixed(2)},fitA=${bestStamp.res.fitA.toFixed(2)},fitB=${bestStamp.res.fitB.toFixed(2)})`],
                regions: pairRegions,
            };
        }
    }

    // Numbered Demo Deck: vertical NOT FOR SALE DEMO ink on the scan, even when the
    // Demo Deck catalog JPEG itself has no overlay (Luffy). A flat non-demo border loses.
    if (isDemoPair) {
        const bIsDemo = OP_DEMO_DECK_RE.test(textB);
        const qSd = demoBorderStroke(qFeat);
        const nonDemoSd = demoBorderStroke(bIsDemo ? aFeat : bFeat);
        if (qSd >= 5.5 && nonDemoSd <= 2.5 && qSd >= nonDemoSd + 4) {
            const demoVote = bIsDemo ? 0.62 : -0.62;
            return {
                vote: demoVote,
                rawScore: demoVote * 2.0,
                totalWeight: 2.0,
                activeSignals: [`R2b_demo_text:${demoVote >= 0 ? '+' : ''}${demoVote.toFixed(2)}(sdQ=${qSd.toFixed(1)},sdNon=${nonDemoSd.toFixed(1)})`],
                regions: pairRegions,
            };
        }
    }

    // Dash Pack is full-bleed: the effect box is dark art. The standard printing has an opaque white box.
    if (isDashPackPair) {
        // Underexposure can make a white box look like Dash. Require both
        // shifted art and the independent text subhash to prefer the regular.
        const regularSign = OP_DASH_PACK_RE.test(textA) ? 1 : -1;
        const dash = regularSign > 0 ? metaA : metaB, regular = regularSign > 0 ? metaB : metaA;
        if (sameOpNumber(metaA, metaB) && sameOpSet(metaA, metaB)
            && dash.name?.replace(/\s+\(Dash Pack\)$/i, '') === regular.name && regularSign * getBhtDiff() >= 0.10) {
            const art = opArtScores(qFeat, aFeat, bFeat);
            if (art && (regularSign > 0 ? art.qb : art.qa) >= 0.62 && regularSign * (art.qb - art.qa) >= 0.12) {
                return dedicated('R6_dash_art', regularSign * 0.60);
            }
        }
        const stQ = textboxPanelStats(qFeat);
        const stA = textboxPanelStats(aFeat);
        const stB = textboxPanelStats(bFeat);
        if (Math.abs(stA.whiteFrac - stB.whiteFrac) >= 0.25 && Math.abs(stA.meanL - stB.meanL) >= 35) {
            const dWA = Math.abs(stQ.whiteFrac - stA.whiteFrac);
            const dWB = Math.abs(stQ.whiteFrac - stB.whiteFrac);
            const vW = (dWA - dWB) / (Math.abs(stA.whiteFrac - stB.whiteFrac) + 0.10);
            const dLA = Math.abs(stQ.meanL - stA.meanL);
            const dLB = Math.abs(stQ.meanL - stB.meanL);
            const vL = (dLA - dLB) / (Math.abs(stA.meanL - stB.meanL) + 10.0);
            const dashVote = Math.max(-1, Math.min(1, 0.55 * vW + 0.45 * vL));
            return {
                vote: dashVote,
                rawScore: dashVote * 2.0,
                totalWeight: 2.0,
                activeSignals: [`R6_dash_textbox:${dashVote >= 0 ? '+' : ''}${dashVote.toFixed(2)}(wfQ=${stQ.whiteFrac.toFixed(2)},wfA=${stA.whiteFrac.toFixed(2)},wfB=${stB.whiteFrac.toFixed(2)})`],
                regions: pairRegions,
            };
        }
    }

    // Localized promo/anniversary stamp on an otherwise identical catalog image (wholeMad < 3.0):
    // e.g. Carrying On His Will vs 3rd Anniversary Tournament Cards where the stamp varies across
    // left/right mid/low slots (and Bandai's SAMPLE mock sometimes places it on the opposite side).
    // Both sides stamped (Event Pack vs 4th Anniversary P-100) compare the two stamp templates.
    // Pirate / Jolly Roger / Textured Foil and DON!! (Gold) differ in the name bar or top map border.
    const foilGoldSide = (t) => /\b(?:pirate foil|jolly roger foil|textured foil)\b|\(gold\)/i.test(t);
    const foilGoldPair = foilGoldSide(textA) !== foilGoldSide(textB);
    const deckClass = (t) => (/\bPRB-?\d+|premium booster/i.test(t) ? 'prb' : (/\bST-?\d+/i.test(t) ? 'st' : ''));

    // Right-border vertical "NOT FOR SALE" above "EN" (e.g. Store 2-on-2 / Promo vs PRB02 Reprint).
    // Locks onto the scan's own copyright column so small crop shifts do not miss the border text.
    const nfsA = rightBorderNotForSaleStats(aFeat);
    const nfsB = rightBorderNotForSaleStats(bFeat);
    const nfsQ = rightBorderNotForSaleStats(qFeat);
    if (nfsA && nfsB && nfsQ && nfsQ.cpyEdge >= 8.0) {
        const aHasNfs = nfsA.nfsEdge >= 12.0 && nfsA.darkFrac >= 0.12;
        const bHasNfs = nfsB.nfsEdge >= 12.0 && nfsB.darkFrac >= 0.12;
        const aBlankNfs = nfsA.nfsEdge <= 3.5 && nfsA.darkFrac <= 0.03;
        const bBlankNfs = nfsB.nfsEdge <= 3.5 && nfsB.darkFrac <= 0.03;
        if ((aHasNfs && bBlankNfs) || (bHasNfs && aBlankNfs)) {
            const qBlank = nfsQ.nfsEdge <= 4.0 && nfsQ.darkFrac <= 0.04;
            const qHas = nfsQ.nfsEdge >= 10.0 && nfsQ.darkFrac >= 0.10 && nfsQ.nfsEdge >= 0.35 * nfsQ.cpyEdge;
            if (qBlank || qHas) {
                const wantB = bHasNfs ? qHas : qBlank;
                const nfsVote = wantB ? 0.65 : -0.65;
                return {
                    vote: nfsVote,
                    rawScore: nfsVote * 2.0,
                    totalWeight: 2.0,
                    activeSignals: [`R2c_not_for_sale:${nfsVote >= 0 ? '+' : ''}${nfsVote.toFixed(2)}(eQ=${nfsQ.nfsEdge.toFixed(1)},eA=${nfsA.nfsEdge.toFixed(1)},eB=${nfsB.nfsEdge.toFixed(1)})`],
                    regions: pairRegions,
                };
            }
        }
    }

    // Pirate / Jolly Roger / Textured Foil top white border nautical-map pattern vs flat white Reprint.
    if (foilGoldPair) {
        const topA = topBorderMapStats(aFeat);
        const topB = topBorderMapStats(bFeat);
        const topQ = topBorderMapStats(qFeat, true);
        if (topA && topB && topQ && topQ.mean >= 180) {
            const aFlat = topA.sd <= 3.0 && topA.edge <= 0.8;
            const bFlat = topB.sd <= 3.0 && topB.edge <= 0.8;
            const aMap = topA.sd >= 9.0 && topA.edge >= 3.0;
            const bMap = topB.sd >= 9.0 && topB.edge >= 3.0;
            if ((aFlat && bMap) || (bFlat && aMap)) {
                const qMap = topQ.sd >= 8.5 && topQ.edge >= 2.8;
                const qFlat = topQ.sd <= 4.5 && topQ.edge <= 1.4;
                if (qMap || qFlat) {
                    const wantB = bMap ? qMap : qFlat;
                    const topVote = wantB ? 0.55 : -0.55;
                    return {
                        vote: topVote,
                        rawScore: topVote * 2.0,
                        totalWeight: 2.0,
                        dedicatedSignal: 'R7_top_map_border',
                        topEdge: topQ.edge,
                        activeSignals: [`R7_top_map_border:${topVote >= 0 ? '+' : ''}${topVote.toFixed(2)}(sdQ=${topQ.sd.toFixed(1)},edQ=${topQ.edge.toFixed(2)})`],
                        regions: pairRegions,
                    };
                }
            }
        }
    }

    // Name-bar Misprint pair (e.g. O-Robi Misprint vs Nico Robin): the printed name in R6b is
    // the sole distinguishing feature, while catalog photos can differ in overall brightness/crop.
    if (/\bMisprint\b/i.test(textA) !== /\bMisprint\b/i.test(textB)) {
        const r6b = getR6b();
        if (r6b.diffStrength >= 0.30 && Math.abs(r6b.vote) >= 0.18
            && Math.sign(r6b.vote) === Math.sign(r6b.fitDiff) && Math.abs(r6b.fitDiff) >= 0.08) {
            return {
                vote: r6b.vote,
                rawScore: r6b.vote * 2.0,
                totalWeight: 2.0,
                activeSignals: [`R6b_name_bar_misprint:${r6b.vote >= 0 ? '+' : ''}${r6b.vote.toFixed(2)}(ds=${r6b.diffStrength.toFixed(2)},fitA=${r6b.fitA.toFixed(2)},fitB=${r6b.fitB.toFixed(2)})`],
                regions: pairRegions,
            };
        }
    }

    if (catalogWholeMad(aFeat, bFeat) < 3.0) {
        const stPrbPair = deckClass(textA) && deckClass(textB) && deckClass(textA) !== deckClass(textB);
        const nameBarPair = foilGoldPair || stPrbPair;
        if (nameBarPair) {
            const r6b = getR6b();
            if (r6b.diffStrength >= 0.16 && Math.abs(r6b.vote) >= 0.12) {
                return {
                    vote: r6b.vote,
                    rawScore: r6b.vote * 1.2,
                    totalWeight: 1.2,
                    activeSignals: [`R6b_name_bar:${r6b.vote >= 0 ? '+' : ''}${r6b.vote.toFixed(2)}(ds=${r6b.diffStrength.toFixed(2)})`],
                    regions: pairRegions,
                };
            }
        }
        if (isPromoStampPair || bothPromoStamps) {
            const bIsPromo = bothPromoStamps ? true : bPromoStamp;
            const stampHit = detectLocalizedPromoStamp(qFeat, aFeat, bFeat, bIsPromo);
            if (stampHit && !stampHit.empty && Number.isFinite(stampHit.vote)) {
                return { ...stampHit, regions: pairRegions };
            }
            // Anniversary (or other promo stamp) vs an unstamped printing, and the 176x72
            // stamp window is empty on the scan. Same vote as the Release Event empty demotion.
            // A dual-promo stamp hit (_opDualPromo) is allowed out to 3.0 in farFromScan.
            if (isPromoStampPair && stampHit?.empty) {
                const demoteVote = bIsPromo ? -0.35 : 0.35;
                return {
                    vote: demoteVote,
                    rawScore: demoteVote,
                    totalWeight: 1.0,
                    activeSignals: [`OP_promo_empty:${demoteVote >= 0 ? '+' : ''}${demoteVote.toFixed(2)}`],
                    regions: pairRegions,
                };
            }
        }
        if (getR2a().diffStrength < 0.65 && getR1Brush().diffStrength < 0.65) {
            return null;
        }
    }

    const r1 = getR1();
    const r1Brush = getR1Brush();
    const r2a = getR2a();
    const r2bDemo = getR2bDemo();
    const decisiveDemoText = r2bDemo.presenceBox && Math.abs(r2bDemo.inkVote) >= 0.35;
    const enIconSign = Math.sign(r2a.inkVote || 0);
    const r1DisagreesEn = enIconSign !== 0 && (
        (r1.diffStrength >= 0.70 && r1.vote * enIconSign < -0.10)
        || (r1Brush.diffStrength >= 0.70 && r1Brush.vote * enIconSign < -0.10)
    );
    const decisiveEnIcon = r2a.presenceBox && Math.abs(r2a.inkVote) >= 0.35
        && Math.max(r2a.fitA, r2a.fitB) >= 0.25
        && !r1DisagreesEn;

    // Self-anchored Era-1 (paintbrush + artist) vs Era-2 (artist only) fallback when tight
    // scanner crops shift the top-right white border column outside alignRegion600's window.
    const r1AbstainedOrShifted = !r1Brush.presenceBox
        || Math.abs(r1.vote) < 0.15
        || Math.max(r1.fitA, r1.fitB) < 0.65;
    if (!decisiveEnIcon && !foilGoldPair && !isPromoStampPair && !bothPromoStamps && r1AbstainedOrShifted) {
        const pA = detectTopRightPaintbrush(aFeat, 572, 596);
        const pB = detectTopRightPaintbrush(bFeat, 572, 596);
        if (pA.ok && pB.ok && ((pA.hasBrush && pB.noBrush) || (pA.noBrush && pB.hasBrush))) {
            const pQ = detectTopRightPaintbrush(qFeat, 548, 596);
            if (pQ.ok && (pQ.hasBrush || pQ.noBrush)) {
                const wantB = (pB.hasBrush && pQ.hasBrush) || (pA.hasBrush && pQ.noBrush);
                const brushVote = wantB ? 0.55 : -0.55;
                return {
                    vote: brushVote,
                    rawScore: brushVote * 2.0,
                    totalWeight: 2.0,
                    dedicatedSignal: 'R1_paintbrush_2run',
                    queryHasBrush: pQ.hasBrush,
                    activeSignals: [`R1_paintbrush_2run:${brushVote >= 0 ? '+' : ''}${brushVote.toFixed(2)}(xQ=${pQ.bestX},q=${pQ.hasBrush ? 'brush' : 'plain'},a=${pA.hasBrush ? 'brush' : 'plain'},b=${pB.hasBrush ? 'brush' : 'plain'})`],
                    regions: pairRegions,
                };
            }
        }
    }

    const r2Cpy = getR2Cpy();
    const r3b = getR3b();
    const r6a = getR6a();
    const r6b = getR6b();
    const dg200 = getDg200();
    const bhtDiff = getBhtDiff();

    const allowStampRoi = (isDeckStampPair && !skipDeckHatRoi) || isRePair || isPromoStampPair;
    const regions = [
        { name: 'R1_artist',     res: r1,      gain: (decisiveEnIcon && !r1Brush.presenceBox) ? 0.25 : 1.35, minDiff: 0.20 },
        { name: 'R1_paintbrush', res: r1Brush, gain: (decisiveEnIcon && !r1Brush.presenceBox) ? 0.25 : 1.15, minDiff: 0.28 },
        { name: 'R2a_en_icon',   res: r2a,     gain: decisiveEnIcon ? 2.50 : (r1DisagreesEn ? 0.50 : 1.50), minDiff: 0.22 },
        { name: 'R2b_demo_text', res: r2bDemo, gain: (isDemoPair || decisiveDemoText) ? 2.60 : 0.80, minDiff: isDemoPair ? 0.25 : 0.55 },
        { name: 'R2_copyright',  res: r2Cpy,   gain: decisiveEnIcon ? 0.25 : 1.10, minDiff: 0.20 },
        { name: 'R3b_block_num', res: r3b,     gain: 1.40, minDiff: 0.24 },
        { name: 'R3_card_id',    getRes: getR3Id,  gain: isDemoPair ? 1.80 : 0.0, minDiff: 0.30 },
        { name: 'R4_hat_stamp',  getRes: getR4Hat, gain: allowStampRoi ? 1.85 : 0.0, minDiff: 0.28 },
        { name: 'R4a_deck_stamp',getRes: getR4Deck,gain: allowStampRoi ? 1.80 : 0.0, minDiff: 0.28 },
        { name: 'R4b_pre_stamp', getRes: getR4Pre, gain: allowStampRoi ? 1.70 : 0.0, minDiff: 0.28 },
        { name: 'R4c_re_stamp',  getRes: getR4cRe, gain: allowStampRoi ? 1.85 : 0.0, minDiff: 0.42 },
        { name: 'R6a_textbox',   res: r6a,     gain: 1.45, minDiff: 0.14 },
        { name: 'R6b_name_bar',  res: r6b,     gain: 1.20, minDiff: 0.16 },
    ];

    let totalScore = 0;
    let totalWeight = 0;
    const activeSignals = [];

    for (const reg of regions) {
        if (reg.gain <= 0) continue;
        const res = reg.res || reg.getRes();
        const ds = res.diffStrength;
        if (ds >= reg.minDiff) {
            const w = (ds - reg.minDiff * 0.5) * reg.gain;
            totalScore += res.vote * w;
            totalWeight += w;
            activeSignals.push(`${reg.name}:${res.vote >= 0 ? '+' : ''}${res.vote.toFixed(2)}(ds=${ds.toFixed(2)})`);
        }
    }

    if (dg200.d > 3.5 || dg200.meanDiff > 3.5) {
        const md = dg200.meanDiff ?? dg200.d ?? 0;
        if (md > 3.5) {
            const wDg = Math.min(1.5, (md - 2.0) * 0.12);
            totalScore += dg200.v3 * wDg;
            totalWeight += wDg;
            activeSignals.push(`dg200:${dg200.v3 >= 0 ? '+' : ''}${dg200.v3.toFixed(2)}(md=${md.toFixed(1)})`);
        }
    }
    if (aFeat.strokeR6a && bFeat.strokeR6a && qFeat.strokeR6a) {
        const abAnisoDiff = Math.abs(aFeat.strokeR6a.anisotropy - bFeat.strokeR6a.anisotropy);
        const abDensDiff = Math.abs(aFeat.strokeR6a.density - bFeat.strokeR6a.density);
        if (abDensDiff > 0.08 && abAnisoDiff > 0.08) {
            const dQA = Math.abs(qFeat.strokeR6a.anisotropy - aFeat.strokeR6a.anisotropy);
            const dQB = Math.abs(qFeat.strokeR6a.anisotropy - bFeat.strokeR6a.anisotropy);
            const sVote = (dQA - dQB) / (abAnisoDiff + 0.02);
            const wStroke = Math.min(0.6, abDensDiff * 4);
            totalScore += Math.max(-1, Math.min(1, sVote)) * wStroke;
            totalWeight += wStroke;
            activeSignals.push(`R6_stroke:${sVote >= 0 ? '+' : ''}${sVote.toFixed(2)}`);
        }
    }
    if (Math.abs(bhtDiff) > 0.03) {
        totalScore += bhtDiff * 0.8;
        totalWeight += 0.3;
    }

    const finalVote = totalWeight > 0 ? totalScore / totalWeight : 0;

    return {
        vote: finalVote,
        rawScore: totalScore,
        totalWeight,
        activeSignals,
        regions: pairRegions,
    };
}

/**
 * Rerank a candidate pool of same-card-number One Piece printings for query `qFeat`.
 * `keepLead` means a dedicated comparison ruled out the alternate or the
 * matching regular siblings are ambiguous. Do not retry with the generic vote.
 */
export function resolveOnePieceReprint(qFeat, c0Ref, candidateRefs, getRefFeatFn, options = {}) {
    const threshold = options.threshold ?? 0.14;
    const getRefMetaFn = options.getRefMeta ?? (() => null);
    const c0Feat = getRefFeatFn(c0Ref);
    const c0Meta = getRefMetaFn(c0Ref);
    if (!c0Feat || !candidateRefs || candidateRefs.length <= 1) {
        return { chosen: c0Ref, switched: false, score: 0, signals: [] };
    }

    let bestRef = c0Ref;
    let bestVote = 0;
    let bestComp = null;
    let anyPresenceTriggered = false;
    let keepLead = false;
    const compare = (a, b, metaA, metaB) => {
        const result = compareOnePiecePair(qFeat, a, b, metaA, metaB);
        const signal = result?.dedicatedSignal;
        if (signal === 'OP_art_verified' || signal === 'R3_rarity_star') {
            const art = signal === 'OP_art_verified';
            const tagged = (art ? OP_ALT_SUFFIX : OP_TEXTURED_SUFFIX).test(metaA.name) ? metaA : metaB;
            const isPair = art ? altRegularPair : prbStarPair;
            const regular = new Set(candidateRefs.filter(ref => {
                const meta = getRefMetaFn(ref);
                if (isPair(tagged, meta)) return true;
                // An absent star cannot distinguish an original from another
                // unstarred printing of that number, even in a different set.
                if (art || !sameOpNumber(tagged, meta)) return false;
                const f = getRefFeatFn(ref);
                return f?.rawW >= 300 && extractNormPatch(f.gray, 600, 840, STAR_BOX).std <= 6;
            }));
            if (regular.size !== 1) {
                keepLead = true;
                return null;
            }
        }
        if (a === c0Feat && result?.vote < 0 && (signal === 'OP_art_verified' || signal === 'R3_rarity_star' || signal === 'R6_dash_art')) {
            keepLead = true;
        }
        return result;
    };

    for (const candRef of candidateRefs) {
        if (candRef === c0Ref) continue;
        const candFeat = getRefFeatFn(candRef);
        if (!candFeat) continue;
        const candMeta = getRefMetaFn(candRef);
        const comp = compare(c0Feat, candFeat, c0Meta, candMeta);
        if (comp?.regions?.presenceTriggered) anyPresenceTriggered = true;
        if (comp && comp.totalWeight >= 0.10 && comp.vote >= threshold) {
            if (bestRef !== c0Ref) {
                const leaderFeat = getRefFeatFn(bestRef);
                const leaderMeta = getRefMetaFn(bestRef);
                const headToHead = compare(leaderFeat, candFeat, leaderMeta, candMeta);
                if (headToHead?.regions?.presenceTriggered) anyPresenceTriggered = true;
                if (headToHead && (headToHead.vote >= 0.12 || (comp.vote > bestVote && headToHead.vote > 0.05))) {
                    bestRef = candRef;
                    bestVote = Math.max(bestVote, comp.vote);
                    bestComp = comp;
                }
            } else {
                bestRef = candRef;
                bestVote = comp.vote;
                bestComp = comp;
            }
        }
    }

    if (bestRef !== c0Ref && anyPresenceTriggered) {
        const r1 = bestComp?.regions?.r1;
        const r1Brush = bestComp?.regions?.r1Brush;
        const r1Ok = Boolean(r1 && r1Brush && r1.vote >= 0.10 && r1.diffStrength >= 0.50 && r1Brush.vote >= 0.10 && r1Brush.diffStrength >= 0.50);
        const bestFeat = getRefFeatFn(bestRef);
        const bestMeta = getRefMetaFn(bestRef);
        const sameNum = sameOpNumber(c0Meta, bestMeta);
        const hiResOk = (qFeat?.rawW || 0) >= 400 && (c0Feat?.rawW || 0) >= 300 && (bestFeat?.rawW || 0) >= 300;
        const c0D = Number(c0Meta?.d);
        const bestD = Number(bestMeta?.d);
        const pirateEdgeOk = bestComp?.dedicatedSignal === 'R7_top_map_border'
            && (bestComp.topEdge || 0) >= 3.5
            && (!Number.isFinite(c0D) || !Number.isFinite(bestD) || bestD <= c0D + 0.5);
        const brushOk = bestComp?.dedicatedSignal === 'R1_paintbrush_2run' && bestComp.queryHasBrush === true;
        const superPreOk = bestComp?.dedicatedSignal === 'R4e_super_pre';
        // Only an original OP09 and its plain ST-25 reprint with matching
        // artwork. fitB must clear the synthetic 0.55 floor independently.
        const en = bestComp?.regions?.r2a;
        const enOk = sameNum && hiResOk && /^OP09-\d+$/i.test(c0Meta.number)
            && /^OP09\b/i.test(c0Meta.group_abbr || c0Meta.group_name)
            && /^ST-?25\b/i.test(bestMeta.group_abbr || bestMeta.group_name)
            && /\s+\(Reprint\)$/i.test(bestMeta.name)
            && !/\b(?:alternate art|foil|manga|wanted poster|promo|SP)\b/i.test(bestMeta.name)
            && bestMeta.name.replace(/\s+\(Reprint\)$/i, '') === c0Meta.name?.replace(/\s+\(\d+\)$/, '')
            && !OP_PROMO_STAMP_RE.test(c0Meta.group_name)
            && (!Number.isFinite(c0D) || !Number.isFinite(bestD) || bestD <= c0D + 0.5)
            && en?.presenceBox && en.enRatioGain >= 0.50 && en.bandaiMean >= 20
            && en.inkVote >= 0.55 && en.fitB >= 0.65 && en.fitB - en.fitA >= 0.40
            && !(r1.diffStrength >= 0.70 && r1.vote < -0.10)
            && !(r1Brush.diffStrength >= 0.70 && r1Brush.vote < -0.10)
            && catalogWholeMad(c0Feat, bestFeat) <= 5;
        if (enOk) {
            bestComp.dedicatedSignal = 'R2a_en_verified';
            bestComp.activeSignals.unshift('R2a_en_verified');
        }
        const dedicatedOk = sameNum && hiResOk && (pirateEdgeOk || brushOk || superPreOk || enOk
            || ['R3_rarity_star', 'OP_art_verified', 'R6_dash_art'].includes(bestComp?.dedicatedSignal));
        if (!r1Ok && !dedicatedOk) {
            return { chosen: c0Ref, switched: false, score: 0, signals: [], comp: null, keepLead };
        }
    }

    return {
        chosen: bestRef,
        switched: bestRef !== c0Ref,
        keepLead: bestRef === c0Ref && keepLead,
        score: bestVote,
        signals: bestComp ? bestComp.activeSignals : [],
        comp: bestComp,
    };
}

/**
 * Compare a scan against a lead catalog image and a white-padded Illustration Box Vol.9/10
 * promo catalog image after trimming white padding edges (>15% pixels with min(R,G,B) < 220).
 * Auto-sunsets (returns null) once catalog artwork is no longer heavily padded (`padFrac < 0.20`).
 */
export function comparePaddedIllustrationBox(scanImg, leadRefImg, promoRefImg) {
    if (!scanImg?.data || !leadRefImg?.data || !promoRefImg?.data) return null;
    const { width: W, height: H, data: d } = promoRefImg;
    if (W < 40 || H < 40) return null;
    const rowDarkFrac = (y) => {
        let k = 0;
        const row = y * W;
        for (let x = 0; x < W; x++) {
            const i = (row + x) * 4;
            if (Math.min(d[i], d[i + 1], d[i + 2]) < 220) k++;
        }
        return k / W;
    };
    const colDarkFrac = (x, y0, y1) => {
        let k = 0;
        for (let y = y0; y < y1; y++) {
            const i = (y * W + x) * 4;
            if (Math.min(d[i], d[i + 1], d[i + 2]) < 220) k++;
        }
        return k / Math.max(1, y1 - y0);
    };
    let y0 = 0, y1 = H, x0 = 0, x1 = W;
    while (y0 < H - 10 && rowDarkFrac(y0) <= 0.15) y0++;
    while (y1 > y0 + 10 && rowDarkFrac(y1 - 1) <= 0.15) y1--;
    while (x0 < W - 10 && colDarkFrac(x0, y0, y1) <= 0.15) x0++;
    while (x1 > x0 + 10 && colDarkFrac(x1 - 1, y0, y1) <= 0.15) x1--;
    const cw = x1 - x0;
    const ch = y1 - y0;
    if (cw < 20 || ch < 20) return null;
    const padFrac = 1 - (cw * ch) / (W * H);
    if (padFrac < 0.20) return null;

    const artGrid = (img, crop = null) => {
        const ix0 = crop ? crop.x0 : 0;
        const iy0 = crop ? crop.y0 : 0;
        const icw = crop ? crop.w : img.width;
        const ich = crop ? crop.h : img.height;
        const iw = img.width;
        const id = img.data;
        const out = new Float32Array(22 * 12);
        let idx = 0;
        for (let gy = 4; gy <= 15; gy++) {
            const sy0 = iy0 + Math.floor((gy * ich) / 40);
            const sy1 = Math.max(sy0 + 1, iy0 + Math.floor(((gy + 1) * ich) / 40));
            for (let gx = 3; gx <= 24; gx++) {
                const sx0 = ix0 + Math.floor((gx * icw) / 28);
                const sx1 = Math.max(sx0 + 1, ix0 + Math.floor(((gx + 1) * icw) / 28));
                let s = 0, n = 0;
                for (let y = sy0; y < sy1; y++) {
                    const row = y * iw;
                    for (let x = sx0; x < sx1; x++) {
                        const i = (row + x) * 4;
                        s += 0.299 * id[i] + 0.587 * id[i + 1] + 0.114 * id[i + 2];
                        n++;
                    }
                }
                out[idx++] = s / Math.max(1, n);
            }
        }
        return out;
    };
    const gridNcc = (a, b) => {
        let ma = 0, mb = 0;
        for (let i = 0; i < a.length; i++) { ma += a[i]; mb += b[i]; }
        ma /= a.length; mb /= b.length;
        let dot = 0, va = 0, vb = 0;
        for (let i = 0; i < a.length; i++) {
            const da = a[i] - ma, db = b[i] - mb;
            dot += da * db; va += da * da; vb += db * db;
        }
        return dot / (Math.sqrt(va * vb) + 1e-6);
    };
    const qGrid = artGrid(scanImg);
    const cLead = gridNcc(qGrid, artGrid(leadRefImg));
    const cPromo = gridNcc(qGrid, artGrid(promoRefImg, { x0, y0, w: cw, h: ch }));
    return {
        cLead: +cLead.toFixed(4),
        cPromo: +cPromo.toFixed(4),
        padFrac: +padFrac.toFixed(3),
        match: cPromo > 0.80 && Math.abs(cLead) < 0.10,
    };
}

const opRefFeatCache600 = new Map();
const OP_REF_FEAT_CACHE_MAX = 512;

function getCachedRefOnePieceFeatures(refKey, img) {
    const d = img.data;
    const n = d?.byteLength || 0;
    const sig = n > 0
        ? `${refKey}|${img.width}x${img.height}|${n}|${d[0]}|${d[n >> 2]}|${d[n >> 1]}|${d[(n * 3) >> 2]}|${d[n - 1]}`
        : '';
    if (sig) {
        const hit = opRefFeatCache600.get(sig);
        if (hit) return hit;
    }
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    ncv?.arenaPause?.();
    let feat;
    try {
        feat = extractOnePieceFeatures(img);
    } finally {
        ncv?.arenaResume?.();
    }
    if (sig && feat) {
        if (opRefFeatCache600.size >= OP_REF_FEAT_CACHE_MAX) {
            const firstKey = opRefFeatCache600.keys().next().value;
            opRefFeatCache600.delete(firstKey);
        }
        opRefFeatCache600.set(sig, feat);
    }
    return feat;
}

/**
 * Unified `resolveOnePieceVariant` entry point for `variants/index.js`.
 */
export function resolveOnePieceVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    candidates = [],
    refImages = null,
    threshold = 0.14,
}) {
    if (!candidates.length || !scanRgba) return null;
    const top = candidates[0];
    const topBase = baseCardName(top.name);
    const topIsPromoStamp = OP_PROMO_STAMP_RE.test(`${top.name || ''} ${top.set_name || ''}`);
    const samePool = candidates.filter((c, idx) => {
        if (idx > 0 && !topIsPromoStamp && OP_PROMO_STAMP_RE.test(`${c.name || ''} ${c.set_name || ''}`)) return false;
        if (baseCardName(c.name) === topBase) return true;
        // "Sabo - OP09-027 (Pirate Foil)" does not share a base name with "Sabo (027)".
        if (!/\b(?:pirate|jolly roger|textured) foil\b/i.test(c.name || '')) return false;
        return !!(c.num && top.num && (c.num === top.num || numbersMatch(String(c.num), String(top.num))));
    });
    if (samePool.length < 2 || !refImages) return null;

    const getImg = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        if (!entry || !entry.rgba) return null;
        return { data: entry.rgba, width: entry.w || 200, height: entry.h || 280, channels: 4 };
    };

    const qFeat = extractOnePieceFeatures({ data: scanRgba, width: scanW, height: scanH, channels: 4 }, { trimBlackEdges: true });
    const featMap = new Map();
    const metaMap = new Map();
    for (const c of samePool) {
        const img = getImg(c.ref);
        if (img) featMap.set(c.ref, getCachedRefOnePieceFeatures(c.ref, img));
        metaMap.set(c.ref, { name: c.name || '', group_name: c.set_name || '', group_abbr: c.abbr || '', number: c.num || '', d: c.d });
    }
    if (featMap.size < 2 || !featMap.has(top.ref)) return null;

    const res = resolveOnePieceReprint(
        qFeat,
        top.ref,
        samePool.map((c) => c.ref),
        (r) => featMap.get(r),
        { threshold, getRefMeta: (r) => metaMap.get(r) || null },
    );
    if (!res.switched) return null;

    const target = samePool.find((c) => c.ref === res.chosen) || top;
    const targetVars = target.variants || [];
    const chosenVar = targetVars.find((v) => v.primary) || findVariant(targetVars, 'Normal') || targetVars[0] || null;
    return {
        game: GAME_KEY,
        ref: target.ref,
        variantId: chosenVar?.id ?? null,
        printing: chosenVar?.label ?? null,
        changedRef: target.ref !== top.ref,
        reason: `onepiece_reprint:${res.signals.slice(0, 2).join(',')}`,
        confidence: Math.min(0.95, 0.75 + Math.max(0, res.score)),
        metrics: { score: res.score, signals: res.signals, dedicatedSignal: res.comp?.dedicatedSignal },
    };
}
