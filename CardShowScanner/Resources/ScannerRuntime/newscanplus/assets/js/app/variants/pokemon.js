/**
 * variants/pokemon.js — Dedicated single-image variant & sibling detection for Pokemon (tcgp:3).
 *
 * Handles when scanning on 'Any' printing preference:
 *  1. WOTC 1st Edition / 1st Edition Holofoil vs Unlimited / Unlimited Holofoil:
 *     - Creature lower-left art stamp patch (0.035..0.115, 0.515..0.590) with 8-connected
 *       component shape test, top-right art-frame leak rejection, and local patch clip guard.
 *     - WOTC Trainer bottom-left stamp patch (0.145..0.245, 0.875..0.922).
 *     - Reference-guided Unlimited flip: when the CDN reference image has the 1st Edition stamp
 *       (Jungle, Fossil, Team Rocket, Gym Heroes/Challenge, Neo Genesis/Discovery) and the scan
 *       patch is clean (`blob <= 0.025`), switches to Unlimited / Unlimited Holofoil.
 *  2. WOTC Holo Rare vs Non-Holo Rare sibling detection (Jungle / Fossil / Team Rocket / Base Set 2).
 *  3. Modern Reverse Holofoil vs Holofoil vs Normal detection using reference-aligned flat-pixel
 *     body/art luma variance and high-frequency foil pattern excess.
 *  4. Same-set Pattern / Stamped sibling switching (e.g. ME: Ascended Heroes / SV Poke Ball,
 *     Love Ball, Friend Ball, Dusk Ball, Quick Ball, Energy Symbol Pattern vs Base Normal).
 */

import {
    toWorkSurface,
    alignReference,
    zoneFlatFoilMetrics,
    rainbowSweep,
    findVariant,
    baseCardName,
    dgVote,
    stampRegionVote,
} from './common.js';
import { numbersMatch } from '../../core/ocr/layouts.js';

export const GAME_KEY = 'tcgp:3';

export const CREATURE_STAMP_RECT = [0.035, 0.515, 0.115, 0.59];
export const TRAINER_STAMP_RECT = [0.145, 0.875, 0.245, 0.922];
export const BODY_ZONE = [0.10, 0.56, 0.90, 0.86];
export const ART_ZONE = [0.12, 0.12, 0.88, 0.46];
export const STAMP_TOT_ART = [[0.46, 0.62]];
// Play! Pokemon Prize Pack logo: the boxed Poke Ball at the art's lower-right corner, [x0, y0, x1, y1] of the card.
export const PRIZE_PACK_LOGO_RECT = [0.78, 0.365, 0.97, 0.51];
const PRIZE_PACK_LEFT_LOGO_RECT = [0.05, 0.36, 0.25, 0.50];
// Basic Energy prize-pack stamp sits in the bottom-right corner, Special Energy sits mid-right below the banner.
export const PRIZE_PACK_ENERGY_LOGO_RECT = [0.78, 0.785, 0.98, 0.94];
export const PRIZE_PACK_SPECIAL_ENERGY_RECT = [0.78, 0.54, 0.98, 0.66];
// The Prize Pack ref only carries a logo (Series 3+) when it decorrelates from the plain ref inside the box.
export const PRIZE_PACK_REF_NCC_MAX = 0.6;
export const PRIZE_PACK_LOGO_MARGIN = 0.15;
// The winning ref must also match the scan box outright (an uncropped / tilted photo correlates with neither).
export const PRIZE_PACK_PRESENT_MIN = 0.5;
const PRIZE_PACK_RE = /\bprize pack\b/i;

const WOTC_1ST_SETS = new Set([
    'Base Set',
    'Jungle',
    'Fossil',
    'Team Rocket',
    'Gym Heroes',
    'Gym Challenge',
    'Neo Genesis',
    'Neo Discovery',
    'Neo Revelation',
    'Neo Destiny',
]);

const PATTERN_MARKERS = [
    'Energy Symbol Pattern',
    'Poke Ball',
    'Love Ball',
    'Friend Ball',
    'Dusk Ball',
    'Quick Ball',
    'Master Ball',
    'Team Rocket',
];

/**
 * Inspect a stamp patch `rect = [rx0, ry0, rx1, ry1]` for a compact dark ink blob
 * (Pokemon "Edition 1" circle+T stamp) against a lighter border surround.
 */
export function stampBlob(surf, rect = CREATURE_STAMP_RECT, use8Conn = true) {
    if (!surf) return { blob: 0, shaped: false, borderTouch: 4, cx: 0.5, cy: 0.5, localClip: 1, surMean: 0 };
    const { W, H, L, R, G, Bl } = surf;
    const x0 = Math.max(0, Math.round(rect[0] * W));
    const y0 = Math.max(0, Math.round(rect[1] * H));
    const x1 = Math.min(W, Math.round(rect[2] * W));
    const y1 = Math.min(H, Math.round(rect[3] * H));
    const pw = x1 - x0;
    const ph = y1 - y0;
    if (pw < 4 || ph < 4) {
        return { blob: 0, shaped: false, borderTouch: 4, cx: 0.5, cy: 0.5, localClip: 1, surMean: 0 };
    }

    // Local clip inside the stamp patch only (glare in the art window must not veto the stamp patch)
    let clipCnt = 0;
    const totalPx = pw * ph;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            const i = row + x;
            if (R[i] >= 250 && G[i] >= 250 && Bl[i] >= 250) clipCnt++;
        }
    }
    const localClip = clipCnt / totalPx;

    // 2px border ring mean luma
    let surSum = 0;
    let surCnt = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            if (y - y0 < 2 || y1 - 1 - y < 2 || x - x0 < 2 || x1 - 1 - x < 2) {
                surSum += L[row + x];
                surCnt++;
            }
        }
    }
    const surMean = surCnt ? surSum / surCnt : 0;
    if (surMean < 55) {
        return { blob: 0, shaped: false, borderTouch: 4, cx: 0.5, cy: 0.5, localClip, surMean };
    }

    const cutoff = surMean * 0.78;
    const mask = new Uint8Array(pw * ph);
    let darkCnt = 0;
    for (let y = 0; y < ph; y++) {
        const row = (y0 + y) * W + x0;
        for (let x = 0; x < pw; x++) {
            if (L[row + x] < cutoff) {
                mask[y * pw + x] = 1;
                darkCnt++;
            }
        }
    }
    const blob = darkCnt / totalPx;
    if (!darkCnt) {
        return { blob: 0, shaped: false, borderTouch: 0, cx: 0.5, cy: 0.5, localClip, surMean };
    }

    const seen = new Uint8Array(pw * ph);
    const dirs = use8Conn
        ? [
              [-1, -1], [-1, 0], [-1, 1],
              [0, -1],           [0, 1],
              [1, -1],  [1, 0],  [1, 1],
          ]
        : [
              [-1, 0], [1, 0], [0, -1], [0, 1],
          ];

    let bestSize = 0;
    let bestTouch = 4;
    let bestCx = 0.5;
    let bestCy = 0.5;
    let bestTr = false;
    let touchesTop = false;

    for (let sy = 0; sy < ph; sy++) {
        for (let sx = 0; sx < pw; sx++) {
            const start = sy * pw + sx;
            if (!mask[start] || seen[start]) continue;
            seen[start] = 1;
            const q = [start];
            let sz = 0;
            let sumX = 0;
            let sumY = 0;
            let top = false;
            let bot = false;
            let left = false;
            let right = false;
            while (q.length) {
                const cur = q.pop();
                const cx = cur % pw;
                const cy = (cur - cx) / pw;
                sz++;
                sumX += cx;
                sumY += cy;
                if (cy === 0) top = true;
                if (cy === ph - 1) bot = true;
                if (cx === 0) left = true;
                if (cx === pw - 1) right = true;
                for (const [dy, dx] of dirs) {
                    const ny = cy + dy;
                    const nx = cx + dx;
                    if (ny < 0 || ny >= ph || nx < 0 || nx >= pw) continue;
                    const ni = ny * pw + nx;
                    if (mask[ni] && !seen[ni]) {
                        seen[ni] = 1;
                        q.push(ni);
                    }
                }
            }
            if (sz > bestSize) {
                bestSize = sz;
                bestTouch = (top ? 1 : 0) + (bot ? 1 : 0) + (left ? 1 : 0) + (right ? 1 : 0);
                bestCx = sumX / sz / pw;
                bestCy = sumY / sz / ph;
                bestTr = top && right;
                touchesTop = top;
            }
        }
    }

    const compFrac = bestSize / totalPx;
    // Compute bounding box aspect ratio and fill density for the largest component
    // Re-scan mask for bounding box of largest component
    let minX = pw, maxX = 0, minY = ph, maxY = 0;
    const seen2 = new Uint8Array(pw * ph);
    for (let sy = 0; sy < ph; sy++) {
        for (let sx = 0; sx < pw; sx++) {
            const start = sy * pw + sx;
            if (!mask[start] || seen2[start]) continue;
            seen2[start] = 1;
            const q = [start];
            let sz = 0;
            let lx0 = pw, lx1 = 0, ly0 = ph, ly1 = 0;
            while (q.length) {
                const cur = q.pop();
                const cx = cur % pw;
                const cy = (cur - cx) / pw;
                sz++;
                if (cx < lx0) lx0 = cx;
                if (cx > lx1) lx1 = cx;
                if (cy < ly0) ly0 = cy;
                if (cy > ly1) ly1 = cy;
                for (const [dy, dx] of dirs) {
                    const ny = cy + dy;
                    const nx = cx + dx;
                    if (ny < 0 || ny >= ph || nx < 0 || nx >= pw) continue;
                    const ni = ny * pw + nx;
                    if (mask[ni] && !seen2[ni]) {
                        seen2[ni] = 1;
                        q.push(ni);
                    }
                }
            }
            if (sz === bestSize) {
                minX = lx0;
                maxX = lx1;
                minY = ly0;
                maxY = ly1;
            }
        }
    }
    const bw = Math.max(1, maxX - minX + 1);
    const bh = Math.max(1, maxY - minY + 1);
    const aspect = Math.max(bw / bh, bh / bw);
    const fill = bestSize / (bw * bh);
    const topRightCorner = bestCx >= 0.72 && bestCy <= 0.28;

    const shaped =
        compFrac >= 0.025 &&
        compFrac <= 0.42 &&
        bestTouch <= 2 &&
        !bestTr &&
        !topRightCorner &&
        aspect <= 3.0 &&
        fill >= 0.18 &&
        bestCx >= 0.18 &&
        bestCx <= 0.82 &&
        bestCy >= 0.18 &&
        bestCy <= 0.82;

    return { blob, shaped, borderTouch: bestTouch, touchesTop, cx: bestCx, cy: bestCy, localClip, surMean, compFrac, aspect, fill };
}

/**
 * Evaluate Pokemon 1st Edition vs Unlimited stamp state on `scanSurf` (and optional `refSurf`).
 */
export function detectPokemonEdition(scanSurf, refSurf = null, meta = null) {
    let cScan = stampBlob(scanSurf, CREATURE_STAMP_RECT, true);
    const tScan = stampBlob(scanSurf, TRAINER_STAMP_RECT, false);
    let cRef = refSurf ? stampBlob(refSurf, CREATURE_STAMP_RECT, true) : null;
    const type = String(meta?.cardType || meta?.card_type || '').trim().replace(/^(?:unknown|n\/a)$/i, '');
    const trainer = typeof meta?.isTrainer === 'boolean' ? meta.isTrainer
        : type ? wotcCardKind({ card_type: type }) === 'trainer' : null;
    const strongCreature = cRef?.shaped && cRef.blob >= 0.18;
    // A displaced art-frame rule can cross the very top of the stamp window. Recheck the
    // same interior in both images, never crop away a real shaped component or glare.
    if (trainer !== true && strongCreature && cRef.localClip === 0 && cScan.localClip === 0
        && !cScan.shaped && cScan.touchesTop && cScan.cy < 0.15 && cScan.blob > cRef.blob * 0.55) {
        const inner = CREATURE_STAMP_RECT.slice();
        inner[1] += 2 / scanSurf.H;
        const scan = stampBlob(scanSurf, inner);
        const ref = stampBlob(refSurf, inner);
        if (ref.shaped && ref.blob >= 0.18 && !scan.shaped && scan.blob <= ref.blob * 0.55 && scan.surMean >= 75) {
            cScan = scan;
            cRef = ref;
        }
    }

    const refHas1st = Boolean(cRef && cRef.shaped && cRef.blob >= 0.08);
    const scanClean = cScan.localClip <= 0.04 && !cScan.shaped && cScan.surMean >= 75
        && (cScan.blob <= 0.035 || (refHas1st && cScan.blob <= cRef.blob * 0.55));

    const creature1st = cScan.localClip <= 0.08 && cScan.shaped && cScan.blob >= 0.025 && cScan.blob <= 0.45;
    const trainer1st =
        (trainer === true || (trainer == null && !(strongCreature && scanClean))) &&
        tScan.localClip <= 0.05 &&
        tScan.shaped &&
        tScan.blob >= 0.06 &&
        tScan.blob <= 0.42 &&
        tScan.compFrac >= 0.12 &&
        tScan.borderTouch <= 1 &&
        (cScan.blob < 0.08 || !cScan.shaped);

    if (creature1st || trainer1st) {
        return {
            edition: '1st Edition',
            confidence: creature1st ? Math.min(1, cScan.blob / 0.15) : Math.min(0.9, tScan.blob / 0.15),
            reason: creature1st ? 'creature_1st_stamp' : 'trainer_1st_stamp',
            metrics: { cScan, tScan, cRef },
        };
    }

    // Reference-guided Unlimited detection: when the CDN reference image has a visible 1st Edition
    // stamp (or simply when the scan's creature stamp patch is clean or unshaped compared to the ref stamp),
    // confirm Unlimited.
    if (scanClean && (refHas1st || cScan.blob <= 0.015)) {
        return {
            edition: 'Unlimited',
            confidence: refHas1st ? 0.95 : 0.82,
            reason: refHas1st ? 'ref_has_1st_stamp_scan_clean' : 'scan_patch_clean_unlimited',
            metrics: { cScan, tScan, cRef },
        };
    }

    return { edition: null, confidence: 0, reason: 'inconclusive_edition', metrics: { cScan, tScan, cRef } };
}

