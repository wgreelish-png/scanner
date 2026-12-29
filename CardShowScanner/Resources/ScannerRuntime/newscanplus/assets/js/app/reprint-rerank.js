/**
 * reprint-rerank.js - fast client-side Stage 1 (subhash text/bottom) + Stage 2 (difference-guided
 * stroke map) reprint resolver over the 200x280 scan warp and same-origin catalog images.
 *
 * Works in pure typed arrays (<4 ms per card feature extraction, <0.5 ms per candidate pair) and
 * mirrors the verified Python 3-stage pipeline (`nsp_test_suite.py`: 67 FIX, 0 REGRESS).
 */
import { readableImageUrl, largeImage } from './desk-variance.js';
import { numbersMatch, canonNumber } from '../core/ocr/layouts.js';
import { refDistance } from '../core/localmatch.js';
import { setPenalty } from '../core/setrank.js';
import {
    CARD_W,
    CARD_H,
    cardBaseName,
    baseCardName,
    isPlainReprintName,
    subhashDist,
    extractReprintFeatures,
    dgVote,
    stampVote,
    cornerVote,
    resizeArea200,
    toWorkSurface,
} from './variants/common.js';
import {
    listOrCollectorNumbersMatch,
    decideMtgReprintStage3,
    guardMtgCornerDecision,
    decideMtgSymCornerStage4b,
    hasMtgSymTie200,
    decideMtgSymHiRes,
    hasMtgSymMissedWindow,
    decideMtgSymHiResMissedWindow,
    framePhotoDecision,
    mtgSymCorr,
    lumaNccSurfaces,
    decideUnfinityAttractionFromRgba,
} from './variants/mtg.js';
export { decideUnfinityAttractionFromRgba };
import { decidePokemonReprintStage3 } from './variants/pokemon.js';
import { decideYugiohReprintFromFeatures, ygoBaseCardName, ygoVerifiedFullCode } from './variants/yugioh.js';
import { decideLorcanaIcon, decideLorcanaFoilProduct } from './variants/lorcana.js';
import { detectRiftboundOpPromo } from './variants/riftbound.js';
import { extractOnePieceFeatures, resolveOnePieceReprint, catalogWholeMad, OP_PROMO_STAMP_RE, comparePaddedIllustrationBox } from './variants/onepiece.js';
import { scoreSorceryAlphaBeta200 } from './variants/sorcery.js';
import { decideGundamReprintFromFeatures } from './variants/gundam.js';
import { resolveVariantForGame, GAME_RESOLVERS } from './variants/index.js';

export {
    CARD_W,
    CARD_H,
    cardBaseName,
    isPlainReprintName,
    subhashDist,
    extractReprintFeatures,
    dgVote,
    stampVote,
    cornerVote,
    resizeArea200,
};

export const SPECIAL_PRINTING_RE = /(?:\b(?:stamp(?:ed)?|30th celebration|holiday calendar|countdown calendar|pokemon day|eb\s*games|gamestop|best buy|pokemon center|battle academy|pre-?release|promo pack|prize pack|trick or trade|the list|league & championship|professor program|southeast asia|regional championships?|international championships?|staff|summer magic|introductory two-player)\b|\(gym\))/i;

/**
 * Phone-ingest acceptance filter for a reprint decision (offline-soaked, improvement-only).
 * The full stage set both fixes and regresses on phone photos (MTG 1,000-pick soak: 8 fix /
 * 24 regress; Pokemon 515-pick soak: 17 fix / 14 regress), so phone rows accept only the
 * stage/direction subsets with a clean record on those soaks:
 *   MTG: Stage 1b/1c subhash decisions, stamp/The List demotions, and high-confidence
 *        The List / aligned set-symbol decisions.
 *   Pokemon: Stage 3 'stamp' / 'pp_logo' decisions that DEMOTE a stamped / Battle Academy / prerelease /
 *        promo-pack / Trick or Trade / Prize Pack lead to its plain same-number sibling, plus high-confidence
 *        Trick or Trade Pikachu-stamp promotions, Pokémon Center logo promotions, plus Deck Exclusives finish swaps (`deck_finish`).
 * Other games keep the unrestricted decision. `leadText` / `targetText` are "name group"
 * strings for the current lead and the decision target.
 */
export function restrictedReprintDecision(dec, leadText = '', targetText = '', gameKey = '') {
    if (!dec?.ref) return null;
    const demote = SPECIAL_PRINTING_RE.test(leadText) && !SPECIAL_PRINTING_RE.test(targetText);
    if (gameKey === 'tcgp:1') {
        if (dec.stage === 's1a' || dec.stage === 's1b' || dec.stage === 's1c') return dec;
        if ((dec.stage === 'stamp' || dec.stage === 'the_list') && demote) return dec;
        if (dec.stage === 'stamp' && /\b(?:promo pack|pre-?release|gold-?stamped)\b/i.test(targetText) && Number(dec.sc || 0) >= 0.45) return dec;
        if (dec.stage === 'the_list' && Number(dec.sc || 0) >= 0.25) return dec;
        if (dec.stage === 'mtg_sym_corner' && Number(dec.sc || 0) >= 0.12) return dec;
        // Same collector number, different artwork (buy-a-box / prerelease alt art).
        // The gain is an art-box correlation gap, so a phone crop cannot sneak through on a shared printing.
        if (dec.stage === 'art_ncc' && Number(dec.sc || 0) >= 0.40) return dec;
        return null;
    }
    if (gameKey === 'tcgp:3') {
        if (dec.stage === 'stamp30') return dec;
        if (dec.stage === 'wcd' && Number(dec.sc || 0) >= 0.20) return dec;
        if ((dec.stage === 'stamp' || dec.stage === 'pp_logo') && demote) return dec;
        if (dec.stage === 'pp_logo' && Number(dec.sc || 0) >= 0.25) return dec;
        if (dec.stage === 'stamp' && /\btrick or trade\b/i.test(targetText) && Number(dec.sc || 0) >= 0.20) return dec;
        if (dec.stage === 'stamp' && /\b(?:holiday calendar|countdown calendar|pokemon day)\b/i.test(targetText) && Number(dec.sc || 0) >= 0.60) return dec;
        if (dec.stage === 'stamp' && /\b(?:stamped|30th celebration)\b/i.test(targetText) && Number(dec.sc || 0) >= 0.55) return dec;
        if (dec.stage === 'stamp' && /\bcelebrations\b/i.test(targetText) && Number(dec.sc || 0) >= 0.45) return dec;
        if (dec.stage === 'stamp' && /\bpokemon center\b/i.test(targetText) && Number(dec.sc || 0) >= 0.45) return dec;
        if (dec.stage === 'ba_stamp' && Number(dec.sc || 0) >= 0.45) return dec;
        if (dec.stage === 'deck_finish' || dec.stage === 'wotc_sym') return dec;
        return null;
    }
    return dec;
}

const ID_BANDS = [[0.52, 0.62], [0.915, 0.99]];
const STAMP_BANDS = [[0.35, 0.54]];
const STAMP_BANDS_LOWER = [[0.72, 0.88]];
const MTG_WB_ANY_RE = /^(?:Limited Edition Alpha|Limited Edition Beta|Alpha Edition|Beta Edition|Alpha|Beta|Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Classic Sixth Edition|7th Edition|Anthologies|Beatdown Box Set|Battle Royale Box Set|Summer Magic|Introductory Two-Player Set)$/i;
const MTG_WB_NOSYM_RE = /^(?:Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Summer Magic|Introductory Two-Player Set)$/i;
const YGO_YEAR_RE = /\b(?:25th anniversary|2020|quarter century)\b/i;
const FUSION_PATTERN_RE = /\(dragon ball pattern\)/i;
/** Name bar and effect box. The Dragon Ball foil sits on both; the art window does not. */
const FUSION_PATTERN_BOXES = [[20, 8, 160, 36], [20, 168, 180, 236]];

function fusionLumaNcc(q, r, box) {
    const [x0, y0, x1, y1] = box;
    let best = -2;
    for (let dy = -6; dy <= 6; dy++) {
        for (let dx = -6; dx <= 6; dx++) {
            let sA = 0;
            let sB = 0;
            let n = 0;
            const a = [];
            const b = [];
            for (let y = y0; y < y1; y++) {
                const yy = y + dy;
                if (yy < 0 || yy >= CARD_H) continue;
                for (let x = x0; x < x1; x++) {
                    const xx = x + dx;
                    if (xx < 0 || xx >= CARD_W) continue;
                    const iq = (yy * CARD_W + xx) * 4;
                    const ir = (y * CARD_W + x) * 4;
                    const lq = 0.299 * q[iq] + 0.587 * q[iq + 1] + 0.114 * q[iq + 2];
                    const lr = 0.299 * r[ir] + 0.587 * r[ir + 1] + 0.114 * r[ir + 2];
                    a.push(lq);
                    b.push(lr);
                    sA += lq;
                    sB += lr;
                    n++;
                }
            }
            if (n < 40) continue;
            const mA = sA / n;
            const mB = sB / n;
            let dot = 0;
            let va = 0;
            let vb = 0;
            for (let i = 0; i < n; i++) {
                const da = a[i] - mA;
                const db = b[i] - mB;
                dot += da * db;
                va += da * da;
                vb += db * db;
            }
            const c = dot / (Math.sqrt(va * vb) + 1e-6);
            if (c > best) best = c;
        }
    }
    return best;
}

/**
 * Fusion World `(Dragon Ball Pattern)` vs the plain same-number printing.
 * Generic Stage 1/2/4 treats both names as plain reprints and flips unrelated cards.
 * The pattern foil is the name bar and the effect box, not the shared artwork.
 */
export function decideFusionPattern(qFeat, pool, refFeats, details = {}) {
    const q = qFeat?.rgba;
    if (!q || !Array.isArray(pool) || pool.length < 2) return null;
    const lead = pool[0];
    const leadName = details[lead.ref]?.name || lead.tuple?.[1] || '';
    const leadNum = String(details[lead.ref]?.number || lead.tuple?.[2] || '');
    const leadPat = FUSION_PATTERN_RE.test(leadName);
    const a = refFeats.get(lead.ref)?.rgba;
    if (!a) return null;
    let best = null;
    for (const c of pool.slice(1)) {
        const name = details[c.ref]?.name || c.tuple?.[1] || '';
        const num = String(details[c.ref]?.number || c.tuple?.[2] || '');
        if (FUSION_PATTERN_RE.test(name) === leadPat) continue;
        if (leadNum && num && leadNum !== num && !numbersMatch(leadNum, num)) continue;
        const b = refFeats.get(c.ref)?.rgba;
        if (!b) continue;
        const catalog = fusionLumaNcc(a, b, FUSION_PATTERN_BOXES[1]);
        if (catalog < 0.85) continue;
        let sum = 0;
        let weak = false;
        for (const box of FUSION_PATTERN_BOXES) {
            const d = fusionLumaNcc(q, b, box) - fusionLumaNcc(q, a, box);
            if (d < 0.012) weak = true;
            sum += d;
        }
        if (weak || sum < 0.04) continue;
        if (!best || sum > best.sum) best = { ref: c.ref, sum };
    }
    // DBS Fusion World Release Event / Pre-Release promo leads (SB01_PR, SB02_RE, Release Event)
    // share base artwork with the main-set printing. When the lead is a Release Event promo and a
    // plain same-number main-set sibling sits within 1.5 bits and aligns as well or better on the card,
    // demote the rare Release Event promo unless the scan clearly carries the Release Event stamp.
    const leadGroup = `${details[lead.ref]?.group_name || lead.tuple?.[4] || ''} ${details[lead.ref]?.group_abbr || lead.tuple?.[3] || ''}`;
    const isReleaseEventLead = /\b(?:release event|pre-?release)\b|_(?:PR|RE)\b/i.test(leadGroup) || /\(release event\)/i.test(leadName);
    if (isReleaseEventLead) {
        const leadD = Number(lead.d);
        let bestPlain = null;
        for (const c of pool.slice(1)) {
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cNum = String(details[c.ref]?.number || c.tuple?.[2] || '');
            const cGroup = `${details[c.ref]?.group_name || c.tuple?.[4] || ''} ${details[c.ref]?.group_abbr || c.tuple?.[3] || ''}`;
            if (/\b(?:release event|pre-?release)\b|_(?:PR|RE)\b/i.test(cGroup) || /\(release event\)/i.test(cName)) continue;
            if (FUSION_PATTERN_RE.test(cName) !== leadPat) continue;
            if (leadNum && cNum && leadNum !== cNum && !numbersMatch(leadNum, cNum)) continue;
            const cD = Number(c.d);
            if (Number.isFinite(leadD) && Number.isFinite(cD) && cD - leadD > 1.8) continue;
            const b = refFeats.get(c.ref)?.rgba;
            if (!b) continue;
            const nccPlain = fusionLumaNcc(q, b, FUSION_PATTERN_BOXES[1]);
            const nccLead = fusionLumaNcc(q, a, FUSION_PATTERN_BOXES[1]);
            // Demote unless the scan strongly prefers the Release Event catalog image over the plain image
            if (nccLead - nccPlain < 0.04) {
                const sc = 0.20 + Math.max(0, nccPlain - nccLead);
                if (!bestPlain || sc > bestPlain.sc) bestPlain = { ref: c.ref, sc };
            }
        }
        if (bestPlain) return { ref: bestPlain.ref, stage: 'fusion_release_demote', sc: bestPlain.sc };
    }
    if (!best) return null;
    return { ref: best.ref, stage: 'fusion_pattern', sc: best.sum };
}

