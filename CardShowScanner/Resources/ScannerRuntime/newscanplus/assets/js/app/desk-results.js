import { oldFrameCheck, artistHeightRatio } from './oldframe-check.js';
/**
 * desk-results.js - turns on-device image-scan results into desktop picker rows (no DOM).
 *
 * Pack refs: refs[i] = [ref, name, number, group_abbr, group_name, rarity, image, variants]; variants =
 * [{id, label, nm, primary?}] (NM price per printing). cl[0..n) = same-art cluster (-1 none).
 *
 * refImage(tuple) -> url                       pack image, else the tcgp CDN 200w image for p:ID refs
 * cardFaces(tuple, detail?) -> {face, src, zoom}[]
 *   One image, unless detail.image_count > 1 on a p:ID. The hash and the primary CDN file are the front
 *   ({id}_200w.jpg). The back is {id}_1_200w.jpg. zoom is the 400w file.
 * siblingsOf(pack, i, limit=6) -> i[]          same art cluster, other refs (normal/foil SKUs, same-art reprints)
 * candidatesFrom(pack, result, k=5) -> Cand[]  Cand: {ref, tuple, d, match_pct, confidence, printingState, siblings: tuple[]}
 *   The winner's same-art printings, and printing-group refs whose distance is within TIE_D of the winner, come
 *   first (a printing with a clearly worse distance stays in distance order). The collector number read by
 *   OCR (result.ocr, app/image-ocr.js) decides first: decided_ref leads (printingState 'likely'; on an unaccepted
 *   scan even when it is a different-art rival; any printing of the winner's card name even outside the hash
 *   top), else printings
 *   whose number matches the read one. Otherwise core/setrank.js orders them so regular sets beat promos / misc /
 *   reprint-list printings, and a 'likely' printing rank keeps its winner first. Cand.ocr = the read number
 *   when it matches that candidate. Then different-art rivals by distance. Accepted scans may fill all k slots with tied printings;
 *   unaccepted ones keep at most 3 so rivals stay visible. Same-art candidates share the winner's confidence;
 *   rivals are scaled down by their distance (localmatch.rivalConfidence).
 *   Tuples are copied out of the pack so rows stay valid after the user switches game.
 * detailRefs(cands, limit=40) -> string[]      refs to ask catalogDetail for (candidates + their siblings)
 * printingOptions(cand, details) -> Option[]   Option: {ref, tuple, printing, sibling: false, label}
 *   printings (finishes) of the matched product only, Normal first. Live catalog printings when details has the
 *   ref (primary = the pack's primary variant, else Normal), else the pack's variants, else one 'Default'.
 * preselect(options, details) -> index          catalog preselect_sku, else the pack's primary variant, else 0
 * defaultPrinting(options, details, prefer, detected?) -> index   the preferred printing (e.g. 'Foil') when offered,
 *   else (prefer Any) the image-detected printing label when offered, else preselect
 * printingKey(label) -> string                  normalised printing name ('' for Any)
 * candidatesFrom(..., k, {allow, prefer}): allow = Uint8Array(n) set lock / exclusions (refs outside are dropped);
 *   prefer = default printing: tied printings that offer it rank before those that do not (after OCR).
 * describe(tuple, detail?) -> {name, number, set, abbr, rarity, image}
 * isCloseMatch(row) -> bool   a different card, or an ambiguous printing, is near enough to toggle
 * walkQueue(rows, scope) -> row[]   table order; 'all' or 'close'; completed and sent rows stay out
 * toCsv(picked) -> string
 * exportFieldList(game) -> {key, label}[]   column picker. tcgt games (not TCGPlayer) get SKU
 *   instead of TCGPlayer ID, Manapool ID, and Manapool Price.
 * exportTable(records, keys) / exportJson(records, keys)
 * tcgplayerCsv(records, gameName) -> {csv, skipped, count}   TCGPlayer inventory file (SKU id, add-to-quantity)
 * routeBucket({accepted, printingState, cands}) -> 'ready' | 'pending'
 *   Accepted and a printing that is not ambiguous goes to Ready. Low confidence (!accepted) or
 *   printingState 'ambiguous' stays Pending until the user picks a candidate or a printing.
 */
import { rivalConfidence, refDistance, GAP_MIN } from '../core/localmatch.js';
import { rankTies, setPenalty } from '../core/setrank.js';
import { numbersMatch, canonNumber, cropPixels, layoutFor, parseNumber, fractionsIn } from '../core/ocr/layouts.js';
import { detectReprintRef, detectGameVariant, isPlainReprintName, loadRgba200, extractReprintFeatures } from './reprint-rerank.js';
import { detectPokemonVariantRef, detectPokemonPillVariant, detectCosmosRef, hasPokemonPillFamily, COSMOS_RE, patternNameOf, ASC_PATTERN_MAX_NO, ASC_WHITE_PAT_LIM, PILL_WHITE_PAT_LIM, POKEMON_PATTERN_PAT_LIM } from './pokemon-watermark.js';
import { detectPokemonSetPillPolarity, isPokemonSvMePillSet, decidePokemonPillPrinting, PILL_PRINTING_CONF, collectorNo } from './pokemon-pill.js';
import { isPokemonFalsePosPromoGroup, pokemonTefMatteDeckBorderCheck, pokemonWebcamGreenReverseCheck, pokemonWebcamBlueReverseCheck, pokemonBasicEnergyReprintChoice, pokemonSfaReverseEnergyChoice } from './variants/pokemon.js';
import { OP_DASH_PACK_RE, OP_DECK_STAMP_RE, OP_PROMO_STAMP_RE } from './variants/onepiece.js';
import { judgeMtgCollectorOcr, judgeMtgCollectorReads, listOrCollectorNumbersMatch, mtgListIconCheck, mtgWcdSignatureCheck } from './variants/mtg.js';
import { rarityLabel } from './rarity-label.js';
import { matchYugiohCandidatesByOcr, scoreCandidateSetCodeOcr, ygoIsQcsr, ygoQcsrGrid200, ygoSetCodeVote2, ygoVerifiedFullCode, YGO_OCR_REGIONS, YGO_COPYRIGHT_OCR_REGION, ygoHasCopyrightYearSplit, matchYugiohCopyrightYear, ygoCopyrightCrops, ygoSetCodeCrops, ygoVerifiedSetCodeText, parseYugiohCopyrightYear } from './variants/yugioh.js';

// bh1 distance within which printing-group refs (distinct art) still count as a tie with the winner.
const TIE_D = 0.35;

export function refImage(tuple, detail = null) {
    if (detail?.thumb) return detail.thumb;
    if (detail?.image && Number(detail?.image_count) === 0) return detail.image;
    if (tuple?.[6]) return tuple[6];
    const m = /^p:(\d+)$/.exec(tuple?.[0] || '');
    return m ? `https://cdn.tcgtracking.com/product/${m[1]}_200w.jpg` : '';
}

/** Front + back when the matched tcgp product is double-faced. Otherwise the single catalog image. */
export function cardFaces(tuple, detail = null) {
    const src = refImage(tuple, detail) || detail?.image || '';
    const overlay = detail?.overlay_label || '';
    const id = /^p:(\d+)$/.exec(String(tuple?.[0] || ''))?.[1];
    if (id && Number(detail?.image_count) > 1) {
        const base = `https://cdn.tcgtracking.com/product/${id}`;
        return [
            { face: 'front', src: `${base}_200w.jpg`, zoom: `${base}_400w.jpg`, overlay },
            { face: 'back', src: `${base}_1_200w.jpg`, zoom: `${base}_1_400w.jpg`, overlay },
        ];
    }
    return src ? [{ face: '', src, zoom: detail?.image || src, overlay }] : [];
}

