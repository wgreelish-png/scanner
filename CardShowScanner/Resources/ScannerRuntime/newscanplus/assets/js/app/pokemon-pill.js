/**
 * pokemon-pill.js - Scarlet & Violet / Mega Evolution bottom-left `[REG] [SET EN]` set-code pill.
 *
 * Booster parallel foils (Reverse Holofoil, Poke Ball / Master Ball / Energy Symbol / Ball patterns,
 * 30th Celebration deck Reverse Holo) print the set-code pill white; Normal and Holofoil print it black.
 *
 * detectPokemonSetPillPolarity(img) -> {polarity: 'black' | 'white' | null, sL, sB, sW, x, y, k, a}
 *   img = native scan photo RGBA ({data, width, height, channels?}), tray already trimmed. Needs the
 *   high-res photo: below PILL_MIN_W x PILL_MIN_H it abstains (the 200x280 thumb cannot separate them).
 *   Gradient NCC (polarity-invariant) locates the [REG][PILL] pair over 7 scales x 3 aspects: a
 *   half-resolution pass keeps the best peaks, refined at full resolution; luma NCC against the black
 *   and the white template then reads the polarity at that spot.
 * isPokemonSvMePillSet(detail | tuple) -> bool   English SV / ME sets (and 30th Celebration deck cards)
 * pokemonParallelSpecial(abbr, number) -> bool   PRE / BLK / WHT Ancient, Future and Special Energy cards
 *   whose ordinary Reverse Holofoil is a speckled sheen with no type-symbol starburst.
 * decidePokemonPillPrinting(cands, details, polarity) -> {ref, printing, reason} | null   the lead's
 *   printing (and the 30th Celebration main-set / Battle Deck product) the pill settles.
 */
import { PILL_TPL_B, PILL_TPL_W } from './pokemon-watermark-protos.js';

const NW = 400;
const TW = 41;
const TH = 17;
const TN = TW * TH;
const PILL_LEFT = 16;
const PILL_TOP = 3;
const KS = [0.81, 0.86, 0.91, 0.96, 1.01, 1.06, 1.11];
const AS = [0.93, 1.0, 1.07];
// Every confirmed SV / ME pill sits at x 0.045..0.195 of the card width and y 0.86..0.995 (toploaders,
// sleeves, and cards peeking below shift the pill up into y 0.86..0.89; tightly cropped cards push the
// bottom of the pill flush to y=1.0, so FY1 extends slightly past 1.0 using clamped bottom-row replication).
const FX1 = 0.27;
const FY0 = 0.84;
const FY1 = 1.010;
const COARSE_KEEP = 128;
const JOINT_TOP = 400;
// A located peak this much stronger somewhere else makes the read ambiguous.
const RIVAL_SL_GAP = 0.2;

export const PILL_MIN_W = 320;
export const PILL_MIN_H = 420;
export const PILL_MIN_SL = 0.18;
export const PILL_MIN_SIDE = 0.30;
export const PILL_MARGIN = 0.1;

function zn(a) {
    let m = 0;
    for (let i = 0; i < a.length; i++) m += a[i];
    m /= a.length;
    let s = 0;
    for (let i = 0; i < a.length; i++) s += (a[i] - m) ** 2;
    s = Math.sqrt(s / a.length) || 1;
    const out = new Float32Array(a.length);
    for (let i = 0; i < a.length; i++) out[i] = (a[i] - m) / s;
    return out;
}

/** 3x3 Sobel magnitude with border replicate. */
function sobelInto(a, W, H, g) {
    for (let y = 0; y < H; y++) {
        const ym = (y > 0 ? y - 1 : 0) * W;
        const y0 = y * W;
        const yp = (y < H - 1 ? y + 1 : H - 1) * W;
        for (let x = 0; x < W; x++) {
            const xm = x > 0 ? x - 1 : 0;
            const xp = x < W - 1 ? x + 1 : W - 1;
            const gx = a[ym + xp] + 2 * a[y0 + xp] + a[yp + xp] - a[ym + xm] - 2 * a[y0 + xm] - a[yp + xm];
            const gy = a[yp + xm] + 2 * a[yp + x] + a[yp + xp] - a[ym + xm] - 2 * a[ym + x] - a[ym + xp];
            g[y0 + x] = Math.sqrt(gx * gx + gy * gy);
        }
    }
    return g;
}

