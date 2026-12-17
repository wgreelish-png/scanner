/**
 * image-scan.js - on-device identification of a still image (desktop uploads / watch folder). Same building
 * blocks as the live engine (detectCandidates -> warpCard -> bh1 -> matchFrames) but each detected quad is
 * matched on its own, so one scanner/flatbed image can yield several cards.
 *
 * createImageScanner({maxQuads=16}) -> Scanner
 *   setPack({n, lo, hi, cl, refs})   clears the allow mask
 *   setAllow(Uint8Array(n) | null)   set lock / exclusions for matchFrames (null = whole pack)
 *   scan({data, width, height}, {maxCards=9}) -> ImageScan     RGBA image at any size (~1280 long side)
 *   dispose()
 * scanImagePasses(scanner, img, {first=1280, second=2048, maxCards}) -> ImageScan & {pass: 1|2, src: [w, h]}
 *   img: RGBA at its decoded size (the caller caps it at `second`). Pass 1 runs on an INTER_AREA copy at
 *   `first`; pass 2 runs on img itself, only when pass 1 accepted nothing and img is notably larger.
 * ImageScan: {w, h, quads (matched), rounds, cards: [Card], ms: {detect, hash, match, total}}
 *   Card: {quad (card order, image px), full (true = the whole image was the card), thumb: {data, width, height}
 *          (200x280 RGBA warp), result: {accepted, gap, hint, glare, query, best: {i, d, match_pct, siblings}, top}}
 *   query: the bh1 query ({lo, hi}) of the winning orientation, so later stages can score refs outside top.
 *   Quads are ranked accepted-first, then by bh1 d. Unaccepted quads below IMAGE_GATES.noisePct are dropped
 *   (blank scans, backgrounds: d near random). The top remaining quad is always reported (even when not
 *   accepted); further cards only when not overlapping an already reported card and either accepted, or - once
 *   >= 2 cards were accepted - a solid quad (edge support >= SOLID) with match_pct >= IMAGE_GATES.weakPct.
 *   Output is in reading order.
 * Candidate quads: detectCandidates' refined quads plus the full image ("card fills the scan") when the image
 * has a card-like aspect. Every quad is hashed in both orientation hypotheses (orientVariants). When a card
 * (not the full image) was accepted, accepted cards are painted out with the border colour and detection runs
 * again on the rest (up to IMAGE_GATES.maxRounds), because detectCandidates keeps only the strongest contours
 * per source.
 * One-off (maxCards 1, nothing accepted yet): core/image-rules.js oneOffQuads trims the side with the larger
 * leftover margin; when no trim accepts, padQuads grows the full frame (scan cut inside the card edge). The
 * one-off hash is kept only when it accepts with a better distance. Already-accepted scans are unchanged.
 * Thresholds live in image-rules.js.
 * Recrop (maxCards 1, best card still unaccepted on a detected quad with confidence under IMAGE_GATES.noiseConf,
 * i.e. headed for "No card found"): the quad's bounding box is scanned again as
 * its own image (one level, scan(img, {recrop: false})). Its card replaces the original only with a lower d, and
 * stays unaccepted with confidence and gap capped at the original's: the collector-number OCR decides, not the hash.
 */
import { cv } from '../core/cv.js';
import { detectCandidates, SOLID } from '../core/detect.js';
import { warpCard } from '../core/warp.js';
import { bh1Query, bh1PairQueries, bh1PairFromRgba } from '../core/hash.js';
import { glareScore } from '../core/quality.js';
import { orientVariants, roll, polyArea, clockwise, cornerDrift, quadAspect } from '../core/geom.js';
import { grayImage, interiorContrast, edgeSupport } from '../core/edgefit.js';
import { fitCardLattice, shapeMatchesSlot, clampedEdgefit, quadAxes } from '../core/lattice.js';
import { matchFrames, rivalConfidence, prewarmGrayPools } from '../core/localmatch.js';
import { IMAGE_GATES, oneOffQuads, oneOffHorizontalQuads, padQuadsAspectAware } from '../core/image-rules.js';

const now = () => performance.now();

function uniformBrightBed(mat) {
    const w = mat?.cols | 0, h = mat?.rows | 0, d = mat?.data;
    if (!d || w < 60 || h < 60) return false;
    const bw = Math.max(4, Math.round(w * 0.03));
    const bh = Math.max(4, Math.round(h * 0.03));
    const hL = new Int32Array(256), hR = new Int32Array(256);
    const hT = new Int32Array(256), hB = new Int32Array(256);
    let nLR = 0, nTB = 0;
    const y0 = Math.round(h * 0.05), y1 = Math.round(h * 0.95);
    for (let y = y0; y < y1; y += 2) {
        const row = y * w;
        for (let x = 0; x < bw; x += 2) {
            const i1 = (row + x) << 2, i2 = (row + (w - 1 - x)) << 2;
            hL[(0.299 * d[i1] + 0.587 * d[i1 + 1] + 0.114 * d[i1 + 2] + 0.5) | 0]++;
            hR[(0.299 * d[i2] + 0.587 * d[i2 + 1] + 0.114 * d[i2 + 2] + 0.5) | 0]++;
            nLR++;
        }
    }
    const x0 = Math.round(w * 0.05), x1 = Math.round(w * 0.95);
    for (let y = 0; y < bh; y += 2) {
        const r1 = y * w, r2 = (h - 1 - y) * w;
        for (let x = x0; x < x1; x += 2) {
            const i1 = (r1 + x) << 2, i2 = (r2 + x) << 2;
            hT[(0.299 * d[i1] + 0.587 * d[i1 + 1] + 0.114 * d[i1 + 2] + 0.5) | 0]++;
            hB[(0.299 * d[i2] + 0.587 * d[i2 + 1] + 0.114 * d[i2 + 2] + 0.5) | 0]++;
            nTB++;
        }
    }
    const sideOk = (hist, n) => {
        if (n < 16) return { ok: false, med: 0 };
        const t10 = Math.floor(n * 0.1), t50 = n >> 1, t90 = Math.floor(n * 0.9);
        let acc = 0, p10 = -1, med = -1, p90 = -1;
        for (let v = 0; v < 256; v++) {
            acc += hist[v];
            if (p10 < 0 && acc > t10) p10 = v;
            if (med < 0 && acc > t50) med = v;
            if (p90 < 0 && acc > t90) { p90 = v; break; }
        }
        return { ok: med >= 115 && (p90 - p10) <= 50, med };
    };
    const sides = [sideOk(hL, nLR), sideOk(hR, nLR), sideOk(hT, nTB), sideOk(hB, nTB)];
    const okCount = sides.filter((s) => s.ok).length;
    if (okCount < 3) return false;
    // White-bordered cards (e.g. 5ED) have pure-white outer edges (>=212) on all 4 sides
    // with a dark inner rule inside 3.5..8% — avoid mistaking them for a tray bed.
    if (sides.every((s) => s.med >= 212)) {
        const rx0 = Math.round(w * 0.035), rx1 = Math.round(w * 0.085);
        const ry0 = Math.round(h * 0.035), ry1 = Math.round(h * 0.085);
        let darkHits = 0, totHits = 0;
        for (const [xa, xb, ya, yb] of [
            [rx0, rx1, Math.round(h * 0.2), Math.round(h * 0.8)],
            [w - rx1, w - rx0, Math.round(h * 0.2), Math.round(h * 0.8)],
            [Math.round(w * 0.2), Math.round(w * 0.8), ry0, ry1],
            [Math.round(w * 0.2), Math.round(w * 0.8), h - ry1, h - ry0],
        ]) {
            let minRow = 255;
            if (xb - xa < yb - ya) {
                for (let x = xa; x < xb; x++) {
                    let s = 0, c = 0;
                    for (let y = ya; y < yb; y += 4) { const i = (y * w + x) * 4; s += 0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2]; c++; }
                    if (c && s / c < minRow) minRow = s / c;
                }
            } else {
                for (let y = ya; y < yb; y++) {
                    let s = 0, c = 0;
                    for (let x = xa; x < xb; x += 4) { const i = (y * w + x) * 4; s += 0.299 * d[i] + 0.587 * d[i + 1] + 0.114 * d[i + 2]; c++; }
                    if (c && s / c < minRow) minRow = s / c;
                }
            }
            totHits++;
            if (minRow < 70) darkHits++;
        }
        if (darkHits === totHits) return false;
    }
    return true;
}

function quadTrayBrightSidesFromBuf(s, w, h, brightMin = 75, stride = 3) {
    // Exact zero-sort median predicate: med <= 60 iff count(v <= 60) > len/2 (exact for odd/even len>>1);
    // med >= brightMin iff count(v < brightMin) <= len>>1. 100% mathematically identical to sorting!
    const bandFlags = (x0, y0, x1, y1) => {
        const len = (y1 - y0) * (x1 - x0);
        if (len <= 0) return { dark: true, bright: false };
        const half = len >> 1;
        let le60 = 0, ltBright = 0;
        for (let y = y0; y < y1; y++) {
            const row = y * w;
            for (let x = x0; x < x1; x++) {
                const p = (row + x) * stride;
                const lum = 0.299 * s[p] + 0.587 * s[p + 1] + 0.114 * s[p + 2];
                if (lum <= 60) le60++;
                if (lum < brightMin) ltBright++;
            }
        }
        return { dark: le60 > half, bright: ltBright <= half };
    };
    const sides = [
        ['L', bandFlags(0, 20, 5, h - 20), bandFlags(4, 20, 9, h - 20)],
        ['R', bandFlags(w - 5, 20, w, h - 20), bandFlags(w - 9, 20, w - 4, h - 20)],
        ['T', bandFlags(20, 0, w - 20, 5), bandFlags(20, 4, w - 20, 9)],
        ['B', bandFlags(20, h - 5, w - 20, h), bandFlags(20, h - 9, w - 20, h - 4)],
    ];
    let darkSides = 0;
    const brightSides = [];
    for (let i = 0; i < 4; i++) {
        const [k, a, b] = sides[i];
        // max(medA, medB) <= 60 iff both medA <= 60 and medB <= 60
        if (a.dark && b.dark) darkSides++;
        // max(medA, medB) >= brightMin iff either medA >= brightMin or medB >= brightMin
        if (a.bright || b.bright) brightSides.push(k);
    }
    return (darkSides >= 2 && brightSides.length >= 1 && brightSides.length <= 2) ? brightSides : [];
}

function ensureRgb200(mat, quad, rgb) {
    if (rgb && rgb.length === 200 * 280 * 3) return rgb;
    const nh = globalThis.nspNativeHash;
    if (nh?.warpRgb200Only && mat?.data) {
        const q = new Float64Array([quad[0][0], quad[0][1], quad[1][0], quad[1][1], quad[2][0], quad[2][1], quad[3][0], quad[3][1]]);
        const out = nh.warpRgb200Only(mat.data, mat.cols, mat.rows, mat.channels(), q);
        if (out && out.length === 200 * 280 * 3) return out;
    }
    return null;
}

function quadTrayBrightSides(mat, quad, brightMin = 75, rgb = null) {
    const buf = ensureRgb200(mat, quad, rgb);
    if (buf) {
        return quadTrayBrightSidesFromBuf(buf, 200, 280, brightMin, 3);
    }
    const card = warpCard(mat, quad);
    try {
        return quadTrayBrightSidesFromBuf(card.data, card.cols, card.rows, brightMin, 3);
    } finally {
        card.delete();
    }
}

function trimQuadSide(q0, side, f) {
    const q = q0.map((p) => p.slice());
    if (side === 'B') { q[2][0] += (q[1][0] - q[2][0]) * f; q[2][1] += (q[1][1] - q[2][1]) * f; q[3][0] += (q[0][0] - q[3][0]) * f; q[3][1] += (q[0][1] - q[3][1]) * f; }
    else if (side === 'R') { q[1][0] += (q[0][0] - q[1][0]) * f; q[1][1] += (q[0][1] - q[1][1]) * f; q[2][0] += (q[3][0] - q[2][0]) * f; q[2][1] += (q[3][1] - q[2][1]) * f; }
    else if (side === 'T') { q[0][0] += (q[3][0] - q[0][0]) * f; q[0][1] += (q[3][1] - q[0][1]) * f; q[1][0] += (q[2][0] - q[1][0]) * f; q[1][1] += (q[2][1] - q[1][1]) * f; }
    else if (side === 'L') { q[0][0] += (q[1][0] - q[0][0]) * f; q[0][1] += (q[1][1] - q[0][1]) * f; q[3][0] += (q[2][0] - q[3][0]) * f; q[3][1] += (q[2][1] - q[3][1]) * f; }
    return q;
}

function expandQuadOutward(q0, fl, fr, ft, fb, W, H) {
    const uxT = q0[1][0] - q0[0][0], uyT = q0[1][1] - q0[0][1];
    const uxB = q0[2][0] - q0[3][0], uyB = q0[2][1] - q0[3][1];
    const vxL = q0[3][0] - q0[0][0], vyL = q0[3][1] - q0[0][1];
    const vxR = q0[2][0] - q0[1][0], vyR = q0[2][1] - q0[1][1];
    const clamp = (x, y) => [Math.max(0, Math.min(W - 1, x)), Math.max(0, Math.min(H - 1, y))];
    return [
        clamp(q0[0][0] - uxT * fl - vxL * ft, q0[0][1] - uyT * fl - vyL * ft),
        clamp(q0[1][0] + uxT * fr - vxR * ft, q0[1][1] + uyT * fr - vyR * ft),
        clamp(q0[2][0] + uxB * fr + vxR * fb, q0[2][1] + uyB * fr + vyR * fb),
        clamp(q0[3][0] - uxB * fl + vxL * fb, q0[3][1] - uyB * fl + vyL * fb),
    ];
}

function isInnerCroppedFromBuf(s, w, h) {
    // Upper median sorted[n >> 1] >= T is exact-equivalent to count(v < T) <= (n >> 1) (zero alloc, zero sort).
    const sideGe = (x0, y0, x1, y1, thr) => {
        const n = (y1 - y0) * (x1 - x0);
        if (n <= 0) return 0 >= thr;
        const maxBelow = n >> 1;
        let below = 0;
        for (let y = y0; y < y1; y++) {
            const row = y * w;
            for (let x = x0; x < x1; x++) {
                const p = (row + x) * 3;
                if (0.299 * s[p] + 0.587 * s[p + 1] + 0.114 * s[p + 2] < thr) {
                    if (++below > maxBelow) return false;
                }
            }
        }
        return true;
    };
    // Inner-frame lock cuts off the dark outer border, exposing the bright title bar at top AND bright text box at bottom.
    return sideGe(20, 0, w - 20, 6, 120)
        && sideGe(20, h - 6, w - 20, h, 140)
        && (!sideGe(0, 20, 6, h - 20, 165) || !sideGe(w - 6, 20, w, h - 20, 165));
}

function isInnerCroppedQuad(mat, quad, rgb = null) {
    const buf = ensureRgb200(mat, quad, rgb);
    if (buf) {
        return isInnerCroppedFromBuf(buf, 200, 280);
    }
    const card = warpCard(mat, quad);
    try {
        return isInnerCroppedFromBuf(card.data, card.cols, card.rows);
    } finally {
        card.delete();
    }
}

function resizeRgba200(src, sw, sh, rot180 = false) {
    const dw = 200, dh = 280;
    if (!rot180) {
        const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
        if (ncv?.resizeArea200 && sw > 0 && sh > 0) {
            const fast = ncv.resizeArea200(src, sw, sh);
            if (fast && fast.length === dw * dh * 4) return { data: fast, width: dw, height: dh };
        }
    }
    const out = new Uint8ClampedArray(dw * dh * 4);
    if (sw === dw && sh === dh && !rot180) {
        out.set(src.subarray(0, out.length));
        return { data: out, width: dw, height: dh };
    }
    const stride = sw * 4;
    for (let y = 0; y < dh; y++) {
        const sy0 = Math.floor((y * sh) / dh);
        const sy1 = Math.max(sy0 + 1, Math.floor(((y + 1) * sh) / dh));
        const stepY = Math.max(1, ((sy1 - sy0) / 4) | 0);
        const dy = rot180 ? (dh - 1 - y) : y;
        for (let x = 0; x < dw; x++) {
            const sx0 = Math.floor((x * sw) / dw);
            const sx1 = Math.max(sx0 + 1, Math.floor(((x + 1) * sw) / dw));
            const stepX = Math.max(1, ((sx1 - sx0) / 4) | 0);
            let rs = 0, gs = 0, bs = 0, cnt = 0;
            for (let yy = sy0; yy < sy1; yy += stepY) {
                const rowOff = yy * stride;
                for (let xx = sx0; xx < sx1; xx += stepX) {
                    const p = rowOff + (xx << 2);
                    rs += src[p];
                    gs += src[p + 1];
                    bs += src[p + 2];
                    cnt++;
                }
            }
            const dx = rot180 ? (dw - 1 - x) : x;
            const o = (dy * dw + dx) * 4;
            const inv = 1 / cnt;
            out[o] = Math.round(rs * inv);
            out[o + 1] = Math.round(gs * inv);
            out[o + 2] = Math.round(bs * inv);
            out[o + 3] = 255;
        }
    }
    return { data: out, width: dw, height: dh };
}

