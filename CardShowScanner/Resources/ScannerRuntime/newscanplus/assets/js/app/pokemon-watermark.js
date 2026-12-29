/**
 * pokemon-watermark.js - client-side Pokemon (%Ball%) / (Energy Symbol Pattern) / (Team Rocket)
 * text-box watermark detector (200x280 warp -> 18x20 Median-Box DoG correlation).
 */
import { CARD_W, CARD_H, loadRgba200, cardBaseName } from './reprint-rerank.js';
import { AH_PROTOS, PRE_RH_PROTO, BW_RH_PROTO } from './pokemon-watermark-protos.js';
import { pokemonParallelSpecial, printingLabels, blackPillPrinting, whitePillPrinting, collectorNo, isPokemonSvMePillSet } from './pokemon-pill.js';
import { toWorkSurface, alignReference, zoneFlatFoilMetrics } from './variants/common.js';
import { BODY_ZONE } from './variants/pokemon.js';
import { numbersMatch } from '../core/ocr/layouts.js';

const BW_ABBR = new Set(['BLK', 'WHT']);
const JP_TILED_BALL_ABBR = new Set(['S11A', 'SV11W', 'SV11B']);

const BOX_X0 = 50;
const BOX_Y0 = 142;
const BOX_W = 100;
const BOX_H = 90;
const GRID_R = 18;
const GRID_C = 20;
const CELL = 5;

const PAT_RE = /\(((?:[A-Za-z]+ )?Ball(?: Pattern)?|Energy Symbol(?: Pattern)?|Team Rocket(?: Pattern)?|Terastal(?: Pattern)?)\)/i;

// Default pattern-sibling hash gap inside sameLeadCard. Plain siblings stay at 2.5.
export const POKEMON_PATTERN_PAT_LIM = 3.5;
// White-pill PRE / BLK / WHT pattern-sibling hash gap (same set and same collector number).
export const PILL_WHITE_PAT_LIM = 4.5;
// White-pill ASC #001-179 only. Same set and same collector number. Does not replace the default 3.5.
export const ASC_WHITE_PAT_LIM = 6.0;
// farFromScan FAR_D. A white-pill ASC winner past this needs a best-vs-second watermark margin.
const ASC_WHITE_NEAR_D = 3.0;
const ASC_WHITE_SCORE_MARGIN = 0.05;
// Ascended Heroes #001-179 base products sell Normal or Holofoil only; the parallel is a pattern product.
export const ASC_PATTERN_MAX_NO = 179;
// SV2a Master Ball / Poke Ball text boxes land under the English 9.8 bar. Positive floor so a shared
// base JPEG is not scored. Soak the 35 SV2a misses and 90 SV2a upload plains before locking this.
const SV2A_VS_PLAIN_MIN = 2.5;

export function patternNameOf(name, detail) {
    if (detail?.pattern_name) {
        const pm = PAT_RE.exec(`(${detail.pattern_name})`);
        if (pm) return pm[1].trim();
    }
    const m = PAT_RE.exec(String(name || detail?.name || ''));
    return m ? m[1].trim() : '';
}

function sameLeadCard(lead, cand, details, patternLimit = null) {
    if (!lead || !cand) return false;
    if (lead.ref === cand.ref) return true;
    const b0 = cardBaseName(lead.tuple?.[1] || details?.[lead.ref]?.name || '');
    const bc = cardBaseName(cand.tuple?.[1] || details?.[cand.ref]?.name || '');
    if (!b0 || !bc) return Boolean(details?.[lead.ref]?.variant_siblings?.includes(cand.ref));
    if (b0 !== bc) return false;
    const isPat = !!patternNameOf(cand.tuple?.[1], details?.[cand.ref]);
    const leadIsPat = !!patternNameOf(lead.tuple?.[1], details?.[lead.ref]);
    const patLim = (isPat || leadIsPat) && Number.isFinite(patternLimit) ? patternLimit : (isPat ? POKEMON_PATTERN_PAT_LIM : 2.5);
    if (Number.isFinite(lead.d) && Number.isFinite(cand.d) && cand.d - lead.d > patLim) return false;
    return true;
}

const watermarkRgbaCache = new WeakMap();

/**
 * Extract 18x20 normalized watermark map (Float32Array of length 360) from a 200x280 RGBA buffer.
 * Uses an O(1)-per-pixel sliding 7x7 histogram median filter (<1.2 ms total) + 3-pass 17x17 box DoG.
 */
export function extractWatermarkFromRgba(rgba, width = CARD_W, height = CARD_H) {
    if (!rgba || width !== CARD_W || height !== CARD_H) return null;
    const cached = watermarkRgbaCache.get(rgba);
    if (cached) return cached;
    const gray = new Uint8Array(BOX_W * BOX_H);
    for (let y = 0; y < BOX_H; y++) {
        const srcRow = (BOX_Y0 + y) * CARD_W + BOX_X0;
        const dstRow = y * BOX_W;
        for (let x = 0; x < BOX_W; x++) {
            const i = (srcRow + x) * 4;
            gray[dstRow + x] = Math.min(255, Math.max(0, Math.round(
                0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2]
            )));
        }
    }

    // Exact 7x7 median filter via sliding 256-bin histogram with border replicate on 100x90
    const med = new Float32Array(BOX_W * BOX_H);
    const hist = new Uint8Array(256);
    for (let y = 0; y < BOX_H; y++) {
        hist.fill(0);
        const y0 = y > 2 ? y - 3 : 0, y1 = y > 1 ? y - 2 : 0, y2 = y > 0 ? y - 1 : 0, y3 = y;
        const y4 = y < BOX_H - 1 ? y + 1 : BOX_H - 1, y5 = y < BOX_H - 2 ? y + 2 : BOX_H - 1, y6 = y < BOX_H - 3 ? y + 3 : BOX_H - 1;
        const r0 = y0 * BOX_W, r1 = y1 * BOX_W, r2 = y2 * BOX_W, r3 = y3 * BOX_W, r4 = y4 * BOX_W, r5 = y5 * BOX_W, r6 = y6 * BOX_W;
        for (let dx = -3; dx <= 3; dx++) {
            const xx = dx < 0 ? 0 : dx;
            hist[gray[r0 + xx]]++; hist[gray[r1 + xx]]++; hist[gray[r2 + xx]]++; hist[gray[r3 + xx]]++;
            hist[gray[r4 + xx]]++; hist[gray[r5 + xx]]++; hist[gray[r6 + xx]]++;
        }
        for (let x = 0; x < BOX_W; x++) {
            let acc = 0, m = 0;
            while (acc < 25) acc += hist[m++];
            med[r3 + x] = m - 1;
            if (x + 1 < BOX_W) {
                const xl = x - 3 < 0 ? 0 : x - 3;
                const xr = x + 4 >= BOX_W ? BOX_W - 1 : x + 4;
                hist[gray[r0 + xl]]--; hist[gray[r1 + xl]]--; hist[gray[r2 + xl]]--; hist[gray[r3 + xl]]--;
                hist[gray[r4 + xl]]--; hist[gray[r5 + xl]]--; hist[gray[r6 + xl]]--;
                hist[gray[r0 + xr]]++; hist[gray[r1 + xr]]++; hist[gray[r2 + xr]]++; hist[gray[r3 + xr]]++;
                hist[gray[r4 + xr]]++; hist[gray[r5 + xr]]++; hist[gray[r6 + xr]]++;
            }
        }
    }

    // 3-pass separable 17x17 box blur with border replicate
    let bg = new Float32Array(med);
    const tmp = new Float32Array(BOX_W * BOX_H);
    for (let pass = 0; pass < 3; pass++) {
        for (let y = 0; y < BOX_H; y++) {
            const rOff = y * BOX_W;
            for (let x = 0; x < BOX_W; x++) {
                let s = 0;
                for (let dx = -8; dx <= 8; dx++) {
                    const xx = x + dx < 0 ? 0 : (x + dx >= BOX_W ? BOX_W - 1 : x + dx);
                    s += bg[rOff + xx];
                }
                tmp[rOff + x] = s / 17;
            }
        }
        for (let y = 0; y < BOX_H; y++) {
            const rOff = y * BOX_W;
            for (let x = 0; x < BOX_W; x++) {
                let s = 0;
                for (let dy = -8; dy <= 8; dy++) {
                    const yy = y + dy < 0 ? 0 : (y + dy >= BOX_H ? BOX_H - 1 : y + dy);
                    s += tmp[yy * BOX_W + x];
                }
                bg[rOff + x] = s / 17;
            }
        }
    }

    // Downsample 100x90 (med - bg) into 18x20 grid (exact 5x5 cells)
    const raw = new Float32Array(GRID_R * GRID_C);
    for (let gr = 0; gr < GRID_R; gr++) {
        for (let gc = 0; gc < GRID_C; gc++) {
            let sum = 0;
            for (let dy = 0; dy < CELL; dy++) {
                const rOff = (gr * CELL + dy) * BOX_W + gc * CELL;
                for (let dx = 0; dx < CELL; dx++) {
                    const idx = rOff + dx;
                    sum += med[idx] - bg[idx];
                }
            }
            raw[gr * GRID_C + gc] = sum / 25;
        }
    }
    const out = { raw, norm: normalizeWm(raw) };
    watermarkRgbaCache.set(rgba, out);
    return out;
}

export function normalizeWm(arr) {
    const n = arr.length;
    let sum = 0;
    for (let i = 0; i < n; i++) sum += arr[i];
    const mean = sum / n;
    let sq = 0;
    for (let i = 0; i < n; i++) sq += (arr[i] - mean) ** 2;
    const std = Math.sqrt(sq / n) || 1;
    const out = new Float32Array(n);
    for (let i = 0; i < n; i++) out[i] = (arr[i] - mean) / std;
    return out;
}

export function subtractPlainWm(wm, plainWm, weight = 0.5) {
    if (!wm || !plainWm) return wm;
    const raw = new Float32Array(wm.length);
    for (let i = 0; i < wm.length; i++) raw[i] = wm[i] - weight * plainWm[i];
    return normalizeWm(raw);
}

/** Max correlation over (-1..1, -1..1) shifts on the 18x20 grid. */
export function corrShift(wq, wr) {
    if (!wq || !wr) return -1;
    let best = -Infinity;
    for (let dy = -1; dy <= 1; dy++) {
        for (let dx = -1; dx <= 1; dx++) {
            let sum = 0;
            for (let r = 0; r < GRID_R; r++) {
                const rr = (r - dy + GRID_R) % GRID_R;
                const rOffQ = rr * GRID_C;
                const rOffR = r * GRID_C;
                for (let c = 0; c < GRID_C; c++) {
                    const cc = (c - dx + GRID_C) % GRID_C;
                    sum += wq[rOffQ + cc] * wr[rOffR + c];
                }
            }
            const corr = sum / (GRID_R * GRID_C);
            if (corr > best) best = corr;
        }
    }
    return best;
}

const refWmCache = new Map();
let cachedWmStore;

async function getRefWm(ref, src) {
    if (!ref || !src) return null;
    if (cachedWmStore !== globalThis.nspNativeRefStore) {
        cachedWmStore = globalThis.nspNativeRefStore;
        refWmCache.clear();
    }
    if (!refWmCache.has(ref)) {
        if (refWmCache.size > 128) refWmCache.delete(refWmCache.keys().next().value);
        let raw;
        try { raw = cachedWmStore?.watermark?.(src); } catch { /* ordinary extraction below */ }
        refWmCache.set(ref, raw?.length === GRID_R * GRID_C
            ? { raw, norm: normalizeWm(raw) }
            : loadRgba200(src).then((rgba) => (rgba ? extractWatermarkFromRgba(rgba) : null)).catch(() => null));
    }
    return await refWmCache.get(ref);
}

function stdDiffWm(a, b) {
    if (!a || !b || a.length !== b.length) return 0;
    let mean = 0;
    for (let k = 0; k < a.length; k++) mean += a[k] - b[k];
    mean /= a.length;
    let sq = 0;
    for (let k = 0; k < a.length; k++) sq += (a[k] - b[k] - mean) ** 2;
    return Math.sqrt(sq / a.length);
}

/** Map printed pattern names onto AH_PROTOS keys (`Poke Ball Pattern` → `Poke Ball`). */
function ahProtoFor(pat, ctype = '') {
    if (!pat) return null;
    const alias = {
        'Poke Ball Pattern': 'Poke Ball',
        'Friend Ball Pattern': 'Friend Ball',
        'Love Ball Pattern': 'Love Ball',
        'Quick Ball Pattern': 'Quick Ball',
        'Dusk Ball Pattern': 'Dusk Ball',
        'Team Rocket Pattern': 'Team Rocket',
        'Energy Symbol Pattern': 'Energy Symbol',
        'Master Ball Pattern': 'Master Ball',
    };
    const key = alias[pat] || pat;
    if ((pat === 'Energy Symbol Pattern' || key === 'Energy Symbol') && ctype && AH_PROTOS[`Energy Symbol Pattern:${ctype}`]) {
        return AH_PROTOS[`Energy Symbol Pattern:${ctype}`];
    }
    return AH_PROTOS[key] || AH_PROTOS[pat] || null;
}

function wmTrace(reason, extra) {
    if (typeof globalThis.nspPokeTrace === 'function') globalThis.nspPokeTrace({ kind: 'wm', reason, ...extra });
}