const T_G = zn(sobelInto(PILL_TPL_B, TW, TH, new Float32Array(TN)));
// Luma mask: [REG] box (cols 2..11) + pill (cols 14..38), rows 2..14. The frame and the gap stay out.
const MASK_Y = [];
const MASK_X = [];
for (let y = 2; y <= 14; y++) {
    for (let x = 2; x <= 11; x++) { MASK_Y.push(y); MASK_X.push(x); }
    for (let x = 14; x <= 38; x++) { MASK_Y.push(y); MASK_X.push(x); }
}
const MN = MASK_Y.length;
const T_MB = zn(Float32Array.from(MASK_Y, (y, k) => PILL_TPL_B[y * TW + MASK_X[k]]));
const T_MW = zn(Float32Array.from(MASK_Y, (y, k) => PILL_TPL_W[y * TW + MASK_X[k]]));

// Half-resolution gradient template (2x2 means over the first 40x16) for the coarse pass.
const TW2 = TW >> 1;
const TH2 = TH >> 1;
const TN2 = TW2 * TH2;
const T_G2 = (() => {
    const g = sobelInto(PILL_TPL_B, TW, TH, new Float32Array(TN));
    const t = new Float32Array(TN2);
    for (let y = 0; y < TH2; y++) {
        for (let x = 0; x < TW2; x++) {
            const o = 2 * y * TW + 2 * x;
            t[y * TW2 + x] = (g[o] + g[o + 1] + g[o + TW] + g[o + TW + 1]) / 4;
        }
    }
    return zn(t);
})();

// Half-resolution luma mask: [REG] cells 1..5 and pill cells 7..18 on rows 1..6.
const MASK2_Y = [];
const MASK2_X = [];
for (let y = 1; y <= 6; y++) {
    for (let x = 1; x <= 5; x++) { MASK2_Y.push(y); MASK2_X.push(x); }
    for (let x = 7; x <= 18; x++) { MASK2_Y.push(y); MASK2_X.push(x); }
}
const MN2 = MASK2_Y.length;
const half = (t, y, x) => {
    const o = 2 * y * TW + 2 * x;
    return (t[o] + t[o + 1] + t[o + TW] + t[o + TW + 1]) / 4;
};
const T_MB2 = zn(Float32Array.from(MASK2_Y, (y, k) => half(PILL_TPL_B, y, MASK2_X[k])));
const T_MW2 = zn(Float32Array.from(MASK2_Y, (y, k) => half(PILL_TPL_W, y, MASK2_X[k])));
const COARSE_MIN_SL = 0.1;

const NROI = KS.length * AS.length;
let scratch = null;
function buffers(roiPx, lumaPx) {
    if (!scratch || scratch.roiPx < roiPx || scratch.lumaPx < lumaPx) {
        roiPx = Math.max(roiPx, scratch?.roiPx || 0);
        lumaPx = Math.max(lumaPx, scratch?.lumaPx || 0);
        scratch = {
            roiPx,
            lumaPx,
            luma: new Float32Array(lumaPx),
            L: new Float32Array(roiPx * NROI),
            G: new Float32Array(roiPx * NROI),
            G2: new Float32Array(roiPx),
            L2: new Float32Array(roiPx),
            moff2: new Int32Array(MN2),
            // Integral images of G and G^2, (W+1) x (H+1) per ROI.
            S1: new Float64Array((roiPx + 1024) * NROI),
            S2: new Float64Array((roiPx + 1024) * NROI),
            moff: new Int32Array(MN),
        };
    }
    return scratch;
}

function maskedNcc(L, base, W, ox, oy, t, moff) {
    const o = base + oy * W + ox;
    let s = 0, s2 = 0, dot = 0;
    for (let k = 0; k < MN; k++) {
        const v = L[o + moff[k]];
        s += v; s2 += v * v; dot += v * t[k];
    }
    const m = s / MN;
    return dot / (MN * Math.sqrt(Math.max(1e-6, s2 / MN - m * m)));
}