/** Pure Stage 1 + Stage 2 + Stage 3 + Stage 4 decision given pre-extracted features `{ref: feat}` and query `qFeat`. */
export function decideReprintFromFeatures(qFeat, cands, refFeats, details = {}, ocrDecided = false, gameKey = '') {
    if (!qFeat || !Array.isArray(cands) || cands.length < 2) return null;
    const cur = cands[0].ref;
    const rf0 = refFeats.get(cur);
    if (!rf0) return null;

    const nameKey = gameKey === 'tcgp:2'
        ? ygoBaseCardName
        : (gameKey === 'tcgp:3'
            ? (n) => cardBaseName(n).replace(/^basic\s+(?=\w+\s+energy\b)/i, '')
            : cardBaseName);
    const base0 = nameKey(cands[0].tuple?.[1] || details[cur]?.name || '');
    const pool = cands.filter((c) => {
        const name = c.tuple?.[1] || details[c.ref]?.name || '';
        const group = `${details[c.ref]?.group_name || ''} ${c.tuple?.[4] || ''}`;
        // 30th Celebration deck products have no catalog art. The stamp check compares
        // the scan to the main-set image, so the deck row has to stay in the pool.
        const keep30 = gameKey === 'tcgp:3' && /30th celebration/i.test(name) && /deck exclusives/i.test(group);
        if (!keep30) {
            if (!refFeats.has(c.ref)) return false;
            if (refFeats.get(c.ref)?.missingImage && !refFeats.get(c.ref)?.rgba && gameKey !== 'tcgp:2') return false;
        }
        return nameKey(name) === base0;
    });
    if (pool.length < 2) return null;

    const curName = details[cur]?.name || cands[0].tuple?.[1] || '';
    const curGroup = details[cur]?.group_name || details[cur]?.group_id || cands[0].tuple?.[4] || '';
    const curNum = details[cur]?.number || cands[0].tuple?.[2] || '';
    const curPlain = isPlainReprintName(curName);
    // Yu-Gi-Oh echo ocrn matches the lead number without being a full-code read.
    // Re-locking it here would skip ygoSetCodeVote2 again.
    const curOcrMatches = (() => {
        if (!cands[0]?.ocr || !curNum) return false;
        if (numbersMatch(curNum, cands[0].ocr)) return true;
        if ((gameKey === 'tcgp:71' || gameKey === 'tcgp:79') && String(cands[0].ocr).includes('/') && String(curNum).includes('/')) {
            const [nNum, nDen] = canonNumber(cands[0].ocr).split('/');
            const [cN, cD] = canonNumber(curNum).split('/');
            if (nNum && nDen && nDen.length >= 2 && nNum === cN && cD.startsWith(nDen)) return true;
        }
        return false;
    })();
    if (gameKey !== 'tcgp:2' && !ocrDecided && curOcrMatches) {
        ocrDecided = true;
    }

    // 1. Per-game Stage 3 (Stamps + The List Planeswalker icon) — allowed even when ocrDecided is true!
    if (gameKey === 'tcgp:1') {
        const s3Mtg = decideMtgReprintStage3(qFeat, pool, refFeats, details, ocrDecided);
        if (s3Mtg) return s3Mtg;
    } else if (gameKey === 'tcgp:3') {
        const s3Pkmn = decidePokemonReprintStage3(qFeat, pool, refFeats, details, ocrDecided);
        if (s3Pkmn) return s3Pkmn;
        if (/\btrick or trade\b/i.test(`${curName} ${curGroup}`)) return null;
    } else if (gameKey === 'tcgp:86') {
        const s3Gundam = decideGundamReprintFromFeatures(qFeat, pool, refFeats, details);
        if (s3Gundam) return s3Gundam;
        // Re-GZ GD06-025 and GD05-019 share a picture. Generic subhash stages
        // were promoting the other collector number on a settled control lead.
        return null;
    } else if (gameKey === 'tcgp:2') {
        // A collector read that already matches the lead must not lose to a
        // different-set patch vote (SBCB-EN082 -> MAGO, SGX1-ENI23 -> SBC1).
        return decideYugiohReprintFromFeatures(qFeat, pool, refFeats, details, { skipDifferentCode: !!ocrDecided });
    } else if (gameKey === 'tcgp:80') {
        return decideFusionPattern(qFeat, pool, refFeats, details);
    } else if (gameKey === 'tcgp:89') {
        return null;
    } else if (gameKey === 'tcgp:77') {
        const isAlpha = (c) => /^alpha$/i.test(String(details[c.ref]?.group_name || c.tuple?.[4] || '').trim());
        const isBeta = (c) => /^beta$/i.test(String(details[c.ref]?.group_name || c.tuple?.[4] || '').trim());
        const isPlain = (c) => isPlainReprintName(details[c.ref]?.name || c.tuple?.[1] || '');
        const alphaCand = pool.find((c) => isAlpha(c) && isPlain(c)) || pool.find(isAlpha);
        const betaCand = pool.find((c) => isBeta(c) && isPlain(c)) || pool.find(isBeta);
        if (alphaCand && betaCand && qFeat.rgba) {
            const dA = Number(alphaCand.d);
            const dB = Number(betaCand.d);
            const distOk = !(Number.isFinite(dA) && Number.isFinite(dB)) || Math.abs(dA - dB) <= 2.5;
            const rfA = distOk ? refFeats.get(alphaCand.ref) : null;
            const rfB = distOk ? refFeats.get(betaCand.ref) : null;
            if (rfA?.rgba && rfB?.rgba) {
                const ab = scoreSorceryAlphaBeta200(qFeat.rgba, rfA.rgba, rfB.rgba);
                if (ab) {
                    const target = ab.edition === 'Beta' ? betaCand : alphaCand;
                    if (target.ref !== cur) return { ref: target.ref, stage: 'sorcery_ab', sc: Math.abs(ab.score) };
                    return null;
                }
            }
        }
    }

    if (ocrDecided) {
        if (gameKey === 'tcgp:1' && curNum) {
            const sameNumPool = pool.filter((c, idx) => {
                if (idx === 0) return true;
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                return Boolean(cNum && listOrCollectorNumbersMatch(curNum, cNum));
            });
            if (sameNumPool.length >= 2) {
                const s4bSameNum = decideMtgSymCornerStage4b(qFeat, sameNumPool, refFeats, details);
                if (s4bSameNum) return s4bSameNum;
            }
        }
        return null;
    }

    const curIsSpecial = SPECIAL_PRINTING_RE.test(`${curName} ${curGroup}`);
    const isUnauthorizedSpecialPromote = (c) => {
        if (curIsSpecial) return false;
        const cName = details[c.ref]?.name || c.tuple?.[1] || '';
        const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
        return SPECIAL_PRINTING_RE.test(`${cName} ${cGroup}`);
    };

    const scores = new Map();
    for (const c of pool) {
        const rf = refFeats.get(c.ref);
        scores.set(c.ref, {
            bht: subhashDist(qFeat.bht, rf.bht),
            bhb: subhashDist(qFeat.bhb, rf.bhb),
            inkt: subhashDist(qFeat.inkt, rf.inkt),
            inkb: subhashDist(qFeat.inkb, rf.inkb),
        });
    }

    const minBhb = Math.min(...[...scores.values()].map((s) => s.bhb));
    const useBhb = minBhb <= 0.5;
    const tot = (ref) => {
        const s = scores.get(ref);
        return s.bht + (useBhb ? s.bhb : 0);
    };
    const rrBh = (refA, refB) => {
        const a = refFeats.get(refA), b = refFeats.get(refB);
        return subhashDist(a.bht, b.bht) + (useBhb ? subhashDist(a.bhb, b.bhb) : 0);
    };

    // Find best plain-reprint candidate by (bht + bhb)
    let bestBh = pool[0].ref;
    const pokeSameNum = (c) => {
        if (gameKey !== 'tcgp:3') return true;
        const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
        return !curNum || !cNum || numbersMatch(curNum, cNum);
    };
    if (curPlain) {
        for (const c of pool.slice(1)) {
            if (isUnauthorizedSpecialPromote(c)) continue;
            if (!pokeSameNum(c)) continue;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            if (isPlainReprintName(cName) && tot(c.ref) < tot(bestBh)) bestBh = c.ref;
        }
    }

    // Stage 1 text flips were promoting Limited/4th over the hash lead before the
    // set-symbol stage could run. Refuse a flip the symbol contradicts, and a
    // flip more than 0.45 bits worse on the full-card hash unless the symbol agrees.
    const mtgTextFlipOk = (ref) => {
        if (gameKey !== 'tcgp:1' || ref === cur) return true;
        const cand = pool.find((c) => c.ref === ref);
        const dGap = Number(cand?.d ?? pool[0].d ?? 0) - Number(pool[0].d ?? 0);
        const g0 = String(details[cur]?.group_name || pool[0].tuple?.[4] || '');
        const gC = String(details[ref]?.group_name || cand?.tuple?.[4] || '');
        if (MTG_WB_NOSYM_RE.test(g0) && MTG_WB_NOSYM_RE.test(gC)) {
            return Boolean(cand?.fromRowCands && dGap <= 1.6);
        }
        const symC = mtgSymCorr(qFeat, refFeats.get(ref));
        const symL = mtgSymCorr(qFeat, rf0);
        if (symL - symC >= 0.03) return false;
        if (dGap >= 0.45 && !(symC >= 0.72 && symC - symL >= 0.08)) return false;
        return true;
    };

    if (curPlain && bestBh !== cur) {
        const rr = rrBh(bestBh, cur);
        const m = tot(cur) - tot(bestBh);
        // Stage 1a: RR >= 0.50, TAU >= 0.60 (+ vote3 tie-breaker)
        if (rr >= 0.50 && m >= 0.60 * rr) {
            let pick = bestBh;
            const totP1 = tot(pick);
            const v3P1 = dgVote(qFeat.dg, rf0.dg, refFeats.get(pick).dg, 30).v3;
            for (const c of pool) {
                if (isUnauthorizedSpecialPromote(c)) continue;
                const cName = details[c.ref]?.name || c.tuple?.[1] || '';
                if (c.ref !== cur && c.ref !== pick && isPlainReprintName(cName) && tot(c.ref) <= totP1 + 0.02) {
                    const vt = dgVote(qFeat.dg, rf0.dg, refFeats.get(c.ref).dg, 30);
                    if (vt.v3 >= v3P1 + 0.25 && vt.frac >= 0.90) {
                        pick = c.ref;
                        break;
                    }
                }
            }
            if (gameKey === 'tcgp:1') {
                let bestSymPick = mtgSymCorr(qFeat, refFeats.get(pick));
                for (const c of pool) {
                    if (c.ref === cur || c.ref === pick || isUnauthorizedSpecialPromote(c)) continue;
                    const cName = details[c.ref]?.name || c.tuple?.[1] || '';
                    if (!isPlainReprintName(cName) || tot(c.ref) > totP1 + 0.08) continue;
                    const rrC = rrBh(c.ref, cur);
                    if (rrC < 0.50 || (tot(cur) - tot(c.ref)) < 0.50 * rrC) continue;
                    const symC = mtgSymCorr(qFeat, refFeats.get(c.ref));
                    if (symC >= 0.72 && symC - bestSymPick >= 0.20) {
                        pick = c.ref;
                        bestSymPick = symC;
                    }
                }
            }
            if (mtgTextFlipOk(pick)) return { ref: pick, stage: 's1a' };
        }
        // Stage 1b: RR >= 0.50, TAU >= 0.50 corroborated by vote3 > 0
        if (rr >= 0.50 && m >= 0.50 * rr) {
            const vt = dgVote(qFeat.dg, rf0.dg, refFeats.get(bestBh).dg, 30);
            if (vt.v3 > 0 && mtgTextFlipOk(bestBh)) return { ref: bestBh, stage: 's1b' };
        }
    }

    // Stage 1c & Stage 2 apply to plain-named reprints from different sets
    if (curPlain) {
        let best1c = null;
        for (const c of pool.slice(1)) {
            if (isUnauthorizedSpecialPromote(c)) continue;
            if (!pokeSameNum(c)) continue;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            if (!isPlainReprintName(cName) || (cGroup && curGroup && cGroup === curGroup)) continue;
            const sc0 = scores.get(cur), scX = scores.get(c.ref);
            const bhtM = sc0.bht - scX.bht;
            const bhbM = sc0.bhb - scX.bhb;
            const inktM = sc0.inkt - scX.inkt;
            const inkbM = sc0.inkb - scX.inkb;
            const rfX = refFeats.get(c.ref);
            // Exact non-DG necessary-condition gates before calling mtgTextFlipOk / dgVote(30) / dgVote(ID_BANDS).
            const bhSum = bhtM + bhbM;
            const inkSum = inktM + inkbM;
            const rrSum = subhashDist(rfX.bht, rf0.bht) + subhashDist(rfX.bhb, rf0.bhb);
            const pre1 = bhSum >= 0.45 * rrSum && rrSum >= 0.12 && inkSum > 0.05;
            const pre2 = bhSum >= 0.34 * Math.min(rrSum, 1.0) && rrSum >= 0.45 && inkSum >= 0.15;
            const pre3 = bhtM >= 0.45 && inktM >= 0.30 && inkbM >= 0.0;
            const pre4 = bhSum >= 0.45 * rrSum && rrSum >= 0.25 && inkSum >= 0.08;
            const pre5 = bhtM >= 0.11 && bhbM >= 0.11 && inktM >= 0.11 && inkbM >= 0.11 && (bhSum + inkSum) >= 0.54 && rrSum >= 0.35;
            const pre6 = gameKey === 'tcgp:1' && MTG_WB_ANY_RE.test(curGroup) && MTG_WB_NOSYM_RE.test(cGroup)
                && bhtM >= 0.04 && inktM >= 0.04 && (bhtM + inktM) >= 0.14;
            if (!(pre1 || pre2 || pre3 || pre4 || pre5 || pre6)) continue;
            if (!mtgTextFlipOk(c.ref)) continue;
            const v3 = dgVote(qFeat.dg, rf0.dg, rfX.dg, 30);
            const needV4 = pre1 || pre2 || pre3 || pre4 || pre5;
            const v4 = needV4 ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 15, ID_BANDS) : null;
            const ok1 = pre1 && v3.v3 >= 0.45 && v3.frac >= 0.75 && v4.v3 >= 0.35;
            const ok2 = pre2 && v3.v3 >= 0.08 && v3.frac >= 0.50 && v4.v3 >= 0.30 && v4.frac >= 0.65;
            const ok3 = pre3 && v4.v3 >= 0.50 && v4.frac >= 0.75 && v3.v3 >= 0.0;
            const ok4 = pre4 && v3.v3 >= 0.58 && v3.frac >= 0.80 && v3.d >= 1.1 && v4.v3 >= 0.04;
            const ok5 = pre5 && v3.v3 > 0 && v3.frac >= 0.60;
            const vCopy = pre6 ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 15, [[0.915, 0.99]]) : null;
            const ok6 = !!(vCopy && (v3.v3 >= -0.25 || vCopy.v3 >= 0.15));
            if (ok1 || ok2 || ok3 || ok4 || ok5 || ok6) {
                const sc = ok6 && !(ok1 || ok2 || ok3 || ok4 || ok5)
                    ? (bhtM + inktM + Math.max(0, v3.v3) + Math.max(0, vCopy.v3))
                    : (bhtM + bhbM + inktM + inkbM + v3.v3 + v4.v3);
                if (!best1c || sc > best1c.sc) best1c = { sc, ref: c.ref };
            }
        }
        if (best1c) return { ref: best1c.ref, stage: 's1c' };

        // Stage 2: Difference-guided stroke map + collector/type-line band OR text-box subhash agreement
        let best2 = null;
        for (const c of pool.slice(1)) {
            if (isUnauthorizedSpecialPromote(c)) continue;
            if (!pokeSameNum(c)) continue;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            if (!isPlainReprintName(cName) || (cGroup && curGroup && cGroup === curGroup)) continue;
            const rfX = refFeats.get(c.ref);
            const v3 = dgVote(qFeat.dg, rf0.dg, rfX.dg, 30);
            if (!(v3.v3 >= 0.70 && v3.frac >= 0.85 && v3.d >= 1.0)) continue;
            const v4 = dgVote(qFeat.dg, rf0.dg, rfX.dg, 15, ID_BANDS);
            let ok = v4.v3 >= 0.15;
            if (!ok && v4.d < 0.80) {
                const sc0 = scores.get(cur), scX = scores.get(c.ref);
                if (sc0.bht - scX.bht >= 0.12 && sc0.bhb - scX.bhb >= -0.05) ok = true;
            }
            if (ok && (!best2 || v3.v3 > best2.v)) best2 = { v: v3.v3, ref: c.ref };
        }
        if (best2) {
            if (gameKey === 'tcgp:1') {
                const s4b = decideMtgSymCornerStage4b(qFeat, pool, refFeats, details);
                if (s4b && s4b.ref === best2.ref) return s4b;
            }
            return { ref: best2.ref, stage: 'dg' };
        }
    }

    // Stage 3: Same collector-number artwork / text-box stamp disambiguation (non-MTG/Pokemon/One Piece games;
    // MTG, Pokemon, and One Piece already run dedicated per-game Stage 3 / variant handlers with full stamp/occlusion guards).
    if (curNum && gameKey !== 'tcgp:1' && gameKey !== 'tcgp:3' && gameKey !== 'tcgp:68') {
        let bestStamp = null;
        const curStampText = `${curName} ${curGroup}`;
        const curHasStamp = /\b(?:stamped|prize pack|battle academy|trick or trade|pre-?release)\b/i.test(curStampText);
        for (const c of pool.slice(1)) {
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            if (!cNum || !numbersMatch(curNum, cNum) || (cGroup && curGroup && cGroup === curGroup)) continue;
            if (gameKey === 'tcgp:86' && !isPlainReprintName(cName)) continue;
            const rfX = refFeats.get(c.ref);
            const vs = dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, STAMP_BANDS);
            const sv = stampVote(qFeat, rf0, rfX, 12);
            const cStampText = `${cName} ${cGroup}`;
            const hasLowerStamp = /\b(?:battle academy|stamped)\b/i.test(`${curStampText} ${cStampText}`);
            const vsLo = hasLowerStamp ? dgVote(qFeat.dg, rf0.dg, rfX.dg, 12, STAMP_BANDS_LOWER) : { v3: 0, frac: 0, d: 0 };
            const okDg = ((vs.v3 >= 0.55 && vs.frac >= 0.83 && vs.d >= 1.1) && (curHasStamp || sv.v >= 0.25))
                || (vsLo.v3 >= 0.55 && vsLo.frac >= 0.83 && vsLo.d >= 1.1 && curHasStamp);
            const okCh = (sv.v >= 0.25 && sv.frac >= 0.75 && sv.d >= 4.0 && vs.v3 >= 0.30 && (sv.v >= 0.30 || vs.frac >= 0.90))
                || (!curHasStamp && /\b(?:trick or trade|pre-?release|stamped)\b/i.test(cStampText) && sv.v >= 0.20 && sv.frac >= 0.65 && sv.d >= 4.9);
            if (okDg || okCh) {
                const sc = Math.max(vs.v3, vsLo.v3, sv.v);
                if (!bestStamp || sc > bestStamp.sc) bestStamp = { sc, ref: c.ref };
            }
        }
        if (bestStamp) return { ref: bestStamp.ref, stage: 'stamp', sc: bestStamp.sc };
    }

    // Stage 3b: Digimon same-code reprint block-icon chip (e.g. BT-04 vs RB-01/LM white "02" pill under BT4-104).
    // Self-anchoring: requires one catalog to have a compact bright-white neutral chip (>= 0.05) against
    // a darker surround while the sibling catalog has none (<= 0.01).
    if (gameKey === 'tcgp:63' && curNum && qFeat.rgba && rf0?.rgba) {
        const chipBoxes = [[176, 216, 194, 229], [176, 246, 194, 260]];
        const chipStats = (rgba, [x0, y0, x1, y1]) => {
            let hi = 0, n = 0, sumL = 0;
            for (let y = y0; y < y1; y++) {
                for (let x = x0; x < x1; x++) {
                    const o = (y * CARD_W + x) * 4;
                    const r = rgba[o], g = rgba[o + 1], b = rgba[o + 2];
                    const l = 0.299 * r + 0.587 * g + 0.114 * b;
                    const sat = Math.max(r, g, b) - Math.min(r, g, b);
                    if (l >= 175 && sat <= 45) hi++;
                    sumL += l;
                    n++;
                }
            }
            return { wf: n ? hi / n : 0, meanL: n ? sumL / n : 0 };
        };
        let bestChip = null;
        for (const c of pool.slice(1)) {
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            if (!cNum || !numbersMatch(curNum, cNum) || (cGroup && curGroup && cGroup === curGroup)) continue;
            const rfX = refFeats.get(c.ref);
            if (!rfX?.rgba) continue;
            for (const box of chipBoxes) {
                const sa = chipStats(rf0.rgba, box);
                const sb = chipStats(rfX.rgba, box);
                const diff = Math.abs(sb.wf - sa.wf);
                if (diff < 0.05 || Math.min(sa.wf, sb.wf) > 0.015) continue;
                const sq = chipStats(qFeat.rgba, box);
                // Reject blown-out solid-white glare boxes (chip is compact, never > 0.65 of box).
                if (sq.wf > 0.65 || sq.meanL > 215) continue;
                const bHasChip = sb.wf > sa.wf;
                const okChip = bHasChip
                    ? (sq.wf >= 0.075 && sq.wf >= sa.wf + 0.06)
                    : (sq.wf <= 0.015 && sa.wf >= 0.05);
                if (okChip) {
                    const sc = Math.abs(sq.wf - sa.wf);
                    if (!bestChip || sc > bestChip.sc) bestChip = { ref: c.ref, sc };
                }
            }
        }
        if (bestChip) return { ref: bestChip.ref, stage: 'digimon_block_chip', sc: bestChip.sc };
    }

    // Stage 4: Bottom-left collector corner micro-hash disambiguation for plain cross-set reprints.
    // Pokemon collector changes go through the OCR number check in resolveScanCands. The corner
    // hash was moving a correct Mysterious Treasures lead onto Rising Rivals; One Piece uses
    // dedicated right-border / stamp checks and corner flipped Jozu onto a wrong printing.
    if (isPlainReprintName(curName) && gameKey !== 'tcgp:2' && gameKey !== 'tcgp:3' && gameKey !== 'tcgp:68') {
        let bestCorner = null;
        for (const c of pool.slice(1)) {
            if (isUnauthorizedSpecialPromote(c)) continue;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            if (!isPlainReprintName(cName) || (cGroup && curGroup && cGroup === curGroup) || (curNum && cNum && curNum === cNum)) continue;
            const cv = cornerVote(qFeat, rf0, refFeats.get(c.ref));
            if (cv.v >= 0.16 && cv.frac >= 0.57 && cv.fitB >= 0.55 && (cv.fitB - cv.fitA) >= 0.04
                && cv.setD >= -0.12 && cv.numD >= -0.05 && cv.nB >= 0.35) {
                const cDec = { ref: c.ref, stage: 'corner' };
                const guarded = gameKey === 'tcgp:1' ? guardMtgCornerDecision(cDec, qFeat, rf0, refFeats, pool) : cDec;
                if (guarded && (!bestCorner || cv.v > bestCorner.v)) {
                    bestCorner = { v: cv.v, dec: guarded };
                }
            }
        }
        if (bestCorner) {
            const guarded = bestCorner.dec;
            if (gameKey === 'tcgp:1') {
                const s4b = decideMtgSymCornerStage4b(qFeat, pool, refFeats, details);
                if (s4b && s4b.ref === guarded.ref) return s4b;
            }
            return guarded;
        }
    }

    // Stage 4b: MTG Set Symbol + Collector Corner combined subhash tiebreak for same-art cross-set MTG reprints
    if (gameKey === 'tcgp:1') {
        const s4b = decideMtgSymCornerStage4b(qFeat, pool, refFeats, details);
        if (s4b) return s4b;
    }

    return null;
}

