/**
 * Early white-border MTG printing check (LEA/LEB/2ED/3ED/SUM/4ED/5ED).
 *
 * Both arguments are 200×280 RGBA, row-major, as returned by loadRgba200.
 * Higher `score` is a better match.
 *
 * Regions (pixels, origin top-left):
 *   Left border luma: x=1..4, y=40..220.
 *     Black-border printings (LEA/LEB) sit near 27. White-border printings
 *     sit near 190–240. A mismatch (one side < 80 and the other > 140) is a
 *     hard penalty.
 *   Bottom rule: the black frame line just above the white border, found as
 *     the lowest row y in 230..273 whose center (x=40..145) is ≥35 luma darker
 *     than y+3, with y+3 > 160 and at least 3 bright rows beneath it.
 *     Catalog images land at y≈267–270. Webcam crops land a few pixels higher.
 *   Copyright zone: x=18..155, the 8 rows ending 2px above that rule.
 *     Empty gap under "Illus. © Artist" on 2ED/3ED/SUM.
 *     Holds "© 1995/1997 Wizards of the Coast, Inc. All rights reserved." on 4ED/5ED.
 *   Illustrator zone: x=18..140, the 8 rows ending 10px above the rule.
 *     "Illus. © Artist" (2ED/3ED/LEA/LEB) vs "Illus. © 1994 Artist" (SUM)
 *     vs "Illus. Artist" (4ED/5ED).
 *   Each zone is high-pass filtered (pixel minus a 9-tap vertical mean), then
 *   zero-mean unit-variance correlated. The scan is shifted ±6 px vertically
 *   and the best correlation is kept.
 *   Copyright trough: sum of (row luma − the mean of the rows 2 above and 2
 *     below), averaged across x=28..148, for the three rows 7, 8 and 9 px
 *     above the rule. A Wizards copyright line (4ED, and a strong 5ED) pulls
 *     this below about −15. Unlimited / Revised / Summer stay above about −8.
 *     Penalty 0.70 when one side is clearly a line and the other clearly is
 *     not. The faint 5ED catalog trough (about −10) is left in between so a
 *     real 5ED scan is not thrown out.
 *   Block-dip (x=70..153) is reported but not scored; marble on blue frames
 *     makes it noisy.
 *   On a dark text box (mean luma of x=36..110, y=rule-20..rule-16 below 95)
 *     the trough sign is flipped, because that printing uses light ink.
 *   Score = 1.35*(low NCC) + 1.00*(illustrator NCC)
 *         − 0.28*|dipScan − dipCat| − 0.006*|troughScan − troughCat|
 *         − linePenalty − borderPenalty.
 */

const W = 200;
const H = 280;

function luma(px, x, y) {
    const i = (y * W + x) * 4;
    return 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2];
}

function rowMean(px, y, x0, x1) {
    let s = 0;
    const n = x1 - x0 + 1;
    for (let x = x0; x <= x1; x++) s += luma(px, x, y);
    return s / n;
}

export function leftBorderLuma(px) {
    let s = 0;
    let n = 0;
    for (let y = 40; y <= 220; y += 2) {
        for (let x = 1; x <= 4; x++) {
            s += luma(px, x, y);
            n++;
        }
    }
    return s / n;
}

/** Lowest black rule above a white border, or -1 when the border is not white. */
export function findBottomRule(px) {
    const m = new Float64Array(H);
    for (let y = 0; y < H; y++) m[y] = rowMean(px, y, 40, 145);
    for (let y = H - 6; y >= 260; y--) {
        if (m[y] > 135) continue;
        const drop = m[y + 3] - m[y];
        if (drop < 35 || m[y + 3] <= 160) continue;
        let bright = 0;
        for (let k = y + 2; k <= H - 2; k++) if (m[k] > 160) bright++;
        if (bright >= 3) return y;
    }
    for (let y = 259; y >= 230; y--) {
        if (m[y] > 135) continue;
        const drop = m[y + 3] - m[y];
        if (drop < 35 || m[y + 3] <= 160) continue;
        let bright = 0;
        for (let k = y + 2; k <= H - 2; k++) if (m[k] > 160) bright++;
        if (bright >= 3 && m[H - 2] > 160) return y;
    }
    if (leftBorderLuma(px) > 140) {
        let bestY = -1;
        let bestVal = Infinity;
        for (let y = 276; y <= 278; y++) {
            if (m[y] < bestVal && m[y - 4] - m[y] >= 18) {
                bestVal = m[y];
                bestY = y;
            }
        }
        if (bestY > 0) return bestY;
    }
    return -1;
}

