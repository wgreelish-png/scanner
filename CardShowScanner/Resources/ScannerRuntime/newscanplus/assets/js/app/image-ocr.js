/**
 * image-ocr.js - desktop-only collector-corner tie-break on still-image scans (worker or main thread).
 *
 * refineWithOcr(out, image, meta) -> Promise<out>   mutates out.cards[].result in place
 *   out:   image-scan.js scanImagePasses result; card.quad must be in `image` pixels.
 *   image: {data RGBA, width, height} - the same image the quads refer to.
 *   meta:  {game, refs: string[], numbers: string[], abbr: string[], names: Int32Array} indexed like the pack.
 *          names = card-name id (desk-results baseName), so every printing of the card shares one id.
 * Candidates: hash top + same-art siblings + every printing of the winner's card name. A printing outside the
 * hash top (e.g. no catalog image, so its hash is poor) can still be decided by its number and set code.
 * Runs only for cards whose candidates carry different printed numbers.
 * OCR re-orders candidates and may move best.i among same-art siblings; it never sets `accepted`
 * (tiebreak.js applyBoosts keeps accepted/gap from the hash). Failures leave the card unchanged.
 * MTG cards where that OCR read nothing at all get one additive attempt: the pre-M15
 * copyright-line strip (legacyStripTarget), gated by gatedOcrTarget exactly like phone ingest.
 *
 * refinePhoneRowWithOcr(row, pack, meta) -> Promise<void>   desktop phone-ingest only (never the
 *   live phone loop, never uploads): collector-number preselect on the phone's warped photo, gated
 *   by phoneOcrTarget so it can only reorder toward a globally-unique printed number.
 * phoneOcrTarget(row, number, meta) -> ref|null   pure decision core of the above.
 */
import { cv, cvReady, pickSrc } from '../core/cv.js';
import { tieBreak, applyBoosts, shouldTieBreak, warpOcrCard, OCR_W, OCR_H, OCR_DELTA } from '../core/ocr/tiebreak.js';
import { numbersMatch, canonNumber, normNumber, parseNumber, cropPixels, layoutFor } from '../core/ocr/layouts.js';
import { recognizeCorner, recognizeCornersBatch } from '../core/ocr/engine.js';
import { setPenalty } from '../core/setrank.js';
import { refDistance, queryFromHex, matchFrames } from '../core/localmatch.js';
import { IMAGE_GATES } from '../core/image-rules.js';
import { warpCard } from '../core/warp.js';
import { bh1 } from '../core/hash.js';

function baseName(name) {
    let s = String(name || '');
    if (/\bdouble-sided token\b/i.test(s) && s.includes(' // ')) s = `${s.split(' // ')[0]} token`;
    return s
        .replace(/\bred-eyes b\.\s*dragon\b/gi, 'Red-Eyes Black Dragon')
        .replace(/\s+-\s*(?:(?:OP|EB|ST|PRB)\d{1,3}-\d{1,3}|P-\d{1,3})\b/gi, '')
        .replace(/\s+-\s+(?:[A-Z0-9]{2,6}-[A-Z0-9]{2,8}|(?:LGS|FAB|HER|ENG|WIN|JDG)\d{2,4}|[A-Z]{2,4}\s+\d{1,4})\b/gi, '')
        .replace(/\s+-\s+\d+\/[A-Za-z0-9-]+\b/gi, '')
        .replace(/\s*\[[^\]]*\]/g, '')
        .replace(/\s*\([^)]*\)/g, '')
        .replace(/\s+-\s+(?:\d+\/\d+|\d{1,4}|[A-Za-z]+(?:\s+[A-Za-z]+)?\s+Deck|(?:Armarouge|Pikachu|Darkrai|Cinderace|Eevee|Charizard|Mewtwo)\s+\d{1,3}|"[^"]*")$/i, '')
        .replace(/^token:\s*(.+)$/i, '$1 token')
        .replace(/\s+/g, ' ')
        .trim()
        .toLowerCase();
}

// A one-off bottom trim (4–6% of a card-filling photo) hashes a little tighter and cuts off the
// collector line. Give OCR those rows back; the hash quad stays as the scan stored it.
function ocrQuad(quad, width, height) {
    if (!quad || quad.length !== 4 || !(width > 1) || !(height > 1)) return quad;
    const ys = quad.map((p) => p[1]);
    const xs = quad.map((p) => p[0]);
    const top = Math.min(...ys);
    const bot = Math.max(...ys);
    const left = Math.min(...xs);
    const right = Math.max(...xs);
    const gap = (height - 1) - bot;
    if (gap < height * 0.02 || gap > height * 0.08) return quad;
    if (top > height * 0.04) return quad;
    if (left > width * 0.04 || right < width * 0.96) return quad;
    return quad.map(([x, y]) => [x, y >= bot - 2 ? height - 1 : y]);
}

function isFlatBlankImage(image) {
    const data = image?.data;
    const w = image?.width | 0;
    const h = image?.height | 0;
    if (!data || w < 16 || h < 16) return false;
    const sx = Math.max(1, (w / 16) | 0);
    const sy = Math.max(1, (h / 16) | 0);
    let minY = 255, maxY = 0;
    for (let y = (h * 0.08) | 0; y < (h * 0.92) | 0; y += sy) {
        const row = y * w;
        for (let x = (w * 0.08) | 0; x < (w * 0.92) | 0; x += sx) {
            const o = (row + x) * 4;
            const lum = (data[o] * 77 + data[o + 1] * 150 + data[o + 2] * 29) >> 8;
            if (lum < minY) minY = lum;
            if (lum > maxY) maxY = lum;
            if (maxY - minY >= 10) return false;
        }
    }
    return (maxY - minY) < 10;
}

// Pre-Exodus (1993-1997) MTG sets that never printed collector numbers or footer set codes.
// Excludes EXO (1998+), POR/PTK (printed collector numbers), WCD (player numbers), and UGL.
const MTG_PRE_EXODUS_NO_NUM_RE = /^(?:LEA|LEB|2ED|3ED|4ED|5ED|SUM|CHR|2PS|ARN|ATQ|LEG|DRK|FEM|ICE|HML|ALL|MIR|VIS|WTH|TMP|STH|ITP|REN|FBB|4BB)$/i;

function filterOcrJobs(cards, meta, pack, validAllow) {
    return (cards || [])
        .map((card) => ({ card, cands: candidatesOf(card.result, meta, validAllow) }))
        .filter((j) => {
            if (!j.card.quad || !shouldTieBreak(j.cands)) return false;
            const r = j.card.result;
            // Accepted pre-Exodus MTG cards whose viable same-name candidates all predate collector
            // numbers (1993-1997) have no printed number or set code in the footer; skip OCR.
            if (r?.accepted && meta?.game === 'tcgp:1') {
                const bestI = r.best?.i ?? r.top?.[0]?.i;
                const nameId = bestI != null && meta.names ? meta.names[bestI] : -1;
                if (bestI != null && nameId >= 0 && MTG_PRE_EXODUS_NO_NUM_RE.test(meta.abbr?.[bestI] || '') && !(meta.retro && meta.retro[bestI])) {
                    const refIdx = getMetaLookup(meta)?.refIdx;
                    const bestD = Number(r.best?.d ?? r.top?.[0]?.d ?? NaN);
                    const sameName = j.cands.filter((c) => c.name_id === nameId);
                    let anyModern = false;
                    for (const c of sameName) {
                        const idx = refIdx ? refIdx.get(c.ref) : meta.refs.indexOf(c.ref);
                        if (idx == null || idx < 0 || idx === bestI) continue;
                        if (pack?.lo && r.query?.lo && Number.isFinite(bestD)) {
                            const dJ = refDistance(pack, r.query, idx);
                            if (Number.isFinite(dJ) && dJ - bestD > 3.5) continue;
                        }
                        if (!MTG_PRE_EXODUS_NO_NUM_RE.test(c.set_abbr || '') || (meta.retro && meta.retro[idx])) {
                            anyModern = true;
                            break;
                        }
                    }
                    if (!anyModern) return false;
                }
            }
            // When the hash accepted with no same-art siblings and no other same-name printing in the
            // hash top-K, applyBoosts can never move best.i; skip OCR unless a distinct-number same-name
            // printing in the pack is actually within the 3.5-bit maxGap window where OCR can decide.
            if (r?.accepted && !(r.best?.siblings?.length)) {
                const bestI = r.best?.i ?? r.top?.[0]?.i;
                const nameId = bestI != null && meta.names ? meta.names[bestI] : -1;
                const sameNameCands = nameId >= 0 ? j.cands.filter((c) => c.name_id === nameId) : [];
                if (!shouldTieBreak(sameNameCands)) return false;
                if (pack?.lo && r.query?.lo && bestI != null) {
                    const bestD = Number(r.best?.d ?? r.top?.[0]?.d ?? NaN);
                    const bestNum = meta.numbers?.[bestI] || '';
                    if (Number.isFinite(bestD)) {
                        const refIdx = getMetaLookup(meta)?.refIdx;
                        let anyCloseDistinct = false;
                        for (const c of sameNameCands) {
                            const idx = refIdx ? refIdx.get(c.ref) : meta.refs.indexOf(c.ref);
                            if (idx == null || idx < 0 || idx === bestI) continue;
                            if (bestNum && c.number && numbersMatch(bestNum, c.number)) continue;
                            const dJ = refDistance(pack, r.query, idx);
                            if (Number.isFinite(dJ) && dJ - bestD <= 3.5) {
                                anyCloseDistinct = true;
                                break;
                            }
                        }
                        if (!anyCloseDistinct) return false;
                    }
                }
            }
            return true;
        });
}