/** Same set and same collector number. Both fields must be present. The lead matches itself. */
function sameSetAndNumber(lead, cand, details) {
    if (lead?.ref && lead.ref === cand?.ref) return true;
    const leadNum = candNumber(lead, details);
    const n = candNumber(cand, details);
    if (!leadNum || !n || !numbersMatch(n, leadNum)) return false;
    const leadAbbr = String(details?.[lead?.ref]?.group_abbr || lead?.tuple?.[3] || '');
    const abbr = String(details?.[cand?.ref]?.group_abbr || cand?.tuple?.[3] || '');
    const leadGroup = candGroup(lead, details);
    const group = candGroup(cand, details);
    if (leadAbbr && abbr && leadAbbr.toUpperCase() !== abbr.toUpperCase()) return false;
    if (leadGroup && group && leadGroup !== group) return false;
    return !!((leadAbbr && abbr) || (leadGroup && group));
}

/** Same-card variant family around cands[0]: {lead, famAnchor, anchorDetail, leadPat, sibSet, famCands, patCands} or null. */
function watermarkFamily(cands, details, trace = true, familyOpts = null) {
    const lead = cands[0];
    const patternLimit = Number.isFinite(familyOpts?.patLim) ? familyOpts.patLim : null;
    const strictSetNumber = !!familyOpts?.requireSameSetNumber;
    const inFamily = (c) => sameLeadCard(lead, c, details, patternLimit)
        && (!strictSetNumber || sameSetAndNumber(lead, c, details));
    const famAnchor = cands.find((c) => sameLeadCard(lead, c, details) && (details[c?.ref]?.variant_siblings?.length || 0) >= 2) || lead;
    const anchorDetail = details[famAnchor?.ref];
    const leadPat = patternNameOf(lead?.tuple?.[1], details[lead?.ref]);
    let sibSet = new Set(anchorDetail?.variant_siblings || []);
    let famCands;
    if (sibSet.size >= 2) {
        famCands = cands.filter((c) => sibSet.has(c?.ref) && inFamily(c));
    } else {
        // Catalogs without variant_siblings (e.g. Pokemon Japan SV2a) still place pattern siblings
        // in cands with matching base name and collector number.
        const leadNum = candNumber(lead, details);
        const leadSet = candGroup(lead, details);
        famCands = cands.filter((c) => inFamily(c)
            && (strictSetNumber
                || ((!leadNum || !candNumber(c, details) || numbersMatch(candNumber(c, details), leadNum))
                    && (!leadSet || !candGroup(c, details) || candGroup(c, details) === leadSet))));
        if (famCands.length < 2) {
            if (trace) wmTrace('sib<2', { sib: sibSet.size, anchor: famAnchor?.ref, lead: lead?.ref });
            return null;
        }
        sibSet = new Set(famCands.map((c) => c.ref));
    }
    const patCands = famCands.filter((c) => patternNameOf(c?.tuple?.[1], details[c?.ref]));
    if (!patCands.length) {
        if (trace) wmTrace('no-pat', { fam: famCands.map((c) => c.ref), sib: [...sibSet].slice(0, 8) });
        return null;
    }
    return { lead, famAnchor, anchorDetail, leadPat, sibSet, famCands, patCands };
}

function familyAbbr(fam) {
    return String(fam.anchorDetail?.group_abbr || fam.famAnchor?.tuple?.[3] || '').toUpperCase();
}

/**
 * Plain-subtracted query watermark and per-pattern scores for a family.
 * With `pill`: Black Bolt / White Flare pattern cards tile small balls over the whole text box, so the
 * Ascended Heroes giant-ball prototypes describe a different print and do not score them. The legacy
 * (pill-less) decision keeps its tuned prototype fallback.
 */
function watermarkEvidence(qWm, fam, details, realRefWms, { pill = false } = {}) {
    const { famCands, patCands, famAnchor, anchorDetail } = fam;
    const plainCand = famCands.find((c) => !patternNameOf(c?.tuple?.[1], details[c?.ref]) && realRefWms.has(c.ref))
        || famCands.find((c) => !patternNameOf(c?.tuple?.[1], details[c?.ref]));
    const plainWm = plainCand ? realRefWms.get(plainCand.ref) : null;
    const plainRawStd = plainWm?.raw ? stdDiffWm(plainWm.raw, new Float32Array(plainWm.raw.length)) : 0;
    const wp = plainWm?.norm && plainRawStd >= 2.0 ? plainWm.norm : null;
    const wq = wp ? subtractPlainWm(qWm.norm, wp, 0.5) : qWm.norm;
    const plainScore = wp ? corrShift(qWm.norm, wp) : -1;

    // Verify that when >=2 real-image pattern refs exist, they actually have distinct watermarks (std >= 6.0)
    const realPatWms = patCands.map((c) => realRefWms.get(c.ref)?.raw).filter(Boolean);
    let lowPatStd = false;
    if (realPatWms.length >= 2) {
        let maxStd = 0;
        for (let i = 0; i < realPatWms.length; i++) {
            for (let j = i + 1; j < realPatWms.length; j++) {
                const std = stdDiffWm(realPatWms[i], realPatWms[j]);
                if (std > maxStd) maxStd = std;
            }
        }
        if (maxStd < 6.0) {
            lowPatStd = true;
        }
    }

    const setGroup = String(anchorDetail?.group_name || famAnchor?.tuple?.[4] || '');
    const isAscendedHeroes = /ascended heroes/i.test(setGroup)
        || patCands.some((c) => /^(?:Energy Symbol Pattern|Friend Ball|Love Ball|Quick Ball|Dusk Ball|Team Rocket)$/i.test(patternNameOf(c?.tuple?.[1], details[c?.ref])));
    const tiledBalls = pill && !isAscendedHeroes && (BW_ABBR.has(familyAbbr(fam)) || /black bolt|white flare/i.test(setGroup));

    // Prismatic Evolutions keeps both Poke Ball Pattern and Master Ball Pattern in the pool.
    // Those two catalog text boxes can sit within std < 6 of each other even though each differs
    // from the plain card by std > 11. Score them with AH_PROTOS plus the plain-subtracted
    // reference instead of aborting. A missing catalog JPEG (image_count === 0 or a 404 that
    // never landed in realRefWms) falls back to AH_PROTOS even when lowPatStd is false.
    const scores = new Map();
    for (const c of patCands) {
        const d = details[c.ref];
        const pat = patternNameOf(c?.tuple?.[1], d);
        const cAbbr = String(d?.group_abbr || c?.tuple?.[3] || '');
        // Japanese 151 only. English Prismatic keeps the 9.8 bar and the AH_PROTOS blend.
        const sv2aBall = /^SV2a$/i.test(cAbbr) && /^(?:Master Ball|Poke Ball)(?: Pattern)?$/i.test(pat);
        let sc = -Infinity;
        const loaded = realRefWms.get(c.ref);
        const imgCount = Number(d?.image_count);
        const hasLoaded = !!(loaded?.norm) && imgCount !== 0;
        let refSc = -Infinity;
        if (hasLoaded) {
            const patWm = loaded;
            const vsPlainStd = plainWm?.raw && plainRawStd >= 2.0 ? stdDiffWm(patWm.raw, plainWm.raw) : 15.0;
            const residual = wp ? subtractPlainWm(patWm.norm, wp, 0.5) : patWm.norm;
            if (sv2aBall && vsPlainStd >= SV2A_VS_PLAIN_MIN) {
                refSc = corrShift(wq, residual);
                sc = refSc;
            } else if (!sv2aBall && !lowPatStd && vsPlainStd >= 9.8) {
                // Catalog text box actually differs from the plain card.
                refSc = corrShift(wq, residual);
                sc = refSc;
            } else if (!sv2aBall && lowPatStd && vsPlainStd > 11) {
                refSc = corrShift(wq, residual);
            }
        }
        const missingRef = !loaded?.norm || imgCount === 0;
        if (!sv2aBall && (isAscendedHeroes || missingRef || lowPatStd) && pat && !tiledBalls) {
            const ctype = d?.card_type || anchorDetail?.card_type || '';
            const proto = ahProtoFor(pat, ctype);
            if (proto) {
                const pSc = corrShift(wq, proto);
                if (lowPatStd && !isAscendedHeroes) {
                    sc = Number.isFinite(refSc) && refSc > -Infinity ? (0.65 * pSc + 0.35 * refSc) : pSc;
                } else if (pSc > sc) {
                    sc = pSc;
                }
            } else if (lowPatStd && !isAscendedHeroes && Number.isFinite(refSc) && refSc > -Infinity) {
                sc = refSc;
            }
        }
        if (Number.isFinite(sc)) scores.set(c.ref, sc);
    }
    let bestRef = null;
    let bestPatScore = -Infinity;
    for (const c of patCands) {
        const sc = scores.get(c.ref) ?? -Infinity;
        if (sc > bestPatScore) {
            bestPatScore = sc;
            bestRef = c.ref;
        }
    }
    return { plainCand, plainWm, plainRawStd, wp, wq, plainScore, lowPatStd, isAscendedHeroes, scores, bestRef, bestPatScore };
}

/**
 * Pure Stage 3 watermark decision given extracted query watermark `qWm`, candidate list `cands`,
 * `details`, and `realRefWms` (`Map<ref, {raw, norm}>`).
 */
export function decidePokemonWatermarkFromFeatures(qWm, cands, details, realRefWms) {
    if (!qWm || !Array.isArray(cands) || cands.length < 2 || !details) {
        wmTrace('no-input', { q: !!qWm, n: cands?.length || 0 });
        return null;
    }
    const fam = watermarkFamily(cands, details);
    if (!fam) return null;
    return legacyWatermarkDecision(fam, watermarkEvidence(qWm, fam, details, realRefWms), details);
}

function legacyWatermarkDecision(fam, ev, details) {
    const { lead, leadPat, sibSet, patCands } = fam;
    const { plainCand, plainRawStd, plainScore, lowPatStd, scores, bestRef, bestPatScore } = ev;
    if (!scores.size) {
        if (leadPat && plainCand) {
            const leadD = Number(lead?.d);
            const plainD = Number(plainCand?.d);
            if (plainScore >= 0.35 || (Number.isFinite(leadD) && Number.isFinite(plainD) && plainD <= leadD + 0.5)) {
                wmTrace('empty-scores-plain', { plain: plainCand.ref, plainScore, leadPat });
                return plainCand.ref;
            }
        }
        wmTrace('empty-scores', { leadPat, plainScore, lowPatStd, pats: patCands.map((c) => patternNameOf(c?.tuple?.[1], details[c?.ref])) });
        return null;
    }

    if (leadPat) {
        // When a pattern card currently leads cands[0], demote to the plain sibling if the card has no watermark
        if (leadPat && plainCand) {
            const plainDominates = plainScore >= 0.45 && (bestPatScore - plainScore) <= -0.20;
            const flatPlainNoWm = plainRawStd < 2.0 && bestPatScore < 0.25;
            const betterPlainHashNoWm = bestPatScore < 0.25 && Number.isFinite(plainCand.d) && Number.isFinite(lead.d) && plainCand.d <= lead.d - 0.5;
            if (plainDominates || flatPlainNoWm || betterPlainHashNoWm) {
                wmTrace('demote-plain', { ref: plainCand.ref, plainScore, bestPatScore, plainDominates, flatPlainNoWm, betterPlainHashNoWm });
                return plainCand.ref;
            }
        }
        if (bestRef && bestRef !== lead.ref && bestPatScore >= 0.30) {
            wmTrace('swap-pat', { ref: bestRef, bestPatScore, plainScore, leadPat });
            return bestRef;
        }
        wmTrace('keep-pat-lead', { ref: bestRef, bestPatScore, plainScore, lead: lead.ref, leadPat });
        // A weak pattern read with no plain score to compare is not a confirmation. Later stages still decide.
        if (bestRef === lead.ref && plainScore <= -1 && bestPatScore < 0.45) return null;
        return bestRef;
    }

    // When a plain card leads cands[0], only promote to a pattern sibling when the residual watermark is strong
    const minPat = sibSet.has(lead.ref) ? 0.325 : 0.45;
    const minDiff = sibSet.has(lead.ref) ? -0.15 : 0.05;
    if (bestPatScore >= minPat && (plainScore < 0 || (bestPatScore - plainScore) >= minDiff)) {
        wmTrace('promote-pat', { ref: bestRef, bestPatScore, plainScore, minPat, minDiff });
        return bestRef;
    }
    wmTrace('plain-holds', { bestRef, bestPatScore, plainScore, minPat, minDiff, lead: lead.ref, scores: [...scores.entries()] });
    return null;
}

// ---------------------------------------------------------------- set-code pill + parallel foil
// A white SV / ME set-code pill means a parallel foil: Reverse Holofoil on the base product, or a
// pattern product. A black pill means the base product's Normal / Holofoil. Prismatic Evolutions,
// Black Bolt and White Flare sell the Poke Ball / Master Ball patterns as separate products, so a
// white pill there still has to tell the type-symbol starburst Reverse Holo from a tiled pattern:
// sRH = correlation of the plain-subtracted text box with the set's mean starburst residual.
// Bands per capture source (offline, leave-one-out over committed scans):
//   PRE file  RH min 0.265, Poke Ball max 0.260     live  RH min 0.131, Poke Ball max 0.112
//   BW  file  RH 0.246, 0.298..  Poke Ball ..0.205, 0.272, 0.278     live  RH 0.066..   Poke Ball ..0.104
// Below `lo` is a pattern, from `hi` up the base Reverse Holo; in between a watermark pattern pick
// stands, else the base Reverse Holo (a white pill is never the Normal / Holofoil printing).
export const PILL_RH_BANDS = {
    PRE: { file: { lo: 0.25, hi: 0.25 }, live: { lo: 0.12, hi: 0.20 } },
    BW: { file: { lo: 0.28, hi: 0.30 }, live: { lo: 0.06, hi: 0.20 } },
};
// PRE Ancient / Future / Special Energy Reverse Holo is a speckled sheen with no starburst. Against the
// plain catalog text box those scans score 0.01..0.41; the Poke Ball pattern ones 0.69..0.96, or have
// no plain render to compare (plainScore -1).
export const PRE_SPECIAL_PLAIN_MAX = 0.60;
// Black Bolt / White Flare specials: the plain score does not separate them. Only a strong match to a
// real pattern catalog render moves off the base Reverse Holo.
export const BW_SPECIAL_PAT_MIN = 0.45;
// Ascended Heroes base products of Pokemon #001-179 sell only Normal or Holofoil: their parallel foils
// are the Energy Symbol / Ball pattern products. Bound is ASC_PATTERN_MAX_NO.

