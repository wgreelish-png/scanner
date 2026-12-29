/**
 * variants/mtg.js — Dedicated single-image variant & special-finish sibling detection for MTG (tcgp:1).
 *
 * Note: The List Reprints (Planeswalker bottom-left symbol) is already handled in the main scanner
 * pipeline and is intentionally excluded here.
 *
 * Handles when scanning on 'Any' printing preference:
 *  1. Same-card Foil vs Normal using reference-aligned flat-region chroma p90, vertical rainbow
 *     wavelength modulation (`waveAB`), and paper-grain smoothing (`texExcess`).
 *  2. Same-art Special-Finish Siblings:
 *     - Surge Foil (Fallout / Warhammer / LOTR / Final Fantasy / Doctor Who): diagonal ripple energy
 *       (`diagExcess`) and rainbow chroma excess on flat reference regions.
 *     - Rainbow Foil (Secret Lair Drop Series): foil chroma / vertical rainbow wave against the clean
 *       non-foil base reference (avoids synthetic rainbow overlay bias on Secret Lair stock refs).
 *     - Foil Etched / Galaxy Foil: frame comparison and flat-pixel chroma against base reference.
 *  3. Prerelease Cards (`['Foil']` with gold date stamp) vs Base Set (`['Normal', 'Foil']`).
 *  4. Promo Pack (`Promo Pack:` sets) sibling switching.
 */

import {
    toWorkSurface,
    alignReference,
    zoneFlatFoilMetrics,
    rainbowSweep,
    findVariant,
    baseCardName,
    dgVote,
    cornerVote,
    isPlainReprintName,
    isCrossSetReprintName,
    extractMtgReprintPools,
    extractReprintFeatures,
    stampRegionVote,
    subhashDist,
    CARD_W,
    CARD_H,
} from './common.js';
import { canonNumber, fractionsIn, numbersMatch, parseNumber } from '../../core/ocr/layouts.js';

export { extractMtgReprintPools, stampRegionVote };

export const GAME_KEY = 'tcgp:1';

const UNFINITY_ATTRACTION_RE = /^(.+?)\s*\(([1-6](?:-[1-6])+)\)$/;
const UNFINITY_BUBBLE_Y = [0.653, 0.701, 0.750, 0.799, 0.847, 0.895];

/**
 * Unfinity Attraction right-side light bubble detector on a 200x280 RGBA card warp.
 * Bubble 1 is always unlit (dark reference) and Bubble 6 is always lit (bright/colored reference).
 * Returns the matching candidate `ref` when the lit bubbles clearly match one attraction variant.
 */
export function decideUnfinityAttractionFromRgba(rgba, cands, details = {}) {
    if (!rgba || rgba.length < CARD_W * CARD_H * 4 || !Array.isArray(cands) || cands.length < 2) return null;
    const c0Name = details[cands[0]?.ref]?.name || cands[0]?.name || cands[0]?.tuple?.[1] || '';
    const m0 = c0Name.match(UNFINITY_ATTRACTION_RE);
    if (!m0) return null;
    const base0 = m0[1].trim().toLowerCase();
    const variants = [];
    for (const c of cands) {
        const nm = details[c?.ref]?.name || c?.name || c?.tuple?.[1] || '';
        const m = nm.match(UNFINITY_ATTRACTION_RE);
        if (!m || m[1].trim().toLowerCase() !== base0) continue;
        variants.push({ ref: c.ref, lights: new Set(m[2].split('-').map(Number)) });
    }
    if (variants.length < 2) return null;

    const sampleBox = (xMid, yMid) => {
        const x0 = Math.max(0, xMid - 2);
        const x1 = Math.min(CARD_W - 1, xMid + 2);
        const y0 = Math.max(0, yMid - 2);
        const y1 = Math.min(CARD_H - 1, yMid + 2);
        let sumChr = 0, sumLum = 0, sumR = 0, sumG = 0, sumB = 0, cnt = 0;
        for (let y = y0; y <= y1; y++) {
            const row = y * CARD_W;
            for (let x = x0; x <= x1; x++) {
                const i = (row + x) * 4;
                const R = rgba[i], G = rgba[i + 1], B = rgba[i + 2];
                sumChr += Math.max(R, G, B) - Math.min(R, G, B);
                sumLum += 0.299 * R + 0.587 * G + 0.114 * B;
                sumR += R; sumG += G; sumB += B;
                cnt++;
            }
        }
        const inv = cnt ? 1 / cnt : 0;
        const chr = sumChr * inv;
        const lum = sumLum * inv;
        return { chr, lum, r: sumR * inv, g: sumG * inv, b: sumB * inv, score: chr * 1.8 + lum * 0.5 };
    };

    const evalPos = (xMid, dy, yScale) => {
        const y1 = Math.round((0.774 + (UNFINITY_BUBBLE_Y[0] - 0.774) * yScale) * CARD_H + dy);
        const y6 = Math.round((0.774 + (UNFINITY_BUBBLE_Y[5] - 0.774) * yScale) * CARD_H + dy);
        if (y1 < 165 || y6 > 274) return null;
        const b1 = sampleBox(xMid, y1);
        const b6 = sampleBox(xMid, y6);
        // Bubble 6 is always warm orange (R > G > B); rejects magenta Bubble 5 (G < B) and neutral borders.
        if (!(b6.r > b6.g && b6.g > b6.b + 5 && b6.r - b6.b >= 18)) return null;
        const gap = b6.score - b1.score;
        const obj = gap - 0.35 * b1.chr - 0.8 * Math.abs(dy) - 0.5 * Math.abs(xMid - 186);
        return { xMid, dy, yScale, gap, obj };
    };

    let best = null;
    for (let xMid = 176; xMid <= 193; xMid += 2) {
        for (let dy = -4; dy <= 12; dy += 2) {
            for (const yScale of [0.97, 1.0, 1.04]) {
                const e = evalPos(xMid, dy, yScale);
                if (e && (!best || e.obj > best.obj)) best = e;
            }
        }
    }
    if (!best) return null;
    const bx = best.xMid, bdy = best.dy;
    for (let xMid = Math.max(175, bx - 2); xMid <= Math.min(194, bx + 2); xMid++) {
        for (let dy = Math.max(-5, bdy - 2); dy <= Math.min(13, bdy + 2); dy++) {
            for (const yScale of [0.96, 0.99, 1.02, 1.05]) {
                const e = evalPos(xMid, dy, yScale);
                if (e && e.obj > best.obj) best = e;
            }
        }
    }

    const scores = UNFINITY_BUBBLE_Y.map((yc) => {
        const yMid = Math.round((0.774 + (yc - 0.774) * best.yScale) * CARD_H + best.dy);
        return sampleBox(best.xMid, yMid).score;
    });

    const dark = scores[0];
    const lit6 = scores[5];
    const gap = lit6 - dark;
    // Absolute gap >= 25, or a dim scan whose gap is still large relative to the dark bubble.
    // The winner/runner-up margin scales with that gap (12 at a gap of 25).
    const bright = gap >= 25;
    const dim = gap >= 12 && gap / Math.max(15, dark) >= 0.35;
    if (!bright && !dim) return null;
    const thr = dark + 0.35 * gap;
    const sep = Math.max(6, 12 * (gap / 25));

    let bestRef = null;
    let bestScore = -Infinity;
    let secondScore = -Infinity;
    for (const v of variants) {
        let s = 0;
        for (let b = 2; b <= 5; b++) {
            const diff = scores[b - 1] - thr;
            s += v.lights.has(b) ? diff : -diff;
        }
        if (s > bestScore) {
            secondScore = bestScore;
            bestScore = s;
            bestRef = v.ref;
        } else if (s > secondScore) {
            secondScore = s;
        }
    }
    if (!bestRef || bestScore <= 0 || bestScore - secondScore < sep) return null;
    return bestRef;
}

export const MTG_CARD_ZONE = [0.08, 0.08, 0.92, 0.88];
export const MTG_BODY_ZONE = [0.10, 0.56, 0.90, 0.86];
export const MTG_ART_ZONE = [0.10, 0.12, 0.90, 0.54];
export const MTG_STAMP_RIGHT_ZONE = [0.70, 0.48, 0.92, 0.58];
export const MTG_STAMP_LEFT_ZONE = [0.08, 0.48, 0.30, 0.58];
export const REG_MTG_SYM = [0.82, 0.54, 0.95, 0.61, 16, 8, 2, 2];
export const REG_LIST = [0.03, 0.92, 0.10, 0.98, 10, 10, 2, 2];
export const STAMP_MTG_ART = [[0.40, 0.54]];
const STAMP_MTG_LEFT_X = [0.06, 0.34];
const STAMP_MTG_RIGHT_X = [0.72, 0.94];

const SPECIAL_FINISH_SIBLING_LABELS = [
    'Surge Foil',
    'Rainbow Foil',
    'Foil Etched',
    'Galaxy Foil',
    'Textured Foil',
    'Gilded Foil',
    'Halo Foil',
    'Confetti Foil',
    'Step-and-Compleat Foil',
    'Mana Foil',
];

/**
 * Detect the printed M15+ bottom-left collector-line foil star (`★`) vs non-foil dot (`•`)
 * between the 3-letter set code and 2-letter language code (`SET ★ EN` vs `SET • EN`),
 * anchored by the artist paintbrush icon (`brushIdx === 6`).
 * Requires native/hi-res scan (`w >= 320 && h >= 440`); returns `null` when unreadable/pre-M15.
 */
export function detectMtgCollectorStar(rgba, w, h) {
    if (!rgba || w < 320 || h < 440) return null;
    const ncvStar = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncvStar?.detectMtgCollectorStar) {
        return ncvStar.detectMtgCollectorStar(rgba, w, h);
    }
    const rx0 = Math.round(w * 0.035);
    const rx1 = Math.round(w * 0.34);
    const ry0 = Math.round(h * 0.915);
    const ry1 = Math.round(h * 0.988);
    const rw = rx1 - rx0;
    const rh = ry1 - ry0;
    if (rw < 60 || rh < 18) return null;

    const L = new Float32Array(rw * rh);
    const sorted = new Float32Array(rw * rh);
    for (let y = 0; y < rh; y++) {
        const srcRow = (ry0 + y) * w + rx0;
        const dstRow = y * rw;
        for (let x = 0; x < rw; x++) {
            const p = (srcRow + x) * 4;
            const l = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
            L[dstRow + x] = l;
            sorted[dstRow + x] = l;
        }
    }
    sorted.sort();
    const bg = sorted[Math.floor(sorted.length * 0.25)];
    const hi = sorted[Math.floor(sorted.length * 0.985)];
    const isDarkDim = bg <= 38 && hi - bg >= 42;
    if (hi - bg < 58 && !isDarkDim) return null;
    if (bg > 78 && (bg > 165 || hi - bg < 72)) return null;

    const minLineH = Math.max(4, Math.round(h * 0.008));
    const maxLineH = Math.round(h * 0.028);

    const extractLineBlobs = (F, thrVal, allowSplit) => {
        const rowCnt = new Int32Array(rh);
        for (let y = 0; y < rh; y++) {
            let c = 0;
            const row = y * rw;
            for (let x = 0; x < rw; x++) if (F[row + x] >= thrVal) c++;
            rowCnt[y] = c;
        }
        const rowRuns = [];
        let rs = -1;
        for (let y = 0; y < rh; y++) {
            if (rowCnt[y] >= 3) {
                if (rs < 0) rs = y;
            } else if (rs >= 0) {
                if (y - rs >= 3) rowRuns.push([rs, y - 1]);
                rs = -1;
            }
        }
        if (rs >= 0 && rh - rs >= 3) rowRuns.push([rs, rh - 1]);
        if (!rowRuns.length) return null;

        let line = null;
        for (let i = rowRuns.length - 1; i >= 0; i--) {
            const [y0, y1] = rowRuns[i];
            const lh = y1 - y0 + 1;
            if (lh >= minLineH && lh <= maxLineH && y0 >= Math.floor(rh * 0.20)) {
                line = [y0, y1];
                break;
            }
            if (allowSplit && lh > maxLineH && lh <= maxLineH * 2.2) {
                let minV = 1e9;
                let minY = -1;
                for (let yy = y0 + Math.floor(lh * 0.30); yy <= y0 + Math.floor(lh * 0.70); yy++) {
                    if (rowCnt[yy] < minV) { minV = rowCnt[yy]; minY = yy; }
                }
                if (minY > y0 && minV <= Math.max(6, Math.round(rw * 0.08))) {
                    const subH = y1 - (minY + 1) + 1;
                    if (subH >= minLineH && subH <= maxLineH && (minY + 1) >= Math.floor(rh * 0.20)) {
                        line = [minY + 1, y1];
                        break;
                    }
                }
            }
        }
        if (!line) return null;
        const [ly0, ly1] = line;
        const lineH = ly1 - ly0 + 1;

        const colCnt = new Int32Array(rw);
        for (let x = 0; x < rw; x++) {
            let c = 0;
            for (let y = ly0; y <= ly1; y++) if (F[y * rw + x] >= thrVal) c++;
            colCnt[x] = c;
        }
        const blobs = [];
        let bs = -1;
        for (let x = 0; x < rw; x++) {
            if (colCnt[x] >= 1) {
                if (bs < 0) bs = x;
            } else if (bs >= 0) {
                const x0 = bs;
                const x1 = x - 1;
                let by0 = ly1;
                let by1 = ly0;
                let ink = 0;
                for (let yy = ly0; yy <= ly1; yy++) {
                    const row = yy * rw;
                    for (let xx = x0; xx <= x1; xx++) {
                        if (F[row + xx] >= thrVal) {
                            if (yy < by0) by0 = yy;
                            if (yy > by1) by1 = yy;
                            ink++;
                        }
                    }
                }
                if (ink >= 2) blobs.push({ x0, x1, bw: x1 - x0 + 1, by0, by1, bh: by1 - by0 + 1, ink });
                bs = -1;
            }
        }
        return blobs.length >= 7 ? { blobs, lineH } : null;
    };

    const thr = bg + Math.max(28, (hi - bg) * 0.36);

    // 1. Preserve strict baseline pass first so previously-correct calls are never lost.
    if (hi - bg >= 58 && bg <= 78) {
        const base = extractLineBlobs(L, thr, false);
        if (base) {
            const { blobs, lineH } = base;
            const widths = blobs.slice(0, Math.min(10, blobs.length)).map((b) => b.bw).sort((a, b) => a - b);
            const medW = widths[Math.floor(widths.length / 2)] || 4;
            let brushIdx = -1;
            for (let i = 6; i < Math.min(blobs.length, 9); i++) {
                const b = blobs[i];
                if (b.bw >= Math.max(lineH * 1.15, medW * 1.55) && b.bw <= lineH * 4.0) {
                    brushIdx = i;
                    break;
                }
            }
            if (brushIdx === 6) {
                const sep = blobs[3];
                const letters = [blobs[0], blobs[1], blobs[2], blobs[4], blobs[5]];
                const meanH = letters.reduce((s, b) => s + b.bh, 0) / 5;
                const meanW = letters.reduce((s, b) => s + b.bw, 0) / 5;
                const meanInk = letters.reduce((s, b) => s + b.ink, 0) / 5;
                const lettersOk = meanH >= minLineH && meanW >= 2.5
                    && !letters.some((lt) => lt.bh < meanH * 0.65 || lt.bw > meanW * 1.85);
                const gapL = sep.x0 - blobs[2].x1;
                const gapR = blobs[4].x0 - sep.x1;
                const gapB = blobs[6].x0 - blobs[5].x1;
                const gapsOk = gapL >= 1 && gapR >= 1 && gapB >= 1 && Math.max(gapL, gapR) <= lineH * 1.8;
                const letterMidY = letters.reduce((s, b) => s + (b.by0 + b.by1) * 0.5, 0) / 5;
                const sepMidY = (sep.by0 + sep.by1) * 0.5;
                if (lettersOk && gapsOk && Math.abs(sepMidY - letterMidY) <= meanH * 0.40) {
                    const hRatio = sep.bh / meanH;
                    const wRatio = sep.bw / meanW;
                    const inkRatio = sep.ink / Math.max(1, meanInk);
                    if (inkRatio >= 0.68 && hRatio >= 0.66 && wRatio >= 0.76) {
                        return { isFoil: true, kind: 'star', inkRatio: +inkRatio.toFixed(2), hRatio: +hRatio.toFixed(2), wRatio: +wRatio.toFixed(2) };
                    }
                    if (inkRatio <= 0.45 && hRatio <= 0.58 && wRatio <= 0.72) {
                        return { isFoil: false, kind: 'dot', inkRatio: +inkRatio.toFixed(2), hRatio: +hRatio.toFixed(2), wRatio: +wRatio.toFixed(2) };
                    }
                }
            }
        }
    }

    // 2. Relaxed pass (handles bright/sleeved borders up to bg<=165, merged two-line blocks,
    //    single left-edge speck s0=1, and letter-anchored paintbrush sizing).
    const checkRelaxedBlobs = (blobs, isColFallback) => {
        for (const s0 of [0, 1]) {
            if (blobs.length < s0 + 7) continue;
            if (s0 === 1 && blobs[0].x0 > 6) continue;
            const sub = blobs.slice(s0);
            const letters = [sub[0], sub[1], sub[2], sub[4], sub[5]];
            const meanH = letters.reduce((s, b) => s + b.bh, 0) / 5;
            const meanW = letters.reduce((s, b) => s + b.bw, 0) / 5;
            const meanInk = letters.reduce((s, b) => s + b.ink, 0) / 5;
            if (meanH < minLineH || meanW < 2.5) continue;
            if (letters.some((lt) => lt.bh < meanH * 0.65 || lt.bw > meanW * 1.85)) continue;
            const b6 = sub[6];
            if (!(b6.bw >= Math.max(meanH * 1.25, meanW * 1.45) && b6.bw <= meanH * 4.2)) continue;
            if (sub.slice(0, 6).some((b) => b.bw >= Math.max(meanH * 1.45, meanW * 1.85))) continue;
            const sep = sub[3];
            const gapL = sep.x0 - sub[2].x1;
            const gapR = sub[4].x0 - sep.x1;
            const gapB = b6.x0 - sub[5].x1;
            if (gapL < 1 || gapR < 1 || gapB < 1 || Math.max(gapL, gapR) > meanH * 1.9) continue;
            const hRatio = sep.bh / meanH;
            const wRatio = sep.bw / meanW;
            const inkRatio = sep.ink / Math.max(1, meanInk);
            const letterMidY = letters.reduce((s, b) => s + (b.by0 + b.by1) * 0.5, 0) / 5;
            const sepMidY = (sep.by0 + sep.by1) * 0.5;
            if (Math.abs(sepMidY - letterMidY) > meanH * 0.40) continue;
            if ((inkRatio >= 0.68 && hRatio >= 0.66 && wRatio >= 0.76)
                || (inkRatio >= 0.64 && hRatio >= 0.68 && wRatio >= 0.85)) {
                if (isColFallback && gapB < 0.60 * meanH && b6.bw > 2.0 * meanH) continue;
                return { isFoil: true, kind: 'star', inkRatio: +inkRatio.toFixed(2), hRatio: +hRatio.toFixed(2), wRatio: +wRatio.toFixed(2) };
            }
            if (inkRatio <= 0.45 && hRatio <= 0.58 && wRatio <= 0.72) {
                return { isFoil: false, kind: 'dot', inkRatio: +inkRatio.toFixed(2), hRatio: +hRatio.toFixed(2), wRatio: +wRatio.toFixed(2) };
            }
        }
        return null;
    };

    const tryRelaxed = (F, thrVal, isColFallback) => {
        const extracted = extractLineBlobs(F, thrVal, true);
        if (!extracted) return null;
        return checkRelaxedBlobs(extracted.blobs, isColFallback);
    };

    if (hi - bg >= 58) {
        const relaxedRes = tryRelaxed(L, thr, false);
        if (relaxedRes) return relaxedRes;

        // 3. Per-column 25th-percentile background-subtracted fallback for foil border lighting gradients.
        const D = new Float32Array(rw * rh);
        const colBuf = new Float32Array(rh);
        let maxD = 0;
        for (let x = 0; x < rw; x++) {
            for (let y = 0; y < rh; y++) colBuf[y] = L[y * rw + x];
            colBuf.sort();
            const cbg = colBuf[Math.floor(rh * 0.25)];
            for (let y = 0; y < rh; y++) {
                const d = Math.max(0, L[y * rw + x] - cbg);
                D[y * rw + x] = d;
                if (d > maxD) maxD = d;
            }
        }
        if (maxD >= 58) {
            const colRes = tryRelaxed(D, Math.max(28, maxD * 0.34), true);
            if (colRes) return colRes;
        }
    }

    // 4. Dark-border fallback for dim phone lighting (hi-bg 42..57) or bottom edge glints
    //    that created a short (<7 blob) false run below the true collector line.
    if (isDarkDim) {
        const darkThr = bg + Math.max(16, (hi - bg) * 0.36);
        const rowCnt = new Int32Array(rh);
        for (let y = 0; y < rh; y++) {
            let c = 0;
            const row = y * rw;
            for (let x = 0; x < rw; x++) if (L[row + x] >= darkThr) c++;
            rowCnt[y] = c;
        }
        const rowRuns = [];
        let rs = -1;
        for (let y = 0; y < rh; y++) {
            if (rowCnt[y] >= 3) {
                if (rs < 0) rs = y;
            } else if (rs >= 0) {
                if (y - rs >= 3) rowRuns.push([rs, y - 1]);
                rs = -1;
            }
        }
        if (rs >= 0 && rh - rs >= 3) rowRuns.push([rs, rh - 1]);

        const candLines = [];
        for (let i = rowRuns.length - 1; i >= 0; i--) {
            const [y0, y1] = rowRuns[i];
            const lh = y1 - y0 + 1;
            if (lh >= minLineH && lh <= maxLineH && y0 >= Math.floor(rh * 0.20)) {
                candLines.push([y0, y1]);
            } else if (lh > maxLineH && lh <= maxLineH * 2.2) {
                let minV = 1e9;
                let minY = -1;
                for (let yy = y0 + Math.floor(lh * 0.30); yy <= y0 + Math.floor(lh * 0.70); yy++) {
                    if (rowCnt[yy] < minV) { minV = rowCnt[yy]; minY = yy; }
                }
                if (minY > y0 && minV <= Math.max(6, Math.round(rw * 0.08))) {
                    const subH = y1 - (minY + 1) + 1;
                    if (subH >= minLineH && subH <= maxLineH && (minY + 1) >= Math.floor(rh * 0.20)) {
                        candLines.push([minY + 1, y1]);
                    }
                }
            }
        }
        const colCnt = new Int32Array(rw);
        for (const [ly0, ly1] of candLines) {
            for (let x = 0; x < rw; x++) {
                let c = 0;
                for (let y = ly0; y <= ly1; y++) if (L[y * rw + x] >= darkThr) c++;
                colCnt[x] = c;
            }
            const blobs = [];
            let bs = -1;
            for (let x = 0; x < rw; x++) {
                if (colCnt[x] >= 1) {
                    if (bs < 0) bs = x;
                } else if (bs >= 0) {
                    const x0 = bs;
                    const x1 = x - 1;
                    let by0 = ly1;
                    let by1 = ly0;
                    let ink = 0;
                    for (let yy = ly0; yy <= ly1; yy++) {
                        const row = yy * rw;
                        for (let xx = x0; xx <= x1; xx++) {
                            if (L[row + xx] >= darkThr) {
                                if (yy < by0) by0 = yy;
                                if (yy > by1) by1 = yy;
                                ink++;
                            }
                        }
                    }
                    if (ink >= 2) blobs.push({ x0, x1, bw: x1 - x0 + 1, by0, by1, bh: by1 - by0 + 1, ink });
                    bs = -1;
                }
            }
            if (blobs.length < 7) continue;
            const res = checkRelaxedBlobs(blobs, false);
            if (res) return res;
        }
    }

    // 5. Star-only word-grouped fallback for soft live/webcam M15+ scans where intra-word letters merge
    //    (SET -> 1 word, LANG -> 1 word, so blobs.length < 7). Emits 'star' only, never 'dot'.
    if (bg <= 95 && hi - bg >= 45) {
        const wMinH = Math.max(4, Math.round(h * 0.0085));
        const wMaxH = Math.max(12, Math.round(h * 0.032));
        const rowCnt = new Int32Array(rh);
        for (const frac of [0.54, 0.48, 0.42]) {
            const wThr = bg + Math.max(20, (hi - bg) * frac);
            for (let y = 0; y < rh; y++) {
                let c = 0;
                const row = y * rw;
                for (let x = 0; x < rw; x++) if (L[row + x] >= wThr) c++;
                rowCnt[y] = c;
            }
            const runs = [];
            let rs = -1;
            for (let y = 0; y < rh; y++) {
                if (rowCnt[y] >= 3) {
                    if (rs < 0) rs = y;
                } else if (rs >= 0) {
                    if (y - rs >= wMinH && y - rs <= wMaxH) runs.push([rs, y - 1]);
                    rs = -1;
                }
            }
            if (rs >= 0 && rh - rs >= wMinH && rh - rs <= wMaxH) runs.push([rs, rh - 1]);
            for (let ri = runs.length - 1; ri >= Math.max(0, runs.length - 2); ri--) {
                const [ly0, ly1] = runs[ri];
                if (ly0 < Math.floor(rh * 0.20)) continue;
                const lineH = ly1 - ly0 + 1;
                const blobs = [];
                let bs = -1;
                for (let x = 0; x < rw; x++) {
                    let c = 0;
                    for (let y = ly0; y <= ly1; y++) if (L[y * rw + x] >= wThr) c++;
                    if (c >= 1) {
                        if (bs < 0) bs = x;
                    } else if (bs >= 0) {
                        const x0 = bs;
                        const x1 = x - 1;
                        let by0 = ly1, by1 = ly0, ink = 0, pk = 0;
                        for (let yy = ly0; yy <= ly1; yy++) {
                            const row = yy * rw;
                            for (let xx = x0; xx <= x1; xx++) {
                                const v = L[row + xx];
                                if (v >= wThr) {
                                    if (yy < by0) by0 = yy;
                                    if (yy > by1) by1 = yy;
                                    ink++;
                                    if (v > pk) pk = v;
                                }
                            }
                        }
                        if (ink >= 2) blobs.push({ x0, x1, bw: x1 - x0 + 1, by0, by1, bh: by1 - by0 + 1, ink, pk });
                        bs = -1;
                    }
                }
                if (blobs.length < 3 || blobs.length >= 16) continue;
                const words = [];
                const mergeGap = Math.max(2, Math.round(lineH * 0.35));
                for (const b of blobs) {
                    const prev = words[words.length - 1];
                    if (prev && (b.x0 - prev.x1 - 1) <= mergeGap) {
                        prev.x1 = b.x1;
                        prev.bw = prev.x1 - prev.x0 + 1;
                        if (b.by0 < prev.by0) prev.by0 = b.by0;
                        if (b.by1 > prev.by1) prev.by1 = b.by1;
                        prev.bh = prev.by1 - prev.by0 + 1;
                        prev.ink += b.ink;
                        if (b.pk > prev.pk) prev.pk = b.pk;
                    } else {
                        words.push({ ...b });
                    }
                }
                const k0 = (words.length >= 4 && words[0].bw < lineH * 0.55 && words[0].x0 < rw * 0.08) ? 1 : 0;
                if (k0 + 2 >= words.length) continue;
                const wSet = words[k0];
                const wSep = words[k0 + 1];
                const wLang = words[k0 + 2];
                if (wSet.bw < lineH * 1.2 || wSet.bw > lineH * 4.0) continue;
                if (wLang.bw < lineH * 0.8 || wLang.bw > lineH * 4.5) continue;
                const gL = wSep.x0 - wSet.x1 - 1;
                const gR = wLang.x0 - wSep.x1 - 1;
                if (gL < 1 || gR < 1 || gL > lineH * 2.0 || gR > lineH * 2.0) continue;
                const refH = (wSet.bh + wLang.bh) * 0.5;
                const refPk = Math.max(wSet.pk, wLang.pk);
                const hRatio = wSep.bh / Math.max(1, refH);
                const wRatio = wSep.bw / Math.max(1, refH);
                const pkRatio = (wSep.pk - bg) / Math.max(1, refPk - bg);
                const fillRatio = wSep.ink / Math.max(1, wSep.bw * wSep.bh);
                const charInk = (wSet.ink + wLang.ink) / 5;
                const inkRatio = wSep.ink / Math.max(1, charInk);
                if (hRatio >= 0.60 && hRatio <= 1.25 && wRatio >= 0.48 && wRatio <= 1.10
                    && pkRatio >= 0.90 && fillRatio >= 0.58 && inkRatio >= 0.50 && inkRatio <= 1.30) {
                    return { isFoil: true, kind: 'star', inkRatio, hRatio, wRatio };
                }
            }
        }
    }
    return null;
}

function meanLumaRectSurf(surf, x0, y0, x1, y1) {
    const { W, H } = surf;
    const xa = Math.max(0, x0);
    const ya = Math.max(0, y0);
    const xb = Math.min(W, x1);
    const yb = Math.min(H, y1);
    let s = 0;
    let n = 0;
    for (let y = ya; y < yb; y++) {
        const row = y * W;
        for (let x = xa; x < xb; x++) {
            s += surf.L[row + x];
            n++;
        }
    }
    return n ? s / n : 0;
}

function mtgOuterFrameMeanLuma(surf) {
    const top = meanLumaRectSurf(surf, 20, 14, 180, 30);
    const side = 0.5 * (meanLumaRectSurf(surf, 10, 40, 22, 240) + meanLumaRectSurf(surf, 178, 40, 190, 240));
    const bot = meanLumaRectSurf(surf, 20, 250, 180, 268);
    return (top + side + bot) / 3;
}

function meanAbsLumaDiff(scanSurf, refSurf, rect = MTG_CARD_ZONE) {
    const { W, H } = scanSurf;
    const x0 = Math.max(0, Math.round(rect[0] * W));
    const y0 = Math.max(0, Math.round(rect[1] * H));
    const x1 = Math.min(W, Math.round(rect[2] * W));
    const y1 = Math.min(H, Math.round(rect[3] * H));
    let sum = 0;
    let cnt = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            const i = row + x;
            sum += Math.abs(scanSurf.L[i] - refSurf.L[i]);
            cnt++;
        }
    }
    return cnt ? sum / cnt : 999;
}