const SWSH_MAIN_ABBR_RE = /^(?:SWSH(?:0[1-9]|1[0-2])|SSH|RCL|DAA|VIV|BST|CRE|EVS|FST|BRS|ASR|LOR|SIT|CRZ|SHF|CPA|PGO)$/i;
const SWSH_MAIN_NAME_RE = /^(?:SWSH(?:0[1-9]|1[0-2]):|SWSH:\s*Crown Zenith\b|Shining Fates\b|Champion's Path\b|Pokemon GO\b)/i;
const SM_XY_MAIN_ABBR_RE = /^(?:SUM|GRI|BUS|SLG|CIN|UPR|FLI|CES|DRM|LOT|TEU|DET|UNB|UNM|HIF|CEC|XY|FLF|FFI|PHF|PRC|DCR|ROS|AOR|BKT|BKP|GEN|FCO|STS|EVO)$/i;
const SM_XY_MAIN_NAME_RE = /^(?:SM\b|Sun & Moon\b|Shining Legends\b|Dragon Majesty\b|Hidden Fates\b|Detective Pikachu\b|XY\b|Double Crisis\b|Generations\b)/i;
const BASIC_ENERGY_ONLY_RE = /^(?:Basic\s+)?(?:Grass|Fire|Water|Lightning|Psychic|Fighting|Darkness|Metal|Fairy)\s+Energy(?:\s*\(|$)/i;

function isSwshMainSet(setAbbr, setName) {
    return SWSH_MAIN_ABBR_RE.test(String(setAbbr || '').trim())
        || SWSH_MAIN_NAME_RE.test(String(setName || '').trim());
}

function isSmXyMainSet(setAbbr, setName) {
    return SM_XY_MAIN_ABBR_RE.test(String(setAbbr || '').trim())
        || SM_XY_MAIN_NAME_RE.test(String(setName || '').trim());
}

/**
 * Column-periodicity detector for SWSH-era (SWSH01..SWSH12, CRZ, SHF, CPA, PGO) Reverse Holofoils
 * in BODY_ZONE (200x280). Subtracts aligned reference luma, masks specular webcam LED glare (`L <= 225`,
 * residual clipped to `±30`), removes per-row flat mean (horizontal glare bands), high-passes the
 * column profile (radius 7 px), and measures both the ~25 px column repeat (`p in 22..27`) and the
 * 2-column alternating harmonic (`alt50` in lags 46..54) over full BODY_ZONE and the lower strip.
 */
function swshBandColumnMetrics(scanSurf, alignedRef, yFrac0, yFrac1, maskGlare = true) {
    const empty = { colStd: 0, pk25: 0, ac50: 0, contrast: 0, alt50: 0, altCt: 0, period: 25, flatCnt: 0 };
    if (!scanSurf || !alignedRef) return empty;
    const { W, H } = scanSurf;
    const x0 = Math.max(1, Math.round(BODY_ZONE[0] * W));
    const y0 = Math.max(1, Math.round(yFrac0 * H));
    const x1 = Math.min(W - 1, Math.round(BODY_ZONE[2] * W));
    const y1 = Math.min(H - 1, Math.round(yFrac1 * H));
    const bw = x1 - x0;
    const bh = y1 - y0;
    if (bw < 60 || bh < 20) return empty;

    const rL = alignedRef.L;
    const sL = scanSurf.L;
    const flat = new Uint8Array(bw * bh);
    const res = new Float32Array(bw * bh);
    let mean = 0;
    let cnt = 0;
    for (let y = 0; y < bh; y++) {
        const gy = y0 + y;
        for (let x = 0; x < bw; x++) {
            const gx = x0 + x;
            const i = gy * W + gx;
            if (maskGlare && sL[i] > 225) continue;
            const grad = Math.abs(rL[i + 1] - rL[i - 1]) * 0.5 + Math.abs(rL[i + W] - rL[i - W]) * 0.5;
            const d = sL[i] - rL[i];
            res[y * bw + x] = d;
            if (grad < 10) {
                flat[y * bw + x] = 1;
                mean += d;
                cnt++;
            }
        }
    }
    const minFlat = maskGlare ? 40 : 60;
    if (cnt < minFlat) return { ...empty, flatCnt: cnt };
    mean /= cnt;
    for (let i = 0; i < bw * bh; i++) res[i] -= mean;

    const rowMean = new Float32Array(bh);
    for (let y = 0; y < bh; y++) {
        let s = 0;
        let c = 0;
        for (let x = 0; x < bw; x++) {
            if (flat[y * bw + x]) { s += res[y * bw + x]; c++; }
        }
        rowMean[y] = c >= (maskGlare ? 4 : 8) ? s / c : 0;
    }

    const col = new Float32Array(bw);
    const colC = new Int32Array(bw);
    for (let y = 0; y < bh; y++) {
        for (let x = 0; x < bw; x++) {
            if (!flat[y * bw + x]) continue;
            let v = res[y * bw + x] - rowMean[y];
            if (maskGlare) v = Math.max(-30, Math.min(30, v));
            col[x] += v;
            colC[x]++;
        }
    }
    const minCol = maskGlare ? Math.max(4, Math.floor(bh * 0.12)) : 8;
    for (let x = 0; x < bw; x++) col[x] = colC[x] >= minCol ? col[x] / colC[x] : 0;

    const colHP = new Float32Array(bw);
    for (let x = 0; x < bw; x++) {
        if (colC[x] < minCol) continue;
        let s = 0;
        let c = 0;
        for (let dx = -7; dx <= 7; dx++) {
            const xx = x + dx;
            if (xx >= 0 && xx < bw && colC[xx] >= minCol) { s += col[xx]; c++; }
        }
        colHP[x] = col[x] - (c ? s / c : 0);
    }

    let colSq = 0;
    for (let x = 0; x < bw; x++) colSq += colHP[x] * colHP[x];
    const colStd = Math.sqrt(colSq / bw);

    const maxLag = Math.min(66, bw - 16);
    const acf = new Float32Array(68);
    for (let lag = 17; lag <= maxLag; lag++) {
        let dot = 0;
        let na = 0;
        let nb = 0;
        for (let x = 0; x + lag < bw; x++) {
            const a = colHP[x];
            const b = colHP[x + lag];
            dot += a * b;
            na += a * a;
            nb += b * b;
        }
        acf[lag] = dot / (Math.sqrt(na * nb) + 1e-6);
    }

    let bestP = 25;
    let bestPk = -Infinity;
    let bestAc2 = 0;
    let bestCt = -Infinity;
    for (let p = 22; p <= 27; p++) {
        const pk = acf[p];
        const side = Math.max(0, acf[p - 5], acf[p - 4], acf[p + 4], acf[p + 5]);
        const ac2 = Math.max(acf[2 * p - 1], acf[2 * p], acf[2 * p + 1]);
        const ct = pk - side;
        if (pk > bestPk) {
            bestP = p;
            bestPk = pk;
            bestAc2 = ac2;
            bestCt = ct;
        }
    }
    let alt50 = -Infinity;
    for (let lag = 46; lag <= 54 && lag <= maxLag; lag++) {
        if (acf[lag] > alt50) alt50 = acf[lag];
    }
    let altSide = 0;
    for (let lag = 32; lag <= 40 && lag <= maxLag; lag++) {
        if (acf[lag] > altSide) altSide = acf[lag];
    }
    for (let lag = 58; lag <= 66 && lag <= maxLag; lag++) {
        if (acf[lag] > altSide) altSide = acf[lag];
    }
    const altCt = Number.isFinite(alt50) ? alt50 - altSide : 0;
    return {
        colStd,
        pk25: bestPk,
        ac50: bestAc2,
        contrast: bestCt,
        alt50: Number.isFinite(alt50) ? alt50 : 0,
        altCt,
        period: bestP,
        flatCnt: cnt,
    };
}

export function swshBodyColumnMetrics(scanSurf, alignedRef) {
    const full = swshBandColumnMetrics(scanSurf, alignedRef, BODY_ZONE[1], BODY_ZONE[3], true);
    if (isSwshColReverseMetrics(full)) return { ...full, band: 'full' };
    const lower = swshBandColumnMetrics(scanSurf, alignedRef, 0.72, BODY_ZONE[3], true);
    if (isSwshColReverseMetrics(lower)) return { ...lower, band: 'lower' };
    const raw = swshBandColumnMetrics(scanSurf, alignedRef, BODY_ZONE[1], BODY_ZONE[3], false);
    if (isSwshColReverseMetrics(raw)) return { ...raw, band: 'raw' };
    return Math.max(lower.pk25, lower.alt50) > Math.max(full.pk25, full.alt50)
        ? { ...lower, band: 'lower' }
        : { ...full, band: 'full' };
}

export function isSwshColReverseMetrics(swshCol) {
    return Boolean(
        swshCol && (
            (swshCol.colStd >= 1.4 && swshCol.pk25 >= 0.38 && swshCol.ac50 >= 0.42 && swshCol.contrast >= 0.35) ||
            (swshCol.colStd >= 2.2 && swshCol.pk25 >= 0.48 && swshCol.contrast >= 0.45) ||
            (swshCol.colStd >= 3.5 && swshCol.pk25 >= 0.40 && swshCol.ac50 >= 0.25 && swshCol.contrast >= 0.40) ||
            (swshCol.colStd >= 1.8 && swshCol.alt50 >= 0.50 && swshCol.altCt >= 0.35)
        )
    );
}

/**
 * Periodic vertical-column seam comb for SWSH01-SWSH12/CRZ/SHF/CPA/PGO Reverse Holofoils.
 * Measures vertically averaged signed horizontal residual steps (`d(sL - rL)/dx`) across flat
 * body pixels (canceling noise and illumination domes), then scores a 5-6 tooth comb at period
 * `22.5..26.5 px` (200w) using the 4th-strongest tooth and trimmed tooth-to-trough ratio so
 * single Trainer divider lines or noisy flatbed scans cannot trigger.
 */
export function swshBodySeamComb(scanSurf, alignedRef) {
    const empty = { period: 0, t4: 0, tTrim: 0, ratio: 0, score: 0 };
    if (!scanSurf || !alignedRef) return empty;
    const { W, H } = scanSurf;
    const x0 = Math.max(1, Math.round(0.08 * W));
    const y0 = Math.max(1, Math.round(0.54 * H));
    const x1 = Math.min(W - 1, Math.round(0.92 * W));
    const y1 = Math.min(H - 1, Math.round(0.89 * H));
    const bw = x1 - x0;
    const bh = y1 - y0;
    if (bw < 60 || bh < 20) return empty;

    const sL = scanSurf.L;
    const rL = alignedRef.L;
    const gxSum = new Float32Array(bw);
    const gxC = new Int32Array(bw);
    for (let y = 0; y < bh; y++) {
        const sy = y0 + y;
        for (let x = 2; x < bw - 2; x++) {
            const sx = x0 + x;
            const si = sy * W + sx;
            if (sL[si] > 225) continue;
            const rgx = Math.abs(rL[si + 1] - rL[si - 1]) * 0.5;
            const rgy = Math.abs(rL[si + W] - rL[si - W]) * 0.5;
            if (rgx + rgy >= 10) continue;
            const dR = (sL[si + 1] - rL[si + 1]) - (sL[si - 1] - rL[si - 1]);
            gxSum[x] += Math.max(-25, Math.min(25, dR));
            gxC[x]++;
        }
    }
    const gx = new Float32Array(bw);
    const inner0 = 6;
    const inner1 = bw - 6;
    const valid = [];
    for (let x = inner0; x < inner1; x++) {
        if (gxC[x] >= 8) {
            const v = Math.abs(gxSum[x] / gxC[x]);
            gx[x] = v;
            valid.push(v);
        }
    }
    if (valid.length < 40) return empty;
    valid.sort((a, b) => a - b);
    const gMed = valid[Math.floor(valid.length * 0.5)];

    let bestScore = 0;
    let best = empty;
    for (let p = 22.5; p <= 26.5; p += 0.5) {
        for (let phi = inner0 + 1; phi < inner0 + p; phi += 1) {
            const teeth = [];
            const troughs = [];
            for (let x = phi; x < inner1 - 1; x += p) {
                const ix = Math.round(x);
                teeth.push(Math.max(gx[ix - 1], gx[ix], gx[ix + 1]));
                const tx = Math.round(x + p * 0.5);
                if (tx >= inner0 + 2 && tx <= inner1 - 3) {
                    troughs.push((gx[tx - 1] + gx[tx] + gx[tx + 1]) / 3);
                }
            }
            if (teeth.length < 5 || troughs.length < 4) continue;
            teeth.sort((a, b) => b - a);
            troughs.sort((a, b) => a - b);
            const t4 = teeth[3];
            const tTrim = (teeth[1] + teeth[2] + teeth[3] + teeth[4]) * 0.25;
            const trMed = troughs[Math.floor(troughs.length * 0.5)];
            const ratio = tTrim / Math.max(trMed, gMed * 0.7, 0.35);
            const score = t4 * Math.min(ratio, 8);
            if (score > bestScore) {
                bestScore = score;
                best = { period: p, t4, tTrim, ratio, score };
            }
        }
    }
    return best;
}

export function isSwshSeamCombReverse(seam) {
    return Boolean(
        seam && seam.t4 >= 2.95 && seam.tTrim >= 3.00 && seam.ratio >= 4.60 && seam.score >= 15.0
    );
}

/**
 * Evaluate Modern Reverse Holofoil vs Holofoil vs Normal on `scanSurf` against `refSurf`.
 */
export function detectPokemonFinish(scanSurf, refSurf, opts = null) {
    if (!scanSurf || !refSurf) {
        return { finish: null, isReverseHolo: false, isHoloArt: false, isSwshColReverse: false, metrics: null };
    }
    const aligned = alignReference(scanSurf, refSurf);
    const body = zoneFlatFoilMetrics(scanSurf, aligned, BODY_ZONE);
    const art = zoneFlatFoilMetrics(scanSurf, aligned, ART_ZONE);

    const bodyArtLumaRatio = body.lumaStd / (art.lumaStd + 1.0);
    const isSwsh = isSwshMainSet(opts?.setAbbr, opts?.setName);
    const swshCol = isSwsh ? swshBodyColumnMetrics(scanSurf, aligned) : null;
    const swshSeam = isSwsh && !isSwshColReverseMetrics(swshCol) ? swshBodySeamComb(scanSurf, aligned) : null;
    const isSwshColReverse = isSwshColReverseMetrics(swshCol) || isSwshSeamCombReverse(swshSeam);
    const isReverseHolo =
        (body.texExcess >= 7.5 && body.lumaStd >= 10.0) ||
        (body.lumaStd >= 18.0 && bodyArtLumaRatio >= 0.85) ||
        isSwshColReverse;
    const isHoloArt = art.lumaStd >= 14.0 || art.chromaP90 >= 26.0 || art.waveL >= 18.0;

    return {
        finish: isReverseHolo ? 'Reverse Holofoil' : isHoloArt ? 'Holofoil' : 'Normal',
        isReverseHolo,
        isHoloArt,
        isSwshColReverse,
        metrics: { body, art, bodyArtLumaRatio, swshCol, swshSeam },
    };
}

function hasPatternMarker(name) {
    const text = String(name || '');
    return PATTERN_MARKERS.some((m) => text.includes(m));
}

/**
 * Main entry point for Pokemon single-image variant & sibling resolution when on 'Any' scan.
 *
 * @param {object} params
 * @param {Uint8ClampedArray|Uint8Array} params.scanRgba - Cropped scan RGBA pixels
 * @param {number} [params.scanW=200]
 * @param {number} [params.scanH=280]
 * @param {object[]} params.candidates - Ranked candidate array (each `{ ref, name, set_name, variants, ... }`)
 * @param {Map<string,{rgba:Uint8Array,w:number,h:number}>|Record<string,{rgba:Uint8Array,w:number,h:number}>} [params.refImages]
 */
export function resolvePokemonVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    candidates = [],
    refImages = null,
    allowGenericSameRefFoil = true,
}) {
    if (!candidates.length) return null;
    const top = candidates[0];
    const vars = Array.isArray(top.variants) ? top.variants : [];
    const varLabels = new Set(vars.map((v) => v.label));
    // Fast bail-out before paying toWorkSurface when no Pokemon same-ref branch can fire.
    const canWotc = WOTC_1ST_SETS.has(top.set_name);
    const canEdition = varLabels.has('1st Edition') || varLabels.has('1st Edition Holofoil');
    const canSpecialPattern = vars.some((v) => /Pok[eé]\s*Ball|Master\s*Ball|Energy\s*Symbol|Cosmos/i.test(String(v.label || '')));
    const canSwsh = varLabels.has('Reverse Holofoil') && isSwshMainSet(top.abbr, top.set_name);
    const canGeneric = allowGenericSameRefFoil && varLabels.has('Reverse Holofoil');
    const canRainbow = varLabels.has('Normal') && (varLabels.has('Holofoil') || varLabels.has('Reverse Holofoil'));
    if (!canWotc && !canEdition && !canSpecialPattern && !canSwsh && !canGeneric && !canRainbow) {
        return null;
    }

    const scanSurf = toWorkSurface(scanRgba, scanW, scanH);
    if (!scanSurf) return null;

    const getRefSurf = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        if (!entry || !entry.rgba) return null;
        return toWorkSurface(entry.rgba, entry.w || 200, entry.h || 280);
    };

    const topRefSurf = getRefSurf(top.ref);

    // 1. Check WOTC Holo Rare vs Non-Holo Rare sibling first if top candidate is in a WOTC set
    const topBase = baseCardName(top.name);
    if (WOTC_1ST_SETS.has(top.set_name) && topRefSurf) {
        const wotcSib = candidates.slice(1).find((c) => {
            if (c.set_name !== top.set_name || baseCardName(c.name) !== topBase) return false;
            const tHolo = vars.some((v) => String(v.label).includes('Holofoil'));
            const cHolo = (c.variants || []).some((v) => String(v.label).includes('Holofoil'));
            return tHolo !== cHolo;
        });
        if (wotcSib) {
            const fin = detectPokemonFinish(scanSurf, topRefSurf);
            const tHolo = vars.some((v) => String(v.label).includes('Holofoil'));
            const sibSurf = getRefSurf(wotcSib.ref);
            let isHolo = fin.isHoloArt;
            if (sibSurf) {
                const sibFin = detectPokemonFinish(scanSurf, sibSurf);
                const holoArt = tHolo ? fin.metrics?.art : sibFin.metrics?.art;
                const nonArt = tHolo ? sibFin.metrics?.art : fin.metrics?.art;
                if (holoArt && nonArt && nonArt.lumaStd + 8 < holoArt.lumaStd && nonArt.waveL < 40 && nonArt.waveL + 15 < holoArt.waveL) {
                    isHolo = false;
                }
            }
            const topD = Number(top.d);
            const sibD = Number(wotcSib.d);
            if (!tHolo && Number.isFinite(topD) && Number.isFinite(sibD) && sibD - topD > 0.8) {
                isHolo = false;
            }
            const targetCand = isHolo === tHolo ? top : wotcSib;
            const targetRefSurf = getRefSurf(targetCand.ref) || topRefSurf;
            const ed = detectPokemonEdition(scanSurf, targetRefSurf, targetCand);
            const targetVars = targetCand.variants || [];
            let chosenVar = targetVars.find((v) => v.primary) || targetVars[0] || null;
            if (ed.edition === '1st Edition') {
                chosenVar =
                    findVariant(targetVars, (v) => String(v.label).startsWith('1st Edition')) || chosenVar;
            } else if (ed.edition === 'Unlimited') {
                chosenVar =
                    findVariant(targetVars, (v) => String(v.label).startsWith('Unlimited')) || chosenVar;
            }
            return {
                game: GAME_KEY,
                ref: targetCand.ref,
                variantId: chosenVar?.id ?? null,
                printing: chosenVar?.label ?? null,
                changedRef: targetCand.ref !== top.ref,
                reason: 'wotc_holo_sibling_and_edition',
                confidence: Math.max(ed.confidence, 0.85),
                metrics: { finish: fin.metrics, edition: ed.metrics },
            };
        }
    }

    // 2. Same-ref 1st Edition / Unlimited (including 1st Edition Holofoil vs Unlimited Holofoil)
    const has1stOption = vars.some((v) => String(v.label).startsWith('1st Edition'));
    const hasUnlOption = vars.some((v) => String(v.label).startsWith('Unlimited'));
    if (has1stOption && hasUnlOption) {
        const ed = detectPokemonEdition(scanSurf, topRefSurf, top);
        if (ed.edition === '1st Edition') {
            const v = findVariant(vars, (x) => String(x.label).startsWith('1st Edition'));
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: ed.reason,
                    confidence: ed.confidence,
                    metrics: ed.metrics,
                };
            }
        } else if (ed.edition === 'Unlimited') {
            const v = findVariant(vars, (x) => String(x.label).startsWith('Unlimited'));
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: ed.reason,
                    confidence: ed.confidence,
                    metrics: ed.metrics,
                };
            }
        }
    }

    // 3. Same-set Base <-> Pattern (Energy Symbol Pattern / Poke Ball / Love Ball / Friend Ball / Dusk Ball / Quick Ball / Team Rocket) sibling
    const patSibling = candidates.slice(1).find((c) => {
        if (c.set_name !== top.set_name || baseCardName(c.name) !== topBase) return false;
        return hasPatternMarker(c.name) !== hasPatternMarker(top.name);
    });
    if (patSibling && !(varLabels.has('Reverse Holofoil') && !hasPatternMarker(top.name))) {
        const topIsPat = hasPatternMarker(top.name);
        const baseCand = topIsPat ? patSibling : top;
        const patCand = topIsPat ? top : patSibling;
        const baseSurf = getRefSurf(baseCand.ref) || topRefSurf;
        if (baseSurf) {
            const aligned = alignReference(scanSurf, baseSurf);
            const fb = zoneFlatFoilMetrics(scanSurf, aligned, BODY_ZONE);
            const fa = zoneFlatFoilMetrics(scanSurf, aligned, ART_ZONE);
            const isPatFoil =
                (fb.texExcess >= 7.5 && fb.lumaStd >= 14.0) ||
                (fb.lumaStd >= 22.0 && fb.lumaStd / (fa.lumaStd + 1.0) >= 0.85);
            const target = isPatFoil ? patCand : baseCand;
            const targetVars = target.variants || [];
            const chosenVar =
                (isPatFoil
                    ? findVariant(targetVars, 'Reverse Holofoil') || findVariant(targetVars, 'Holofoil')
                    : findVariant(targetVars, 'Normal')) ||
                targetVars.find((v) => v.primary) ||
                targetVars[0] ||
                null;
            return {
                game: GAME_KEY,
                ref: target.ref,
                variantId: chosenVar?.id ?? null,
                printing: chosenVar?.label ?? null,
                changedRef: target.ref !== top.ref,
                reason: isPatFoil ? 'pattern_reverse_holo_sibling' : 'clean_base_normal_sibling',
                confidence: 0.88,
                metrics: { body: fb, art: fa },
            };
        }
    }

    // 4a. SWSH01-SWSH12 Reverse Holofoil column-periodicity & vertical seam-comb check (runs even when allowGenericSameRefFoil === false)
    if (varLabels.has('Reverse Holofoil') && topRefSurf && isSwshMainSet(top.abbr, top.set_name)) {
        const aligned = alignReference(scanSurf, topRefSurf);
        const swshCol = swshBodyColumnMetrics(scanSurf, aligned);
        const colHit = isSwshColReverseMetrics(swshCol);
        const swshSeam = colHit ? null : swshBodySeamComb(scanSurf, aligned);
        if (colHit || isSwshSeamCombReverse(swshSeam)) {
            const v = findVariant(vars, 'Reverse Holofoil');
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: colHit ? 'swsh_col_reverse_holo' : 'swsh_seam_reverse_holo',
                    confidence: 0.90,
                    metrics: colHit ? { swshCol } : { swshCol, swshSeam },
                };
            }
        }
    }

    // SM / XY era Reverse Holofoils print repeating metallic energy-type symbols across the
    // text box (high body texture, body luma excess over the matte art box, and metallic chroma)
    // while leaving the art window matte. Skip unnumbered Basic Energies (no text box).
    if (varLabels.has('Reverse Holofoil') && varLabels.has('Normal') && topRefSurf
        && isSmXyMainSet(top.abbr, top.set_name) && !BASIC_ENERGY_ONLY_RE.test(String(top.name || ''))) {
        const fin = detectPokemonFinish(scanSurf, topRefSurf, { setAbbr: top.abbr, setName: top.set_name });
        const b = fin?.metrics?.body;
        const a = fin?.metrics?.art;
        if (b && a && b.texExcess >= 7.5 && b.lumaStd >= 13.5 && (b.lumaStd - a.lumaStd) >= 3.5
            && b.chromaP90 >= 25 && b.chromaP90 <= 55) {
            const v = findVariant(vars, 'Reverse Holofoil');
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: 'sm_xy_reverse_holo',
                    confidence: 0.90,
                    metrics: fin.metrics,
                };
            }
        }
    }

    // Require a broad, stock-relative sweep in exactly one region. A 1st
    // Edition stamp or Prize Pack logo is not a finish marker.
    if (canRainbow && topRefSurf) {
        const body = rainbowSweep(scanSurf, topRefSurf, [[20, 160, 180, 240]]);
        const art = rainbowSweep(scanSurf, topRefSurf, [[30, 40, 170, 120]]);
        const v = body !== art && findVariant(vars, body ? 'Reverse Holofoil' : 'Holofoil');
        if (v) {
            return {
                game: GAME_KEY, ref: top.ref, variantId: v.id, printing: v.label,
                changedRef: false, reason: body ? 'pokemon_body_rainbow' : 'pokemon_art_rainbow',
                confidence: 0.94,
            };
        }
    }

    // 4b. Same-ref Modern Reverse Holofoil vs Normal / Holofoil
    if (allowGenericSameRefFoil && varLabels.has('Reverse Holofoil') && topRefSurf) {
        const fin = detectPokemonFinish(scanSurf, topRefSurf, { setAbbr: top.abbr, setName: top.set_name });
        if (fin.isReverseHolo) {
            const v = findVariant(vars, 'Reverse Holofoil');
            if (v) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: v.id,
                    printing: v.label,
                    changedRef: false,
                    reason: 'body_flat_reverse_holo',
                    confidence: 0.86,
                    metrics: fin.metrics,
                };
            }
        } else {
            const fallback =
                (varLabels.has('Normal') && findVariant(vars, 'Normal')) ||
                (varLabels.has('Holofoil') && findVariant(vars, 'Holofoil')) ||
                vars.find((v) => v.primary) ||
                vars[0];
            if (fallback) {
                return {
                    game: GAME_KEY,
                    ref: top.ref,
                    variantId: fallback.id,
                    printing: fallback.label,
                    changedRef: false,
                    reason: 'body_flat_non_reverse',
                    confidence: 0.82,
                    metrics: fin.metrics,
                };
            }
        }
    }

    return null;
}

/**
 * True when a Pokemon tuple belongs to a high-penalty promo group (`Miscellaneous Cards & Products`,
 * `Deck Exclusives`, `League & Championship Cards`, or Cosmos/Mirage Holo / Pokemon League outside Trick or Trade)
 * that should include same-number regular-set (`setPenalty === 0`) candidates in `candidatesFrom`.
 */
export function isPokemonFalsePosPromoGroup(tuple) {
    const group = tuple?.[4] || '';
    const name = tuple?.[1] || '';
    return /\b(?:miscellaneous cards|deck exclusives|blister exclusives|league & championship|professor program|wotc promo|battle academy|jumbo|southeast asia)\b/i.test(group)
        || (/\((?:cosmos?|mirage)\s+holo\)|\[w\s*stamped\]|what's your favorite stamp|pokemon league/i.test(name) && !/trick or trade/i.test(group));
}

/** Jumbo Deck Exclusives print `SWS252` for the Black Star Promo `SWSH252`. */
function pokeNumsMatch(a, b) {
    if (numbersMatch(a, b)) return true;
    const canon = (n) => String(n || '').trim().toUpperCase().replace(/^SWS(\d{3})$/, 'SWSH$1');
    const x = canon(a);
    const y = canon(b);
    return x !== '' && x === y;
}

function grayOf(rgba, n) {
    const g = new Float32Array(n);
    for (let i = 0; i < n; i++) g[i] = 0.299 * rgba[4 * i] + 0.587 * rgba[4 * i + 1] + 0.114 * rgba[4 * i + 2];
    return g;
}

function boxNcc(a, b, w, [x0, y0, x1, y1], dx, dy) {
    let sa = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) { sa += a[(y + dy) * w + x + dx]; sb += b[y * w + x]; n++; }
    }
    const ma = sa / n, mb = sb / n;
    let dot = 0, na = 0, nb = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const u = a[(y + dy) * w + x + dx] - ma, v = b[y * w + x] - mb;
            dot += u * v; na += u * u; nb += v * v;
        }
    }
    return dot / (Math.sqrt(na * nb) + 1e-6);
}

// English Basic Energy only. Never infer a type from an attack, a Special Energy or a pattern name.
export function pokemonBasicEnergyType(name) {
    return /^(?:Basic\s+)?(Grass|Fire|Water|Lightning|Psychic|Fighting|Darkness|Metal|Fairy)\s+Energy(?:$|\s+(?:-|\())/i
        .exec(String(name || '').trim())?.[1].toLowerCase() || '';
}

const validEnergyPixels = (rgba) => rgba?.length === 200 * 280 * 4;
const ENERGY_SYMBOL = [65, 100, 135, 172];

function energySymbolScore(scan, rgba) {
    if (!validEnergyPixels(rgba)) return -1;
    const ref = grayOf(rgba, 200 * 280);
    // Register on a sparse grid, verify the entire symbol at the winning translation.
    const [dx, dy] = wotcAlignRegionNcc(scan, ref, ENERGY_SYMBOL, 13, 3);
    return boxNcc(scan, ref, 200, ENERGY_SYMBOL, dx, dy);
}

/**
 * Compare 200x280 RGBA against allowed, same-era plain {ref, type, rgba} templates.
 * Returns {ref, type, sc, margin} or null. Distinct types compete, not multiple prints
 * of the same symbol. The caller must establish the era and check stamps separately.
 */
export function pokemonEnergySymbolChoice(scanRgba, templates) {
    if (!validEnergyPixels(scanRgba) || !Array.isArray(templates) || templates.length < 2) return null;
    const scan = grayOf(scanRgba, 200 * 280);
    const scores = new Map();
    for (const t of templates) {
        const type = pokemonBasicEnergyType(`${t?.type || ''} Energy`);
        if (!type || !t.ref || !validEnergyPixels(t.rgba)) continue;
        const sc = energySymbolScore(scan, t.rgba);
        if (!scores.has(type) || sc > scores.get(type).sc) scores.set(type, { ref: t.ref, type, sc });
    }
    const [best, second] = [...scores.values()].sort((a, b) => b.sc - a.sc);
    if (!second || best.sc < 0.90 || best.sc - second.sc < 0.20) return null;
    return { ...best, margin: best.sc - second.sc };
}

// Separable Gaussian, sigma 2, radius 8. All three measurement windows are inside the frame.
const ENERGY_GAUSS = (() => {
    const taps = Array.from({ length: 17 }, (_, i) => Math.exp(-((i - 8) ** 2) / 8));
    const sum = taps.reduce((a, b) => a + b, 0);
    return taps.map(v => v / sum);
})();

function energyTexture(g, x0, y0, x1, y1) {
    const w = x1 - x0, n = w * (y1 - y0);
    const rows = new Float32Array(w * (y1 - y0 + 16));
    let k = 0;
    for (let y = y0 - 8; y < y1 + 8; y++) {
        for (let x = x0; x < x1; x++) {
            const start = y * 200 + x - 8;
            let l = 0;
            for (let i = 0; i < 17; i++) l += ENERGY_GAUSS[i] * g[start + i];
            rows[k++] = l;
        }
    }
    let sum = 0, spikes = 0, clipped = 0;
    k = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++, k++) {
            let l = 0;
            for (let i = 0; i < 17; i++) l += ENERGY_GAUSS[i] * rows[k + i * w];
            const value = g[y * 200 + x], diff = Math.abs(value - l);
            sum += diff;
            if (diff > 12) spikes++;
            if (value < 16 || value > 244) clipped++;
        }
    }
    return { residual: sum / n, spikeFrac: spikes / n, clipped: clipped / n };
}

/** Absence evidence for a known BA22 / MEE stamped Energy, never an identity decision by itself. */
export function pokemonEnergyCornerAbsent(scanRgba, stampedRgba) {
    if (!validEnergyPixels(scanRgba) || !validEnergyPixels(stampedRgba)) return false;
    const scan = grayOf(scanRgba, 200 * 280);
    const corner = energyTexture(scan, 154, 215, 188, 244);
    if (corner.clipped > 0.02 || corner.residual >= 2.5) return false;
    // A blank, defocused or cropped frame isn't a clean corner. Require the footer below it.
    let edge = 0;
    for (let i = 250 * 200; i < 270 * 200; i += 200) {
        for (let x = 45; x < 155; x++) edge += Math.abs(scan[i + x] - scan[i + x + 200]);
    }
    return edge / 2200 > 6 && energyTexture(grayOf(stampedRgba, 200 * 280), 154, 215, 188, 244).residual > 5;
}

// When the hash leads on the wrong type, the stamped symbol must also lose the NCC vote.
function plainEnergyChoice(scanRgba, stamped, templates) {
    const same = templates.filter(t => t.type === stamped.type);
    if (same.length > 1) return null;
    if (templates.length === 1 && same.length) {
        const sc = energySymbolScore(grayOf(scanRgba, 200 * 280), same[0].rgba);
        return sc >= 0.90 ? { ref: same[0].ref, sc } : null;
    }
    const pick = pokemonEnergySymbolChoice(scanRgba, same.length ? templates : [...templates, stamped]);
    if (!pick || pick.ref === stamped.ref || templates.filter(t => t.type === pick.type).length !== 1) return null;
    return pick;
}