function isMtgModernComplete(text) {
    const s = String(text || '');
    if (!s) return false;
    // Modern M15+ bottom-left footer already captured BOTH rarity+collector number (e.g. "R 1926", "M 0375")
    // AND set-code + language marker (e.g. "SLD *EN", "DMU · EN"): neither alt0 (same corner), nor pre-M15
    // bottom-right legacy strip, nor retro-frame copyright fraction can add anything missing.
    return /\b[A-Z0-9]{2,4}\s*[·•*.,:-]\s*(?:EN|DE|FR|IT|ES|PT|JA|KO|RU)\b/i.test(s)
        && /\b[MRULC]\s*0*[0-9]{3,4}\b/i.test(s);
}

function collectMtgWave2Crops(job, lazyCard, meta, validAllow, ncv) {
    const { card, cands } = job;
    const bestI = card.result.best?.i ?? card.result.top?.[0]?.i;
    const nameId = bestI != null && meta.names ? meta.names[bestI] : -1;
    const lk = nameId >= 0 ? getMetaLookup(meta) : null;
    const sameNameCnt = nameId >= 0 ? (lk?.nameCounts?.get(nameId) || 0) : 0;
    if (sameNameCnt < 2 || bestI == null) return null;
    const mtgLay = layoutFor('tcgp:1');
    const pixels = warpToPixels(lazyCard);
    const dByI = new Map((card.result.top || []).map((t) => [t.i, t.d]));
    const leadD = card.result.best?.d ?? dByI.get(bestI);
    const pool = [{ ref: meta.refs[bestI], number: meta.numbers[bestI] || '', set_abbr: meta.abbr[bestI] || '', d: leadD }];
    let hasViableAlt = false;
    let hasViableRetroAlt = false;
    const nameList = lk?.byName.get(nameId) || [];
    for (const i of nameList) {
        if (i === bestI || (validAllow && !validAllow[i])) continue;
        const d = dByI.get(i);
        pool.push({ ref: meta.refs[i], number: meta.numbers[i] || '', set_abbr: meta.abbr[i] || '', d });
        if (Number.isFinite(d) && Number.isFinite(leadD) && d - leadD <= PHONE_OCR_MAX_DD && meta.numbers[i]) {
            hasViableAlt = true;
            if (meta.retro && meta.retro[i]) hasViableRetroAlt = true;
        }
    }
    const wantLeg = hasViableAlt && shouldTieBreak(pool);
    const wantRet = Boolean(hasViableRetroAlt && meta.retro && lk?.retroNames?.has(nameId) && shouldTieBreak(pool));
    const alts = Array.isArray(mtgLay.altRegions) ? mtgLay.altRegions : [];
    const prepStrip = (region, minScale = 1) => {
        const strip = cropPixels(pixels, region);
        if (!strip?.data) return null;
        if (minScale <= 1 && strip.width >= 288 && strip.height >= 64) return strip;
        const sc = Math.max(minScale, (strip.width < 288 || strip.height < 64) ? 2 : 1);
        if (sc <= 1) return strip;
        const tw = strip.width * sc, th = strip.height * sc;
        if (ncv?.resizeImage) {
            const upData = ncv.resizeImage(strip.data, strip.width, strip.height, strip.channels, tw, th, 0);
            if (upData) return { data: upData, width: tw, height: th, channels: strip.channels };
        }
        return strip;
    };
    const crops = [];
    for (const r of alts) crops.push(cropPixels(pixels, r));
    const legIdx = wantLeg ? crops.length : -1;
    if (wantLeg) {
        const cLeg = prepStrip(LEGACY_REGION, 1);
        if (cLeg) crops.push(cLeg);
    }
    const retIdx = wantRet ? crops.length : -1;
    if (wantRet) {
        const cRet = prepStrip(RETRO_FRACTION_REGION, 1);
        if (cRet) crops.push(cRet);
    }
    return {
        crops,
        altCount: alts.length,
        tightIdx: -1,
        legIdx: legIdx >= 0 && legIdx < crops.length ? legIdx : -1,
        retIdx: retIdx >= 0 && retIdx < crops.length ? retIdx : -1,
    };
}

// Cross-card batched primary (+ MTG Wave-2 fallback) corner OCR for multi-card grids: warps ONLY each
// card's corner ROIs and runs batched static-shape det+rec on the coordinator (e.g. 6x3x96x352 = ~11ms
// + 1 fallback batch = ~18ms total vs ~61ms across contending t=1 lane workers).
export async function batchPrePrimaryOcr(cards, image, meta, pack = null, allow = null, onWave1Ready = null) {
    if (!Array.isArray(cards) || cards.length < 2 || !meta?.refs?.length || !image?.data) return 0;
    const layout = layoutFor(meta.game);
    if (!layout?.ocr || !layout.region) return 0;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (!ncv?.warpPerspective || !ncv?.prepDetBatch) return 0;
    const validAllow = allow && meta.refs && allow.length >= meta.refs.length ? allow : null;
    const jobs = filterOcrJobs(cards, meta, pack, validAllow);
    if (jobs.length < 2) return 0;
    const srcCh = image.channels || ((image.data.length / (image.width * image.height)) | 0) || 4;
    const lazies = jobs.map(({ card }) => {
        const q = card.full ? ocrQuad(card.quad, image.width, image.height) : card.quad;
        const qf = new Float64Array([q[0][0], q[0][1], q[1][0], q[1][1], q[2][0], q[2][1], q[3][0], q[3][1]]);
        return {
            width: OCR_W,
            height: OCR_H,
            channels: 3,
            warpRoi(x0, y0, rw, rh) {
                return ncv.warpPerspective(image.data, image.width, image.height, srcCh, qf, OCR_W, OCR_H, 3, 0, x0, y0, rw, rh);
            },
        };
    });
    const crops = lazies.map((lazy) => cropPixels(lazy, layout.region));
    const results = await recognizeCornersBatch(crops, meta.game);
    for (let i = 0; i < jobs.length; i++) {
        if (results[i]) jobs[i].card._prePrimaryOcr = results[i];
    }
    // Wave 2 for MTG grids: batch ALL missed cards' [alt, legacy, retro] crops in ONE coordinator call
    // so lanes run ZERO OpenVINO inference and dedicate 100% of CPU cores to parallel variant/reprint resolve!
    // (Skip duplicate MTG_TIGHT_REG since Wave 1 already ran full-res primary [0.01, 0.90, 0.55, 0.095].)
    if (meta.game === 'tcgp:1') {
        const w2Crops = [];
        const w2Plans = [];
        const w2Cards = new Set();
        for (let i = 0; i < jobs.length; i++) {
            const p = results[i];
            const hits = Boolean(p?.number && jobs[i].cands.some((c) => c.number && numbersMatch(c.number, p.number)));
            if (hits) continue;
            if (isMtgModernComplete(p?.text)) {
                jobs[i].card._preMtgModernDone = true;
                continue;
            }
            const plan = collectMtgWave2Crops(jobs[i], lazies[i], meta, validAllow, ncv);
            if (!plan || !plan.crops.length) continue;
            const base = w2Crops.length;
            for (const c of plan.crops) w2Crops.push(c);
            w2Plans.push({ card: jobs[i].card, base, ...plan });
            w2Cards.add(jobs[i].card);
        }
        // Pipeline ready cards (cards needing no Wave-2 OCR) onto worker lanes CONCURRENTLY with Wave-2 OCR!
        if (typeof onWave1Ready === 'function' && w2Crops.length > 0) {
            const readyIdx = [];
            for (let ci = 0; ci < cards.length; ci++) {
                if (!w2Cards.has(cards[ci])) readyIdx.push(ci);
            }
            if (readyIdx.length > 0) onWave1Ready(readyIdx);
        }
        if (w2Crops.length >= 2) {
            const w2Res = await recognizeCornersBatch(w2Crops, meta.game);
            for (const pl of w2Plans) {
                if (pl.altCount > 0) pl.card._preAltOcr = w2Res.slice(pl.base, pl.base + pl.altCount);
                if (pl.legIdx >= 0) {
                    const lr = w2Res[pl.base + pl.legIdx] || null;
                    pl.card._preLegacyOcr = lr;
                    if (lr) pl.card._preMtgLegacy = { text: lr.text || '', number: lr.number || '', conf: lr.conf || 0 };
                }
                if (pl.retIdx >= 0) pl.card._preRetroOcr = w2Res[pl.base + pl.retIdx] || null;
            }
        } else if (w2Crops.length === 1) {
            const r0 = await recognizeCorner(w2Crops[0], meta.game);
            if (w2Plans.length) {
                const pl = w2Plans[0];
                if (pl.altCount > 0) pl.card._preAltOcr = [r0];
                else if (pl.legIdx >= 0) {
                    pl.card._preLegacyOcr = r0;
                    if (r0) pl.card._preMtgLegacy = { text: r0.text || '', number: r0.number || '', conf: r0.conf || 0 };
                }
                else if (pl.retIdx >= 0) pl.card._preRetroOcr = r0;
            }
        }
    }
    return jobs.length;
}