// Old foils often leave the art AND text box matte. Look specifically at the
// side rails, title and type line, not the much larger printed illustration.
const FRAME_RAILS = [[15, 30, 25, 240], [175, 30, 185, 240], [30, 16, 170, 26], [30, 146, 170, 156]];
const STAR_SETS = /^(?:ULG|UDS|MMQ|NMS|PCY|INV|PLS|APC|7ED|ODY|TOR|JUD|ONS|LGN|SCG|TSB)$/i;

// The retro shooting star has a long curved trail rising out of the left
// footer and flattening near the middle of the rules box. Require a thin
// continuous stroke (dark shadow or bright metallic glint) with contrasting
// paper on BOTH sides, including the bend. Check 3–4px flanking so dark
// colored frames below the text box (y≈250) do not clip the left span, and
// search a wider offset for crop variation. A straight line of text, the edge
// of the box or a security oval alone cannot fill all three spans.
function shootingStarTrail({ L, W, H }) {
    const maxY = (H || 280) - 5;
    for (let dx = -10; dx <= 8; dx += 2) {
        for (let dy = -6; dy <= 10; dy++) {
            const dark = [0, 0, 0];
            const bright = [0, 0, 0];
            for (let x = 45; x < 99; x += 2) {
                const y = Math.round(235 + 0.005 * (x - 83) ** 2) + dy;
                const cx = x + dx;
                if (y < 4 || y > maxY || cx < 0 || cx >= W) continue;
                const i = y * W + cx;
                const sp = Math.floor((x - 45) / 18);
                const ink = Math.min(L[i - W], L[i], L[i + W]);
                const upHi = Math.max(L[i - 3 * W], L[i - 4 * W]);
                const dnHi = Math.max(L[i + 3 * W], L[i + 4 * W]);
                if (Math.min(upHi, dnHi) - ink >= 26) dark[sp]++;
                const hi = Math.max(L[i - W], L[i], L[i + W]);
                const upLo = Math.min(L[i - 3 * W], L[i - 4 * W]);
                const dnLo = Math.min(L[i + 3 * W], L[i + 4 * W]);
                if (hi - Math.max(upLo, dnLo) >= 34) bright[sp]++;
            }
            // The footer obscures part of the first span; require near-complete
            // support over the remaining 36 pixels inside the text box.
            if (dark[0] >= 5 && dark[1] >= 8 && dark[2] >= 8) return true;
            if (bright[0] >= 5 && bright[1] >= 8 && bright[2] >= 8) return true;
        }
    }
    return false;
}

function strongMtgFoil(scan, ref, product) {
    const retro = STAR_SETS.test(product.abbr) || /\b(?:retro frame|old border)\b/i.test(product.name);
    const trail = retro && shootingStarTrail(scan);
    // Without stock, require BOTH signals, only on known retro printings.
    if (!ref && !trail) return null;
    if (rainbowSweep(scan, ref, FRAME_RAILS)) return 'mtg_frame_rainbow';
    if (trail && ref && !shootingStarTrail(ref)) return 'mtg_retro_shooting_star';
    return null;
}

/** Evaluate the broader, opt-in flat-region heuristic. */
export function detectMtgFoil(scanSurf, refSurf) {
    if (!scanSurf || !refSurf) return { isFoil: false, confidence: 0, metrics: null };
    const aligned = alignReference(scanSurf, refSurf);
    const card = zoneFlatFoilMetrics(scanSurf, aligned, MTG_CARD_ZONE);
    const body = zoneFlatFoilMetrics(scanSurf, aligned, MTG_BODY_ZONE);

    // Three complementary physical signatures of MTG traditional / rainbow foil,
    // guarded by text-box chroma (`body.chromaP90`) and texture-noise cap (`card.texExcess <= 19`)
    // so matte Normal cards and noisy low-res watch scans do not false-fire:
    //  1. Smooth metallic specular sheen (`texExcess <= 3.6` with real body chroma)
    //  2. Broad rainbow color-band shift across flat card areas (`card.chromaP90 >= 30 && body.chromaP90 >= 22`)
    //  3. Strong vertical rainbow gradient across both card and text box
    const isFoil =
        (card.texExcess <= 3.6 && body.chromaP90 >= 14.0 && (card.chromaP90 >= 22.0 || card.waveAB >= 10.5)) ||
        (card.chromaP90 >= 30.0 && body.chromaP90 >= 22.0 && card.texExcess <= 19.0) ||
        (card.waveAB >= 12.5 && card.chromaP90 >= 24.0 && body.chromaP90 >= 16.0 && body.waveAB >= 5.0 && card.texExcess <= 19.0);

    return {
        isFoil,
        confidence: isFoil ? Math.min(0.92, Math.max(card.chromaP90 / 35, card.waveAB / 16)) : 0.78,
        metrics: { card, body },
    };
}

function getSpecialSiblingFinish(cand) {
    const name = String(cand?.name || '');
    for (const label of SPECIAL_FINISH_SIBLING_LABELS) {
        if (name.includes(label)) return label;
    }
    const vars = Array.isArray(cand?.variants) ? cand.variants : [];
    for (const v of vars) {
        if (SPECIAL_FINISH_SIBLING_LABELS.includes(v.label)) return v.label;
    }
    return null;
}

export function lumaNccSurfaces(scanSurf, refSurf, x0, y0, x1, y1) {
    const { W, H } = scanSurf;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.lumaNccF32) {
        return ncv.lumaNccF32(scanSurf.L, refSurf.L, W, H, x0 | 0, y0 | 0, x1 | 0, y1 | 0);
    }
    x0 = Math.max(0, x0);
    y0 = Math.max(0, y0);
    x1 = Math.min(W, x1);
    y1 = Math.min(H, y1);
    const n = (x1 - x0) * (y1 - y0);
    if (n < 8) return 0;
    let sA = 0;
    let sB = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            sA += scanSurf.L[row + x];
            sB += refSurf.L[row + x];
        }
    }
    const mA = sA / n;
    const mB = sB / n;
    let dot = 0;
    let nA = 0;
    let nB = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            const da = scanSurf.L[row + x] - mA;
            const db = refSurf.L[row + x] - mB;
            dot += da * db;
            nA += da * da;
            nB += db * db;
        }
    }
    return dot / (Math.sqrt(nA * nB) + 1e-6);
}

function meanAbsLumaRect(scanSurf, refSurf, x0, y0, x1, y1) {
    const { W, H } = scanSurf;
    x0 = Math.max(0, x0);
    y0 = Math.max(0, y0);
    x1 = Math.min(W, x1);
    y1 = Math.min(H, y1);
    let sum = 0;
    let cnt = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            sum += Math.abs(scanSurf.L[row + x] - refSurf.L[row + x]);
            cnt++;
        }
    }
    return cnt ? sum / cnt : 999;
}

function mtgArtFrameScore(scanSurf, refSurf) {
    const aligned = alignReference(scanSurf, refSurf);
    if (!aligned) return -2;
    const title = lumaNccSurfaces(scanSurf, aligned, 16, 10, 184, 28);
    const bottom = lumaNccSurfaces(scanSurf, aligned, 8, 256, 192, 276);
    const botDiff = meanAbsLumaRect(scanSurf, aligned, 8, 256, 192, 276);
    return title * 0.62 + bottom * 0.28 - Math.min(botDiff, 80) / 200;
}

function isArtCardName(name) {
    return /\bart\s+card\b/i.test(String(name || ''));
}

/**
 * Art Series cards are full-bleed: no title/mana bar and no rules-text black footer.
 * When the candidate list contains both, pick the reference whose title bar
 * (x 16..184, y 10..28) and bottom border (y 256..276) match the scan.
 */
function decideMtgArtCardFrame(scanSurf, candidates, getRefSurf) {
    const artCand = candidates.find((c) => isArtCardName(c?.name));
    if (!artCand) return null;
    const others = candidates.filter((c) => c !== artCand && !isArtCardName(c?.name));
    if (!others.length) return null;
    const artSurf = getRefSurf(artCand.ref);
    if (!artSurf) return null;
    const artScore = mtgArtFrameScore(scanSurf, artSurf);
    let best = null;
    let bestScore = -Infinity;
    for (const o of others) {
        const surf = getRefSurf(o.ref);
        if (!surf) continue;
        const sc = mtgArtFrameScore(scanSurf, surf);
        if (sc > bestScore) {
            bestScore = sc;
            best = o;
        }
    }
    if (!best) return null;
    const lead = candidates[0];
    let leadScore = artCand.ref === lead?.ref ? artScore : -Infinity;
    if (lead && artCand.ref !== lead.ref) {
        const leadSurf = getRefSurf(lead.ref);
        if (leadSurf) leadScore = mtgArtFrameScore(scanSurf, leadSurf);
    }
    const MARGIN = 0.16;
    // A non-lead framed card has to beat the hash lead, not only the art card.
    if (artCand.ref !== lead?.ref && artScore >= leadScore + MARGIN && artScore >= bestScore + MARGIN) return artCand;
    if (best.ref !== lead?.ref && bestScore >= artScore + MARGIN && bestScore >= leadScore + MARGIN) return best;
    return null;
}

/**
 * Full-bleed Art Series and a Punch Card / ordinary card share almost no pixels.
 * Switch only when the scan matches one catalog image and misses the hash lead.
 */
function decideMtgWholeCard(scanSurf, candidates, getRefSurf) {
    const top = candidates[0];
    const topSurf = top ? getRefSurf(top.ref) : null;
    if (!top || !topSurf) return null;
    const { W, H } = scanSurf;
    const topN = lumaNccSurfaces(scanSurf, topSurf, 0, 0, W, H);
    if (topN > 0.20) return null;
    const topBase = baseCardName(top.name);
    let best = null;
    let bestN = -2;
    for (const c of candidates.slice(1, 5)) {
        const same = baseCardName(c.name) === topBase;
        if (same && !isArtCardName(c.name) && !isArtCardName(top.name)) continue;
        const surf = getRefSurf(c.ref);
        if (!surf) continue;
        const n = lumaNccSurfaces(scanSurf, surf, 0, 0, W, H);
        if (n > bestN) {
            bestN = n;
            best = c;
        }
    }
    if (!best) return null;
    if (bestN >= 0.70 && topN <= 0.20 && bestN - topN >= 0.45) return best;
    return null;
}

/**
 * Main entry point for MTG single-image variant & sibling resolution when on 'Any' scan.
 */
export function resolveMtgVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    scanHi = null,
    candidates = [],
    refImages = null,
    allowGenericSameRefFoil = true,
}) {
    if (!candidates.length) return null;
    const top = candidates[0];
    const scanSurf = toWorkSurface(scanRgba, scanW, scanH);
    if (!scanSurf) return null;
    const collectorStar = scanHi?.preCollectorStar !== undefined
        ? scanHi.preCollectorStar
        : (scanHi?.rgba ? detectMtgCollectorStar(scanHi.rgba, scanHi.w, scanHi.h) : null);

    const getRefEntry = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        return entry && entry.rgba ? entry : null;
    };
    const getRefSurf = (refKey) => {
        const entry = getRefEntry(refKey);
        if (!entry) return null;
        return toWorkSurface(entry.rgba, entry.w || 200, entry.h || 280);
    };

    const topBase = baseCardName(top.name);

    // 1. Check Surge Foil / Rainbow Foil / Foil Etched / Galaxy Foil same-set sibling
    const topSpec = getSpecialSiblingFinish(top);
    const specSibling = candidates.slice(1).find((c) => {
        if (c.set_name !== top.set_name || baseCardName(c.name) !== topBase) return false;
        const cSpec = getSpecialSiblingFinish(c);
        return Boolean(topSpec) !== Boolean(cSpec);
    });

    if (specSibling) {
        const baseCand = topSpec ? specSibling : top;
        const specCand = topSpec ? top : specSibling;
        const specKind = getSpecialSiblingFinish(specCand);
        const baseSurf = getRefSurf(baseCand.ref);
        const specSurf = getRefSurf(specCand.ref);

        if (baseSurf) {
            const alignedBase = alignReference(scanSurf, baseSurf);
            const fc = zoneFlatFoilMetrics(scanSurf, alignedBase, MTG_CARD_ZONE);
            const fb = zoneFlatFoilMetrics(scanSurf, alignedBase, MTG_BODY_ZONE);

            let isSpecial = false;
            let retroStarOnlyOnScan = false;
            const sameCollectorNum = !top.num || !specSibling.num || listOrCollectorNumbersMatch(top.num, specSibling.num);
            const baseOffersFoil = (baseCand.variants || []).some((v) => /foil/i.test(String(v?.label || '')));
            if (specKind === 'Surge Foil') {
                // Surge Foil has diagonal ripple energy across the card AND real foil chroma in the text box.
                // When the Surge sibling has a different collector number than a Traditional-Foil-capable base
                // (e.g. LTR #717 Surge Foil vs #276 Traditional Foil), never promote from base on diagonal/chroma
                // alone (ordinary full-art/map Traditional Foils exceed diagExcess 28); collector OCR decides those.
                if (!sameCollectorNum && baseOffersFoil && !topSpec) {
                    isSpecial = false;
                } else {
                    isSpecial = (fc.diagExcess >= 28.0 && fb.chromaP90 >= 20.0) || fb.chromaP90 >= 38.0 || (fc.chromaP90 >= 45.0 && fb.chromaP90 >= 30.0);
                }
            } else if (specKind === 'Foil Etched') {
                // Foil Etched cards have a distinctly darker metallic outer frame (`qFrame` much lower than
                // aligned base `bFrame`) while the inner text box remains readable. A confirmed collector dot
                // (`•` = non-foil) immediately vetoes Foil Etched.
                if (collectorStar?.isFoil === false) {
                    isSpecial = false;
                } else {
                    const qFrame = mtgOuterFrameMeanLuma(scanSurf);
                    const bFrame = mtgOuterFrameMeanLuma(alignedBase);
                    const dFrame = qFrame - bFrame;
                    const qText = meanLumaRectSurf(scanSurf, 30, 170, 170, 235);
                    const bText = meanLumaRectSurf(alignedBase, 30, 170, 170, 235);
                    const darkMetallicFrame = dFrame <= -10.0 && qFrame <= 88.0 && (qText - qFrame) >= 85.0 && (qText - bText) >= -35.0;
                    // Retro Frame Foil Etched cards physically carry the retro shooting star even when
                    // the catalog image omits it, plus a darker metallic outer frame relative to the text box
                    // (exposure-normalized qFrame/qText separates Etched from dimmer phone photos and
                    // from brighter Traditional Retro Foils).
                    const isRetroEtched = /\b(?:retro\s+frame|old\s+border)\b/i.test(`${specCand.name || ''} ${baseCand.name || ''}`);
                    retroStarOnlyOnScan = isRetroEtched && shootingStarTrail(scanSurf) && !shootingStarTrail(alignedBase);
                    const qRatio = qFrame / Math.max(1, qText);
                    const bRatio = bFrame / Math.max(1, bText);
                    const relDarkFrame = dFrame <= -22.0 && qFrame <= 82.0 && (qText - qFrame) >= 58.0
                        && qRatio <= 0.53 && (qRatio - bRatio) <= -0.13;
                    const retroEtchedStar = retroStarOnlyOnScan && relDarkFrame;
                    const keepRetroEtchedLead = Boolean(topSpec && retroStarOnlyOnScan && dFrame <= -12.0 && qRatio <= 0.56);
                    let specCloser = false;
                    if (specSurf && dFrame <= 4.0) {
                        const alignedSpec = alignReference(scanSurf, specSurf);
                        const diffBase = meanAbsLumaDiff(scanSurf, alignedBase, MTG_BODY_ZONE);
                        const diffSpec = meanAbsLumaDiff(scanSurf, alignedSpec, MTG_BODY_ZONE);
                        specCloser = diffSpec + 4.0 < diffBase && fb.chromaP90 >= 25.0;
                    }
                    isSpecial = darkMetallicFrame || specCloser || retroEtchedStar || keepRetroEtchedLead;
                }
            } else {
                // Rainbow Foil (Secret Lair) / Galaxy Foil / Halo Foil / other special finishes.
                // When the special sibling has a different collector number than a Traditional-Foil-capable
                // base printing (e.g. MUL #138 Halo Foil vs #8, EOS #179 Galaxy Foil vs #89, LTR #451 Surge vs #1),
                // ordinary Traditional Foil phone photos routinely reach fb.chromaP90 40..168 and waveAB 26+,
                // so never promote from base to a different-collector-number special sibling on chroma alone.
                if (!sameCollectorNum && baseOffersFoil) {
                    isSpecial = topSpec ? (fb.chromaP90 >= 26.0 || (fc.chromaP90 >= 44.0 && fb.chromaP90 >= 20.0) || fb.waveAB >= 26.0) : false;
                } else {
                    isSpecial = fb.chromaP90 >= 16.0 && (fc.chromaP90 >= 25.0 || fb.chromaP90 >= 20.0 || fc.waveAB >= 11.5);
                }
            }

            // Only switch candidate ref when the scan contradicts `top`:
            // - When both siblings share the same collector number (e.g. FIC Surge Foil #95 vs Normal #95),
            //   OCR did not choose between them, so `sameCollectorNum` allows both demotion and promotion.
            // A flat non-foil scan can leave a special-finish lead even when OCR is set,
            // unless that OCR string matched the special's collector number and not the base.
            const clearlyFlat = fc.diagExcess < 18 && fb.chromaP90 < 20;
            const threeDigitCanon = (v) => {
                const m = String(v || '').trim().match(/^0*(\d{3})$/);
                return m ? m[1] : '';
            };
            const hamming3 = (a, b) => (a[0] !== b[0] ? 1 : 0) + (a[1] !== b[1] ? 1 : 0) + (a[2] !== b[2] ? 1 : 0);
            const ocrNearUnique3 = (ocrVal, targetNum, otherNum) => {
                const o = threeDigitCanon(ocrVal);
                const t = threeDigitCanon(targetNum);
                const x = threeDigitCanon(otherNum);
                if (!o || !t || !x || hamming3(o, t) !== 1 || hamming3(o, x) < 2) return false;
                // Ensure no other candidate in the pool also sits within Hamming <= 1 of the OCR read.
                for (const c of candidates) {
                    const cn = threeDigitCanon(c?.num);
                    if (!cn || cn === t) continue;
                    if (hamming3(o, cn) <= 1) return false;
                }
                return true;
            };
            const specOcrVal = specCand.ocr || specCand.rowOcr || '';
            const baseOcrVal = baseCand.ocr || baseCand.rowOcr || '';
            const ocrMatchedSpecOnly = !!(
                specOcrVal
                && (
                    (listOrCollectorNumbersMatch(specOcrVal, specCand.num) && !listOrCollectorNumbersMatch(specOcrVal, baseCand.num))
                    || ocrNearUnique3(specOcrVal, specCand.num, baseCand.num)
                )
            );
            const ocrMatchedBaseOnly = !!(
                baseOcrVal
                && (
                    (listOrCollectorNumbersMatch(baseOcrVal, baseCand.num) && !listOrCollectorNumbersMatch(baseOcrVal, specCand.num))
                    || ocrNearUnique3(baseOcrVal, baseCand.num, specCand.num)
                )
            );
            const baseStrictlyCloserHash = (
                !sameCollectorNum
                && baseOffersFoil
                && !ocrMatchedSpecOnly
                && Number.isFinite(Number(top.d))
                && Number.isFinite(Number(baseCand.d))
                && Number(baseCand.d) <= Number(top.d) - 0.35
            );
            const canDemoteTopSpec = topSpec && (
                ocrMatchedBaseOnly
                || baseStrictlyCloserHash
                || (!isSpecial && ((!top.ocr || sameCollectorNum) || (clearlyFlat && !ocrMatchedSpecOnly)))
            );
            const canPromoteToSpec = !topSpec && isSpecial && !ocrMatchedBaseOnly && (!top.ocr || sameCollectorNum);
            const shouldSwitchRef = canDemoteTopSpec || canPromoteToSpec;
            if (shouldSwitchRef || topSpec) {
                const keepSpec = topSpec ? !canDemoteTopSpec : isSpecial;
                const target = keepSpec ? specCand : baseCand;
                const targetVars = target.variants || [];
                const demoteToTraditionalFoil = !keepSpec && (
                    retroStarOnlyOnScan
                    || (baseOffersFoil && specKind !== 'Foil Etched' && (!sameCollectorNum || ocrMatchedBaseOnly)
                        && (collectorStar?.isFoil === true || (collectorStar?.isFoil !== false && fb.chromaP90 >= 16.0 && fc.chromaP90 >= 25.0)))
                );
                const chosenVar =
                    (keepSpec
                        ? findVariant(targetVars, specKind) || findVariant(targetVars, 'Foil')
                        : (demoteToTraditionalFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal'))) ||
                    targetVars.find((v) => v.primary) ||
                    targetVars[0] ||
                    null;

                return {
                    game: GAME_KEY,
                    ref: target.ref,
                    variantId: chosenVar?.id ?? null,
                    printing: chosenVar?.label ?? null,
                    changedRef: target.ref !== top.ref,
                    reason: keepSpec ? `special_sibling_${specKind}` : `base_normal_over_${specKind}`,
                    confidence: 0.88,
                    metrics: { card: fc, body: fb, specKind },
                };
            }
        }
    }

    // 2. Check Prerelease Cards (`['Foil']`) vs Base Set (`['Normal', 'Foil']`) sibling
    // Prerelease siblings are Foil-only plain-named cards with the same collector number as the base card,
    // never Extended Art / Showcase / Surge Foil, and never Promo Pack (`PP*` / `Promo Pack:`), which ship
    // in both Normal and Foil and must only promote on positive Planeswalker art-stamp evidence in Stage 3.
    const isPromoPackPrinting = (c) => /\bpromo pack\b/i.test(String(c?.set_name || ''))
        || /^PP/i.test(String(c?.abbr || ''));
    const isPrePrinting = (c) => !isPromoPackPrinting(c) && (
        String(c?.set_name || '').includes('Prerelease')
        || String(c?.name || '').includes('Prerelease')
    );
    const isTopPrerelease = isPrePrinting(top);
    const prereleaseSibling = !topSpec && !isPromoPackPrinting(top) && isPlainReprintName(top.name)
        ? candidates.slice(1).find((c) => {
            if (baseCardName(c.name) !== topBase) return false;
            if (getSpecialSiblingFinish(c) || !isPlainReprintName(c.name)) return false;
            if (top.num && c.num && !listOrCollectorNumbersMatch(top.num, c.num)) return false;
            const cPre = isPrePrinting(c);
            return isTopPrerelease !== cPre;
        })
        : null;
    if (prereleaseSibling) {
        const baseCand = isTopPrerelease ? prereleaseSibling : top;
        const preCand = isTopPrerelease ? top : prereleaseSibling;
        const baseSurf = getRefSurf(baseCand.ref) || getRefSurf(top.ref);
        if (baseSurf) {
            let noPreStamp = false;
            let preCornerOccluded = false;
            const baseEntry = getRefEntry(baseCand.ref);
            const preEntry = getRefEntry(preCand.ref);
            let dateBox = null;
            if (baseEntry && preEntry && scanRgba) {
                dateBox = mtgPrereleaseDateBoxCheck(scanRgba, preEntry.rgba, baseEntry.rgba, top.name);
                if (dateBox?.occluded) preCornerOccluded = true;
                if (dateBox?.clearBase) noPreStamp = true;
            }

            // Confirmed non-foil collector dot (`SET • EN`): Prerelease cards are Foil-only,
            // so demote immediately even if a finger occludes the date corner.
            if (collectorStar?.isFoil === false) {
                noPreStamp = true;
                preCornerOccluded = false;
            }

            const dateBoxConfirmed = !!(
                dateBox
                && !dateBox.clearBase
                && !dateBox.occluded
                && ((dateBox.cP >= 0.72 && (dateBox.cP - dateBox.cB) >= 0.08) || dateBox.resHit)
            );
            // Never promote a Prerelease over a Base lead on border/foil chroma alone (e.g. SPM starfield borders);
            // require direct date-box confirmation whenever Base is already leading.
            const promoteGuard = isTopPrerelease || dateBoxConfirmed;

            // Fast skip: when Base is leading and promotion is impossible, skip expensive reprint features,
            // alignReference, and 4-zone foil metrics completely.
            if (isTopPrerelease || (!noPreStamp && promoteGuard)) {
                if (baseEntry && preEntry && scanRgba && !noPreStamp && !dateBox?.resHit && (!isTopPrerelease || !preCornerOccluded)) {
                    const qFeat = extractReprintFeatures(scanRgba, scanW || 200, scanH || 280);
                    const bFeat = extractReprintFeatures(baseEntry.rgba, baseEntry.w || 200, baseEntry.h || 280);
                    const pFeat = extractReprintFeatures(preEntry.rgba, preEntry.w || 200, preEntry.h || 280);
                    if (qFeat && bFeat && pFeat) {
                        const vsMtgArt = dgVote(qFeat.dg, bFeat.dg, pFeat.dg, 12, STAMP_MTG_ART);
                        const svPreR = stampRegionVote(qFeat, pFeat, bFeat, STAMP_MTG_ART, STAMP_MTG_RIGHT_X[0], STAMP_MTG_RIGHT_X[1], 10);
                        const svPreL = stampRegionVote(qFeat, pFeat, bFeat, STAMP_MTG_ART, STAMP_MTG_LEFT_X[0], STAMP_MTG_LEFT_X[1], 10);
                        if (
                            (vsMtgArt.v3 <= -0.30 && vsMtgArt.d >= 0.45)
                            || (svPreR.v >= 0.30 && svPreR.d >= 4.0 && vsMtgArt.v3 <= -0.75)
                            || (svPreR.v >= 0.65 && svPreR.d >= 7.0 && vsMtgArt.v3 <= 0)
                            || (svPreL.v >= 0.45 && svPreL.d >= 7.0)
                            || (isTopPrerelease && vsMtgArt.d < 0.05 && svPreR.d < 0.5 && svPreL.d < 0.5)
                        ) {
                            noPreStamp = true;
                        }
                    }
                }

                let isPreFoil = false;
                let fc = null, fb = null, stampChroma = 0;
                if (!noPreStamp && promoteGuard) {
                    if (dateBoxConfirmed && collectorStar?.isFoil === true) {
                        isPreFoil = true;
                    } else {
                        const aligned = alignReference(scanSurf, baseSurf);
                        fc = zoneFlatFoilMetrics(scanSurf, aligned, MTG_CARD_ZONE);
                        fb = zoneFlatFoilMetrics(scanSurf, aligned, MTG_BODY_ZONE);
                        const sr = zoneFlatFoilMetrics(scanSurf, aligned, MTG_STAMP_RIGHT_ZONE);
                        const sl = zoneFlatFoilMetrics(scanSurf, aligned, MTG_STAMP_LEFT_ZONE);
                        stampChroma = Math.max(sr.chromaP90, sl.chromaP90);
                        isPreFoil = (fb.chromaP90 >= 16.0 && (fc.chromaP90 >= 25.0 || fb.chromaP90 >= 22.0))
                            || (fb.chromaP90 >= 14.0 && fb.texExcess <= 6.0 && stampChroma >= 30.0);
                    }
                }
                // If the lead is Prerelease and a finger/glare occludes the date corner, abstain instead of falsely demoting.
                if (isTopPrerelease && preCornerOccluded && !isPreFoil) {
                    return null;
                }
                if (isTopPrerelease || isPreFoil) {
                    const target = isPreFoil ? preCand : baseCand;
                    const targetVars = target.variants || [];
                    const chosenVar =
                        (isPreFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal')) ||
                        targetVars.find((v) => v.primary) ||
                        targetVars[0] ||
                        null;
                    return {
                        game: GAME_KEY,
                        ref: target.ref,
                        variantId: chosenVar?.id ?? null,
                        printing: chosenVar?.label ?? null,
                        changedRef: target.ref !== top.ref,
                        reason: isPreFoil ? 'prerelease_foil_sibling' : 'base_normal_over_prerelease',
                        confidence: 0.9,
                        metrics: { card: fc, body: fb, stampChroma },
                    };
                }
            }
        }
    }

    // 2b. Check Retro Frame / Old Border vs Modern Frame sibling with matching artwork
    const isRetroName = (name) => /\((?:retro\s+frame|old\s+border)\)/i.test(String(name || ''));
    const topIsRetro = isRetroName(top.name);
    const retroSibling = !topSpec
        ? candidates.slice(1).find((c) => baseCardName(c.name) === topBase && isRetroName(c.name) !== topIsRetro)
        : null;
    if (retroSibling) {
        const modCand = topIsRetro ? retroSibling : top;
        const retCand = topIsRetro ? top : retroSibling;
        const modSurf = getRefSurf(modCand.ref);
        const retSurf = getRefSurf(retCand.ref);
        if (modSurf && retSurf) {
            const { W, H } = scanSurf;
            const ax0 = Math.round(0.14 * W), ay0 = Math.round(0.14 * H);
            const ax1 = Math.round(0.86 * W), ay1 = Math.round(0.50 * H);
            let mA = 0, mB = 0, nArt = 0;
            for (let y = ay0; y < ay1; y++) {
                for (let x = ax0; x < ax1; x++) {
                    const i = y * W + x;
                    mA += modSurf.L[i];
                    mB += retSurf.L[i];
                    nArt++;
                }
            }
            mA /= nArt;
            mB /= nArt;
            let dot = 0, dA = 0, dB = 0;
            for (let y = ay0; y < ay1; y++) {
                for (let x = ax0; x < ax1; x++) {
                    const i = y * W + x;
                    const va = modSurf.L[i] - mA;
                    const vb = retSurf.L[i] - mB;
                    dot += va * vb;
                    dA += va * va;
                    dB += vb * vb;
                }
            }
            const artNcc = dot / (Math.sqrt(dA * dB) + 1e-6);
            if (artNcc >= 0.55) {
                const modEntry = getRefEntry(modCand.ref);
                const retEntry = getRefEntry(retCand.ref);
                let bhbMod = null;
                let bhbRet = null;
                let bhtMod = null;
                let bhtRet = null;
                let inktMod = null;
                let inktRet = null;
                let symMod = null;
                let symRet = null;
                if (scanRgba && modEntry?.rgba && retEntry?.rgba) {
                    const qf = extractReprintFeatures(scanRgba, W, H);
                    const mf = extractReprintFeatures(modEntry.rgba, modEntry.w || W, modEntry.h || H);
                    const rf = extractReprintFeatures(retEntry.rgba, retEntry.w || W, retEntry.h || H);
                    if (qf?.bhb && mf?.bhb && rf?.bhb) {
                        bhbMod = subhashDist(qf.bhb, mf.bhb);
                        bhbRet = subhashDist(qf.bhb, rf.bhb);
                    }
                    if (qf?.bht && mf?.bht && rf?.bht) {
                        bhtMod = subhashDist(qf.bht, mf.bht);
                        bhtRet = subhashDist(qf.bht, rf.bht);
                    }
                    if (qf?.inkt && mf?.inkt && rf?.inkt) {
                        inktMod = subhashDist(qf.inkt, mf.inkt);
                        inktRet = subhashDist(qf.inkt, rf.inkt);
                    }
                    if (qf && mf && rf) {
                        symMod = mtgSymCorr(qf, mf);
                        symRet = mtgSymCorr(qf, rf);
                    }
                }
                const wholeMod = lumaNccSurfaces(scanSurf, modSurf, 0, 0, W, H);
                const wholeRet = lumaNccSurfaces(scanSurf, retSurf, 0, 0, W, H);
                // The retro footer (collector line, copyright bar) is a different bottom hash.
                // When upload cropping clips the bottom bar, text-box subhashes (`bht`/`inkt`),
                // whole-card correlation, and set-symbol correlation still separate the frame.
                const BHB_GAP = 0.25;
                const retroTextWin = bhtRet != null && inktRet != null
                    && (bhtMod - bhtRet >= 0.25) && (inktMod - inktRet >= 0.20)
                    && (wholeRet - wholeMod >= 0.02);
                const modernTextWin = bhtMod != null && inktMod != null
                    && (bhtRet - bhtMod >= 0.25) && (inktRet - inktMod >= 0.20)
                    && ((symMod != null && symRet != null && symMod - symRet >= 0.20) || (wholeMod - wholeRet >= 0.05));
                if (!topIsRetro && ((bhbRet != null && bhbMod - bhbRet >= BHB_GAP) || retroTextWin)) {
                    const targetVars = retCand.variants || [];
                    const chosenVar = findVariant(targetVars, 'Normal') || targetVars.find((v) => v.primary) || targetVars[0] || null;
                    return {
                        game: GAME_KEY,
                        ref: retCand.ref,
                        variantId: chosenVar?.id ?? null,
                        printing: chosenVar?.label ?? null,
                        changedRef: true,
                        reason: 'retro_frame_bottom',
                        confidence: 0.9,
                        metrics: { bhbMod, bhbRet, bhtMod, bhtRet, wholeMod, wholeRet, artNcc },
                    };
                }
                if (topIsRetro && ((bhbMod != null && bhbRet - bhbMod >= BHB_GAP) || modernTextWin)) {
                    const targetVars = modCand.variants || [];
                    const chosenVar = findVariant(targetVars, 'Normal') || targetVars.find((v) => v.primary) || targetVars[0] || null;
                    return {
                        game: GAME_KEY,
                        ref: modCand.ref,
                        variantId: chosenVar?.id ?? null,
                        printing: chosenVar?.label ?? null,
                        changedRef: true,
                        reason: 'modern_frame_over_retro',
                        confidence: 0.9,
                        metrics: { bhbMod, bhbRet, bhtMod, bhtRet, symMod, symRet, wholeMod, wholeRet, artNcc },
                    };
                }
            }
        }
    }

    // 2c. A hash lead whose catalog image misses the scan, while another top candidate matches it.
    const wholePick = decideMtgWholeCard(scanSurf, candidates, getRefSurf);
    if (wholePick && wholePick.ref !== top.ref) {
        const targetVars = wholePick.variants || [];
        const chosenVar = findVariant(targetVars, 'Normal') || targetVars.find((v) => v.primary) || targetVars[0] || null;
        return {
            game: GAME_KEY,
            ref: wholePick.ref,
            variantId: chosenVar?.id ?? null,
            printing: chosenVar?.label ?? null,
            changedRef: true,
            reason: 'whole_card',
            confidence: 0.9,
        };
    }

    // 2d. Art Series (`Art Card`) vs a standard frame or token in the same candidate list.
    const artPick = decideMtgArtCardFrame(scanSurf, candidates, getRefSurf);
    if (artPick && artPick.ref !== top.ref) {
        const targetVars = artPick.variants || [];
        const chosenVar = findVariant(targetVars, 'Normal') || targetVars.find((v) => v.primary) || targetVars[0] || null;
        const artWin = /\bart\s+card\b/i.test(String(artPick.name || ''));
        return {
            game: GAME_KEY,
            ref: artPick.ref,
            variantId: chosenVar?.id ?? null,
            printing: chosenVar?.label ?? null,
            changedRef: true,
            reason: artWin ? 'art_card_frame' : 'standard_frame_over_art',
            confidence: 0.86,
        };
    }

    // 3. Same-ref Foil vs Normal
    const vars = Array.isArray(top.variants) ? top.variants : [];
    const varLabels = new Set(vars.map((v) => v.label));
    const topRefSurf = getRefSurf(top.ref);
    if (varLabels.has('Foil') && varLabels.has('Normal')) {
        // 3a. Printed M15+ bottom-left collector-line foil star (`★`) vs non-foil dot (`•`).
        // Deterministic printed ink symbol: runs unconditionally whenever hi-res scan pixels are available.
        // Safety guard: `★` marks any foil-family finish, so only auto-select `Foil` when `Foil` is
        // the sole foil/etched variant on this product; `•` always confirms `Normal`.
        const foilVariants = vars.filter((v) => /foil|etched/i.test(String(v.label || '')));
        if (collectorStar && (!collectorStar.isFoil || foilVariants.length === 1)) {
            const v = findVariant(vars, collectorStar.isFoil ? 'Foil' : 'Normal');
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: collectorStar.isFoil ? 'mtg_collector_star' : 'mtg_collector_dot',
                    confidence: 0.97,
                    metrics: { collectorStar },
                };
            }
        }
        // Independent of the experimental generic detector. Never infer a
        // product change (e.g. Prerelease) or choose among foil treatments.
        if (foilVariants.length === 1) {
            const reason = strongMtgFoil(scanSurf, topRefSurf, top);
            if (reason) {
                const v = foilVariants[0];
                return {
                    game: GAME_KEY, ref: top.ref, variantId: v.id, printing: v.label,
                    changedRef: false, reason, confidence: 0.94,
                };
            }
        }
        if (allowGenericSameRefFoil && topRefSurf && foilVariants.length === 1) {
            const foilRes = detectMtgFoil(scanSurf, topRefSurf);
            const v = findVariant(vars, foilRes.isFoil ? 'Foil' : 'Normal');
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: foilRes.isFoil ? 'mtg_flat_chroma_foil' : 'mtg_flat_clean_normal',
                    confidence: foilRes.confidence,
                    metrics: foilRes.metrics,
                };
            }
        }
    }

    return null;
}

