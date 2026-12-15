/**
 * variants/riftbound.js — Dedicated single-image Foil vs Normal & OP Promo sibling detection for Riftbound (tcgp:89).
 *
 * Handles when scanning on 'Any' printing preference:
 *  1. Same-card Foil vs Normal using reference-aligned flat-region luma std (`card.lumaStd`),
 *     vertical luma wave (`card.waveL`), and body flat-pixel luma std (`body.lumaStd`).
 *  2. Same-art `Riftbound Organized Play Promotional Cards` (`['Foil']`) vs Base Set (`['Normal', 'Foil']`)
 *     sibling resolution.
 *  3. `Riftbound Promotional Cards` prerelease banner vs the base printing. The gold PRERELEASE
 *     stamp on the left of the art is the only switch; foil shine does not promote that set.
 */

import {
    toWorkSurface,
    alignReference,
    zoneFlatFoilMetrics,
    findVariant,
    baseCardName,
    subhashDist,
} from './common.js';

export const GAME_KEY = 'tcgp:89';

export const RIFTBOUND_CARD_ZONE = [0.08, 0.08, 0.92, 0.88];
export const RIFTBOUND_BODY_ZONE = [0.10, 0.56, 0.90, 0.86];
export const REG_PROMO = [0.40, 0.915, 0.60, 0.955, 16, 6, 2, 3];
/** Gold PRERELEASE banner on the left of the art, just above the type line. 200x280 pixels. */
const PRERELEASE_STAMP = [20, 112, 78, 136];

const CARD_W = 200;
const CARD_H = 280;

function luma200(rgba) {
    const g = new Float32Array(CARD_W * CARD_H);
    for (let i = 0; i < CARD_W * CARD_H; i++) {
        const o = i * 4;
        g[i] = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
    }
    return g;
}

function areaPoolRegion(plane, reg) {
    let [x0, y0, x1, y1, w, h, sx, sy] = reg;
    const cw = (x1 - x0) / w;
    const ch = (y1 - y0) / h;
    x0 -= sx * cw; x1 += sx * cw;
    y0 -= sy * ch; y1 += sy * ch;
    const pw = w + 2 * sx;
    const ph = h + 2 * sy;
    const px0 = Math.max(0, Math.floor(CARD_W * x0));
    const py0 = Math.max(0, Math.floor(CARD_H * y0));
    const px1 = Math.min(CARD_W, Math.floor(CARD_W * x1));
    const py1 = Math.min(CARD_H, Math.floor(CARD_H * y1));
    const sw = Math.max(1, px1 - px0);
    const sh = Math.max(1, py1 - py0);
    const out = new Float32Array(pw * ph);
    for (let r = 0; r < ph; r++) {
        const sy0 = py0 + Math.floor((r * sh) / ph);
        const sy1 = Math.max(sy0 + 1, py0 + Math.floor(((r + 1) * sh) / ph));
        for (let c = 0; c < pw; c++) {
            const sx0 = px0 + Math.floor((c * sw) / pw);
            const sx1 = Math.max(sx0 + 1, px0 + Math.floor(((c + 1) * sw) / pw));
            let sum = 0, cnt = 0;
            for (let yy = sy0; yy < sy1; yy++) {
                const rOff = yy * CARD_W;
                for (let xx = sx0; xx < sx1; xx++) {
                    sum += plane[rOff + xx];
                    cnt++;
                }
            }
            out[r * pw + c] = cnt ? sum / cnt : 0;
        }
    }
    return { data: out, w: pw, h: ph, sx, sy };
}

/**
 * Riftbound Organized Play Promo Badge Detector on 200x280 RGBA:
 *   1. Direct subhash comparison on REG_PROMO [0.40..0.60, 0.915..0.955] when OP Promo ref image exists.
 *   2. Reference-free badge detector comparing query bottom-center PROMO pill against flat Main Set border:
 *      - Standard light-textbox cards: measures excess luma in the PROMO pill wings ([91..96] U [104..109])
 *        over the dark bottom border flanks ([78..86] U [114..122]) across y = 251..258.
 *      - Dark-textbox Champion Unit cards (single bottom gold frame line in y = 258..260 with dark row above):
 *        measures the wider dark PROMO pill cutout at inner shoulders ([91..93] U [106..108]) vs outer gold line.
 */