const MTG_ART_CARD_RE = /\bArt Card\b|^Art Series:/i;

// A landscape quad that is the top of a tilted portrait card: stretch the short sides to a 200x280 card.
function landscapePortraitQuads(q) {
    if (!q || q.length !== 4) return [];
    const dw = Math.hypot(q[1][0] - q[0][0], q[1][1] - q[0][1]);
    const dh = Math.hypot(q[3][0] - q[0][0], q[3][1] - q[0][1]);
    if (!(dw > dh) || dh < 1) return [];
    const scale = (dw * (280 / 200)) / dh;
    if (scale < 1.15 || scale > 2.8) return [];
    return [{
        q: [
            q[0].slice(),
            q[1].slice(),
            [q[1][0] + (q[2][0] - q[1][0]) * scale, q[1][1] + (q[2][1] - q[1][1]) * scale],
            [q[0][0] + (q[3][0] - q[0][0]) * scale, q[0][1] + (q[3][1] - q[0][1]) * scale],
        ],
        full: false,
        support: 0,
        portraitForce: true,
    }];
}

// One Piece Dash Pack / Deck Set catalog names. A generic "(Word Deck)" would also match
// Sorcery "(Preconstructed Deck)".
const OP_BORDER_ALT_RE = /\b(?:Dash Pack|Set Sail Deck Set|Learn Together Deck Set)\b|\((?:Luffy|Ace|Zoro|Nami|Koby|Sabo|Shanks|Buggy|Blackbeard|Sanji|Law|Kid)\s+Deck\)/i;

function isOpBorderAlt(pack, idx) {
    if (pack?.flags && idx >= 0 && idx < pack.flags.length) return (pack.flags[idx] & 1) !== 0;
    const name = pack?.refs?.[idx]?.[1] || '';
    return OP_BORDER_ALT_RE.test(name);
}

function isMtgArtRef(pack, idx) {
    if (pack?.flags && idx >= 0 && idx < pack.flags.length) return (pack.flags[idx] & 2) !== 0;
    const ref = pack?.refs?.[idx];
    return !!(ref && (MTG_ART_CARD_RE.test(ref[1] || '') || MTG_ART_CARD_RE.test(ref[4] || '')));
}

function rgbaInteriorContrast(data, W, H, margin = 0.12) {
    const nu = 10, nv = 14;
    let s = 0, s2 = 0;
    for (let j = 0; j < nv; j++) {
        const v = margin + ((1 - 2 * margin) * j) / (nv - 1);
        const y = Math.min(H - 1, Math.max(0, Math.round(v * (H - 1))));
        const row = y * W;
        for (let i = 0; i < nu; i++) {
            const u = margin + ((1 - 2 * margin) * i) / (nu - 1);
            const x = Math.min(W - 1, Math.max(0, Math.round(u * (W - 1))));
            const o = (row + x) << 2;
            const p = 0.299 * data[o] + 0.587 * data[o + 1] + 0.114 * data[o + 2];
            s += p;
            s2 += p * p;
        }
    }
    const n = nu * nv, m = s / n;
    return Math.sqrt(Math.max(0, s2 / n - m * m));
}

function sameOpCard(pack, full, best) {
    if (full.res.best.i === best.res.best.i) return true;
    const n = pack.n;
    const cl = pack.cl;
    if (cl && n && cl.length >= 2 * n) {
        const pg = cl[n + full.res.best.i];
        if (pg >= 0 && pg === cl[n + best.res.best.i]) return true;
    }
    const top = full.res.top;
    return Array.isArray(top) && top.some((t) => t.i === best.res.best.i && t.d <= best.res.best.d + 2.0);
}

// A clipped inner quad can make a bordered One Piece card look like a borderless Dash Pack.
// Prefer the full frame only for that game, only when it is the same card, and never when an
// accepted inner quad would be replaced by an unaccepted full frame.
export function preferFullBorder(entries, W, H, pack) {
    if (String(pack?.game || '') !== 'tcgp:68') return entries;
    if (!entries || entries.length < 2 || (!pack?.flags && !pack?.refs)) return entries;
    const best = entries[0];
    if (!best || best.full || !best.res?.best) return entries;
    const frame = W * H;
    const area = polyArea(best.q);
    if (area < 0.78 * frame || area > 0.96 * frame) return entries;
    if (!isOpBorderAlt(pack, best.res.best.i)) return entries;
    const full = entries.find((e) => e.full && e.res?.best);
    if (!full || full.res.best.d > best.res.best.d + 2.0) return entries;
    if (!(full.res.accepted || !best.res.accepted)) return entries;
    if (!sameOpCard(pack, full, best)) return entries;
    const i = entries.indexOf(full);
    entries.splice(i, 1);
    entries.unshift(full);
    return entries;
}

// A bright text box can beat the card that contains it by a bit or two, then the recrop only sees the box
// and misses the collector line (Nightmare on a dark mat, contour-only). Prefer that outer quad so the
// recrop and OCR run on the whole card. A full-frame quad is left alone: it is already the whole photo.
function preferOuterQuad(entries, W, H) {
    if (!entries || entries.length < 2) return entries;
    const best = entries[0];
    if (!best || best.res.accepted || best.full) return entries;
    const frame = W * H;
    const a0 = polyArea(best.q);
    if (!(frame > 0) || a0 >= 0.35 * frame) return entries;
    let pick = null;
    for (const e of entries) {
        if (e === best || e.full) continue;
        const a = polyArea(e.q);
        if (a < 0.45 * frame || a < a0 * 2.5) continue;
        if (!overlaps(best.q, e.q)) continue;
        if (e.res.best.d > best.res.best.d + 4) continue;
        if (!pick || e.res.best.d < pick.res.best.d) pick = e;
    }
    if (!pick) return entries;
    const i = entries.indexOf(pick);
    entries.splice(i, 1);
    entries.unshift(pick);
    return entries;
}

const FULL_ASPECT = IMAGE_GATES.fullAspect;
const MAX_ROUNDS = IMAGE_GATES.maxRounds;
const WEAK_PCT = IMAGE_GATES.weakPct;
const NOISE_PCT = IMAGE_GATES.noisePct;
const NOISE_CONF = IMAGE_GATES.noiseConf;

function isMonochromeMat(mat) {
    const d = mat?.data;
    const w = mat?.cols | 0, h = mat?.rows | 0;
    const ch = typeof mat?.channels === 'function' ? mat.channels() : 4;
    if (!d || w < 16 || h < 16 || ch < 3) return false;
    const stepX = Math.max(1, Math.floor(w / 24));
    const stepY = Math.max(1, Math.floor(h / 24));
    let sum = 0, n = 0;
    for (let y = stepY; y < h - stepY; y += stepY) {
        const row = y * w;
        for (let x = stepX; x < w - stepX; x += stepX) {
            const o = (row + x) * ch;
            const r = d[o], g = d[o + 1], b = d[o + 2];
            const hi = r > g ? (r > b ? r : b) : (g > b ? g : b);
            const lo = r < g ? (r < b ? r : b) : (g < b ? g : b);
            sum += hi - lo;
            n++;
        }
    }
    return n > 0 && (sum / n) < 2.0;
}