function maskedNcc2(L2, o, t, moff2) {
    let s = 0, s2 = 0, dot = 0;
    for (let k = 0; k < MN2; k++) {
        const v = L2[o + moff2[k]];
        s += v; s2 += v * v; dot += v * t[k];
    }
    const m = s / MN2;
    return dot / (MN2 * Math.sqrt(Math.max(1e-6, s2 / MN2 - m * m)));
}

/**
 * Single-orientation bottom-left corner pill search without copying the full image.
 * `orient`: 0 (upright), 90 (90° CW -> portrait), 270 (90° CCW -> portrait), 180 (upside-down).
 */
function detectPillInCorner(img, orient) {
    const none = { polarity: null, sL: -1, sB: -2, sW: -2 };
    const srcW = img.width, srcH = img.height;
    const ch = img.channels || ((img.data.length / (srcW * srcH)) | 0);
    if (ch < 3) return none;
    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.detectPillCorner) {
        return ncv.detectPillCorner(img.data, srcW, srcH, ch, orient, T_G, T_G2, T_MB, T_MW, T_MB2, T_MW2);
    }
    const d = img.data;
    const rot90 = orient === 90 || orient === 270;
    const w = rot90 ? srcH : srcW;
    const h = rot90 ? srcW : srcH;

    const rois = [];
    let roiPx = 0;
    for (const k of KS) {
        for (const a of AS) {
            const sx = (NW * k) / w, sy = (NW * k * a) / w;
            const W = Math.max(4, Math.round(FX1 * w * sx));
            const H = Math.max(4, Math.round((FY1 - FY0) * h * sy));
            rois.push({ k, a, sx, sy, W, H, base: 0, sBase: 0 });
            roiPx = Math.max(roiPx, W * H);
        }
    }
    // Luma of the oriented bottom-left corner only.
    const lx1 = Math.min(w, Math.ceil(FX1 * w) + 4);
    const ly0 = Math.max(0, Math.floor(FY0 * h) - 2);
    const lh = h - ly0;
    const buf = buffers(roiPx, lx1 * lh);
    const { luma, L, G, G2, L2, S1, S2, moff, moff2 } = buf;
    const sStride = buf.roiPx + 1024;
    const gStride = buf.roiPx;
    if (orient === 0) {
        for (let y = 0; y < lh; y++) {
            let o = ((ly0 + y) * srcW) * ch;
            const r = y * lx1;
            for (let x = 0; x < lx1; x++, o += ch) luma[r + x] = 0.299 * d[o] + 0.587 * d[o + 1] + 0.114 * d[o + 2];
        }
    } else if (orient === 90) {
        // 90° CW: virtual (vx, vy) -> source (sx = vy, sy = srcH - 1 - vx)
        for (let y = 0; y < lh; y++) {
            const sx = ly0 + y;
            const r = y * lx1;
            for (let x = 0; x < lx1; x++) {
                const o = ((srcH - 1 - x) * srcW + sx) * ch;
                luma[r + x] = 0.299 * d[o] + 0.587 * d[o + 1] + 0.114 * d[o + 2];
            }
        }
    } else if (orient === 270) {
        // 90° CCW: virtual (vx, vy) -> source (sx = srcW - 1 - vy, sy = vx)
        for (let y = 0; y < lh; y++) {
            const sx = srcW - 1 - (ly0 + y);
            const r = y * lx1;
            for (let x = 0; x < lx1; x++) {
                const o = (x * srcW + sx) * ch;
                luma[r + x] = 0.299 * d[o] + 0.587 * d[o + 1] + 0.114 * d[o + 2];
            }
        }
    } else {
        // 180°: virtual (vx, vy) -> source (sx = srcW - 1 - vx, sy = srcH - 1 - vy)
        for (let y = 0; y < lh; y++) {
            const sy = srcH - 1 - (ly0 + y);
            const r = y * lx1;
            for (let x = 0; x < lx1; x++) {
                const o = (sy * srcW + (srcW - 1 - x)) * ch;
                luma[r + x] = 0.299 * d[o] + 0.587 * d[o + 1] + 0.114 * d[o + 2];
            }
        }
    }

    const Y0 = FY0 * h;
    const gradNcc = (R, ox, oy) => {
        const W1 = R.W + 1;
        const sb = R.sBase;
        const A = sb + oy * W1 + ox, B = A + TW, C = sb + (oy + TH) * W1 + ox, D = C + TW;
        const sum = S1[D] - S1[B] - S1[C] + S1[A];
        const sum2 = S2[D] - S2[B] - S2[C] + S2[A];
        const mean = sum / TN;
        const sd = Math.sqrt(Math.max(1e-6, sum2 / TN - mean * mean));
        if (sd < 4) return -Infinity;
        const W = R.W;
        let dot = 0;
        let go = R.base + oy * W + ox;
        for (let ty = 0, to = 0; ty < TH; ty++, go += W) {
            for (let tx = 0; tx < TW; tx++, to++) dot += G[go + tx] * T_G[to];
        }
        return dot / (TN * sd);
    };

    // Coarse pass on the 2x2-mean gradient: its peaks are 2 px wide, so a stride-2 grid cannot step
    // over the pill. Keep the best COARSE_KEEP positions across every scale / aspect.
    const keepS = new Float64Array(COARSE_KEEP).fill(-Infinity);
    const keepR = new Int32Array(COARSE_KEEP);
    const keepX = new Int32Array(COARSE_KEEP);
    const keepY = new Int32Array(COARSE_KEEP);
    let keepMinI = 0;
    for (let ri = 0; ri < rois.length; ri++) {
        const R = rois[ri];
        const { W, H, sx, sy } = R;
        if (W < TW || H < TH) continue;
        const base = ri * gStride;
        const sb = ri * sStride;
        R.base = base;
        R.sBase = sb;
        for (let y = 0; y < H; y++) {
            const syf = Y0 + (y + 0.5) / sy - 0.5;
            const ya = Math.floor(syf);
            const ty = syf - ya;
            const r0 = (Math.max(0, Math.min(h - 1, ya)) - ly0) * lx1;
            const r1 = (Math.max(0, Math.min(h - 1, ya + 1)) - ly0) * lx1;
            const lo = base + y * W;
            for (let x = 0; x < W; x++) {
                const sxf = (x + 0.5) / sx - 0.5;
                const xa = Math.floor(sxf);
                const tx = sxf - xa;
                const x0i = xa < 0 ? 0 : (xa > w - 1 ? w - 1 : xa);
                const x1i = xa + 1 < 0 ? 0 : (xa + 1 > w - 1 ? w - 1 : xa + 1);
                L[lo + x] = (luma[r0 + x0i] * (1 - tx) + luma[r0 + x1i] * tx) * (1 - ty)
                    + (luma[r1 + x0i] * (1 - tx) + luma[r1 + x1i] * tx) * ty;
            }
        }
        sobelInto(L.subarray(base, base + W * H), W, H, G.subarray(base, base + W * H));
        const W1 = W + 1;
        for (let x = 0; x <= W; x++) { S1[sb + x] = 0; S2[sb + x] = 0; }
        for (let y = 0; y < H; y++) {
            let rs = 0, rs2 = 0;
            const r0 = sb + y * W1, r1 = sb + (y + 1) * W1;
            S1[r1] = 0; S2[r1] = 0;
            const go = base + y * W;
            for (let x = 0; x < W; x++) {
                const v = G[go + x];
                rs += v; rs2 += v * v;
                S1[r1 + x + 1] = S1[r0 + x + 1] + rs;
                S2[r1 + x + 1] = S2[r0 + x + 1] + rs2;
            }
        }
        const Wh = W >> 1, Hh = H >> 1;
        for (let y = 0; y < Hh; y++) {
            const o = base + 2 * y * W;
            for (let x = 0; x < Wh; x++) {
                const p = o + 2 * x;
                G2[y * Wh + x] = (G[p] + G[p + 1] + G[p + W] + G[p + W + 1]) / 4;
                L2[y * Wh + x] = (L[p] + L[p + 1] + L[p + W] + L[p + W + 1]) / 4;
            }
        }
        for (let k = 0; k < MN2; k++) moff2[k] = MASK2_Y[k] * Wh + MASK2_X[k];
        for (let cy = 0; cy + TH2 <= Hh; cy++) {
            for (let cx = 0; cx + TW2 <= Wh; cx++) {
                let s = 0, s2 = 0, dot = 0;
                let go = cy * Wh + cx;
                for (let ty = 0, to = 0; ty < TH2; ty++, go += Wh) {
                    for (let tx = 0; tx < TW2; tx++, to++) {
                        const v = G2[go + tx];
                        s += v; s2 += v * v; dot += v * T_G2[to];
                    }
                }
                const m = s / TN2;
                const var2 = s2 / TN2 - m * m;
                if (var2 < 4) continue;
                const cL = dot / (TN2 * Math.sqrt(var2));
                if (cL < COARSE_MIN_SL) continue;
                const sc = cL + Math.max(maskedNcc2(L2, cy * Wh + cx, T_MB2, moff2), maskedNcc2(L2, cy * Wh + cx, T_MW2, moff2));
                if (!(sc > keepS[keepMinI])) continue;
                keepS[keepMinI] = sc; keepR[keepMinI] = ri; keepX[keepMinI] = 2 * cx; keepY[keepMinI] = 2 * cy;
                for (let i = 0; i < COARSE_KEEP; i++) if (keepS[i] < keepS[keepMinI]) keepMinI = i;
            }
        }
    }

    // Full-resolution gradient NCC on the 4x4 block under each surviving coarse peak.
    const fine = [];
    const seen = new Set();
    for (let i = 0; i < COARSE_KEEP; i++) {
        if (keepS[i] === -Infinity) continue;
        const ri = keepR[i];
        const R = rois[ri];
        for (let dy = -1; dy <= 2; dy++) {
            for (let dx = -1; dx <= 2; dx++) {
                const ox = keepX[i] + dx, oy = keepY[i] + dy;
                if (ox < 0 || oy < 0 || ox + TW > R.W || oy + TH > R.H) continue;
                const key = (ri * 4096 + oy) * 4096 + ox;
                if (seen.has(key)) continue;
                seen.add(key);
                const sc = gradNcc(R, ox, oy);
                if (sc > -Infinity) fine.push({ sL: sc, ri, ox, oy });
            }
        }
    }
    if (!fine.length) return none;
    fine.sort((p, q) => q.sL - p.sL);

    // Joint rank: gradient structure + the better polarity luma fit (digits and name text fit neither pill),
    // over the positions that already pass the localization gate. Skip known edgeFalse / rightFalse peaks
    // during best selection so a left-edge weakness-bar peak (y=0.87..0.91) or right-side collector-number
    // peak cannot mask a genuine pill sitting cleanly inside x=0.070..0.140, y=0.91..0.97.
    let best = null;
    let fallbackBest = null;
    let lastW = -1;
    let top = 0;
    while (top < fine.length && top < JOINT_TOP && fine[top].sL >= PILL_MIN_SL) top++;
    if (!top) top = Math.min(JOINT_TOP, fine.length);
    for (let i = 0; i < top; i++) {
        const c = fine[i];
        const R = rois[c.ri];
        if (R.W !== lastW) {
            for (let k = 0; k < MN; k++) moff[k] = MASK_Y[k] * R.W + MASK_X[k];
            lastW = R.W;
        }
        const sB0 = maskedNcc(L, R.base, R.W, c.ox, c.oy, T_MB, moff);
        const sW0 = maskedNcc(L, R.base, R.W, c.ox, c.oy, T_MW, moff);
        const sMax0 = Math.max(sB0, sW0);
        const sJ = c.sL + sMax0;
        if (!fallbackBest || sJ > fallbackBest.sJ) fallbackBest = { ...c, sJ };
        const cx = (c.ox + PILL_LEFT) / R.sx / w;
        const cy = (Y0 + (c.oy + PILL_TOP) / R.sy) / h;
        const cEdgeFalse = cx < 0.070 && c.sL < 0.28
            && !(cx >= 0.055 && cy >= 0.91 && cy <= 0.975 && c.sL >= 0.22 && sW0 >= 0.65 && sW0 - sB0 >= 0.40);
        const cRightFalse = cx > 0.140 && (c.sL < 0.34 || sMax0 < 0.45);
        if (cEdgeFalse || cRightFalse) continue;
        if (!best || sJ > best.sJ) best = { ...c, sJ };
    }
    if (!best) best = fallbackBest;
    const R = rois[best.ri];
    for (let k = 0; k < MN; k++) moff[k] = MASK_Y[k] * R.W + MASK_X[k];
    let sB = -2, sW = -2;
    for (let dy = -1; dy <= 1; dy++) {
        for (let dx = -1; dx <= 1; dx++) {
            const ox = best.ox + dx, oy = best.oy + dy;
            if (ox < 0 || oy < 0 || ox + TW > R.W || oy + TH > R.H) continue;
            sB = Math.max(sB, maskedNcc(L, R.base, R.W, ox, oy, T_MB, moff));
            sW = Math.max(sW, maskedNcc(L, R.base, R.W, ox, oy, T_MW, moff));
        }
    }
    const sL = best.sL;
    const top0 = fine[0];
    const R0 = rois[top0.ri];
    const x = (best.ox + PILL_LEFT) / R.sx / w;
    const y = (Y0 + (best.oy + PILL_TOP) / R.sy) / h;
    const x0 = (top0.ox + PILL_LEFT) / R0.sx / w;
    const y0 = (Y0 + (top0.oy + PILL_TOP) / R0.sy) / h;
    const rival = top0.sL - sL >= RIVAL_SL_GAP && (Math.abs(x - x0) > 0.03 || Math.abs(y - y0) > 0.015);
    // Soft webcam frames produce false-black peaks along the left card edge (x < 0.070, sL 0.18-0.24).
    // Real left-cropped pills in that band have sharp gradient localization (sL >= 0.30).
    // A tightly cropped, high-contrast white pill can lose a little gradient structure at the edge.
    // Keep the original black veto and require a normal footer baseline for this exception.
    const edgeFalse = x < 0.070 && sL < 0.28
        && !(x >= 0.055 && y >= 0.91 && y <= 0.975 && sL >= 0.22 && sW >= 0.65 && sW - sB >= 0.40);
    // Collector-number digits right of the pill (x > 0.140) can produce weak polarity false hits on
    // blurry/clipped frames; genuine pills pushed right by a toploader/sleeve lock cleanly.
    const rightFalse = x > 0.140 && (sL < 0.34 || Math.max(sB, sW) < 0.45);
    let polarity = null;
    if (sL >= PILL_MIN_SL && !rival && !edgeFalse && !rightFalse) {
        if (sB - sW >= PILL_MARGIN && sB >= PILL_MIN_SIDE) polarity = 'black';
        else if (sW - sB >= PILL_MARGIN && (
            sW >= 0.45
            || (sW >= 0.40 && sL >= 0.50)
            || (sW >= 0.37 && sW - sB >= 0.25 && sL >= 0.28 && y >= 0.91 && x >= 0.070 && x <= 0.130)
            || (sW >= 0.38 && sW - sB >= 0.34 && sL >= 0.19 && y >= 0.925 && x >= 0.085 && x <= 0.125)
        )) polarity = 'white';
    }
    return { polarity, sL, sB, sW, x, y, k: R.k, a: R.a };
}

