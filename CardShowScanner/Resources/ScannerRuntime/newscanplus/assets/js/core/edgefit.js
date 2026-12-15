/*
 * edgefit.js - full-resolution quad refinement (port of lab methods.refine_edgefit / pipeline.edge_support).
 *
 * Exports
 *   grayImage(mat) -> {data: Uint8Array, w, h}        copy of a CV_8UC1 Mat (safe across WASM heap growth)
 *   refineEdgefit(gray, q, {search=0.02, passes=2, nSamples=48, cornerExcl=0.1, peakRel=0.5}) -> q (clockwise)
 *       Per side: 3 averaged normal profiles at nSamples points (corner zones excluded), nearest gradient
 *       peak >= peakRel * row max of the dominant polarity, Huber line fit with outlier rejection, intersect.
 *       Returns the input quad when a pass diverges (> 3x search radius); strict: null if the first pass does.
 *   edgeSupport(gray, q, {n=64, excl=0.1, step=12, rel=0.1, floor=5, taps=3}) -> 0..1
 *       fraction of perimeter samples whose inside/outside step (taps averaged along the side, dominant polarity)
 *       beats min(step, max(floor, rel * local mean)): 12 levels on bright scenes, down to 5 on dark ones
 *       (black border on a dark table). 0 when any side is under 15%. rel=0, taps=1 = the original fixed >12 test.
 *   includeWhiteBorder(gray, q) -> q | null
 *       When q sits on the black rule inside a white border, returns q grown to the outer edge of that
 *       ring. Null if the border is already inside q, or the outside is not a short white band.
 *   interiorContrast(gray, q) -> gray std over a 10x14 grid inside the quad (12% margin); empty sleeves and
 *       bare table patches are flat, cards are not
 * gray: {data, w, h}. Uses cv.fitLine (DIST_HUBER) to match the lab/OpenCV fit exactly.
 */
import { cv } from './cv.js';
import { clockwise, lineIntersect } from './geom.js';

const GK = [0.05448868454964294, 0.24420134200323332, 0.40261994689424746, 0.24420134200323332, 0.05448868454964294];

export function grayImage(mat) {
  return { data: new Uint8Array(mat.data), w: mat.cols, h: mat.rows };
}

function sample(g, x, y) {
  const { data, w, h } = g;
  if (x < 0) x = 0; else if (x > w - 1) x = w - 1;
  if (y < 0) y = 0; else if (y > h - 1) y = h - 1;
  const x0 = Math.floor(x), y0 = Math.floor(y);
  const x1 = x0 + 1 < w ? x0 + 1 : x0, y1 = y0 + 1 < h ? y0 + 1 : y0;
  const fx = x - x0, fy = y - y0;
  const r0 = y0 * w, r1 = y1 * w;
  const top = data[r0 + x0] + (data[r0 + x1] - data[r0 + x0]) * fx;
  const bot = data[r1 + x0] + (data[r1 + x1] - data[r1 + x0]) * fx;
  return top + (bot - top) * fy;
}

function median(arr) {
  const s = Float64Array.from(arr).sort();
  const n = s.length;
  if (!n) return 0;
  return n % 2 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2;
}

function linspace(a, b, n) {
  const out = new Float64Array(n);
  if (n === 1) { out[0] = a; return out; }
  for (let i = 0; i < n; i++) out[i] = a + ((b - a) * i) / (n - 1);
  return out;
}

function fitLineHuber(pts) {
  const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
  if (ncv?.fitLineHuber) {
    const f32 = new Float32Array(pts.length * 2);
    for (let i = 0; i < pts.length; i++) {
      f32[i * 2] = pts[i][0];
      f32[i * 2 + 1] = pts[i][1];
    }
    const f = ncv.fitLineHuber(f32);
    return [[f[2], f[3]], [f[0], f[1]]];
  }
  const m = cv.matFromArray(pts.length, 1, cv.CV_32FC2, pts.flat());
  const line = new cv.Mat();
  try {
    cv.fitLine(m, line, cv.DIST_HUBER, 0, 0.01, 0.01);
    const f = line.data32F;
    return [[f[2], f[3]], [f[0], f[1]]];
  } finally {
    m.delete(); line.delete();
  }
}

function sideFrame(q, m, c) {
  const a = q[m], b = q[(m + 1) % 4];
  let dx = b[0] - a[0], dy = b[1] - a[1];
  const L = Math.hypot(dx, dy);
  dx /= L; dy /= L;
  let nx = -dy, ny = dx;
  if ((c[0] - a[0]) * nx + (c[1] - a[1]) * ny > 0) { nx = -nx; ny = -ny; }
  return { a, d: [dx, dy], n: [nx, ny], L };
}

