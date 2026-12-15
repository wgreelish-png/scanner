/**
 * variants/lorcana.js — Dedicated single-image Cold Foil vs Normal detection for Disney Lorcana (tcgp:71).
 *
 * Physical signature:
 *  Lorcana Cold Foil cards produce a strong vertical luminance wave (`card.waveL >= 24.0`) and
 *  elevated flat-pixel luma standard deviation (`card.lumaStd >= 21.0`) with chroma shift
 *  (`card.chromaP90 >= 40.0`) when compared against the aligned CDN reference image.
 */

import { toWorkSurface, alignReference, zoneFlatFoilMetrics, findVariant, cardBaseName } from './common.js';

export const GAME_KEY = 'tcgp:71';

export const LORCANA_CARD_ZONE = [0.08, 0.08, 0.92, 0.88];
export const LORCANA_BODY_ZONE = [0.10, 0.56, 0.90, 0.86];

/**
 * Evaluate Cold Foil vs Normal on a Lorcana scan surface against its aligned reference surface.
 */
export function detectLorcanaColdFoil(scanSurf, refSurf) {
    if (!scanSurf || !refSurf) return { isColdFoil: false, confidence: 0, metrics: null };
    const aligned = alignReference(scanSurf, refSurf);
    const card = zoneFlatFoilMetrics(scanSurf, aligned, LORCANA_CARD_ZONE);
    const body = zoneFlatFoilMetrics(scanSurf, aligned, LORCANA_BODY_ZONE);

    const isColdFoil = card.waveL >= 24.0 || (card.lumaStd >= 21.0 && card.chromaP90 >= 40.0);
    return {
        isColdFoil,
        confidence: isColdFoil ? Math.min(0.96, Math.max(card.waveL / 35, card.lumaStd / 30)) : 0.92,
        metrics: { card, body },
    };
}

const LORCANA_FOIL_SUFFIX_RE = /\s*\(Foil\)\s*$/i;

/**
 * Main entry point for Disney Lorcana single-image variant resolution.
 * Handles both:
 *  1. Newer sets where Normal and `(Foil)` are separate TCGplayer product refs (same set & number).
 *  2. Classic sets where `Normal` and `Cold Foil`/`Holofoil` are printings on the same ref (when `allowGenericSameRefFoil`).
 */