export async function refineWithOcr(out, image, meta, pack = null, allow = null) {
    if (!out || !meta?.refs?.length || !image?.data) return out;
    const validAllow = allow && meta.refs && allow.length >= meta.refs.length ? allow : null;
    let rescuedEmpty = false;
    if (!out.cards?.length && out.fallbackCard) {
        rescuedEmpty = true;
        out.cards = [out.fallbackCard];
    } else if (!out.cards?.length && pack?.lo && image.width > 1 && image.height > 1 && !isFlatBlankImage(image)) {
        const aspect = Math.min(image.width, image.height) / Math.max(image.width, image.height);
        const [lo, hi] = IMAGE_GATES.fullAspect;
        if (aspect >= lo && aspect <= hi) {
            const m0 = cv.matFromImageData(image);
            try {
                const fullQ = [[0, 0], [image.width - 1, 0], [image.width - 1, image.height - 1], [0, image.height - 1]];
                const w0 = warpCard(m0, fullQ);
                let q0 = null;
                try { q0 = queryFromHex(bh1(w0)); } finally { w0.delete(); }
                const res0 = matchFrames(pack, [[q0]], { allow: validAllow });
                if (res0?.best) {
                    rescuedEmpty = true;
                    out.cards = [{
                        quad: fullQ,
                        full: true,
                        result: {
                            accepted: false,
                            gap: res0.gap,
                            confidence: res0.confidence,
                            query: q0,
                            best: { i: res0.best.i, d: res0.best.d, match_pct: res0.best.match_pct, confidence: res0.best.confidence, siblings: res0.best.siblings, printing: { state: 'single' } },
                            top: res0.top,
                        },
                    }];
                }
            } catch { /* ignore */ } finally {
                m0.delete();
            }
        }
    }
    if (!out.cards?.length) return out;
    const jobs = filterOcrJobs(out.cards, meta, pack, validAllow);
    if (!jobs.length) {
        if (rescuedEmpty) out.cards = [];
        return out;
    }

    const isNode = typeof process !== 'undefined' && Boolean(process.versions?.node);
    const prepLegacy4x = (warp, region) => {
        const pixels = warpToPixels(warp);
        const strip = cropPixels(pixels, region);
        const tw = strip.width * 4, th = strip.height * 4;
        const ncvLoc = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
        if (ncvLoc?.resizeImage) {
            const upData = ncvLoc.resizeImage(strip.data, strip.width, strip.height, strip.channels, tw, th, 0);
            if (upData) return { data: upData, width: tw, height: th, channels: strip.channels };
        }
        return null;
    };
    const runOne = async ({ card, cands }, warp) => {
        let mtgWave = null;
        try {
            const bestI = card.result.best?.i ?? card.result.top?.[0]?.i;
            const nameId = bestI != null && meta.names ? meta.names[bestI] : -1;
            const lk = nameId >= 0 ? getMetaLookup(meta) : null;
            const sameNameCnt = nameId >= 0 ? (lk?.nameCounts?.get(nameId) || 0) : 0;
            const spawnOcr = typeof globalThis !== 'undefined' && typeof globalThis.nspSpawnOcr === 'function'
                ? globalThis.nspSpawnOcr
                : null;

            // Smart Wave-2 speculation for MTG (tcgp:1): run primary FIRST on Coordinator (det t=4 + rec t=1 = ~3.7ms)
            // so cards where primary hits (90% of modern MTG) launch ZERO orphan OpenVINO inferences!
            // Only when primary fails to match a candidate do we fan out [alt, legacy 4x, retro 4x] in ONE parallel wave!
            let prePrimary = card._prePrimaryOcr || null;
            if (card._prePrimaryOcr) delete card._prePrimaryOcr;
            let preAltSpawn = card._preAltOcr ? { promises: card._preAltOcr.map((r) => Promise.resolve(r)) } : null;
            if (card._preAltOcr) delete card._preAltOcr;
            let mtgModernDone = Boolean(card._preMtgModernDone);
            if (card._preMtgModernDone) delete card._preMtgModernDone;
            let preTightCorner = card._preTightCornerOcr || null;
            if (card._preTightCornerOcr) delete card._preTightCornerOcr;
            let preLegacy = card._preLegacyOcr || null;
            if (card._preLegacyOcr) delete card._preLegacyOcr;
            let preRetro = card._preRetroOcr || null;
            if (card._preRetroOcr) delete card._preRetroOcr;

            const ncvLoc = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
            if (!preAltSpawn && !mtgModernDone && meta.game === 'tcgp:1' && sameNameCnt >= 2 && bestI != null && (ncvLoc?.prepDetBatch || spawnOcr)) {
                const mtgLay = layoutFor('tcgp:1');
                const pixels = warpToPixels(warp);
                if (!prePrimary) prePrimary = await recognizeCorner(cropPixels(pixels, mtgLay.region), meta.game);
                const primaryHits = Boolean(prePrimary?.number && cands.some((c) => c.number && numbersMatch(c.number, prePrimary.number)));
                if (!primaryHits && isMtgModernComplete(prePrimary?.text)) {
                    mtgModernDone = true;
                } else if (!primaryHits) {
                    const plan = collectMtgWave2Crops({ card, cands }, warp, meta, validAllow, ncvLoc);
                    if (plan && plan.crops.length >= 2) {
                        if (ncvLoc?.prepDetBatch) {
                            const w2Res = await recognizeCornersBatch(plan.crops, meta.game);
                            if (plan.altCount > 0) preAltSpawn = { promises: w2Res.slice(0, plan.altCount).map((r) => Promise.resolve(r)) };
                            if (plan.tightIdx >= 0) preTightCorner = w2Res[plan.tightIdx] || null;
                            if (plan.legIdx >= 0) preLegacy = w2Res[plan.legIdx] || null;
                            if (plan.retIdx >= 0) preRetro = w2Res[plan.retIdx] || null;
                        } else if (spawnOcr) {
                            mtgWave = spawnOcr(plan.crops, meta.game);
                            if (mtgWave) {
                                preAltSpawn = { promises: mtgWave.promises.slice(0, plan.altCount) };
                                if (plan.tightIdx >= 0 && plan.tightIdx < mtgWave.promises.length) preTightCorner = mtgWave.promises[plan.tightIdx];
                                if (plan.legIdx >= 0 && plan.legIdx < mtgWave.promises.length) preLegacy = mtgWave.promises[plan.legIdx];
                                if (plan.retIdx >= 0 && plan.retIdx < mtgWave.promises.length) preRetro = mtgWave.promises[plan.retIdx];
                            }
                        }
                    }
                }
            }
            if (mtgModernDone && !preAltSpawn) preAltSpawn = { promises: [], skip: true };

            let tb = await tieBreak({ card: warp, game: meta.game, cands, prePrimary, preAltSpawn, preTightCorner: preTightCorner ? await preTightCorner : null });
            // Additive only, MTG still-image scans where the corner OCR read nothing at all:
            // the pre-M15 copyright-line number (legacy strip) may still decide, under the
            // same improvement-only gate as phone ingest (gatedOcrTarget). Existing reads,
            // decided or not, are never re-litigated here.
            const tbMatchesAny = Boolean(tb.number && cands.some((c) => c.number && numbersMatch(c.number, tb.number)));
            let legacyChecked = mtgModernDone;
            if (!mtgModernDone && (!tb.number || (!tb.decided_ref && !tbMatchesAny)) && meta.game === 'tcgp:1' && sameNameCnt >= 2) {
                const legacy = await legacyStripTarget(card.result, warp, meta, validAllow, () => { legacyChecked = true; }, preLegacy);
                if (legacy) tb = legacy;
            }
            // Retro-frame collector numbers sit mid copyright line ("20/38"), outside the
            // bottom-left corner and the pre-M15 right-hand strip. Only a real fraction
            // may decide, and only onto a retro / old-border printing.
            if (!mtgModernDone && !tb.number && meta.game === 'tcgp:1' && meta.retro && sameNameCnt >= 2 && lk?.retroNames?.has(nameId)) {
                const retro = await retroFractionStripTarget(card.result, warp, meta, validAllow, preRetro);
                if (retro) tb = retro;
            }
            if (mtgWave) mtgWave.cancel();
            if (!tb.decided_ref && !card.result.accepted) {
                const cross = await crossCardOcrTarget(card.result, warp, tb, meta, pack, validAllow);
                if (cross) tb = cross;
            }
            if (tb.decided_ref && pack?.lo && card.result.query?.lo && bestI != null) {
                const refIdx = getMetaLookup(meta)?.refIdx;
                const j = refIdx ? (refIdx.get(tb.decided_ref) ?? -1) : meta.refs.indexOf(tb.decided_ref);
                if (j >= 0 && j !== bestI) {
                    const cl = pack.cl;
                    const sameCluster = cl && cl[bestI] >= 0 && cl[j] === cl[bestI];
                    if (!sameCluster) {
                        const bestD = Number(card.result.best?.d ?? card.result.top?.[0]?.d ?? NaN);
                        const dJ = refDistance(pack, card.result.query, j);
                        const maxGap = card.result.accepted ? 3.5 : 4.5;
                        if (Number.isFinite(bestD) && Number.isFinite(dJ) && dJ - bestD > maxGap) {
                            if (tb.boosts) delete tb.boosts[tb.decided_ref];
                            tb = { ...tb, decided_ref: null, via: null };
                        }
                    }
                }
            }
            card.result = applyBoosts(card.result, tb, (i) => meta.refs[i]);
            card.result.ocr = {
                number: tb.number,
                decided_ref: tb.decided_ref,
                via: tb.via,
                ms: Math.round(tb.ms),
                ...(tb.legacy ? { legacy: 1 } : {}),
                ...(legacyChecked ? { legacyChecked: 1 } : {}),
                ...(tb.text ? { text: tb.text } : {}),
                ...(Number.isFinite(tb.conf) ? { conf: tb.conf } : {}),
            };
        } catch (err) {
            card.ocrError = String((err && err.message) || err);
        } finally {
            if (mtgWave) mtgWave.cancel();
        }
    };

    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.warpPerspective) {
        // Zero-WASM lazy inverse-homography ROI warp: warps ONLY the exact corner ROI requested by cropPixels.
        const makeLazyCard = (quad) => {
            const qf = new Float64Array([quad[0][0], quad[0][1], quad[1][0], quad[1][1], quad[2][0], quad[2][1], quad[3][0], quad[3][1]]);
            const srcCh = image.channels || ((image.data.length / (image.width * image.height)) | 0) || 4;
            let fullCache = null;
            return {
                width: OCR_W,
                height: OCR_H,
                channels: 3,
                warpRoi(x0, y0, rw, rh) {
                    return ncv.warpPerspective(image.data, image.width, image.height, srcCh, qf, OCR_W, OCR_H, 3, 0, x0, y0, rw, rh);
                },
                get data() {
                    if (!fullCache) {
                        fullCache = ncv.warpPerspective(image.data, image.width, image.height, srcCh, qf, OCR_W, OCR_H, 3, 0, 0, 0, 0, 0);
                    }
                    return fullCache;
                },
            };
        };
        if (isNode && jobs.length > 1) {
            const prepared = jobs.map((job) => ({
                job,
                pixels: makeLazyCard(job.card.full ? ocrQuad(job.card.quad, image.width, image.height) : job.card.quad),
            }));
            const envConc = Number(process.env?.NSP_OCR_CONCURRENCY || 3);
            const conc = Math.max(1, Math.min(prepared.length, Number.isFinite(envConc) && envConc >= 1 ? Math.floor(envConc) : 3));
            let nextIdx = 0;
            const worker = async () => {
                while (nextIdx < prepared.length) {
                    const idx = nextIdx++;
                    const { job, pixels } = prepared[idx];
                    await runOne(job, pixels);
                }
            };
            await Promise.all(Array.from({ length: conc }, () => worker()));
        } else {
            for (const job of jobs) {
                try {
                    const lazyCard = makeLazyCard(job.card.full ? ocrQuad(job.card.quad, image.width, image.height) : job.card.quad);
                    await runOne(job, lazyCard);
                } catch (err) {
                    job.card.ocrError = String((err && err.message) || err);
                }
            }
        }
    } else {
        const mat = cv.matFromImageData(image);
        if (isNode && jobs.length > 1) {
            // Warp all cards synchronously from the shared cv.Mat, copy out plain RGB buffers,
            // and free WASM mats before running onnxruntime-node inference concurrently across cards.
            const prepared = [];
            try {
                for (const job of jobs) {
                    let warp = null;
                    try {
                        warp = warpOcrCard(mat, job.card.full ? ocrQuad(job.card.quad, image.width, image.height) : job.card.quad);
                        prepared.push({
                            job,
                            pixels: { data: new Uint8Array(warp.data), width: warp.cols, height: warp.rows, channels: warp.channels() },
                        });
                    } catch (err) {
                        job.card.ocrError = String((err && err.message) || err);
                    } finally {
                        warp?.delete();
                    }
                }
            } finally {
                mat.delete();
            }
            const envConc = Number(process.env?.NSP_OCR_CONCURRENCY || 3);
            const conc = Math.max(1, Math.min(prepared.length, Number.isFinite(envConc) && envConc >= 1 ? Math.floor(envConc) : 3));
            let nextIdx = 0;
            const worker = async () => {
                while (nextIdx < prepared.length) {
                    const idx = nextIdx++;
                    const { job, pixels } = prepared[idx];
                    await runOne(job, pixels);
                }
            };
            await Promise.all(Array.from({ length: conc }, () => worker()));
        } else {
            try {
                for (const job of jobs) {
                    let warp = null;
                    try {
                        warp = warpOcrCard(mat, job.card.full ? ocrQuad(job.card.quad, image.width, image.height) : job.card.quad);
                        await runOne(job, warp);
                    } catch (err) {
                        job.card.ocrError = String((err && err.message) || err);
                    } finally {
                        warp?.delete();
                    }
                }
            } finally {
                mat.delete();
            }
        }
    }
    if (rescuedEmpty && !out.cards[0]?.result?.ocr?.decided_ref) {
        out.cards = [];
    }
    return out;
}

