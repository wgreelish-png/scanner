/**
 * variants/yugioh.js — Dedicated single-image 1st Edition vs Unlimited detection for Yu-Gi-Oh! (tcgp:2).
 *
 * Combines two orthogonal physical signals on a Yu-Gi-Oh! card:
 *  1. Classic under-art left edition line (0.10..0.30, 0.727..0.762) vs right set-code line
 *     (0.66..0.90, 0.727..0.762), minus 0.5x middle under-art Pendulum guard (0.34..0.62, 0.727..0.762)
 *     so Pendulum scale boxes never masquerade as "1st Edition" text.
 *  2. Eye of Anubis bottom-right corner stamp gold vs silver chroma (0.89..0.955, 0.918..0.965)
 *     relative to its adjacent bottom-border background (0.81..0.87, 0.918..0.965).
 *     Every 1st Edition Yu-Gi-Oh! card (including Series 9+ where "1st Edition" moved to the bottom
 *     border) has a GOLD Eye of Anubis stamp; Unlimited cards have a SILVER Eye of Anubis stamp.
 */

import { toWorkSurface, patchTexture, findVariant, extractReprintFeatures, CARD_W, CARD_H } from './common.js';
import { canonNumber, cropPixels } from '../../core/ocr/layouts.js';

export const GAME_KEY = 'tcgp:2';

export const YGO_ED_CLASSIC_RECT = [0.10, 0.727, 0.30, 0.762];
export const YGO_MID_GUARD_RECT = [0.34, 0.727, 0.62, 0.762];
export const YGO_SETCODE_RECT = [0.66, 0.727, 0.90, 0.762];
export const YGO_EYE_STAMP_RECT = [0.89, 0.918, 0.955, 0.965];
export const YGO_EYE_BG_RECT = [0.81, 0.918, 0.87, 0.965];
export const YGO_ED_MODERN_RECT = [0.15, 0.915, 0.36, 0.950];
export const YGO_BOT_BG_RECT = [0.42, 0.915, 0.62, 0.950];

function meanYellowB(surf, rect) {
    const { W, H, R, G, Bl } = surf;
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
            sum += 0.5 * (R[i] + G[i]) - Bl[i];
            cnt++;
        }
    }
    return cnt ? sum / cnt : 0;
}

function hStrokeRow(L, y, x0, x1) {
    let s = 0;
    const row = y * 200;
    for (let x = x0; x < x1; x++) {
        s += Math.abs(2 * L[row + x] - L[row + x - 1] - L[row + x + 1]);
    }
    return s / (x1 - x0);
}

function hStrokeBand(L, y0, h, x0, x1) {
    let s = 0;
    for (let y = y0; y < y0 + h; y++) s += hStrokeRow(L, y, x0, x1);
    return s / h;
}

/**
 * Evaluate 1st Edition vs Unlimited on a Yu-Gi-Oh! work surface.
 */
export function detectYugiohEdition(scanSurf) {
    if (!scanSurf || scanSurf.clip > 0.08) {
        return { edition: null, confidence: 0, reason: 'clipped_or_empty', metrics: null };
    }
    const { L } = scanSurf;

    const tEd = patchTexture(scanSurf, YGO_ED_CLASSIC_RECT);
    const tMid = patchTexture(scanSurf, YGO_MID_GUARD_RECT);
    const tSc = patchTexture(scanSurf, YGO_SETCODE_RECT);
    const tMod = patchTexture(scanSurf, YGO_ED_MODERN_RECT);
    const tBotBg = patchTexture(scanSurf, YGO_BOT_BG_RECT);

    const rawRatio = tEd / (tSc + 1.0);
    const netRatio = Math.max(0, tEd - 0.65 * tMid) / (tSc + 1.0);
    const modNet = tMod - tBotBg;

    const eyeB = meanYellowB(scanSurf, YGO_EYE_STAMP_RECT);
    const bgB = meanYellowB(scanSurf, YGO_EYE_BG_RECT);
    const eyeGold = eyeB - bgB;

    // 1. Self-anchored under-art set-code band (height 4 in y=194..213) using horizontal stroke |d2L/dx2|.
    // Covers both standard Monster cards (y~198..206) and older Spell/Trap cards whose art frame sits slightly lower (y~209..213).
    // Guard against Pendulum Monster cards (Series 9+): their Pendulum Effect text box occupies y=178..202 with bright
    // interior background and dense multi-line strokes, and Pendulum cards NEVER carry classic under-art "1st Edition".
    let pendRows = 0;
    for (let y = 178; y <= 202; y++) {
        let hiL = 0;
        const r = y * 200;
        for (let x = 44; x < 156; x++) if (L[r + x] > 140) hiL++;
        if (hiL > 85 && hStrokeRow(L, y, 44, 156) > 15) pendRows++;
    }

    let bestUnderY = 205, bestUnderScore = -999;
    for (let y = 194; y <= 213; y++) {
        const r = hStrokeBand(L, y, 4, 134, 180);
        const m = hStrokeBand(L, y, 4, 76, 126);
        const sc = r - 1.8 * m;
        if (sc > bestUnderScore) { bestUnderScore = sc; bestUnderY = y; }
    }
    const uLeft = hStrokeBand(L, bestUnderY, 4, 20, 62);
    const uMid = hStrokeBand(L, bestUnderY, 4, 76, 126);
    const uRight = hStrokeBand(L, bestUnderY, 4, 134, 180);
    const uNet = Math.max(0, uLeft - uMid);
    const uRatio = uNet / Math.max(uRight - uMid, 5.0);
    const isPendulum = pendRows >= 3 && !(uMid <= 8.5 && uRight >= 18.0 && uRight >= uMid * 2.5);

    // 2. Self-anchored modern bottom footer band (height 4 in y=266..276, strictly below ATK/DEF + Pendulum set-code line at y<=265).
    // Measures two quiet gaps: g1 (x=72..85, clear after "1st Edition" even on wide "©2020 Studio Dice/..." footers)
    // and g2 (x=94..110, clear after "LIMITED EDITION" on "©1996 KAZUKI TAKAHASHI" footers).
    const scanBotBand = (yLo, yHi, requireBalanced = false) => {
        let by = yLo, bs = -999, found = false;
        for (let y = yLo; y <= yHi; y++) {
            const pass = hStrokeBand(L, y, 4, 8, 34);
            const mod = hStrokeBand(L, y, 4, 36, 70);
            const g1 = hStrokeBand(L, y, 4, 72, 85);
            const g2 = hStrokeBand(L, y, 4, 94, 110);
            const gap = Math.min(g1, g2);
            const copy = hStrokeBand(L, y, 4, 112, 174);
            if (requireBalanced && (pass < 12.0 || copy < 12.0 || copy > pass * 2.5)) continue;
            const leftAnchor = Math.max(pass, mod * 0.75);
            const sc = Math.min(leftAnchor, copy) + 0.35 * (pass + copy) - 1.8 * gap;
            if (!found || sc > bs) { bs = sc; by = y; found = true; }
        }
        return { y: by, score: bs, found };
    };
    let bestBotY = scanBotBand(266, 276).y;
    let bPass = hStrokeBand(L, bestBotY, 4, 8, 34);
    let bMod = hStrokeBand(L, bestBotY, 4, 36, 70);
    let bLim = hStrokeBand(L, bestBotY, 4, 72, 92);
    let bGap1 = hStrokeBand(L, bestBotY, 4, 72, 85);
    let bGap2 = hStrokeBand(L, bestBotY, 4, 94, 110);
    let bBg = Math.min(bGap1, bGap2);
    let bCopy = hStrokeBand(L, bestBotY, 4, 112, 174);
    // High-cropped cards (e.g. PGL2 Gold Secret) can place the bottom footer at y=262..265.
    // Only probe above y=266 when the standard band lacks a footer and the card is not Pendulum,
    // requiring balanced passcode + copyright anchors so ATK/DEF never hijacks the footer row.
    if (!isPendulum && (bCopy < 10.0 || (bPass < 10.0 && bMod < 15.0))) {
        const hiBot = scanBotBand(262, 265, true);
        if (hiBot.found) {
            bestBotY = hiBot.y;
            bPass = hStrokeBand(L, bestBotY, 4, 8, 34);
            bMod = hStrokeBand(L, bestBotY, 4, 36, 70);
            bLim = hStrokeBand(L, bestBotY, 4, 72, 92);
            bGap1 = hStrokeBand(L, bestBotY, 4, 72, 85);
            bGap2 = hStrokeBand(L, bestBotY, 4, 94, 110);
            bBg = Math.min(bGap1, bGap2);
            bCopy = hStrokeBand(L, bestBotY, 4, 112, 174);
        }
    }
    // Skewed quads can tilt the bottom footer ~6px across x (e.g. passcode + "1st Edition" at y=275,
    // copyright at y=269). Allow bCopy within ±6px of bestBotY when left passcode + edition are strong.
    if (bPass >= 30 && bMod >= 30 && bMod >= bBg * 3) {
        const yLo = Math.max(262, bestBotY - 6);
        const yHi = Math.min(276, bestBotY + 6);
        for (let yy = yLo; yy <= yHi; yy++) {
            const c = hStrokeBand(L, yy, 4, 112, 174);
            if (c > bCopy) bCopy = c;
        }
    }
    const bRef = Math.max(bPass, bCopy * 0.65, 6.0);
    const bModNet = Math.max(0, bMod - bBg);
    const bModRatio = bMod / bRef;

    const isLimitedBot = bLim >= 20.0 && bMod >= 20.0 && bLim >= bGap2 * 2.0 && bMod >= bGap2 * 2.0 && bCopy >= 12.0;

    // Require quiet under-art middle so glare-speckled webcam scans never masquerade as classic "1st Edition".
    const underArtQuiet = uMid <= 7.0 || (uMid <= 12.0 && uLeft >= uMid * 2.2);
    const isSyntheticClassicStamp =
        !isPendulum &&
        tEd >= 12.0 &&
        tMid < 2.0 &&
        netRatio >= 0.75 &&
        uRight < 4.0 &&
        bPass < 4.0 &&
        bCopy < 4.0;

    const isClassic1st =
        (!isPendulum &&
            underArtQuiet &&
            ((uRatio >= 0.35 &&
                uNet >= 4.0 &&
                uRight >= 7.5 &&
                (eyeB >= 6.0 || (uRatio >= 0.55 && uNet >= 7.0))) ||
                (uNet >= 8.0 && uLeft >= uMid * 2.8 && uRatio >= 0.22))) ||
        isSyntheticClassicStamp;

    const isModern1st =
        bModRatio >= 0.45 &&
        bModNet >= 7.5 &&
        bCopy >= 10.0 &&
        bMod >= bBg * 1.85 &&
        (bPass >= 10.0 || (bMod >= 25.0 && bMod >= bGap1 * 2.5));
    // Reject modern false-1st reads where bMod is weak relative to passcode and gap1 has ink.
    const isFalseModern1st = isModern1st && bMod < 0.65 * bPass && bMod < 1.4 * bGap1 && bGap1 >= 10.0 && uNet < 4.0;
    const modern1stOk = isModern1st && !isFalseModern1st;

    const classicEmpty = isPendulum || uRatio < 0.25 || uNet < 3.0;
    const modernEmpty = !isLimitedBot && (isFalseModern1st || bModRatio < 0.30 || bModNet < 4.5 || bMod < bBg * 1.45);
    const cleanBlankBothZones = classicEmpty && modernEmpty && bPass >= 11.0 && bCopy >= 10.0;

    const metrics = {
        tEd, tMid, tSc, tMod, tBotBg, modNet, rawRatio, netRatio, eyeB, bgB, eyeGold,
        isPendulum, pendRows, bestUnderY, uLeft, uMid, uRight, uNet, uRatio,
        bestBotY, bPass, bMod, bLim, bGap1, bGap2, bBg, bCopy, bModNet, bModRatio,
    };

    if (isLimitedBot) {
        return {
            edition: 'Limited',
            confidence: 0.94,
            reason: 'modern_bottom_limited_edition_text',
            metrics,
        };
    }

    if (isClassic1st || modern1stOk) {
        return {
            edition: '1st Edition',
            confidence: (uRatio >= 0.6 || bModRatio >= 0.6) ? 0.94 : 0.88,
            reason: isClassic1st ? 'under_art_1st_edition_text' : 'modern_bottom_1st_edition_text',
            metrics,
        };
    }

    // Pendulum bottom-bar 1st Edition recovery when tight crop shifts copyright out of the default band (bCopy < 8).
    if (isPendulum && bCopy < 8.0) {
        let bestS = -1, bestY = -1, bestG1 = 999, bestP = 0, bestC = 0;
        for (let y = 258; y <= 276; y++) {
            const s = hStrokeBand(L, y, 4, 36, 70);
            if (s > bestS) {
                bestS = s;
                bestY = y;
                bestG1 = hStrokeBand(L, y, 4, 72, 85);
                bestP = hStrokeBand(L, y, 4, 8, 34);
                bestC = hStrokeBand(L, y, 4, 112, 174);
            }
        }
        if (bestY >= 262 && bestY <= 265 && bestS >= Math.max(20.0, 3.0 * bestG1) && bestP >= 15.0 && bestC >= 12.0) {
            return {
                edition: '1st Edition',
                confidence: 0.90,
                reason: 'pendulum_bottom_1st_edition_text',
                metrics,
            };
        }
    }

    if (cleanBlankBothZones || (classicEmpty && modernEmpty && eyeB < 8.0 && (tSc >= 6.0 || uRight >= 6.0 || bPass >= 8.0 || bCopy >= 8.0))) {
        return {
            edition: 'Unlimited',
            confidence: cleanBlankBothZones ? 0.92 : 0.86,
            reason: 'empty_edition_zone_and_silver_anubis',
            metrics,
        };
    }

    return { edition: null, confidence: 0, reason: 'inconclusive_edition', metrics };
}

/**
 * Main entry point for Yu-Gi-Oh! single-image variant resolution when on 'Any' scan.
 */