const oldFrameLumaCache = new WeakMap();
const oldFrameZoneCache = new WeakMap();

function getOldFrameLuma(px) {
    let L = oldFrameLumaCache.get(px);
    if (L) return L;
    L = new Float64Array(W * H);
    for (let i = 0, p = 0; i < W * H; i++, p += 4) {
        L[i] = 0.2126 * px[p] + 0.7152 * px[p + 1] + 0.0722 * px[p + 2];
    }
    oldFrameLumaCache.set(px, L);
    return L;
}

function zoneVector(px, y0, x0, x1, h) {
    let map = oldFrameZoneCache.get(px);
    if (!map) { map = new Map(); oldFrameZoneCache.set(px, map); }
    const key = `${y0},${x0},${x1},${h}`;
    const hit = map.get(key);
    if (hit) return hit;

    const L = getOldFrameLuma(px);
    const w = x1 - x0 + 1;
    const out = new Float64Array(w * h);
    for (let y = 0; y < h; y++) {
        const yy = y0 + y;
        const dstRow = y * w;
        for (let x = 0; x < w; x++) {
            const xx = x0 + x;
            let s = 0;
            for (let dy = -4; dy <= 4; dy++) {
                const y2 = Math.min(H - 1, Math.max(0, yy + dy));
                s += L[y2 * W + xx];
            }
            out[dstRow + x] = L[yy * W + xx] - s / 9;
        }
    }
    let mean = 0;
    for (let i = 0; i < out.length; i++) mean += out[i];
    mean /= out.length;
    let v = 0;
    for (let i = 0; i < out.length; i++) {
        out[i] -= mean;
        v += out[i] * out[i];
    }
    const sd = Math.sqrt(v / out.length) || 1;
    for (let i = 0; i < out.length; i++) out[i] /= sd;
    map.set(key, out);
    return out;
}

function ncc(a, b) {
    let s = 0;
    for (let i = 0; i < a.length; i++) s += a[i] * b[i];
    return s / a.length;
}

/**
 * Best high-pass NCC of a band anchored `above` px above each image's bottom
 * rule. `above` is the gap from the rule up to the BOTTOM of the band.
 */
function bandNcc(scan, cat, scanRule, catRule, x0, x1, h, above) {
    const pc = zoneVector(cat, catRule - above - h + 1, x0, x1, h);
    let best = -1;
    let at = 0;
    for (let d = -6; d <= 6; d++) {
        const y0 = scanRule - above - h + 1 + d;
        if (y0 < 4 || y0 + h >= H - 1) continue;
        const v = ncc(zoneVector(scan, y0, x0, x1, h), pc);
        if (v > best) {
            best = v;
            at = d;
        }
    }
    return { ncc: best, dy: at };
}

/** Sum of vertical second-difference at 7–9px above the rule. Negative means a dark line. */
export function copyrightTrough(px, rule) {
    let sum = 0;
    for (let dy = 7; dy <= 9; dy++) {
        const y = rule - dy;
        let s = 0;
        let n = 0;
        for (let x = 28; x <= 148; x++) {
            const v = luma(px, x, y);
            const up = luma(px, x, y - 2);
            const dn = luma(px, x, y + 2);
            s += v - (up + dn) / 2;
            n++;
        }
        sum += s / n;
    }
    return sum;
}

function linePenalty(scanT, catT) {
    const scanHas = scanT < -15;
    const scanNo = scanT > -8;
    const catHas = catT < -15;
    const catNo = catT > -8;
    if ((scanHas && catNo) || (scanNo && catHas)) return 0.7;
    return 0;
}

/** Black and Green text boxes print the copyright in light ink, so the trough sign flips. */
function lightText(px, rule) {
    let bS = 0;
    let rS = 0;
    let gS = 0;
    let blS = 0;
    let n = 0;
    let sn = 0;
    const stripL = [];
    for (let y = rule - 20; y <= rule - 16; y++) {
        for (let x = 36; x <= 110; x++) {
            bS += luma(px, x, y);
            n++;
        }
    }
    for (let y = rule - 12; y <= rule - 4; y++) {
        const yy = Math.max(0, Math.min(H - 1, y));
        for (let x = 36; x <= 110; x++) {
            const i = (yy * W + x) * 4;
            rS += px[i];
            gS += px[i + 1];
            blS += px[i + 2];
            stripL.push(luma(px, x, yy));
            sn++;
        }
    }
    stripL.sort((a, b) => a - b);
    const boxL = bS / n;
    const stripMed = stripL.length ? stripL[stripL.length >> 1] : 255;
    const rM = rS / sn;
    const gM = gS / sn;
    const blM = blS / sn;
    if (rM - gM > 35 || blM - rM > 25) return false;
    return boxL < 95 || stripMed < 115 || (gM > rM && boxL < 115);
}