/** A blank BA22 collector field is legitimate. Only demote to one matching plain SWSH01 Energy. */
export function pokemonBaUnstampedEnergyChoice(scanRgba, pool, refFeats, details = {}) {
    const lead = pool?.[0];
    const name = c => details[c.ref]?.name || c.tuple?.[1] || '';
    const group = c => details[c.ref]?.group_name || c.tuple?.[4] || '';
    const number = c => details[c.ref]?.number || c.tuple?.[2] || '';
    if (!lead || !/^Battle Academy 2022$/i.test(group(lead)) || number(lead) || lead.ocr || !/\bstamped\b/i.test(name(lead))) return null;
    const type = pokemonBasicEnergyType(name(lead));
    if (!type || !pokemonEnergyCornerAbsent(scanRgba, refFeats.get(lead.ref)?.rgba)) return null;
    const plain = pool.filter(c => /^SWSH01:/i.test(group(c)) && !number(c) && /^(?:Basic )?\w+ Energy$/i.test(name(c)))
        .map(c => ({ ref: c.ref, type: pokemonBasicEnergyType(name(c)), rgba: refFeats.get(c.ref)?.rgba }));
    const vote = plainEnergyChoice(scanRgba, { ref: lead.ref, type, rgba: refFeats.get(lead.ref).rgba }, plain);
    return vote ? { ref: vote.ref, stage: 'ba_stamp', sc: vote.sc } : null;
}

// Area-sample only the footer of the native photo. A 200px scan cannot prove that digits are absent.
function dpFooter(scanHi) {
    const { width: w, height: h, data } = scanHi || {};
    if (!data || w < 400 || h < 560 || Math.abs(w / h - 400 / 560) > 0.045) return null;
    const ch = data.length / (w * h);
    if (ch !== 3 && ch !== 4) return null;
    const sx = w / 400, sy = h / 560;
    const strip = new Float32Array(40 * 400);
    for (let y = 506; y < 546; y++) {
        for (let x = 110; x < 368; x++) {
            let sum = 0;
            for (let j = Math.floor(y * sy); j < (y + 1) * sy; j++) {
                const wy = Math.min(j + 1, (y + 1) * sy) - Math.max(j, y * sy);
                for (let i = Math.floor(x * sx); i < (x + 1) * sx; i++) {
                    const wx = Math.min(i + 1, (x + 1) * sx) - Math.max(i, x * sx);
                    const o = (j * w + i) * ch;
                    sum += wx * wy * (0.299 * data[o] + 0.587 * data[o + 1] + 0.114 * data[o + 2]);
                }
            }
            strip[(y - 506) * 400 + x] = sum / (sx * sy);
        }
    }
    let line = 0, peak = 0;
    for (let i = 0; i < 20 * 400; i += 400) {
        const median = strip.slice(i + 290, i + 366).sort()[38];
        if (median > peak) { peak = median; line = i; }
    }
    if (peak < 140 || peak > 250) return null;
    // A black border, clipped glare or flat occlusion also has no horizontal edges.
    // The real number field retains a vertical gradient below the bright rule.
    let min = 255, max = 0;
    for (let y = 8; y <= 20; y++) {
        const o = line + y * 400;
        for (let x = 320; x < 368; x++) {
            min = Math.min(min, strip[o + x]);
            max = Math.max(max, strip[o + x]);
        }
    }
    if (min < 16 || max > 244 || max - min < 12) return null;
    const gradient = (x0, x1) => {
        let sum = 0;
        for (let y = 8; y <= 20; y++) {
            const o = line + y * 400;
            for (let x = x0 + 1; x < x1; x++) sum += Math.abs(strip[o + x] - strip[o + x - 1]);
        }
        return sum / (13 * (x1 - x0 - 1));
    };
    return { right: gradient(320, 368), copyright: gradient(110, 285) };
}

/**
 * Only for an English DP numbered Basic Energy vs its same-type 2007 Unnumbered D/P
 * Style Non-Holo twin. scanHi = trimmed native RGB(A); all other images are 200x280 RGBA.
 */
export function pokemonDpUnnumberedEnergyCheck(scanHi, scanRgba, numberedRgba, unnumberedRgba, ocrNumber = '') {
    if (String(ocrNumber || '').trim() || ![scanRgba, numberedRgba, unnumberedRgba].every(validEnergyPixels)) return false;
    const footer = dpFooter(scanHi);
    if (!footer || footer.right >= 3 || footer.copyright <= 4) return false;
    // The stock JPEGs are already registered. Express 200px horizontal gradients per 400px pixel.
    const stockGradient = g => {
        let sum = 0;
        for (let y = 264; y < 268; y++) {
            for (let i = y * 200 + 161; i < y * 200 + 184; i++) sum += Math.abs(g[i] - g[i - 1]);
        }
        return sum / (4 * 23 * 2);
    };
    const numbered = grayOf(numberedRgba, 200 * 280), plain = grayOf(unnumberedRgba, 200 * 280);
    if (stockGradient(numbered) <= 4.5 || stockGradient(plain) >= 3) return false;
    const scan = grayOf(scanRgba, 200 * 280);
    const art = [16, 40, 184, 140];
    return boxNcc(scan, numbered, 200, art, 0, 0) >= 0.90 && boxNcc(scan, plain, 200, art, 0, 0) >= 0.90
        && energySymbolScore(scan, numberedRgba) >= 0.90 && energySymbolScore(scan, unnumberedRgba) >= 0.90;
}

/**
 * English pack bridge for twins outside the top five. Pure with respect to the row:
 * load(tuple) -> 200x280 RGBA, loadHi() -> trimmed native scan. Call only for an
 * untouched tcgp:3 lead, then apply the usual distance, allow-mask and touch checks.
 * No lookup for unsupported eras, numbered BA cards or a conflicting OCR read.
 */
export async function pokemonBasicEnergyReprintChoice({ lead, scanRgba, refs, allow, ocrNumber, load, loadHi }) {
    const t = lead?.tuple;
    const type = pokemonBasicEnergyType(t?.[1]);
    if (!type || !refs?.length || !validEnergyPixels(scanRgba)) return null;
    const ocr = String(ocrNumber || lead.ocr || '').trim();
    const dp = t[4] === 'Diamond and Pearl' && /^1(?:2[3-9]|30)\/130$/.test(t[2]) && !ocr;
    const ba = t[4] === 'Battle Academy 2022' && !t[2] && !ocr && /\bstamped\b/i.test(t[1]);
    const mee = t[3] === 'MEE' && /^0*[1-8]$/.test(t[2]) && /\(30th Celebration\)$/i.test(t[1]);
    if (!dp && !ba && !mee) return null;
    const targets = refs.filter((r, i) => {
        if (allow && !allow[i]) return false;
        if (dp) return !r[2] && r[4] === 'League & Championship Cards'
            && r[1] === `${t[1]} (2007 Unnumbered D/P Style Non-Holo)`;
        if (ba) return !r[2] && /^SWSH01:/.test(r[4]) && /^\w+ Energy$/.test(r[1]) && pokemonBasicEnergyType(r[1]);
        return r[3] === 'MEE' && /^Basic \w+ Energy - 00[1-8]$/.test(r[1]) && (!ocr || pokeNumsMatch(ocr, r[2]));
    });
    if (!targets.length || (dp && targets.length !== 1) || targets.length > 9) return null;
    const rgba = await load(t);
    if (dp) {
        const [hi, plain] = await Promise.all([loadHi(), load(targets[0])]);
        return pokemonDpUnnumberedEnergyCheck(hi, scanRgba, rgba, plain, ocr)
            ? { ref: targets[0][0], stage: 'dp_unnumbered' } : null;
    }
    if (!pokemonEnergyCornerAbsent(scanRgba, rgba)) return null;
    const templates = await Promise.all(targets.map(async r => ({
        ref: r[0], type: pokemonBasicEnergyType(r[1]), rgba: await load(r),
    })));
    const vote = plainEnergyChoice(scanRgba, { ref: lead.ref, type, rgba }, templates.filter(v => validEnergyPixels(v.rgba)));
    return vote ? { ref: vote.ref, stage: ba ? 'ba_stamp' : 'stamp30', sc: vote.sc } : null;
}

/** SFA hex energies carry the SVE code. Return only a unique, allowed Reverse-only twin's ref. */
export function pokemonSfaReverseEnergyChoice(scanRgba, cands, details, polarity) {
    if (polarity !== 'white' || !validEnergyPixels(scanRgba) || !cands?.length) return null;
    const meta = c => {
        const d = details?.[c.ref], t = c.tuple;
        const opts = d?.printings?.length ? d.printings : t?.[7];
        const n = String(d?.number || t?.[2] || '').trim();
        return {
            abbr: d?.group_abbr || t?.[3], type: pokemonBasicEnergyType(d?.name || t?.[1]),
            number: /^0*[1-8]$/.test(n) ? Number(n) : null,
            only: opts?.length === 1 ? opts[0]?.label || opts[0]?.key : '',
        };
    };
    const lead = meta(cands[0]);
    if (lead.abbr !== 'SVE' || !lead.type || !lead.number || lead.only !== 'Normal') return null;
    const matches = cands.slice(1).filter(c => {
        const alt = meta(c);
        return alt.abbr === 'SFA' && alt.number === lead.number && alt.type === lead.type && alt.only === 'Reverse Holofoil';
    });
    if (matches.length !== 1) return null;
    const scan = grayOf(scanRgba, 200 * 280);
    const left = energyTexture(scan, 18, 48, 48, 244), right = energyTexture(scan, 152, 48, 182, 244);
    return (left.spikeFrac + right.spikeFrac) / 2 < 0.06 && left.clipped < 0.25 && right.clipped < 0.25
        ? matches[0].ref : null;
}

/**
 * Prize Pack logo presence on a 200x280 scan, judged against the Prize Pack ref and a same-number plain ref.
 * -> {state: 'present' | 'absent' | 'unknown' | 'no_logo', q2pp, q2plain, refNcc}
 *   'no_logo': the Prize Pack ref has no logo in the box (Series 1-2 / same render), so this cannot decide.
 * When either catalog JPEG is missing, the scan box is judged directly: a high-contrast dark/white
 * Play! Pokémon shield versus a clean card background.
 */
function prizePackScanLogo(rgba, w, h, box) {
    const [x0, y0, x1, y1] = box;
    if (x0 < 0 || y0 < 0 || x1 > w || y1 > h || x1 - x0 < 4 || y1 - y0 < 4) return 'unknown';
    let n = 0, sum = 0, sum2 = 0, dark = 0, white = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const o = (y * w + x) * 4;
            const L = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
            sum += L;
            sum2 += L * L;
            n++;
            if (L < 48) dark++;
            if (L > 205) white++;
        }
    }
    if (!n) return 'unknown';
    const mean = sum / n;
    const std = Math.sqrt(Math.max(0, sum2 / n - mean * mean));
    const darkF = dark / n;
    const whiteF = white / n;
    if (std >= 46 && darkF >= 0.08 && whiteF >= 0.08) return 'present';
    if (std <= 18 && darkF < 0.05) return 'absent';
    return 'unknown';
}

export function prizePackLogoVote(qRgba, ppRgba, plainRgba, w = 200, h = 280, rect = null) {
    if (!qRgba) return { state: 'unknown', q2pp: 0, q2plain: 0, refNcc: 1 };
    if (!rect && ppRgba && plainRgba) {
        const right = prizePackLogoVote(qRgba, ppRgba, plainRgba, w, h, PRIZE_PACK_LOGO_RECT);
        const left = prizePackLogoVote(qRgba, ppRgba, plainRgba, w, h, PRIZE_PACK_LEFT_LOGO_RECT);
        // Trainer's Pokémon (e.g. N's Darmanitan) place the Play! Pokémon shield at art-left because
        // the trainer portrait occupies art-right. Pick the side where the catalog images actually
        // decorrelate more strongly (just like pokemonSetStampCheck).
        if (left.refNcc < right.refNcc && left.refNcc <= PRIZE_PACK_REF_NCC_MAX) {
            if (left.state === 'present' || left.state === 'absent') return left;
        }
        if (right.state === 'present' || right.state === 'absent') return right;
        const energy = prizePackLogoVote(qRgba, ppRgba, plainRgba, w, h, PRIZE_PACK_ENERGY_LOGO_RECT);
        if (energy.state === 'present' || energy.state === 'absent') return right.state === 'no_logo' ? energy : right;
        const specEnergy = prizePackLogoVote(qRgba, ppRgba, plainRgba, w, h, PRIZE_PACK_SPECIAL_ENERGY_RECT);
        if (specEnergy.state === 'present' || specEnergy.state === 'absent') return right.state === 'no_logo' ? specEnergy : right;
        return left.refNcc <= 0.45 && left.q2pp >= 0.72 && left.q2pp - left.q2plain >= 0.30 ? left : right;
    }
    const n = w * h;
    const srcRect = rect || PRIZE_PACK_LOGO_RECT;
    const box = [
        Math.round(srcRect[0] * w), Math.round(srcRect[1] * h),
        Math.round(srcRect[2] * w), Math.round(srcRect[3] * h),
    ];
    if (!ppRgba || !plainRgba) {
        return { state: prizePackScanLogo(qRgba, w, h, box), q2pp: 0, q2plain: 0, refNcc: 1 };
    }
    const S = 4;
    if (box[0] - S < 0 || box[2] + S > w || box[1] - S < 0 || box[3] + S > h) return { state: 'unknown', q2pp: 0, q2plain: 0, refNcc: 1 };
    const q = grayOf(qRgba, n), pp = grayOf(ppRgba, n), pl = grayOf(plainRgba, n);
    const refNcc = boxNcc(pp, pl, w, box, 0, 0);
    if (refNcc > PRIZE_PACK_REF_NCC_MAX) {
        return { state: 'no_logo', q2pp: 0, q2plain: 0, refNcc };
    }
    let q2pp = -1, q2plain = -1;
    for (let dy = -S; dy <= S; dy++) {
        for (let dx = -S; dx <= S; dx++) {
            q2pp = Math.max(q2pp, boxNcc(q, pp, w, box, dx, dy));
            q2plain = Math.max(q2plain, boxNcc(q, pl, w, box, dx, dy));
        }
    }
    const m = q2pp - q2plain;
    const state = m >= PRIZE_PACK_LOGO_MARGIN && q2pp >= PRIZE_PACK_PRESENT_MIN ? 'present'
        : (-m >= PRIZE_PACK_LOGO_MARGIN && q2plain >= PRIZE_PACK_PRESENT_MIN ? 'absent' : 'unknown');
    return { state, q2pp, q2plain, refNcc };
}

/**
 * Pokemon Stage 3: Trick or Trade pumpkin art stamp, Prize Pack, and Battle Academy stamp disambiguation.
 * A Prize Pack candidate whose ref carries the logo is decided by prizePackLogoVote first: present promotes it
 * (stage 'pp_logo'), absent removes it from the generic stamp votes and demotes a Prize Pack lead.
 */
// Pikachu pumpkin stamp sits on the art's lower-right corner, hanging under the frame. 200×280 px.
export const PIKACHU_STAMP_RECT = [152, 100, 199, 162];
// ToT and plain refs correlate above this inside the corner when the pumpkin is not on the ToT art.
export const PIKACHU_EXISTS_MAX = 0.72;
// Expansion set-logo stamps (Phantasmal Flames Stamped, Perfect Order Stamped, Chaos Rising Stamped,
// Journey Together Stamped, Obsidian Flames Stamped, Black Bolt Stamped) sit in the lower-right or
// lower-left of the artwork box on 200×280 warps.
export const SET_STAMP_RECT = [116, 98, 182, 132];
export const SET_STAMP_LEFT_RECT = [18, 98, 84, 132];
// Twilight Masquerade Stamp sits in the lower-left (e.g. Ogerpon ex) or lower-right (e.g. Blissey ex).
export const TWILIGHT_MASQUERADE_RECTS = [
    [6, 115, 72, 150],
    [116, 98, 194, 148],
];
// The Pokémon Center logo is not one corner. Older stamps sit in the lower-left art; SV promos
// sit in the lower-right art or just above the weakness line. The check uses the window where
// the exclusive catalog image actually differs from the plain twin.
export const POKEMON_CENTER_RECTS = [
    [4, 110, 82, 140],
    [110, 120, 196, 176],
    [116, 190, 196, 248],
];
export const SET_STAMP_EXISTS_MAX = 0.65;
const PIKA_SIGMA = 4;
const PIKA_BLUR = (() => {
    const rad = Math.ceil(PIKA_SIGMA * 3);
    const k = new Float32Array(rad * 2 + 1);
    let s = 0;
    for (let i = -rad; i <= rad; i++) {
        const v = Math.exp(-(i * i) / (2 * PIKA_SIGMA * PIKA_SIGMA));
        k[i + rad] = v;
        s += v;
    }
    for (let i = 0; i < k.length; i++) k[i] /= s;
    return { k, rad };
})();

function lumaPlane(rgba) {
    const n = 200 * 280;
    const g = new Float32Array(n);
    for (let i = 0; i < n; i++) {
        const o = i * 4;
        g[i] = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
    }
    return g;
}

/** High-pass luma (sigma 4) so a sleeve glare band drops out and the stamp outline stays. */
function pikachuHighpass(rgba) {
    const W = 200, H = 280;
    const g = lumaPlane(rgba);
    const { k, rad } = PIKA_BLUR;
    const tmp = new Float32Array(W * H);
    for (let y = 0; y < H; y++) {
        const row = y * W;
        for (let x = 0; x < W; x++) {
            let s = 0;
            for (let d = -rad; d <= rad; d++) s += g[row + Math.max(0, Math.min(W - 1, x + d))] * k[d + rad];
            tmp[row + x] = s;
        }
    }
    const out = new Float32Array(W * H);
    for (let y = 0; y < H; y++) {
        for (let x = 0; x < W; x++) {
            let s = 0;
            for (let d = -rad; d <= rad; d++) s += tmp[Math.max(0, Math.min(H - 1, y + d)) * W + x] * k[d + rad];
            out[y * W + x] = g[y * W + x] - s;
        }
    }
    return out;
}

function contrastCropRect(hp, [x0, y0, x1, y1], dx, dy) {
    const w = x1 - x0;
    const h = y1 - y0;
    const n = w * h;
    const raw = new Float32Array(n);
    let k = 0;
    for (let y = y0; y < y1; y++) {
        const yy = Math.max(0, Math.min(279, y + dy));
        const row = yy * 200;
        for (let x = x0; x < x1; x++) {
            raw[k++] = hp[row + Math.max(0, Math.min(199, x + dx))];
        }
    }
    const sorted = Float32Array.from(raw).sort();
    const lo = sorted[Math.floor(0.05 * (n - 1))];
    const hi = sorted[Math.floor(0.95 * (n - 1))];
    const span = hi - lo < 1 ? 1 : hi - lo;
    for (let i = 0; i < n; i++) {
        let v = (raw[i] - lo) / span;
        if (v < 0) v = 0;
        else if (v > 1) v = 1;
        v = (v - 0.5) * 2.8 + 0.5;
        raw[i] = v < 0 ? 0 : (v > 1 ? 1 : v);
    }
    return raw;
}

function contrastCrop(hp, dx, dy) {
    return contrastCropRect(hp, PIKACHU_STAMP_RECT, dx, dy);
}

function cropNcc(a, b) {
    let ma = 0, mb = 0;
    for (let i = 0; i < a.length; i++) { ma += a[i]; mb += b[i]; }
    ma /= a.length;
    mb /= b.length;
    let dot = 0, na = 0, nb = 0;
    for (let i = 0; i < a.length; i++) {
        const u = a[i] - ma, v = b[i] - mb;
        dot += u * v;
        na += u * u;
        nb += v * v;
    }
    return dot / (Math.sqrt(na * nb) + 1e-6);
}

/**
 * Pokemon-only Trick or Trade check. Exploded crop of the lower-right art corner, high-pass
 * grayscale, then heavy contrast, matched against the ToT ref and the plain sibling.
 * Returns null when either image is missing. `refCorr` near 1 means the pumpkin is not on the
 * ToT art (same render as the plain card), so the step does not apply.
 * Present when `cT >= 0.42` and `gain >= 0.10`. Absent when `gain <= -0.15` and `cB >= 0.50`.
 */
export function pokemonPikachuStampCheck(qRgba, rBaseRgba, rTotRgba) {
    if (!qRgba || !rBaseRgba || !rTotRgba) return null;
    const hpQ = pikachuHighpass(qRgba);
    const hpB = pikachuHighpass(rBaseRgba);
    const hpT = pikachuHighpass(rTotRgba);
    const b0 = contrastCrop(hpB, 0, 0);
    const t0 = contrastCrop(hpT, 0, 0);
    const refCorr = cropNcc(t0, b0);
    let bestT = -2, bestB = -2;
    for (let dy = -6; dy <= 7; dy++) {
        for (let dx = -6; dx <= 2; dx++) {
            const q = contrastCrop(hpQ, dx, dy);
            const cT = cropNcc(q, t0);
            const cB = cropNcc(q, b0);
            if (cT > bestT) bestT = cT;
            if (cB > bestB) bestB = cB;
        }
    }
    // Scans shifted right (dx > 2) clip the right edge of PIKACHU_STAMP_RECT (x1 = 199) under
    // contrastCrop's edge clamping. Retry non-clamping high-pass shift NCC over dx = -8..+10.
    if (refCorr <= PIKACHU_EXISTS_MAX && !(bestT >= 0.42 && bestT - bestB >= 0.10)) {
        let sT = -2, sB = -2;
        for (let dy = -8; dy <= 8; dy++) {
            for (let dx = -8; dx <= 10; dx++) {
                const cT = hpShiftNcc(hpQ, hpT, PIKACHU_STAMP_RECT, dx, dy);
                const cB = hpShiftNcc(hpQ, hpB, PIKACHU_STAMP_RECT, dx, dy);
                if (cT > sT) sT = cT;
                if (cB > sB) sB = cB;
            }
        }
        if (sT >= 0.55 && sT - sB >= 0.20) {
            return { cT: sT, cB: sB, gain: sT - sB, refCorr };
        }
    }
    return { cT: bestT, cB: bestB, gain: bestT - bestB, refCorr };
}

/**
 * Expansion set-stamp check (Phantasmal Flames Stamped, Perfect Order Stamped, Chaos Rising Stamped,
 * Journey Together Stamped, Obsidian Flames Stamped, Black Bolt Stamped) inside the lower art window.
 * Automatically selects the lower-right (`SET_STAMP_RECT`) or lower-left (`SET_STAMP_LEFT_RECT`) art
 * corner where the stamped reference decorrelates from the unstamped reference.
 */
export function pokemonSetStampCheck(qRgba, rBaseRgba, rStampRgba) {
    if (!qRgba || !rBaseRgba || !rStampRgba) return null;
    const hpQ = pikachuHighpass(qRgba);
    const hpB = pikachuHighpass(rBaseRgba);
    const hpS = pikachuHighpass(rStampRgba);
    const bR = contrastCropRect(hpB, SET_STAMP_RECT, 0, 0);
    const sR = contrastCropRect(hpS, SET_STAMP_RECT, 0, 0);
    const bL = contrastCropRect(hpB, SET_STAMP_LEFT_RECT, 0, 0);
    const sL = contrastCropRect(hpS, SET_STAMP_LEFT_RECT, 0, 0);
    const corrR = cropNcc(sR, bR);
    const corrL = cropNcc(sL, bL);
    const useLeft = corrL < corrR;
    const rect = useLeft ? SET_STAMP_LEFT_RECT : SET_STAMP_RECT;
    const b0 = useLeft ? bL : bR;
    const s0 = useLeft ? sL : sR;
    const refCorr = useLeft ? corrL : corrR;
    let bestS = -2, bestB = -2;
    for (let dy = -6; dy <= 6; dy++) {
        for (let dx = -6; dx <= 6; dx++) {
            const q = contrastCropRect(hpQ, rect, dx, dy);
            const cS = cropNcc(q, s0);
            const cB = cropNcc(q, b0);
            if (cS > bestS) bestS = cS;
            if (cB > bestB) bestB = cB;
        }
    }
    return { cS: bestS, cB: bestB, gain: bestS - bestB, refCorr };
}