/**
 * Set-code pill polarity on a native card photo. Fails closed (`polarity: null`) on a missing,
 * low-resolution, blank, or clipped corner.
 * Landscape photos (w > h, e.g. 90°-rotated watch scans) are evaluated at 90° CW and 90° CCW;
 * portrait photos fall back to 180° only when the upright corner is absent/weak and the inverted
 * corner carries a clear high-confidence pill.
 */
export function detectPokemonSetPillPolarity(img) {
    const none = { polarity: null, sL: -1, sB: -2, sW: -2 };
    if (!img?.data) return none;
    const w = img.width, h = img.height;
    if (!(Math.min(w, h) >= PILL_MIN_W) || !(Math.max(w, h) >= PILL_MIN_H)) return none;
    const joint = (r) => r.sL + Math.max(r.sB, r.sW);
    if (w > h) {
        const r90 = detectPillInCorner(img, 90);
        const r270 = detectPillInCorner(img, 270);
        if (r90.polarity && !r270.polarity) return r90;
        if (r270.polarity && !r90.polarity) return r270;
        return joint(r90) >= joint(r270) ? r90 : r270;
    }
    const r0 = detectPillInCorner(img, 0);
    if (r0.polarity && r0.sL >= 0.34 && Math.max(r0.sB, r0.sW) >= 0.48) return r0;
    const r180 = detectPillInCorner(img, 180);
    if (r180.polarity && r180.sL >= 0.40 && Math.max(r180.sB, r180.sW) >= 0.50 && joint(r180) > joint(r0) + 0.25) {
        return r180;
    }
    return r0;
}