export function detectRiftboundOpPromo(qRgba, mainRefRgba = null, promoRefRgba = null) {
    if (!qRgba || qRgba.length < CARD_W * CARD_H * 4) {
        return { promo: false, subhashWin: false, subhashMargin: 0, isLightPill: false, isDarkChampionPill: false };
    }
    let subhashMargin = 0;
    let subhashWin = false;
    let hasBothRefs = false;
    if (mainRefRgba && promoRefRgba && mainRefRgba.length >= CARD_W * CARD_H * 4 && promoRefRgba.length >= CARD_W * CARD_H * 4) {
        hasBothRefs = true;
        const qPool = areaPoolRegion(luma200(qRgba), REG_PROMO);
        const mPool = areaPoolRegion(luma200(mainRefRgba), REG_PROMO);
        const pPool = areaPoolRegion(luma200(promoRefRgba), REG_PROMO);
        const dMain = subhashDist(qPool, mPool);
        const dPromo = subhashDist(qPool, pPool);
        subhashMargin = dMain - dPromo;
        if ((dPromo < 0.18 && subhashMargin >= 0.04) || (dPromo < 0.35 && subhashMargin >= 0.06)) {
            subhashWin = true;
        }
    }
    const mainSubVeto = hasBothRefs && subhashMargin <= -0.15;

    let bestExcess = -999;
    let sumExcess = 0;
    let darkRows = 0;
    for (let y = 251; y <= 274; y++) {
        let outerSum = 0, outerN = 0;
        for (const [x0, x1] of [[78, 86], [114, 122]]) {
            for (let x = x0; x <= x1; x++) {
                const i = (y * CARD_W + x) * 4;
                outerSum += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
                outerN++;
            }
        }
        const outerMean = outerSum / outerN;
        let lSum = 0, lN = 0, rSum = 0, rN = 0;
        for (let x = 91; x <= 96; x++) {
            const i = (y * CARD_W + x) * 4;
            lSum += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
            lN++;
        }
        for (let x = 104; x <= 109; x++) {
            const i = (y * CARD_W + x) * 4;
            rSum += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
            rN++;
        }
        const lMean = lSum / lN;
        const rMean = rSum / rN;
        const wingMean = 0.5 * (lMean + rMean);
        const minWing = Math.min(lMean, rMean);
        if (outerMean < 42 && minWing - outerMean >= 15) {
            const ex = wingMean - outerMean;
            if (ex > bestExcess) bestExcess = ex;
            if (ex > 25) {
                sumExcess += ex;
                darkRows++;
            }
        }
    }
    const isLightPill = !mainSubVeto && (
        (bestExcess >= 50 && sumExcess >= 140 && darkRows >= 3)
        || (bestExcess >= 70 && sumExcess >= 140 && darkRows >= 2)
    );

    let tbSum = 0, tbN = 0;
    for (let y = 246; y <= 252; y++) {
        for (const [x0, x1] of [[78, 86], [114, 122]]) {
            for (let x = x0; x <= x1; x++) {
                const i = (y * CARD_W + x) * 4;
                tbSum += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
                tbN++;
            }
        }
    }
    const tbMean = tbSum / tbN;
    let bestRow = 259, maxOuter = -1;
    for (let y = 258; y <= 260; y++) {
        let s = 0, n = 0;
        for (const [x0, x1] of [[78, 85], [115, 122]]) {
            for (let x = x0; x <= x1; x++) {
                const i = (y * CARD_W + x) * 4;
                s += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
                n++;
            }
        }
        if (s / n > maxOuter) {
            maxOuter = s / n;
            bestRow = y;
        }
    }
    let row257Outer = 0, row257N = 0;
    for (const [x0, x1] of [[78, 85], [115, 122]]) {
        for (let x = x0; x <= x1; x++) {
            const i = (257 * CARD_W + x) * 4;
            row257Outer += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
            row257N++;
        }
    }
    const row257Mean = row257Outer / row257N;
    let shSum = 0, shN = 0;
    for (const [x0, x1] of [[91, 93], [106, 108]]) {
        for (let x = x0; x <= x1; x++) {
            const i = (bestRow * CARD_W + x) * 4;
            shSum += 0.299 * qRgba[i] + 0.587 * qRgba[i + 1] + 0.114 * qRgba[i + 2];
            shN++;
        }
    }
    const shMean = shSum / shN;
    const shRatio = maxOuter > 0 ? shMean / maxOuter : 1;
    const isDarkChampionPill = !mainSubVeto && tbMean < 28 && row257Mean < 8 && maxOuter >= 55 && shRatio < 0.25;

    return {
        promo: subhashWin || isLightPill || isDarkChampionPill,
        subhashWin,
        subhashMargin: +subhashMargin.toFixed(3),
        isLightPill,
        isDarkChampionPill,
        bestExcess: +bestExcess.toFixed(1),
        sumExcess: +sumExcess.toFixed(1),
        darkRows,
        shRatio: +shRatio.toFixed(3),
    };
}