const featCache = new Map();
const rgba200Cache = new Map();
const refRgba200Cache = new Map();
const opRefFeatCache = new Map();
const IS_NODE = typeof process !== 'undefined' && Boolean(process.versions?.node);
const FEAT_CACHE_LIMIT = IS_NODE ? 350 : 128;
const RGBA200_CACHE_LIMIT = IS_NODE ? 1024 : 256;
const RGBA_HI_CACHE_LIMIT = IS_NODE ? 64 : 32;
const OP_REF_CACHE_LIMIT = IS_NODE ? 256 : 64;

let cachedStore;
function checkRefStoreGeneration() {
    const store = globalThis.nspNativeRefStore;
    if (store !== cachedStore) {
        cachedStore = store;
        featCache.clear();
        refRgba200Cache.clear();
        opRefFeatCache.clear();
    }
}

export async function loadRgba200(src) {
    try {
        const hit = globalThis.nspNativeRefStore?.rgba200?.(src);
        if (hit) return hit;
    } catch { /* missing or incompatible store: use the normal decoder */ }
    // Node harnesses install this (see tests/seven-day-regression.mjs). It must return the same
    // 200×280 RGBA buffer the browser canvas path returns, or null when the JPEG cannot be read.
    if (typeof globalThis.nspLoadRgba200 === 'function') {
        try {
            return await globalThis.nspLoadRgba200(src);
        } catch {
            return null;
        }
    }
    if (typeof document === 'undefined' || typeof Image === 'undefined') return null;
    const url = readableImageUrl(src) || src;
    if (!url) return null;
    const cacheable = typeof url === 'string' && !url.startsWith('blob:') && !url.startsWith('data:');
    if (cacheable && rgba200Cache.has(url)) return await rgba200Cache.get(url);
    const p = new Promise((resolve) => {
        try {
            const img = new Image();
            img.onload = () => {
                try {
                    const sw = img.naturalWidth || img.width || CARD_W;
                    const sh = img.naturalHeight || img.height || CARD_H;
                    const canvas = document.createElement('canvas');
                    canvas.width = sw;
                    canvas.height = sh;
                    const ctx = canvas.getContext('2d', { willReadFrequently: true });
                    if (!ctx) return resolve(null);
                    ctx.drawImage(img, 0, 0, sw, sh);
                    const raw = ctx.getImageData(0, 0, sw, sh);
                    if (!raw?.data) return resolve(null);
                    resolve(resizeArea200(raw.data, raw.width || sw, raw.height || sh));
                } catch {
                    resolve(null);
                }
            };
            img.onerror = () => resolve(null);
            img.src = url;
        } catch {
            resolve(null);
        }
    });
    if (cacheable) {
        if (rgba200Cache.size >= RGBA200_CACHE_LIMIT) rgba200Cache.delete(rgba200Cache.keys().next().value);
        rgba200Cache.set(url, p);
        p.then((v) => { if (!v && rgba200Cache.get(url) === p) rgba200Cache.delete(url); });
    }
    return await p;
}

const rgbaHiCache = new Map();

async function loadImageRgbaRaw(url) {
    if (!url) return null;
    if (typeof globalThis.nspLoadImageRaw === 'function') {
        try {
            return await globalThis.nspLoadImageRaw(url);
        } catch {
            return null;
        }
    }
    if (typeof document === 'undefined' || typeof Image === 'undefined') return null;
    const cacheable = typeof url === 'string' && !url.startsWith('blob:') && !url.startsWith('data:');
    if (cacheable && rgbaHiCache.has(url)) {
        const p = rgbaHiCache.get(url);
        rgbaHiCache.delete(url);
        rgbaHiCache.set(url, p);
        return await p;
    }
    const p = new Promise((resolve) => {
        try {
            const img = new Image();
            img.onload = () => {
                try {
                    const sw = img.naturalWidth || img.width || 0;
                    const sh = img.naturalHeight || img.height || 0;
                    if (!sw || !sh) return resolve(null);
                    const canvas = document.createElement('canvas');
                    canvas.width = sw;
                    canvas.height = sh;
                    const ctx = canvas.getContext('2d', { willReadFrequently: true });
                    if (!ctx) return resolve(null);
                    ctx.drawImage(img, 0, 0, sw, sh);
                    const raw = ctx.getImageData(0, 0, sw, sh);
                    resolve(raw?.data ? { data: raw.data, width: raw.width || sw, height: raw.height || sh, channels: 4 } : null);
                } catch {
                    resolve(null);
                }
            };
            img.onerror = () => resolve(null);
            img.src = url;
        } catch {
            resolve(null);
        }
    });
    if (cacheable) {
        if (rgbaHiCache.size >= RGBA_HI_CACHE_LIMIT) rgbaHiCache.delete(rgbaHiCache.keys().next().value);
        rgbaHiCache.set(url, p);
    }
    return await p;
}

/** Load `_400w` (or higher) catalog image for localized small-region hash/stamp matches, falling back to `_200w`. */
async function loadCatalogHiRes(src) {
    if (!src) return null;
    const hiUrl = readableImageUrl(largeImage(src)) || largeImage(src);
    const loUrl = readableImageUrl(src) || src;
    let res = await loadImageRgbaRaw(hiUrl);
    if (!res && loUrl && loUrl !== hiUrl) res = await loadImageRgbaRaw(loUrl);
    return res;
}

async function loadMtgSymbolRef(src) {
    try {
        const plane = globalThis.nspNativeRefStore?.mtgHi?.(src);
        if (plane) return { mtgLumaHi: plane };
    } catch { /* fall through to the full-resolution JPEG */ }
    return loadCatalogHiRes(src);
}

async function loadScanMtgSymHi(row) {
    const src = String(row?.photo || row?.shot || '');
    if (src && typeof globalThis.nspScanWarpView === 'function') {
        try {
            const view = globalThis.nspScanWarpView(src);
            if (view && typeof view.warpRoi600 === 'function') {
                return { width: 600, height: 840, warpRoi600: view.warpRoi600 };
            }
        } catch { /* fall through */ }
    }
    return loadScanHiRes(row);
}