export function resolveYugiohVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    candidates = [],
}) {
    if (!candidates.length) return null;
    const top = candidates[0];
    const vars = Array.isArray(top.variants) ? top.variants : [];
    const has1st = vars.some((v) => String(v.label).includes('1st Edition'));
    const hasLim = vars.some((v) => String(v.label).includes('Limited'));
    const hasUnl = vars.some((v) => String(v.label).includes('Unlimited'));
    if ((!has1st && !hasLim) || !hasUnl) return null;

    const scanSurf = toWorkSurface(scanRgba, scanW, scanH);
    const ed = detectYugiohEdition(scanSurf);
    if (!ed.edition) return null;

    const v =
        ed.edition === 'Limited'
            ? (findVariant(vars, (x) => String(x.label).includes('Limited'))
                || findVariant(vars, (x) => String(x.label).includes('1st Edition')))
            : ed.edition === '1st Edition'
                ? (findVariant(vars, (x) => String(x.label).includes('1st Edition'))
                    || findVariant(vars, (x) => String(x.label).includes('Limited')))
                : findVariant(vars, (x) => String(x.label).includes('Unlimited'));
    if (!v) return null;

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

function ygoArtVersion(name) {
    return /\(\s*version\s+(\d+)\s*\)/i.exec(name)?.[1] || '';
}

/**
 * YGO Base Card Name Normalization:
 * Removes parenthetical tags like (Blue), (Red), (Green), (Purple), (UTR), (CR), (QCSR), etc.,
 * normalizes leading "Token:" vs trailing "Token", and strips trailing " - " card number suffixes
 * so same-name reprints share one pool. Keep numbered art versions distinct:
 * LCKC-EN001 has multiple versions on both sides of the copyright split.
 */
export function ygoBaseCardName(name) {
    let s = String(name || '')
        .replace(/\s*\([^)]*\)\s*/g, ' ')
        .replace(/\s*\[[^\]]*\]\s*/g, ' ')
        .trim();
    // Trailing printed set code only (" - LC06-EN004"). Card names that themselves
    // contain " - " (ZW - Pegasus Twin Saber) stay intact.
    s = s.replace(/\s+-\s+[A-Z0-9]{2,6}-[A-Z0-9]{2,8}\b/gi, '').trim();
    s = s.replace(/\bred-eyes b\.\s*dragon\b/gi, 'red-eyes black dragon');
    const isToken = /^token\s*:/i.test(s) || /\btoken$/i.test(s);
    s = s.replace(/^token\s*:\s*/i, '').replace(/\s+token$/i, '').trim();
    const norm = s.toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
    const base = isToken && norm ? `${norm} token` : norm;
    const version = ygoArtVersion(name);
    return version ? `${base} version ${version}` : base;
}

const CONFUSABLE_GROUPS = [
    '0ODQ',
    '1IL7T',
    '2Z',
    '5S',
    '8B',
    '6G',
    'UV',
    'CG',
    'FP',
    'RNM',
    'D0O',
];

const CHAR_COST_LUT = (() => {
    const lut = new Float32Array(128 * 128);
    lut.fill(1.0);
    for (let i = 0; i < 128; i++) lut[i * 128 + i] = 0.0;
    lut['N'.charCodeAt(0) * 128 + 'D'.charCodeAt(0)] = 0.45;
    lut['D'.charCodeAt(0) * 128 + 'N'.charCodeAt(0)] = 0.45;
    for (const g of CONFUSABLE_GROUPS) {
        for (let i = 0; i < g.length; i++) {
            const ci = g.charCodeAt(i);
            for (let j = 0; j < g.length; j++) {
                if (i === j) continue;
                lut[ci * 128 + g.charCodeAt(j)] = 0.35;
            }
        }
    }
    return lut;
})();

function charCost(a, b) {
    if (a === b) return 0;
    const ca = a.charCodeAt(0), cb = b.charCodeAt(0);
    if (ca < 128 && cb < 128) return CHAR_COST_LUT[ca * 128 + cb];
    return 1.0;
}

let _dpPrev = new Float32Array(64);
let _dpCurr = new Float32Array(64);

function weightedEditDist(s, t) {
    const m = s.length, n = t.length;
    if (n + 1 > _dpPrev.length) {
        const cap = Math.max(n + 1, _dpPrev.length * 2);
        _dpPrev = new Float32Array(cap);
        _dpCurr = new Float32Array(cap);
    }
    let prev = _dpPrev, curr = _dpCurr;
    for (let j = 0; j <= n; j++) prev[j] = j;
    for (let i = 1; i <= m; i++) {
        const ca = s.charCodeAt(i - 1);
        const rowOff = ca < 128 ? ca * 128 : -1;
        curr[0] = i;
        for (let j = 1; j <= n; j++) {
            const cb = t.charCodeAt(j - 1);
            const cost = (ca === cb) ? 0 : ((rowOff >= 0 && cb < 128) ? CHAR_COST_LUT[rowOff + cb] : 1.0);
            const del = prev[j] + 1;
            const ins = curr[j - 1] + 1;
            const sub = prev[j - 1] + cost;
            curr[j] = del < ins ? (del < sub ? del : sub) : (ins < sub ? ins : sub);
        }
        const tmp = prev; prev = curr; curr = tmp;
    }
    return prev[n];
}

function normAlphaNum(s) {
    return String(s || '').toUpperCase().replace(/[^A-Z0-9-]/g, '');
}

function toDigits(s) {
    return String(s || '').toUpperCase()
        .replace(/[OQD]/g, '0')
        .replace(/[IL]/g, '1')
        .replace(/Z/g, '2')
        .replace(/S/g, '5')
        .replace(/B/g, '8')
        .replace(/G/g, '6');
}

function foldPrefixConfusables(s) {
    return String(s || '').toUpperCase()
        .replace(/O/g, '0')
        .replace(/[IL]/g, '1');
}

// Straightened 600x840 OCR crops for all 4 Yu-Gi-Oh! set-code positions:
//  - Standard Monster/Spell/Trap (Modern Series 9-12): right side under art frame
//  - Standard Monster/Spell/Trap (Classic Series 1-8): right side slightly lower under art frame
//  - Link Monster: shifted left of the bottom-right red Link arrow
//  - Pendulum Monster: bottom-left inside the Monster text box
export const YGO_OCR_REGIONS = [
    [0.65, 0.696, 0.26, 0.032],
    [0.66, 0.704, 0.25, 0.032],
    [0.65, 0.715, 0.26, 0.034],
    [0.65, 0.726, 0.26, 0.034],
    [0.65, 0.736, 0.27, 0.034],
    [0.65, 0.748, 0.27, 0.034],
    [0.65, 0.760, 0.27, 0.034],
    [0.52, 0.703, 0.28, 0.032],
    [0.52, 0.714, 0.28, 0.032],
    [0.06, 0.892, 0.28, 0.034],
    [0.04, 0.898, 0.31, 0.042],
    [0.06, 0.902, 0.28, 0.034],
    [0.05, 0.922, 0.30, 0.045],
];

/**
 * Resolve Yu-Gi-Oh! candidate set codes against OCR text lines extracted from `YGO_OCR_REGIONS`.
 * Returns `{ number, conf, hits, decidedRef }` when a candidate set code is clearly matched.
 */
export function matchYugiohCandidatesByOcr(cands = [], ocrTexts = []) {
    if (!Array.isArray(cands) || !cands.length || !Array.isArray(ocrTexts) || !ocrTexts.length) return null;
    const leadNameId = cands[0]?.name_id;
    const sameNamePool = leadNameId != null && leadNameId >= 0
        ? cands.filter((c) => c?.name_id === leadNameId)
        : cands;
    const evalPool = sameNamePool.length >= 2 ? sameNamePool : cands;
    const byCanon = new Map();
    for (const c of evalPool) {
        const raw = String(c?.number || '').trim();
        const canon = canonNumber(raw);
        if (!raw || !canon) continue;
        const sc = scoreCandidateSetCodeOcr(raw, ocrTexts);
        const cur = byCanon.get(canon);
        if (!cur) {
            byCanon.set(canon, { canon, number: raw, score: sc.score, reason: sc.reason, refs: [c.ref] });
        } else {
            if (!cur.refs.includes(c.ref)) cur.refs.push(c.ref);
            if (sc.score > cur.score) {
                cur.score = sc.score;
                cur.reason = sc.reason;
                cur.number = raw;
            }
        }
    }
    const ranked = [...byCanon.values()].sort((a, b) => b.score - a.score);
    if (!ranked.length) return null;
    const top = ranked[0];
    const second = ranked[1] || { score: 0 };
    if (top.score >= 60 && top.score - second.score >= 8) {
        return {
            number: canonNumber(top.number),
            rawNumber: top.number,
            conf: Math.min(0.99, top.score / 100),
            hits: top.refs,
            decidedRef: top.refs.length === 1 ? top.refs[0] : null,
            reason: top.reason,
        };
    }
    return null;
}

/** exact / digitNorm / prefixDigitNorm (already gap >= 8). Fuzzy echo reasons do not lock a set code. */
export function ygoVerifiedFullCode(reason) {
    return /^(?:exact|digitNorm|prefixDigitNorm):/.test(String(reason || ''));
}

/**
 * Check direct REC against a ygoOcrPool-style list (ref, number, name_id).
 * Pass row.cands as the third argument before injecting text into the desk
 * resolver: setPenalty alone must not break a mixed-rarity tie (CRBR-EN010).
 */
export function ygoVerifiedSetCodeText(pool, reads, candidates = []) {
    const same = pool.filter(c => c.name_id === pool[0]?.name_id);
    if (same.length < 2) return '';
    let number = '';
    const lines = [];
    for (const read of reads) {
        const line = String(read?.text || '').trim();
        if (!line) continue;
        const hit = matchYugiohCandidatesByOcr(same, [line]);
        if (!hit || hit.conf < 0.90 || !ygoVerifiedFullCode(hit.reason)) continue;
        if (number && number !== hit.number) return '';
        number = hit.number;
        lines.push(line);
    }
    if (!number) return '';
    const rarities = new Set(candidates.filter(c => canonNumber(c.tuple?.[2] || c.number || '') === number)
        .map(c => c.tuple?.[5] || c.rarity).filter(Boolean));
    if (rarities.size > 1) return '';
    return lines.join('\n');
}

const _ygoOcrPairMemo = new Map();
const _YGO_OCR_PAIR_MEMO_MAX = 4096;