// ---------------------------------------------------------------- scope

// English (tcgp:3) Scarlet & Violet and Mega Evolution group abbreviations. Japanese groups reuse
// names such as "SV10: ..." but never these abbreviations.
const SV_ME_ABBR = new Set([
    'SVI', 'PAL', 'OBF', 'MEW', 'PAR', 'PAF', 'TEF', 'TWM', 'SFA', 'SCR', 'SSP', 'PRE', 'JTG', 'DRI',
    'BLK', 'WHT', 'SVE', 'SVP',
    'MEG', 'PFL', 'ASC', 'POR', 'CRI', 'PBL', 'DLR', '30C', 'MEE', 'MEP',
]);
const SV_ME_GROUP_RE = /^(?:SV\d{2}|ME\d{2}|SV|ME|SVE|MEE): /;
const DECK_30TH_RE = /\(30th Celebration\)/i;

/** detail (catalogDetail) or pack tuple [ref, name, number, abbr, group_name, ...]. */
export function isPokemonSvMePillSet(src) {
    if (!src) return false;
    const isTuple = Array.isArray(src);
    const game = isTuple ? '' : String(src.game_key || '');
    if (game && game !== 'tcgp:3') return false;
    const abbr = String((isTuple ? src[3] : src.group_abbr) || '');
    const group = String((isTuple ? src[4] : src.group_name) || '');
    const name = String((isTuple ? src[1] : src.name) || '');
    if (/^deck exclusives$/i.test(group)) return DECK_30TH_RE.test(name);
    if (SV_ME_ABBR.has(abbr)) return true;
    // A future ME / SV group is in scope only when the catalog says it is English.
    return game === 'tcgp:3' && SV_ME_GROUP_RE.test(group);
}