/** Card name without printing marks: "Sol Ring (0286)" and "Sol Ring" are one card. Same rule as the v2 printing group. */
export function baseName(name) {
    let s = String(name || '');
    if (/\bdouble-sided token\b/i.test(s) && s.includes(' // ')) s = `${s.split(' // ')[0]} token`;
    else if (s.includes(' // ') && /\b(?:battle droid|clone trooper|shield|experience|x-wing|tie fighter)\b/i.test(s.split(' // ')[1])) s = s.split(' // ')[0];
    return s
        .replace(/\bred-eyes b\.\s*dragon\b/gi, 'Red-Eyes Black Dragon')
        .replace(/\s+-\s*(?:(?:OP|EB|ST|PRB)\d{1,3}-\d{1,3}|P-\d{1,3})\b/gi, '')
        .replace(/\s+-\s+(?:[A-Z0-9]{2,6}-[A-Z0-9]{2,8}|(?:LGS|FAB|HER|ENG|WIN|JDG)\d{2,4}|[A-Z]{2,4}\s+\d{1,4})\b/gi, '')
        .replace(/\s+-\s+\d+\/[A-Za-z0-9-]+\b/gi, '')
        .replace(/\s*\[[^\]]*\]/g, '')
        .replace(/\s*\([^)]*\)/g, '')
        .replace(/\s+-\s+(?:19|20)\d{2}\s+[A-Za-z][A-Za-z.'\s-]*$/i, '')
        .replace(/\s+-\s+(?:\d+\/\d+|\d{1,4}|[A-Za-z]+(?:\s+[A-Za-z]+)?\s+Deck|(?:Armarouge|Pikachu|Darkrai|Cinderace|Eevee|Charizard|Mewtwo)\s+\d{1,3}|"[^"]*")$/i, '')
        .replace(/^token:\s*(.+)$/i, '$1 token')
        .replace(/\s+/g, ' ')
        .trim()
        .toLowerCase();
}

const packIndexCache = new WeakMap();

function getPackIndex(pack) {
    if (!pack?.refs) return null;
    let idx = packIndexCache.get(pack);
    if (idx) return idx;
    const byRef = new Map();
    const byCl = new Map();
    const byPg = new Map();
    const byBase = new Map();
    const n = pack.n || pack.refs.length;
    const cl = pack.cl;
    const hasPg = cl && cl.length >= 2 * n;
    for (let i = 0; i < n; i++) {
        const ref = pack.refs[i]?.[0];
        if (ref) byRef.set(ref, i);
        const rawNm = pack.refs[i]?.[1] || '';
        const b = baseName(rawNm);
        if (b) {
            let bl = byBase.get(b);
            if (!bl) {
                bl = [];
                byBase.set(b, bl);
            }
            bl.push(i);
            if (String(pack.game || '') === 'tcgp:62' && b.includes(' // ')) {
                for (const face of b.split(' // ')) {
                    const f = face.trim();
                    if (!f || f === b) continue;
                    let fl = byBase.get(f);
                    if (!fl) {
                        fl = [];
                        byBase.set(f, fl);
                    }
                    fl.push(i);
                }
            }
        }
        if (cl) {
            const c = cl[i];
            if (c != null && c >= 0) {
                let list = byCl.get(c);
                if (!list) {
                    list = [];
                    byCl.set(c, list);
                }
                list.push(i);
            }
            if (hasPg) {
                const p = cl[n + i];
                if (p != null && p >= 0) {
                    let list = byPg.get(p);
                    if (!list) {
                        list = [];
                        byPg.set(p, list);
                    }
                    list.push(i);
                }
            }
        }
    }
    idx = { byRef, byCl, byPg, byBase };
    packIndexCache.set(pack, idx);
    return idx;
}

export function siblingsOf(pack, i, limit = 6) {
    const c = pack?.cl?.[i];
    if (c == null || c < 0) return [];
    const list = getPackIndex(pack)?.byCl.get(c);
    if (!list) return [];
    const out = [];
    for (let k = 0; k < list.length && out.length < limit; k++) {
        const j = list[k];
        if (j !== i) out.push(j);
    }
    return out;
}

export function candidatesFrom(pack, result, k = 5, { allow = null, prefer = '', rarities = null } = {}) {
    if (!result?.top?.length) return [];
    const ok = (i) => !allow || !!allow[i];
    const rawBestI = result.best?.i ?? result.top[0].i;
    const bestI = ok(rawBestI) ? rawBestI : (result.top.find((t) => ok(t.i))?.i ?? rawBestI);
    const cluster = pack.cl[bestI];
    const sameArt = (i) => i === bestI || (cluster != null && cluster >= 0 && pack.cl[i] === cluster);
    const top = new Map(result.top.map((t) => [t.i, t]));
    const bestD = top.get(bestI)?.d ?? result.best?.d ?? result.top[0].d;
    const bestConf = result.best?.confidence ?? result.confidence ?? top.get(bestI)?.confidence;

    const seen = new Set();
    const uniq = (ids) => ids.filter((i) => ok(i) && !seen.has(i) && seen.add(i));
    // Printing-group refs (same name, own art/hash) are only a tie when their distance is as good as the winner's,
    // except when the hash winner is a high-penalty promo/reprint (setPenalty >= 4) and a regular-set printing
    // with the exact same collector number is within 0.65 bits.
    const bestPen = setPenalty(pack.refs[bestI]);
    const bestNum = pack.refs[bestI]?.[2] || '';
    const bestTuple = pack.refs[bestI];
    const bestHolo = /\((?:cosmos?|mirage|cracked ice|line|water web|confetti)\s+holo\)|\[w\s*stamped\]|what's your favorite/i.test(bestTuple?.[1] || '')
        || /\b(?:staff|regional championships?|international championships?|world championships?|pokemon league|professor program|wotc promo)\b/i.test(`${bestTuple?.[1] || ''} ${bestTuple?.[4] || ''}`);
    const isUvsXr = String(pack.game || '') === 'tcgp:25' && /\((?:xr|xsr|chrome rare)\)/i.test(bestTuple?.[1] || '');
    const isPokeBa = String(pack.game || '') === 'tcgp:3' && /\bbattle academy\b/i.test(bestTuple?.[4] || '');
    const isPokeDeck = String(pack.game || '') === 'tcgp:3' && /\bdeck exclusives\b/i.test(bestTuple?.[4] || '');
    const promoMaxD = bestHolo ? 2.5 : (isPokeBa ? 1.50 : (isPokeDeck ? 1.10 : (isUvsXr ? 1.5 : (String(pack.game || '') === 'tcgp:68' ? 1.25 : 0.85))));
    const falsePosPromo = isPokemonFalsePosPromoGroup(bestTuple)
        || isUvsXr
        || (String(pack.game || '') === 'tcgp:1' && /\b(?:promo pack|prerelease cards|the list)\b/i.test(bestTuple?.[4] || ''))
        || (String(pack.game || '') === 'tcgp:68' && (/\b(?:demo deck|release event|pre-?release|welcome pack)\b/i.test(`${bestTuple?.[1] || ''} ${bestTuple?.[4] || ''}`) || OP_DECK_STAMP_RE.test(`${bestTuple?.[1] || ''} ${bestTuple?.[4] || ''}`) || OP_DASH_PACK_RE.test(`${bestTuple?.[1] || ''} ${bestTuple?.[4] || ''}`)));
    const bestBase = baseName(bestTuple?.[1] || '');
    const isFabPack = String(pack.game || '') === 'tcgp:62';
    const fabPitchOf = (name) => {
        const m = /\((Red|Yellow|Blue)\)(?:\s*-\s*[A-Za-z0-9-]+)?\s*$/i.exec(String(name || '').trim());
        return m ? m[1].toLowerCase() : '';
    };
    const isFabDeckLead = isFabPack && bestPen >= 4 && /\b(?:blitz decks?|armory decks?|histor(?:ic|y) packs?|silver age)\b/i.test(bestTuple?.[4] || '');
    const bestFabPitch = isFabDeckLead ? fabPitchOf(bestTuple?.[1]) : '';
    const isFabRegularDemote = (i) => {
        if (!isFabDeckLead) return false;
        const t = pack.refs[i];
        if (!t) return false;
        const p = setPenalty(t);
        // Regular set: 0 for pitchless, 1 for (Red)/(Yellow)/(Blue) paren penalty; never rare/variant set (>=2).
        if (p >= 2 || /\((?:extended art|marvel|cold foil|treasure)\)/i.test(t[1] || '')) return false;
        if (baseName(t[1] || '') !== bestBase) return false;
        return bestFabPitch ? fabPitchOf(t[1]) === bestFabPitch : true;
    };
    const sameBaseOrFabFace = (name) => {
        const b = baseName(name);
        if (!b || !bestBase) return false;
        if (b === bestBase) return true;
        if (isFabPack && b.includes(' // ') && !bestBase.includes(' // ')) {
            return b.split(' // ').some((part) => part.trim() === bestBase);
        }
        return false;
    };
    const distCache = new Map();
    const distOf = (i) => {
        if (top.has(i)) return top.get(i).d;
        if (distCache.has(i)) return distCache.get(i);
        const d = (result.query?.lo && pack?.lo) ? refDistance(pack, result.query, i) : null;
        distCache.set(i, d);
        return d;
    };
    // Same base name shares the winner's confidence only when the hash is still close. A different-art
    // printing several bits away is a rival, not another look at the same card.
    const sameCard = (i) => {
        if (sameArt(i)) return true;
        if (bestBase === '' || !sameBaseOrFabFace(pack.refs[i]?.[1] || '')) return false;
        const d = distOf(i);
        return d == null || d - bestD <= 1.5;
    };
    let sameNumRegPg = [];
    if (falsePosPromo && bestNum && pack.cl && pack.cl.length >= 2 * pack.n) {
        const pg = pack.cl[pack.n + bestI];
        const pIdx = getPackIndex(pack);
        if (pg >= 0 && pIdx?.byPg) {
            const topCrowdedPromo = result.top.slice(0, 4).filter((t) => setPenalty(pack.refs[t.i]) >= 4).length >= 3;
            const promoMargin = String(pack.game || '') === 'tcgp:68' ? 4.5 : (topCrowdedPromo ? 3.5 : promoMaxD);
            sameNumRegPg = (pIdx.byPg.get(pg) || []).filter((j) =>
                setPenalty(pack.refs[j]) === 0
                && !/trick or trade/i.test(pack.refs[j]?.[4] || '')
                && (isUvsXr || pack.refs[j]?.[3] !== bestTuple?.[3])
                && baseName(pack.refs[j]?.[1] || '') === bestBase
                && numbersMatch(pack.refs[j]?.[2], bestNum)
                && isPlainReprintName(pack.refs[j]?.[1] || '')
                && (!top.has(j) || top.get(j).d - bestD <= promoMargin),
            );
        }
    }
    const closeEnough = (i) => sameArt(i) || sameNumRegPg.includes(i) || (top.has(i) && (
        top.get(i).d - bestD <= TIE_D ||
        (bestPen >= 4 && setPenalty(pack.refs[i]) < bestPen && bestNum && numbersMatch(pack.refs[i]?.[2], bestNum)
            && top.get(i).d - bestD <= (sameNumRegPg.includes(i) ? 3.5 : promoMaxD)) ||
        (isFabRegularDemote(i) && top.get(i).d - bestD <= promoMaxD)
    ));
    const topSameBase = result.top
        .map((t) => t.i)
        .filter((i) => sameBaseOrFabFace(pack.refs[i]?.[1] || '') && closeEnough(i));
    const listClusterBases = String(pack.game || '') === 'tcgp:1'
        ? topSameBase.flatMap((i) => (/^the list/i.test(pack.refs[i]?.[4] || '')
            ? siblingsOf(pack, i, 4).filter((j) => !/^the list/i.test(pack.refs[j]?.[4] || ''))
            : []))
        : [];
    const tied = uniq([bestI, ...(result.best?.siblings || []).filter(closeEnough), ...topSameBase, ...listClusterBases, ...sameNumRegPg, ...siblingsOf(pack, bestI, 12)]);
    if (!tied.length) return [];
    const ocr = result.ocr?.number ? result.ocr : null;
    const ocrDenom = ocr?.number && String(ocr.number).includes('/') ? String(ocr.number).split('/')[1]?.replace(/^0+/, '') : '';
    const leadDenom = bestNum && String(bestNum).includes('/') ? String(bestNum).split('/')[1]?.replace(/[^0-9]/g, '').replace(/^0+/, '') : '';
    const sameDenomLead = !!(ocrDenom && leadDenom && ocrDenom === leadDenom);
    const read = (i) => {
        if (!ocr) return false;
        const rawNum = String(pack.refs[i][2] || '').trim();
        if (isFabPack && rawNum.includes('//') && numbersMatch(rawNum, ocr.number)) return true;
        const cNum = rawNum.split('//')[0].trim();
        if (sameDenomLead && !cNum.includes('/')) return false;
        if (numbersMatch(cNum, ocr.number)) return true;
        if ((String(pack.game || '') === 'tcgp:79' || String(pack.game || '') === 'tcgp:71') && String(ocr.number).includes('/') && cNum.includes('/')) {
            const [nNum, nDen] = canonNumber(ocr.number).split('/');
            const [cN, cD] = canonNumber(cNum).split('/');
            if (nNum && nDen && nDen.length >= 2 && nNum === cN && cD.startsWith(nDen)) return true;
        }
        return false;
    };
    // If OCR read a collector number the hash winner does not have, or the only match already in the
    // tie is a variant, pull in every same-name printing of that number within 2.5 bits (Prismatic
    // Evolutions plain + Poke Ball, when the plain card is a different art cluster).
    if (ocr && (!read(bestI) || !tied.some((i) => read(i) && setPenalty(pack.refs[i]) === 0))) {
        const pIdx = getPackIndex(pack);
        const pg = pack.cl && pack.cl.length >= 2 * pack.n ? pack.cl[pack.n + bestI] : -1;
        const poolIdx = [
            ...(pg >= 0 && pIdx?.byPg ? (pIdx.byPg.get(pg) || []) : []),
            ...(bestBase && pIdx?.byBase ? (pIdx.byBase.get(bestBase) || []) : []),
        ];
        const hasQuery = !!(result.query?.lo && pack?.lo);
        let skipMultiArtUnhashed = false;
        if (!hasQuery && bestBase && pIdx?.byBase) {
            const arts = new Set();
            for (const x of (pIdx.byBase.get(bestBase) || [])) {
                const cx = pack.cl?.[x];
                arts.add(cx != null && cx >= 0 ? cx : `s:${x}`);
                if (arts.size > 6) { skipMultiArtUnhashed = true; break; }
            }
        }
        const fabExactCode = isFabPack && /^[A-Z]{3}\d{3}$/i.test(String(ocr.number || '').trim());
        for (const j of poolIdx) {
            if (!ok(j) || seen.has(j)) continue;
            if (!sameBaseOrFabFace(pack.refs[j]?.[1] || '') || !read(j)) continue;
            const dJ = distOf(j);
            if (dJ != null && !sameArt(j) && dJ - bestD > 2.5) continue;
            if (dJ == null && skipMultiArtUnhashed && !sameArt(j) && !fabExactCode) continue;
            seen.add(j);
            tied.push(j);
        }
    }
    // Denominator-only fallback for fraction games (Pokemon EN/JP): when OCR read a fraction like "62/187"
    // that doesn't exact-match any candidate (e.g. 082/187 had a 1-digit numerator slip), check if the
    // denominator (/187) uniquely identifies one tied candidate's denominator.
    const readDenom = (i) => {
        if (!ocrDenom) return false;
        const cNum = String(pack.refs[i]?.[2] || '');
        if (!cNum.includes('/')) return false;
        const cDen = cNum.split('/')[1]?.replace(/[^0-9]/g, '').replace(/^0+/, '') || '';
        return cDen !== '' && cDen === ocrDenom;
    };
    const uniqueDenomMatch = ocrDenom && !tied.some(read) && !readDenom(bestI)
        && tied.filter(readDenom).length === 1;

    const decidedDistOk = (j) => {
        if (j < 0) return false;
        if (sameArt(j)) return true;
        const dJ = distOf(j);
        if (dJ == null) return true;
        const sameBase = bestBase !== '' && baseName(pack.refs[j]?.[1] || '') === bestBase;
        const maxGap = sameBase ? (result.accepted ? 4.5 : 5.0) : (result.accepted ? 3.5 : 4.5);
        return dJ - bestD <= maxGap;
    };
    let decided = result.ocr?.decided_ref ? tied.find((i) => pack.refs[i][0] === result.ocr.decided_ref && decidedDistOk(i)) : undefined;
    if (decided == null && result.ocr?.decided_ref && !result.accepted) {
        const rival = result.top.find((t) => ok(t.i) && pack.refs[t.i][0] === result.ocr.decided_ref && decidedDistOk(t.i));
        if (rival) {
            tied.unshift(rival.i);
            seen.add(rival.i);
            decided = rival.i;
        }
    }
    if (decided == null && result.ocr?.decided_ref) {
        const j = getPackIndex(pack)?.byRef.get(result.ocr.decided_ref) ?? -1;
        const sameBaseCard = j >= 0 && baseName(pack.refs[j][1]) === baseName(pack.refs[bestI][1]);
        const allowCrossClusterOcr = !result.accepted || cluster == null || cluster < 0 || sameArt(j) || top.has(j) || sameBaseCard;
        if (j >= 0 && ok(j) && !seen.has(j) && allowCrossClusterOcr && sameBaseCard && decidedDistOk(j)) {
            tied.unshift(j);
            seen.add(j);
            decided = j;
        }
    }
    const wantKey = printingKey(prefer);
    const isPokemonPack = !pack?.game || pack.game === 'tcgp:3' || pack.game === 'tcgp:85' || pack.game === 'tcgt:6';
    const bestPat = isPokemonPack ? patternNameOf(bestTuple?.[1] || '') : '';
    const offers = (i) => {
        if (isPokemonPack) {
            const iPat = patternNameOf(pack.refs[i]?.[1] || '');
            if (iPat && iPat.toLowerCase() !== bestPat.toLowerCase()) return false;
        }
        return (pack.refs[i][7] || []).some((v) => printingKey(v.label) === wantKey);
    };
    const rank = (ids) => {
        if (!wantKey) return rankTies(pack, ids);
        const hasReg = ids.some((i) => setPenalty(pack.refs[i]) === 0);
        const eligible = (i) => offers(i) && !(hasReg && setPenalty(pack.refs[i]) >= 4);
        return [...rankTies(pack, ids.filter(eligible)), ...rankTies(pack, ids.filter((i) => !eligible(i)))];
    };
    // Penalty and NM price break visual ties only: a candidate whose own hash is more than TIE_D
    // (or promoMaxD when demoting a high-penalty promo/reprint of the exact same number) worse than bestI
    // stays behind bestI. Exclusive OCR matches (!read(bestI)) are never reverted by pinHashWinner.
    const pinHashWinner = (ids) => {
        if (!ids.length || ids[0] === bestI || !ids.includes(bestI)) return ids;
        const w = ids[0];
        const winnerD = distOf(w);
        if (winnerD == null) return ids;
        const wPen = setPenalty(pack.refs[w]);
        const wNum = pack.refs[w]?.[2] || '';
        // Never use NM price/set-rank tie-breaking to swap a worse-hash candidate ahead of bestI
        // when both share the same setPenalty and belong to different collector numbers / sets.
        if (winnerD > bestD && wPen === bestPen && bestNum && wNum && !numbersMatch(bestNum, wNum)) {
            return [bestI, ...ids.filter((i) => i !== bestI)];
        }
        const topCrowdedPromo = result.top.slice(0, 4).filter((t) => setPenalty(pack.refs[t.i]) >= 4).length >= 3;
        const maxMargin = (bestPen >= 4 && wPen < bestPen && bestNum && numbersMatch(pack.refs[w]?.[2], bestNum))
            ? (topCrowdedPromo ? 3.5 : promoMaxD)
            : (isFabRegularDemote(w) ? promoMaxD : TIE_D);
        if (!(winnerD - bestD > maxMargin)) {
            if (isFabDeckLead && bestFabPitch && !isFabRegularDemote(w)) {
                const samePitchReg = ids.filter((i) => isFabRegularDemote(i) && ((distOf(i) ?? bestD) - bestD <= promoMaxD));
                if (samePitchReg.length) {
                    const pick = samePitchReg.slice().sort((a, b) => (distOf(a) ?? bestD) - (distOf(b) ?? bestD))[0];
                    return [pick, ...ids.filter((i) => i !== pick)];
                }
            }
            return ids;
        }
        if (isFabDeckLead) {
            const samePitchReg = ids.filter((i) => isFabRegularDemote(i) && ((distOf(i) ?? bestD) - bestD <= promoMaxD));
            if (samePitchReg.length) {
                const pick = samePitchReg.slice().sort((a, b) => (distOf(a) ?? bestD) - (distOf(b) ?? bestD))[0];
                return [pick, ...ids.filter((i) => i !== pick)];
            }
        }
        return [bestI, ...ids.filter((i) => i !== bestI)];
    };
    const wantRarities = Array.isArray(rarities) && rarities.length ? new Set(rarities) : null;
    const matchesRarity = (i) => !wantRarities || wantRarities.has(rarityLabel(pack?.game, pack.refs[i]?.[5]));
    const tiedMatch = wantRarities ? tied.filter(matchesRarity) : null;
    const activeTied = tiedMatch?.length ? tiedMatch : tied;
    const activeDecided = (decided != null && (!tiedMatch?.length || matchesRarity(decided))) ? decided : undefined;
    const likelyPinsBest = result.best?.printing?.state === 'likely'
        && activeTied[0] === bestI
        && !(bestPen >= 4 && activeTied.some((i) => i !== bestI && ((setPenalty(pack.refs[i]) === 0 && bestNum && numbersMatch(pack.refs[i]?.[2], bestNum)) || isFabRegularDemote(i))));
    let ordered;
    if (activeDecided != null) ordered = [activeDecided, ...rank(activeTied.filter((i) => i !== activeDecided))];
    else if (ocr && activeTied.some(read)) {
        const readGroup = rank(activeTied.filter(read));
        const unreadGroup = rank(activeTied.filter((i) => !read(i)));
        ordered = (read(bestI) && activeTied.includes(bestI)) ? pinHashWinner([...readGroup, ...unreadGroup]) : [...readGroup, ...unreadGroup];
    } else if (uniqueDenomMatch && activeTied.some(readDenom)) {
        ordered = [...rank(activeTied.filter(readDenom)), ...rank(activeTied.filter((i) => !readDenom(i)))];
    } else if (likelyPinsBest) {
        ordered = [bestI, ...rank(activeTied.slice(1))];
    } else {
        ordered = pinHashWinner(rank(activeTied));
    }
    const regSibs = bestPen >= 4 && bestNum
        ? (result.best?.siblings || []).filter((i) => setPenalty(pack.refs[i]) === 0 && numbersMatch(pack.refs[i]?.[2], bestNum))
        : [];
    const swapListRival = (i) => {
        if (String(pack.game || '') !== 'tcgp:1' || i === bestI || !/^the list/i.test(pack.refs[i]?.[4] || '')) return [i];
        if (bestBase && baseName(pack.refs[i]?.[1] || '') !== bestBase) return [i];
        const baseSib = siblingsOf(pack, i, 8).find((j) => ok(j) && !/^the list/i.test(pack.refs[j]?.[4] || '') && setPenalty(pack.refs[j]) < setPenalty(pack.refs[i]));
        return baseSib != null ? [baseSib, i] : [i];
    };
    const rivals = uniq([...regSibs, ...result.top.flatMap((t) => swapListRival(t.i))]);
    ordered = ordered.filter(ok);
    let ids;
    if (wantRarities && tiedMatch.length) {
        ids = [...ordered.slice(0, result.accepted ? k : Math.min(3, k)), ...rivals.filter(matchesRarity)].slice(0, k);
    } else if (wantRarities && !result.accepted) {
        const closeMatching = [...ordered, ...rivals].filter((i) => {
            if (!matchesRarity(i)) return false;
            const dI = distOf(i);
            return dI != null && dI - bestD <= 1.5;
        });
        ids = closeMatching.length
            ? closeMatching.slice(0, k)
            : [...ordered.slice(0, Math.min(3, k)), ...rivals].slice(0, k);
    } else {
        ids = [...ordered.slice(0, result.accepted ? k : Math.min(3, k)), ...rivals].slice(0, k);
    }

    const lead = ids[0];
    return ids.map((i) => {
        const t = top.get(i);
        const realD = distOf(i);
        const d = realD ?? bestD;
        const decidedSame = i === activeDecided && (sameArt(i) || (bestBase !== '' && sameBaseOrFabFace(pack.refs[i]?.[1] || '')));
        const same = decidedSame || sameCard(i);
        return {
            ref: pack.refs[i][0],
            tuple: pack.refs[i],
            d,
            match_pct: decidedSame
                ? Math.max(t?.match_pct ?? 0, result.best?.match_pct ?? 0)
                : (t?.match_pct ?? (realD != null && Math.abs(realD - bestD) > 0.2 ? Math.max(0, Math.round(rivalConfidence(bestConf ?? 0, bestD, realD))) : result.best?.match_pct)),
            confidence: same ? bestConf : (t?.confidence ?? rivalConfidence(bestConf ?? 0, bestD, d)),
            printingState: i === lead ? (i === activeDecided ? 'likely' : (result.best?.printing?.state || null)) : null,
            ocr: read(i) ? ocr.number : '',
            siblings: siblingsOf(pack, i).map((j) => pack.refs[j]),
        };
    });
}

export function detailRefs(cands, limit = 40) {
    return [...new Set(cands.map((c) => c.ref))].slice(0, limit);
}

// Normal first, then the rest in catalog order. Catalog printings arrive alphabetically (Foil before Normal) with
// no primary flag, so the pack's primary variant (else Normal) marks the default.
function printingsFor(tuple, detail) {
    const variants = tuple[7] || [];
    let list;
    if (detail?.printings?.length) {
        const packPrimary = printingKey(variants.find((v) => v.primary)?.label);
        list = detail.printings.map((p) => ({ ...p, primary: !!packPrimary && printingKey(p.label) === packPrimary }));
    } else if (variants.length) {
        list = variants.map((v) => ({ key: v.label, label: v.label || 'Default', market_price: v.nm ?? null, sku_id: v.id || null, primary: !!v.primary }));
    } else {
        return [{ key: 'default', label: 'Default', market_price: detail?.market_price ?? null }];
    }
    const isNormal = (p) => printingKey(p.label) === 'normal';
    list = [...list.filter(isNormal), ...list.filter((p) => !isNormal(p))];
    if (!list.some((p) => p.primary) && isNormal(list[0])) list[0] = { ...list[0], primary: true };
    return list;
}

export function printingOptions(cand, details = {}) {
    const detail = details[cand.tuple[0]];
    return printingsFor(cand.tuple, detail).map((p) => ({ ref: cand.tuple[0], tuple: cand.tuple, printing: p, sibling: false, label: p.label }));
}

/** Comparable printing name: 'Holofoil' and 'Holo Foil' match; 'Any' / '' = no preference. */
export function printingKey(label) {
    const k = String(label || '').toLowerCase().replace(/[^a-z0-9]/g, '');
    if (!k || k === 'any') return '';
    if (k === 'holofoil') return 'holo';
    if (k === 'reverseholofoil') return 'reverseholo';
    return k;
}

/**
 * Index of the default printing: the preferred printing when this product has it; with no preference (Any), the
 * printing detected from the image (service /v1/printing, desktop.js autoPick) when offered; else preselect().
 */
export function defaultPrinting(options, details = {}, prefer = '', detected = '') {
    const preferKey = printingKey(prefer);
    const want = preferKey || printingKey(detected);
    if (want) {
        const i = options.findIndex((o) => printingKey(o.printing?.label || o.label) === want);
        if (i >= 0) return i;
        if (preferKey === 'holo') {
            const own = options.map((o) => (o.sibling ? '' : printingKey(o.printing?.label || o.label)));
            const detKey = printingKey(detected);
            const ownOpt = options.find((o) => !o.sibling);
            const abbr = String(details[ownOpt?.ref]?.group_abbr || ownOpt?.tuple?.[3] || '').toUpperCase();
            if (detKey === 'reverseholo' && abbr === 'MEE' && own.includes(detKey)) {
                return own.indexOf(detKey);
            }
            if ((detKey === '1steditionholofoil' || detKey === 'unlimitedholofoil')
                && own.includes('1steditionholofoil')
                && own.includes('unlimitedholofoil')) {
                return own.indexOf(detKey);
            }
            // Lorcana Cold Foil products offer ['Normal', 'Cold Foil'] with no 'Holofoil' option:
            // an explicit sidebar 'Holofoil' preference should select Cold Foil rather than falling back to Normal.
            if (own.includes('coldfoil')) {
                return own.indexOf('coldfoil');
            }
        }
        // Narrow FAB-style fallback: explicit generic 'Normal' / 'Rainbow Foil' preference matches a
        // unique '1st Edition ...' option only when every own-product option is 1st-Edition-qualified.
        if (preferKey === 'normal' || preferKey === 'rainbowfoil') {
            const own = options.filter((o) => !o.sibling);
            if (own.length && own.every((o) => /^1st\s+edition\s+/i.test(String(o.printing?.label || o.label || '').trim()))) {
                const matches = [];
                options.forEach((o, idx) => {
                    if (o.sibling) return;
                    const stripped = String(o.printing?.label || o.label || '').trim().replace(/^1st\s+edition\s+/i, '');
                    if (printingKey(stripped) === preferKey) matches.push(idx);
                });
                if (matches.length === 1) return matches[0];
            }
        }
    }
    return preselect(options, details);
}

export function preselect(options, details = {}) {
    const own = options.filter((o) => !o.sibling);
    const sku = details[own[0]?.ref]?.preselect_sku;
    if (sku) {
        const i = options.findIndex((o) => o.printing.sku_id === sku);
        if (i >= 0) return i;
    }
    const primary = options.findIndex((o) => !o.sibling && o.printing.primary);
    return primary >= 0 ? primary : 0;
}

export function describe(tuple, detail = null) {
    return {
        name: detail?.name || tuple[1] || tuple[0],
        number: detail?.number || tuple[2] || '',
        set: detail?.group_name || tuple[4] || '',
        abbr: detail?.group_abbr || tuple[3] || '',
        rarity: detail?.rarity || tuple[5] || '',
        image: refImage(tuple, detail) || detail?.image || '',
        overlay: detail?.overlay_label || '',
    };
}

/**
 * Pass-through Pokemon (%Ball%) / (Energy Symbol Pattern) / (Team Rocket) siblings from `details`
 * into `row.cands` right after the matched family lead, keeping up to `maxCands` (default 5: 1st result + remaining up to 4).
 * When `preferRef` is provided (e.g. from watermark detection), promotes that sibling to index 0.
 */
/** Allow mask is only meaningful with its pack (mirrors localmatch / image-scan guards). */
export function validAllow(pack, allow) {
    return allow && pack && allow.length >= pack.n ? allow : null;
}

function candAllowed(pack, allow, ref) {
    const a = validAllow(pack, allow);
    if (!a) return true;
    const i = getPackIndex(pack)?.byRef.get(ref) ?? -1;
    // Refs not in the client pack (e.g. manual catalog picks) cannot be indexed into `allow[i]` and must not be dropped.
    return i >= 0 ? !!a[i] : true;
}

export function expandVariantCandidates(cands, details = {}, maxCands = 5, preferRef = '', pack = null, allow = null, chosenIdx = 0) {
    if (!Array.isArray(cands) || !cands.length) return cands;
    details = details || {};
    if (preferRef && !candAllowed(pack, allow, preferRef)) preferRef = '';
    const chosenCand = cands[chosenIdx] || null;
    const out = [];
    const seen = new Set();
    const pushCand = (c) => {
        if (!c?.ref || seen.has(c.ref)) return;
        if (c !== chosenCand && !candAllowed(pack, allow, c.ref)) return;
        seen.add(c.ref);
        out.push(c);
    };
    const lead0 = cands[0];
    const base0 = baseName(lead0?.tuple?.[1] || details[lead0?.ref]?.name || '');
    for (const c of cands) {
        pushCand(c);
        const d = details[c?.ref];
        const sibs = d?.variant_siblings;
        if (!Array.isArray(sibs) || sibs.length < 2) continue;
        if (c !== lead0) {
            const bc = baseName(c?.tuple?.[1] || d?.name || '');
            const closeD = !(Number.isFinite(lead0?.d) && Number.isFinite(c?.d) && c.d - lead0.d > 2.5);
            if ((base0 && bc && bc !== base0) || !closeD) continue;
        }
        // Include any existing candidates from this same sibling family right after `c`, then any missing siblings
        for (const existing of cands) {
            if (existing?.ref && sibs.includes(existing.ref)) pushCand(existing);
        }
        for (const sRef of sibs) {
            if (seen.has(sRef)) continue;
            const sd = details[sRef];
            if (!sd) continue;
            const variants = (sd.printings || []).map((p, idx) => ({
                id: null,
                label: p.label || p.key || 'Default',
                nm: p.market_price ?? null,
                primary: idx === 0,
            }));
            const tuple = [
                sRef,
                sd.name || sRef,
                sd.number || '',
                sd.group_abbr || c.tuple?.[3] || '',
                sd.group_name || c.tuple?.[4] || '',
                sd.rarity || c.tuple?.[5] || '',
                sd.thumb || sd.image || '',
                variants,
            ];
            pushCand({
                ref: sRef,
                tuple,
                d: c.d,
                match_pct: c.match_pct,
                confidence: c.confidence,
                printingState: null,
                ocr: c.ocr || '',
                siblings: c.siblings || [],
            });
        }
    }
    if (preferRef) {
        const idx = out.findIndex((c) => c?.ref === preferRef);
        if (idx > 0) {
            const [picked] = out.splice(idx, 1);
            if (picked.printingState == null && out[0]?.printingState) {
                picked.printingState = out[0].printingState;
            }
            out.unshift(picked);
        } else if (idx < 0) {
            const pi = pack?.refs ? (getPackIndex(pack)?.byRef.get(preferRef) ?? -1) : -1;
            const sd = details[preferRef];
            if (pi >= 0 || sd) {
                const c0 = out[0] || cands[0];
                const packTuple = pi >= 0 ? [...pack.refs[pi]] : null;
                const variants = packTuple?.[7]?.length
                    ? packTuple[7]
                    : (sd?.printings || []).map((p, i) => ({
                        id: null,
                        label: p.label || p.key || 'Default',
                        nm: p.market_price ?? null,
                        primary: i === 0,
                    }));
                const tuple = packTuple || [
                    preferRef,
                    sd.name || c0?.tuple?.[1] || preferRef,
                    sd.number || '',
                    sd.group_abbr || '',
                    sd.group_name || '',
                    sd.rarity || c0?.tuple?.[5] || '',
                    sd.thumb || sd.image || '',
                    variants,
                ];
                out.unshift({
                    ref: preferRef,
                    tuple,
                    d: c0?.d,
                    match_pct: c0?.match_pct,
                    confidence: c0?.confidence,
                    printingState: c0?.printingState ?? null,
                    ocr: '',
                    siblings: pi >= 0 ? siblingsOf(pack, pi).map((j) => pack.refs[j]) : [],
                });
            }
        }
    }
    const sliced = out.slice(0, maxCands);
    // A same-number 2020 / 25th Anniversary printing sits in the scan's own list.
    // Sibling expansion was pushing it past the cap (Red-Eyes LC01-EN006).
    const yearRe = /\b(?:25th anniversary|2020|quarter century)\b/i;
    const leadNum = canonNumber(candNumber(out[0], details));
    const leadBlob = `${out[0]?.tuple?.[1] || ''} ${out[0]?.tuple?.[4] || ''} ${details[out[0]?.ref]?.group_name || ''}`;
    const leadYear = yearRe.test(leadBlob);
    const original = new Set(cands.map((c) => c?.ref).filter(Boolean));
    if (leadNum) {
        const yearAlt = out.find((c, i) => {
            if (i < sliced.length || !original.has(c?.ref)) return false;
            if (canonNumber(candNumber(c, details)) !== leadNum) return false;
            const blob = `${c.tuple?.[1] || ''} ${c.tuple?.[4] || ''} ${details[c.ref]?.name || ''} ${details[c.ref]?.group_name || ''}`;
            return yearRe.test(blob) !== leadYear;
        });
        if (yearAlt && !sliced.some((c) => c.ref === yearAlt.ref)) sliced[Math.max(0, maxCands - 1)] = yearAlt;
    }
    if (chosenCand?.ref && !sliced.some((c) => c.ref === chosenCand.ref)) {
        if (sliced.length >= maxCands) sliced[maxCands - 1] = chosenCand;
        else sliced.push(chosenCand);
    }
    return sliced;
}

const candNumber = (c, details = {}) => details?.[c?.ref]?.number || c?.tuple?.[2] || '';
const candBase = (c, details = {}) => baseName(c?.tuple?.[1] || details?.[c?.ref]?.name || '');

function candOffersPrefer(c, details, want) {
    if (!want || !c) return false;
    return printingOptions(c, details || {}).some((o) => printingKey(o.printing?.label || o.label) === want);
}

function lowestNmOf(tuple) {
    let lo = Infinity;
    for (const v of tuple?.[7] || []) if (Number.isFinite(v?.nm) && v.nm < lo) lo = v.nm;
    return lo;
}

/**
 * Refs that may take the lead under a non-Any printing preference: same card (base name) and same
 * collector number as the lead, and offering the preferred printing. Search order: the row's
 * candidates, then catalog variant siblings, then (unless restrictToCands) the lead's pack
 * printing group ordered by rankTies; abstains when distinct-set group rivals still tie.
 */
export function preferTargetRef(row, pack, prefer, { restrictToCands = false, rarities = null } = {}) {
    const want = printingKey(prefer);
    const cands = row?.cands || [];
    if (!want || !cands.length) return null;
    const details = row.details || {};
    const lead = cands[row.choice || 0] || cands[0];
    if (!lead || candOffersPrefer(lead, details, want)) return null;
    const base = candBase(lead, details);
    const num = candNumber(lead, details);
    if (!base) return null;
    const leadPat = patternNameOf(lead.tuple?.[1] || details[lead.ref]?.name || '', details[lead.ref]);
    const tupleOf = (cand, ref) => {
        if (cand?.tuple) return cand.tuple;
        const d = details[ref];
        if (d) return [ref, d.name || ref, d.number || '', d.group_abbr || '', d.group_name || '', d.rarity || ''];
        const pi = pack?.refs ? (getPackIndex(pack)?.byRef.get(ref) ?? -1) : -1;
        return pi >= 0 ? pack.refs[pi] : null;
    };
    const game = pack?.game || row?.game || '';
    const wantRarities = Array.isArray(rarities) && rarities.length ? new Set(rarities) : null;
    const leadMatchesRarity = wantRarities
        ? wantRarities.has(rarityLabel(game, details[lead.ref]?.rarity || lead.tuple?.[5] || ''))
        : false;
    const rarityOk = (ref, tuple) => {
        if (!leadMatchesRarity) return true;
        return wantRarities.has(rarityLabel(game, details[ref]?.rarity || tuple?.[5] || ''));
    };
    const leadPen = setPenalty(tupleOf(lead, lead.ref));
    const blocksPenJump = (cand, ref) => game !== 'tcgp:3' && leadPen === 0 && setPenalty(tupleOf(cand, ref)) >= 4;
    const allowedTargetPat = (targetName, targetRef) => {
        const tPat = patternNameOf(targetName, details[targetRef]);
        if (!tPat) return true;
        return Boolean(leadPat && tPat.toLowerCase() === leadPat.toLowerCase());
    };
    const sameCard = (name, number, ref = '') =>
        candBase({ tuple: [null, name] }, {}) === base
        && (!num || !number || numbersMatch(number, num))
        && allowedTargetPat(name, ref);
    for (const c of cands) {
        if (c !== lead && rarityOk(c.ref, c.tuple) && !blocksPenJump(c, c.ref) && sameCard(c.tuple?.[1] || details[c.ref]?.name || '', candNumber(c, details), c.ref) && candOffersPrefer(c, details, want)) return c.ref;
    }
    const sibRefs = details[lead.ref]?.variant_siblings || [];
    for (const ref of sibRefs) {
        if (ref === lead.ref) continue;
        const d = details[ref];
        const i = pack?.refs ? (getPackIndex(pack)?.byRef.get(ref) ?? -1) : -1;
        const tuple = i >= 0 ? pack.refs[i] : null;
        if (!rarityOk(ref, tuple)) continue;
        if (!sameCard(d?.name || tuple?.[1] || '', d?.number || tuple?.[2] || '', ref)) continue;
        const cand = { ref, tuple: tuple || [ref, d?.name || ref, d?.number || '', d?.group_abbr || '', d?.group_name || '', d?.rarity || '', d?.thumb || d?.image || '', []] };
        if (!blocksPenJump(cand, ref) && candOffersPrefer(cand, details, want)) return ref;
    }
    if (restrictToCands || !pack?.refs || !pack?.cl || pack.cl.length < 2 * pack.n) return null;
    const leadI = getPackIndex(pack)?.byRef.get(lead.ref) ?? -1;
    if (leadI < 0) return null;
    const pg = pack.cl[pack.n + leadI];
    if (pg == null || pg < 0) return null;
    // The group spans every same-name print (843 "Plains"): a numbered lead needs a numbered match, not a blank one.
    const groupIdx = (getPackIndex(pack)?.byPg.get(pg) || []).filter((j) => j !== leadI
        && (!num || pack.refs[j]?.[2])
        && rarityOk(pack.refs[j][0], pack.refs[j])
        && !blocksPenJump({ tuple: pack.refs[j] }, pack.refs[j][0])
        && sameCard(pack.refs[j]?.[1] || '', pack.refs[j]?.[2] || '', pack.refs[j]?.[0] || '')
        && candOffersPrefer({ ref: pack.refs[j][0], tuple: pack.refs[j] }, {}, want));
    if (!groupIdx.length) return null;
    const ordered = rankTies(pack, groupIdx);
    if (ordered.length > 1) {
        const [a, b] = ordered;
        const tie = setPenalty(pack.refs[a]) === setPenalty(pack.refs[b]) && lowestNmOf(pack.refs[a]) === lowestNmOf(pack.refs[b])
            && (pack.refs[a]?.[3] || pack.refs[a]?.[4]) !== (pack.refs[b]?.[3] || pack.refs[b]?.[4]);
        if (tie) return null;
    }
    return pack.refs[ordered[0]][0];
}

/**
 * Product-level printing preference: when the lead does not offer the preferred printing but a
 * same-card, same-number candidate does, that candidate takes the lead. A user preference is an
 * override of visual finish/pattern evidence, never of an OCR-decided different card.
 * Returns the new lead ref, or null when it abstains.
 */
export function switchToPrefer(row, pack, prefer, { allow = null, restrictToCands = false, rarities = null } = {}) {
    const want = printingKey(prefer);
    if (!want || !row?.cands?.length) return null;
    const lead = row.cands[row.choice || 0] || row.cands[0];
    if (candOffersPrefer(lead, row.details || {}, want)) return null;
    const targetRef = preferTargetRef(row, pack, prefer, { restrictToCands, rarities });
    if (!targetRef || targetRef === lead?.ref || farFromScan(row, pack, targetRef)) return null;
    if (row.ocrState === 'decided' || lead?.ocr) {
        // An OCR-decided lead may still switch to its same-set plain/pattern sibling with the
        // same collector number when the lead product lacks the preferred finish (e.g. ME: Ascended Heroes
        // Reverse-Holo-only pattern product -> Holofoil base product under prefer="Holofoil").
        const details = row.details || {};
        const targetCand = row.cands.find((c) => c.ref === targetRef);
        const leadSet = details[lead.ref]?.group_name || lead.tuple?.[4] || '';
        const targetSet = details[targetRef]?.group_name || targetCand?.tuple?.[4] || '';
        const sibs = details[lead.ref]?.variant_siblings || [];
        if (!(leadSet && leadSet === targetSet && sibs.includes(targetRef))) return null;
    }
    row.cands = expandVariantCandidates(row.cands, row.details || {}, 5, targetRef, pack, allow);
    const idx = row.cands.findIndex((c) => c.ref === targetRef);
    if (idx < 0) return null;
    if ('choice' in row) row.choice = idx;
    if (row.autoPrinting && printingKey(row.autoPrinting.label) !== want) delete row.autoPrinting;
    return targetRef;
}

/**
 * Post-match rarity scoping (mirrors Printing preference): scopes the row's candidates to hits
 * matching `rarities` (from existing same-card/close candidates, variant siblings, or the lead's
 * pack printing group within `farFromScan`). Falls back untouched when no hit matches.
 * Returns the new lead ref if the lead changed, or null otherwise.
 */
export function switchToRarity(row, pack, rarities, { allow = null, maxCands = 5 } = {}) {
    const want = Array.isArray(rarities) && rarities.length ? new Set(rarities) : null;
    if (!want || !row?.cands?.length) return null;
    const details = row.details || {};
    const game = pack?.game || row?.game || '';
    const lead = row.cands[row.choice || 0] || row.cands[0];
    if (!lead) return null;
    const mask = validAllow(pack, allow);
    const leadBase = candBase(lead, details);
    const leadNum = candNumber(lead, details);
    const leadD = Number.isFinite(lead.d) ? lead.d : null;
    const ocrDecided = Boolean(row.ocrState === 'decided' || lead.ocr);
    const matches = (ref, tuple) => want.has(rarityLabel(game, details[ref]?.rarity || tuple?.[5] || ''));

    const scoped = [];
    const seen = new Set();
    const pushCand = (c) => {
        if (!c?.ref || seen.has(c.ref)) return;
        seen.add(c.ref);
        scoped.push(c);
    };

    for (const c of row.cands) {
        if (!matches(c.ref, c.tuple)) continue;
        const sameCard = c === lead || (leadBase && candBase(c, details) === leadBase);
        const closeUnaccepted = !row.accepted && leadD != null && Number.isFinite(c.d) && c.d - leadD <= 1.5;
        if (sameCard || closeUnaccepted) pushCand(c);
    }

    const pIdx = pack?.refs ? getPackIndex(pack) : null;
    const synthCand = (ref, tuple) => {
        const d = details[ref];
        const variants = (d?.printings || []).map((p, idx) => ({
            id: null,
            label: p.label || p.key || 'Default',
            nm: p.market_price ?? null,
            primary: idx === 0,
        }));
        const t = tuple || [
            ref,
            d?.name || lead.tuple?.[1] || ref,
            d?.number || lead.tuple?.[2] || '',
            d?.group_abbr || lead.tuple?.[3] || '',
            d?.group_name || lead.tuple?.[4] || '',
            d?.rarity || '',
            d?.thumb || d?.image || '',
            variants,
        ];
        const pi = pIdx?.byRef.get(ref) ?? -1;
        const dRef = (pi >= 0 && row.query?.lo && pack?.lo) ? refDistance(pack, row.query, pi) : lead.d;
        return {
            ref,
            tuple: t,
            d: dRef ?? lead.d,
            match_pct: lead.match_pct,
            confidence: lead.confidence,
            printingState: null,
            siblings: pi >= 0 ? siblingsOf(pack, pi).map((j) => pack.refs[j]) : [],
            fromPack: true,
        };
    };

    const sibRefs = details[lead.ref]?.variant_siblings || [];
    for (const ref of sibRefs) {
        if (seen.has(ref) || !candAllowed(pack, mask, ref)) continue;
        const pi = pIdx?.byRef.get(ref) ?? -1;
        const tuple = pi >= 0 ? pack.refs[pi] : null;
        if (!matches(ref, tuple)) continue;
        const name = details[ref]?.name || tuple?.[1] || '';
        if (leadBase && baseName(name) !== leadBase) continue;
        if (farFromScan(row, pack, ref)) continue;
        pushCand(synthCand(ref, tuple));
    }

    if (leadBase && pack?.refs && pack?.cl && pack.cl.length >= 2 * pack.n) {
        const leadI = pIdx?.byRef.get(lead.ref) ?? -1;
        const pg = leadI >= 0 ? pack.cl[pack.n + leadI] : -1;
        if (pg != null && pg >= 0) {
            const extraIdx = (pIdx?.byPg.get(pg) || []).filter((j) => {
                const t = pack.refs[j];
                if (!t || seen.has(t[0])) return false;
                if (mask && !mask[j]) return false;
                if (!matches(t[0], t)) return false;
                if (baseName(t[1] || '') !== leadBase) return false;
                if (ocrDecided && leadNum && t[2] && !numbersMatch(t[2], leadNum)) return false;
                if (farFromScan(row, pack, t[0])) return false;
                return true;
            });
            for (const j of rankTies(pack, extraIdx)) {
                if (scoped.length >= maxCands) break;
                pushCand(synthCand(pack.refs[j][0], pack.refs[j]));
            }
        }
    }

    if (!scoped.length) return null;
    const prevRef = lead.ref;
    row.cands = scoped.slice(0, maxCands);
    if ('choice' in row) row.choice = 0;
    const nextRef = row.cands[0]?.ref || null;
    if (nextRef && nextRef !== prevRef) {
        if (row.autoPrinting && row.autoPrinting.ref !== nextRef) delete row.autoPrinting;
        return nextRef;
    }
    return null;
}

/**
 * True when the hash-ranked top (result.top, anchored on the printing re-rank lead result.best)
 * holds a same-printing-group family: at least two distinct sets within 2.0 bits of the lead.
 * Such a scan (e.g. Battlefield Promotion across WAR/JMP/2X2/J25) is a reviewable printing
 * question, not noise, even when the collector-number OCR did not decide it.
 */
export function printingFamilyTop(pack, result) {
    if (!pack?.refs || !result?.top?.length) return false;
    const leadI = result.best?.i ?? result.top[0].i;
    const lead = pack.refs[leadI];
    if (!lead) return false;
    const leadD = result.top.find((t) => t.i === leadI)?.d ?? result.best?.d;
    if (!Number.isFinite(leadD) || leadD > 12.5) return false;
    const n = pack.n;
    const pg = pack.cl && pack.cl.length >= 2 * n ? pack.cl[n + leadI] : -1;
    const base = baseName(lead[1]);
    const sets = new Set();
    let count = 0;
    for (const t of result.top) {
        const tuple = pack.refs[t.i];
        if (!tuple || !Number.isFinite(t.d) || Math.abs(t.d - leadD) > 2.0) continue;
        const same = (pg >= 0 && pack.cl[n + t.i] === pg) || baseName(tuple[1]) === base;
        if (!same) continue;
        count++;
        sets.add(tuple[3] || tuple[4] || '');
    }
    return count >= 2 && sets.size >= 2;
}

/** Same family test over stored candidates (tuples rebuilt from the pack), for the restore path. */
export function printingFamilyCands(cands) {
    if (!Array.isArray(cands) || cands.length < 2) return false;
    const lead = cands[0];
    const base = baseName(lead?.tuple?.[1] || '');
    if (!base) return false;
    const leadD = Number(lead.d);
    if (Number.isFinite(leadD) && leadD > 12.5) return false;
    const sets = new Set();
    let count = 0;
    for (const c of cands) {
        if (baseName(c?.tuple?.[1] || '') !== base) continue;
        if (Number.isFinite(leadD) && Number.isFinite(Number(c.d)) && Math.abs(Number(c.d) - leadD) > 2.0) continue;
        count++;
        sets.add(c.tuple?.[3] || c.tuple?.[4] || '');
    }
    return count >= 2 && sets.size >= 2;
}

/**
 * Single pre-display resolution pass shared by desktop and mobile:
 * expands catalog variant siblings and runs visual reprint + Pokemon watermark disambiguation
 * before the resolved card is displayed or persisted.
 * allow (with pack) is a hard constraint: excluded refs are purged on entry and no resolver may
 * introduce or promote one. prefer is a printing override (see switchToPrefer).
 * row.query (image-scan result.query) gates promotions: a ref whose own hash is more than FAR_D worse than
 * the scan's best d is a different picture (e.g. The List's greyscale DBL image) and may not take the lead.
 */
const FAR_D = 3.0;

/**
 * When the hash lead and another candidate share a name, read the collector line.
 * A unique collector number is enough (pre-M15 / core sets often have no set code).
 * A collector-line set code is enough when those candidates share a collector number.
 */
const MTG_TIGHT_COLLECTOR = [0.02, 0.90, 0.42, 0.095];
const MTG_LEGACY_REGION = [0.45, 0.94, 0.36, 0.055];

function mtgOcrMeta(row) {
    const details = row?.details || {};
    return (row?.cands || []).slice(0, 5).map((c) => ({
        ref: c.ref,
        name: details[c.ref]?.name || c.tuple?.[1] || '',
        number: details[c.ref]?.number || c.tuple?.[2] || '',
        set_abbr: details[c.ref]?.group_abbr || c.tuple?.[3] || '',
        group_name: details[c.ref]?.group_name || c.tuple?.[4] || '',
    }));
}

function combineMtgReads(parts) {
    const text = parts.map((p) => p.text).filter(Boolean).join('\n');
    let number = '';
    let conf = -1;
    for (const p of parts) {
        if (!p.number) continue;
        if ((p.conf || 0) >= conf) {
            number = p.number;
            conf = p.conf || 0;
        }
    }
    return { text, number, conf: conf < 0 ? 0 : conf };
}

function padRgba(img, pad) {
    const p = Math.max(0, pad | 0);
    if (!img?.data || !p) return img;
    const ch = img.channels || ((img.data.length / (img.width * img.height)) | 0) || 4;
    const w = img.width + p * 2;
    const h = img.height + p * 2;
    const data = new Uint8Array(w * h * ch);
    for (let y = 0; y < img.height; y++) {
        const src = (y * img.width) * ch;
        data.set(img.data.subarray(src, src + img.width * ch), ((y + p) * w + p) * ch);
    }
    return { data, width: w, height: h, channels: ch };
}

async function upscaleRgba(img, scale) {
    if (!img?.data || scale === 1) return img;
    const ch = img.channels || ((img.data.length / (img.width * img.height)) | 0);
    const tw = Math.round(img.width * scale);
    const th = Math.round(img.height * scale);
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.resizeImage) {
        const data = ncv.resizeImage(img.data, img.width, img.height, ch, tw, th, 2); // 2=INTER_CUBIC
        if (data) return { data, width: tw, height: th, channels: ch };
    }
    const { cv } = await import('../core/cv.js');
    if (!cv) return img;
    const type = ch === 4 ? cv.CV_8UC4 : ch === 1 ? cv.CV_8UC1 : cv.CV_8UC3;
    const src = new cv.Mat(img.height, img.width, type);
    const dst = new cv.Mat();
    try {
        src.data.set(img.data);
        cv.resize(src, dst, new cv.Size(tw, th), 0, 0, cv.INTER_CUBIC);
        return { data: new Uint8Array(dst.data), width: dst.cols, height: dst.rows, channels: ch };
    } finally {
        src.delete();
        dst.delete();
    }
}

async function ocrMtgCrop(card, region, scale) {
    let img = cropPixels(card, region);
    if (scale > 1 && img && (img.width < 420 || img.height < 120)) img = await upscaleRgba(img, scale);
    const { recognizeCorner } = await import('../core/ocr/engine.js');
    const ocr = await recognizeCorner(img, 'tcgp:1');
    return { text: ocr?.text || '', number: ocr?.number || '', conf: ocr?.conf || 0 };
}
function lineSpread(img, axis, at) {
    const w = img.width;
    const h = img.height;
    const ch = img.channels || ((img.data.length / (w * h)) | 0);
    const luma = (x, y) => {
        const o = (y * w + x) * ch;
        if (ch === 1) return img.data[o];
        return 0.299 * img.data[o] + 0.587 * img.data[o + 1] + 0.114 * img.data[o + 2];
    };
    let s = 0;
    let s2 = 0;
    let n = 0;
    if (axis === 'row') {
        const y = Math.max(0, Math.min(h - 1, at));
        for (let x = 0; x < w; x += 4) { const v = luma(x, y); s += v; s2 += v * v; n++; }
    } else {
        const x = Math.max(0, Math.min(w - 1, at));
        for (let y = 0; y < h; y += 4) { const v = luma(x, y); s += v; s2 += v * v; n++; }
    }
    const m = s / Math.max(1, n);
    return Math.sqrt(Math.max(0, s2 / Math.max(1, n) - m * m));
}

/**
 * Webcam tray shots (684xxx) leave a flat surround around the card. Fractional collector
 * crops then land on the tray. Returns the inner card, or the original pixels when the
 * photo is already the card. A bright white rim (luma > 200) and an underexposed flat
 * tray (the 684xxx surround sits near 150) both qualify.
 */
function trimScanTray(img) {
    if (!img?.data || !img.width || !img.height) return img;
    const w = img.width;
    const h = img.height;
    const TH = 16;
    let y0 = 0;
    while (y0 < h * 0.35 && lineSpread(img, 'row', y0) < TH) y0 += 4;
    let y1 = h - 1;
    while (y1 > h * 0.65 && lineSpread(img, 'row', y1) < TH) y1 -= 4;
    let x0 = 0;
    while (x0 < w * 0.35 && lineSpread(img, 'col', x0) < TH) x0 += 4;
    let x1 = w - 1;
    while (x1 > w * 0.65 && lineSpread(img, 'col', x1) < TH) x1 -= 4;
    const marginX = Math.min(x0, w - 1 - x1);
    const marginY = Math.min(y0, h - 1 - y1);
    const area = ((x1 - x0) * (y1 - y0)) / (w * h);
    if (marginX < w * 0.06 || marginY < h * 0.06 || area < 0.40 || area > 0.78) return img;
    const ch = img.channels || ((img.data.length / (w * h)) | 0);
    const luma = (x, y) => {
        const o = (y * w + x) * ch;
        if (ch === 1) return img.data[o];
        return 0.299 * img.data[o] + 0.587 * img.data[o + 1] + 0.114 * img.data[o + 2];
    };
    let sum = 0;
    let s2 = 0;
    let n = 0;
    const take = (x, y) => { const v = luma(x, y); sum += v; s2 += v * v; n++; };
    for (let x = 0; x < w; x += 6) { take(x, 2); take(x, h - 3); }
    for (let y = 0; y < h; y += 6) { take(2, y); take(w - 3, y); }
    const mean = sum / Math.max(1, n);
    const sd = Math.sqrt(Math.max(0, s2 / Math.max(1, n) - mean * mean));
    if (!(mean > 200 || (sd < 35 && mean > 110))) return img;
    const cw = x1 - x0;
    const chh = y1 - y0;
    const data = new Uint8Array(cw * chh * ch);
    for (let y = 0; y < chh; y++) {
        const src = ((y0 + y) * w + x0) * ch;
        data.set(img.data.subarray(src, src + cw * ch), y * cw * ch);
    }
    return { data, width: cw, height: chh, channels: ch };
}

async function loadScanPhoto(row) {
    let card = null;
    const photo = String(row?.photo || '');
    // Regression photos keep their camera pixels. A forced 600x840 squash drops the
    // collector line on a landscape shot. The desk warp does not set this hook.
    if (photo && typeof globalThis.nspDecodeScan === 'function') {
        try {
            const native = globalThis.nspDecodeScan(photo);
            if (native?.data && native.width && native.height) return native;
        } catch { /* fall through */ }
    }
    const pick = photo.match(/(?:photos|nsp-scan)\/(\d+)\.jpg/);
    if (pick && typeof globalThis.nspScanRgba === 'function') card = globalThis.nspScanRgba(pick[1], 600, 840);
    if (!card?.data && photo && typeof Image !== 'undefined' && typeof document !== 'undefined') {
        card = await new Promise((resolve) => {
            try {
                const img = new Image();
                img.onload = () => {
                    try {
                        const nw = img.naturalWidth || img.width || 600;
                        const nh = img.naturalHeight || img.height || 840;
                        const long = Math.max(nw, nh, 1);
                        const scale = long > 1200 ? (1200 / long) : 1;
                        const cw = Math.max(1, Math.round(nw * scale));
                        const ch = Math.max(1, Math.round(nh * scale));
                        const canvas = document.createElement('canvas');
                        canvas.width = cw;
                        canvas.height = ch;
                        const ctx = canvas.getContext('2d', { willReadFrequently: true });
                        ctx.drawImage(img, 0, 0, cw, ch);
                        const raw = ctx.getImageData(0, 0, cw, ch);
                        resolve(raw?.data ? { data: raw.data, width: cw, height: ch } : null);
                    } catch { resolve(null); }
                };
                img.onerror = () => resolve(null);
                img.src = photo;
            } catch { resolve(null); }
        });
    }
    return card?.data ? card : null;
}

// Pokemon corner OCR and the set-code pill read the same trimmed photo. A few recent photos only:
// a desk session holds hundreds of rows, and each native photo is ~1 MB of RGBA.
const scanCardCache = new Map();
const SCAN_CARD_CACHE_MAX = 4;

/** Trimmed native scan photo of a row (shared by the Pokemon corner OCR and set-code pill), or null. */
export function loadPokemonScanCard(row) {
    const photo = String(row?.photo || '');
    if (!photo) return Promise.resolve(null);
    let p = scanCardCache.get(photo);
    if (p) {
        scanCardCache.delete(photo);
    } else {
        p = loadScanPhoto(row).then((img) => (img?.data ? trimScanTray(img) : null)).catch(() => null);
        while (scanCardCache.size >= SCAN_CARD_CACHE_MAX) scanCardCache.delete(scanCardCache.keys().next().value);
    }
    scanCardCache.set(photo, p);
    return p;
}

/** Set-code pill read of a row's native scan photo ({polarity, ...}; polarity null = abstain). */
export async function pokemonScanPill(row) {
    const card = await loadPokemonScanCard(row);
    const t0 = typeof performance !== 'undefined' ? performance.now() : 0;
    let pill = null;
    try {
        pill = detectPokemonSetPillPolarity(card);
    } catch {
        pill = null;
    }
    if (typeof globalThis.nspPokeTrace === 'function') {
        globalThis.nspPokeTrace({ kind: 'pill', ...(pill || {}), ms: t0 ? performance.now() - t0 : null, w: card?.width, h: card?.height });
    }
    return pill;
}

const pillPrintingOf = (ref, printing, reason) => ({ ref, label: printing, conf: PILL_PRINTING_CONF, reason, pill: true });

/**
 * Read the Magic collector corner and return a same-name printing to promote, or null.
 * exhaustive reads every crop (primary, alt, 2× tight strip, pre-M15 copyright) so a
 * regression can cache them. The desk stops once the number or set code is decisive,
 * and only opens the copyright strip when the bottom-left still has no number.
 */
export async function readMtgCollectorOcr(row, { exhaustive = false } = {}) {
    const cands = row?.cands;
    if (!Array.isArray(cands) || cands.length < 2) return null;
    const layout = layoutFor('tcgp:1');
    if (!layout?.ocr) return null;
    const meta = mtgOcrMeta(row);
    const leadRef = cands[0]?.ref || '';
    if (judgeMtgCollectorOcr(meta, { leadRef }).sure) return null;

    // Seed from refineWithOcr when it already ran primary+alt OCR on this exact scan card.
    const ranPriorOcr = !exhaustive && Boolean(row?.ocrState && row.ocrState !== 'error');
    const hasPriorOcr = ranPriorOcr && Boolean(row?.ocrText || row?.ocrNumber);
    const parts = [];
    let judged = { ref: null, sure: false };
    if (hasPriorOcr) {
        parts.push({
            tag: 'primary',
            number: String(row.ocrNumber || ''),
            text: String(row.ocrText || ''),
            conf: (row.ocrConf != null && row.ocrConf !== '' && Number.isFinite(Number(row.ocrConf))) ? Number(row.ocrConf) : 0,
        });
        judged = judgeMtgCollectorReads(meta, parts, leadRef);
        if (judged.sure) {
            return { ...combineMtgReads(parts), parts, judged, leadRef };
        }
    }

    const card = (typeof globalThis.nspScanWarpView === 'function' && row?.photo ? globalThis.nspScanWarpView(row.photo) : null)
        || await loadScanPhoto(row);
    if (!card?.data && typeof card?.warpRoi !== 'function') return null;
    const prevPick = globalThis.nspOcrPickId;
    if (!prevPick) {
        const pick = String(row?.photo || '').match(/(\d+)\.jpg/);
        if (pick) globalThis.nspOcrPickId = pick[1];
    }
    const priorHadRead = Boolean(row?.ocrNumber || /\d/.test(String(row?.ocrText || '')));
    const priorFullRes = ranPriorOcr && priorHadRead && (
        (card.width || 0) >= 600
        || typeof card.warpRoi === 'function'
        || /^nsp-(?:scan|lane):\/\//.test(String(row?.photo || ''))
    );
    const steps = ranPriorOcr
        ? [
            ...(!priorFullRes ? [[MTG_TIGHT_COLLECTOR, 'tight2x', 2]] : []),
            ...(!row?.ocrLegacyChecked ? [[MTG_LEGACY_REGION, 'legacy2x', 2]] : []),
        ]
        : [
            [layout.region, 'primary', 1],
            ...(layout.altRegions || []).map((region) => [region, 'alt', 1]),
            [MTG_TIGHT_COLLECTOR, 'tight2x', 2],
            [MTG_LEGACY_REGION, 'legacy2x', 2],
        ];
    const leadMetaNum = String(meta.find((m) => m.ref === leadRef)?.number || '');
    const rivalHasFracOnLeadNum = Boolean(leadMetaNum && meta.some((m) => m.ref !== leadRef && String(m.number || '').includes('/') && listOrCollectorNumbersMatch(leadMetaNum, m.number)));
    try {
        for (const [region, tag, scale] of steps) {
            if (!exhaustive && judged.sure) break;
            if (!exhaustive && tag === 'legacy2x' && (
                parts.some((p) => p.number && p.number !== '0' && (p.conf || 0) >= 0.75)
                || (!rivalHasFracOnLeadNum && leadMetaNum && parts.some((p) => p.number && p.number !== '0' && listOrCollectorNumbersMatch(leadMetaNum, p.number)))
                || fractionsIn(parts.map((p) => p.text || '').join('\n')).length > 0
            )) break;
            const ocr = (!exhaustive && tag === 'tight2x' && row?._preMtgTight)
                ? row._preMtgTight
                : ((!exhaustive && tag === 'legacy2x' && row?._preMtgLegacy)
                    ? row._preMtgLegacy
                    : await ocrMtgCrop(card, region, scale));
            parts.push({ tag, ...ocr });
            judged = judgeMtgCollectorReads(meta, parts, leadRef);
        }
        const combined = combineMtgReads(parts);
        judged = judgeMtgCollectorReads(meta, parts, leadRef);
        return { ...combined, parts, judged, leadRef };
    } finally {
        if (!prevPick) globalThis.nspOcrPickId = prevPick;
    }
}

const MTG_PRE_EXODUS_NO_NUM_RE = /^(?:LEA|LEB|2ED|3ED|4ED|5ED|SUM|CHR|2PS|ARN|ATQ|LEG|DRK|FEM|ICE|HML|ALL|MIR|VIS|WTH|TMP|STH|ITP|REN|FBB|4BB)$/i;

async function mtgSetCodeOcrRef(row, thumb = null, pack = null) {
    // Fast skip when no non-far same-name rival can be separated by collector OCR (Prerelease/Promo Pack
    // or The List sharing the lead's number, or all candidates in 1993-1997 pre-Exodus sets without numbers).
    const lead0 = row.cands?.[0];
    if (lead0 && Array.isArray(row.cands) && row.cands.length >= 2) {
        const metaName = (c) => row.details?.[c.ref]?.name || c.tuple?.[1] || '';
        const metaNum = (c) => row.details?.[c.ref]?.number || c.tuple?.[2] || '';
        const metaAbbr = (c) => String(row.details?.[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase();
        const metaGroup = (c) => row.details?.[c.ref]?.group_name || c.tuple?.[4] || '';
        const isStamped = (c) => /\b(?:pre-?release|promo pack)\b/i.test(`${metaName(c)} ${metaGroup(c)}`);
        const isListCand = (c) => /^the list/i.test(metaGroup(c)) || metaAbbr(c) === 'LIST' || metaAbbr(c) === 'PLST';
        const isRetroCand = (c) => /\((?:retro\s+frame|old\s+border)\)/i.test(metaName(c));
        const leadBase = baseName(metaName(lead0));
        const leadNum = metaNum(lead0);
        const leadCode = metaAbbr(lead0);
        const sameNameRivals = row.cands.slice(1).filter((c) => baseName(metaName(c)) === leadBase && (!pack || !farFromScan(row, pack, c.ref)));
        if (!sameNameRivals.length) return null;
        if (MTG_PRE_EXODUS_NO_NUM_RE.test(leadCode) && !isRetroCand(lead0)
            && sameNameRivals.every((c) => MTG_PRE_EXODUS_NO_NUM_RE.test(metaAbbr(c)) && !isRetroCand(c))) {
            return null;
        }
        if (!isListCand(lead0) && !isStamped(lead0)) {
            const anyOcrSeparable = sameNameRivals.some((c) => {
                const rNum = metaNum(c);
                const rCode = metaAbbr(c);
                if (isListCand(c) || isStamped(c)) {
                    return Boolean(leadNum && rNum && !listOrCollectorNumbersMatch(leadNum, rNum));
                }
                return (leadNum !== rNum && !numbersMatch(leadNum, rNum)) || (leadCode !== rCode);
            });
            if (!anyOcrSeparable) return null;
        }
    }
    const read = await readMtgCollectorOcr(row).catch(() => null);
    if (read?.number && !row.ocrNumber) {
        row.ocrNumber = read.number;
        if (read.text && !row.ocrText) row.ocrText = read.text;
    }
    const ref = read?.judged?.ref || null;
    const lead = row.cands?.[0];
    // Prerelease & Promo Pack cards print the base set's code (RIX · EN); let Stage 3/variant handle those pairs.
    const isStampedLead = (r) => /\b(?:pre-?release|promo pack)\b/i.test(`${row.details?.[r]?.name || ''} ${row.details?.[r]?.group_name || ''}`);
    if (ref && lead && isStampedLead(lead.ref) && !isStampedLead(ref)
        && numbersMatch(row.details?.[lead.ref]?.number || lead.tuple?.[2], row.details?.[ref]?.number || row.cands.find((c) => c.ref === ref)?.tuple?.[2])) {
        return null;
    }
    // A List card prints its original set code (MH1 · EN), so the code cannot separate it from that printing.
    // Only the Planeswalker icon can: the read may leave The List when the scan has no icon.
    const isList = (r) => /^the list/i.test(row.details?.[r]?.group_name || '') || String(row.details?.[r]?.group_abbr || '').toUpperCase() === 'LIST';
    if (!ref || !lead || isList(ref) === isList(lead.ref)) return ref;
    if (isList(ref) || !thumb?.data) return null;
    const target = row.cands.find((c) => c.ref === ref);
    const [listRgba, baseRgba] = await Promise.all([
        loadRgba200(refImage(lead.tuple, row.details?.[lead.ref])),
        loadRgba200(refImage(target?.tuple, row.details?.[ref])),
    ]);
    const box = listRgba && baseRgba ? mtgListIconCheck(thumb.data, listRgba, baseRgba) : null;
    globalThis.nspListTrace?.({ ref, ...(box || { hit: false, cL: NaN, gain: NaN, stdQ: NaN, rngQ: NaN }), leave: 1 });
    if (!box || box.hit || box.cL >= 0.62) return null;
    return ref;
}

const MTG_LIST_LEAVE_MAX_CL = 0.5;

const COLLECTOR_OCR_GAMES = new Set(['tcgp:62', 'tcgp:71', 'tcgp:74', 'tcgp:89', 'tcgp:91', 'tcgt:42163']);

/**
 * Watch/upload saved `ocrn` only, and it is often empty. Read the scan photo and
 * promote the one same-name candidate whose printed code or set abbreviation is in that text.
 * A code that also fits the lead, or that fits two rivals, stays put.
 */
function collectorName(name) {
    return baseName(name).replace(/\s*\/+\s*/g, '/');
}

function normalizeCollectorOcr(text, game) {
    let s = String(text || '').toUpperCase();
    if (game === 'tcgp:62') {
        // LGS / HER / FAB prefixes. Paddle reads the G as 6 or 5, H as 3, B as 8.
        s = s.replace(/L65/g, 'LGS').replace(/LG5/g, 'LGS').replace(/H3R/g, 'HER').replace(/FA8/g, 'FAB');
    } else if (game === 'tcgp:89') {
        s = s.replace(/\bINI\b/g, 'UNL').replace(/\bUNI\b/g, 'UNL').replace(/\bJNL\b/g, 'UNL')
            .replace(/\b5FD\b/g, 'SFD').replace(/\bSFO\b/g, 'SFD').replace(/\bSED\b/g, 'SFD')
            .replace(/\b0GN\b/g, 'OGN').replace(/\bV3N\b/g, 'VEN')
            .replace(/\b([RT])[OQ](\d)\b/g, '$10$2');
    } else if (game === 'tcgt:42163') {
        s = s.replace(/KPDH([O0-9]{2})-/g, (_, n) => `KPDH${n.replace(/O/g, '0')}-`);
    }
    return s;
}

function matchCollectorLine(row, text, number) {
    const game = String(row?.game || '');
    text = normalizeCollectorOcr(text, game);
    const cands = row?.cands;
    if (!COLLECTOR_OCR_GAMES.has(game) || !Array.isArray(cands) || cands.length < 2) return null;
    const details = row.details || {};
    const lead = cands[0];
    const leadName = collectorName(details[lead.ref]?.name || lead.tuple?.[1] || '');
    if (!leadName) return null;
    const collectorNamesMatch = (candName) => {
        if (candName === leadName) return true;
        if ((game === 'tcgp:62' || game === 'tcgp:89') && candName.includes('/') && !leadName.includes('/')) {
            return candName.split('/').some((part) => part.trim() === leadName);
        }
        return false;
    };
    const pool = cands.slice(0, 5).filter((c) => collectorNamesMatch(collectorName(details[c.ref]?.name || c.tuple?.[1] || '')));
    if (pool.length < 2) return null;
    const blob = String(text || '').toUpperCase().replace(/\s+/g, ' ');
    const compact = blob.replace(/[^A-Z0-9]/g, '');
    if (compact.length < 3) return null;
    const numOf = (c) => String(details[c.ref]?.number || c.tuple?.[2] || '');
    const abbrOf = (c) => String(details[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase();
    const parsed = String(number || parseNumber(text, game) || '').toUpperCase();
    const parsedCanon = canonNumber(parsed);
    const leadNum = numOf(lead);
    const leadAbbr = abbrOf(lead);
    const leadCompactEarly = leadNum.toUpperCase().replace(/[^A-Z0-9]/g, '');
    const parsedCompact = String(parsed || '').replace(/[^A-Z0-9]/g, '');
    // canonNumber('R02') is 'R2'. Keep the raw token so a rune code still counts.
    const usableParsed = (parsed.length >= 3 && (/[A-Z]/.test(parsed) || parsed.includes('/')))
        || (game === 'tcgp:74' && /^\d{1,4}$/.test(parsed));
    const codeMatches = (num) => {
        if (!usableParsed || !num) return false;
        if (numbersMatch(parsed, num) || canonNumber(num) === parsedCanon) return true;
        if (game === 'tcgp:89' && num.includes('//')) {
            return num.split('//').some((part) => {
                const p = part.trim();
                return Boolean(p && (numbersMatch(parsed, p) || canonNumber(p) === parsedCanon));
            });
        }
        return false;
    };
    // "R01" is printed on every Fury Rune. A bare code that hits two rivals is not a
    // choice; "VEN · R01" is, because the set abbreviation is in the same line.
    const codeIsShared = pool.filter((c) => codeMatches(numOf(c))).length > 1;
    // EBP02-053 is the base printing of a lead printed EBP02-053SR. A short read is not a demotion.
    const leadRarityTail = /(?:SR|UR|AR|SEC)$/.test(leadCompactEarly)
        && parsedCompact.length >= 5
        && leadCompactEarly.startsWith(parsedCompact)
        && leadCompactEarly.length > parsedCompact.length;
    const leadParsed = leadRarityTail || (parsed && leadNum && (numbersMatch(parsed, leadNum) || canonNumber(leadNum) === parsedCanon));
    const stored = String(row?.ocrNumber || '').trim();
    // A collector code already on the row has to agree. Blessing of Aether's saved
    // LGS113 must not be replaced by a second read of LGS118.
    if (stored && parsed && !numbersMatch(stored, parsed)) return null;
    const hits = [];
    for (const c of pool) {
        if (c.ref === lead.ref) continue;
        const num = numOf(c);
        const abbr = abbrOf(c);
        const numCompact = num.toUpperCase().replace(/[^A-Z0-9]/g, '');
        let ok = false;
        if (codeMatches(num) && !leadParsed && !codeIsShared) ok = true;
        if (!ok && numCompact.length >= 5 && compact.includes(numCompact)) {
            const leadCompact = leadCompactEarly;
            const rivalIsLeadPrefix = leadCompact.startsWith(numCompact) && /(?:SR|UR|AR|SEC)$/.test(leadCompact);
            if (!rivalIsLeadPrefix && (!leadCompact || !compact.includes(leadCompact))) ok = true;
        }
        if (!ok && abbr.length >= 3 && abbr !== leadAbbr) {
            const re = new RegExp(`(?:^|[^A-Z0-9])${abbr}(?:[^A-Z0-9]|$)`);
            const numAgrees = usableParsed && num && (numbersMatch(parsed, num) || canonNumber(num) === parsedCanon);
            // "EB01" inside the shared collector number EB01-015 is not a set vote.
            // "SFD" next to rune code R02 is.
            const abbrInNumber = num.toUpperCase().replace(/[^A-Z0-9]/g, '').startsWith(abbr);
            if (!abbrInNumber && re.test(blob) && numAgrees) ok = true;
        }
        if (!ok && game === 'tcgp:71') {
            const promo = blob.match(/(\d{1,3})\s*\/\s*P\d\b/);
            const setMark = !promo ? blob.match(/EN\s*[·•*.\-]\s*(\d{1,2})\b/) : null;
            if (setMark && abbr === setMark[1] && leadAbbr !== setMark[1]) ok = true;
            const promoSet = /DLPC|PROMO/i.test(`${abbr} ${details[c.ref]?.group_name || c.tuple?.[4] || ''}`);
            if (promo && promoSet && canonNumber(num) === canonNumber(promo[1])) ok = true;
        }
        if (ok) hits.push(c.ref);
    }
    const uniq = [...new Set(hits)];
    return uniq.length === 1 ? uniq[0] : null;
}

async function collectorOcrRef(row) {
    if (!COLLECTOR_OCR_GAMES.has(String(row?.game || ''))) return null;
    const details = row?.details || {};
    const named = (row?.cands || []).slice(0, 5).map((c) => collectorName(details[c.ref]?.name || c.tuple?.[1] || ''));
    const sameCount = named.filter((n) => n && (n === named[0] || ((row.game === 'tcgp:62' || row.game === 'tcgp:89') && n.includes('/') && !named[0]?.includes('/') && n.split('/').some((p) => p.trim() === named[0])))).length;
    if (sameCount < 2) return null;
    if (row.ocrText || row.ocrNumber) {
        const existingHit = matchCollectorLine(row, row.ocrText || '', row.ocrNumber || '');
        if (existingHit) return existingHit;
    }
    const layout = layoutFor(row.game);
    if (!layout?.region) return null;
    const card = (typeof globalThis.nspScanWarpView === 'function' && row?.photo ? globalThis.nspScanWarpView(row.photo) : null)
        || await loadScanPhoto(row);
    if (!card?.data && typeof card?.warpRoi !== 'function') return null;
    try {
        const { cv } = await import('../core/cv.js');
        if (!cv) return null;
        const { recognizeCorner } = await import('../core/ocr/engine.js');
        const regions = [layout.region, ...(layout.altRegions || [])];
        // Camera frames keep the collector line in the last 1% of the photo, past
        // layout.region (it ends at 0.99). FAB promos print the code bottom-center.
        if (row.game === 'tcgp:89' || row.game === 'tcgp:91') {
            regions.push([0.0, 0.925, 0.50, 0.075]);
            // Rune photos clip the collector line to the last few percent ("VEN · R01").
            regions.push([0.0, 0.935, 0.48, 0.065]);
        }
        if (row.game === 'tcgp:62') {
            regions.push([0.18, 0.90, 0.64, 0.10]);
            // FAB prints MST001 / HER113 under the left type line, not in the center footer.
            regions.push([0.02, 0.93, 0.36, 0.07]);
        }
        const prevPick = globalThis.nspOcrPickId;
        if (!prevPick) {
            const pick = String(row?.photo || '').match(/(\d+)\.jpg/);
            if (pick) globalThis.nspOcrPickId = pick[1];
        }
        const readCrop = async (crop, scale) => {
            let img = crop;
            if (scale > 1) {
                const cap = 1100 / Math.max(crop.width, crop.height, 1);
                const s = Math.min(scale, Math.max(1, cap));
                if (s > 1.05) img = await upscaleRgba(crop, s);
            }
            if (!img?.data) return null;
            const padded = padRgba(img, 8);
            return recognizeCorner(padded, row.game);
        };
        try {
            for (let i = 0; i < regions.length; i++) {
                const crop = cropPixels(card, regions[i]);
                const scales = i === 0 ? [1, 2] : [2, 4];
                for (const scale of scales) {
                    const ocr = await readCrop(crop, scale);
                    const hit = ocr?.text ? matchCollectorLine(row, ocr.text, ocr.number || '') : null;
                    if (hit) return hit;
                }
            }
        } finally {
            if (!prevPick) globalThis.nspOcrPickId = prevPick;
        }
        return null;
    } catch {
        return null;
    }
}

const YGO_SETCODE_REGIONS = [
    [0.64, 0.692, 0.28, 0.048],
    [0.05, 0.888, 0.30, 0.042],
    ...YGO_OCR_REGIONS,
];
const YGO_OCR_CACHE_V = 6;
// A real set code ("MAMA-EN095", "LVAL-ENDE1"). Not "Winged-Beast" or "Spellcaster-Type".
const YGO_STRICT_CODE = /\b[A-Z0-9]{2,5}-[A-Z]{0,2}\d{2,4}[A-Z0-9]*\b/i;
// Foil misreads drop the digits ("LVAL-ENDEI", "MAMA-ENO95" still has a digit; "LVAL-ENDEI" does not).
const YGO_PLAUSIBLE_CODE = /^[A-Z0-9]{2,5}[-·.][A-Z0-9]{2,10}$/i;
const YGO_LOOSE_HYPHEN = /[A-Z0-9]{2,}-[A-Z0-9]{2,}/i;
const YGO_COMPACT_CODE = /^[A-Z]{2,}[A-Z0-9]{1,6}\d{2,4}[A-Z0-9]*$/i;

function ygoOcrPool(row) {
    const details = row?.details || {};
    const base0 = baseName(details[row.cands?.[0]?.ref]?.name || row.cands?.[0]?.tuple?.[1] || '');
    return (row?.cands || []).map((c) => ({
        ref: c.ref,
        number: details[c.ref]?.number || c.tuple?.[2] || '',
        name_id: baseName(details[c.ref]?.name || c.tuple?.[1] || '') === base0 ? 1 : 0,
    }));
}

function ygoCodeLines(text) {
    const out = [];
    for (const raw of String(text || '').split('\n')) {
        const line = raw.trim();
        if (!line) continue;
        // Foil misreads on Advanced/Duelist Edition ("CROS-ENAEI", "DUEA-ENDEI") turn trailing '1' into 'I'.
        const compact = line.replace(/\s+/g, '').replace(/([A-Z0-9]{2,5}-(?:EN)?(?:AE|DE))I\b/gi, '$11');
        if (YGO_STRICT_CODE.test(compact) || YGO_STRICT_CODE.test(line) || YGO_PLAUSIBLE_CODE.test(compact) || (compact.length <= 14 && YGO_COMPACT_CODE.test(compact))) {
            out.push(compact);
        }
    }
    return out;
}
const YGO_OCR_CACHE_PATH = '/tmp/nsp-ygo-ocr-cache.json';
let ygoOcrCache = null;

async function ygoOcrCacheMap() {
    if (ygoOcrCache) return ygoOcrCache;
    ygoOcrCache = {};
    if (typeof process === 'undefined' || !process.versions?.node) return ygoOcrCache;
    try {
        const { existsSync, readFileSync } = await import('node:fs');
        if (existsSync(YGO_OCR_CACHE_PATH)) ygoOcrCache = JSON.parse(readFileSync(YGO_OCR_CACHE_PATH, 'utf8'));
    } catch {
        ygoOcrCache = {};
    }
    return ygoOcrCache;
}

async function ygoOcrCacheWrite() {
    if (typeof process === 'undefined' || !process.versions?.node || !ygoOcrCache) return;
    try {
        const { writeFileSync } = await import('node:fs');
        writeFileSync(YGO_OCR_CACHE_PATH, JSON.stringify(ygoOcrCache));
    } catch { /* the cache is a rerun shortcut */ }
}

function ygoPickId(row) {
    const m = String(row?.photo || '').match(/(\d+)\.jpg/);
    return m ? m[1] : '';
}

async function readYugiohSetCode(row, pack = null, mask = null) {
    const id = ygoPickId(row);
    const cache = await ygoOcrCacheMap();
    const cached = id ? cache[id] : null;
    if (cached && typeof cached === 'object' && cached.v === YGO_OCR_CACHE_V) return cached.text || '';
    const card = (typeof globalThis.nspScanWarpView === 'function' && row?.photo ? globalThis.nspScanWarpView(row.photo) : null)
        || await loadScanPhoto(row);
    if (!card?.data && typeof card?.warpRoi !== 'function') return '';
    const { recognizeCorner } = await import('../core/ocr/engine.js');
    const prevPick = globalThis.nspOcrPickId;
    if (!prevPick && id) globalThis.nspOcrPickId = id;
    const pool = ygoOcrPool(row);
    if (pack?.refs) {
        const base0 = baseName(row.details?.[row.cands?.[0]?.ref]?.name || row.cands?.[0]?.tuple?.[1] || '');
        const baseList = base0 ? (getPackIndex(pack)?.byBase.get(base0) || []) : [];
        if (baseList.length) {
            const seen = new Set(pool.map((c) => c.ref));
            for (let k = 0; k < baseList.length; k++) {
                const j = baseList[k];
                if (mask && !mask[j]) continue;
                const t = pack.refs[j];
                if (!t?.[0] || seen.has(t[0])) continue;
                seen.add(t[0]);
                pool.push({ ref: t[0], number: t[2] || '', name_id: 1 });
            }
        }
    }
    const leadRef = row.cands?.[0]?.ref || '';
    const plausible = [];
    let text = '';
    try {
        const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
        const spawnOcr = typeof globalThis !== 'undefined' && typeof globalThis.nspSpawnOcr === 'function'
            ? globalThis.nspSpawnOcr
            : null;
        const parRec = typeof globalThis !== 'undefined' && typeof globalThis.nspParallelRecognize === 'function'
            ? globalThis.nspParallelRecognize
            : null;
        if (ncv?.prepDetBatch && YGO_SETCODE_REGIONS.length >= 2) {
            const { recognizeCornersBatch } = await import('../core/ocr/engine.js');
            const crops = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                const crop = padRgba(cropPixels(card, reg), 10);
                const long = Math.max(crop.width, crop.height, 1);
                const scale = Math.min(3, 1400 / long);
                return (scale > 1.2 ? await upscaleRgba(crop, scale) : crop) || crop;
            }));
            const ocrs = await recognizeCornersBatch(crops, 'tcgp:2');
            for (const ocr of ocrs) {
                if (!ocr?.text) continue;
                plausible.push(...ygoCodeLines(ocr.text));
                const hit = plausible.length ? matchYugiohCandidatesByOcr(pool, plausible) : null;
                if (hit && (ygoVerifiedFullCode(hit.reason) || (hit.decidedRef && hit.decidedRef !== leadRef && (hit.conf ?? 0) >= 0.78))) break;
            }
        } else if (spawnOcr && YGO_SETCODE_REGIONS.length >= 2) {
            const crops = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                const crop = padRgba(cropPixels(card, reg), 10);
                const long = Math.max(crop.width, crop.height, 1);
                const scale = Math.min(3, 1400 / long);
                return (scale > 1.2 ? await upscaleRgba(crop, scale) : crop) || crop;
            }));
            const sp = spawnOcr(crops, 'tcgp:2');
            if (sp) {
                try {
                    for (const p of sp.promises) {
                        const ocr = await p;
                        if (!ocr?.text) continue;
                        plausible.push(...ygoCodeLines(ocr.text));
                        const hit = plausible.length ? matchYugiohCandidatesByOcr(pool, plausible) : null;
                        if (hit && (ygoVerifiedFullCode(hit.reason) || (hit.decidedRef && hit.decidedRef !== leadRef && (hit.conf ?? 0) >= 0.78))) break;
                    }
                } finally {
                    sp.cancel();
                }
            }
        } else if (parRec && YGO_SETCODE_REGIONS.length >= 2) {
            const crops = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                const crop = padRgba(cropPixels(card, reg), 10);
                const long = Math.max(crop.width, crop.height, 1);
                const scale = Math.min(3, 1400 / long);
                return (scale > 1.2 ? await upscaleRgba(crop, scale) : crop) || crop;
            }));
            const ocrs = await parRec(crops, 'tcgp:2');
            for (const ocr of ocrs) {
                if (!ocr?.text) continue;
                plausible.push(...ygoCodeLines(ocr.text));
                const hit = plausible.length ? matchYugiohCandidatesByOcr(pool, plausible) : null;
                if (hit && (ygoVerifiedFullCode(hit.reason) || (hit.decidedRef && hit.decidedRef !== leadRef && (hit.conf ?? 0) >= 0.78))) break;
            }
        } else {
            for (const reg of YGO_SETCODE_REGIONS) {
                // Pad before the 3× scale. A 2× crop of the type line used to match
                // "Winged-Beast" / "Spellcaster-Type" and stop before the set-code row.
                let crop = padRgba(cropPixels(card, reg), 10);
                const long = Math.max(crop.width, crop.height, 1);
                const scale = Math.min(3, 1400 / long);
                const up = scale > 1.2 ? await upscaleRgba(crop, scale) : crop;
                const ocr = await recognizeCorner(up || crop, 'tcgp:2');
                if (!ocr?.text) continue;
                plausible.push(...ygoCodeLines(ocr.text));
                const hit = plausible.length ? matchYugiohCandidatesByOcr(pool, plausible) : null;
                if (hit && (ygoVerifiedFullCode(hit.reason) || (hit.decidedRef && hit.decidedRef !== leadRef && (hit.conf ?? 0) >= 0.78))) break;
            }
        }
        const plausHit = plausible.length ? matchYugiohCandidatesByOcr(pool, plausible) : null;
        let verifiedDirect = '';
        if (!ygoVerifiedFullCode(plausHit?.reason)) {
            const directCrops = ygoSetCodeCrops(card);
            if (directCrops.length) {
                const { recognizeDirectBatch } = await import('../core/ocr/engine.js');
                const directReads = await recognizeDirectBatch(directCrops, 'tcgp:2');
                verifiedDirect = ygoVerifiedSetCodeText(pool, directReads, row.cands);
            }
        }
        if (verifiedDirect) {
            text = verifiedDirect;
        } else if (plausHit && (ygoVerifiedFullCode(plausHit.reason) || (plausHit.decidedRef && plausHit.decidedRef !== leadRef && (plausHit.conf ?? 0) >= 0.78))) {
            text = plausible.join('\n');
        } else {
            // The 2× reader still switches the rows whose short foil text only
            // matches at that scale. It runs only when the padded read did not
            // name a different printing or verify a full set code.
            const blocks = [];
            if (ncv?.prepDetBatch && YGO_SETCODE_REGIONS.length >= 2) {
                const { recognizeCornersBatch } = await import('../core/ocr/engine.js');
                const crops2 = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                    const crop = cropPixels(card, reg);
                    return (await upscaleRgba(crop, 2)) || crop;
                }));
                const ocrs2 = await recognizeCornersBatch(crops2, 'tcgp:2');
                for (const ocr of ocrs2) {
                    if (!ocr?.text) continue;
                    blocks.push(ocr.text);
                    if (YGO_LOOSE_HYPHEN.test(ocr.text)) break;
                }
            } else if (spawnOcr && YGO_SETCODE_REGIONS.length >= 2) {
                const crops2 = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                    const crop = cropPixels(card, reg);
                    return (await upscaleRgba(crop, 2)) || crop;
                }));
                const sp2 = spawnOcr(crops2, 'tcgp:2');
                if (sp2) {
                    try {
                        for (const p of sp2.promises) {
                            const ocr = await p;
                            if (!ocr?.text) continue;
                            blocks.push(ocr.text);
                            if (YGO_LOOSE_HYPHEN.test(ocr.text)) break;
                        }
                    } finally {
                        sp2.cancel();
                    }
                }
            } else if (parRec && YGO_SETCODE_REGIONS.length >= 2) {
                const crops2 = await Promise.all(YGO_SETCODE_REGIONS.map(async (reg) => {
                    const crop = cropPixels(card, reg);
                    return (await upscaleRgba(crop, 2)) || crop;
                }));
                const ocrs2 = await parRec(crops2, 'tcgp:2');
                for (const ocr of ocrs2) {
                    if (!ocr?.text) continue;
                    blocks.push(ocr.text);
                    if (YGO_LOOSE_HYPHEN.test(ocr.text)) break;
                }
            } else {
                for (const reg of YGO_SETCODE_REGIONS) {
                    const crop = cropPixels(card, reg);
                    const up = await upscaleRgba(crop, 2);
                    const ocr = await recognizeCorner(up || crop, 'tcgp:2');
                    if (!ocr?.text) continue;
                    blocks.push(ocr.text);
                    if (YGO_LOOSE_HYPHEN.test(ocr.text)) break;
                }
            }
            text = blocks.filter((line) => YGO_LOOSE_HYPHEN.test(line) || line.length <= 16).join('\n');
        }
    } finally {
        if (!prevPick) globalThis.nspOcrPickId = prevPick;
    }
    if (id) {
        cache[id] = { v: YGO_OCR_CACHE_V, text };
        await ygoOcrCacheWrite();
    }
    return text;
}

