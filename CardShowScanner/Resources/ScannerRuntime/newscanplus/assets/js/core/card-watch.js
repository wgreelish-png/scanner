/*
 * card-watch.js - lightweight shift-invariant card presence & transition watcher (pure JS, no OpenCV).
 *
 * Operates on tiny ~96 px long-side grayscale frames (~5k px) with reused typed arrays:
 *   - Searching: 1D row/col projection alignment separates handheld camera tremor from true blur/swipes.
 *   - Locked:    immutable 8x8 bilinear inner-ROI template (u,v in [0.14, 0.86]) matched directly against
 *                the original lock snapshot (zero cumulative random-walk drift), with +-5/+-10 deg tilt
 *                tolerance and 3-of-4 quadrant broad-change gating so border fingers never double-trigger.
 */
import { clockwise } from './geom.js';

export const WATCH_SIZE = 96;

const GRID = 8;
const N_PTS = GRID * GRID;
const INSET = 0.14;
const SHIFT_RANGE = 6;
const ROT_DEGS = [-10, -5, 5, 10];

const DEFAULTS = {
    wake: 12,
    depart: 20,
    strong: 32,
    calm: 7.5,
    ready: 8.5,
    content: 16,
    fastHit: 7,
    maxSpeed: 55,
    stableMs: 160,
    panWake: 0.20,
    panExit: 0.38,
    poseDeadzone: 2,
};

export function lumaFromImageData(img, reuse = null) {
    const w = img.width | 0;
    const h = img.height | 0;
    const n = w * h;
    const data = reuse && reuse.length === n ? reuse : new Uint8Array(n);
    const src = img.data;
    for (let i = 0, p = 0; i < n; i++, p += 4) {
        data[i] = (src[p] * 77 + src[p + 1] * 150 + src[p + 2] * 29) >> 8;
    }
    return { data, w, h };
}

function sampleBilinear(data, w, h, x, y) {
    const x0 = Math.floor(x);
    const y0 = Math.floor(y);
    if (x0 < 0 || y0 < 0 || x0 >= w - 1 || y0 >= h - 1) return -1;
    const fx = x - x0;
    const fy = y - y0;
    const row0 = y0 * w + x0;
    const row1 = row0 + w;
    const top = data[row0] + (data[row0 + 1] - data[row0]) * fx;
    const bot = data[row1] + (data[row1 + 1] - data[row1]) * fx;
    return top + (bot - top) * fy;
}

function buildTemplate(luma, quad, fw, fh) {
    const cw = clockwise(quad);
    const sx = luma.w / Math.max(1, fw);
    const sy = luma.h / Math.max(1, fh);
    const p = cw.map(([x, y]) => [x * sx, y * sy]);
    const ux = ((p[1][0] - p[0][0]) + (p[2][0] - p[3][0])) * 0.5;
    const uy = ((p[1][1] - p[0][1]) + (p[2][1] - p[3][1])) * 0.5;
    const vx = ((p[3][0] - p[0][0]) + (p[2][0] - p[1][0])) * 0.5;
    const vy = ((p[3][1] - p[0][1]) + (p[2][1] - p[1][1])) * 0.5;
    const cardW = Math.max(4, Math.hypot(ux, uy));
    const cardH = Math.max(4, Math.hypot(vx, vy));
    const uUnit = [ux / cardW, uy / cardW];
    const vUnit = [vx / cardH, vy / cardH];
    const cx = (p[0][0] + p[1][0] + p[2][0] + p[3][0]) * 0.25;
    const cy = (p[0][1] + p[1][1] + p[2][1] + p[3][1]) * 0.25;

    const pts = new Float32Array(N_PTS * 2);
    const ref = new Float32Array(N_PTS);
    const quadIdx = new Uint8Array(N_PTS);
    let valid = 0;
    let k = 0;
    for (let r = 0; r < GRID; r++) {
        const v = INSET + (1 - 2 * INSET) * ((r + 0.5) / GRID);
        for (let c = 0; c < GRID; c++) {
            const u = INSET + (1 - 2 * INSET) * ((c + 0.5) / GRID);
            const x = (1 - u) * (1 - v) * p[0][0] + u * (1 - v) * p[1][0] + u * v * p[2][0] + (1 - u) * v * p[3][0];
            const y = (1 - u) * (1 - v) * p[0][1] + u * (1 - v) * p[1][1] + u * v * p[2][1] + (1 - u) * v * p[3][1];
            pts[k * 2] = x;
            pts[k * 2 + 1] = y;
            quadIdx[k] = (r >= 4 ? 2 : 0) + (c >= 4 ? 1 : 0);
            const val = sampleBilinear(luma.data, luma.w, luma.h, x, y);
            ref[k] = val;
            if (val >= 0) valid++;
            k++;
        }
    }
    if (valid < N_PTS * 0.75) return null;

    const rotPts = ROT_DEGS.map((deg) => {
        const rad = (deg * Math.PI) / 180;
        const cs = Math.cos(rad);
        const sn = Math.sin(rad);
        const arr = new Float32Array(N_PTS * 2);
        for (let i = 0; i < N_PTS; i++) {
            const rx = pts[i * 2] - cx;
            const ry = pts[i * 2 + 1] - cy;
            arr[i * 2] = cx + rx * cs - ry * sn;
            arr[i * 2 + 1] = cy + rx * sn + ry * cs;
        }
        return arr;
    });

    return { pts, rotPts, ref, quadIdx, cardW, cardH, uUnit, vUnit, cx, cy };
}