/**
 * Phone photos re-hash a tight warp that often clips the retro footer, so the bottom hash
 * on that warp stays silent. A decision from the original photo is used only for the two
 * frame-footer reasons; every other variant reason stays on the warp result.
 */
export function framePhotoDecision(thumbDecision, photoDecision) {
    if (thumbDecision) return thumbDecision;
    if (photoDecision?.reason === 'retro_frame_bottom' || photoDecision?.reason === 'modern_frame_over_retro') return photoDecision;
    return null;
}

export function l2Dist(a, b) {
    if (!a || !b || a.length !== b.length) return 999;
    let s = 0;
    for (let i = 0; i < a.length; i++) { const d = a[i] - b[i]; s += d * d; }
    return Math.sqrt(s);
}

/** Match collector numbers including The List's "TMP-315" or "046/279" against "315" or "46". */
export function listOrCollectorNumbersMatch(a, b) {
    if (numbersMatch(a, b)) return true;
    const stripSetPrefix = (s) => String(s || '').replace(/^[A-Z0-9]{2,5}-/i, '').replace(/\/.*$/, '');
    const ca = canonNumber(stripSetPrefix(a));
    const cb = canonNumber(stripSetPrefix(b));
    return !!(ca && cb && ca === cb);
}

const MTG_LANG_RE = '(?:EN|DE|FR|IT|ES|SP|PT|JA|JP|KO|KR|RU|CS|CT|PH|ZHS|ZHT)';

function mtgSetTokens(text) {
    const raw = String(text || '').toUpperCase();
    const tokens = new Set(raw.split(/[^A-Z0-9]+/).filter((t) => t.length >= 2));
    for (const t of [...tokens]) {
        if (t.length >= 5 && t.endsWith('EN')) tokens.add(t.slice(0, -2));
        else if (t.length >= 4 && t.length <= 6 && t.endsWith('N')) tokens.add(t.slice(0, -1));
    }
    return tokens;
}

/** Candidate set codes that appear as their own token. "ONE" inside a sentence still counts; the set-only path requires a collector-line language mark. */
function mtgCodesIn(text, meta) {
    const tokens = mtgSetTokens(text);
    const out = new Set();
    for (const c of meta || []) {
        const abbr = String(c.set_abbr || '').toUpperCase();
        if (abbr.length >= 3 && tokens.has(abbr)) out.add(abbr);
    }
    return out;
}

function mtgCodeOnCollectorLine(text, code) {
    if (!code) return false;
    const raw = String(text || '').toUpperCase();
    const re = new RegExp(`(?:^|[^A-Z0-9])${code}\\s*[·•*.,:;\\-]?\\s*${MTG_LANG_RE}(?![A-Z0-9])`);
    if (re.test(raw)) return true;
    const compact = raw.replace(/[^A-Z0-9]/g, '');
    return compact.includes(`${code}EN`) || compact.includes(`${code}JP`) || compact.includes(`${code}ZHS`);
}

/** Exact catalog abbreviation. The List (`LIST`) and promo pack (`PPNEO`) are not the set code printed on the card. */
function mtgAbbrIs(cand, code) {
    return String(cand?.set_abbr || '').toUpperCase() === code;
}

/**
 * Pick one same-name Magic printing from a collector-corner read.
 * A confident collector number (or one printed fraction) that matches a single candidate is enough:
 * pre-M15 and core-set corners often have no 3-letter code. A collector-line set code is enough when
 * the candidates share a collector number (the code was not read together with the number).
 * The List, prerelease, and promo-pack print the original set's code, so that code selects the original printing.
 * Returns { ref, sure }. ref is a non-lead printing to promote; sure means another crop will not change it.
 */
export function judgeMtgCollectorOcr(meta, ocr = {}) {
    if (!Array.isArray(meta) || meta.length < 2) return { ref: null, sure: false };
    const lead = (ocr.leadRef && meta.find((c) => c.ref === ocr.leadRef)) || meta[0];
    if (!lead?.ref) return { ref: null, sure: false };
    const leadName = baseCardName(lead.name || '');
    const pool = meta.filter((c) => baseCardName(c.name || '') === leadName);
    if (pool.length < 2 || !pool.some((c) => c.ref === lead.ref)) return { ref: null, sure: true };

    const text = String(ocr.text || '');
    const conf = Number(ocr.conf) || 0;
    let parsed = String(ocr.number || parseNumber(text, 'tcgp:1') || '');
    if (parsed === '0') parsed = '';
    const rarityZeroPad = /\b[MRULC]\s*[0O]{2,3}([1-9][0-9]{0,2})\b/i.exec(text);
    if (!parsed && rarityZeroPad) parsed = rarityZeroPad[1];
    const fracs = fractionsIn(text);
    // One "150/280" is the collector number. A higher-conf bare "280" or "201" is the set size or a year shard.
    const fracNum = fracs.length === 1 ? fracs[0] : '';
    // engine.js zeroes conf when parseNumber misses O-for-0 zero-padded codes (e.g. "MOO05");
    // still require collector-line set code on same-set switches below.
    const numOk = !!(parsed && (conf >= 0.75 || (rarityZeroPad && (conf >= 0.65 || (!ocr.number && mtgCodesIn(text, pool).size >= 1)))));
    const useNum = fracNum || (numOk ? parsed : '');
    const codes = mtgCodesIn(text, pool);

    if (useNum) {
        const leadIsWcd = /world championship/i.test(String(lead.set_name || '')) || /\bWCD\b/i.test(String(lead.set_abbr || ''));
        if (leadIsWcd) {
            const wm = /^[a-z]{2,4}0*([1-9][0-9]{0,2})(?:sb|[a-z])?$/i.exec(String(lead.number || '').trim());
            const uCore = canonNumber(String(useNum).split('/')[0]);
            if (wm && uCore && wm[1] === uCore) {
                return { ref: null, sure: true };
            }
        }
        let hits = pool.filter((c) => listOrCollectorNumbersMatch(c.number, useNum));
        const lineCodes = new Set([...codes].filter((code) => mtgCodeOnCollectorLine(text, code)));
        if (lineCodes.size) {
            const marked = hits.filter((c) => [...lineCodes].some((code) => mtgAbbrIs(c, code)));
            // A collector-line code that fits none of the number hits contradicts the number.
            hits = marked;
        }
        if (hits.length === 1) {
            const hit = hits[0];
            if (hit.ref !== lead.ref) {
                const sameSet = String(lead.set_abbr || '').toUpperCase() === String(hit.set_abbr || '').toUpperCase();
                const isRetro = (name) => /\((?:retro\s+frame|old\s+border)\)/i.test(String(name || ''));
                const retroDiff = isRetro(lead.name) !== isRetro(hit.name);
                // Same-set foil siblings often print the other treatment's number. Require the set code
                // on the collector line so a glare read cannot leave a Surge Foil basic for the plain one.
                // Retro Frame vs Modern Frame in the same set (e.g. MH3 #350 vs #95) may always switch.
                if (sameSet && !retroDiff && !mtgCodeOnCollectorLine(text, String(hit.set_abbr || '').toUpperCase())) {
                    return { ref: null, sure: false };
                }
            }
            return { ref: hit.ref === lead.ref ? null : hit.ref, sure: true };
        }
    }

    if (codes.size === 1) {
        const code = [...codes][0];
        if (mtgCodeOnCollectorLine(text, code)) {
            const setHits = pool.filter((c) => mtgAbbrIs(c, code));
            if (setHits.length === 1 && listOrCollectorNumbersMatch(lead.number, setHits[0].number)) {
                if (numOk && parsed && !fracNum && !listOrCollectorNumbersMatch(setHits[0].number, parsed)) {
                    return { ref: null, sure: false };
                }
                if (setHits[0].ref !== lead.ref) return { ref: setHits[0].ref, sure: true };
            }
        }
    }
    return { ref: null, sure: false };
}

/** Drop the pre-M15 copyright strip once the bottom-left already produced a collector number. */
export function selectMtgCollectorParts(parts) {
    const body = (parts || []).filter((p) => p.tag !== 'legacy2x');
    const bodyText = body.map((p) => p.text).filter(Boolean).join('\n');
    const useful = fractionsIn(bodyText).length > 0
        || body.some((p) => p.number && p.number !== '0' && (p.conf || 0) >= 0.75);
    return useful ? body : (parts || []);
}

export function judgeMtgCollectorReads(meta, parts, leadRef) {
    const selected = selectMtgCollectorParts(parts);
    const text = selected.map((p) => p.text).filter(Boolean).join('\n');
    let number = '';
    let conf = -1;
    for (const p of selected) {
        if (!p.number || p.number === '0') continue;
        if ((p.conf || 0) >= conf) {
            number = p.number;
            conf = p.conf || 0;
        }
    }
    return judgeMtgCollectorOcr(meta, { text, number, conf: conf < 0 ? 0 : conf, leadRef });
}

function rgbaLumaNcc(a, b, x0, y0, x1, y1) {
    if (!a || !b) return 0;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.rgbaLumaNcc200) return ncv.rgbaLumaNcc200(a, b, x0, y0, x1, y1);
    let sA = 0;
    let sB = 0;
    let n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const p = (y * CARD_W + x) * 4;
            sA += 0.299 * a[p] + 0.587 * a[p + 1] + 0.114 * a[p + 2];
            sB += 0.299 * b[p] + 0.587 * b[p + 1] + 0.114 * b[p + 2];
            n++;
        }
    }
    if (n < 8) return 0;
    const mA = sA / n;
    const mB = sB / n;
    let dot = 0;
    let nA = 0;
    let nB = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const p = (y * CARD_W + x) * 4;
            const da = (0.299 * a[p] + 0.587 * a[p + 1] + 0.114 * a[p + 2]) - mA;
            const db = (0.299 * b[p] + 0.587 * b[p + 1] + 0.114 * b[p + 2]) - mB;
            dot += da * db;
            nA += da * da;
            nB += db * db;
        }
    }
    return dot / (Math.sqrt(nA * nB) + 1e-6);
}

function rgbaLumaRange(rgba, x0, y0, x1, y1) {
    let mn = 999, mx = -999;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const p = (y * CARD_W + x) * 4;
            const l = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
            if (l < mn) mn = l;
            if (l > mx) mx = l;
        }
    }
    return mx - mn;
}

function pxLuma(rgba, x, y) {
    const p = (y * CARD_W + x) * 4;
    return 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
}

/**
 * Footer-anchored Planeswalker icon check.
 * `MTG_LIST_PROTO` is the zero-mean unit-norm 8×9 template taken from the list
 * reference at the patch where it is brighter than the base printing.
 * Query patches are accepted on relative contrast (`rng / max(18, mean) >= 0.60`)
 * so a dim webcam icon (rng ~ 75, mean ~ 35) still correlates.
 */
function mtgListIconCheckPortrait(qRgba, rListRgba, rBaseRgba) {
    if (!qRgba || !rListRgba || !rBaseRgba) return null;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.mtgListIconPortrait200) {
        return ncv.mtgListIconPortrait200(qRgba, rListRgba, rBaseRgba);
    }
    const bw = 8, bh = 9, n = bw * bh;
    const patchFits = (x, y) => x >= 0 && y >= 0 && x + bw <= CARD_W && y + bh <= CARD_H;
    let bestDiff = 0, bx = 6, by = 262;
    let oldDiff = 0, obx = 6, oby = 262;
    for (let y = 256; y + bh - 1 <= 273; y++) {
        for (let x = 2; x + bw - 1 <= 16; x++) {
            let d = 0;
            for (let yy = y; yy < y + bh; yy++) {
                for (let xx = x; xx < x + bw; xx++) {
                    d += Math.max(0, pxLuma(rListRgba, xx, yy) - pxLuma(rBaseRgba, xx, yy));
                }
            }
            if (d > bestDiff) { bestDiff = d; bx = x; by = y; }
            const inOld = x >= 4 && x <= 15 - bw && y >= 259 && y <= 272 - bh;
            if (inOld && d > oldDiff) { oldDiff = d; obx = x; oby = y; }
        }
    }
    const lumaQ = lumaPlane200(qRgba);
    const lumaL = lumaPlane200(rListRgba);
    const lumaB = lumaPlane200(rBaseRgba);
    const psCacheQ = new Map();
    const psCacheB = new Map();
    const psCacheL = new Map();
    const top8Buf = new Float32Array(8);
    const patchStats = (rgba, x0, y0) => {
        const isQ = rgba === qRgba;
        const isB = rgba === rBaseRgba;
        const cache = isQ ? psCacheQ : (isB ? psCacheB : psCacheL);
        const key = y0 * CARD_W + x0;
        const hit = cache.get(key);
        if (hit) return hit;
        const lp = isQ ? lumaQ : (isB ? lumaB : lumaL);
        let s = 0, mn = 999, mx = -999;
        const vec = new Float32Array(n);
        for (let i = 0; i < 8; i++) top8Buf[i] = -1e9;
        let k = 0;
        for (let y = y0; y < y0 + bh; y++) {
            const row = y * CARD_W;
            for (let x = x0; x < x0 + bw; x++) {
                const l = lp[row + x];
                vec[k++] = l;
                s += l;
                if (l < mn) mn = l;
                if (l > mx) mx = l;
                if (l > top8Buf[7]) {
                    let j = 7;
                    while (j > 0 && l > top8Buf[j - 1]) { top8Buf[j] = top8Buf[j - 1]; j--; }
                    top8Buf[j] = l;
                }
            }
        }
        const m = s / n;
        let v = 0;
        let top = 0;
        for (let i = 0; i < 8; i++) top += top8Buf[i];
        for (let i = 0; i < n; i++) {
            const d = vec[i] - m;
            vec[i] = d;
            v += d * d;
        }
        const avgRing = (xa, ya, xb, yb) => {
            let rs = 0, rc = 0;
            const yA = ya > 0 ? ya : 0, yB = yb < CARD_H ? yb : CARD_H;
            const xA = xa > 0 ? xa : 0, xB = xb < CARD_W ? xb : CARD_W;
            for (let y = yA; y < yB; y++) {
                const row = y * CARD_W;
                for (let x = xA; x < xB; x++) { rs += lp[row + x]; rc++; }
            }
            return rc ? rs / rc : 0;
        };
        const rL = avgRing(x0 - 2, y0, x0, y0 + bh);
        const rB = avgRing(x0, y0 + bh, x0 + bw, y0 + bh + 2);
        const rT = avgRing(x0, y0 - 2, x0 + bw, y0);
        const rR = avgRing(x0 + bw, y0, x0 + bw + 2, y0 + bh);
        const res = {
            rng: mx - mn,
            mean: m,
            std: Math.sqrt(v / n),
            norm: Math.sqrt(v),
            vec,
            rel: (mx - mn) / Math.max(18, m),
            innerTop8: top / 8,
            meanTopLeftRing: (rL + rB) * 0.5,
            rL,
            rB,
            rT,
            rR,
        };
        cache.set(key, res);
        return res;
    };
    const corr = (a, b) => {
        let dot = 0;
        for (let i = 0; i < n; i++) dot += a.vec[i] * b.vec[i];
        return dot / (a.norm * b.norm + 1e-6);
    };
    // Canonical 8x9 5-prong Planeswalker glyph template (center + flanking prongs on dark border)
    const pwCanon = (() => {
        const w = [
            0.8, 0.2, 0.9, 0.2, 1.0, 0.2, 0.9, 0.8,
            0.7, 0.3, 0.9, 0.3, 1.0, 0.3, 0.9, 0.7,
            0.5, 0.4, 0.9, 0.4, 1.0, 0.4, 0.9, 0.5,
            0.3, 0.5, 0.9, 0.5, 1.0, 0.5, 0.9, 0.3,
            0.1, 0.5, 0.8, 0.7, 1.0, 0.7, 0.8, 0.1,
            0.0, 0.3, 0.7, 0.9, 1.0, 0.9, 0.7, 0.0,
            0.0, 0.1, 0.4, 0.9, 1.0, 0.9, 0.4, 0.0,
            0.0, 0.0, 0.2, 0.7, 0.9, 0.7, 0.2, 0.0,
            0.0, 0.0, 0.1, 0.4, 0.6, 0.4, 0.1, 0.0,
        ];
        let m = 0; for (const x of w) m += x; m /= n;
        let sq = 0; for (let i = 0; i < n; i++) { w[i] -= m; sq += w[i] * w[i]; }
        const nr = Math.sqrt(sq) || 1;
        return Float32Array.from(w, (v) => v / nr);
    })();

    const refOk = (loc) => {
        const l = patchStats(rListRgba, loc.x, loc.y);
        const b = patchStats(rBaseRgba, loc.x, loc.y);
        // The base printing's corner is often collector text or a retro frame, so a flat-base
        // limit (b.std / b.rng) rejected real Planeswalker icons. Require that the List patch
        // is a high-contrast glyph AND actually differs from the base patch there (split cards
        // share identical rotated text/border at portrait BL).
        if (l.std < 40 || l.rng < 120) return null;
        if (corr(l, b) >= 0.88 && Math.abs(l.std - b.std) < 15) return null;
        return { l, b };
    };
    let loc = { x: bx, y: by };
    let refs = refOk(loc);
    if (!refs && oldDiff > 0) {
        loc = { x: obx, y: oby };
        refs = refOk(loc);
    }
    // Detect black left-side letterbox (watch scans pad x=0..7 with black so card starts at x=8).
    let cardLeft = 0;
    for (let x = 0; x <= 14; x++) {
        let s = 0;
        for (let y = 240; y < 270; y++) s += pxLuma(qRgba, x, y);
        if (s / 30 >= 6) { cardLeft = x; break; }
    }

    if (!refs) {
        // Some old-frame List catalog images (e.g. Mirage Sea Scryer) reuse the unstamped base image,
        // so rListRgba and rBaseRgba both have a flat dark bottom-left corner. Score pwCanon directly
        // on the scan corner when the base corner doesn't already match the glyph.
        let bestScan = null;
        for (let qy = 256; qy <= 270; qy++) {
            for (let qx = 3; qx <= 11; qx++) {
                if (!patchFits(qx, qy)) continue;
                const qS = patchStats(qRgba, qx, qy);
                if (qS.rel < 0.65 || qS.std < 24 || qS.rng < 85 || !qS.norm) continue;
                const bS = patchStats(rBaseRgba, qx, qy);
                // Base left border where the glyph sits must be dark and uncorrelated with the scan glyph
                // (rightmost columns of the 8px window may touch the colored inner frame on Mirage/old-frame cards).
                let leftBaseSum = 0, leftBaseN = 0;
                for (let yy = qy; yy < qy + bh; yy++) {
                    for (let xx = qx; xx < Math.min(qx + 5, CARD_W); xx++) {
                        leftBaseSum += pxLuma(rBaseRgba, xx, yy);
                        leftBaseN++;
                    }
                }
                if (!leftBaseN || (leftBaseSum / leftBaseN) > 55) continue;
                if (corr(qS, bS) >= 0.25) continue;
                const darkRing = qS.meanTopLeftRing < qS.innerTop8 - 18
                    && qS.rT < qS.innerTop8 - 25
                    && qS.rR < qS.innerTop8 - 25;
                if (!darkRing) continue;
                let leftEdgeBleed = false;
                if (qx <= cardLeft + 3) {
                    const exEnd = cardLeft > 0 ? Math.min(CARD_W - 1, cardLeft + 1) : 0;
                    for (let yy = qy; yy < qy + bh && !leftEdgeBleed; yy++) {
                        for (let ex = cardLeft; ex <= exEnd; ex++) {
                            if (pxLuma(qRgba, ex, yy) >= 120) { leftEdgeBleed = true; break; }
                        }
                    }
                }
                if (leftEdgeBleed) continue;
                let dotC = 0;
                const qN = qS.norm;
                for (let i = 0; i < n; i++) dotC += (qS.vec[i] / qN) * pwCanon[i];
                if (dotC >= 0.50 && (!bestScan || dotC > bestScan.cCanon)) {
                    bestScan = { cL: dotC, stdQ: qS.std, rngQ: qS.rng, stdL: qS.std, stdB: bS.std, gain: dotC, rel: qS.rel, cCanon: dotC, hit: true };
                }
            }
        }
        return bestScan;
    }
    bx = loc.x;
    by = loc.y;
    const lRef = refs.l;
    const bRef = refs.b;
    const MTG_LIST_PROTO = new Float32Array(n);
    const lN = lRef.norm || 1;
    for (let i = 0; i < n; i++) MTG_LIST_PROTO[i] = lRef.vec[i] / lN;

    let bestA = -2, adx = 0, ady = 0;
    const ncc = getNativeNcc();
    if (ncc) {
        const r = ncc.search2D(lumaPlane200(qRgba), lumaPlane200(rListRgba), CARD_W, CARD_H, 15, 244, 85, 268, -6, 10, 1, -10, 8, 1);
        bestA = r.best; adx = r.dx; ady = r.dy;
    } else {
        for (let dy = -10; dy <= 8; dy++) {
            for (let dx = -6; dx <= 10; dx++) {
                const c = zdotRgbaPatch(qRgba, rListRgba, 15, 244, 85, 268, dy, dx);
                if (c > bestA) { bestA = c; adx = dx; ady = dy; }
            }
        }
    }
    if (bestA < 0.25) { adx = 0; ady = 0; }

    // Frame-difference guard: when List and Base have completely different footers (e.g. CLU M15 vs GTC pre-M15),
    // verify the scan footer doesn't strongly prefer the Base frame over the List frame.
    const footRef = rgbaLumaNcc(rListRgba, rBaseRgba, 24, 248, 176, 274);
    let frameMismatch = false;
    if (footRef < 0.35) {
        let qFootL = -2, qFootB = -2;
        if (ncc) {
            const lQ = lumaPlane200(qRgba);
            qFootL = ncc.search2D(lQ, lumaPlane200(rListRgba), CARD_W, CARD_H, 24, 248, 176, 274, -8, 8, 1, -8, 8, 1).best;
            qFootB = ncc.search2D(lQ, lumaPlane200(rBaseRgba), CARD_W, CARD_H, 24, 248, 176, 274, -8, 8, 1, -8, 8, 1).best;
        } else {
            for (let dy = -8; dy <= 8; dy++) {
                for (let dx = -8; dx <= 8; dx++) {
                    const cL = zdotRgbaPatch(qRgba, rListRgba, 24, 248, 176, 274, dy, dx);
                    const cB = zdotRgbaPatch(qRgba, rBaseRgba, 24, 248, 176, 274, dy, dx);
                    if (cL > qFootL) qFootL = cL;
                    if (cB > qFootB) qFootB = cB;
                }
            }
        }
        if (qFootB >= 0.90 && qFootB - qFootL >= 0.12) frameMismatch = true;
    }

    // Precompute full raw luma for the reference List icon so bottom-clipped edge icons (y=272..279)
    // can correlate cleanly against the visible top `visH` rows of the reference Planeswalker icon.
    const lRefRaw = new Float32Array(n);
    {
        let k = 0;
        for (let y = by; y < by + bh; y++) {
            for (let x = bx; x < bx + bw; x++) lRefRaw[k++] = pxLuma(rListRgba, x, y);
        }
    }

    let bestHit = null;
    let bestOld = null;
    const consider = (qx, qy) => {
        if (qx < -2 || qy < 0 || qx + bw > CARD_W || qy >= CARD_H) return;
        const visH = Math.min(bh, CARD_H - qy);
        if (visH < 3) return;
        // Left-edge tight-crop List icon (upload/phone crop trims 5-8px off the left border, placing the
        // Planeswalker glyph at x=0..5 with clean black border strictly above AND below all the way to y=279).
        if (qx < 1) {
            if (frameMismatch || visH < bh || cardLeft > 0 || qy < 252 || qy > 269) return;
            const xStart = Math.max(0, -qx);
            const visW = bw - xStart;
            if (visW < 6) return;
            const avgBoxL = (xa, ya, xb, yb) => {
                let rs = 0, rc = 0, mx = 0;
                for (let y = Math.max(0, ya); y < Math.min(CARD_H, yb); y++) {
                    for (let x = Math.max(0, xa); x < Math.min(CARD_W, xb); x++) {
                        const lv = pxLuma(qRgba, x, y);
                        rs += lv; rc++;
                        if (lv > mx) mx = lv;
                    }
                }
                return { mean: rc ? rs / rc : 0, max: mx };
            };
            // Strict black-border isolation above, below, and at the actual bottom-left card corner (y=273..279)
            // completely excludes rounded white card-corner bleed.
            const topB = avgBoxL(0, qy - 3, qx + bw, qy);
            const botB = avgBoxL(0, qy + bh, qx + bw, Math.min(CARD_H, qy + bh + 4));
            const cornerB = avgBoxL(0, 273, 3, CARD_H);
            const rightB = avgBoxL(qx + bw, qy, qx + bw + 1, qy + bh);
            if (topB.mean > 48 || topB.max > 95 || botB.mean > 48 || botB.max > 90 || cornerB.mean > 48 || cornerB.max > 90) return;
            const vn = visW * bh;
            const qRaw = new Float32Array(vn);
            const lRaw = new Float32Array(vn);
            const bRaw = new Float32Array(vn);
            let sQ = 0, mnQ = 999, mxQ = -999, sL = 0, sB = 0, k = 0;
            for (let y = 0; y < bh; y++) {
                for (let x = xStart; x < bw; x++) {
                    const lq = pxLuma(qRgba, qx + x, qy + y);
                    const ll = lRefRaw[y * bw + x];
                    const lb = pxLuma(rBaseRgba, Math.min(CARD_W - 1, bx + x), Math.min(CARD_H - 1, by + y));
                    qRaw[k] = lq; lRaw[k] = ll; bRaw[k] = lb;
                    sQ += lq; sL += ll; sB += lb;
                    if (lq < mnQ) mnQ = lq;
                    if (lq > mxQ) mxQ = lq;
                    k++;
                }
            }
            const rngQ = mxQ - mnQ;
            if (rngQ < 110) return;
            const mQ = sQ / vn, mL = sL / vn, mB = sB / vn;
            let vQ = 0, vL = 0, vB = 0, dot = 0, dotB = 0;
            for (let i = 0; i < vn; i++) {
                const dq = qRaw[i] - mQ, dl = lRaw[i] - mL, db = bRaw[i] - mB;
                vQ += dq * dq; vL += dl * dl; vB += db * db; dot += dq * dl; dotB += dq * db;
            }
            const stdQ = Math.sqrt(vQ / vn);
            if (stdQ < 28) return;
            const cL = dot / (Math.sqrt(vQ * vL) + 1e-6);
            const cB = vB > 1e-6 ? dotB / (Math.sqrt(vQ * vB) + 1e-6) : 0;
            const gain = cL - Math.max(0, cB);
            const rel = rngQ / Math.max(18, mQ);
            const sortedQ = Array.from(qRaw).sort((a, b) => b - a);
            const topK = Math.min(6, vn);
            let topS = 0; for (let i = 0; i < topK; i++) topS += sortedQ[i];
            const innerTop = topS / topK;
            if (rightB.mean >= innerTop - 25) return;
            if (cL >= 0.78 && gain >= 0.45 && rel >= 0.65 && innerTop >= 140) {
                const row = { cL, stdQ, rngQ, stdL: lRef.std, stdB: bRef.std, gain, rel, cCanon: cL, hit: true };
                if (!bestHit || gain > bestHit.gain || (gain === bestHit.gain && cL > bestHit.cL)) bestHit = row;
            }
            return;
        }
        if (visH === bh) {
            const qS = patchStats(qRgba, qx, qy);
            let dotP = 0;
            const qN = qS.norm || 1;
            for (let i = 0; i < n; i++) {
                dotP += (qS.vec[i] / qN) * MTG_LIST_PROTO[i];
            }
            const cL = qS.norm ? dotP : 0;
            let cCanon = -2;
            for (let cy = -1; cy <= 1; cy++) {
                for (let cx = -1; cx <= 1; cx++) {
                    const cS = (cy === 0 && cx === 0) ? qS
                        : (patchFits(qx + cx, qy + cy) ? patchStats(qRgba, qx + cx, qy + cy) : null);
                    if (!cS || !cS.norm) continue;
                    let dotC = 0;
                    const cN = cS.norm;
                    for (let i = 0; i < n; i++) dotC += (cS.vec[i] / cN) * pwCanon[i];
                    if (dotC > cCanon) cCanon = dotC;
                }
            }
            const rx = qx - adx;
            const ry = qy - ady;
            const bS = patchFits(rx, ry) ? patchStats(rBaseRgba, rx, ry) : bRef;
            const cB = corr(qS, bS);
            const gain = cL - Math.max(0, cB);
            const darkRing = qS.meanTopLeftRing < qS.innerTop8 - 18
                && qS.rT < qS.innerTop8 - 25
                && qS.rR < qS.innerTop8 - 25;
            // Reject rounded white card-corner bleed touching the actual card left edge (anchored on cardLeft).
            let leftEdgeBleed = false;
            if (qx <= cardLeft + 2) {
                const exEnd = cardLeft > 0 ? Math.min(CARD_W - 1, cardLeft + 1) : 0;
                for (let yy = qy; yy < qy + bh && !leftEdgeBleed; yy++) {
                    for (let ex = cardLeft; ex <= exEnd; ex++) {
                        if (pxLuma(qRgba, ex, yy) >= 120) { leftEdgeBleed = true; break; }
                    }
                }
            }
            const relOk = qS.rel >= 0.60 && qS.std >= 20 && qS.rng >= 70;
            const canonOk = cCanon >= 0.55 || (cL >= 0.67 && gain >= 0.42 && qS.std >= 27 && qS.rng >= 100);
            const newOk = !frameMismatch && !leftEdgeBleed && relOk && darkRing && gain >= 0.32 && canonOk
                && (cL >= 0.68 || (cL >= 0.62 && gain >= 0.50));
            const row = { cL, stdQ: qS.std, rngQ: qS.rng, stdL: lRef.std, stdB: bRef.std, gain, rel: qS.rel, cCanon, hit: newOk };
            if (newOk && (!bestHit || gain > bestHit.gain || (gain === bestHit.gain && cL > bestHit.cL))) bestHit = row;
            if (!leftEdgeBleed && (!bestOld || cL > bestOld.cL)) bestOld = { ...row, hit: false };
            return;
        }
        // Bottom-edge clipped List icon (tight upload/phone crops push the icon to y=271..274).
        // Require at least 6 visible rows plus separation against the base catalog patch to reject white corner bleed.
        if (frameMismatch || visH < 6 || qy < 271 || qx < 3 || qx > 10) return;
        const vn = bw * visH;
        const qRaw = new Float32Array(vn);
        const bRaw = new Float32Array(vn);
        const rx = Math.max(0, Math.min(CARD_W - bw, qx - adx));
        const ry = Math.max(0, Math.min(CARD_H - visH, qy - ady));
        let sQ = 0, mnQ = 999, mxQ = -999, sL = 0, sB = 0, k = 0;
        for (let y = 0; y < visH; y++) {
            for (let x = 0; x < bw; x++) {
                const lq = pxLuma(qRgba, qx + x, qy + y);
                const lb = pxLuma(rBaseRgba, rx + x, ry + y);
                qRaw[k] = lq; bRaw[k] = lb; sQ += lq; sB += lb;
                if (lq < mnQ) mnQ = lq;
                if (lq > mxQ) mxQ = lq;
                sL += lRefRaw[k];
                k++;
            }
        }
        const rngQ = mxQ - mnQ;
        if (rngQ < 85) return;
        const mQ = sQ / vn, mL = sL / vn, mB = sB / vn;
        let vQ = 0, vL = 0, vB = 0, dot = 0, dotB = 0;
        for (let i = 0; i < vn; i++) {
            const dq = qRaw[i] - mQ, dl = lRefRaw[i] - mL, db = bRaw[i] - mB;
            vQ += dq * dq; vL += dl * dl; vB += db * db; dot += dq * dl; dotB += dq * db;
        }
        const stdQ = Math.sqrt(vQ / vn);
        if (stdQ < 24) return;
        const cL = dot / (Math.sqrt(vQ * vL) + 1e-6);
        const cB = vB > 1e-6 ? dotB / (Math.sqrt(vQ * vB) + 1e-6) : 0;
        const gain = cL - Math.max(0, cB);
        if (gain < 0.30) return;
        const rel = rngQ / Math.max(18, mQ);
        // Check clean black border above (3 rows above), to the left (2 cols), and separation on the right (1 col)
        const avgBox = (xa, ya, xb, yb) => {
            let rs = 0, rc = 0;
            for (let y = Math.max(0, ya); y < Math.min(CARD_H, yb); y++) {
                for (let x = Math.max(0, xa); x < Math.min(CARD_W, xb); x++) { rs += pxLuma(qRgba, x, y); rc++; }
            }
            return rc ? rs / rc : 0;
        };
        const rT = avgBox(qx, qy - 3, qx + bw, qy);
        const rL = avgBox(qx - 2, qy, qx, qy + visH);
        const rR = avgBox(qx + bw, qy, qx + bw + 1, qy + visH);
        // Reject rounded white corner bleed: left edge of actual card (`cardLeft..cardLeft+1`, not black letterbox!)
        // at y=qy..CARD_H-1 must stay dark, and a real Planeswalker icon is brightest at its top 3 prong rows
        // (whereas a rounded white card corner is dark on top and bright at y=278..279).
        const leftCorner = avgBox(cardLeft, qy, Math.min(cardLeft + 2, qx + 2), CARD_H);
        const top3Mean = avgBox(qx + 1, qy, qx + bw - 1, Math.min(CARD_H, qy + 3));
        const bot2Mean = avgBox(qx + 1, Math.max(qy, qy + visH - 2), qx + bw - 1, qy + visH);
        // Also verify the base reference is dark/quiet at the bottom-left border (not a bright white-border card)
        let bS = 0, bSq = 0, bCnt = 0;
        for (let y = Math.max(264, by); y < Math.min(CARD_H, by + bh); y++) {
            for (let x = bx; x < bx + bw; x++) { const lv = pxLuma(rBaseRgba, x, y); bS += lv; bSq += lv * lv; bCnt++; }
        }
        const bMean = bCnt ? bS / bCnt : 0;
        const bStd = bCnt ? Math.sqrt(Math.max(0, bSq / bCnt - bMean * bMean)) : 0;
        if (bMean > 65 && bStd > 35) return;
        const sortedQ = Array.from(qRaw).sort((a, b) => b - a);
        const topK = Math.min(6, vn);
        let topS = 0; for (let i = 0; i < topK; i++) topS += sortedQ[i];
        const innerTop = topS / topK;
        // Center brightness: Planeswalker glyph sits inside columns 1..6, NOT glued to x=0 edge
        const centerBright = avgBox(qx + 1, qy + 1, qx + bw - 1, qy + visH);
        const cNeed = 0.62;
        const darkBorder = leftCorner <= 35
            && top3Mean >= 35 && bot2Mean <= top3Mean + 25
            && rT <= 48 && rT < innerTop - 40
            && rL <= 48 && rL < innerTop - 40
            && rR < innerTop - 25;
        const edgeOk = rel >= 0.65 && darkBorder && centerBright >= 55 && cL >= cNeed;
        if (edgeOk) {
            const row = { cL, stdQ, rngQ, stdL: lRef.std, stdB: bRef.std, gain, rel, cCanon: cL, hit: true };
            if (!bestHit || gain > bestHit.gain || (gain === bestHit.gain && cL > bestHit.cL)) bestHit = row;
        }
    };
    for (let iy = -2; iy <= 2; iy++) {
        for (let ix = -2; ix <= 2; ix++) consider(bx + adx + ix, by + ady + iy);
    }
    for (let qy = 248; qy <= 274; qy++) {
        for (let qx = (cardLeft === 0 ? -2 : 2); qx <= 10; qx++) consider(qx, qy);
    }
    if (bestHit) return bestHit;
    if (!bestOld) return null;
    const oldOk = bestOld.cL >= 0.85 && bestOld.stdQ >= 30 && bestOld.rngQ >= 100;
    return oldOk ? { ...bestOld, hit: false } : bestOld;
}