function ygoHasDifferentCode(row) {
    const lead = canonNumber(row.details?.[row.cands[0]?.ref]?.number || row.cands[0]?.tuple?.[2] || '');
    if (!lead) return false;
    return row.cands.slice(1, 8).some((c) => {
        const n = canonNumber(row.details?.[c.ref]?.number || c.tuple?.[2] || '');
        return n && n !== lead;
    });
}

function ygoSavedOcrAgreesLead(row) {
    const leadNum = row.details?.[row.cands[0]?.ref]?.number || row.cands[0]?.tuple?.[2] || '';
    const saved = String(row.ocrNumber || row.cands[0]?.ocr || '').trim();
    return !!(saved && leadNum && numbersMatch(saved, leadNum));
}

async function readYugiohEditionOcr(row) {
    const card = (typeof globalThis.nspScanWarpView === 'function' && row?.photo ? globalThis.nspScanWarpView(row.photo) : null)
        || await loadScanPhoto(row);
    if (!card?.data && typeof card?.warpRoi !== 'function') return null;
    const { recognizeCorner, recognizeCornersBatch } = await import('../core/ocr/engine.js');
    const prevPick = globalThis.nspOcrPickId;
    const id = ygoPickId(row);
    if (!prevPick && id) globalThis.nspOcrPickId = id;
    try {
        const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
        const spawnOcr = typeof globalThis !== 'undefined' && typeof globalThis.nspSpawnOcr === 'function'
            ? globalThis.nspSpawnOcr
            : null;
        const parRec = typeof globalThis !== 'undefined' && typeof globalThis.nspParallelRecognize === 'function'
            ? globalThis.nspParallelRecognize
            : null;
        const firstEdRe = /\b1(?:st|s|t)?\s*[*•·.]?\s*ed(?:ition)?\b/i;
        const limitedEdRe = /\blimited\s*[*•·.]?\s*ed(?:ition)?\b/i;
        const detectEdText = (txt) => {
            if (!txt) return null;
            if (limitedEdRe.test(txt)) return 'Limited Edition';
            if (firstEdRe.test(txt)) return '1st Edition';
            return null;
        };
        let bot = '', classic = '', classicLow = '';
        let ranAllThree = false;
        if (ncv?.prepDetBatch) {
            const regs = [
                [0.05, 0.90, 0.55, 0.10],
                [0.06, 0.695, 0.34, 0.090],
            ];
            const crops = await Promise.all(regs.map(async (reg) => {
                const c = cropPixels(card, reg);
                if (c && c.width >= 200 && c.height >= 56) return c;
                return (await upscaleRgba(c, 2)) || c;
            }));
            const [r0, r1] = await recognizeCornersBatch(crops, 'tcgp:2');
            bot = String(r0?.text || '');
            const botEd0 = detectEdText(bot);
            if (botEd0) return { edition: botEd0, reason: 'ygo_edition_ocr', conf: 0.96 };
            classic = String(r1?.text || '');
            classicLow = '';
            ranAllThree = true;
        } else if (spawnOcr) {
            const regs = [
                [0.05, 0.90, 0.55, 0.10],
                [0.06, 0.695, 0.34, 0.070],
                [0.06, 0.715, 0.34, 0.070],
            ];
            const crops = await Promise.all(regs.map(async (reg) => {
                const c = cropPixels(card, reg);
                return (await upscaleRgba(c, 2)) || c;
            }));
            const sp = spawnOcr(crops, 'tcgp:2');
            if (sp) {
                try {
                    const r0 = await sp.promises[0];
                    bot = String(r0?.text || '');
                    const botEd0 = detectEdText(bot);
                    if (botEd0) return { edition: botEd0, reason: 'ygo_edition_ocr', conf: 0.96 };
                    const r1 = await sp.promises[1];
                    classic = String(r1?.text || '');
                    const classicEd0 = detectEdText(classic);
                    if (classicEd0) return { edition: classicEd0, reason: 'ygo_edition_ocr', conf: 0.96 };
                    const r2 = await sp.promises[2];
                    classicLow = String(r2?.text || '');
                } finally {
                    sp.cancel();
                }
            }
        } else if (parRec) {
            const regs = [
                [0.05, 0.90, 0.55, 0.10],
                [0.06, 0.695, 0.34, 0.070],
                [0.06, 0.715, 0.34, 0.070],
            ];
            const crops = await Promise.all(regs.map(async (reg) => {
                const c = cropPixels(card, reg);
                return (await upscaleRgba(c, 2)) || c;
            }));
            const [r0, r1, r2] = await parRec(crops, 'tcgp:2');
            bot = String(r0?.text || '');
            classic = String(r1?.text || '');
            classicLow = String(r2?.text || '');
        } else {
            const read = async (reg) => {
                const c = cropPixels(card, reg);
                const up = await upscaleRgba(c, 2);
                const r = await recognizeCorner(up || c, 'tcgp:2');
                return String(r?.text || '');
            };
            bot = await read([0.05, 0.90, 0.55, 0.10]);
        }
        const botEd = detectEdText(bot);
        if (botEd) {
            return { edition: botEd, reason: 'ygo_edition_ocr', conf: 0.96 };
        }
        if (!ranAllThree && !spawnOcr && !parRec) {
            const c = cropPixels(card, [0.06, 0.695, 0.34, 0.070]);
            const up = await upscaleRgba(c, 2);
            classic = String((await recognizeCorner(up || c, 'tcgp:2'))?.text || '');
        }
        const classicEd = detectEdText(classic);
        if (classicEd) {
            return { edition: classicEd, reason: 'ygo_edition_ocr', conf: 0.96 };
        }
        if (!ranAllThree && !spawnOcr && !parRec) {
            const c = cropPixels(card, [0.06, 0.715, 0.34, 0.070]);
            const up = await upscaleRgba(c, 2);
            classicLow = String((await recognizeCorner(up || c, 'tcgp:2'))?.text || '');
        }
        const classicLowEd = detectEdText(classicLow);
        if (classicLowEd) {
            return { edition: classicLowEd, reason: 'ygo_edition_ocr', conf: 0.96 };
        }
        const hasPasscode = /\b\d{7,8}\b/.test(bot);
        const modernPasscodeUnlimited = /\b\d{8}\b/.test(bot) && !/1st|edition|ditio/i.test(bot);
        // Classic ©1996 KAZUKI TAKAHASHI cards print 1st Edition under the art, never in the bottom footer.
        const hasModernBot = hasPasscode
            && !/1996|kazuki|takahashi/i.test(bot)
            && /(?:20[12]\d|studio|shueisha|[A-Z]{3,5}-[A-Z]{2}\d{2,3})/i.test(bot);
        const classicHitType = /(?:spellcaster|warrior|dragon|fiend|zombie|machine|aqua|pyro|rock|winged|beast|insect|dino|fairy|cyberse|wyrm|illusion|xyz|synchro|fusion|link|pendulum|effect)/i.test(classic);
        if (hasModernBot || classicHitType) {
            return { edition: 'Unlimited', reason: 'ygo_edition_ocr_unlimited', conf: 0.9, modernPasscodeUnlimited };
        }
        if (modernPasscodeUnlimited) {
            return { edition: null, reason: 'ygo_passcode_no_1st', conf: 0.85, modernPasscodeUnlimited: true };
        }
        return null;
    } catch {
        return null;
    } finally {
        if (!prevPick) globalThis.nspOcrPickId = prevPick;
    }
}