/** White-pill ASC #001-179 family: patLim 6.0, same set and same collector number. Null for every other case. */
function ascWhiteFamilyOpts(cands, details, polarity) {
    if (polarity !== 'white') return null;
    const lead = cands?.[0];
    if (!lead || !details) return null;
    const abbr = String(details[lead.ref]?.group_abbr || lead.tuple?.[3] || '').toUpperCase();
    if (abbr !== 'ASC') return null;
    const no = collectorNo(details[lead.ref]?.number || lead.tuple?.[2] || '');
    if (!(no >= 1 && no <= ASC_PATTERN_MAX_NO)) return null;
    return { patLim: ASC_WHITE_PAT_LIM, requireSameSetNumber: true };
}

function pillFamily(cands, details, polarity) {
    const ascWide = ascWhiteFamilyOpts(cands, details, polarity);
    const wide = ascWide ? watermarkFamily(cands, details, false, ascWide) : null;
    if (wide && familyAbbr(wide) === 'ASC') return wide;
    if (polarity === 'white') {
        const lead = cands?.[0];
        const abbr = String(details?.[lead?.ref]?.group_abbr || lead?.tuple?.[3] || '').toUpperCase();
        if (abbr === 'PRE' || BW_ABBR.has(abbr)) {
            const bwPre = watermarkFamily(cands, details, false, { patLim: PILL_WHITE_PAT_LIM, requireSameSetNumber: true });
            if (bwPre && (familyAbbr(bwPre) === 'PRE' || BW_ABBR.has(familyAbbr(bwPre)))) return bwPre;
        }
    }
    const wf = watermarkFamily(cands, details, false);
    if (wf) return wf;
    // Cross-set plain lead (e.g. TWM/SFA/PAR/TEF/ASC Trainer) next to a PRE Poké Ball Pattern sibling
    // when variant_siblings on the lead is absent: construct the PRE family around the PRE siblings in cands.
    if (polarity === 'white' && Array.isArray(cands) && cands.length >= 2) {
        const lead = cands[0];
        const leadBase = cardBaseName(candName(lead, details));
        const leadD = Number(lead?.d);
        if (leadBase) {
            const preCands = cands.filter((c) => {
                if (!c?.ref) return false;
                const a = String(details?.[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase();
                if (a !== 'PRE') return false;
                if (cardBaseName(candName(c, details)) !== leadBase) return false;
                const cd = Number(c.d);
                return !(Number.isFinite(leadD) && Number.isFinite(cd) && cd - leadD > 2.5);
            });
            const prePat = preCands.filter((c) => patternNameOf(c?.tuple?.[1], details[c?.ref]));
            if (prePat.length) {
                const famAnchor = preCands.find((c) => !patternNameOf(c?.tuple?.[1], details[c?.ref])) || prePat[0];
                const anchorDetail = details[famAnchor.ref];
                const sibSet = new Set(preCands.map((c) => c.ref));
                return { lead, famAnchor, anchorDetail, leadPat: '', sibSet, famCands: preCands, patCands: prePat };
            }
        }
    }
    return null;
}

/** Synchronous check: does this candidate list contain a pill-splittable PRE/BLK/WHT/ASC watermark family? */
export function hasPokemonPillFamily(cands, details) {
    if (!Array.isArray(cands) || cands.length < 2 || !details) return false;
    return Boolean(pillFamily(cands, details, 'black') || pillFamily(cands, details, 'white'));
}

/**
 * White-pill ASC pattern pick. Gap <= FAR_D keeps the zero-margin argmax.
 * A winner past FAR_D is kept only when it leads the next pattern by ASC_WHITE_SCORE_MARGIN
 * and sits inside ASC_WHITE_PAT_LIM. Otherwise the pre-widen argmax (gap <= 3.5) stands
 * when that card is still inside FAR_D.
 */
function ascWhitePatternPick(fam, ev) {
    const leadD = Number(fam.lead?.d);
    const ranked = [];
    for (const c of fam.patCands) {
        const sc = ev.scores.get(c.ref);
        if (!Number.isFinite(sc)) continue;
        const d = Number(c?.d);
        const gap = Number.isFinite(leadD) && Number.isFinite(d) ? d - leadD : 0;
        ranked.push({ ref: c.ref, sc, gap });
    }
    ranked.sort((a, b) => (b.sc - a.sc) || (a.gap - b.gap));
    if (!ranked.length) return fam.leadPat ? { ref: fam.lead.ref, dGap: 0, scoreMargin: null } : null;
    const best = ranked[0];
    const second = ranked[1];
    const scoreMargin = second ? best.sc - second.sc : null;
    if (!(best.gap > ASC_WHITE_NEAR_D)) return { ref: best.ref, dGap: best.gap, scoreMargin };
    const clear = scoreMargin === null || scoreMargin >= ASC_WHITE_SCORE_MARGIN;
    // Do not promote an ASC pattern far behind the plain hash (> 2.5 bits) on weak text-box noise (sc < 0.35).
    if (clear && best.gap <= ASC_WHITE_PAT_LIM && (best.gap <= 2.5 || best.sc >= 0.35)) {
        return { ref: best.ref, dGap: best.gap, scoreMargin };
    }
    const oldBest = ranked.find((r) => r.gap <= POKEMON_PATTERN_PAT_LIM);
    if (oldBest && !(oldBest.gap > ASC_WHITE_NEAR_D)) {
        return { ref: oldBest.ref, dGap: oldBest.gap, scoreMargin: null };
    }
    return null;
}

function negateProto(arr) {
    if (!arr) return null;
    const out = new Float32Array(arr.length);
    for (let i = 0; i < arr.length; i++) out[i] = -arr[i];
    return out;
}

const NEG_PRE_RH_PROTO = negateProto(PRE_RH_PROTO);
const PB_PROTO = AH_PROTOS['Poke Ball'] || null;
const NEG_PB_PROTO = negateProto(PB_PROTO);

// Left-right symmetrized 8x9 half-templates (rows dy=-16..-2 step 2, cols dx=-16..0 step 2)
// of the oriented 35x35 stacked big-ball patch for BLK/WHT Poke Ball vs Master Ball discrimination.
const BW_PB_UPPER_HALF = [
    [-3, -3, -2, -2, -1, 0, 0, 2, 2],
    [-3, -2, -2, 0, 1, 2, 3, 4, 3],
    [-2, -1, 0, 2, 3, 6, 6, 6, 6],
    [-1, 1, 2, 5, 6, 7, 6, 5, 5],
    [0, 3, 4, 5, 6, 6, 5, 5, 4],
    [0, 1, 2, 3, 5, 4, 4, 2, 1],
    [1, 2, 3, 4, 4, 4, 3, 1, 0],
    [0, 0, 1, 1, 1, 2, 3, 2, -1],
];
const BW_MB_UPPER_HALF = [
    [-2, -1, -1, -1, -1, -1, -1, 0, 0],
    [-1, 0, 1, 1, 1, 1, 1, 1, 1],
    [0, 2, 2, 2, 2, 2, 2, 2, 2],
    [0, 2, 3, 4, 4, 3, 4, 3, 3],
    [2, 4, 3, 4, 4, 4, 3, 3, 2],
    [1, 3, 4, 4, 3, 3, 3, 3, 3],
    [2, 3, 4, 4, 4, 4, 3, 2, 1],
    [2, 3, 3, 3, 2, 2, 2, 1, 0],
];

function expandSymHalf8x17(half) {
    const out = new Float32Array(8 * 17);
    for (let r = 0; r < 8; r++) {
        for (let c = 0; c < 9; c++) {
            const v = half[r][c];
            out[r * 17 + c] = v;
            out[r * 17 + (16 - c)] = v;
        }
    }
    return out;
}

const BW_PB_UPPER_TPL = expandSymHalf8x17(BW_PB_UPPER_HALF);
const BW_MB_UPPER_TPL = expandSymHalf8x17(BW_MB_UPPER_HALF);

// Cached geometric big+small Poke Ball unit-cell kernels for periods P in {40, 41, 42} (at 2x downsample).
const TILED_BALL_KERNELS = new Map();
function tiledBallKernel(P) {
    let entry = TILED_BALL_KERNELS.get(P);
    if (entry) return entry;
    const hP = P >> 1;
    const K = new Float32Array(P * P);
    let km = 0;
    for (let y = 0; y < P; y++) {
        for (let x = 0; x < P; x++) {
            let v = 0;
            const r1 = Math.hypot(Math.min(x, P - x), Math.min(y, P - y));
            if (r1 >= 6.0 && r1 <= 8.2) v += 1.0;
            else if (r1 >= 1.2 && r1 <= 2.8) v += 0.9;
            else if (r1 >= 3.2 && r1 <= 5.5) v -= 0.7;
            const r2 = Math.hypot(Math.min(x, P - x), Math.abs(y - hP));
            if (r2 >= 3.2 && r2 <= 5.0) v += 0.8;
            else if (r2 <= 2.2) v -= 0.4;
            const r3 = Math.hypot(Math.abs(x - hP), Math.min(y, P - y));
            if (r3 >= 3.2 && r3 <= 5.0) v += 0.8;
            else if (r3 <= 2.2) v -= 0.4;
            K[y * P + x] = v;
            km += v;
        }
    }
    km /= P * P;
    let kSq = 0;
    for (let i = 0; i < P * P; i++) {
        K[i] -= km;
        kSq += K[i] * K[i];
    }
    entry = { K, kSq };
    TILED_BALL_KERNELS.set(P, entry);
    return entry;
}

/**
 * Phase-invariant periodic 2D tiled Poke Ball lattice score (SV2a 151 & EN BLK/WHT).
 * Downsamples text box (x=14..186, y=144..234) 2x to 86x45, gain-subtracts the aligned plain
 * catalog render with edge-gradient text masking, high-pass filters (13x13 box), phase-folds
 * modulo P in {40, 41, 42} with checkerboard (P/2, P/2) superposition, and correlates against
 * the geometric big+small Poke Ball unit-cell kernel.
 */
export function tiledBallScore200(scanRgba, plainRgba = null) {
    if (!scanRgba || scanRgba.length < CARD_W * CARD_H * 4) return 0;
    const x0 = 14, y0 = 144, w = 172, h = 90, w2 = w >> 1, h2 = h >> 1, n = w2 * h2;
    const sSurf = toWorkSurface(scanRgba, CARD_W, CARD_H);
    const al = plainRgba && plainRgba.length >= CARD_W * CARD_H * 4
        ? alignReference(sSurf, toWorkSurface(plainRgba, CARD_W, CARD_H))
        : null;
    const sL = new Float32Array(n);
    const rL = al ? new Float32Array(n) : null;
    const wt = new Float32Array(n).fill(1);
    for (let y = 0; y < h2; y++) {
        const sy = y0 + y * 2;
        for (let x = 0; x < w2; x++) {
            const sx = x0 + x * 2;
            const i00 = sy * CARD_W + sx;
            sL[y * w2 + x] = 0.25 * (sSurf.L[i00] + sSurf.L[i00 + 1] + sSurf.L[i00 + CARD_W] + sSurf.L[i00 + CARD_W + 1]);
            if (al) {
                rL[y * w2 + x] = 0.25 * (al.L[i00] + al.L[i00 + 1] + al.L[i00 + CARD_W] + al.L[i00 + CARD_W + 1]);
                if (x > 0 && x < w2 - 1 && y > 0 && y < h2 - 1) {
                    const gx = al.L[i00 + 2] - al.L[i00 - 2];
                    const gy = al.L[i00 + 2 * CARD_W] - al.L[i00 - 2 * CARD_W];
                    if (gx * gx + gy * gy > 18 * 18) wt[y * w2 + x] = 0;
                }
            }
        }
    }
    let sM = 0, rM = 0, wS = 0;
    for (let k = 0; k < n; k++) { sM += wt[k] * sL[k]; if (rL) rM += wt[k] * rL[k]; wS += wt[k]; }
    sM /= wS || 1;
    rM /= wS || 1;
    let sr = 0, rr = 0;
    if (rL) {
        for (let k = 0; k < n; k++) {
            sr += wt[k] * (sL[k] - sM) * (rL[k] - rM);
            rr += wt[k] * (rL[k] - rM) * (rL[k] - rM);
        }
    }
    const gain = rr > 1 ? Math.max(0, Math.min(2.0, sr / rr)) : 0;
    const res = new Float32Array(n);
    for (let k = 0; k < n; k++) res[k] = (sL[k] - sM) - (rL ? gain * (rL[k] - rM) : 0);

    const tmp = new Float32Array(n);
    const bg = new Float32Array(n);
    for (let y = 0; y < h2; y++) {
        const row = y * w2;
        for (let x = 0; x < w2; x++) {
            let s = 0, c = 0;
            for (let d = -6; d <= 6; d++) {
                const xx = x + d;
                if (xx >= 0 && xx < w2) { s += res[row + xx]; c++; }
            }
            tmp[row + x] = s / c;
        }
    }
    for (let y = 0; y < h2; y++) {
        for (let x = 0; x < w2; x++) {
            let s = 0, c = 0;
            for (let d = -6; d <= 6; d++) {
                const yy = y + d;
                if (yy >= 0 && yy < h2) { s += tmp[yy * w2 + x]; c++; }
            }
            bg[y * w2 + x] = s / c;
        }
    }
    for (let k = 0; k < n; k++) res[k] = (res[k] - bg[k]) * wt[k];

    let bestCorr = 0;
    for (const P of [40, 41, 42]) {
        const hP = P >> 1;
        const F = new Float32Array(P * P);
        const C = new Float32Array(P * P);
        for (let y = 0; y < h2; y++) {
            const row = y * w2;
            const u = y % P, u2 = (y + hP) % P;
            for (let x = 0; x < w2; x++) {
                if (!wt[row + x]) continue;
                const val = res[row + x];
                const v = x % P, v2 = (x + hP) % P;
                F[u * P + v] += val; C[u * P + v] += 1;
                F[u2 * P + v2] += val; C[u2 * P + v2] += 1;
            }
        }
        let fm = 0, fc = 0;
        for (let i = 0; i < P * P; i++) if (C[i] > 0) { F[i] /= C[i]; fm += F[i]; fc++; }
        fm /= fc || 1;
        let fSq = 0;
        for (let i = 0; i < P * P; i++) if (C[i] > 0) { F[i] -= fm; fSq += F[i] * F[i]; }
        if (fSq < 1e-6) continue;
        const { K, kSq } = tiledBallKernel(P);
        const denom = Math.sqrt(fSq * kSq);
        let bS = 0, bOy = 0, bOx = 0;
        for (let oy = 0; oy < P; oy += 2) {
            for (let ox = 0; ox < P; ox += 2) {
                let dot = 0;
                for (let y = 0; y < P; y++) {
                    const fRow = ((y + oy) % P) * P, kRow = y * P;
                    for (let x = 0; x < P; x++) dot += F[fRow + ((x + ox) % P)] * K[kRow + x];
                }
                const a = Math.abs(dot) / denom;
                if (a > bS) { bS = a; bOy = oy; bOx = ox; }
            }
        }
        for (let dy = -1; dy <= 1; dy++) {
            for (let dx = -1; dx <= 1; dx++) {
                const oy = (bOy + dy + P) % P, ox = (bOx + dx + P) % P;
                let dot = 0;
                for (let y = 0; y < P; y++) {
                    const fRow = ((y + oy) % P) * P, kRow = y * P;
                    for (let x = 0; x < P; x++) dot += F[fRow + ((x + ox) % P)] * K[kRow + x];
                }
                const a = Math.abs(dot) / denom;
                if (a > bestCorr) bestCorr = a;
            }
        }
    }
    return bestCorr;
}

/**
 * Oriented stacked big-ball upper-half Master Ball vs Poke Ball discriminator for BLK/WHT.
 * Folds the text-box residual at full 200x280 resolution (P in {80, 82, 84}), aligns on the
 * asymmetric big-ball silhouette (bright upper dome vs dark lower interior + bottom arc), and
 * correlates the upper half against symmetrized Master Ball vs Poke Ball prototypes.
 */
export function bwTiledMasterBallScore200(scanRgba, plainRgba = null) {
    if (!scanRgba || scanRgba.length < CARD_W * CARD_H * 4) return null;
    const x0 = 14, y0 = 144, w = 172, h = 90, n = w * h;
    const sSurf = toWorkSurface(scanRgba, CARD_W, CARD_H);
    const al = plainRgba && plainRgba.length >= CARD_W * CARD_H * 4
        ? alignReference(sSurf, toWorkSurface(plainRgba, CARD_W, CARD_H))
        : null;
    const sL = new Float32Array(n);
    const rL = al ? new Float32Array(n) : null;
    const wt = new Float32Array(n).fill(1);
    for (let y = 0; y < h; y++) {
        const sy = y0 + y;
        for (let x = 0; x < w; x++) {
            const sx = x0 + x;
            sL[y * w + x] = sSurf.L[sy * CARD_W + sx];
            if (al) {
                rL[y * w + x] = al.L[sy * CARD_W + sx];
                if (x > 0 && x < w - 1 && y > 0 && y < h - 1) {
                    const gx = al.L[sy * CARD_W + sx + 1] - al.L[sy * CARD_W + sx - 1];
                    const gy = al.L[(sy + 1) * CARD_W + sx] - al.L[(sy - 1) * CARD_W + sx];
                    if (gx * gx + gy * gy > 15 * 15) wt[y * w + x] = 0;
                }
            }
        }
    }
    let sM = 0, rM = 0, wS = 0;
    for (let k = 0; k < n; k++) { sM += wt[k] * sL[k]; if (rL) rM += wt[k] * rL[k]; wS += wt[k]; }
    sM /= wS || 1;
    rM /= wS || 1;
    let sr = 0, rr = 0;
    if (rL) {
        for (let k = 0; k < n; k++) {
            sr += wt[k] * (sL[k] - sM) * (rL[k] - rM);
            rr += wt[k] * (rL[k] - rM) * (rL[k] - rM);
        }
    }
    const gain = rr > 1 ? Math.max(0, Math.min(2.0, sr / rr)) : 0;
    const res = new Float32Array(n);
    for (let k = 0; k < n; k++) res[k] = (sL[k] - sM) - (rL ? gain * (rL[k] - rM) : 0);

    const tmp = new Float32Array(n);
    const bg = new Float32Array(n);
    for (let y = 0; y < h; y++) {
        const row = y * w;
        for (let x = 0; x < w; x++) {
            let s = 0, c = 0;
            for (let d = -12; d <= 12; d++) {
                const xx = x + d;
                if (xx >= 0 && xx < w) { s += res[row + xx]; c++; }
            }
            tmp[row + x] = s / c;
        }
    }
    for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
            let s = 0, c = 0;
            for (let d = -12; d <= 12; d++) {
                const yy = y + d;
                if (yy >= 0 && yy < h) { s += tmp[yy * w + x]; c++; }
            }
            bg[y * w + x] = s / c;
        }
    }
    for (let k = 0; k < n; k++) res[k] = (res[k] - bg[k]) * wt[k];

    let bestSc = -1e9, bestF = null, bestP = 82, bx = 0, by = 0, bestSign = 1;
    for (const P of [80, 82, 84]) {
        const hP = P >> 1;
        const F = new Float32Array(P * P);
        const C = new Float32Array(P * P);
        for (let y = 0; y < h; y++) {
            const row = y * w;
            const u = y % P, u2 = (y + hP) % P;
            for (let x = 0; x < w; x++) {
                if (!wt[row + x]) continue;
                const val = res[row + x];
                const v = x % P, v2 = (x + hP) % P;
                F[u * P + v] += val; C[u * P + v] += 1;
                F[u2 * P + v2] += val; C[u2 * P + v2] += 1;
            }
        }
        let sq = 0, cnt = 0;
        for (let i = 0; i < P * P; i++) if (C[i] > 0) { F[i] /= C[i]; sq += F[i] * F[i]; cnt++; }
        const norm = Math.sqrt(sq / (cnt || 1)) || 1;
        for (let i = 0; i < P * P; i++) F[i] /= norm;
        for (let cy = 0; cy < P; cy += 2) {
            for (let cx = 0; cx < P; cx += 2) {
                let sc = 0;
                for (let dy = -16; dy <= 16; dy += 2) {
                    const yy = ((cy + dy + P) % P) * P;
                    for (let dx = -16; dx <= 16; dx += 2) {
                        const r = Math.hypot(dx, dy);
                        if (r > 17) continue;
                        const v = F[yy + ((cx + dx + P) % P)];
                        if (dy <= -4 && dy >= -14 && r <= 14.5 && r >= 5.5) sc += v;
                        else if (dy >= 4 && r >= 5.5 && r <= 11.0) sc -= 1.4 * v;
                        else if (dy >= 3 && r >= 12.5 && r <= 15.5) sc += v;
                        else if (r >= 2.0 && r <= 4.8) sc += v;
                        else if (Math.abs(dy) <= 1.5 && r >= 6 && r <= 13) sc -= 1.2 * v;
                    }
                }
                if (Math.abs(sc) > bestSc) {
                    bestSc = Math.abs(sc);
                    bestSign = sc >= 0 ? 1 : -1;
                    bestF = F;
                    bestP = P;
                    bx = cx;
                    by = cy;
                }
            }
        }
    }
    if (!bestF) return null;
    const P = bestP, F = bestF;
    let rBest = -1e9, rBx = bx, rBy = by;
    for (let cy = by - 2; cy <= by + 2; cy++) {
        for (let cx = bx - 2; cx <= bx + 2; cx++) {
            let sc = 0;
            for (let dy = -16; dy <= 16; dy++) {
                const yy = ((cy + dy + P) % P) * P;
                for (let dx = -16; dx <= 16; dx++) {
                    const r = Math.hypot(dx, dy);
                    if (r > 17) continue;
                    const v = F[yy + ((cx + dx + P) % P)] * bestSign;
                    if (dy <= -4 && dy >= -14 && r <= 14.5 && r >= 5.5) sc += v;
                    else if (dy >= 4 && r >= 5.5 && r <= 11.0) sc -= 1.4 * v;
                    else if (dy >= 3 && r >= 12.5 && r <= 15.5) sc += v;
                    else if (r >= 2.0 && r <= 4.8) sc += v;
                    else if (Math.abs(dy) <= 1.5 && r >= 6 && r <= 13) sc -= 1.2 * v;
                }
            }
            if (sc > rBest) { rBest = sc; rBx = (cx + P) % P; rBy = (cy + P) % P; }
        }
    }
    // Extract full 35x35 patch centered at (rBx, rBy) and subtract the full-patch mean so the
    // upper dome retains its positive contrast relative to the dark lower hollow interior.
    const S = 35, hS = 17;
    const patch = new Float32Array(S * S);
    let patchMean = 0;
    for (let dy = -hS; dy <= hS; dy++) {
        const yRow = ((rBy + dy + P) % P) * P;
        for (let dx = -hS; dx <= hS; dx++) {
            const v = F[yRow + ((rBx + dx + P) % P)] * bestSign;
            patch[(dy + hS) * S + (dx + hS)] = v;
            patchMean += v;
        }
    }
    patchMean /= S * S;
    for (let i = 0; i < S * S; i++) patch[i] -= patchMean;

    const corr8x17 = (tpl) => {
        let best = -1;
        for (let sy = -1; sy <= 1; sy++) {
            for (let sx = -1; sx <= 1; sx++) {
                let s = 0, s1 = 0, s2 = 0;
                for (let r = 0; r < 8; r++) {
                    const pr = 1 + r * 2 + sy;
                    for (let c = 0; c < 17; c++) {
                        const pc = 1 + c * 2 + sx;
                        const a = patch[pr * S + pc];
                        const b = tpl[r * 17 + c];
                        s += a * b; s1 += a * a; s2 += b * b;
                    }
                }
                const corr = s1 > 0 && s2 > 0 ? s / Math.sqrt(s1 * s2) : -1;
                if (corr > best) best = corr;
            }
        }
        return best;
    };
    const cMB = corr8x17(BW_MB_UPPER_TPL);
    const cPB = corr8x17(BW_PB_UPPER_TPL);
    return { cMB, cPB, diff: cMB - cPB };
}