function patchNcc(query, ref, x0, y0, x1, y1, dx, dy) {
    let sq = 0;
    let sr = 0;
    let n = 0;
    const qv = [];
    const rv = [];
    for (let y = y0; y < y1; y++) {
        const yy = y + dy;
        if (yy < 0 || yy >= CARD_H) return -1;
        for (let x = x0; x < x1; x++) {
            const xx = x + dx;
            if (xx < 0 || xx >= CARD_W) return -1;
            const iq = (yy * CARD_W + xx) * 4;
            const ir = (y * CARD_W + x) * 4;
            const lq = 0.299 * query[iq] + 0.587 * query[iq + 1] + 0.114 * query[iq + 2];
            const lr = 0.299 * ref[ir] + 0.587 * ref[ir + 1] + 0.114 * ref[ir + 2];
            qv.push(lq);
            rv.push(lr);
            sq += lq;
            sr += lr;
            n++;
        }
    }
    if (!n) return -1;
    sq /= n;
    sr /= n;
    let dot = 0;
    let vq = 0;
    let vr = 0;
    for (let i = 0; i < n; i++) {
        const dq = qv[i] - sq;
        const dr = rv[i] - sr;
        dot += dq * dr;
        vq += dq * dq;
        vr += dr * dr;
    }
    return dot / (Math.sqrt(vq * vr) + 1e-6);
}

/**
 * PRERELEASE banner on Riftbound Promotional Cards. The banner is the left-art difference
 * between that printing and the base set. Foil glare is not a stamp.
 * `stamp` promotes the promotional card. `plain` demotes it back to the base printing.
 */
export function detectRiftboundPrereleaseStamp(qRgba, baseRgba, preRgba) {
    const none = { stamp: false, plain: false, nPre: 0, nBase: 0, refs: 0 };
    if (!qRgba || !baseRgba || !preRgba) return none;
    if (qRgba.length < CARD_W * CARD_H * 4 || baseRgba.length < CARD_W * CARD_H * 4 || preRgba.length < CARD_W * CARD_H * 4) return none;
    const [x0, y0, x1, y1] = PRERELEASE_STAMP;
    const refs = patchNcc(preRgba, baseRgba, x0, y0, x1, y1, 0, 0);
    if (refs > 0.50) return { ...none, refs };
    let best = null;
    for (let dy = -4; dy <= 4; dy++) {
        for (let dx = -4; dx <= 4; dx++) {
            const nPre = patchNcc(qRgba, preRgba, x0, y0, x1, y1, dx, dy);
            const nBase = patchNcc(qRgba, baseRgba, x0, y0, x1, y1, dx, dy);
            if (nPre < -0.5 || nBase < -0.5) continue;
            const score = Math.max(nPre, nBase);
            if (!best || score > best.score) best = { nPre, nBase, score };
        }
    }
    if (!best) return { ...none, refs };
    return {
        stamp: best.nPre >= 0.55 && best.nPre - best.nBase >= 0.22,
        plain: best.nBase >= 0.55 && best.nBase - best.nPre >= 0.22,
        nPre: +best.nPre.toFixed(3),
        nBase: +best.nBase.toFixed(3),
        refs: +refs.toFixed(3),
    };
}