function _scoreYgoSingleLine(rawCode, prefix, rightRegion, rawNumPart, canonNumPart, fullNoDash, fullCanon, rawText) {
    const key = `${rawCode}\x00${rawText}`;
    const hit = _ygoOcrPairMemo.get(key);
    if (hit !== undefined) return hit;

    const clean = normAlphaNum(rawText);
    let res;
    if (clean.length < 3) {
        res = { score: 0, reason: '', terminal: false };
    } else {
        const cleanNoDash = clean.replace(/-/g, '');
        if (cleanNoDash.length > 14) {
            res = { score: 0, reason: '', terminal: false };
        } else {
            const hasSetContext = clean.includes('-') || /EN|FN|EM|CN|[0-9]{2,}/.test(cleanNoDash);
            const headLen = prefix.length + rightRegion.length;

            if (cleanNoDash.includes(fullNoDash) || cleanNoDash.includes(fullCanon)) {
                res = { score: 100, reason: `exact:${rawText}`, terminal: true };
            } else if (cleanNoDash.length >= headLen + 2
                && (() => {
                    const cleanDigitTail = cleanNoDash.slice(0, headLen) + toDigits(cleanNoDash.slice(headLen));
                    return cleanDigitTail.includes(fullNoDash) || cleanDigitTail.includes(fullCanon);
                })()) {
                res = { score: 95, reason: `digitNorm:${rawText}`, terminal: true };
            } else if (!clean.includes('-') && cleanNoDash.length >= headLen + 3
                && (() => {
                    const pIdx = cleanNoDash.indexOf(prefix);
                    if (pIdx >= 0 && pIdx + prefix.length + 1 + rightRegion.length < cleanNoDash.length) {
                        const stray = cleanNoDash[pIdx + prefix.length];
                        if (rightRegion || !/^[AEFGIKPS]$/.test(stray)) {
                            const collapsed = cleanNoDash.slice(pIdx, pIdx + prefix.length)
                                + cleanNoDash.slice(pIdx + prefix.length + 1);
                            const collapsedDigitTail = collapsed.slice(0, headLen) + toDigits(collapsed.slice(headLen));
                            return collapsedDigitTail === fullNoDash || collapsedDigitTail === fullCanon;
                        }
                    }
                    return false;
                })()) {
                res = { score: 94, reason: `digitNorm:${rawText}`, terminal: true };
            } else if (prefix.length >= 3 && (() => {
                const dashIdxPre = clean.indexOf('-');
                if ((dashIdxPre < 0 || dashIdxPre === prefix.length) && cleanNoDash.length >= headLen + 1) {
                    const cleanPrefix = cleanNoDash.slice(0, prefix.length);
                    const cleanRegion = cleanNoDash.slice(prefix.length, headLen);
                    if (cleanRegion === rightRegion) {
                        const cleanTail = toDigits(cleanNoDash.slice(headLen));
                        const foldedCand = foldPrefixConfusables(cleanPrefix) + cleanRegion + cleanTail;
                        const foldedFullNoDash = foldPrefixConfusables(prefix) + rightRegion + rawNumPart;
                        const foldedFullCanon = foldPrefixConfusables(prefix) + rightRegion + canonNumPart;
                        return foldedCand === foldedFullNoDash || foldedCand === foldedFullCanon;
                    }
                }
                return false;
            })()) {
                res = { score: 95, reason: `prefixDigitNorm:${rawText}`, terminal: true };
            } else {
                let bestFullDist = 99;
                for (const targetFull of [fullNoDash, fullCanon]) {
                    if (!targetFull) continue;
                    for (let wLen = Math.max(4, targetFull.length - 2); wLen <= Math.min(cleanNoDash.length, targetFull.length + 2); wLen++) {
                        for (let i = 0; i + wLen <= cleanNoDash.length; i++) {
                            const sub = cleanNoDash.slice(i, i + wLen);
                            const d = weightedEditDist(sub, targetFull);
                            if (d < bestFullDist) bestFullDist = d;
                        }
                    }
                }

                let bestPrefixDist = 99;
                const dashIdx = clean.indexOf('-');
                if (dashIdx >= 3) {
                    const left = clean.slice(Math.max(0, dashIdx - 5), dashIdx).replace(/-/g, '');
                    bestPrefixDist = weightedEditDist(left, prefix);
                }
                if (hasSetContext) {
                    for (let wLen = Math.max(3, prefix.length - 1); wLen <= Math.min(cleanNoDash.length, prefix.length + 1); wLen++) {
                        for (let i = 0; i <= Math.min(3, cleanNoDash.length - wLen); i++) {
                            const sub = cleanNoDash.slice(i, i + wLen);
                            const d = weightedEditDist(sub, prefix);
                            if (d < bestPrefixDist) bestPrefixDist = d;
                        }
                    }
                }

                const tailZone = dashIdx >= 0 ? clean.slice(dashIdx + 1) : cleanNoDash.slice(Math.max(0, prefix.length));
                const tailLangMatch = tailZone.match(/^(EN|FR|DE|IT|PT|SP|JP|AE|KR|TC|SC)(?=[A-Z0-9])/);
                const tailLetters = tailLangMatch ? tailLangMatch[1] : (tailZone.match(/^[A-Z]{1,2}(?=[0-9])/) || [''])[0];
                let regionPenalty = 0;
                if (dashIdx >= 0) {
                    if (rightRegion && !tailLetters) {
                        regionPenalty = rightRegion.length * 6;
                    } else if (!rightRegion && tailLetters.length >= 2) {
                        regionPenalty = tailLetters.length * 6;
                    } else if (rightRegion && tailLetters && rightRegion !== tailLetters) {
                        regionPenalty = weightedEditDist(tailLetters, rightRegion) * 5;
                    }
                }

                let bestNumDist = 99;
                let tailDigits = '';
                if (rawNumPart.length >= 2 || canonNumPart.length >= 1) {
                    const numZone = dashIdx >= 0 ? tailZone.slice(tailLetters.length) : cleanNoDash.slice(Math.max(0, cleanNoDash.length - 5));
                    tailDigits = toDigits(numZone);
                    for (const targetNum of [rawNumPart, canonNumPart]) {
                        if (!targetNum) continue;
                        for (let wLen = Math.max(1, targetNum.length - 1); wLen <= Math.min(tailDigits.length, targetNum.length + 1); wLen++) {
                            for (let i = 0; i + wLen <= tailDigits.length; i++) {
                                const sub = tailDigits.slice(i, i + wLen);
                                const d = weightedEditDist(sub, targetNum);
                                if (d < bestNumDist) bestNumDist = d;
                            }
                        }
                    }
                }

                let score = 0;
                if (bestFullDist <= 2.5 && bestPrefixDist <= 1.5) {
                    score = Math.max(score, Math.min(89, 92 - bestFullDist * 10 - regionPenalty * 0.5));
                }
                if (bestPrefixDist <= 1.0 && bestNumDist <= 1.0) {
                    score = Math.max(score, 88 - bestPrefixDist * 10 - bestNumDist * 10 - regionPenalty - Math.min(4, bestFullDist * 1.5));
                } else if (bestPrefixDist <= 0.8 && hasSetContext) {
                    score = Math.max(score, 72 - bestPrefixDist * 15 - regionPenalty);
                } else if (bestPrefixDist <= 1.4 && bestNumDist <= 1.5 && hasSetContext) {
                    score = Math.max(score, 74 - bestPrefixDist * 10 - bestNumDist * 8 - regionPenalty);
                } else if (bestPrefixDist <= 1.0 && dashIdx >= 3 && regionPenalty === 0 && tailLetters && (!tailDigits || rawNumPart.startsWith(tailDigits))) {
                    score = Math.max(score, 62 - bestPrefixDist * 10);
                }

                res = score > 0
                    ? { score, reason: `${rawText}(full=${bestFullDist.toFixed(1)},pre=${bestPrefixDist.toFixed(1)},num=${bestNumDist.toFixed(1)},regPen=${regionPenalty.toFixed(1)})`, terminal: false }
                    : { score: 0, reason: '', terminal: false };
            }
        }
    }

    if (_ygoOcrPairMemo.size >= _YGO_OCR_PAIR_MEMO_MAX) {
        _ygoOcrPairMemo.clear();
    }
    _ygoOcrPairMemo.set(key, res);
    return res;
}

export function scoreCandidateSetCodeOcr(candNumber, ocrTexts) {
    const rawCode = String(candNumber || '').toUpperCase().trim();
    if (!rawCode.includes('-')) return { score: 0, reason: '' };
    const textList = Array.isArray(ocrTexts) ? ocrTexts : (typeof ocrTexts === 'string' && ocrTexts ? [ocrTexts] : []);
    const [prefix, rightPart] = rawCode.split('-');
    const fullNoDash = rawCode.replace(/[^A-Z0-9]/g, '');
    const fullCanon = canonNumber(rawCode).toUpperCase().replace(/[^A-Z0-9]/g, '');
    const langMatch = rightPart.match(/^(EN|FR|DE|IT|PT|SP|JP|AE|KR|TC|SC)(?=[A-Z0-9])/);
    const rightRegion = langMatch ? langMatch[1] : (rightPart.match(/^[A-Z]{1,2}(?=[0-9])/) || [''])[0];
    const rawNumPart = rightPart.slice(rightRegion.length);
    const canonNumPart = rawNumPart.replace(/^0+(?=[0-9])/, '');

    let bestScore = 0;
    let bestReason = '';

    for (const rawText of textList) {
        const r = _scoreYgoSingleLine(rawCode, prefix, rightRegion, rawNumPart, canonNumPart, fullNoDash, fullCanon, rawText);
        if (r.terminal) return { score: r.score, reason: r.reason };
        if (r.score > bestScore) {
            bestScore = r.score;
            bestReason = r.reason;
        }
    }
    return { score: bestScore, reason: bestReason };
}

function zdotRect(pA, pB, x0, y0, x1, y1, dy, dx) {
    const W = 200, H = 280, n = (x1 - x0) * (y1 - y0);
    let sA = 0, sB = 0;
    for (let y = y0; y < y1; y++) {
        const qy = Math.max(0, Math.min(H - 1, y + dy)) * W, ry = y * W;
        for (let x = x0; x < x1; x++) {
            const qx = Math.max(0, Math.min(W - 1, x + dx));
            sA += pA[qy + qx]; sB += pB[ry + x];
        }
    }
    const mA = sA / n, mB = sB / n;
    let dot = 0, nA = 0, nB = 0;
    for (let y = y0; y < y1; y++) {
        const qy = Math.max(0, Math.min(H - 1, y + dy)) * W, ry = y * W;
        for (let x = x0; x < x1; x++) {
            const qx = Math.max(0, Math.min(W - 1, x + dx));
            const a = pA[qy + qx] - mA, b = pB[ry + x] - mB;
            dot += a * b; nA += a * a; nB += b * b;
        }
    }
    return dot / (Math.sqrt(nA * nB) + 1e-6);
}

function normPatch(plane, x0, y0, x1, y1, dy, dx) {
    const W = 200, H = 280, w = x1 - x0, h = y1 - y0, n = w * h;
    const out = new Float32Array(n);
    let s = 0, k = 0;
    for (let y = y0; y < y1; y++) {
        const yy = Math.max(0, Math.min(H - 1, y + dy)) * W;
        for (let x = x0; x < x1; x++) {
            const xx = Math.max(0, Math.min(W - 1, x + dx));
            const v = plane[yy + xx]; out[k++] = v; s += v;
        }
    }
    const m = s / n;
    let sq = 0;
    for (let i = 0; i < n; i++) { out[i] -= m; sq += out[i] * out[i]; }
    const nr = Math.sqrt(sq / n) || 1;
    for (let i = 0; i < n; i++) out[i] /= nr;
    return out;
}

export function alignToRef(qFeat, rFeat, dyMin = -8, dyMax = 16, dxMin = -6, dxMax = 6) {
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.ygoAlignToRef && qFeat?.hp1 && qFeat?.hp3 && rFeat?.hp1 && rFeat?.hp3) {
        return ncv.ygoAlignToRef(qFeat.hp1, qFeat.hp3, rFeat.hp1, rFeat.hp3, dyMin, dyMax, dxMin, dxMax);
    }
    let best = -1e9, bdy = 0, bdx = 0;
    for (let dy = dyMin; dy <= dyMax; dy++) {
        for (let dx = dxMin; dx <= dxMax; dx++) {
            const c = 0.5 * zdotRect(qFeat.hp1, rFeat.hp1, 25, 188, 185, 218, dy, dx)
                + 0.5 * zdotRect(qFeat.hp3, rFeat.hp3, 25, 188, 185, 218, dy, dx);
            if (c > best) { best = c; bdy = dy; bdx = dx; }
        }
    }
    let fBest = -1e9, fdy = bdy, fdx = bdx;
    for (let dy = bdy - 1; dy <= bdy + 1; dy++) {
        for (let dx = bdx - 1; dx <= bdx + 1; dx++) {
            const c = 0.5 * zdotRect(qFeat.hp1, rFeat.hp1, 105, 196, 184, 210, dy, dx)
                + 0.5 * zdotRect(qFeat.hp3, rFeat.hp3, 105, 196, 184, 210, dy, dx);
            if (c > fBest) { fBest = c; fdy = dy; fdx = dx; }
        }
    }
    return { dy: fdy, dx: fdx, corr: fBest, frameCorr: best };
}

const _ygoAlignMemo = new WeakMap();
const _ygoBandMemo = new WeakMap();

function _alignToRefCached(qFeat, rFeat, dyMin = -8, dyMax = 8, dxMin = -6, dxMax = 6) {
    let m1 = _ygoAlignMemo.get(qFeat);
    if (!m1) { m1 = new WeakMap(); _ygoAlignMemo.set(qFeat, m1); }
    let m2 = m1.get(rFeat);
    if (!m2) { m2 = new Map(); m1.set(rFeat, m2); }
    const k = `${dyMin},${dyMax},${dxMin},${dxMax}`;
    const hit = m2.get(k);
    if (hit) return hit;
    const res = alignToRef(qFeat, rFeat, dyMin, dyMax, dxMin, dxMax);
    m2.set(k, res);
    return res;
}

export function ygoSetCodeVote2(qFeat, aFeat, bFeat) {
    const alA = _alignToRefCached(qFeat, aFeat);
    const alB = _alignToRefCached(qFeat, bFeat);
    const alBA = _alignToRefCached(bFeat, aFeat, -5, 5, -4, 4);
    const patches = [
        [136, 199, 160, 207], // set prefix
        [158, 199, 182, 207], // card number
        [134, 198, 182, 208], // full standard set code
        [110, 198, 158, 208], // Link monster set code
    ];
    let sa = 0, sb = 0, dab = 0, wins = 0, tot = 0;
    const fitsA = [], fitsB = [];
    for (const [x0, y0, x1, y1] of patches) {
        for (const ch of ['hp1', 'hp3']) {
            const qA = normPatch(qFeat[ch], x0, y0, x1, y1, alA.dy, alA.dx);
            const qB = normPatch(qFeat[ch], x0, y0, x1, y1, alB.dy, alB.dx);
            const A = normPatch(aFeat[ch], x0, y0, x1, y1, 0, 0);
            const B = normPatch(bFeat[ch], x0, y0, x1, y1, 0, 0);
            const B_in_A = normPatch(bFeat[ch], x0, y0, x1, y1, alBA.dy, alBA.dx);
            let dA = 0, dB = 0;
            for (let i = 0; i < A.length; i++) { dA += qA[i] * A[i]; dB += qB[i] * B[i]; }
            fitsA.push(dA / A.length); fitsB.push(dB / B.length);
            const diffs = [];
            for (let i = 0; i < A.length; i++) {
                const d = Math.abs(A[i] - B_in_A[i]);
                if (d > 0.35) diffs.push({ i, d });
            }
            diffs.sort((x, y) => y.d - x.d);
            for (const cell of diffs.slice(0, 50)) {
                const ca = Math.abs(qA[cell.i] - A[cell.i]);
                const cb = Math.abs(qA[cell.i] - B_in_A[cell.i]);
                sa += ca; sb += cb; dab += cell.d;
                if (cb < ca) wins++;
                tot++;
            }
        }
    }
    const stdFitA = (fitsA[0] + fitsA[1] + fitsA[2] + fitsA[3] + fitsA[4] + fitsA[5]) / 6;
    const stdFitB = (fitsB[0] + fitsB[1] + fitsB[2] + fitsB[3] + fitsB[4] + fitsB[5]) / 6;
    const lnkFitA = (fitsA[6] + fitsA[7]) / 2;
    const lnkFitB = (fitsB[6] + fitsB[7]) / 2;
    return {
        v: (sa - sb) / (dab + 1e-6),
        frac: tot ? wins / tot : 0,
        stdFitA, stdFitB, stdD: stdFitB - stdFitA,
        lnkFitA, lnkFitB, lnkD: lnkFitB - lnkFitA,
        alA, alB,
    };
}

/**
 * Locate the 4-row under-art set-code strip on a 200x280 Yu-Gi-Oh! card by maximizing
 * horizontal second-difference stroke energy in the right code zone (x=136..182) minus
 * the blank middle strip (x=70..120). Horizontal frame borders cancel out under d²L/dx².
 */
function ygoFindSetCodeBand(rgba) {
    if (!rgba || rgba.length < YGO_W * YGO_H * 4) return null;
    const hit = _ygoBandMemo.get(rgba);
    if (hit) return hit;
    const L = new Float32Array(YGO_W * YGO_H);
    for (let i = 0, p = 0; i < YGO_W * YGO_H; i++, p += 4) {
        L[i] = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
    }
    const rowE = (y, x0, x1) => {
        let s = 0;
        const r = y * YGO_W;
        for (let x = x0; x < x1; x++) s += Math.abs(L[r + x - 1] - 2 * L[r + x] + L[r + x + 1]);
        return s / (x1 - x0);
    };
    let bestY = 200;
    let bestSc = -1e9;
    for (let y = 194; y <= 212; y++) {
        let rE = 0;
        let mE = 0;
        for (let dy = 0; dy < 4; dy++) {
            rE += rowE(y + dy, 136, 182);
            mE += rowE(y + dy, 70, 120);
        }
        const sc = rE - 1.5 * mE;
        if (sc > bestSc) {
            bestSc = sc;
            bestY = y;
        }
    }
    const out = { L, y: bestY, sc: bestSc };
    _ygoBandMemo.set(rgba, out);
    return out;
}