const LEGACY_REGION = [0.45, 0.94, 0.36, 0.055];
// Brothers' War-style retro frames print "20/38" in the middle of the copyright line.
const RETRO_FRACTION_REGION = [0.15, 0.88, 0.70, 0.08];
// Tight 2-line MTG collector strip (bottom-left only, excluding rules text above).
const MTG_TIGHT_COLLECTOR_REGION = [0.02, 0.94, 0.48, 0.06];
const CROSS_CARD_MIN_D = 10;
const MTG_CROSS_MAX_DD = 2.75;
const MTG_CROSS_MAX_D = 16.6;
const MTG_OCR_SET_FIX = { DNE: 'ONE', DNJE: 'ONE', KLN: 'XLN', FON: 'FDN', CHR: 'CMR', OU: 'HOU' };

const metaLookupCache = new WeakMap();

function getMetaLookup(meta) {
    if (!meta?.refs?.length) return null;
    let lk = metaLookupCache.get(meta);
    if (lk) return lk;
    const refIdx = new Map();
    const byName = new Map();
    const byFracCanon = new Map();
    const setAbbrs = new Set();
    const bySetNum = new Map();
    const nameCounts = new Map();
    const retroNames = new Set();
    const n = meta.refs.length;
    for (let i = 0; i < n; i++) {
        const ref = meta.refs[i];
        if (ref != null && !refIdx.has(ref)) refIdx.set(ref, i);
        if (meta.names) {
            const nid = meta.names[i];
            if (nid >= 0) {
                let nl = byName.get(nid);
                if (!nl) {
                    nl = [];
                    byName.set(nid, nl);
                }
                nl.push(i);
                nameCounts.set(nid, nl.length);
                if (meta.retro && meta.retro[i]) retroNames.add(nid);
            }
        }
        const a = String(meta.abbr?.[i] || '').toUpperCase();
        if (a.length >= 2) setAbbrs.add(a);
        const rawNum = String(meta.numbers?.[i] || '');
        if (!rawNum) continue;
        if (rawNum.includes('/')) {
            const fc = canonNumber(rawNum);
            if (fc) {
                let fl = byFracCanon.get(fc);
                if (!fl) {
                    fl = [];
                    byFracCanon.set(fc, fl);
                }
                fl.push(i);
            }
        }
        const numPart = rawNum.includes('/') ? rawNum.split('/')[0] : rawNum;
        const cn = String(parseInt(numPart, 10));
        if (!/^\d+$/.test(cn)) continue;
        const k = `${a}|${cn}`;
        let list = bySetNum.get(k);
        if (!list) {
            list = [];
            bySetNum.set(k, list);
        }
        list.push(i);
    }
    lk = { refIdx, byName, byFracCanon, setAbbrs, bySetNum, nameCounts, retroNames };
    metaLookupCache.set(meta, lk);
    return lk;
}

export function warmOcrMeta(meta) {
    return getMetaLookup(meta);
}

/**
 * Unambiguous pack-wide OCR lookup for One Piece and Pokemon when the hash match is
 * unaccepted and weak (d >= 10). Never overrides an accepted hash or a strong hash.
 */