export function createImageScanner({ maxQuads = 16 } = {}) {
    let pack = null;
    let allow = null;

    function isRot180Pair(v0, v1) {
        if (!v0 || !v1 || v0.length !== 4 || v1.length !== 4) return false;
        return v0[0][0] === v1[2][0] && v0[0][1] === v1[2][1]
            && v0[1][0] === v1[3][0] && v0[1][1] === v1[3][1]
            && v0[2][0] === v1[0][0] && v0[2][1] === v1[0][1]
            && v0[3][0] === v1[1][0] && v0[3][1] === v1[1][1];
    }

    const QUAD_F64 = new Float64Array(8);
    function fillQuadF64(q) {
        QUAD_F64[0] = q[0][0]; QUAD_F64[1] = q[0][1];
        QUAD_F64[2] = q[1][0]; QUAD_F64[3] = q[1][1];
        QUAD_F64[4] = q[2][0]; QUAD_F64[5] = q[2][1];
        QUAD_F64[6] = q[3][0]; QUAD_F64[7] = q[3][1];
        return QUAD_F64;
    }

    function prewarmNatBatch(batch, ms) {
        if (!Array.isArray(batch) || batch.length < 2) return;
        const loList = [];
        const hiList = [];
        const refs = [];
        for (let i = 0; i < batch.length; i++) {
            const nat = batch[i];
            if (!nat?.lo0 || !nat?.hi0) continue;
            loList.push(nat.lo0);
            hiList.push(nat.hi0);
            refs.push([nat, 0]);
            if (nat.lo180 && nat.hi180) {
                loList.push(nat.lo180);
                hiList.push(nat.hi180);
                refs.push([nat, 1]);
            }
        }
        if (loList.length < 2) return;
        const t0 = now();
        const pools = prewarmGrayPools(pack, loList, hiList, allow, 400, true);
        if (ms) ms.match = (ms.match || 0) + (now() - t0);
        if (!pools) return;
        for (let i = 0; i < pools.length; i++) {
            const [nat, which] = refs[i];
            if (which === 0) nat.pool0 = pools[i];
            else nat.pool180 = pools[i];
        }
    }

    function evalVariantSet(mat, variants, ms, preNat = null) {
        const queries = [];
        let glare = 0;
        let grayOnly = false;
        let rgb0 = null;
        const a = now();
        const nh = globalThis.nspNativeHash;
        // Retain rgb200 on single-quad calls (!preNat) to avoid an unmetered second warp in ensureRgb200/thumbOf.
        const wantRgb = !preNat || !nh?.warpRgb200Only;
        if (variants.length === 2 && isRot180Pair(variants[0], variants[1])) {
            const nat = preNat || (nh?.warpAndHash ? nh.warpAndHash(mat.data, mat.cols, mat.rows, mat.channels(), fillQuadF64(variants[0]), true, wantRgb) : null);
            if (nat) {
                const q0 = { lo: nat.lo0, hi: nat.hi0 };
                const q1 = { lo: nat.lo180, hi: nat.hi180 };
                if (nat.pool0) Object.defineProperty(q0, 'pool', { value: nat.pool0, writable: true, configurable: true, enumerable: false });
                if (nat.pool180) Object.defineProperty(q1, 'pool', { value: nat.pool180, writable: true, configurable: true, enumerable: false });
                queries.push(q0, q1);
                glare = nat.glare;
                grayOnly = nat.grayOnly;
                rgb0 = nat.rgb;
            } else {
                const card = warpCard(mat, variants[0]);
                try {
                    const [q0, q180] = bh1PairQueries(card);
                    queries.push(q0, q180);
                    glare = glareScore(card);
                    grayOnly = isMonochromeMat(card);
                    rgb0 = new Uint8Array(card.data);
                } finally {
                    card.delete();
                }
            }
        } else if (variants.length >= 2 && nh?.warpAndHashBatch) {
            const qBuf = new Float64Array(variants.length * 8);
            for (let k = 0; k < variants.length; k++) {
                const v = variants[k], o = k * 8;
                qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
            }
            const batch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, variants.length, false, wantRgb);
            for (let k = 0; k < variants.length; k++) {
                const nat = batch[k];
                if (nat) {
                    queries.push({ lo: nat.lo0, hi: nat.hi0 });
                    if (k === 0) {
                        glare = nat.glare;
                        grayOnly = nat.grayOnly;
                        rgb0 = nat.rgb;
                    }
                } else {
                    const card = warpCard(mat, variants[k]);
                    try {
                        queries.push(bh1Query(card));
                        if (k === 0) {
                            glare = glareScore(card);
                            grayOnly = isMonochromeMat(card);
                            rgb0 = new Uint8Array(card.data);
                        }
                    } finally {
                        card.delete();
                    }
                }
            }
        } else {
            variants.forEach((v, k) => {
                const nat = nh?.warpAndHash ? nh.warpAndHash(mat.data, mat.cols, mat.rows, mat.channels(), fillQuadF64(v), false, wantRgb) : null;
                if (nat) {
                    queries.push({ lo: nat.lo0, hi: nat.hi0 });
                    if (k === 0) {
                        glare = nat.glare;
                        grayOnly = nat.grayOnly;
                        rgb0 = nat.rgb;
                    }
                } else {
                    const card = warpCard(mat, v);
                    try {
                        queries.push(bh1Query(card));
                        if (k === 0) {
                            glare = glareScore(card);
                            grayOnly = isMonochromeMat(card);
                            rgb0 = new Uint8Array(card.data);
                        }
                    } finally {
                        card.delete();
                    }
                }
            });
        }
        const b = now();
        const res = matchFrames(pack, [queries], { glare, allow, grayOnly });
        ms.hash += b - a;
        ms.match += now() - b;
        const rgb = res.best && res.best.cand === 0 ? rgb0 : null;
        return { res, glare, variants, queries, rgb };
    }

    // Fast orientation-aware probe for lattice slots: hashes both 0°/180° in one warp+DCT via bh1PairQueries,
    // but matches only the consensus orientation first when all anchors agree (avoiding a 2nd 116k prefilter
    // pass on every clean binder slot). Falls back to matching both orientations if weak/unaccepted.
    function evalLatticeQuad(mat, q, ms, consensusCand = -1) {
        const vars = orientVariants(q);
        const a = now();
        let q0, q1, glare, grayOnly, rgb0;
        const nh = globalThis.nspNativeHash;
        const nat = nh?.warpAndHash ? nh.warpAndHash(mat.data, mat.cols, mat.rows, mat.channels(), fillQuadF64(vars[0]), true) : null;
        if (nat) {
            q0 = { lo: nat.lo0, hi: nat.hi0 };
            q1 = { lo: nat.lo180, hi: nat.hi180 };
            glare = nat.glare;
            grayOnly = nat.grayOnly;
            rgb0 = nat.rgb;
        } else {
            const card = warpCard(mat, vars[0]);
            try {
                [q0, q1] = bh1PairQueries(card);
                glare = glareScore(card);
                grayOnly = isMonochromeMat(card);
                rgb0 = new Uint8Array(card.data);
            } finally {
                card.delete();
            }
        }
        const b = now();
        ms.hash += b - a;
        if (consensusCand === 0 || consensusCand === 1) {
            const qPref = consensusCand === 0 ? q0 : q1;
            const res0 = matchFrames(pack, [[qPref]], { glare, allow, grayOnly });
            ms.match += now() - b;
            if (res0.best && res0.accepted && res0.best.d <= 8.5 && res0.gap >= 2.5) {
                return {
                    q,
                    full: false,
                    baseVars: vars,
                    quad: vars[consensusCand],
                    query: qPref,
                    res: { ...res0, best: { ...res0.best, cand: consensusCand } },
                    glare,
                    _rgb: consensusCand === 0 ? rgb0 : null,
                };
            }
            const c = now();
            const res = matchFrames(pack, [[q0, q1]], { glare, allow, grayOnly });
            ms.match += now() - c;
            if (!res.best) return null;
            const bestCand = res.best.cand;
            return {
                q,
                full: false,
                baseVars: vars,
                quad: vars[bestCand],
                query: bestCand === 0 ? q0 : q1,
                res,
                glare,
                _rgb: bestCand === 0 ? rgb0 : null,
            };
        }
        const res = matchFrames(pack, [[q0, q1]], { glare, allow, grayOnly });
        ms.match += now() - b;
        if (!res.best) return null;
        const bestCand = res.best.cand;
        return {
            q,
            full: false,
            baseVars: vars,
            quad: vars[bestCand],
            query: bestCand === 0 ? q0 : q1,
            res,
            glare,
            _rgb: bestCand === 0 ? rgb0 : null,
        };
    }

    // Quads inside a card that was already accepted are the same card: skip them before hashing. A quad that
    // encloses an accepted one is still matched (the accepted one may be an inner frame, e.g. a borderless card's
    // art border, which cuts off the collector line); the better distance wins in take().
    function matchQuads(mat, quads, ms, { sideways = true, weakCut = 9.5, multi = false, gray = null } = {}) {
        const entries = [];
        const done = [];
        const frameArea = mat.cols * mat.rows;
        const nh = globalThis.nspNativeHash;
        const wantRgb = !nh?.warpRgb200Only;
        let preNatMap = null;
        if (multi && quads.length >= 2 && nh?.warpAndHashBatch) {
            const batchIdx = [];
            const batchQuads = [];
            const seenPre = [];
            const hasCardSized = quads.some((x) => !x.full && polyArea(x.q) <= 0.42 * frameArea);
            for (let qi = 0; qi < quads.length; qi++) {
                const { q, full, portraitForce } = quads[qi];
                const area = polyArea(q);
                if (!full && (seenPre.length >= 1 || hasCardSized) && area > 0.42 * frameArea) continue;
                if (!full && gray && interiorContrast(gray, clockwise(q)) < 8) continue;
                if (seenPre.some((d) => overlaps(d, q))) continue;
                const vars = portraitForce ? [q, roll(q, 2)] : orientVariants(q);
                if (!(vars.length === 2 && isRot180Pair(vars[0], vars[1]))) continue;
                batchIdx.push(qi);
                batchQuads.push(vars[0]);
                seenPre.push(q);
            }
            if (batchQuads.length >= 2) {
                const a = now();
                const qBuf = new Float64Array(batchQuads.length * 8);
                for (let k = 0; k < batchQuads.length; k++) {
                    const v = batchQuads[k], o = k * 8;
                    qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                    qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                    qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                    qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
                }
                const batch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, batchQuads.length, true, wantRgb || batchQuads.length <= 8);
                ms.hash += now() - a;
                prewarmNatBatch(batch, ms);
                preNatMap = new Map();
                for (let k = 0; k < batchIdx.length; k++) {
                    if (batch[k]) preNatMap.set(batchIdx[k], batch[k]);
                }
            }
        }
        let singleBatchDone = false;
        for (let qi = 0; qi < quads.length; qi++) {
            const { q, full, support, portraitForce } = quads[qi];
            const area = polyArea(q);
            // In multi-card mode, once >= 1 smaller card is accepted, skip giant outer-page contours (>42% area)
            // and skip blank/redacted low-contrast boxes before hashing. Never triggers on single-card photos.
            if (multi && !full) {
                if (done.length >= 1 && area > 0.42 * frameArea) {
                    ms.skipped = (ms.skipped || 0) + 1;
                    continue;
                }
                if (gray && interiorContrast(gray, clockwise(q)) < 8) {
                    ms.skipped = (ms.skipped || 0) + 1;
                    continue;
                }
            }
            // A title-bar quad that already accepted with a loose distance (d > 9.5, or > 8.0 in
            // single-card mode) used to hide the tighter inner border quad. Hash that one, and
            // the first four quads, too.
            const weakDone = entries.some((e) => e.res.accepted && e.res.best.d > weakCut);
            const strongDeskDone = full && entries.some((e) => !e.full && e.res.accepted && e.res.best.d <= 8.0 && ((!multi && polyArea(e.q) < 0.72 * frameArea) || polyArea(e.q) >= 0.55 * frameArea));
            const isOpGame = String(pack?.game || '') === 'tcgp:68';
            const encloses = !strongDeskDone && entries.some((e) => {
                if (!e.res.accepted) return false;
                if (!isOpGame && multi && e.res.best.d <= 6.5 && e.res.gap >= 3.0) return false;
                return area > (weakDone ? 1.02 : 1.1) * polyArea(e.q) && overlaps(e.q, q);
            });
            const topSlot = qi < 4 && weakDone;
            if (!encloses && !topSlot && done.length && (done.some((d) => overlaps(d, q)) || !roomForMore(done.map((d) => ({ q: d })), mat.cols, mat.rows))) {
                ms.skipped = (ms.skipped || 0) + 1;
                continue;
            }
            // Single-card hard photos (e.g. Nightmare / YGO #2): after quad 0 fails to accept, batch the next
            // unskipped quads in 4-core chunks so all 4 Genoa cores warp+hash in parallel.
            if (!multi && !singleBatchDone && qi >= 1 && !done.length && quads.length - qi >= 2 && nh?.warpAndHashBatch) {
                singleBatchDone = true;
                const bIdx = [];
                const bQuads = [];
                for (let k = qi; k < quads.length; k++) {
                    const qk = quads[k];
                    const vk = qk.portraitForce ? [qk.q, roll(qk.q, 2)] : orientVariants(qk.q);
                    if (vk.length === 2 && isRot180Pair(vk[0], vk[1])) {
                        bIdx.push(k);
                        bQuads.push(vk[0]);
                    }
                }
                if (bQuads.length >= 2) {
                    const a = now();
                    const qBuf = new Float64Array(bQuads.length * 8);
                    for (let k = 0; k < bQuads.length; k++) {
                        const v = bQuads[k], o = k * 8;
                        qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                        qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                        qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                        qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
                    }
                    const batch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, bQuads.length, true, wantRgb);
                    ms.hash += now() - a;
                    prewarmNatBatch(batch, ms);
                    if (!preNatMap) preNatMap = new Map();
                    for (let k = 0; k < bIdx.length; k++) {
                        if (batch[k]) preNatMap.set(bIdx[k], batch[k]);
                    }
                }
            }
            const baseVars = portraitForce ? [q, roll(q, 2)] : orientVariants(q);
            const chosen = evalVariantSet(mat, baseVars, ms, preNatMap ? preNatMap.get(qi) || null : null);
            if (!chosen.res.best) continue;
            entries.push({ q, full, support, baseVars, quad: chosen.variants[chosen.res.best.cand], query: chosen.queries[chosen.res.best.cand], res: chosen.res, glare: chosen.glare, _rgb: chosen.rgb });
            if (chosen.res.accepted) done.push(q);
        }
        entries.sort((x, y) => (y.res.accepted - x.res.accepted) || x.res.best.d - y.res.best.d);

        let best0 = entries[0];
        const isSwu = String(pack?.game || '') === 'tcgp:79';
        const swuWeak = isSwu && (!best0 || !best0.res.accepted || best0.res.best.d >= 10.0);
        if (sideways && (!best0 || !best0.res.accepted || best0.res.best.d > 11.5 || swuWeak)) {
            // Check whether a top portrait quad already matched a card with strong confidence (e.g. gap >= 3.0
            // and d <= 12.5) before spending extra warps/matches on 90°/270° sideways orientations.
            // SWU Leader/Base cards are printed landscape, so portrait scans that only land on a high-d sink
            // (d >= 10.0, e.g. Palpatine) still check 90°/270°.
            const strongPortrait = !swuWeak && best0 && best0.res.best.d <= 12.5 && (
                (best0.res.accepted && best0.res.gap >= 3.0)
                || (best0.res.best.d <= 8.5 && best0.res.confidence >= 80)
            );
            if (!strongPortrait) {
                const frameLandscape = mat.cols > mat.rows;
                const sideJobs = [];
                for (let idx = 0; idx < entries.length; idx++) {
                    const e = entries[idx];
                    if (idx >= 2 && !e.full) continue;
                    const d0 = e.res.best.d;
                    const c0 = e.baseVars[0];
                    // A portrait quad in a portrait photo is already the card's orientation. Rotating it
                    // 90° can shave a bit off a wrong card and hide the collector line. Still allow 90°/270°
                    // for MTG when the portrait orientation was unaccepted (e.g. sideways Battle cards)
                    // and for SWU when portrait was unaccepted or weak (d >= 10.0, landscape Leaders/Bases).
                    const dw = Math.hypot(c0[1][0] - c0[0][0], c0[1][1] - c0[0][1]);
                    const dh = Math.hypot(c0[3][0] - c0[0][0], c0[3][1] - c0[0][1]);
                    const allowSidewaysPortrait = (String(pack?.game || '') === 'tcgp:1' && !e.res.accepted)
                        || (isSwu && (!e.res.accepted || d0 >= 10.0));
                    if (!frameLandscape && !(dw > dh) && !allowSidewaysPortrait) continue;
                    sideJobs.push({ e, d0, sideVars: [roll(c0, 1), roll(c0, 3)] });
                }
                let sideBatch = null;
                if (sideJobs.length >= 2 && nh?.warpAndHashBatch) {
                    const a = now();
                    const qBuf = new Float64Array(sideJobs.length * 8);
                    for (let k = 0; k < sideJobs.length; k++) {
                        const v = sideJobs[k].sideVars[0], o = k * 8;
                        qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                        qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                        qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                        qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
                    }
                    sideBatch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, sideJobs.length, true, wantRgb);
                    ms.hash += now() - a;
                    prewarmNatBatch(sideBatch, ms);
                }
                for (let k = 0; k < sideJobs.length; k++) {
                    const { e, d0, sideVars } = sideJobs[k];
                    const side = evalVariantSet(mat, sideVars, ms, sideBatch ? sideBatch[k] || null : null);
                    const d90 = side.res?.best?.d ?? Infinity;
                    if (
                        side.res?.best &&
                        ((!e.res.accepted && side.res.accepted) ||
                            (e.res.accepted && (d0 > 11.5 || (isSwu && d0 >= 10.0)) && side.res.accepted && d90 < d0 - 2.0) ||
                            (!e.res.accepted && !side.res.accepted && d90 < d0 - 1.0))
                    ) {
                        e.quad = side.variants[side.res.best.cand];
                        e.query = side.queries[side.res.best.cand];
                        e.res = side.res;
                        e.glare = side.glare;
                        e._rgb = side.rgb;
                    }
                }
                entries.sort((x, y) => (y.res.accepted - x.res.accepted) || x.res.best.d - y.res.best.d);
                best0 = entries[0];
            }
        }
        return entries;
    }

    function detectQuads(mat, ms, { multi = false, lsd = 'auto', grayMat = null, maxCards = 9 } = {}) {
        const a = now();
        const limit = multi ? Math.max(maxQuads, maxCards * 3, 30) : maxQuads;
        const detSize = maxCards > 9 ? 960 : 640;
        const det = multi
            ? detectCandidates(mat, { det: detSize, maxCands: 2 * limit, multi: true, lsd, grayMat })
            : detectCandidates(mat, { maxCands: 2 * maxQuads, lsd, grayMat });
        ms.detect += now() - a;
        const mapDet = (d) => d.quads.slice(0, limit).map((q, i) => ({ q, full: false, support: d.support?.[i] ?? 0 }));
        const quads = mapDet(det);
        const withLSD = typeof det.withLSD === 'function' ? () => {
            const tL = now();
            const detL = det.withLSD();
            ms.detect += now() - tL;
            return mapDet(detL);
        } : null;
        return { quads, withLSD };
    }

    // Tightly-packed binder pages (2x2 through 4x5/5x4) fuse adjacent cards into one outer page contour or
    // leave pockets uncovered. Probe bilinear grid cells inside outer page quads (or full frame) with raw bh1
    // first, then refine each uncovered cell in a padded ROI tile so crops snap tightly to card edges.
    function scanGridFallback(mat, W, H, quads, maxCards, ms, existing = [], gray = null) {
        const clampPt = ([x, y]) => [Math.max(0, Math.min(W - 1, x)), Math.max(0, Math.min(H - 1, y))];
        const fullQ = [[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]];
        const outerRegions = [];
        const sortedQuads = quads
            .filter((item) => !item.full && (item.support ?? 0) >= 0.35 && polyArea(item.q) >= 0.30 * W * H)
            .sort((a, b) => polyArea(b.q) - polyArea(a.q));
        for (const item of sortedQuads) {
            const q = clockwise(item.q).map(clampPt);
            if (outerRegions.every((r) => !overlaps(r, q))) outerRegions.push(q);
            if (outerRegions.length >= 2) break;
        }
        const regions = [...outerRegions, fullQ];
        const lerp = (a, b, t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
        const bilerp = (q, u, v) => lerp(lerp(q[0], q[1], u), lerp(q[3], q[2], u), v);
        const makeCell = (q, r, c, rows, cols, px, py) => {
            const u0 = (c + px) / cols, u1 = (c + 1 - px) / cols;
            const v0 = (r + py) / rows, v1 = (r + 1 - py) / rows;
            return [bilerp(q, u0, v0), bilerp(q, u1, v0), bilerp(q, u1, v1), bilerp(q, u0, v1)];
        };
        const betterEntry = (a, b) => {
            if (!a) return false;
            if (!b) return true;
            if (a.res.accepted !== b.res.accepted) return a.res.accepted;
            return a.res.best.d < b.res.best.d;
        };
        const evalSingleQuad = (srcMat, q, support, ox = 0, oy = 0) => {
            const vars = orientVariants(q);
            const chosen = evalVariantSet(srcMat, vars, ms);
            if (!chosen.res?.best) return null;
            const win = chosen.variants[chosen.res.best.cand];
            const shift = (ox || oy) ? win.map(([x, y]) => [x + ox, y + oy]) : win;
            const qShift = (ox || oy) ? q.map(([x, y]) => [x + ox, y + oy]) : q;
            return {
                q: qShift,
                full: false,
                support,
                baseVars: vars,
                quad: shift,
                query: chosen.queries[chosen.res.best.cand],
                res: chosen.res,
                glare: chosen.glare,
            };
        };

        const acceptedExisting = existing.filter((p) => p.res?.accepted && !p.full);
        const existingAreas = acceptedExisting.map((p) => polyArea(p.q)).sort((a, b) => a - b);
        const medExistingArea = existingAreas.length ? existingAreas[existingAreas.length >> 1] : 0;
        let bestGrid = [];
        for (const region of regions) {
            const [rx0, ry0, rx1, ry1] = bbox(region);
            const rw = rx1 - rx0, rh = ry1 - ry0;
            if (rw < 120 || rh < 120) continue;
            const shapes = [];
            if (rw <= rh) {
                if (maxCards >= 16) shapes.push([5, 4]);
                if (maxCards >= 12) shapes.push([4, 4], [5, 3]);
                if (maxCards >= 10) shapes.push([4, 3], [3, 4]);
                if (maxCards >= 8) shapes.push([4, 2]);
                if (maxCards >= 6) shapes.push([3, 3], [3, 2], [2, 3]);
                shapes.push([2, 2]);
            } else {
                if (maxCards >= 16) shapes.push([4, 5]);
                if (maxCards >= 12) shapes.push([3, 5], [4, 4]);
                if (maxCards >= 10) shapes.push([3, 4], [2, 5]);
                if (maxCards >= 8) shapes.push([2, 4]);
                if (maxCards >= 6) shapes.push([2, 3], [3, 3]);
                if (maxCards >= 4) shapes.push([1, 4]);
                shapes.push([2, 2], [1, 3]);
            }

            const regArea = polyArea(region);
            for (const [rows, cols] of shapes) {
                if (rows * cols <= acceptedExisting.length) continue;
                const expAspect = (cols * 0.716) / rows;
                const regAspect = rw / rh;
                if (regAspect < expAspect * 0.52 || regAspect > expAspect * 1.95) continue;
                if (medExistingArea > 0) {
                    const cellArea = regArea / (rows * cols);
                    if (cellArea < 0.45 * medExistingArea || cellArea > 2.4 * medExistingArea) continue;
                }
                const probeHits = [];
                let accCount = 0;
                let strongCount = 0;
                let collision = false;
                for (let r = 0; r < rows && !collision; r++) {
                    for (let c = 0; c < cols; c++) {
                        const cellQ = makeCell(region, r, c, rows, cols, 0.04, 0.035);
                        const hitsHere = acceptedExisting.filter((p) => overlaps(p.q, cellQ));
                        if (hitsHere.length > 1) { collision = true; break; }
                        if (hitsHere.length === 1) {
                            probeHits.push({ r, c, cellQ, hit: hitsHere[0], fromExisting: true });
                            accCount++;
                            strongCount++;
                            continue;
                        }
                        if (gray && interiorContrast(gray, clockwise(cellQ)) < 8) continue;
                        const hit = evalSingleQuad(mat, cellQ, 0.5);
                        probeHits.push({ r, c, cellQ, hit, fromExisting: false });
                        if (hit?.res?.accepted) {
                            accCount++;
                            strongCount++;
                        } else if (hit?.res && hit.res.confidence >= 55 && hit.res.best.d <= 12.2) {
                            strongCount++;
                        }
                    }
                }
                if (collision) continue;
                if (!(strongCount >= 2 && (accCount >= 1 || strongCount >= 3))) continue;

                // Confirmed multi-card grid: refine each uncovered cell inside a padded ROI tile
                // so crops snap cleanly to real card borders rather than raw bilinear grid lines.
                const refined = [];
                for (const { cellQ, hit, fromExisting } of probeHits) {
                    if (fromExisting) {
                        refined.push(hit);
                        continue;
                    }
                    let best = hit;
                    let bestDet = null;
                    const [cx0, cy0, cx1, cy1] = bbox(cellQ);
                    const cw = cx1 - cx0, ch = cy1 - cy0;
                    const tx0 = Math.max(0, Math.floor(cx0 - cw * 0.24));
                    const ty0 = Math.max(0, Math.floor(cy0 - ch * 0.18));
                    const tx1 = Math.min(W, Math.ceil(cx1 + cw * 0.24));
                    const ty1 = Math.min(H, Math.ceil(cy1 + ch * 0.18));
                    const tw = tx1 - tx0, th = ty1 - ty0;
                    if (tw >= 48 && th >= 48) {
                        const roi = mat.roi(new cv.Rect(tx0, ty0, tw, th));
                        const tile = cloneMat(roi);
                        roi.delete();
                        try {
                            const evalDet = (det) => {
                                for (let qi = 0; qi < Math.min(8, det.quads.length); qi++) {
                                    const cand = evalSingleQuad(tile, det.quads[qi], det.support?.[qi] ?? 0.5, tx0, ty0);
                                    if (betterEntry(cand, bestDet)) bestDet = cand;
                                    if (bestDet?.res?.accepted && bestDet.res.best.d <= 5.5) return true;
                                }
                                return false;
                            };
                            const tDet = now();
                            const det = detectCandidates(tile, { det: 320, maxCands: 10, lsd: 'auto', expand: true });
                            ms.detect += now() - tDet;
                            const fastDone = evalDet(det);
                            if (!fastDone && (!bestDet?.res?.accepted || bestDet.res.best.d > 7.5) && typeof det.withLSD === 'function') {
                                const tLsd = now();
                                const detLsd = det.withLSD();
                                ms.detect += now() - tLsd;
                                evalDet(detLsd);
                            }
                        } finally {
                            tile.delete();
                        }
                    }
                    // Prefer a refined card-border detection over the raw bilinear grid box whenever it
                    // accepts (within 1.5 d) or beats the raw cell.
                    if (bestDet && (betterEntry(bestDet, best)
                        || (bestDet.res.accepted && (!best?.res?.accepted || bestDet.res.best.d <= best.res.best.d + 1.5)))) {
                        best = bestDet;
                    }
                    if (best?.res && (best.res.accepted || (best.res.confidence >= 55 && best.res.best.d <= 12.2))) {
                        refined.push(best);
                    }
                }
                refined.sort((a, b) => (b.res.accepted - a.res.accepted) || (a.res.best.d - b.res.best.d));
                const kept = [];
                for (const e of refined) {
                    if (kept.length >= maxCards) break;
                    if (kept.some((k) => overlaps(k.q, e.q))) continue;
                    kept.push(e);
                }
                const keptAcc = kept.filter((e) => e.res.accepted).length;
                const bestAcc = bestGrid.filter((e) => e.res.accepted).length;
                if (kept.length >= 2 && (keptAcc > bestAcc || (keptAcc === bestAcc && kept.length > bestGrid.length))) {
                    bestGrid = kept;
                    if (keptAcc >= rows * cols || kept.length >= maxCards) return bestGrid;
                }
            }
            if (bestGrid.length >= 2 && region !== fullQ) return bestGrid;
        }
        return bestGrid;
    }

    // Spatial perspective-lattice solver: once >= 3 accepted anchors span >= 2 rows and >= 2 columns, fit
    // a 2D homography H to all anchor corners, directly probe every missing or distorted slot with
    // shape-clamped edgefit (+ targeted ROI contour detection / cardinal nudges only for stubborn slots),
    // and skip redundant paint-out rounds. Returns null if anchors do not form a regular grid.
    function scanLattice(mat, g, W, H, anchors, maxCards, ms, slotFilter = null) {
        const lattice = fitCardLattice(anchors, W, H);
        if (!lattice || lattice.slots.length < 4 || lattice.slots.length > Math.max(maxCards * 2 + 8, 48)) return null;

        // Filter out blank table-margin slots before applying slot caps so wide margins around a grid
        // never abort lattice recovery.
        let activeSlots = lattice.slots.filter((s) => (!slotFilter || slotFilter(s.qPred)) && (s.anchor || interiorContrast(g, s.qPred) >= 10));
        if (activeSlots.length < 4) return null;
        if (activeSlots.length > maxCards + 6) {
            const anchorCtrs = activeSlots.filter((s) => s.anchor).map((s) => centroid(s.qPred));
            const ax = anchorCtrs.reduce((acc, p) => acc + p[0], 0) / Math.max(1, anchorCtrs.length);
            const ay = anchorCtrs.reduce((acc, p) => acc + p[1], 0) / Math.max(1, anchorCtrs.length);
            activeSlots = activeSlots
                .slice()
                .sort((a, b) => {
                    if (Boolean(b.anchor) !== Boolean(a.anchor)) return b.anchor ? 1 : -1;
                    const ca = centroid(a.qPred), cb = centroid(b.qPred);
                    return Math.hypot(ca[0] - ax, ca[1] - ay) - Math.hypot(cb[0] - ax, cb[1] - ay);
                })
                .slice(0, maxCards + 6);
        }

        const betterHit = (cand, cur) => {
            if (!cand) return false;
            if (!cur) return true;
            if (cand.res.accepted !== cur.res.accepted) return cand.res.accepted;
            return cand.res.best.d < cur.res.best.d;
        };

        const cc = lattice.consensusCand;
        const slotResults = new Map();
        let nonBlankSlots = 0;

        const probeSlot = (slot, existingCard = null) => {
            const ic = interiorContrast(g, slot.qPred);
            if (ic < 10) return null;

            let best = existingCard;
            const qRef = clampedEdgefit(g, slot.qPred, W, H, { search: 0.025, maxDrift: 0.055 });
            const qTry = qRef || slot.qPred;
            const hit1 = evalLatticeQuad(mat, qTry, ms, cc);
            if (hit1 && betterHit(hit1, best)) {
                best = { ...hit1, support: edgeSupport(g, qTry) };
            }
            if (qRef && (!best?.res?.accepted || best.res.best.d > 8.0) && cornerDrift(qRef, slot.qPred) > 0.008) {
                const hit2 = evalLatticeQuad(mat, slot.qPred, ms, cc);
                if (hit2 && betterHit(hit2, best)) {
                    best = { ...hit2, support: edgeSupport(g, slot.qPred) };
                }
            }
            return best ? { ...best, _r: slot.r, _c: slot.c, _ic: ic, _qPred: slot.qPred } : null;
        };

        const probeSlotRoi = (qPred) => {
            const xs = qPred.map((p) => p[0]);
            const ys = qPred.map((p) => p[1]);
            const x0 = Math.min(...xs), y0 = Math.min(...ys);
            const x1 = Math.max(...xs), y1 = Math.max(...ys);
            const cw = x1 - x0, ch = y1 - y0;
            const tx0 = Math.max(0, Math.floor(x0 - cw * 0.16));
            const ty0 = Math.max(0, Math.floor(y0 - ch * 0.14));
            const tx1 = Math.min(W, Math.ceil(x1 + cw * 0.16));
            const ty1 = Math.min(H, Math.ceil(y1 + ch * 0.14));
            const tw = tx1 - tx0, th = ty1 - ty0;
            if (tw < 48 || th < 48) return null;

            const roi = mat.roi(new cv.Rect(tx0, ty0, tw, th));
            const tile = cloneMat(roi);
            roi.delete();
            let best = null;
            let probes = 0;
            const aPred = quadAxes(qPred);
            const angDiffRad = (a, b) => {
                let d = a - b;
                while (d > Math.PI) d -= 2 * Math.PI;
                while (d < -Math.PI) d += 2 * Math.PI;
                return d;
            };
            const tryCandQuad = (qCand) => {
                probes++;
                const hit = evalLatticeQuad(mat, qCand, ms, cc);
                if (hit && betterHit(hit, best)) {
                    best = { ...hit, support: edgeSupport(g, clockwise(qCand)) };
                    if (best.res.accepted && best.res.best.d <= 6.5) return true;
                }
                return false;
            };
            try {
                const td = now();
                const det = detectCandidates(tile, { det: 320, maxCands: 8, lsd: 'auto', expand: true });
                ms.detect += now() - td;
                const evalDet = (dObj) => {
                    for (let i = 0; i < dObj.quads.length && probes < 5; i++) {
                        const qFull = dObj.quads[i].map(([x, y]) => [x + tx0, y + ty0]);
                        if (shapeMatchesSlot(qFull, qPred, { sizeTol: 0.09, arTol: 0.045, angDeg: 8, maxCenterFrac: 0.15 })) {
                            if (tryCandQuad(qFull)) return true;
                            continue;
                        }
                        // Inner-frame contour on dark-bordered cards: resize to slot dimensions around its own centroid & tilt
                        const a1 = quadAxes(qFull);
                        const rw = a1.w / aPred.w, rh = a1.h / aPred.h;
                        if (rw >= 0.72 && rw <= 0.95 && rh >= 0.72 && rh <= 0.95
                            && Math.abs(a1.ar - aPred.ar) <= 0.06
                            && Math.abs(angDiffRad(a1.angle, aPred.angle)) <= (10 * Math.PI) / 180
                            && Math.hypot(a1.ctr[0] - aPred.ctr[0], a1.ctr[1] - aPred.ctr[1]) <= 0.18 * Math.min(aPred.w, aPred.h)) {
                            const ux = Math.cos(a1.angle) * (aPred.w / 2), uy = Math.sin(a1.angle) * (aPred.w / 2);
                            const vx = -Math.sin(a1.angle) * (aPred.h / 2), vy = Math.cos(a1.angle) * (aPred.h / 2);
                            const [cx, cy] = a1.ctr;
                            const qScaled = clockwise([
                                [cx - ux - vx, cy - uy - vy],
                                [cx + ux - vx, cy + uy - vy],
                                [cx + ux + vx, cy + uy + vy],
                                [cx - ux + vx, cy - uy + vy],
                            ]);
                            if (tryCandQuad(qScaled)) return true;
                        }
                    }
                    return false;
                };
                if (!evalDet(det) && (!best?.res?.accepted || best.res.best.d > 7.5) && typeof det.withLSD === 'function') {
                    const tl = now();
                    const detL = det.withLSD();
                    ms.detect += now() - tl;
                    evalDet(detL);
                }
            } finally {
                tile.delete();
            }
            return best;
        };

        // Pass 1: keep crisp anchors, repair weak/distorted anchors, and directly probe missing slots
        for (const slot of activeSlots) {
            const key = `${slot.r},${slot.c}`;
            if (slot.anchor) {
                nonBlankSlots++;
                const cur = slot.anchor.e;
                const aPred = quadAxes(slot.qPred);
                const aCur = quadAxes(cur.q);
                const drift = cornerDrift(cur.q, slot.qPred);
                const distorted = cur.res.best.d > 8.0
                    || drift > 0.035
                    || Math.abs(aCur.ar - aPred.ar) > 0.03
                    || Math.abs(aCur.w / aPred.w - 1) > 0.05
                    || Math.abs(aCur.h / aPred.h - 1) > 0.05;
                if (!distorted) {
                    slotResults.set(key, { ...cur, _r: slot.r, _c: slot.c, _ic: interiorContrast(g, clockwise(cur.q)), _qPred: slot.qPred });
                } else {
                    const res = probeSlot(slot, cur);
                    if (res) slotResults.set(key, res);
                }
            } else {
                const ic = interiorContrast(g, slot.qPred);
                if (ic < 10) continue;
                nonBlankSlots++;
                const res = probeSlot(slot, null);
                if (res) slotResults.set(key, res);
            }
        }

        // Pass 2 (stubborn slots only): refit H with all accepted cards + shape-clamped ROI + cardinal nudges
        const stubborn = [];
        for (const slot of activeSlots) {
            const r = slotResults.get(`${slot.r},${slot.c}`);
            if (r && (!r.res.accepted || r.res.best.d > 9.5)) stubborn.push(slot);
        }
        if (stubborn.length) {
            const allAcc = [...slotResults.values()].filter((v) => v.res.accepted);
            const lat2 = fitCardLattice(allAcc, W, H);
            for (const slot of stubborn) {
                const key = `${slot.r},${slot.c}`;
                let best = slotResults.get(key);
                let qPred2 = slot.qPred;
                if (lat2) {
                    const sc = centroid(slot.qPred);
                    const m = lat2.slots.find((s) => {
                        const mc = centroid(s.qPred);
                        return Math.hypot(mc[0] - sc[0], mc[1] - sc[1]) < 0.35 * lattice.wMed;
                    });
                    if (m) qPred2 = m.qPred;
                }
                if (cornerDrift(qPred2, slot.qPred) > 0.006) {
                    const r2 = probeSlot({ ...slot, qPred: qPred2 }, best);
                    if (r2) best = r2;
                }
                if (!best.res.accepted || best.res.best.d > 9.5) {
                    const hit = probeSlotRoi(qPred2);
                    if (hit && betterHit(hit, best)) {
                        best = { ...hit, _r: slot.r, _c: slot.c, _ic: best._ic, _qPred: qPred2 };
                    }
                }
                if (!best.res.accepted || best.res.best.d > 10.0) {
                    const wasAccepted = !!best.res.accepted;
                    const aP = quadAxes(qPred2);
                    const poseQuad = (dxf, dyf, angDeg, sc) => {
                        const ang = aP.angle + (angDeg * Math.PI) / 180;
                        const cx = aP.ctr[0] + dxf * aP.w;
                        const cy = aP.ctr[1] + dyf * aP.h;
                        const ux = Math.cos(ang) * (aP.w * sc * 0.5), uy = Math.sin(ang) * (aP.w * sc * 0.5);
                        const vx = -Math.sin(ang) * (aP.h * sc * 0.5), vy = Math.cos(ang) * (aP.h * sc * 0.5);
                        return clockwise([
                            [cx - ux - vx, cy - uy - vy],
                            [cx + ux - vx, cy + uy - vy],
                            [cx + ux + vx, cy + uy + vy],
                            [cx - ux + vx, cy - uy + vy],
                        ]);
                    };
                    let bDx = 0, bDy = 0, bAng = 0, bSc = 1;
                    let bD = best.res.best.d;
                    const tryPose = (dxf, dyf, angDeg, sc) => {
                        const qp = poseQuad(dxf, dyf, angDeg, sc);
                        const hn = evalLatticeQuad(mat, qp, ms, cc);
                        if (!hn) return false;
                        if (hn.res.best.d < bD) {
                            bD = hn.res.best.d;
                            bDx = dxf; bDy = dyf; bAng = angDeg; bSc = sc;
                        }
                        if (betterHit(hn, best)) {
                            best = { ...hn, support: edgeSupport(g, qp), _r: slot.r, _c: slot.c, _ic: best._ic, _qPred: qPred2 };
                        }
                        return wasAccepted ? (best.res.accepted && best.res.best.d <= 8.5) : !!best.res.accepted;
                    };
                    // If homography extrapolated the slot past the image edge, try shifting it flush inside the frame first
                    const xsP = qPred2.map((p) => p[0]), ysP = qPred2.map((p) => p[1]);
                    const minX = Math.min(...xsP), maxX = Math.max(...xsP);
                    const minY = Math.min(...ysP), maxY = Math.max(...ysP);
                    const clampDx = minX < 0 ? -minX + 2 : (maxX > W - 1 ? (W - 3) - maxX : 0);
                    const clampDy = minY < 0 ? -minY + 2 : (maxY > H - 1 ? (H - 3) - maxY : 0);
                    let donePose = false;
                    if ((clampDx !== 0 || clampDy !== 0)
                        && Math.abs(clampDx) <= 0.16 * aP.w && Math.abs(clampDy) <= 0.16 * aP.h) {
                        donePose = tryPose(clampDx / aP.w, clampDy / aP.h, 0, 1);
                    }
                    // Stage 1: cardinal + diagonal shifts (+/-3.8%)
                    if (!donePose) {
                        const baseDx0 = bDx, baseDy0 = bDy;
                        const shifts = [
                            [0, -0.038], [0, 0.038], [-0.038, 0], [0.038, 0],
                            [-0.038, -0.038], [0.038, -0.038], [-0.038, 0.038], [0.038, 0.038],
                        ];
                        for (const [dxf, dyf] of shifts) {
                            if (tryPose(baseDx0 + dxf, baseDy0 + dyf, 0, 1)) break;
                        }
                    }
                    // Stage 2: rotation (+/-2.5deg, +/-5deg) & scale (+4%, -4%) from best shifted pose (unaccepted slots only)
                    if (!best.res.accepted) {
                        const baseDx = bDx, baseDy = bDy;
                        for (const angDeg of [-2.5, 2.5, -5, 5]) {
                            if (tryPose(baseDx, baseDy, angDeg, 1)) break;
                        }
                    }
                    if (!best.res.accepted) {
                        const baseDx = bDx, baseDy = bDy, baseAng = bAng;
                        for (const sc of [1.04, 0.96]) {
                            if (tryPose(baseDx, baseDy, baseAng, sc)) break;
                        }
                    }
                    // Stage 3: fine step around best (dx, dy, ang, sc) when close to a match
                    if (!best.res.accepted && best.res.best.d <= 12.8) {
                        const baseDx = bDx, baseDy = bDy, baseAng = bAng, baseSc = bSc;
                        const fine = [
                            [baseDx + 0.03, baseDy, baseAng, baseSc],
                            [baseDx - 0.03, baseDy, baseAng, baseSc],
                            [baseDx, baseDy + 0.03, baseAng, baseSc],
                            [baseDx, baseDy - 0.03, baseAng, baseSc],
                            [baseDx, baseDy, baseAng - 2.5, baseSc],
                            [baseDx, baseDy, baseAng + 2.5, baseSc],
                        ];
                        for (const [dxf, dyf, angDeg, sc] of fine) {
                            if (tryPose(dxf, dyf, angDeg, sc)) break;
                        }
                    }
                }
                slotResults.set(key, best);
            }
        }

        const cards = [];
        for (const v of slotResults.values()) {
            if (v.res.accepted || (v.res.best.match_pct >= WEAK_PCT && v._ic >= 12)) cards.push(v);
        }
        cards.sort((a, b) => (a._r - b._r) || (a._c - b._c));
        return { cards: cards.slice(0, maxCards), nonBlankSlots };
    }

    // Two-page open-binder lattice solver: splits anchors along the spine gap on the photo's long axis
    // and solves each binder page with its own planar homography (handling spine gaps + page tilt).
    function scanSplitLattice(mat, g, W, H, anchors, maxCards, ms) {
        if (anchors.length < 6 || maxCards < 12) return null;
        const splitX = W >= H;
        const L = splitX ? W : H;
        const items = anchors.map((e) => {
            const c = centroid(e.q);
            const ax = quadAxes(e.q);
            return { e, pos: splitX ? c[0] : c[1], span: splitX ? ax.w : ax.h };
        }).sort((a, b) => a.pos - b.pos);
        const spans = items.map((it) => it.span).sort((a, b) => a - b);
        const medSpan = spans[spans.length >> 1] || 0;
        if (medSpan <= 0 || L / medSpan < 4.2) return null;

        // Pick largest center-to-center gap whose midpoint falls in the middle [0.32..0.68] of the frame
        let splitCoord = L * 0.5;
        let bestGap = 0;
        for (let i = 0; i + 1 < items.length; i++) {
            const mid = (items[i].pos + items[i + 1].pos) * 0.5;
            if (mid < L * 0.32 || mid > L * 0.68) continue;
            const gap = items[i + 1].pos - items[i].pos;
            if (gap > bestGap) { bestGap = gap; splitCoord = mid; }
        }
        const sideA = items.filter((it) => it.pos < splitCoord).map((it) => it.e);
        const sideB = items.filter((it) => it.pos >= splitCoord).map((it) => it.e);
        if (sideA.length < 3 && sideB.length < 3) return null;

        const pad = 0.15 * medSpan;
        const filterA = (q) => (splitX ? centroid(q)[0] : centroid(q)[1]) < splitCoord + pad;
        const filterB = (q) => (splitX ? centroid(q)[0] : centroid(q)[1]) >= splitCoord - pad;
        const resA = sideA.length >= 3 ? scanLattice(mat, g, W, H, sideA, maxCards, ms, filterA) : null;
        const resB = sideB.length >= 3 ? scanLattice(mat, g, W, H, sideB, maxCards, ms, filterB) : null;
        if (!resA && !resB) return null;

        const merged = [];
        const addCard = (c) => {
            const oi = merged.findIndex((m) => overlaps(m.q, c.q));
            if (oi >= 0) {
                const cur = merged[oi];
                if ((c.res.accepted && !cur.res.accepted) || (c.res.accepted === cur.res.accepted && c.res.best.d < cur.res.best.d)) {
                    merged[oi] = c;
                }
                return;
            }
            merged.push(c);
        };
        if (resA) for (const c of resA.cards) addCard(c);
        if (resB) for (const c of resB.cards) addCard(c);
        for (const a of anchors) addCard(a);
        const nonBlankSlots = (resA?.nonBlankSlots || 0) + (resB?.nonBlankSlots || 0);
        return { cards: merged.slice(0, maxCards), nonBlankSlots, bothHalves: Boolean(resA && resB) };
    }

    // Neighbor-scale unexplained-blob recovery (multi-card mode): once >= 2 accepted cards establish the
    // scene's median card size (medW, medH) and orientation angle, recover missed dark-bordered / low-contrast
    // cards (such as black-bordered cards on a black playmat in a staggered layout where lattice fitting rejects)
    // by: (A) resizing unaccepted inner-frame quads from `pool` to (medW, medH), and (B) scanning the unpainted
    // residual image at <=320px for unexplained foreground/edge blobs via 2D integral-image windowing. Every
    // proposed quad goes through matchFrames and is accepted ONLY on a strict catalog match (`res.accepted`).
    function recoverUnexplainedBlobs(mat, g, W, H, picked, pool, maxCards, ms) {
        const accCards = picked.filter((p) => p.res.accepted && !p.full);
        if (accCards.length < 2 || picked.length >= maxCards || !g?.data || !mat?.data) return 0;

        const med = (arr) => {
            const s = arr.slice().sort((a, b) => a - b);
            const m = s.length >> 1;
            return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
        };
        const angDiff = (a, b) => {
            let d = a - b;
            while (d > Math.PI) d -= 2 * Math.PI;
            while (d < -Math.PI) d += 2 * Math.PI;
            return d;
        };

        const axes = accCards.map((p) => {
            const v0 = orientVariants(p.q)[0];
            return quadAxes(v0);
        });
        const medW = med(axes.map((a) => a.w));
        const medH = med(axes.map((a) => a.h));
        const medArea = medW * medH;
        if (!(medW >= 32 && medH >= 44 && medArea >= 0.008 * W * H && medArea <= 0.35 * W * H)) return 0;

        const refAng = axes[0].angle;
        const medAng = refAng + med(axes.map((a) => angDiff(a.angle, refAng)));

        const makeCardQuad = (cx, cy, w, h, ang) => {
            const ux = Math.cos(ang) * (w / 2), uy = Math.sin(ang) * (w / 2);
            const vx = -Math.sin(ang) * (h / 2), vy = Math.cos(ang) * (h / 2);
            return clockwise([
                [cx - ux - vx, cy - uy - vy],
                [cx + ux - vx, cy + uy - vy],
                [cx + ux + vx, cy + uy + vy],
                [cx - ux + vx, cy - uy + vy],
            ]);
        };

        const tDet0 = now();
        const seeds = [];
        const addSeed = (cx, cy, ang) => {
            const q = makeCardQuad(cx, cy, medW, medH, ang);
            // Keep candidates mostly within frame
            if (cx < medW * 0.32 || cx > W - medW * 0.32 || cy < medH * 0.32 || cy > H - medH * 0.32) return;
            if (picked.some((p) => overlaps(p.q, q))) return;
            if (seeds.some((s) => Math.hypot(s.cx - cx, s.cy - cy) < 0.30 * Math.min(medW, medH))) return;
            if (interiorContrast(g, q) < 10) return;
            seeds.push({ cx, cy, ang, q });
        };

        // Stage A: fast downsampled (<=320px) unexplained foreground/edge blob scan via 2D integral image.
        // Runs before inner-frame pool seeds so full-card foreground extent centers (art + text box together)
        // take priority over partial sub-box contours (e.g. a text-box-only quad).
        const scale = Math.min(1, 320 / Math.max(W, H));
        const sw = Math.max(32, Math.round(W * scale));
        const sh = Math.max(32, Math.round(H * scale));
        const src = mat.data;
        const ch = typeof mat.channels === 'function' ? mat.channels() : 4;
        const rgbS = new Uint8Array(sw * sh * 3);
        const lumS = new Uint8Array(sw * sh);
        const sxRatio = W / sw, syRatio = H / sh;
        for (let y = 0; y < sh; y++) {
            const sy = Math.min(H - 1, Math.floor((y + 0.5) * syRatio));
            const srcRow = sy * W;
            const dstRow = y * sw;
            for (let x = 0; x < sw; x++) {
                const sx = Math.min(W - 1, Math.floor((x + 0.5) * sxRatio));
                const so = (srcRow + sx) * ch;
                const di = dstRow + x;
                const r = src[so], gr = src[so + 1], b = src[so + 2];
                rgbS[di * 3] = r; rgbS[di * 3 + 1] = gr; rgbS[di * 3 + 2] = b;
                lumS[di] = (0.299 * r + 0.587 * gr + 0.114 * b + 0.5) | 0;
            }
        }

        // Rasterize already-picked cards (grown by 1.04x) into mask
        const masked = new Uint8Array(sw * sh);
        for (const p of picked) {
            if (p.full) continue;
            const [pcx, pcy] = centroid(p.q);
            const q = p.q.map(([x, y]) => [(pcx + (x - pcx) * 1.04) * scale, (pcy + (y - pcy) * 1.04) * scale]);
            const ys = q.map((pt) => pt[1]);
            const y0 = Math.max(0, Math.ceil(Math.min(...ys)));
            const y1 = Math.min(sh - 1, Math.floor(Math.max(...ys)));
            for (let y = y0; y <= y1; y++) {
                let xl = Infinity, xr = -Infinity;
                for (let i = 0, j = 3; i < 4; j = i++) {
                    const [xi, yi] = q[i], [xj, yj] = q[j];
                    if ((yi > y) === (yj > y)) continue;
                    const x = xi + ((y - yi) * (xj - xi)) / (yj - yi);
                    if (x < xl) xl = x;
                    if (x > xr) xr = x;
                }
                if (xl > xr) continue;
                const a = Math.max(0, Math.ceil(xl)), b = Math.min(sw - 1, Math.floor(xr));
                masked.fill(1, y * sw + a, y * sw + b + 1);
            }
        }

        // Border median RGB + border noise level
        const rB = [], gB = [], bB = [];
        const bStep = Math.max(1, Math.floor((sw + sh) / 160));
        const pushB = (x, y) => { const o = (y * sw + x) * 3; rB.push(rgbS[o]); gB.push(rgbS[o + 1]); bB.push(rgbS[o + 2]); };
        for (let x = 0; x < sw; x += bStep) { pushB(x, 1); pushB(x, sh - 2); }
        for (let y = 0; y < sh; y += bStep) { pushB(1, y); pushB(sw - 2, y); }
        const nB = rB.length;
        const bgR = rB.slice().sort((a, b) => a - b)[nB >> 1] || 0;
        const bgG = gB.slice().sort((a, b) => a - b)[nB >> 1] || 0;
        const bgB = bB.slice().sort((a, b) => a - b)[nB >> 1] || 0;
        const bgChroma = Math.max(bgR, bgG, bgB) - Math.min(bgR, bgG, bgB);
        const bFg = new Uint8Array(nB);
        for (let i = 0; i < nB; i++) {
            const r = rB[i], gr = gB[i], b = bB[i];
            const dInf = Math.max(Math.abs(r - bgR), Math.abs(gr - bgG), Math.abs(b - bgB));
            const chr = Math.max(r, gr, b) - Math.min(r, gr, b);
            const exChr = chr > bgChroma ? chr - bgChroma : 0;
            bFg[i] = dInf > exChr ? dInf : exChr;
        }
        bFg.sort();
        const bgP90 = bFg[Math.floor(nB * 0.9)] || 0;
        const useColor = bgP90 <= 70;
        const colorThr = Math.max(24, Math.min(48, bgP90 * 1.15));

        const fg = new Uint8Array(sw * sh);
        for (let y = 1; y < sh - 1; y++) {
            const row = y * sw;
            for (let x = 1; x < sw - 1; x++) {
                const idx = row + x;
                if (masked[idx]) continue;
                let active = false;
                if (useColor) {
                    const o = idx * 3;
                    const r = rgbS[o], gr = rgbS[o + 1], b = rgbS[o + 2];
                    const dr = r > bgR ? r - bgR : bgR - r;
                    const dg = gr > bgG ? gr - bgG : bgG - gr;
                    const db = b > bgB ? b - bgB : bgB - b;
                    const dInf = dr > dg ? (dr > db ? dr : db) : (dg > db ? dg : db);
                    const mx = r > gr ? (r > b ? r : b) : (gr > b ? gr : b);
                    const mn = r < gr ? (r < b ? r : b) : (gr < b ? gr : b);
                    const exChr = mx - mn > bgChroma ? mx - mn - bgChroma : 0;
                    if ((dInf > exChr ? dInf : exChr) >= colorThr) active = true;
                }
                if (!active) {
                    const gx = Math.abs(lumS[idx + 1] - lumS[idx - 1]);
                    const gy = Math.abs(lumS[idx + sw] - lumS[idx - sw]);
                    if (gx + gy >= (useColor ? 36 : 44)) active = true;
                }
                if (active) fg[idx] = 1;
            }
        }

        // 2D integral images for O(1) window sums
        const iw = sw + 1;
        const iiFg = new Int32Array(iw * (sh + 1));
        const iiMask = new Int32Array(iw * (sh + 1));
        for (let y = 0; y < sh; y++) {
            let sF = 0, sM = 0;
            const rSrc = y * sw;
            const rPrev = y * iw;
            const rCur = (y + 1) * iw;
            for (let x = 0; x < sw; x++) {
                sF += fg[rSrc + x];
                sM += masked[rSrc + x];
                iiFg[rCur + x + 1] = iiFg[rPrev + x + 1] + sF;
                iiMask[rCur + x + 1] = iiMask[rPrev + x + 1] + sM;
            }
        }
        const rectSum = (ii, x0, y0, x1, y1) =>
            ii[y1 * iw + x1] - ii[y0 * iw + x1] - ii[y1 * iw + x0] + ii[y0 * iw + x0];

        const ca = Math.abs(Math.cos(medAng)), sa = Math.abs(Math.sin(medAng));
        const winW = Math.max(8, Math.min(sw - 2, Math.round((ca * medW + sa * medH) * scale)));
        const winH = Math.max(8, Math.min(sh - 2, Math.round((sa * medW + ca * medH) * scale)));
        const winArea = winW * winH;
        const stride = Math.max(2, Math.round(Math.min(winW, winH) * 0.08));
        const peaks = [];
        for (let y = 0; y + winH <= sh; y += stride) {
            for (let x = 0; x + winW <= sw; x += stride) {
                const mSum = rectSum(iiMask, x, y, x + winW, y + winH);
                if (mSum > winArea * 0.15) continue;
                const fSum = rectSum(iiFg, x, y, x + winW, y + winH);
                const frac = fSum / winArea;
                if (frac < 0.20) continue;
                peaks.push({ x: x + winW / 2, y: y + winH / 2, frac });
            }
        }
        peaks.sort((a, b) => b.frac - a.frac);
        const keptPeaks = [];
        const nmsR = 0.65 * Math.min(winW, winH);
        const maxPeaks = Math.min(Math.max(maxCards - picked.length + 4, 6), 10);
        for (const pk of peaks) {
            if (keptPeaks.length >= maxPeaks) break;
            if (keptPeaks.some((k) => Math.hypot(k.x - pk.x, k.y - pk.y) < nmsR)) continue;
            keptPeaks.push(pk);
        }

        // Refine each peak's center to the (p02 + p98)/2 foreground extent along card axes
        const exX = Math.cos(medAng), exY = Math.sin(medAng);
        const eyX = -Math.sin(medAng), eyY = Math.cos(medAng);
        const medWs = medW * scale, medHs = medH * scale;
        for (const pk of keptPeaks) {
            const rx0 = Math.max(0, Math.floor(pk.x - winW * 0.56));
            const ry0 = Math.max(0, Math.floor(pk.y - winH * 0.56));
            const rx1 = Math.min(sw, Math.ceil(pk.x + winW * 0.56));
            const ry1 = Math.min(sh, Math.ceil(pk.y + winH * 0.56));
            const us = [], vs = [];
            for (let y = ry0; y < ry1; y++) {
                const row = y * sw;
                for (let x = rx0; x < rx1; x++) {
                    if (!fg[row + x] || masked[row + x]) continue;
                    const dx = x - pk.x, dy = y - pk.y;
                    us.push(dx * exX + dy * exY);
                    vs.push(dx * eyX + dy * eyY);
                }
            }
            if (us.length < 16) continue;
            us.sort((a, b) => a - b);
            vs.sort((a, b) => a - b);
            const loI = Math.floor(us.length * 0.02);
            const hiI = Math.min(us.length - 1, Math.floor(us.length * 0.98));
            const uSpan = us[hiI] - us[loI];
            const vSpan = vs[hiI] - vs[loI];
            if (uSpan < 0.45 * medWs || vSpan < 0.45 * medHs) continue;
            const du = (us[loI] + us[hiI]) / 2;
            const dv = (vs[loI] + vs[hiI]) / 2;
            const cx = (pk.x + du * exX + dv * eyX) / scale;
            const cy = (pk.y + du * exY + dv * eyY) / scale;
            addSeed(cx, cy, medAng);
        }

        // Stage B: also resize unaccepted card-sized inner-frame quads from `pool` around their centroid
        for (const e of pool) {
            if (!e || e.full || e.res?.accepted) continue;
            const area = polyArea(e.q);
            if (area < 0.58 * medArea || area > 0.95 * medArea) continue;
            const ar = quadAspect(e.q);
            if (ar < 0.58 || ar > 0.85) continue;
            const ax = quadAxes(orientVariants(e.q)[0]);
            const ang = Math.abs(angDiff(ax.angle, medAng)) <= (20 * Math.PI) / 180 ? ax.angle : medAng;
            addSeed(ax.ctr[0], ax.ctr[1], ang);
        }
        ms.detect += now() - tDet0;
        if (!seeds.length) return 0;

        // Prepare primary probe quad per seed (clamped edgefit if available, else raw neighbor-scale seed)
        const probes = seeds.map((s) => {
            const qRef = clampedEdgefit(g, s.q, W, H, { search: 0.035, maxDrift: 0.06 });
            return { ...s, qRef, qTry: qRef || s.q };
        });

        // Batch native warp+hash across all primary probes when available
        const nh = globalThis.nspNativeHash;
        const wantRgb = !nh?.warpRgb200Only;
        let preMap = null;
        if (probes.length >= 2 && nh?.warpAndHashBatch) {
            const a = now();
            const qBuf = new Float64Array(probes.length * 8);
            for (let k = 0; k < probes.length; k++) {
                const v = orientVariants(probes[k].qTry)[0], o = k * 8;
                qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
            }
            const batch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, probes.length, true, wantRgb);
            ms.hash += now() - a;
            prewarmNatBatch(batch, ms);
            preMap = batch;
        }

        const evalOne = (q, preNat = null) => {
            const vars = orientVariants(q);
            const chosen = evalVariantSet(mat, vars, ms, preNat);
            if (!chosen.res?.best) return null;
            return {
                q,
                full: false,
                support: edgeSupport(g, q),
                baseVars: vars,
                quad: chosen.variants[chosen.res.best.cand],
                query: chosen.queries[chosen.res.best.cand],
                res: chosen.res,
                glare: chosen.glare,
                _rgb: chosen.rgb,
            };
        };

        let added = 0;
        for (let i = 0; i < probes.length && picked.length < maxCards; i++) {
            const pr = probes[i];
            if (picked.some((p) => overlaps(p.q, pr.qTry))) continue;
            let best = evalOne(pr.qTry, preMap ? preMap[i] || null : null);
            if ((!best || !best.res.accepted) && pr.qRef && cornerDrift(pr.qRef, pr.q) > 0.008) {
                const hitRaw = evalOne(pr.q);
                if (hitRaw && (!best || (hitRaw.res.accepted && !best.res.accepted) || hitRaw.res.best.d < best.res.best.d)) {
                    best = hitRaw;
                }
            }
            // Only try small cardinal nudges if the candidate already resembles a real catalog card
            // (skips face-down card backs, coins, dice, and background clutter where d > 12.2).
            if (best && !best.res.accepted && best.res.best.d <= 12.2) {
                const stepX = 0.03 * medW, stepY = 0.03 * medH;
                for (const [dx, dy] of [[stepX, 0], [-stepX, 0], [0, stepY], [0, -stepY]]) {
                    const qs = pr.q.map(([x, y]) => [x + dx, y + dy]);
                    const hn = evalOne(qs);
                    if (hn && ((hn.res.accepted && !best.res.accepted) || (hn.res.accepted === best.res.accepted && hn.res.best.d < best.res.best.d))) {
                        best = hn;
                        if (best.res.accepted) break;
                    }
                }
            }
            if (best?.res?.accepted && !picked.some((p) => overlaps(p.q, best.q))) {
                picked.push(best);
                added++;
            }
        }
        return added;
    }

    // Tier 2 Phase-0: Zero-OpenCV full-frame fast path for clean portrait full-frame cards.
    // Runs before creating any cv.Mat or calling detectCandidates. Exits early ONLY on a tight,
    // unambiguous match (d <= 8.0, gap >= 3.5) with no bright tray lip on the card edges.
    // A 3x3 binder page or 6-card flatbed misses in ~2 ms and falls straight through to normal detection.
    function tryPhase0(img, { maxCards = 9 } = {}) {
        if (!pack || !img?.data) return null;
        const W = img.width | 0, H = img.height | 0;
        if (W < 64 || H < 64 || W > H) return null;
        const aspect = W / H;
        if (aspect < FULL_ASPECT[0] || aspect > FULL_ASPECT[1]) return null;
        if (rgbaInteriorContrast(img.data, W, H) < 4) return null;
        const t0 = now();
        const ms = { detect: 0, hash: 0, match: 0, total: 0 };
        const a = now();
        const { queries, glare, grayOnly } = bh1PairFromRgba(img.data, W, H);
        const b = now();
        const res = matchFrames(pack, [queries], { glare, allow, grayOnly, noWiden: true });
        ms.hash = b - a;
        ms.match = now() - b;
        if (!res?.accepted || !res.best || res.best.d > 8.0 || res.gap < 3.5) return null;
        if (String(pack?.game || '') === 'tcgp:1' && isMtgArtRef(pack, res.best.i)) return null;
        const rot180 = res.best.cand === 1;
        const thumb = resizeRgba200(img.data, W, H, rot180);
        if (quadTrayBrightSidesFromBuf(thumb.data, 200, 280, 110, 4).length > 0) {
            return null;
        }
        const fullQ = [[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]];
        const winQuad = rot180 ? roll(fullQ, 2) : fullQ;
        const winQuery = queries[res.best.cand];
        ms.total = now() - t0;
        return {
            w: W,
            h: H,
            quads: 1,
            rounds: 1,
            phase0: true,
            cards: [{
                quad: winQuad,
                full: true,
                thumb,
                result: {
                    accepted: res.accepted,
                    gap: res.gap,
                    confidence: res.confidence,
                    hint: res.hint,
                    glare,
                    query: winQuery ? { lo: winQuery.lo.slice(), hi: winQuery.hi.slice() } : null,
                    best: {
                        i: res.best.i,
                        d: res.best.d,
                        match_pct: res.best.match_pct,
                        confidence: res.best.confidence,
                        siblings: res.best.siblings,
                        printing: { state: res.best.printing?.state || 'single' },
                    },
                    top: res.top.map((t) => ({
                        ...t,
                        confidence: t.i === res.best.i ? res.confidence : (t.confidence ?? rivalConfidence(res.confidence, res.best.d, t.d)),
                    })),
                },
            }],
            ms,
        };
    }

    function scan(img, { maxCards = 9, recrop = true, skipPhase0 = false } = {}) {
        const t0 = now();
        const ms = { detect: 0, hash: 0, match: 0, total: 0 };
        const W = img.width, H = img.height;
        const out = { w: W, h: H, quads: 0, rounds: 0, cards: [], ms };
        if (!pack) return out;
        if (!skipPhase0) {
            const p0 = tryPhase0(img, { maxCards });
            if (p0) return p0;
        }
        if (rgbaInteriorContrast(img.data, W, H, 0.02) < 4) {
            ms.total = now() - t0;
            return out;
        }
        const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
        const nh = typeof globalThis !== 'undefined' ? globalThis.nspNativeHash : null;
        const useNativeMat = Boolean(ncv?.detectRaw && ncv?.toGray && nh?.warpAndHash);
        const makeLiteMat = (buf, w, h, owned = false) => {
            const self = {
                data: buf,
                cols: w,
                rows: h,
                channels: () => 4,
                delete() {},
                clone() { return owned ? self : makeLiteMat(new Uint8Array(buf), w, h, true); },
                roi(rect) {
                    const rw = rect.width | 0, rh = rect.height | 0, rx = rect.x | 0, ry = rect.y | 0;
                    const sub = new Uint8Array(rw * rh * 4);
                    for (let row = 0; row < rh; row++) {
                        const s = ((ry + row) * w + rx) * 4;
                        sub.set(buf.subarray(s, s + rw * 4), row * rw * 4);
                    }
                    return makeLiteMat(sub, rw, rh, true);
                },
            };
            return self;
        };
        const mat = useNativeMat ? makeLiteMat(img.data, W, H) : new cv.Mat(H, W, cv.CV_8UC4);
        let work = null;
        let gm = null;
        try {
            const multi = maxCards > 1;
            let g = null;
            if (useNativeMat) {
                const gData = ncv.toGray(img.data, W, H, 4);
                g = { data: gData, w: W, h: H };
            } else {
                mat.data.set(img.data);
                gm = new cv.Mat();
                cv.cvtColor(mat, gm, cv.COLOR_RGBA2GRAY);
                g = multi ? grayImage(gm) : null;
            }
            const det0 = detectQuads(mat, ms, { multi, lsd: 'auto', grayMat: useNativeMat ? g : gm, maxCards });
            const quads = det0.quads;
            const aspect = Math.min(W, H) / Math.max(W, H);
            if (aspect >= FULL_ASPECT[0] && aspect <= FULL_ASPECT[1]) {
                const fullQ = [[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]];
                if (interiorContrast(g || grayImage(gm), fullQ) >= 4) {
                    quads.push({ q: fullQ, full: true, support: 0 });
                }
            }
            out.quads = quads.length;
            out.rounds = 1;

            const picked = [];
            const pool = [];
            const take = (entries, ok) => {
                let added = 0;
                for (const e of entries) {
                    if (picked.length >= maxCards) break;
                    // Never let an unaccepted outer-page or full-frame placeholder block newly accepted cards
                    // discovered by deferred LSD or paint-out rounds.
                    if (e.res.accepted && picked.length === 1 && !picked[0].res.accepted) {
                        picked.length = 0;
                    }
                    if (picked.length && !ok(e)) continue;
                    if (e.full && picked.length) continue;
                    if (picked.some((p) => p.full || overlaps(p.q, e.q))) continue;
                    picked.push(e);
                    added++;
                }
                return added;
            };
            const accepted = (e) => e.res.accepted;
            let matched = matchQuads(mat, quads, ms, { weakCut: maxCards === 1 ? 8.0 : 9.5, multi, gray: g });
            const finalizeMatched = () => {
                if (maxCards === 1) matched = preferOuterQuad(matched, W, H);
                // An accepted inner contour can overlap the full frame closely enough that matchQuads
                // skips it. A One Piece Dash Pack / Deck Set winner that only looks borderless because
                // the border was clipped still needs that full frame hashed.
                const hasFull = matched.some((e) => e.full);
                if (maxCards === 1 && String(pack?.game || '') === 'tcgp:68' && matched[0] && !matched[0].full && !hasFull && (pack.flags || pack.refs)) {
                    const area = polyArea(matched[0].q);
                    const frame = W * H;
                    if (area >= 0.78 * frame && area <= 0.96 * frame && isOpBorderAlt(pack, matched[0].res.best.i)) {
                        const fullHit = matchQuads(mat, [{ q: [[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]], full: true, support: 0 }], ms, { sideways: false })[0];
                        if (fullHit) matched.push(fullHit);
                    }
                }
                matched = preferFullBorder(matched, W, H, pack);
                const f = matched.filter((e) => e.res.accepted || e.res.best.match_pct >= NOISE_PCT);
                // The outer card can sit under the noise floor while the text box inside it does not.
                // Keep it in front so the recrop sees the whole card, not the box.
                if (matched[0] && f.length && f[0] !== matched[0]) f.unshift(matched[0]);
                return f;
            };
            let first = finalizeMatched();
            pool.push(...first);
            take(first, accepted);

            // Deferred LSD fallback for single-card mode: run LSD only when contour quads did not
            // yield a strong accept or strong high-confidence review (d <= 8.5, conf >= 80).
            const strongContour = (picked[0]?.res?.best?.d ?? Infinity) <= 8.5 && (picked[0]?.res?.confidence ?? 0) >= 80;
            if (!multi && det0.withLSD && !strongContour && (!picked.some(accepted) || (picked[0]?.res?.best?.d ?? Infinity) > 10.5)) {
                const lsdAll = det0.withLSD();
                const fresh = lsdAll.filter((c) => !quads.some((o) => !o.full && cornerDrift(c.q, o.q) <= 0.01));
                if (fresh.length) {
                    quads.push(...fresh);
                    out.quads += fresh.length;
                    const extra = matchQuads(mat, fresh, ms, { weakCut: 8.0, multi: false, gray: g });
                    if (extra.length) {
                        matched = matched.concat(extra);
                        matched.sort((x, y) => (y.res.accepted - x.res.accepted) || x.res.best.d - y.res.best.d);
                        first = finalizeMatched();
                        pool.length = 0;
                        pool.push(...first);
                        picked.length = 0;
                        take(first, accepted);
                    }
                }
            }

            // Inner-cropped warp recovery: when the detector locked onto a bright inner card frame
            // (cutting off the black border & footer) and landed at d >= 8.5 or on an Art Series card,
            // retry bh1 with a 5-7% outward-expanded quad BEFORE running full-frame oneOff/horiz/pad
            // sweeps (a 3-probe single-orientation check here rescues inner-cropped desk cards immediately
            // instead of wasting 15+ full-frame probes).
            const isMtgPack = String(pack?.game || '') === 'tcgp:1';
            const isArtLead = (entry) => {
                if (!isMtgPack || !entry?.res?.best) return false;
                return isMtgArtRef(pack, entry.res.best.i);
            };
            let ranInnerExpand = false;
            const tryInnerExpand = () => {
                if (!isMtgPack || !picked[0]?.res?.best || picked[0].full) return false;
                const cur = picked[0];
                const curArt = isArtLead(cur);
                if (!(cur.res.best.d >= 8.5 || curArt)) return false;
                if (!cur._rgb) cur._rgb = ensureRgb200(mat, cur.quad, null);
                if (!isInnerCroppedQuad(mat, cur.quad, cur._rgb)) return false;
                ranInnerExpand = true;
                let bestExp = null;
                for (const [fl, fr, ft, fb] of [
                    [0.055, 0.055, 0.055, 0.055],
                    [0.07, 0.07, 0.07, 0.07],
                    [0.06, 0.06, 0.045, 0.095],
                ]) {
                    const eq = expandQuadOutward(cur.quad, fl, fr, ft, fb, W, H);
                    if (polyArea(eq) <= polyArea(cur.quad) * 1.04) continue;
                    // cur.quad is already oriented right-side-up; outward border expansion cannot flip 180°.
                    const chosen = evalVariantSet(mat, [eq], ms);
                    if (!chosen.res?.best) continue;
                    const cand = {
                        q: eq,
                        full: false,
                        support: cur.support,
                        baseVars: [eq, roll(eq, 2)],
                        quad: chosen.variants[chosen.res.best.cand],
                        query: chosen.queries[chosen.res.best.cand],
                        res: chosen.res,
                        glare: chosen.glare,
                        _rgb: chosen.rgb,
                    };
                    const candArt = isArtLead(cand);
                    const better = (cand.res.accepted && cand.res.best.d < cur.res.best.d - 0.5)
                        || (curArt && !candArt && cand.res.accepted && cand.res.best.d <= cur.res.best.d + 0.5);
                    if (better && (!bestExp || cand.res.best.d < bestExp.res.best.d)) bestExp = cand;
                }
                if (bestExp) {
                    picked[0] = bestExp;
                    return true;
                }
                return false;
            };
            if (maxCards === 1 && tryInnerExpand() && !first.some(accepted) && picked[0]?.res?.accepted) {
                first.unshift(picked[0]);
            }

            // One card photo, nothing accepted: a scanner that clips one end and leaves the other long
            // misses the frame the hash was built on. Fixed trims on the larger margin side (then the
            // opposite side when an inner art/glare quad misled the margin check), each matched on its
            // own so one accepted trim cannot shadow a closer trim on the other side, kept only when
            // one accepts with a better distance than the quad we already have.
            // Still nothing: the scan may be cut inside the card edge, so grow the full frame instead. Each pad
            // is matched alone so the smaller one cannot shadow the other.
            const hasAcc = picked.some(accepted) || first.some(accepted);
            const fullHitEntry = matched.find((e) => e.full);
            const fullDeskMiss = Boolean(
                fullHitEntry && !fullHitEntry.res.accepted && (fullHitEntry.res.best?.d ?? Infinity) >= 13.0
                && picked[0] && !picked[0].full && polyArea(picked[0].q) < 0.78 * W * H
            );
            const weakAccept = hasAcc && (picked[0]?.res?.best?.d ?? Infinity) > 11.5 && (picked[0]?.res?.gap ?? 0) < 3.0;
            const partialAccept = hasAcc && picked[0] && !picked[0].full && (picked[0].res?.best?.d ?? 0) > 9.5 && !fullDeskMiss;
            const bedFullAccept = maxCards === 1 && hasAcc && picked[0]?.full && (picked[0].res?.best?.d ?? 0) > 8.0 && uniformBrightBed(mat);
            if (maxCards === 1 && (!hasAcc || weakAccept || partialAccept || bedFullAccept)) {
                const evalIndependentList = (list) => {
                    if (!list.length) return [];
                    const nh = globalThis.nspNativeHash;
                    const wantRgb = !nh?.warpRgb200Only;
                    let pre = null;
                    if (list.length >= 2 && nh?.warpAndHashBatch) {
                        const batchIdx = [];
                        const batchQuads = [];
                        for (let i = 0; i < list.length; i++) {
                            const { q, portraitForce } = list[i];
                            const vars = portraitForce ? [q, roll(q, 2)] : orientVariants(q);
                            if (vars.length === 2 && isRot180Pair(vars[0], vars[1])) {
                                batchIdx.push(i);
                                batchQuads.push(vars[0]);
                            }
                        }
                        if (batchQuads.length >= 2) {
                            const a = now();
                            const qBuf = new Float64Array(batchQuads.length * 8);
                            for (let k = 0; k < batchQuads.length; k++) {
                                const v = batchQuads[k], o = k * 8;
                                qBuf[o] = v[0][0]; qBuf[o + 1] = v[0][1];
                                qBuf[o + 2] = v[1][0]; qBuf[o + 3] = v[1][1];
                                qBuf[o + 4] = v[2][0]; qBuf[o + 5] = v[2][1];
                                qBuf[o + 6] = v[3][0]; qBuf[o + 7] = v[3][1];
                            }
                            const batch = nh.warpAndHashBatch(mat.data, mat.cols, mat.rows, mat.channels(), qBuf, batchQuads.length, true, wantRgb);
                            ms.hash += now() - a;
                            prewarmNatBatch(batch, ms);
                            pre = new Map();
                            for (let k = 0; k < batchIdx.length; k++) {
                                if (batch[k]) pre.set(batchIdx[k], batch[k]);
                            }
                        }
                    }
                    const out = [];
                    for (let i = 0; i < list.length; i++) {
                        const { q, full, support, portraitForce } = list[i];
                        const baseVars = portraitForce ? [q, roll(q, 2)] : orientVariants(q);
                        const chosen = evalVariantSet(mat, baseVars, ms, pre ? pre.get(i) || null : null);
                        if (!chosen.res.best) continue;
                        out.push({ q, full, support, baseVars, quad: chosen.variants[chosen.res.best.cand], query: chosen.queries[chosen.res.best.cand], res: chosen.res, glare: chosen.glare, _rgb: chosen.rgb });
                    }
                    return out;
                };
                const bestOf = (list) => {
                    let best = null;
                    for (const hit of evalIndependentList(list)) {
                        if (accepted(hit) && (!best || hit.res.best.d < best.res.best.d)) {
                            best = hit;
                            if (best.res.best.d <= 7.0) break;
                        }
                    }
                    return best;
                };
                const cur = picked[0];
                // When we already have a reviewable same-art or strong-confidence candidate (conf >= 80, d <= 8.5),
                // only try vertical trims, not horizontal/pad sweeps.
                const strongReview = !hasAcc && (first[0]?.res?.best?.d ?? Infinity) <= 8.5 && (first[0]?.res?.confidence ?? 0) >= 80;
                const padList = ((!hasAcc || weakAccept) && !strongReview && !bedFullAccept) ? padQuadsAspectAware(W, H) : [];
                const evalPads = () => {
                    if (!padList.length) return null;
                    let bestAcc = null;
                    const failedHits = !hasAcc ? [] : null;
                    for (const hit of evalIndependentList(padList)) {
                        if (hit.res.accepted) {
                            if (!bestAcc || hit.res.best.d < bestAcc.res.best.d) bestAcc = hit;
                        } else if (failedHits) {
                            failedHits.push(hit);
                        }
                    }
                    if (bestAcc) return bestAcc;
                    if (!hasAcc && failedHits?.length && isMonochromeMat(mat)) {
                        let bestMono = null;
                        for (const hit of failedHits) {
                            if (hit.res.gap >= 1.0 && hit.res.best.d <= (cur?.res?.best?.d ?? Infinity) - 2.5
                                && (!bestMono || hit.res.best.d < bestMono.res.best.d)) {
                                bestMono = hit;
                            }
                        }
                        return bestMono;
                    }
                    return null;
                };
                let alt = null;
                if (weakAccept || bedFullAccept) {
                    const oneOff = bestOf(oneOffQuads(W, H, matched));
                    const horiz = !strongReview ? bestOf(oneOffHorizontalQuads(W, H, matched)) : null;
                    const pads = evalPads();
                    const extended = weakAccept ? bestOf(landscapePortraitQuads(cur?.q)) : null;
                    const innerMatched = bedFullAccept
                        ? matched.filter((e) => !e.full && e.res?.accepted && polyArea(e.q) >= 0.52 * W * H && polyArea(e.q) <= 0.88 * W * H).sort((a, b) => a.res.best.d - b.res.best.d)[0] || null
                        : null;
                    for (const hit of [innerMatched, oneOff, horiz, pads, extended]) {
                        if (hit && (!alt || hit.res.best.d < alt.res.best.d)) alt = hit;
                    }
                } else {
                    alt = bestOf(oneOffQuads(W, H, matched));
                    if (!alt && !strongReview) {
                        const horizList = oneOffHorizontalQuads(W, H, matched);
                        if (horizList.length && padList.length) {
                            // Fuse horiz + pads into ONE warpAndHashBatch + ONE topByGrayBatch stream of pack.grayTiles
                            // while preserving exact horiz-before-pads precedence.
                            const combined = horizList.concat(padList);
                            const horizQs = new Set(horizList.map((x) => x.q));
                            const hits = evalIndependentList(combined);
                            let bestH = null;
                            for (const hit of hits) {
                                if (!horizQs.has(hit.q)) continue;
                                if (accepted(hit) && (!bestH || hit.res.best.d < bestH.res.best.d)) {
                                    bestH = hit;
                                    if (bestH.res.best.d <= 7.0) break;
                                }
                            }
                            if (bestH) {
                                alt = bestH;
                            } else {
                                let bestAcc = null;
                                const failedHits = !hasAcc ? [] : null;
                                for (const hit of hits) {
                                    if (horizQs.has(hit.q)) continue;
                                    if (hit.res.accepted) {
                                        if (!bestAcc || hit.res.best.d < bestAcc.res.best.d) bestAcc = hit;
                                    } else if (failedHits) {
                                        failedHits.push(hit);
                                    }
                                }
                                if (bestAcc) {
                                    alt = bestAcc;
                                } else if (!hasAcc && failedHits?.length && isMonochromeMat(mat)) {
                                    let bestMono = null;
                                    for (const hit of failedHits) {
                                        if (hit.res.gap >= 1.0 && hit.res.best.d <= (cur?.res?.best?.d ?? Infinity) - 2.5
                                            && (!bestMono || hit.res.best.d < bestMono.res.best.d)) {
                                            bestMono = hit;
                                        }
                                    }
                                    alt = bestMono;
                                }
                            }
                        } else {
                            if (horizList.length) alt = bestOf(horizList);
                            if (!alt) alt = evalPads();
                        }
                    }
                }
                const sameFull = alt && cur && alt.full && !cur.full && alt.res.best.i === cur.res.best.i;
                const margin = bedFullAccept ? 0.8 : (cur?.res.accepted && !sameFull ? 2.0 : 0);
                if (alt && (!bedFullAccept || !alt.full) && (!cur || alt.res.best.d < cur.res.best.d - margin)) {
                    picked.length = 0;
                    picked.push(alt);
                }
            }
            // Webcam tray scans with a dark-bordered card whose detected quad (or 600x840 full-frame
            // rescan) latched onto the bright tray lip on 1 or 2 edges: trim those bright edges inward
            // to recover the card border. Probe single orientation (cur.quad is already oriented) and
            // skip unhelpful sides early after testing f=0.03.
            if (maxCards === 1 && picked[0]?.res?.accepted && polyArea(picked[0].quad) >= 0.52 * W * H) {
                const cur = picked[0];
                const curD = cur.res.best.d;
                if (!cur._rgb) cur._rgb = ensureRgb200(mat, cur.quad, null);
                const brightSides = quadTrayBrightSides(mat, cur.quad, cur.full ? 110 : 75, cur._rgb);
                if (brightSides.length) {
                    let bestTrim = null;
                    const evalTrim = (tq) => {
                        if (polyArea(tq) < 0.50 * W * H) return null;
                        const chosen = evalVariantSet(mat, [tq], ms);
                        if (!chosen.res?.best) return null;
                        if (chosen.res.accepted && (!bestTrim || chosen.res.best.d < bestTrim.res.best.d)) {
                            bestTrim = {
                                q: tq,
                                full: false,
                                support: cur.support,
                                baseVars: [tq, roll(tq, 2)],
                                quad: chosen.variants[chosen.res.best.cand],
                                query: chosen.queries[chosen.res.best.cand],
                                res: chosen.res,
                                glare: chosen.glare,
                                _rgb: chosen.rgb,
                            };
                        }
                        return chosen.res;
                    };
                    const improvedSides = [];
                    for (const side of brightSides) {
                        const r3 = evalTrim(trimQuadSide(cur.quad, side, 0.03));
                        const d3 = r3?.best?.d ?? Infinity;
                        if (!(r3?.accepted && d3 < curD + 0.25)) continue;
                        if (d3 < curD) improvedSides.push(side);
                        const r5 = evalTrim(trimQuadSide(cur.quad, side, 0.05));
                        const d5 = r5?.best?.d ?? Infinity;
                        if (r5?.accepted && d5 < curD && !improvedSides.includes(side)) improvedSides.push(side);
                        if (d5 < d3) {
                            evalTrim(trimQuadSide(cur.quad, side, 0.04));
                            evalTrim(trimQuadSide(cur.quad, side, 0.06));
                        } else {
                            evalTrim(trimQuadSide(cur.quad, side, 0.02));
                            evalTrim(trimQuadSide(cur.quad, side, 0.04));
                        }
                    }
                    if (brightSides.length === 2 && improvedSides.length === 2) {
                        for (const f of [0.03, 0.05]) {
                            evalTrim(trimQuadSide(trimQuadSide(cur.quad, brightSides[0], f), brightSides[1], f));
                        }
                    }
                    if (bestTrim && bestTrim.res.best.d < curD - 0.5) {
                        picked[0] = bestTrim;
                    }
                }
            }
            // Inner-cropped warp recovery fallback (multi-card or if picked[0] changed) + Art Card guard.
            if (isMtgPack && picked[0]?.res?.best) {
                if (!ranInnerExpand) tryInnerExpand();
                if (isArtLead(picked[0]) && picked[0].res.accepted && picked[0].res.best.d >= 8.5) {
                    if (!picked[0]._rgb) picked[0]._rgb = ensureRgb200(mat, picked[0].quad, null);
                    if (isInnerCroppedQuad(mat, picked[0].quad, picked[0]._rgb)) {
                        picked[0] = { ...picked[0], res: { ...picked[0].res, accepted: false, hint: 'retry' } };
                    }
                }
            }

            // Spatial lattice fast path: when >= 3 Pass 1 accepted cards form a regular 2D perspective grid
            // (binder pages, flatbeds, table grids), predict every missing/distorted slot directly and skip
            // redundant paint-out rounds and bilinear grid fallback.
            const hasLargeSingleAccept0 = () => picked.some((p) => p.res.accepted && (p.full || polyArea(p.q) >= 0.30 * W * H));
            let latticeResolved = false;
            const tryLattice = () => {
                if (!multi || !g || maxCards < 4 || hasLargeSingleAccept0()) return false;
                const accList = picked.filter((p) => p.res.accepted && !p.full);
                if (accList.length < 3) return false;
                let latRes = scanLattice(mat, g, W, H, accList, maxCards, ms);
                let latAcc = latRes ? latRes.cards.filter(accepted).length : 0;
                let fromSplit = false;
                // Two-page open binder fallback: when a single homography fails across a center spine gap or
                // leaves >= 3 non-blank slots unaccepted on a large spread, try fitting each page independently.
                if (maxCards >= 12 && accList.length >= 6 && (!latRes || latAcc < Math.max(accList.length, latRes.nonBlankSlots - 2))) {
                    const splitRes = scanSplitLattice(mat, g, W, H, accList, maxCards, ms);
                    const splitAcc = splitRes ? splitRes.cards.filter(accepted).length : 0;
                    if (splitRes && (splitAcc > latAcc || (splitAcc === latAcc && splitRes.cards.length > (latRes?.cards.length || 0)))) {
                        latRes = splitRes;
                        latAcc = splitAcc;
                        fromSplit = true;
                    }
                }
                if (!latRes || !latRes.cards.length) return false;
                if (latAcc >= accList.length) {
                    const extras = accList.filter((p) => !latRes.cards.some((c) => overlaps(c.q, p.q)));
                    picked.length = 0;
                    picked.push(...latRes.cards);
                    for (const ex of extras) {
                        if (picked.length >= maxCards) break;
                        picked.push(ex);
                    }
                    // If split-binder only solved one half so far, allow paint-out to discover anchors on the other half
                    if (!fromSplit || latRes.bothHalves) {
                        latticeResolved = true;
                        return true;
                    }
                }
                return false;
            };
            tryLattice();

            // Multi-card deferred LSD: if contour-only Pass 1 did not already resolve the page via lattice
            // and more cards may still exist, add LSD quads before paint-out / grid fallback.
            if (multi && !latticeResolved && det0.withLSD && picked.length < maxCards && !hasLargeSingleAccept0()) {
                const lsdAll = det0.withLSD();
                const fresh = lsdAll.filter((c) => !quads.some((o) => !o.full && cornerDrift(c.q, o.q) <= 0.01));
                if (fresh.length) {
                    quads.push(...fresh);
                    out.quads += fresh.length;
                    const extra = matchQuads(mat, fresh, ms, { weakCut: 9.5, multi: true, gray: g });
                    pool.push(...extra);
                    if (take(extra, accepted) > 0) tryLattice();
                }
            }

            // Several cards: detection keeps only the strongest contours per source, so on a busy page some cards
            // are missed. Paint found cards out and look again until nothing new. In multi-card mode also mask
            // solid card-sized unaccepted quads already in `pool` so one ambiguous/reprint card cannot stall discovery.
            const maxRounds = multi ? Math.max(MAX_ROUNDS, maxCards > 9 ? 12 : 7) : MAX_ROUNDS;
            const paintScale = multi ? 1.015 : 1.04;
            const maskedQuads = [];
            const addMaskQuads = (entries) => {
                let added = 0;
                for (const e of entries) {
                    if (e.full) continue;
                    const okMask = e.res.accepted
                        || (multi && e.support >= SOLID && polyArea(e.q) <= 0.30 * W * H && e.res.best.match_pct >= WEAK_PCT);
                    if (!okMask) continue;
                    if (maskedQuads.some((m) => overlaps(m, e.q))) continue;
                    maskedQuads.push(e.q);
                    added++;
                }
                return added;
            };
            if (!latticeResolved) {
                addMaskQuads(picked);
                if (multi) addMaskQuads(pool);
            }
            let dryRounds = 0;
            const hasHugeSingleAccept = () => picked.some((p) => p.res.accepted && (p.full || polyArea(p.q) >= 0.45 * W * H));
            while (!latticeResolved
                && !hasHugeSingleAccept()
                && picked.length < maxCards
                && (picked.some((p) => p.res.accepted && !p.full) || (multi && maskedQuads.length > 0))
                && out.rounds < maxRounds
                && (roomForMore(picked, W, H) || (multi && roomForMore(maskedQuads.map((q) => ({ q })), W, H)))) {
                work ||= cloneMat(mat);
                paintOut(work, maskedQuads, paintScale);
                const detMore = detectQuads(work, ms, { multi, lsd: 'auto', maxCards });
                let more = detMore.quads.filter((c) => !maskedQuads.some((m) => overlaps(m, c.q)));
                out.rounds++;
                out.quads += more.length;
                let found = more.length ? matchQuads(mat, more, ms, { multi, gray: g }) : [];
                pool.push(...found);
                let gotAcc = take(found, accepted);
                let gotMask = addMaskQuads(found);
                if (gotAcc === 0 && detMore.withLSD) {
                    const lsdMore = detMore.withLSD().filter((c) =>
                        !maskedQuads.some((m) => overlaps(m, c.q))
                        && !more.some((o) => cornerDrift(c.q, o.q) <= 0.01)
                    );
                    if (lsdMore.length) {
                        out.quads += lsdMore.length;
                        const foundL = matchQuads(mat, lsdMore, ms, { multi, gray: g });
                        pool.push(...foundL);
                        gotAcc += take(foundL, accepted);
                        gotMask += addMaskQuads(foundL);
                    }
                }
                if (!more.length && gotAcc === 0 && gotMask === 0) break;
                if (gotAcc > 0) {
                    dryRounds = 0;
                    if (tryLattice()) break;
                } else {
                    dryRounds++;
                    if (!multi || gotMask === 0 || dryRounds >= 2) break;
                }
            }
            // Tightly-packed binder pages (2x2 through 4x5/5x4) often merge into an outer page contour or
            // miss remaining pockets: whenever multi-card scanning still has room and slots left (without a large
            // single-card accept), probe a grid and merge any newly found or better-refined cards.
            const hasLargeSingleAccept = hasLargeSingleAccept0();
            const accSoFar = picked.filter(accepted).length;
            if (!latticeResolved && maxCards >= 4 && !hasLargeSingleAccept && picked.length < maxCards
                && (accSoFar < 2 || roomForMore(picked, W, H))) {
                const gridHits = scanGridFallback(mat, W, H, quads, maxCards, ms, picked, g);
                if (gridHits.length >= 2) {
                    const merged = picked.filter((p) => p.res.accepted && !p.full);
                    for (const gHit of gridHits) {
                        if (merged.length >= maxCards) break;
                        const oi = merged.findIndex((p) => overlaps(p.q, gHit.q));
                        if (oi >= 0) {
                            if (gHit.res.accepted && gHit.res.best.d < merged[oi].res.best.d) merged[oi] = gHit;
                            continue;
                        }
                        merged.push(gHit);
                    }
                    const mergedAcc = merged.filter(accepted).length;
                    if (mergedAcc > accSoFar || merged.length > picked.length || (accSoFar === 0 && merged.length >= 2)) {
                        picked.length = 0;
                        picked.push(...merged);
                        out.rounds++;
                    }
                }
            }
            // Neighbor-scale unexplained-blob recovery: when >= 2 accepted cards establish card size and
            // room remains (e.g. a staggered spread with a dark-bordered card on a black playmat), probe
            // unexplained foreground/inner-frame blobs at the neighbor card scale and accept only true matches.
            if (multi && !latticeResolved && !hasLargeSingleAccept && picked.length < maxCards
                && picked.filter(accepted).length >= 2 && roomForMore(picked, W, H)) {
                if (recoverUnexplainedBlobs(mat, g, W, H, picked, pool, maxCards, ms) > 0) {
                    out.rounds++;
                }
            }
            // On a page that clearly holds several cards, a solid card-shaped quad whose match is merely ambiguous
            // (same-art reprints, worn card) is still a card: report it as low confidence rather than drop it.
            if (!latticeResolved && picked.filter(accepted).length >= 2) {
                take(pool.slice().sort((x, y) => x.res.best.d - y.res.best.d), (e) =>
                    e.support >= SOLID && e.res.best.match_pct >= WEAK_PCT && (!g || interiorContrast(g, clockwise(e.q)) >= 8)
                );
            }
            out.cards = readingOrder(picked).map((e) => ({
                quad: e.quad,
                full: e.full,
                thumb: thumbOf(mat, e.quad, e._rgb),
                result: {
                    accepted: e.res.accepted,
                    gap: e.res.gap,
                    confidence: e.res.confidence,
                    hint: e.res.hint,
                    glare: e.glare,
                    query: e.query ? { lo: e.query.lo.slice(), hi: e.query.hi.slice() } : null,
                    best: {
                        i: e.res.best.i,
                        d: e.res.best.d,
                        match_pct: e.res.best.match_pct,
                        confidence: e.res.best.confidence,
                        siblings: e.res.best.siblings,
                        printing: { state: e.res.best.printing?.state || 'single' },
                    },
                    top: e.res.top.map((t) => ({
                        ...t,
                        confidence: t.i === e.res.best.i ? e.res.confidence : (t.confidence ?? rivalConfidence(e.res.confidence, e.res.best.d, t.d)),
                    })),
                },
            }));
            // When a single-card image yielded no card above NOISE_PCT (e.g. blank/wrong-game scan),
            // attach the best raw unaccepted full/detected quad on `out.fallbackCard` so refineWithOcr
            // does not have to re-warp and re-match the full image a second time.
            if (maxCards === 1 && !out.cards.length && matched.length) {
                const fb = matched[0];
                out.fallbackCard = {
                    quad: fb.quad,
                    full: fb.full,
                    result: {
                        accepted: false,
                        gap: fb.res.gap,
                        confidence: fb.res.confidence,
                        query: fb.query ? { lo: fb.query.lo.slice(), hi: fb.query.hi.slice() } : null,
                        best: {
                            i: fb.res.best.i,
                            d: fb.res.best.d,
                            match_pct: fb.res.best.match_pct,
                            confidence: fb.res.best.confidence,
                            siblings: fb.res.best.siblings,
                            printing: { state: 'single' },
                        },
                        top: fb.res.top,
                    },
                };
            }
        } finally {
            mat.delete();
            gm?.delete();
            work?.delete();
        }
        // One card, unaccepted on a detected quad and under the noise confidence, so it would be "No card found"
        // (e.g. the card's inner frame on a mat that matches its black border): rescan the quad's box as its own
        // upload so the full frame, trims and pads apply. A reviewable read is left alone: a lower d on the crop
        // can flip same-art printings (Weakness Unlimited -> Revised). Review only: the crop's card never accepts
        // and never gains confidence, so only the collector-number OCR can lift it.
        const c0 = out.cards[0];
        if (recrop && maxCards === 1 && c0 && !c0.result.accepted && !c0.full && (c0.result.confidence ?? 0) < NOISE_CONF) {
            const box = boxCrop(img, c0.quad);
            const sub = box && scan(box.img, { maxCards: 1, recrop: false });
            const c = sub?.cards[0];
            if (c && c.result.best.d < c0.result.best.d) out.cards[0] = reviewOnly(c, box, c0.result);
            if (sub) for (const k of ['detect', 'hash', 'match']) ms[k] += sub.ms[k];
        }
        ms.total = now() - t0;
        return out;
    }

    return {
        setPack(p) { pack = { game: p.game || '', n: p.n, lo: p.lo, hi: p.hi, cl: p.cl, flags: p.flags || null, refs: p.refs || null }; allow = null; },
        setAllow(mask) { allow = mask && pack && mask.length >= pack.n ? mask : null; },
        tryPhase0,
        scan,
        dispose() { pack = null; },
    };
}