async function readYugiohCopyrightYearOcr(row) {
    const card = (typeof globalThis.nspScanWarpView === 'function' && row?.photo ? globalThis.nspScanWarpView(row.photo) : null)
        || await loadScanPhoto(row);
    if (!card?.data && typeof card?.warpRoi !== 'function') return '';
    const { recognizeCorner } = await import('../core/ocr/engine.js');
    const prevPick = globalThis.nspOcrPickId;
    const id = ygoPickId(row);
    if (!prevPick && id) globalThis.nspOcrPickId = id;
    try {
        const c = padRgba(cropPixels(card, YGO_COPYRIGHT_OCR_REGION), 8);
        const up = await upscaleRgba(c, 2);
        const r = await recognizeCorner(up || c, 'tcgp:2');
        const raw = String(r?.text || '');
        if (parseYugiohCopyrightYear(raw)) return raw;
        const crops = ygoCopyrightCrops(card);
        if (!crops.length) return raw;
        const { recognizeDirectBatch } = await import('../core/ocr/engine.js');
        const reads = await recognizeDirectBatch(crops, 'tcgp:2');
        return [raw, ...reads.map((x) => String(x?.text || ''))].filter(Boolean).join('\n');
    } catch {
        return '';
    } finally {
        if (!prevPick) globalThis.nspOcrPickId = prevPick;
    }
}

async function ygoOcrVoteAgrees(row, thumb, ref) {
    if (!thumb?.data || !ref) return false;
    const qFeat = extractReprintFeatures(thumb.data);
    if (!qFeat?.hp1) return false;
    const featOf = async (c) => {
        if (!c?.ref) return null;
        const src = row.details?.[c.ref]?.image || c.tuple?.[6] || (String(c.ref).startsWith('p:') ? `https://cdn.tcgtracking.com/product/${c.ref.slice(2)}_400w.jpg` : '');
        if (!src) return null;
        const rgba = await loadRgba200(src);
        return rgba ? extractReprintFeatures(rgba) : null;
    };
    const lead = row.cands[0];
    const target = row.cands.find((c) => c.ref === ref);
    const [aF, bF] = await Promise.all([featOf(lead), featOf(target)]);
    if (!aF?.hp1 || !bF?.hp1) return false;
    const yv = ygoSetCodeVote2(qFeat, aF, bF);
    return yv.v > 0.05 || yv.stdD > 0.05 || yv.lnkD > 0.04;
}

// Median luma of the outer ring of a 200×280 RGBA card, corners skipped. Black border ≈ 0–40, white ≈ 200–240.
function borderLuma(px) {
    if (!px || px.length < 200 * 280 * 4) return null;
    const v = [];
    const at = (x, y) => {
        const i = (y * 200 + x) * 4;
        v.push(0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2]);
    };
    for (let y = 28; y < 252; y += 2) for (let x = 0; x < 7; x++) { at(x, y); at(199 - x, y); }
    for (let x = 20; x < 180; x += 2) for (let y = 0; y < 7; y++) { at(x, y); at(x, 279 - y); }
    v.sort((a, b) => a - b);
    const med = v[v.length >> 1];
    if (med >= 38 && med < 80) {
        let innerRingS = 0, innerRingN = 0, innerChrS = 0, ruleMin = 255;
        for (let y = 40; y <= 220; y += 2) {
            let rowMin = 255;
            for (let x = 9; x <= 13; x++) {
                const i = (y * 200 + x) * 4;
                innerRingS += 0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2];
                innerChrS += Math.max(px[i], px[i + 1], px[i + 2]) - Math.min(px[i], px[i + 1], px[i + 2]);
                innerRingN++;
            }
            for (let x = 13; x <= 18; x++) {
                const i = (y * 200 + x) * 4;
                const l = 0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2];
                if (l < rowMin) rowMin = l;
            }
            if (rowMin < ruleMin) ruleMin = rowMin;
        }
        if (innerRingS / innerRingN >= 168 && innerChrS / innerRingN <= 32 && ruleMin <= 70) {
            return innerRingS / innerRingN;
        }
    }
    return med;
}

const borderClass = (l) => (l == null ? 0 : l >= 170 ? 1 : l <= 60 ? -1 : 0);

function isInnerCroppedWarp(px) {
    if (!px || px.length < 200 * 280 * 4) return false;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.isInnerCropped200) return Boolean(ncv.isInnerCropped200(px));
    let innerSides = 0, darkRuleSides = 0, whiteSides = 0;
    for (const side of [0, 1, 2, 3]) {
        const oL = [], oC = [], iL = [];
        if (side < 2) {
            for (let y = 32; y < 248; y += 2) {
                for (let d = 2; d <= 6; d++) {
                    const x = side === 0 ? d : 199 - d;
                    const p = (y * 200 + x) * 4;
                    oL.push(0.299 * px[p] + 0.587 * px[p + 1] + 0.114 * px[p + 2]);
                    oC.push(Math.max(px[p], px[p + 1], px[p + 2]) - Math.min(px[p], px[p + 1], px[p + 2]));
                }
                for (let d = 10; d <= 15; d++) {
                    const x = side === 0 ? d : 199 - d;
                    const p = (y * 200 + x) * 4;
                    iL.push(0.299 * px[p] + 0.587 * px[p + 1] + 0.114 * px[p + 2]);
                }
            }
        } else {
            for (let x = 24; x < 176; x += 2) {
                for (let d = 2; d <= 6; d++) {
                    const y = side === 2 ? d : 279 - d;
                    const p = (y * 200 + x) * 4;
                    oL.push(0.299 * px[p] + 0.587 * px[p + 1] + 0.114 * px[p + 2]);
                    oC.push(Math.max(px[p], px[p + 1], px[p + 2]) - Math.min(px[p], px[p + 1], px[p + 2]));
                }
                for (let d = 10; d <= 15; d++) {
                    const y = side === 2 ? d : 279 - d;
                    const p = (y * 200 + x) * 4;
                    iL.push(0.299 * px[p] + 0.587 * px[p + 1] + 0.114 * px[p + 2]);
                }
            }
        }
        oL.sort((a, b) => a - b);
        oC.sort((a, b) => a - b);
        iL.sort((a, b) => a - b);
        const mOL = oL[oL.length >> 1], mOC = oC[oC.length >> 1], mIL = iL[iL.length >> 1];
        if (mOL >= 170 && mOC < 35) whiteSides++;
        else if (mOL <= 70 && mOC <= 18) darkRuleSides++;
        else if (mOL >= 72 && mOC >= 18 && Math.abs(mIL - mOL) <= 35) innerSides++;
    }
    return innerSides >= 3 && whiteSides === 0 && darkRuleSides === 0;
}

function padInnerCropToWhite200(px) {
    const out = new Uint8ClampedArray(200 * 280 * 4);
    const padX = 9, padY = 12;
    const iw = 200 - 2 * padX, ih = 280 - 2 * padY;
    for (let y = 0; y < 280; y++) {
        for (let x = 0; x < 200; x++) {
            const o = (y * 200 + x) * 4;
            if (x < padX - 2 || x >= 200 - padX + 2 || y < padY - 2 || y >= 280 - padY + 2) {
                out[o] = 238; out[o + 1] = 238; out[o + 2] = 238; out[o + 3] = 255;
            } else if (x < padX || x >= 200 - padX || y < padY || y >= 280 - padY) {
                out[o] = 20; out[o + 1] = 20; out[o + 2] = 20; out[o + 3] = 255;
            } else {
                const sx = Math.min(199, Math.floor(((x - padX + 0.5) * 200) / iw));
                const sy = Math.min(279, Math.floor(((y - padY + 0.5) * 280) / ih));
                const si = (sy * 200 + sx) * 4;
                out[o] = px[si]; out[o + 1] = px[si + 1]; out[o + 2] = px[si + 2]; out[o + 3] = 255;
            }
        }
    }
    return out;
}

function goldRingMetrics200(px, xs, xe, ys, ye) {
    const l = [], yb = [], rg = [];
    const sides = [[], [], [], []];
    const at = (x, y, s) => {
        const i = (y * 200 + x) * 4;
        const r = px[i], g = px[i + 1], b = px[i + 2];
        const lv = 0.299 * r + 0.587 * g + 0.114 * b;
        const ybv = 0.5 * (r + g) - b;
        const rgv = r - g;
        l.push(lv); yb.push(ybv); rg.push(rgv);
        sides[s].push(ybv);
    };
    for (let y = 28; y < 252; y += 2) for (let x = xs; x <= xe; x++) { at(x, y, 0); at(199 - x, y, 1); }
    for (let x = 20; x < 180; x += 2) for (let y = ys; y <= ye; y++) { at(x, y, 2); at(x, 279 - y, 3); }
    const medOf = (a) => { const s = a.slice().sort((x, y) => x - y); return s[s.length >> 1]; };
    const stdOf = (a) => {
        let m = 0;
        for (let i = 0; i < a.length; i++) m += a[i];
        m /= (a.length || 1);
        let v = 0;
        for (let i = 0; i < a.length; i++) v += (a[i] - m) ** 2;
        return Math.sqrt(v / (a.length || 1));
    };
    let hits = 0;
    for (let i = 0; i < l.length; i++) {
        const lv = l[i], ybv = yb[i], rgv = rg[i];
        if (lv >= 55 && lv <= 176
            && ybv >= Math.max(22, 0.30 * lv)
            && rgv >= Math.max(8, 0.10 * lv)
            && rgv <= Math.max(42, 0.45 * lv)) hits++;
    }
    const sideMeds = sides.map(medOf).sort((a, b) => a - b);
    return {
        medL: medOf(l),
        medYB: medOf(yb),
        medRG: medOf(rg),
        stdL: stdOf(l),
        stdYB: stdOf(yb),
        minSideYB: sideMeds[0],
        secondSideYB: sideMeds[1],
        frac35: hits / (l.length || 1),
    };
}

