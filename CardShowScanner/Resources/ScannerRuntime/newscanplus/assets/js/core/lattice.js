/*
 * lattice.js - Spatial perspective-lattice solver for multi-card grids (binder pages, flatbeds, table grids).
 *
 * Pure JS (no OpenCV dependency). Given >= 3 accepted anchor cards spanning >= 2 rows and >= 2 columns,
 * fits a 2D homography H mapping canonical card slots (r, c) onto image corners, capturing camera tilt
 * and perspective foreshortening. Non-grid scenes (loose desk spreads, collinear strips, single cards)
 * return null so callers fall back cleanly to normal detection.
 *
 * Exports:
 *   quadAxes(q) -> { q, ctr, ux, uy, vx, vy, w, h, ar, angle }
 *   fitCardLattice(anchors, W, H) -> Lattice | null
 *   shapeMatchesSlot(q, qPred, opts?) -> boolean
 *   clampedEdgefit(g, qPred, W, H, opts?) -> quad | null
 */
import { ASPECT, clockwise, cornerDrift, gateQuad } from './geom.js';
import { refineEdgefit } from './edgefit.js';

const dist = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1]);
const centroid = (q) => [
    (q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4,
    (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4,
];

function median(arr) {
    if (!arr.length) return 0;
    const s = arr.slice().sort((a, b) => a - b);
    const m = s.length >> 1;
    return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
}

function angleDiff(a, b) {
    let d = a - b;
    while (d > Math.PI) d -= 2 * Math.PI;
    while (d < -Math.PI) d += 2 * Math.PI;
    return d;
}

export function quadAxes(q) {
    const c = clockwise(q);
    const ux = ((c[1][0] - c[0][0]) + (c[2][0] - c[3][0])) / 2;
    const uy = ((c[1][1] - c[0][1]) + (c[2][1] - c[3][1])) / 2;
    const vx = ((c[3][0] - c[0][0]) + (c[2][0] - c[1][0])) / 2;
    const vy = ((c[3][1] - c[0][1]) + (c[2][1] - c[1][1])) / 2;
    const w = Math.hypot(ux, uy);
    const h = Math.hypot(vx, vy);
    const angle = Math.atan2(uy, ux);
    return { q: c, ctr: centroid(c), ux, uy, vx, vy, w, h, ar: h > 1e-6 ? w / h : 0, angle };
}

function solveLinear8(A, b) {
    const n = 8;
    const M = A.map((row, i) => [...row, b[i]]);
    for (let col = 0; col < n; col++) {
        let piv = col;
        for (let r = col + 1; r < n; r++) {
            if (Math.abs(M[r][col]) > Math.abs(M[piv][col])) piv = r;
        }
        if (Math.abs(M[piv][col]) < 1e-12) return null;
        if (piv !== col) [M[col], M[piv]] = [M[piv], M[col]];
        const d = M[col][col];
        for (let c = col; c <= n; c++) M[col][c] /= d;
        for (let r = 0; r < n; r++) {
            if (r === col) continue;
            const f = M[r][col];
            for (let c = col; c <= n; c++) M[r][c] -= f * M[col][c];
        }
    }
    return M.map((r) => r[n]);
}

function fitHomography(srcPts, dstPts, weights = null) {
    const N = srcPts.length;
    if (N < 4) return null;
    let su = 0, sv = 0, sx = 0, sy = 0;
    for (let i = 0; i < N; i++) {
        su += srcPts[i][0]; sv += srcPts[i][1];
        sx += dstPts[i][0]; sy += dstPts[i][1];
    }
    su /= N; sv /= N; sx /= N; sy /= N;
    let du = 0, dx = 0;
    for (let i = 0; i < N; i++) {
        du += Math.hypot(srcPts[i][0] - su, srcPts[i][1] - sv);
        dx += Math.hypot(dstPts[i][0] - sx, dstPts[i][1] - sy);
    }
    const sSrc = du > 1e-9 ? (Math.SQRT2 * N) / du : 1;
    const sDst = dx > 1e-9 ? (Math.SQRT2 * N) / dx : 1;

    const ATA = Array.from({ length: 8 }, () => new Float64Array(8));
    const ATb = new Float64Array(8);
    for (let i = 0; i < N; i++) {
        const w = weights ? weights[i] : 1;
        const u = (srcPts[i][0] - su) * sSrc;
        const v = (srcPts[i][1] - sv) * sSrc;
        const x = (dstPts[i][0] - sx) * sDst;
        const y = (dstPts[i][1] - sy) * sDst;
        const r1 = [u, v, 1, 0, 0, 0, -u * x, -v * x];
        const r2 = [0, 0, 0, u, v, 1, -u * y, -v * y];
        for (let a = 0; a < 8; a++) {
            ATb[a] += w * (r1[a] * x + r2[a] * y);
            for (let b = a; b < 8; b++) {
                ATA[a][b] += w * (r1[a] * r1[b] + r2[a] * r2[b]);
            }
        }
    }
    for (let a = 0; a < 8; a++) for (let b = 0; b < a; b++) ATA[a][b] = ATA[b][a];
    const h = solveLinear8(ATA.map((r) => Array.from(r)), Array.from(ATb));
    if (!h) return null;
    const Hn = [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], 1];

    const mul3 = (A, B) => {
        const C = new Array(9).fill(0);
        for (let r = 0; r < 3; r++) {
            for (let c = 0; c < 3; c++) {
                for (let k = 0; k < 3; k++) C[r * 3 + c] += A[r * 3 + k] * B[k * 3 + c];
            }
        }
        return C;
    };
    const Tsrc = [sSrc, 0, -sSrc * su, 0, sSrc, -sSrc * sv, 0, 0, 1];
    const TdstInv = [1 / sDst, 0, sx, 0, 1 / sDst, sy, 0, 0, 1];
    const H = mul3(TdstInv, mul3(Hn, Tsrc));
    const sc = H[8] || 1;
    return H.map((v) => v / sc);
}

function applyH(H, u, v) {
    const z = H[6] * u + H[7] * v + H[8];
    if (Math.abs(z) < 1e-9) return null;
    return [(H[0] * u + H[1] * v + H[2]) / z, (H[3] * u + H[4] * v + H[5]) / z];
}

function estimatePitch(coords, sizes, minRatio = 0.96, maxRatio = 1.55) {
    const medSize = median(sizes);
    if (medSize <= 1e-6) return null;
    const candidates = [];
    for (let i = 0; i < coords.length; i++) {
        for (let j = i + 1; j < coords.length; j++) {
            const diff = Math.abs(coords[i] - coords[j]);
            if (diff < 0.75 * medSize) continue;
            for (let k = 1; k <= 6; k++) {
                const p = diff / k;
                if (p >= minRatio * medSize && p <= maxRatio * medSize) candidates.push(p);
            }
        }
    }
    if (!candidates.length) return null;
    let bestP = null, bestErr = Infinity;
    for (const p of candidates) {
        let err = 0, cnt = 0;
        for (let i = 0; i < coords.length; i++) {
            for (let j = i + 1; j < coords.length; j++) {
                const diff = Math.abs(coords[i] - coords[j]);
                const k = Math.round(diff / p);
                const r = Math.abs(diff - k * p) / p;
                err += r * r;
                cnt++;
            }
        }
        if (cnt && err < bestErr) { bestErr = err; bestP = p; }
    }
    let num = 0, den = 0;
    for (let i = 0; i < coords.length; i++) {
        for (let j = i + 1; j < coords.length; j++) {
            const diff = Math.abs(coords[i] - coords[j]);
            const k = Math.round(diff / bestP);
            if (k >= 1) { num += k * diff; den += k * k; }
        }
    }
    return den > 0 ? num / den : bestP;
}

/**
 * Fit a perspective card grid to >= 3 accepted anchor entries ({ q, res }).
 * Returns null if anchors are not consistent with a regular 2D grid.
 */
export function fitCardLattice(anchors, W, H) {
    if (!anchors || anchors.length < 3) return null;
    const items = anchors.map((e, idx) => ({ idx, e, ...quadAxes(e.q) }));
    const refAng = items[0].angle;
    const relAngs = items.map((it) => angleDiff(it.angle, refAng));
    const medAng = refAng + median(relAngs);
    const aligned = items.filter((it) => Math.abs(angleDiff(it.angle, medAng)) <= (10 * Math.PI) / 180);
    if (aligned.length < 3 || aligned.length < Math.ceil(items.length * 0.75)) return null;

    const wMed = median(aligned.map((it) => it.w));
    const hMed = median(aligned.map((it) => it.h));
    const arMed = median(aligned.map((it) => it.ar));
    const consistent = aligned.filter((it) =>
        it.w >= 0.72 * wMed && it.w <= 1.28 * wMed &&
        it.h >= 0.72 * hMed && it.h <= 1.28 * hMed
    );
    if (consistent.length < 3) return null;

    const ex = [Math.cos(medAng), Math.sin(medAng)];
    const ey = [-Math.sin(medAng), Math.cos(medAng)];
    for (const it of consistent) {
        it.X = it.ctr[0] * ex[0] + it.ctr[1] * ex[1];
        it.Y = it.ctr[0] * ey[0] + it.ctr[1] * ey[1];
    }

    const dx = estimatePitch(consistent.map((it) => it.X), consistent.map((it) => it.w), 0.96, 1.55);
    const dy = estimatePitch(consistent.map((it) => it.Y), consistent.map((it) => it.h), 0.96, 1.55);
    if (!dx || !dy) return null;

    consistent.sort((a, b) => (a.e.res?.best?.d ?? 99) - (b.e.res?.best?.d ?? 99));
    const origin = consistent[0];
    const usedSlots = new Set();
    for (const it of consistent) {
        it.c = Math.round((it.X - origin.X) / dx);
        it.r = Math.round((it.Y - origin.Y) / dy);
        if (Math.abs((it.X - origin.X) - it.c * dx) > 0.22 * dx) return null;
        if (Math.abs((it.Y - origin.Y) - it.r * dy) > 0.22 * dy) return null;
        const key = `${it.r},${it.c}`;
        if (usedSlots.has(key)) return null;
        usedSlots.add(key);
    }
    const minR = Math.min(...consistent.map((it) => it.r));
    const minC = Math.min(...consistent.map((it) => it.c));
    for (const it of consistent) { it.r -= minR; it.c -= minC; }

    const uniqR = new Set(consistent.map((it) => it.r)).size;
    const uniqC = new Set(consistent.map((it) => it.c)).size;
    if (uniqR < 2 || uniqC < 2) return null;

    const pxSamples = [], pySamples = [];
    for (let i = 0; i < consistent.length; i++) {
        for (let j = i + 1; j < consistent.length; j++) {
            const a = consistent[i], b = consistent[j];
            if (a.r === b.r && a.c !== b.c) {
                const dCtr = dist(a.ctr, b.ctr) / Math.abs(a.c - b.c);
                const wAvg = (a.w + b.w) / 2;
                if (wAvg > 0) pxSamples.push(dCtr / wAvg);
            }
            if (a.c === b.c && a.r !== b.r) {
                const dCtr = dist(a.ctr, b.ctr) / Math.abs(a.r - b.r);
                const hAvg = (a.h + b.h) / 2;
                if (hAvg > 0) pySamples.push(dCtr / hAvg);
            }
        }
    }
    let px = pxSamples.length ? median(pxSamples) : dx / wMed;
    let py = pySamples.length ? median(pySamples) : dy / hMed;

    const arFit = Math.max(0.64, Math.min(0.76, arMed || ASPECT));
    const Wc = wMed <= hMed ? arFit : 1.0;
    const Hc = wMed <= hMed ? 1.0 : arFit;
    const slotCanonicalCorners = (r, c, pxv, pyv) => {
        const cx = c * pxv * Wc, cy = r * pyv * Hc;
        const hw = Wc / 2, hh = Hc / 2;
        return [[cx - hw, cy - hh], [cx + hw, cy - hh], [cx + hw, cy + hh], [cx - hw, cy + hh]];
    };

    let fitSet = consistent.filter((it) => (it.e.res?.best?.d ?? 99) <= 8.5 && Math.abs(it.ar - arMed) <= 0.045);
    if (fitSet.length < 3 || new Set(fitSet.map((it) => it.r)).size < 2 || new Set(fitSet.map((it) => it.c)).size < 2) {
        fitSet = consistent.slice();
    }

    const evalHomog = (pxv, pyv, set) => {
        const src = [], dst = [], wts = [];
        for (const it of set) {
            const sc = slotCanonicalCorners(it.r, it.c, pxv, pyv);
            const wt = 1 / Math.max(2.0, it.e.res?.best?.d ?? 6.0);
            for (let k = 0; k < 4; k++) { src.push(sc[k]); dst.push(it.q[k]); wts.push(wt); }
        }
        const Hmat = fitHomography(src, dst, wts);
        if (!Hmat) return { H: null, rms: Infinity, maxErr: Infinity };
        let sum2 = 0, maxE = 0;
        for (let i = 0; i < src.length; i++) {
            const p = applyH(Hmat, src[i][0], src[i][1]);
            if (!p) return { H: null, rms: Infinity, maxErr: Infinity };
            const e = dist(p, dst[i]);
            sum2 += e * e;
            if (e > maxE) maxE = e;
        }
        return { H: Hmat, rms: Math.sqrt(sum2 / src.length), maxErr: maxE };
    };

    let bestFit = evalHomog(px, py, fitSet);
    for (const step of [0.02, 0.008, 0.003]) {
        let improved = true;
        while (improved) {
            improved = false;
            for (const [dpx, dpy] of [[step, 0], [-step, 0], [0, step], [0, -step]]) {
                const npx = px + dpx, npy = py + dpy;
                if (npx < 0.96 || npx > 1.6 || npy < 0.96 || npy > 1.6) continue;
                const cand = evalHomog(npx, npy, fitSet);
                if (cand.rms < bestFit.rms - 1e-4) {
                    px = npx; py = npy; bestFit = cand; improved = true;
                }
            }
        }
    }
    if (!bestFit.H) return null;

    if (fitSet.length >= 4) {
        const anchorErrs = fitSet.map((it) => {
            const sc = slotCanonicalCorners(it.r, it.c, px, py);
            let s = 0;
            for (let k = 0; k < 4; k++) s += dist(applyH(bestFit.H, sc[k][0], sc[k][1]), it.q[k]);
            return { it, err: s / 4 };
        });
        const medE = median(anchorErrs.map((x) => x.err));
        const inliers = anchorErrs.filter((x) => x.err <= Math.max(10, medE * 2.5)).map((x) => x.it);
        if (inliers.length >= 3 && inliers.length < fitSet.length
            && new Set(inliers.map((it) => it.r)).size >= 2 && new Set(inliers.map((it) => it.c)).size >= 2) {
            const refit = evalHomog(px, py, inliers);
            if (refit.H && refit.rms < bestFit.rms) {
                bestFit = refit;
                fitSet = inliers;
            }
        }
    }

    if (bestFit.rms > 0.055 * wMed) return null;

    const predictQuad = (r, c) => {
        const sc = slotCanonicalCorners(r, c, px, py);
        const pts = sc.map(([u, v]) => applyH(bestFit.H, u, v));
        if (pts.some((p) => !p)) return null;
        return clockwise(pts);
    };

    const rMinObs = Math.min(...consistent.map((it) => it.r));
    const rMaxObs = Math.max(...consistent.map((it) => it.r));
    const cMinObs = Math.min(...consistent.map((it) => it.c));
    const cMaxObs = Math.max(...consistent.map((it) => it.c));

    const inBounds = (q) => {
        if (!q) return false;
        const { w, h, ctr } = quadAxes(q);
        if (w < 40 || h < 40 || w > W * 0.7 || h > H * 0.7) return false;
        if (ctr[0] < w * 0.35 || ctr[0] > W - w * 0.35 || ctr[1] < h * 0.35 || ctr[1] > H - h * 0.35) return false;
        const mx = 0.14 * w, my = 0.14 * h;
        for (const [x, y] of q) {
            if (x < -mx || x > W - 1 + mx || y < -my || y > H - 1 + my) return false;
        }
        return true;
    };

    const slots = [];
    for (let r = rMinObs - 4; r <= rMaxObs + 4; r++) {
        for (let c = cMinObs - 4; c <= cMaxObs + 4; c++) {
            const q = predictQuad(r, c);
            if (!inBounds(q)) continue;
            const anchor = consistent.find((it) => it.r === r && it.c === c) || null;
            slots.push({ r, c, qPred: q, anchor });
        }
    }

    let consensusCand = -1;
    const cands = fitSet.map((it) => it.e.res?.best?.cand);
    if (cands.length && (cands[0] === 0 || cands[0] === 1) && cands.every((c) => c === cands[0])) {
        consensusCand = cands[0];
    }

    return {
        H: bestFit.H,
        px,
        py,
        rms: bestFit.rms,
        wMed,
        hMed,
        arMed,
        slots,
        fitCount: fitSet.length,
        consensusCand,
    };
}

export function shapeMatchesSlot(q, qPred, { sizeTol = 0.07, arTol = 0.038, angDeg = 6, maxCenterFrac = 0.14 } = {}) {
    const a0 = quadAxes(qPred), a1 = quadAxes(q);
    if (a1.w < a0.w * (1 - sizeTol) || a1.w > a0.w * (1 + sizeTol)) return false;
    if (a1.h < a0.h * (1 - sizeTol) || a1.h > a0.h * (1 + sizeTol)) return false;
    if (Math.abs(a1.ar - a0.ar) > arTol) return false;
    if (Math.abs(angleDiff(a1.angle, a0.angle)) > (angDeg * Math.PI) / 180) return false;
    if (dist(a1.ctr, a0.ctr) > maxCenterFrac * Math.min(a0.w, a0.h)) return false;
    return true;
}

export function clampedEdgefit(g, qPred, W, H, { search = 0.025, maxDrift = 0.06 } = {}) {
    const offFrame = qPred.some(([x, y]) => x < -16 || y < -16 || x > W + 15 || y > H + 15);
    if (offFrame) return null;
    const r = refineEdgefit(g, qPred, { search, passes: 2, strict: true });
    if (!r) return null;
    const q = clockwise(r);
    if (!gateQuad(q, W, H, { areaMin: 0.008, border: 4 }).ok) return null;
    if (cornerDrift(q, qPred) > maxDrift) return null;
    if (!shapeMatchesSlot(q, qPred)) return null;
    return q;
}