function rot90Rgba200(rgba, cw = true) {
    const out = new Uint8ClampedArray(CARD_W * CARD_H * 4);
    for (let y = 0; y < CARD_H; y++) {
        for (let x = 0; x < CARD_W; x++) {
            const nx = cw ? CARD_H - 1 - y : y;
            const ny = cw ? x : CARD_W - 1 - x;
            const si = (y * CARD_W + x) * 4;
            const di = (ny * CARD_H + nx) * 4;
            out[di] = rgba[si];
            out[di + 1] = rgba[si + 1];
            out[di + 2] = rgba[si + 2];
            out[di + 3] = 255;
        }
    }
    // Nearest/box resample 280x200 -> 200x280 matching resizeArea200
    const dst = new Uint8ClampedArray(CARD_W * CARD_H * 4);
    const sw = CARD_H, sh = CARD_W, sx = sw / CARD_W, sy = sh / CARD_H;
    for (let y = 0; y < CARD_H; y++) {
        const y0 = Math.min(sh - 1, Math.floor(y * sy));
        const y1 = Math.max(y0 + 1, Math.min(sh, Math.floor((y + 1) * sy)));
        for (let x = 0; x < CARD_W; x++) {
            const x0 = Math.min(sw - 1, Math.floor(x * sx));
            const x1 = Math.max(x0 + 1, Math.min(sw, Math.floor((x + 1) * sx)));
            let r = 0, g = 0, b = 0, cnt = 0;
            for (let yy = y0; yy < y1; yy++) {
                const row = yy * sw;
                for (let xx = x0; xx < x1; xx++) {
                    const p = (row + xx) * 4;
                    r += out[p]; g += out[p + 1]; b += out[p + 2]; cnt++;
                }
            }
            const o = (y * CARD_W + x) * 4;
            dst[o] = r / cnt; dst[o + 1] = g / cnt; dst[o + 2] = b / cnt; dst[o + 3] = 255;
        }
    }
    return dst;
}

const listIconMemo = new WeakMap();

export function mtgListIconCheck(qRgba, rListRgba, rBaseRgba, cardName = '') {
    if (!qRgba || !rListRgba || !rBaseRgba) return null;
    const isSplit = String(cardName || '').includes('//') ? 1 : 0;
    let m1 = listIconMemo.get(qRgba);
    if (!m1) { m1 = new WeakMap(); listIconMemo.set(qRgba, m1); }
    let m2 = m1.get(rListRgba);
    if (!m2) { m2 = new WeakMap(); m1.set(rListRgba, m2); }
    let m3 = m2.get(rBaseRgba);
    if (!m3) { m3 = new Map(); m2.set(rBaseRgba, m3); }
    if (m3.has(isSplit)) return m3.get(isSplit);

    let out = null;
    const portrait = mtgListIconCheckPortrait(qRgba, rListRgba, rBaseRgba);
    if (portrait || !isSplit) {
        out = portrait;
    } else {
        // Split / Room cards lay out sideways: only if portrait BL has no distinct Planeswalker glyph
        // (upright DFCs with // hit portrait above), check the 90-deg rotated corners with tighter gates.
        for (const cw of [true, false]) {
            const rot = mtgListIconCheckPortrait(rot90Rgba200(qRgba, cw), rot90Rgba200(rListRgba, cw), rot90Rgba200(rBaseRgba, cw));
            if (rot) {
                const strictHit = rot.hit && rot.cL >= 0.82 && rot.gain >= 0.45 && rot.stdQ >= 35 && rot.rngQ >= 120;
                out = { ...rot, hit: strictHit };
                break;
            }
        }
    }
    m3.set(isSplit, out);
    return out;
}

/**
 * Art Series gold signature / Planeswalker stamp detector.
 * Aligns the scan to the plain reference (0° / 180°, abstaining on 90°-rotated mismatched aspects),
 * localizes the gold-ink cluster in either horizontal (72×44) or vertical (44×72) orientation,
 * and measures both warm-gold excess correlation and background-normalized luma residual on the
 * exact signature stroke mask so grayscale cards (Elesh Norn) and metallic reflections (Port of Karfell)
 * are separated cleanly.
 */
export function mtgGoldStampArtCheck(qRgbaIn, rStampRgba, rPlainRgba) {
    if (!qRgbaIn || !rStampRgba || !rPlainRgba) return null;
    const goldPx = (rgba, x, y) => {
        const p = (y * CARD_W + x) * 4;
        const r = rgba[p], g = rgba[p + 1], b = rgba[p + 2];
        const yb = 0.5 * (r + g) - b;
        return (yb > 0 && (r - g) >= -15 && (r - g) <= 75) ? yb : 0;
    };
    const alignRot = (img, rMode) => {
        let best = -2, adx = 0, ady = 0;
        for (let dy = -8; dy <= 8; dy += 2) {
            for (let dx = -8; dx <= 8; dx += 2) {
                let sa = 0, sb = 0, cnt = 0;
                for (let y = 24; y < 256; y += 6) {
                    for (let x = 20; x < 180; x += 6) {
                        const qx = rMode === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                        const qy = rMode === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                        if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                        sa += pxLuma(img, qx, qy);
                        sb += pxLuma(rPlainRgba, x, y);
                        cnt++;
                    }
                }
                if (cnt < 80) continue;
                const ma = sa / cnt, mb = sb / cnt;
                let dot = 0, va = 0, vb = 0;
                for (let y = 24; y < 256; y += 6) {
                    for (let x = 20; x < 180; x += 6) {
                        const qx = rMode === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                        const qy = rMode === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                        if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                        const da = pxLuma(img, qx, qy) - ma;
                        const db = pxLuma(rPlainRgba, x, y) - mb;
                        dot += da * db; va += da * da; vb += db * db;
                    }
                }
                const c = dot / (Math.sqrt(va * vb) + 1e-6);
                if (c > best) { best = c; adx = dx; ady = dy; }
            }
        }
        return { best, dx: adx, dy: ady };
    };
    let qRgba = qRgbaIn;
    let usedRot90 = false;
    const r0 = alignRot(qRgba, 0);
    const r180 = alignRot(qRgba, 180);
    let use180 = r180.best > r0.best + 0.15;
    let bestAl = use180 ? r180.best : r0.best;
    let adx = use180 ? r180.dx : r0.dx;
    let ady = use180 ? r180.dy : r0.dy;
    let rot = use180 ? 180 : 0;
    // Landscape Art Card scans vs portrait catalog images: try 90° CW/CCW when 0°/180° fails to align.
    if (bestAl < 0.55) {
        for (const cw of [true, false]) {
            const candImg = rot90Rgba200(qRgbaIn, cw);
            const c0 = alignRot(candImg, 0);
            const c180 = alignRot(candImg, 180);
            const cUse180 = c180.best > c0.best + 0.15;
            const cBest = cUse180 ? c180.best : c0.best;
            if (cBest > bestAl) {
                qRgba = candImg;
                usedRot90 = true;
                use180 = cUse180;
                bestAl = cBest;
                adx = cUse180 ? c180.dx : c0.dx;
                ady = cUse180 ? c180.dy : c0.dy;
                rot = cUse180 ? 180 : 0;
            }
        }
    }
    if (bestAl < 0.55) return null;

    // Align rStampRgba to rPlainRgba (±3px) to remove catalog crop drift
    let gOffX = 0, gOffY = 0, bestGP = -2;
    for (let dy = -3; dy <= 3; dy++) {
        for (let dx = -3; dx <= 3; dx++) {
            let sa = 0, sb = 0, cnt = 0;
            for (let y = 30; y < 170; y += 4) {
                for (let x = 25; x < 175; x += 4) {
                    sa += pxLuma(rStampRgba, x + dx, y + dy);
                    sb += pxLuma(rPlainRgba, x, y);
                    cnt++;
                }
            }
            const ma = sa / cnt, mb = sb / cnt;
            let dot = 0, va = 0, vb = 0;
            for (let y = 30; y < 170; y += 4) {
                for (let x = 25; x < 175; x += 4) {
                    const da = pxLuma(rStampRgba, x + dx, y + dy) - ma;
                    const db = pxLuma(rPlainRgba, x, y) - mb;
                    dot += da * db; va += da * da; vb += db * db;
                }
            }
            const c = dot / (Math.sqrt(va * vb) + 1e-6);
            if (c > bestGP) { bestGP = c; gOffX = dx; gOffY = dy; }
        }
    }

    // Localize the gold signature/stamp in either horizontal (72×44) or vertical (44×72) orientation
    let bestBoxScore = 0, bx = 60, by = 210, bw = 72, bh = 44;
    for (const [cw, ch] of [[72, 44], [44, 72]]) {
        for (let y = 8; y <= CARD_H - 8 - ch; y += 4) {
            for (let x = 8; x <= CARD_W - 8 - cw; x += 4) {
                let s = 0;
                for (let yy = y; yy < y + ch; yy += 2) {
                    for (let xx = x; xx < x + cw; xx += 2) {
                        const sx = Math.max(0, Math.min(CARD_W - 1, xx + gOffX));
                        const sy = Math.max(0, Math.min(CARD_H - 1, yy + gOffY));
                        const dg = goldPx(rStampRgba, sx, sy) - goldPx(rPlainRgba, xx, yy);
                        if (dg >= 28) s += dg;
                    }
                }
                if (s > bestBoxScore) { bestBoxScore = s; bx = x; by = y; bw = cw; bh = ch; }
            }
        }
    }
    const mask = [];
    const bgMask = [];
    let mx0 = CARD_W, my0 = CARD_H, mx1 = 0, my1 = 0;
    let sumDG = 0;
    for (let y = by; y < by + bh; y++) {
        for (let x = bx; x < bx + bw; x++) {
            const sx = Math.max(0, Math.min(CARD_W - 1, x + gOffX));
            const sy = Math.max(0, Math.min(CARD_H - 1, y + gOffY));
            const dg = goldPx(rStampRgba, sx, sy) - goldPx(rPlainRgba, x, y);
            const dl = Math.abs(pxLuma(rStampRgba, sx, sy) - pxLuma(rPlainRgba, x, y));
            if (dg >= 32 && (dg >= 40 || dl >= 20)) {
                mask.push([x, y]);
                sumDG += dg;
                if (x < mx0) mx0 = x;
                if (y < my0) my0 = y;
                if (x + 1 > mx1) mx1 = x + 1;
                if (y + 1 > my1) my1 = y + 1;
            } else if (Math.abs(dg) < 12 && dl < 15) {
                bgMask.push([x, y]);
            }
        }
    }
    const refDiff = mask.length ? sumDG / (bw * bh) : 0;
    if (mask.length < 30 || bgMask.length < 80) return null;

    // Tight bounding box around the signature strokes (padded by 4px within the localized box)
    const tx0 = Math.max(bx, mx0 - 4);
    const ty0 = Math.max(by, my0 - 4);
    const tx1 = Math.min(bx + bw, mx1 + 4);
    const ty1 = Math.min(by + bh, my1 + 4);
    const tw = Math.max(8, tx1 - tx0);
    const th = Math.max(8, ty1 - ty0);
    const tn = tw * th;

    // Refine local shift around (adx, ady) on the non-stamp background pixels
    let ldx = adx, ldy = ady, bestLoc = -2;
    for (let dy = ady - 5; dy <= ady + 5; dy++) {
        for (let dx = adx - 5; dx <= adx + 5; dx++) {
            let sa = 0, sb = 0, cnt = 0;
            for (let i = 0; i < bgMask.length; i += 3) {
                const [x, y] = bgMask[i];
                const qx = rot === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                const qy = rot === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                sa += pxLuma(qRgba, qx, qy); sb += pxLuma(rPlainRgba, x, y); cnt++;
            }
            if (cnt < 25) continue;
            const ma = sa / cnt, mb = sb / cnt;
            let dot = 0, va = 0, vb = 0;
            for (let i = 0; i < bgMask.length; i += 3) {
                const [x, y] = bgMask[i];
                const qx = rot === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                const qy = rot === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                const da = pxLuma(qRgba, qx, qy) - ma;
                const db = pxLuma(rPlainRgba, x, y) - mb;
                dot += da * db; va += da * da; vb += db * db;
            }
            const c = dot / (Math.sqrt(va * vb) + 1e-6);
            if (c > bestLoc) { bestLoc = c; ldx = dx; ldy = dy; }
        }
    }

    // Reference gold-excess template over the tight signature bounding box
    const refDG = new Float32Array(tn);
    let mRefDG = 0;
    for (let y = 0; y < th; y++) {
        for (let x = 0; x < tw; x++) {
            const rx = tx0 + x, ry = ty0 + y;
            const sx = Math.max(0, Math.min(CARD_W - 1, rx + gOffX));
            const sy = Math.max(0, Math.min(CARD_H - 1, ry + gOffY));
            const dg = Math.max(0, goldPx(rStampRgba, sx, sy) - goldPx(rPlainRgba, rx, ry));
            refDG[y * tw + x] = dg;
            mRefDG += dg;
        }
    }
    mRefDG /= tn;
    let nRefDG = 0;
    for (let i = 0; i < tn; i++) { refDG[i] -= mRefDG; nRefDG += refDG[i] * refDG[i]; }
    nRefDG = Math.sqrt(nRefDG);

    let maxGCorr = -1, maxGEx = -999, maxResEx = -999, maxCLP = -2;
    let artGL = 1.0, artOL = 0.0, artBgErr = 999;
    for (let fy = -3; fy <= 3; fy++) {
        for (let fx = -3; fx <= 3; fx++) {
            const dx = ldx + fx, dy = ldy + fy;
            let sB = 0, sQ = 0, sBB = 0, sBQ = 0, bgC = 0, bgGQ = 0, bgGP = 0;
            for (let i = 0; i < bgMask.length; i += 2) {
                const [x, y] = bgMask[i];
                const qx = rot === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                const qy = rot === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                const lb = pxLuma(rPlainRgba, x, y), lq = pxLuma(qRgba, qx, qy);
                sB += lb; sQ += lq; sBB += lb * lb; sBQ += lb * lq;
                bgGQ += goldPx(qRgba, qx, qy); bgGP += goldPx(rPlainRgba, x, y);
                bgC++;
            }
            if (bgC < 20) continue;
            const mB = sB / bgC, mQ = sQ / bgC;
            const vB = sBB / bgC - mB * mB;
            const cov = sBQ / bgC - mB * mQ;
            const gL = vB > 25 ? Math.max(0.4, Math.min(1.8, cov / vB)) : 1.0;
            const oL = mQ - gL * mB;
            const bgShift = (bgGQ - bgGP) / bgC;

            let bgErr = 0;
            for (let i = 0; i < bgMask.length; i += 2) {
                const [x, y] = bgMask[i];
                const qx = rot === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                const qy = rot === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                bgErr += Math.abs(pxLuma(qRgba, qx, qy) - (gL * pxLuma(rPlainRgba, x, y) + oL));
            }
            bgErr /= bgC;
            if (fx === 0 && fy === 0) { artGL = gL; artOL = oL; artBgErr = bgErr; }

            let fgErr = 0, fgG = 0, fgC = 0;
            for (const [x, y] of mask) {
                const qx = rot === 0 ? x + dx : (CARD_W - 1 - x) + dx;
                const qy = rot === 0 ? y + dy : (CARD_H - 1 - y) + dy;
                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                fgErr += Math.abs(pxLuma(qRgba, qx, qy) - (gL * pxLuma(rPlainRgba, x, y) + oL));
                fgG += (goldPx(qRgba, qx, qy) - goldPx(rPlainRgba, x, y)) - bgShift;
                fgC++;
            }
            if (fgC < 15) continue;
            const resEx = (fgErr / fgC) - bgErr;
            const gEx = fgG / fgC;

            const qDG = new Float32Array(tn);
            let mQDG = 0, bSQ = 0, bSP = 0, bN = 0;
            for (let y = 0; y < th; y++) {
                for (let x = 0; x < tw; x++) {
                    const rx = tx0 + x, ry = ty0 + y;
                    const qx = rot === 0 ? rx + dx : (CARD_W - 1 - rx) + dx;
                    const qy = rot === 0 ? ry + dy : (CARD_H - 1 - ry) + dy;
                    const ok = qx >= 0 && qx < CARD_W && qy >= 0 && qy < CARD_H;
                    const v = ok ? (goldPx(qRgba, qx, qy) - goldPx(rPlainRgba, rx, ry)) : 0;
                    qDG[y * tw + x] = v; mQDG += v;
                    if (ok) { bSQ += pxLuma(qRgba, qx, qy); bSP += pxLuma(rPlainRgba, rx, ry); bN++; }
                }
            }
            mQDG /= tn;
            let dot = 0, nQDG = 0;
            for (let i = 0; i < tn; i++) { const d = qDG[i] - mQDG; dot += d * refDG[i]; nQDG += d * d; }
            const gCorr = dot / (Math.sqrt(nQDG) * nRefDG + 1e-6);

            const bmQ = bN ? bSQ / bN : 0, bmP = bN ? bSP / bN : 0;
            let bd = 0, bvQ = 0, bvP = 0;
            for (let y = 0; y < th; y++) {
                for (let x = 0; x < tw; x++) {
                    const rx = tx0 + x, ry = ty0 + y;
                    const qx = rot === 0 ? rx + dx : (CARD_W - 1 - rx) + dx;
                    const qy = rot === 0 ? ry + dy : (CARD_H - 1 - ry) + dy;
                    if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                    const dq = pxLuma(qRgba, qx, qy) - bmQ;
                    const dp = pxLuma(rPlainRgba, rx, ry) - bmP;
                    bd += dq * dp; bvQ += dq * dq; bvP += dp * dp;
                }
            }
            const cLP = bd / (Math.sqrt(bvQ * bvP) + 1e-6);
            if (gCorr > maxGCorr) { maxGCorr = gCorr; maxGEx = gEx; }
            if (resEx > maxResEx) maxResEx = resEx;
            if (cLP > maxCLP) maxCLP = cLP;
        }
    }

    // Independent hot-foil die-registration shift (±8px): flatbed metallic foil often renders dark/silver
    // rather than warm gold, and hot-stamp registration can drift independently of the CMYK artwork.
    let maxDieCorr = -1, maxDieEx = -999;
    if (artBgErr < 999) {
        const qRes = new Float32Array(tn);
        for (let sdy = -8; sdy <= 8; sdy++) {
            for (let sdx = -8; sdx <= 8; sdx++) {
                qRes.fill(0);
                let mQRes = 0, fgErr = 0, fgC = 0;
                for (let y = 0; y < th; y++) {
                    for (let x = 0; x < tw; x++) {
                        const rx = tx0 + x + sdx, ry = ty0 + y + sdy;
                        if (rx < 0 || rx >= CARD_W || ry < 0 || ry >= CARD_H) continue;
                        const qx = rot === 0 ? rx + ldx : (CARD_W - 1 - rx) + ldx;
                        const qy = rot === 0 ? ry + ldy : (CARD_H - 1 - ry) + ldy;
                        if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                        const rv = Math.abs(pxLuma(qRgba, qx, qy) - (artGL * pxLuma(rPlainRgba, rx, ry) + artOL));
                        qRes[y * tw + x] = rv;
                        mQRes += rv;
                        if (refDG[y * tw + x] + mRefDG >= 32) { fgErr += rv; fgC++; }
                    }
                }
                if (fgC < 15) continue;
                mQRes /= tn;
                let dot = 0, nQ = 0;
                for (let i = 0; i < tn; i++) { const d = qRes[i] - mQRes; dot += d * refDG[i]; nQ += d * d; }
                const corr = dot / (Math.sqrt(nQ) * nRefDG + 1e-6);
                const ex = (fgErr / fgC) - artBgErr;
                if (corr > maxDieCorr) { maxDieCorr = corr; maxDieEx = ex; }
            }
        }
    }

    let prefer = null;
    let sc = 0;
    if (
        (maxGCorr >= 0.45 && maxGEx >= 18)
        || (maxGCorr >= 0.35 && maxGEx >= 25 && maxResEx >= 18)
        || (maxDieCorr >= 0.45 && maxDieEx >= 13.5)
    ) {
        prefer = 'stamp';
        sc = Math.min(0.95, 0.40 + Math.max(maxGCorr, maxDieCorr) * 0.5);
    } else if (
        !usedRot90
        && !(maxDieCorr >= 0.38 && maxDieEx >= 11.0)
        && (
            (maxCLP >= 0.85 && maxGCorr < 0.34 && maxGEx < 12 && maxResEx < 16)
            || (maxCLP >= 0.70 && maxGCorr < 0.30 && maxGEx < 4.5 && maxResEx < 11.5)
        )
    ) {
        prefer = 'plain';
        sc = Math.min(0.95, 0.40 + Math.max(0.15, maxCLP - 0.60));
    }
    return { prefer, sc, cStamp: maxGCorr, cPlain: maxCLP, gEx: maxGEx, resEx: maxResEx, dieCorr: maxDieCorr, dieEx: maxDieEx, refDiff };
}