function isGoldBorderRing(s) {
    if (!(s.medL >= 60 && s.medL <= 168)) return false;
    if (!(s.medYB >= Math.max(26, 0.33 * s.medL))) return false;
    if (!(s.medRG >= Math.max(10, 0.11 * s.medL) && s.medRG <= Math.max(38, 0.40 * s.medL))) return false;
    const sidesOk = s.minSideYB >= Math.max(18, 0.22 * s.medL)
        || (s.secondSideYB >= Math.max(32, 0.34 * s.medL) && s.minSideYB >= -25 && s.frac35 >= 0.58);
    return sidesOk && s.stdL <= 40 && s.stdYB <= 34 && s.frac35 >= (s.minSideYB >= 18 ? 0.70 : 0.58);
}

export function isGoldBorder200(px) {
    if (!px || px.length < 200 * 280 * 4) return false;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.isGoldBorder200) return ncv.isGoldBorder200(px);
    if (isGoldBorderRing(goldRingMetrics200(px, 2, 7, 2, 7))) return true;
    // Slightly inset ring handles thin 2-3px flatbed white margins & corner drop-shadows.
    if (isGoldBorderRing(goldRingMetrics200(px, 4, 8, 4, 8))) return true;
    // Flatbed white-margin fallback when outer 1..4 rim is neutral bright white.
    const rim = goldRingMetrics200(px, 1, 4, 1, 4);
    if (rim.medL >= 175 && Math.abs(rim.medYB) <= 15) {
        if (isGoldBorderRing(goldRingMetrics200(px, 8, 12, 8, 12))) return true;
    }
    return false;
}

function packHashDist(pack, idxA, idxB) {
    if (!pack?.lo || !pack?.hi || idxA < 0 || idxB < 0) return Infinity;
    const oA = idxA * 36, oB = idxB * 36;
    const pop32 = (v) => {
        v = v - ((v >>> 1) & 0x55555555);
        v = (v & 0x33333333) + ((v >>> 2) & 0x33333333);
        return (((v + (v >>> 4)) & 0x0F0F0F0F) * 0x01010101) >>> 24;
    };
    let d = 0;
    for (let k = 0; k < 36; k++) {
        d += pop32((pack.lo[oA + k] ^ pack.lo[oB + k]) >>> 0);
        d += pop32((pack.hi[oA + k] ^ pack.hi[oB + k]) & 0xF);
    }
    return d / 36;
}

const MTG_EARLY_OR_HIST_RE = /^(?:LEA|LEB|2ED|3ED|4ED|5ED|6ED|7ED|SUM|ARN|ATQ|LEG|DRK|CHR|REN|JDG|FBB|4BB|POR|PTK|S99|ATH|BTD|BRB|ITP|Alpha Edition|Beta Edition|Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Classic Sixth Edition|7th Edition|Summer Magic|Arabian Nights|Antiquities|Legends|The Dark|Chronicles|Renaissance|Judge Promos|Fourth Edition \(Foreign Black Border\))$/i;
const MTG_WB_SET_RE = /^(?:2ED|3ED|4ED|5ED|6ED|CHR|Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Classic Sixth Edition|Chronicles)$/i;

/** Same-name MTG printing whose border colour matches the scan when the lead's is the opposite (Beta vs Revised). */
async function mtgBorderLead(row, thumb, pack = null) {
    const raw = thumb?.data;
    if (!raw) return null;
    const setOf = (c) => row.details?.[c.ref]?.group_abbr || row.details?.[c.ref]?.group_name || c.tuple?.[3] || c.tuple?.[4] || '';
    const nameOf = (c) => baseName(row.details?.[c.ref]?.name || c.tuple?.[1] || '');
    const lead = row.cands[0];
    if (!lead) return null;
    const base0 = nameOf(lead);
    const set0 = setOf(lead);

    if (!(/world championship/i.test(set0) || /\bWCD\b/.test(set0)) && pack?.refs) {
        const pIdx = getPackIndex(pack);
        const sameIds = pIdx?.byBase?.get(base0) || [];
        const allWcdIdx = sameIds.filter((i) => {
            const r = pack.refs[i];
            return /world championship/i.test(r?.[4] || '') || /\bWCD\b/.test(r?.[3] || '');
        });
        if (allWcdIdx.length && isGoldBorder200(raw)) {
            const wcdSet = new Set(allWcdIdx);
            const shortlist = new Set();
            for (const c of row.cands) {
                const idx = pIdx?.byRef?.get(c.ref);
                if (idx != null && wcdSet.has(idx)) shortlist.add(idx);
            }
            const ocrCore = row.ocrNumber ? canonNumber(String(row.ocrNumber).split('/')[0]) : '';
            if (ocrCore && /^\d+$/.test(ocrCore)) {
                for (const i of allWcdIdx) {
                    const wm = /^[a-z]{2,4}0*([1-9][0-9]{0,2})(?:sb|[a-z])?$/i.exec(String(pack.refs[i]?.[2] || '').trim());
                    if (wm && wm[1] === ocrCore) shortlist.add(i);
                }
            }
            const leadIdx = pIdx?.byRef?.get(lead.ref) ?? -1;
            if (leadIdx >= 0 && pack.lo && pack.hi) {
                const ranked = allWcdIdx.map((i) => ({ i, pd: packHashDist(pack, leadIdx, i) })).sort((a, b) => a.pd - b.pd);
                const minPd = ranked[0]?.pd ?? Infinity;
                for (const x of ranked.slice(0, 6)) {
                    if (x.pd <= minPd + 2.5) shortlist.add(x.i);
                }
            } else {
                for (const i of allWcdIdx.slice(0, 6)) shortlist.add(i);
            }
            const shortlistArr = [...shortlist];
            const [baseRgba, ...wRgbas] = await Promise.all([
                loadRgba200(refImage(lead.tuple, row.details?.[lead.ref])),
                ...shortlistArr.map((wIdx) => {
                    const wTuple = pack.refs[wIdx];
                    return loadRgba200(refImage(wTuple, row.details?.[wTuple[0]]));
                }),
            ]);
            let bestWcd = null;
            if (baseRgba) {
                for (let i = 0; i < shortlistArr.length; i++) {
                    const wTuple = pack.refs[shortlistArr[i]];
                    const wRgba = wRgbas[i];
                    if (wRgba) {
                        const g = mtgWcdSignatureCheck(raw, wRgba, baseRgba);
                        if (g && (!bestWcd || g.score > bestWcd.score)) {
                            bestWcd = { ref: wTuple[0], tuple: wTuple, score: g.score };
                        }
                    }
                }
            }
            if (bestWcd) {
                if (!row.cands.some((c) => c.ref === bestWcd.ref)) {
                    row.cands.push({ ref: bestWcd.ref, tuple: bestWcd.tuple, d: lead.d, confidence: lead.confidence, match_pct: lead.match_pct, siblings: [] });
                }
                return bestWcd.ref;
            }
        }
    }

    if (!MTG_EARLY_OR_HIST_RE.test(set0)) return null;
    const innerCropped = isInnerCroppedWarp(raw);
    const scanBorderLuma = innerCropped ? -1 : borderLuma(raw);
    const leadD = Number(lead?.d ?? row?.d);
    if ((innerCropped || scanBorderLuma >= 165) && pack?.refs) {
        const pIdx = getPackIndex(pack);
        const sameIds = pIdx?.byBase?.get(base0) || [];
        const leadIdx = pIdx?.byRef?.get(lead.ref) ?? -1;
        const leadCl = (pack.cl && leadIdx >= 0) ? pack.cl[leadIdx] : -1;
        const seen = new Set(row.cands.map((c) => c.ref));
        for (const i of sameIds) {
            const r = pack.refs[i];
            if (!r || !MTG_WB_SET_RE.test(r[3] || r[4] || '') || seen.has(r[0])) continue;
            const sameCl = leadCl >= 0 && pack.cl?.[i] === leadCl;
            const realD = (row.query?.lo && pack?.lo) ? refDistance(pack, row.query, i) : null;
            if (!sameCl && realD != null && Number.isFinite(leadD) && realD - leadD > (innerCropped ? 3.5 : 1.5)) {
                continue;
            }
            seen.add(r[0]);
            row.cands.push({
                ref: r[0],
                tuple: r,
                d: realD != null ? realD : (sameCl ? lead.d : null),
                confidence: lead.confidence,
                match_pct: lead.match_pct,
                siblings: [],
                fromWbInject: true,
            });
        }
    }

    const scanCls = innerCropped ? 1 : borderClass(scanBorderLuma);
    if (!scanCls) return null;
    const wbCands = row.cands.slice(1).filter((c) => nameOf(c) === base0 && MTG_EARLY_OR_HIST_RE.test(setOf(c)));
    if (!wbCands.length) return null;
    const rgbaOf = async (c) => {
        const src = refImage(c.tuple, row.details?.[c.ref]);
        return src ? await loadRgba200(src) : null;
    };
    const leadRgba = await rgbaOf(lead);
    if (!leadRgba || borderClass(borderLuma(leadRgba)) !== -scanCls) return null;
    const leadArtNcc = artBoxLumaNcc200(raw, leadRgba);
    const wbRgbas = await Promise.all(wbCands.map((c) => rgbaOf(c)));
    for (let i = 0; i < wbCands.length; i++) {
        const c = wbCands[i];
        const cRgba = wbRgbas[i];
        if (!cRgba || borderClass(borderLuma(cRgba)) !== scanCls) continue;
        const cArtNcc = artBoxLumaNcc200(raw, cRgba);
        if (cArtNcc < 0.65 || (leadArtNcc >= 0.70 && leadArtNcc - cArtNcc >= 0.15)) continue;
        return c.ref;
    }
    return null;
}

function artBoxLumaNcc200(rgbaA, rgbaB) {
    if (!rgbaA || !rgbaB) return 0;
    const W = 200;
    let sA = 0, sB = 0, n = 0;
    for (let y = 36; y < 148; y += 2) {
        for (let x = 24; x < 176; x += 2) {
            const o = (y * W + x) * 4;
            sA += 0.299 * rgbaA[o] + 0.587 * rgbaA[o + 1] + 0.114 * rgbaA[o + 2];
            sB += 0.299 * rgbaB[o] + 0.587 * rgbaB[o + 1] + 0.114 * rgbaB[o + 2];
            n++;
        }
    }
    if (!n) return 0;
    const mA = sA / n, mB = sB / n;
    let dot = 0, vA = 0, vB = 0;
    for (let y = 36; y < 148; y += 2) {
        for (let x = 24; x < 176; x += 2) {
            const o = (y * W + x) * 4;
            const a = (0.299 * rgbaA[o] + 0.587 * rgbaA[o + 1] + 0.114 * rgbaA[o + 2]) - mA;
            const b = (0.299 * rgbaB[o] + 0.587 * rgbaB[o + 1] + 0.114 * rgbaB[o + 2]) - mB;
            dot += a * b;
            vA += a * a;
            vB += b * b;
        }
    }
    return dot / (Math.sqrt(vA * vB) + 1e-6);
}

const MTG_EARLY_WB_RE = /^(?:2ED|3ED|4ED|5ED|SUM|CHR|2PS|Unlimited Edition|Revised Edition|Fourth Edition|Fifth Edition|Summer Magic|Chronicles|Introductory Two-Player Set)$/i;
const MTG_UNL_REV_RE = /^(?:2ED|3ED|Unlimited Edition|Revised Edition)$/i;
const MTG_REV_RE = /^(?:3ED|Revised Edition)$/i;

/** Same-name early white-border printing (Unlimited / Revised / 4th / 5th / Summer) scored by bottom-strip text. */
async function mtgOldFrameLead(row, thumb, pack = null) {
    if (!thumb?.data) return null;
    const nameOf = (c) => baseName(row.details?.[c.ref]?.name || c.tuple?.[1] || '');
    const setOf = (c) => row.details?.[c.ref]?.group_abbr || row.details?.[c.ref]?.group_name || c.tuple?.[3] || c.tuple?.[4] || '';
    const lead = row.cands[0];
    const curSet = setOf(lead);
    const leadIsRareWb = /^(?:SUM|2PS|Summer Magic|Introductory Two-Player Set)$/i.test(curSet);
    if (row._mtgStrongTextRef === lead?.ref && !leadIsRareWb) return null;
    if (!MTG_EARLY_WB_RE.test(curSet) || /\(retro\s+frame\)/i.test(row.details?.[lead.ref]?.name || lead.tuple?.[1] || '')) return null;
    const base0 = nameOf(lead);
    const innerCropped = isInnerCroppedWarp(thumb.data);
    const workData = innerCropped ? padInnerCropToWhite200(thumb.data) : thumb.data;
    const leadDNum = Number(lead?.d ?? row?.d);
    if ((innerCropped || leadIsRareWb) && pack?.refs) {
        const pIdx = getPackIndex(pack);
        const sameIds = pIdx?.byBase?.get(base0) || [];
        const leadIdx = pIdx?.byRef?.get(lead.ref) ?? -1;
        const leadCl = (pack.cl && leadIdx >= 0) ? pack.cl[leadIdx] : -1;
        const seen = new Set(row.cands.map((c) => c.ref));
        for (const i of sameIds) {
            const r = pack.refs[i];
            if (!r || !/^(?:2ED|3ED|4ED)$/.test(r[3] || '') || seen.has(r[0])) continue;
            const sameCl = leadCl >= 0 && pack.cl?.[i] === leadCl;
            const realD = (row.query?.lo && pack?.lo) ? refDistance(pack, row.query, i) : null;
            if (!sameCl && realD != null && Number.isFinite(leadDNum) && realD - leadDNum > (innerCropped ? 3.5 : 1.5)) {
                continue;
            }
            seen.add(r[0]);
            row.cands.push({
                ref: r[0],
                tuple: r,
                d: realD != null ? realD : (sameCl ? lead.d : null),
                confidence: lead.confidence,
                match_pct: lead.match_pct,
                siblings: [],
                fromWbInject: true,
            });
        }
    }
    const pool = row.cands.filter((c) => nameOf(c) === base0 && MTG_EARLY_WB_RE.test(setOf(c)));
    if (pool.length < 2) return null;
    const poolRgbas = await Promise.all(pool.map((c) => loadRgba200(refImage(c.tuple, row.details?.[c.ref]))));
    const leadPoolIdx = pool.findIndex((c) => c.ref === lead.ref);
    const leadRgba = leadPoolIdx >= 0 ? poolRgbas[leadPoolIdx] : await loadRgba200(refImage(lead.tuple, row.details?.[lead.ref]));
    const leadArtNcc = leadRgba ? artBoxLumaNcc200(workData, leadRgba) : 0;
    let best = null, leadSc = -Infinity;
    const scored = [];
    for (let i = 0; i < pool.length; i++) {
        const c = pool[i];
        const isRareWb = /^(?:SUM|2PS|Summer Magic|Introductory Two-Player Set)$/i.test(setOf(c));
        const rgba = c.ref === lead.ref ? leadRgba : poolRgbas[i];
        if (!rgba) continue;
        if (c.ref !== lead.ref) {
            const cD = (c.d != null && Number.isFinite(Number(c.d))) ? Number(c.d) : NaN;
            if (c.fromWbInject && !innerCropped && Number.isFinite(leadDNum) && Number.isFinite(cD) && cD - leadDNum > 1.5) continue;
            const artNcc = artBoxLumaNcc200(workData, rgba);
            const artFloor = Math.max(0.45, Math.min(0.65, leadArtNcc - 0.10));
            if (artNcc < artFloor || (leadArtNcc >= 0.70 && leadArtNcc - artNcc >= 0.15)) continue;
        }
        const ofc = oldFrameCheck(workData, rgba);
        const sc = ofc.score;
        scored.push({ c, sc, ofc });
        if (c.ref === lead.ref) leadSc = sc;
        if (!isRareWb && (!best || sc > best.sc)) best = { ref: c.ref, c, sc, ofc };
    }
    if (!best) return null;
    const leadEntry = scored.find((s) => s.c.ref === lead.ref);
    const bestSet0 = setOf(best.c);
    const troughVal = best?.ofc?.troughScan ?? leadEntry?.ofc?.troughScan ?? null;
    const leadTrough = leadEntry?.ofc?.troughScan;
    const scanHasCopyright = leadTrough != null && (
        leadTrough < -10
        || (leadTrough < -6 && (leadEntry?.ofc?.dipScan ?? 0) >= 0.55 && (best?.ofc?.dipCat ?? 1) <= 0.40)
    );
    const leadHasCopyright = /^(?:4ED|5ED|CHR|2PS|Fourth Edition|Fifth Edition|Chronicles|Introductory Two-Player Set)$/i.test(curSet);
    const bestNoCopyright = /^(?:2ED|3ED|Unlimited Edition|Revised Edition)$/i.test(bestSet0);
    if (leadHasCopyright && bestNoCopyright && scanHasCopyright) {
        if (!leadIsRareWb) return null;
        const copyBest = scored.filter((s) => /^(?:4ED|5ED|CHR|Fourth Edition|Fifth Edition|Chronicles)$/i.test(setOf(s.c))).sort((a, b) => b.sc - a.sc)[0];
        if (!copyBest) return null;
        best = { ref: copyBest.c.ref, c: copyBest.c, sc: copyBest.sc, ofc: copyBest.ofc };
    }
    const scanNoCopyright = troughVal != null && troughVal > -8;
    const leadNoCopyright = /^(?:2ED|3ED|Unlimited Edition|Revised Edition)$/i.test(curSet);
    const bestHasCopyright = /^(?:4ED|5ED|CHR|2PS|Fourth Edition|Fifth Edition|Chronicles|Introductory Two-Player Set)$/i.test(bestSet0);
    if (leadNoCopyright && bestHasCopyright && scanNoCopyright) {
        best = scored.filter((s) => /^(?:2ED|3ED|Unlimited Edition|Revised Edition)$/i.test(setOf(s.c))).sort((a, b) => b.sc - a.sc)[0] || null;
        if (!best) return null;
    }
    if (leadNoCopyright && bestNoCopyright && troughVal != null && troughVal < -15) {
        const copyBest = scored.filter((s) => /^(?:4ED|5ED|CHR|Fourth Edition|Fifth Edition|Chronicles)$/i.test(setOf(s.c))).sort((a, b) => b.sc - a.sc)[0];
        if (copyBest) best = { ref: copyBest.c.ref, c: copyBest.c, sc: copyBest.sc, ofc: copyBest.ofc };
    }
    const lead45 = /^(?:4ED|5ED|Fourth Edition|Fifth Edition)$/i.test(curSet);
    const best45 = /^(?:4ED|5ED|Fourth Edition|Fifth Edition)$/i.test(setOf(best.c));
    const dOf = (c) => (c.d != null && Number.isFinite(Number(c.d)) ? Number(c.d) : NaN);
    const leadD = dOf(lead);
    const bestD = dOf(best.c);
    if (lead45 && best45 && Number.isFinite(leadD) && Number.isFinite(bestD) && bestD - leadD >= 0.5) return null;
    if (!innerCropped && !leadIsRareWb && Number.isFinite(leadD) && Number.isFinite(bestD) && bestD - leadD >= 1.5) return null;
    const lead2edTo3ed = /^(?:2ED|Unlimited Edition)$/i.test(curSet)
        && scored.some((s) => /^(?:3ED|Revised Edition)$/i.test(setOf(s.c)))
        && (leadEntry?.ofc?.ruleScan > 0 && artistHeightRatio(workData, leadEntry.ofc.ruleScan) < -0.25);
    if (!lead2edTo3ed) {
        if ((best.ref === lead.ref && !leadIsRareWb) || (best.sc - leadSc < 0.08 && !leadIsRareWb)) return null;
        // Same-set art variants (Chronicles Urza's Tower) stay with art_ncc rather than white-border strip ties.
        if (setOf(best.c) === curSet) return null;
    }
    // Unlimited and Revised print the same bottom strip, so the strip score between them is noise.
    // Unlimited has to win on hash distance (a tie goes to Revised, the far larger print run).
    // The strip may still lift Revised over an Unlimited at most 1.0 closer on hash.
    if (!MTG_UNL_REV_RE.test(setOf(best.c))) return best.ref;
    const sortD = (c) => (Number.isNaN(dOf(c)) ? Infinity : dOf(c));
    const isRev = (c) => MTG_REV_RE.test(setOf(c));
    const c2 = scored.find((s) => /^(?:2ED|Unlimited Edition)$/i.test(setOf(s.c)));
    const c3 = scored.find((s) => /^(?:3ED|Revised Edition)$/i.test(setOf(s.c)));
    if (c2 && c3) {
        const rS = leadEntry?.ofc?.ruleScan ?? best.ofc?.ruleScan ?? -1;
        const aRatio = rS > 0 ? artistHeightRatio(workData, rS) : 0;
        const d2 = sortD(c2.c);
        const d3 = sortD(c3.c);
        let pick = c3.c;
        if (innerCropped) {
            pick = aRatio > 0.12 ? c2.c : c3.c;
        } else if (d2 < d3 - 0.05) {
            pick = (aRatio > 0.14 || d3 - d2 > 1.5) ? c2.c : c3.c;
        }
        return pick && pick.ref !== lead.ref ? pick.ref : null;
    }
    const pair = scored.map((s) => s.c).filter((c) => MTG_UNL_REV_RE.test(setOf(c)));
    pair.sort((a, b) => {
        const dd = sortD(a) - sortD(b);
        return Math.abs(dd) > 0.05 ? dd : Number(isRev(b)) - Number(isRev(a));
    });
    let pick = pair[0];
    if (isRev(best.c) && pick !== best.c) {
        const gap = dOf(best.c) - dOf(pick);
        if (!(gap > 1.0)) pick = best.c;
    }
    return pick && pick.ref !== lead.ref ? pick.ref : null;
}

function pokeRowCard(row, ref) {
    const c = (row?.cands || []).find((x) => x?.ref === ref);
    const d = row?.details?.[ref] || {};
    return {
        abbr: String(d.group_abbr || c?.tuple?.[3] || ''),
        group: String(d.group_name || c?.tuple?.[4] || ''),
        number: String(d.number || c?.tuple?.[2] || ''),
        name: String(d.name || c?.tuple?.[1] || ''),
        detail: d,
    };
}

function pokeSameSetAndNumber(row, ref) {
    const leadRef = row?.cands?.[0]?.ref;
    if (!leadRef || !ref || leadRef === ref) return false;
    const a = pokeRowCard(row, leadRef);
    const b = pokeRowCard(row, ref);
    if (!a.number || !b.number || !numbersMatch(a.number, b.number)) return false;
    if (a.abbr && b.abbr && a.abbr.toUpperCase() !== b.abbr.toUpperCase()) return false;
    if (a.group && b.group && a.group !== b.group) return false;
    return !!((a.abbr && b.abbr) || (a.group && b.group));
}

/** ASC #001-179 pattern sibling of the lead: same set, same collector number. */
function ascWhitePatternSibling(row, ref) {
    if (!pokeSameSetAndNumber(row, ref)) return false;
    const b = pokeRowCard(row, ref);
    if (b.abbr.toUpperCase() !== 'ASC') return false;
    const no = collectorNo(b.number);
    if (!(no >= 1 && no <= ASC_PATTERN_MAX_NO)) return false;
    return !!patternNameOf(b.name, b.detail);
}

/** PRE / BLK / WHT white-pill pattern sibling of the lead: same set, same collector number. */
function pillWhitePatternSibling(row, ref) {
    if (!pokeSameSetAndNumber(row, ref)) return false;
    const b = pokeRowCard(row, ref);
    if (!/^(?:PRE|BLK|WHT)$/i.test(b.abbr)) return false;
    return !!patternNameOf(b.name, b.detail);
}

/** SV2a Master Ball / Poke Ball sibling of the lead: same set, same collector number. */
function sv2aBallSibling(row, ref) {
    if (!pokeSameSetAndNumber(row, ref)) return false;
    const b = pokeRowCard(row, ref);
    if (!/^(?:SV2a|S11A|SV11W|SV11B)$/i.test(b.abbr)) return false;
    return /^(?:Master Ball|Pok[eé] Ball)(?: Pattern)?$/i.test(patternNameOf(b.name, b.detail));
}

function farFromScan(row, pack, ref, pokeGate = null) {
    const lead = row?.cands?.[0];
    const leadD = Number(lead?.d ?? row?.d);
    const cand = (row?.cands || []).find((c) => c?.ref === ref);
    let maxCandGap = FAR_D;
    const gk = pack?.game || row?.game;
    if (gk === 'tcgp:68') {
        const details = row?.details || {};
        const leadTuple = lead?.tuple || (details[lead?.ref] ? [lead.ref, details[lead.ref].name, details[lead.ref].number, details[lead.ref].group_abbr, details[lead.ref].group_name] : null);
        const candTuple = cand?.tuple || (details[ref] ? [ref, details[ref].name, details[ref].number, details[ref].group_abbr, details[ref].group_name] : null);
        const leadPen = setPenalty(leadTuple);
        const candPen = setPenalty(candTuple);
        const leadText = `${leadTuple?.[1] || ''} ${leadTuple?.[4] || ''}`;
        const candText = `${candTuple?.[1] || ''} ${candTuple?.[4] || ''}`;
        const deckOrDash = OP_DECK_STAMP_RE.test(leadText) || OP_DASH_PACK_RE.test(leadText);
        // Both Event Pack and 4th Anniversary sit at setPenalty >= 4, so the penalized-lead
        // branch does not apply. A dual-promo stamp hit may be 1.2–3.0 bits off the hash lead
        // (the correct printing often has d: null and only pack refDistance).
        const dualPromoStamp = row?._opReprintRef === ref
            && (row?._opDualPromo || (OP_PROMO_STAMP_RE.test(leadText) && OP_PROMO_STAMP_RE.test(candText)));
        // PRB01/PRB02 catalog JPEGs carry a large white SAMPLE watermark across the center art,
        // adding ~1.4-2.3 bits to bh1 compared to unwatermarked OP01/ST-02/OP-RP catalog JPEGs.
        const prbReprintTarget = row?._opReprintRef === ref
            && /\bPRB-?\d+|Premium Booster|\(Reprint\)/i.test(candText);
        const donGoldTarget = row?._opReprintRef === ref
            && /^DON!!/i.test(leadText) && /\(Gold\)/i.test(leadText);
        const misprintTarget = row?._opMisprintRef === ref;
        const ibTarget = row?._opIllustrationBoxRef === ref;
        const reprintCap = ibTarget ? 99 : ((dualPromoStamp || donGoldTarget) ? 3.0 : ((prbReprintTarget || misprintTarget) ? 2.8 : (row?._opReprintRef === ref ? 1.2 : 0.65)));
        // 3.0 covers a penalized PRB DON!! lead whose demo-deck photo is 2.6–2.9 bits back.
        maxCandGap = (leadPen >= 4 && candPen < leadPen) ? (deckOrDash ? 5.5 : 3.0) : reprintCap;
    } else if (gk === 'tcgp:89') {
        const leadSet = row?.details?.[lead?.ref]?.group_name || lead?.tuple?.[4] || '';
        const cSet = row?.details?.[ref]?.group_name || cand?.tuple?.[4] || '';
        if (/organized play promotional/i.test(cSet) || /organized play promotional/i.test(leadSet)) maxCandGap = 4.5;
    } else if (gk === 'tcgp:1') {
        const cSet = row?.details?.[ref]?.group_name || cand?.tuple?.[4] || '';
        if (/^the list/i.test(cSet)) {
            const candD = cand ? Number(cand.d) : NaN;
            maxCandGap = (row?._mtgListVerifiedRef === ref && Number.isFinite(candD)) ? 2.6 : 1.8;
        }
    } else if (gk === 'tcgp:3' && row?._pokeDpRef === ref) {
        maxCandGap = 4.0;
    } else if (gk === 'tcgp:3' && row?._pokeTotStampRef === ref) {
        maxCandGap = 5.0;
    } else if (gk === 'tcgp:3' && (row?._poke30DecidedRef === ref || row?._pokeStampDemoteRef === ref)) {
        maxCandGap = 7.0;
    } else if (gk === 'tcgp:2' && row?._ygoQcsrGridRef === ref) {
        maxCandGap = 5.5;
    }
    // Only the watermark apply site passes pokeGate. Reprint, OCR, and cosmos stay on FAR_D.
    if ((pokeGate?.reason === 'asc_white_pattern' || pokeGate?.reason === 'asc_black_wm_override') && ascWhitePatternSibling(row, ref)) {
        maxCandGap = ASC_WHITE_PAT_LIM;
    } else if (/^(?:pill_white_pokeball|pill_white_masterball|pill_white_pattern|pre_special_pattern|bw_special_pattern)$/.test(pokeGate?.reason || '') && pillWhitePatternSibling(row, ref)) {
        maxCandGap = PILL_WHITE_PAT_LIM;
    } else if (pokeGate?.sv2aWatermark && sv2aBallSibling(row, ref)) {
        maxCandGap = POKEMON_PATTERN_PAT_LIM;
    }
    if (cand && Number.isFinite(leadD) && Number.isFinite(Number(cand.d)) && Number(cand.d) - leadD > maxCandGap) {
        return true;
    }
    const q = row?.query;
    if (!q?.lo || !pack?.lo || !Number.isFinite(row.d)) return false;
    const i = getPackIndex(pack)?.byRef.get(ref) ?? -1;
    return i >= 0 && refDistance(pack, q, i) - row.d > maxCandGap;
}

const POKE_BASIC_ENERGY_RE = /\b(?:basic\s+)?(grass|fire|water|lightning|psychic|fighting|darkness|metal|fairy)\s+energy\b/i;

function rgbChromaVec200(rgba) {
    if (!rgba || rgba.length < 200 * 280 * 4) return null;
    let sr = 0, sg = 0, sb = 0, n = 0;
    for (let y = 52; y < 216; y += 2) {
        for (let x = 30; x < 170; x += 2) {
            const o = (y * 200 + x) * 4;
            sr += rgba[o]; sg += rgba[o + 1]; sb += rgba[o + 2];
            n++;
        }
    }
    if (!n) return null;
    const mr = sr / n, mg = sg / n, mb = sb / n;
    const mu = (mr + mg + mb) / 3;
    const dr = mr - mu, dg = mg - mu, db = mb - mu;
    const mag = Math.hypot(dr, dg, db);
    if (mag < 6) return null;
    return [dr / mag, dg / mag, db / mag];
}