export function scanImagePasses(scanner, img, { first = 1280, second = 2048, maxCards = 9, small: preSmall = null, skipPhase0 = false } = {}) {
    const t0 = now();
    // Run zero-OpenCV Phase-0 directly on the source image BEFORE paying for OpenCV resizeRGBA.
    if (!skipPhase0 && typeof scanner.tryPhase0 === 'function') {
        const p0 = scanner.tryPhase0(img, { maxCards });
        if (p0) {
            p0.ms = { ...p0.ms, total: now() - t0 };
            return { ...p0, pass: 1, w: img.width, h: img.height, src: [img.width, img.height] };
        }
    }
    const long = Math.max(img.width, img.height);
    const small = preSmall || (long > first * 1.05 ? resizeRGBA(img, first / long) : img);
    const canRetryBig = small !== img && long > first * 1.15;
    // Pass-1 recrop uses reviewOnly (which always forces accepted:false), so when canRetryBig is true
    // Pass-1 recrop can never prevent Pass-2. Skip Pass-1 recrop up front; Pass-2 runs full recrop on img.
    let best = { ...scanner.scan(small, { maxCards, skipPhase0: true, recrop: !canRetryBig }), pass: 1 };
    const fx = img.width / small.width;
    const fy = img.height / small.height;
    if (fx !== 1 || fy !== 1) {
        for (const c of best.cards) c.quad = c.quad.map(([x, y]) => [x * fx, y * fy]);
        if (best.fallbackCard?.quad) best.fallbackCard.quad = best.fallbackCard.quad.map(([x, y]) => [x * fx, y * fy]);
    }
    const imgArea = img.width * img.height;
    const accCount1 = best.cards.filter((c) => c.result.accepted).length;
    let shouldRetryBig = canRetryBig && accCount1 === 0;
    if (!shouldRetryBig && canRetryBig && maxCards > 1 && imgArea > 0) {
        const hasLargeSingle = best.cards.some((c) => c.result.accepted && (c.full || polyArea(c.quad) >= 0.28 * imgArea));
        if (!hasLargeSingle) {
            const hasUnaccepted = best.cards.some((c) => !c.result.accepted);
            const nonFullAreas = best.cards.filter((c) => !c.full).map((c) => polyArea(c.quad));
            const usedArea = nonFullAreas.reduce((s, a) => s + a, 0);
            const avgArea = nonFullAreas.length ? usedArea / nonFullAreas.length : 0;
            const denseWithRoom = best.cards.length < maxCards && avgArea > 0 && avgArea < 0.065 * imgArea && usedArea < 0.65 * imgArea;
            if (hasUnaccepted || denseWithRoom) shouldRetryBig = true;
        }
    }
    if (shouldRetryBig) {
        const big = { ...scanner.scan(img, { maxCards, skipPhase0: true }), pass: 2 };
        const acc = (s) => s.cards.filter((c) => c.result.accepted).length;
        const d0 = (s) => (s.cards[0] ? s.cards[0].result.best.d : Infinity);
        const aBig = acc(big), aBest = acc(best);
        if (aBig > aBest || (aBig === aBest && (big.cards.length > best.cards.length || (big.cards.length === best.cards.length && d0(big) < d0(best))))) {
            best = big;
        }
    }
    best.ms = { ...best.ms, total: now() - t0 };
    return { ...best, w: img.width, h: img.height, src: [img.width, img.height] };
}