/**
 * Outer-border multicolor rainbow mosaic metrics for Japanese S8b (VMAX Climax) Mirror Holofoil.
 * Real S8b Mirror Holos print rainbow pixel columns along the outer silver border (bins >= 4,
 * irid >= 0.04) whereas matte plain cards have neutral silver borders (bins <= 2, irid < 0.01).
 */
function s8bMirrorBorderMetrics200(scanRgba, plainRgba = null) {
    if (!scanRgba || scanRgba.length < CARD_W * CARD_H * 4) return null;
    let hi = 0, tot = 0, rHi = 0;
    const hueBins = new Uint32Array(6);
    for (let y = 24; y < 256; y += 2) {
        for (const [x0, x1] of [[2, 16], [184, 198]]) {
            for (let x = x0; x < x1; x += 2) {
                const o = (y * CARD_W + x) * 4;
                const r = scanRgba[o], g = scanRgba[o + 1], b = scanRgba[o + 2];
                const mx = Math.max(r, g, b), mn = Math.min(r, g, b), c = mx - mn;
                tot++;
                if (c >= 36 && mx >= 70) {
                    hi++;
                    const hh = mx === r ? ((g - b) / c + 6) % 6 : mx === g ? (b - r) / c + 2 : (r - g) / c + 4;
                    hueBins[Math.min(5, Math.floor(hh))]++;
                }
                if (plainRgba && plainRgba.length >= CARD_W * CARD_H * 4) {
                    const rmx = Math.max(plainRgba[o], plainRgba[o + 1], plainRgba[o + 2]);
                    const rmn = Math.min(plainRgba[o], plainRgba[o + 1], plainRgba[o + 2]);
                    if (rmx - rmn >= 36 && rmx >= 70) rHi++;
                }
            }
        }
    }
    let bins = 0;
    for (let i = 0; i < 6; i++) if (hueBins[i] >= 6) bins++;
    const irid = borderIridescenceFromImg({ data: scanRgba, width: CARD_W, height: CARD_H });
    return { bins, scanBFrac: hi / (tot || 1), plainBFrac: plainRgba ? rHi / (tot || 1) : 1, irid };
}