/**
 * Horizontal stroke energy of the artist line at dy=10..14 (Unlimited high artist line)
 * vs dy=4..8 (Revised low artist line) above the bottom rule.
 */
export function artistHeightRatio(px, rule) {
    let hi = 0;
    let lo = 0;
    for (let dy = 10; dy <= 14; dy++) {
        const y = Math.max(1, Math.min(H - 2, rule - dy));
        for (let x = 22; x <= 115; x++) hi += Math.abs(luma(px, x + 1, y) - luma(px, x - 1, y));
    }
    for (let dy = 4; dy <= 8; dy++) {
        const y = Math.max(1, Math.min(H - 2, rule - dy));
        for (let x = 22; x <= 115; x++) lo += Math.abs(luma(px, x + 1, y) - luma(px, x - 1, y));
    }
    return (hi - lo) / (hi + lo + 1e-6);
}

function copyrightDip(px, rule) {
    let hits = 0;
    let n = 0;
    for (let x = 70; x <= 145; x += 5) {
        const band = [];
        for (let y = rule - 12; y <= rule - 1; y++) {
            let s = 0;
            let c = 0;
            for (let xx = x; xx < x + 8 && xx < W; xx++) {
                s += luma(px, xx, y);
                c++;
            }
            band.push(s / c);
        }
        let bestI = 4;
        let best = band[4];
        for (let i = 5; i <= 9; i++) {
            if (band[i] < best) {
                best = band[i];
                bestI = i;
            }
        }
        const above = band[bestI - 3];
        const below = band[Math.min(band.length - 1, bestI + 2)];
        if (Math.min(above, below) - best > 4) hits++;
        n++;
    }
    return hits / n;
}

const LOW_X0 = 18;
const LOW_X1 = 155;
const LOW_H = 8;
const LOW_ABOVE = 2;
const ART_X0 = 18;
const ART_X1 = 140;
const ART_H = 8;
const ART_ABOVE = 10;

export function oldFrameCheck(scanRgba, catalogRgba) {
    const borderScan = leftBorderLuma(scanRgba);
    const borderCat = leftBorderLuma(catalogRgba);
    const scanWhite = borderScan > 140;
    const catWhite = borderCat > 140;
    const scanBlack = borderScan < 80;
    const catBlack = borderCat < 80;
    const borderPenalty = (scanWhite && catBlack) || (scanBlack && catWhite) ? 2 : 0;

    const ruleScan = findBottomRule(scanRgba);
    const ruleCat = findBottomRule(catalogRgba);
    if (ruleScan < 0 || ruleCat < 0) {
        return {
            score: -borderPenalty,
            border: borderPenalty ? 0 : 1,
            low: null,
            artist: null,
            ruleScan,
            ruleCat,
            borderScan,
            borderCat,
        };
    }

    const low = bandNcc(scanRgba, catalogRgba, ruleScan, ruleCat, LOW_X0, LOW_X1, LOW_H, LOW_ABOVE);
    const artist = bandNcc(scanRgba, catalogRgba, ruleScan, ruleCat, ART_X0, ART_X1, ART_H, ART_ABOVE);
    const dipScan = copyrightDip(scanRgba, ruleScan);
    const dipCat = copyrightDip(catalogRgba, ruleCat);
    let troughScan = copyrightTrough(scanRgba, ruleScan);
    let troughCat = copyrightTrough(catalogRgba, ruleCat);
    const isLight = lightText(catalogRgba, ruleCat);
    if (isLight) {
        troughScan = -troughScan;
        troughCat = -troughCat;
    }
    const line = linePenalty(troughScan, troughCat);
    const score = 1.35 * low.ncc + 1.0 * artist.ncc
        - 0.28 * Math.abs(dipScan - dipCat)
        - 0.006 * Math.abs(troughScan - troughCat)
        - line - borderPenalty;
    return {
        score,
        border: borderPenalty ? 0 : 1,
        low: low.ncc,
        artist: artist.ncc,
        dipScan,
        dipCat,
        troughScan,
        troughCat,
        line,
        lowDy: low.dy,
        artistDy: artist.dy,
        ruleScan,
        ruleCat,
        borderScan,
        borderCat,
    };
}