function isWcdBannerPix(wr, wg, wb, br, bg, bb, x, y) {
    const wC = Math.max(wr, wg, wb) - Math.min(wr, wg, wb);
    if (wC >= 24) return false;
    const wL = 0.299 * wr + 0.587 * wg + 0.114 * wb;
    const bL = 0.299 * br + 0.587 * bg + 0.114 * bb;
    const diag = Math.abs(y / 280 - x / 200);
    if (diag <= 0.26 && ((wL < 75 && bL > wL + 20) || (wL > 215 && bL < wL - 25))) return true;
    if (diag <= 0.22 && wC < 16 && Math.abs(wL - bL) > 35) return true;
    return false;
}

function wcdGoldVal(rgba, x, y) {
    const p = (y * 200 + x) * 4;
    const r = rgba[p], g = rgba[p + 1], b = rgba[p + 2];
    const yb = 0.5 * (r + g) - b;
    const rg = r - g;
    return (yb > 0 && rg >= -8 && rg <= 55) ? yb : 0;
}

function wcdScoreBand(qRgba, wRgba, baseRgba, x0, x1, y0, y1) {
    const W = x1 - x0;
    const H = y1 - y0;
    const banner = new Uint8Array(W * H);
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const p = (y * 200 + x) * 4;
            if (isWcdBannerPix(wRgba[p], wRgba[p + 1], wRgba[p + 2], baseRgba[p], baseRgba[p + 1], baseRgba[p + 2], x, y)) {
                banner[(y - y0) * W + (x - x0)] = 1;
            }
        }
    }
    const mask = new Uint8Array(W * H);
    for (let y = 0; y < H; y++) {
        for (let x = 0; x < W; x++) {
            if (!banner[y * W + x]) continue;
            for (let dy = -2; dy <= 2; dy++) {
                const yy = y + dy;
                if (yy < 0 || yy >= H) continue;
                for (let dx = -2; dx <= 2; dx++) {
                    const xx = x + dx;
                    if (xx >= 0 && xx < W) mask[yy * W + xx] = 1;
                }
            }
        }
    }
    const bG = new Float32Array(W * H);
    const wEx = new Float32Array(W * H);
    let mW = 0, cnt = 0, wSigPx = 0;
    for (let y = 0; y < H; y++) {
        for (let x = 0; x < W; x++) {
            const k = y * W + x;
            if (mask[k]) continue;
            const wg = wcdGoldVal(wRgba, x0 + x, y0 + y);
            const bg = wcdGoldVal(baseRgba, x0 + x, y0 + y);
            bG[k] = bg;
            const ex = Math.max(0, wg - bg);
            wEx[k] = ex;
            if (ex >= 12) wSigPx++;
            mW += ex;
            cnt++;
        }
    }
    mW /= (cnt || 1);
    let nW = 0;
    for (let k = 0; k < W * H; k++) if (!mask[k]) nW += (wEx[k] - mW) ** 2;
    nW = Math.sqrt(nW);

    let bestSigCorr = -2, bestStrokeDelta = 0, bestShift = [0, 0];
    const qEx = new Float32Array(W * H);
    const evalShift = (dx, dy) => {
        let mQ = 0, stSum = 0, stN = 0, bgSum = 0, bgN = 0;
        for (let y = 0; y < H; y++) {
            const qy = y0 + y + dy;
            if (qy < 2 || qy >= 278) {
                for (let x = 0; x < W; x++) qEx[y * W + x] = 0;
                continue;
            }
            for (let x = 0; x < W; x++) {
                const k = y * W + x;
                if (mask[k]) continue;
                const qx = x0 + x + dx;
                if (qx < 2 || qx >= 198) { qEx[k] = 0; continue; }
                const ex = Math.max(0, wcdGoldVal(qRgba, qx, qy) - bG[k]);
                qEx[k] = ex;
                mQ += ex;
                if (wEx[k] >= 12) { stSum += ex; stN++; } else { bgSum += ex; bgN++; }
            }
        }
        mQ /= (cnt || 1);
        let dot = 0, nQ = 0;
        for (let k = 0; k < W * H; k++) {
            if (mask[k]) continue;
            const dq = qEx[k] - mQ;
            dot += dq * (wEx[k] - mW);
            nQ += dq * dq;
        }
        const corr = dot / (Math.sqrt(nQ) * nW + 1e-6);
        if (corr > bestSigCorr) {
            bestSigCorr = corr;
            bestShift = [dx, dy];
            bestStrokeDelta = (stN ? stSum / stN : 0) - (bgN ? bgSum / bgN : 0);
        }
    };
    for (let dy = -8; dy <= 8; dy += 2) for (let dx = -8; dx <= 8; dx += 2) evalShift(dx, dy);
    const [bx, by] = bestShift;
    for (let dy = by - 1; dy <= by + 1; dy++) for (let dx = bx - 1; dx <= bx + 1; dx++) evalShift(dx, dy);
    return { sigCorr: bestSigCorr, strokeDelta: bestStrokeDelta, wSigPx };
}

/**
 * Banner-safe World Championship Deck signature & artwork verifier (200x280 RGBA).
 * Masks achromatic diagonal "NOT TOURNAMENT LEGAL" catalog banners before correlating
 * warm gold signature ink in the lower text box (or type line for 1997-2002 frames).
 */
export function mtgWcdSignatureCheck(qRgba, wRgba, baseRgba) {
    if (!qRgba || !wRgba || !baseRgba || qRgba.length < 200 * 280 * 4 || wRgba.length < 200 * 280 * 4 || baseRgba.length < 200 * 280 * 4) {
        return null;
    }
    const bandText = wcdScoreBand(qRgba, wRgba, baseRgba, 16, 184, 165, 262);
    const bandType = wcdScoreBand(qRgba, wRgba, baseRgba, 16, 184, 144, 186);
    const passBand = (b) => b.sigCorr >= 0.22 && b.strokeDelta >= 1.5;
    let res = bandText;
    if (passBand(bandType) && (!passBand(bandText) || bandType.sigCorr > bandText.sigCorr)) {
        res = bandType;
    } else if (!passBand(bandText) && bandType.wSigPx > bandText.wSigPx) {
        res = bandType;
    }
    const evalArtNcc = (dx, dy) => {
        let aQ = 0, aW = 0, aN = 0;
        const artVals = [];
        for (let y = 34; y < 148; y += 2) {
            const qy = y + dy;
            if (qy < 2 || qy >= 278) continue;
            for (let x = 20; x < 180; x += 2) {
                const qx = x + dx;
                if (qx < 2 || qx >= 198) continue;
                const p = (y * 200 + x) * 4;
                if (isWcdBannerPix(wRgba[p], wRgba[p + 1], wRgba[p + 2], baseRgba[p], baseRgba[p + 1], baseRgba[p + 2], x, y)) continue;
                const qp = (qy * 200 + qx) * 4;
                const ql = 0.299 * qRgba[qp] + 0.587 * qRgba[qp + 1] + 0.114 * qRgba[qp + 2];
                const wl = 0.299 * wRgba[p] + 0.587 * wRgba[p + 1] + 0.114 * wRgba[p + 2];
                artVals.push(ql, wl);
                aQ += ql;
                aW += wl;
                aN++;
            }
        }
        aQ /= (aN || 1);
        aW /= (aN || 1);
        let aDot = 0, aNQ = 0, aNW = 0;
        for (let i = 0; i < artVals.length; i += 2) {
            const dq = artVals[i] - aQ;
            const dw = artVals[i + 1] - aW;
            aDot += dq * dw;
            aNQ += dq * dq;
            aNW += dw * dw;
        }
        return aDot / (Math.sqrt(aNQ * aNW) + 1e-6);
    };
    let artNcc = evalArtNcc(0, 0);
    if (passBand(res) && artNcc < 0.65) {
        for (let dy = -4; dy <= 4; dy += 2) {
            for (let dx = -4; dx <= 4; dx += 2) {
                if (dx === 0 && dy === 0) continue;
                const c = evalArtNcc(dx, dy);
                if (c > artNcc) artNcc = c;
            }
        }
    }
    const artOk = artNcc >= 0.65 || (res.sigCorr >= 0.45 && artNcc >= 0.55);
    if (passBand(res) && artOk) {
        return { sigCorr: res.sigCorr, strokeDelta: res.strokeDelta, artNcc, score: res.sigCorr + 0.5 * artNcc };
    }
    return null;
}

/**
 * Localized Prerelease date-stamp presence/absence check across lower-left (2020+),
 * lower-right (2015-2020), and split-card top-right edge (when cardName includes '//').
 * Verifies the scan actually correlates with the BASE catalog art in the date corner so
 * an occluded/finger-covered corner (cB < 0.65 && cP < 0.65) ABSTAINS instead of demoting.
 */
const mtgPreDateCache = new WeakMap();

function mtgPrereleaseDateBoxCheck(qRgba, rPreRgba, rBaseRgba, cardName = '') {
    if (!qRgba || !rPreRgba || !rBaseRgba) return null;
    const isSplitKey = String(cardName || '').includes('//') ? 1 : 0;
    let qMap = mtgPreDateCache.get(qRgba);
    if (qMap) {
        let pMap = qMap.get(rPreRgba);
        if (pMap) {
            const bMap = pMap.get(rBaseRgba);
            if (bMap && bMap[isSplitKey] !== undefined) return bMap[isSplitKey];
        }
    }
    const res = mtgPrereleaseDateBoxCheckUncached(qRgba, rPreRgba, rBaseRgba, cardName);
    if (!qMap) { qMap = new WeakMap(); mtgPreDateCache.set(qRgba, qMap); }
    let pMap = qMap.get(rPreRgba);
    if (!pMap) { pMap = new WeakMap(); qMap.set(rPreRgba, pMap); }
    let bMap = pMap.get(rBaseRgba);
    if (!bMap) { bMap = [undefined, undefined]; pMap.set(rBaseRgba, bMap); }
    bMap[isSplitKey] = res;
    return res;
}

function mtgPrereleaseDateBoxCheckUncached(qRgba, rPreRgba, rBaseRgba, cardName = '') {
    if (!qRgba || !rPreRgba || !rBaseRgba) return null;
    // Align rPreRgba to rBaseRgba (±2px on upper art) to eliminate catalog crop drift
    let pOffX = 0, pOffY = 0, bestPB = -2;
    for (let dy = -2; dy <= 2; dy++) {
        for (let dx = -2; dx <= 2; dx++) {
            let sa = 0, sb = 0, cnt = 0;
            for (let y = 44; y < 120; y += 3) {
                for (let x = 28; x < 172; x += 3) {
                    sa += pxLuma(rPreRgba, x + dx, y + dy);
                    sb += pxLuma(rBaseRgba, x, y);
                    cnt++;
                }
            }
            const ma = sa / cnt, mb = sb / cnt;
            let dot = 0, va = 0, vb = 0;
            for (let y = 44; y < 120; y += 3) {
                for (let x = 28; x < 172; x += 3) {
                    const da = pxLuma(rPreRgba, x + dx, y + dy) - ma;
                    const db = pxLuma(rBaseRgba, x, y) - mb;
                    dot += da * db; va += da * da; vb += db * db;
                }
            }
            const c = dot / (Math.sqrt(va * vb) + 1e-6);
            if (c > bestPB) { bestPB = c; pOffX = dx; pOffY = dy; }
        }
    }

    const isSplit = String(cardName || '').includes('//');
    const regions = isSplit
        ? [
            { tag: 'SPLIT', x0: 84, x1: 118, y0: 14, y1: 132, bw: 18, bh: 44 },
            { tag: 'LL', x0: 12, x1: 72, y0: 118, y1: 156, bw: 30, bh: 16 },
            { tag: 'LR', x0: 106, x1: 188, y0: 118, y1: 156, bw: 48, bh: 16 },
        ]
        : [
            { tag: 'LL', x0: 12, x1: 72, y0: 118, y1: 156, bw: 30, bh: 16 },
            { tag: 'LR', x0: 106, x1: 188, y0: 118, y1: 156, bw: 48, bh: 16 },
        ];

    const regBoxes = [];
    for (const reg of regions) {
        let bestD = 0, bx = reg.x0, by = reg.y0;
        const n = reg.bw * reg.bh;
        for (let y = reg.y0; y <= reg.y1 - reg.bh; y += 2) {
            for (let x = reg.x0; x <= reg.x1 - reg.bw; x += 2) {
                let d = 0;
                for (let yy = y; yy < y + reg.bh; yy++) {
                    for (let xx = x; xx < x + reg.bw; xx++) {
                        const sx = Math.max(0, Math.min(CARD_W - 1, xx + pOffX));
                        const sy = Math.max(0, Math.min(CARD_H - 1, yy + pOffY));
                        d += Math.abs(pxLuma(rPreRgba, sx, sy) - pxLuma(rBaseRgba, xx, yy));
                    }
                }
                const avg = d / n;
                if (avg > bestD) { bestD = avg; bx = x; by = y; }
            }
        }
        if (bestD >= 8.0) regBoxes.push({ ...reg, bx, by, refDiff: bestD });
    }
    if (!regBoxes.length) return null;
    // Focus on the dominant stamp region (eliminates weak non-stamp corner noise on e.g. ZNR LR-only stamps).
    const maxRefDiff = regBoxes.reduce((m, r) => Math.max(m, r.refDiff), 0);
    const activeBoxes = regBoxes.filter((r) => r.refDiff >= maxRefDiff * 0.72);

    // Evaluate each candidate date region with art-context alignment excluding the date box
    let anyOccluded = false;
    let bestClear = null;
    let bestResHit = null;
    let bestOverall = null;
    for (const rb of activeBoxes) {
        let adx = 0, ady = 0, bestAl = -2;
        for (let dy = -8; dy <= 8; dy++) {
            for (let dx = -8; dx <= 8; dx++) {
                let sa = 0, sb = 0, cnt = 0;
                for (let y = 36; y < 176; y += 4) {
                    const qy = y + dy;
                    if (qy < 0 || qy >= CARD_H) continue;
                    for (let x = 20; x < 180; x += 4) {
                        if (x >= rb.bx - 4 && x <= rb.bx + rb.bw + 4 && y >= rb.by - 4 && y <= rb.by + rb.bh + 4) continue;
                        const qx = x + dx;
                        if (qx < 0 || qx >= CARD_W) continue;
                        sa += pxLuma(qRgba, qx, qy); sb += pxLuma(rBaseRgba, x, y); cnt++;
                    }
                }
                if (cnt < 60) continue;
                const ma = sa / cnt, mb = sb / cnt;
                let dot = 0, va = 0, vb = 0;
                for (let y = 36; y < 176; y += 4) {
                    const qy = y + dy;
                    if (qy < 0 || qy >= CARD_H) continue;
                    for (let x = 20; x < 180; x += 4) {
                        if (x >= rb.bx - 4 && x <= rb.bx + rb.bw + 4 && y >= rb.by - 4 && y <= rb.by + rb.bh + 4) continue;
                        const qx = x + dx;
                        if (qx < 0 || qx >= CARD_W) continue;
                        const da = pxLuma(qRgba, qx, qy) - ma;
                        const db = pxLuma(rBaseRgba, x, y) - mb;
                        dot += da * db; va += da * da; vb += db * db;
                    }
                }
                const c = dot / (Math.sqrt(va * vb) + 1e-6);
                if (c > bestAl) { bestAl = c; adx = dx; ady = dy; }
            }
        }
        const { bx, by, bw, bh } = rb;
        const n = bw * bh;
        let cB = -2, cP = -2, madB = 999;
        for (let fy = -4; fy <= 4; fy++) {
            for (let fx = -4; fx <= 4; fx++) {
                const qx = bx + adx + fx, qy = by + ady + fy;
                if (qx < 0 || qx + bw > CARD_W || qy < 0 || qy + bh > CARD_H) continue;
                let sQ = 0, sB = 0, sP = 0;
                for (let y = 0; y < bh; y++) {
                    for (let x = 0; x < bw; x++) {
                        const sx = Math.max(0, Math.min(CARD_W - 1, bx + x + pOffX));
                        const sy = Math.max(0, Math.min(CARD_H - 1, by + y + pOffY));
                        sQ += pxLuma(qRgba, qx + x, qy + y);
                        sB += pxLuma(rBaseRgba, bx + x, by + y);
                        sP += pxLuma(rPreRgba, sx, sy);
                    }
                }
                const mQ = sQ / n, mB = sB / n, mP = sP / n;
                let dQB = 0, dQP = 0, vQ = 0, vB = 0, vP = 0, mbErr = 0;
                for (let y = 0; y < bh; y++) {
                    for (let x = 0; x < bw; x++) {
                        const sx = Math.max(0, Math.min(CARD_W - 1, bx + x + pOffX));
                        const sy = Math.max(0, Math.min(CARD_H - 1, by + y + pOffY));
                        const dq = pxLuma(qRgba, qx + x, qy + y) - mQ;
                        const db = pxLuma(rBaseRgba, bx + x, by + y) - mB;
                        const dp = pxLuma(rPreRgba, sx, sy) - mP;
                        dQB += dq * db; dQP += dq * dp;
                        vQ += dq * dq; vB += db * db; vP += dp * dp;
                        mbErr += Math.abs(dq - db);
                    }
                }
                const cb = dQB / (Math.sqrt(vQ * vB) + 1e-6);
                const cp = dQP / (Math.sqrt(vQ * vP) + 1e-6);
                if (cb > cB) { cB = cb; madB = mbErr / n; }
                if (cp > cP) cP = cp;
            }
        }
        const gainB = cB - cP;
        const clearBase = bestAl >= 0.55 && cB >= 0.80 && gainB >= 0.045;

        // Polarity-invariant fixed-art base-subtracted residual:
        // Metallic gold date stamps often reflect DARK on physical foil photos while catalog mockups
        // render bright yellow, causing raw `cP` to invert negative and falsely trigger `occluded`.
        // Verify the art ring immediately surrounding the date box aligns cleanly (`bestLoc >= 0.80`,
        // which rejects finger/thumb occlusion where `bestLoc` collapses), then correlate the fixed
        // base-subtracted residual against the shifted catalog stamp stroke template (`±4px`).
        let resHit = false;
        let resAbsC = 0;
        let resSnr = 0;
        let resFgD = 0;
        let bestLoc = -2;
        const highBaseCorr = clearBase || cB >= 0.75;
        if (bestAl >= 0.65 && rb.refDiff >= 12.0 && cB < 0.92) {
            let ldx = adx, ldy = ady;
            for (let dy = ady - 2; dy <= ady + 2; dy++) {
                for (let dx = adx - 2; dx <= adx + 2; dx++) {
                    let sa = 0, sb = 0, cnt = 0;
                    for (let y = Math.max(36, by - 24); y < Math.min(164, by + bh + 18); y += 2) {
                        for (let x = Math.max(14, bx - 14); x < Math.min(186, bx + bw + 24); x += 2) {
                            if (x >= bx - 2 && x <= bx + bw + 2 && y >= by - 2 && y <= by + bh + 2) continue;
                            const qx = x + dx, qy = y + dy;
                            if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                            sa += pxLuma(qRgba, qx, qy); sb += pxLuma(rBaseRgba, x, y); cnt++;
                        }
                    }
                    if (cnt < 40) continue;
                    const ma = sa / cnt, mb = sb / cnt;
                    let dot = 0, va = 0, vb = 0;
                    for (let y = Math.max(36, by - 24); y < Math.min(164, by + bh + 18); y += 2) {
                        for (let x = Math.max(14, bx - 14); x < Math.min(186, bx + bw + 24); x += 2) {
                            if (x >= bx - 2 && x <= bx + bw + 2 && y >= by - 2 && y <= by + bh + 2) continue;
                            const qx = x + dx, qy = y + dy;
                            if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                            const da = pxLuma(qRgba, qx, qy) - ma;
                            const db = pxLuma(rBaseRgba, x, y) - mb;
                            dot += da * db; va += da * da; vb += db * db;
                        }
                    }
                    const c = dot / (Math.sqrt(va * vb) + 1e-6);
                    if (c > bestLoc) { bestLoc = c; ldx = dx; ldy = dy; }
                }
            }
            if (bestLoc >= 0.80) {
                let sB = 0, sQ = 0, sBB = 0, sBQ = 0, fitN = 0;
                for (let y = Math.max(36, by - 20); y < Math.min(158, by + bh + 14); y++) {
                    for (let x = Math.max(14, bx - 10); x < Math.min(186, bx + bw + 20); x++) {
                        if (x >= bx - 2 && x <= bx + bw + 2 && y >= by - 2 && y <= by + bh + 2) continue;
                        const qx = x + ldx, qy = y + ldy;
                        if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                        const lb = pxLuma(rBaseRgba, x, y), lq = pxLuma(qRgba, qx, qy);
                        sB += lb; sQ += lq; sBB += lb * lb; sBQ += lb * lq; fitN++;
                    }
                }
                const mB = fitN ? sB / fitN : 128;
                const mQ = fitN ? sQ / fitN : 128;
                const vB = fitN ? (sBB / fitN - mB * mB) : 0;
                const cov = fitN ? (sBQ / fitN - mB * mQ) : 0;
                const gain = vB > 25 ? Math.max(0.4, Math.min(1.8, cov / vB)) : 1.0;
                const off = mQ - gain * mB;

                const resP = new Float32Array(n);
                const isFg = new Uint8Array(n);
                const isBg = new Uint8Array(n);
                let mRP = 0, fgN = 0, bgN = 0;
                for (let y = 0; y < bh; y++) {
                    for (let x = 0; x < bw; x++) {
                        const idx = y * bw + x;
                        const sx = Math.max(0, Math.min(CARD_W - 1, bx + x + pOffX));
                        const sy = Math.max(0, Math.min(CARD_H - 1, by + y + pOffY));
                        const d = pxLuma(rPreRgba, sx, sy) - pxLuma(rBaseRgba, bx + x, by + y);
                        resP[idx] = d; mRP += d;
                        if (Math.abs(d) >= 22) { isFg[idx] = 1; fgN++; }
                        else if (Math.abs(d) < 10) { isBg[idx] = 1; bgN++; }
                    }
                }
                if (fgN >= 25 && bgN >= 25) {
                    mRP /= n;
                    let nRP = 0;
                    for (let i = 0; i < n; i++) nRP += (resP[i] - mRP) ** 2;
                    nRP = Math.sqrt(nRP);
                    const resQ = new Float32Array(n);
                    for (let sy = -4; sy <= 4; sy++) {
                        for (let sx = -4; sx <= 4; sx++) {
                            let mRQ = 0, fgS = 0, bgS = 0;
                            for (let y = 0; y < bh; y++) {
                                for (let x = 0; x < bw; x++) {
                                    const idx = y * bw + x;
                                    const rx = bx + x + sx, ry = by + y + sy;
                                    const qx = rx + ldx, qy = ry + ldy;
                                    const r = (rx >= 0 && rx < CARD_W && ry >= 0 && ry < CARD_H && qx >= 0 && qx < CARD_W && qy >= 0 && qy < CARD_H)
                                        ? pxLuma(qRgba, qx, qy) - (gain * pxLuma(rBaseRgba, rx, ry) + off)
                                        : 0;
                                    resQ[idx] = r; mRQ += r;
                                    if (isFg[idx]) fgS += r;
                                    else if (isBg[idx]) bgS += r;
                                }
                            }
                            mRQ /= n;
                            let dot = 0, nRQ = 0;
                            for (let i = 0; i < n; i++) {
                                const dq = resQ[i] - mRQ;
                                dot += dq * (resP[i] - mRP);
                                nRQ += dq * dq;
                            }
                            const ac = Math.abs(dot / (Math.sqrt(nRQ) * nRP + 1e-6));
                            const fgM = fgS / fgN, bgM = bgS / bgN;
                            let bgSq = 0;
                            for (let i = 0; i < n; i++) if (isBg[i]) bgSq += (resQ[i] - bgM) ** 2;
                            const bgRms = Math.sqrt(bgSq / bgN);
                            const fgD = Math.abs(fgM - bgM);
                            const snr = fgD / Math.max(5, bgRms);
                            if (ac > resAbsC) { resAbsC = ac; resFgD = fgD; resSnr = snr; }
                        }
                    }
                    if (highBaseCorr) {
                        if (bestLoc >= 0.90 && resAbsC >= 0.50 && resSnr >= 1.50 && resFgD >= 15.0) resHit = true;
                    } else if (resAbsC >= 0.34 && resSnr >= 0.90 && resFgD >= 6.0) {
                        resHit = true;
                    }
                }
            }
        }

        // Finger/thumb occlusion: card aligns well globally, date region has real catalog stamp diff,
        // yet scan correlates poorly with BOTH base art AND stamped art (and is NOT a dark foil stamp)!
        const occluded = !resHit && bestAl >= 0.55 && rb.refDiff >= 10 && cB < 0.65 && cP < 0.65;
        if (occluded) anyOccluded = true;
        const rec = { tag: rb.tag, refDiff: rb.refDiff, bestAl, bestLoc, cB, cP, gainB, madB, occluded, clearBase: !occluded && !resHit && clearBase, resHit, resAbsC, resSnr, resFgD };
        if (resHit && (!bestResHit || rec.resAbsC > bestResHit.resAbsC)) bestResHit = rec;
        if (rec.clearBase && (!bestClear || rec.gainB > bestClear.gainB)) bestClear = rec;
        if (!bestOverall || Math.abs(rec.gainB) > Math.abs(bestOverall.gainB)) bestOverall = rec;
    }
    if (bestResHit) return bestResHit;
    if (anyOccluded) {
        return { ...(bestOverall || {}), occluded: true, clearBase: false };
    }
    return bestClear || bestOverall;
}

const PROMO_PW_TEMPLATES = [
    // Bold 14x16 Planeswalker silhouette (MID/OTJ/etc.)
    [
        '......##......',
        '......##......',
        '...#..##..#...',
        '..##..##..##..',
        '.###..##..###.',
        '#.###.##.###.#',
        '#.###.##.###.#',
        '#.##########.#',
        '..##########..',
        '..##########..',
        '...########...',
        '....######....',
        '....######....',
        '.....####.....',
        '.....####.....',
        '......##......',
    ],
    // Crisp 15x12 5-prong Planeswalker fork (modern ECL/BLB/etc. fine silver foil stamps)
    [
        '.......#.......',
        '.......#.......',
        '....#..#..#....',
        '....#..#..#....',
        '.#..#..#..#..#.',
        '.#..#..#..#..#.',
        '.#..#..#..#..#.',
        '.#..#.###.#..#.',
        '..#.##.#.##.#..',
        '...####.####...',
        '.....#####.....',
        '.......#.......',
    ],
].map((rows) => {
    const bh = rows.length, bw = rows[0].length, n = bw * bh;
    const vec = new Float32Array(n);
    const isFg = new Uint8Array(n);
    let m = 0, fg = 0, bg = 0;
    for (let y = 0; y < bh; y++) {
        for (let x = 0; x < bw; x++) {
            const v = rows[y][x] === '#' ? 1 : 0;
            vec[y * bw + x] = v; m += v;
            if (v) { isFg[y * bw + x] = 1; fg++; } else { bg++; }
        }
    }
    m /= n;
    let sq = 0;
    for (let i = 0; i < n; i++) { vec[i] -= m; sq += vec[i] * vec[i]; }
    return { bw, bh, n, vec, norm: Math.sqrt(sq), isFg, fg, bg };
});

