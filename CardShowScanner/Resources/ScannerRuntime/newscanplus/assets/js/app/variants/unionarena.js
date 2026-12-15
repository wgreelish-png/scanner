/**
 * variants/unionarena.js — Dedicated single-image Star Parallel vs Plain sibling resolver for Union Arena (tcgp:81).
 *
 * Foil plain commons/uncommons in Advanced Decks (e.g. UE10DC Bleach) reflect dark under flatbed lighting
 * and visually hash closer to the black-background 1-Star parallel `(C*)`/`(U*)`, even though the plain
 * card has a crisp neutral white rarity pill `[C]`/`[U]` at bottom-left and white `BP` digits, whereas the
 * star parallel has a dark/holo `[C★]`/`[U★]` pill and gold `BP` digits.
 */

export const GAME_KEY = 'tcgp:81';

const UA_STAR_SUFFIX_RE = /\s*\([CURS]R?\*+\)\s*$/i;

function uaBaseName(name) {
    return String(name || '').replace(UA_STAR_SUFFIX_RE, '').trim().toLowerCase();
}

export function uaStarMetrics(rgba, w, h) {
    if (!rgba || !w || !h) return null;
    // BP digits region (bottom-left above card code): x 0.05..0.30, y 0.895..0.955
    let bpBright = 0;
    let bpWarmSum = 0;
    let bpSatSum = 0;
    const by0 = Math.max(0, Math.round(h * 0.895));
    const by1 = Math.min(h, Math.round(h * 0.955));
    const bx0 = Math.max(0, Math.round(w * 0.05));
    const bx1 = Math.min(w, Math.round(w * 0.30));
    for (let y = by0; y < by1; y++) {
        const row = y * w;
        for (let x = bx0; x < bx1; x++) {
            const o = (row + x) << 2;
            const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
            const l = 0.299 * r + 0.587 * g + 0.114 * b;
            if (l > 140) {
                bpBright++;
                bpWarmSum += (r + g) * 0.5 - b;
                bpSatSum += Math.max(r, g, b) - Math.min(r, g, b);
            }
        }
    }
    // Bottom-left rarity pill region: x 0.275..0.345, y 0.955..0.985
    let pillWhite = 0;
    let pillTot = 0;
    let pillSatSum = 0;
    let pillLumaSum = 0;
    const py0 = Math.max(0, Math.round(h * 0.955));
    const py1 = Math.min(h, Math.round(h * 0.985));
    const px0 = Math.max(0, Math.round(w * 0.275));
    const px1 = Math.min(w, Math.round(w * 0.345));
    for (let y = py0; y < py1; y++) {
        const row = y * w;
        for (let x = px0; x < px1; x++) {
            const o = (row + x) << 2;
            const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
            const l = 0.299 * r + 0.587 * g + 0.114 * b;
            const sat = Math.max(r, g, b) - Math.min(r, g, b);
            pillTot++;
            pillLumaSum += l;
            pillSatSum += sat;
            if (l > 170 && sat < 35) pillWhite++;
        }
    }
    return {
        bpWarm: bpBright ? bpWarmSum / bpBright : 0,
        bpSat: bpBright ? bpSatSum / bpBright : 0,
        pillWhiteFrac: pillTot ? pillWhite / pillTot : 0,
        pillSat: pillTot ? pillSatSum / pillTot : 0,
        pillLuma: pillTot ? pillLumaSum / pillTot : 0,
    };
}

export function resolveUnionArenaVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    scanHi = null,
    candidates = [],
    refImages = null,
}) {
    if (!candidates.length || !refImages) return null;
    const top = candidates[0];
    if (!top.set_name || !top.num) return null;

    const topIsStar = UA_STAR_SUFFIX_RE.test(String(top.name || ''));
    const topBase = uaBaseName(top.name);
    if (!topBase) return null;

    const sib = candidates.slice(1).find((c) => {
        if (!c || c.ref === top.ref) return false;
        if (c.set_name !== top.set_name || String(c.num || '') !== String(top.num || '')) return false;
        if (UA_STAR_SUFFIX_RE.test(String(c.name || '')) === topIsStar) return false;
        return uaBaseName(c.name) === topBase;
    });
    if (!sib) return null;

    const plainCand = topIsStar ? sib : top;
    const starCand = topIsStar ? top : sib;

    const getEntry = (refKey) => (refImages instanceof Map ? refImages.get(refKey) : refImages[refKey]) || null;
    const plainEntry = getEntry(plainCand.ref);
    const starEntry = getEntry(starCand.ref);
    if (!plainEntry?.rgba || !starEntry?.rgba) return null;

    const plainM = uaStarMetrics(plainEntry.rgba, plainEntry.w || 200, plainEntry.h || 280);
    const starM = uaStarMetrics(starEntry.rgba, starEntry.w || 200, starEntry.h || 280);
    if (!plainM || !starM) return null;

    // Only decide when the catalog pair itself exhibits the white-pill plain vs dark/gold star contrast.
    if (plainM.pillWhiteFrac < 0.08) return null;
    if (starM.bpWarm < 35 && starM.pillWhiteFrac > 0.04) return null;

    const qRgba = scanHi?.rgba || scanRgba;
    const qW = scanHi?.rgba ? (scanHi.w || scanW) : scanW;
    const qH = scanHi?.rgba ? (scanHi.h || scanH) : scanH;
    const scanM = uaStarMetrics(qRgba, qW, qH);
    if (!scanM) return null;

    let wantStar = null;
    if (scanM.pillWhiteFrac >= 0.08 && scanM.pillSat < 28 && scanM.bpWarm < 20) {
        wantStar = false;
    } else if (scanM.bpWarm >= 35 || (scanM.pillWhiteFrac <= 0.04 && scanM.pillSat >= 35)) {
        wantStar = true;
    }
    if (wantStar === null) return null;

    const target = wantStar ? starCand : plainCand;
    const tVars = Array.isArray(target.variants) ? target.variants : [];
    const v = tVars.find((x) => x.primary) || tVars[0] || null;
    return {
        game: GAME_KEY,
        ref: target.ref,
        variantId: v?.id ?? null,
        printing: v?.label ?? null,
        changedRef: target.ref !== top.ref,
        reason: wantStar ? 'ua_star_parallel' : 'ua_plain_white_pill',
        confidence: 0.94,
        metrics: { scan: scanM, plainRef: plainM, starRef: starM },
    };
}