function hpShiftNcc(hpQ, hpR, [x0, y0, x1, y1], dx, dy, rdx = 0, rdy = 0) {
    const W = 200, H = 280;
    let ma = 0, mb = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        const yq = y + dy, yr = y + rdy;
        if (yq < 0 || yq >= H || yr < 0 || yr >= H) continue;
        for (let x = x0; x < x1; x++) {
            const xq = x + dx, xr = x + rdx;
            if (xq < 0 || xq >= W || xr < 0 || xr >= W) continue;
            let vq = hpQ[yq * W + xq];
            if (vq > 30) vq = 30; else if (vq < -30) vq = -30;
            let vr = hpR[yr * W + xr];
            if (vr > 30) vr = 30; else if (vr < -30) vr = -30;
            ma += vq;
            mb += vr;
            n++;
        }
    }
    if (n < 400) return -2;
    ma /= n;
    mb /= n;
    let dot = 0, na = 0, nb = 0;
    for (let y = y0; y < y1; y++) {
        const yq = y + dy, yr = y + rdy;
        if (yq < 0 || yq >= H || yr < 0 || yr >= H) continue;
        for (let x = x0; x < x1; x++) {
            const xq = x + dx, xr = x + rdx;
            if (xq < 0 || xq >= W || xr < 0 || xr >= W) continue;
            let vq = hpQ[yq * W + xq];
            if (vq > 30) vq = 30; else if (vq < -30) vq = -30;
            let vr = hpR[yr * W + xr];
            if (vr > 30) vr = 30; else if (vr < -30) vr = -30;
            const u = vq - ma, v = vr - mb;
            dot += u * v;
            na += u * u;
            nb += v * v;
        }
    }
    return dot / (Math.sqrt(na * nb) + 1e-6);
}

/**
 * Holiday Calendar (snowflake stamp) and Pokemon Day (logo stamp) check across the lower-right /
 * lower-left art corner, under-art right window, and (for full-art / Illustration Rare cards where
 * the art windows have no stamp) the lower-right above-weakness window.
 * Uses shift-aligned reference decorrelation and a wider non-clamping scan shift search so
 * off-center webcam/phone crops still lock onto the stamp.
 */
export function pokemonHolidayDayStampCheck(qRgba, rBaseRgba, rStampRgba) {
    if (!qRgba || !rBaseRgba || !rStampRgba) return null;
    const hpQ = pikachuHighpass(qRgba);
    const hpB = pikachuHighpass(rBaseRgba);
    const hpS = pikachuHighpass(rStampRgba);
    const evalRect = (rect) => {
        let maxRc = -2, rdx = 0, rdy = 0;
        for (let dy = -3; dy <= 3; dy++) {
            for (let dx = -3; dx <= 3; dx++) {
                const rc = hpShiftNcc(hpS, hpB, rect, dx, dy, 0, 0);
                if (rc > maxRc) { maxRc = rc; rdx = dx; rdy = dy; }
            }
        }
        return { rect, refCorr: maxRc, rdx, rdy };
    };
    const primary = [
        [142, 92, 198, 144],
        [12, 92, 68, 144],
        [144, 124, 198, 168],
    ].map(evalRect);
    let best = primary.reduce((a, b) => (b.refCorr < a.refCorr ? b : a));
    if (best.refCorr > 0.60) {
        const ir = evalRect([144, 186, 198, 244]);
        if (ir.refCorr < best.refCorr) best = ir;
    }
    const { rect, refCorr, rdx, rdy } = best;
    const bestOver = (hpR, ox, oy) => {
        let bestSc = -2, bx = 0, by = 0;
        for (let dy = -12; dy <= 10; dy += 2) {
            for (let dx = -8; dx <= 10; dx += 2) {
                const sc = hpShiftNcc(hpQ, hpR, rect, dx, dy, ox, oy);
                if (sc > bestSc) { bestSc = sc; bx = dx; by = dy; }
            }
        }
        for (let dy = by - 1; dy <= by + 1; dy++) {
            for (let dx = bx - 1; dx <= bx + 1; dx++) {
                const sc = hpShiftNcc(hpQ, hpR, rect, dx, dy, ox, oy);
                if (sc > bestSc) bestSc = sc;
            }
        }
        return bestSc;
    };
    const cS = bestOver(hpS, rdx, rdy);
    const cB = bestOver(hpB, 0, 0);
    return { cS, cB, gain: cS - cB, refCorr };
}

/** @deprecated alias; the live check is the contrast zoom in `pokemonPikachuStampCheck`. */
export function pokemonTotPumpkinCheck(qRgba, rBaseRgba, rTotRgba) {
    return pokemonPikachuStampCheck(qRgba, rBaseRgba, rTotRgba);
}

function lumaNccRect(a, b, [x0, y0, x1, y1], w = 200) {
    let sa = 0;
    let sb = 0;
    let s2a = 0;
    let s2b = 0;
    let dot = 0;
    let n = 0;
    const H = 280;
    for (let y = y0; y < y1; y++) {
        if (y < 0 || y >= H) continue;
        for (let x = x0; x < x1; x++) {
            if (x < 0 || x >= w) continue;
            const o = (y * w + x) * 4;
            const la = 0.299 * a[o] + 0.587 * a[o + 1] + 0.114 * a[o + 2];
            const lb = 0.299 * b[o] + 0.587 * b[o + 1] + 0.114 * b[o + 2];
            sa += la; sb += lb; s2a += la * la; s2b += lb * lb; dot += la * lb; n++;
        }
    }
    if (n < 40) return -1;
    const ma = sa / n;
    const mb = sb / n;
    return (dot - n * ma * mb) / (Math.sqrt((s2a - n * ma * ma) * (s2b - n * mb * mb)) + 1e-6);
}

/**
 * 30th Celebration deck products carry a prominent bright-yellow Pikachu "30" logo
 * in the lower-right artwork / upper-right text corner. When the 30th catalog image
 * (`deckRgba`) is available and shows that yellow Pikachu stamp relative to the plain
 * main-set image (`setRgba`), project the scan's yellow-blue chroma (`0.5*(R+G)-B`)
 * onto the reference Pikachu-head mask across +-6px shifts. That separates stamped
 * cards (`yRatio >= 0.48`) from unstamped cards (`yRatio <= 0.13`) regardless of
 * Reverse Holo foil glare. Falls back to luma NCC only when no catalog image exists.
 */
export function pokemon30StampChoice(qRgba, setRgba, deckRef, setRef, leadIsDeck, deckRgba = null, classic = false) {
    if (!qRgba || !setRgba || !deckRef || !setRef) return null;
    const q = qRgba.data || qRgba;
    const s = setRgba.data || setRgba;
    const d = deckRgba ? (deckRgba.data || deckRgba) : null;
    const art = lumaNccRect(q, s, [16, 40, 184, 140]);
    if (d && d.length >= 200 * 280 * 4) {
        const artDeck = lumaNccRect(q, d, [16, 40, 184, 140]);
        if (classic && (Math.min(art, artDeck) < 0.40 || lumaNccRect(s, d, [16, 40, 184, 140]) < 0.60)) return null;
        const scanYellowDiff = (y0, y1, x0, x1) => {
            const mask = [];
            let cnt = 0;
            for (let y = y0; y < y1; y++) {
                for (let x = x0; x < x1; x++) {
                    const o = (y * 200 + x) * 4;
                    const diff = Math.abs(d[o] - s[o]) + Math.abs(d[o + 1] - s[o + 1]) + Math.abs(d[o + 2] - s[o + 2]);
                    if (diff < 90) continue;
                    const dyb = 0.5 * (d[o] + d[o + 1]) - d[o + 2];
                    const syb = 0.5 * (s[o] + s[o + 1]) - s[o + 2];
                    const isYel = dyb >= 70 && dyb - syb >= 45;
                    if (isYel) cnt++;
                    mask.push([x, y, o, isYel, syb, dyb]);
                }
            }
            return { mask, cnt };
        };
        let { mask: diffMask, cnt: refYellowCnt } = scanYellowDiff(90, 168, 124, 198);
        if (!classic && refYellowCnt < 180) {
            // Basic Energies print the 30th Celebration Pikachu stamp in the bottom-right corner.
            const bot = scanYellowDiff(200, 268, 136, 198);
            if (bot.cnt > refYellowCnt) {
                diffMask = bot.mask;
                refYellowCnt = bot.cnt;
            }
        }
        if (refYellowCnt >= 180) {
            // Find the shift that best aligns the scan to either reference in RGB across the stamp
            // diff mask, then read yRatio at that aligned shift so yellow cards (e.g. Lightning Energy)
            // cannot slide the Pikachu mask onto nearby yellow artwork.
            let bestAlign = -2;
            let bestYRatio = 0;
            let bestGain = 0;
            for (let dy = -6; dy <= 6; dy += 2) {
                for (let dx = -6; dx <= 6; dx += 2) {
                    let sQ = 0, sS = 0, sD = 0, q2 = 0, s2 = 0, d2 = 0, qs = 0, qd = 0, n = 0;
                    let qYel = 0, sYel = 0, dYel = 0;
                    for (let i = 0; i < diffMask.length; i++) {
                        const [x0, y0, o0, isYel, syb, dyb] = diffMask[i];
                        const x = x0 + dx;
                        const y = y0 + dy;
                        if (x < 0 || x >= 200 || y < 0 || y >= 280) continue;
                        const qo = (y * 200 + x) * 4;
                        for (let c = 0; c < 3; c++) {
                            const qv = q[qo + c];
                            const sv = s[o0 + c];
                            const dv = d[o0 + c];
                            sQ += qv; sS += sv; sD += dv;
                            q2 += qv * qv; s2 += sv * sv; d2 += dv * dv;
                            qs += qv * sv; qd += qv * dv;
                            n++;
                        }
                        if (isYel) {
                            qYel += 0.5 * (q[qo] + q[qo + 1]) - q[qo + 2];
                            sYel += syb;
                            dYel += dyb;
                        }
                    }
                    if (n < 60) continue;
                    const mQ = sQ / n, mS = sS / n, mD = sD / n;
                    const vQ = Math.max(1e-6, q2 - n * mQ * mQ);
                    const cS = (qs - n * mQ * mS) / Math.sqrt(vQ * Math.max(1e-6, s2 - n * mS * mS));
                    const cD = (qd - n * mQ * mD) / Math.sqrt(vQ * Math.max(1e-6, d2 - n * mD * mD));
                    const align = Math.max(cS, cD);
                    if (align > bestAlign) {
                        bestAlign = align;
                        bestGain = cD - cS;
                        const denom = dYel - sYel;
                        bestYRatio = denom > 100 ? (qYel - sYel) / denom : 0;
                    }
                }
            }
            if (typeof globalThis.nspPokeTrace === 'function') {
                globalThis.nspPokeTrace({ kind: 'stamp30', mode: 'yellow', art, artDeck, yelN: refYellowCnt, align: bestAlign, yRatio: bestYRatio, deckRef, setRef, leadIsDeck });
            }
            // A shifted Classic stamp can look plain (and yellow artwork can look stamped).
            // Require a positive, well-aligned mask match; never infer absence from this pair.
            if (classic && (refYellowCnt < 500 || bestAlign < 0.60 || bestGain < 0.25 || bestYRatio < 0.50)) return null;
            if (Math.max(art, artDeck) < 0.30) return null;
            if (bestYRatio >= 0.36) return { ref: deckRef, sc: 0.90, finish: '30th', stage: 'stamp30', decisive: true };
            if (bestYRatio <= 0.22) return { ref: setRef, sc: 0.90, finish: 'plain', stage: 'stamp30', decisive: true };
            return null;
        }
    }
    if (classic) return null;
    const stamp = lumaNccRect(q, s, [150, 96, 198, 156]);
    if (typeof globalThis.nspPokeTrace === 'function') {
        globalThis.nspPokeTrace({ kind: 'stamp30', mode: 'luma', art, stamp, deckRef, setRef, leadIsDeck });
    }
    if (art < 0.57) return null;
    if (!leadIsDeck && stamp <= 0.68 && art - stamp >= 0.14) return { ref: deckRef, sc: 0.74, finish: '30th', stage: 'stamp30' };
    if (leadIsDeck && stamp >= 0.75) return { ref: setRef, sc: 0.6, finish: 'plain', stage: 'stamp30' };
    return null;
}

/**
 * Deck Exclusives products are one finish of the main-set card (Normal / Non-Holo, or Cracked Ice Holofoil).
 * `nonholo` when the name says so or every catalog variant is Normal. `cracked` for the lattice holo.
 */
export function pokemonDeckKind(name, tuple) {
    const n = String(name || '');
    if (/cracked ice/i.test(n)) return 'cracked';
    if (/reverse\s*holo/i.test(n)) return 'reverse';
    if (/non-?holo/i.test(n)) return 'nonholo';
    const labels = (tuple?.[7] || []).map((v) => String(v?.label || '').toLowerCase().replace(/[^a-z]/g, ''));
    if (labels.length && labels.every((l) => l === 'normal')) return 'nonholo';
    return '';
}

/**
 * Finish vote between a Deck Exclusives product and the same-number main-set card.
 * Holofoil / Reverse Holofoil on a Normal-only deck product moves to the main set.
 * A flat scan on a main-set lead moves to the Normal deck product.
 * Cracked Ice is the lattice across the card, not the rainbow holo of the main set.
 * Returns `{ ref, sc }` or null when the finish is not decided.
 */
export function pokemonDeckFinishChoice(qRgba, deckRgba, deckName, deckTuple, deckRef, setRef, setTuple = null, { leadIsDeck = false, deckD = null, setD = null } = {}) {
    const kind = pokemonDeckKind(deckName, deckTuple);
    if (!kind || !qRgba || !deckRgba || !deckRef || !setRef) return null;
    const fin = detectPokemonFinish(toWorkSurface(qRgba, 200, 280), toWorkSurface(deckRgba, 200, 280));
    if (!fin?.metrics?.art) return null;
    const art = fin.metrics.art;
    const body = fin.metrics.body || {};
    // Kept non-holo deck scans (Gengar, Steelix, Hariyama, blurry Magmortar) sit on top of the
    // generic holo flag. Rainbow-in-the-art is a low vertical wave plus high chroma. Reverse holo
    // is texture in the text box on an already bright art. Cracked Ice is the lattice, and a
    // cracked-ice product is never moved back to the main set from a rainbow read.
    const holoArt = art.lumaStd >= 24 && body.texExcess < 12
        && ((art.chromaP90 >= 42 && art.waveL <= 24) || (leadIsDeck && art.chromaP90 >= 45));
    const reverse = art.lumaStd >= 20 && body.texExcess >= 12 && body.lumaStd >= 14 && art.chromaP90 >= 36;
    const cracked = art.diagExcess >= 20 && art.lumaStd >= 32 && body.texExcess < 8;
    if (typeof globalThis.nspPokeTrace === 'function') {
        globalThis.nspPokeTrace({
            kind: 'deck', deckKind: kind, deckRef, setRef,
            artLuma: art.lumaStd, artChroma: art.chromaP90, artWave: art.waveL, artDiag: art.diagExcess,
            bodyTex: body.texExcess, bodyLuma: body.lumaStd, bodyChroma: body.chromaP90,
            holoArt, reverse, cracked, finish: fin.finish,
        });
    }
    if (kind === 'cracked') {
        if (cracked) return { ref: deckRef, sc: 0.7, finish: 'cracked' };
        if (leadIsDeck && Number.isFinite(Number(setD)) && Number.isFinite(Number(deckD)) && Number(setD) <= Number(deckD) - 1.5) {
            return { ref: setRef, sc: 0.5, finish: fin.finish || 'Holofoil' };
        }
        return null;
    }
    // 30th Celebration deck products are the reverse-holo finish of the main-set card.
    if (kind === 'reverse') {
        if (reverse) return { ref: deckRef, sc: 0.72, finish: 'reverse' };
        if (holoArt && !reverse) return { ref: setRef, sc: 0.55, finish: fin.finish };
        return null;
    }
    if (holoArt || reverse) return { ref: setRef, sc: 0.5, finish: fin.finish };
    // Deck-lead scans of a holo main-set card often miss the strict luma>=24 gate (art chroma is
    // the rainbow, luma stays in the teens). Chroma at this level is above the flat deck controls.
    const mildHolo = (art.chromaP90 >= 36 && art.lumaStd >= 10 && art.waveL <= 22 && body.texExcess < 10 && body.chromaP90 < 18)
        || (art.chromaP90 >= 35 && art.lumaStd >= 12 && art.waveL <= 16 && body.texExcess < 8 && body.chromaP90 < 14)
        || (art.chromaP90 >= 50 && art.lumaStd >= 16 && art.waveL <= 24 && body.texExcess < 10)
        || (art.lumaStd >= 20 && art.chromaP90 >= 32 && art.waveL <= 20 && body.texExcess >= 8)
        || (leadIsDeck && kind === 'nonholo' && body.chromaP90 >= 48 && body.lumaStd >= 18 && art.chromaP90 >= 28 && art.lumaStd >= 16);
    if (mildHolo) return { ref: setRef, sc: 0.48, finish: fin.finish || 'Holofoil' };
    if (fin.finish === 'Normal' && !fin.isHoloArt && !fin.isReverseHolo && art.lumaStd < 8 && art.chromaP90 < 14 && body.texExcess < 4) {
        return { ref: deckRef, sc: 0.4, finish: 'Normal' };
    }
    // Phone and watch glare push art.lumaStd above 8 on a flat non-holo deck card.
    // A holo-only main-set rare still yields when foil chroma and specular are flat.
    const scanSurf = toWorkSurface(qRgba, 200, 280);
    body.specRatio = zoneSpecRatio(scanSurf, BODY_ZONE);
    const setLabels = (setTuple?.[7] || []).map((v) => String(v?.label || '').toLowerCase().replace(/[^a-z]/g, ''));
    const holoOnly = setLabels.length > 0 && setLabels.every((l) => l === 'holofoil');
    if (kind === 'nonholo' && holoOnly && body.chromaP90 < 14 && art.chromaP90 < 18 && body.specRatio < 0.85) {
        return { ref: deckRef, sc: 0.4, finish: 'Normal' };
    }
    return null;
}

/**
 * Temporal Forces (TEF) Normal-only Deck Exclusives have a flat matte silver-grey border
 * (zero rainbow chroma across 10-row vertical bands), whereas the main-set Holofoil rare
 * shows chromatic rainbow/metallic spread along the side borders.
 */
export function pokemonTefMatteDeckBorderCheck(rgba) {
    if (!rgba || rgba.length < 200 * 280 * 4) return null;
    const xs = [3, 4, 5, 194, 195, 196];
    const nRows = 240;
    const lumas = new Float32Array(nRows * xs.length);
    const rR = new Float64Array(nRows);
    const rG = new Float64Array(nRows);
    const rB = new Float64Array(nRows);
    let sL = 0;
    let idx = 0;
    for (let y = 20; y <= 259; y++) {
        let r = 0, g = 0, b = 0;
        for (let k = 0; k < xs.length; k++) {
            const p = (y * 200 + xs[k]) * 4;
            r += rgba[p]; g += rgba[p + 1]; b += rgba[p + 2];
            const l = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
            lumas[idx++] = l;
            sL += l;
        }
        rR[y - 20] = r / 6;
        rG[y - 20] = g / 6;
        rB[y - 20] = b / 6;
    }
    const mean = sL / lumas.length;
    let v = 0;
    for (let i = 0; i < lumas.length; i++) {
        const d = lumas[i] - mean;
        v += d * d;
    }
    const sd = Math.sqrt(v / lumas.length);
    let maxSp10 = 0;
    for (let i = 0; i <= 230; i += 10) {
        let r = 0, g = 0, b = 0;
        for (let k = 0; k < 10; k++) {
            r += rR[i + k]; g += rG[i + k]; b += rB[i + k];
        }
        r /= 10; g /= 10; b /= 10;
        const sp = Math.max(r, g, b) - Math.min(r, g, b);
        if (sp > maxSp10) maxSp10 = sp;
    }
    const hit = mean >= 175 && mean <= 228 && sd >= 20 && sd <= 40 && maxSp10 < 4;
    return { mean: +mean.toFixed(1), sd: +sd.toFixed(1), maxSp10: +maxSp10.toFixed(2), hit };
}

/**
 * Webcam localized green reverse-foil reflection detector for Normal + Reverse Holofoil cards.
 * Compares 12x12 local RGB means against surrounding 60x60 means: a sharp localized green
 * foil reflection in the lower card body (>= 40) with no corresponding green peak in the
 * upper art (< 20) indicates Reverse Holofoil without tripping on Grass-type Normal cards.
 */
export function pokemonWebcamGreenReverseCheck(rgba) {
    if (!rgba || rgba.length < 200 * 280 * 4) return null;
    const W = 200, H = 280;
    const stride = W + 1;
    const iR = new Float64Array(stride * (H + 1));
    const iG = new Float64Array(stride * (H + 1));
    const iB = new Float64Array(stride * (H + 1));
    for (let y = 0; y < H; y++) {
        let sR = 0, sG = 0, sB = 0;
        const row = (y + 1) * stride;
        const prev = y * stride;
        for (let x = 0; x < W; x++) {
            const p = (y * W + x) * 4;
            sR += rgba[p]; sG += rgba[p + 1]; sB += rgba[p + 2];
            iR[row + x + 1] = iR[prev + x + 1] + sR;
            iG[row + x + 1] = iG[prev + x + 1] + sG;
            iB[row + x + 1] = iB[prev + x + 1] + sB;
        }
    }
    const boxMean = (I, x0, y0, x1, y1) => {
        const xa = Math.max(0, x0), ya = Math.max(0, y0);
        const xb = Math.min(W, x1), yb = Math.min(H, y1);
        const n = (xb - xa) * (yb - ya);
        return n > 0 ? (I[yb * stride + xb] - I[ya * stride + xb] - I[yb * stride + xa] + I[ya * stride + xa]) / n : 0;
    };
    const scoreAt = (cx, cy) => {
        const r12 = boxMean(iR, cx - 6, cy - 6, cx + 6, cy + 6);
        const g12 = boxMean(iG, cx - 6, cy - 6, cx + 6, cy + 6);
        const b12 = boxMean(iB, cx - 6, cy - 6, cx + 6, cy + 6);
        const r60 = boxMean(iR, cx - 30, cy - 30, cx + 30, cy + 30);
        const g60 = boxMean(iG, cx - 30, cy - 30, cx + 30, cy + 30);
        const b60 = boxMean(iB, cx - 30, cy - 30, cx + 30, cy + 30);
        return Math.min(
            g12 - g60,
            g12 - r12,
            2 * (g12 - b12),
            (g12 - r12) - (g60 - r60),
            2 * ((g12 - b12) - (g60 - b60)),
        );
    };
    let body = -999;
    let art = -999;
    for (let y = 162; y <= 238; y += 4) {
        for (let x = 30; x <= 166; x += 4) {
            const s = scoreAt(x, y);
            if (s > body) body = s;
        }
    }
    for (let y = 30; y <= 130; y += 4) {
        for (let x = 30; x <= 166; x += 4) {
            const s = scoreAt(x, y);
            if (s > art) art = s;
        }
    }
    return { body: +body.toFixed(1), art: +art.toFixed(1), hit: body >= 40 && art < 20 };
}

/**
 * Webcam reference-subtracted localized blue/cyan reverse-foil reflection detector for
 * Normal + Reverse Holofoil cards. Compares 16x16 local blue dominance against surrounding
 * 68x68 context on both the scan and scan-minus-reference planes so global cool white balance
 * and Water-type printed artwork cancel out while sharp metallic foil speculars in the body
 * (>= 28) with matte art (< 18) register cleanly.
 */