/**
 * Pill-aware variant decision for Prismatic Evolutions, Black Bolt / White Flare and Ascended Heroes
 * families. -> {ref, printing, reason} (ref may be cands[0]: confirmed) or null when the pill does not
 * settle the family (another set, no base sibling, abstaining pill). `printing` is '' when the
 * product does not offer the label.
 */
export function decidePokemonPillVariant(qWm, cands, details, realRefWms, { polarity = null, pillSB = null, pillSL = null, live = false, bodyChromaP90 = null, tiledBall = null, bwMbUpper = null } = {}) {
    if (polarity !== 'black' && polarity !== 'white') return null;
    if (!qWm || !Array.isArray(cands) || cands.length < 2 || !details) return null;
    const fam = pillFamily(cands, details, polarity);
    if (!fam) return null;
    const abbr = familyAbbr(fam);
    // The anchor can be a same-name card of another set (a TWM/SFA/PAR/TEF/ASC plain lead next to a PRE family).
    // Allow cross-set promotion ONLY into PRE on a confirmed white pill when a PRE Poke Ball sibling sits close
    // and passes strict live ball-pattern + no-starburst evidence.
    const crossSetPre = polarity === 'white' && abbr === 'PRE' && !fam.sibSet.has(fam.lead.ref);
    if (!fam.sibSet.has(fam.lead.ref) && !crossSetPre) return null;
    const rule = abbr === 'PRE' ? 'PRE' : BW_ABBR.has(abbr) ? 'BW' : abbr === 'ASC' ? 'ASC' : '';
    if (!rule) return null;
    const ev = watermarkEvidence(qWm, fam, details, realRefWms, { pill: true });
    const base = ev.plainCand;
    if (!base && !crossSetPre) return null;
    const number = base ? (details[base.ref]?.number || base.tuple?.[2] || '') : '';
    const labels = (ref) => printingLabels(ref, details, cands);
    const lead = fam.lead.ref;
    const sameRender = (a, b) => {
        const x = realRefWms.get(a)?.raw, y = realRefWms.get(b)?.raw;
        return !!(x && y) && stdDiffWm(x, y) < 0.5;
    };
    const done = (ref, printing, reason, extra = {}) => {
        // Both products show the same catalog picture: the catalog cannot confirm the move, the lead stands.
        if (ref !== lead && sameRender(ref, lead)) {
            wmTrace('pill-same-render', { ref, lead, reason });
            return null;
        }
        wmTrace(reason, { ref, printing, polarity, live, plainScore: ev.plainScore, bestPatScore: ev.bestPatScore, ...extra });
        return { ref, printing, reason };
    };
    if (crossSetPre) {
        const pokeBall = fam.patCands.find((c) => /^Poke Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], details[c?.ref])));
        if (!pokeBall) return null;
        const leadD = Number(fam.lead?.d);
        const pbD = Number(pokeBall?.d);
        if (Number.isFinite(leadD) && Number.isFinite(pbD) && pbD - leadD > 2.2) return null;
        const sRH = corrShift(ev.wq, PRE_RH_PROTO);
        const pbAbs = (PB_PROTO && NEG_PB_PROTO) ? Math.max(corrShift(ev.wq, PB_PROTO), corrShift(ev.wq, NEG_PB_PROTO)) : null;
        const negSRH = NEG_PRE_RH_PROTO ? corrShift(ev.wq, NEG_PRE_RH_PROTO) : null;
        const band = PILL_RH_BANDS.PRE[live ? 'live' : 'file'];
        if (sRH >= band.lo) return null;
        if (negSRH != null && negSRH >= band.hi) return null;
        const chromaOk = (Number.isFinite(bodyChromaP90) && bodyChromaP90 >= 22) || (pbAbs != null && pbAbs >= 0.22);
        if (!chromaOk || !(pbAbs != null && pbAbs >= 0.14)) return null;
        return done(pokeBall.ref, labels(pokeBall.ref)[0] || '', 'pre_cross_set_pokeball', { sRH, pbAbs, negSRH, bodyChromaP90 });
    }
    const asBase = (reason, extra) => done(base.ref, blackPillPrinting(labels(base.ref)), reason, extra);
    const asRH = (reason, extra) => done(base.ref, whitePillPrinting(labels(base.ref)), reason, extra);
    const asPat = (ref, reason, extra) => done(ref, labels(ref)[0] || '', reason, extra);

    if (rule === 'ASC') {
        const no = collectorNo(number);
        if (!(no >= 1 && no <= ASC_PATTERN_MAX_NO)) return null;
        if (polarity === 'black') {
            const weakBlack = Number.isFinite(pillSB) && Number.isFinite(pillSL) && pillSB <= 0.50 && pillSL <= 0.28;
            if (weakBlack && ev.bestRef && ev.bestPatScore >= 0.45 && (ev.plainScore < 0 || ev.bestPatScore - ev.plainScore >= -0.30)) {
                const pick = ascWhitePatternPick(fam, ev);
                if (pick && (pick.scoreMargin === null || pick.scoreMargin >= 0.10)) {
                    return asPat(pick.ref, 'asc_black_wm_override', { dGap: pick.dGap, scoreMargin: pick.scoreMargin, pillSB, pillSL });
                }
            }
            return asBase('asc_black_base');
        }
        // Inside FAR_D the better pattern still wins with no margin, including a plain-looking text box.
        // Past FAR_D the winner needs a best-vs-second margin so a far wrong ball is not committed.
        // Guard against cross-set reverse-holo hijacks: every SV/ME reverse holo prints a white set pill,
        // so when a different-set, different-number plain sibling (e.g. PFL/MEG/DRI) sits within 1.0 bit of
        // the ASC base hash, require real pattern watermark evidence (>= 0.35) before promoting an ASC pattern.
        const baseNameAsc = cardBaseName(details[base.ref]?.name || base.tuple?.[1] || '');
        const baseD = Number(base?.d);
        const hasCloseOtherSetPlain = Number.isFinite(baseD) && cands.some((c) => {
            if (!c || fam.sibSet.has(c.ref)) return false;
            const cAbbr = String(details[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase();
            if (!cAbbr || cAbbr === 'ASC') return false;
            const cName = details[c.ref]?.name || c.tuple?.[1] || '';
            const cNum = details[c.ref]?.number || c.tuple?.[2] || '';
            const cD = Number(c.d);
            return cardBaseName(cName) === baseNameAsc
                && cNum && number && !numbersMatch(cNum, number)
                && Number.isFinite(cD) && cD <= baseD + 1.5;
        });
        if (hasCloseOtherSetPlain && !(ev.bestPatScore >= 0.35)) {
            return done(base.ref, '', 'asc_other_set_abstain');
        }
        const pick = ascWhitePatternPick(fam, ev);
        if (pick) {
            const pickCand = fam.patCands.find((c) => c.ref === pick.ref);
            const patD = Number(pickCand?.d);
            if (ev.plainScore >= 0.65 && (ev.bestPatScore ?? -Infinity) < 0.25
                && Number.isFinite(baseD) && Number.isFinite(patD) && baseD <= patD - 1.5) {
                return asBase('asc_plain_hash_override', { dGap: pick.dGap, scoreMargin: pick.scoreMargin, baseD, patD });
            }
            return asPat(pick.ref, 'asc_white_pattern', { dGap: pick.dGap, scoreMargin: pick.scoreMargin });
        }
        return null;
    }

    if (polarity === 'black') return asBase('pill_black_base');
    const legacy = legacyWatermarkDecision(fam, ev, details) || fam.lead.ref;
    const legacyPat = patternNameOf(cands.find((c) => c.ref === legacy)?.tuple?.[1], details[legacy]) ? legacy : null;
    const pokeBall = fam.patCands.find((c) => /^Poke Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], details[c?.ref])));
    const sRH = corrShift(ev.wq, rule === 'PRE' ? PRE_RH_PROTO : BW_RH_PROTO);
    const pbAbs = (rule === 'PRE' && live && PB_PROTO && NEG_PB_PROTO)
        ? Math.max(corrShift(ev.wq, PB_PROTO), corrShift(ev.wq, NEG_PB_PROTO))
        : null;
    const negSRH = (rule === 'PRE' && live && NEG_PRE_RH_PROTO) ? corrShift(ev.wq, NEG_PRE_RH_PROTO) : null;
    const extra = { sRH, legacy };
    if (pokemonParallelSpecial(abbr, number)) {
        if (rule === 'PRE') {
            if (ev.plainScore >= PRE_SPECIAL_PLAIN_MAX || ev.plainScore < 0) {
                if (live && pbAbs != null && pbAbs < 0.14 && !(ev.bestPatScore >= 0.25)) {
                    return asRH('pre_special_rh_live_no_ball', { ...extra, pbAbs });
                }
                return pokeBall ? asPat(pokeBall.ref, 'pre_special_pattern', extra) : null;
            }
            return asRH('pre_special_rh', extra);
        }
        if (ev.bestRef && ev.bestPatScore >= BW_SPECIAL_PAT_MIN) {
            if (!(ev.plainScore >= ev.bestPatScore + 0.15 && Number.isFinite(tiledBall) && tiledBall < 0.20)) {
                return asPat(ev.bestRef, 'bw_special_pattern', extra);
            }
        }
        return asRH('bw_special_rh', { ...extra, tiledBall });
    }
    const band = PILL_RH_BANDS[rule][live ? 'live' : 'file'];
    const masterBall = fam.patCands.find((c) => /^Master Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], details[c?.ref])));
    const legacyIsMb = Boolean(legacyPat && masterBall && legacyPat === masterBall.ref);
    if (rule === 'BW' && Number.isFinite(tiledBall) && tiledBall >= 0.21 && pokeBall && !/^Master Ball/i.test(fam.leadPat)) {
        if (legacyIsMb) return asPat(legacyPat, 'pill_white_pattern', extra);
        if (!live && masterBall) {
            const mbSc = ev.scores.get(masterBall.ref) ?? -Infinity;
            const pbSc = ev.scores.get(pokeBall.ref) ?? -Infinity;
            if (!ev.lowPatStd && mbSc >= 0.30 && mbSc - pbSc >= 0.10) {
                return asPat(masterBall.ref, 'pill_white_masterball', { ...extra, mbSc, pbSc });
            }
            if (bwMbUpper && Number.isFinite(bwMbUpper.cMB) && Number.isFinite(bwMbUpper.diff)
                && bwMbUpper.cMB >= 0.60 && bwMbUpper.diff >= 0.17) {
                return asPat(masterBall.ref, 'pill_white_masterball', { ...extra, ...bwMbUpper });
            }
        }
        return asPat(pokeBall.ref, 'pill_white_pokeball', { ...extra, tiledBall });
    }
    if (sRH >= band.hi) return asRH('pill_white_rh', extra);
    if (legacyPat) return asPat(legacyPat, 'pill_white_pattern', extra);
    if (sRH < band.lo && pokeBall) {
        if (rule === 'PRE') {
            if (live) {
                if ((!Number.isFinite(bodyChromaP90) || bodyChromaP90 < 22) && !(pbAbs != null && pbAbs >= 0.22)) {
                    return asRH('pill_white_rh_live_low_chroma', { ...extra, bodyChromaP90, pbAbs });
                }
                if ((negSRH != null && negSRH >= band.hi) || (pbAbs != null && pbAbs < 0.11)) {
                    return asRH('pill_white_rh_live_no_ball', { ...extra, bodyChromaP90, pbAbs, negSRH });
                }
                if (masterBall) {
                    const mbProto = ahProtoFor('Master Ball Pattern', '');
                    const mbPr = mbProto ? corrShift(ev.wq, mbProto) : -9;
                    const mbSc = ev.scores.get(masterBall.ref) ?? -Infinity;
                    const pbSc = ev.scores.get(pokeBall.ref) ?? -Infinity;
                    if (mbPr >= 0.34 && mbSc - pbSc >= 0.14) {
                        return asPat(masterBall.ref, 'pill_white_masterball_live', { ...extra, mbPr, mbSc, pbSc });
                    }
                }
            } else if (masterBall) {
                const mbProto = ahProtoFor('Master Ball Pattern', '');
                const mbPr = mbProto ? corrShift(ev.wq, mbProto) : -9;
                const mbSc = ev.scores.get(masterBall.ref) ?? -Infinity;
                const pbSc = ev.scores.get(pokeBall.ref) ?? -Infinity;
                if (mbPr >= 0.30 && mbSc - pbSc >= 0.10) {
                    return asPat(masterBall.ref, 'pill_white_masterball', { ...extra, mbPr, mbSc, pbSc });
                }
            }
        } else if (rule === 'BW') {
            if (Number.isFinite(tiledBall) && tiledBall < 0.20) {
                return asRH(live ? 'pill_white_rh_live_no_tiled_ball' : 'pill_white_rh_no_tiled_ball', { ...extra, tiledBall });
            }
            if (masterBall) {
                const mbSc = ev.scores.get(masterBall.ref) ?? -Infinity;
                const pbSc = ev.scores.get(pokeBall.ref) ?? -Infinity;
                const minMb = live ? 0.35 : 0.30;
                const minDiff = live ? 0.14 : 0.10;
                if (!ev.lowPatStd && mbSc >= minMb && mbSc - pbSc >= minDiff) {
                    return asPat(masterBall.ref, live ? 'pill_white_masterball_live' : 'pill_white_masterball', { ...extra, mbSc, pbSc });
                }
                const minUpper = live ? 0.65 : 0.60;
                const minUpperDiff = live ? 0.20 : 0.17;
                if (bwMbUpper && Number.isFinite(bwMbUpper.cMB) && Number.isFinite(bwMbUpper.diff)
                    && bwMbUpper.cMB >= minUpper && bwMbUpper.diff >= minUpperDiff) {
                    return asPat(masterBall.ref, live ? 'pill_white_masterball_live' : 'pill_white_masterball', { ...extra, ...bwMbUpper });
                }
            }
        }
        return asPat(pokeBall.ref, 'pill_white_pokeball', extra);
    }
    return asRH('pill_white_rh_weak', extra);
}