export function unambiguousPackTarget(meta, number, leadI, { accepted = false, d = NaN, text = '', pack = null, query = null, allow = null } = {}) {
    if (accepted || leadI == null || !number || !meta?.numbers) return -1;
    if (!(Number.isFinite(d) && d >= CROSS_CARD_MIN_D)) return -1;
    const frac = number.includes('/');
    const pokemon = meta.game === 'tcgp:3';
    const onepiece = meta.game === 'tcgp:68';
    const lorcana = meta.game === 'tcgp:71';
    const riftbound = meta.game === 'tcgp:89';
    if (pokemon || lorcana || riftbound) { if (!frac) return -1; }
    else if (onepiece) { if (!/[A-Z]/.test(number)) return -1; }
    else return -1;

    const key = canonNumber(number);
    const same = (n) => frac
        ? (String(n || '').includes('/') && canonNumber(n) === key)
        : numbersMatch(n || '', number);
    if (same(meta.numbers[leadI])) return -1;
    // Left-edge clip of the hash winner's own 3-digit numerator ("123/204" -> "23/204")
    if (lorcana && frac && String(meta.numbers[leadI] || '').includes('/')) {
        const [ln, ld] = canonNumber(meta.numbers[leadI]).split('/');
        const [rn, rd] = key.split('/');
        if (ln && ld && rn && rd && ld === rd && ln.length >= 3 && rn.length === ln.length - 1 && ln.endsWith(rn)) {
            return -1;
        }
    }

    // Global matches first. An allow mask applied before the name check made an out-of-set
    // printing look like the only card with that collector number (Expedition vs SV: 151).
    let ids = [];
    if (frac) {
        const fl = getMetaLookup(meta)?.byFracCanon.get(key);
        if (fl) ids = fl.slice();
    } else {
        for (let i = 0; i < meta.numbers.length; i++) {
            if (same(meta.numbers[i])) ids.push(i);
        }
    }
    if (!ids.length) return -1;

    // Lorcana, Riftbound, and Pokemon print a set code the collector line can disambiguate
    // ("39/204 · EN · 6", "RAD · 065/167 · EN", "CRI 083/086").
    let lorcanaSetMatched = false;
    if ((lorcana || riftbound || pokemon) && text && meta.abbr) {
        const raw = String(text).toUpperCase();
        const setTokens = new Set();
        if (lorcana) {
            for (const m of raw.matchAll(/(?:EN|DE|FR|IT)\s*[·•*.,:;-]?\s*([0-9]{1,2}|Q[1-9]|D23|D100|DLPC)(?![A-Z0-9])/g)) {
                setTokens.add(m[1]);
            }
        } else {
            for (const tok of raw.split(/[^A-Z0-9]+/)) {
                if (tok.length >= 3) setTokens.add(tok);
            }
        }
        if (setTokens.size) {
            const bySet = ids.filter((i) => setTokens.has(String(meta.abbr[i] || '').toUpperCase()));
            if (bySet.length) {
                ids = bySet;
                if (lorcana) lorcanaSetMatched = true;
            }
        }
    }

    if (pack?.lo && query?.lo) {
        const distOf = (i) => refDistance(pack, query, i);
        // Rotated landscape Lorcana Location cards scanned portrait sit at higher cross-orientation
        // hash distance (~17.0); when explicit "EN · <set>" actually matched a set token and narrowed
        // to one unique card, allow the wider cross-orientation cap.
        const lorcanaExplicitSetUnique = lorcanaSetMatched
            && new Set(ids.map((i) => meta.names[i])).size === 1;
        const maxDd = lorcanaExplicitSetUnique ? 4.5 : MTG_CROSS_MAX_DD;
        const maxD = lorcanaExplicitSetUnique ? 18.0 : MTG_CROSS_MAX_D;
        ids = ids.filter((i) => {
            const di = distOf(i);
            return di <= d + maxDd && di <= maxD;
        });
        const namesLeft = new Set(ids.map((i) => meta.names[i]));
        if (namesLeft.size > 1) {
            const scored = ids.map((i) => ({ i, di: distOf(i) })).sort((a, b) => a.di - b.di);
            const best = scored[0];
            const close = scored.filter((s) => s.di <= d + 1.0 && s.di <= 14.0);
            const closeNames = new Set(close.map((s) => meta.names[s.i]));
            if (
                best
                && closeNames.size === 1
                && close.some((s) => s.i === best.i)
                && scored.every((s) => s.i === best.i || s.di - best.di >= 1.5)
            ) {
                ids = ids.filter((i) => meta.names[i] === meta.names[best.i]);
            }
        }
    }

    if (!ids.length) return -1;
    const names = new Set(ids.map((i) => meta.names[i]));
    if (names.size !== 1 || names.has(meta.names[leadI])) return -1;
    if (allow) ids = ids.filter((i) => allow[i]);
    if (!ids.length) return -1;
    const pen = meta.pen;
    ids.sort((a, b) => ((pen ? pen[a] - pen[b] : 0) || (a - b)));
    return ids[0];
}

/**
 * Unambiguous MTG set-code + collector-fraction / zero-padded rarity-number lookup when the
 * hash match is unaccepted and weak (d >= 10). Requires a language-anchored set code (or a
 * standalone 3-letter set code on the collector bottom line) AND a 3-digit / >=10 fraction or
 * zero-padded rarity number, and the target's pack hash distance must sit within 2.5 bits of
 * the lead (and <= 16.5).
 */
export function mtgSetNumberTarget(text, result, meta, pack = null, allow = null) {
    if (!text || !result || result.accepted || meta?.game !== 'tcgp:1') return null;
    const bestI = result.best?.i ?? result.top?.[0]?.i;
    const bestD = Number(result.best?.d ?? result.top?.[0]?.d ?? NaN);
    if (bestI == null || !(Number.isFinite(bestD) && bestD >= CROSS_CARD_MIN_D)) return null;
    const lk = getMetaLookup(meta);
    if (!lk) return null;

    const raw = String(text || '');
    const cleaned = raw
        .replace(/(?<![A-Za-z0-9])([MRULC])[\s.,:;-]+(?=[0O][0-9OolIti|BbSs]{2,3})/gi, '$1')
        .replace(/(?<=[0-9OolIti])[Bb](?=[0-9OolIti])/g, '8')
        .replace(/(?<=[0-9OolIti])[sS](?=[0-9OolItiA-Za-z])/g, '5');
    const n = normNumber(cleaned);
    const fracs = [...n.matchAll(/(?<![0-9])([0-9]{3,4}|[1-9][0-9]{1,2})\/([0-9]{2,4})(?![0-9])/g)];
    const rars = [...n.matchAll(/(?<![A-Z0-9])[MRULC]0+([0-9]{2,4})(?![0-9])/g)].filter((m) => !/^(?:19|20)\d\d$/.test(m[1]));
    if (!fracs.length && !rars.length) return null;
    const num = fracs.length
        ? String(parseInt(fracs[fracs.length - 1][1], 10))
        : String(parseInt(rars[rars.length - 1][1], 10));
    if (!num || numbersMatch(meta.numbers[bestI] || '', num)) return null;

    const rawCodes = new Set();
    for (const m of raw.toUpperCase().matchAll(/(?<![A-Z0-9])([A-Z0-9]{2,5})(?:\s+[·•*.,:;+→>0-9-]?|\s*[·•*.,:;+→>0-9-])\s*(?:EN|DE|FR|IT|ES|SP|PT|JA|JP|KO|KR|RU|CS|CT|PH|ZHS|ZHT)(?![A-Z])/g)) {
        const c = m[1].replace(/[0-9]+$/, '');
        if (c.length >= 2) rawCodes.add(c);
        rawCodes.add(m[1]);
    }
    const lines = raw.toUpperCase().trim().split(/\n+/);
    const lastLine = lines[lines.length - 1] || '';
    for (const tok of lastLine.split(/[^A-Z0-9]+/)) {
        if (tok.length === 3 && (lk.setAbbrs.has(tok) || MTG_OCR_SET_FIX[tok])) rawCodes.add(tok);
    }
    for (const c of [...rawCodes]) {
        if (MTG_OCR_SET_FIX[c]) rawCodes.add(MTG_OCR_SET_FIX[c]);
    }
    const codes = [...rawCodes].filter((c) => lk.setAbbrs.has(c));
    if (!codes.length) return null;

    let pool = [];
    const q = result.query;
    for (const code of codes) {
        for (const idx of lk.bySetNum.get(`${code}|${num}`) || []) {
            if (allow && !allow[idx]) continue;
            if (meta.nonMain && meta.nonMain[idx] === 2) continue;
            if (pack?.lo && q?.lo) {
                const d = refDistance(pack, q, idx);
                if (!(d <= bestD + MTG_CROSS_MAX_DD && d <= MTG_CROSS_MAX_D)) continue;
            }
            pool.push(idx);
        }
    }
    if (!pool.length) return null;
    if (meta.nonMain) {
        const mainPool = pool.filter((i) => !meta.nonMain[i]);
        if (mainPool.length) pool = mainPool;
    }
    const names = new Set(pool.map((i) => meta.names[i]));
    if (names.size !== 1 || names.has(meta.names[bestI])) return null;
    const pen = meta.pen;
    pool.sort((a, b) => ((pen ? pen[a] - pen[b] : 0) || (a - b)));
    return { idx: pool[0], ref: meta.refs[pool[0]], number: num };
}