export function pokemonWebcamBlueReverseCheck(qRgba, rRgba) {
    if (!qRgba || !rRgba || qRgba.length < 200 * 280 * 4 || rRgba.length < 200 * 280 * 4) return null;
    const W = 200, H = 280;
    const stride = W + 1;
    const iR = new Float64Array(stride * (H + 1));
    const iG = new Float64Array(stride * (H + 1));
    const iB = new Float64Array(stride * (H + 1));
    const iDR = new Float64Array(stride * (H + 1));
    const iDG = new Float64Array(stride * (H + 1));
    const iDB = new Float64Array(stride * (H + 1));
    for (let y = 0; y < H; y++) {
        let sR = 0, sG = 0, sB = 0, dR = 0, dG = 0, dB = 0;
        const row = (y + 1) * stride;
        const prev = y * stride;
        for (let x = 0; x < W; x++) {
            const p = (y * W + x) * 4;
            sR += qRgba[p]; sG += qRgba[p + 1]; sB += qRgba[p + 2];
            dR += qRgba[p] - rRgba[p]; dG += qRgba[p + 1] - rRgba[p + 1]; dB += qRgba[p + 2] - rRgba[p + 2];
            iR[row + x + 1] = iR[prev + x + 1] + sR;
            iG[row + x + 1] = iG[prev + x + 1] + sG;
            iB[row + x + 1] = iB[prev + x + 1] + sB;
            iDR[row + x + 1] = iDR[prev + x + 1] + dR;
            iDG[row + x + 1] = iDG[prev + x + 1] + dG;
            iDB[row + x + 1] = iDB[prev + x + 1] + dB;
        }
    }
    const bm = (I, x0, y0, x1, y1) => {
        const xa = Math.max(0, x0), ya = Math.max(0, y0);
        const xb = Math.min(W, x1), yb = Math.min(H, y1);
        const n = (xb - xa) * (yb - ya);
        return n > 0 ? (I[yb * stride + xb] - I[ya * stride + xb] - I[yb * stride + xa] + I[ya * stride + xa]) / n : 0;
    };
    const scoreAt = (cx, cy) => {
        const r16 = bm(iR, cx - 8, cy - 8, cx + 8, cy + 8);
        const g16 = bm(iG, cx - 8, cy - 8, cx + 8, cy + 8);
        const b16 = bm(iB, cx - 8, cy - 8, cx + 8, cy + 8);
        const r68 = bm(iR, cx - 34, cy - 34, cx + 34, cy + 34);
        const g68 = bm(iG, cx - 34, cy - 34, cx + 34, cy + 34);
        const b68 = bm(iB, cx - 34, cy - 34, cx + 34, cy + 34);
        const dr16 = bm(iDR, cx - 8, cy - 8, cx + 8, cy + 8);
        const dg16 = bm(iDG, cx - 8, cy - 8, cx + 8, cy + 8);
        const db16 = bm(iDB, cx - 8, cy - 8, cx + 8, cy + 8);
        const dr68 = bm(iDR, cx - 34, cy - 34, cx + 34, cy + 34);
        const dg68 = bm(iDG, cx - 34, cy - 34, cx + 34, cy + 34);
        const db68 = bm(iDB, cx - 34, cy - 34, cx + 34, cy + 34);
        const rawLoc = Math.min(b16 - b68, b16 - Math.max(r16, g16), (b16 - Math.max(r16, g16)) - (b68 - Math.max(r68, g68)));
        const refLoc = Math.min(db16 - db68, db16 - Math.max(dr16, dg16), (db16 - Math.max(dr16, dg16)) - (db68 - Math.max(dr68, dg68)));
        return Math.min(rawLoc, refLoc);
    };
    let body = -999;
    let art = -999;
    for (let y = 158; y <= 252; y += 4) {
        for (let x = 22; x <= 176; x += 4) {
            const s = scoreAt(x, y);
            if (s > body) body = s;
        }
    }
    for (let y = 30; y <= 130; y += 4) {
        for (let x = 22; x <= 176; x += 4) {
            const s = scoreAt(x, y);
            if (s > art) art = s;
        }
    }
    return { body: +body.toFixed(1), art: +art.toFixed(1), hit: body >= 28 && art < 18 };
}

function zoneSpecRatio(surf, zone) {
    if (!surf?.L) return 0;
    const { W, H, L } = surf;
    const x0 = Math.max(0, Math.round(zone[0] * W));
    const y0 = Math.max(0, Math.round(zone[1] * H));
    const x1 = Math.min(W, Math.round(zone[2] * W));
    const y1 = Math.min(H, Math.round(zone[3] * H));
    let n = 0;
    let spec = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * W;
        for (let x = x0; x < x1; x++) {
            n++;
            if (L[row + x] >= 230) spec++;
        }
    }
    return n ? spec / n : 0;
}

const WCD_PLAYER_RE = / - (?:19|20)\d{2} \([^)]+\)/;
const WCD_SIG_RECT = [100, 90, 190, 154];

function rgbaLumaAt(rgba, i) {
    const o = i * 4;
    return 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
}

/** Mask the diagonal "NOT TOURNAMENT LEGAL" stock banner (dark band + white capitals). */
function maskWcdBanner(rgba, w = 200, h = 280) {
    const mask = new Uint8Array(w * h);
    if (!rgba || rgba.length < w * h * 4) return mask;
    const darkX = [];
    const darkY = [];
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            const i = y * w + x;
            const o = i * 4;
            const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
            const L = 0.299 * r + 0.587 * g + 0.114 * b;
            const sat = Math.max(r, g, b) - Math.min(r, g, b);
            if (L < 58 && sat < 34) { darkX.push(x); darkY.push(y); }
        }
    }
    if (darkX.length < 120) return mask;
    let bestM = 1.0;
    let bestD = 0;
    let bestS = 0;
    for (const m of [1.0, 1.14, 1.28]) {
        const inv = 1 / Math.sqrt(1 + m * m);
        const hist = new Map();
        for (let k = 0; k < darkX.length; k++) {
            const d = Math.round((darkY[k] - m * darkX[k]) * inv);
            hist.set(d, (hist.get(d) || 0) + 1);
        }
        const dMin = Math.floor(-m * w * inv);
        const dMax = Math.ceil(h * inv);
        for (let d = dMin; d <= dMax; d++) {
            let s = 0;
            for (let k = -11; k <= 11; k++) s += hist.get(d + k) || 0;
            if (s > bestS) { bestS = s; bestD = d; bestM = m; }
        }
    }
    if (bestS < 120) return mask;
    const bestInv = 1 / Math.sqrt(1 + bestM * bestM);
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            if (Math.abs((y - bestM * x) * bestInv - bestD) > 15) continue;
            const i = y * w + x;
            const o = i * 4;
            const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
            const L = 0.299 * r + 0.587 * g + 0.114 * b;
            const sat = Math.max(r, g, b) - Math.min(r, g, b);
            if ((L < 72 && sat < 42) || (L > 165 && sat < 48)) mask[i] = 1;
        }
    }
    return mask;
}

function nccWindow(q, ref, mask, [x0, y0, x1, y1], dx, dy, w = 200, h = 280) {
    let sa = 0, sb = 0, n = 0;
    const qs = [];
    const rs = [];
    for (let y = y0; y < y1; y++) {
        const yy = y + dy;
        if (yy < 0 || yy >= h) continue;
        for (let x = x0; x < x1; x++) {
            const xx = x + dx;
            if (xx < 0 || xx >= w) continue;
            const ir = y * w + x;
            if (mask && mask[ir]) continue;
            const lq = rgbaLumaAt(q, yy * w + xx);
            const lr = rgbaLumaAt(ref, ir);
            qs.push(lq);
            rs.push(lr);
            sa += lq;
            sb += lr;
            n++;
        }
    }
    if (n < 40) return -1;
    const ma = sa / n, mb = sb / n;
    let dot = 0, na = 0, nb = 0;
    for (let i = 0; i < n; i++) {
        const u = qs[i] - ma, v = rs[i] - mb;
        dot += u * v;
        na += u * u;
        nb += v * v;
    }
    return dot / (Math.sqrt(na * nb) + 1e-6);
}

function bestSigNcc(q, ref, mask) {
    let best = -1;
    for (let dy = -4; dy <= 4; dy++) {
        for (let dx = -4; dx <= 4; dx++) {
            const c = nccWindow(q, ref, mask, WCD_SIG_RECT, dx, dy);
            if (c > best) best = c;
        }
    }
    return best;
}

function rimGold(rgba, w = 200, h = 280) {
    const inset = 4, band = 4;
    let luma = 0, gold = 0, n = 0;
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            const inX = (x >= inset && x < inset + band) || (x >= w - inset - band && x < w - inset);
            const inY = (y >= inset && y < inset + band) || (y >= h - inset - band && y < h - inset);
            if (!inX && !inY) continue;
            const o = (y * w + x) * 4;
            const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
            luma += 0.299 * r + 0.587 * g + 0.114 * b;
            gold += (r + g) / 2 - b;
            n++;
        }
    }
    return n ? { luma: luma / n, gold: gold / n } : { luma: 0, gold: 0 };
}

function borderSim(a, b) {
    const dl = Math.abs(a.luma - b.luma) / 255;
    const dg = Math.abs(a.gold - b.gold) / 255;
    return 1 - Math.min(1, dl * 1.6 + dg * 1.2);
}

const WCD_SIG_ZONES = [
    [100, 96, 184, 146], // classic Pokemon lower-right art (inside frame)
    [16, 96, 98, 146],   // modern SM/SV GX/ex lower-left art (inside frame)
    [124, 160, 186, 200], // Special Energy / GX lower-right signature zone
];

function maskedBoxHpLuma(rgba, mask, rad = 4) {
    const W = 200, H = 280, N = W * H;
    const g = new Float32Array(N);
    for (let i = 0; i < N; i++) {
        const o = i * 4;
        g[i] = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
    }
    const tmpS = new Float32Array(N);
    const tmpW = new Float32Array(N);
    const out = new Float32Array(N);
    for (let y = 0; y < H; y++) {
        const r = y * W;
        for (let x = 0; x < W; x++) {
            let s = 0, wt = 0;
            for (let d = -rad; d <= rad; d++) {
                const xx = Math.max(0, Math.min(W - 1, x + d));
                if (mask && mask[r + xx]) continue;
                s += g[r + xx];
                wt++;
            }
            tmpS[r + x] = s;
            tmpW[r + x] = wt;
        }
    }
    for (let y = 0; y < H; y++) {
        for (let x = 0; x < W; x++) {
            let s = 0, wt = 0;
            for (let d = -rad; d <= rad; d++) {
                const yy = Math.max(0, Math.min(H - 1, y + d));
                s += tmpS[yy * W + x];
                wt += tmpW[yy * W + x];
            }
            out[y * W + x] = wt > 0 ? g[y * W + x] - s / wt : 0;
        }
    }
    return out;
}

function boxBlurHpRgb(rgba, rad = 10) {
    const W = 200, H = 280, N = W * H;
    const out = [new Float32Array(N), new Float32Array(N), new Float32Array(N)];
    const tmp = new Float32Array(N);
    const inv = 1 / (rad * 2 + 1);
    for (let c = 0; c < 3; c++) {
        for (let y = 0; y < H; y++) {
            const r = y * W;
            let s = 0;
            for (let x = -rad; x <= rad; x++) s += rgba[(r + Math.max(0, Math.min(W - 1, x))) * 4 + c];
            for (let x = 0; x < W; x++) {
                tmp[r + x] = s * inv;
                s += rgba[(r + Math.min(W - 1, x + rad + 1)) * 4 + c] - rgba[(r + Math.max(0, x - rad)) * 4 + c];
            }
        }
        for (let x = 0; x < W; x++) {
            let s = 0;
            for (let y = -rad; y <= rad; y++) s += tmp[Math.max(0, Math.min(H - 1, y)) * W + x];
            for (let y = 0; y < H; y++) {
                out[c][y * W + x] = rgba[(y * W + x) * 4 + c] - s * inv;
                s += tmp[Math.min(H - 1, y + rad + 1) * W + x] - tmp[Math.max(0, y - rad) * W + x];
            }
        }
    }
    return out;
}

function hpLumaOfRgb(hpRgb) {
    const N = 200 * 280;
    const g = new Float32Array(N);
    const r0 = hpRgb[0], g0 = hpRgb[1], b0 = hpRgb[2];
    for (let i = 0; i < N; i++) g[i] = 0.299 * r0[i] + 0.587 * g0[i] + 0.114 * b0[i];
    return g;
}

function dilateMask(mask, r = 2, w = 200, h = 280) {
    const out = new Uint8Array(w * h);
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            if (!mask[y * w + x]) continue;
            const y0 = Math.max(0, y - r), y1 = Math.min(h - 1, y + r);
            const x0 = Math.max(0, x - r), x1 = Math.min(w - 1, x + r);
            for (let yy = y0; yy <= y1; yy++) {
                for (let xx = x0; xx <= x1; xx++) out[yy * w + xx] = 1;
            }
        }
    }
    return out;
}

function maskedHpBoxNcc(hpA, hpB, maskA, maskB, [x0, y0, x1, y1], dx, dy, step = 1, clip = 40) {
    const W = 200, H = 280;
    let sa = 0, sb = 0, s2a = 0, s2b = 0, dot = 0, n = 0;
    for (let y = y0; y < y1; y += step) {
        const ya = y + dy;
        if (ya < 0 || ya >= H) continue;
        for (let x = x0; x < x1; x += step) {
            const xa = x + dx;
            if (xa < 0 || xa >= W) continue;
            const ia = ya * W + xa, ib = y * W + x;
            if ((maskA && maskA[ia]) || (maskB && maskB[ib])) continue;
            let u = hpA[ia];
            if (u > clip) u = clip; else if (u < -clip) u = -clip;
            let v = hpB[ib];
            if (v > clip) v = clip; else if (v < -clip) v = -clip;
            sa += u; sb += v; s2a += u * u; s2b += v * v; dot += u * v; n++;
        }
    }
    if (n < 30) return { c: -2, n };
    const ma = sa / n, mb = sb / n;
    const c = (dot - n * ma * mb) / Math.sqrt(Math.max(1e-6, (s2a - n * ma * ma) * (s2b - n * mb * mb)));
    return { c, n };
}

function alignHpBox(hpA, hpB, maskA, maskB, rect, maxD = 6, clip = 40) {
    let bx = 0, by = 0, best = -2;
    for (let dy = -maxD; dy <= maxD; dy += 2) {
        for (let dx = -maxD; dx <= maxD; dx += 2) {
            const r = maskedHpBoxNcc(hpA, hpB, maskA, maskB, rect, dx, dy, 2, clip);
            if (r.c > best) { best = r.c; bx = dx; by = dy; }
        }
    }
    let fx = bx, fy = by, fb = -2;
    for (let dy = by - 1; dy <= by + 1; dy++) {
        for (let dx = bx - 1; dx <= bx + 1; dx++) {
            const r = maskedHpBoxNcc(hpA, hpB, maskA, maskB, rect, dx, dy, 1, clip);
            if (r.c > fb) { fb = r.c; fx = dx; fy = dy; }
        }
    }
    return [fx, fy, fb];
}

function wcdPairwiseScore(hpQ, hpA, maskA, hpB, maskB) {
    const W = 200, H = 280;
    let bestZone = null;
    for (let zi = 0; zi < WCD_SIG_ZONES.length; zi++) {
        const z = WCD_SIG_ZONES[zi];
        const ctx = [
            Math.max(16, z[0] - 20),
            Math.max(24, z[1] - 20),
            Math.min(184, z[2] + 20),
            Math.min(256, z[3] + 20),
        ];
        const [abx, aby] = alignHpBox(hpA, hpB, maskA, maskB, ctx, 5, 40);
        const r = maskedHpBoxNcc(hpA, hpB, maskA, maskB, z, abx, aby, 1, 40);
        if (r.n >= 350 && (!bestZone || r.c < bestZone.refCorr)) {
            bestZone = { zi, rect: z, ctx, abx, aby, refCorr: r.c, nUnmasked: r.n };
        }
    }
    if (!bestZone || bestZone.refCorr > 0.86) return null;
    const { rect, ctx, abx, aby } = bestZone;
    const [qax, qay] = alignHpBox(hpQ, hpA, null, maskA, ctx, 7, 40);
    const [qbx, qby] = alignHpBox(hpQ, hpB, null, maskB, ctx, 7, 40);
    const [x0, y0, x1, y1] = rect;
    const pts = [];
    for (let y = y0; y < y1; y++) {
        const ya = y + aby;
        if (ya < 0 || ya >= H) continue;
        for (let x = x0; x < x1; x++) {
            const xa = x + abx;
            if (xa < 0 || xa >= W) continue;
            const ia = ya * W + xa, ib = y * W + x;
            if ((maskA && maskA[ia]) || (maskB && maskB[ib])) continue;
            let va = hpA[ia];
            if (va > 40) va = 40; else if (va < -40) va = -40;
            let vb = hpB[ib];
            if (vb > 40) vb = 40; else if (vb < -40) vb = -40;
            if (Math.abs(va - vb) >= 16) pts.push([xa, ya, x, y, va, vb]);
        }
    }
    if (pts.length < 40) return null;
    const scoreRef = (isB, bx, by) => {
        let best = -2;
        for (let dy = by - 2; dy <= by + 2; dy++) {
            for (let dx = bx - 2; dx <= bx + 2; dx++) {
                let mq = 0, mr = 0;
                for (let i = 0; i < pts.length; i++) {
                    const p = pts[i];
                    const rx = isB ? p[2] : p[0], ry = isB ? p[3] : p[1];
                    const qx = Math.max(0, Math.min(W - 1, rx + dx));
                    const qy = Math.max(0, Math.min(H - 1, ry + dy));
                    let vq = hpQ[qy * W + qx];
                    if (vq > 40) vq = 40; else if (vq < -40) vq = -40;
                    mq += vq;
                    mr += isB ? p[5] : p[4];
                }
                mq /= pts.length; mr /= pts.length;
                let dot = 0, nq = 0, nr = 0;
                for (let i = 0; i < pts.length; i++) {
                    const p = pts[i];
                    const rx = isB ? p[2] : p[0], ry = isB ? p[3] : p[1];
                    const qx = Math.max(0, Math.min(W - 1, rx + dx));
                    const qy = Math.max(0, Math.min(H - 1, ry + dy));
                    let vq = hpQ[qy * W + qx];
                    if (vq > 40) vq = 40; else if (vq < -40) vq = -40;
                    const u = vq - mq, v = (isB ? p[5] : p[4]) - mr;
                    dot += u * v; nq += u * u; nr += v * v;
                }
                const c = dot / Math.sqrt(Math.max(1e-6, nq * nr));
                if (c > best) best = c;
            }
        }
        return best;
    };
    const dA = scoreRef(false, qax, qay);
    const dB = scoreRef(true, qbx, qby);
    return { zi: bestZone.zi, refCorr: bestZone.refCorr, n: pts.length, dA, dB, gain: dB - dA };
}

/**
 * Local-aligned peak-isolated high-pass RGB stamp detector.
 * Aligns `plainRgba` to `stampRgba` and `qRgba` to both locally on a padded neighborhood around `rect`,
 * isolates the compact smoothed RGB difference peak inside `rect`, and scores `q` vs `plain` and `stamp`
 * on those peak pixels. Handles scale/crop offsets between catalog images (W-Stamped, Prerelease,
 * Countdown Calendar, EB Games, Pokemon Center, What's Your Favorite, and set-logo stamps).
 */
export function pokemonLocalPeakStampCheck(qRgba, plainRgba, stampRgba, rect) {
    if (!qRgba || !plainRgba || !stampRgba || !rect) return null;
    const W = 200, H = 280;
    const qR = boxBlurHpRgb(qRgba, 10);
    const pR = boxBlurHpRgb(plainRgba, 10);
    const sR = boxBlurHpRgb(stampRgba, 10);
    const qL = hpLumaOfRgb(qR), pL = hpLumaOfRgb(pR), sL = hpLumaOfRgb(sR);
    const anchor = [
        Math.max(4, rect[0] - 20),
        Math.max(24, rect[1] - 20),
        Math.min(196, rect[2] + 20),
        Math.min(260, rect[3] + 20),
    ];
    const [px, py] = alignHpBox(pL, sL, null, null, anchor, 5, 50);
    const [qpx, qpy] = alignHpBox(qL, pL, null, null, anchor, 7, 50);
    const [qsx, qsy] = alignHpBox(qL, sL, null, null, anchor, 7, 50);

    const rw = rect[2] - rect[0], rh = rect[3] - rect[1];
    if (rw < 6 || rh < 6) return null;
    const E = new Float32Array(rw * rh);
    for (let y = 0; y < rh; y++) {
        const sy = rect[1] + y, pyy = sy + py;
        if (pyy < 0 || pyy >= H) continue;
        for (let x = 0; x < rw; x++) {
            const sx = rect[0] + x, pxx = sx + px;
            if (pxx < 0 || pxx >= W) continue;
            let e = 0;
            for (let c = 0; c < 3; c++) {
                let sv = sR[c][sy * W + sx];
                if (sv > 55) sv = 55; else if (sv < -55) sv = -55;
                let pv = pR[c][pyy * W + pxx];
                if (pv > 55) pv = 55; else if (pv < -55) pv = -55;
                e += Math.abs(sv - pv);
            }
            E[y * rw + x] = e / 3;
        }
    }
    const sm = new Float32Array(rw * rh);
    let maxSm = 0;
    for (let y = 1; y < rh - 1; y++) {
        for (let x = 1; x < rw - 1; x++) {
            let s = 0;
            for (let dy = -1; dy <= 1; dy++) {
                for (let dx = -1; dx <= 1; dx++) s += E[(y + dy) * rw + (x + dx)];
            }
            const v = s / 9;
            sm[y * rw + x] = v;
            if (v > maxSm) maxSm = v;
        }
    }
    if (maxSm < 26) return null;
    const thr = Math.max(12, maxSm * 0.45);
    const pts = [];
    for (let y = 1; y < rh - 1; y++) {
        for (let x = 1; x < rw - 1; x++) {
            if (sm[y * rw + x] >= thr) {
                const sx = rect[0] + x, sy = rect[1] + y;
                const pxx = sx + px, pyy = sy + py;
                if (pyy >= 0 && pyy < H && pxx >= 0 && pxx < W) pts.push([sx, sy, pxx, pyy]);
            }
        }
    }
    if (pts.length < 20) return null;
    const rgbNccOnPts = (useS, bx, by) => {
        const rArr = useS ? sR : pR;
        const N = pts.length * 3;
        let best = -2;
        for (let dy = by - 1; dy <= by + 1; dy++) {
            for (let dx = bx - 1; dx <= bx + 1; dx++) {
                let mq = 0, mr = 0;
                for (let i = 0; i < pts.length; i++) {
                    const p = pts[i];
                    const rx = useS ? p[0] : p[2], ry = useS ? p[1] : p[3];
                    const qx = Math.max(0, Math.min(W - 1, rx + dx));
                    const qy = Math.max(0, Math.min(H - 1, ry + dy));
                    for (let c = 0; c < 3; c++) {
                        let qv = qR[c][qy * W + qx];
                        if (qv > 55) qv = 55; else if (qv < -55) qv = -55;
                        let rv = rArr[c][ry * W + rx];
                        if (rv > 55) rv = 55; else if (rv < -55) rv = -55;
                        mq += qv; mr += rv;
                    }
                }
                mq /= N; mr /= N;
                let dot = 0, nq = 0, nr = 0;
                for (let i = 0; i < pts.length; i++) {
                    const p = pts[i];
                    const rx = useS ? p[0] : p[2], ry = useS ? p[1] : p[3];
                    const qx = Math.max(0, Math.min(W - 1, rx + dx));
                    const qy = Math.max(0, Math.min(H - 1, ry + dy));
                    for (let c = 0; c < 3; c++) {
                        let qv = qR[c][qy * W + qx];
                        if (qv > 55) qv = 55; else if (qv < -55) qv = -55;
                        let rv = rArr[c][ry * W + rx];
                        if (rv > 55) rv = 55; else if (rv < -55) rv = -55;
                        const u = qv - mq, v = rv - mr;
                        dot += u * v; nq += u * u; nr += v * v;
                    }
                }
                const cc = dot / Math.sqrt(Math.max(1e-6, nq * nr));
                if (cc > best) best = cc;
            }
        }
        return best;
    };
    const cP = rgbNccOnPts(false, qpx, qpy);
    const cS = rgbNccOnPts(true, qsx, qsy);
    return { n: pts.length, maxSm, cP, cS, gain: cS - cP };
}

function pokemonBaDetailNcc(qRgba, refRgba) {
    const hpQ = maskedBoxHpLuma(qRgba, null, 4);
    const hpR = maskedBoxHpLuma(refRgba, null, 4);
    const [, , sc] = alignHpBox(hpQ, hpR, null, null, [140, 198, 194, 254], 8, 40);
    return sc;
}

/**
 * World Championship Decks signature resolver. Masks each WCD catalog ref's diagonal legal
 * banner (+2px edge halo), finds the signature zone (lower-right art, lower-left GX/ex art,
 * or lower-right Special Energy art) where two printings decorrelate in high-pass luma, and
 * scores only the signature ink pixels that differ between the two catalog images.
 * Handles both multi-WCD player pairs and 1-WCD-vs-base pairs (both promote and demote).
 */
function wcdTrace(reason, extra) {
    if (typeof globalThis.nspPokeTrace === 'function') globalThis.nspPokeTrace({ kind: 'wcd', reason, ...extra });
}