export function mtgPromoArtStampCheck(qRgba, rPromoRgba, rBaseRgba) {
    if (!qRgba || !rPromoRgba || !rBaseRgba) return null;
    const ncvPromo = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    let refDiff = 0, bestP = -2, bestB = -2, stdQAtP = 0, pRefStd = 0, bRefStd = 0;
    let promGain = -2, promCP = -2, promCB = 0, promStdQ = 0;
    if (ncvPromo?.mtgPromoStampSearch200) {
        const sr = ncvPromo.mtgPromoStampSearch200(qRgba, rPromoRgba, rBaseRgba);
        if (!sr) return null;
        refDiff = sr.refDiff;
        bestP = sr.bestP; bestB = sr.bestB; stdQAtP = sr.stdQAtP;
        pRefStd = sr.pRefStd; bRefStd = sr.bRefStd;
        promGain = sr.promGain; promCP = sr.promCP; promCB = sr.promCB; promStdQ = sr.promStdQ;
    } else {
        const bw = 14, bh = 16;
        let bestDiff = 0, bx = 164, by = 130;
        for (let y = 120; y <= 150 - bh; y++) {
            for (let x = 152; x <= 185 - bw; x++) {
                let d = 0;
                for (let yy = y; yy < y + bh; yy++) {
                    for (let xx = x; xx < x + bw; xx++) {
                        const p = (yy * CARD_W + xx) * 4;
                        const lP = 0.299 * rPromoRgba[p] + 0.587 * rPromoRgba[p + 1] + 0.114 * rPromoRgba[p + 2];
                        const lB = 0.299 * rBaseRgba[p] + 0.587 * rBaseRgba[p + 1] + 0.114 * rBaseRgba[p + 2];
                        d += Math.abs(lP - lB);
                    }
                }
                if (d > bestDiff) { bestDiff = d; bx = x; by = y; }
            }
        }
        refDiff = bestDiff / (bw * bh);
        if (refDiff < 12) return null;
        const n = bw * bh;
        const patchAt = (rgba, x0, y0) => {
            let s = 0;
            for (let y = y0; y < y0 + bh; y++) {
                for (let x = x0; x < x0 + bw; x++) {
                    const p = (y * CARD_W + x) * 4;
                    s += 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
                }
            }
            const m = s / n;
            let v = 0;
            const vec = new Float32Array(n);
            let k = 0;
            for (let y = y0; y < y0 + bh; y++) {
                for (let x = x0; x < x0 + bw; x++) {
                    const p = (y * CARD_W + x) * 4;
                    const d = (0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2]) - m;
                    vec[k++] = d;
                    v += d * d;
                }
            }
            return { std: Math.sqrt(v / n), norm: Math.sqrt(v), vec };
        };
        const cor = (a, b) => {
            let dot = 0;
            for (let i = 0; i < n; i++) dot += a.vec[i] * b.vec[i];
            return dot / (a.norm * b.norm + 1e-6);
        };
        const pRef = patchAt(rPromoRgba, bx, by);
        const bRef = patchAt(rBaseRgba, bx, by);
        pRefStd = pRef.std; bRefStd = bRef.std;
        for (let dy = -3; dy <= 3; dy++) {
            for (let dx = -3; dx <= 3; dx++) {
                const qx = bx + dx, qy = by + dy;
                if (qx < 0 || qx + bw > CARD_W || qy < 0 || qy + bh > CARD_H) continue;
                const qS = patchAt(qRgba, qx, qy);
                const cP = cor(qS, pRef);
                const cB = cor(qS, bRef);
                if (cP > bestP) { bestP = cP; stdQAtP = qS.std; }
                if (cB > bestB) { bestB = cB; }
            }
        }
        for (let dy = -6; dy <= 6; dy++) {
            for (let dx = -3; dx <= 13; dx++) {
                const qx = bx + dx, qy = by + dy;
                if (qx < 150 || qx + bw > 192 || qy < 116 || qy + bh > 156) continue;
                const qS = patchAt(qRgba, qx, qy);
                const bS = patchAt(rBaseRgba, qx, qy);
                const cP = cor(qS, pRef);
                const cB = cor(qS, bS);
                if (cP - Math.max(0, cB) > promGain) {
                    promGain = cP - Math.max(0, cB);
                    promCP = cP;
                    promCB = cB;
                    promStdQ = qS.std;
                }
            }
        }
    }

    // Polarity-invariant right-aligned base-subtracted residual Planeswalker detector.
    // Handles: (a) physical silver foil reflecting brighter OR darker than catalog digital overlay,
    // (b) physical hot-stamp offset by up to 10px from TCGplayer's mockup render,
    // (c) subtle translucent catalog renders where pRef.std < 40.
    let resHit = false, resC = 0, resFgD = 0, resSnr = 0, resAl = 0;
    let rDx = 0, rDy = 0, bestAl = -2;
    if (ncvPromo?.mtgPromoAlign200) {
        const pr = ncvPromo.mtgPromoAlign200(qRgba, rBaseRgba);
        bestAl = pr.bestAl; rDx = pr.rDx; rDy = pr.rDy;
    } else {
        for (let dy = -8; dy <= 8; dy++) {
            for (let dx = -8; dx <= 12; dx++) {
                let sa = 0, sb = 0, cnt = 0;
                for (let y = 76; y < 174; y += 2) {
                    const qy = y + dy;
                    if (qy < 0 || qy >= CARD_H) continue;
                    for (let x = 96; x < 186; x += 2) {
                        if (x >= 148 && y >= 114 && y <= 156) continue;
                        const qx = x + dx;
                        if (qx < 0 || qx >= CARD_W) continue;
                        sa += pxLuma(qRgba, qx, qy); sb += pxLuma(rBaseRgba, x, y); cnt++;
                    }
                }
                if (cnt < 80) continue;
                const ma = sa / cnt, mb = sb / cnt;
                let dot = 0, va = 0, vb = 0;
                for (let y = 76; y < 174; y += 2) {
                    const qy = y + dy;
                    if (qy < 0 || qy >= CARD_H) continue;
                    for (let x = 96; x < 186; x += 2) {
                        if (x >= 148 && y >= 114 && y <= 156) continue;
                        const qx = x + dx;
                        if (qx < 0 || qx >= CARD_W) continue;
                        const da = pxLuma(qRgba, qx, qy) - ma;
                        const db = pxLuma(rBaseRgba, x, y) - mb;
                        dot += da * db; va += da * da; vb += db * db;
                    }
                }
                const c = dot / (Math.sqrt(va * vb) + 1e-6);
                if (c > bestAl) { bestAl = c; rDx = dx; rDy = dy; }
            }
        }
    }
    resAl = bestAl;
    let surroundNcc = 0;
    if (ncvPromo?.mtgPromoResidual200) {
        const rr = ncvPromo.mtgPromoResidual200(qRgba, rBaseRgba, rDx, rDy, bestAl >= 0.52);
        resHit = rr.resHit; resC = rr.resC; resFgD = rr.resFgD; resSnr = rr.resSnr;
        surroundNcc = rr.surroundNcc;
    } else {
        if (bestAl >= 0.52) {
            let sB = 0, sQ = 0, sBB = 0, sBQ = 0, fitN = 0;
            for (let y = 100; y < 156; y++) {
                for (let x = 116; x < 150; x++) {
                    const qx = x + rDx, qy = y + rDy;
                    if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                    const lb = pxLuma(rBaseRgba, x, y), lq = pxLuma(qRgba, qx, qy);
                    sB += lb; sQ += lq; sBB += lb * lb; sBQ += lb * lq; fitN++;
                }
            }
            if (fitN >= 100) {
                const meanB = sB / fitN, meanQ = sQ / fitN;
                const varB = sBB / fitN - meanB * meanB;
                const covBQ = sBQ / fitN - meanB * meanQ;
                const gain = varB > 25 ? Math.max(0.4, Math.min(1.8, covBQ / varB)) : 1.0;
                const off = meanQ - gain * meanB;
                const resScratch = new Float32Array(256);
                for (const tpl of PROMO_PW_TEMPLATES) {
                    const res = tpl.n <= 256 ? resScratch : new Float32Array(tpl.n);
                    for (let py = 116; py <= 152 - tpl.bh; py++) {
                        for (let px = 154; px <= 186 - tpl.bw; px++) {
                            const qx0 = px + rDx, qy0 = py + rDy;
                            if (qx0 < 142 || qx0 + tpl.bw > 196 || qy0 < 108 || qy0 + tpl.bh > 164) continue;
                            let mRes = 0, fgS = 0, bgS = 0, bgSq = 0, idx = 0;
                            for (let y = 0; y < tpl.bh; y++) {
                                for (let x = 0; x < tpl.bw; x++) {
                                    const r = pxLuma(qRgba, qx0 + x, qy0 + y) - (gain * pxLuma(rBaseRgba, px + x, py + y) + off);
                                    res[idx] = r; mRes += r;
                                    if (tpl.isFg[idx]) fgS += r; else bgS += r;
                                    idx++;
                                }
                            }
                            mRes /= tpl.n;
                            const fgM = fgS / tpl.fg, bgM = bgS / tpl.bg;
                            const fgD = Math.abs(fgM - bgM);
                            if (fgD < 22) continue;
                            for (let i = 0; i < tpl.n; i++) {
                                if (!tpl.isFg[i]) { const d = res[i] - bgM; bgSq += d * d; }
                            }
                            const bgRms = Math.sqrt(bgSq / tpl.bg);
                            const snr = fgD / Math.max(4, bgRms);
                            if (snr < 1.35) continue;
                            let dot = 0, nRes = 0;
                            for (let i = 0; i < tpl.n; i++) { const dr = res[i] - mRes; dot += dr * tpl.vec[i]; nRes += dr * dr; }
                            const c = Math.abs(dot / (Math.sqrt(nRes) * tpl.norm + 1e-6));
                            if (c < 0.56) continue;
                            let ringS = 0, ringN = 0;
                            for (let y = -3; y < tpl.bh + 3; y++) {
                                for (let x = -3; x < tpl.bw + 3; x++) {
                                    if (x >= 0 && x < tpl.bw && y >= 0 && y < tpl.bh) continue;
                                    const rx = px + x, ry = py + y, qx = qx0 + x, qy = qy0 + y;
                                    if (rx < 146 || rx >= 188 || ry < 110 || ry >= 154 || qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                                    ringS += pxLuma(qRgba, qx, qy) - (gain * pxLuma(rBaseRgba, rx, ry) + off);
                                    ringN++;
                                }
                            }
                            const ringD = ringN ? Math.abs(fgM - ringS / ringN) : fgD;
                            if (ringD >= 24) {
                                if (!resHit || c > resC) {
                                    resHit = true; resC = c; resFgD = fgD; resSnr = snr;
                                }
                            }
                        }
                    }
                }
            }
        }

        // Occlusion check on the right border/art immediately surrounding the Promo Pack stamp box:
        // if a finger or glare covers the right edge (e.g. phone thumb), surroundNcc drops sharply (< 0.35).
        {
            let sq = 0, sb = 0, cnt = 0;
            for (let y = 100; y < 172; y++) {
                const qy = y + rDy;
                if (qy < 0 || qy >= CARD_H) continue;
                for (let x = 135; x < 195; x++) {
                    if (x >= 152 && x <= 185 && y >= 120 && y <= 150) continue;
                    const qx = x + rDx;
                    if (qx < 0 || qx >= CARD_W) continue;
                    sq += pxLuma(qRgba, qx, qy);
                    sb += pxLuma(rBaseRgba, x, y);
                    cnt++;
                }
            }
            if (cnt >= 100) {
                const mq = sq / cnt, mb = sb / cnt;
                let dot = 0, vq = 0, vb = 0;
                for (let y = 100; y < 172; y++) {
                    const qy = y + rDy;
                    if (qy < 0 || qy >= CARD_H) continue;
                    for (let x = 135; x < 195; x++) {
                        if (x >= 152 && x <= 185 && y >= 120 && y <= 150) continue;
                        const qx = x + rDx;
                        if (qx < 0 || qx >= CARD_W) continue;
                        const dq = pxLuma(qRgba, qx, qy) - mq;
                        const db = pxLuma(rBaseRgba, x, y) - mb;
                        dot += dq * db; vq += dq * dq; vb += db * db;
                    }
                }
                surroundNcc = dot / (Math.sqrt(vq * vb) + 1e-6);
            }
        }
    }

    // Catalog-template fallback for set-specific Planeswalker stamp silhouettes (e.g. STX/SOS/AFR)
    // that differ in size/placement from the two fixed ASCII templates. Guarded by canonical PW shape
    // similarity (>= 0.50), residual contrast ratio (>= 0.75), and 5x5 high-pass template projection (>= 4.0)
    // to reject specular foil glare.
    if (!resHit && bestAl >= 0.65 && surroundNcc >= 0.45) {
        let pOffX = 0, pOffY = 0, bestPB = -2;
        for (let dy = -2; dy <= 2; dy++) {
            for (let dx = -2; dx <= 2; dx++) {
                let sa = 0, sb = 0, cnt = 0;
                for (let y = 100; y < 155; y += 2) {
                    for (let x = 105; x < 148; x += 2) {
                        sa += pxLuma(rPromoRgba, x + dx, y + dy);
                        sb += pxLuma(rBaseRgba, x, y);
                        cnt++;
                    }
                }
                const ma = sa / cnt, mb = sb / cnt;
                let dot = 0, va = 0, vb = 0;
                for (let y = 100; y < 155; y += 2) {
                    for (let x = 105; x < 148; x += 2) {
                        const da = pxLuma(rPromoRgba, x + dx, y + dy) - ma;
                        const db = pxLuma(rBaseRgba, x, y) - mb;
                        dot += da * db; va += da * da; vb += db * db;
                    }
                }
                const c = dot / (Math.sqrt(va * vb) + 1e-6);
                if (c > bestPB) { bestPB = c; pOffX = dx; pOffY = dy; }
            }
        }
        let pSB = 0, pSP = 0, pSBB = 0, pSBP = 0, pFitN = 0;
        for (let y = 100; y < 155; y++) {
            for (let x = 105; x < 148; x++) {
                const lb = pxLuma(rBaseRgba, x, y), lp = pxLuma(rPromoRgba, x + pOffX, y + pOffY);
                pSB += lb; pSP += lp; pSBB += lb * lb; pSBP += lb * lp; pFitN++;
            }
        }
        const pMB = pSB / pFitN, pMP = pSP / pFitN;
        const pVB = pSBB / pFitN - pMB * pMB, pCov = pSBP / pFitN - pMB * pMP;
        const pGain = pVB > 25 ? Math.max(0.5, Math.min(1.6, pCov / pVB)) : 1.0;
        const pOff = pMP - pGain * pMB;

        const tw = 20, th = 26, tn = tw * th;
        let bestWin = 0, wx = 162, wy = 124;
        for (let y = 114; y <= 158 - th; y += 2) {
            for (let x = 152; x <= 186 - tw; x += 2) {
                let s = 0;
                for (let yy = y; yy < y + th; yy += 2) {
                    for (let xx = x; xx < x + tw; xx += 2) {
                        const d = Math.abs(pxLuma(rPromoRgba, xx + pOffX, yy + pOffY) - (pGain * pxLuma(rBaseRgba, xx, yy) + pOff));
                        if (d >= 26) s += d;
                    }
                }
                if (s > bestWin) { bestWin = s; wx = x; wy = y; }
            }
        }
        const tpl = new Float32Array(tn);
        const isFg = new Uint8Array(tn);
        let mTpl = 0, fgN = 0, bgN = 0, maxD = 0;
        for (let y = 0; y < th; y++) {
            for (let x = 0; x < tw; x++) {
                const rx = wx + x, ry = wy + y;
                const d = Math.abs(pxLuma(rPromoRgba, rx + pOffX, ry + pOffY) - (pGain * pxLuma(rBaseRgba, rx, ry) + pOff));
                if (d > maxD) maxD = d;
                const v = d >= 20 ? d : 0;
                tpl[y * tw + x] = v;
                mTpl += v;
                if (d >= 32) { isFg[y * tw + x] = 1; fgN++; } else if (d < 16) bgN++;
            }
        }
        if (fgN >= 24 && bgN >= 60 && maxD >= 55) {
            mTpl /= tn;
            let normTpl = 0;
            for (let i = 0; i < tn; i++) { tpl[i] -= mTpl; normTpl += tpl[i] * tpl[i]; }
            normTpl = Math.sqrt(normTpl);

            let canon = 0;
            for (const { bw, bh, n, vec, norm } of PROMO_PW_TEMPLATES) {
                for (let j = -2; j <= th - bh + 2; j++) {
                    for (let i = -2; i <= tw - bw + 2; i++) {
                        let dot = 0, sum = 0, s2 = 0;
                        for (let y = 0; y < bh; y++) {
                            for (let x = 0; x < bw; x++) {
                                const tx = x + i, ty = y + j;
                                const v = (tx >= 0 && tx < tw && ty >= 0 && ty < th) ? (tpl[ty * tw + tx] + mTpl) : 0;
                                sum += v; s2 += v * v; dot += v * vec[y * bw + x];
                            }
                        }
                        const cc = dot / (Math.sqrt(Math.max(0, s2 - sum * sum / n)) * norm + 1e-6);
                        if (cc > canon) canon = cc;
                    }
                }
            }
            if (canon >= 0.50) {
                let sB = 0, sQ = 0, sBB = 0, sBQ = 0, fitN = 0;
                for (let y = 100; y < 156; y++) {
                    for (let x = 116; x < 150; x++) {
                        const qx = x + rDx, qy = y + rDy;
                        if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                        const lb = pxLuma(rBaseRgba, x, y), lq = pxLuma(qRgba, qx, qy);
                        sB += lb; sQ += lq; sBB += lb * lb; sBQ += lb * lq; fitN++;
                    }
                }
                if (fitN >= 100) {
                    const meanB = sB / fitN, meanQ = sQ / fitN;
                    const varB = sBB / fitN - meanB * meanB, covBQ = sBQ / fitN - meanB * meanQ;
                    const gain = varB > 25 ? Math.max(0.4, Math.min(1.8, covBQ / varB)) : 1.0;
                    const off = meanQ - gain * meanB;

                    let bestC = -1, bestEx = -999, bestSdx = 0, bestSdy = 0;
                    const qRes = new Float32Array(tn);
                    for (let sdy = -6; sdy <= 8; sdy++) {
                        for (let sdx = -6; sdx <= 8; sdx++) {
                            const px0 = wx + sdx, py0 = wy + sdy;
                            if (px0 < 148 || px0 + tw > 192 || py0 < 112 || py0 + th > 162) continue;
                            qRes.fill(0);
                            let mQ = 0, fgS = 0, bgS = 0, bgC = 0, okN = 0;
                            for (let y = 0; y < th; y++) {
                                for (let x = 0; x < tw; x++) {
                                    const rx = px0 + x, ry = py0 + y, qx = rx + rDx, qy = ry + rDy;
                                    if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                                    const r = Math.abs(pxLuma(qRgba, qx, qy) - (gain * pxLuma(rBaseRgba, rx, ry) + off));
                                    qRes[y * tw + x] = r; mQ += r;
                                    if (isFg[y * tw + x]) fgS += r;
                                    else if (tpl[y * tw + x] + mTpl < 16) { bgS += r; bgC++; }
                                    okN++;
                                }
                            }
                            if (okN < tn * 0.9 || bgC < 30) continue;
                            mQ /= tn;
                            let dot = 0, nQ = 0;
                            for (let i = 0; i < tn; i++) { const d = qRes[i] - mQ; dot += d * tpl[i]; nQ += d * d; }
                            const c = dot / (Math.sqrt(nQ) * normTpl + 1e-6);
                            const ex = (fgS / fgN) - (bgS / bgC);
                            if (c > bestC) { bestC = c; bestEx = ex; bestSdx = sdx; bestSdy = sdy; }
                        }
                    }
                    if (bestC >= 0.58 && bestEx >= 28.0) {
                        const raw = new Float32Array(tn);
                        for (let y = 0; y < th; y++) {
                            for (let x = 0; x < tw; x++) {
                                const rx = wx + bestSdx + x, ry = wy + bestSdy + y;
                                const qx = rx + rDx, qy = ry + rDy;
                                if (qx < 0 || qx >= CARD_W || qy < 0 || qy >= CARD_H) continue;
                                raw[y * tw + x] = Math.abs(pxLuma(qRgba, qx, qy) - (gain * pxLuma(rBaseRgba, rx, ry) + off));
                            }
                        }
                        let fgSum = 0;
                        for (let i = 0; i < tn; i++) if (isFg[i]) fgSum += raw[i];
                        const ratio = fgSum > 0 ? bestEx / (fgSum / fgN) : 0;
                        let ab = 0, bb = 0;
                        for (let y = 2; y < th - 2; y++) {
                            for (let x = 2; x < tw - 2; x++) {
                                let ma = 0, mb = 0;
                                for (let j = -2; j <= 2; j++) {
                                    for (let i = -2; i <= 2; i++) {
                                        ma += raw[(y + j) * tw + (x + i)];
                                        mb += tpl[(y + j) * tw + (x + i)];
                                    }
                                }
                                const a = raw[y * tw + x] - ma / 25;
                                const b = tpl[y * tw + x] - mb / 25;
                                ab += a * b; bb += b * b;
                            }
                        }
                        const edge = ab / (Math.sqrt(bb + 1e-6) * Math.sqrt((tw - 4) * (th - 4)));
                        if (ratio >= 0.75 && edge >= 4.0) {
                            resHit = true;
                            resC = bestC;
                            resFgD = bestEx;
                        }
                    }
                }
            }
        }
    }

    return {
        refDiff,
        cP: bestP,
        cB: bestB,
        stdP: pRefStd,
        stdB: bRefStd,
        stdQ: stdQAtP,
        promCP,
        promCB,
        promStdQ,
        resHit,
        surroundNcc,
        resC,
        resFgD,
        resSnr,
        resAl,
    };
}

/**
 * MTG Stage 3: The List bottom-left Planeswalker icon subhash & MTG Promo Pack / Prerelease art-box stamp.
 */