function fitSide(g, q, m, c, rad, nSamples, cornerExcl, peakRel) {
  const { a, d, n, L } = sideFrame(q, m, c);
  const S = Math.trunc(Math.max(6, rad)) * 2 + 1;
  const offs = linspace(-rad, rad, S);
  const ts = linspace(cornerExcl, 1 - cornerExcl, nSamples);
  const prof = new Float64Array(nSamples * S);
  for (let i = 0; i < nSamples; i++) {
    const bx = a[0] + ts[i] * L * d[0], by = a[1] + ts[i] * L * d[1];
    for (let j = 0; j < S; j++) {
      let v = 0;
      for (let tang = -1; tang <= 1; tang++) {
        v += sample(g, bx + offs[j] * n[0] + tang * d[0], by + offs[j] * n[1] + tang * d[1]);
      }
      prof[i * S + j] = v / 3;
    }
  }
  const blur = new Float64Array(nSamples * S);
  for (let i = 0; i < nSamples; i++) {
    for (let j = 0; j < S; j++) {
      let v = 0;
      for (let t = -2; t <= 2; t++) {
        let jj = j + t;
        if (jj < 0) jj = -jj; else if (jj >= S) jj = 2 * S - 2 - jj;
        v += GK[t + 2] * prof[i * S + jj];
      }
      blur[i * S + j] = v;
    }
  }
  const grad = new Float64Array(nSamples * S);
  for (let i = 0; i < nSamples; i++) {
    const r = i * S;
    grad[r] = blur[r + 1] - blur[r];
    grad[r + S - 1] = blur[r + S - 1] - blur[r + S - 2];
    for (let j = 1; j < S - 1; j++) grad[r + j] = (blur[r + j + 1] - blur[r + j - 1]) / 2;
  }
  const peakSigns = new Float64Array(nSamples);
  for (let i = 0; i < nSamples; i++) {
    let bj = 0;
    for (let j = 1; j < S; j++) if (Math.abs(grad[i * S + j]) > Math.abs(grad[i * S + bj])) bj = j;
    peakSigns[i] = grad[i * S + bj];
  }
  let pol = Math.sign(median(peakSigns));
  if (pol === 0) pol = 1;

  const pts = [];
  const strength = new Float64Array(nSamples);
  const step = offs[1] - offs[0];
  for (let i = 0; i < nSamples; i++) {
    const r = i * S;
    let mx = -Infinity, amx = 0;
    for (let j = 0; j < S; j++) {
      const v = grad[r + j] * pol;
      if (v > mx) { mx = v; amx = j; }
    }
    let k = -1, best = Infinity;
    if (mx > 0) {
      for (let j = 1; j < S - 1; j++) {
        const v = grad[r + j] * pol;
        if (v >= grad[r + j - 1] * pol && v >= grad[r + j + 1] * pol && v >= peakRel * mx) {
          const dd = Math.abs(offs[j]);
          if (dd < best) { best = dd; k = j; }
        }
      }
    }
    if (k < 0) k = amx;
    strength[i] = grad[r + k] * pol;
    const kk = Math.min(Math.max(k, 1), S - 2);
    const y0 = grad[r + kk - 1] * pol, y1 = grad[r + kk] * pol, y2 = grad[r + kk + 1] * pol;
    const den = y0 - 2 * y1 + y2;
    const sub = Math.abs(den) > 1e-6 ? (0.5 * (y0 - y2)) / den : 0;
    const off = offs[0] + (kk + Math.max(-1, Math.min(1, sub))) * step;
    const bx = a[0] + ts[i] * L * d[0], by = a[1] + ts[i] * L * d[1];
    pts.push([bx + off * n[0], by + off * n[1]]);
  }
  const thr = Math.max(2.0, 0.25 * median(strength));
  let good = pts.filter((_, i) => strength[i] > thr);
  if (good.length < 6) return [a, d];
  let line = null;
  for (let it = 0; it < 3; it++) {
    line = fitLineHuber(good);
    const [pp, dd] = line;
    const res = good.map((p) => Math.abs((p[0] - pp[0]) * -dd[1] + (p[1] - pp[1]) * dd[0]));
    const t = Math.max(1.0, 2.5 * median(res));
    const keep = good.filter((_, i) => res[i] < t);
    if (keep.length === good.length || keep.length < 6) break;
    good = keep;
  }
  return line;
}