function evalTemplate(luma, tpl, pts, dx, dy, scratch) {
    const { data, w, h } = luma;
    const { ref } = tpl;
    let sumR = 0;
    let sumC = 0;
    let n = 0;
    for (let i = 0; i < N_PTS; i++) {
        const rv = ref[i];
        if (rv < 0) {
            scratch[i] = NaN;
            continue;
        }
        const cv = sampleBilinear(data, w, h, pts[i * 2] + dx, pts[i * 2 + 1] + dy);
        if (cv < 0) {
            scratch[i] = NaN;
            continue;
        }
        scratch[i] = cv;
        sumR += rv;
        sumC += cv;
        n++;
    }
    if (n < N_PTS * 0.8) return null;
    const meanR = sumR / n;
    const meanC = sumC / n;
    let varR = 0;
    let varC = 0;
    for (let i = 0; i < N_PTS; i++) {
        const cv = scratch[i];
        if (Number.isNaN(cv)) continue;
        const dr = ref[i] - meanR;
        const dc = cv - meanC;
        varR += dr * dr;
        varC += dc * dc;
    }
    const stdR = Math.sqrt(varR / n);
    const stdC = Math.sqrt(varC / n);
    // Compensate moderate autofocus/exposure contrast shifts on the same card without masking
    // flat hands or an empty table covering a textured card.
    const gain = stdR >= 8 && stdC >= Math.max(6, stdR * 0.28)
        ? Math.max(0.55, Math.min(2.2, stdR / stdC))
        : 1;
    let acc = 0;
    const qAcc = [0, 0, 0, 0];
    const qCnt = [0, 0, 0, 0];
    for (let i = 0; i < N_PTS; i++) {
        const cv = scratch[i];
        if (Number.isNaN(cv)) continue;
        const ad = Math.abs((cv - meanC) * gain - (ref[i] - meanR));
        acc += ad;
        const qi = tpl.quadIdx[i];
        qAcc[qi] += ad;
        qCnt[qi]++;
    }
    return {
        err: acc / n,
        qErr: [
            qCnt[0] ? qAcc[0] / qCnt[0] : 255,
            qCnt[1] ? qAcc[1] / qCnt[1] : 255,
            qCnt[2] ? qAcc[2] / qCnt[2] : 255,
            qCnt[3] ? qAcc[3] / qCnt[3] : 255,
        ],
    };
}