// Deep-copy a Mat/ROI (opencv.js's Mat.clone() returns a shallow header sharing byteOffset + stride).
function cloneMat(m) {
    if (typeof m?.copyTo === 'function') {
        const d = new cv.Mat();
        m.copyTo(d);
        return d;
    }
    return m.clone();
}

function resizeRGBA(img, s) {
    const src = new cv.Mat(img.height, img.width, cv.CV_8UC4);
    const dst = new cv.Mat();
    try {
        src.data.set(img.data);
        cv.resize(src, dst, new cv.Size(Math.round(img.width * s), Math.round(img.height * s)), 0, 0, cv.INTER_AREA);
        return { data: new Uint8ClampedArray(dst.data), width: dst.cols, height: dst.rows };
    } finally {
        src.delete();
        dst.delete();
    }
}

function snapRgbBytes(s, cols, rows) {
    const fn = typeof globalThis !== 'undefined' && (globalThis.nspNativeCv?.rgbToRgba200 || globalThis.nspNativeKernels?.rgbToRgba200);
    if (fn) return { data: fn(s, cols, rows), width: cols, height: rows };
    const n = cols * rows, data = new Uint8ClampedArray(n * 4);
    for (let i = 0, j = 0; i < n; i++, j += 3) {
        data[i * 4] = s[j];
        data[i * 4 + 1] = s[j + 1];
        data[i * 4 + 2] = s[j + 2];
        data[i * 4 + 3] = 255;
    }
    return { data, width: cols, height: rows };
}