async function loadScanHiRes(row) {
    const src = String(row?.photo || row?.shot || '');
    if (!src) return null;
    if (typeof globalThis.nspDecodeScan === 'function') {
        try {
            const native = globalThis.nspDecodeScan(src);
            if (native?.data && native.width && native.height) {
                return { data: native.data, width: native.width, height: native.height, channels: native.channels || 4 };
            }
        } catch { /* fall through */ }
    }
    const pick = src.match(/(?:photos|nsp-scan)\/(\d+)\.jpg/);
    if (pick && typeof globalThis.nspScanRgba === 'function') {
        const s600 = globalThis.nspScanRgba(pick[1], 600, 840);
        if (s600?.data) return { data: s600.data, width: s600.width || 600, height: s600.height || 840, channels: 4 };
    }
    return await loadImageRgbaRaw(src);
}

async function getRefRgba200(ref, src) {
    if (!ref || !src) return null;
    checkRefStoreGeneration();
    if (featCache.has(ref)) {
        const f = await featCache.get(ref);
        if (f?.rgba) return f.rgba;
    }
    if (!refRgba200Cache.has(ref)) {
        if (refRgba200Cache.size >= RGBA200_CACHE_LIMIT) refRgba200Cache.delete(refRgba200Cache.keys().next().value);
        const p = loadRgba200(src).catch(() => null).then((res) => {
            if (!res && refRgba200Cache.get(ref) === p) refRgba200Cache.delete(ref);
            return res;
        });
        refRgba200Cache.set(ref, p);
    }
    return await refRgba200Cache.get(ref);
}

async function getRefFeat(ref, src, mtg = true) {
    if (!ref || !src) return null;
    checkRefStoreGeneration();
    if (!featCache.has(ref)) {
        if (featCache.size >= FEAT_CACHE_LIMIT) featCache.delete(featCache.keys().next().value);
        const rgbaP = refRgba200Cache.has(ref) ? refRgba200Cache.get(ref) : loadRgba200(src);
        const p = Promise.resolve(rgbaP)
            .then((rgba) => {
                if (!rgba) return null;
                const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
                ncv?.arenaPause?.();
                try { return extractReprintFeatures(rgba, CARD_W, CARD_H, { mtg }); } finally { ncv?.arenaResume?.(); }
            })
            .catch(() => null)
            .then((res) => {
                if (!res && featCache.get(ref) === p) featCache.delete(ref);
                return res;
            });
        featCache.set(ref, p);
    }
    return await featCache.get(ref);
}

const ygoBaseIndexCache = new WeakMap();

function getYgoBaseIndex(pack) {
    if (!pack?.refs) return null;
    let idx = ygoBaseIndexCache.get(pack);
    if (idx) return idx;
    idx = new Map();
    const n = pack.n || pack.refs.length;
    for (let j = 0; j < n; j++) {
        const t = pack.refs[j];
        if (!t?.[0]) continue;
        const b = ygoBaseCardName(t[1] || '');
        if (!b) continue;
        let list = idx.get(b);
        if (!list) {
            list = [];
            idx.set(b, list);
        }
        list.push(j);
    }
    ygoBaseIndexCache.set(pack, idx);
    return idx;
}

const packReprintIndexCache = new WeakMap();

export function warmPackReprintIndex(pack, game = '') {
    if (pack?.refs && pack?.cl) getPackReprintIndex(pack);
    if (game === 'tcgp:2' && pack?.refs) getYgoBaseIndex(pack);
}

function getPackReprintIndex(pack) {
    if (!pack?.refs || !pack?.cl) return null;
    let idx = packReprintIndexCache.get(pack);
    if (idx) return idx;
    const byRef = new Map();
    const byCl = new Map();
    const byPg = new Map();
    const byRetroBase = new Map();
    const bySet = new Map();
    const byNum = new Map();
    const n = pack.n || pack.refs.length;
    const cl = pack.cl;
    const hasPg = cl.length >= 2 * n;
    for (let j = 0; j < n; j++) {
        const t = pack.refs[j];
        const ref = t?.[0];
        if (ref) byRef.set(ref, j);
        const nm = String(t?.[1] || '');
        if (/\((?:retro\s+frame|old\s+border)\)/i.test(nm)) {
            const b = cardBaseName(nm);
            if (b) {
                let list = byRetroBase.get(b);
                if (!list) {
                    list = [];
                    byRetroBase.set(b, list);
                }
                list.push(j);
            }
        }
        const setName = t?.[4] || '';
        if (setName) {
            let list = bySet.get(setName);
            if (!list) {
                list = [];
                bySet.set(setName, list);
            }
            list.push(j);
        }
        const numKey = canonNumber(t?.[2] || '');
        if (numKey) {
            let list = byNum.get(numKey);
            if (!list) {
                list = [];
                byNum.set(numKey, list);
            }
            list.push(j);
        }
        const c = cl[j];
        if (c != null && c >= 0) {
            let list = byCl.get(c);
            if (!list) {
                list = [];
                byCl.set(c, list);
            }
            list.push(j);
        }
        if (hasPg) {
            const p = cl[n + j];
            if (p != null && p >= 0) {
                let list = byPg.get(p);
                if (!list) {
                    list = [];
                    byPg.set(p, list);
                }
                list.push(j);
            }
        }
    }
    idx = { byRef, byCl, byPg, byRetroBase, bySet, byNum };
    packReprintIndexCache.set(pack, idx);
    return idx;
}

/**
 * Run Stage 1 + Stage 2 + Stage 3 + Stage 4 reprint resolution on a desktop row.
 * Returns the winning `ref` string if a reprint flip is confirmed, else `null`.
 */