function warpToPixels(warp) {
    if (warp && typeof warp.channels === 'function') {
        return { data: warp.data, width: warp.cols, height: warp.rows, channels: warp.channels() };
    }
    return warp;
}

async function crossCardOcrTarget(result, warp, tb, meta, pack, allow = null) {
    try {
        const bestI = result.best?.i ?? result.top?.[0]?.i;
        const bestD = Number(result.best?.d ?? result.top?.[0]?.d ?? NaN);
        if (bestI == null) return null;
        if (meta.game === 'tcgp:3' || meta.game === 'tcgp:68' || meta.game === 'tcgp:71' || meta.game === 'tcgp:89') {
            const idx = unambiguousPackTarget(meta, tb.number || '', bestI, { accepted: !!result.accepted, d: bestD, text: tb.text || '', pack, query: result.query, allow });
            if (idx < 0) return null;
            const ref = meta.refs[idx];
            if (!result.top?.some((t) => t.i === idx)) {
                const injD = (pack?.lo && result.query?.lo) ? refDistance(pack, result.query, idx) : bestD;
                result.top = [{ i: idx, d: injD, match_pct: result.best?.match_pct ?? 50, confidence: result.confidence ?? 50 }, ...(result.top || [])];
            }
            return { ...tb, boosts: { ...(tb.boosts || {}), [ref]: OCR_DELTA }, decided_ref: ref, via: 'ocr' };
        }
        if (meta.game === 'tcgp:1') {
            if (!(Number.isFinite(bestD) && bestD >= CROSS_CARD_MIN_D)) return null;
            let hit = mtgSetNumberTarget(tb.text || '', result, meta, pack, allow);
            let extraMs = 0;
            if (!hit && tb.text && (tb.number || /\d/.test(tb.text))) {
                const pixels = warpToPixels(warp);
                const rWide = await recognizeCorner(cropPixels(pixels, [0.00, 0.90, 0.70, 0.10]), 'tcgp:1');
                extraMs += rWide.ms || 0;
                const combinedWide = `${tb.text || ''}\n${rWide?.text || ''}`;
                if (rWide?.text) {
                    hit = mtgSetNumberTarget(rWide.text, result, meta, pack, allow)
                        || mtgSetNumberTarget(combinedWide, result, meta, pack, allow);
                }
                if (!hit && (rWide?.number || /\d/.test(rWide?.text || ''))) {
                    const strip = cropPixels(pixels, MTG_TIGHT_COLLECTOR_REGION);
                    const ncvLoc = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
                    let upData = null;
                    const tw = strip.width * 3, th = strip.height * 3;
                    if (ncvLoc?.resizeImage) {
                        upData = ncvLoc.resizeImage(strip.data, strip.width, strip.height, strip.channels, tw, th, 0);
                    }
                    if (!upData) {
                        const src = new cv.Mat(strip.height, strip.width, strip.channels === 4 ? cv.CV_8UC4 : cv.CV_8UC3);
                        const dst = new cv.Mat();
                        try {
                            src.data.set(strip.data);
                            cv.resize(src, dst, new cv.Size(tw, th), 0, 0, cv.INTER_LINEAR);
                            upData = new Uint8Array(dst.data);
                        } finally {
                            src.delete();
                            dst.delete();
                        }
                    }
                    const r2 = await recognizeCorner({ data: upData, width: tw, height: th, channels: strip.channels }, 'tcgp:1');
                    extraMs += r2.ms || 0;
                    if (r2?.text) {
                        hit = mtgSetNumberTarget(r2.text, result, meta, pack, allow)
                            || mtgSetNumberTarget(`${r2.text}\n${combinedWide}`, result, meta, pack, allow);
                    }
                }
            }
            if (!hit) return null;
            if (!result.top?.some((t) => t.i === hit.idx)) {
                const d = (pack?.lo && result.query?.lo) ? refDistance(pack, result.query, hit.idx) : bestD;
                result.top = [{ i: hit.idx, d, match_pct: result.best?.match_pct ?? 50, confidence: result.confidence ?? 50 }, ...(result.top || [])];
            }
            return {
                ...tb,
                number: hit.number || tb.number || '',
                boosts: { ...(tb.boosts || {}), [hit.ref]: OCR_DELTA },
                decided_ref: hit.ref,
                via: 'ocr',
                ms: (tb.ms || 0) + extraMs,
            };
        }
        return null;
    } catch { return null; }
}

/** OCR the pre-M15 strip (see readLegacyStrip) off a 600x840 cv warp; upscaled x4 first. */
async function readLegacyStripFromWarp(warp, game, region = LEGACY_REGION) {
    const pixels = warpToPixels(warp);
    const strip = cropPixels(pixels, region);
    const tw = strip.width * 4, th = strip.height * 4;
    const ncvLoc = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncvLoc?.resizeImage) {
        const upData = ncvLoc.resizeImage(strip.data, strip.width, strip.height, strip.channels, tw, th, 0);
        if (upData) {
            return await recognizeCorner({ data: upData, width: tw, height: th, channels: strip.channels }, game);
        }
    }
    const src = new cv.Mat(strip.height, strip.width, strip.channels === 4 ? cv.CV_8UC4 : cv.CV_8UC3);
    const dst = new cv.Mat();
    try {
        src.data.set(strip.data);
        cv.resize(src, dst, new cv.Size(tw, th), 0, 0, cv.INTER_LINEAR);
        return await recognizeCorner({ data: new Uint8Array(dst.data), width: dst.cols, height: dst.rows, channels: strip.channels }, game);
    } finally {
        src.delete();
        dst.delete();
    }
}

/**
 * Legacy-strip read for one still-image card, as a tieBreak-shaped result, or null when the
 * number it reads may not decide (gatedOcrTarget over every printing of the winner's name,
 * hash distance taken from result.top; a target outside the top has no distance and fails).
 */
async function legacyStripTarget(result, warp, meta, allow = null, onRan = null, preRead = null) {
    try {
        const bestI = result.best?.i ?? result.top?.[0]?.i;
        if (bestI == null || !meta.names) return null;
        const nameId = meta.names[bestI];
        if (nameId == null || nameId < 0) return null;
        const dByI = new Map((result.top || []).map((t) => [t.i, t.d]));
        const leadD = result.best?.d ?? dByI.get(bestI);
        const pool = [{ ref: meta.refs[bestI], number: meta.numbers[bestI] || '', set_abbr: meta.abbr[bestI] || '', d: leadD }];
        let hasViableAlt = false;
        const nameList = getMetaLookup(meta)?.byName.get(nameId) || [];
        for (const i of nameList) {
            if (i === bestI || (allow && !allow[i])) continue;
            const d = dByI.get(i);
            pool.push({ ref: meta.refs[i], number: meta.numbers[i] || '', set_abbr: meta.abbr[i] || '', d });
            if (Number.isFinite(d) && Number.isFinite(leadD) && d - leadD <= PHONE_OCR_MAX_DD && meta.numbers[i]) {
                hasViableAlt = true;
            }
        }
        if (!hasViableAlt || !shouldTieBreak(pool)) return null;
        onRan?.();
        const strip = (preRead ? await preRead : null) || await readLegacyStripFromWarp(warp, meta.game);
        if (!strip?.number) return null;
        const targetRef = gatedOcrTarget(pool, strip.number, meta);
        if (targetRef) {
            return { number: strip.number, conf: strip.conf || 0, boosts: {}, decided_ref: targetRef, via: 'ocr', ms: strip.ms || 0, legacy: true };
        }
        // Multi-hit legacy collector number (e.g. Mountain #244 shared by M10 & M14):
        // return the read number without decided_ref so candidatesFrom can rank matching sets ahead of non-matching ones.
        const matchingHits = pool.filter((c) => c.number && numbersMatch(c.number, strip.number)
            && (!Number.isFinite(leadD) || !Number.isFinite(c.d) || c.d - leadD <= PHONE_OCR_MAX_DD));
        if (matchingHits.length >= 1) {
            return { number: strip.number, conf: strip.conf || 0, boosts: {}, decided_ref: null, via: null, ms: strip.ms || 0, legacy: true };
        }
        return null;
    } catch { return null; }
}

/**
 * A fraction read from the retro copyright band may preselect only a retro / old-border
 * printing. A bare year or a non-retro number is not a decision.
 */
export function retroFractionTarget(pool, text, meta) {
    const raw = String(text || '');
    if (!/\d\s*\/\s*\d/.test(raw) || !meta?.retro) return null;
    const number = parseNumber(raw, 'tcgp:1');
    if (!number) return null;
    const ref = gatedOcrTarget(pool, number, meta);
    if (!ref) return null;
    const refIdx = getMetaLookup(meta)?.refIdx;
    const i = refIdx ? (refIdx.get(ref) ?? -1) : meta.refs.indexOf(ref);
    return i >= 0 && meta.retro[i] ? { ref, number } : null;
}