function snapRGBA(card) {
    return snapRgbBytes(card.data, card.cols, card.rows);
}

function thumbOf(mat, quad, rgb = null) {
    const buf = ensureRgb200(mat, quad, rgb);
    if (buf) {
        return snapRgbBytes(buf, 200, 280);
    }
    const card = warpCard(mat, quad);
    try {
        return snapRGBA(card);
    } finally {
        card.delete();
    }
}

// Fill each quad (grown slightly around its centre) with the median colour of the image border.
function paintOut(mat, quads, scale = 1.04) {
    const W = mat.cols, H = mat.rows, d = mat.data;
    const samples = [[], [], []];
    const step = Math.max(1, Math.floor((W + H) / 400));
    const add = (x, y) => { const o = (y * W + x) * 4; for (let c = 0; c < 3; c++) samples[c].push(d[o + c]); };
    for (let x = 0; x < W; x += step) { add(x, 2); add(x, H - 3); }
    for (let y = 0; y < H; y += step) { add(2, y); add(W - 3, y); }
    const [b0, b1, b2] = samples.map((s) => s.sort((a, b) => a - b)[s.length >> 1]);
    for (const q0 of quads) {
        const [cx, cy] = centroid(q0);
        const q = q0.map(([x, y]) => [cx + (x - cx) * scale, cy + (y - cy) * scale]);
        const ys = q.map((p) => p[1]);
        const y0 = Math.max(0, Math.ceil(Math.min(...ys))), y1 = Math.min(H - 1, Math.floor(Math.max(...ys)));
        for (let y = y0; y <= y1; y++) {
            let xl = Infinity, xr = -Infinity;
            for (let i = 0, j = 3; i < 4; j = i++) {
                const [xi, yi] = q[i], [xj, yj] = q[j];
                if ((yi > y) === (yj > y)) continue;
                const x = xi + ((y - yi) * (xj - xi)) / (yj - yi);
                if (x < xl) xl = x;
                if (x > xr) xr = x;
            }
            if (xl > xr) continue;
            const a = Math.max(0, Math.ceil(xl)), b = Math.min(W - 1, Math.floor(xr));
            for (let x = a, o = (y * W + a) * 4; x <= b; x++, o += 4) {
                d[o] = b0; d[o + 1] = b1; d[o + 2] = b2;
            }
        }
    }
}