/** Break close (<= 2.5 bit) Basic Energy type confusion (e.g. Psychic vs Water) via center RGB hue cosine. */
async function pokemonBasicEnergyHueRef(row, thumb) {
    const cands = row?.cands;
    if (!thumb?.data || !Array.isArray(cands) || cands.length < 2) return null;
    const lead = cands[0];
    const nameOf = (c) => row.details?.[c.ref]?.name || c.tuple?.[1] || '';
    const m0 = POKE_BASIC_ENERGY_RE.exec(nameOf(lead));
    if (!m0) return null;
    const leadType = m0[1].toLowerCase();
    const leadD = Number(lead.d ?? row.d);
    const rivals = cands.slice(1).filter((c) => {
        const m = POKE_BASIC_ENERGY_RE.exec(nameOf(c));
        if (!m || m[1].toLowerCase() === leadType) return false;
        const cd = Number(c.d);
        return !Number.isFinite(leadD) || !Number.isFinite(cd) || cd - leadD <= 2.5;
    });
    if (!rivals.length) return null;
    const qVec = rgbChromaVec200(thumb.data);
    if (!qVec) return null;
    const dot3 = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    const [leadRgba, ...rivalRgbas] = await Promise.all([
        loadRgba200(refImage(lead.tuple, row.details?.[lead.ref])),
        ...rivals.map((c) => loadRgba200(refImage(c.tuple, row.details?.[c.ref]))),
    ]);
    const leadVec = rgbChromaVec200(leadRgba);
    if (!leadVec) return null;
    const s0 = dot3(qVec, leadVec);
    let best = null;
    for (let i = 0; i < rivals.length; i++) {
        const c = rivals[i];
        const cVec = rgbChromaVec200(rivalRgbas[i]);
        if (!cVec) continue;
        const sc = dot3(qVec, cVec);
        if (sc >= 0.85 && sc - s0 >= 0.35 && (!best || sc > best.sc)) {
            best = { ref: c.ref, sc };
        }
    }
    return best ? best.ref : null;
}

function pokemonMeta(row, c) {
    const d = row?.details?.[c?.ref] || {};
    return {
        ref: c?.ref || '',
        number: d.number || c?.tuple?.[2] || '',
        set_abbr: d.group_abbr || c?.tuple?.[3] || '',
        name: d.name || c?.tuple?.[1] || '',
        group: d.group_name || c?.tuple?.[4] || '',
        d: c?.d,
    };
}

/** Hash candidates, catalog siblings already on the row, plus same-base pack reprints for exact-fraction OCR. */
function pokemonOcrPool(row, initial, pack = null, mask = null) {
    const details = row?.details || {};
    const out = [];
    const seen = new Set();
    const push = (c) => {
        if (!c?.ref || seen.has(c.ref)) return;
        seen.add(c.ref);
        out.push(pokemonMeta(row, c));
    };
    for (const c of initial || []) {
        push(c);
        const sibs = details[c?.ref]?.variant_siblings;
        if (!Array.isArray(sibs)) continue;
        for (const ref of sibs) {
            const sd = details[ref];
            if (!sd) continue;
            push({
                ref,
                tuple: [ref, sd.name || ref, sd.number || '', sd.group_abbr || '', sd.group_name || ''],
                d: c.d,
            });
        }
    }
    const leadBase = baseName(out[0]?.name || '');
    const leadAbbr = String(out[0]?.set_abbr || '').toUpperCase();
    const leadBracket = (String(out[0]?.name || '').match(/\[([^\]]+)\]/)?.[1] || '').trim().toLowerCase();
    const leadD = Number.isFinite(out[0]?.d) ? out[0].d : null;
    if (leadBase && pack?.refs) {
        const baseList = getPackIndex(pack)?.byBase.get(leadBase) || [];
        for (let k = 0; k < baseList.length; k++) {
            const j = baseList[k];
            if (mask && !mask[j]) continue;
            const t = pack.refs[j];
            if (!t?.[0] || seen.has(t[0])) continue;
            // Same-art Pokemon reprints with different collector numbers live in different sets;
            // same-set siblings are either pattern twins (resolved by pill/watermark) or different-art cards.
            const tAbbr = String(t[3] || '').toUpperCase();
            if (leadAbbr && tAbbr && tAbbr === leadAbbr) continue;
            const tBracket = (String(t[1] || '').match(/\[([^\]]+)\]/)?.[1] || '').trim().toLowerCase();
            if (leadBracket && tBracket && tBracket !== leadBracket) continue;
            const dJ = (row?.query?.lo && pack?.lo) ? refDistance(pack, row.query, j) : null;
            if (dJ != null && leadD != null && dJ > leadD + 6.0) continue;
            push({ ref: t[0], tuple: t, d: dJ, fromPack: true });
        }
    }
    return out;
}

function pokeNameId(name) {
    const b = baseName(name);
    let h = 0;
    for (let i = 0; i < b.length; i++) h = (h * 33 + b.charCodeAt(i)) >>> 0;
    return h || 1;
}

/**
 * A saved collector number that is not the lead's number, matched against the pre-slice list.
 * A full fraction must match the whole fraction, so `2` does not steal `010/030` and `196/217`
 * does not stay on `061/064`.
 */
function storedPokemonOcrRef(row, pool) {
    const ocrn = String(row?.ocrNumber || row?.cands?.find((c) => c?.ocr)?.ocr || '').trim();
    if (!ocrn || pool.length < 2) return null;
    const lead = pool[0];
    const leadNum = lead?.number || '';
    if (leadNum && numbersMatch(leadNum, ocrn)) return null;
    const leadBase = baseName(lead?.name || '');
    let hits = pool.filter((c) => c.ref !== lead.ref && c.number && numbersMatch(c.number, ocrn));
    if (leadBase) {
        const sameBaseHits = hits.filter((c) => baseName(c.name || '') === leadBase);
        if (sameBaseHits.length) hits = sameBaseHits;
        else if (row?.accepted && Number.isFinite(Number(lead?.d))) {
            hits = hits.filter((c) => c.d == null || !Number.isFinite(Number(c.d)) || Number(c.d) <= Number(lead.d) + (ocrn.includes('/') ? 0.5 : 0));
        }
    }
    if (ocrn.includes('/')) {
        const exact = hits.filter((c) => canonNumber(c.number) === canonNumber(ocrn));
        if (exact.length) hits = exact;
    }
    if (hits.length > 1) {
        const plainHits = hits.filter((c) => !patternNameOf(c.name || ''));
        if (plainHits.length >= 1 && plainHits.length < hits.length) hits = plainHits;
    }
    if (hits.length > 1) {
        const special = /world championship|deck exclusives|miscellaneous|prize pack|blister exclusives|battle academy|league & championship|championship|staff|pre-?release|southeast asia|jumbo cards?|stamp\b|\(gym\)/i;
        const main = hits.filter((c) => !special.test(`${c.group || ''} ${c.name || ''}`));
        if (main.length === 1) hits = main;
    }
    const storedRef = hits.length === 1 ? hits[0].ref : null;
    if (typeof globalThis.nspPokeTrace === 'function') {
        globalThis.nspPokeTrace({
            kind: 'stored-ocr', ocrn, lead: lead?.ref, leadNum, hits: hits.map((c) => c.ref), storedRef,
            pool: pool.slice(0, 8).map((c) => `${c.ref}:${c.number}`),
        });
    }
    return storedRef;
}

function pokemonNeedsCorner(pool) {
    const nums = new Set();
    const abbrs = new Set();
    for (const c of pool) {
        const n = canonNumber(c.number || '');
        if (n) nums.add(n);
        const a = String(c.set_abbr || '').toUpperCase();
        if (a.length >= 3) abbrs.add(a);
    }
    return nums.size >= 2 || abbrs.size >= 2;
}

const GEM_PAIR_RE = /^(?:0[1-9]|[12][0-9])\s+(?:0[1-9]|[12][0-9])$/;

/** A bare saved number (`2`) is not a full fraction. The corner may still say `MEE 010`. */
function storedIsFullFraction(row, pool) {
    const ocrn = String(row?.ocrNumber || '').trim();
    const leadNum = String(pool[0]?.number || '').trim();
    const fullFrac = ocrn.includes('/') && leadNum.includes('/') && canonNumber(ocrn) === canonNumber(leadNum);
    const fullGem = GEM_PAIR_RE.test(ocrn) && GEM_PAIR_RE.test(leadNum) && ocrn.replace(/\s+/g, ' ') === leadNum.replace(/\s+/g, ' ');
    if (!fullFrac && !fullGem) return false;
    // Potion 127/149 is the lead and the chosen set. The saved fraction cannot separate them;
    // PREEN / SVIEN / MEEN on the corner can.
    const want = fullGem ? ocrn.replace(/\s+/g, ' ') : canonNumber(ocrn);
    const abbrs = new Set();
    for (const c of pool) {
        const cn = String(c.number || '').trim();
        if (!cn) continue;
        const eq = fullGem ? cn.replace(/\s+/g, ' ') === want : canonNumber(cn) === want;
        if (!eq) continue;
        const a = String(c.set_abbr || '').toUpperCase();
        if (a.length >= 3) abbrs.add(a);
    }
    return abbrs.size < 2;
}

/**
 * Cosmos, Blister, Prize Pack, Deck Exclusives, and World Championship cards print the
 * source set's code (PFLEN 045/094 on a Blister Cosmos Zacian). That code must not demote them.
 */
function printsSourceSetCode(c) {
    const g = `${c?.group || ''} ${c?.name || ''}`;
    return /cosmos|blister exclusives|prize pack|deck exclusives|world championship|trick or trade/i.test(g);
}

/** One pool member owns this exact fraction (or Gem Pack DD DD pair), and it is not the lead. */
function exactFractionRef(pool, num, lead) {
    const n = String(num || '').trim();
    const isGem = GEM_PAIR_RE.test(n);
    if (!n.includes('/') && !isGem) return null;
    const want = isGem ? n.replace(/\s+/g, ' ') : canonNumber(n);
    let hits = pool.filter((c) => {
        const cn = String(c.number || '').trim();
        if (!cn) return false;
        return isGem ? (GEM_PAIR_RE.test(cn) && cn.replace(/\s+/g, ' ') === want) : (cn.includes('/') && canonNumber(cn) === want);
    });
    if (hits.some((c) => c.ref === lead)) return null;
    // A World Championship, Deck Exclusives, or miscellaneous copy prints the source set's fraction.
    // SVI 109/198 plus its Deck Exclusives twin, or SFA 061/064 plus a WCD player, is one card.
    if (hits.length > 1) {
        const plainHits = hits.filter((c) => !patternNameOf(c.name || ''));
        if (plainHits.length >= 1 && plainHits.length < hits.length) hits = plainHits;
    }
    if (hits.length > 1) {
        const leadCard = pool.find((c) => c.ref === lead);
        const special = /world championship|deck exclusives|miscellaneous|prize pack|blister exclusives|battle academy|league & championship|championship|staff|pre-?release|southeast asia|jumbo cards?|stamp\b|\(gym\)/i;
        // A World Championship lead with a different printed fraction belongs to the other
        // WCD player, not the main-set card that shares that fraction.
        if (leadCard && printsSourceSetCode(leadCard)) {
            const family = hits.filter((c) => special.test(`${c.group || ''} ${c.name || ''}`));
            if (family.length === 1) hits = family;
        } else {
            const main = hits.filter((c) => !special.test(`${c.group || ''} ${c.name || ''}`));
            if (main.length === 1) hits = main;
        }
    }
    return hits.length === 1 ? hits[0].ref : null;
}

function pokemonFar(row, pack, ref, initial) {
    if (farFromScan(row, pack, ref)) return true;
    const leadD = Number(initial?.[0]?.d ?? row?.d);
    const cand = (initial || []).find((c) => c?.ref === ref);
    return !!(cand && Number.isFinite(leadD) && Number.isFinite(Number(cand.d)) && Number(cand.d) - leadD > FAR_D);
}

/**
 * Pokémon collector corner. `COLLECTOR_OCR_GAMES` reads the whole card for rune and set-code
 * games; a Pokémon fraction sits in the bottom corner, and tieBreak's 2× crops are what recover it.
 * Phone and webcam scans are the desk photos, so they take the same crops.
 */
async function pokemonCornerRef(row, initial, pack, mask = null) {
    const pool = pokemonOcrPool(row, initial, pack, mask);
    const stored = storedPokemonOcrRef(row, pool);
    if (stored) return stored;
    if (storedIsFullFraction(row, pool) || !pokemonNeedsCorner(pool)) return null;
    // Skip expensive high-res crop + ONNX corner OCR when no rival in pool can pass the distance/name gates
    // (pokemonFar blocks cd - leadD > FAR_D; accepted rows also block different-name rivals with cd > leadD + 0.5).
    const leadD0 = Number(pool[0]?.d ?? row?.d);
    const leadNameId0 = pokeNameId(pool[0]?.name || '');
    const eligible = [pool[0], ...pool.slice(1).filter((c) => {
        const cd = Number(c?.d);
        if (Number.isFinite(leadD0) && Number.isFinite(cd) && cd - leadD0 > FAR_D) return false;
        if (row?.accepted && leadNameId0 && pokeNameId(c?.name || '') !== leadNameId0) {
            if (Number.isFinite(leadD0) && Number.isFinite(cd) && cd > leadD0 + 0.5) return false;
        }
        return true;
    })];
    if (eligible.length < 2 || !pokemonNeedsCorner(eligible)) return null;
    // If refineWithOcr already ran tieBreak on this exact card and read zero text across all crops, don't duplicate it
    // unless a native-res scan photo is available (earlier low-res/cropped OCR passes can miss the footer).
    if (row.ocrState === 'none' && row.ocrText === '' && !row.photo) return null;
    try {
        const { tieBreak, setCodesIn, decideTieBreakFromOcr } = await import('../core/ocr/tiebreak.js');
        const cands = pool.slice(0, 12).map((c) => ({
            ref: c.ref,
            number: c.number,
            set_abbr: c.set_abbr,
            name_id: pokeNameId(c.name),
        }));
        const game = row.game || pack?.game || 'tcgp:3';
        let tb = null;
        // Reuse refineWithOcr's exact corner read when it already read a collector number + text on this card.
        if (row.ocrState && row.ocrState !== 'error' && row.ocrText && row.ocrNumber) {
            tb = decideTieBreakFromOcr(
                { number: String(row.ocrNumber), text: String(row.ocrText), conf: Number(row.ocrConf) || 0 },
                game,
                cands,
            );
        } else {
            const card = await loadPokemonScanCard(row);
            if (!card?.data) return null;
            tb = await tieBreak({ card, game, cands });
        }
        const lead = pool[0]?.ref;
        const leadNameId = cands[0]?.name_id;
        const decidedCand = tb?.decided_ref ? cands.find((c) => c.ref === tb.decided_ref) : null;
        const decidedRowCand = tb?.decided_ref ? pool.find((c) => c.ref === tb.decided_ref) : null;
        const fullFracOk = Boolean(tb?.number && String(tb.number).includes('/')
            && decidedRowCand && Number.isFinite(Number(decidedRowCand.d)) && Number.isFinite(Number(pool[0]?.d))
            && Number(decidedRowCand.d) <= Number(pool[0].d) + 0.5);
        if (tb?.decided_ref && tb.decided_ref !== lead && tb.via === 'ocr'
            && !(row?.accepted && !fullFracOk && decidedCand && leadNameId && decidedCand.name_id !== leadNameId)
            && !(numbersMatch(pool[0]?.number, tb.number) && printsSourceSetCode(pool[0]))) {
            return tb.decided_ref;
        }
        // tieBreak drops a unique fraction when a garbage token looks like a set code ("fosi irsh").
        // An exact fraction owned by one pool member is still the collector number.
        const exact = exactFractionRef(pool, tb?.number, lead);
        const exactCand = exact ? cands.find((c) => c.ref === exact) : null;
        const exactRowCand = exact ? pool.find((c) => c.ref === exact) : null;
        const exactFracOk = Boolean(tb?.number && String(tb.number).includes('/')
            && exactRowCand && Number.isFinite(Number(exactRowCand.d)) && Number.isFinite(Number(pool[0]?.d))
            && Number(exactRowCand.d) <= Number(pool[0].d) + 0.5);
        if (exact && !(row?.accepted && !exactFracOk && exactCand && leadNameId && exactCand.name_id !== leadNameId)) return exact;
        // Clipped or 1-digit-corrupted numerator with an exact unique denominator in the pool
        // (e.g. JTG "054/159" read as "4/159" / "254/159" against ASC "071/217").
        const text = String(tb?.text || '');
        const matchPokeFractionText = (rawText) => {
            if (!rawText || printsSourceSetCode(pool[0])) return null;
            const leadName = pokeNameId(pool[0]?.name || '');
            const sameNamePool = leadName ? pool.filter((c) => pokeNameId(c.name) === leadName) : pool;
            if (sameNamePool.length < 2) return null;
            const leadParts = String(pool[0]?.number || '').split('/');
            const leadNum = leadParts.length === 2 ? (leadParts[0].replace(/\D/g, '').replace(/^0+/, '') || '') : '';
            const leadDen = leadParts.length === 2 ? (leadParts[1].replace(/\D/g, '').replace(/^0+/, '') || '') : '';
            const specialRe = /trick or trade|world championship|deck exclusives|miscellaneous|prize pack|blister exclusives|battle academy|league & championship|championship|staff|pre-?release|southeast asia|\(gym\)/i;
            const narrowPlain = (arr) => {
                if (arr.length <= 1) return arr;
                const plain = arr.filter((c) => setPenalty([c.ref, c.name, c.number, c.set_abbr, c.group]) === 0
                    && !specialRe.test(`${c.group || ''} ${c.name || ''}`)
                    && !patternNameOf(c.name || ''));
                return plain.length >= 1 && plain.length < arr.length ? plain : arr;
            };

            const fracs = [...rawText.matchAll(/\b(\d{1,4})\s*\/\s*(\d{2,4})\b/g)].map((m) => [m[1].replace(/^0+/, '') || '0', m[2].replace(/^0+/, '') || '0']);
            if (fracs.length) {
                const matched = new Set();
                for (const [oNum, oDen] of fracs) {
                    if (oDen === leadDen) { matched.clear(); break; }
                    const denHits = sameNamePool.filter((c) => {
                        const cp = String(c.number || '').split('/');
                        if (cp.length !== 2) return false;
                        const cNum = cp[0].replace(/\D/g, '').replace(/^0+/, '') || '0';
                        const cDen = cp[1].replace(/\D/g, '').replace(/^0+/, '') || '';
                        if (!cDen || cDen !== oDen) return false;
                        return oNum === cNum || oNum.endsWith(cNum) || (oNum.length >= 1 && cNum.endsWith(oNum));
                    });
                    if (denHits.length === 1 && denHits[0].ref !== lead) {
                        matched.add(denHits[0].ref);
                    } else if (!denHits.length) {
                        let denOnly = sameNamePool.filter((c) => {
                            const cp = String(c.number || '').split('/');
                            if (cp.length !== 2) return false;
                            const cDen = cp[1].replace(/\D/g, '').replace(/^0+/, '') || '';
                            return Boolean(cDen && cDen === oDen);
                        });
                        denOnly = narrowPlain(denOnly);
                        if (denOnly.length === 1 && denOnly[0].ref !== lead) matched.add(denOnly[0].ref);
                    }
                }
                if (matched.size === 1) return [...matched][0];
            }
            // Noisy alphanumeric numerator with an exact unique 3-digit denominator (e.g. "n2n/086" vs ASC "059/217").
            const slashDens = [...rawText.matchAll(/[0-9A-Za-z]{2,4}\s*\/\s*(\d{3})\b/g)]
                .map((m) => m[1].replace(/^0+/, '') || '0');
            if (slashDens.length) {
                const dMatched = new Set();
                for (const oDen of slashDens) {
                    if (!oDen || oDen === leadDen) { dMatched.clear(); break; }
                    let denOnly = sameNamePool.filter((c) => {
                        const cp = String(c.number || '').split('/');
                        if (cp.length !== 2) return false;
                        const cDen = cp[1].replace(/\D/g, '').replace(/^0+/, '') || '';
                        return Boolean(cDen && cDen === oDen);
                    });
                    denOnly = narrowPlain(denOnly);
                    if (denOnly.length === 1 && denOnly[0].ref !== lead) dMatched.add(denOnly[0].ref);
                }
                if (dMatched.size === 1) return [...dMatched][0];
            }
            // Exact 2-3 digit numerator with a 1-char-corrupted or truncated denominator
            // (e.g. SVI "104/198" -> "104/190", BLK "079/086" -> "0a79/0b6", DRI "176/182" -> "176/12", "081/182" -> "081V18").
            const fuzzyFracs = [
                ...[...rawText.matchAll(/(?:^|[^0-9])(\d{2,3})\s*\/\s*([0-9A-Za-z]{2,4})\b/g)]
                    .map((m) => [m[1].replace(/^0+/, '') || '0', m[2].toUpperCase(), m[1]]),
                ...[...rawText.matchAll(/\b(\d{3})V(\d{2,3})\b/g)]
                    .map((m) => [m[1].replace(/^0+/, '') || '0', m[2].toUpperCase(), m[1]]),
            ];
            if (fuzzyFracs.length) {
                const isSubseq = (sub, full) => {
                    let j = 0;
                    for (let i = 0; i < full.length && j < sub.length; i++) if (full[i] === sub[j]) j++;
                    return j === sub.length;
                };
                const nearDen = (rawDen, candDen, rawNum) => {
                    const oD = rawDen.replace(/^0+/, '') || rawDen;
                    const cD = candDen.replace(/^0+/, '') || candDen;
                    if (!oD || !cD) return false;
                    if (oD === cD) return true;
                    // Common OCR confusions (O/Q/D->0, I/L->1, S->5, B->8, A->4)
                    const normD = oD.replace(/[OQD]/g, '0').replace(/[IL]/g, '1').replace(/A/g, '4').replace(/S/g, '5').replace(/B/g, '8');
                    if (normD === cD) return true;
                    if (normD.length === cD.length) {
                        let diff = 0;
                        for (let i = 0; i < cD.length; i++) if (normD[i] !== cD[i]) diff++;
                        if (diff <= 1) return true;
                    }
                    // Truncated/extra trailing char with matching 2-digit prefix (e.g. "19n" vs "198", "18" vs "182")
                    if (cD.length >= 3 && normD.length >= 2 && cD.slice(0, 2) === normD.slice(0, 2)) return true;
                    // Exact 3-digit numerator + 2-digit subsequence of a 3-digit denominator (e.g. "176/12" vs "176/182")
                    if (rawNum && rawNum.length === 3 && cD.length === 3 && normD.length === 2 && /^\d{2}$/.test(normD) && isSubseq(normD, cD)) return true;
                    // 3-digit zero-padded numerator + 0/O-prefixed garbled denominator matching a 0xx set (e.g. "054/03" or "054/ODs0" vs "054/094")
                    if (rawNum && rawNum.length === 3 && rawNum[0] === '0' && candDen.length === 3 && candDen[0] === '0' && /^[0O]/.test(rawDen)) return true;
                    return false;
                };
                const fMatched = new Set();
                for (const [oNum, oDenRaw, rawNum] of fuzzyFracs) {
                    if (!oNum || oNum === leadNum) { fMatched.clear(); break; }
                    let hits = sameNamePool.filter((c) => {
                        const cp = String(c.number || '').split('/');
                        if (cp.length !== 2) return false;
                        const cNum = cp[0].replace(/\D/g, '').replace(/^0+/, '') || '0';
                        const cDen = cp[1].replace(/\D/g, '') || '';
                        return cNum === oNum && nearDen(oDenRaw, cDen, rawNum);
                    });
                    hits = narrowPlain(hits);
                    if (hits.length === 1 && hits[0].ref !== lead) fMatched.add(hits[0].ref);
                }
                if (fMatched.size === 1) return [...fMatched][0];
            }
            return null;
        };
        const fuzzyHit = matchPokeFractionText(text);
        if (fuzzyHit) return fuzzyHit;
        // Direct REC fallback on tight bottom-left number strips when detector-based tieBreak missed
        // an exact cross-set fraction (e.g. SV/ME Trainers/ex where black pill confuses ppocr_det).
        if (!printsSourceSetCode(pool[0])) {
            const leadNameD = pokeNameId(pool[0]?.name || '');
            const sameNameD = leadNameD ? pool.filter((c) => pokeNameId(c.name) === leadNameD) : pool;
            const fracNums = new Set(sameNameD.map((c) => canonNumber(c.number || '')).filter((n) => n.includes('/')));
            const fracSets = new Set(sameNameD.map((c) => String(c.set_abbr || '').toUpperCase()).filter(Boolean));
            if (fracNums.size >= 2 && fracSets.size >= 2) {
                const cardD = await loadPokemonScanCard(row);
                if (cardD?.data) {
                    const { recognizeDirectBatch } = await import('../core/ocr/engine.js');
                    const stretchStrip = (im) => {
                        if (!im?.data) return im;
                        const ch = im.channels || 4;
                        const d = new Uint8ClampedArray(im.data);
                        let lo = 255, hi = 0;
                        for (let i = 0; i < d.length; i += ch) {
                            const g = ch === 1 ? d[i] : ((d[i] * 77 + d[i + 1] * 150 + d[i + 2] * 29) >> 8);
                            if (g < lo) lo = g;
                            if (g > hi) hi = g;
                        }
                        const span = Math.max(1, hi - lo);
                        for (let i = 0; i < d.length; i += ch) {
                            const lim = ch === 1 ? 1 : 3;
                            for (let c = 0; c < lim; c++) d[i + c] = Math.min(255, Math.max(0, Math.round(((d[i + c] - lo) * 255) / span)));
                        }
                        return { data: d, width: im.width, height: im.height, channels: ch };
                    };
                    const strips = [
                        [0.135, 0.925, 0.165, 0.032],
                        [0.135, 0.935, 0.165, 0.032],
                        [0.135, 0.945, 0.165, 0.032],
                        [0.135, 0.955, 0.165, 0.032],
                        [0.125, 0.962, 0.180, 0.032],
                    ].map((r) => stretchStrip(cropPixels(cardD, r)));
                    const dReads = await recognizeDirectBatch(strips, game).catch(() => []);
                    const directHits = new Set();
                    let leadSeen = false;
                    for (const dr of dReads) {
                        const dn = dr?.number || '';
                        if (!dn || !dn.includes('/')) continue;
                        if (numbersMatch(pool[0]?.number, dn)) { leadSeen = true; break; }
                        const exRef = exactFractionRef(sameNameD, dn, lead);
                        if (exRef) directHits.add(exRef);
                    }
                    if (!leadSeen && directHits.size === 1) return [...directHits][0];
                }
            }
        }
        if (printsSourceSetCode(pool[0]) && (!tb?.number || numbersMatch(pool[0]?.number, tb.number))) return null;
        if (!text) return null;
        const codes = setCodesIn(text, cands, { gluedLang: true });
        if (codes.size !== 1) return null;
        const code = [...codes][0];
        const leadAbbr = String(pool[0]?.set_abbr || '').toUpperCase();
        if (!code || code.length < 3 || code === leadAbbr) return null;
        const hits = pool.filter((c) => String(c.set_abbr || '').toUpperCase() === code);
        return hits.length === 1 && hits[0].ref !== lead ? hits[0].ref : null;
    } catch {
        return null;
    }
}