async function retroFractionStripTarget(result, warp, meta, allow = null, preRead = null) {
    try {
        const bestI = result.best?.i ?? result.top?.[0]?.i;
        if (bestI == null || !meta.names || !meta.retro) return null;
        const nameId = meta.names[bestI];
        if (nameId == null || nameId < 0) return null;
        const dByI = new Map((result.top || []).map((t) => [t.i, t.d]));
        const leadD = result.best?.d ?? dByI.get(bestI);
        const pool = [{ ref: meta.refs[bestI], number: meta.numbers[bestI] || '', set_abbr: meta.abbr[bestI] || '', d: leadD }];
        let hasViableRetroAlt = false;
        const nameList = getMetaLookup(meta)?.byName.get(nameId) || [];
        for (const i of nameList) {
            if (i === bestI || (allow && !allow[i])) continue;
            const d = dByI.get(i);
            pool.push({ ref: meta.refs[i], number: meta.numbers[i] || '', set_abbr: meta.abbr[i] || '', d });
            if (meta.retro[i] && Number.isFinite(d) && Number.isFinite(leadD) && d - leadD <= PHONE_OCR_MAX_DD && meta.numbers[i]) {
                hasViableRetroAlt = true;
            }
        }
        if (!hasViableRetroAlt || !shouldTieBreak(pool)) return null;
        const read = (preRead ? await preRead : null) || await readLegacyStripFromWarp(warp, meta.game, RETRO_FRACTION_REGION);
        if (!read?.text) return null;
        const hit = retroFractionTarget(pool, read.text, meta);
        if (!hit) return null;
        return { number: hit.number, conf: read.conf || 0, boosts: {}, decided_ref: hit.ref, via: 'ocr', ms: read.ms || 0, legacy: true };
    } catch { return null; }
}

function candidatesOf(result, meta, allow = null) {
    if (!result) return [];
    const idx = new Set((result.top || []).map((t) => t.i));
    for (const i of result.best?.siblings || []) idx.add(i);
    const bestI = result.best?.i ?? result.top?.[0]?.i;
    const name = meta.names && bestI != null ? meta.names[bestI] : -1;
    if (name >= 0) {
        const list = getMetaLookup(meta)?.byName.get(name);
        if (list) {
            for (const i of list) idx.add(i);
        }
    }
    return [...idx]
        .filter((i) => meta.refs[i] != null && (!allow || allow[i]))
        .map((i) => ({ ref: meta.refs[i], number: meta.numbers[i] || '', set_abbr: meta.abbr[i] || '', name_id: meta.names ? meta.names[i] : undefined }));
}

export const PHONE_OCR_MAX_DD = 1.5;

function phonePool(row) {
    const lead = row?.cands?.[0];
    if (!lead) return { lead: null, pool: [] };
    const leadBase = baseName(lead.tuple?.[1] || row.details?.[lead.ref]?.name || '');
    if (!leadBase) return { lead, pool: [] };
    const pool = row.cands
        .filter((c) => baseName(c.tuple?.[1] || row.details?.[c.ref]?.name || '') === leadBase)
        .map((c) => ({
            ref: c.ref,
            number: row.details?.[c.ref]?.number || c.tuple?.[2] || '',
            set_abbr: row.details?.[c.ref]?.group_abbr || c.tuple?.[3] || '',
            d: c.d ?? null,
        }));
    return { lead, pool };
}

/**
 * Improvement-only gate shared by phone ingest and the still-image legacy strip.
 * pool[0] is the lead; every entry is a same-name candidate {ref, number, d}. Returns the
 * ref the read number may preselect, or null: the number must single out exactly one pool
 * candidate by number alone (a set-code-filtered decision is deliberately not trusted:
 * Prerelease / Promo Pack printings print the base set's number and set code, so a shared
 * number can never decide among them), it must be unique across every printing of that name
 * in the pack, and the target must sit within PHONE_OCR_MAX_DD hash bits of the lead.
 */
export function gatedOcrTarget(pool, number, meta) {
    if (!number || !meta?.refs?.length || !Array.isArray(pool) || pool.length < 2) return null;
    if (!shouldTieBreak(pool)) return null;
    const lead = pool[0];
    const hits = pool.filter((c) => numbersMatch(c.number, number));
    if (hits.length !== 1 || hits[0].ref === lead.ref) return null;
    const lk = getMetaLookup(meta);
    const leadIdx = lk ? (lk.refIdx.get(lead.ref) ?? -1) : meta.refs.indexOf(lead.ref);
    const nameId = leadIdx >= 0 ? meta.names[leadIdx] : -1;
    if (nameId == null || nameId < 0) return null;
    let global = 0;
    const nameList = lk?.byName.get(nameId) || [];
    for (const i of nameList) {
        if (numbersMatch(meta.numbers[i] || '', number)) global++;
    }
    if (global !== 1) return null;
    const target = hits[0];
    if (!Number.isFinite(target.d) || !Number.isFinite(lead.d) || target.d - lead.d > PHONE_OCR_MAX_DD) return null;
    return target.ref;
}

/** Pure decision core of refinePhoneRowWithOcr (Node-tested): gatedOcrTarget over the row's candidates. */
export function phoneOcrTarget(row, number, meta) {
    if (!Array.isArray(row?.cands) || row.cands.length < 2) return null;
    const { lead, pool } = phonePool(row);
    if (!lead) return null;
    // gatedOcrTarget treats pool[0] as the lead; phonePool preserves the row's candidate order.
    return gatedOcrTarget(pool, number, meta);
}

/**
 * Phone-ingest only, improvement-only: run the collector-number tie-break on the phone's
 * already-warped photo and preselect the printing phoneOcrTarget allows. Preselect only:
 * d, confidence, accepted and gap are never touched, so the row buckets exactly as it did.
 * Any doubt or error leaves the row exactly as it was (no lead change, no OCR label).
 */