// Bounding box of a quad as its own RGBA image, with the offset back to the source.
function boxCrop(img, quad) {
    const [bx0, by0, bx1, by1] = bbox(quad);
    const x0 = Math.max(0, Math.floor(bx0)), y0 = Math.max(0, Math.floor(by0));
    const x1 = Math.min(img.width, Math.ceil(bx1)), y1 = Math.min(img.height, Math.ceil(by1));
    const w = x1 - x0, h = y1 - y0;
    if (w < 32 || h < 32 || (w === img.width && h === img.height)) return null;
    const data = new Uint8ClampedArray(w * h * 4);
    for (let y = 0; y < h; y++) data.set(img.data.subarray(((y + y0) * img.width + x0) * 4, ((y + y0) * img.width + x1) * 4), y * w * 4);
    return { img: { data, width: w, height: h }, x: x0, y: y0 };
}

// The crop's card in source pixels, capped at the original card's acceptance, gap and confidence.
function reviewOnly(card, box, was) {
    const cap = Math.min(was.confidence ?? 0, card.result.confidence ?? 0);
    const r = card.result;
    return {
        ...card,
        full: false,
        quad: card.quad.map(([x, y]) => [x + box.x, y + box.y]),
        result: {
            ...r,
            accepted: false,
            gap: Math.min(r.gap, was.gap),
            confidence: cap,
            hint: r.hint || was.hint || 'retry',
            best: { ...r.best, confidence: cap },
            top: r.top.map((t) => ({ ...t, confidence: Math.min(t.confidence ?? 0, cap) })),
        },
    };
}