export function resolvePokemonWcdPlayer(qFeat, pool, refFeats, details = {}) {
    if (!qFeat?.rgba || !Array.isArray(pool) || pool.length < 2) {
        wcdTrace('no-input', { n: pool?.length || 0, rgba: !!qFeat?.rgba });
        return null;
    }
    const nameOf = (c) => details[c.ref]?.name || c.tuple?.[1] || '';
    const groupOf = (c) => `${details[c.ref]?.group_name || ''} ${c.tuple?.[4] || ''} ${details[c.ref]?.group_abbr || ''} ${c.tuple?.[3] || ''}`;
    const isWcd = (c) => /world championship decks/i.test(groupOf(c)) || /\bWCD\b/.test(groupOf(c)) || WCD_PLAYER_RE.test(nameOf(c));
    const numOf = (c) => details[c.ref]?.number || c.tuple?.[2] || '';
    const lead = pool[0];
    const leadNum = numOf(lead);

    // Prefer the scan's own candidate list so pack-injected 3rd players don't dilute comparisons.
    const rowPool = pool.filter((c) => c.fromRowCands);
    const source = rowPool.length >= 2 ? rowPool : pool;
    const withImg = source.filter((c) => refFeats.get(c.ref)?.rgba);
    const wcdCands = withImg.filter(isWcd);
    if (!wcdCands.length) {
        wcdTrace('not-wcd', { n: withImg.length });
        return null;
    }

    // Keep same-collector-number candidates when leadNum is present (e.g. SVI 086/198 + Riley WCD 086/198,
    // excluding unrelated different-set reprints like PAF 029/091). World Championships Deck copies often
    // carry a different set denominator in TCGplayer's catalog (e.g. Ultra Ball 135/124 vs printed 135/149),
    // so also match WCD copies that share the printed numerator.
    const numerOf = (n) => {
        const m = /^0*(\d+)(?:\/|$)/.exec(String(n || '').trim());
        return m ? m[1] : '';
    };
    const wcdBaseName = (c) => baseCardName(nameOf(c).replace(WCD_PLAYER_RE, ''));
    const leadNumer = numerOf(leadNum);
    let group;
    let crossYearFallback = false;
    if (leadNum) {
        group = withImg.filter((c) => {
            const cn = numOf(c);
            if (!cn) return isWcd(c);
            if (pokeNumsMatch(cn, leadNum)) return true;
            return isWcd(c) && leadNumer && numerOf(cn) === leadNumer;
        });
        // Same-artwork Trainer/Energy reprints across WCD years carry different collector numbers
        // (e.g. Ultra Ball 93/108 vs 99/108, Energy Switch 94/114 vs 112/114, Professor Sycamore
        // 107/122 vs 122/146). When strict number matching finds no WCD partner, compare same-base-name
        // candidates from the scan's own hash pool; `wcdPairwiseScore` still requires strong art match
        // plus signature-ink correlation.
        if (group.length < 2 || !group.some(isWcd)) {
            const leadBase = wcdBaseName(lead);
            if (leadBase) {
                const byName = withImg.filter((c) => wcdBaseName(c) === leadBase);
                if (byName.length >= 2 && byName.some(isWcd)) {
                    group = byName;
                    crossYearFallback = true;
                }
            }
        }
    } else {
        if (wcdCands.length < 2) {
            wcdTrace('no-num-single-wcd', { wcd: wcdCands.map((c) => c.ref) });
            return null;
        }
        group = wcdCands;
    }
    if (!group.some((c) => c.ref === lead.ref)) return null;
    const wcdInGroup = group.filter(isWcd);
    if (!wcdInGroup.length || group.length < 2) {
        wcdTrace('group<2', { leadNum, group: group.map((c) => c.ref) });
        return null;
    }
    if (!crossYearFallback) {
        const wcdNums = new Set(wcdInGroup.map((c) => numerOf(numOf(c)) || String(numOf(c) || '').replace(/^0+(?=\d)/, '')).filter(Boolean));
        if (wcdNums.size >= 2) {
            wcdTrace('diff-num', { leadNum, nums: [...wcdNums], group: group.map((c) => c.ref) });
            return null;
        }
    }

    const hpQ = maskedBoxHpLuma(qFeat.rgba, null, 4);
    const hpMap = new Map();
    const maskMap = new Map();
    for (const c of group) {
        const rgba = refFeats.get(c.ref).rgba;
        const mask = isWcd(c) ? dilateMask(maskWcdBanner(rgba), 2) : null;
        maskMap.set(c.ref, mask);
        hpMap.set(c.ref, maskedBoxHpLuma(rgba, mask, 4));
    }

    const leadIsWcd = isWcd(lead);
    const pairCache = new Map();
    const scorePair = (a, b) => {
        const key = `${a.ref}|${b.ref}`;
        if (pairCache.has(key)) return pairCache.get(key);
        const res = wcdPairwiseScore(hpQ, hpMap.get(a.ref), maskMap.get(a.ref), hpMap.get(b.ref), maskMap.get(b.ref));
        pairCache.set(key, res);
        return res;
    };

    const challengers = [];
    const diag = [];
    for (const c of group) {
        if (c.ref === lead.ref) continue;
        const cIsWcd = isWcd(c);
        // Only compare pairs that involve at least one WCD candidate.
        if (!leadIsWcd && !cIsWcd) continue;
        const ev = scorePair(lead, c);
        diag.push({ ref: c.ref, name: nameOf(c), isWcd: cIsWcd, ev });
        if (!ev) continue;
        let ok = false;
        if (!leadIsWcd && cIsWcd) {
            // Promoting a WCD over a plain base printing: strict bar to avoid false WCD promotions.
            ok = ev.dB >= 0.45 && ev.gain >= 0.18;
        } else if (leadIsWcd && !cIsWcd) {
            // Demoting a WCD lead to an unsigned base printing when signature ink is absent.
            ok = ev.dB >= 0.30 && ev.gain >= 0.18;
        } else {
            // Flipping between two WCD player copies.
            ok = ev.dB >= 0.35 && ev.gain >= 0.16;
        }
        if (ok) challengers.push({ c, ev, isWcd: cIsWcd });
    }

    if (!challengers.length) {
        wcdTrace('lead-wins', { lead: lead.ref, leadIsWcd, diag });
        return null;
    }

    // Condorcet / head-to-head verification: a winning challenger must not lose to another
    // candidate in `group` (e.g. prevents unsigned Power Keepers beating Tom Roos on Absol ex).
    challengers.sort((a, b) => b.ev.gain - a.ev.gain);
    let winner = null;
    for (const ch of challengers) {
        let beaten = false;
        for (const other of group) {
            if (other.ref === ch.c.ref || other.ref === lead.ref) continue;
            if (!ch.isWcd && !isWcd(other)) continue;
            const h2h = scorePair(ch.c, other);
            if (h2h && h2h.gain >= 0.10 && h2h.dB >= 0.35) {
                beaten = true;
                break;
            }
        }
        if (!beaten) {
            winner = ch;
            break;
        }
    }
    if (!winner) {
        wcdTrace('no-condorcet', { lead: lead.ref, diag });
        return null;
    }
    wcdTrace('flip', { lead: lead.ref, ref: winner.c.ref, gain: winner.ev.gain, dA: winner.ev.dA, dB: winner.ev.dB, zi: winner.ev.zi });
    return { ref: winner.c.ref, stage: 'wcd', sc: winner.ev.gain };
}

/** Deck Exclusives / Jumbo `SWS252` loses to the Black Star Promo `SWSH252` of the same card. */
function jumboBlackStarTarget(pool, details, cur, curGroup, curNum) {
    const curName = details[cur]?.name || pool[0]?.tuple?.[1] || '';
    if (!/jumbo/i.test(`${curGroup} ${curName}`)) return null;
    const promo = pool.find((c) => {
        if (!c || c.ref === cur) return false;
        const g = `${details[c.ref]?.group_name || ''} ${c.tuple?.[4] || ''}`;
        const n = details[c.ref]?.number || c.tuple?.[2] || '';
        if (/jumbo/i.test(g)) return false;
        return pokeNumsMatch(curNum, n) && /black star|promo cards/i.test(`${g} ${details[c.ref]?.name || c.tuple?.[1] || ''}`);
    });
    return promo ? { ref: promo.ref, stage: 'jumbo', sc: 0.5 } : null;
}

/**
 * Battle Academy deck stamp in the bottom-right text box (x=168..188, y=222..239 on 200x280).
 * Uses the (R + B - 2G) chroma channel with +/-4px shift so purple Mewtwo / red Charizard / yellow Pikachu
 * silhouettes separate cleanly without firing on plain text boxes.
 */
function pokemonBaCornerStampCheck(qRgba, rStampRgba, rPlainRgba) {
    if (!qRgba || !rStampRgba || !rPlainRgba) return null;
    const x0 = 168, x1 = 188, y0 = 222, y1 = 239;
    let diff = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const i = (y * 200 + x) * 4;
            const cS = Math.max(rStampRgba[i], rStampRgba[i + 1], rStampRgba[i + 2]) - Math.min(rStampRgba[i], rStampRgba[i + 1], rStampRgba[i + 2]);
            const cP = Math.max(rPlainRgba[i], rPlainRgba[i + 1], rPlainRgba[i + 2]) - Math.min(rPlainRgba[i], rPlainRgba[i + 1], rPlainRgba[i + 2]);
            diff += Math.abs(cS - cP);
            n++;
        }
    }
    if (!n || diff / n < 12) return null;
    let bestS = -1, atP = -1;
    for (let dy = -3; dy <= 2; dy++) {
        for (let dx = -4; dx <= 4; dx++) {
            let sQ = 0, sS = 0, sP = 0, cnt = 0;
            for (let y = y0; y < y1; y++) {
                for (let x = x0; x < x1; x++) {
                    const iq = ((y + dy) * 200 + (x + dx)) * 4;
                    const ir = (y * 200 + x) * 4;
                    sQ += (qRgba[iq] - qRgba[iq + 1]) + (qRgba[iq + 2] - qRgba[iq + 1]);
                    sS += (rStampRgba[ir] - rStampRgba[ir + 1]) + (rStampRgba[ir + 2] - rStampRgba[ir + 1]);
                    sP += (rPlainRgba[ir] - rPlainRgba[ir + 1]) + (rPlainRgba[ir + 2] - rPlainRgba[ir + 1]);
                    cnt++;
                }
            }
            const mQ = sQ / cnt, mS = sS / cnt, mP = sP / cnt;
            let dS = 0, dP = 0, nQ = 0, nS = 0, nP = 0;
            for (let y = y0; y < y1; y++) {
                for (let x = x0; x < x1; x++) {
                    const iq = ((y + dy) * 200 + (x + dx)) * 4;
                    const ir = (y * 200 + x) * 4;
                    const qv = ((qRgba[iq] - qRgba[iq + 1]) + (qRgba[iq + 2] - qRgba[iq + 1])) - mQ;
                    const sv = ((rStampRgba[ir] - rStampRgba[ir + 1]) + (rStampRgba[ir + 2] - rStampRgba[ir + 1])) - mS;
                    const pv = ((rPlainRgba[ir] - rPlainRgba[ir + 1]) + (rPlainRgba[ir + 2] - rPlainRgba[ir + 1])) - mP;
                    dS += qv * sv; dP += qv * pv;
                    nQ += qv * qv; nS += sv * sv; nP += pv * pv;
                }
            }
            const cS = dS / (Math.sqrt(nQ * nS) + 1e-6);
            if (cS > bestS && Math.sqrt(nQ) >= 0.42 * Math.sqrt(nS)) {
                bestS = cS;
                atP = dP / (Math.sqrt(nQ * nP) + 1e-6);
            }
        }
    }
    return { cS: bestS, cP: atP, gain: bestS - atP };
}

/**
 * Aligned RGB diff-mask stamp check between a plain catalog image (`plainRgba`) and a stamped
 * catalog image (`stampRgba`). First aligns `stampRgba` and `qRgba` to `plainRgba` on the upper/left
 * artwork (away from the lower-right stamp) so 1-2px print/crop offsets do not pollute the mask,
 * then computes RGB Pearson correlation on pixels where `|stamp - plain| >= 45` inside the
 * lower-right stamp box (checking both standard art corner `[122, 92, 196, 146]` and lower
 * Energy/Trainer/IR corner `[122, 144, 196, 194]`).
 */
export function pokemonAlignedStampRgbCheck(qRgba, plainRgba, stampRgba) {
    if (!qRgba || !plainRgba || !stampRgba) return null;
    const alignTo = (src, ref) => {
        let bx = 0, by = 0, best = 1e18;
        for (let dy = -3; dy <= 3; dy++) {
            for (let dx = -3; dx <= 3; dx++) {
                let s = 0;
                for (let y = 36; y < 126; y += 2) {
                    for (let x = 20; x < 140; x += 2) {
                        const so = ((y + dy) * 200 + (x + dx)) * 4;
                        const ro = (y * 200 + x) * 4;
                        s += Math.abs(src[so] - ref[ro]) + Math.abs(src[so + 1] - ref[ro + 1]) + Math.abs(src[so + 2] - ref[ro + 2]);
                    }
                }
                if (s < best) { best = s; bx = dx; by = dy; }
            }
        }
        return [bx, by, best / (45 * 60 * 3)];
    };
    const [sx, sy, sMad] = alignTo(stampRgba, plainRgba);
    if (sMad > 32) return null;
    const [qx, qy] = alignTo(qRgba, plainRgba);
    const collect = ([x0, y0, x1, y1]) => {
        const pts = [];
        for (let y = y0; y < y1; y++) {
            const syy = Math.max(0, Math.min(279, y + sy));
            for (let x = x0; x < x1; x++) {
                const sxx = Math.max(0, Math.min(199, x + sx));
                const po = (y * 200 + x) * 4;
                const so = (syy * 200 + sxx) * 4;
                const d = (Math.abs(stampRgba[so] - plainRgba[po])
                    + Math.abs(stampRgba[so + 1] - plainRgba[po + 1])
                    + Math.abs(stampRgba[so + 2] - plainRgba[po + 2])) / 3;
                if (d >= 45) pts.push([x, y, sxx, syy]);
            }
        }
        return pts;
    };
    const ptsUpper = collect([130, 92, 196, 143]);
    const ptsLower = collect([130, 144, 196, 194]);
    // Prefer the upper art-frame corner whenever a clear stamp exists there; fall back to lower
    // corner for Energy / Trainer / IR cards whose stamp sits below y=144.
    const pts = (ptsUpper.length >= 150 || ptsLower.length < 150) ? ptsUpper : ptsLower;
    if (pts.length < 60) return null;
    const N = pts.length * 3;
    let bestS = -2, bestB = -2;
    for (let dy = qy - 2; dy <= qy + 2; dy++) {
        for (let dx = qx - 2; dx <= qx + 2; dx++) {
            let mq = 0, mp = 0, ms = 0;
            for (let i = 0; i < pts.length; i++) {
                const [x, y, sxx, syy] = pts[i];
                const qo = (Math.max(0, Math.min(279, y + dy)) * 200 + Math.max(0, Math.min(199, x + dx))) * 4;
                const po = (y * 200 + x) * 4;
                const so = (syy * 200 + sxx) * 4;
                mq += qRgba[qo] + qRgba[qo + 1] + qRgba[qo + 2];
                mp += plainRgba[po] + plainRgba[po + 1] + plainRgba[po + 2];
                ms += stampRgba[so] + stampRgba[so + 1] + stampRgba[so + 2];
            }
            mq /= N; mp /= N; ms /= N;
            let dqp = 0, dqs = 0, nq = 0, np = 0, ns = 0;
            for (let i = 0; i < pts.length; i++) {
                const [x, y, sxx, syy] = pts[i];
                const qo = (Math.max(0, Math.min(279, y + dy)) * 200 + Math.max(0, Math.min(199, x + dx))) * 4;
                const po = (y * 200 + x) * 4;
                const so = (syy * 200 + sxx) * 4;
                for (let c = 0; c < 3; c++) {
                    const q = qRgba[qo + c] - mq;
                    const p = plainRgba[po + c] - mp;
                    const s = stampRgba[so + c] - ms;
                    dqp += q * p; dqs += q * s;
                    nq += q * q; np += p * p; ns += s * s;
                }
            }
            const cB = dqp / (Math.sqrt(nq * np) + 1e-6);
            const cS = dqs / (Math.sqrt(nq * ns) + 1e-6);
            if (cS > bestS) bestS = cS;
            if (cB > bestB) bestB = cB;
        }
    }
    return { n: pts.length, cS: bestS, cB: bestB, gain: bestS - bestB };
}

/**
 * Localized art-right stamp check (x: 100..186, y: 85..152) on pixels where the stamped catalog image
 * differs strongly from the plain catalog image (Celebrations 25th/30th Pikachu head, Scarlet & Violet /
 * Paldea Evolved set-logo stamps, Pokemon Day stamps). Validated at 10/10 upload recall and 0/19 FPs.
 */
function pokemonArtRightStampNcc(qRgba, aRgba, bRgba) {
    let bestDx = 0, bestDy = 0, bestSad = 1e18;
    for (let dy = -3; dy <= 3; dy++) {
        for (let dx = -3; dx <= 3; dx++) {
            let sad = 0;
            for (let y = 40; y < 140; y += 2) {
                for (let x = 25; x < 175; x += 2) {
                    const qo = ((y + dy) * 200 + (x + dx)) * 4;
                    const ao = (y * 200 + x) * 4;
                    sad += Math.abs(qRgba[qo] - aRgba[ao]) + Math.abs(qRgba[qo + 1] - aRgba[ao + 1]) + Math.abs(qRgba[qo + 2] - aRgba[ao + 2]);
                }
            }
            if (sad < bestSad) { bestSad = sad; bestDx = dx; bestDy = dy; }
        }
    }
    const pts = [];
    for (let y = 85; y < 152; y++) {
        for (let x = 100; x < 186; x++) {
            const o = (y * 200 + x) * 4;
            const d = (Math.abs(aRgba[o] - bRgba[o]) + Math.abs(aRgba[o + 1] - bRgba[o + 1]) + Math.abs(aRgba[o + 2] - bRgba[o + 2])) / 3;
            if (d >= 35) pts.push([x, y]);
        }
    }
    if (pts.length < 25) return null;
    let bestGain = -2, bestNA = 0, bestNB = 0, bestProj = -2;
    for (let dy = bestDy - 2; dy <= bestDy + 2; dy++) {
        for (let dx = bestDx - 2; dx <= bestDx + 2; dx++) {
            let mQ = 0, mA = 0, mB = 0;
            for (let i = 0; i < pts.length; i++) {
                const x = pts[i][0], y = pts[i][1];
                const qx = Math.max(0, Math.min(199, x + dx));
                const qy = Math.max(0, Math.min(279, y + dy));
                const qo = (qy * 200 + qx) * 4, ro = (y * 200 + x) * 4;
                mQ += 0.299 * qRgba[qo] + 0.587 * qRgba[qo + 1] + 0.114 * qRgba[qo + 2];
                mA += 0.299 * aRgba[ro] + 0.587 * aRgba[ro + 1] + 0.114 * aRgba[ro + 2];
                mB += 0.299 * bRgba[ro] + 0.587 * bRgba[ro + 1] + 0.114 * bRgba[ro + 2];
            }
            mQ /= pts.length; mA /= pts.length; mB /= pts.length;
            let dotQA = 0, dotQB = 0, nQ = 0, nA = 0, nB = 0;
            let dotDiff = 0, nQD = 0, nBD = 0;
            for (let i = 0; i < pts.length; i++) {
                const x = pts[i][0], y = pts[i][1];
                const qx = Math.max(0, Math.min(199, x + dx));
                const qy = Math.max(0, Math.min(279, y + dy));
                const qo = (qy * 200 + qx) * 4, ro = (y * 200 + x) * 4;
                const q = 0.299 * qRgba[qo] + 0.587 * qRgba[qo + 1] + 0.114 * qRgba[qo + 2] - mQ;
                const a = 0.299 * aRgba[ro] + 0.587 * aRgba[ro + 1] + 0.114 * aRgba[ro + 2] - mA;
                const b = 0.299 * bRgba[ro] + 0.587 * bRgba[ro + 1] + 0.114 * bRgba[ro + 2] - mB;
                dotQA += q * a; dotQB += q * b;
                nQ += q * q; nA += a * a; nB += b * b;
                const qd = q - a, bd = b - a;
                dotDiff += qd * bd; nQD += qd * qd; nBD += bd * bd;
            }
            const nccA = dotQA / (Math.sqrt(nQ * nA) + 1e-6);
            const nccB = dotQB / (Math.sqrt(nQ * nB) + 1e-6);
            const proj = dotDiff / (Math.sqrt(nQD * nBD) + 1e-6);
            if (nccB - nccA > bestGain) {
                bestGain = nccB - nccA;
                bestNA = nccA;
                bestNB = nccB;
                bestProj = proj;
            }
        }
    }
    return { n: pts.length, nccA: bestNA, nccB: bestNB, gain: bestGain, proj: bestProj };
}

const WOTC_SYMBOL_SETS = new Set(['Base Set', 'Base Set 2', 'Jungle', 'Fossil', 'Team Rocket']);
const WOTC_BASIC_ENERGY_RE = /^(?:Grass|Fire|Water|Lightning|Psychic|Fighting|Double Colorless)\s+Energy\b/i;
const WOTC_SYMBOL_ZONES = {
    creature: [174, 150, 192, 168],
    trainer: [154, 240, 174, 261],
    energy: [157, 13, 183, 39],
};
const WOTC_SYMBOL_ANCHORS = {
    creature: [125, 115, 192, 155],
    trainer: [140, 232, 196, 275],
    energy: [115, 8, 192, 65],
};

function wotcLuma200(rgba) {
    const g = new Float32Array(200 * 280);
    for (let i = 0; i < 200 * 280; i++) {
        const o = i * 4;
        g[i] = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
    }
    return g;
}

function wotcCardKind(det, fallbackName = '') {
    const name = det?.name || fallbackName || '';
    const ct = String(det?.card_type || '').toLowerCase();
    if (WOTC_BASIC_ENERGY_RE.test(name) || ct === 'energy') return 'energy';
    if (ct.includes('trainer') || ct.includes('item') || ct.includes('supporter') || ct.includes('stadium')) return 'trainer';
    return 'creature';
}

function wotcAlignRegionNcc(src, ref, [x0, y0, x1, y1], maxD = 10, step = 2) {
    let bx = 0, by = 0, best = -2;
    for (let dy = -maxD; dy <= maxD; dy++) {
        for (let dx = -maxD; dx <= maxD; dx++) {
            let sa = 0, sb = 0, n = 0;
            for (let y = y0; y < y1; y += step) {
                const yy = y + dy;
                if (yy < 0 || yy >= 280) continue;
                for (let x = x0; x < x1; x += step) {
                    const xx = x + dx;
                    if (xx < 0 || xx >= 200) continue;
                    sa += src[yy * 200 + xx];
                    sb += ref[y * 200 + x];
                    n++;
                }
            }
            if (n < 20) continue;
            const ma = sa / n, mb = sb / n;
            let dot = 0, na = 0, nb = 0;
            for (let y = y0; y < y1; y += step) {
                const yy = y + dy;
                if (yy < 0 || yy >= 280) continue;
                for (let x = x0; x < x1; x += step) {
                    const xx = x + dx;
                    if (xx < 0 || xx >= 200) continue;
                    const u = src[yy * 200 + xx] - ma;
                    const v = ref[y * 200 + x] - mb;
                    dot += u * v;
                    na += u * u;
                    nb += v * v;
                }
            }
            const c = dot / (Math.sqrt(na * nb) + 1e-6);
            if (c > best) { best = c; bx = dx; by = dy; }
        }
    }
    return [bx, by, best];
}

function wotcBoxNcc(a, b, [x0, y0, x1, y1], dx = 0, dy = 0) {
    let sa = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++) {
        const yy = y + dy;
        if (yy < 0 || yy >= 280) continue;
        for (let x = x0; x < x1; x++) {
            const xx = x + dx;
            if (xx < 0 || xx >= 200) continue;
            sa += a[yy * 200 + xx];
            sb += b[y * 200 + x];
            n++;
        }
    }
    if (!n) return 0;
    const ma = sa / n, mb = sb / n;
    let dot = 0, na = 0, nb = 0;
    for (let y = y0; y < y1; y++) {
        const yy = y + dy;
        if (yy < 0 || yy >= 280) continue;
        for (let x = x0; x < x1; x++) {
            const xx = x + dx;
            if (xx < 0 || xx >= 200) continue;
            const u = a[yy * 200 + xx] - ma;
            const v = b[y * 200 + x] - mb;
            dot += u * v;
            na += u * u;
            nb += v * v;
        }
    }
    return dot / (Math.sqrt(na * nb) + 1e-6);
}