const PARALLEL_SPECIAL = {
    PRE: new Set([42, 43, 46, 55, 65, 104, 106, 107, 120, 121, 130]),
    BLK: new Set([22, 86]),
    WHT: new Set([43, 51, 86]),
};

export function collectorNo(number) {
    const m = /^0*(\d+)\s*\//.exec(String(number || ''));
    return m ? Number(m[1]) : NaN;
}

/** Ancient / Future / Special Energy cards whose ordinary Reverse Holofoil has no starburst. */
export function pokemonParallelSpecial(abbr, number) {
    const set = PARALLEL_SPECIAL[String(abbr || '').toUpperCase()];
    return !!set && set.has(collectorNo(number));
}

// ---------------------------------------------------------------- printing

export function printingLabels(ref, details, cands = []) {
    const d = details?.[ref];
    if (Array.isArray(d?.printings) && d.printings.length) return d.printings.map((p) => String(p.label || p.key || ''));
    const c = cands.find((x) => x?.ref === ref);
    return (c?.tuple?.[7] || []).map((v) => String(v?.label || ''));
}

export function blackPillPrinting(labels) {
    return labels.find((l) => /^normal$/i.test(l)) || labels.find((l) => /^holofoil$/i.test(l)) || '';
}

export function whitePillPrinting(labels) {
    return labels.find((l) => /^reverse holofoil$/i.test(l)) || '';
}