export function decideMtgReprintStage3(qFeat, pool, refFeats, details = {}, ocrDecided = false) {
    if (!qFeat || !Array.isArray(pool) || pool.length < 2) return null;
    const cur = pool[0].ref;
    const rf0 = refFeats.get(cur);
    if (!rf0) return null;

    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';
    const curNum = details[cur]?.number || pool[0].tuple?.[2] || '';
    if (!curNum) return null;

    const STAMP_RE = /\b(?:stamped|prize pack|battle academy|trick or trade|pre-?release|promo pack)\b/i;
    const curStampText = `${curName} ${curGroup}`;
    const ppAbbrOf = (ref, tuple) => /^PP/i.test(String(details[ref]?.group_abbr || tuple?.[3] || ''));
    const curHasStamp = STAMP_RE.test(curStampText) || ppAbbrOf(cur, pool[0].tuple);
    const curIsList = /^the list/i.test(curGroup);
    let bestStamp = null;
    const groupOf = (c) => details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
    const numOf = (c) => details[c.ref]?.number || c.tuple?.[2] || '';
    // Several List entries can share a name (Gaea's Anthem MM3 127 and PLC 147). When one carries
    // the lead's collector number, the others are a different original printing.
    const listNumMatch = !curIsList && pool.slice(1).some((c) => /^the list/i.test(groupOf(c)) && listOrCollectorNumbersMatch(curNum, numOf(c)));
    const hasRowNonListCand = curIsList && pool.slice(1).some((c) => c.fromRowCands && !/^the list/i.test(groupOf(c)) && refFeats.has(c.ref));
    let artN0Cache = null;

    for (const c of pool.slice(1)) {
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = groupOf(c);
        const cNum = numOf(c);
        const goldMismatch = /gold-?stamped/i.test(curName) !== /gold-?stamped/i.test(cName);
        const cIsListEarly = /^the list/i.test(cGroup);
        const listPair = curIsList !== cIsListEarly;
        const rfX = refFeats.get(c.ref);
        if (!rfX) continue;
        // Same-name different-art variants (Urza's Tower/Mine/Power Plant, Chronicles 116b vs 116c):
        // when the two catalog art boxes genuinely differ, pick the one whose art matches the scan.
        let cachedRefArtSim = null;
        if (qFeat.rgba && rf0.rgba && rfX.rgba && !goldMismatch) {
            if (artN0Cache === null) artN0Cache = rgbaLumaNcc(qFeat.rgba, rf0.rgba, 24, 36, 176, 148);
            const leadD = Number(pool[0]?.d);
            const candD = Number(c.d);
            const closeD = !Number.isFinite(leadD) || !Number.isFinite(candD) || candD - leadD <= 1.5;
            if (closeD && artN0Cache <= 0.45) {
                cachedRefArtSim = rgbaLumaNcc(rf0.rgba, rfX.rgba, 24, 36, 176, 148);
                if (cachedRefArtSim < 0.72) {
                    const n0 = artN0Cache;
                    const nX = rgbaLumaNcc(qFeat.rgba, rfX.rgba, 24, 36, 176, 148);
                    if (nX >= 0.68 && n0 <= 0.45 && nX - n0 >= 0.40) {
                        const dPen = (Number.isFinite(leadD) && Number.isFinite(candD)) ? 0.05 * Math.max(0, candD - leadD) : 0;
                        const sc = (nX - n0) - dPen;
                        if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'art_ncc' };
                        continue;
                    }
                }
            }
        }
        // The List reprint numbers often disagree with the original (IMA 128 vs DD2 56/62).
        // The Planeswalker icon is the identifier, so a List pair is not dropped for that —
        // except when OCR already confirmed the non-List lead's collector number and the List candidate disagrees.
        const allowDiffNumList = listPair && (!ocrDecided || curIsList);
        if (!cNum || (!allowDiffNumList && !listOrCollectorNumbersMatch(curNum, cNum))) continue;
        if (listPair && cIsListEarly && listNumMatch && !listOrCollectorNumbersMatch(curNum, cNum)) continue;
        // Mystery Booster convention pair: same group, names differ only by "(No PW Symbol)".
        // Promote only on `hit`. Demote the symbol lead when refOk passes and the scan
        // misses pwCanon (cCanon < 0.05, cL < 0.62). Do not fall through into Stage 4b.
        const curNoPw = /\(No PW Symbol\)/i.test(curName);
        const candNoPw = /\(No PW Symbol\)/i.test(cName);
        if (!goldMismatch && curNoPw !== candNoPw && cGroup && curGroup && cGroup === curGroup) {
            if (qFeat.rgba && rf0.rgba && rfX.rgba) {
                const pwRef = curNoPw ? c.ref : cur;
                const icon = mtgListIconCheck(
                    qFeat.rgba,
                    curNoPw ? rfX.rgba : rf0.rgba,
                    curNoPw ? rf0.rgba : rfX.rgba,
                    curName,
                );
                if (typeof globalThis.nspCmbTrace === 'function') {
                    globalThis.nspCmbTrace({
                        lead: cur,
                        cand: c.ref,
                        curNoPw,
                        hit: !!icon?.hit,
                        cL: icon?.cL ?? null,
                        gain: icon?.gain ?? null,
                        cCanon: icon?.cCanon ?? null,
                    });
                }
                if (icon?.hit && pwRef !== cur) {
                    return { sc: 0.45, ref: pwRef, stage: 'the_list', sub: 'icon' };
                }
                // 7-day CMB1 misses are planeswalker lead -> (No PW Symbol). Demote only when
                // the catalog glyph passes refOk and the scan misses the canonical 8×9.
                if (!curNoPw && candNoPw && icon && !icon.hit && !(icon.cCanon >= 0.05) && Number(icon.cL) < 0.62) {
                    return { sc: 0.45, ref: c.ref, stage: 'the_list', sub: 'icon_absent' };
                }
            }
            continue;
        }
        if (cGroup && curGroup && cGroup === curGroup && !goldMismatch) continue;
        if (goldMismatch) {
            if (qFeat.rgba && rf0.rgba && rfX.rgba) {
                const cGold = /gold-?stamped/i.test(cName);
                const g = mtgGoldStampArtCheck(
                    qFeat.rgba,
                    cGold ? rfX.rgba : rf0.rgba,
                    cGold ? rf0.rgba : rfX.rgba,
                );
                const picked = g && ((g.prefer === 'stamp' && cGold) || (g.prefer === 'plain' && !cGold));
                if (picked) {
                    const sc = Math.max(0.35, g.sc || 0);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
            }
            continue;
        }
        const cStampText = `${cName} ${cGroup}`;
        const cHasStamp = STAMP_RE.test(cStampText) || ppAbbrOf(c.ref, c.tuple);
        const cIsList = /^the list/i.test(cGroup);

        const qList = qFeat.listIcon200 || qFeat.listIcon;
        if ((curIsList !== cIsList) && qList && rf0.listIcon && rfX.listIcon) {
            const d0 = l2Dist(qList, rf0.listIcon);
            const dX = l2Dist(qList, rfX.listIcon);
            const rr = l2Dist(rf0.listIcon, rfX.listIcon);
            const listBoxPre = (!curIsList && cIsList && qFeat.rgba && rf0.rgba && rfX.rgba)
                ? mtgListIconCheck(qFeat.rgba, rfX.rgba, rf0.rgba, curName)
                : null;
            const listPromoteDark = !curIsList && cIsList && qFeat.rgba
                && (rgbaLumaRange(qFeat.rgba, 4, 259, 15, 272) < 60
                    || (listBoxPre && !listBoxPre.hit && ((listBoxPre.stdQ < 22 && listBoxPre.rngQ < 75) || Number(listBoxPre.cL) < 0.65)));
            // A real List scan can sit 0.15 closer to the plain printing on the coarse icon hash
            // (Nantuko Elder). Demotions need a wider gap; promotions keep 0.07.
            const hashNeed = curIsList && !cIsList ? 0.25 : 0.07;
            const hashGain = d0 - dX;
            // The coarse icon hash is a footer distance. Promoting a non-List lead onto The List
            // requires positive visual glyph confirmation (`listBoxPre.hit`) when RGBA is available so
            // unstamped same-number originals (e.g. RTR Knightly Valor #13) never flip on coarse hash alone.
            const numsOk = listOrCollectorNumbersMatch(curNum, cNum);
            const isVerifiedListGlyph = (lb) => Boolean(
                !curIsList && cIsList && numsOk && c.fromRowCands && !c.fromPack && !c.packInjected
                && lb && lb.hit
                && lb.cL >= 0.75 && lb.gain >= 0.50 && lb.stdQ >= 30 && lb.rngQ >= 120
            );
            const hashPromoteOk = curIsList || !qFeat.rgba || !rf0.rgba || !rfX.rgba || Boolean(listBoxPre && listBoxPre.hit);
            if (!listPromoteDark && hashPromoteOk && numsOk && rr >= 0.50 && hashGain >= hashNeed) {
                // If the visual Planeswalker glyph detector already confirmed a hit on this List candidate,
                // never downgrade it below the live 0.25 threshold via `c.fromPack ? hashGain` — return the
                // icon-confirmed promotion directly (otherwise a better hashGain paradoxically killed a confirmed icon hit).
                if (!curIsList && cIsList && listBoxPre && listBoxPre.hit) {
                    return { sc: 0.45, ref: c.ref, stage: 'the_list', sub: 'icon', verifiedGlyph: isVerifiedListGlyph(listBoxPre) };
                }
                // Live capture rejects a List promotion under sc 0.25. The hash gate already
                // required a separated icon (rr >= 0.50, gain >= 0.07) on a candidate the scan
                // itself returned. A pack-expanded List printing keeps the raw gap so a 0.1
                // phone crop cannot jump to a reprint that was not in the hash top 5.
                const sc = (curIsList || c.fromPack) ? hashGain : Math.max(hashGain, 0.45);
                if (!bestStamp || sc > bestStamp.sc) {
                    bestStamp = { sc, ref: c.ref, stage: 'the_list', sub: 'hash', verifiedGlyph: isVerifiedListGlyph(listBoxPre) };
                }
                continue;
            }
            if (curIsList && !cIsList && qFeat.rgba && rf0.rgba && rfX.rgba) {
                const listBoxDemote = mtgListIconCheck(qFeat.rgba, rf0.rgba, rfX.rgba, curName);
                // Never demote a List lead if the extended bottom-left icon detector strongly found a real white icon
                // (weak green/pre-M15 frame corner aliases at cL~0.62 / rngQ~119 must not block an empty black border).
                if (listBoxDemote && listBoxDemote.hit && (listBoxDemote.cL >= 0.70 || listBoxDemote.rngQ >= 140)) continue;
                const rng0 = rgbaLumaRange(rf0.rgba, 5, 262, 11, 270);
                const rngX = rgbaLumaRange(rfX.rgba, 5, 262, 11, 270);
                let qCardLeft = 0;
                for (let x = 0; x <= 14; x++) {
                    let ls = 0;
                    for (let y = 240; y < 270; y++) ls += pxLuma(qFeat.rgba, x, y);
                    if (ls / 30 >= 6) { qCardLeft = x; break; }
                }
                const rngQ = qCardLeft >= 3
                    ? rgbaLumaRange(qFeat.rgba, qCardLeft + 1, 262, qCardLeft + 7, 270)
                    : rgbaLumaRange(qFeat.rgba, 5, 262, 11, 270);
                const baseClean = rngX <= 40 || numsOk || rngX <= rng0 - 45;
                const deadBlackCorner = rngQ <= 25 && (!listBoxDemote || (!listBoxDemote.hit && listBoxDemote.cL < 0.50 && listBoxDemote.cCanon < 0.15));
                const emptyBox = baseClean && ((rng0 >= 120 && rngQ <= 55) || (deadBlackCorner && rng0 >= 90));
                const flatAligned = Boolean(
                    listBoxDemote && !listBoxDemote.hit && listBoxDemote.cL < 0.78
                    && (
                        (listBoxDemote.stdL >= 55 && listBoxDemote.stdQ <= 20 && listBoxDemote.rngQ <= 75)
                        || (listBoxDemote.stdL >= 42 && listBoxDemote.stdQ <= 8 && listBoxDemote.rngQ <= 25)
                    )
                );
                const baseCornerMatch = Boolean(listBoxDemote && !listBoxDemote.hit && numsOk && listBoxDemote.gain <= -0.25 && listBoxDemote.cL < 0.60);
                if (emptyBox || flatAligned || baseCornerMatch) {
                    if (hasRowNonListCand && !c.fromRowCands) continue;
                    const dLead = Number(pool[0]?.d);
                    const dCand = Number(c.d);
                    if (Number.isFinite(dLead) && Number.isFinite(dCand) && dCand - dLead > 2.0) continue;
                    // Rank non-List candidates by actual visual scan match (set symbol + footer first,
                    // with collector-number match as a small tie-breaker so a List printing derived from
                    // a later M15 reprint does not override a much stronger original-set symbol & footer).
                    const symX = mtgSymCorr(qFeat, rfX);
                    const footX = rgbaLumaNcc(qFeat.rgba, rfX.rgba, 18, 248, 182, 274);
                    const dPen = (Number.isFinite(dLead) && Number.isFinite(dCand)) ? 0.06 * Math.max(0, dCand - dLead) : 0;
                    const sc = 0.35 + 0.28 * Math.max(0, symX) + 0.22 * Math.max(0, footX) + (numsOk ? 0.04 : 0) - dPen;
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'the_list', sub: 'empty' };
                    continue;
                }
            }
            if (!curIsList && cIsList && qFeat.rgba && rf0.rgba && rfX.rgba) {
                const listBox = listBoxPre || mtgListIconCheck(qFeat.rgba, rfX.rgba, rf0.rgba, curName);
                if (listBox) globalThis.nspListTrace?.({ ref: c.ref, ...listBox });
                if (listBox && listBox.hit) {
                    // sc 0.45 stays above the phone gate (the_list promotions need sc >= 0.25).
                    // A positive Planeswalker icon match takes priority over Prerelease/Promo stamp checks.
                    return { sc: 0.45, ref: c.ref, stage: 'the_list', sub: 'icon', verifiedGlyph: isVerifiedListGlyph(listBox) };
                }
            }
        }
        // Different-number List pairs skip the 0.25 hash path (numsOk stays 0.25).
        // Demote only when the List catalog passes refOk and the scan misses pwCanon.
        if (curIsList && !cIsList && !listOrCollectorNumbersMatch(curNum, cNum) && qFeat.rgba && rf0.rgba && rfX.rgba) {
            if (hasRowNonListCand && !c.fromRowCands) continue;
            const anchored = mtgListIconCheck(qFeat.rgba, rf0.rgba, rfX.rgba, curName);
            if (anchored && !anchored.hit && !(anchored.cCanon >= 0.05)) {
                const dLead = Number(pool[0]?.d);
                const dCand = Number(c.d);
                if (Number.isFinite(dLead) && Number.isFinite(dCand) && dCand - dLead > 2.0) continue;
                const symX = mtgSymCorr(qFeat, rfX);
                const footX = rgbaLumaNcc(qFeat.rgba, rfX.rgba, 18, 248, 182, 274);
                const dPen = (Number.isFinite(dLead) && Number.isFinite(dCand)) ? 0.06 * Math.max(0, dCand - dLead) : 0;
                const sc = 0.35 + 0.28 * Math.max(0, symX) + 0.22 * Math.max(0, footX) - dPen;
                if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'the_list', sub: 'anchored' };
                continue;
            }
        }
        // Buy-a-Box and some prerelease printings are a different painting, not a corner stamp.
        // A collector read of the shared number must not skip that. Shared-art reprints sit near
        // the lead on this box, so only a lead the scan does not match can move.
        if (numbersMatch(curNum, cNum) && qFeat.rgba && rf0.rgba && rfX.rgba) {
            if (artN0Cache === null) artN0Cache = rgbaLumaNcc(qFeat.rgba, rf0.rgba, 24, 36, 176, 148);
            if (artN0Cache <= 0.40) {
                const refArtSim = cachedRefArtSim !== null ? cachedRefArtSim : rgbaLumaNcc(rf0.rgba, rfX.rgba, 24, 36, 176, 148);
                if (refArtSim < 0.72) {
                    const n0 = artN0Cache;
                    const nX = rgbaLumaNcc(qFeat.rgba, rfX.rgba, 24, 36, 176, 148);
                    if (nX >= 0.68 && n0 <= 0.40 && nX - n0 >= 0.40) {
                        const leadD = Number(pool[0]?.d);
                        const candD = Number(c.d);
                        const dPen = (Number.isFinite(leadD) && Number.isFinite(candD)) ? 0.05 * Math.max(0, candD - leadD) : 0;
                        const sc = (nX - n0) - dPen;
                        if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'art_ncc' };
                        continue;
                    }
                }
            }
        }
        if (ocrDecided && !curIsList && !cIsList && !STAMP_RE.test(`${curStampText} ${cStampText}`)) {
            continue;
        }
        if (!numbersMatch(curNum, cNum)) continue;
        if (!curHasStamp && !cHasStamp) continue;
        // Never switch from one special/stamped printing to another (e.g. Prerelease -> Promo Pack, or List -> Prerelease)
        // inside the stamp presence/absence check.
        if ((curHasStamp && cHasStamp) || (curIsList && cHasStamp) || (curHasStamp && cIsList)) continue;

        const curIsPre = /\bpre-?release\b/i.test(curStampText) && !/\bpromo pack\b/i.test(curStampText);
        const cIsPre = /\bpre-?release\b/i.test(cStampText) && !/\bpromo pack\b/i.test(cStampText);
        const curIsPP = /\bpromo pack\b/i.test(curStampText) || !!ppAbbrOf(cur, pool[0].tuple);
        const cIsPP = /\bpromo pack\b/i.test(cStampText) || !!ppAbbrOf(c.ref, c.tuple);
        const isMtgStamp = /\b(?:promo pack|pre-?release)\b/i.test(`${curStampText} ${cStampText}`)
            || curIsPP
            || cIsPP;
        const promoBox = (isMtgStamp && curHasStamp && !cHasStamp && curIsPP)
            ? mtgPromoArtStampCheck(qFeat.rgba, rf0.rgba, rfX.rgba)
            : null;
        const promoBoxP = (isMtgStamp && !curHasStamp && cHasStamp && cIsPP)
            ? mtgPromoArtStampCheck(qFeat.rgba, rfX.rgba, rf0.rgba)
            : null;
        const okPromoDemote = !!(promoBox && (
            (promoBox.cB - promoBox.cP >= 0.20 && promoBox.cB >= 0.70)
            || (promoBox.stdP >= 30 && promoBox.stdB <= 15 && promoBox.stdQ <= 12 && promoBox.cP <= 0.55)
        ));
        const okPromoPromote = !!(promoBoxP && promoBoxP.surroundNcc >= 0.35 && (
            (promoBoxP.resAl >= 0.65 && (
                (promoBoxP.promCP >= 0.70
                    && (promoBoxP.promCP - promoBoxP.promCB) >= 0.35
                    && promoBoxP.promStdQ >= 25
                    && promoBoxP.stdP >= 40)
                || promoBoxP.resHit
            ))
            || (promoBoxP.resAl >= 0.52
                && promoBoxP.surroundNcc >= 0.45
                && promoBoxP.resHit
                && promoBoxP.resC >= 0.60
                && ((promoBoxP.resSnr >= 1.50 && promoBoxP.resFgD >= 40)
                    || (promoBoxP.surroundNcc >= 0.55 && promoBoxP.resSnr >= 1.40 && promoBoxP.resFgD >= 25)))
            || (promoBoxP.resAl >= 0.38
                && promoBoxP.surroundNcc >= 0.55
                && promoBoxP.promCP >= 0.70
                && (promoBoxP.promCP - promoBoxP.promCB) >= 0.45
                && promoBoxP.promStdQ >= 25
                && promoBoxP.stdP >= 40)
        ));
        // Pure Promo Pack vs Base: if neither okPromoDemote nor okPromoPromote triggers, none of the
        // 6 stamp/dg vote objects can ever produce a match — skip them completely!
        if (isMtgStamp && !curIsPre && !cIsPre && (curIsPP || cIsPP) && !okPromoDemote && !okPromoPromote) {
            continue;
        }
        const preDateDemoteBox = (isMtgStamp && curIsPre && !cHasStamp && qFeat.rgba && rf0.rgba && rfX.rgba)
            ? mtgPrereleaseDateBoxCheck(qFeat.rgba, rf0.rgba, rfX.rgba, curName)
            : null;
        const preDatePromoteBox = (isMtgStamp && !curHasStamp && cIsPre && qFeat.rgba && rfX.rgba && rf0.rgba)
            ? mtgPrereleaseDateBoxCheck(qFeat.rgba, rfX.rgba, rf0.rgba, curName)
            : null;
        // Finger/occlusion guard: if the prerelease date corner is occluded (low correlation with BOTH
        // unstamped base art and stamped prerelease art), abstain and never falsely demote!
        if (curIsPre && !cHasStamp && preDateDemoteBox?.occluded) continue;

        const vs = dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, [[0.50, 0.68]]);
        const sv = stampRegionVote(qFeat, rf0, rfX, [[0.50, 0.68]], 0.50, 0.92, 12);
        const svMtg = isMtgStamp ? stampRegionVote(qFeat, rf0, rfX, STAMP_MTG_ART, STAMP_MTG_RIGHT_X[0], STAMP_MTG_RIGHT_X[1], 10) : { v: 0, frac: 0, d: 0 };
        const svMtgLeft = isMtgStamp ? stampRegionVote(qFeat, rf0, rfX, STAMP_MTG_ART, STAMP_MTG_LEFT_X[0], STAMP_MTG_LEFT_X[1], 10) : { v: 0, frac: 0, d: 0 };
        // Dated prerelease foil stamp sits on the lower-left of the art, not the right-side promo window.
        const svDate = isMtgStamp ? stampRegionVote(qFeat, rf0, rfX, [[0.46, 0.55]], 0.05, 0.24, 8) : { v: 0, frac: 0, d: 0 };
        const vsMtgArt = isMtgStamp ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, STAMP_MTG_ART) : { v3: 0, frac: 0, d: 0 };

        const okPreDateDemote = Boolean(preDateDemoteBox && preDateDemoteBox.clearBase);
        const okPreDateBoxConfirm = Boolean(
            preDatePromoteBox
            && !preDatePromoteBox.clearBase
            && !preDatePromoteBox.occluded
            && (
                (preDatePromoteBox.cP >= 0.72 && (preDatePromoteBox.cP - preDatePromoteBox.cB) >= 0.08)
                || preDatePromoteBox.resHit
            )
        );
        const preDateBoxRejectsPromote = Boolean(
            cIsPre && preDatePromoteBox && (preDatePromoteBox.clearBase || preDatePromoteBox.occluded || !okPreDateBoxConfirm)
        );
        const okDatePromote = !curHasStamp && cHasStamp && !preDateBoxRejectsPromote
            && (!cIsPre || okPreDateBoxConfirm || !preDatePromoteBox)
            && vsMtgArt.v3 >= 0
            && svDate.v >= 0.45 && svDate.frac >= 0.75 && svDate.d >= 5.5;
        const okPreStampPromote = !curHasStamp && cHasStamp && !preDateBoxRejectsPromote
            && svMtg.v >= 0.50 && svMtg.frac >= 0.85 && svMtg.d >= 10.0 && svMtgLeft.v >= 0.40 && svMtgLeft.d >= 10.0;

        const okDg = !isMtgStamp && (vs.v3 >= 0.55 && vs.frac >= 0.83 && vs.d >= 1.1) && (curHasStamp || sv.v >= 0.25);
        const okCh = !isMtgStamp && sv.v >= 0.25 && sv.frac >= 0.75 && sv.d >= 4.0 && vs.v3 >= 0.30 && (sv.v >= 0.30 || vs.frac >= 0.90);
        // Demoting a Prerelease or Promo Pack lead requires confirming the scan actually correlates with
        // the unstamped base catalog art in the stamp/date corner (prevents finger-occlusion and metallic
        // foil reflection false demotions).
        const baseCorroborated = (!curIsPre && !curIsPP)
            || (curIsPre && (!preDateDemoteBox || preDateDemoteBox.cB >= 0.75))
            || (curIsPP && okPromoDemote);
        const okMtgArt = isMtgStamp && (
            (!curHasStamp && cHasStamp && !cIsPP && !preDateBoxRejectsPromote && svMtg.v >= 0.25 && svMtg.frac >= 0.75 && svMtg.d >= 3.0 && vsMtgArt.v3 >= 0.15 && vsMtgArt.frac >= 0.55)
            || okPromoDemote
            || okPromoPromote
            || (!cIsPP && okDatePromote)
            || (!cIsPP && okPreStampPromote)
            || (!curHasStamp && cIsPre && Boolean(preDatePromoteBox?.resHit))
            || okPreDateDemote
            || (curHasStamp && !cHasStamp && baseCorroborated && (
                (svMtg.v >= 0.25 && svMtg.frac >= 0.75 && vsMtgArt.v3 >= 0.10)
                || (svMtg.v >= 0.35 && svMtg.frac >= 0.70 && svMtg.d >= 6.0)
                || (vsMtgArt.v3 >= 0.50 && vsMtgArt.frac >= 0.75 && vsMtgArt.d >= 0.35)
                || (svMtgLeft.v >= 0.45 && svMtgLeft.frac >= 0.75 && svMtgLeft.d >= 7.0 && vsMtgArt.v3 >= 0.25)
            ))
        );
        if (okDg || okCh || okMtgArt) {
            const sc = Math.max(
                vs.v3, sv.v, svMtg.v, svMtgLeft.v, svDate.v,
                isMtgStamp ? vsMtgArt.v3 : 0,
                okPromoDemote ? 0.50 : 0,
                okPromoPromote ? 0.55 : 0,
                (!curHasStamp && cIsPre && preDatePromoteBox?.resHit) ? 0.55 : 0,
                okPreDateDemote ? Math.max(0.55, 0.45 + preDateDemoteBox.gainB) : 0,
            );
            if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp', dateBoxConfirmed: okPreDateBoxConfirm };
        }
    }
    return bestStamp;
}

function zdotSymPatch(pA, pB, x0, y0, x1, y1, dy, dx) {
    const n = (x1 - x0) * (y1 - y0);
    let sA = 0, sB = 0;
    for (let y = y0; y < y1; y++) {
        const qy = Math.max(0, Math.min(CARD_H - 1, y + dy)) * CARD_W;
        const ry = y * CARD_W;
        for (let x = x0; x < x1; x++) {
            const qx = Math.max(0, Math.min(CARD_W - 1, x + dx));
            sA += pA[qy + qx];
            sB += pB[ry + x];
        }
    }
    const mA = sA / n, mB = sB / n;
    let dot = 0, nA = 0, nB = 0;
    for (let y = y0; y < y1; y++) {
        const qy = Math.max(0, Math.min(CARD_H - 1, y + dy)) * CARD_W;
        const ry = y * CARD_W;
        for (let x = x0; x < x1; x++) {
            const qx = Math.max(0, Math.min(CARD_W - 1, x + dx));
            const a = pA[qy + qx] - mA;
            const b = pB[ry + x] - mB;
            dot += a * b;
            nA += a * a;
            nB += b * b;
        }
    }
    return dot / (Math.sqrt(nA * nB) + 1e-6);
}

const luma200Cache = new WeakMap();
function lumaPlane200(rgba) {
    let L = luma200Cache.get(rgba);
    if (L) return L;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.rgbaToLuma200) {
        L = ncv.rgbaToLuma200(rgba);
        luma200Cache.set(rgba, L);
        return L;
    }
    const n = CARD_W * CARD_H;
    L = new Float32Array(n);
    for (let i = 0, p = 0; i < n; i++, p += 4) {
        L[i] = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
    }
    luma200Cache.set(rgba, L);
    return L;
}

function zdotRgbaPatch(rgbaA, rgbaB, x0, y0, x1, y1, dy, dx) {
    const LA = lumaPlane200(rgbaA);
    const LB = lumaPlane200(rgbaB);
    const n = (x1 - x0) * (y1 - y0);
    let sA = 0, sB = 0, sAA = 0, sBB = 0, sAB = 0;
    for (let y = y0; y < y1; y++) {
        let qy = y + dy;
        if (qy < 0) qy = 0; else if (qy >= CARD_H) qy = CARD_H - 1;
        const qRow = qy * CARD_W;
        const rRow = y * CARD_W;
        for (let x = x0; x < x1; x++) {
            let qx = x + dx;
            if (qx < 0) qx = 0; else if (qx >= CARD_W) qx = CARD_W - 1;
            const a = LA[qRow + qx];
            const b = LB[rRow + x];
            sA += a; sB += b;
            sAA += a * a; sBB += b * b; sAB += a * b;
        }
    }
    const invN = 1 / n;
    const cov = sAB - sA * sB * invN;
    const varA = Math.max(0, sAA - sA * sA * invN);
    const varB = Math.max(0, sBB - sB * sB * invN);
    return cov / (Math.sqrt(varA * varB) + 1e-6);
}

function getNativeNcc() {
    const n = typeof globalThis !== 'undefined' ? globalThis.nspNativeNcc : null;
    return n && typeof n.search2D === 'function' && typeof n.dualSearch2D === 'function' ? n : null;
}

const alignMtgTypeBarCache = new WeakMap();

function alignMtgTypeBar(qRgba, rRgba) {
    let qm = alignMtgTypeBarCache.get(qRgba);
    if (qm) {
        const hit = qm.get(rRgba);
        if (hit) return hit;
    } else {
        qm = new WeakMap();
        alignMtgTypeBarCache.set(qRgba, qm);
    }
    let res;
    const ncc = getNativeNcc();
    if (ncc) {
        const r = ncc.search2D(lumaPlane200(qRgba), lumaPlane200(rRgba), CARD_W, CARD_H, 18, 146, 158, 164, -6, 6, 1, -8, 8, 1);
        res = r.best < 0.30 ? { dx: 0, dy: 0 } : { dx: r.dx, dy: r.dy };
    } else {
        let best = -2, adx = 0, ady = 0;
        for (let dy = -8; dy <= 8; dy++) {
            for (let dx = -6; dx <= 6; dx++) {
                const c = zdotRgbaPatch(qRgba, rRgba, 18, 146, 158, 164, dy, dx);
                if (c > best) { best = c; adx = dx; ady = dy; }
            }
        }
        res = best < 0.30 ? { dx: 0, dy: 0 } : { dx: adx, dy: ady };
    }
    qm.set(rRgba, res);
    return res;
}

const mtgSymCorrCache = new WeakMap();

/**
 * Shift-tolerant normalized cross-correlation over the MTG expansion symbol `[164, 153, 186, 170]`
 * and inner glyph `[171, 160, 183, 167]` on `200×280`.
 * The symbol is scored in the usual ±maxShift window, then again around a type-bar anchor
 * when that anchor sits outside the window (phone warps that slide the type line).
 */
export function mtgSymCorr(qFeat, rFeat, maxShift = 8) {
    if (qFeat?.rgba && rFeat?.rgba) {
        let qMap = mtgSymCorrCache.get(qFeat.rgba);
        if (qMap) {
            const rMap = qMap.get(rFeat.rgba);
            if (rMap && rMap[maxShift] !== undefined) return rMap[maxShift];
        }
        let best = -2;
        const ncc = getNativeNcc();
        if (ncc) {
            const lQ = lumaPlane200(qFeat.rgba);
            const lR = lumaPlane200(rFeat.rgba);
            const r1 = ncc.dualSearch2D(
                lQ, lR, CARD_W, CARD_H,
                0.45, 164, 153, 186, 170,
                0.55, 171, 160, 183, 167,
                -maxShift, maxShift, 1, -maxShift, maxShift, 1,
            );
            best = r1.best;
            // alignMtgTypeBar searches dx in [-6,6], dy in [-8,8]. When maxShift >= 10, the ±2 window
            // around any anchor is strictly inside [-maxShift, maxShift] already searched by r1!
            if (maxShift < 10) {
                const anc = alignMtgTypeBar(qFeat.rgba, rFeat.rgba);
                if (anc.dx - 2 < -maxShift || anc.dx + 2 > maxShift || anc.dy - 2 < -maxShift || anc.dy + 2 > maxShift) {
                    const r2 = ncc.dualSearch2D(
                        lQ, lR, CARD_W, CARD_H,
                        0.45, 164, 153, 186, 170,
                        0.55, 171, 160, 183, 167,
                        anc.dx - 2, anc.dx + 2, 1, anc.dy - 2, anc.dy + 2, 1,
                    );
                    if (r2.best > best) best = r2.best;
                }
            }
        } else {
            const scoreAt = (dy, dx) => 0.45 * zdotRgbaPatch(qFeat.rgba, rFeat.rgba, 164, 153, 186, 170, dy, dx)
                + 0.55 * zdotRgbaPatch(qFeat.rgba, rFeat.rgba, 171, 160, 183, 167, dy, dx);
            for (let dy = -maxShift; dy <= maxShift; dy++) {
                for (let dx = -maxShift; dx <= maxShift; dx++) {
                    const c = scoreAt(dy, dx);
                    if (c > best) best = c;
                }
            }
            const anc = alignMtgTypeBar(qFeat.rgba, rFeat.rgba);
            for (let dy = -2; dy <= 2; dy++) {
                for (let dx = -2; dx <= 2; dx++) {
                    const c = scoreAt(anc.dy + dy, anc.dx + dx);
                    if (c > best) best = c;
                }
            }
        }
        if (!qMap) { qMap = new WeakMap(); mtgSymCorrCache.set(qFeat.rgba, qMap); }
        let rMap = qMap.get(rFeat.rgba);
        if (!rMap) { rMap = Object.create(null); qMap.set(rFeat.rgba, rMap); }
        rMap[maxShift] = best;
        return best;
    }
    if (!qFeat?.hp1 || !qFeat?.hp3 || !rFeat?.hp1 || !rFeat?.hp3) return 0;
    let best = -2;
    for (let dy = -maxShift; dy <= maxShift; dy++) {
        for (let dx = -maxShift; dx <= maxShift; dx++) {
            const c = 0.5 * zdotSymPatch(qFeat.hp1, rFeat.hp1, 162, 152, 187, 171, dy, dx)
                + 0.5 * zdotSymPatch(qFeat.hp3, rFeat.hp3, 162, 152, 187, 171, dy, dx);
            if (c > best) best = c;
        }
    }
    return best;
}

/**
 * Guard Stage 4 ('corner') on MTG: do not let a noisy bottom-left corner flip when the MTG Set Symbol favors current candidate
 * or when the target candidate has a much worse full-card hash distance.
 */
export function guardMtgCornerDecision(baseDec, qFeat, rf0, refFeats, pool = null) {
    if (!baseDec || baseDec.stage !== 'corner') return baseDec;
    const rfWin = refFeats.get(baseDec.ref);
    const sym0 = (qFeat?.rgba && rf0?.rgba) ? mtgSymCorr(qFeat, rf0) : null;
    const symWin = (qFeat?.rgba && rfWin?.rgba) ? mtgSymCorr(qFeat, rfWin) : null;
    const strongSymSupport = sym0 !== null && symWin !== null && symWin >= 0.78 && (symWin - sym0) >= 0.20;
    if (Array.isArray(pool) && pool.length >= 2) {
        const d0 = Number(pool[0]?.d ?? 0);
        const cWin = pool.find((c) => c.ref === baseDec.ref);
        const dWin = Number(cWin?.d ?? d0);
        if (dWin - d0 >= 0.45 && !strongSymSupport) {
            return null;
        }
    }
    if (sym0 !== null && symWin !== null) {
        if (sym0 - symWin > 0.06) {
            return null;
        }
        if (Array.isArray(pool)) {
            for (const c of pool) {
                if (c.ref === baseDec.ref) continue;
                const rfC = refFeats.get(c.ref);
                if (rfC?.rgba && mtgSymCorr(qFeat, rfC) - symWin >= 0.10) {
                    return null;
                }
            }
        }
    } else if (qFeat?.hp1 && rf0?.hp1 && rfWin?.hp1) {
        const s0 = mtgSymCorr(qFeat, rf0);
        const sWin = mtgSymCorr(qFeat, rfWin);
        if (s0 - sWin > 0.06) {
            return null;
        }
    }
    if (!strongSymSupport && qFeat?.mtgSym && rf0?.mtgSym && rfWin?.mtgSym) {
        const dSym0 = l2Dist(qFeat.mtgSym, rf0.mtgSym);
        const dSymWin = l2Dist(qFeat.mtgSym, rfWin.mtgSym);
        if (dSym0 - dSymWin < -0.10) {
            return null;
        }
    }
    return baseDec;
}

const HI_W = 600;
const HI_H = 840;
// mtgSymCorrHiRes only ever reads pixels inside x:[340..600], y:[265..555] (15% of the card).
const HI_ROI_X0 = 340;
const HI_ROI_X1 = 600;
const HI_ROI_Y0 = 265;
const HI_ROI_Y1 = 555;
const lumaHiCache = new WeakMap();

export function lumaPlaneHi(entry) {
    if (entry?.mtgLumaHi?.length === HI_W * HI_H) return entry.mtgLumaHi;
    if (typeof entry?.warpRoi600 === 'function') {
        const cached = lumaHiCache.get(entry);
        if (cached) return cached.L;
        const rw = HI_ROI_X1 - HI_ROI_X0;
        const rh = HI_ROI_Y1 - HI_ROI_Y0;
        const roi = entry.warpRoi600(HI_ROI_X0, HI_ROI_Y0, rw, rh);
        if (roi && roi.length >= rw * rh * 4) {
            const L = new Float32Array(HI_W * HI_H);
            for (let y = 0; y < rh; y++) {
                const outRow = (HI_ROI_Y0 + y) * HI_W + HI_ROI_X0;
                const inRow = y * rw * 4;
                for (let x = 0; x < rw; x++) {
                    const p = inRow + x * 4;
                    L[outRow + x] = 0.299 * roi[p] + 0.587 * roi[p + 1] + 0.114 * roi[p + 2];
                }
            }
            lumaHiCache.set(entry, { w: HI_W, h: HI_H, L });
            return L;
        }
    }
    if (!entry?.data && !entry?.rgba) return null;
    const raw = entry.data || entry.rgba;
    const w = entry.width || entry.w || HI_W;
    const h = entry.height || entry.h || HI_H;
    const cached = lumaHiCache.get(raw);
    if (cached && cached.w === w && cached.h === h) return cached.L;
    const L = new Float32Array(HI_W * HI_H);
    if (w === HI_W && h === HI_H) {
        for (let y = HI_ROI_Y0; y < HI_ROI_Y1; y++) {
            const row = y * HI_W;
            for (let x = HI_ROI_X0; x < HI_ROI_X1; x++) {
                const p = (row + x) * 4;
                L[row + x] = 0.299 * raw[p] + 0.587 * raw[p + 1] + 0.114 * raw[p + 2];
            }
        }
    } else {
        const sx = w / HI_W, sy = h / HI_H;
        for (let y = HI_ROI_Y0; y < HI_ROI_Y1; y++) {
            const y0 = Math.min(h - 1, Math.floor(y * sy));
            const y1 = Math.max(y0 + 1, Math.min(h, Math.floor((y + 1) * sy)));
            const outRow = y * HI_W;
            for (let x = HI_ROI_X0; x < HI_ROI_X1; x++) {
                const x0 = Math.min(w - 1, Math.floor(x * sx));
                const x1 = Math.max(x0 + 1, Math.min(w, Math.floor((x + 1) * sx)));
                let r = 0, g = 0, b = 0, n = 0;
                for (let yy = y0; yy < y1; yy++) {
                    const row = yy * w;
                    for (let xx = x0; xx < x1; xx++) {
                        const p = (row + xx) * 4;
                        r += raw[p]; g += raw[p + 1]; b += raw[p + 2]; n++;
                    }
                }
                const inv = 1 / (n || 1);
                L[outRow + x] = (0.299 * r + 0.587 * g + 0.114 * b) * inv;
            }
        }
    }
    lumaHiCache.set(raw, { w, h, L });
    return L;
}