// Another card fits only if the image area not yet covered could hold one as large as the smallest found.
function roomForMore(picked, W, H) {
    const areas = picked.filter((p) => !p.full).map((p) => polyArea(p.q));
    if (!areas.length) return false;
    const used = areas.reduce((s, a) => s + a, 0);
    return W * H - used >= 0.65 * Math.min(...areas);
}

const centroid = (q) => [(q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4, (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4];

function inside(q, [x, y]) {
    let hit = false;
    for (let i = 0, j = 3; i < 4; j = i++) {
        const [xi, yi] = q[i], [xj, yj] = q[j];
        if ((yi > y) !== (yj > y) && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) hit = !hit;
    }
    return hit;
}

function bbox(q) {
    const xs = q.map((p) => p[0]), ys = q.map((p) => p[1]);
    return [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)];
}

// Exact convex-quad intersection area (Sutherland-Hodgman) so rotated adjacent cards whose axis-aligned
// bounding boxes touch are never falsely merged as overlapping.
function polyInterArea(a, b) {
    let poly = clockwise(a);
    const clip = clockwise(b);
    for (let i = 0; i < 4; i++) {
        if (!poly.length) return 0;
        const p1 = clip[i], p2 = clip[(i + 1) % 4];
        const ex = p2[0] - p1[0], ey = p2[1] - p1[1];
        // In screen coordinates (y down), clockwise polygon interior has cross(edge, p - p1) >= 0.
        const isIn = (p) => ex * (p[1] - p1[1]) - ey * (p[0] - p1[0]) >= -1e-9;
        const next = [];
        for (let j = 0; j < poly.length; j++) {
            const s = poly[(j + poly.length - 1) % poly.length];
            const e = poly[j];
            const sIn = isIn(s), eIn = isIn(e);
            if (eIn) {
                if (!sIn) {
                    const ds = ex * (s[1] - p1[1]) - ey * (s[0] - p1[0]);
                    const de = ex * (e[1] - p1[1]) - ey * (e[0] - p1[0]);
                    const t = Math.abs(ds - de) > 1e-12 ? ds / (ds - de) : 0;
                    next.push([s[0] + t * (e[0] - s[0]), s[1] + t * (e[1] - s[1])]);
                }
                next.push(e);
            } else if (sIn) {
                const ds = ex * (s[1] - p1[1]) - ey * (s[0] - p1[0]);
                const de = ex * (e[1] - p1[1]) - ey * (e[0] - p1[0]);
                const t = Math.abs(ds - de) > 1e-12 ? ds / (ds - de) : 0;
                next.push([s[0] + t * (e[0] - s[0]), s[1] + t * (e[1] - s[1])]);
            }
        }
        poly = next;
    }
    return poly.length >= 3 ? polyArea(poly) : 0;
}

// Same card (duplicate/inner quad) or containing quad: either centroid lies inside the other, or actual polygon
// intersection covers > 35% of the smaller quad (or IoU > 0.25).
function overlaps(a, b) {
    if (inside(a, centroid(b)) || inside(b, centroid(a))) return true;
    const A = bbox(a), B = bbox(b);
    const iw = Math.min(A[2], B[2]) - Math.max(A[0], B[0]);
    const ih = Math.min(A[3], B[3]) - Math.max(A[1], B[1]);
    if (iw <= 0 || ih <= 0) return false;
    const inter = polyInterArea(a, b);
    if (inter <= 0) return false;
    const aa = polyArea(a), ab = polyArea(b);
    const minA = Math.min(aa, ab);
    if (minA <= 0) return false;
    return (inter / minA) > 0.35 || (inter / Math.max(1e-6, aa + ab - inter)) > 0.25;
}

function readingOrder(entries) {
    if (entries.length < 2) return entries;
    const hs = entries.map((e) => bbox(e.q)).map((b) => b[3] - b[1]).sort((x, y) => x - y);
    const band = hs[hs.length >> 1] * 0.5;
    const items = entries.map((e) => ({ e, c: centroid(e.q) })).sort((x, y) => x.c[1] - y.c[1]);
    const rows = [];
    for (const it of items) {
        const cur = rows[rows.length - 1];
        if (!cur || it.c[1] - cur.y > band) {
            rows.push({ y: it.c[1], items: [it] });
        } else {
            cur.items.push(it);
            cur.y = (cur.y * (cur.items.length - 1) + it.c[1]) / cur.items.length;
        }
    }
    const out = [];
    for (const row of rows) {
        row.items.sort((x, y) => x.c[0] - y.c[0]);
        for (const it of row.items) out.push(it.e);
    }
    return out;
}