export const PILL_PRINTING_CONF = 0.94;
const MAIN_30C_GROUP = 24722;
const DECK_EXCLUSIVES_GROUP = 1840;

const is30cMain = (d) => Number(d?.group_id) === MAIN_30C_GROUP || String(d?.group_abbr || '') === '30C';
const is30thDeck = (d) => (Number(d?.group_id) === DECK_EXCLUSIVES_GROUP || /^deck exclusives$/i.test(String(d?.group_name || '')))
    && DECK_30TH_RE.test(String(d?.name || ''));
const isSvMeEnergySet = (src) => {
    if (!src) return false;
    const isTuple = Array.isArray(src);
    const abbr = String((isTuple ? src[3] : src.group_abbr) || '').toUpperCase();
    const group = String((isTuple ? src[4] : src.group_name) || '');
    return abbr === 'SVE' || abbr === 'MEE' || /^(?:SVE|MEE): /i.test(group);
};

/** The other half of a 30th Celebration main-set / Battle Deck pair (catalog `variant_siblings`), or ''. */
function pair30th(ref, details, want) {
    const d = details?.[ref];
    const no = collectorNo(d?.number);
    if (!Number.isFinite(no)) return '';
    const hits = (d?.variant_siblings || []).filter((s) => s !== ref && want(details[s]) && collectorNo(details[s]?.number) === no);
    return hits.length === 1 ? hits[0] : '';
}