export async function detectReprintRef(row, thumb = null, pack = null, { restricted = false, allow = null } = {}) {
    if (row) delete row._mtgListVerifiedRef;
    const cands = row?.cands;
    const details = row?.details || {};
    if (!Array.isArray(cands) || !cands.length) return null;
    const gameKey = pack?.game || row?.game || '';
    if (gameKey === 'tcgp:62' || gameKey === 'tcgp:79') return null;
    const mask = pack && allow && allow.length >= pack.n ? allow : null;
    const allowedIdx = (j) => !mask || !!mask[j];
    const c0InitNum = details[cands[0].ref]?.number || cands[0].tuple?.[2] || '';
    const c0OcrNum = cands[0]?.ocr || row?.ocrNumber || '';
    let ocrDecided = row.ocrState === 'decided'
        || Boolean(c0OcrNum && c0InitNum && numbersMatch(c0InitNum, c0OcrNum));
    if (gameKey === 'tcgp:2' && !ygoVerifiedFullCode(row._ygoOcrReason)) {
        // Echo ocrn and fuzzy scores are not a full-code read (SBCB-EN082 stays locked
        // when the reason is exact / digitNorm / prefixDigitNorm).
        const echoed = Boolean(c0OcrNum && c0InitNum && numbersMatch(c0InitNum, c0OcrNum));
        if (echoed || row._ygoOcrReason) ocrDecided = false;
    }

    const ygoNames = gameKey === 'tcgp:2';
    const baseOf = (c) => {
        const name = c?.tuple?.[1] || details[c?.ref]?.name || '';
        if (ygoNames) return ygoBaseCardName(name);
        const b = cardBaseName(name);
        return gameKey === 'tcgp:3' ? b.replace(/^basic\s+(?=\w+\s+energy\b)/i, '') : b;
    };
    const base0 = baseOf(cands[0]);
    const sameNameCands = cands.filter((c) => baseOf(c) === base0);
    // Hash-list printings only. Pack injection below must not inherit this flag:
    // a loose symbol vote on 20 Swamp/Negate printings hits the wrong one.
    for (const c of sameNameCands) c.fromRowCands = true;
    // Yu-Gi-Oh card lines (Blue-Eyes, Dark Magician) hold 20+ printings in byCl/byPg.
    // Injecting them lets an unrelated pack printing win `other` and flip a settled control.
    // Fusion World generic stages do the same. Both games decide from the scan's own list.
    const leadPrint = `${details[cands[0].ref]?.group_name || ''} ${cands[0].tuple?.[4] || ''} ${details[cands[0].ref]?.name || ''} ${cands[0].tuple?.[1] || ''}`;
    // World Championship player copies are already on the scan's list. Pack siblings
    // (the main-set printing, or a third player) were winning `other`.
    const leadIsWcd = /world championship decks/i.test(leadPrint);
    if (pack?.refs && pack?.cl && gameKey !== 'tcgp:2' && gameKey !== 'tcgp:80' && !leadIsWcd) {
        const pIdx = getPackReprintIndex(pack);
        const i0 = pIdx ? (pIdx.byRef.get(cands[0].ref) ?? -1) : -1;
        const cl = i0 >= 0 ? pack.cl[i0] : -1;
        const pg = i0 >= 0 && pack.cl.length >= 2 * pack.n ? pack.cl[pack.n + i0] : -1;
        const num0 = i0 >= 0 ? pack.refs[i0][2] : '';
        const rowOcrNum = (!ocrDecided && gameKey === 'tcgp:1') ? String(row?.ocrNumber || '').trim() : '';
        const ocrNotLead = Boolean(rowOcrNum && (!num0 || !listOrCollectorNumbersMatch(num0, rowOcrNum)));
        const seen = new Set(sameNameCands.map((c) => c.ref));
        const extra = [];
        // Priority 1: when OCR read a collector number different from the lead, always pull matching
        // same-cluster / same-name MTG printings first so >24 printing cards (Counterspell) never drop them.
        if (ocrNotLead && pg >= 0 && pIdx) {
            for (const j of pIdx.byPg.get(pg) || []) {
                if (allowedIdx(j) && listOrCollectorNumbersMatch(pack.refs[j][2], rowOcrNum) && !seen.has(pack.refs[j][0])) {
                    seen.add(pack.refs[j][0]);
                    extra.push({ j, sameCl: cl >= 0 && pack.cl[j] === cl, ocrHit: true });
                }
            }
        }
        if (cl >= 0 && pIdx) {
            for (const j of pIdx.byCl.get(cl) || []) {
                if (allowedIdx(j) && !seen.has(pack.refs[j][0])) {
                    seen.add(pack.refs[j][0]);
                    const ocrHit = ocrNotLead && Boolean(pack.refs[j][2] && listOrCollectorNumbersMatch(pack.refs[j][2], rowOcrNum));
                    extra.push({ j, sameCl: true, ocrHit });
                }
            }
        }
        if (pg >= 0 && num0 && pIdx) {
            for (const j of pIdx.byPg.get(pg) || []) {
                if (allowedIdx(j) && listOrCollectorNumbersMatch(pack.refs[j][2], num0) && !seen.has(pack.refs[j][0])) {
                    seen.add(pack.refs[j][0]);
                    extra.push({ j, sameCl: cl >= 0 && pack.cl[j] === cl, ocrHit: false });
                }
            }
        }
        if (!ocrDecided && pg >= 0 && pIdx && isPlainReprintName(cands[0].tuple?.[1] || details[cands[0].ref]?.name || '')) {
            const pgList = pIdx.byPg.get(pg) || [];
            if (pgList.length <= 24) {
                for (const j of pgList) {
                    if (allowedIdx(j) && (cl < 0 || pack.cl[j] === cl) && isPlainReprintName(pack.refs[j]?.[1]) && !seen.has(pack.refs[j][0])) {
                        seen.add(pack.refs[j][0]);
                        extra.push({ j, sameCl: cl >= 0 && pack.cl[j] === cl, ocrHit: false });
                    }
                }
            }
        }
        const slotsLeft = Math.max(0, 24 - sameNameCands.length);
        if (extra.length && slotsLeft > 0) {
            const hasQuery = Boolean(row?.query?.lo && pack?.lo);
            const enriched = extra.map((e) => {
                const realD = hasQuery ? refDistance(pack, row.query, e.j) : NaN;
                return { ...e, realD };
            });
            // Keep existing all-or-nothing cap for non-MTG or when everything fits; for MTG with >24
            // siblings, keep OCR hits + closest same-art-cluster siblings up to slotsLeft.
            const chosen = (enriched.length <= slotsLeft)
                ? enriched
                : (gameKey === 'tcgp:1'
                    ? enriched
                        .filter((e) => e.ocrHit || e.sameCl)
                        .sort((a, b) => (b.ocrHit - a.ocrHit) || (b.sameCl - a.sameCl)
                            || ((Number.isFinite(a.realD) ? a.realD : 999) - (Number.isFinite(b.realD) ? b.realD : 999)))
                        .slice(0, slotsLeft)
                    : []);
            for (const e of chosen) {
                const t = pack.refs[e.j];
                const hasRealD = Number.isFinite(e.realD);
                sameNameCands.push({
                    ref: t[0],
                    tuple: t,
                    d: hasRealD ? e.realD : cands[0].d,
                    hasRealD,
                    match_pct: cands[0].match_pct,
                    confidence: cands[0].confidence,
                    printingState: null,
                    ocr: e.ocrHit ? rowOcrNum : '',
                    siblings: [],
                    fromPack: true,
                    packInjected: true,
                    sameClusterPack: e.sameCl,
                    ocrMatchedPack: e.ocrHit,
                });
            }
        }
    }
    // Yu-Gi-Oh! (tcgp:2): do NOT inject 20 unrelated sets (Blue-Eyes/Dark Magician),
    // but DO inject same-printed-code siblings (e.g. RP02 2020 Date Reprint, or the
    // RA01-RA04 QCSR printing pushed to rank 6-7 by the other 6 rarities) plus same-base
    // QCSR siblings so physical orthogonal-grid QCSR verification sees the QCSR printing.
    if (gameKey === 'tcgp:2') delete row._ygoQcsrGridRef;
    if (gameKey === 'tcgp:2' && pack?.refs && base0) {
        const num0Canon = canonNumber(details[cands[0].ref]?.number || cands[0].tuple?.[2] || '');
        const seenYgo = new Set(sameNameCands.map((c) => c.ref));
        const ygoList = getYgoBaseIndex(pack)?.get(base0) || [];
        for (let k = 0; k < ygoList.length; k++) {
            const j = ygoList[k];
            if (!allowedIdx(j)) continue;
            const t = pack.refs[j];
            if (!t?.[0] || seenYgo.has(t[0])) continue;
            const sameCode = num0Canon && canonNumber(t[2] || '') === num0Canon;
            const isQcsrSib = /\(QCSR\)|\bquarter century\b/i.test(t[1] || '')
                || /\(QCSR\)|\bquarter century\b/i.test(details[t[0]]?.rarity || t[5] || '');
            if (!sameCode && !isQcsrSib) continue;
            if (!sameCode && isQcsrSib && row?.query) {
                const leadD = Number(cands[0]?.d ?? row?.d);
                if (Number.isFinite(leadD) && refDistance(pack, row.query, j) - leadD > 5.5) continue;
            }
            seenYgo.add(t[0]);
            sameNameCands.push({
                ref: t[0],
                tuple: t,
                d: cands[0].d,
                match_pct: cands[0].match_pct,
                confidence: cands[0].confidence,
                printingState: null,
                ocr: '',
                siblings: [],
                fromPack: true,
                packInjected: true,
            });
        }
    }
    // Pirate Foil keeps the set code in the name ("Sabo - OP09-027"), so cardBaseName misses a
    // sibling that is already in the hash top 5. Same collector number is the relation.
    if (gameKey === 'tcgp:68') {
        delete row._opIllustrationBoxRef;
        const num0 = details[cands[0].ref]?.number || cands[0].tuple?.[2] || '';
        // White-padded Illustration Box Vol.9/10 promo artwork: retrieve unique same-number + base-name
        // sibling via pack byNum before early candidate rejection and compare trimmed artwork luma.
        const leadIbText = `${details[cands[0].ref]?.name || cands[0].tuple?.[1] || ''} ${details[cands[0].ref]?.group_name || cands[0].tuple?.[4] || ''}`;
        if (pack?.refs && num0 && base0 && !/\bIllustration Box Vol\.?\s*(?:9|10)\b/i.test(leadIbText)) {
            const pIdx = getPackReprintIndex(pack);
            const numList = pIdx?.byNum?.get(canonNumber(num0)) || [];
            const ibMatches = [];
            for (let k = 0; k < numList.length; k++) {
                const j = numList[k];
                if (!allowedIdx(j)) continue;
                const t = pack.refs[j];
                if (!t?.[0] || t[0] === cands[0].ref) continue;
                if (!/\bIllustration Box Vol\.?\s*(?:9|10)\b/i.test(`${t[1] || ''} ${t[4] || ''}`)) continue;
                const tb = cardBaseName(t[1] || '');
                if (!tb || tb !== base0) continue;
                const tn = String(t[2] || '').trim();
                if (!tn || (tn !== String(num0).trim() && !numbersMatch(tn, String(num0)))) continue;
                ibMatches.push(t);
            }
            if (ibMatches.length === 1) {
                const ibTuple = ibMatches[0];
                const ibRef = ibTuple[0];
                const leadRef = cands[0].ref;
                const leadSrc = details[leadRef]?.image || cands[0].tuple?.[6]
                    || (leadRef.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${leadRef.slice(2)}_400w.jpg` : '');
                const ibSrc = details[ibRef]?.image || ibTuple[6]
                    || (ibRef.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${ibRef.slice(2)}_400w.jpg` : '');
                const [scanHi, leadHi, ibHi] = await Promise.all([
                    loadScanHiRes(row),
                    loadCatalogHiRes(leadSrc),
                    loadCatalogHiRes(ibSrc),
                ]);
                let scanImg = (scanHi?.data && scanHi.width >= 40 && scanHi.height >= 40) ? scanHi : null;
                if (!scanImg) {
                    const q200 = (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H)
                        ? thumb.data
                        : ((row.photo || row.shot) ? await loadRgba200(row.photo || row.shot).catch(() => null) : null);
                    if (q200) scanImg = { data: q200, width: CARD_W, height: CARD_H };
                }
                const ibRes = (scanImg && leadHi?.data && ibHi?.data)
                    ? comparePaddedIllustrationBox(scanImg, leadHi, ibHi)
                    : null;
                if (ibRes?.match) {
                    row._opIllustrationBoxRef = ibRef;
                    row._opReprintRef = ibRef;
                    return ibRef;
                }
            }
        }
        const seenPir = new Set(sameNameCands.map((c) => c.ref));
        for (const c of cands.slice(0, 5)) {
            if (!c?.ref || seenPir.has(c.ref)) continue;
            const nm = c.tuple?.[1] || details[c.ref]?.name || '';
            if (!/\b(?:pirate|jolly roger|textured) foil\b/i.test(nm)) continue;
            const n = details[c.ref]?.number || c.tuple?.[2] || '';
            if (!num0 || !n || (n !== num0 && !numbersMatch(String(num0), String(n)))) continue;
            seenPir.add(c.ref);
            sameNameCands.push(c);
        }
    }
    if (sameNameCands.length < 2) return null;

    // Proven no-op gate for Yu-Gi-Oh! (tcgp:2): when verified OCR already locked the set code,
    // decideYugiohReprint disables all cross-code branches (skipDifferentCode = true) and can only
    // promote a rival sharing the exact same nonempty canonical printed code. If none exists, return
    // null immediately before loading ref features, extracting query features, or native-aspect retry.
    if (gameKey === 'tcgp:2' && ocrDecided) {
        const leadCanon = canonNumber(details[sameNameCands[0].ref]?.number || sameNameCands[0].tuple?.[2] || '');
        const hasSameCodeRival = leadCanon && sameNameCands.slice(1).some((c) => {
            const num = details[c.ref]?.number || c.tuple?.[2] || '';
            return num && canonNumber(num) === leadCanon;
        });
        if (!hasSameCodeRival) return null;
    }

    let qRgba = null;
    if (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H) {
        qRgba = thumb.data;
    } else if (row.photo || row.shot) {
        qRgba = await loadRgba200(row.photo || row.shot);
    }

    // Unfinity (tcgp:1) Attraction right-side light bubble disambiguation (works directly off qRgba, even when OCR read the shared collector number)
    if (gameKey === 'tcgp:1' && qRgba) {
        const unfRef = decideUnfinityAttractionFromRgba(qRgba, sameNameCands, details);
        if (unfRef) return unfRef;
    }

    // Riftbound (tcgp:89) Organized Play Promotional Cards badge check (works even when OP Promo has image_count === 0)
    if (gameKey === 'tcgp:89' && qRgba) {
        const cur0 = sameNameCands[0];
        const curSet0 = details[cur0.ref]?.group_name || cur0.tuple?.[4] || '';
        const curIsPromo = /organized play promotional/i.test(curSet0);
        if (!curIsPromo) {
            const promoCand = sameNameCands.slice(1).find((c) => {
                const cSet = details[c.ref]?.group_name || c.tuple?.[4] || '';
                return /organized play promotional/i.test(cSet);
            });
            if (promoCand) {
                const mainSrc = details[cur0.ref]?.image || cur0.tuple?.[6] || (cur0.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${cur0.ref.slice(2)}_400w.jpg` : '');
                const promoD = details[promoCand.ref];
                const promoHasImg = !promoD || Number(promoD.image_count) !== 0;
                const promoSrc = promoHasImg
                    ? (promoD?.image || promoCand.tuple?.[6] || (promoCand.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${promoCand.ref.slice(2)}_400w.jpg` : ''))
                    : '';
                const [mRgba, pRgba] = await Promise.all([
                    getRefRgba200(cur0.ref, mainSrc),
                    promoSrc ? getRefRgba200(promoCand.ref, promoSrc) : Promise.resolve(null),
                ]);
                const badge = detectRiftboundOpPromo(qRgba, mRgba || null, pRgba || null);
                if (badge.promo) return promoCand.ref;
            }
        } else {
            const mainCand = sameNameCands.slice(1).find((c) => {
                const cSet = details[c.ref]?.group_name || c.tuple?.[4] || '';
                return !/organized play promotional/i.test(cSet) && !/\bpromotional\b/i.test(cSet);
            });
            if (mainCand) {
                const mainD = details[mainCand.ref];
                const mainHasImg = !mainD || Number(mainD.image_count) !== 0;
                const mainSrc = mainHasImg
                    ? (mainD?.image || mainCand.tuple?.[6] || (mainCand.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${mainCand.ref.slice(2)}_400w.jpg` : ''))
                    : '';
                const promoD = details[cur0.ref];
                const promoHasImg = !promoD || Number(promoD.image_count) !== 0;
                const promoSrc = promoHasImg
                    ? (promoD?.image || cur0.tuple?.[6] || (cur0.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${cur0.ref.slice(2)}_400w.jpg` : ''))
                    : '';
                const [mRgba, pRgba] = await Promise.all([
                    mainSrc ? getRefRgba200(mainCand.ref, mainSrc) : Promise.resolve(null),
                    promoSrc ? getRefRgba200(cur0.ref, promoSrc) : Promise.resolve(null),
                ]);
                const badge = detectRiftboundOpPromo(qRgba, mRgba || null, pRgba || null);
                if (!badge.promo) return mainCand.ref;
            }
        }
    }

    if (!qRgba) return null;

    // Lorcana epic / promo icon. Same artwork, so the generic stages tie, and a
    // webcam crop often has no saved collector line. The bottom-center rarity
    // icon still prefers the committed printing among the same card name.
    if (gameKey === 'tcgp:71' && qRgba && sameNameCands.length >= 2) {
        const lorFullFracLock = Boolean(c0InitNum.includes('/') && c0OcrNum.includes('/') && canonNumber(c0InitNum) === canonNumber(c0OcrNum));
        const lorCands = lorFullFracLock
            ? sameNameCands.filter((c, i) => {
                if (i === 0) return true;
                const cn = details[c.ref]?.number || c.tuple?.[2] || '';
                return Boolean(cn && canonNumber(cn) === canonNumber(c0InitNum));
            })
            : sameNameCands;
        if (lorCands.length >= 2) {
            const lorImages = new Map();
            await Promise.all(lorCands.slice(0, 5).map(async (c) => {
                const d = details[c.ref];
                if (d && Number(d.image_count) === 0) return;
                const src = d?.image || c.tuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
                const rgba = await getRefRgba200(c.ref, src);
                if (rgba) lorImages.set(c.ref, rgba);
            }));
            const lorRef = decideLorcanaIcon(qRgba, lorCands, lorImages, details)
                || (!restricted ? decideLorcanaFoilProduct(qRgba, lorCands, lorImages, details) : null);
            if (lorRef) return lorRef;
        }
    }

    const c0Num = details[sameNameCands[0].ref]?.number || sameNameCands[0].tuple?.[2] || '';
    const c0Name = details[sameNameCands[0].ref]?.name || sameNameCands[0].tuple?.[1] || '';
    const c0Group = details[sameNameCands[0].ref]?.group_name || sameNameCands[0].tuple?.[4] || '';
    const c0StampText = `${c0Name} ${c0Group}`;

    // When OCR already decided the collector number, Stages 1, 2, 4, and 4b are skipped;
    // only Stage 3 (same-collector-number stamp / The List / Deck Exclusives / One Piece Pirate Foil)
    // or Sorcery Alpha/Beta can run. Skip fetching catalog images for candidates that cannot participate.
    let featCands = sameNameCands;
    const mtgOcrEchoOnly = gameKey === 'tcgp:1' && ocrDecided && row.ocrState !== 'decided';
    if (ocrDecided) {
        if (gameKey === 'tcgp:2') {
            // A misread of the lead's own set code must not hide the other printings.
            // decideYugiohReprintFromFeatures still prefers the printed set-code patches.
            featCands = sameNameCands;
        } else if (gameKey === 'tcgp:1') {
            if (!c0Num) return null;
            featCands = sameNameCands.filter((c, idx) => {
                if (idx === 0) return true;
                if (mtgOcrEchoOnly && c.fromRowCands) return true;
                const cName = details[c.ref]?.name || c.tuple?.[1] || '';
                const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                const listDemote = /^the list/i.test(c0Group) && !/^the list/i.test(cGroup);
                if (!cNum || (!listDemote && !listOrCollectorNumbersMatch(c0Num, cNum))) return false;
                if (cGroup && c0Group && cGroup === c0Group) {
                    return /gold-?stamped/i.test(c0Name) !== /gold-?stamped/i.test(cName);
                }
                return true;
            });
        } else if (gameKey === 'tcgp:3') {
            if (!c0Num) return null;
            const STAMP_RE = /(?:\b(?:stamped|stamp|celebrations?:?\s*classic collection|30th celebration|peelable ditto|holiday calendar|countdown calendar|pokemon day|eb\s*games|gamestop|best buy|pokemon center|prize pack|battle academy|trick or trade|pre-?release|promo pack|league & championship|professor program|southeast asia|regional championships?|international championships?|staff)\b|\(gym\))/i;
            const c0HasStamp = STAMP_RE.test(c0StampText);
            const c0Deck = /deck exclusives|world championship/i.test(c0Group);
            const c0Numer = (/^0*(\d+)(?:\/|$)/.exec(String(c0Num || '').trim()) || [])[1] || '';
            const sameNumPool = sameNameCands.filter((c, idx) => {
                if (idx === 0) return true;
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                const cGroup = details[c.ref]?.group_name || details[c.ref]?.group_id || c.tuple?.[4] || '';
                const cTxt = `${details[c.ref]?.name || c.tuple?.[1] || ''} ${cGroup}`;
                const isWcdCand = /world championship/i.test(cGroup);
                const isPpCand = /prize pack/i.test(cGroup);
                const cNumer = (/^0*(\d+)(?:\/|$)/.exec(String(cNum || '').trim()) || [])[1] || '';
                const wcdNumerOk = isWcdCand && c0Numer && cNumer === c0Numer;
                // Keep same-name Prize Pack siblings even when a cross-set reprint (e.g. ASC) ties the source set at index 0.
                const ppSiblingOk = isPpCand && !ocrDecided;
                if ((!cNum || (!numbersMatch(c0Num, cNum) && !wcdNumerOk)) && !ppSiblingOk) return false;
                if (cGroup && c0Group && cGroup === c0Group) {
                    const cHasStamp = STAMP_RE.test(cTxt);
                    return /world championship/i.test(cGroup)
                        || (/battle academy/i.test(cGroup) && !/battle academy 2024/i.test(cGroup) && c0HasStamp && cHasStamp)
                        || (/miscellaneous cards/i.test(cGroup) && (c0HasStamp || cHasStamp))
                        || ((c0HasStamp !== cHasStamp) && (/energies/i.test(cGroup) || /peelable ditto|30th celebration/i.test(`${c0Name} ${cTxt}`) || /pokemon center/i.test(`${c0StampText} ${cTxt}`)));
                }
                return true;
            });
            const hasSpecial = c0HasStamp || c0Deck || sameNumPool.slice(1).some((c) => {
                const txt = `${details[c.ref]?.name || c.tuple?.[1] || ''} ${details[c.ref]?.group_name || c.tuple?.[4] || ''}`;
                return STAMP_RE.test(txt) || /deck exclusives|world championship/i.test(txt);
            });
            featCands = hasSpecial ? sameNumPool : [];
        } else if (gameKey === 'tcgp:68') {
            const isDon = /^DON!!/i.test(c0Name);
            if (!c0Num && !isDon) return null;
            const opPool = sameNameCands.filter((c) => {
                const n = details[c.ref]?.number || c.tuple?.[2] || '';
                const nm = details[c.ref]?.name || c.tuple?.[1] || '';
                const rar = details[c.ref]?.rarity || c.tuple?.[5] || '';
                if (isDon) return /^DON!!/i.test(nm);
                if (!n || (n !== c0Num && !numbersMatch(String(n), String(c0Num)))) return false;
                if (/Parallel|Alt(?:ernate)?\s*Art|\bAlt\b|Manga|Treasure Rare|\(TR\)|\bSP\b|Serial/i.test(nm) || /Treasure Rare/i.test(rar)) return false;
                return true;
            });
            featCands = opPool.length >= 2 ? opPool : [];
        } else if (gameKey === 'tcgp:86') {
            if (!c0Num) return null;
            featCands = sameNameCands.filter((c, idx) => {
                if (idx === 0) return true;
                const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
                return cNum === c0Num;
            });
        } else if (gameKey === 'tcgp:77') {
            const hasAlpha = sameNameCands.some((c) => /^alpha$/i.test(String(details[c.ref]?.group_name || c.tuple?.[4] || '').trim()));
            const hasBeta = sameNameCands.some((c) => /^beta$/i.test(String(details[c.ref]?.group_name || c.tuple?.[4] || '').trim()));
            featCands = (hasAlpha && hasBeta) ? sameNameCands : [];
        } else {
            return null;
        }
        if (featCands.length < 2) return null;
    }

    const refFeats = new Map();
    const isMtgGame = gameKey === 'tcgp:1';
    await Promise.all(featCands.map(async (c) => {
        const d = details[c.ref];
        if (d && Number(d.image_count) === 0) return;
        const src = d?.image || c.tuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
        const f = await getRefFeat(c.ref, src, isMtgGame);
        if (f) refFeats.set(c.ref, f);
    }));

    // LDK2 / SDBE 2020 reprints 404 on the CDN (image_count 0). The scan-only
    // copyright gap in decideYugiohCopyrightAndStamp needs that sibling in the
    // pool even though it has no JPEG. A real feature is still required for the lead.
    if (gameKey === 'tcgp:2' && refFeats.has(cands[0].ref)) {
        const leadCanon = canonNumber(c0Num);
        const leadYear = YGO_YEAR_RE.test(`${c0Name} ${c0Group}`);
        for (const c of featCands) {
            if (refFeats.has(c.ref) && refFeats.get(c.ref)?.rgba) continue;
            const num = details[c.ref]?.number || c.tuple?.[2] || '';
            if (!leadCanon || canonNumber(num) !== leadCanon) continue;
            const text = `${details[c.ref]?.name || c.tuple?.[1] || ''} ${details[c.ref]?.group_name || c.tuple?.[4] || ''}`;
            if (YGO_YEAR_RE.test(text) === leadYear) continue;
            refFeats.set(c.ref, { rgba: null, missingImage: true });
        }
    }

    if (!refFeats.has(cands[0].ref)) return null;
    const rowHas30Deck = gameKey === 'tcgp:3' && sameNameCands.some((c) => c.fromRowCands && /30th celebration/i.test(`${details[c.ref]?.name || ''} ${c.tuple?.[1] || ''}`) && /deck exclusives/i.test(`${details[c.ref]?.group_name || ''} ${c.tuple?.[4] || ''}`));
    if (refFeats.size < 2 && !rowHas30Deck) return null;

    // One Piece (tcgp:68) dedicated same-card-number reprint resolver.
    // All same-collector-number reprints (PRB-01/02, ST-*, Judge/Event Pack, Pirate Foil, Demo Deck, Release Event) share c0Num, so OCR never decides between them.
    if (gameKey === 'tcgp:68') {
        const c0IsDeckOrPackPromo = /\b(?:Dash Pack|Welcome Pack|Set Sail Deck Set|Luffy Deck|Ace Deck|Koby Deck|Zoro Deck|Demo Deck|Release Event|Pre-?Release)\b/i.test(c0StampText);
        const opPool = featCands.filter((c) => refFeats.has(c.ref));
        if (opPool.length >= 2) {
            const opMap = new Map();
            const opMetaMap = new Map();
            const opPackIdx = pack ? getPackReprintIndex(pack) : null;
            // Load _400w / native pixels FIRST and only fall back to 200px features when hi-res is unavailable.
            const [scanHi] = await Promise.all([
                loadScanHiRes(row),
                ...opPool.map(async (c) => {
                    const ref = c.ref;
                    const d = details[ref];
                    const candD = Number.isFinite(Number(c.d))
                        ? Number(c.d)
                        : (row?.query && opPackIdx?.byRef?.has(ref) ? refDistance(pack, row.query, opPackIdx.byRef.get(ref)) : NaN);
                    opMetaMap.set(ref, {
                        name: d?.name || c.tuple?.[1] || '',
                        group_name: d?.group_name || c.tuple?.[4] || '',
                        group_abbr: d?.group_abbr || c.tuple?.[3] || '',
                        number: d?.number || c.tuple?.[2] || '',
                        d: candD,
                    });
                    const src = d?.image || c?.tuple?.[6] || (ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${ref.slice(2)}_400w.jpg` : '');
                    let opFeat = opRefFeatCache.get(ref);
                    if (opFeat) {
                        opRefFeatCache.delete(ref);
                        opRefFeatCache.set(ref, opFeat);
                    } else {
                        const hi = await loadCatalogHiRes(src);
                        const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
                        ncv?.arenaPause?.();
                        try {
                            if (hi?.data && (hi.width > CARD_W || hi.height > CARD_H)) {
                                opFeat = extractOnePieceFeatures(hi);
                            } else {
                                const rf = refFeats.get(ref);
                                if (rf?.rgba) opFeat = extractOnePieceFeatures({ data: rf.rgba, width: CARD_W, height: CARD_H, channels: 4 });
                            }
                        } finally {
                            ncv?.arenaResume?.();
                        }
                        if (opFeat) {
                            if (opRefFeatCache.size >= OP_REF_CACHE_LIMIT) opRefFeatCache.delete(opRefFeatCache.keys().next().value);
                            opRefFeatCache.set(ref, opFeat);
                        }
                    }
                    if (opFeat) opMap.set(ref, opFeat);
                }),
            ]);
            const qOp = (scanHi?.data && (scanHi.width > CARD_W || scanHi.height > CARD_H))
                ? extractOnePieceFeatures(scanHi, { trimBlackEdges: true, preRgba200: qRgba })
                : extractOnePieceFeatures({ data: qRgba, width: CARD_W, height: CARD_H, channels: 4 }, { trimBlackEdges: true, preRgba200: qRgba });
            row._opHiResPoolKey = opPool.map((c) => c.ref).sort().join(',');

            const opThreshold = c0IsDeckOrPackPromo ? 0.08 : 0.18;
            const opRes = resolveOnePieceReprint(
                qOp,
                opPool[0].ref,
                opPool.map((c) => c.ref),
                (r) => opMap.get(r),
                { threshold: opThreshold, getRefMeta: (r) => opMetaMap.get(r) || null },
            );
            if (opRes.keepLead) return null;
            if (opRes.switched) {
                const tgt = opMetaMap.get(opRes.chosen);
                const leadReprint = /\breprint\b|PRB-?\d/i.test(c0StampText);
                const tgtReprint = /\breprint\b|PRB-?\d/i.test(`${tgt?.name || ''} ${tgt?.group_name || ''} ${tgt?.group_abbr || ''}`);
                const isPirateFoilBorder = opRes.comp?.dedicatedSignal === 'R7_top_map_border' && (opRes.comp?.topEdge || 0) >= 3.5;
                const isRarityStar = opRes.comp?.dedicatedSignal === 'R3_rarity_star';
                const live = row?.source === 'phone' || row?.source === 'webcam';
                // A phone crop of a PRB reprint was losing to the base printing (PRB02 Reprint -> PRB02 Pirate Foil is still PRB02).
                if (live && leadReprint && !tgtReprint && !isPirateFoilBorder && !isRarityStar) return null;
                const tgtText = `${tgt?.name || ''} ${tgt?.group_name || ''} ${tgt?.group_abbr || ''}`;
                if (OP_PROMO_STAMP_RE.test(c0StampText) && OP_PROMO_STAMP_RE.test(tgtText)) row._opDualPromo = true;
                if (/\bmisprint\b/i.test(c0StampText) || /\bmisprint\b/i.test(tgtText)) row._opMisprintRef = opRes.chosen;
                row._opReprintRef = opRes.chosen;
                return opRes.chosen;
            }
        }
    }

    const qFeat = extractReprintFeatures(qRgba, CARD_W, CARD_H, { mtg: isMtgGame });
    if (!qFeat) return null;
    let res = decideReprintFromFeatures(qFeat, sameNameCands, refFeats, details, ocrDecided, gameKey);
    const mtgSymPool = (gameKey === 'tcgp:1' && ocrDecided && c0Num)
        ? sameNameCands.filter((c, i) => {
            if (i === 0) return true;
            if (mtgOcrEchoOnly && c.fromRowCands) return true;
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            return Boolean(cNum && listOrCollectorNumbersMatch(c0Num, cNum));
        })
        : sameNameCands;
    const isMtgBasicLand = gameKey === 'tcgp:1' && /^(?:plains|island|swamp|mountain|forest|wastes)(?:\s*\(\d+\))?$/i.test(String(c0Name || '').trim());
    const allowSymHiRes = !res || res.stage === 'mtg_sym_corner' || res.stage === 'corner'
        || (isMtgBasicLand && (res.stage === 's1a' || res.stage === 's1b' || res.stage === 's1c' || res.stage === 'dg'));
    if (gameKey === 'tcgp:1' && mtgSymPool.length >= 2 && allowSymHiRes && hasMtgSymTie200(qFeat, mtgSymPool, refFeats, details)) {
        const scanHi = await loadScanMtgSymHi(row).catch(() => null);
        if ((scanHi?.data || typeof scanHi?.warpRoi600 === 'function') && (scanHi.width > CARD_W || scanHi.height > CARD_H)) {
            const refHiMap = new Map();
            const d0 = Number(mtgSymPool[0]?.d ?? 0);
            const rf0 = refFeats.get(mtgSymPool[0].ref);
            const sym0 = rf0 ? mtgSymCorr(qFeat, rf0) : 1;
            const needRefs = mtgSymPool.filter((c, i) => i === 0 || ((!c.fromPack && !c.packInjected) && (!Number.isFinite(Number(c.d)) || Number(c.d) - d0 <= 2.25)));
            if (!isMtgBasicLand) {
                const packRescue = mtgSymPool.slice(1)
                    .filter((c) => (c.fromPack || c.packInjected) && (c.ocrMatchedPack || (c.sameClusterPack && sym0 < 0.70)))
                    .map((c) => {
                        const rfX = refFeats.get(c.ref);
                        return { c, sym: rfX ? mtgSymCorr(qFeat, rfX) : -2 };
                    })
                    .filter(({ c, sym }) => (c.ocrMatchedPack && sym >= 0.65) || sym >= 0.78)
                    .sort((a, b) => (Boolean(b.c.ocrMatchedPack) - Boolean(a.c.ocrMatchedPack)) || (b.sym - a.sym))
                    .slice(0, 4);
                for (const { c } of packRescue) {
                    if (!needRefs.includes(c)) needRefs.push(c);
                }
            }
            await Promise.all(needRefs.map(async (c) => {
                const d = details[c.ref];
                const src = d?.image || c.tuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
                const hi = await loadMtgSymbolRef(src).catch(() => null);
                if (hi?.data || hi?.mtgLumaHi) refHiMap.set(c.ref, hi);
            }));
            const hiDec = decideMtgSymHiRes(scanHi, mtgSymPool, refHiMap, details, qFeat, refFeats);
            if (hiDec) {
                const hiNum = details[hiDec.ref]?.number || mtgSymPool.find((c) => c.ref === hiDec.ref)?.tuple?.[2] || '';
                const sameNumAsLead = Boolean(c0Num && hiNum && listOrCollectorNumbersMatch(c0Num, hiNum));
                if (!mtgOcrEchoOnly || sameNumAsLead || Number(hiDec.sc || 0) >= 0.15) {
                    res = hiDec;
                }
            }
        }
    }
    // Missed-window frame shift. Separate from the oval tie above (1.5 cap, 0.78 / 0.04 / 0.02).
    // Enters only when no earlier stage decided, both 200px scores are under 0.45,
    // and the candidate is a non-pack hash row within 2.5 bits. Accept only a clear glyph.
    if (gameKey === 'tcgp:1' && !ocrDecided && !res && hasMtgSymMissedWindow(qFeat, sameNameCands, refFeats, details)) {
        const scanHi = await loadScanHiRes(row).catch(() => null);
        if (scanHi?.data && (scanHi.width > CARD_W || scanHi.height > CARD_H)) {
            const refHiMap = new Map();
            const d0 = Number(sameNameCands[0]?.d ?? 0);
            const needRefs = sameNameCands.filter((c, i) => i === 0 || ((!c.fromPack && !c.packInjected) && Number.isFinite(d0) && Number.isFinite(Number(c.d ?? d0)) && Number(c.d ?? d0) - d0 <= 2.5));
            await Promise.all(needRefs.map(async (c) => {
                const d = details[c.ref];
                const src = d?.image || c.tuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
                const hi = await loadMtgSymbolRef(src).catch(() => null);
                if (hi?.data || hi?.mtgLumaHi) refHiMap.set(c.ref, hi);
            }));
            const hiDec = decideMtgSymHiResMissedWindow(scanHi, sameNameCands, refHiMap, details, qFeat, refFeats);
            if (hiDec) res = hiDec;
        }
    }
    // Tight-crop MTG uploads can clip a left-edge Planeswalker symbol inside scanImagePasses's inward
    // quad warp (`thumb`) while the unwarped native photo (`row.photo`) still holds the full glyph.
    if (!res && gameKey === 'tcgp:1' && row?.photo && !/^the list/i.test(details[sameNameCands[0]?.ref]?.group_name || sameNameCands[0]?.tuple?.[4] || '')) {
        const listSibs = sameNameCands.slice(1).filter((c) => /^the list/i.test(details[c.ref]?.group_name || c.tuple?.[4] || '') && refFeats.get(c.ref)?.rgba);
        const leadRefFeat = refFeats.get(sameNameCands[0]?.ref);
        if (listSibs.length && leadRefFeat?.rgba) {
            const scanHi = await loadScanHiRes(row).catch(() => null);
            if (scanHi?.data && scanHi.width && scanHi.height) {
                const photo200 = resizeArea200(scanHi.data, scanHi.width, scanHi.height);
                const curName = details[sameNameCands[0]?.ref]?.name || sameNameCands[0]?.tuple?.[1] || '';
                const { mtgListIconCheck } = await import('./variants/mtg.js');
                let bestList = null;
                for (const lc of listSibs) {
                    const icon = mtgListIconCheck(photo200, refFeats.get(lc.ref).rgba, leadRefFeat.rgba, curName);
                    if (icon?.hit && icon.cL >= 0.78 && icon.gain >= 0.45 && (!bestList || icon.gain > bestList.sc)) {
                        bestList = { ref: lc.ref, stage: 'the_list', sub: 'icon', sc: icon.gain, verifiedGlyph: true };
                    }
                }
                if (bestList) res = bestList;
            }
        }
    }
    // The desk hash warp squashes a camera frame to 200×280 and can miss the
    // copyright line. Retry same-code year/finish on the native aspect.
    if (!res && gameKey === 'tcgp:2' && row?.photo && typeof globalThis.nspDecodeScan === 'function') {
        try {
            const native = globalThis.nspDecodeScan(row.photo);
            if (native?.data && native.width && native.height && (native.width !== 200 || native.height !== 280)) {
                const rgba = resizeArea200(native.data, native.width, native.height);
                const q2 = rgba ? extractReprintFeatures(rgba) : null;
                if (q2?.hp1) {
                    q2.rgba = rgba;
                    res = decideReprintFromFeatures(q2, sameNameCands, refFeats, details, ocrDecided, gameKey);
                }
            }
        } catch { /* the squashed warp already abstained */ }
    }
    if (!res) return null;
    if (typeof globalThis.nspTraceReprint === 'function') globalThis.nspTraceReprint({ stage: res.sub ? `${res.stage}:${res.sub}` : res.stage, lead: cands[0]?.ref, got: res.ref });
    // A blurry phone crop can prefer a different printing's set code. Keep the
    // hash lead when that printing is already more than 1.2 bits worse.
    if (gameKey === 'tcgp:2' && String(res.stage || '').startsWith('ygo_subhash') && (row?.source === 'phone' || row?.source === 'webcam')) {
        const cand = sameNameCands.find((c) => c.ref === res.ref);
        const leadD = Number(cands[0]?.d ?? row?.d);
        const cd = Number(cand?.d);
        if (Number.isFinite(leadD) && Number.isFinite(cd) && cd - leadD > 1.2) return null;
    }
    if (restricted) {
        const textOf = (c) => `${details[c?.ref]?.name || c?.tuple?.[1] || ''} ${details[c?.ref]?.group_name || c?.tuple?.[4] || ''}`;
        const target = sameNameCands.find((c) => c.ref === res.ref);
        if (!restrictedReprintDecision(res, textOf(sameNameCands[0]), textOf(target), gameKey)) return null;
    }
    if (gameKey === 'tcgp:1' && (res.stage === 's1a' || res.stage === 's1b' || res.stage === 's1c')) {
        row._mtgStrongTextRef = res.ref;
    }
    if (gameKey === 'tcgp:1' && res.stage === 'stamp') {
        row._mtgStampDecidedRef = res.ref;
        if (res.dateBoxConfirmed) row._mtgDateBoxVerifiedRef = res.ref;
    }
    if (gameKey === 'tcgp:1' && res.stage === 'the_list') {
        if (res.sub === 'icon') row._mtgListDecidedRef = res.ref;
        if (res.verifiedGlyph) row._mtgListVerifiedRef = res.ref;
    }
    if (gameKey === 'tcgp:1' && res.stage === 'mtg_sym_corner') {
        row._mtgSymCornerRef = res.ref;
    }
    if (gameKey === 'tcgp:3' && res.stage === 'stamp30') {
        row._poke30DecidedRef = res.ref;
    }
    if (gameKey === 'tcgp:3' && (res.stage === 'stamp' || res.stage === 'stamp30' || res.stage === 'pp_logo' || res.stage === 'deck_finish' || res.stage === 'ba_stamp')) {
        const leadTuple = cands[0]?.tuple || [cands[0]?.ref, details[cands[0]?.ref]?.name || '', details[cands[0]?.ref]?.number || '', details[cands[0]?.ref]?.group_abbr || '', details[cands[0]?.ref]?.group_name || ''];
        const target = sameNameCands.find((c) => c.ref === res.ref);
        const tgtTuple = target?.tuple || [res.ref, details[res.ref]?.name || '', details[res.ref]?.number || '', details[res.ref]?.group_abbr || '', details[res.ref]?.group_name || ''];
        if (setPenalty(leadTuple) >= 4 && setPenalty(tgtTuple) === 0) {
            row._pokeStampDemoteRef = res.ref;
        }
        if (res.stage === 'stamp' && /\btrick or trade\b/i.test(`${tgtTuple[1] || ''} ${tgtTuple[4] || ''}`) && Number(res.sc || 0) >= 0.62) {
            row._pokeTotStampRef = res.ref;
        }
    }
    if (gameKey === 'tcgp:2' && (res.stage === 'ygo_qcsr_cross_set' || res.stage === 'ygo_qcsr_grid') && res.strongGrid) {
        row._ygoQcsrGridRef = res.ref;
    }
    return res.ref;
}

/**
 * Runs dedicated per-game variant, edition stamp (`1st Edition` / `Unlimited`), and special-finish sibling
 * resolution (`variants/index.js`) on the 200x280 scan warp.
 */
export async function detectGameVariant(row, thumb, pack = null, { allowGenericSameRefFoil = false, framePhoto = false, photoRgba = null, refImages: refImagesIn = null, allow = null } = {}) {
    const cands = row?.cands;
    if (!Array.isArray(cands) || !cands.length) return null;
    const gameKey = String(pack?.game || row?.game || '');
    if (!gameKey || !GAME_RESOLVERS[gameKey]) return null;

    let qRgba = null;
    if (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H) {
        qRgba = thumb.data;
    } else if (row.photo || row.shot) {
        qRgba = await loadRgba200(row.photo || row.shot);
    }
    if (!qRgba) return null;

    const details = row.details || {};
    const rawCands = cands.slice(0, 5);
    if (gameKey === 'tcgp:1' && pack?.cl && pack?.refs && cands[0]?.ref) {
        const pIdx = getPackReprintIndex(pack);
        const leadBase = cardBaseName(details[cands[0].ref]?.name || cands[0].tuple?.[1] || '');
        const retroIdxs = leadBase && pIdx?.byRetroBase ? (pIdx.byRetroBase.get(leadBase) || []) : [];
        if (retroIdxs.length) {
            const seenRefs = new Set(rawCands.map((c) => c.ref));
            for (const j of retroIdxs) {
                const t = pack.refs[j];
                if (!t || seenRefs.has(t[0])) continue;
                seenRefs.add(t[0]);
                rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '' });
            }
        }
    }
    // Flesh and Blood pitch colors share artwork. The matching (Red)/(Yellow)/(Blue) printing can sit
    // past the top 5 when Blitz / Armory / Historic siblings fill it. Pull same-base pack siblings in.
    if (gameKey === 'tcgp:62' && pack?.refs && pack?.cl && cands[0]?.ref) {
        const pIdx = getPackReprintIndex(pack);
        const leadName = details[cands[0].ref]?.name || cands[0].tuple?.[1] || '';
        const leadBase = cardBaseName(leadName);
        const leadSet = details[cands[0].ref]?.group_name || cands[0].tuple?.[4] || '';
        const n = pack.n || pack.refs.length;
        const leadI = pIdx?.byRef.get(cands[0].ref) ?? -1;
        const allowMask = allow && allow.length >= n ? allow : null;
        const seenRefs = new Set(rawCands.map((c) => c.ref));
        const pushFab = (j) => {
            if (j < 0 || (allowMask && !allowMask[j])) return;
            const t = pack.refs[j];
            if (!t?.[0] || seenRefs.has(t[0]) || cardBaseName(t[1] || '') !== leadBase) return;
            seenRefs.add(t[0]);
            rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '' });
        };
        if (leadI >= 0 && pIdx) {
            const clId = pack.cl[leadI];
            if (clId != null && clId >= 0) for (const j of pIdx.byCl.get(clId) || []) pushFab(j);
            if (pack.cl.length >= 2 * n) {
                const pg = pack.cl[n + leadI];
                if (pg != null && pg >= 0) for (const j of pIdx.byPg.get(pg) || []) pushFab(j);
            }
        }
        if (leadBase && leadSet) {
            const setList = pIdx?.bySet?.get(leadSet);
            if (setList) {
                for (let k = 0; k < setList.length; k++) pushFab(setList[k]);
            } else {
                for (let j = 0; j < n; j++) {
                    if ((pack.refs[j]?.[4] || '') === leadSet) pushFab(j);
                }
            }
        }
    }
    // One Piece same-collector-number reprints (e.g. ST-21 Sanji vs PRB-02 Reprint) can sit outside top-5 hash
    // candidates. Pull same-number non-Alt/non-Parallel pack siblings when the lead itself is not Alt/Parallel.
    if (gameKey === 'tcgp:68' && pack?.refs && cands[0]?.ref) {
        const OP_ALT_RE = /Parallel|Alt(?:ernate)?\s*Art|\bAlt\b|Manga|Treasure Rare|\(TR\)|\bSP\b|Serial/i;
        const leadName = details[cands[0].ref]?.name || cands[0].tuple?.[1] || '';
        const leadRar = details[cands[0].ref]?.rarity || cands[0].tuple?.[5] || '';
        const leadNum = String(details[cands[0].ref]?.number || cands[0].tuple?.[2] || '').toUpperCase().trim();
        if (leadNum && !OP_ALT_RE.test(leadName) && !/Treasure Rare/i.test(leadRar)) {
            const n = pack.n || pack.refs.length;
            const allowMask = allow && allow.length >= n ? allow : null;
            const seenRefs = new Set(rawCands.map((c) => c.ref));
            const pIdx = getPackReprintIndex(pack);
            const numList = pIdx?.byNum?.get(canonNumber(leadNum));
            const checkOpIdx = (j) => {
                if (allowMask && !allowMask[j]) return;
                const t = pack.refs[j];
                if (!t?.[0] || seenRefs.has(t[0])) return;
                const tn = String(t[2] || '').toUpperCase().trim();
                if (!tn || (tn !== leadNum && !numbersMatch(tn, leadNum))) return;
                if (OP_ALT_RE.test(t[1] || '') || /Treasure Rare/i.test(t[5] || '')) return;
                seenRefs.add(t[0]);
                rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '', fromPack: true });
            };
            if (numList) {
                for (let k = 0; k < numList.length; k++) checkOpIdx(numList[k]);
            } else {
                for (let j = 0; j < n; j++) checkOpIdx(j);
            }
        }
    }
    // Lorcana newer sets split Normal and `(Foil)` into separate product refs; pull same-set/same-number sibling if absent.
    if (gameKey === 'tcgp:71' && pack?.refs && cands[0]?.ref) {
        const leadSet = details[cands[0].ref]?.group_name || cands[0].tuple?.[4] || '';
        const leadNum = String(details[cands[0].ref]?.number || cands[0].tuple?.[2] || '').trim();
        const leadName = details[cands[0].ref]?.name || cands[0].tuple?.[1] || '';
        const leadBase = cardBaseName(leadName);
        if (leadSet && leadNum && leadBase) {
            const n = pack.n || pack.refs.length;
            const allowMask = allow && allow.length >= n ? allow : null;
            const seenRefs = new Set(rawCands.map((c) => c.ref));
            const pIdx = getPackReprintIndex(pack);
            const numList = pIdx?.byNum?.get(canonNumber(leadNum));
            const checkLor = (j) => {
                if (allowMask && !allowMask[j]) return;
                const t = pack.refs[j];
                if (!t?.[0] || seenRefs.has(t[0])) return;
                if ((t[4] || '') !== leadSet || String(t[2] || '').trim() !== leadNum) return;
                if (cardBaseName(t[1] || '') !== leadBase) return;
                seenRefs.add(t[0]);
                rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '', fromPack: true });
            };
            if (numList) { for (let k = 0; k < numList.length; k++) checkLor(numList[k]); }
        }
    }
    // Union Arena star parallels `(C*)`/`(U*)`/`(R*)`/`(SR*)` vs plain siblings in same set & number.
    if (gameKey === 'tcgp:81' && pack?.refs && cands[0]?.ref) {
        const leadSet = details[cands[0].ref]?.group_name || cands[0].tuple?.[4] || '';
        const leadNum = String(details[cands[0].ref]?.number || cands[0].tuple?.[2] || '').trim();
        if (leadSet && leadNum) {
            const n = pack.n || pack.refs.length;
            const allowMask = allow && allow.length >= n ? allow : null;
            const seenRefs = new Set(rawCands.map((c) => c.ref));
            const pIdx = getPackReprintIndex(pack);
            const numList = pIdx?.byNum?.get(canonNumber(leadNum));
            const checkUa = (j) => {
                if (allowMask && !allowMask[j]) return;
                const t = pack.refs[j];
                if (!t?.[0] || seenRefs.has(t[0])) return;
                if ((t[4] || '') !== leadSet || String(t[2] || '').trim() !== leadNum) return;
                seenRefs.add(t[0]);
                rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '', fromPack: true });
            };
            if (numList) { for (let k = 0; k < numList.length; k++) checkUa(numList[k]); }
        }
    }
    // Cyberpunk TCG Welcome to Night City Retail vs Beta sibling lookup.
    if (gameKey === 'tcgp:92' && pack?.refs && cands[0]?.ref) {
        const leadSet = details[cands[0].ref]?.group_name || cands[0].tuple?.[4] || '';
        const leadName = String(details[cands[0].ref]?.name || cands[0].tuple?.[1] || '').trim().toLowerCase();
        if (/\bWelcome to Night City\s*-\s*(?:Retail|Beta)\b/i.test(leadSet) && leadName) {
            const otherSet = /beta$/i.test(leadSet.trim())
                ? leadSet.replace(/Beta\s*$/i, 'Retail')
                : leadSet.replace(/Retail\s*$/i, 'Beta');
            const n = pack.n || pack.refs.length;
            const allowMask = allow && allow.length >= n ? allow : null;
            const seenRefs = new Set(rawCands.map((c) => c.ref));
            const pIdx = getPackReprintIndex(pack);
            const setList = pIdx?.bySet?.get(otherSet);
            if (setList) {
                for (let k = 0; k < setList.length; k++) {
                    const j = setList[k];
                    if (allowMask && !allowMask[j]) continue;
                    const t = pack.refs[j];
                    if (!t?.[0] || seenRefs.has(t[0])) continue;
                    if (String(t[1] || '').trim().toLowerCase() !== leadName) continue;
                    seenRefs.add(t[0]);
                    rawCands.push({ ref: t[0], tuple: t, confidence: cands[0].confidence, match_pct: cands[0].match_pct, ocr: '', fromPack: true });
                }
            }
        }
    }
    const candidates = rawCands.map((c) => {
        const d = details[c.ref] || {};
        const packVars = c.tuple?.[7] || [];
        const variants = packVars.length
            ? packVars.map((v) => ({ id: v.id ?? null, label: v.label || 'Default', primary: !!v.primary }))
            : (d.printings || []).map((p, i) => ({ id: p.sku_id ?? null, label: p.label || p.key || 'Default', primary: i === 0 }));
        const num = d.number || c.tuple?.[2] || '';
        const rowOcrNum = String(row?.ocrNumber || '').trim();
        const ocr = c.ocr || (rowOcrNum && num && listOrCollectorNumbersMatch(rowOcrNum, num) ? rowOcrNum : '');
        return {
            ref: c.ref,
            d: c.d,
            score: c.confidence ?? c.match_pct ?? 0,
            name: d.name || c.tuple?.[1] || c.ref,
            set_name: d.group_name || c.tuple?.[4] || '',
            abbr: d.group_abbr || c.tuple?.[3] || '',
            num,
            rarity: d.rarity || c.tuple?.[5] || '',
            cardType: d.card_type || '',
            isTrainer: d.isTrainer,
            ocr,
            rowOcr: rowOcrNum,
            variants,
        };
    });

    const refImages = refImagesIn instanceof Map ? refImagesIn : new Map();
    const refHiImages = new Map();
    let mtgNeedsCollectorStar = false;
    let uaHasStarPair = false;
    let cpHasWncPair = false;
    if (!(refImagesIn instanceof Map) && gameKey !== 'tcgp:2' && gameKey !== 'tcgp:62') {
        const neededRefs = new Set();
        const top = candidates[0];
        let mtgHasSpecialOrPre = false;
        let mtgWholeCardRivals = null;
        if (top) {
            const topBase = cardBaseName(top.name);
            const topVars = top.variants || [];
            if (gameKey === 'tcgp:71') {
                if (allowGenericSameRefFoil && topVars.some((v) => v.label === 'Cold Foil') && topVars.some((v) => v.label === 'Normal')) {
                    neededRefs.add(top.ref);
                } else if (top.set_name && top.num) {
                    const topIsFoil = /\s*\(Foil\)\s*$/i.test(String(top.name || ''));
                    for (const c of candidates.slice(1)) {
                        if (c.set_name === top.set_name && String(c.num || '') === String(top.num || '')
                            && cardBaseName(c.name) === topBase
                            && /\s*\(Foil\)\s*$/i.test(String(c.name || '')) !== topIsFoil) {
                            neededRefs.add(topIsFoil ? c.ref : top.ref);
                            break;
                        }
                    }
                }
            } else if (gameKey === 'tcgp:81') {
                const topIsStar = /\s*\([CURS]R?\*+\)\s*$/i.test(String(top.name || ''));
                const topUaBase = String(top.name || '').replace(/\s*\([CURS]R?\*+\)\s*$/i, '').trim().toLowerCase();
                for (const c of candidates.slice(1)) {
                    if (c.set_name === top.set_name && String(c.num || '') === String(top.num || '')
                        && /\s*\([CURS]R?\*+\)\s*$/i.test(String(c.name || '')) !== topIsStar
                        && String(c.name || '').replace(/\s*\([CURS]R?\*+\)\s*$/i, '').trim().toLowerCase() === topUaBase) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                        uaHasStarPair = true;
                        break;
                    }
                }
            } else if (gameKey === 'tcgp:92') {
                const mTop = String(top.set_name || '').match(/\bWelcome to Night City\s*-\s*(Retail|Beta)\b/i);
                if (mTop) {
                    const topEd = mTop[1].toLowerCase();
                    const topNm = String(top.name || '').trim().toLowerCase();
                    for (const c of candidates.slice(1)) {
                        const mC = String(c.set_name || '').match(/\bWelcome to Night City\s*-\s*(Retail|Beta)\b/i);
                        if (mC && mC[1].toLowerCase() !== topEd && String(c.name || '').trim().toLowerCase() === topNm) {
                            neededRefs.add(top.ref);
                            neededRefs.add(c.ref);
                            cpHasWncPair = true;
                            break;
                        }
                    }
                }
            } else if (gameKey === 'tcgp:3') {
                const needTop = topVars.some((v) => v.label === 'Reverse Holofoil' || String(v.label).startsWith('1st Edition') || String(v.label).startsWith('Unlimited'))
                    || (topVars.some(v => v.label === 'Normal') && topVars.some(v => v.label === 'Holofoil'));
                if (needTop) neededRefs.add(top.ref);
                for (const c of candidates.slice(1)) {
                    if (c.set_name === top.set_name && cardBaseName(c.name) === topBase) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                    }
                }
            } else if (gameKey === 'tcgp:1') {
                const hasFoilNormal = topVars.some((v) => v.label === 'Foil') && topVars.some((v) => v.label === 'Normal');
                if (hasFoilNormal && (row?.photo || row?.shot)) mtgNeedsCollectorStar = true;
                // The high-specificity frame / shooting-star checks need stock
                // even when generic finish inference is disabled and k === 1.
                if (hasFoilNormal) neededRefs.add(top.ref);
                const MTG_VARIANT_RE = /\b(?:Surge Foil|Rainbow Foil|Foil Etched|Galaxy Foil|Textured Foil|Gilded Foil|Halo Foil|Confetti Foil|Step-and-Compleat Foil|Mana Foil|Prerelease|Retro\s+Frame|Old\s+Border)\b/i;
                const MTG_HI_RE = /\b(?:Surge Foil|Rainbow Foil|Foil Etched|Galaxy Foil|Textured Foil|Gilded Foil|Halo Foil|Confetti Foil|Step-and-Compleat Foil|Mana Foil|Prerelease)\b/i;
                const topSpecialOrRetro = MTG_VARIANT_RE.test(`${top.name} ${top.set_name}`)
                    || (top.variants || []).some((v) => MTG_VARIANT_RE.test(v.label || ''));
                const topHiNeed = MTG_HI_RE.test(`${top.name} ${top.set_name}`)
                    || (top.variants || []).some((v) => MTG_HI_RE.test(v.label || ''));
                for (const c of candidates.slice(1)) {
                    if (cardBaseName(c.name) !== topBase) continue;
                    const cSpecialOrRetro = MTG_VARIANT_RE.test(`${c.name} ${c.set_name}`)
                        || (c.variants || []).some((v) => MTG_VARIANT_RE.test(v.label || ''));
                    if (topSpecialOrRetro || cSpecialOrRetro) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                        if (topHiNeed || MTG_HI_RE.test(`${c.name} ${c.set_name}`) || (c.variants || []).some((v) => MTG_HI_RE.test(v.label || ''))) {
                            mtgHasSpecialOrPre = true;
                        }
                    }
                }
                // Art Series vs a framed card, and a hash lead whose catalog image does not match
                // the scan while another top-5 image does. Use baseCardName to match decideMtgWholeCard exactly.
                const artInList = candidates.some((c) => /\bart\s+card\b/i.test(c.name || ''));
                if (artInList) {
                    for (const c of candidates.slice(0, 5)) neededRefs.add(c.ref);
                } else {
                    const topWholeBase = baseCardName(top.name);
                    const diffRivals = candidates.slice(1, 5).filter((c) => baseCardName(c.name) !== topWholeBase);
                    if (diffRivals.length) {
                        neededRefs.add(top.ref);
                        mtgWholeCardRivals = diffRivals;
                    }
                }
            } else if (gameKey === 'tcgp:89') {
                if (topVars.some((v) => v.label === 'Foil') && topVars.some((v) => v.label === 'Normal')) {
                    neededRefs.add(top.ref);
                }
                for (const c of candidates.slice(1)) {
                    if (cardBaseName(c.name) === topBase) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                    }
                }
            } else if (gameKey === 'tcgp:86') {
                for (const c of candidates.slice(1)) {
                    if (c.set_name === top.set_name && cardBaseName(c.name) === topBase) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                    }
                }
            } else if (gameKey === 'tcgp:68') {
                const samePool = candidates.filter((c) => {
                    if (cardBaseName(c.name) === topBase) return true;
                    if (!/\bpirate foil\b/i.test(c.name || '')) return false;
                    return !!(c.num && top.num && (c.num === top.num || numbersMatch(String(c.num), String(top.num))));
                });
                const poolKey = samePool.map((c) => c.ref).sort().join(',');
                if (samePool.length >= 2 && row?._opHiResPoolKey !== poolKey) {
                    for (const c of samePool) neededRefs.add(c.ref);
                }
            } else if (gameKey === 'tcgp:77') {
                for (const c of candidates) {
                    if (cardBaseName(c.name) === topBase && (/^(?:alpha|beta)$/i.test(String(c.set_name || '').trim()) || (c.set_name === top.set_name && /\(foil\)/i.test(`${top.name} ${c.name}`)))) {
                        neededRefs.add(top.ref);
                        neededRefs.add(c.ref);
                    }
                }
            }
        }
        const isRetroName = (name) => /\((?:retro\s+frame|old\s+border)\)/i.test(String(name || ''));
        const hasRetroPair = gameKey === 'tcgp:1' && top && candidates.slice(1).some((c) =>
            cardBaseName(c.name) === cardBaseName(top.name) && isRetroName(c.name) !== isRetroName(top.name)
        );
        if (!neededRefs.size && !(framePhoto && hasRetroPair) && !mtgNeedsCollectorStar) {
            return null;
        }
        const fetchRefImg = async (c) => {
            const d = details[c.ref];
            if (d && Number(d.image_count) === 0) return;
            const rawTuple = rawCands.find((x) => x.ref === c.ref)?.tuple;
            const src = d?.image || rawTuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
            const rgba = await getRefRgba200(c.ref, src);
            if (rgba) refImages.set(c.ref, { rgba, w: CARD_W, h: CARD_H });
        };
        await Promise.all(candidates.filter((c) => neededRefs.has(c.ref)).map(fetchRefImg));
        if (cpHasWncPair) {
            await Promise.all(candidates.filter((c) => neededRefs.has(c.ref)).map(async (c) => {
                const d = details[c.ref];
                if (d && Number(d.image_count) === 0) return;
                const rawTuple = rawCands.find((x) => x.ref === c.ref)?.tuple;
                const src = d?.image || rawTuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
                const hi = await loadCatalogHiRes(src).catch(() => null);
                if (hi?.data && hi.width && hi.height) {
                    refHiImages.set(c.ref, { rgba: hi.data, w: hi.width, h: hi.height });
                }
            }));
        }

        // Lazy whole-card mismatch check: decideMtgWholeCard ONLY triggers when exact full-surface
        // lumaNccSurfaces(scanS, topS, 0, 0, CARD_W, CARD_H) <= 0.20. Use the exact same function
        // and threshold so lazy loading is 100% equivalent to preloaded rival surfaces.
        if (mtgWholeCardRivals && top) {
            const topEntry = refImages.get(top.ref);
            if (topEntry?.rgba) {
                const scanS = toWorkSurface(qRgba, CARD_W, CARD_H);
                const topS = toWorkSurface(topEntry.rgba, CARD_W, CARD_H);
                const topN = (scanS && topS) ? lumaNccSurfaces(scanS, topS, 0, 0, CARD_W, CARD_H) : 1;
                if (topN <= 0.20) {
                    await Promise.all(mtgWholeCardRivals.filter((c) => !refImages.has(c.ref)).map(fetchRefImg));
                }
            }
        }
        if (gameKey === 'tcgp:1' && !mtgNeedsCollectorStar && !mtgHasSpecialOrPre) {
            // Skip loadScanHiRes unless collectorStar is actually consumed by resolveMtgVariant.
            row = { ...row, _skipHiRes: true };
        }
    }

    let scanHi = null;
    const needScanHi = (gameKey === 'tcgp:1' && !row?._skipHiRes) || uaHasStarPair || cpHasWncPair;
    if (needScanHi && (row?.photo || row?.shot)) {
        // Fast ROI-only collector-star path: warps only the 261x88 bottom-left strip (2.2% of 857x1200)
        // when resolveMtgVariant only needs detectMtgCollectorStar (not full-card hi-res).
        const starOnly = gameKey === 'tcgp:1' && !uaHasStarPair && !cpHasWncPair
            && typeof globalThis.nspDecodeScanStar === 'function' && /^nsp-(?:scan|lane):\/\//.test(String(row?.photo || ''));
        if (starOnly) {
            const starRes = globalThis.nspDecodeScanStar(row.photo);
            if (starRes !== undefined) {
                scanHi = { preCollectorStar: starRes };
            }
        }
        if (!scanHi) {
            const hi = await loadScanHiRes(row).catch(() => null);
            if (hi?.data && hi.width && hi.height) {
                scanHi = { rgba: hi.data, w: hi.width, h: hi.height };
            }
        }
    }

    const variantInput = (scanRgba) => ({
        scanRgba,
        scanW: CARD_W,
        scanH: CARD_H,
        scanHi,
        candidates,
        refImages,
        refHiImages,
        allowGenericSameRefFoil,
    });
    let res = resolveVariantForGame(gameKey, variantInput(qRgba));
    // The phone rescan warp clips the retro border. The original photo still has it.
    // framePhotoDecision only ever keeps retro_frame_bottom / modern_frame_over_retro, so skip when no retro sibling exists.
    const isRetroName2 = (name) => /\((?:retro\s+frame|old\s+border)\)/i.test(String(name || ''));
    const canRetroFrame = gameKey === 'tcgp:1' && candidates[0] && candidates.slice(1).some((c) =>
        cardBaseName(c.name) === cardBaseName(candidates[0].name) && isRetroName2(c.name) !== isRetroName2(candidates[0].name)
    );
    if (!res && framePhoto && canRetroFrame) {
        const photo = photoRgba || (row?.photo ? await loadRgba200(row.photo) : null);
        if (photo) res = framePhotoDecision(null, resolveVariantForGame(gameKey, variantInput(photo)));
    }
    return res;
}