/**
 * Pure horizontal-gradient (dL/dx) normalized correlation between two self-anchored 4-row
 * set-code strips (x=138..182). Horizontal art/text-box borders have dL/dx = 0, isolating
 * only the vertical glyph strokes of the set code.
 */
function ygoGlyphCorr(qBand, rBand) {
    if (!qBand || !rBand) return -1;
    const qL = qBand.L;
    const rL = rBand.L;
    const x0 = 138;
    const x1 = 182;
    const w = x1 - x0;
    const h = 4;
    const rGrad = new Float32Array(w * h);
    let rMean = 0;
    for (let ry = 0; ry < h; ry++) {
        const row = (rBand.y + ry) * YGO_W;
        for (let rx = 0; rx < w; rx++) {
            const v = rL[row + x0 + rx + 1] - rL[row + x0 + rx - 1];
            rGrad[ry * w + rx] = v;
            rMean += v;
        }
    }
    const n = w * h;
    rMean /= n;
    let rNorm = 0;
    for (let i = 0; i < n; i++) {
        rGrad[i] -= rMean;
        rNorm += rGrad[i] * rGrad[i];
    }
    if (rNorm < 1e-3) return -1;
    let best = -1;
    const qGrad = new Float32Array(n);
    for (let dy = -1; dy <= 1; dy++) {
        const qy0 = qBand.y + dy;
        if (qy0 < 1 || qy0 + h >= YGO_H - 1) continue;
        for (let dx = -6; dx <= 6; dx++) {
            const qx0 = x0 + dx;
            if (qx0 < 1 || qx0 + w >= YGO_W - 1) continue;
            let qMean = 0;
            for (let ry = 0; ry < h; ry++) {
                const row = (qy0 + ry) * YGO_W;
                for (let rx = 0; rx < w; rx++) {
                    const v = qL[row + qx0 + rx + 1] - qL[row + qx0 + rx - 1];
                    qGrad[ry * w + rx] = v;
                    qMean += v;
                }
            }
            qMean /= n;
            let dot = 0;
            let qNorm = 0;
            for (let i = 0; i < n; i++) {
                const dv = qGrad[i] - qMean;
                dot += dv * rGrad[i];
                qNorm += dv * dv;
            }
            if (qNorm < 1e-3) continue;
            const c = dot / Math.sqrt(qNorm * rNorm);
            if (c > best) best = c;
        }
    }
    return best;
}