/** Query watermark + loaded catalog watermarks of the cands[0] family, or null. */
async function watermarkInputs(row, thumb, polarity = null) {
    const cands = row?.cands;
    const details = row?.details;
    if (!Array.isArray(cands) || cands.length < 2 || !details) return null;
    const fam = pillFamily(cands, details, polarity);
    if (!fam) return null;

    let qRgba = null;
    if (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H) {
        qRgba = thumb.data;
    } else if (row.photo || row.shot) {
        qRgba = await loadRgba200(row.photo || row.shot);
    }
    const qWm = qRgba ? extractWatermarkFromRgba(qRgba) : null;
    if (!qWm) return null;

    const realRefWms = new Map();
    await Promise.all(fam.famCands.map(async (c) => {
        const d = details?.[c.ref];
        if (d && Number(d.image_count) === 0) return;
        const src = d?.image || c.tuple?.[6] || (c.ref.startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
        if (!src) return;
        const wm = await getRefWm(c.ref, src);
        if (wm) realRefWms.set(c.ref, wm);
    }));
    return { qWm, realRefWms, qRgba, fam };
}

async function loadScanRgba200(row, thumb) {
    if (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H) return thumb.data;
    if (thumb && typeof thumb.length === 'number' && thumb.length >= CARD_W * CARD_H * 4 && !thumb.data) return thumb;
    if (row?.photo || row?.shot) return await loadRgba200(row.photo || row.shot).catch(() => null);
    return null;
}

/**
 * High-precision Japanese S8b (VMAX Climax) Mirror Holofoil detector using outer-border
 * multicolor rainbow mosaic pixels (bins >= 4, irid >= 0.04, neutral plain catalog border).
 */
const JP_MIRROR_BORDER_ABBR = new Set(['S8B', 'S4A', 'SV4A']);

async function detectS8bMirrorRef(row, thumb) {
    const cands = row?.cands;
    const details = row?.details;
    if (!Array.isArray(cands) || cands.length < 2 || !details) return null;
    const lead = cands[0];
    const leadAbbr = String(details[lead?.ref]?.group_abbr || lead?.tuple?.[3] || '').toUpperCase();
    if (!JP_MIRROR_BORDER_ABBR.has(leadAbbr)) return null;
    const leadName = candName(lead, details);
    if (/\(Mirror\s+Holo(?:foil)?\)/i.test(leadName)) return null;
    const leadD = Number(lead?.d);
    if (Number.isFinite(leadD) && leadD > 10.5) return null;
    const base = cardBaseName(leadName);
    const num = candNumber(lead, details);
    const mirCand = cands.slice(1).find((c) => {
        const cn = candName(c, details);
        if (!/\(Mirror\s+Holo(?:foil)?\)/i.test(cn)) return false;
        const ca = String(details[c?.ref]?.group_abbr || c?.tuple?.[3] || '').toUpperCase();
        if (ca && ca !== leadAbbr) return false;
        if (base && cardBaseName(cn) !== base) return false;
        const cNum = candNumber(c, details);
        if (num && cNum && !numbersMatch(cNum, num)) return false;
        const cd = Number(c?.d);
        if (Number.isFinite(leadD) && Number.isFinite(cd) && cd - leadD > 3.0) return false;
        return true;
    });
    if (!mirCand) return null;
    const qRgba = await loadScanRgba200(row, thumb);
    if (!qRgba) return null;
    const pSrc = refImageSrc(lead, details);
    const pRgba = pSrc ? await loadRgba200(pSrc).catch(() => null) : null;
    const m = s8bMirrorBorderMetrics200(qRgba, pRgba);
    if (m && m.bins >= 4 && m.irid >= 0.04 && m.plainBFrac < 0.30) {
        wmTrace('s8b-mirror-rainbow', { ref: mirCand.ref, lead: lead.ref, ...m });
        return mirCand.ref;
    }
    return null;
}

/**
 * Resolve which Pokemon (%Ball%) / (Energy Symbol Pattern) / (Team Rocket) sibling matches the scanned card's
 * text-box watermark best. Returns the winning candidate `ref` when a pattern sibling wins, else `null`.
 */
export async function detectPokemonVariantRef(row, thumb = null, { gameKey = '' } = {}) {
    const inp = await watermarkInputs(row, thumb);
    if (!inp) return await detectS8bMirrorRef(row, thumb);
    const res = decidePokemonWatermarkFromFeatures(inp.qWm, row.cands, row.details, inp.realRefWms);
    if (res) return res;
    // Japanese SV2a (Pokemon Card 151) and English Black Bolt / White Flare print a phase-shifted periodic
    // checkerboard lattice of alternating big + small Poke Balls across the text box. When the fixed-shift
    // 18x20 watermark correlation misses (or when the set pill abstained on BW), verify with the phase-folded
    // periodic lattice detector.
    const famAbbr = familyAbbr(inp.fam);
    if ((famAbbr === 'SV2A' || BW_ABBR.has(famAbbr)) && !inp.fam.leadPat && inp.qRgba) {
        const pokeBall = inp.fam.patCands.find((c) => /^Poke Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], row.details?.[c?.ref])));
        if (pokeBall) {
            const plainCand = inp.fam.famCands.find((c) => !patternNameOf(c?.tuple?.[1], row.details?.[c.ref]));
            const pSrc = plainCand ? refImageSrc(plainCand, row.details) : '';
            const pRgba = pSrc ? await loadRgba200(pSrc).catch(() => null) : null;
            const tiled = tiledBallScore200(inp.qRgba, pRgba);
            const minTiled = famAbbr === 'SV2A' ? 0.19 : 0.21;
            if (tiled >= minTiled) {
                wmTrace(famAbbr === 'SV2A' ? 'sv2a-tiled-ball' : 'bw-tiled-ball', { ref: pokeBall.ref, lead: inp.fam.lead.ref, tiled: +tiled.toFixed(4) });
                return pokeBall.ref;
            }
        }
    }
    // Japanese S11a (Incandescent Arcana) and SV11W/SV11B (White Flare / Black Bolt) tiled Poké Ball /
    // Master Ball fallback after standard watermark abstention. Require an actual aligned plain reference
    // image (`pRgba`) so missing refs cannot trigger unsubtracted false positives.
    const gk = gameKey || row?.game || '';
    if (gk === 'tcgp:85' && JP_TILED_BALL_ABBR.has(famAbbr) && !inp.fam.leadPat && inp.qRgba) {
        const plainCand = inp.fam.famCands.find((c) => !patternNameOf(c?.tuple?.[1], row.details?.[c.ref]));
        const pSrc = plainCand ? refImageSrc(plainCand, row.details) : '';
        const pRgba = pSrc ? await loadRgba200(pSrc).catch(() => null) : null;
        if (pRgba) {
            const tiled = tiledBallScore200(inp.qRgba, pRgba);
            if (tiled >= 0.21) {
                const pokeBall = inp.fam.patCands.find((c) => /^Pok[eé]\s*Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], row.details?.[c?.ref])));
                const masterBall = inp.fam.patCands.find((c) => /^Master\s*Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], row.details?.[c?.ref])));
                if (famAbbr === 'S11A') {
                    if (!masterBall && pokeBall) {
                        wmTrace('jp-s11a-tiled-ball', { ref: pokeBall.ref, lead: inp.fam.lead.ref, tiled: +tiled.toFixed(4) });
                        return pokeBall.ref;
                    }
                } else {
                    const bw = bwTiledMasterBallScore200(inp.qRgba, pRgba);
                    if (bw && Number.isFinite(bw.cMB) && Number.isFinite(bw.cPB)) {
                        const diff = bw.cMB - bw.cPB;
                        if (bw.cMB >= 0.75 && diff >= 0.12 && masterBall) {
                            wmTrace('jp-sv11-tiled-masterball', { ref: masterBall.ref, lead: inp.fam.lead.ref, tiled: +tiled.toFixed(4), cMB: +bw.cMB.toFixed(3), cPB: +bw.cPB.toFixed(3) });
                            return masterBall.ref;
                        }
                        if (bw.cMB < 0.65 && (diff <= -0.10 || Math.max(bw.cMB, bw.cPB) < 0.50) && pokeBall) {
                            wmTrace('jp-sv11-tiled-pokeball', { ref: pokeBall.ref, lead: inp.fam.lead.ref, tiled: +tiled.toFixed(4), cMB: +bw.cMB.toFixed(3), cPB: +bw.cPB.toFixed(3) });
                            return pokeBall.ref;
                        }
                    }
                }
            }
        }
    }
    return null;
}

/** decidePokemonPillVariant on a row: {ref, printing, reason} or null. */
export async function detectPokemonPillVariant(row, thumb = null, { polarity = null, pillSB = null, pillSL = null, live = false } = {}) {
    if (polarity !== 'black' && polarity !== 'white') return null;
    const inp = await watermarkInputs(row, thumb, polarity);
    if (!inp) return null;
    let bodyChromaP90 = null;
    let tiledBall = null;
    let bwMbUpper = null;
    const abbr = familyAbbr(inp.fam);
    const isBw = BW_ABBR.has(abbr);
    if (polarity === 'white' && inp.qRgba && ((live && abbr === 'PRE') || isBw || (abbr === 'PRE' && !inp.fam.sibSet.has(inp.fam.lead.ref)))) {
        const plainCand = inp.fam.famCands.find((c) => !patternNameOf(c?.tuple?.[1], row.details?.[c.ref])) || inp.fam.lead;
        const pSrc = plainCand ? refImageSrc(plainCand, row.details) : '';
        const pRgba = pSrc ? await loadRgba200(pSrc).catch(() => null) : null;
        if (live && abbr === 'PRE' && pRgba) {
            const sSurf = toWorkSurface(inp.qRgba, CARD_W, CARD_H);
            const rSurf = toWorkSurface(pRgba, CARD_W, CARD_H);
            const al = alignReference(sSurf, rSurf);
            bodyChromaP90 = zoneFlatFoilMetrics(sSurf, al, BODY_ZONE)?.chromaP90 ?? null;
        }
        if (isBw) {
            tiledBall = tiledBallScore200(inp.qRgba, pRgba);
            if (!live) {
                const hasMb = inp.fam.patCands.some((c) => /^Master Ball(?: Pattern)?$/i.test(patternNameOf(c?.tuple?.[1], row.details?.[c?.ref])));
                if (hasMb) bwMbUpper = bwTiledMasterBallScore200(inp.qRgba, pRgba);
            }
        }
    }
    return decidePokemonPillVariant(inp.qWm, row.cands, row.details, inp.realRefWms, { polarity, pillSB, pillSL, live, bodyChromaP90, tiledBall, bwMbUpper });
}

// ---------------------------------------------------------------- Cosmos Holo sibling step
// Some Cosmos Holo printings share name/number/art with a plain sibling and differ only in the
// foil layer; in catalog renders the dark-rim family (mostly modern MCAP/TTBB/SV promos) also has
// a much darker card border. Yellow-border-era pairs have identical rims and must abstain.
// When the pair's catalog rims genuinely differ, the hash distance already separates them
// (catalog ref-vs-ref bh1 ~7 bits): resolve the pair immediately by candidate `d`, ball-pattern
// siblings excluded. Offline on user-confirmed dark-rim pairs: Cosmos wins by >0.5 in 7/24
// Cosmos misses and in 0/45+ plain controls (closest plain control: -0.3); ties abstain.

export const COSMOS_RE = /\((?:Reverse\s+)?(?:Cosmos? Holo|Cosmo(?:s)? Foil)\)/i;
export const COSMOS_RIM_MIN_DIFF = 40;
export const COSMOS_D_MARGIN = 0.5;

const candName = (c, details) => c?.name || c?.tuple?.[1] || details?.[c?.ref]?.name || '';
const cosmosBaseName = (name) => cardBaseName(name).replace(/\s+\d+(?:\/\d+)?\s*$/, '').trim();
const candNumber = (c, details) => {
    const raw = c?.number || c?.tuple?.[2] || details?.[c?.ref]?.number || '';
    if (raw) return raw;
    const nm = candName(c, details);
    const m = /\s-\s*(\d+(?:\/\d+)?)\b/.exec(nm) || /\s(\d+\/\d+)\b/.exec(nm);
    return m ? m[1] : '';
};
const candGroup = (c, details) => c?.group_name || c?.tuple?.[4] || details?.[c?.ref]?.group_name || '';

const COSMOS_STORE_STAMP_RE = /\((?:GameStop|EB Games|Best Buy|Target|Walmart|Pok[eé]mon Center)(?:\s+Exclusive)?\)/i;