export function resolveLorcanaVariant({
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
    const foilLabel = varLabels.has('Cold Foil') ? 'Cold Foil' : (varLabels.has('Holofoil') ? 'Holofoil' : '');

    const getRefSurf = (refKey) => {
        if (!refImages || !refKey) return null;
        const entry = refImages instanceof Map ? refImages.get(refKey) : refImages[refKey];
        if (!entry || !entry.rgba) return null;
        return toWorkSurface(entry.rgba, entry.w || 200, entry.h || 280);
    };

    const scanSurf = toWorkSurface(scanRgba, scanW, scanH);
    if (!scanSurf) return null;

    // 1. Separate `(Foil)` product-ref sibling (e.g. Wilds Unknown / Winterspell / Attack of the Vine!)
    if (!(foilLabel && varLabels.has('Normal')) && top.set_name && top.num) {
        const topIsFoilRef = LORCANA_FOIL_SUFFIX_RE.test(String(top.name || ''));
        const topBase = cardBaseName(top.name || '');
        const sib = candidates.slice(1).find((c) => {
            if (!c || c.ref === top.ref) return false;
            if (c.set_name !== top.set_name || String(c.num || '') !== String(top.num || '')) return false;
            if (LORCANA_FOIL_SUFFIX_RE.test(String(c.name || '')) === topIsFoilRef) return false;
            return cardBaseName(c.name || '') === topBase;
        });
        if (sib) {
            const plainCand = topIsFoilRef ? sib : top;
            const foilCand = topIsFoilRef ? top : sib;
            const plainRefSurf = getRefSurf(plainCand.ref);
            if (plainRefSurf) {
                const res = detectLorcanaColdFoil(scanSurf, plainRefSurf);
                const waveL = res.metrics?.card?.waveL ?? 0;
                // Clean separation measured on 30-day corpus: Cold Foil waveL >= 44, Plain <= 23.
                // Use [26..32] as a conservative abstention dead zone.
                let wantFoil = null;
                if (waveL >= 32.0) wantFoil = true;
                else if (waveL < 26.0) wantFoil = false;
                if (wantFoil !== null) {
                    const target = wantFoil ? foilCand : plainCand;
                    const tVars = Array.isArray(target.variants) ? target.variants : [];
                    const v = tVars.find((x) => x.primary) || tVars[0] || null;
                    return {
                        game: GAME_KEY,
                        ref: target.ref,
                        variantId: v?.id ?? null,
                        printing: v?.label ?? (wantFoil ? 'Cold Foil' : 'Normal'),
                        changedRef: target.ref !== top.ref,
                        reason: wantFoil ? 'lorcana_foil_sibling_wave' : 'lorcana_plain_sibling_flat',
                        confidence: wantFoil ? Math.min(0.97, waveL / 45) : 0.94,
                        metrics: res.metrics,
                    };
                }
            }
        }
    }

    // 2. Same-ref Cold Foil vs Normal printing selection
    if (!allowGenericSameRefFoil || !foilLabel || !varLabels.has('Normal')) return null;

    const refSurf = getRefSurf(top.ref);
    if (!refSurf) return null;

    const res = detectLorcanaColdFoil(scanSurf, refSurf);
    const v = findVariant(vars, res.isColdFoil ? foilLabel : 'Normal');
    if (!v) return null;

    return {
        game: GAME_KEY,
        ref: top.ref,
        variantId: v.id,
        printing: v.label,
        changedRef: false,
        reason: res.isColdFoil ? 'lorcana_cold_foil_wave' : 'lorcana_flat_normal',
        confidence: res.confidence,
        metrics: res.metrics,
    };
}

const LOR_W = 200;
const LOR_H = 280;
/** Bottom-center rarity icon strictly inside the black footer border (below the text box at y<=258). */
const LOR_ICON_BOX = [88, 260, 112, 276];

function lorSample(rgba, x, y, mode) {
    const o = (y * LOR_W + x) * 4;
    const r = rgba[o];
    const g = rgba[o + 1];
    const b = rgba[o + 2];
    if (mode === 'sat') return Math.max(r, g, b) - Math.min(r, g, b);
    return 0.299 * r + 0.587 * g + 0.114 * b;
}

function lorIconNcc(q, r, mode = 'luma') {
    if (!q || !r) return -2;
    const [x0, y0, x1, y1] = LOR_ICON_BOX;
    let best = -2;
    for (let dy = -3; dy <= 3; dy++) {
        for (let dx = -3; dx <= 3; dx++) {
            let n = 0;
            let sA = 0;
            let sB = 0;
            const a = [];
            const b = [];
            for (let y = y0; y < y1; y++) {
                const qy = y + dy;
                if (qy < 0 || qy >= LOR_H) continue;
                for (let x = x0; x < x1; x++) {
                    const qx = x + dx;
                    if (qx < 0 || qx >= LOR_W) continue;
                    const va = lorSample(q, qx, qy, mode);
                    const vb = lorSample(r, x, y, mode);
                    a.push(va);
                    b.push(vb);
                    sA += va;
                    sB += vb;
                    n++;
                }
            }
            if (n < 8) continue;
            const mA = sA / n;
            const mB = sB / n;
            let dot = 0;
            let nA = 0;
            let nB = 0;
            for (let i = 0; i < n; i++) {
                const da = a[i] - mA;
                const db = b[i] - mB;
                dot += da * db;
                nA += da * da;
                nB += db * db;
            }
            const ncc = dot / (Math.sqrt(nA * nB) + 1e-6);
            if (ncc > best) best = ncc;
        }
    }
    return best;
}

function lorTopEdgeLuma(rgba) {
    let sum = 0;
    for (let y = 2; y < 10; y++) {
        for (let x = 40; x < 160; x++) {
            sum += lorSample(rgba, x, y, 'luma');
        }
    }
    return sum / (8 * 120);
}

function lorCollector(c, details) {
    return String(details?.[c.ref]?.number || c.tuple?.[2] || c.num || '').replace(/\s+/g, '');
}

function lorRawName(c, details) {
    return String(details?.[c.ref]?.name || c.tuple?.[1] || c.name || '');
}

/**
 * Same-name Lorcana printings (epic overnumber, promo vs set) from the rarity icon.
 * A different card in the hash list is ignored. Returns the winning ref, or null.
 */
export function decideLorcanaIcon(qRgba, cands, refImages, details = {}) {
    if (!qRgba || !Array.isArray(cands) || cands.length < 2) return null;
    const lead = cands[0];
    const leadRaw = lorRawName(lead, details);
    const leadName = cardBaseName(leadRaw);
    if (!leadName) return null;
    const leadRgba = refImages instanceof Map ? refImages.get(lead.ref) : refImages?.[lead.ref];
    if (!leadRgba) return null;
    const leadNum = lorCollector(lead, details);
    let best = null;
    const scored = [];
    const lumaFallback = [];
    for (const c of cands.slice(1, 5)) {
        const raw = lorRawName(c, details);
        const name = cardBaseName(raw);
        if (name !== leadName) continue;
        const rgba = refImages instanceof Map ? refImages.get(c.ref) : refImages?.[c.ref];
        if (!rgba) continue;
        const candNum = lorCollector(c, details);
        const numsDiffer = !!(leadNum && candNum && candNum !== leadNum);
        // Rainbow hex vs bronze triangle. Same-number (Foil) pairs stay on luma.
        const mode = numsDiffer ? 'sat' : 'luma';
        const fit = lorIconNcc(qRgba, rgba, mode);
        const base = lorIconNcc(qRgba, leadRgba, mode);
        if (mode === 'sat') {
            // Guard against correlating low-saturation noise on gray Common icons (e.g. Common circle vs Promo chevron).
            const lumaFit = lorIconNcc(qRgba, rgba, 'luma');
            const lumaBase = lorIconNcc(qRgba, leadRgba, 'luma');
            lumaFallback.push({ ref: c.ref, rgba, lumaFit, lumaGain: lumaFit - lumaBase });
            if (lumaFit < lumaBase && !(fit >= 0.65 && lumaFit >= lumaBase - 0.05)) continue;
        }
        const foilTwin = !numsDiffer && (/\(Foil\)/i.test(raw) || /\(Foil\)/i.test(leadRaw));
        const row = { ref: c.ref, fit, gain: fit - base, mode, foilTwin };
        scored.push(row);
        if (!best || row.gain > best.gain) best = row;
    }
    const minGain = best?.mode === 'sat' ? 0.08 : 0.025;
    if (best && best.gain >= minGain) {
        // A same-number foil twin must not veto an Epic (different-number) decision.
        let second = -2;
        for (const row of scored) {
            if (row.ref === best.ref || row.foilTwin || row.mode !== best.mode) continue;
            if (row.fit > second) second = row.fit;
        }
        if (best.fit - second >= 0.02 || second <= -1.5) return best.ref;
    }
    // Metallic/silver Epic hex gems can have low chroma saturation so `sat` fails minGain.
    // Fall back to high-confidence luma icon NCC, guarded by borderless top-edge luma when A/B differ.
    if (lumaFallback.length) {
        let bestLuma = null;
        for (const row of lumaFallback) {
            if (!bestLuma || row.lumaGain > bestLuma.lumaGain) bestLuma = row;
        }
        if (bestLuma && bestLuma.lumaFit >= 0.85 && bestLuma.lumaGain >= 0.08) {
            let secondLuma = -2;
            for (const row of lumaFallback) {
                if (row.ref === bestLuma.ref) continue;
                if (row.lumaFit > secondLuma) secondLuma = row.lumaFit;
            }
            if (bestLuma.lumaFit - secondLuma >= 0.02 || secondLuma <= -1.5) {
                const topA = lorTopEdgeLuma(leadRgba);
                const topB = lorTopEdgeLuma(bestLuma.rgba);
                if (Math.abs(topA - topB) < 40) return bestLuma.ref;
                const topQ = lorTopEdgeLuma(qRgba);
                if (Math.abs(topQ - topB) < Math.abs(topQ - topA)) return bestLuma.ref;
            }
        }
    }
    return null;
}

/**
 * Same-number Cold Foil product switch. Not part of decideLorcanaIcon.
 * Requires a vertical wave and chroma on the plain alignment, and a lower flat residual
 * on the (Foil) alignment. The glare-prone lumaStd >= 21 trigger is not used.
 */
export function decideLorcanaFoilProduct(qRgba, cands, refRgbaMap, details = {}) {
    if (!qRgba || !Array.isArray(cands) || cands.length < 2) return null;
    const lead = cands[0];
    const leadRaw = lorRawName(lead, details);
    if (/\(Foil\)/i.test(leadRaw)) return null;
    const leadBase = cardBaseName(leadRaw);
    const leadNum = lorCollector(lead, details);
    if (!leadBase) return null;
    const sib = cands.slice(1).find((c) => {
        const raw = lorRawName(c, details);
        if (!/\(Foil\)/i.test(raw) || cardBaseName(raw) !== leadBase) return false;
        const num = lorCollector(c, details);
        return !leadNum || !num || num === leadNum;
    });
    if (!sib) return null;
    const get = (ref) => (refRgbaMap instanceof Map ? refRgbaMap.get(ref) : refRgbaMap?.[ref]);
    const plainR = get(lead.ref);
    const foilR = get(sib.ref);
    if (!plainR || !foilR) return null;
    const scan = toWorkSurface(qRgba, LOR_W, LOR_H);
    const plainS = toWorkSurface(plainR, LOR_W, LOR_H);
    const foilS = toWorkSurface(foilR, LOR_W, LOR_H);
    if (!scan || !plainS || !foilS) return null;
    const plainM = zoneFlatFoilMetrics(scan, alignReference(scan, plainS), LORCANA_CARD_ZONE);
    if (!plainM || !(plainM.waveL >= 24 && plainM.chromaP90 >= 40)) return null;
    const foilM = zoneFlatFoilMetrics(scan, alignReference(scan, foilS), LORCANA_CARD_ZONE);
    if (!foilM || !(foilM.lumaStd < plainM.lumaStd)) return null;
    return sib.ref;
}
