/**
 * variants/cyberpunk.js — Dedicated Welcome to Night City Retail vs Beta disambiguator for Cyberpunk TCG (tcgp:92).
 *
 * Retail (`049`) and Beta (`B049`) share identical artwork and layout except for:
 *  1. The 45-degree yellow card-number tab at bottom-left (`[0.03, 0.885, 0.13, 0.085]`): `049` vs `B049`.
 *  2. The bottom-center edition emblem (`[0.44, 0.915, 0.12, 0.065]`): Retail diamond vs Beta chevron.
 */

export const GAME_KEY = 'tcgp:92';

const WNC_EDITION_RE = /\bWelcome to Night City\s*-\s*(Retail|Beta)\b/i;

function normCpNum(num) {
    return String(num || '').trim().toUpperCase().replace(/^B(?=[0-9])/, '').replace(/^0+/, '') || '';
}

function resizeGray(rgba, sw, sh, dw, dh) {
    const out = new Float32Array(dw * dh);
    for (let y = 0; y < dh; y++) {
        const sy = Math.min(sh - 1, Math.floor(((y + 0.5) * sh) / dh));
        const sRow = sy * sw;
        const dRow = y * dw;
        for (let x = 0; x < dw; x++) {
            const sx = Math.min(sw - 1, Math.floor(((x + 0.5) * sw) / dw));
            const o = (sRow + sx) << 2;
            out[dRow + x] = 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
        }
    }
    return out;
}

function bestPatchNcc(qG, rG, W, H, rx, ry, rw, rh, rad = 8) {
    const x0 = Math.round(rx * W);
    const y0 = Math.round(ry * H);
    const x1 = Math.round((rx + rw) * W);
    const y1 = Math.round((ry + rh) * H);
    let best = -2;
    for (let dy = -rad; dy <= rad; dy++) {
        for (let dx = -rad; dx <= rad; dx++) {
            let sA = 0, sB = 0, n = 0;
            for (let y = y0; y < y1; y++) {
                const qy = y + dy;
                if (qy < 0 || qy >= H) continue;
                const qRow = qy * W;
                const rRow = y * W;
                for (let x = x0; x < x1; x++) {
                    const qx = x + dx;
                    if (qx < 0 || qx >= W) continue;
                    sA += qG[qRow + qx];
                    sB += rG[rRow + x];
                    n++;
                }
            }
            if (n < 20) continue;
            const mA = sA / n;
            const mB = sB / n;
            let dot = 0, nA = 0, nB = 0;
            for (let y = y0; y < y1; y++) {
                const qy = y + dy;
                if (qy < 0 || qy >= H) continue;
                const qRow = qy * W;
                const rRow = y * W;
                for (let x = x0; x < x1; x++) {
                    const qx = x + dx;
                    if (qx < 0 || qx >= W) continue;
                    const a = qG[qRow + qx] - mA;
                    const b = rG[rRow + x] - mB;
                    dot += a * b;
                    nA += a * a;
                    nB += b * b;
                }
            }
            const c = dot / (Math.sqrt(nA * nB) + 1e-6);
            if (c > best) best = c;
        }
    }
    return best;
}

export function resolveCyberpunkVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    scanHi = null,
    candidates = [],
    refImages = null,
    refHiImages = null,
}) {
    if (!candidates.length) return null;
    const top = candidates[0];
    const mTop = String(top.set_name || '').match(WNC_EDITION_RE);
    if (!mTop) return null;
    const topEd = mTop[1].toLowerCase();
    const topName = String(top.name || '').trim().toLowerCase();
    const topNormNum = normCpNum(top.num);

    const sib = candidates.slice(1).find((c) => {
        if (!c || c.ref === top.ref) return false;
        const mC = String(c.set_name || '').match(WNC_EDITION_RE);
        if (!mC || mC[1].toLowerCase() === topEd) return false;
        if (String(c.name || '').trim().toLowerCase() !== topName) return false;
        if (topNormNum && c.num && normCpNum(c.num) !== topNormNum) return false;
        return true;
    });
    if (!sib) return null;

    const getRef = (refKey) => {
        const hi = refHiImages instanceof Map ? refHiImages.get(refKey) : refHiImages?.[refKey];
        if (hi?.rgba) return hi;
        return (refImages instanceof Map ? refImages.get(refKey) : refImages?.[refKey]) || null;
    };
    const topImg = getRef(top.ref);
    const sibImg = getRef(sib.ref);
    if (!topImg?.rgba || !sibImg?.rgba) return null;

    const qRgba = scanHi?.rgba || scanRgba;
    const qW = scanHi?.rgba ? (scanHi.w || scanW) : scanW;
    const qH = scanHi?.rgba ? (scanHi.h || scanH) : scanH;
    const W = (qW >= 360 && (topImg.w || 200) >= 360 && (sibImg.w || 200) >= 360) ? 400 : 200;
    const H = W === 400 ? 560 : 280;
    const rad = W === 400 ? 8 : 4;

    const qG = resizeGray(qRgba, qW, qH, W, H);
    const tG = resizeGray(topImg.rgba, topImg.w || 200, topImg.h || 280, W, H);
    const sG = resizeGray(sibImg.rgba, sibImg.w || 200, sibImg.h || 280, W, H);

    const scoreTop =
        bestPatchNcc(qG, tG, W, H, 0.03, 0.885, 0.13, 0.085, rad)
        + bestPatchNcc(qG, tG, 0.44, 0.915, 0.12, 0.065, rad);
    const scoreSib =
        bestPatchNcc(qG, sG, W, H, 0.03, 0.885, 0.13, 0.085, rad)
        + bestPatchNcc(qG, sG, 0.44, 0.915, 0.12, 0.065, rad);
    const margin = scoreSib - scoreTop;
    if (margin < 0.045) return null;

    const tVars = Array.isArray(sib.variants) ? sib.variants : [];
    const v = tVars.find((x) => x.primary) || tVars[0] || null;
    return {
        game: GAME_KEY,
        ref: sib.ref,
        variantId: v?.id ?? null,
        printing: v?.label ?? null,
        changedRef: true,
        reason: topEd === 'beta' ? 'cp_retail_over_beta' : 'cp_beta_over_retail',
        confidence: Math.min(0.96, 0.8 + margin),
        metrics: { scoreTop, scoreSib, margin, W, H },
    };
}