function zdotPlaneHi(L1, L2, x0, y0, x1, y1, dy, dx) {
    const n = (x1 - x0) * (y1 - y0);
    let sA = 0, sB = 0, sAA = 0, sBB = 0, sAB = 0;
    for (let y = y0; y < y1; y++) {
        let qy = y + dy;
        if (qy < 0) qy = 0; else if (qy >= HI_H) qy = HI_H - 1;
        const qRow = qy * HI_W;
        const rRow = y * HI_W;
        for (let x = x0; x < x1; x++) {
            let qx = x + dx;
            if (qx < 0) qx = 0; else if (qx >= HI_W) qx = HI_W - 1;
            const a = L1[qRow + qx];
            const b = L2[rRow + x];
            sA += a; sB += b;
            sAA += a * a; sBB += b * b; sAB += a * b;
        }
    }
    const invN = 1 / n;
    const cov = sAB - sA * sB * invN;
    const varA = Math.max(0, sAA - sA * sA * invN);
    const varB = Math.max(0, sBB - sB * sB * invN);
    return cov / (Math.sqrt(varA * varB) + 1e-6);
}

export function mtgSymCorrHiRes(qL, rL, isSplit = false) {
    if (!qL || !rL) return -2;
    const ncc = getNativeNcc();
    if (ncc) {
        if (isSplit) {
            const r1 = ncc.search2D(qL, rL, HI_W, HI_H, 500, 295, 558, 332, -16, 16, 2, -16, 16, 2);
            const r2 = ncc.search2D(qL, rL, HI_W, HI_H, 475, 295, 535, 360, -16, 16, 2, -16, 16, 2);
            return Math.max(r1.best, r2.best);
        }
        const al = ncc.search2D(qL, rL, HI_W, HI_H, 380, 460, 560, 512, -30, 30, 2, -30, 30, 2);
        const adx = al.best > -2 ? al.dx : 0;
        const ady = al.best > -2 ? al.dy : 0;
        return ncc.dualSearch2D(
            qL, rL, HI_W, HI_H,
            0.40, 496, 476, 554, 510,
            0.60, 504, 484, 548, 506,
            adx - 6, adx + 6, 1, ady - 6, ady + 6, 1,
        ).best;
    }
    if (isSplit) {
        let b1 = -2, b2 = -2;
        for (let dy = -16; dy <= 16; dy += 2) {
            for (let dx = -16; dx <= 16; dx += 2) {
                const c1 = zdotPlaneHi(qL, rL, 500, 295, 558, 332, dy, dx);
                const c2 = zdotPlaneHi(qL, rL, 475, 295, 535, 360, dy, dx);
                if (c1 > b1) b1 = c1;
                if (c2 > b2) b2 = c2;
            }
        }
        return Math.max(b1, b2);
    }
    let bestA = -2, adx = 0, ady = 0;
    for (let dy = -30; dy <= 30; dy += 2) {
        for (let dx = -30; dx <= 30; dx += 2) {
            const c = zdotPlaneHi(qL, rL, 380, 460, 560, 512, dy, dx);
            if (c > bestA) { bestA = c; adx = dx; ady = dy; }
        }
    }
    let best = -2;
    for (let dy = ady - 6; dy <= ady + 6; dy++) {
        for (let dx = adx - 6; dx <= adx + 6; dx++) {
            const c = 0.40 * zdotPlaneHi(qL, rL, 496, 476, 554, 510, dy, dx)
                + 0.60 * zdotPlaneHi(qL, rL, 504, 484, 548, 506, dy, dx);
            if (c > best) best = c;
        }
    }
    return best;
}

const STAGE4B_STAMP_OR_LIST_RE = /\b(?:promo pack|pre-?release|prize pack|battle academy|trick or trade|the list|summer magic|introductory two-player|media promos)\b/i;
const isStage4bRetroName = (name) => /\((?:retro\s+frame|old\s+border)\)/i.test(String(name || ''));

const MTG_NOSYM_SET_RE = /^(?:(?:Limited Edition\s+)?(?:Alpha|Beta)(?:\s+Edition)?|Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Summer Magic|Introductory Two-Player Set)$/i;
const MTG_BASIC_LAND_NAME_RE = /^(?:plains|island|swamp|mountain|forest|wastes)(?:\s*\(\d+\))?$/i;

/**
 * True when the top 200x280 symbol correlation scores in `pool` tie within `0.12`,
 * indicating closely-shaped oval symbols (e.g. M10/M11/M12/M14, RNA/RVR, AKH/C19)
 * that benefit from 600x840 + _400w resolution — OR when the lead's set symbol mismatches
 * and a same-art-cluster / OCR-matched pack sibling has a strong 200x280 symbol match.
 */
export function hasMtgSymTie200(qFeat, pool, refFeats, details = {}) {
    if (!qFeat?.mtgSym || !Array.isArray(pool) || pool.length < 2) return false;
    const cur = pool[0].ref;
    const rf0 = refFeats.get(cur);
    if (!rf0) return false;
    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';
    if (!isPlainReprintName(curName) && !isCrossSetReprintName(curName)) return false;
    const curNoSym = MTG_NOSYM_SET_RE.test(String(curGroup).trim());
    const isBasicLand = MTG_BASIC_LAND_NAME_RE.test(String(curName).trim());
    const sym0 = mtgSymCorr(qFeat, rf0);
    const scores = [{ ref: cur, sym: sym0 }];
    const d0 = Number(pool[0]?.d ?? 0);
    let maxNonPackSym = sym0;
    const packCandidates = [];
    for (const c of pool.slice(1)) {
        const isPack = Boolean(c.fromPack || c.packInjected);
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) continue;
        if (curNoSym && MTG_NOSYM_SET_RE.test(String(cGroup).trim())) continue;
        if (STAGE4B_STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
        if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) continue;
        const rfX = refFeats.get(c.ref);
        if (!rfX) continue;
        if (isPack) {
            if (!isBasicLand && (c.ocrMatchedPack || c.sameClusterPack)) packCandidates.push({ c, rfX });
            continue;
        }
        const dx = Number(c.d ?? d0);
        if (Number.isFinite(d0) && Number.isFinite(dx) && dx - d0 > 1.80) continue;
        const symX = mtgSymCorr(qFeat, rfX);
        if (symX > maxNonPackSym) maxNonPackSym = symX;
        scores.push({ ref: c.ref, sym: symX });
    }
    if (scores.length >= 2) {
        scores.sort((a, b) => b.sym - a.sym);
        const gap = scores[0].sym - scores[1].sym;
        if ((scores[0].sym >= 0.45 && gap <= 0.12) || (scores[0].ref !== cur && scores[0].sym >= 0.68)) {
            return true;
        }
    }
    // High-confidence rescue trigger for pack-injected same-art / OCR siblings (e.g. Counterspell DMR #45,
    // Hidden Nursery LCI #276) when the hash top-N symbols do not match the scan.
    for (const { c, rfX } of packCandidates) {
        const symX = mtgSymCorr(qFeat, rfX);
        if (c.ocrMatchedPack && symX >= 0.68 && symX - sym0 >= 0.12) return true;
        if (c.sameClusterPack && sym0 < 0.70 && maxNonPackSym < 0.78 && symX >= 0.80 && symX - sym0 >= 0.20) return true;
    }
    return false;
}

/**
 * Hi-res 600x840 + _400w MTG expansion symbol tie-breaker for closely-shaped oval symbols
 * (and split-card top-half symbols), plus strict pack-sibling rescue when lead symbol mismatches.
 */
export function decideMtgSymHiRes(scanHi, pool, refHiMap, details = {}, qFeat = null, refFeats = null) {
    if (!scanHi || !Array.isArray(pool) || pool.length < 2 || !refHiMap) return null;
    const qL = lumaPlaneHi(scanHi);
    if (!qL) return null;
    const cur = pool[0].ref;
    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';
    if (!isPlainReprintName(curName) && !isCrossSetReprintName(curName)) return null;
    const curNoSym = MTG_NOSYM_SET_RE.test(String(curGroup).trim());
    const isBasicLand = MTG_BASIC_LAND_NAME_RE.test(String(curName).trim());
    const isSplit = curName.includes('//');
    const getHi = (ref) => (refHiMap instanceof Map ? refHiMap.get(ref) : refHiMap[ref]);
    const r0L = lumaPlaneHi(getHi(cur));
    if (!r0L) return null;
    const s0 = mtgSymCorrHiRes(qL, r0L, isSplit);
    const d0 = Number(pool[0]?.d ?? 0);
    const rf0 = (qFeat && refFeats) ? refFeats.get(cur) : null;
    const sym0_200 = (qFeat && rf0) ? mtgSymCorr(qFeat, rf0) : null;
    let best = null;
    let second = s0;
    let maxNonPackHi = s0;
    let maxNonPack200 = sym0_200 ?? -2;
    let bestPack = null;
    let secondPack = s0;
    for (const c of pool.slice(1)) {
        const isPack = Boolean(c.fromPack || c.packInjected);
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) continue;
        if (curNoSym && MTG_NOSYM_SET_RE.test(String(cGroup).trim())) continue;
        if (STAGE4B_STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
        if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) continue;
        const rXL = lumaPlaneHi(getHi(c.ref));
        if (!rXL) continue;
        const dx = Number(c.d ?? d0);
        if (isPack) {
            if (isBasicLand || (!c.ocrMatchedPack && !c.sameClusterPack)) continue;
            if (c.hasRealD && Number.isFinite(d0) && Number.isFinite(dx) && dx - d0 > (c.ocrMatchedPack ? 4.5 : 2.5)) continue;
            const sX = mtgSymCorrHiRes(qL, rXL, isSplit);
            const rfX = (qFeat && refFeats) ? refFeats.get(c.ref) : null;
            const s200 = (qFeat && rfX) ? mtgSymCorr(qFeat, rfX) : null;
            if (!bestPack || sX > bestPack.sym) {
                if (bestPack && bestPack.sym > secondPack) secondPack = bestPack.sym;
                bestPack = { ref: c.ref, sym: sX, sym200: s200, d: dx, ocrMatchedPack: Boolean(c.ocrMatchedPack) };
            } else if (sX > secondPack) {
                secondPack = sX;
            }
            continue;
        }
        if (Number.isFinite(d0) && Number.isFinite(dx) && dx - d0 > 1.80) continue;
        const sX = mtgSymCorrHiRes(qL, rXL, isSplit);
        if (sX > maxNonPackHi) maxNonPackHi = sX;
        if (qFeat && refFeats) {
            const rfX = refFeats.get(c.ref);
            if (rfX) {
                const s200 = mtgSymCorr(qFeat, rfX);
                if (s200 > maxNonPack200) maxNonPack200 = s200;
            }
        }
        if (!best || sX > best.sym) {
            if (best && best.sym > second) second = best.sym;
            best = { ref: c.ref, sym: sX, d: dx };
        } else if (sX > second) {
            second = sX;
        }
    }
    if (best) {
        const gain = best.sym - s0;
        const margin = best.sym - second;
        if (best.sym >= 0.78 && margin >= 0.02 && gain >= 0.04) {
            return { sc: Math.max(0.15, gain), ref: best.ref, stage: 'mtg_sym_corner', sub: 'hires' };
        }
    }
    // Strict pack-sibling rescue: fires only when no regular hash candidate won above.
    if (bestPack) {
        const rivalHi = Math.max(secondPack, maxNonPackHi);
        const gain = bestPack.sym - s0;
        const margin = bestPack.sym - rivalHi;
        const ocrRescue = bestPack.ocrMatchedPack && bestPack.sym >= 0.78 && gain >= 0.20 && margin >= 0.05;
        const leadMismatchOk = (sym0_200 == null || (sym0_200 < 0.70 && maxNonPack200 < 0.78)) && s0 < 0.60 && maxNonPackHi < 0.74;
        const sym200Ok = bestPack.sym200 == null || bestPack.sym200 >= 0.82;
        const clusterRescue = leadMismatchOk && sym200Ok && bestPack.sym >= 0.82 && gain >= 0.25 && margin >= 0.08;
        if (ocrRescue || clusterRescue) {
            return { sc: Math.max(0.15, gain), ref: bestPack.ref, stage: 'mtg_sym_corner', sub: 'hires_pack' };
        }
    }
    return null;
}

/**
 * A non-pack reprint whose ±8 type-bar window missed the glyph on both photos.
 * Oval ties stay in `hasMtgSymTie200` (best 200px >= 0.45, gap <= 0.12, distance <= 1.5).
 * This gate is the opposite: both 200px scores under 0.45, glyphs actually differ
 * (`rrSym >= 0.25`), and the hash candidate is within 2.5 bits.
 */
function mtgMissedWindowCand(qFeat, rf0, c, d0, curName, curGroup, details, refFeats) {
    if (!c || c.fromPack || c.packInjected) return null;
    const cName = details[c.ref]?.name || c.tuple?.[1] || '';
    const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
    if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) return null;
    if (STAGE4B_STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) return null;
    if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) return null;
    const dx = Number(c.d ?? d0);
    if (!Number.isFinite(d0) || !Number.isFinite(dx) || dx - d0 > 2.5) return null;
    const rfX = refFeats.get(c.ref);
    if (!rfX?.mtgSym || !rf0?.mtgSym || !rfX?.rgba) return null;
    const symX = mtgSymCorr(qFeat, rfX);
    if (!(symX < 0.45)) return null;
    const rrSym = l2Dist(rf0.mtgSym, rfX.mtgSym);
    if (!(rrSym >= 0.25)) return null;
    return { rfX, dx, symX, rrSym };
}

function mtgMissedWindowLead(qFeat, pool, refFeats, details) {
    if (!qFeat?.rgba || !Array.isArray(pool) || pool.length < 2 || !refFeats) return null;
    const cur = pool[0].ref;
    const rf0 = refFeats.get(cur);
    if (!rf0?.rgba || !rf0?.mtgSym) return null;
    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';
    if (!isPlainReprintName(curName) && !isCrossSetReprintName(curName)) return null;
    const sym0 = mtgSymCorr(qFeat, rf0);
    if (!(sym0 < 0.45)) return null;
    const d0 = Number(pool[0]?.d ?? 0);
    return { cur, rf0, curName, curGroup, sym0, d0 };
}

/** True when a missed-window pair exists. Does not load hi-res and does not touch the oval tie. */
export function hasMtgSymMissedWindow(qFeat, pool, refFeats, details = {}) {
    const lead = mtgMissedWindowLead(qFeat, pool, refFeats, details);
    if (!lead) return false;
    for (const c of pool.slice(1)) {
        if (mtgMissedWindowCand(qFeat, lead.rf0, c, lead.d0, lead.curName, lead.curGroup, details, refFeats)) return true;
    }
    return false;
}

/**
 * Hi-res ±30 search for a frame shift the 200px window missed.
 * Accept only the clear-glyph bar (0.84 / 0.12 / 0.06). The oval bar
 * (0.78 / 0.04 / 0.02) and the 1.5 distance cap stay in `decideMtgSymHiRes`.
 */
export function decideMtgSymHiResMissedWindow(scanHi, pool, refHiMap, details = {}, qFeat = null, refFeats = null) {
    const lead = mtgMissedWindowLead(qFeat, pool, refFeats, details);
    if (!lead || !scanHi || !refHiMap) return null;
    const qL = lumaPlaneHi(scanHi);
    if (!qL) return null;
    const isSplit = lead.curName.includes('//');
    const getHi = (ref) => (refHiMap instanceof Map ? refHiMap.get(ref) : refHiMap[ref]);
    const r0L = lumaPlaneHi(getHi(lead.cur));
    if (!r0L) return null;
    const s0 = mtgSymCorrHiRes(qL, r0L, isSplit);
    let best = null;
    let second = s0;
    for (const c of pool.slice(1)) {
        const row = mtgMissedWindowCand(qFeat, lead.rf0, c, lead.d0, lead.curName, lead.curGroup, details, refFeats);
        if (!row) continue;
        const rXL = lumaPlaneHi(getHi(c.ref));
        if (!rXL) continue;
        const sX = mtgSymCorrHiRes(qL, rXL, isSplit);
        if (!best || sX > best.sym) {
            if (best && best.sym > second) second = best.sym;
            best = { ref: c.ref, sym: sX, d: row.dx };
        } else if (sX > second) {
            second = sX;
        }
    }
    if (!best) return null;
    const gain = best.sym - s0;
    const margin = best.sym - second;
    if (best.sym >= 0.84 && gain >= 0.12 && margin >= 0.06) {
        return { sc: gain, ref: best.ref, stage: 'mtg_sym_corner', sub: 'hires_miss' };
    }
    return null;
}

/**
 * Stage 4b: MTG Set Symbol + Collector Corner combined subhash tiebreak for same-art cross-set MTG reprints.
 */
export function decideMtgSymCornerStage4b(qFeat, pool, refFeats, details = {}, hiRes = null) {
    if (!qFeat?.mtgSym || !Array.isArray(pool) || pool.length < 2) return null;
    const cur = pool[0].ref;
    const rf0 = refFeats.get(cur);
    if (!rf0?.mtgSym) return null;
    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';

    const STAMP_OR_LIST_RE = STAGE4B_STAMP_OR_LIST_RE;
    const d0 = Number(pool[0]?.d ?? 0);
    const leadPlain = isPlainReprintName(curName);
    // Frame treatments (Borderless, Extended Art, …) join the tiebreak only when a
    // candidate is close. A distant plain reprint must not pull a Borderless lead.
    if (!leadPlain && !isCrossSetReprintName(curName)) return null;
    let bestSym = null;
    const dSym0 = l2Dist(qFeat.mtgSym, rf0.mtgSym);
    const symCorr0 = mtgSymCorr(qFeat, rf0);
    // A clear expansion-symbol match outranks the corner vote. The corner of a
    // wrong core-set reprint was outscoring the symbol (Fling M11 vs M12).
    let symBest = null;
    let symSecond = -2;
    for (const c of pool.slice(1)) {
        if (c.fromPack || c.packInjected) continue;
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) continue;
        if (STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
        if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) continue;
        const rfX = refFeats.get(c.ref);
        if (!rfX) continue;
        const symCorrX = mtgSymCorr(qFeat, rfX);
        if (!symBest || symCorrX > symBest.sym) {
            symSecond = symBest ? symBest.sym : -2;
            symBest = { sym: symCorrX, ref: c.ref, d: Number(c.d) };
        } else if (symCorrX > symSecond) symSecond = symCorrX;
    }
    if (symBest) {
        const gain = symBest.sym - symCorr0;
        const margin = symBest.sym - symSecond;
        const d0 = Number(pool[0]?.d);
        const dGap = (Number.isFinite(d0) && Number.isFinite(symBest.d)) ? (symBest.d - d0) : 0;
        const tied200 = Math.max(symBest.sym, symCorr0) >= 0.45
            && (Math.abs(symBest.sym - symSecond) <= 0.12 || Math.abs(symBest.sym - symCorr0) <= 0.12);
        if (tied200 && hiRes?.scan && hiRes?.refs) {
            const hiDec = decideMtgSymHiRes(hiRes.scan, pool, hiRes.refs, details, qFeat, refFeats);
            if (hiDec) return hiDec;
        }
        // 0.84 is a real glyph (M12/9ED/M14 land at 0.90+). Blank white-border
        // windows top out near 0.80 and must not win on that.
        const clear = (((dGap < 0.45 || (dGap <= 0.55 && symBest.sym >= 0.84))
            && ((symBest.sym >= 0.84 && gain >= 0.12 && margin >= 0.06)
                || (symBest.sym >= 0.62 && gain >= 0.25 && margin >= 0.15)))
            || (dGap <= 1.6 && symBest.sym >= 0.80 && gain >= 0.28 && margin >= 0.12)
            || (dGap <= 1.6 && symBest.sym >= 0.84 && gain >= 0.22 && margin >= 0.15));
        if (clear) return { sc: gain, ref: symBest.ref, stage: 'mtg_sym_corner' };
    }
    for (const c of pool.slice(1)) {
        // Pack-injected Swamp/Negate/Counterspell printings share the lead's hash distance,
        // so a loose symbol score picks one of the 20 extras. The hash top 5 already holds
        // the committed printing on this set.
        if (c.fromPack || c.packInjected) continue;
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        const dxEarly = Number(c.d ?? d0);
        const dGap = dxEarly - d0;
        if (!leadPlain && dGap > 1.2) continue;
        const cOk = isPlainReprintName(cName) || (dGap <= 1.2 && isCrossSetReprintName(cName));
        if (!cOk || (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName))) continue;
        if (STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
        const rfX = refFeats.get(c.ref);
        if (!rfX?.mtgSym) continue;
        const symCorrX = mtgSymCorr(qFeat, rfX);
        const symCorrGain = symCorrX - symCorr0;
        // Every pass-2 route requires symCorrGain >= 0.05; skip l2Dist + cornerVote when impossible.
        if (!(symCorrGain >= 0.05)) continue;
        const dx = dxEarly;
        const dxMinusD0 = dx - d0;
        const dSymX = l2Dist(qFeat.mtgSym, rfX.mtgSym);
        const rrSym = l2Dist(rf0.mtgSym, rfX.mtgSym);
        const symGain = dSym0 - dSymX;
        const dGain = (Number.isFinite(d0) && Number.isFinite(dx)) ? (d0 - dx) : 0;
        const decisiveSym = (symCorrX >= 0.78 && symCorrGain >= 0.30 && dxMinusD0 <= 1.0)
            || (symCorrX >= 0.80 && symCorrGain >= 0.28 && dxMinusD0 <= 1.6);
        const canOverwhelm = symCorrX >= 0.84 && symCorrGain >= 0.25;
        const canStrongFoot = symCorrX >= 0.72 && symCorrGain >= 0.12 && dxMinusD0 <= 1.0;
        if (dxMinusD0 >= 0.45 && !canOverwhelm && !canStrongFoot && !decisiveSym) continue;
        const canStrongNonCorner = symCorrX >= 0.78 && symCorrGain >= 0.30;
        const canStrongAny = canOverwhelm || canStrongFoot || canStrongNonCorner
            || (symCorrX >= 0.78 && symCorrGain >= 0.09)
            || (symCorrX >= 0.72 && symCorrGain >= 0.12)
            || (symCorrX >= 0.90 && symCorrGain >= 0.06);
        const canCombined = rrSym >= 0.35 && symGain >= 0.22 && symCorrGain >= 0.05;
        if (!canStrongAny && !canCombined) continue;
        const cv = cornerVote(qFeat, rf0, rfX);
        const overwhelmingSymCorner = canOverwhelm && cv.v >= 0.14 && cv.frac >= 0.55 && (cv.fitB - cv.fitA) >= 0.15;
        const strongSymWithFoot = (symCorrX >= 0.72 && symCorrGain >= 0.20 && cv.v >= 0.04 && dxMinusD0 <= 1.0)
            || (canStrongFoot && cv.v >= 0.04);
        if (dxMinusD0 >= 0.45 && !overwhelmingSymCorner && !strongSymWithFoot && !decisiveSym) continue;
        // Pre-M15 bottom-left corners (illustrator + copyright) barely differ between sets and read dark, so a
        // decisive symbol match stands without the corner vote.
        const strongAlignedSym = overwhelmingSymCorner
            || strongSymWithFoot
            || canStrongNonCorner
            || (symCorrX >= 0.78 && symCorrGain >= 0.09 && (cv.v >= -0.05 || dGain >= 0.30))
            || (symCorrX >= 0.72 && symCorrGain >= 0.12 && cv.v >= 0.04 && cv.frac >= 0.50)
            || (symCorrX >= 0.90 && symCorrGain >= 0.06 && cv.v >= 0.30 && (cv.fitB - cv.fitA) >= 0.08);
        const combinedSymCorner = canCombined && cv.v >= 0.08 && cv.frac >= 0.52 && (cv.fitB - cv.fitA) >= 0.01;
        if (strongAlignedSym || combinedSymCorner) {
            const sc = overwhelmingSymCorner
                ? 2.0 + symCorrGain
                : Math.max(symGain + cv.v, symCorrGain * 1.2 + Math.max(0, cv.v) + Math.max(0, dGain) * 0.4);
            if (!bestSym || sc > bestSym.sc) bestSym = { sc, ref: c.ref, stage: 'mtg_sym_corner' };
        }
    }
    if (bestSym) return bestSym;

    // The strict corner gate stays dark on pre-M15 frames. Among the hash top 5 only,
    // a set-symbol gain plus the type-line/footer bands and the text box is enough.
    // Measured on the 7-day Magic controls: a rival almost never wins the symbol and
    // those bands together, while the committed printing does.
    let bestRow = null;
    let secondRow = -Infinity;
    for (const c of pool.slice(1)) {
        if (c.fromPack || c.packInjected) continue;
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) continue;
        if (STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
        if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) continue;
        const rfX = refFeats.get(c.ref);
        if (!rfX?.mtgSym) continue;
        // Exact Boolean necessary-condition gate BEFORE triggering lazy .dg getters, cornerVote, dgVote, or subhashDist!
        const symCorrX = mtgSymCorr(qFeat, rfX);
        const symCorrGain = symCorrX - symCorr0;
        const rrSym = l2Dist(rf0.mtgSym, rfX.mtgSym);
        const dCand = Number(c.d ?? d0);
        const canOval = symCorrX >= 0.68 && symCorrGain >= 0.03
            && (Number.isFinite(d0) && Number.isFinite(dCand) ? (dCand - d0) <= 1.6 : true);
        const canOrdinary = !(symCorrX < 0.55 || symCorrGain < 0.08 || rrSym < 0.25);
        if (!canOval && !canOrdinary) continue;
        if (!rfX.dg || !qFeat.dg || !rf0.dg) continue;
        const cv = cornerVote(qFeat, rf0, rfX);
        if (cv.v < -0.20) continue;
        const foot = dgVote(qFeat.dg, rf0.dg, rfX.dg, 15, [[0.915, 0.99]]);
        const idb = dgVote(qFeat.dg, rf0.dg, rfX.dg, 15, [[0.52, 0.62], [0.915, 0.99]]);
        if (idb.v3 < 0.05) continue;
        const textM = (subhashDist(qFeat.bht, rf0.bht) - subhashDist(qFeat.bht, rfX.bht))
            + (subhashDist(qFeat.inkt, rf0.inkt) - subhashDist(qFeat.inkt, rfX.inkt));
        if (textM < 0.04) continue;
        // Core-set oval ties (e.g. M14 vs M15) have a smaller 200px symbol gap (0.03..0.07)
        // when hi-res is unavailable, but M15's new frame/font drives huge footer + text-box separation.
        const ovalFrameWin = canOval && foot.v3 >= 0.18 && idb.v3 >= 0.22 && textM >= 0.65;
        if (!ovalFrameWin && !canOrdinary) continue;
        if (!(cv.v >= 0.06 || foot.v3 >= 0.10 || textM >= 0.06)) continue;
        const sc = Math.max(0.20, symCorrGain + 0.5 * Math.max(0, foot.v3) + 0.45 * textM + 0.35 * Math.max(0, idb.v3));
        if (!bestRow || sc > bestRow.sc) {
            secondRow = bestRow ? bestRow.sc : -Infinity;
            bestRow = { sc, ref: c.ref, stage: 'mtg_sym_corner' };
        } else if (sc > secondRow) {
            secondRow = sc;
        }
    }
    if (bestRow && bestRow.sc - secondRow >= 0.04) return bestRow;

    // Strict pack-sibling rescue: runs only when no regular hash candidate won Stage 4b.
    // Handles Counterspell (DMR #45 outside top-4) and Hidden Nursery (LCI #276 pack-injected)
    // without letting 20 unrelated pack printings steal a settled lead.
    if (!MTG_BASIC_LAND_NAME_RE.test(String(curName).trim())) {
        if (hiRes?.scan && hiRes?.refs) {
            const hiDec = decideMtgSymHiRes(hiRes.scan, pool, hiRes.refs, details, qFeat, refFeats);
            if (hiDec) return hiDec;
        }
        const maxNonPackSym = symBest ? Math.max(symCorr0, symBest.sym) : symCorr0;
        let packBest = null;
        let packSecond = maxNonPackSym;
        for (const c of pool.slice(1)) {
            if (!c.fromPack && !c.packInjected) continue;
            if (!c.ocrMatchedPack && !c.sameClusterPack) continue;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            if (cGroup && curGroup && cGroup === curGroup && isStage4bRetroName(cName) === isStage4bRetroName(curName)) continue;
            if (STAMP_OR_LIST_RE.test(`${cName} ${cGroup}`)) continue;
            if (!isPlainReprintName(cName) && !isCrossSetReprintName(cName)) continue;
            const dx = Number(c.d ?? d0);
            if (c.hasRealD && Number.isFinite(d0) && Number.isFinite(dx) && dx - d0 > (c.ocrMatchedPack ? 4.5 : 2.5)) continue;
            const rfX = refFeats.get(c.ref);
            if (!rfX) continue;
            const symCorrX = mtgSymCorr(qFeat, rfX);
            if (!packBest || symCorrX > packBest.sym) {
                if (packBest && packBest.sym > packSecond) packSecond = packBest.sym;
                packBest = { sym: symCorrX, ref: c.ref, ocrMatchedPack: Boolean(c.ocrMatchedPack) };
            } else if (symCorrX > packSecond) {
                packSecond = symCorrX;
            }
        }
        if (packBest) {
            const gain = packBest.sym - symCorr0;
            const margin = packBest.sym - packSecond;
            const ocrRescue = packBest.ocrMatchedPack && packBest.sym >= 0.78 && gain >= 0.18 && margin >= 0.05;
            const clusterRescue = symCorr0 < 0.70 && maxNonPackSym < 0.78
                && packBest.sym >= 0.88 && gain >= 0.25 && margin >= 0.12;
            if (ocrRescue || clusterRescue) {
                return { sc: gain, ref: packBest.ref, stage: 'mtg_sym_corner', sub: 'pack_rescue' };
            }
        }
    }
    return null;
}