/**
 * Evaluate Riftbound Foil vs Normal on `scanSurf` against aligned `refSurf`.
 */
export function detectRiftboundFoil(scanSurf, refSurf) {
    if (!scanSurf || !refSurf) return { isFoil: false, confidence: 0, metrics: null };
    const aligned = alignReference(scanSurf, refSurf);
    const card = zoneFlatFoilMetrics(scanSurf, aligned, RIFTBOUND_CARD_ZONE);
    const body = zoneFlatFoilMetrics(scanSurf, aligned, RIFTBOUND_BODY_ZONE);

    const isFoil =
        (card.lumaStd >= 23.0 && card.waveL >= 18.0) ||
        body.lumaStd >= 23.0 ||
        (card.chromaP90 >= 40.0 && card.lumaStd >= 20.0);

    return {
        isFoil,
        confidence: isFoil ? 0.9 : 0.82,
        metrics: { card, body },
    };
}

/**
 * Artist signature vs the overnumbered / base printing. The green monogram sits in the
 * right art (x 0.55..0.92, y 0.25..0.58), as on Nasus 192-star/166 vs 192/166.
 * `signature` promotes the signed card. `plain` keeps the unsigned sibling.
 */
export function detectRiftboundSignature(scanSurf, baseSurf, sigSurf) {
    const none = { signature: false, plain: false, mask: 0, hit: 0, ratio: 0 };
    if (!scanSurf || !baseSurf || !sigSurf) return none;
    const W = scanSurf.W, H = scanSurf.H;
    const x0 = Math.round(0.55 * W), x1 = Math.round(0.92 * W);
    const y0 = Math.round(0.25 * H), y1 = Math.round(0.58 * H);
    let mask = 0, hit = 0;
    for (let y = y0; y < y1; y++) {
        for (let x = x0; x < x1; x++) {
            const i = y * W + x;
            const gex = (p) => p.G[i] - Math.max(p.R[i], p.Bl[i]);
            if (!(gex(sigSurf) > 22 && sigSurf.G[i] > 85 && gex(sigSurf) > gex(baseSurf) + 15)) continue;
            mask++;
            if (gex(scanSurf) > 8 && scanSurf.G[i] > 70) hit++;
        }
    }
    const ratio = mask ? hit / mask : 0;
    return {
        signature: mask >= 40 && hit >= 18 && ratio >= 0.28,
        plain: mask >= 40 && ratio <= 0.12,
        mask,
        hit,
        ratio: +ratio.toFixed(3),
    };
}

function riftboundIsSignature(cand) {
    const name = String(cand?.name || '');
    const num = String(cand?.num || '');
    return /\bSignature\b/i.test(name) || /\d+\s*\*/.test(num);
}

/**
 * Main entry point for Riftbound single-image variant & Promo sibling resolution when on 'Any' scan.
 */