const YGO_W = 200;
const YGO_H = 280;
/** Quarter Century / Eye of Anubis stamp. Square eye vs the 25th stamp. */
const YGO_STAMP_BOX = [175, 252, 194, 272];
/** Series 10/11 artwork window. Also the alternate-art box. */
const YGO_ART_BOX = [16, 28, 184, 140];
/** Bottom-left frame corner (passcode is not used; the frame bevel shifts). */
const YGO_CORNER_BOX = [3, 256, 19, 276];
/** Effect text. Version 1 vs Version 2 errata. */
const YGO_TEXT_BOX = [22, 168, 178, 240];
/** Name bar. Ultra / Ultimate / Collector's / Shatterfoil / Oversized. */
const YGO_NAME_BOX = [16, 8, 156, 31];
const YGO_YEAR_RE = /\b(?:25th anniversary|2020)\b/i;
const YGO_QCSR_RE = /\(QCSR\)|\bquarter century\b/i;
const YGO_ALT_RE = /alternate art/i;
const YGO_VER_RE = /version\s*[12]\b/i;
const YGO_FOIL_RE = /\((?:CR|UR|UTR|Shatterfoil|Oversized|Silver)\)|\b(?:shatterfoil|ultimate rare|collector'?s rare|oversized)\b/i;
/** Crackle foils may demote on a weak name-bar NCC when the other printing is plain. (UR) stays on the 0.55 bar. */
const YGO_CRACKLE_RE = /\((?:CR|UTR|Shatterfoil)\)|\b(?:shatterfoil|collector'?s rare|ultimate rare)\b/i;
/** One-sided foils. Strong chroma and high-pass only; the 4-point chroma branch stays off. */
const YGO_GMR_SEC_RE = /\((?:GMR|Secret Rare|Emblazoned)\)|\(Emblazoned\b[^)]*\)/i;
/** Rarity tags that must never fall through to ygo_alt_art / ygo_errata on foil-glare MAD. */
const YGO_RARITY_TAG_RE = /\((?:Quarter Century[^)]*|QCSR|Starlight Rare|Platinum Secret Rare|Secret Rare|Collector'?s Rare|Ultimate Rare|Prismatic[^)]*|PCR|PUR|UR|CR|UTR|GMR|Ghost Rare|Shatterfoil|Oversized|Silver|Extended Art|Emblazoned[^)]*)\)/i;
const YGO_UR_RE = /\(UR\)|\bUltra Rare\b/i;
const YGO_PCR_RE = /\(PCR\)/i;

function ygoCandNumber(c, details) {
    return String(details?.[c.ref]?.number || c.tuple?.[2] || '');
}

function ygoCandName(c, details) {
    const d = details?.[c.ref] || {};
    return String(d.name || c.tuple?.[1] || c.name || '');
}

function ygoCandRarity(c, details) {
    const d = details?.[c.ref] || {};
    return String(d.rarity || c.tuple?.[5] || '');
}

function ygoCandText(c, details) {
    const d = details?.[c.ref] || {};
    return `${d.group_name || c.tuple?.[4] || ''} ${d.group_abbr || c.tuple?.[3] || ''} ${d.name || c.tuple?.[1] || ''}`;
}

function ygoSameCanon(a, b) {
    const ca = canonNumber(a);
    const cb = canonNumber(b);
    return !!ca && ca === cb;
}

/** True only when the card's own name or rarity carries Quarter Century / (QCSR) — never from set titles like "Quarter Century Bonanza/Stampede". */
export function ygoIsQcsr(c, details) {
    return YGO_QCSR_RE.test(ygoCandName(c, details)) || YGO_QCSR_RE.test(ygoCandRarity(c, details));
}

const YGO_ORTH_FOIL_RE = /\((?:Starlight Rare|Extended Art|GMR)\)|\b(?:starlight rare|grand master rare|extended art)\b/i;
const YGO_PRISMATIC_SEC_RE = /\bprismatic secret rare\b/i;

function ygoIsOverFrameSet(c, details) {
    const num = ygoCandNumber(c, details).toUpperCase().trim();
    if (/^BLGG-EN1(?:3[7-9]|4[0-6])$/.test(num)) return true;
    if (/^RA05-EN1(?:4[1-9]|50)$/.test(num)) return true;
    return false;
}

export function ygoIsOrthFoilCand(c, details, includeMegaTin = false) {
    const nm = ygoCandName(c, details);
    const rar = ygoCandRarity(c, details);
    if (YGO_ORTH_FOIL_RE.test(nm) || YGO_ORTH_FOIL_RE.test(rar)) return true;
    if (ygoIsOverFrameSet(c, details)) return true;
    if (includeMegaTin) {
        if (YGO_PRISMATIC_SEC_RE.test(nm) || YGO_PRISMATIC_SEC_RE.test(rar)) return true;
        const abbr = String(details?.[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase().trim();
        if (/^MP2[1-6]$/.test(abbr)) return true;
    }
    return false;
}

function ygoIsYearSide(c, details) {
    return YGO_YEAR_RE.test(ygoCandText(c, details)) || ygoIsQcsr(c, details);
}

/**
 * Quarter Century / (QCSR) before 25th Anniversary. The LC01 set title
 * "25th Anniversary" is on both sides of a QCSR-vs-25th pair, while RA03/RA04
 * set titles ("Quarter Century Bonanza/Stampede") must NOT mark non-QCSR cards as QCSR.
 * Returns 'qcsr', '25th', or ''.
 */
function ygoStampClass(c, details) {
    if (ygoIsQcsr(c, details)) return 'qcsr';
    const text = ygoCandText(c, details);
    if (/\b25th anniversary\b/i.test(text)) return '25th';
    return '';
}

/**
 * Detect Quarter Century Secret Rare (QCSR) orthogonal (0° + 90°) prismatic foil grid
 * across the clean card frame (left/right art pillars + top/bottom horizontal strips) on 200x280 RGBA.
 * Separates QCSR (strong 0°/90° grid, orthAvg >= 2.35, oOverD >= 1.35) from Platinum Secret Rare
 * (45° diagonal foil, oOverD ~ 0.56-0.73) and matte-frame Super/Ultra/Secret/PUR/PCR (orthAvg < 1.8).
 * Guards against over-frame Extended Art cards (weak top-of-art edge + high macro pillar variance)
 * and non-QCSR Pendulum Monsters (Pendulum Effect text leaking into the bottom horizontal strip).
 */
export function ygoQcsrGrid200(rgba) {
    if (!rgba || rgba.length < YGO_W * YGO_H * 4) return null;
    const L = (x, y) => {
        const o = (y * YGO_W + x) * 4;
        return 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
    };
    const hp1D = (arr) => {
        if (arr.length < 7) return 0;
        let e = 0;
        for (let i = 2; i < arr.length - 2; i++) {
            e += Math.abs(arr[i] - (arr[i - 2] + arr[i - 1] + arr[i] + arr[i + 1] + arr[i + 2]) / 5);
        }
        return e / (arr.length - 4);
    };
    let hE = 0, d1E = 0, d2E = 0;
    let plStd = 0, upStd = 0, plSumL = 0, plCntL = 0;
    const smoothStd = (arr) => {
        if (arr.length < 7) return 0;
        let smMean = 0;
        const sm = [];
        for (let i = 2; i < arr.length - 2; i++) {
            const m = (arr[i - 2] + arr[i - 1] + arr[i] + arr[i + 1] + arr[i + 2]) / 5;
            sm.push(m);
            smMean += m;
        }
        smMean /= sm.length;
        let v = 0;
        for (let i = 0; i < sm.length; i++) {
            const d = sm[i] - smMean;
            v += d * d;
        }
        return Math.sqrt(v / sm.length);
    };
    const pillars = [[10, 18, 56, 190], [182, 190, 56, 190]];
    for (const [x0, x1, y0, y1] of pillars) {
        const pw = x1 - x0;
        const rows = [];
        for (let y = y0; y < y1; y++) {
            let s = 0;
            for (let x = x0; x < x1; x++) {
                const lv = L(x, y);
                s += lv;
                plSumL += lv;
                plCntL++;
            }
            rows.push(s / pw);
        }
        hE += hp1D(rows);
        // Smoothed (5-row moving average) macro pillar std separates over-frame artwork from framed QCSR pillars.
        // Upper pillar (y=56..120, first 64 rows) stays uniform even on Pendulum QCSRs (e.g. Lunalight Tiger)
        // whose lower half transitions from Monster frame to Spell green.
        plStd += smoothStd(rows);
        upStd += smoothStd(rows.slice(0, 64));
        const d1 = [], d2 = [];
        const half = pw >> 1;
        for (let k = y0 + pw; k < y1 - pw; k++) {
            let s1 = 0, s2 = 0;
            for (let dx = 0; dx < pw; dx++) {
                s1 += L(x0 + dx, k + dx - half);
                s2 += L(x0 + dx, k - dx + half);
            }
            d1.push(s1 / pw);
            d2.push(s2 / pw);
        }
        d1E += hp1D(d1);
        d2E += hp1D(d2);
    }
    hE /= pillars.length;
    d1E /= pillars.length;
    d2E /= pillars.length;
    plStd /= pillars.length;
    upStd /= pillars.length;
    const plMeanL = plCntL ? plSumL / plCntL : 0;

    const stripV = ([x0, x1, y0, y1]) => {
        const ph = y1 - y0;
        const cols = [];
        for (let x = x0; x < x1; x++) {
            let s = 0;
            for (let y = y0; y < y1; y++) s += L(x, y);
            cols.push(s / ph);
        }
        return hp1D(cols);
    };
    const vTop = stripV([12, 88, 35, 44]);
    const vBot = stripV([12, 100, 196, 202]);
    const vE = 0.5 * (vTop + vBot);

    // Top-of-art coherent horizontal frame edge in y=0.155..0.215 (y=43..60 on 200x280).
    // Standard framed cards (including QCSRs) have a crisp horizontal frame edge; over-frame art breaks across it.
    let topArtEdge = 0;
    let topArt2 = 0;
    for (let y = 43; y <= 60; y++) {
        let s1 = 0, s2 = 0, t1 = 0, t2 = 0;
        for (let x = 28; x < 172; x++) {
            s1 += L(x, y - 1);
            s2 += L(x, y + 1);
            t1 += L(x, y - 2);
            t2 += L(x, y + 2);
        }
        const d1 = Math.abs(s2 - s1) / (172 - 28);
        const d2 = Math.abs(t2 - t1) / (172 - 28);
        if (d1 > topArtEdge) topArtEdge = d1;
        if (d2 > topArt2) topArt2 = d2;
    }

    // Pendulum Effect box detector (y=178..202, x=44..156): non-QCSR Pendulums leak vertical text strokes into vBot
    // while keeping vTop matte (< 1.35). Real Pendulum QCSRs (e.g. Lunalight Tiger) retain strong vTop >= 2.0.
    let pendRows = 0;
    for (let y = 178; y <= 202; y++) {
        let hiL = 0, st = 0;
        for (let x = 44; x < 156; x++) {
            const c = L(x, y);
            if (c > 140) hiL++;
            st += Math.abs(2 * c - L(x - 1, y) - L(x + 1, y));
        }
        if (hiL > 85 && st / 112 > 15) pendRows++;
    }
    const isPendulum = pendRows >= 3;
    const pendulumTextLeak = pendRows >= 2 && vTop < 1.35;
    const isOverFrame = (upStd >= 13.5 && topArtEdge < 52.0) || (upStd >= 16.0 && topArt2 < 65.0) || (plStd >= 28.0 && upStd >= 14.0) || upStd >= 28.0;
    const guardBlocked = isOverFrame || pendulumTextLeak;

    const orthAvg = 0.5 * (hE + vE);
    const diagMax = Math.max(d1E, d2E);
    const oOverD = orthAvg / (diagMax + 0.1);
    const baseQcsr = hE >= 2.0 && vE >= 2.0 && orthAvg >= 2.35 && oOverD >= 1.35;
    const baseStrongQcsr = (hE >= 2.2 && vE >= 2.2 && orthAvg >= 2.50 && oOverD >= 1.35)
        || (hE >= 2.0 && vE >= 2.2 && orthAvg >= 2.50 && oOverD >= 1.80);
    // Dark-pillar Xyz QCSR fallback (e.g. MZTM-EN091): black Xyz pillars attenuate hE to ~1.55 while vBot & oOverD remain strong.
    // Requiring vBot >= 3.4 and plMeanL < 20 prevents matte Xyz Rank stars in vTop from false-triggering.
    const darkPillarQcsr = hE >= 1.5 && vE >= 4.0 && vBot >= 3.4 && plMeanL < 20 && orthAvg >= 3.0 && oOverD >= 2.0;
    return {
        hE, vE, vTop, vBot, d1E, d2E, orthAvg, diagMax, oOverD,
        topArtEdge, topArt2, plStd, upStd, plMeanL, isPendulum, isOverFrame,
        isQcsr: !guardBlocked && (baseQcsr || darkPillarQcsr),
        isStrongQcsr: !guardBlocked && (baseStrongQcsr || darkPillarQcsr),
        isNotQcsr: guardBlocked || orthAvg < 1.75 || oOverD < 1.15,
    };
}

/** RA02 (UR) vs (PCR) share a name bar. Other tagged pairs (CR vs SR, Secret vs Super) do not. */
function ygoUrPcrPair(a, b) {
    const aUr = YGO_UR_RE.test(a);
    const bUr = YGO_UR_RE.test(b);
    const aPcr = YGO_PCR_RE.test(a);
    const bPcr = YGO_PCR_RE.test(b);
    return (aUr && bPcr && !aPcr && !bUr) || (aPcr && bUr && !bPcr && !aUr);
}

function rgbaSample(rgba, x, y, chroma) {
    const o = (y * YGO_W + x) * 4;
    const r = rgba[o];
    const g = rgba[o + 1];
    const b = rgba[o + 2];
    if (chroma) return r - b;
    return 0.299 * r + 0.587 * g + 0.114 * b;
}

function patchNccMad(q, r, box, dy, dx, chroma) {
    const [x0, y0, x1, y1] = box;
    let n = 0;
    let sA = 0;
    let sB = 0;
    const a = [];
    const b = [];
    for (let y = y0; y < y1; y++) {
        const qy = y + dy;
        if (qy < 0 || qy >= YGO_H) continue;
        for (let x = x0; x < x1; x++) {
            const qx = x + dx;
            if (qx < 0 || qx >= YGO_W) continue;
            const va = rgbaSample(q, qx, qy, chroma);
            const vb = rgbaSample(r, x, y, chroma);
            a.push(va);
            b.push(vb);
            sA += va;
            sB += vb;
            n++;
        }
    }
    if (n < 8) return { ncc: 0, mad: 999 };
    const mA = sA / n;
    const mB = sB / n;
    let dot = 0;
    let nA = 0;
    let nB = 0;
    let mad = 0;
    for (let i = 0; i < n; i++) {
        const da = a[i] - mA;
        const db = b[i] - mB;
        dot += da * db;
        nA += da * da;
        nB += db * db;
        mad += Math.abs(a[i] - b[i]);
    }
    return { ncc: dot / (Math.sqrt(nA * nB) + 1e-6), mad: mad / n };
}

/** Shift-tolerant (±3px) luma + chroma correlation and MAD of one box. */
function ygoShiftScore(qRgba, rRgba, box, rad = 3) {
    let best = { luma: -2, chroma: -2, ncc: -2, mad: 999, dy: 0, dx: 0 };
    if (!qRgba || !rRgba) return best;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.ygoShiftScore200) {
        return ncv.ygoShiftScore200(qRgba, rRgba, box[0], box[1], box[2], box[3], rad);
    }
    for (let dy = -rad; dy <= rad; dy++) {
        for (let dx = -rad; dx <= rad; dx++) {
            const luma = patchNccMad(qRgba, rRgba, box, dy, dx, false);
            if (luma.ncc > best.luma) {
                const chroma = patchNccMad(qRgba, rRgba, box, dy, dx, true);
                best = {
                    luma: luma.ncc,
                    chroma: chroma.ncc,
                    ncc: 0.7 * luma.ncc + 0.3 * chroma.ncc,
                    mad: luma.mad,
                    dy,
                    dx,
                };
            }
        }
    }
    return best;
}

function ygoFixedMad(aRgba, bRgba, box) {
    if (!aRgba || !bRgba) return 0;
    const hit = patchNccMad(aRgba, bRgba, box, 0, 0, false);
    return hit.mad;
}

/**
 * Which catalog the scan matches in `box`.
 *  1 = other, -1 = lead, 0 = tie.
 * Luma NCC is the primary key (the 43 imaged LC01/IOC rows clear +0.08).
 * MAD breaks a luma tie.
 */
function ygoBoxPrefer(qRgba, leadRgba, otherRgba, box) {
    const a = ygoShiftScore(qRgba, leadRgba, box);
    const b = ygoShiftScore(qRgba, otherRgba, box);
    const dLuma = b.luma - a.luma;
    const dMad = a.mad - b.mad;
    if (dLuma >= 0.06) return { side: 1, dLuma, dMad, a, b };
    if (dLuma <= -0.06) return { side: -1, dLuma, dMad, a, b };
    if (dMad >= 8) return { side: 1, dLuma, dMad, a, b };
    if (dMad <= -8) return { side: -1, dLuma, dMad, a, b };
    return { side: 0, dLuma, dMad, a, b };
}

function ygoHStrokeRow(rgba, y, x0, x1) {
    let s = 0;
    let n = 0;
    for (let x = x0; x < x1; x++) {
        const c = rgbaSample(rgba, x, y, false);
        const le = rgbaSample(rgba, x - 1, y, false);
        const ri = rgbaSample(rgba, x + 1, y, false);
        s += Math.abs(2 * c - le - ri);
        n++;
    }
    return n ? s / n : 0;
}

/**
 * Copyright-gap fill on the gold footer.
 * Pre-2020 (`©1996 KAZUKI TAKAHASHI`) leaves x 92..116 blank. 2020+
 * (`©2020 Studio Dice/SHUEISHA, TV TOKYO, KONAMI`) runs strokes through it.
 * The row is the gold border (yellow chroma), not the cream effect-text box,
 * so a phone crop that sits a few pixels high still lands on the year line.
 * Also reports the fixed x 78..118, y 263..274 stroke relative to the right border.
 */
export function ygoFooterGapRatio(rgba) {
    if (!rgba || rgba.length < YGO_W * YGO_H * 4) return null;
    let best = null;
    for (let y = 260; y <= 273; y++) {
        let L = 0;
        let Y = 0;
        let n = 0;
        for (let x = 40; x < 170; x++) {
            const o = (y * YGO_W + x) * 4;
            const r = rgba[o];
            const g = rgba[o + 1];
            const b = rgba[o + 2];
            L += 0.299 * r + 0.587 * g + 0.114 * b;
            Y += 0.5 * (r + g) - b;
            n++;
        }
        L /= n;
        Y /= n;
        if (Y < 28 || L < 70 || L > 170) continue;
        const right = ygoHStrokeRow(rgba, y, 145, 188);
        if (!best || right > best.right) best = { y, right };
    }
    if (!best) {
        for (let y = 262; y <= 272; y++) {
            const right = ygoHStrokeRow(rgba, y, 145, 188);
            if (!best || right > best.right) best = { y, right };
        }
    }
    const y0 = Math.max(260, best.y - 1);
    const y1 = Math.min(274, best.y + 3);
    let gap = 0;
    let right = 0;
    let rows = 0;
    for (let y = y0; y < y1; y++) {
        gap += ygoHStrokeRow(rgba, y, 92, 116);
        right += ygoHStrokeRow(rgba, y, 145, 188);
        rows++;
    }
    gap /= rows;
    right /= rows;
    let fixed = 0;
    let border = 0;
    let fn = 0;
    for (let y = 263; y < 274; y++) {
        fixed += ygoHStrokeRow(rgba, y, 78, 118);
        border += ygoHStrokeRow(rgba, y, 186, 198);
        fn++;
    }
    fixed /= fn;
    border /= fn;
    return {
        y: best.y,
        gap,
        right,
        ratio: gap / (right + 1),
        fixed,
        border,
        fixedRatio: fixed / (border + 1),
    };
}

function ygoBandStroke(rgba, y, x0, x1) {
    const y1 = Math.min(YGO_H - 1, Math.max(y + 1, y + 3));
    let s = 0;
    let n = 0;
    for (let yy = Math.max(1, y); yy < y1; yy++) {
        s += ygoHStrokeRow(rgba, yy, x0, x1);
        n++;
    }
    return n ? s / n : 0;
}

function rot180Rgba(rgba) {
    const n = (rgba.length / 4) | 0;
    const out = new Uint8ClampedArray(rgba.length);
    for (let i = 0; i < n; i++) {
        const s = i * 4;
        const d = (n - 1 - i) * 4;
        out[d] = rgba[s];
        out[d + 1] = rgba[s + 1];
        out[d + 2] = rgba[s + 2];
        out[d + 3] = rgba[s + 3];
    }
    return out;
}

function ygoBestGlyphRow(rgba) {
    let bestY = 266;
    let best = -1;
    // y258 is the effect-box frame. The copyright glyphs sit at 262..276,
    // and a right-edge border must not outscore the letters in the middle.
    for (let y = 262; y <= 276; y++) {
        const mid = ygoBandStroke(rgba, y, 40, 160);
        const edge = ygoBandStroke(rgba, y, 165, 190);
        const score = mid - Math.max(0, edge - mid) * 0.25;
        if (score > best) {
            best = score;
            bestY = y;
        }
    }
    return { y: bestY, energy: ygoBandStroke(rgba, bestY, 16, 186) };
}

/**
 * Copyright-line fill that does not require a yellow footer.
 * Watch photos desaturate the gold, so the chroma row lands on the frame.
 * An upside-down token keeps the ©2020 line at the top of the warp.
 */
function ygoRobustFooter(rgba) {
    if (!rgba || rgba.length < YGO_W * YGO_H * 4) return null;
    let img = rgba;
    let row = ygoBestGlyphRow(img);
    let top = -1;
    for (let y = 2; y <= 22; y++) {
        const s = ygoBandStroke(img, y, 16, 186);
        if (s > top) top = s;
    }
    let rotated = false;
    const center = ygoBandStroke(img, row.y, 88, 120);
    const rightInit = ygoBandStroke(img, row.y, 145, 185);
    // An upside-down token keeps ©2020 at the top and a blank (or frame-only) bottom.
    // Never rotate upright ©1996 cards, whose center is blank by design while rightInit carries "©1996 KAZUKI TAKAHASHI".
    if (center < 8 && rightInit < 6 && row.energy < 16 && top > Math.max(8, row.energy * 1.15)) {
        img = rot180Rgba(rgba);
        row = ygoBestGlyphRow(img);
        rotated = true;
    }
    if (row.energy < 4) return { y: row.y, energy: row.energy, top, rotated, ratio: 0, mid: 0, right: 0, weak: true };
    const mid = ygoBandStroke(img, row.y, 88, 120);
    const right = ygoBandStroke(img, row.y, 145, 185);
    if (right < 4) return { y: row.y, energy: row.energy, top, rotated, ratio: mid / (right + 1), mid, right, weak: true };
    return { y: row.y, ratio: mid / (right + 1), mid, right, rotated, energy: row.energy, top };
}

function ygoGlyphChroma(rgba, box) {
    const [x0, y0, x1, y1] = box;
    const edges = [];
    for (let y = y0; y < y1; y++) {
        for (let x = x0 + 1; x < x1 - 1; x++) {
            const hp = Math.abs(rgbaSample(rgba, x + 1, y, false) - rgbaSample(rgba, x - 1, y, false));
            edges.push({ hp, c: rgbaSample(rgba, x, y, true) });
        }
    }
    if (!edges.length) return { chroma: 0, energy: 0 };
    const hps = edges.map((e) => e.hp).sort((p, q) => p - q);
    const cut = hps[Math.floor(hps.length * 0.7)] || 0;
    let cs = 0;
    let cn = 0;
    let es = 0;
    for (const e of edges) {
        es += e.hp;
        if (e.hp >= cut) {
            cs += e.c;
            cn++;
        }
    }
    return { chroma: cn ? cs / cn : 0, energy: es / edges.length };
}

function ygoPlaneEnergy(plane, box) {
    if (!plane) return 0;
    const [x0, y0, x1, y1] = box;
    let s = 0;
    let n = 0;
    for (let y = y0; y < y1; y++) {
        const row = y * YGO_W;
        for (let x = x0; x < x1; x++) {
            s += Math.abs(plane[row + x]);
            n++;
        }
    }
    return n ? s / n : 0;
}

/**
 * Same printed set code, ©1996 vs ©2020 / 25th Anniversary.
 * Both catalog JPEGs: stamp + artwork + bottom-left frame (43/43 LC01+IOC).
 * Missing 2020 JPEG: the scan's copyright gap vs the 1996 lead.
 */
export function decideYugiohCopyrightAndStamp(qFeat, lead, other, rf0, rfX, details, opts = {}) {
    const leadYear = ygoIsYearSide(lead, details);
    const otherYear = ygoIsYearSide(other, details);
    if (leadYear === otherYear) return null;
    if (ygoArtVersion(ygoCandName(lead, details)) !== ygoArtVersion(ygoCandName(other, details))) return null;
    const qRgba = qFeat?.rgba;
    const aRgba = rf0?.rgba;
    const bRgba = rfX?.rgba;
    // Never promote an imageless 2020/25th reprint over a 1996 lead from scan footer gap alone.
    if (otherYear && !leadYear && !bRgba) return null;
    if (!opts.footerOnly && qRgba && aRgba && bRgba) {
        const stamp = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_STAMP_BOX);
        const art = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_ART_BOX);
        const corner = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_CORNER_BOX);
        const qFoot = ygoFooterGapRatio(qRgba);
        const aFoot = ygoFooterGapRatio(aRgba);
        const bFoot = ygoFooterGapRatio(bRgba);
        let footSide = 0;
        if (qFoot && aFoot && bFoot) {
            const dA = Math.abs(qFoot.ratio - aFoot.ratio);
            const dB = Math.abs(qFoot.ratio - bFoot.ratio);
            if (dB + 0.05 < dA) footSide = 1;
            else if (dA + 0.05 < dB) footSide = -1;
        }
        const votes = stamp.side + art.side + corner.side + footSide;
        if (stamp.side > 0 || (art.side > 0 && corner.side > 0) || votes >= 2) {
            return {
                ref: other.ref,
                stage: 'ygo_copyright_stamp',
                sc: stamp.dLuma,
                metrics: { stamp: stamp.dLuma, art: art.dLuma, corner: corner.dLuma, footSide },
            };
        }
    } else if (qRgba && aRgba && !bRgba) {
        const qFoot = ygoFooterGapRatio(qRgba);
        const aFoot = ygoFooterGapRatio(aRgba);
        if (qFoot && aFoot) {
            const gap = qFoot.ratio - aFoot.ratio;
            if (leadYear && !otherYear && -gap >= 0.1) {
                return { ref: other.ref, stage: 'ygo_footer_year', sc: -gap, metrics: { q: qFoot.ratio, lead: aFoot.ratio } };
            }
        }
    }
    // Chroma row missed (dark watch photo, upside-down token, or a stamp vote that tied).
    // The glyph row's center fill is the ©2020 line running through the 1996 gap.
    if (qRgba && aRgba) {
        const qR = ygoRobustFooter(qRgba);
        const aR = ygoRobustFooter(aRgba);
        const bR = bRgba ? ygoRobustFooter(bRgba) : null;
        if (qR && aR && !qR.weak && !aR.weak) {
            const delta = qR.ratio - aR.ratio;
            let closer = 'tie';
            if (bR && !bR.weak) {
                const dA = Math.abs(qR.ratio - aR.ratio);
                const dB = Math.abs(qR.ratio - bR.ratio);
                if (dB + 0.02 < dA) closer = 'other';
                else if (dA + 0.02 < dB) closer = 'lead';
            }
            if (otherYear && !leadYear && bRgba && delta >= 0.10 && closer !== 'lead') {
                return { ref: other.ref, stage: 'ygo_footer_year', sc: delta, metrics: { q: qR.ratio, lead: aR.ratio, other: bR?.ratio, rotated: qR.rotated } };
            }
            if (leadYear && !otherYear && -delta >= 0.10 && closer !== 'other') {
                return { ref: other.ref, stage: 'ygo_footer_year', sc: -delta, metrics: { q: qR.ratio, lead: aR.ratio, other: bR?.ratio, rotated: qR.rotated } };
            }
        }
    }
    return null;
}