export async function refinePhoneRowWithOcr(row, pack, meta, allow = null) {
    try {
        if (!row || row.touched || !['phone', 'webcam'].includes(row.source) || !row.photo) return;
        if (!pack?.game || !layoutFor(pack.game)?.ocr || !meta?.refs?.length) return;
        if (!Array.isArray(row.cands) || row.cands.length < 2) return;
        const { pool } = phonePool(row);
        const allowPokeCross = pack.game === 'tcgp:3' && !row.accepted;
        const tiePool = shouldTieBreak(pool) ? pool : (allowPokeCross ? row.cands.map((c) => ({
            ref: c.ref,
            number: row.details?.[c.ref]?.number || c.tuple?.[2] || '',
            set_abbr: row.details?.[c.ref]?.group_abbr || c.tuple?.[3] || '',
            d: c.d ?? null,
        })) : []);
        if (!shouldTieBreak(tiePool)) return;

        if (!cv) await cvReady(pickSrc());
        const drawn = await drawPhotoOcr(row.photo);
        if (!drawn) return;
        const tb = await tieBreak({ card: drawn.pixels, game: pack.game, cands: tiePool });
        let number = tb.number || '';
        let ocrConf = tb.conf ?? null;
        if (!number && pack.game === 'tcgp:1') {
            number = (await readLegacyStrip(drawn.canvas)) || '';
            ocrConf = number ? 0.85 : ocrConf;
        }
        if (tb.text) row.ocrText = tb.text;
        if (ocrConf != null) row.ocrConf = ocrConf;
        if (!number) return;
        row.ocrNumber = number;
        const lead0 = row.cands[0];
        const lead0Num = lead0 ? (row.details?.[lead0.ref]?.number || lead0.tuple?.[2] || '') : '';
        if (lead0 && !lead0.ocr && lead0Num && numbersMatch(lead0Num, number)) {
            lead0.ocr = number;
        }

        let targetRef = (pack.game === 'tcgp:2' && tb.decided_ref)
            ? tb.decided_ref
            : phoneOcrTarget(row, number, meta);
        let synthTarget = null;
        // MTG (tcgp:1): when OCR read a collector number not matching the lead and the matching
        // printing fell outside the phone's top-N hash candidates (e.g. Counterspell DMR #45
        // outside [FDC, MH2, A25, GN3]), rescue same-art-cluster / same-name pack siblings.
        if (!targetRef && pack.game === 'tcgp:1' && /^\d{1,4}(?:\/\d{1,4})?$/.test(String(number).trim()) && pack?.refs?.length) {
            const lead = row.cands[0];
            const lk = getMetaLookup(meta);
            const leadIdx = lead ? (lk ? (lk.refIdx.get(lead.ref) ?? -1) : meta.refs.indexOf(lead.ref)) : -1;
            const leadNameId = leadIdx >= 0 ? meta.names[leadIdx] : -1;
            const leadNum = leadIdx >= 0 ? (meta.numbers[leadIdx] || '') : '';
            const leadCl = leadIdx >= 0 && pack.cl ? pack.cl[leadIdx] : -1;
            if (leadNameId >= 0 && (!leadNum || !numbersMatch(leadNum, number))) {
                const nameList = lk?.byName.get(leadNameId) || [];
                const allHits = [];
                for (const i of nameList) {
                    if (meta.refs[i] === lead.ref) continue;
                    if (allow && allow.length >= pack.n && !allow[i]) continue;
                    if (!numbersMatch(meta.numbers[i] || '', number)) continue;
                    allHits.push(i);
                }
                if (allHits.length) {
                    const clHits = leadCl >= 0 ? allHits.filter((i) => pack.cl[i] === leadCl) : [];
                    let hits = clHits.length ? clHits : allHits;
                    const regHits = hits.filter((i) => setPenalty(pack.refs[i]) < 4);
                    if (regHits.length) hits = regHits;
                    const leadD = Number(lead?.d);
                    const hasQuery = Boolean(row.query?.lo && pack.lo);
                    const distOf = (i) => (hasQuery ? refDistance(pack, row.query, i) : leadD);
                    if (hits.length === 1) {
                        const hi = hits[0];
                        const sameCl = leadCl >= 0 && pack.cl[hi] === leadCl;
                        const dHi = distOf(hi);
                        const distOk = sameCl || !Number.isFinite(leadD) || !Number.isFinite(dHi) || (dHi - leadD <= PHONE_OCR_MAX_DD);
                        if (distOk) {
                            targetRef = meta.refs[hi];
                            if (!row.cands.some((c) => c.ref === targetRef) && pack.refs[hi]) {
                                synthTarget = {
                                    ref: targetRef,
                                    tuple: pack.refs[hi],
                                    confidence: lead.confidence ?? 95,
                                    match_pct: lead.match_pct ?? 95,
                                    d: Number.isFinite(dHi) ? dHi : (lead.d ?? null),
                                    hasRealD: hasQuery && Number.isFinite(dHi),
                                    fromPack: true,
                                    sameClusterPack: sameCl,
                                    ocrMatchedPack: true,
                                };
                            }
                        }
                    } else if (clHits.length) {
                        // Multiple sets share this collector number in the same art cluster:
                        // append them so downstream set-symbol matching (Stage 4b / Hi-Res) picks the exact set.
                        const existing = new Set(row.cands.map((c) => c.ref));
                        for (const hi of hits.slice(0, 4)) {
                            const rKey = meta.refs[hi];
                            if (!rKey || existing.has(rKey) || !pack.refs[hi]) continue;
                            const dHi = distOf(hi);
                            existing.add(rKey);
                            row.cands.push({
                                ref: rKey,
                                tuple: pack.refs[hi],
                                confidence: lead.confidence ?? 95,
                                match_pct: lead.match_pct ?? 95,
                                d: Number.isFinite(dHi) ? dHi : (lead.d ?? null),
                                hasRealD: hasQuery && Number.isFinite(dHi),
                                fromPack: true,
                                sameClusterPack: true,
                                ocrMatchedPack: true,
                                ocr: number,
                            });
                        }
                    }
                }
            }
        }
        if (!targetRef && pack.game === 'tcgp:79' && /^\d{3}$/.test(String(number).trim()) && pack?.refs?.length) {
            const lead = row.cands[0];
            const lk = getMetaLookup(meta);
            const leadIdx = lead ? (lk ? (lk.refIdx.get(lead.ref) ?? -1) : meta.refs.indexOf(lead.ref)) : -1;
            const leadNameId = leadIdx >= 0 ? meta.names[leadIdx] : -1;
            const leadNum = leadIdx >= 0 ? (meta.numbers[leadIdx] || '') : '';
            if (leadNameId >= 0 && !numbersMatch(leadNum, number)) {
                const hits = [];
                const nameList = lk?.byName.get(leadNameId) || [];
                for (const i of nameList) {
                    if (numbersMatch(meta.numbers[i] || '', number)) hits.push(i);
                }
                if (hits.length === 1 && meta.refs[hits[0]] !== lead.ref
                    && (!allow || allow.length < pack.n || allow[hits[0]])) {
                    targetRef = meta.refs[hits[0]];
                    if (!row.cands.some((c) => c.ref === targetRef) && pack.refs[hits[0]]) {
                        synthTarget = {
                            ref: targetRef,
                            tuple: pack.refs[hits[0]],
                            confidence: lead.confidence ?? 95,
                            match_pct: lead.match_pct ?? 95,
                            d: lead.d ?? null,
                            fromPack: true,
                        };
                    }
                }
            }
        }
        if (!targetRef && allowPokeCross && String(number).includes('/')) {
            const want = canonNumber(number);
            const hits = tiePool.filter((c) => c.number && String(c.number).includes('/') && canonNumber(c.number) === want);
            const leadD = Number(tiePool[0]?.d);
            if (hits.length === 1 && hits[0].ref !== tiePool[0].ref
                && (!Number.isFinite(leadD) || !Number.isFinite(Number(hits[0].d)) || Number(hits[0].d) <= leadD + PHONE_OCR_MAX_DD)) {
                targetRef = hits[0].ref;
            }
        }
        if (!targetRef) return;
        // An excluded printing must never become the OCR-decided lead.
        if (allow && pack?.refs && allow.length >= pack.n) {
            const ti = pack.refs.findIndex((t) => t[0] === targetRef);
            if (ti >= 0 && !allow[ti]) return;
        }
        const target = row.cands.find((c) => c.ref === targetRef) || synthTarget;
        if (!target) return;
        target.printingState = 'likely';
        target.ocr = number;
        row.cands = [target, ...row.cands.filter((c) => c !== target && c.ref !== targetRef)].slice(0, Math.max(5, row.cands.length));
        if ('choice' in row) row.choice = 0;
        row.ocrState = 'decided';
    } catch { /* fail closed: row keeps the hash order, no label */ }
}

function drawPhotoOcr(src) {
    return new Promise((resolve) => {
        const img = new Image();
        img.onload = () => {
            try {
                const nw = img.naturalWidth || img.width || OCR_W;
                const nh = img.naturalHeight || img.height || OCR_H;
                const long = Math.max(nw, nh, 1);
                const scale = long > 1200 ? (1200 / long) : 1;
                const cw = Math.max(OCR_W, Math.round(nw * scale));
                const ch = Math.max(OCR_H, Math.round(nh * scale));
                const canvas = document.createElement('canvas');
                canvas.width = cw; canvas.height = ch;
                const ctx = canvas.getContext('2d', { willReadFrequently: true });
                ctx.imageSmoothingEnabled = true;
                ctx.imageSmoothingQuality = 'high';
                ctx.drawImage(img, 0, 0, cw, ch);
                const d = ctx.getImageData(0, 0, cw, ch);
                resolve({ canvas, pixels: { data: d.data, width: d.width, height: d.height, channels: 4 } });
            } catch { resolve(null); }
        };
        img.onerror = () => resolve(null);
        img.src = src;
    });
}

// Pre-M15 MTG prints the collector number at the end of the copyright line, bottom-right
// ("...LLC 24/264"), outside both tieBreak regions. The glyphs are ~12px on a 600x840 warp,
// so the strip is OCR'd upscaled x4 (drawImage smoothing; recognizeCorner upsamples further).
async function readLegacyStrip(canvas) {
    try {
        const cw = canvas?.width || OCR_W;
        const ch = canvas?.height || OCR_H;
        const strip = document.createElement('canvas');
        strip.width = 1152; strip.height = 184;
        const ctx = strip.getContext('2d', { willReadFrequently: true });
        ctx.imageSmoothingEnabled = true;
        ctx.imageSmoothingQuality = 'high';
        ctx.drawImage(canvas, cw * 0.50, ch * 0.94, cw * 0.48, ch * 0.055, 0, 0, strip.width, strip.height);
        const d = ctx.getImageData(0, 0, strip.width, strip.height);
        const r = await recognizeCorner({ data: d.data, width: d.width, height: d.height, channels: 4 }, 'tcgp:1');
        return r.number || '';
    } catch { return ''; }
}

/** Compact per-index catalog facts the worker needs; built once per pack on the page. */
export function packMeta(pack) {
    const n = pack?.refs?.length || 0;
    const refs = new Array(n);
    const numbers = new Array(n);
    const abbr = new Array(n);
    const names = new Int32Array(n);
    const retro = new Uint8Array(n);
    const pen = new Uint8Array(n);
    // nonMain: 2 = Art Card, 1 = Token / Emblem / Theme Card / Minigame, 0 = normal card
    const nonMain = new Uint8Array(n);
    const ids = new Map();
    for (let i = 0; i < n; i++) {
        const r = pack.refs[i];
        refs[i] = r[0];
        numbers[i] = r[2] || '';
        abbr[i] = r[3] || '';
        const nm = r[1] || '';
        if (/\((?:retro\s+frame|old\s+border)\)/i.test(nm)) retro[i] = 1;
        if (/\bart card\b/i.test(nm)) nonMain[i] = 2;
        else if (/\b(?:token|emblem|theme card|minigame)\b/i.test(nm)) nonMain[i] = 1;
        pen[i] = Math.min(255, Math.max(0, setPenalty(r) | 0));
        const key = baseName(nm);
        if (!ids.has(key)) ids.set(key, ids.size);
        names[i] = key ? ids.get(key) : -1;
    }
    return { game: pack?.game, refs, numbers, abbr, names, retro, pen, nonMain };
}