export function cosmosPair(cands, details = {}) {
    if (!Array.isArray(cands) || !cands.length) return null;
    const lead = cands[0];
    const pairs = [];
    for (const cosmos of cands.filter((c) => COSMOS_RE.test(candName(c, details)) && !/\b(?:trick or trade|prize pack)\b/i.test(candGroup(c, details)))) {
        const base = cosmosBaseName(candName(cosmos, details));
        if (!base) continue;
        const cNum = candNumber(cosmos, details);
        const plains = cands.filter((c) => c !== cosmos
            && !COSMOS_RE.test(candName(c, details))
            && !patternNameOf(candName(c, details), details?.[c?.ref])
            && cosmosBaseName(candName(c, details)) === base
            && (!cNum || !candNumber(c, details) || numbersMatch(candNumber(c, details), cNum)));
        if (plains.length) pairs.push({ cosmos, plains });
    }
    let leadPairs = pairs.filter((p) => p.cosmos === lead || p.plains.includes(lead));
    if (leadPairs.length > 1 && !COSMOS_STORE_STAMP_RE.test(candName(lead, details))) {
        const unstamped = leadPairs.filter((p) => !COSMOS_STORE_STAMP_RE.test(candName(p.cosmos, details)));
        if (unstamped.length === 1) leadPairs = unstamped;
    }
    if (leadPairs.length !== 1) return null;
    const { cosmos, plains } = leadPairs[0];
    const plain = plains.find((c) => c === lead)
        || plains.find((c) => !/\bdeck exclusives\b/i.test(candGroup(c, details)))
        || plains[0];
    return { plain, cosmos, plains };
}

const cosmosPackIndexCache = new WeakMap();

function getCosmosPackIndex(pack) {
    if (!pack?.refs) return null;
    let idx = cosmosPackIndexCache.get(pack.refs);
    if (idx) return idx;
    idx = new Map();
    for (const t of pack.refs) {
        const nm = t?.[1] || '';
        if (patternNameOf(nm)) continue;
        const b = cosmosBaseName(nm);
        if (!b) continue;
        let list = idx.get(b);
        if (!list) {
            list = [];
            idx.set(b, list);
        }
        list.push(t[2] || '');
    }
    cosmosPackIndexCache.set(pack.refs, idx);
    return idx;
}

/** Distinct non-pattern printings sharing the pair's base name + collector number. */
export function cosmosFamilySize(pack, pair, details = {}) {
    if (pack?.refs && pair) {
        const base = cosmosBaseName(candName(pair.cosmos, details));
        const num = candNumber(pair.cosmos, details);
        const list = getCosmosPackIndex(pack)?.get(base);
        if (!list) return 0;
        let n = 0;
        for (let i = 0; i < list.length; i++) {
            if (numbersMatch(list[i], num)) n++;
        }
        return n;
    }
    return null;
}

/**
 * Fraction of border pixels exhibiting localized bright Cosmos holofoil speckles
 * (`v - m > Math.max(7, 0.14 * m)` vs 7-pixel local mean along the border) on all 4 sides:
 * left/right (`x=4..8, 192..196`, `y=10..270`) and top/bottom (`y=3..7, 273..277`, `x=10..190`).
 * Returns `{ lr, tb, t, b }` or `null`.
 */
export function cosmosBorderSpotStats200(rgba) {
    if (!rgba || rgba.length < CARD_W * CARD_H * 4) return null;
    const L = new Float32Array(CARD_W * CARD_H);
    for (let i = 0; i < CARD_W * CARD_H; i++) {
        L[i] = 0.299 * rgba[4 * i] + 0.587 * rgba[4 * i + 1] + 0.114 * rgba[4 * i + 2];
    }
    let lrSpot = 0, lrTot = 0, lrMidSpot = 0, lrMidTot = 0;
    for (let y = 10; y < CARD_H - 10; y++) {
        const inMid = (y >= 32 && y < 126) || (y >= 152 && y < 236);
        for (const [x0, x1] of [[4, 8], [CARD_W - 8, CARD_W - 4]]) {
            for (let x = x0; x < x1; x++) {
                const v = L[y * CARD_W + x];
                let s = 0;
                for (let dy = -3; dy <= 3; dy++) s += L[(y + dy) * CARD_W + x];
                const m = s / 7;
                const isSpot = v - m > Math.max(7, 0.14 * m);
                if (isSpot) lrSpot++;
                lrTot++;
                if (inMid) {
                    if (isSpot) lrMidSpot++;
                    lrMidTot++;
                }
            }
        }
    }
    let tSpot = 0, tTot = 0, bSpot = 0, bTot = 0;
    for (let x = 10; x < CARD_W - 10; x++) {
        for (let y = 3; y < 7; y++) {
            const v = L[y * CARD_W + x];
            let s = 0;
            for (let dx = -3; dx <= 3; dx++) s += L[y * CARD_W + (x + dx)];
            const m = s / 7;
            if (v - m > Math.max(7, 0.14 * m)) tSpot++;
            tTot++;
        }
        for (let y = CARD_H - 7; y < CARD_H - 3; y++) {
            const v = L[y * CARD_W + x];
            let s = 0;
            for (let dx = -3; dx <= 3; dx++) s += L[y * CARD_W + (x + dx)];
            const m = s / 7;
            if (v - m > Math.max(7, 0.14 * m)) bSpot++;
            bTot++;
        }
    }
    if (!lrTot || !tTot || !bTot) return null;
    const t = tSpot / tTot;
    const b = bSpot / bTot;
    return { lr: lrSpot / lrTot, lrMid: lrMidTot ? lrMidSpot / lrMidTot : lrSpot / lrTot, tb: (tSpot + bSpot) / (tTot + bTot), t, b };
}

export function cosmosBorderSpotFrac200(rgba) {
    const st = cosmosBorderSpotStats200(rgba);
    return st ? st.lr : null;
}

/** Mean luma of a card rim band on a 200x280 RGBA image. Default is the outer 2-4% ring. */
export function rimMean200(rgba, inset = 0.02, width = 0.02) {
    if (!rgba || rgba.length < CARD_W * CARD_H * 4) return null;
    const x0 = Math.floor(CARD_W * inset), x1 = Math.floor(CARD_W * (inset + width));
    const y0 = Math.floor(CARD_H * inset), y1 = Math.floor(CARD_H * (inset + width));
    let s = 0, n = 0;
    for (let y = 0; y < CARD_H; y++) {
        for (let x = 0; x < CARD_W; x++) {
            const inX = (x >= x0 && x < x1) || (x >= CARD_W - x1 && x < CARD_W - x0);
            const inY = (y >= y0 && y < y1) || (y >= CARD_H - y1 && y < CARD_H - y0);
            if (!inX && !inY) continue;
            const o = (y * CARD_W + x) * 4;
            s += 0.299 * rgba[o] + 0.587 * rgba[o + 1] + 0.114 * rgba[o + 2];
            n++;
        }
    }
    return n ? s / n : null;
}

/**
 * Pure Cosmos decision: given candidates and the catalog rim difference
 * (plain rim mean - Cosmos rim mean), return the ref that should lead, else null.
 * Also accepts `{ cands, rimDiff?, details?, familySize? }` object form.
 * Only the dark-rim family (rimDiff >= COSMOS_RIM_MIN_DIFF) is eligible; within the
 * pair the strictly lower hash distance wins. Fail closed on ties/missing data.
 */
export function decideCosmosFromFeatures(cands, rimDiff, details = {}, familySize = null, scanRimLuma = null, scanRimInner = null, scanSpotFrac = null, cosmosSpotFrac = null) {
    let asObj = false;
    if (cands && !Array.isArray(cands) && typeof cands === 'object') {
        asObj = true;
        const obj = cands;
        cands = obj.cands;
        details = obj.details || {};
        familySize = obj.familySize ?? null;
        rimDiff = obj.rimDiff;
        if (obj.scanRimLuma != null) scanRimLuma = obj.scanRimLuma;
        if (obj.scanRimInner != null) scanRimInner = obj.scanRimInner;
        if (obj.scanSpotFrac != null) scanSpotFrac = obj.scanSpotFrac;
        if (obj.cosmosSpotFrac != null) cosmosSpotFrac = obj.cosmosSpotFrac;
    }
    if (!Array.isArray(cands) || cands.length < 2) return null;
    const pair = cosmosPair(cands, details);
    if (!pair) return null;
    const { plain, cosmos } = pair;
    const wrap = (ref) => asObj ? { ref, stage: 'cosmos' } : ref;
    const lead = cands[0];
    if (!lead || (lead.ref !== plain.ref && lead.ref !== cosmos.ref)) {
        return null;
    }
    const effRimDiff = Number.isFinite(rimDiff)
        ? rimDiff
        : (Number.isFinite(plain.rimL) && Number.isFinite(cosmos.rimL) ? plain.rimL - cosmos.rimL : NaN);
    const plainCandidates = pair.plains?.length ? pair.plains : [plain];
    const isSvMePlain = plainCandidates.some((c) => {
        const g = `${candGroup(c, details)} ${details?.[c.ref]?.group_abbr || c.tuple?.[3] || ''}`;
        return isPokemonSvMePillSet(details?.[c.ref] || c.tuple)
            || /\b(?:SV\d*|ME\d*|Scarlet|Paldea|Obsidian|Paradox|Temporal|Twilight|Shrouded|Stellar|Surging|Prismatic|Journey|Destined|Black Bolt|White Flare|Mega Evolution|Phantasmal|Ascended|Perfect Order|Chaos Rising|Pitch Black|Delta Reign|30th Celebration)\b/i.test(g);
    });
    const spObj = scanSpotFrac && typeof scanSpotFrac === 'object'
        ? scanSpotFrac
        : (scanSpotFrac != null && Number.isFinite(scanSpotFrac) ? { lr: scanSpotFrac, tb: scanSpotFrac, t: scanSpotFrac, b: scanSpotFrac } : null);
    const hasScanSpot = Boolean(spObj && Number.isFinite(spObj.lr));
    const smooth3Sides = hasScanSpot && spObj.lr <= 0.025 && spObj.tb <= 0.08 && Math.min(spObj.t ?? spObj.tb, spObj.b ?? spObj.tb) <= 0.03;
    const svMeNoCosmosBorder = isSvMePlain && hasScanSpot && ((spObj.lr < 0.065 && spObj.tb < 0.065) || smooth3Sides);
    if (hasScanSpot && isSvMePlain) {
        const slightD = (prefer, other, maxGap) => !Number.isFinite(Number(prefer.d)) || !Number.isFinite(Number(other.d)) || Number(prefer.d) <= Number(other.d) + maxGap;
        const rimOk = Number.isFinite(effRimDiff) && effRimDiff >= 35;
        const darkFutureCosmos = spObj.t >= 0.08 && spObj.b >= 0.08 && spObj.tb >= 0.10;
        if (lead.ref === plain.ref && rimOk && spObj.lr >= 0.065 && Number.isFinite(Number(scanRimLuma)) && Number(scanRimLuma) <= 130 && slightD(cosmos, plain, 3.0)) {
            return wrap(cosmos.ref);
        }
        if (lead.ref === plain.ref && darkFutureCosmos && Number.isFinite(Number(scanRimLuma)) && Number(scanRimLuma) <= 95 && slightD(cosmos, plain, 2.0)) {
            return wrap(cosmos.ref);
        }
        if (lead.ref === plain.ref && spObj.lr >= 0.10 && spObj.tb >= 0.15 && Number.isFinite(Number(scanRimLuma)) && Number(scanRimLuma) <= 135 && slightD(cosmos, plain, 1.0)) {
            return wrap(cosmos.ref);
        }
        if (lead.ref === plain.ref && rimOk && spObj.lr >= 0.030 && Number.isFinite(Number(scanRimLuma)) && Number(scanRimLuma) <= 115
            && Number.isFinite(Number(cosmos.d)) && Number.isFinite(Number(plain.d)) && Number(cosmos.d) < Number(plain.d)) {
            return wrap(cosmos.ref);
        }
        // Modern SV/ME Cosmos Holo prints starfield orbs into the silver border.
        // Standard SV/ME mirror-foil Holofoils have smooth rims on all 4 sides (lr <= 0.042 && tb <= 0.032),
        // or 3 smooth sides with glare on one top/bottom edge (smooth3Sides), or smooth mid-sides when tight
        // cropping puts the horizontal title/divider bars into the top/bottom/edge strips (smoothMidLR),
        // yet often hash closer to the photographed dark-rim Cosmos catalog image than to the bright CGI plain render.
        const maxDemoteGap = (Number.isFinite(Number(cosmos.d)) && Number(cosmos.d) >= 5.5) ? 3.0 : 2.75;
        const smoothMidLR = Number.isFinite(spObj.lrMid) && spObj.lrMid <= 0.015 && spObj.lr <= 0.055
            && Number.isFinite(Number(cosmos.d)) && Number(cosmos.d) >= 5.5;
        const plainBeatsHash = Number.isFinite(Number(plain.d)) && Number.isFinite(Number(cosmos.d))
            && Number(plain.d) <= Number(cosmos.d) - COSMOS_D_MARGIN;
        if (lead.ref === cosmos.ref && ((spObj.lr <= 0.042 && spObj.tb <= 0.032) || smooth3Sides || smoothMidLR)
            && (rimOk || plainBeatsHash)
            && slightD(plain, cosmos, maxDemoteGap)) {
            return wrap(plain.ref);
        }
    }
    if (!Number.isFinite(effRimDiff) || effRimDiff < COSMOS_RIM_MIN_DIFF) {
        return cosmosInnerPick(cands, plain, cosmos, scanRimInner, wrap, svMeNoCosmosBorder);
    }
    // A third special sibling with the same number (e.g. Pokemon Day, Prize Pack) breaks
    // the pair assumption: the hash cannot separate two foil promos, so abstain.
    // Object form ignores an explicit familySize and counts only non-pattern siblings, so a
    // ball-pattern sibling does not block the pair. Positional familySize still abstains at 3.
    const nonPatCount = new Set([cosmos.ref, ...(pair.plains || [plain]).map((c) => c.ref)]).size;
    const fam = asObj ? nonPatCount : (familySize ?? nonPatCount);
    const scanRim = Number(scanRimLuma);
    const plainRim = Number.isFinite(plain.rimL) ? plain.rimL : null;
    const cosmosRim = Number.isFinite(cosmos.rimL) ? cosmos.rimL : null;
    // A measured scan rim that clearly matches the dark Cosmos border (or the bright plain
    // border) decides even when d is slightly the wrong way or a third sibling sets familySize > 2.
    // Synthetic unit tests pass no scan rim, so they stay on the hash-distance rules below.
    if (scanRimLuma != null && Number.isFinite(scanRim) && plainRim != null && cosmosRim != null && plainRim >= 140 && cosmosRim <= 90) {
        const slight = (prefer, other) => !Number.isFinite(prefer.d) || !Number.isFinite(other.d) || prefer.d <= other.d + 2;
        if (scanRim <= 95 && !svMeNoCosmosBorder) {
            if (lead.ref === cosmos.ref) return null;
            if (slight(cosmos, plain)) return wrap(cosmos.ref);
        } else if (scanRim >= 145) {
            if (lead.ref !== cosmos.ref) return null;
            if (slight(plain, cosmos)) return wrap(plain.ref);
        }
    }
    if (fam !== 2) return cosmosInnerPick(cands, plain, cosmos, scanRimInner, wrap, svMeNoCosmosBorder);
    if (!Number.isFinite(plain.d) || !Number.isFinite(cosmos.d)) return cosmosInnerPick(cands, plain, cosmos, scanRimInner, wrap, svMeNoCosmosBorder);
    const side = cosmosInnerSide(plain, cosmos, scanRimInner);
    const classic = /\(Cosmos?\s+Holo\)/i.test(candName(cosmos, details));
    const dOk = (wantSide) => classic || side === wantSide;
    if (lead.ref === plain.ref && !svMeNoCosmosBorder && cosmos.d < plain.d - COSMOS_D_MARGIN && side !== 'plain' && dOk('cosmos')) return wrap(cosmos.ref);
    if (lead.ref === cosmos.ref && plain.d < cosmos.d - COSMOS_D_MARGIN && side !== 'cosmos' && dOk('plain')) return wrap(plain.ref);
    return cosmosInnerPick(cands, plain, cosmos, scanRimInner, wrap, svMeNoCosmosBorder);
}