export function refineEdgefit(g, q0, { search = 0.02, passes = 2, nSamples = 48, cornerExcl = 0.1, peakRel = 0.5, strict = false } = {}) {
  if (!q0) return null;
  const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
  if (ncv?.refineEdgefit && g?.data && g.w && g.h) {
    const qf = new Float64Array([q0[0][0], q0[0][1], q0[1][0], q0[1][1], q0[2][0], q0[2][1], q0[3][0], q0[3][1]]);
    const r = ncv.refineEdgefit(g.data, g.w, g.h, qf, search, passes, nSamples, cornerExcl, peakRel, strict ? 1 : 0);
    if (!r) return null;
    return [[r[0], r[1]], [r[2], r[3]], [r[4], r[5]], [r[6], r[7]]];
  }
  let q = q0.map((p) => [p[0], p[1]]);
  const c = [(q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4, (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4];
  let rad = (search * (Math.hypot(q[2][0] - q[0][0], q[2][1] - q[0][1]) + Math.hypot(q[3][0] - q[1][0], q[3][1] - q[1][1]))) / 2;
  for (let p = 0; p < passes; p++) {
    const lines = [0, 1, 2, 3].map((m) => fitSide(g, q, m, c, rad, nSamples, cornerExcl, peakRel));
    const nq = [0, 1, 2, 3].map((m) => lineIntersect(lines[(m + 3) % 4], lines[m]));
    if (nq.some((x) => x === null)) return strict && !p ? null : q;
    let drift = 0;
    for (let i = 0; i < 4; i++) drift = Math.max(drift, Math.hypot(nq[i][0] - q[i][0], nq[i][1] - q[i][1]));
    if (drift > 3 * rad) return strict && !p ? null : q;
    q = nq;
    rad *= 0.4;
  }
  return clockwise(q);
}

export function edgeSupport(g, q, { n = 64, excl = 0.1, step = 12, rel = 0.1, floor = 5, taps = 3 } = {}) {
  const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
  if (ncv?.edgeSupport && g?.data && g.w && g.h) {
    const qf = new Float64Array([q[0][0], q[0][1], q[1][0], q[1][1], q[2][0], q[2][1], q[3][0], q[3][1]]);
    return ncv.edgeSupport(g.data, g.w, g.h, qf, n, excl, step, rel, floor, taps);
  }
  const c = [(q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4, (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4];
  const sup = [];
  const tr = (taps - 1) / 2;
  for (let m = 0; m < 4; m++) {
    const { a, d, n: nr, L } = sideFrame(q, m, c);
    const o = Math.max(2.0, 0.004 * L);
    const diff = new Float64Array(n);
    const thr = new Float64Array(n);
    const ts = linspace(excl, 1 - excl, n);
    for (let i = 0; i < n; i++) {
      const px = a[0] + ts[i] * L * d[0], py = a[1] + ts[i] * L * d[1];
      let vi = 0, vo = 0;
      for (let k = -tr; k <= tr; k++) {
        const tx = px + k * 1.5 * d[0], ty = py + k * 1.5 * d[1];
        vi += sample(g, tx - nr[0] * o, ty - nr[1] * o);
        vo += sample(g, tx + nr[0] * o, ty + nr[1] * o);
      }
      vi /= taps; vo /= taps;
      diff[i] = vi - vo;
      thr[i] = rel ? Math.min(step, Math.max(rel * 0.5 * (vi + vo), floor)) : step;
    }
    const pol = Math.sign(median(diff)) || 1;
    let cnt = 0;
    for (let i = 0; i < n; i++) if (diff[i] * pol > thr[i]) cnt++;
    sup.push(cnt / n);
  }
  const mean = sup.reduce((s, v) => s + v, 0) / 4;
  return Math.min(...sup) > 0.15 ? mean : 0;
}

/**
 * True when >= 3 sides of q have a uniform dark card border just inside the quad edge
 * (e.g. a black-bordered card whose quad already sits on the outer card edge rather than
 * on the thin black rule inside a white border).
 */
export function hasThickDarkBorder(g, q) {
  if (!g?.data || !q || q.length !== 4) return false;
  const c = [(q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4, (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4];
  let minL = Infinity;
  const frames = [0, 1, 2, 3].map((m) => {
    const f = sideFrame(q, m, c);
    minL = Math.min(minL, f.L);
    return f;
  });
  if (!(minL > 40)) return false;
  const d0 = 0.008 * minL;
  const d1 = 0.025 * minL;
  const steps = 4;
  let darkSides = 0;
  for (let m = 0; m < 4; m++) {
    const { a, d, n, L } = frames[m];
    const vals = [];
    for (const t of [0.28, 0.5, 0.72]) {
      const bx = a[0] + t * L * d[0], by = a[1] + t * L * d[1];
      for (let k = 0; k <= steps; k++) {
        const dist = d0 + ((d1 - d0) * k) / steps;
        vals.push(sample(g, bx - n[0] * dist, by - n[1] * dist));
      }
    }
    let lo = Infinity, hi = -Infinity;
    for (const v of vals) {
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }
    if (median(vals) < 65 && hi - lo < 28) darkSides++;
  }
  return darkSides >= 3;
}

/**
 * Quad that stops on the black rule just inside a white border, grown to the outer edge of that
 * white ring. Null when the quad already includes the border, the outside is not a short white
 * band (black border, white table, background), or fewer than three sides agree.
 * The ring is the white of a Revised / Unlimited / Fourth card: about 2–6.5% of the short side,
 * bright, then a drop into the background. A black border has no such band.
 */
export function includeWhiteBorder(g, q) {
  if (!g?.data || !q || q.length !== 4) return null;
  const c = [(q[0][0] + q[1][0] + q[2][0] + q[3][0]) / 4, (q[0][1] + q[1][1] + q[2][1] + q[3][1]) / 4];
  let minL = Infinity;
  const frames = [0, 1, 2, 3].map((m) => {
    const f = sideFrame(q, m, c);
    minL = Math.min(minL, f.L);
    return f;
  });
  if (!(minL > 40)) return null;
  const minBand = 0.02 * minL;
  const maxBand = 0.068 * minL;
  const sides = [];
  for (let m = 0; m < 4; m++) {
    const { a, d, n, L } = frames[m];
    const widths = [];
    for (const t of [0.28, 0.5, 0.72]) {
      const w = whiteBand(g, a[0] + t * L * d[0], a[1] + t * L * d[1], n, minBand, maxBand);
      if (w > 0) widths.push(w);
    }
    if (widths.length < 2) continue;
    widths.sort((x, y) => x - y);
    sides.push({ m, n, w: widths[1] });
  }
  if (sides.length < 3) return null;
  const ws = sides.map((s) => s.w).sort((a, b) => a - b);
  const lo = ws[0];
  const hi = ws[ws.length - 1];
  if (hi > lo * 1.65) return null;
  const shift = [[0, 0], [0, 0], [0, 0], [0, 0]];
  for (const { m, n, w } of sides) {
    const j = (m + 1) % 4;
    shift[m][0] += n[0] * w; shift[m][1] += n[1] * w;
    shift[j][0] += n[0] * w; shift[j][1] += n[1] * w;
  }
  return clockwise(q.map((p, i) => [p[0] + shift[i][0], p[1] + shift[i][1]]));
}

// Width of a white border just outside (x, y), along outward normal n. 0 when this edge is not
// the inner rule of a white-border card.
function whiteBand(g, x, y, n, minBand, maxBand) {
  let minRule = Infinity;
  for (let t = -3; t <= 4; t++) {
    const v = sample(g, x + n[0] * t, y + n[1] * t);
    if (v < minRule) minRule = v;
  }
  const in8 = sample(g, x - n[0] * 8, y - n[1] * 8);
  if (in8 >= 170 && minRule >= 115) return 0;
  let start = -1;
  for (let t = 0; t <= 8; t++) {
    const v = sample(g, x + n[0] * t, y + n[1] * t);
    if (v >= 180 || (v >= 160 && minRule <= 100 && v - minRule >= 45)) { start = t; break; }
  }
  if (start < 0) return 0;
  const limit = Math.ceil(maxBand) + start + 4;
  let end = start;
  let sum = 0;
  let cnt = 0;
  for (let t = start; t <= limit; t++) {
    const L = sample(g, x + n[0] * t, y + n[1] * t);
    if (cnt >= 3 && L < sum / cnt - 26) { end = t; break; }
    sum += L;
    cnt++;
    end = t + 1;
  }
  const width = end - start;
  if (width < minBand || width > maxBand || cnt < 3) return 0;
  const ringMean = sum / cnt;
  const after = sample(g, x + n[0] * (end + 1), y + n[1] * (end + 1));
  const dropAfter = ringMean >= 210 ? 16 : 20;
  if (after > ringMean - dropAfter) return 0;
  return end - 1;
}

export function interiorContrast(g, q, { nu = 10, nv = 14, margin = 0.12 } = {}) {
  let s = 0, s2 = 0;
  for (let j = 0; j < nv; j++) {
    const v = margin + ((1 - 2 * margin) * j) / (nv - 1);
    for (let i = 0; i < nu; i++) {
      const u = margin + ((1 - 2 * margin) * i) / (nu - 1);
      const x = (1 - v) * ((1 - u) * q[0][0] + u * q[1][0]) + v * ((1 - u) * q[3][0] + u * q[2][0]);
      const y = (1 - v) * ((1 - u) * q[0][1] + u * q[1][1]) + v * ((1 - u) * q[3][1] + u * q[2][1]);
      const p = sample(g, x, y);
      s += p; s2 += p * p;
    }
  }
  const n = nu * nv, m = s / n;
  return Math.sqrt(Math.max(0, s2 / n - m * m));
}