/**
 * Printing (and 30th Celebration product) a set-code pill settles for cands[0].
 * - ME: 30th Celebration #/128 cards also ship in the 30th Battle Decks as a separate Reverse Holo
 *   product with the same stamp: white -> the deck product, black -> the main-set card.
 * - Any other SV / ME lead offering both a Normal / Holofoil and a Reverse Holofoil printing.
 * Deck cards reprinted from other sets keep their source set's product: the pill alone cannot tell
 * the deck copy from a booster Reverse Holo there.
 */
export function decidePokemonPillPrinting(cands, details, polarity, { sW = null } = {}) {
    if (polarity !== 'black' && polarity !== 'white') return null;
    const lead = cands?.[0];
    if (!lead?.ref) return null;
    const d = details?.[lead.ref];
    if (!isPokemonSvMePillSet(d || lead.tuple)) return null;
    const whiteStrongFor30c = !Number.isFinite(sW) || sW >= 0.50;
    const pick = (ref, reason) => {
        const labels = printingLabels(ref, details, cands);
        const printing = polarity === 'white' ? whitePillPrinting(labels) : blackPillPrinting(labels);
        return printing ? { ref, printing, reason } : null;
    };
    if (is30cMain(d)) {
        const deck = polarity === 'white' && whiteStrongFor30c ? pair30th(lead.ref, details, is30thDeck) : '';
        if (deck) return pick(deck, '30c_white_deck');
        return polarity === 'black' ? pick(lead.ref, '30c_black_main') : null;
    }
    if (is30thDeck(d)) {
        const main = pair30th(lead.ref, details, is30cMain);
        if (main) {
            if (polarity === 'black') return pick(main, '30c_black_main');
            if (!whiteStrongFor30c) {
                const labels = printingLabels(main, details, cands);
                const printing = blackPillPrinting(labels);
                return printing ? { ref: main, printing, reason: '30c_black_main' } : null;
            }
            return pick(lead.ref, '30c_white_deck');
        }
        return null;
    }
    const labels = printingLabels(lead.ref, details, cands);
    // Foil Basic Energies in SVE / MEE print a white set-code pill, even when TCGplayer catalogs the
    // foil finish as "Holofoil" instead of "Reverse Holofoil" (e.g. SVE #006, #009-#016). Restrict to
    // SVE/MEE energies offering Normal + Holofoil only so regular Holofoil rares (black pill) stay untouched.
    if (isSvMeEnergySet(d || lead.tuple) && !whitePillPrinting(labels)) {
        const normal = labels.find((l) => /^normal$/i.test(l)) || '';
        const holo = labels.find((l) => /^holofoil$/i.test(l)) || '';
        if (normal && holo) {
            return { ref: lead.ref, printing: polarity === 'white' ? holo : normal, reason: `sv_me_${polarity}_set_pill` };
        }
    }
    if (!blackPillPrinting(labels) || !whitePillPrinting(labels)) return null;
    return pick(lead.ref, `sv_me_${polarity}_set_pill`);
}