function wotcEvalBlankVsSym(qG, blankG, symG, kind) {
    const zone = WOTC_SYMBOL_ZONES[kind];
    const anchor = WOTC_SYMBOL_ANCHORS[kind];
    const [bdx, bdy] = wotcAlignRegionNcc(blankG, symG, anchor, 6, 2);
    const [qdxB, qdyB, anchorNcc] = wotcAlignRegionNcc(qG, blankG, anchor, 12, 2);
    const qdx = bdx + qdxB;
    const qdy = bdy + qdyB;

    const diffs = [];
    for (let y = zone[1]; y < zone[3]; y++) {
        const yy = Math.max(0, Math.min(279, y + bdy));
        for (let x = zone[0]; x < zone[2]; x++) {
            const xx = Math.max(0, Math.min(199, x + bdx));
            diffs.push(blankG[yy * 200 + xx] - symG[y * 200 + x]);
        }
    }
    diffs.sort((a, b) => a - b);
    const medDiff = diffs[Math.floor(diffs.length * 0.35)] ?? 0;

    const inkPts = [];
    for (let y = zone[1]; y < zone[3]; y++) {
        const yy = Math.max(0, Math.min(279, y + bdy));
        for (let x = zone[0]; x < zone[2]; x++) {
            const xx = Math.max(0, Math.min(199, x + bdx));
            const excessDark = (blankG[yy * 200 + xx] - symG[y * 200 + x]) - medDiff;
            if (excessDark >= 32) inkPts.push([x, y]);
        }
    }
    if (inkPts.length < 8) return null;

    const xs = inkPts.map((p) => p[0]).sort((a, b) => a - b);
    const ys = inkPts.map((p) => p[1]).sort((a, b) => a - b);
    const mx = xs[xs.length >> 1], my = ys[ys.length >> 1];
    const core = inkPts.filter(([x, y]) => Math.abs(x - mx) <= 8 && Math.abs(y - my) <= 8);
    if (core.length < 8) return null;

    let sx0 = 200, sy0 = 280, sx1 = 0, sy1 = 0;
    for (const [x, y] of core) {
        if (x < sx0) sx0 = x;
        if (y < sy0) sy0 = y;
        if (x + 1 > sx1) sx1 = x + 1;
        if (y + 1 > sy1) sy1 = y + 1;
    }
    const tight = [
        Math.max(zone[0], sx0 - 2), Math.max(zone[1], sy0 - 2),
        Math.min(zone[2], sx1 + 2), Math.min(zone[3], sy1 + 2),
    ];
    const tw = tight[2] - tight[0], th = tight[3] - tight[1];
    const refDiff = new Float32Array(tw * th);
    const inkSet = new Set(core.map(([x, y]) => y * 200 + x));
    const bgPts = [];
    let rInkS = 0, rBgS = 0;
    for (const [x, y] of core) rInkS += symG[y * 200 + x];
    for (let y = tight[1]; y < tight[3]; y++) {
        const yy = Math.max(0, Math.min(279, y + bdy));
        for (let x = tight[0]; x < tight[2]; x++) {
            const xx = Math.max(0, Math.min(199, x + bdx));
            const d = (blankG[yy * 200 + xx] - symG[y * 200 + x]) - medDiff;
            refDiff[(y - tight[1]) * tw + (x - tight[0])] = d;
            if (!inkSet.has(y * 200 + x) && Math.abs(d) < 22) {
                bgPts.push([x, y]);
                rBgS += symG[y * 200 + x];
            }
        }
    }
    if (bgPts.length < 10) return null;
    const refInkDrop = (rBgS / bgPts.length) - (rInkS / core.length);

    const qVals = new Float32Array(tw * th);
    const evalShiftDiffNcc = (dx, dy) => {
        let sq = 0, sr = 0, n = 0;
        for (let y = tight[1]; y < tight[3]; y++) {
            const qy = y + dy, by = y + bdy;
            if (qy < 0 || qy >= 280 || by < 0 || by >= 280) return -2;
            for (let x = tight[0]; x < tight[2]; x++) {
                const qx = x + dx, bx = x + bdx;
                if (qx < 0 || qx >= 200 || bx < 0 || bx >= 200) return -2;
                const qd = blankG[by * 200 + bx] - qG[qy * 200 + qx];
                const idx = (y - tight[1]) * tw + (x - tight[0]);
                qVals[idx] = qd;
                sq += qd;
                sr += refDiff[idx];
                n++;
            }
        }
        const mq = sq / n, mr = sr / n;
        let dot = 0, nq = 0, nr = 0;
        for (let i = 0; i < n; i++) {
            const u = qVals[i] - mq, v = refDiff[i] - mr;
            dot += u * v;
            nq += u * u;
            nr += v * v;
        }
        return dot / (Math.sqrt(nq * nr) + 1e-6);
    };

    let bestDiffNcc = -2, ndx = qdx, ndy = qdy;
    for (let dy = qdy - 4; dy <= qdy + 4; dy++) {
        for (let dx = qdx - 4; dx <= qdx + 4; dx++) {
            const c = evalShiftDiffNcc(dx, dy);
            if (c > bestDiffNcc) { bestDiffNcc = c; ndx = dx; ndy = dy; }
        }
    }
    if (bestDiffNcc < -1.5) return null;

    let qInkD = 0, qBgD = 0;
    for (const [x, y] of core) {
        qInkD += blankG[(y + bdy) * 200 + (x + bdx)] - qG[(y + ndy) * 200 + (x + ndx)];
    }
    for (const [x, y] of bgPts) {
        qBgD += blankG[(y + bdy) * 200 + (x + bdx)] - qG[(y + ndy) * 200 + (x + ndx)];
    }
    const diffDrop = (qInkD / core.length) - (qBgD / bgPts.length);
    const diffRatio = refInkDrop > 10 ? diffDrop / refInkDrop : 0;
    return { anchorNcc, diffNcc: bestDiffNcc, diffDrop, diffRatio };
}

function wotcEvalSymVsSym(qG, aG, bG, kind) {
    const anchor = WOTC_SYMBOL_ANCHORS[kind];
    const [qdxA, qdyA, anA] = wotcAlignRegionNcc(qG, aG, anchor, 12, 2);
    const [qdxB, qdyB, anB] = wotcAlignRegionNcc(qG, bG, anchor, 12, 2);
    const tight = WOTC_SYMBOL_ZONES[kind];
    let nccA = -2, nccB = -2;
    for (let dy = -4; dy <= 4; dy++) {
        for (let dx = -4; dx <= 4; dx++) {
            nccA = Math.max(nccA, wotcBoxNcc(qG, aG, tight, qdxA + dx, qdyA + dy));
            nccB = Math.max(nccB, wotcBoxNcc(qG, bG, tight, qdxB + dx, qdyB + dy));
        }
    }
    return { anchorNcc: Math.min(anA, anB), nccA, nccB, gain: nccB - nccA };
}

function decidePokemonWotcSetSymbol(qRgba, pool, refFeats, details) {
    const cur = pool[0].ref;
    const curGroup = details[cur]?.group_name || pool[0].tuple?.[4] || '';
    if (!WOTC_SYMBOL_SETS.has(curGroup)) return null;
    const rf0 = refFeats.get(cur);
    if (!rf0?.rgba) return null;
    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const wotcCands = pool.slice(1).filter((c) => {
        const g = details[c.ref]?.group_name || c.tuple?.[4] || '';
        return WOTC_SYMBOL_SETS.has(g) && g !== curGroup && refFeats.get(c.ref)?.rgba;
    });
    if (!wotcCands.length) return null;

    const kind = wotcCardKind(details[cur], curName);
    const qG = wotcLuma200(qRgba);
    const aG = wotcLuma200(rf0.rgba);
    const curBlank = curGroup === 'Base Set';
    let best = null;
    for (const c of wotcCands) {
        const cGroup = details[c.ref]?.group_name || c.tuple?.[4] || '';
        const bG = wotcLuma200(refFeats.get(c.ref).rgba);
        const cBlank = cGroup === 'Base Set';
        if (curBlank && !cBlank) {
            const ev = wotcEvalBlankVsSym(qG, aG, bG, kind);
            if (ev && ev.anchorNcc >= 0.60 && ev.diffNcc >= 0.55 && ev.diffDrop >= 18 && ev.diffRatio >= 0.22) {
                if (!best || ev.diffNcc > best.sc) best = { ref: c.ref, stage: 'wotc_sym', sc: ev.diffNcc };
            }
        } else if (!curBlank && cBlank) {
            const ev = wotcEvalBlankVsSym(qG, bG, aG, kind);
            if (ev && ev.anchorNcc >= 0.70 && ev.diffNcc <= 0.25 && ev.diffDrop <= 5 && ev.diffRatio <= 0.08) {
                const sc = 1 - Math.max(0, ev.diffNcc);
                if (!best || sc > best.sc) best = { ref: c.ref, stage: 'wotc_sym', sc };
            }
        } else if (!curBlank && !cBlank && kind === 'creature') {
            const ev = wotcEvalSymVsSym(qG, aG, bG, kind);
            if (ev && ev.anchorNcc >= 0.70 && ev.nccB >= 0.78 && ev.gain >= 0.10) {
                if (!best || ev.gain > best.sc) best = { ref: c.ref, stage: 'wotc_sym', sc: ev.gain };
            }
        }
    }
    return best;
}