export const YGO_COPYRIGHT_OCR_REGION = [0.42, 0.92, 0.52, 0.08];

// Locate a single line by horizontal ink transitions. Read just the search
// strip, including the taller crop's margins, even on a lazy native warp.
function ygoLineCrops(card, footer) {
    const w = card?.width, h = card?.height;
    if (!(w >= 300 && h >= 420) || (!card.data && typeof card.warpRoi !== 'function')) return [];
    const px = n => Math.round(n * h / 1040);
    const [left, right, start, end, top, bottom] = footer
        ? [0.423, 0.885, 0.48, 0.87, 0.943, 0.980]
        : [0.70, 0.90, 0.69, 0.89, 0.705, 0.744];
    const x0 = Math.min(Math.round(w * left), Math.round(w * start) - 1);
    const y0 = Math.round(h * top) - px(14);
    const strip = cropPixels(card, [x0 / w, y0 / h, right - x0 / w, bottom + (px(14) - y0) / h]);
    const { width, height, data, channels } = strip;
    if (!data || (channels !== 3 && channels !== 4) || data.length < width * height * channels) return [];
    const gray = new Float32Array(width * height);
    const energy = new Float64Array(height);
    const xStart = Math.round(w * start) - x0, xEnd = Math.round(w * end) - x0;
    for (let y = 0; y < height; y++) {
        const row = y * width;
        for (let x = 0; x < width; x++) {
            const i = (row + x) * channels;
            gray[row + x] = 0.30 * data[i] + 0.59 * data[i + 1] + 0.11 * data[i + 2];
        }
        for (let x = xStart; x < xEnd; x++) energy[y] += Math.abs(gray[row + x] - gray[row + x - 1]);
    }
    const radius = px(4);
    let peak = 0, cy = -1;
    for (let y = Math.round(h * top) - y0; y <= Math.round(h * bottom) - y0; y++) {
        let sum = 0;
        for (let j = y - radius; j <= y + radius; j++) sum += energy[j];
        if (sum > peak) { peak = sum; cy = y; }
    }
    if (cy < 0) return [];
    if (!footer) cy -= px(2);
    const x = Math.round(w * left) - x0, cw = width - x;
    const crops = [];
    for (const size of footer ? [14, 18] : [17, 20]) {
        const ch = px(size), y = Math.round(cy - ch / 2);
        if (y < 0 || y + ch > height) continue;
        const pixels = new Float32Array(cw * ch);
        for (let j = 0; j < ch; j++) {
            const i = (y + j) * width + x;
            const row = gray.subarray(i, i + cw);
            // The set code sits over textured art. Remove the per-row paper
            // level before stretching; the copyright line needs no subtraction.
            const bg = footer ? 0 : row.slice().sort()[Math.floor(cw * 0.80)];
            for (let k = 0; k < cw; k++) pixels[j * cw + k] = row[k] - bg;
        }
        const sorted = pixels.slice().sort();
        const lo = sorted[Math.floor(sorted.length * 0.05)], hi = sorted[Math.floor(sorted.length * 0.95)];
        if (hi - lo < 1) continue;
        const out = new Uint8Array(pixels.length * 4);
        for (let i = 0; i < pixels.length; i++) {
            const v = Math.max(0, Math.min(255, 255 * (pixels[i] - lo) / (hi - lo)));
            out[i * 4] = out[i * 4 + 1] = out[i * 4 + 2] = v;
            out[i * 4 + 3] = 255;
        }
        crops.push({ width: cw, height: ch, data: out, channels: 4 });
    }
    return crops;
}

/** Direct REC fallback for an unparsed copyright split. Parse all reads together to reject conflicting years. */
export function ygoCopyrightCrops(card) {
    return ygoLineCrops(card, true);
}

/** Direct REC under-art retries for unverified set codes only. Does not cover Link/Pendulum layouts. */
export function ygoSetCodeCrops(card) {
    return ygoLineCrops(card, false);
}

const YGO_COPY_2020_RE = /(?<!\d)2[0O]2[0O](?!\d)|studio|dice|shueisha/i;
const YGO_COPY_1996_RE = /(?<!\d)1996(?!\d)|kazuki|takahashi/i;

/**
 * Parse bottom-right Yu-Gi-Oh! copyright strip OCR text (`YGO_COPYRIGHT_OCR_REGION`)
 * into `2020` (`©2020 Studio Dice/SHUEISHA`), `1996` (`©1996 KAZUKI TAKAHASHI`), or `null`.
 */
export function parseYugiohCopyrightYear(text) {
    const raw = Array.isArray(text) ? text.join('\n') : String(text || '');
    if (!raw.trim()) return null;
    const is2020 = YGO_COPY_2020_RE.test(raw);
    const is1996 = YGO_COPY_1996_RE.test(raw);
    if (is2020 && !is1996) return 2020;
    if (is1996 && !is2020) return 1996;
    return null;
}

function ygoSameCodeYearPool(cands, details = {}, pack = null) {
    if (!Array.isArray(cands) || !cands.length) return null;
    const lead = cands[0];
    if (!lead?.ref) return null;
    const leadNum = ygoCandNumber(lead, details);
    const leadCanon = canonNumber(leadNum);
    if (!leadCanon) return null;
    const leadBase = ygoBaseCardName(ygoCandName(lead, details));

    const pool = [];
    const seen = new Set();
    const push = (c) => {
        if (!c?.ref || seen.has(c.ref)) return;
        const num = ygoCandNumber(c, details);
        if (!ygoSameCanon(leadNum, num)) return;
        const nm = ygoCandName(c, details);
        if (ygoBaseCardName(nm) !== leadBase) return;
        seen.add(c.ref);
        pool.push(c);
    };

    for (const c of cands) push(c);
    const sibRefs = new Set();
    for (const c of cands) {
        const sibs = details?.[c.ref]?.variant_siblings;
        if (Array.isArray(sibs)) for (const ref of sibs) sibRefs.add(ref);
    }
    for (const ref of sibRefs) {
        if (seen.has(ref)) continue;
        const d = details?.[ref];
        if (!d) continue;
        push({
            ref,
            tuple: [ref, d.name || '', d.number || '', d.group_abbr || '', d.group_name || '', d.rarity || ''],
        });
    }
    // Also pull same-code pack siblings (e.g. `(2020 Date Reprint)` / `25th Anniversary` entries
    // whose `variant_siblings` list on the lead was incomplete or omitted).
    if (Array.isArray(pack?.refs)) {
        for (let i = 0; i < pack.refs.length; i++) {
            const t = pack.refs[i];
            if (!t?.[0] || seen.has(t[0])) continue;
            if (!ygoSameCanon(leadNum, t[2])) continue;
            push({ ref: t[0], tuple: t });
        }
    }

    const year2020 = [];
    const year1996 = [];
    for (const c of pool) {
        if (ygoIsYearSide(c, details)) year2020.push(c);
        else year1996.push(c);
    }
    if (!year2020.length || !year1996.length) return null;
    return { lead, leadCanon, pool, year2020, year1996 };
}

/**
 * True when the lead candidate shares its canonical set code with both 1996 and 2020/25th Anniversary
 * siblings (including `image_count === 0` siblings referenced via `details[ref].variant_siblings`).
 */
export function ygoHasCopyrightYearSplit(cands, details = {}, pack = null) {
    return !!ygoSameCodeYearPool(cands, details, pack);
}

/**
 * Select the matching same-code `(2020 Date Reprint)` / `25th Anniversary` vs 1996 sibling
 * using bottom-right copyright OCR text (even when the target sibling has `image_count === 0`).
 * Returns `{ ref, year, changed, stage, cand }` or `null`.
 */
export function matchYugiohCopyrightYear(cands, details = {}, text = '', pack = null) {
    const year = (text === 2020 || text === 1996) ? text : parseYugiohCopyrightYear(text);
    if (!year) return null;
    const split = ygoSameCodeYearPool(cands, details, pack);
    if (!split) return null;
    const { lead, year2020, year1996 } = split;
    const want = year === 2020 ? year2020 : year1996;
    if (want.some((c) => c.ref === lead.ref)) {
        return { ref: lead.ref, year, changed: false, stage: 'ygo_copyright_ocr', cand: lead };
    }
    let picked = want.length === 1 ? want[0] : null;
    if (!picked && year === 2020) {
        const nonQcsr = want.filter((c) => !ygoIsQcsr(c, details));
        if (nonQcsr.length === 1) picked = nonQcsr[0];
    }
    if (!picked) return null;
    return { ref: picked.ref, year, changed: picked.ref !== lead.ref, stage: 'ygo_copyright_ocr', cand: picked };
}

/**
 * Same printed set code that is not a 2020/25th split: alternate art, errata text,
 * or name-bar foil / crackle / oversized.
 */