export async function resolveScanCands(row, { thumb = null, pack = null, fetchDetails = null, maxCands = 5, allow = null, prefer = '', rarities = null, framePhoto = false, pokemonPill = true } = {}) {
    if (!row?.cands?.length) return row?.cands || [];
    const mask = validAllow(pack, allow);
    if (mask) {
        const chosenRef = row.cands[row.choice || 0]?.ref || '';
        const decidedRef = row.cands.find((c) => c.printingState === 'likely')?.ref || '';
        row.cands = row.cands.filter((c) => candAllowed(pack, mask, c.ref));
        if (!row.cands.length) return row.cands;
        const ci = chosenRef ? row.cands.findIndex((c) => c.ref === chosenRef) : -1;
        row.choice = ci >= 0 ? ci : 0;
        if (decidedRef && !row.cands.some((c) => c.ref === decidedRef) && row.ocrState === 'decided') row.ocrState = undefined;
        if (row.autoPrinting && !row.cands.some((c) => c.ref === row.autoPrinting.ref)) delete row.autoPrinting;
    }
    if (fetchDetails) {
        const need = detailRefs(row.cands, maxCands > 5 ? maxCands : 40).filter((ref) => !row.details?.[ref]);
        if (need.length) {
            const fetched = await fetchDetails(need).catch(() => ({}));
            row.details = { ...(row.details || {}), ...fetched };
        }
    }
    // Captured before the cap. Variant siblings inserted after the lead can push a rank-5
    // same-name printing (Night Stretcher 196/217, a Deck Exclusives finish) out of the 5.
    const pokemonInitial = row.cands.slice();
    const initialLeadRef = pokemonInitial[0]?.ref;
    row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, '', pack, mask);
    const expandedLeadRef = row.cands[0]?.ref;
    const gameKey = String(pack?.game || row?.game || '');
    const isPokemonGame = !gameKey || gameKey === 'tcgp:3' || gameKey === 'tcgp:85' || gameKey === 'tcgt:6';
    if (!row.touched && gameKey === 'tcgp:79' && thumb?.data && row.cands.length >= 2) {
        const c0 = row.cands[0];
        const c0Name = row.details?.[c0?.ref]?.name || c0?.tuple?.[1] || '';
        if (/\(Hyperspace\)/i.test(c0Name)) {
            const plainSib = row.cands.find((c) => {
                const nm = row.details?.[c.ref]?.name || c.tuple?.[1] || '';
                return nm.includes('//') && !/\(Hyperspace/i.test(nm) && baseName(nm) === baseName(c0Name);
            }) || row.cands.find((c) => {
                const nm = row.details?.[c.ref]?.name || c.tuple?.[1] || '';
                return !/\((?:Hyperspace|Foil|Showcase|Prestige|Serialized)/i.test(nm) && baseName(nm) === baseName(c0Name);
            });
            if (plainSib) {
                const swuOcr = String(c0.ocr || row.ocrNumber || '').trim();
                const c0Num = String(row.details?.[c0.ref]?.number || c0.tuple?.[2] || '').trim();
                const pNum = String(row.details?.[plainSib.ref]?.number || plainSib.tuple?.[2] || '').trim();
                const ocrLocksHyperspace = Boolean(
                    swuOcr && c0Num && numbersMatch(c0Num, swuOcr) && (!pNum || !numbersMatch(pNum, swuOcr))
                );
                if (!ocrLocksHyperspace) {
                    const swuDark = (rgba) => {
                        if (!rgba || rgba.length < 200 * 280 * 4) return 0;
                        let dark = 0, tot = 0;
                        for (let y = 25; y < 245; y++) {
                            for (const x of [3, 4, 5, 6, 7, 192, 193, 194, 195, 196]) {
                                const i = (y * 200 + x) * 4;
                                if (0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2] < 35) dark++;
                                tot++;
                            }
                        }
                        return dark / tot;
                    };
                    const sDark = swuDark(thumb.data);
                    if (sDark >= 0.94) {
                        const [hRgba, pRgba] = await Promise.all([
                            loadRgba200(refImage(c0.tuple, row.details?.[c0.ref])).catch(() => null),
                            loadRgba200(refImage(plainSib.tuple, row.details?.[plainSib.ref])).catch(() => null),
                        ]);
                        const hDark = hRgba ? swuDark(hRgba) : 1;
                        const pDark = pRgba ? swuDark(pRgba) : 0;
                        if (hDark <= 0.85 && (pDark >= 0.94 || (row.details?.[plainSib.ref]?.name || plainSib.tuple?.[1] || '').includes('//'))) {
                            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, plainSib.ref, pack, mask);
                            if ('choice' in row) row.choice = 0;
                        }
                    }
                }
            }
        }
    }
    // English SV / ME set-code pill, read once per resolve and only when the lead actually has a
    // pill-splittable printing, watermark family (PRE/BLK/WHT/ASC), or matte-border Cosmos check.
    let pillRead = null;
    const leadPillNeeded = () => {
        const lead = row.cands[0];
        if (!lead) return false;
        const det = row.details || {};
        if (!isPokemonSvMePillSet(det[lead.ref] || lead.tuple)) return false;
        if (decidePokemonPillPrinting(row.cands, det, 'black') || decidePokemonPillPrinting(row.cands, det, 'white')) return true;
        if (hasPokemonPillFamily(row.cands, det)) return true;
        // detectCosmosRef checks `polarity !== 'white'` only for non-Holo, non-promo SV/ME C/U cards.
        if (row.cands.length >= 2) {
            const prints = (det[lead.ref]?.printings || lead.tuple?.[7] || []).map((v) => String(v?.label || ''));
            const hasHolo = prints.some((l) => /^holofoil$/i.test(l));
            const nm = lead.name || lead.tuple?.[1] || det[lead.ref]?.name || '';
            const grp = lead.tuple?.[4] || det[lead.ref]?.group_name || '';
            const isPromo = COSMOS_RE.test(nm) || /miscellaneous cards|blister exclusives/i.test(grp);
            if (!hasHolo && !isPromo && prints.length > 0) return true;
        }
        return false;
    };
    const leadPillInfo = async () => {
        if (!pokemonPill || (gameKey && gameKey !== 'tcgp:3')) return null;
        if (!leadPillNeeded()) return null;
        pillRead ||= pokemonScanPill(row).catch(() => null);
        return (await pillRead) || null;
    };
    const leadPill = async () => (await leadPillInfo())?.polarity || null;
    const ygoRegionPair = (() => {
        if (gameKey !== 'tcgp:2' || !row.cands?.length) return false;
        const n0 = String(row.details?.[row.cands[0]?.ref]?.number || row.cands[0]?.tuple?.[2] || '').toUpperCase();
        const m0 = /^([A-Z0-9]{2,5})-(?:EN)?(?:AE|DE)?0*(\d+[A-Z]?)$/.exec(n0);
        if (!m0) return false;
        return row.cands.slice(1, 5).some((c) => {
            const nc = String(row.details?.[c?.ref]?.number || c?.tuple?.[2] || '').toUpperCase();
            const mc = /^([A-Z0-9]{2,5})-(?:EN)?(?:AE|DE)?0*(\d+[A-Z]?)$/.exec(nc);
            return mc && mc[1] === m0[1] && mc[2] === m0[2] && nc !== n0;
        });
    })();
    const ygoDecidedNoRaw = gameKey === 'tcgp:2' && row.ocrState === 'decided' && !row.ocrText && !row._ygoOcrReason;
    if (gameKey === 'tcgp:2' && row.ocrState === 'decided' && !row._ygoOcrReason && row.ocrText && row.cands.length) {
        const c0InitNum = row.details?.[row.cands[0].ref]?.number || row.cands[0].tuple?.[2] || '';
        const rawLines = String(row.ocrText).split('\n').map((s) => s.trim()).filter(Boolean);
        if (c0InitNum && rawLines.length) {
            const sc = scoreCandidateSetCodeOcr(c0InitNum, rawLines);
            if (ygoVerifiedFullCode(sc.reason)) {
                row._ygoOcrReason = sc.reason;
                if (row.cands[0]?.printingState === 'likely' && row.printingState === 'ambiguous') {
                    row.printingState = 'likely';
                }
            }
        }
    }
    if (!row.touched && gameKey === 'tcgp:2' && (row.ocrState !== 'decided' || (!row.ocrText && (ygoRegionPair || (!row._ygoOcrReason && ygoHasDifferentCode(row))))) && row.cands.length >= 2) {
        const ygoEchoRetry = ygoDecidedNoRaw && !ygoRegionPair;
        // state_json stores ocrn, never ocrText. A saved ocrn that canon-matches the
        // lead ("LVAL-EN15" vs LVAL-EN015, "EEN-EN59" vs EEN-EN059) is not a read of
        // the rival printing. Different set codes are read off the scan.
        if (!row.ocrText && ygoHasDifferentCode(row)) {
            const read = await readYugiohSetCode(row, pack, mask).catch(() => '');
            if (read) row.ocrText = read;
        }
        const ygoRawLines = row.ocrText ? String(row.ocrText).split('\n').filter(Boolean) : [];
        let ygoOcrLines = ygoRawLines.slice();
        if (!ygoOcrLines.length && row.ocrNumber) ygoOcrLines.push(String(row.ocrNumber));
        if (ygoOcrLines.length) {
            const base0 = baseName(row.details?.[row.cands[0]?.ref]?.name || row.cands[0]?.tuple?.[1] || '');
            const ygoPool = row.cands.map((c) => ({
                ref: c.ref,
                number: row.details?.[c.ref]?.number || c.tuple?.[2] || '',
                name_id: baseName(row.details?.[c.ref]?.name || c.tuple?.[1] || '') === base0 ? 1 : 0,
            }));
            // Pull same-base pack siblings into the YGO OCR pool so exact set-code reads
            // (e.g. DUPO-EN091 / LED8-EN005) recover printings outside the top-5 hash window.
            if (base0 && pack?.refs) {
                const seenYgo = new Set(ygoPool.map((c) => c.ref));
                const baseList = getPackIndex(pack)?.byBase.get(base0) || [];
                for (let k = 0; k < baseList.length; k++) {
                    const j = baseList[k];
                    if (mask && !mask[j]) continue;
                    const t = pack.refs[j];
                    if (!t?.[0] || seenYgo.has(t[0])) continue;
                    seenYgo.add(t[0]);
                    ygoPool.push({ ref: t[0], number: t[2] || '', name_id: 1, tuple: t, fromPack: true });
                }
            }
            let ygoMatch = matchYugiohCandidatesByOcr(ygoPool, ygoOcrLines);
            if (!ygoMatch && row.ocrNumber && ygoRawLines.length) {
                ygoOcrLines = [...ygoRawLines, String(row.ocrNumber)];
                ygoMatch = matchYugiohCandidatesByOcr(ygoPool, ygoOcrLines);
            }
            // When an exact set-code read matches multiple printings of that set (e.g. LED8-EN005
            // Ultra vs Ghost Rare, or MAGO-EN013 Original Art vs Alternate Art) and the current lead is a
            // different set, prefer the closest artwork hash when distances differ by > 1.5 bits, else lowest setPenalty.
            const ygoDistOf = (ref) => {
                const rc = row.cands.find((c) => c.ref === ref);
                if (rc && Number.isFinite(Number(rc.d))) return Number(rc.d);
                if (row.query?.lo && pack?.lo) {
                    const idx = getPackIndex(pack)?.byRef.get(ref) ?? -1;
                    if (idx >= 0) return refDistance(pack, row.query, idx);
                }
                return Infinity;
            };
            const ygoTargetRef = ygoMatch?.decidedRef || (
                ygoMatch && (ygoMatch.conf || 0) >= 0.90 && Array.isArray(ygoMatch.hits) && ygoMatch.hits.length >= 2
                && !ygoMatch.hits.includes(row.cands[0]?.ref)
                    ? ygoMatch.hits.slice().sort((a, b) => {
                        const da = ygoDistOf(a), db = ygoDistOf(b);
                        if (Number.isFinite(da) && Number.isFinite(db) && Math.abs(da - db) > 1.5) return da - db;
                        const ta = ygoPool.find((c) => c.ref === a)?.tuple || row.cands.find((c) => c.ref === a)?.tuple;
                        const tb = ygoPool.find((c) => c.ref === b)?.tuple || row.cands.find((c) => c.ref === b)?.tuple;
                        return setPenalty(ta) - setPenalty(tb) || (da - db);
                    })[0]
                    : null
            );
            // When raw OCR lines exist (row.ocrText), verify against raw lines so an undecided canonicalized
            // ocrNumber echo (e.g. "NTR-EN2" -> NTR-EN002 on #111) cannot spoof exact verification.
            const ygoRawReason = ygoRawLines.length && (ygoMatch?.rawNumber || ygoMatch?.number)
                ? scoreCandidateSetCodeOcr(ygoMatch.rawNumber || ygoMatch.number, ygoRawLines).reason
                : (ygoMatch?.reason || '');
            const ygoVerified = ygoVerifiedFullCode(ygoRawReason);
            if (ygoEchoRetry && !(ygoVerified && (ygoMatch?.conf || 0) >= 0.90 && ygoTargetRef && ygoTargetRef !== row.cands[0]?.ref)) {
                row.ocrText = '';
            } else {
            if (ygoRawReason || ygoMatch?.reason) row._ygoOcrReason = ygoRawReason || ygoMatch.reason;
            const ygoRowCand = row.cands.find((c) => c.ref === ygoTargetRef);
            const ygoTargetPool = ygoPool.find((c) => c.ref === ygoTargetRef);
            const ygoTargetTuple = ygoTargetPool?.tuple || ygoRowCand?.tuple;
            const ygoTargetDet = row.details?.[ygoTargetRef];
            const ygoGoldBorder = /\b(?:maximum gold|gold series|premium gold rare|gold rare)\b/i.test(
                `${ygoTargetDet?.group_name || ygoTargetTuple?.[4] || ''} ${ygoTargetDet?.rarity || ygoTargetTuple?.[5] || ''}`,
            );
            const ygoUniqueVerified = Boolean(
                ygoMatch?.decidedRef
                && Array.isArray(ygoMatch.hits) && ygoMatch.hits.length === 1
                && ygoVerified
                && (ygoMatch.conf || 0) >= 0.90
            );
            const ygoLeadD = Number(row.cands[0]?.d ?? row.d);
            let ygoCandD = Number(ygoRowCand?.d);
            if (!Number.isFinite(ygoCandD) && ygoTargetRef && row.query?.lo && pack?.lo) {
                const idx = getPackIndex(pack)?.byRef.get(ygoTargetRef) ?? -1;
                if (idx >= 0) ygoCandD = refDistance(pack, row.query, idx);
            }
            const ygoMaxDistGap = (ygoVerified && ygoMatch && (ygoMatch.conf || 0) >= 0.85 && ygoTargetPool?.name_id === 1)
                ? (ygoGoldBorder && (ygoMatch.conf || 0) >= 0.90 && (!Number.isFinite(ygoCandD) || ygoCandD <= 16.0) ? 8.5 : 6.0)
                : FAR_D;
            const ygoTooFar = (Number.isFinite(ygoLeadD) && Number.isFinite(ygoCandD) && ygoCandD - ygoLeadD > ygoMaxDistGap)
                || (ygoMaxDistGap === FAR_D && farFromScan(row, pack, ygoTargetRef));
            const ygoQcsrLeadProtected = !ygoVerified
                && Boolean(ygoTargetRef)
                && ygoIsQcsr(row.cands[0], row.details || {})
                && !ygoIsQcsr(ygoRowCand || ygoTargetPool || { ref: ygoTargetRef }, row.details || {})
                && Boolean(thumb?.data && ygoQcsrGrid200(thumb.data)?.isStrongQcsr);
            if (ygoTargetRef && ygoTargetRef !== row.cands[0]?.ref && !ygoTooFar && !ygoQcsrLeadProtected) {
                // 0.90 + verified full code keeps one-glyph foil reads ("MAMA-ENO95", "MVPI-ENO51");
                // unverified or canonicalized echo reads cannot bypass visual verification or inject pack-only refs.
                const exact = ygoVerified && (ygoMatch.conf || 0) >= 0.90;
                const leadNum0 = row.details?.[row.cands[0]?.ref]?.number || row.cands[0]?.tuple?.[2] || '';
                const ygoImagelessExempt = !exact
                    && Number(row.details?.[ygoTargetRef]?.image_count) === 0
                    && (ygoMatch.conf || 0) >= 0.80
                    && /pre=0\.0\b/.test(ygoRawReason || ygoMatch?.reason || '')
                    && (!leadNum0 || scoreCandidateSetCodeOcr(leadNum0, ygoOcrLines).score === 0);
                const agrees = exact || ygoImagelessExempt || !thumb?.data || await ygoOcrVoteAgrees(row, thumb, ygoTargetRef);
                let hit = agrees ? ygoRowCand : null;
                if (!hit && agrees && exact) {
                    const packEntry = ygoPool.find((c) => c.ref === ygoTargetRef && c.tuple);
                    if (packEntry) {
                        if (fetchDetails && !row.details?.[packEntry.ref]) {
                            const more = await fetchDetails([packEntry.ref]).catch(() => ({}));
                            row.details = { ...(row.details || {}), ...more };
                        }
                        hit = { ref: packEntry.ref, tuple: packEntry.tuple, confidence: row.cands[0]?.confidence ?? 95, match_pct: row.cands[0]?.match_pct ?? 95, d: Number.isFinite(ygoCandD) ? ygoCandD : null, fromPack: true };
                        row.cands.push(hit);
                    }
                }
                const leadD = Number(row.cands[0]?.d ?? row.d);
                const phoneFar = (row.source === 'phone' || row.source === 'webcam') && !exact
                    && hit && Number.isFinite(Number(hit.d)) && Number.isFinite(leadD) && Number(hit.d) - leadD > 1.2;
                if (hit && !phoneFar) {
                    hit.printingState = 'likely';
                    hit.ocr = ygoMatch.number;
                    row.ocrNumber = ygoMatch.number;
                    row.ocrState = 'decided';
                    row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, ygoTargetRef, pack, mask);
                    if ('choice' in row) row.choice = 0;
                    if (ygoUniqueVerified && row.cands[0]?.ref === ygoMatch.decidedRef) {
                        row.printingState = 'likely';
                        row.cands[0].printingState = 'likely';
                    }
                }
            } else if (ygoUniqueVerified && ygoMatch.decidedRef === row.cands[0]?.ref) {
                row.printingState = 'likely';
                row.cands[0].printingState = 'likely';
                row.cands[0].ocr = ygoMatch.number;
                row.ocrNumber = ygoMatch.number;
                row.ocrState = 'decided';
            }
            }
        }
    }
    if (ygoDecidedNoRaw && !row._ygoOcrReason && row.cands.length) {
        const c0InitNum = row.details?.[row.cands[0].ref]?.number || row.cands[0].tuple?.[2] || '';
        const c0OcrNum = row.cands[0]?.ocr || row.ocrNumber || '';
        if (c0InitNum && c0OcrNum) {
            const sc = scoreCandidateSetCodeOcr(c0InitNum, [c0OcrNum]);
            if (ygoVerifiedFullCode(sc.reason)) {
                row._ygoOcrReason = sc.reason;
                if (row.cands[0]?.printingState === 'likely' && row.printingState === 'ambiguous') {
                    row.printingState = 'likely';
                }
            }
        }
    }
    let prePillCornerApplied = false;
    if (!row.touched && row.cands.length) {
        const isLiveCapture = row?.source === 'phone' || row?.source === 'webcam';
        const energy = (isPokemonGame && thumb?.data && pack?.refs)
            ? await pokemonBasicEnergyReprintChoice({
                lead: row.cands[0],
                scanRgba: thumb.data,
                refs: pack.refs,
                allow: mask,
                ocrNumber: row.ocrNumber,
                load: (t) => loadRgba200(refImage(t, row.details?.[t?.[0]])),
                loadHi: () => loadPokemonScanCard(row),
            }).catch(() => null)
            : null;
        if (energy?.stage === 'dp_unnumbered') row._pokeDpRef = energy.ref;
        else if (energy?.ref) row._pokeStampDemoteRef = energy.ref;
        const repRef = energy?.ref || ((gameKey === 'tcgp:62' || gameKey === 'tcgp:79')
            ? null
            : await detectReprintRef(row, thumb, pack, { restricted: isLiveCapture, allow: mask }).catch(() => null));
        if (typeof globalThis.nspTraceReprint === 'function') {
            globalThis.nspTraceReprint({ stage: 'reprint', lead: row.cands[0]?.ref, got: repRef, ocrDecided: row.ocrState === 'decided' });
        }
        const leadGroupName = row.details?.[row.cands[0]?.ref]?.group_name || row.cands[0]?.tuple?.[4] || '';
        const isPreOrPpLead = gameKey === 'tcgp:1' && /\b(?:prerelease|promo pack)\b/i.test(leadGroupName);
        const isVerifiedIb = gameKey === 'tcgp:68' && row?._opIllustrationBoxRef === repRef;
        const isVerifiedMtg = gameKey === 'tcgp:1' && (
            row?._mtgListDecidedRef === repRef
            || row?._mtgListVerifiedRef === repRef
            || row?._mtgStampDecidedRef === repRef
            || row?._mtgSymCornerRef === repRef
        );
        const injectedBlind = repRef && isLiveCapture && !isPreOrPpLead && !isVerifiedIb && !isVerifiedMtg && !row.cands.some((c) => c.ref === repRef) && !row.details?.[repRef]?.name;
        const leadCanon = canonNumber(row.details?.[row.cands[0]?.ref]?.number || row.cands[0]?.tuple?.[2] || '');
        const repCanon = canonNumber(row.details?.[repRef]?.number || '');
        const samePrintedCode = gameKey === 'tcgp:2' && leadCanon && repCanon && leadCanon === repCanon;
        let repApplied = false;
        if (repRef && !injectedBlind && !row.touched && row.cands[0]?.ref !== repRef && (samePrintedCode || !farFromScan(row, pack, repRef))) {
            if (fetchDetails && !row.details?.[repRef]) {
                const more = await fetchDetails([repRef]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, repRef, pack, mask);
            if ('choice' in row) row.choice = 0;
            repApplied = true;
        }
        const repDecided = Boolean(repApplied || (repRef && !injectedBlind && repRef === row.cands[0]?.ref));
        if (!repDecided && COLLECTOR_OCR_GAMES.has(gameKey) && !row.touched) {
            const ocrRef = await collectorOcrRef(row).catch(() => null);
            if (ocrRef) globalThis.nspTraceReprint?.({ stage: 'collector_ocr', lead: row.cands[0]?.ref, got: ocrRef });
            if (ocrRef && row.cands[0]?.ref !== ocrRef && !farFromScan(row, pack, ocrRef)) {
                if (fetchDetails && !row.details?.[ocrRef]) {
                    const more = await fetchDetails([ocrRef]).catch(() => ({}));
                    row.details = { ...(row.details || {}), ...more };
                }
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, ocrRef, pack, mask);
                if ('choice' in row) row.choice = 0;
            }
        }
        if (!repDecided && gameKey === 'tcgp:1' && !row.touched) {
            const hasViableOcrRival = Array.isArray(row.cands) && row.cands.length >= 2
                && row.cands.slice(1, 5).some((c) => c && c.ref !== row.cands[0]?.ref && !farFromScan(row, pack, c.ref));
            const ocrRef = hasViableOcrRival ? await mtgSetCodeOcrRef(row, thumb, pack).catch(() => null) : null;
            if (ocrRef) globalThis.nspTraceReprint?.({ stage: 'mtg_setcode', lead: row.cands[0]?.ref, got: ocrRef });
            if (ocrRef && row.cands[0]?.ref !== ocrRef && !farFromScan(row, pack, ocrRef)) {
                if (fetchDetails && !row.details?.[ocrRef]) {
                    const more = await fetchDetails([ocrRef]).catch(() => ({}));
                    row.details = { ...(row.details || {}), ...more };
                }
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, ocrRef, pack, mask);
                if ('choice' in row) row.choice = 0;
            }
        }
        // Multi-set art-cluster ties with different collector numbers (e.g. Iono's Wattrel ASC 071/217 vs JTG 054/159):
        // resolve the printed collector number BEFORE detectPokemonPillVariant so an ASC white pill cannot hijack a JTG card.
        if (!repDecided && isPokemonGame && !row.touched && row.cands.length >= 2) {
            const leadBase = baseName(row.details?.[row.cands[0]?.ref]?.name || row.cands[0]?.tuple?.[1] || '');
            const sameBase = row.cands.filter((c) => baseName(row.details?.[c.ref]?.name || c.tuple?.[1] || '') === leadBase);
            const distinctNums = new Set(sameBase.map((c) => canonNumber(row.details?.[c.ref]?.number || c.tuple?.[2] || '')).filter(Boolean));
            const distinctSets = new Set(sameBase.map((c) => String(row.details?.[c.ref]?.group_abbr || c.tuple?.[3] || '').toUpperCase()).filter(Boolean));
            if (distinctNums.size >= 2 && distinctSets.size >= 2) {
                const preOcrRef = await pokemonCornerRef(row, pokemonInitial, pack, mask).catch(() => null);
                prePillCornerApplied = true;
                if (preOcrRef && row.cands[0]?.ref !== preOcrRef && !pokemonFar(row, pack, preOcrRef, pokemonInitial)) {
                    if (fetchDetails && !row.details?.[preOcrRef]) {
                        const more = await fetchDetails([preOcrRef]).catch(() => ({}));
                        row.details = { ...(row.details || {}), ...more };
                    }
                    row.cands = expandVariantCandidates(pokemonInitial, row.details || {}, maxCands, preOcrRef, pack, mask);
                    if ('choice' in row) row.choice = 0;
                }
            }
        }
        // Pokemon Basic Energy RGB hue tie-break within 2.5 bits (e.g. SVE Basic Psychic Energy vs Basic Water Energy).
        if (!repDecided && isPokemonGame && !row.touched && thumb?.data && row.cands.length >= 2) {
            const enRef = await pokemonBasicEnergyHueRef(row, thumb).catch(() => null);
            if (enRef && row.cands[0]?.ref !== enRef && !farFromScan(row, pack, enRef)) {
                if (fetchDetails && !row.details?.[enRef]) {
                    const more = await fetchDetails([enRef]).catch(() => ({}));
                    row.details = { ...(row.details || {}), ...more };
                }
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, enRef, pack, mask);
                if ('choice' in row) row.choice = 0;
            }
        }
        // PRE / BLK / WHT / ASC families: the pill picks base vs parallel; the watermark only splits parallels.
        const pillInfo = isPokemonGame ? await leadPillInfo() : null;
        const polarity = pillInfo?.polarity || null;
        const sfaRef = isPokemonGame
            ? pokemonSfaReverseEnergyChoice(thumb?.data, row.cands, row.details, polarity)
            : null;
        const pillVar = sfaRef
            ? { ref: sfaRef, printing: 'Reverse Holofoil', reason: 'sfa_hex_energy' }
            : (polarity
                ? await detectPokemonPillVariant(row, thumb, { polarity, pillSB: pillInfo?.sB ?? null, pillSL: pillInfo?.sL ?? null, live: isLiveCapture }).catch(() => null)
                : null);
        const wmRef = pillVar?.ref || (isPokemonGame ? await detectPokemonVariantRef(row, thumb, { gameKey }).catch(() => null) : null);
        if (wmRef) globalThis.nspTraceReprint?.({ stage: pillVar ? `poke_pill:${pillVar.reason}` : 'poke_watermark', lead: row.cands[0]?.ref, got: wmRef });
        // ASC / PRE / BLK / WHT / SV / ME Cosmos Holo twins print the same black pill as the base, so that call cannot rule Cosmos out.
        const wmBlocksCosmos = pillVar ? !/^(?:asc|pill)_black_base$|^sv_me_black_set_pill$|^asc_other_set_abstain$/.test(pillVar.reason || '') : !!wmRef;
        const pokeGate = /^(?:asc_white_pattern|asc_black_wm_override|pill_white_pokeball|pill_white_masterball|pill_white_pattern|pre_special_pattern|bw_special_pattern)$/.test(pillVar?.reason || '')
            ? { reason: pillVar.reason }
            : (!pillVar && wmRef ? { sv2aWatermark: true } : null);
        const totStampLocked = Boolean(row._pokeTotStampRef && row._pokeTotStampRef === row.cands[0]?.ref);
        let wmApplied = false;
        if (wmRef && !row.touched && !totStampLocked && row.cands[0]?.ref !== wmRef && !farFromScan(row, pack, wmRef, pokeGate)) {
            if (fetchDetails && !row.details?.[wmRef]) {
                const more = await fetchDetails([wmRef]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, wmRef, pack, mask);
            if ('choice' in row) row.choice = 0;
            wmApplied = true;
        }
        const wmDecided = Boolean(wmApplied || (wmRef && wmRef === row.cands[0]?.ref));
        if (pillVar?.printing && row.cands[0]?.ref === pillVar.ref) {
            row.autoPrinting = pillPrintingOf(pillVar.ref, pillVar.printing, pillVar.reason);
        }
        let cosRef = null;
        const curIsCosmos = COSMOS_RE.test(row.details?.[row.cands[0]?.ref]?.name || row.cands[0]?.tuple?.[1] || '');
        if ((!repApplied || curIsCosmos) && !wmBlocksCosmos && isPokemonGame) {
            const cosOpts = { polarity, allow: mask, loadScanCard: () => loadPokemonScanCard(row) };
            if (initialLeadRef && initialLeadRef !== row.cands[0]?.ref && /\((?:Reverse\s+)?(?:Cosmos? Holo|Cosmo(?:s)? Foil)\)/i.test(row.details?.[initialLeadRef]?.name || pokemonInitial[0]?.tuple?.[1] || '')) {
                const origRow = { ...row, cands: pokemonInitial };
                const origCos = await detectCosmosRef(origRow, pack, thumb, cosOpts).catch(() => null);
                if (origCos === initialLeadRef) cosRef = origCos;
            }
            if (!cosRef) cosRef = await detectCosmosRef(row, pack, thumb, cosOpts).catch(() => null);
        }
        if (cosRef && !row.touched && row.cands[0]?.ref !== cosRef && !farFromScan(row, pack, cosRef)) {
            if (fetchDetails && !row.details?.[cosRef]) {
                const more = await fetchDetails([cosRef]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, cosRef, pack, mask);
            if ('choice' in row) row.choice = 0;
        }
        // Unverified high-penalty promo/special-foil/starter-deck tie demotion (before detectGameVariant
        // so foil/finish detection runs on the demoted everyday printing, e.g. MTG plains/extended-art
        // demoted from Surge Foil, One Piece Dash Pack/Textured Foil, Grand Archive Pantheon Deck).
        if (!row.touched && row.ocrState !== 'decided' && row.cands.length >= 2 && row.cands[0]?.ref === initialLeadRef
            && !repDecided && !wmDecided && !cosRef) {
            const lead0 = row.cands[0];
            const lead0T = (lead0.tuple && (lead0.tuple[1] || lead0.tuple[4])) ? lead0.tuple : null;
            const lead0NameSet = `${row.details?.[lead0.ref]?.name || lead0T?.[1] || ''} ${row.details?.[lead0.ref]?.group_name || lead0T?.[4] || ''}`;
            const lead0Num = String(row.details?.[lead0.ref]?.number || lead0T?.[2] || '');
            const lead0Ocr = String(row.ocrNumber || lead0.ocr || '').trim();
            const lead0OcrConfirmed = Boolean(lead0Ocr && lead0Num && numbersMatch(lead0Ocr, lead0Num));
            // Families with dedicated visual stamp/icon/finish detectors (The List, Promo Pack,
            // Prerelease, Prize Pack, Celebrations, World Championship, MTG special finishes)
            // must be decided by their visual detectors rather than setrank tie demotion.
            const leadHasVisualDetector = /\b(?:the list|promo pack|prerelease|prize pack|world championship|celebrations|surge foil|galaxy foil|confetti foil|raised foil|fracture foil|halo foil|ripple foil|mana foil|dragonscale foil|double rainbow|oil slick|step-and-compleat|silver scroll|foil etched|rainbow foil)\b/i.test(lead0NameSet);
            const locked = Boolean(
                lead0OcrConfirmed
                || leadHasVisualDetector
                || row._mtgListDecidedRef === lead0.ref
                || row._mtgListVerifiedRef === lead0.ref
                || row._mtgStampDecidedRef === lead0.ref
                || row._mtgDateBoxVerifiedRef === lead0.ref
                || row._mtgSymCornerRef === lead0.ref
                || row._opIllustrationBoxRef === lead0.ref
                || row._pokeTotStampRef === lead0.ref
                || row._pokeDpRef === lead0.ref
                || row._poke30DecidedRef === lead0.ref
                || row._pokeStampDemoteRef === lead0.ref
                || row.autoPrinting?.pill,
            );
            if (!locked) {
                const tupleFor = (c) => {
                    if (c.tuple && (c.tuple[1] || c.tuple[4])) return c.tuple;
                    const d = row.details?.[c.ref];
                    return d ? [c.ref, d.name || '', d.number || '', d.group_abbr || '', d.group_name || '', d.rarity || '', d.image || '', d.printings || d.variants || []] : c.tuple;
                };
                const leadT = tupleFor(lead0);
                const leadPen = setPenalty(leadT);
                if (leadPen > 0) {
                    const leadBase = baseName(row.details?.[lead0.ref]?.name || leadT?.[1] || '');
                    const leadNum = String(row.details?.[lead0.ref]?.number || leadT?.[2] || '');
                    const leadD = Number(lead0.d ?? row.d);
                    const lowestNmVal = (t) => {
                        let lo = Infinity;
                        for (const v of t?.[7] || []) if (Number.isFinite(v?.nm) && v.nm < lo) lo = v.nm;
                        return lo;
                    };
                    const rivals = [];
                    for (const c of row.cands.slice(1)) {
                        const ct = tupleFor(c);
                        const cPen = setPenalty(ct);
                        if (cPen >= leadPen) continue;
                        const cBase = baseName(row.details?.[c.ref]?.name || ct?.[1] || '');
                        if (!leadBase || cBase !== leadBase) continue;
                        const cd = Number(c.d);
                        const diff = (Number.isFinite(leadD) && Number.isFinite(cd)) ? (cd - leadD) : 0;
                        const cNum = String(row.details?.[c.ref]?.number || ct?.[2] || '');
                        const sameNum = Boolean(leadNum && cNum && numbersMatch(leadNum, cNum));
                        const okRareDemote = leadPen >= 4 && cPen < 4 && diff <= 1.0;
                        const okExactTie = leadPen < 4 && cPen === 0 && Math.abs(diff) <= 0.05 && sameNum;
                        if (!okRareDemote && !okExactTie) continue;
                        if (farFromScan(row, pack, c.ref)) continue;
                        rivals.push({ ref: c.ref, pen: cPen, sameNum: sameNum ? 0 : 1, nm: lowestNmVal(ct), d: Number.isFinite(cd) ? cd : 99 });
                    }
                    if (rivals.length) {
                        rivals.sort((a, b) => {
                            // A dramatically closer hash match (e.g. Extended Art @ 6.4 vs regular frame @ 8.3) wins first.
                            if (Math.abs(a.d - b.d) > 0.6) return a.d - b.d;
                            return a.sameNum - b.sameNum || a.pen - b.pen || a.nm - b.nm || a.d - b.d;
                        });
                        const bestRef = rivals[0].ref;
                        globalThis.nspTraceReprint?.({ stage: 'setrank_demote', lead: lead0.ref, got: bestRef, leadPen, candPen: rivals[0].pen });
                        if (fetchDetails && !row.details?.[bestRef]) {
                            const more = await fetchDetails([bestRef]).catch(() => ({}));
                            row.details = { ...(row.details || {}), ...more };
                        }
                        row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, bestRef, pack, mask);
                        if ('choice' in row) row.choice = 0;
                        if (row.autoPrinting && row.autoPrinting.ref !== row.cands[0]?.ref) row.autoPrinting = null;
                    }
                }
            }
        }
        const varRes = (repDecided && (pack?.game || row?.game) === 'tcgp:68')
            ? null
            : await detectGameVariant(row, thumb, pack, { framePhoto, allow: mask }).catch(() => null);
        if (varRes) globalThis.nspTraceReprint?.({ stage: `variant:${varRes.reason || ''}`, lead: row.cands[0]?.ref, got: varRes.ref });
        if (varRes && !row.touched) {
            const leadOcr = row.cands[0]?.ocr || '';
            const targetCand = row.cands.find((c) => c.ref === varRes.ref);
            const targetNum = row.details?.[varRes.ref]?.number || targetCand?.tuple?.[2] || '';
            const nameOf = (ref) => {
                const d = row.details?.[ref];
                return `${d?.name || ''} ${d?.group_name || ''}`;
            };
            const phoneBlocksReprintDemote = isLiveCapture
                && (pack?.game || row?.game) === 'tcgp:68'
                && /\breprint\b|PRB-\d/i.test(nameOf(row.cands[0]?.ref))
                && !/\breprint\b|PRB-\d/i.test(nameOf(varRes.ref))
                && varRes.metrics?.dedicatedSignal !== 'R3_rarity_star';
            const targetInHash = !!(targetCand && !targetCand.fromPack && row.cands[0]?.ref === initialLeadRef && !String(row.details?.[varRes.ref]?.name || '').includes('//'));
            const listBlocksPrereleasePromote = varRes.reason === 'prerelease_foil_sibling' && row._mtgListDecidedRef === row.cands[0]?.ref;
            const stampBlocksPrereleaseFlip = (varRes.reason === 'prerelease_foil_sibling' && row._mtgStampDecidedRef === row.cands[0]?.ref)
                || (varRes.reason === 'base_normal_over_prerelease' && row._mtgDateBoxVerifiedRef === row.cands[0]?.ref);
            const phoneBlocksPrereleasePromote = isLiveCapture && varRes.reason === 'prerelease_foil_sibling' && !targetInHash;
            const watermarkBlocksPatternPromote = !wmDecided && varRes.reason === 'pattern_reverse_holo_sibling';
            const reprintBlocksRetroFlip = varRes.reason === 'retro_frame_bottom' && Boolean(repDecided && repRef === row.cands[0]?.ref);
            const ocrAllowsSwitch = !listBlocksPrereleasePromote && !stampBlocksPrereleaseFlip && !phoneBlocksPrereleasePromote && !watermarkBlocksPatternPromote && !phoneBlocksReprintDemote && !reprintBlocksRetroFlip
                && (!leadOcr || !targetNum || listOrCollectorNumbersMatch(leadOcr, targetNum) || varRes.reason === 'retro_frame_bottom' || varRes.reason === 'modern_frame_over_retro');
            if (varRes.changedRef && varRes.ref && !wmDecided && ocrAllowsSwitch && row.cands[0]?.ref !== varRes.ref && !farFromScan(row, pack, varRes.ref)) {
                if (fetchDetails && !row.details?.[varRes.ref]) {
                    const more = await fetchDetails([varRes.ref]).catch(() => ({}));
                    row.details = { ...(row.details || {}), ...more };
                }
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, varRes.ref, pack, mask);
                if ('choice' in row) row.choice = 0;
            }
            if (varRes.printing && !row.autoPrinting && varRes.ref === row.cands[0]?.ref) {
                row.autoPrinting = {
                    ref: varRes.ref,
                    label: varRes.printing,
                    conf: varRes.confidence ?? 0.9,
                    reason: varRes.reason || '',
                };
            }
        }
        if (!row.touched && gameKey === 'tcgp:2' && row.cands.length && ygoHasCopyrightYearSplit(row.cands, row.details || {}, pack)) {
            const copyText = await readYugiohCopyrightYearOcr(row).catch(() => '');
            const copyHit = copyText ? matchYugiohCopyrightYear(row.cands, row.details || {}, copyText, pack) : null;
            if (copyHit?.ref && copyHit.ref !== row.cands[0]?.ref) {
                if (fetchDetails && !row.details?.[copyHit.ref]) {
                    const more = await fetchDetails([copyHit.ref]).catch(() => ({}));
                    row.details = { ...(row.details || {}), ...more };
                }
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, copyHit.ref, pack, mask);
                if ('choice' in row) row.choice = 0;
                if (row.autoPrinting && row.autoPrinting.ref !== row.cands[0]?.ref) row.autoPrinting = null;
            }
        }
        if (!row.touched && gameKey === 'tcgp:2' && row.cands.length) {
            const lead = row.cands[0];
            const labels = (row.details?.[lead.ref]?.printings || []).map((p) => p.label || p.key || '')
                .concat((lead.tuple?.[7] || []).map((v) => v.label || ''));
            const firstEdLbl = labels.find((l) => /\b1st\s+edition\b/i.test(l));
            const limEdLbl = labels.find((l) => /\blimited\b/i.test(l) && !/\bunlimited\b/i.test(l));
            const firstLbl = firstEdLbl || limEdLbl;
            const unlLbl = labels.find((l) => /\bunlimited\b/i.test(l));
            const leadRarity = String(row.details?.[lead.ref]?.rarity || lead.tuple?.[5] || '');
            const leadSet = String(row.details?.[lead.ref]?.group_name || lead.tuple?.[4] || '');
            const isGoldRare = /\bgold\b/i.test(leadRarity) || /\bgold\b/i.test(leadSet);
            const needOcr = firstLbl && unlLbl && firstLbl !== unlLbl && (!row.autoPrinting
                || varRes?.reason === 'empty_edition_zone_and_silver_anubis'
                || (varRes?.reason === 'under_art_1st_edition_text' && (isGoldRare || (varRes?.metrics?.eyeGold ?? 0) < 7.5))
                || (varRes?.reason === 'modern_bottom_1st_edition_text' && (varRes?.metrics?.eyeGold ?? 0) < 7.5));
            if (needOcr) {
                const edOcr = await readYugiohEditionOcr(row).catch(() => null);
                if (edOcr?.edition === 'Limited Edition' && (limEdLbl || firstLbl)) {
                    row.autoPrinting = { ref: lead.ref, label: limEdLbl || firstLbl, conf: edOcr.conf, reason: edOcr.reason };
                } else if (edOcr?.edition === '1st Edition' && firstLbl) {
                    row.autoPrinting = { ref: lead.ref, label: firstLbl, conf: edOcr.conf, reason: edOcr.reason };
                } else if (edOcr?.edition === 'Unlimited' && (!row.autoPrinting || varRes?.reason === 'under_art_1st_edition_text')) {
                    row.autoPrinting = { ref: lead.ref, label: unlLbl, conf: edOcr.conf, reason: edOcr.reason };
                } else if (edOcr?.modernPasscodeUnlimited && varRes?.reason === 'modern_bottom_1st_edition_text') {
                    row.autoPrinting = { ref: lead.ref, label: unlLbl, conf: edOcr.conf, reason: edOcr.reason };
                }
            }
        }
    }
    if (!row.touched && isPokemonGame && row.cands.length >= 2 && !prePillCornerApplied) {
        const leadStill = row.cands[0]?.ref === initialLeadRef || row.cands[0]?.ref === expandedLeadRef;
        // A saved fraction (Night Stretcher 196/217) is checked even after a reprint moved the lead.
        // Fresh corner OCR stays put once Cosmos or a deck finish has already changed it.
        const ocrRef = leadStill
            ? await pokemonCornerRef(row, pokemonInitial, pack, mask).catch(() => null)
            : storedPokemonOcrRef(row, pokemonOcrPool(row, pokemonInitial, pack, mask));
        if (typeof globalThis.nspPokeTrace === 'function' && ocrRef) {
            globalThis.nspPokeTrace({
                kind: 'corner-apply', ocrRef, leadStill, far: pokemonFar(row, pack, ocrRef, pokemonInitial),
                cur: row.cands[0]?.ref,
            });
        }
        if (ocrRef && row.cands[0]?.ref !== ocrRef && !pokemonFar(row, pack, ocrRef, pokemonInitial)) {
            if (fetchDetails && !row.details?.[ocrRef]) {
                const more = await fetchDetails([ocrRef]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            row.cands = expandVariantCandidates(pokemonInitial, row.details || {}, maxCands, ocrRef, pack, mask);
            if ('choice' in row) row.choice = 0;
        }
    }
    if (!row.touched && isPokemonGame && row.cands.length) {
        const pi = await leadPillInfo();
        const pp = decidePokemonPillPrinting(row.cands, row.details || {}, pi?.polarity || null, { sW: pi?.sW ?? null });
        if (pp) {
            globalThis.nspTraceReprint?.({ stage: `poke_pill:${pp.reason}`, lead: row.cands[0]?.ref, got: pp.ref });
            if (pp.ref !== row.cands[0]?.ref) {
                // The 30th Celebration main-set card and its Battle Deck twin share art and stamp.
                row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, pp.ref, pack, mask);
                if ('choice' in row) row.choice = 0;
            }
            if (row.cands[0]?.ref === pp.ref) row.autoPrinting = pillPrintingOf(pp.ref, pp.printing, pp.reason);
        }
        // Temporal Forces (TEF) matte Normal-only Deck Exclusives vs main-set Holofoil + Reverse Holofoil.
        if (gameKey === 'tcgp:3' && !printingKey(prefer) && pi?.polarity === 'black' && row.cands.length >= 1) {
            const lead = row.cands[0];
            const leadDet = row.details?.[lead.ref] || {};
            const leadAbbr = String(leadDet.group_abbr || lead.tuple?.[3] || '').toUpperCase();
            if (leadAbbr === 'TEF') {
                const leadVars = leadDet.printings?.length ? leadDet.printings : (lead.tuple?.[7] || []);
                const leadKeys = new Set(leadVars.map((v) => printingKey(v?.label || v?.key || '')).filter(Boolean));
                if (leadKeys.size === 2 && leadKeys.has('holo') && leadKeys.has('reverseholo')) {
                    const leadBase = String(leadDet.name || lead.tuple?.[1] || '').replace(/\s*\([^)]*\)\s*/g, ' ').replace(/\s+/g, ' ').trim().toLowerCase();
                    const leadNum = String(leadDet.number || lead.tuple?.[2] || '');
                    const leadD = Number(lead.d ?? row.d);
                    const deckMatches = [];
                    const seenRefs = new Set([lead.ref]);
                    const checkCand = (ref, tuple, d) => {
                        if (!ref || seenRefs.has(ref)) return;
                        seenRefs.add(ref);
                        const det = row.details?.[ref] || {};
                        const grp = String(det.group_name || tuple?.[4] || '');
                        if (!/deck exclusives/i.test(grp)) return;
                        const nm = String(det.name || tuple?.[1] || '').replace(/\s*\([^)]*\)\s*/g, ' ').replace(/\s+/g, ' ').trim().toLowerCase();
                        const num = String(det.number || tuple?.[2] || '');
                        if (!leadBase || nm !== leadBase || !numbersMatch(leadNum, num)) return;
                        const vars = det.printings?.length ? det.printings : (tuple?.[7] || []);
                        const keys = new Set(vars.map((v) => printingKey(v?.label || v?.key || '')).filter(Boolean));
                        if (!(keys.size === 1 && keys.has('normal'))) return;
                        if (Number.isFinite(leadD) && Number.isFinite(d) && d - leadD > 3.0) return;
                        if (farFromScan(row, pack, ref)) return;
                        deckMatches.push(ref);
                    };
                    for (const c of row.cands.slice(1)) checkCand(c.ref, c.tuple, Number(c.d));
                    if (pack?.refs?.length && !deckMatches.length) {
                        for (let i = 0; i < pack.refs.length; i++) {
                            if (mask && !mask[i]) continue;
                            const t = pack.refs[i];
                            if (!/deck exclusives/i.test(t?.[4] || '')) continue;
                            const pd = row.query ? refDistance(pack, row.query, i) : NaN;
                            checkCand(t[0], t, Number.isFinite(pd) ? pd : NaN);
                        }
                    }
                    if (deckMatches.length === 1) {
                        const qRgba = (thumb?.data && thumb.width === 200 && thumb.height === 280)
                            ? thumb.data
                            : ((row.photo || row.shot) ? await loadRgba200(row.photo || row.shot).catch(() => null) : null);
                        const tefCheck = pokemonTefMatteDeckBorderCheck(qRgba);
                        if (tefCheck?.hit) {
                            const deckRef = deckMatches[0];
                            if (fetchDetails && !row.details?.[deckRef]) {
                                const more = await fetchDetails([deckRef]).catch(() => ({}));
                                row.details = { ...(row.details || {}), ...more };
                            }
                            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, deckRef, pack, mask);
                            if ('choice' in row) row.choice = 0;
                            if (row.cands[0]?.ref === deckRef) {
                                row.autoPrinting = pillPrintingOf(deckRef, 'Normal', 'tef_matte_deck_exclusive');
                                globalThis.nspTraceReprint?.({ stage: 'poke_tef_matte_deck', lead: lead.ref, got: deckRef, ...tefCheck });
                            }
                        }
                    }
                }
            }
        }
        // Webcam localized green reverse-foil reflection on unchanged Normal + Reverse Holofoil cards.
        if (gameKey === 'tcgp:3' && row.source === 'webcam' && !printingKey(prefer) && !row.autoPrinting
            && row.cands[0]?.ref === initialLeadRef) {
            const lead = row.cands[0];
            const leadDet = row.details?.[lead.ref] || {};
            const leadVars = leadDet.printings?.length ? leadDet.printings : (lead.tuple?.[7] || []);
            const leadKeys = new Set(leadVars.map((v) => printingKey(v?.label || v?.key || '')).filter(Boolean));
            if (leadKeys.size === 2 && leadKeys.has('reverseholo') && (leadKeys.has('normal') || leadKeys.has('holo'))) {
                const qRgba = (thumb?.data && thumb.width === 200 && thumb.height === 280)
                    ? thumb.data
                    : ((row.photo || row.shot) ? await loadRgba200(row.photo || row.shot).catch(() => null) : null);
                const grn = leadKeys.has('normal') ? pokemonWebcamGreenReverseCheck(qRgba) : null;
                if (grn?.hit) {
                    const rhOpt = leadVars.find((v) => printingKey(v?.label || v?.key || '') === 'reverseholo');
                    row.autoPrinting = pillPrintingOf(lead.ref, rhOpt?.label || 'Reverse Holofoil', 'webcam_green_reverse_holo');
                    globalThis.nspTraceReprint?.({ stage: 'poke_webcam_green_rh', lead: lead.ref, ...grn });
                } else if (qRgba) {
                    const refSrc = refImage(lead.tuple, leadDet);
                    const refRgba = refSrc ? await loadRgba200(refSrc).catch(() => null) : null;
                    const blu = pokemonWebcamBlueReverseCheck(qRgba, refRgba);
                    if (blu?.hit) {
                        const rhOpt = leadVars.find((v) => printingKey(v?.label || v?.key || '') === 'reverseholo');
                        row.autoPrinting = pillPrintingOf(lead.ref, rhOpt?.label || 'Reverse Holofoil', 'webcam_blue_reverse_holo');
                        globalThis.nspTraceReprint?.({ stage: 'poke_webcam_blue_rh', lead: lead.ref, ...blu });
                    }
                }
            }
        }
    }
    if (!row.touched && gameKey === 'tcgp:1' && row.cands.length >= 1) {
        const borderRef = await mtgBorderLead(row, thumb, pack).catch(() => null);
        if (borderRef) globalThis.nspTraceReprint?.({ stage: 'mtg_border', lead: row.cands[0]?.ref, got: borderRef });
        if (borderRef) {
            if (fetchDetails && !row.details?.[borderRef]) {
                const more = await fetchDetails([borderRef]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, borderRef, pack, mask);
            if ('choice' in row) row.choice = 0;
        }
        const oldRef = row.cands.length >= 2 ? await mtgOldFrameLead(row, thumb, pack).catch(() => null) : null;
        if (oldRef) globalThis.nspTraceReprint?.({ stage: 'mtg_oldframe', lead: row.cands[0]?.ref, got: oldRef });
        if (oldRef) {
            row.cands = expandVariantCandidates(row.cands, row.details || {}, maxCands, oldRef, pack, mask);
            if ('choice' in row) row.choice = 0;
        }
    }
    if (!row.touched && row.cands.length && Array.isArray(rarities) && rarities.length) {
        const switchedRarity = switchToRarity(row, pack, rarities, { allow: mask, maxCands });
        if (switchedRarity && fetchDetails && !row.details?.[switchedRarity]) {
            const more = await fetchDetails([switchedRarity]).catch(() => ({}));
            row.details = { ...(row.details || {}), ...more };
        }
    }
    if (!row.touched && row.cands.length && printingKey(prefer)) {
        // A poke_pill-confirmed pattern parallel (Poke Ball / Master Ball / Energy Symbol Pattern) IS a
        // parallel reverse-slot printing whose catalog finish is labeled Holofoil; prefer="Reverse Holofoil"
        // must not demote it back to the plain base product.
        const keepPillPattern = isPokemonGame
            && printingKey(prefer) === 'reverseholo'
            && row.autoPrinting?.pill
            && row.autoPrinting.ref === row.cands[0]?.ref
            && /^(?:pill_white_pokeball|pill_white_masterball|pill_white_pattern|pre_special_pattern|bw_special_pattern|asc_white_pattern|asc_black_wm_override)$/.test(row.autoPrinting.reason || '')
            && Boolean(patternNameOf(row.cands[0]?.tuple?.[1], row.details?.[row.cands[0]?.ref]));
        const keepPhysical = isPokemonGame
            && (row._poke30DecidedRef === row.cands[0]?.ref || row._pokeStampDemoteRef === row.cands[0]?.ref);
        if (!keepPillPattern && !keepPhysical) {
            const switched = switchToPrefer(row, pack, prefer, { allow: mask, rarities });
            if (switched && fetchDetails && !row.details?.[switched]) {
                const more = await fetchDetails([switched]).catch(() => ({}));
                row.details = { ...(row.details || {}), ...more };
            }
            const lead0 = row.cands[0];
            const leadOffersPrefer = Boolean(lead0 && (
                (row.details?.[lead0.ref]?.printings || []).some((p) => printingKey(p.label || p.key || '') === printingKey(prefer))
                || (lead0.tuple?.[7] || []).some((v) => printingKey(v.label || '') === printingKey(prefer))
            ));
            if (leadOffersPrefer && row.autoPrinting && printingKey(row.autoPrinting.label) !== printingKey(prefer)) {
                delete row.autoPrinting;
            }
        }
    }
    return row.cands;
}