export function decidePokemonReprintStage3(qFeat, pool, refFeats, details = {}, ocrDecided = false) {
    if (!qFeat || !Array.isArray(pool) || pool.length < 2) return null;
    const cur = pool[0].ref;
    const wcdPick = resolvePokemonWcdPlayer(qFeat, pool, refFeats, details);
    if (wcdPick && wcdPick.ref !== cur) return wcdPick;
    const rf0 = refFeats.get(cur);

    const curName = details[cur]?.name || pool[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || pool[0].tuple?.[4] || '';
    const curNum = details[cur]?.number || pool[0].tuple?.[2] || '';
    if (!ocrDecided) {
        const jumboPick = jumboBlackStarTarget(pool, details, cur, curGroup, curNum);
        if (jumboPick) return jumboPick;
        if (!curNum && rf0?.rgba) return pokemonBaUnstampedEnergyChoice(qFeat.rgba, pool, refFeats, details);
    }
    if (!rf0 || !curNum) return null;

    if (!ocrDecided && qFeat.rgba && rf0.rgba && WOTC_SYMBOL_SETS.has(curGroup)) {
        const wotcPick = decidePokemonWotcSetSymbol(qFeat.rgba, pool, refFeats, details);
        if (wotcPick && wotcPick.ref !== cur) return wotcPick;
    }

    const STAMP_RE = /(?:\(gym\)|\b(?:stamped|stamp|celebrations?:?\s*classic collection|30th celebration|peelable ditto|holiday calendar|countdown calendar|pokemon day|eb\s*games|gamestop|best buy|pokemon center|prize pack|battle academy|trick or trade|pre-?release|promo pack|league & championship|professor program|regional championships?|international championships?|staff|southeast asia)\b)/i;
    const curStampText = `${curName} ${curGroup}`;
    const curHasStamp = STAMP_RE.test(curStampText);
    let bestStamp = null;
    const textOf = (c) => `${details[c.ref]?.name || c.tuple?.[1] || ''} ${details[c.ref]?.group_name || c.tuple?.[4] || ''}`;
    const isPlainMainTarget = (c) => {
        const txt = textOf(c);
        return !STAMP_RE.test(txt)
            && !/\((?:cosmos?|mirage)\s+holo\)/i.test(txt)
            && !/\b(?:deck exclusives|blister exclusives|miscellaneous cards|prize pack|league & championship)\b/i.test(txt);
    };

    // 30th Celebration Pikachu "30" stamp check runs before Prize Pack logo so the bright yellow
    // Pikachu head never triggers a false pp_logo short-circuit (e.g. Brock's Scouting 30th).
    const absent30Refs = new Set();
    if (qFeat.rgba) {
        const isClassic = c => /^(?:ME:\s*)?30th Celebration Classic Collection$/i.test(details[c.ref]?.group_name || c.tuple?.[4] || '');
        const classicCands = pool.slice(1).filter(isClassic);
        if (classicCands.length && isPlainMainTarget(pool[0]) && rf0.rgba) {
            const key = name => name.replace(/\s+-\s+\d+\/\d+$/, '').trim().toLowerCase();
            const pairs = classicCands.filter(c => {
                const d = details[c.ref];
                return key(d?.name || c.tuple?.[1] || '') === key(curName)
                    && pokeNumsMatch(curNum, d?.number || c.tuple?.[2]);
            });
            if (pairs.length === 1) {
                const ref = pairs[0].ref;
                const vote = pokemon30StampChoice(qFeat.rgba, rf0.rgba, ref, cur, false, refFeats.get(ref)?.rgba, true);
                if (vote?.ref === ref) return { ref, stage: 'stamp30', sc: vote.sc };
            }
            // Don't let generic stamp contrast promote these after a weak or rotated match.
            for (const c of classicCands) absent30Refs.add(c.ref);
        }
        const curIs30Deck = /30th celebration/i.test(curName) && /deck exclusives|energies/i.test(curGroup);
        if (curIs30Deck) {
            const plainPool = pool.slice(1).filter((c) => isPlainMainTarget(c) && refFeats.get(c.ref)?.rgba);
            const sameNumPlain = plainPool.filter((c) => {
                const n = details[c.ref]?.number || c.tuple?.[2] || '';
                return n && pokeNumsMatch(curNum, n);
            });
            const meeType = /^MEE:/i.test(curGroup) && pokemonBasicEnergyType(curName);
            const meePlain = meeType ? plainPool.filter(c => /^MEE:/i.test(details[c.ref]?.group_name || c.tuple?.[4] || '')) : [];
            const sameType = meePlain.find(c => pokemonBasicEnergyType(details[c.ref]?.name || c.tuple?.[1]) === meeType
                && sameNumPlain.includes(c));
            if (meeType && !sameType && meePlain.length && !ocrDecided && /^0*[1-8]$/.test(curNum)
                && pokemonEnergyCornerAbsent(qFeat.rgba, rf0.rgba)) {
                const templates = meePlain.map(c => ({
                    ref: c.ref, type: pokemonBasicEnergyType(details[c.ref]?.name || c.tuple?.[1]), rgba: refFeats.get(c.ref).rgba,
                }));
                const vote = plainEnergyChoice(qFeat.rgba, { ref: cur, type: meeType, rgba: rf0.rgba }, templates);
                if (vote) return { ref: vote.ref, stage: 'stamp30', sc: vote.sc };
            }
            const setCand = meeType && /^0*[1-8]$/.test(curNum) ? sameType : sameNumPlain[0] || plainPool[0];
            if (setCand) {
                const plain = refFeats.get(setCand.ref).rgba;
                // Yellow Pikachu on yellow Lightning may have no usable chroma mask.
                if (meeType === 'lightning' && pokemonEnergyCornerAbsent(qFeat.rgba, rf0.rgba)
                    && energySymbolScore(grayOf(qFeat.rgba, 200 * 280), plain) >= 0.90) {
                    return { ref: setCand.ref, stage: 'stamp30', sc: 0.90 };
                }
                const choice30 = pokemon30StampChoice(qFeat.rgba, plain, cur, setCand.ref, true, rf0.rgba);
                if (choice30?.decisive) {
                    if (choice30.ref === cur) return null;
                    return { ref: choice30.ref, stage: 'stamp30', sc: choice30.sc };
                }
                if (choice30 && choice30.ref !== cur) {
                    bestStamp = { sc: choice30.sc, ref: choice30.ref, stage: 'stamp30' };
                }
            }
        } else if (isPlainMainTarget(pool[0])) {
            const deck30Cands = pool.slice(1).filter((c) => {
                const cn = details[c.ref]?.name || c.tuple?.[1] || '';
                const cg = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
                if (!c.fromRowCands || !/30th celebration/i.test(cn) || !/deck exclusives/i.test(cg)) return false;
                // A 30th Celebration Deck Exclusive prints its source set's collector number (e.g. 125/132).
                // Never compare/promote it over an OCR-confirmed or different-number plain main-set card (e.g. SVI 191/198).
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                if (curNum && cNum && !pokeNumsMatch(curNum, cNum)) {
                    if (pool[0]?.ocr || pool.some((p) => p.ref !== cur && p.ref !== c.ref && isPlainMainTarget(p) && pokeNumsMatch(cNum, details[p.ref]?.number || p.tuple?.[2] || ''))) {
                        return false;
                    }
                }
                return true;
            });
            for (const deckCand of deck30Cands) {
                const deckRgba30 = refFeats.get(deckCand.ref)?.rgba || null;
                const choice30 = pokemon30StampChoice(qFeat.rgba, rf0.rgba, deckCand.ref, cur, false, deckRgba30);
                if (choice30?.decisive) {
                    if (choice30.ref === deckCand.ref) {
                        return { ref: deckCand.ref, stage: 'stamp30', sc: choice30.sc };
                    }
                    absent30Refs.add(deckCand.ref);
                } else if (choice30 && choice30.ref === deckCand.ref && (!bestStamp || choice30.sc > bestStamp.sc)) {
                    bestStamp = { sc: choice30.sc, ref: choice30.ref, stage: 'stamp30' };
                }
            }
        }
    }

    const sameNum = pool.filter((c) => {
        const n = details[c.ref]?.number || c.tuple?.[2] || '';
        return n && pokeNumsMatch(curNum, n) && refFeats.get(c.ref)?.rgba;
    });
    const ppCands = sameNum.filter((c) => PRIZE_PACK_RE.test(textOf(c)));
    if (!ppCands.length) {
        const fallbackPp = pool.find((c) => {
            const n = details[c.ref]?.number || c.tuple?.[2] || '';
            return n && pokeNumsMatch(curNum, n) && PRIZE_PACK_RE.test(textOf(c));
        });
        if (fallbackPp) ppCands.push(fallbackPp);
    }
    if (!ppCands.length && !ocrDecided) {
        const crossSetPp = pool.find((c) => PRIZE_PACK_RE.test(textOf(c)) && refFeats.get(c.ref)?.rgba);
        if (crossSetPp) ppCands.push(crossSetPp);
    }
    const NON_MAIN_PLAIN_RE = /\b(?:world championship|deck exclusives|blister exclusives|miscellaneous cards|jumbo cards|trick or trade)\b|\((?:cosmos?|mirage)\s+holo\)/i;
    const plainRef = sameNum.find((c) => !STAMP_RE.test(textOf(c)) && !NON_MAIN_PLAIN_RE.test(textOf(c)))
        || sameNum.find((c) => !STAMP_RE.test(textOf(c)) && !/deck exclusives/i.test(textOf(c)))
        || sameNum.find((c) => !STAMP_RE.test(textOf(c)));
    const absentPpRefs = new Set();
    if (ppCands.length && qFeat.rgba) {
        const rfB = plainRef ? (refFeats.get(plainRef.ref)?.rgba || null) : null;
        for (const ppCand of ppCands) {
            const rfP = refFeats.get(ppCand.ref)?.rgba || null;
            const curIsPp = cur === ppCand.ref;
            const ppVote = prizePackLogoVote(qFeat.rgba, rfP, rfB);
            let ppState = ppVote.state;
            let ppGain = Number(ppVote.q2pp || 0) - Number(ppVote.q2plain || 0);
            // When the current lead already carries a non-Prize-Pack stamp (e.g. 30th Celebration
            // Pikachu "30" on Basic Energy, which occupies the same corner), Prize Pack must also
            // beat the lead's own corner image before overriding it.
            if (ppState === 'present' && !curIsPp && curHasStamp && rf0.rgba && rf0.rgba !== rfB) {
                const vsCur = prizePackLogoVote(qFeat.rgba, rfP, rf0.rgba);
                if (vsCur.state !== 'present') ppState = vsCur.state;
                else ppGain = Math.min(ppGain, Number(vsCur.q2pp || 0) - Number(vsCur.q2plain || 0));
            }
            if (ppState === 'present') {
                return curIsPp ? null : { ref: ppCand.ref, stage: 'pp_logo', sc: Math.max(0.20, Math.min(1, ppGain || 1)) };
            }
            if (ppState === 'absent') {
                absentPpRefs.add(ppCand.ref);
                if (curIsPp) {
                    const curName = details[cur]?.name || pool[0]?.tuple?.[1] || '';
                    const curAbbr = String(details[cur]?.group_abbr || pool[0]?.tuple?.[3] || '').toUpperCase();
                    const curSetTag = curAbbr || (/\b([A-Z]{3})\b/.exec(curName)?.[1] || '');
                    const plainPool = sameNum.filter((c) => c.ref !== cur && !PRIZE_PACK_RE.test(textOf(c)) && !STAMP_RE.test(textOf(c)) && !NON_MAIN_PLAIN_RE.test(textOf(c)));
                    if (!plainPool.length) {
                        plainPool.push(...sameNum.filter((c) => c.ref !== cur && !PRIZE_PACK_RE.test(textOf(c)) && !STAMP_RE.test(textOf(c)) && !/deck exclusives/i.test(textOf(c))));
                    }
                    plainPool.sort((a, b) => {
                        const aMatch = curSetTag && String(details[a.ref]?.group_abbr || a.tuple?.[3] || '').toUpperCase() === curSetTag ? 0 : 1;
                        const bMatch = curSetTag && String(details[b.ref]?.group_abbr || b.tuple?.[3] || '').toUpperCase() === curSetTag ? 0 : 1;
                        if (aMatch !== bMatch) return aMatch - bMatch;
                        return (Number(a.d ?? 99) - Number(b.d ?? 99));
                    });
                    const target = plainPool[0] || sameNum.find((c) => c.ref !== cur && !PRIZE_PACK_RE.test(textOf(c)));
                    if (target) return { ref: target.ref, stage: 'pp_logo', sc: 1 };
                }
            }
            if (ppState === 'no_logo' && curIsPp && rfP && rfB) {
                const n = 200 * 280;
                const qG = grayOf(qFeat.rgba, n), pG = grayOf(rfP, n), bG = grayOf(rfB, n);
                const artBox = [20, 96, 100, 146];
                if (boxNcc(pG, bG, 200, artBox, 0, 0) < 0.65) {
                    const qToPl = boxNcc(qG, bG, 200, artBox, 0, 0);
                    const qToPp = boxNcc(qG, pG, 200, artBox, 0, 0);
                    if (qToPl >= 0.45 && qToPl - qToPp >= 0.15) {
                        return { ref: plainRef.ref, stage: 'pp_logo', sc: qToPl - qToPp };
                    }
                }
            }
        }
    }

    if (!curHasStamp && qFeat.rgba && rf0.rgba) {
        const baCands = pool.slice(1).filter((c) => {
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            const numOk = (cNum && pokeNumsMatch(curNum, cNum)) || (!ocrDecided && c.fromRowCands);
            return numOk
                && /\bbattle academy\b/i.test(cGroup) && !/battle academy 2024/i.test(cGroup)
                && /\bstamped\b/i.test(cName) && refFeats.get(c.ref)?.rgba;
        });
        if (baCands.length >= 1) {
            const mascotOf = (c) => {
                const nm = details[c.ref]?.name || c.tuple?.[1] || '';
                const m = /\b(pikachu|eevee|cinderace|charizard|mewtwo|raichu|armarouge|darkrai)\b/i.exec(nm);
                return m ? m[1].toLowerCase() : c.ref;
            };
            const scoredBa = [];
            for (const c of baCands) {
                const ba = pokemonBaCornerStampCheck(qFeat.rgba, refFeats.get(c.ref).rgba, rf0.rgba);
                if (!ba) continue;
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                scoredBa.push({
                    c,
                    ref: c.ref,
                    mascot: mascotOf(c),
                    sameNumMatch: Boolean(cNum && pokeNumsMatch(curNum, cNum)),
                    ...ba,
                });
            }
            if (scoredBa.length) {
                scoredBa.sort((a, b) => b.cS - a.cS);
                const top = scoredBa[0];
                const otherMascot = scoredBa.find((x) => x.mascot !== top.mascot);
                const secondOther = otherMascot ? otherMascot.cS : -1;
                const singleStrict = baCands.length === 1 || !top.sameNumMatch;
                const pass = singleStrict
                    ? (top.cS >= 0.65 && top.gain >= 0.35 && (!otherMascot || top.cS - secondOther >= 0.08))
                    : (top.cS >= 0.45 && top.gain >= 0.15 && (!otherMascot || top.cS - secondOther >= 0.08));
                if (pass) {
                    const sameMascot = scoredBa.filter((x) => x.mascot === top.mascot && top.cS - x.cS <= 0.10);
                    let chosen = top;
                    if (sameMascot.length >= 2) {
                        let bestDet = -2;
                        for (const m of sameMascot) {
                            const det = pokemonBaDetailNcc(qFeat.rgba, refFeats.get(m.ref).rgba);
                            if (det > bestDet) { bestDet = det; chosen = m; }
                        }
                    }
                    return { ref: chosen.ref, stage: 'ba_stamp', sc: chosen.cS };
                }
            }
        }
    } else if (curHasStamp && /\bbattle academy\b/i.test(curGroup) && !/battle academy 2024/i.test(curGroup) && /\bstamped\b/i.test(curName) && qFeat.rgba && rf0.rgba) {
        const plainBa = pool.slice(1).find((c) => {
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            return cNum && pokeNumsMatch(curNum, cNum)
                && !/\bbattle academy\b/i.test(cGroup)
                && !STAMP_RE.test(`${cName} ${cGroup}`)
                && refFeats.get(c.ref)?.rgba;
        });
        if (plainBa) {
            const ba = pokemonBaCornerStampCheck(qFeat.rgba, rf0.rgba, refFeats.get(plainBa.ref).rgba);
            if (ba) {
                // Positive corner stamp keeps Battle Academy, then resolves same-mascot numbered siblings (e.g. #17 vs #56).
                if (ba.cS >= 0.45 && ba.gain >= 0.15) {
                    const mascotOf = (nm) => {
                        const m = /\b(pikachu|eevee|cinderace|charizard|mewtwo|raichu|armarouge|darkrai)\b/i.exec(nm || '');
                        return m ? m[1].toLowerCase() : '';
                    };
                    const curMascot = mascotOf(curName);
                    if (curMascot) {
                        const sibs = pool.slice(1).filter((c) => {
                            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
                            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
                            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                            return cNum && pokeNumsMatch(curNum, cNum)
                                && /\bbattle academy\b/i.test(cGroup) && !/battle academy 2024/i.test(cGroup)
                                && /\bstamped\b/i.test(cName)
                                && mascotOf(cName) === curMascot
                                && refFeats.get(c.ref)?.rgba;
                        });
                        if (sibs.length >= 1) {
                            const leadDet = pokemonBaDetailNcc(qFeat.rgba, rf0.rgba);
                            let bestRef = null;
                            let bestDet = leadDet;
                            for (const s of sibs) {
                                const det = pokemonBaDetailNcc(qFeat.rgba, refFeats.get(s.ref).rgba);
                                if (det > bestDet) { bestDet = det; bestRef = s.ref; }
                            }
                            if (bestRef && bestDet >= 0.55 && bestDet - leadDet >= 0.04) {
                                return { ref: bestRef, stage: 'ba_stamp', sc: Math.max(0.50, bestDet) };
                            }
                        }
                    }
                    return null;
                }
                if (ba.gain <= -0.15 && ba.cP >= 0.60) {
                    return { ref: plainBa.ref, stage: 'ba_stamp', sc: Math.max(0.45, -ba.gain) };
                }
            }
        }
    }

    const localizedStampRect = (txt) => {
        if (/\bpokemon center\b/i.test(txt)) return [4, 110, 82, 140];
        if (/\beb\s*games\b/i.test(txt)) return [122, 114, 198, 142];
        if (/what's your favorite/i.test(txt)) return [156, 108, 199, 156];
        if (/\bw\s+stamped\b/i.test(txt)) return [142, 114, 178, 146];
        if (/\bpeelable ditto\b/i.test(txt)) return [18, 258, 34, 274];
        if (/\bpre-?release\b/i.test(txt) && !/\bstaff\b/i.test(txt)) return [100, 102, 176, 136];
        if (/\(gym\)|\bsoutheast asia\b/i.test(txt)) return [164, 112, 198, 146];
        return null;
    };
    const dittoMarkStats = (rgba) => {
        let white = 0, purple = 0;
        for (let y = 258; y < 274; y++) {
            for (let x = 18; x < 34; x++) {
                const o = (y * 200 + x) * 4;
                const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
                if (r >= 180 && g >= 180 && b >= 180 && Math.max(r, g, b) - Math.min(r, g, b) <= 38) white++;
                if (b >= g + 14 && r >= g + 8 && b >= 105) purple++;
            }
        }
        return { white, purple };
    };

    for (const c of pool.slice(1)) {
        if (absent30Refs.has(c.ref)) continue;
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
        const cStampText = `${cName} ${cGroup}`;
        const cHasStamp = STAMP_RE.test(cStampText);
        // Never use Stage 3 stamp gradient fallback to flip a 30th Celebration main-set card onto a Cosmos Holo / Blister Exclusive twin.
        if (curHasStamp && cHasStamp && (/blister exclusives/i.test(cGroup) || /\((?:cosmos?|mirage)\s+holo\)/i.test(cName))) continue;
        const sameMiscGroup = Boolean(cGroup && curGroup && cGroup === curGroup && /miscellaneous cards/i.test(cGroup));
        const sameGroupStampPair = Boolean(
            cGroup && curGroup && cGroup === curGroup
            && (
                (sameMiscGroup && (curHasStamp || cHasStamp))
                || ((curHasStamp !== cHasStamp) && (/energies/i.test(cGroup) || /peelable ditto|30th celebration/i.test(`${curName} ${cName}`) || /pokemon center/i.test(`${curStampText} ${cStampText}`)))
            )
        );
        const sameMiscCosmos = sameMiscGroup && curHasStamp && !cHasStamp && /\((?:cosmos?|mirage)\s+holo\)/i.test(cName);
        const cDemoteOk = !/deck exclusives|blister exclusives/i.test(cGroup) && (!/\((?:cosmos?|mirage)\s+holo\)/i.test(cName) || sameMiscCosmos);
        if (!cNum || !pokeNumsMatch(curNum, cNum) || (cGroup && curGroup && cGroup === curGroup && !sameGroupStampPair)) continue;
        if (absentPpRefs.has(c.ref) || (curHasStamp && PRIZE_PACK_RE.test(cStampText))) continue;
        if (ocrDecided && !curHasStamp && !cHasStamp && /\((?:cosmos?|mirage)\s+holo\)|what's your favorite stamp|pokemon league/i.test(cName) && !/trick or trade/i.test(cGroup)) {
            continue;
        }
        const rfX = refFeats.get(c.ref);
        if (!rfX) continue;

        // Pokemon GO Peelable Ditto replaces the crisp white [F] regulation mark at [18..34, 258..274]
        // with a purple Ditto silhouette. Separate by white-vs-purple pixel counts so Reverse Holo
        // fire/water textures above the footer cannot alias onto Peelable Ditto.
        if (/\bpeelable ditto\b/i.test(`${curName} ${cName}`) && (curHasStamp !== cHasStamp) && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const plainRgba = curHasStamp ? rfX.rgba : rf0.rgba;
            const dittoRgba = curHasStamp ? rf0.rgba : rfX.rgba;
            const qM = dittoMarkStats(qFeat.rgba);
            const pM = dittoMarkStats(plainRgba);
            const dM = dittoMarkStats(dittoRgba);
            if (dM.purple >= 6 && pM.white >= 6) {
                if (curHasStamp && qM.white >= 6 && qM.purple <= 2) {
                    const sc = 0.65;
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                } else if (!curHasStamp && qM.purple >= 6 && qM.white <= 2) {
                    const sc = 0.65;
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
                continue;
            }
        }

        const curDeck = /deck exclusives/i.test(curGroup);
        const cDeck = /deck exclusives/i.test(cGroup);
        const isTotStamp = /trick or trade/i.test(`${curStampText} ${cStampText}`);
        const setSideText = curDeck ? cStampText : curStampText;
        const setSideIsRegular = !/\b(?:stamped|prize pack|battle academy|trick or trade|pre-?release|promo pack|miscellaneous|league & championship)\b/i.test(setSideText);
        // Deck Exclusives vs the main set is a finish (Normal / Cracked Ice), not a stamp —
        // except 30th Celebration deck products which carry a prominent yellow Pikachu "30" stamp.
        if (curDeck !== cDeck && setSideIsRegular && !curHasStamp && !cHasStamp && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const deckSide = curDeck ? { rgba: rf0.rgba, name: curName, tuple: pool[0].tuple, ref: cur }
                : { rgba: rfX.rgba, name: cName, tuple: c.tuple, ref: c.ref };
            const setRef = curDeck ? c.ref : cur;
            const setTuple = curDeck ? c.tuple : pool[0].tuple;
            const choice = pokemonDeckFinishChoice(qFeat.rgba, deckSide.rgba, deckSide.name, deckSide.tuple, deckSide.ref, setRef, setTuple, {
                leadIsDeck: curDeck,
                deckD: curDeck ? pool[0].d : c.d,
                setD: curDeck ? c.d : pool[0].d,
            });
            if (choice && choice.ref !== cur && (!bestStamp || choice.sc > bestStamp.sc)) {
                bestStamp = { sc: choice.sc, ref: choice.ref, stage: 'deck_finish' };
            }
            continue;
        }

        if (!curHasStamp && !cHasStamp) continue;
        if (!curHasStamp && /battle academy 2024/i.test(cGroup)) continue;

        // Distinct stamped variants in Miscellaneous Cards & Products (e.g. Prerelease [Staff] vs Pokemon Center Exclusive).
        if (sameMiscGroup && curHasStamp && cHasStamp && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const rect = localizedStampRect(cStampText) || localizedStampRect(curStampText);
            if (rect) {
                const pk = pokemonLocalPeakStampCheck(qFeat.rgba, rf0.rgba, rfX.rgba, rect);
                if (pk && pk.cS >= 0.45 && pk.gain >= 0.25) {
                    const sc = Math.max(pk.cS, 0.72);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
            }
            continue;
        }

        // Pikachu pumpkin under the art frame. The step runs only when that symbol is on the ToT art.
        if (isTotStamp && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const plainRgba = curHasStamp ? rfX.rgba : rf0.rgba;
            const stampRgba = curHasStamp ? rf0.rgba : rfX.rgba;
            const pk = pokemonPikachuStampCheck(qFeat.rgba, plainRgba, stampRgba);
            let totDecided = false;
            if (pk && pk.refCorr <= PIKACHU_EXISTS_MAX) {
                const present = pk.cT >= 0.42 && pk.gain >= 0.10;
                const absent = pk.gain <= -0.15 && pk.cB >= 0.50;
                if (present && !curHasStamp && cHasStamp) {
                    // Beats a deck-finish swap (sc 0.5) when the same card is also a Deck Exclusives holo.
                    const sc = Math.max(pk.cT, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    totDecided = true;
                } else if (present && curHasStamp && !cHasStamp) {
                    // Confirm a ToT lead when the Pikachu pumpkin is clearly present so downstream set-pill
                    // rules (which see the reprinted SV base pill) cannot demote it back to the base set.
                    const sc = Math.max(pk.cT, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: cur, stage: 'stamp' };
                    totDecided = true;
                } else if (absent && curHasStamp && !cHasStamp && !/deck exclusives/i.test(cGroup)) {
                    const sc = Math.max(0.21, -pk.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    totDecided = true;
                }
            }
            // When glare degrades the tight pikachu high-pass box on a ToT lead, confirm absence
            // via the broader lower-right set-stamp box or aligned RGB diff mask.
            if (!totDecided && curHasStamp && !cHasStamp && !/deck exclusives/i.test(cGroup)) {
                const st = pokemonSetStampCheck(qFeat.rgba, plainRgba, stampRgba);
                const rgb = pokemonAlignedStampRgbCheck(qFeat.rgba, plainRgba, stampRgba);
                const stAbsent = st && st.refCorr <= SET_STAMP_EXISTS_MAX && st.gain <= -0.15 && st.cB >= 0.55;
                const rgbAbsent = rgb && rgb.gain <= -0.16 && rgb.cB >= 0.45;
                if (stAbsent || rgbAbsent) {
                    const sc = Math.max(0.21, stAbsent ? -st.gain : 0, rgbAbsent ? -rgb.gain : 0);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
            }
            continue;
        }

        // Holiday / Countdown Calendar (snowflake stamp) and Pokemon Day (logo stamp): check lower-right/left art,
        // under-art right, and full-art/IR lower-right windows with shift-aligned decorrelation.
        const isHolidayOrDay = /\b(?:holiday calendar|countdown calendar|pokemon day)\b/i.test(`${curStampText} ${cStampText}`);
        if (isHolidayOrDay && curHasStamp !== cHasStamp && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const plainRgba = curHasStamp ? rfX.rgba : rf0.rgba;
            const stampRgba = curHasStamp ? rf0.rgba : rfX.rgba;
            const hc = pokemonHolidayDayStampCheck(qFeat.rgba, plainRgba, stampRgba);
            if (hc && hc.refCorr <= 0.68) {
                const present = hc.cS >= 0.56 && hc.gain >= 0.15;
                const absent = hc.gain <= -0.15 && hc.cB >= 0.45;
                if (present && !curHasStamp && cHasStamp) {
                    const sc = Math.max(hc.cS, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                } else if (absent && curHasStamp && !cHasStamp && !/deck exclusives/i.test(cGroup)) {
                    const sc = Math.max(0.21, -hc.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                }
                continue;
            }
            // Compact snowflake (e.g. Countdown Calendar) where the larger holiday window keeps refCorr > 0.68.
            const pkCal = pokemonLocalPeakStampCheck(qFeat.rgba, plainRgba, stampRgba, [144, 106, 186, 142]);
            if (pkCal) {
                if (!curHasStamp && cHasStamp && pkCal.cS >= 0.45 && pkCal.gain >= 0.22) {
                    const sc = Math.max(pkCal.cS, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                } else if (curHasStamp && !cHasStamp && cDemoteOk && pkCal.gain <= -0.20 && pkCal.cP >= 0.35) {
                    const sc = Math.max(0.21, -pkCal.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
                continue;
            }
        }

        // Expansion set-logo stamp / Celebrations Pikachu head / Pokemon Day / store-exclusive / Prerelease / W-stamped / WYF badge.
        const pairStampText = `${curStampText} ${cStampText}`;
        const isSetStamp = /(?:\(gym\)|\b(?:stamped|stamp|celebrations?:?\s*classic collection|30th celebration|pokemon day|eb\s*games|gamestop|best buy|pokemon center|pre-?release|what's your favorite|southeast asia)\b)/i.test(pairStampText)
            && !/\b(?:battle academy|prize pack|trick or trade)\b/i.test(pairStampText);
        if (isSetStamp && curHasStamp !== cHasStamp && qFeat.rgba && rf0.rgba && rfX.rgba) {
            const plainRgba = curHasStamp ? rfX.rgba : rf0.rgba;
            const stampRgba = curHasStamp ? rf0.rgba : rfX.rgba;
            const stampSide = curHasStamp ? curStampText : cStampText;
            const pcPair = /\bpokemon center\b/i.test(stampSide);
            const twmPair = !pcPair && /\btwilight\s+masquerade\s+stamp(?:ed)?\b/i.test(stampSide);
            const twmDemote = curHasStamp && !cHasStamp && cDemoteOk && twmPair
                && (String(details[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase() === 'TWM'
                    || /twilight\s+masquerade/i.test(cGroup));
            if (twmDemote) {
                let pk = null;
                for (const rect of TWILIGHT_MASQUERADE_RECTS) {
                    const hit = pokemonLocalPeakStampCheck(qFeat.rgba, plainRgba, stampRgba, rect);
                    if (hit && (!pk || hit.maxSm > pk.maxSm)) pk = hit;
                }
                if (pk && pk.cP >= 0.65 && pk.gain <= -0.50) {
                    const sc = Math.max(0.21, -pk.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
                continue;
            }
            if (!curHasStamp && cHasStamp && twmPair) {
                let pk = null;
                for (const rect of TWILIGHT_MASQUERADE_RECTS) {
                    const hit = pokemonLocalPeakStampCheck(qFeat.rgba, plainRgba, stampRgba, rect);
                    if (hit && (!pk || hit.maxSm > pk.maxSm)) pk = hit;
                }
                if (pk && pk.cS >= 0.45 && pk.gain >= 0.22) {
                    const sc = Math.max(pk.cS, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                }
                continue;
            }
            const locRect = pcPair ? POKEMON_CENTER_RECTS[0] : localizedStampRect(stampSide);
            if (locRect) {
                const rects = pcPair ? POKEMON_CENTER_RECTS : [locRect];
                let pk = null;
                for (const rect of rects) {
                    const hit = pokemonLocalPeakStampCheck(qFeat.rgba, plainRgba, stampRgba, rect);
                    if (hit && (!pk || hit.maxSm > pk.maxSm)) pk = hit;
                }
                if (pk) {
                    const present = pk.cS >= 0.45 && pk.gain >= 0.22;
                    const absent = pk.gain <= -0.20 && pk.cP >= 0.30;
                    if (present && !curHasStamp && cHasStamp) {
                        const sc = Math.max(pk.cS, 0.62);
                        if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                        continue;
                    } else if (absent && curHasStamp && !cHasStamp && cDemoteOk) {
                        // Prefer a same-Misc Cosmos Holo twin over a non-cosmos set card when its local match is strong.
                        const sc = Math.max(0.21, -pk.gain) + (sameMiscCosmos ? 0.05 : 0);
                        if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                        continue;
                    }
                    // Localized stamp check evaluated cleanly and did not confirm a flip: skip noisy fallback
                    // on W-stamped / Prerelease / EB Games / Pokemon Center / What's Your Favorite pairs.
                    continue;
                }
            }
            if (!curHasStamp && cHasStamp) {
                const ar = pokemonArtRightStampNcc(qFeat.rgba, rf0.rgba, rfX.rgba);
                if (ar && ar.nccB >= 0.72 && ar.gain >= 0.25 && ar.proj >= 0.72) {
                    const sc = Math.max(ar.nccB, 0.72);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                }
            }
            const st = pokemonSetStampCheck(qFeat.rgba, plainRgba, stampRgba);
            if (st && st.refCorr <= SET_STAMP_EXISTS_MAX) {
                const present = st.cS >= 0.55 && st.gain >= 0.15;
                const absent = st.gain <= -0.15 && st.cB >= 0.45;
                if (present && !curHasStamp && cHasStamp) {
                    const sc = Math.max(st.cS, 0.62);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                } else if (absent && curHasStamp && !cHasStamp && cDemoteOk) {
                    const sc = Math.max(0.21, -st.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                }
            }
            if (curHasStamp && !cHasStamp && cDemoteOk) {
                const rgb = pokemonAlignedStampRgbCheck(qFeat.rgba, plainRgba, stampRgba);
                if (rgb && rgb.gain <= -0.15 && rgb.cB >= 0.45) {
                    const sc = Math.max(0.21, -rgb.gain);
                    if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
                    continue;
                }
            }
            if (st && st.refCorr <= SET_STAMP_EXISTS_MAX) continue;
        }
        if (sameMiscCosmos) continue;

        const vs = dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, [[0.50, 0.68]]);
        const sv = stampRegionVote(qFeat, rf0, rfX, [[0.50, 0.68]], 0.50, 0.92, 12);
        const isArtRightPromo = /\b(?:league & championship|professor program|regional championships?|international championships?|staff|pre-?release)\b/i.test(`${curStampText} ${cStampText}`);
        const vsArt = isArtRightPromo ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, [[0.35, 0.55]]) : { v3: 0, frac: 0, d: 0 };
        const svArt = isArtRightPromo ? stampRegionVote(qFeat, rf0, rfX, [[0.35, 0.55]], 0.50, 0.95, 12) : { v: 0, frac: 0, d: 0 };
        const svTot = isTotStamp ? stampRegionVote(qFeat, rf0, rfX, STAMP_TOT_ART, 0.68, 0.94, 10) : { v: 0, frac: 0, d: 0 };
        const hasLowerStamp = /\b(?:battle academy|stamped)\b/i.test(`${curStampText} ${cStampText}`);
        const vsLo = hasLowerStamp ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, [[0.68, 0.85]]) : { v3: 0, frac: 0, d: 0 };

        // Trick or Trade lead with no separable pumpkin falls back to the art-band vote.
        if (isTotStamp && curHasStamp) {
            const pumpkinAbsent = svTot.v >= 0.12 && svTot.frac >= 0.60 && svTot.d >= 2.2 && !cHasStamp;
            if (pumpkinAbsent) {
                const sc = svTot.v;
                if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
            }
            continue;
        }

        const cIsArtRightOnly = /\b(?:league & championship|professor program|regional championships?|international championships?|staff)\b/i.test(cStampText)
            && !/\b(?:stamped|prize pack|battle academy|trick or trade|pre-?release|promo pack)\b/i.test(cStampText);
        const cIsBaPromo = !curHasStamp && /\bbattle academy\b/i.test(cStampText);
        const okDg = ((!cIsArtRightOnly && !cIsBaPromo && vs.v3 >= 0.55 && vs.frac >= 0.83 && vs.d >= 1.1) && (curHasStamp || sv.v >= 0.25))
            || (vsLo.v3 >= 0.55 && vsLo.frac >= 0.83 && vsLo.d >= 1.1 && curHasStamp)
            || (vsArt.v3 >= 0.70 && vsArt.frac >= 0.90 && vsArt.d >= 1.5 && svArt.v >= 0.40 && curHasStamp && !cHasStamp);
        const okCh = (!cIsArtRightOnly && !cIsBaPromo && sv.v >= 0.25 && sv.frac >= 0.75 && sv.d >= 4.0 && vs.v3 >= 0.30 && (sv.v >= 0.30 || vs.frac >= 0.90))
            || (!curHasStamp && !cIsBaPromo && /\b(?:pre-?release|stamped)\b/i.test(cStampText) && sv.v >= 0.20 && sv.frac >= 0.65 && sv.d >= 4.9);

        if (okDg || okCh) {
            const sc = Math.max(vs.v3, vsLo.v3, vsArt.v3, sv.v, svTot.v);
            if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref, stage: 'stamp' };
        }
    }

    // Keep-gate: a Battle Academy 2022 / Prize Pack / League & Championship / Professor Program / store-exclusive lead
    // stands only on positive stamp evidence.
    if (!bestStamp && !ocrDecided && /battle academy 2022|prize pack|league & championship|professor program|eb\s*games|gamestop|best buy|pokemon center/i.test(curStampText)) {
        const plains = pool.slice(1).filter((c) => {
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            return cNum && pokeNumsMatch(curNum, cNum) && !(cGroup && curGroup && cGroup === curGroup)
                && !STAMP_RE.test(`${cName} ${cGroup}`) && !/^deck exclusives$/i.test(cGroup) && refFeats.get(c.ref);
        });
        if (plains.length === 1) {
            const rfP = refFeats.get(plains[0].ref);
            const vsK = dgVote(qFeat.dg, rfP.dg, rf0.dg, 12, [[0.50, 0.68]]);
            const svK = stampRegionVote(qFeat, rfP, rf0, [[0.50, 0.68]], 0.50, 0.92, 12);
            const vsLoK = dgVote(qFeat.dg, rfP.dg, rf0.dg, 12, [[0.68, 0.85]]);
            const vsArtK = dgVote(qFeat.dg, rfP.dg, rf0.dg, 12, [[0.35, 0.55]]);
            const keep = (vsK.v3 >= 0.55 && vsK.frac >= 0.83 && vsK.d >= 1.1)
                || (vsLoK.v3 >= 0.55 && vsLoK.frac >= 0.83 && vsLoK.d >= 1.1)
                || (vsArtK.v3 >= 0.55 && vsArtK.frac >= 0.83 && vsArtK.d >= 1.1)
                || (svK.v >= 0.25 && svK.frac >= 0.75 && svK.d >= 4.0 && vsK.v3 >= 0.30 && (svK.v >= 0.30 || vsK.frac >= 0.90));
            if (!keep) bestStamp = { sc: 0, ref: plains[0].ref, stage: 'stamp' };
        }
    }
    return bestStamp;
}