const YGO_SILVER_TAG_RE = /\(Silver\)/i;
const YGO_OTHER_COLOR_FOIL_RE = /\((?:Blue|Green|Purple|Red|Bronze|Gold|UR|PCR|QCSR|Starlight|Collector|Ultimate|Ghost|Secret|Platinum|Shatterfoil|Mosaic|Starfoil)\b/i;

/**
 * Background-subtracted name-bar classifier for BLC1 / DL (Silver) vs Base (Gold/Ultra) letter pairs.
 * Separates achromatic Silver lettering from warm Gold lettering across Effect, Xyz/Synchro, Spell, and Link frames.
 */
export function decideYugiohSilverName(qRgba, { blc1 = false } = {}) {
    if (!qRgba || qRgba.length < CARD_W * CARD_H * 4) return null;
    const pix = [];
    for (let y = 10; y <= 29; y++) {
        const row = y * CARD_W;
        for (let x = 16; x <= 156; x++) {
            const i = (row + x) * 4;
            const r = qRgba[i], g = qRgba[i + 1], b = qRgba[i + 2];
            const l = 0.299 * r + 0.587 * g + 0.114 * b;
            const il = (row + x - 1) * 4;
            const ir = (row + x + 1) * 4;
            const ll = 0.299 * qRgba[il] + 0.587 * qRgba[il + 1] + 0.114 * qRgba[il + 2];
            const lr = 0.299 * qRgba[ir] + 0.587 * qRgba[ir + 1] + 0.114 * qRgba[ir + 2];
            const mx = Math.max(r, g, b);
            const mn = Math.min(r, g, b);
            pix.push({
                l,
                hp: Math.abs(lr - ll),
                yb: 0.5 * (r + g) - b,
                sat: mx > 0 ? (mx - mn) / mx : 0,
            });
        }
    }
    if (pix.length < 100) return null;
    const byHp = pix.slice().sort((a, b) => a.hp - b.hp);
    const n = byHp.length;
    const bgN = Math.max(1, Math.floor(n * 0.35));
    const fgStart = Math.min(n - 1, Math.floor(n * 0.80));
    let bgL = 0, bgYb = 0, bgSat = 0;
    for (let i = 0; i < bgN; i++) {
        bgL += byHp[i].l;
        bgYb += byHp[i].yb;
        bgSat += byHp[i].sat;
    }
    bgL /= bgN; bgYb /= bgN; bgSat /= bgN;
    let fgYb = 0, fgSat = 0;
    const fgN = n - fgStart;
    for (let i = fgStart; i < n; i++) {
        fgYb += byHp[i].yb;
        fgSat += byHp[i].sat;
    }
    fgYb /= fgN; fgSat /= fgN;
    const byDev = pix.slice().sort((a, b) => Math.abs(b.l - bgL) - Math.abs(a.l - bgL));
    const hiN = Math.max(1, Math.floor(n * 0.12));
    let hiYb = 0;
    for (let i = 0; i < hiN; i++) hiYb += byDev[i].yb;
    hiYb /= hiN;

    const dSat = fgSat - bgSat;
    const dYb = fgYb - bgYb;
    let side = null;
    if (bgYb > 15) {
        if (dSat <= -0.030) side = 'silver';
        else if (dSat >= -0.015) side = 'base';
    } else if (bgYb >= -20) {
        if (dYb <= 2.2) side = 'silver';
        else if (dYb >= 3.2) side = 'base';
    } else if (bgYb > -58) {
        if (dYb <= 14.5) side = 'silver';
        else if (dYb >= 15.8) side = 'base';
    } else {
        if (hiYb <= -51.5) side = 'silver';
        else if (hiYb >= -50.0) side = 'base';
    }
    // BLC1 cyan Spell / dark-blue Link Silver lettering sits slightly above the generic silver cutoff
    // while staying cleanly separated from warm Gold Ultra Rare lettering.
    if (blc1 && ((bgYb <= -72 && dYb <= 30 && hiYb <= -42) || (bgYb > -58 && bgYb < -20 && dYb <= 17 && hiYb <= -24))) {
        side = 'silver';
    }
    return { side, bgYb: +bgYb.toFixed(1), dSat: +dSat.toFixed(4), dYb: +dYb.toFixed(2), hiYb: +hiYb.toFixed(2) };
}

export function decideYugiohFinishFromFeatures(qFeat, lead, other, rf0, rfX, details) {
    const qRgba = qFeat?.rgba;
    const aRgba = rf0?.rgba;
    const bRgba = rfX?.rgba;
    if (!qRgba || !aRgba || !bRgba) return null;
    const nameA = ygoCandText(lead, details);
    const nameB = ygoCandText(other, details);
    const blob = `${nameA} ${nameB}`;
    const artMad = ygoFixedMad(aRgba, bRgba, YGO_ART_BOX);
    const textMad = ygoFixedMad(aRgba, bRgba, YGO_TEXT_BOX);
    const alt = YGO_ALT_RE.test(blob);
    const ver = YGO_VER_RE.test(blob);
    const foil = YGO_FOIL_RE.test(blob);
    const leadFoil = YGO_FOIL_RE.test(nameA);
    const otherFoil = YGO_FOIL_RE.test(nameB);
    const leadCrackle = YGO_CRACKLE_RE.test(nameA);
    const leadQcsr = ygoIsQcsr(lead, details);
    const otherQcsr = ygoIsQcsr(other, details);
    const leadGmr = YGO_GMR_SEC_RE.test(nameA) && !leadQcsr;
    const otherGmr = YGO_GMR_SEC_RE.test(nameB) && !otherQcsr;
    const otherExtArt = /\(Extended Art\)/i.test(nameB) || /\bextended art\b/i.test(ygoCandRarity(other, details));
    const otherPlain = !otherFoil && !otherGmr && !otherQcsr && !otherExtArt;
    const hasRarityTag = YGO_RARITY_TAG_RE.test(ygoCandName(lead, details)) || YGO_RARITY_TAG_RE.test(ygoCandName(other, details));
    // Demote (GMR)/(Secret Rare)/(Emblazoned) leads to plain on strong chroma/high-pass only;
    // never promote a plain lead to Secret Rare/GMR/Emblazoned (protects SGX1/MAMO controls).
    const gmrDemote = leadGmr && otherPlain;

    let _art, _text;
    const getArt = () => (_art !== undefined ? _art : (_art = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_ART_BOX)));
    const getText = () => (_text !== undefined ? _text : (_text = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_TEXT_BOX)));
    if (alt && artMad >= 25 && getArt().side > 0) {
        const art = getArt();
        return { ref: other.ref, stage: 'ygo_alt_art', sc: art.dLuma, metrics: { artMad } };
    }
    if (ver && (textMad >= 25 || artMad >= 25)) {
        const art = getArt();
        const text = getText();
        const textWins = Math.abs(text.dLuma) >= Math.abs(art.dLuma) ? text : art;
        if (text.side > 0 && art.side > 0) {
            return { ref: other.ref, stage: 'ygo_errata', sc: text.dLuma, metrics: { textMad, artMad } };
        }
        if (textWins.side > 0 && Math.abs(textWins.dLuma) >= 0.05) {
            return { ref: other.ref, stage: 'ygo_errata', sc: textWins.dLuma, metrics: { textMad, artMad } };
        }
    }
    // Only (UR) vs (PCR) shares a name bar the catalog cannot separate.
    // CR / Secret Rare vs SR / Super Rare stay eligible for the foil tests below.
    const bothTagged = ygoUrPcrPair(nameA, nameB);
    const leadSilver = YGO_SILVER_TAG_RE.test(nameA);
    const otherSilver = YGO_SILVER_TAG_RE.test(nameB);
    if (leadSilver !== otherSilver && !YGO_OTHER_COLOR_FOIL_RE.test(nameA) && !YGO_OTHER_COLOR_FOIL_RE.test(nameB)) {
        const numA = ygoCandNumber(lead, details);
        const numB = ygoCandNumber(other, details);
        const blc1 = /^BLC1-/i.test(numA) && ygoSameCanon(numA, numB);
        const sil = decideYugiohSilverName(qRgba, { blc1 });
        if (!sil?.side) return null;
        const wantOther = (sil.side === 'silver') ? otherSilver : !otherSilver;
        return wantOther ? { ref: other.ref, stage: 'ygo_finish', sc: 1, metrics: { kind: 'silver_name', ...sil } } : null;
    }
    if (!bothTagged && (foil || gmrDemote || (!alt && !ver && !hasRarityTag && (artMad >= 25 || textMad >= 25)))) {
        const name = ygoBoxPrefer(qRgba, aRgba, bRgba, YGO_NAME_BOX);
        const eQ = ygoPlaneEnergy(qFeat.hp1, YGO_NAME_BOX) + ygoPlaneEnergy(qFeat.hp3, YGO_NAME_BOX);
        // (UR) and (GMR)/(Secret Rare)/(Emblazoned) still need name NCC >= 0.55 to demote
        // a foil lead. Crackle (CR/UTR/Shatterfoil) vs a plain printing may demote at 0.12
        // only when the name bar actually has readable stroke energy (not blown-out glare).
        const crackleRelax = leadCrackle && otherPlain && !YGO_UR_RE.test(nameA) && eQ >= 8;
        const nccHold = name.dLuma < 0.55 && (
            (leadFoil && !otherFoil && !crackleRelax)
            || gmrDemote
        );
        if (name.side > 0 && name.dLuma >= 0.12 && !nccHold) {
            return { ref: other.ref, stage: 'ygo_finish', sc: name.dLuma, metrics: { kind: 'name_ncc' } };
        }
        if (name.side < 0 && name.dLuma <= -0.12 && !foil && !gmrDemote) return null;
        const cq = ygoGlyphChroma(qRgba, YGO_NAME_BOX);
        const ca = ygoGlyphChroma(aRgba, YGO_NAME_BOX);
        const cb = ygoGlyphChroma(bRgba, YGO_NAME_BOX);
        const dA = Math.abs(cq.chroma - ca.chroma);
        const dB = Math.abs(cq.chroma - cb.chroma);
        // Collector's Rare keeps a yellow name-bar even when letter NCC prefers the foil JPEG.
        if ((foil || gmrDemote) && dA - dB >= 8 && !(name.side < 0 && name.dLuma <= -0.35)) {
            return { ref: other.ref, stage: 'ygo_finish', sc: Math.min(0.95, (dA - dB) / 40), metrics: { kind: 'name_chroma', dA, dB } };
        }
        // 4-point chroma stays off for GMR / Secret Rare / Emblazoned (MAMO controls).
        if (foil && dB + 4 < dA && !(name.side < 0 && name.dLuma <= -0.2)) {
            return { ref: other.ref, stage: 'ygo_finish', sc: Math.min(0.90, (dA - dB) / 40), metrics: { kind: 'name_chroma', dA, dB } };
        }
        const eA = ygoPlaneEnergy(rf0.hp1, YGO_NAME_BOX) + ygoPlaneEnergy(rf0.hp3, YGO_NAME_BOX);
        const eB = ygoPlaneEnergy(rfX.hp1, YGO_NAME_BOX) + ygoPlaneEnergy(rfX.hp3, YGO_NAME_BOX);
        const hGap = Math.abs(eQ - eA) - Math.abs(eQ - eB);
        if ((foil || gmrDemote) && hGap >= 2.2 && !(name.side < 0 && name.dLuma <= -0.25)) {
            return { ref: other.ref, stage: 'ygo_finish', sc: Math.min(0.85, hGap / 20), metrics: { kind: 'name_hp', hGap } };
        }
        if (foil && textMad >= 45 && getText().side > 0 && getText().dLuma >= 0.2) {
            return { ref: other.ref, stage: 'ygo_finish', sc: getText().dLuma, metrics: { kind: 'text_foil', textMad } };
        }
        if (!foil && !gmrDemote && !hasRarityTag && textMad >= 25 && getText().side > 0) {
            return { ref: other.ref, stage: 'ygo_errata', sc: getText().dLuma, metrics: { textMad } };
        }
        if (!foil && !gmrDemote && !hasRarityTag && artMad >= 25 && getArt().side > 0 && name.side >= 0) {
            return { ref: other.ref, stage: 'ygo_alt_art', sc: getArt().dLuma, metrics: { artMad } };
        }
    }
    if (!alt && !ver && !foil && !gmrDemote && !hasRarityTag && artMad >= 25 && getArt().side > 0) {
        return { ref: other.ref, stage: 'ygo_alt_art', sc: getArt().dLuma, metrics: { artMad } };
    }
    if (!alt && !ver && !foil && !gmrDemote && !hasRarityTag && textMad >= 25 && getText().side > 0) {
        return { ref: other.ref, stage: 'ygo_errata', sc: getText().dLuma, metrics: { textMad } };
    }
    return null;
}

/**
 * Decide Yu-Gi-Oh! reprints.
 * Same printed code: copyright/stamp, then art / errata / name-bar finish.
 * Different printed code: aligned set-code micro-patch vote
 * (bottom-left cornerVote stays off — that corner is the shared 8-digit passcode).
 */