export function resolveRiftboundVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    candidates = [],
    refImages = null,
    allowGenericSameRefFoil = true,
}) {
    if (!candidates.length) return null;
    const top = candidates[0];
    const scanSurf = toWorkSurface(scanRgba, scanW, scanH);
    if (!scanSurf) return null;

    const getRefSurf = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        if (!entry || !entry.rgba) return null;
        return toWorkSurface(entry.rgba, entry.w || 200, entry.h || 280);
    };

    const topBase = baseCardName(top.name);
    const isOpPromoSet = (setName) => /organized play promotional/i.test(String(setName || ''));
    const isPrereleaseSet = (setName) => /\bpromotional\b/i.test(String(setName || '')) && !isOpPromoSet(setName);
    const getRefRgba = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        return entry?.rgba || null;
    };
    const topIsPre = isPrereleaseSet(top.set_name);
    const preSibling = candidates.slice(1).find((c) => {
        if (baseCardName(c.name) !== topBase) return false;
        return topIsPre !== isPrereleaseSet(c.set_name);
    });
    if (preSibling && scanW === CARD_W && scanH === CARD_H) {
        const baseCand = topIsPre ? preSibling : top;
        const preCand = topIsPre ? top : preSibling;
        const banner = detectRiftboundPrereleaseStamp(scanRgba, getRefRgba(baseCand.ref), getRefRgba(preCand.ref));
        if (banner.stamp || banner.plain) {
            const target = banner.stamp ? preCand : baseCand;
            const targetVars = target.variants || [];
            const baseSurf = getRefSurf(baseCand.ref);
            const foilRes = baseSurf ? detectRiftboundFoil(scanSurf, baseSurf) : { isFoil: true };
            const wantFoil = banner.stamp || foilRes.isFoil;
            const chosenVar =
                (wantFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal')) ||
                targetVars.find((v) => v.primary) ||
                targetVars[0] ||
                null;
            return {
                game: GAME_KEY,
                ref: target.ref,
                variantId: chosenVar?.id ?? null,
                printing: chosenVar?.label ?? null,
                changedRef: target.ref !== top.ref,
                reason: banner.stamp ? 'riftbound_prerelease_stamp' : 'riftbound_base_over_prerelease',
                confidence: 0.9,
                metrics: { banner },
            };
        }
    }

    const topIsSig = riftboundIsSignature(top);
    const sigSibling = candidates.slice(1).find((c) => {
        if (baseCardName(c.name) !== topBase) return false;
        return riftboundIsSignature(c) !== topIsSig && (topIsSig || riftboundIsSignature(c));
    });
    if (sigSibling) {
        const baseCand = topIsSig ? sigSibling : top;
        const sigCand = topIsSig ? top : sigSibling;
        const mark = detectRiftboundSignature(scanSurf, getRefSurf(baseCand.ref), getRefSurf(sigCand.ref));
        if (mark.signature || mark.plain) {
            const target = mark.signature ? sigCand : baseCand;
            const targetVars = target.variants || [];
            const baseSurf = getRefSurf(baseCand.ref);
            const foilRes = baseSurf ? detectRiftboundFoil(scanSurf, baseSurf) : { isFoil: false };
            const chosenVar =
                (foilRes.isFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal')) ||
                targetVars.find((v) => v.primary) ||
                targetVars[0] ||
                null;
            return {
                game: GAME_KEY,
                ref: target.ref,
                variantId: chosenVar?.id ?? null,
                printing: chosenVar?.label ?? null,
                changedRef: target.ref !== top.ref,
                reason: mark.signature ? 'riftbound_signature' : 'riftbound_base_over_signature',
                confidence: 0.9,
                metrics: { mark },
            };
        }
    }

    const topIsPromo = isOpPromoSet(top.set_name);
    const promoSibling = candidates.slice(1).find((c) => {
        if (baseCardName(c.name) !== topBase) return false;
        return topIsPromo !== isOpPromoSet(c.set_name);
    });

    if (promoSibling) {
        const baseCand = topIsPromo ? promoSibling : top;
        const promoCand = topIsPromo ? top : promoSibling;
        const refSurf = getRefSurf(baseCand.ref) || getRefSurf(top.ref);
        const promoSurf = getRefSurf(promoCand.ref);
        const badge = scanSurf.W === CARD_W && scanSurf.H === CARD_H
            ? detectRiftboundOpPromo(scanRgba, getRefRgba(baseCand.ref), getRefRgba(promoCand.ref))
            : { promo: false };
        if (!refSurf && !badge.promo) {
            return null;
        }
        if (!badge.promo && !allowGenericSameRefFoil) {
            if (!topIsPromo) return null;
            return {
                game: GAME_KEY,
                ref: baseCand.ref,
                variantId: null,
                printing: null,
                changedRef: true,
                reason: 'riftbound_base_over_promo',
                confidence: 0.88,
                metrics: { badge },
            };
        }
        const aligned = refSurf ? alignReference(scanSurf, refSurf) : scanSurf;
        const card = zoneFlatFoilMetrics(scanSurf, aligned, RIFTBOUND_CARD_ZONE);
        const body = zoneFlatFoilMetrics(scanSurf, aligned, RIFTBOUND_BODY_ZONE);
        const isFoil =
            badge.promo ||
            card.chromaP90 >= 30.0 ||
            (card.lumaStd >= 20.0 && card.waveL >= 18.0) ||
            body.lumaStd >= 20.0;
        const target = badge.promo ? promoCand : baseCand;
        const targetVars = target.variants || [];
        const chosenVar =
            (isFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal')) ||
            targetVars.find((v) => v.primary) ||
            targetVars[0] ||
            null;
        return {
            game: GAME_KEY,
            ref: target.ref,
            variantId: chosenVar?.id ?? null,
            printing: chosenVar?.label ?? null,
            changedRef: target.ref !== top.ref,
            reason: badge.promo ? 'riftbound_promo_foil_sibling' : (isFoil ? 'riftbound_base_foil_sibling' : 'riftbound_base_normal_sibling'),
            confidence: badge.promo ? 0.9 : 0.85,
            metrics: { card, body, badge },
        };
    }

    const metalRe = /\(Metal\)/i;
    const topMetal = metalRe.test(top.name || '');
    const sameNum = (a, b) => {
        const na = String(a || '').replace(/\s+/g, '');
        const nb = String(b || '').replace(/\s+/g, '');
        return !!na && na === nb;
    };
    const metalSibling = candidates.slice(1).find((c) => {
        if (baseCardName(c.name) !== topBase) return false;
        if (String(c.set_name || '') !== String(top.set_name || '')) return false;
        if (!isOpPromoSet(c.set_name) || !isOpPromoSet(top.set_name)) return false;
        if (!sameNum(c.num, top.num)) return false;
        return metalRe.test(c.name || '') !== topMetal;
    });
    if (metalSibling) {
        const plainCand = topMetal ? metalSibling : top;
        const metalCand = topMetal ? top : metalSibling;
        const plainSurf = getRefSurf(plainCand.ref);
        if (plainSurf) {
            const foilRes = detectRiftboundFoil(scanSurf, plainSurf);
            const target = foilRes.isFoil ? metalCand : plainCand;
            const targetVars = target.variants || [];
            const chosenVar =
                (foilRes.isFoil ? findVariant(targetVars, 'Foil') : findVariant(targetVars, 'Normal')) ||
                targetVars.find((v) => v.primary) ||
                targetVars[0] ||
                null;
            return {
                game: GAME_KEY,
                ref: target.ref,
                variantId: chosenVar?.id ?? null,
                printing: chosenVar?.label ?? null,
                changedRef: target.ref !== top.ref,
                reason: foilRes.isFoil ? 'riftbound_metal_foil' : 'riftbound_metal_plain',
                confidence: foilRes.confidence,
                metrics: foilRes.metrics,
            };
        }
    }

    const vars = Array.isArray(top.variants) ? top.variants : [];
    const varLabels = new Set(vars.map((v) => v.label));
    const topRefSurf = getRefSurf(top.ref);
    if (allowGenericSameRefFoil && varLabels.has('Foil') && varLabels.has('Normal') && topRefSurf) {
        const foilRes = detectRiftboundFoil(scanSurf, topRefSurf);
        const v = findVariant(vars, foilRes.isFoil ? 'Foil' : 'Normal');
        if (v) {
            return {
                game: GAME_KEY,
                ref: top.ref,
                variantId: v.id,
                printing: v.label,
                changedRef: false,
                reason: foilRes.isFoil ? 'riftbound_flat_foil' : 'riftbound_flat_normal',
                confidence: foilRes.confidence,
                metrics: foilRes.metrics,
            };
        }
    }

    return null;
}