/**
 * Inner frame (10-14% inset) nearest catalog rim. Photo crops put background and glare in the
 * outer 2-4% ring, so that ring often sits at 100-140 and the absolute <=95 / >=145 gates abstain.
 * Returns the nearer ref when the two catalog frames differ and the scan is clearly nearer one.
 */
function cosmosInnerPick(cands, plain, cosmos, scanRimInner, wrap, blockCosmosPromote = false) {
    const pIn = Number(plain?.rimIn);
    const cIn = Number(cosmos?.rimIn);
    const sIn = Number(scanRimInner);
    if (!Number.isFinite(pIn) || !Number.isFinite(cIn) || !Number.isFinite(sIn)) return null;
    if (Math.abs(pIn - cIn) < 8) return null;
    const dp = Math.abs(sIn - pIn);
    const dc = Math.abs(sIn - cIn);
    if (Math.abs(dp - dc) < 8) return null;
    const want = dp < dc ? plain : cosmos;
    const other = want === plain ? cosmos : plain;
    const lead = cands[0];
    if (!want?.ref || lead?.ref === want.ref) return null;
    if (want === cosmos) {
        if (blockCosmosPromote) return null;
        // Normal metallic scans and shadowed phone photos routinely have darker inner frames than
        // bright white CGI plain renders. Never promote Cosmos from inner brightness alone when
        // plain actually beat Cosmos in pHash distance.
        if (Number.isFinite(Number(cosmos.d)) && Number.isFinite(Number(plain.d)) && Number(cosmos.d) > Number(plain.d)) {
            return null;
        }
    }
    const slight = !Number.isFinite(Number(want.d)) || !Number.isFinite(Number(other.d)) || Number(want.d) <= Number(other.d) + 1;
    if (!slight) return null;
    return wrap(want.ref);
}

/** 'plain' | 'cosmos' when the inner frame clearly prefers one catalog rim, else null. */
function cosmosInnerSide(plain, cosmos, scanRimInner) {
    const pIn = Number(plain?.rimIn);
    const cIn = Number(cosmos?.rimIn);
    const sIn = Number(scanRimInner);
    if (!Number.isFinite(pIn) || !Number.isFinite(cIn) || !Number.isFinite(sIn)) return null;
    if (Math.abs(pIn - cIn) < 8) return null;
    const dp = Math.abs(sIn - pIn);
    const dc = Math.abs(sIn - cIn);
    if (Math.abs(dp - dc) < 8) return null;
    return dp < dc ? 'plain' : 'cosmos';
}

const refImageSrc = (c, details) => details?.[c?.ref]?.image || c?.tuple?.[6]
    || (/^p:(\d+)$/.exec(c?.ref || '') ? `https://cdn.tcgtracking.com/product/${RegExp.$1}_400w.jpg` : '');

function borderIridescenceFromImg(img) {
    const data = img?.data;
    const w = img?.width || 0;
    const h = img?.height || 0;
    if (!data || w < 100 || h < 140) return 0;
    const ix0 = Math.max(4, Math.round(w * 0.012));
    const ix1 = Math.max(6, Math.round(w * 0.038));
    const iy0 = Math.max(4, Math.round(h * 0.010));
    const iy1 = Math.max(6, Math.round(h * 0.028));
    const step = w >= 400 ? 2 : 1;
    const rgs = [];
    const gbs = [];
    for (let y = iy0; y < h - iy0; y += step) {
        for (let x = ix0; x < w - ix0; x += step) {
            if (x >= ix1 && x < w - ix1 && y >= iy1 && y < h - iy1) continue;
            if ((x < w * 0.08 || x > w * 0.92) && (y < h * 0.06 || y > h * 0.94)) continue;
            const o = (y * w + x) * 4;
            const r = data[o], g = data[o + 1], b = data[o + 2];
            const l = 0.299 * r + 0.587 * g + 0.114 * b;
            if (l < 55 || l > 245) continue;
            rgs.push(r - g);
            gbs.push(g - b);
        }
    }
    if (rgs.length < 80) return 0;
    const sr = rgs.slice().sort((a, b) => a - b);
    const sg = gbs.slice().sort((a, b) => a - b);
    const mR = sr[sr.length >> 1];
    const mG = sg[sg.length >> 1];
    let hi = 0;
    for (let i = 0; i < rgs.length; i++) {
        if (Math.hypot(rgs[i] - mR, gbs[i] - mG) >= 24) hi++;
    }
    return hi / rgs.length;
}

/**
 * Resolve a plain/Cosmos Holo sibling pair by hash distance when their catalog
 * borders genuinely differ. Returns the winning candidate `ref`, else `null`.
 */
export async function detectCosmosRef(row, pack = null, thumb = null, { polarity = null, allow = null, loadScanCard = null } = {}) {
    if (pack && pack.game !== 'tcgp:3') return null;
    const cands = row?.cands;
    const details = row?.details || {};
    if (!Array.isArray(cands) || cands.length < 2) return null;

    // SV/ME Common & Uncommon base-set cards (no Holofoil printing, only Normal / Reverse Holofoil)
    // ALWAYS have a matte gray border. When the set pill is not white (ruling out Reverse Holofoil) and
    // the inset outer border exhibits strong white-balance-invariant rainbow iridescence (>= 0.30),
    // the card is physically an MCAP Holofoil/Cosmos promo sibling of the exact same number.
    const lead0 = cands[0];
    const leadMeta0 = details[lead0?.ref] || lead0?.tuple;
    if (polarity !== 'white' && lead0 && isPokemonSvMePillSet(leadMeta0)) {
        const leadPrints = (details[lead0.ref]?.printings || lead0.tuple?.[7] || []).map((v) => String(v?.label || ''));
        const leadHasHolo = leadPrints.some((l) => /^holofoil$/i.test(l));
        const leadIsPromo = COSMOS_RE.test(candName(lead0, details)) || /miscellaneous cards|blister exclusives/i.test(candGroup(lead0, details));
        if (!leadHasHolo && !leadIsPromo && leadPrints.length > 0) {
            const leadBase = cosmosBaseName(candName(lead0, details));
            const leadNum = candNumber(lead0, details);
            const findHoloPromos = () => {
                const seen = new Set();
                const out = [];
                const add = (ref, name, num, grp, dVal) => {
                    if (!ref || ref === lead0.ref || seen.has(ref)) return;
                    if (!/miscellaneous cards|blister exclusives/i.test(grp)) return;
                    if (COSMOS_STORE_STAMP_RE.test(name)) return;
                    if (cosmosBaseName(name) !== leadBase) return;
                    if (leadNum && num && !numbersMatch(leadNum, num)) return;
                    if (!COSMOS_RE.test(name) && !/collector chest|cosmos|holo/i.test(name)) return;
                    seen.add(ref);
                    out.push({ ref, name, d: dVal });
                };
                for (const c of cands.slice(1)) {
                    add(c.ref, candName(c, details), candNumber(c, details), candGroup(c, details), Number(c.d));
                }
                if (!out.length && pack?.refs) {
                    const n = pack.n || pack.refs.length;
                    for (let j = 0; j < n; j++) {
                        if (allow && !allow[j]) continue;
                        const t = pack.refs[j];
                        if (!t?.[0]) continue;
                        add(t[0], t[1] || '', t[2] || '', t[4] || '', null);
                    }
                }
                return out;
            };
            const promoSibs = findHoloPromos();
            if (promoSibs.length === 1) {
                let rawImg = null;
                if (typeof loadScanCard === 'function') {
                    rawImg = await loadScanCard().catch(() => null);
                }
                if (!rawImg?.data && typeof globalThis.nspDecodeScan === 'function' && (row?.photo || row?.shot)) {
                    rawImg = globalThis.nspDecodeScan(row.photo || row.shot);
                }
                if (!rawImg?.data && thumb?.data) {
                    rawImg = { data: thumb.data, width: thumb.width || CARD_W, height: thumb.height || CARD_H };
                }
                const irid = borderIridescenceFromImg(rawImg);
                if (irid >= 0.30) {
                    if (typeof globalThis.nspPokeTrace === 'function') {
                        globalThis.nspPokeTrace({ kind: 'cosmos_nonholo_border', lead: lead0.ref, target: promoSibs[0].ref, irid: +irid.toFixed(4) });
                    }
                    return promoSibs[0].ref;
                }
            }
        }
    }

    const pair = cosmosPair(cands, details);
    if (!pair) return null;
    const [plainRgba, cosmosRgba] = await Promise.all([
        loadRgba200(refImageSrc(pair.plain, details)).catch(() => null),
        loadRgba200(refImageSrc(pair.cosmos, details)).catch(() => null),
    ]);
    const plainPx = plainRgba?.data ?? plainRgba;
    const cosmosPx = cosmosRgba?.data ?? cosmosRgba;
    const plainRim = rimMean200(plainPx);
    let cosmosRim = rimMean200(cosmosPx);
    const plainIn = rimMean200(plainPx, 0.10, 0.04);
    let cosmosIn = rimMean200(cosmosPx, 0.10, 0.04);
    const cDetail = details[pair.cosmos.ref] || {};
    const group = candGroup(pair.cosmos, details);
    const imageMissing = Number(cDetail.image_count) === 0 || cosmosRgba == null || cosmosRim == null;
    // Miscellaneous / Blister Cosmos promos are the dark-rim family. A 404 (or image_count === 0)
    // still gets rimLuma 55 so the scan border can resolve those rows.
    if (imageMissing && /miscellaneous cards|blister exclusives/i.test(group)) {
        cosmosRim = 55;
        if (cosmosIn == null) cosmosIn = 70;
    }
    if (plainRim == null || cosmosRim == null) return null;
    let qRgba = null;
    if (thumb?.data && thumb.width === CARD_W && thumb.height === CARD_H) qRgba = thumb.data;
    else if (thumb && typeof thumb.length === 'number' && thumb.length >= CARD_W * CARD_H * 4 && !thumb.data) qRgba = thumb;
    else if (row?.photo || row?.shot) qRgba = await loadRgba200(row.photo || row.shot).catch(() => null);
    const qPx = qRgba?.data ?? qRgba;
    const scanRim = rimMean200(qPx);
    const scanIn = rimMean200(qPx, 0.10, 0.04);
    const scanSpot = cosmosBorderSpotStats200(qPx);
    const cosmosSpot = cosmosBorderSpotFrac200(cosmosPx);
    const withRim = cands.map((c) => {
        if (c?.ref === pair.plain.ref) return { ...c, rimL: plainRim, rimIn: plainIn };
        if (c?.ref === pair.cosmos.ref) return { ...c, rimL: cosmosRim, rimIn: cosmosIn };
        return c;
    });
    const familySize = cosmosFamilySize(pack, pair, details);
    if (typeof globalThis.nspPokeTrace === 'function') {
        globalThis.nspPokeTrace({
            kind: 'cosmos',
            plain: pair.plain.ref, cosmos: pair.cosmos.ref,
            plainRim, cosmosRim, scanRim, plainIn, cosmosIn, scanIn, scanSpot, cosmosSpot,
            rimDiff: plainRim - cosmosRim,
            familySize,
            plainD: pair.plain.d, cosmosD: pair.cosmos.d,
            lead: cands[0]?.ref,
        });
    }
    if (familySize == null && !Number.isFinite(scanRim) && !Number.isFinite(scanIn)) return null;
    return decideCosmosFromFeatures(withRim, plainRim - cosmosRim, details, familySize == null ? 99 : familySize, scanRim, scanIn, scanSpot, cosmosSpot);
}