/**
 * Applies resolved candidates (`resolveScanCands`) onto a mobile quick-scan view before display/push.
 */
export function applyResolvedToView(view, cands) {
    if (!view || !Array.isArray(cands) || !cands.length) return view;
    const lead = cands[0];
    const winTuple = lead?.tuple;
    const winRef = winTuple?.[0] || lead?.ref || '';
    if (winTuple && winRef && view.ref?.[0] !== winRef) {
        const prevPool = [view.ref, ...(view.siblings || [])].filter((t) => Array.isArray(t) && t[0]);
        const seen = new Set([winRef]);
        const siblings = [];
        for (const t of prevPool) {
            if (!seen.has(t[0])) {
                seen.add(t[0]);
                siblings.push(t);
            }
        }
        for (const s of lead.siblings || []) {
            if (Array.isArray(s) && s[0] && !seen.has(s[0])) {
                seen.add(s[0]);
                siblings.push(s);
            }
        }
        view.ref = winTuple;
        view.siblings = siblings;
        if (view.printing?.cands) {
            const pSeen = new Set([winRef]);
            const pCands = [winTuple];
            for (const t of [...view.printing.cands, ...prevPool]) {
                if (Array.isArray(t) && t[0] && !pSeen.has(t[0]) && view.printing.cands.some((p) => p[0] === t[0])) {
                    pSeen.add(t[0]);
                    pCands.push(t);
                }
            }
            view.printing = { ...view.printing, cands: pCands };
        }
    }
    view.matches = cands.slice(0, 5).map((c) => ({
        ref: c.ref,
        confidence: Math.max(0, Math.min(100, Math.round(Number(c.confidence) || 0))),
        d: Number.isFinite(c.d) ? Math.round(c.d * 1000) / 1000 : null,
    }));
    view.cands = cands;
    return view;
}

const CLOSE_CONF = 15;

function confOf(cand) {
    const n = Number(cand?.confidence ?? cand?.match_pct);
    return Number.isFinite(n) ? n : 0;
}

function artRefs(cand) {
    const refs = new Set();
    if (cand?.ref) refs.add(cand.ref);
    for (const sib of cand?.siblings || []) {
        const ref = Array.isArray(sib) ? sib[0] : sib?.ref;
        if (ref) refs.add(ref);
    }
    return refs;
}

function sharesArt(a, b) {
    const left = artRefs(a);
    for (const ref of artRefs(b)) if (left.has(ref)) return true;
    return false;
}

/** True when this scan still has a near alternative: a small hash gap, an ambiguous printing, or a different card within CLOSE_CONF / TIE_D. */
export function isCloseMatch(row) {
    const cands = row?.cands;
    if (!Array.isArray(cands) || cands.length < 2) return false;
    const lead = cands[0];
    if (row?.printingState === 'ambiguous' || lead?.printingState === 'ambiguous') return true;
    const gap = Number(row?.gap);
    if (Number.isFinite(gap) && gap < GAP_MIN) return true;
    const bestC = confOf(lead);
    const bestD = Number(lead?.d);
    for (let i = 1; i < cands.length; i++) {
        const cand = cands[i];
        if (!cand || sharesArt(lead, cand)) continue;
        if (bestC - confOf(cand) <= CLOSE_CONF) return true;
        const d = Number(cand.d);
        if (Number.isFinite(bestD) && Number.isFinite(d) && d - bestD <= TIE_D) return true;
    }
    return false;
}

/** Walk order is the given row order. Completed and already-sent rows are left in the table and left out of the walk. */
export function walkQueue(rows, scope = 'all') {
    const close = scope === 'close';
    const out = [];
    for (const row of rows || []) {
        if (!row?.cands?.length || row.bucket === 'completed' || row.sent) continue;
        if (close && !isCloseMatch(row)) continue;
        out.push(row);
    }
    return out;
}

/** Where a finished scan belongs before the user has touched it. */
export function routeBucket(scan) {
    const state = scan?.printingState || scan?.cands?.[0]?.printingState || 'single';
    if (scan?.accepted && scan?.cands?.length && state !== 'ambiguous') return 'ready';
    return 'pending';
}

export function toCsv(picked) {
    const rows = [['qty', 'name', 'number', 'set', 'printing', 'sku', 'ref', 'market_price', 'match_pct', 'source']]
        .concat(picked.map((p) => [p.qty, p.name, p.number, p.set, p.printing, p.sku, p.ref, p.price ?? '', p.match_pct ?? '', p.source ?? '']));
    return rows.map((r) => r.map((v) => `"${String(v).replaceAll('"', '""')}"`).join(',')).join('\n');
}

const csvCell = (v) => `"${String(v ?? '').replaceAll('"', '""')}"`;

/** A tcgt: game is our catalog, not TCGPlayer, so the TCGPlayer and Manapool columns do not apply. */
export function isTcgtGame(game) {
    return String(game || '').startsWith('tcgt:');
}

export function exportFieldList(game) {
    const tcgt = isTcgtGame(game);
    const fields = [
        ['game', 'Game'], ['set', 'Set'], ['card_name', 'Card Name'], ['card_number', 'Card Number'],
        ['rarity', 'Rarity'], ['variant', 'Variant'], ['condition', 'Condition'], ['language', 'Language'],
        ['quantity', 'Quantity'],
    ];
    if (tcgt) fields.push(['sku', 'SKU']);
    else fields.push(['tcgplayer_id', 'TCGPlayer ID'], ['manapool_id', 'Manapool ID']);
    fields.push(['market_price', 'Market Price']);
    if (!tcgt) fields.push(['manapool_price', 'Manapool Price']);
    fields.push(['device_id', 'Device ID'], ['timestamp', 'Timestamp']);
    return fields.map(([key, label]) => ({ key, label }));
}

export function exportTable(records, keys) {
    const lines = [keys.map(csvCell).join(',')];
    for (const r of records) lines.push(keys.map((k) => csvCell(r[k])).join(','));
    return lines.join('\n');
}

export function exportJson(records, keys) {
    return JSON.stringify(records.map((r) => Object.fromEntries(keys.map((k) => [k, r[k] ?? '']))), null, 2);
}

/**
 * TCGPlayer inventory import. One row per SKU; quantity is summed. The marketplace price is the
 * desk price (My $). Records without a TCGPlayer SKU (including tcgt products) are counted in
 * skipped and left out.
 */
export function tcgplayerCsv(records, gameName) {
    const headers = ['TCGplayer Id', 'Product Line', 'Set Name', 'Product Name', 'Title', 'Number', 'Rarity', 'Condition', 'TCG Market Price', 'TCG Direct Low', 'TCG Low Price With Shipping', 'TCG Low Price', 'Total Quantity', 'Add to Quantity', 'TCG Marketplace Price', 'Photo URL'];
    const groups = new Map();
    let skipped = 0;
    for (const r of records) {
        const id = Number(r.sku_id);
        if (!id || !/^p:/.test(String(r.ref || ''))) { skipped++; continue; }
        const g = groups.get(id) || { qty: 0, price: '' };
        g.qty += Math.max(1, Number(r.quantity) || 1);
        if (g.price === '' && r.price !== '' && r.price != null) g.price = r.price;
        groups.set(id, g);
    }
    const esc = (v) => {
        const s = String(v ?? '');
        return /[",\n]/.test(s) ? `"${s.replaceAll('"', '""')}"` : s;
    };
    const lines = [headers.join(',')];
    for (const [id, g] of groups) {
        lines.push([id, esc(gameName), '', '', '', '', '', '', '', '', '', '', '', g.qty, g.price === '' ? '' : String(g.price), ''].join(','));
    }
    return { csv: lines.join('\n'), skipped, count: groups.size };
}