export function decideYugiohReprintFromFeatures(qFeat, pool, refFeats, details = {}, opts = {}) {
    if (!qFeat || !Array.isArray(pool) || pool.length < 2) return null;
    const curCand = pool[0];
    const cur = curCand.ref;
    const c0F = refFeats.get(cur);
    if (!c0F) return null;
    const curNum = ygoCandNumber(curCand, details);
    const curCanon = canonNumber(curNum);
    // The stamp ranking below can return before the pairwise copyright test.
    // Even a perfect stamp is not evidence for a different numbered artwork.
    const version = ygoArtVersion(ygoCandName(curCand, details));
    pool = pool.filter(c => !ygoSameCanon(curNum, ygoCandNumber(c, details))
        || ygoArtVersion(ygoCandName(c, details)) === version);
    if (pool.length < 2) return null;
    const curIsQcsr = ygoIsQcsr(curCand, details);
    const qGrid = qFeat.rgba ? ygoQcsrGrid200(qFeat.rgba) : null;

    // Helper: when qGrid confirms QCSR foil, upgrade any same-number target to its unique QCSR sibling.
    const qcsrOfCanon = (canon) => {
        if (!canon) return [];
        return pool.filter((c) => canonNumber(ygoCandNumber(c, details)) === canon && ygoIsQcsr(c, details));
    };
    const curHasQcsr = curIsQcsr || (curCanon ? qcsrOfCanon(curCanon).length > 0 : false);

    // Prioritize BLC1 Silver vs Gold finish decision before cross-code glyph selection when the first
    // two candidates share an identical BLC1 number, identical matching OCR, and identical names after removing (Silver).
    if (/^BLC1-/i.test(curNum) && pool.length >= 2) {
        const c1 = pool[1];
        const c1Num = ygoCandNumber(c1, details);
        const c1F = refFeats.get(c1.ref);
        if (c1F && ygoSameCanon(curNum, c1Num) && curCand.ocr && c1.ocr
            && ygoSameCanon(curCand.ocr, curNum) && ygoSameCanon(c1.ocr, curNum)) {
            const n0 = ygoCandName(curCand, details);
            const n1 = ygoCandName(c1, details);
            const s0 = YGO_SILVER_TAG_RE.test(n0);
            const s1 = YGO_SILVER_TAG_RE.test(n1);
            const stripSilver = (s) => s.replace(/\s*\(Silver\)\s*/gi, ' ').replace(/\s+/g, ' ').trim().toLowerCase();
            if (s0 !== s1 && stripSilver(n0) === stripSilver(n1)) {
                const fin = decideYugiohFinishFromFeatures(qFeat, curCand, c1, c0F, c1F, details);
                if (fin) return fin;
                const sil = qFeat.rgba ? decideYugiohSilverName(qFeat.rgba, { blc1: true }) : null;
                if (sil?.side) return null;
            }
        }
    }

    // Precompute under-art set-code glyph correlation when cross-set resolution is allowed so
    // an unmistakable different set code is not trapped inside the wrong set's same-number finish loop.
    const qBand = (!opts.skipDifferentCode && qFeat.rgba) ? ygoFindSetCodeBand(qFeat.rgba) : null;
    const glyphScores = new Map();
    let bestGlyph = null;
    let secondGlyph = -1;
    let leadGlyph = -1;
    if (qBand && qBand.sc >= 20 && c0F.rgba) {
        const aBand = ygoFindSetCodeBand(c0F.rgba);
        leadGlyph = (aBand && aBand.sc >= 10) ? ygoGlyphCorr(qBand, aBand) : -1;
        glyphScores.set(cur, leadGlyph);
        for (const cand of pool.slice(1)) {
            const cNum = ygoCandNumber(cand, details);
            if (cand.ref === cur || ygoSameCanon(curNum, cNum)) continue;
            const bF = refFeats.get(cand.ref);
            if (!bF?.rgba) continue;
            const bBand = ygoFindSetCodeBand(bF.rgba);
            if (!bBand || bBand.sc < 15) continue;
            const corr = ygoGlyphCorr(qBand, bBand);
            glyphScores.set(cand.ref, corr);
            if (!bestGlyph || corr > bestGlyph.corr) {
                if (bestGlyph && bestGlyph.corr > secondGlyph) secondGlyph = bestGlyph.corr;
                bestGlyph = { cand, corr, sc: bBand.sc };
            } else if (corr > secondGlyph) {
                secondGlyph = corr;
            }
        }
        const rivalGlyph = Math.max(leadGlyph, secondGlyph);
        if (bestGlyph && bestGlyph.corr >= 0.55 && bestGlyph.corr - rivalGlyph >= 0.14) {
            const bCanon = canonNumber(ygoCandNumber(bestGlyph.cand, details));
            const bQcsr = qcsrOfCanon(bCanon);
            // Never let noisy glyph correlation jump away from a QCSR-eligible lead to a non-QCSR set
            // when the scan physically exhibits the orthogonal QCSR foil grid.
            if (qGrid?.isQcsr && bQcsr.length === 1) {
                return { ref: bQcsr[0].ref, stage: 'ygo_subhash_qcsr', sc: bestGlyph.corr };
            }
            if (!(qGrid?.isQcsr && curHasQcsr && !bQcsr.length)) {
                return { ref: bestGlyph.cand.ref, stage: 'ygo_subhash_group', sc: bestGlyph.corr };
            }
        }
    }

    // Same-number Quarter Century Secret Rare (QCSR) resolution via physical orthogonal foil grid.
    const leadIsOrthFoil = ygoIsOrthFoilCand(curCand, details, true) || !!qGrid?.isOverFrame;
    const sameNumQcsr = curCanon
        ? pool.slice(1).filter((c) => ygoSameCanon(curNum, ygoCandNumber(c, details)) && ygoIsQcsr(c, details))
        : [];
    if (curCanon && qGrid) {
        if (!curIsQcsr && !leadIsOrthFoil && sameNumQcsr.length === 1 && qGrid.isQcsr) {
            return { ref: sameNumQcsr[0].ref, stage: 'ygo_qcsr_grid', sc: qGrid.orthAvg, strongGrid: !!qGrid.isStrongQcsr };
        }
        if (curIsQcsr && qGrid.isQcsr) {
            // Orthogonal QCSR grid physically confirmed on the scan — never demote to a same-number non-QCSR.
            return null;
        }
    }

    // Cross-set unique QCSR promotion before wrong-set same-number finish (e.g. RA04 UR/SR vs INFO QCSR):
    // when the scan physically exhibits a strong orthogonal QCSR grid, the lead's set has NO QCSR printing
    // and is not itself an orthogonal-foil rarity (Prismatic Secret/Starlight/Extended Art/GMR/MP21-26/over-frame),
    // and the same-name pool has exactly one QCSR printing not contradicted by set-code glyph correlation.
    if (!opts.skipDifferentCode && qGrid?.isStrongQcsr && !curIsQcsr && !sameNumQcsr.length && !leadIsOrthFoil) {
        const crossQcsr = pool.slice(1).filter((c) => ygoIsQcsr(c, details));
        const hasOrthRival = pool.some((c) => ygoIsOrthFoilCand(c, details, false));
        if (crossQcsr.length === 1 && !hasOrthRival) {
            const target = crossQcsr[0];
            const qcsrGlyph = glyphScores.get(target.ref);
            const glyphContradicts = leadGlyph >= 0.48 && qcsrGlyph != null && qcsrGlyph + 0.12 < leadGlyph;
            if (!glyphContradicts) {
                return { ref: target.ref, stage: 'ygo_qcsr_cross_set', sc: qGrid.orthAvg, strongGrid: true };
            }
        }
    }

    let yearAlts = [];
    const curStamp = ygoStampClass(curCand, details);
    if (curCanon && qFeat.rgba) {
        // 25th Anniversary and Quarter Century Secret Rare are both "year" printings.
        // The LC01 set title matches both, so a QCSR-vs-25th pair is split by stamp
        // class (Quarter Century / (QCSR) before "25th Anniversary") and ranked by the
        // stamp box below instead of the shared year flag.
        yearAlts = [];
        for (const cand of pool.slice(1)) {
            if (!ygoSameCanon(curNum, ygoCandNumber(cand, details))) continue;
            const candStamp = ygoStampClass(cand, details);
            const stampDiff = !!(curStamp && candStamp && curStamp !== candStamp);
            if (!stampDiff && ygoIsYearSide(cand, details) === ygoIsYearSide(curCand, details)) continue;
            // When the scan clearly lacks the orthogonal QCSR foil grid, never promote a QCSR by Eye-of-Anubis stamp similarity.
            if (!curIsQcsr && ygoIsQcsr(cand, details) && qGrid?.isNotQcsr) continue;
            const rgba = refFeats.get(cand.ref)?.rgba;
            if (!rgba) continue;
            yearAlts.push(cand);
        }
        if (yearAlts.length) {
            const stampBox = [168, 246, 198, 276];
            const leadFit = c0F?.rgba ? ygoShiftScore(qFeat.rgba, c0F.rgba, stampBox).luma : -2;
            let bestYear = null;
            let secondFit = -2;
            for (const cand of yearAlts) {
                const fit = ygoShiftScore(qFeat.rgba, refFeats.get(cand.ref).rgba, stampBox).luma;
                if (!bestYear || fit > bestYear.fit) {
                    secondFit = bestYear ? bestYear.fit : secondFit;
                    bestYear = { cand, fit };
                } else if (fit > secondFit) secondFit = fit;
            }
            if (bestYear && bestYear.fit >= 0.45 && bestYear.fit - Math.max(leadFit, secondFit) >= 0.08) {
                return { ref: bestYear.cand.ref, stage: 'ygo_copyright_stamp', sc: bestYear.fit };
            }
        }
    }

    if (curCanon) {
        let bestSame = null;
        for (const cand of pool.slice(1)) {
            if (!ygoSameCanon(curNum, ygoCandNumber(cand, details))) continue;
            if (!curIsQcsr && ygoIsQcsr(cand, details) && qGrid?.isNotQcsr) continue;
            const bF = refFeats.get(cand.ref);
            let year = decideYugiohCopyrightAndStamp(qFeat, curCand, cand, c0F, bF, details);
            // Two imaged year printings were already ranked by absolute stamp fit.
            // Falling through to "who differs more from the plain lead" picks Secret Rare.
            // The copyright-line fill still separates 2020 from 1996 on that pair.
            // A QCSR-vs-25th stamp hit must not be replaced by that footer.
            const candStamp = ygoStampClass(cand, details);
            const qcsrVs25th = !!(curStamp && candStamp && curStamp !== candStamp);
            if (year && yearAlts.length >= 2 && year.stage === 'ygo_copyright_stamp' && !qcsrVs25th) {
                year = decideYugiohCopyrightAndStamp(qFeat, curCand, cand, c0F, bF, details, { footerOnly: true });
            }
            if (year && (!bestSame || (year.sc || 0) > (bestSame.sc || 0))) bestSame = year;
            if (year) continue;
            if (!bF?.rgba) continue;
            const finish = decideYugiohFinishFromFeatures(qFeat, curCand, cand, c0F, bF, details);
            if (finish && (!bestSame || (finish.sc || 0) > (bestSame.sc || 0))) bestSame = finish;
        }
        if (bestSame) return bestSame;
    }

    if (opts.skipDifferentCode) return null;

    // Shared artwork makes a whole-card dgVote sit near zero, so the printed
    // set-code patches decide. The winner has to clear the runner-up; a phone
    // crop whose hash is already worse is left for farFromScan / the caller.
    let bestSub = null;
    let secondScore = 0;
    for (const cand of pool.slice(1)) {
        const cNum = ygoCandNumber(cand, details);
        if (cand.ref === cur || ygoSameCanon(curNum, cNum)) continue;
        const bF = refFeats.get(cand.ref);
        if (!bF?.hp1) continue;
        const yv = ygoSetCodeVote2(qFeat, c0F, bF);
        const score = Math.max(yv.stdD, 0) + Math.max(yv.lnkD, 0);
        if (!bestSub || score > bestSub.score) {
            secondScore = bestSub ? bestSub.score : 0;
            bestSub = { cand, yv, score };
        } else if (score > secondScore) {
            secondScore = score;
        }
    }
    if (bestSub && bestSub.score >= 0.22 && bestSub.yv.v > 0.20 && bestSub.score - secondScore >= 0.08) {
        const subGlyph = glyphScores.get(bestSub.cand.ref);
        const topGlyph = bestGlyph ? bestGlyph.corr : -1;
        const glyphContradicts = subGlyph != null && (
            (leadGlyph >= 0.40 && subGlyph + 0.05 < leadGlyph)
            || (topGlyph >= 0.50 && bestGlyph.cand.ref !== bestSub.cand.ref && topGlyph - subGlyph >= 0.10)
        );
        if (!glyphContradicts) {
            const sCanon = canonNumber(ygoCandNumber(bestSub.cand, details));
            const sQcsr = qcsrOfCanon(sCanon);
            if (qGrid?.isQcsr && sQcsr.length === 1) {
                return { ref: sQcsr[0].ref, stage: 'ygo_subhash_qcsr', sc: bestSub.score };
            }
            return { ref: bestSub.cand.ref, stage: 'ygo_subhash_group', sc: bestSub.score };
        }
    }

    return null;
}

function ygoPoolFromRow(row, pack, details) {
    const cands = Array.isArray(row?.cands) ? row.cands.slice() : [];
    if (!cands.length) return [];
    const base0 = ygoBaseCardName(details[cands[0].ref]?.name || cands[0].tuple?.[1] || cands[0].name || '');
    const pool = [];
    const seen = new Set();
    const push = (c) => {
        if (!c?.ref || seen.has(c.ref)) return;
        const name = details[c.ref]?.name || c.tuple?.[1] || c.name || '';
        if (base0 && ygoBaseCardName(name) !== base0) return;
        seen.add(c.ref);
        pool.push(c.tuple ? c : { ...c, tuple: [c.ref, name, details[c.ref]?.number || c.num || '', details[c.ref]?.group_abbr || '', details[c.ref]?.group_name || c.set_name || ''] });
    };
    for (const c of cands) push(c);
    const sibs = details[cands[0].ref]?.variant_siblings || [];
    for (const ref of sibs) {
        const d = details[ref];
        if (!d) continue;
        push({ ref, tuple: [ref, d.name || '', d.number || '', d.group_abbr || '', d.group_name || ''] });
    }
    if (pack?.refs) {
        for (const t of pack.refs) {
            if (!t?.[0]) continue;
            push({ ref: t[0], tuple: t });
        }
    }
    return pool;
}

/**
 * Row-level Yu-Gi-Oh reprint / set-code entry.
 * A hard OCR canon hit promotes that printing. A fuzzy OCR hit has to agree with
 * `ygoSetCodeVote2` on the under-art code. Empty or tied OCR falls through to the
 * same-code copyright/stamp/finish resolvers and the different-code patch vote.
 */
export function resolveYugiohReprintOrCode(row, qRgba, pack, refFeats, details = {}) {
    const qFeat = qRgba?.hp1 ? qRgba : extractReprintFeatures(qRgba, qRgba?.length === YGO_W * YGO_H * 4 ? YGO_W : undefined, YGO_H);
    if (!qFeat) return null;
    const det = details && Object.keys(details).length ? details : (row?.details || {});
    const pool = ygoPoolFromRow(row, pack, det);
    if (pool.length < 2 || !refFeats?.get?.(pool[0].ref)) return null;

    const ocrLines = [];
    if (row?.ocrText) ocrLines.push(...String(row.ocrText).split('\n'));
    if (row?.ocrNumber) ocrLines.push(String(row.ocrNumber));
    const ocrPool = pool.map((c) => ({
        ref: c.ref,
        number: ygoCandNumber(c, det),
        name_id: 1,
    }));
    const ocrHit = ocrLines.length ? matchYugiohCandidatesByOcr(ocrPool, ocrLines) : null;
    const verifiedCode = ygoVerifiedFullCode(ocrHit?.reason);
    const ocrHard = row?.ocrState === 'decided' && !!ocrHit?.decidedRef && verifiedCode;
    const ocrLocksLead = !!(verifiedCode && ocrHit && (
        ocrHit.decidedRef === pool[0].ref
        || (!ocrHit.decidedRef && ocrHit.number && ygoSameCanon(ocrHit.number, ygoCandNumber(pool[0], det)))
    ));
    if (ocrHit?.decidedRef && ocrHit.decidedRef !== pool[0].ref) {
        const target = pool.find((c) => c.ref === ocrHit.decidedRef);
        const dist = target?.d;
        const exact = (ocrHit.conf || 0) >= 0.96;
        const tooFar = dist != null && dist > 5.5 && !exact;
        let agrees = exact;
        const bF = refFeats.get(ocrHit.decidedRef);
        const aF = refFeats.get(pool[0].ref);
        if (!exact && bF && aF && qFeat.hp1) {
            const yv = ygoSetCodeVote2(qFeat, aF, bF);
            agrees = yv.v > 0.05 || yv.stdD > 0.05 || yv.lnkD > 0.04;
        }
        if (!tooFar && agrees && !ygoSameCanon(ygoCandNumber(pool[0], det), ygoCandNumber(target || { ref: ocrHit.decidedRef }, det))) {
            return { ref: ocrHit.decidedRef, stage: exact ? 'ygo_ocr_setcode' : 'ygo_ocr_vote', sc: ocrHit.conf };
        }
    }

    return decideYugiohReprintFromFeatures(qFeat, pool, refFeats, det, {
        skipDifferentCode: ocrHard || ocrLocksLead,
    });
}