function matchTemplate(luma, tpl, seedDx, seedDy, cfg, scratch, allowRot = true) {
    let best = null;
    let bestDx = seedDx;
    let bestDy = seedDy;
    const better = (cand, dx, dy) => {
        if (!cand) return false;
        if (!best) return true;
        if (cand.err < best.err - 0.15) return true;
        if (Math.abs(cand.err - best.err) <= 0.15) {
            return dx * dx + dy * dy < bestDx * bestDx + bestDy * bestDy;
        }
        return false;
    };

    const seedHit = evalTemplate(luma, tpl, tpl.pts, seedDx, seedDy, scratch);
    if (seedHit) {
        best = seedHit;
        if (seedHit.err < cfg.fastHit) {
            return { ...best, dx: seedDx, dy: seedDy, valid: true };
        }
    }

    const limX = Math.max(SHIFT_RANGE, Math.round(luma.w * 0.45));
    const limY = Math.max(SHIFT_RANGE, Math.round(luma.h * 0.45));
    // Always test immediate 1-px neighborhood around seed first (fast path for handheld micro-tremor).
    for (let dy = Math.max(-limY, seedDy - 1); dy <= Math.min(limY, seedDy + 1); dy++) {
        for (let dx = Math.max(-limX, seedDx - 1); dx <= Math.min(limX, seedDx + 1); dx++) {
            if (dx === seedDx && dy === seedDy) continue;
            const r = evalTemplate(luma, tpl, tpl.pts, dx, dy, scratch);
            if (better(r, dx, dy)) {
                best = r;
                bestDx = dx;
                bestDy = dy;
            }
        }
    }
    if (best && best.err < cfg.fastHit) {
        return { ...best, dx: bestDx, dy: bestDy, valid: true };
    }

    const minX = Math.max(-limX, seedDx - SHIFT_RANGE);
    const maxX = Math.min(limX, seedDx + SHIFT_RANGE);
    const minY = Math.max(-limY, seedDy - SHIFT_RANGE);
    const maxY = Math.min(limY, seedDy + SHIFT_RANGE);

    for (let dy = minY; dy <= maxY; dy += 2) {
        for (let dx = minX; dx <= maxX; dx += 2) {
            if (dx === seedDx && dy === seedDy) continue;
            const r = evalTemplate(luma, tpl, tpl.pts, dx, dy, scratch);
            if (better(r, dx, dy)) {
                best = r;
                bestDx = dx;
                bestDy = dy;
            }
        }
    }
    if (best) {
        const fx0 = Math.max(-limX, bestDx - 1);
        const fx1 = Math.min(limX, bestDx + 1);
        const fy0 = Math.max(-limY, bestDy - 1);
        const fy1 = Math.min(limY, bestDy + 1);
        for (let dy = fy0; dy <= fy1; dy++) {
            for (let dx = fx0; dx <= fx1; dx++) {
                if (dx === bestDx && dy === bestDy) continue;
                const r = evalTemplate(luma, tpl, tpl.pts, dx, dy, scratch);
                if (better(r, dx, dy)) {
                    best = r;
                    bestDx = dx;
                    bestDy = dy;
                }
            }
        }
    }
    if (allowRot && (!best || best.err >= cfg.wake)) {
        const rdx = best ? bestDx : seedDx;
        const rdy = best ? bestDy : seedDy;
        for (const rpts of tpl.rotPts) {
            const r = evalTemplate(luma, tpl, rpts, rdx, rdy, scratch);
            if (r && (!best || r.err < best.err - 0.15)) {
                best = r;
                bestDx = rdx;
                bestDy = rdy;
            }
        }
    }
    if (!best) return { err: 255, qErr: [255, 255, 255, 255], dx: seedDx, dy: seedDy, valid: false };
    return { ...best, dx: bestDx, dy: bestDy, valid: true };
}

function bestShift1D(a, b, len, maxShift) {
    let bestS = 0;
    let bestErr = Infinity;
    for (let s = -maxShift; s <= maxShift; s++) {
        const i0 = Math.max(0, -s);
        const i1 = Math.min(len, len - s);
        const cnt = i1 - i0;
        if (cnt <= 4) continue;
        let sum = 0;
        for (let i = i0; i < i1; i++) sum += a[i + s] - b[i];
        const mu = sum / cnt;
        let err = 0;
        for (let i = i0; i < i1; i++) err += Math.abs(a[i + s] - b[i] - mu);
        const avg = err / cnt;
        if (avg < bestErr - 0.05 || (Math.abs(avg - bestErr) <= 0.05 && Math.abs(s) < Math.abs(bestS))) {
            bestErr = avg;
            bestS = s;
        }
    }
    return bestS;
}

export function createCardWatcher(opts = {}) {
    const cfg = { ...DEFAULTS, ...opts };
    let bufA = null;
    let bufB = null;
    let useA = true;
    let prev = null;
    let cur = null;
    let prevT = -Infinity;
    let prevCol = null;
    let prevRow = null;
    let colA = null;
    let colB = null;
    let rowA = null;
    let rowB = null;
    const scratch = new Float32Array(N_PTS);

    let lock = null;
    let calmSince = 0;

    function fillProjections(luma, colOut, rowOut) {
        const { data, w, h } = luma;
        const col = colOut && colOut.length === w ? colOut : new Float32Array(w);
        const row = rowOut && rowOut.length === h ? rowOut : new Float32Array(h);
        col.fill(0);
        row.fill(0);
        for (let y = 0; y < h; y++) {
            const base = y * w;
            let rs = 0;
            for (let x = 0; x < w; x++) {
                const v = data[base + x];
                rs += v;
                col[x] += v;
            }
            row[y] = rs / w;
        }
        for (let x = 0; x < w; x++) col[x] /= h;
        return [col, row];
    }

    function compensatedDiff(a, b, dx, dy) {
        const { w, h } = a;
        const x0 = Math.max(0, -dx);
        const x1 = Math.min(w, w - dx);
        const y0 = Math.max(0, -dy);
        const y1 = Math.min(h, h - dy);
        let sum = 0;
        let n = 0;
        for (let y = y0; y < y1; y++) {
            const ra = (y + dy) * w;
            const rb = y * w;
            for (let x = x0; x < x1; x++) {
                sum += a.data[ra + x + dx] - b.data[rb + x];
                n++;
            }
        }
        if (!n) return 255;
        const mu = sum / n;
        let acc = 0;
        for (let y = y0; y < y1; y++) {
            const ra = (y + dy) * w;
            const rb = y * w;
            for (let x = x0; x < x1; x++) {
                acc += Math.abs(a.data[ra + x + dx] - b.data[rb + x] - mu);
            }
        }
        return acc / n;
    }

    function update(img, t = performance.now()) {
        const target = useA ? bufA : bufB;
        const next = lumaFromImageData(img, target);
        const [col, row] = fillProjections(next, useA ? colA : colB, useA ? rowA : rowB);
        if (useA) {
            bufA = next.data;
            colA = col;
            rowA = row;
        } else {
            bufB = next.data;
            colB = col;
            rowB = row;
        }
        useA = !useA;

        const firstFrame = !cur || cur.w !== next.w || cur.h !== next.h;

        let fdx = 0;
        let fdy = 0;
        let frameRes = 0;
        let speed = 0;

        if (!firstFrame) {
            const dtSec = Math.max(0.015, Math.min(0.5, (t - prevT) / 1000));
            fdx = bestShift1D(col, prevCol, next.w, SHIFT_RANGE);
            fdy = bestShift1D(row, prevRow, next.h, SHIFT_RANGE);
            frameRes = compensatedDiff(next, cur, fdx, fdy);
            speed = Math.hypot(fdx, fdy) / dtSec;
        }

        prev = cur;
        cur = next;
        prevCol = col;
        prevRow = row;
        prevT = t;

        const ready = firstFrame || (frameRes < cfg.ready && speed <= cfg.maxSpeed);
        const calm = !firstFrame && frameRes < cfg.calm && speed <= cfg.maxSpeed;
        if (calm) {
            if (!calmSince) calmSince = t;
        } else {
            calmSince = 0;
        }
        const calmMs = calm && calmSince ? Math.max(0, t - calmSince) : 0;
        const stable = calm && calmMs >= cfg.stableMs;
        const sceneChanged = !firstFrame && (frameRes >= 14 || Math.hypot(fdx, fdy) >= 4);

        const out = {
            ready,
            calm,
            stable,
            calmMs,
            wake: false,
            sceneChanged,
            flip: false,
            panConfirmed: false,
            contentChanged: false,
            poseChanged: false,
            dx: 0,
            dy: 0,
            fdx,
            fdy,
            frameRes,
            lockE: 0,
            w: next.w,
            h: next.h,
        };

        if (!lock) return out;

        const m = matchTemplate(cur, lock.tpl, lock.dx, lock.dy, cfg, scratch, true);
        out.lockE = m.err;
        if (m.valid && m.err < cfg.depart) {
            lock.dx = m.dx;
            lock.dy = m.dy;
        }

        const qDepart = m.qErr.filter((e) => e >= cfg.depart).length;
        const qStrong = m.qErr.filter((e) => e >= cfg.strong).length;
        const qContent = m.qErr.filter((e) => e >= cfg.content).length;
        const uShift = (m.dx * lock.tpl.uUnit[0] + m.dy * lock.tpl.uUnit[1]) / lock.tpl.cardW;
        const vShift = (m.dx * lock.tpl.vUnit[0] + m.dy * lock.tpl.vUnit[1]) / lock.tpl.cardH;
        const panFrac = Math.hypot(uShift, vShift);

        out.wake = !m.valid || m.err >= cfg.wake || frameRes >= cfg.wake || panFrac >= cfg.panWake;

        if (!m.valid || (m.err >= cfg.strong && qStrong >= 3)) {
            out.flip = true;
            lock.departStreak = 0;
        } else if (m.err >= cfg.depart && qDepart >= 3) {
            lock.departStreak++;
            if (lock.departStreak >= 2) {
                out.flip = true;
                lock.departStreak = 0;
            }
        } else {
            lock.departStreak = 0;
        }

        if (!out.flip) {
            if (panFrac >= cfg.panExit) {
                lock.panStreak++;
                if (lock.panStreak >= 2) lock.panOut = true;
            } else if (panFrac < cfg.panWake) {
                lock.panStreak = 0;
                lock.panOut = false;
            }
            if (lock.panOut && calm) {
                out.panConfirmed = true;
                lock.panOut = false;
                lock.panStreak = 0;
            }
        }

        if (!out.flip && !out.panConfirmed) {
            if (calm && m.err >= cfg.content && qContent >= 2) {
                lock.contentStreak++;
                if (lock.contentStreak >= 2) {
                    out.contentChanged = true;
                    lock.contentStreak = 0;
                }
            } else if (m.err < cfg.content) {
                lock.contentStreak = 0;
            }
        }

        if (m.valid && m.err < cfg.wake) {
            if (Math.hypot(m.dx - lock.dispDx, m.dy - lock.dispDy) >= cfg.poseDeadzone) {
                if (lock.poseStreak > 0 && Math.hypot(m.dx - lock.pendDx, m.dy - lock.pendDy) <= 1) {
                    lock.poseStreak++;
                } else {
                    lock.pendDx = m.dx;
                    lock.pendDy = m.dy;
                    lock.poseStreak = 1;
                }
                if (lock.poseStreak >= 2) {
                    lock.dispDx = m.dx;
                    lock.dispDy = m.dy;
                    lock.poseStreak = 0;
                    out.poseChanged = true;
                }
            } else {
                lock.poseStreak = 0;
            }
        }
        out.dx = lock.dispDx;
        out.dy = lock.dispDy;
        return out;
    }

    function snapshot() {
        if (!cur) return null;
        return { data: cur.data.slice(), w: cur.w, h: cur.h };
    }

    function anchor(capLuma, quad, fw, fh) {
        const src = capLuma || cur;
        if (!src || !quad) {
            lock = null;
            return false;
        }
        const tpl = buildTemplate(src, quad, fw, fh);
        if (!tpl) {
            lock = null;
            return false;
        }
        lock = {
            tpl,
            dx: 0,
            dy: 0,
            dispDx: 0,
            dispDy: 0,
            pendDx: 0,
            pendDy: 0,
            departStreak: 0,
            panStreak: 0,
            panOut: false,
            contentStreak: 0,
            poseStreak: 0,
        };
        return true;
    }

    function validate(capLuma, quad, fw, fh, seedDx = 0, seedDy = 0) {
        if (!capLuma || !cur || !quad) return 'ok';
        if (capLuma.w !== cur.w || capLuma.h !== cur.h) return 'ok';
        const tpl = buildTemplate(capLuma, quad, fw, fh);
        if (!tpl) return 'ok';
        const sx = Math.round(seedDx) | 0;
        const sy = Math.round(seedDy) | 0;
        let m = matchTemplate(cur, tpl, sx, sy, cfg, scratch, true);
        if ((sx || sy) && (!m.valid || m.err >= cfg.depart)) {
            const m0 = matchTemplate(cur, tpl, 0, 0, cfg, scratch, true);
            if (m0.valid && (!m.valid || m0.err < m.err)) m = m0;
        }
        if (!m.valid) return 'departed';
        const qStrong = m.qErr.filter((e) => e >= cfg.strong).length;
        const qDepart = m.qErr.filter((e) => e >= cfg.depart).length;
        if (m.err >= cfg.strong && qStrong >= 3) return 'departed';
        if (m.err >= cfg.depart && qDepart >= 3) return 'uncertain';
        return 'ok';
    }

    function trackedCenter() {
        if (!lock || !cur) return null;
        return {
            x: (lock.tpl.cx + lock.dx) / cur.w,
            y: (lock.tpl.cy + lock.dy) / cur.h,
            diag: Math.hypot(lock.tpl.cardW / cur.w, lock.tpl.cardH / cur.h),
        };
    }

    function clearLock() {
        lock = null;
    }

    function reset() {
        lock = null;
        calmSince = 0;
        prev = null;
        cur = null;
        prevCol = null;
        prevRow = null;
        prevT = -Infinity;
    }

    return { update, snapshot, anchor, validate, trackedCenter, clearLock, reset };
}
