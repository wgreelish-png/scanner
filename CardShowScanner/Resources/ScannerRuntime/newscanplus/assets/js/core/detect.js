/*
 * detect.js - card quad candidates (port of lab pipeline.candidates + refine_all) and a per-frame fast quad.
 *
 * Exports
 *   SOLID = 0.5   edge support (edgefit.edgeSupport) at which a gated quad counts as "a card is here"
 *   detectCandidates(frame, {det=480, maxCands=8, refine=true, expand=true, lsd=true}) ->
 *       {cands: [{quad, base, orient, support}], quads: q[], support: number[], present, raw, rejected, lsd,
 *        ms: {cand, refine, lsd, total}}
 *     lsd: true = LSD always a source; false = never; 'auto' = contours only, and the result carries
 *     withLSD() -> the same detection with the LSD quads added (contours and refits reused; ms covers the added
 *     work only). The live scan calls it when the contour-only frame shows no card or is not accepted: LSD often
 *     adds the winning quad (outer edge, tighter fit) even when contour quads look solid, so it is deferred, not
 *     predicted.
 *     frame: CV_8UC4 RGBA (or RGB) Mat, long side ~1280 (refinement runs at this resolution).
 *     Every raw quad is edge-fitted; the refined quad (else the raw one) must pass geom.gateQuad or it is
 *     dropped (rejected counts those). Ranked by edge support x geometry; when the top quad has a solid nested
 *     partner (outer edge vs inner frame) it is moved to second place so both reach the hash vote.
 *     white border: when the top quad stops on the black rule inside a white border, it is replaced by the
 *     quad grown to the outer edge of that ring (includeWhiteBorder). The blind EXPAND is then skipped, so a
 *     Revised / Unlimited / Fourth card is hashed with its white border. A black border has no such ring.
 *     expand: the top quad, when solid and not already grown to a white border, is also grown by EXPAND
 *     (black border width of an inner-frame fit) and re-fitted with a tight search; that extrapolated outer
 *     edge goes second. It needs no edge support of its own (a black border on a dark table has none) and
 *     never makes a frame "present" by itself.
 *     quads/support: ranked clockwise quads with support >= CAND_MIN plus the extrapolated one (all hashed).
 *     cands: card-order (TL,TR,BR,BL) quads, <= maxCands (+2 when the extrapolated quad is in), two orientation
 *       hypotheses per quad, 180 deg apart (portrait 0/180, landscape both 90s); the hash vote picks.
 *     present: some gated quad has support >= SOLID and interior contrast >= CONTRAST_MIN (an empty sleeve or a
 *     bare table patch is flat inside). Callers must not match or show a card otherwise.
 *   trackCandidates(frame, seeds: q[] card order, {drift=0.04}) -> detectCandidates shape (+ tracked: true) | null
 *     re-fits last frame's quads only (no frame-wide search); null when the first seed no longer fits.
 *   rawCandidates(frame, det=480, grayFull?, {lsd=true}) -> q[]   unrefined deduped candidates (frame coords,
 *     clockwise);  lsdCandidates(grayFull, det=480) -> q[]   the LSD source alone
 *   fastQuad(frame, {det=320}) -> q | null  CLAHE+Canny contour pass (Otsu fallback) for the live overlay; only
 *     a gated quad with support >= SOLID is returned. Pass a frame already <= ~350 px long (frame.js
 *     grabSmall) to skip the resize; quad is in that frame's coordinates.
 * Sources: CLAHE+Canny contours, saturation-Canny contours, Otsu (both polarities), LSD when available.
 * All Mats are freed before return; the frame is not modified.
 */
import { cv, features } from './cv.js';
import { clockwise, cornerDrift, gateQuad, lineIntersect, orientVariants, plausible, polyArea, quadScore, roll, scaleQuad } from './geom.js';
import { edgeSupport, grayImage, hasThickDarkBorder, includeWhiteBorder, interiorContrast, refineEdgefit } from './edgefit.js';
import { linesToQuads, lsdSegments } from './lines.js';

export const SOLID = 0.5;
const CAND_MIN = 0.3;
const CONTRAST_MIN = 8;
const EXPAND = 0.095;
const MULTI_AREA_MIN = 0.008;
const MULTI_CONTOUR_MIN = 0.007;
const now = () => (typeof performance !== 'undefined' ? performance.now() : Date.now());

class Scope {
  constructor() { this.m = []; }
  mat(...a) { const m = new cv.Mat(...a); this.m.push(m); return m; }
  add(m) { this.m.push(m); return m; }
  free() { for (const m of this.m) { try { m.delete(); } catch (_) { /* already freed */ } } this.m = []; }
}

function toGray(src, dst) {
  const ch = src.channels();
  if (ch === 4) cv.cvtColor(src, dst, cv.COLOR_RGBA2GRAY);
  else if (ch === 3) cv.cvtColor(src, dst, cv.COLOR_RGB2GRAY);
  else src.copyTo(dst);
}

function resizeLong(src, dst, L) {
  const s = L / Math.max(src.cols, src.rows);
  if (Math.abs(s - 1) < 1e-3) { src.copyTo(dst); return 1; }
  cv.resize(src, dst, new cv.Size(0, 0), s, s, cv.INTER_AREA);
  return s;
}

function median8(mat) {
  const d = mat.data, n = d.length, hist = new Uint32Array(256);
  for (let i = 0; i < n; i++) hist[d[i]]++;
  const at = (k) => { let c = 0; for (let v = 0; v < 256; v++) { c += hist[v]; if (c > k) return v; } return 255; };
  return n % 2 ? at((n - 1) / 2) : (at(n / 2 - 1) + at(n / 2)) / 2;
}

function edges(S, gray) {
  const g = S.mat();
  const clahe = new cv.CLAHE(2.0, new cv.Size(8, 8));
  try { clahe.apply(gray, g); } finally { clahe.delete(); }
  cv.GaussianBlur(g, g, new cv.Size(5, 5), 0);
  const med = median8(g);
  const e = S.mat(), e2 = S.mat();
  cv.Canny(g, e, Math.trunc(Math.max(10, 0.4 * med)), Math.trunc(Math.min(255, 1.0 * med + 30)));
  cv.Canny(g, e2, 30, 90);
  cv.bitwise_or(e, e2, e);
  return e;
}

function readPts(m) {
  const d = m.data32S, out = [];
  for (let i = 0; i < m.rows; i++) out.push([d[i * 2], d[i * 2 + 1]]);
  return out;
}

function contourToQuad(c) {
  const hull = new cv.Mat();
  const approx = new cv.Mat();
  try {
    cv.convexHull(c, hull, false, true);
    const peri = cv.arcLength(hull, true);
    for (const eps of [0.01, 0.015, 0.02, 0.03, 0.04, 0.05, 0.07]) {
      cv.approxPolyDP(hull, approx, eps * peri, true);
      if (approx.rows === 4) return { q: clockwise(readPts(approx)), hullArea: cv.contourArea(hull) };
      if (approx.rows < 4) break;
    }
    const pts = cv.RotatedRect.points(cv.minAreaRect(c)).map((p) => [p.x, p.y]);
    return { q: clockwise(pts), hullArea: cv.contourArea(hull) };
  } finally {
    hull.delete(); approx.delete();
  }
}

function contourCandidates(binary, W, H, k, mode, { minArea = 0.04, maxInspect = 30, plausibleMin = 0.05 } = {}) {
  const contours = new cv.MatVector();
  const hier = new cv.Mat();
  try {
    cv.findContours(binary, contours, hier, mode, cv.CHAIN_APPROX_SIMPLE);
    const items = [];
    for (let i = 0; i < contours.size(); i++) {
      const c = contours.get(i);
      items.push({ i, a: cv.contourArea(c) });
      c.delete();
    }
    items.sort((x, y) => y.a - x.a);
    const out = [];
    for (const it of items.slice(0, maxInspect)) {
      if (it.a < minArea * W * H) break;
      const c = contours.get(it.i);
      try {
        const { q, hullArea } = contourToQuad(c);
        if (plausible(q, W, H, { amin: plausibleMin })) {
          const sol = it.a / Math.max(hullArea, 1);
          out.push([quadScore(q, W, H) * (0.5 + 0.5 * sol), q]);
        }
      } finally {
        c.delete();
      }
    }
    return out.sort((x, y) => y[0] - x[0]).slice(0, k).map(([, q]) => q);
  } finally {
    contours.delete(); hier.delete();
  }
}

// Cyclic-rotation-invariant corner drift for deduplicating unoriented clockwise quads
// (near-45-deg tilted cards can pick adjacent corners as min(x+y) across contour passes).
function quadDrift(a, b) {
  let best = cornerDrift(a, b);
  for (let k = 1; k < 4; k++) {
    const d = cornerDrift(a, roll(b, k));
    if (d < best) best = d;
  }
  return best;
}

function dedupe(qs, thr = 0.02) {
  const out = [];
  for (const q of qs) if (out.every((o) => quadDrift(q, o) > thr)) out.push(q);
  return out;
}

function lsdQuads(gray, s, opts = {}) {
  const segs = lsdSegments(gray, gray.cols, gray.rows, opts.minLenFrac ? { minLenFrac: opts.minLenFrac } : undefined);
  return segs && segs.length ? linesToQuads(segs, gray.cols, gray.rows, { topk: 6, ...opts }).map((q) => scaleQuad(q, 1 / s)) : [];
}

// LSD candidates alone (frame coords) from a full-size CV_8UC1; [] without LSD in the build.
export function lsdCandidates(grayFull, det = 480, opts = {}) {
  if (!features.hasLSD) return [];
  const gray = new cv.Mat();
  try {
    const s = resizeLong(grayFull, gray, det);
    return lsdQuads(gray, s, opts);
  } finally {
    gray.delete();
  }
}

// grayFull: optional CV_8UC1 of the frame (reused from detectCandidates). The gray copy is area-resized
// (lab parity); the colour copy only feeds the blurred saturation edges, so it uses the much cheaper
// INTER_LINEAR (INTER_AREA on RGBA at 0.375x costs ~20 ms in the vendored WASM build).
export function rawCandidates(frame, det = 480, grayFull = null, { lsd = true, multi = false } = {}) {
  const S = new Scope();
  try {
    let gf = grayFull;
    if (!gf) { gf = S.mat(); toGray(frame, gf); }
    const gray = S.mat();
    const s = resizeLong(gf, gray, det);
    const W = gray.cols, H = gray.rows;
    const small = S.mat();
    if (Math.abs(s - 1) < 1e-3) frame.copyTo(small);
    else cv.resize(frame, small, new cv.Size(W, H), 0, 0, cv.INTER_LINEAR);
    const k3 = S.add(cv.Mat.ones(3, 3, cv.CV_8U));
    const k5 = S.add(cv.Mat.ones(5, 5, cv.CV_8U));
    const cOpts = multi ? { minArea: MULTI_CONTOUR_MIN, maxInspect: 180, plausibleMin: MULTI_AREA_MIN } : undefined;
    let cands = [];

    const e = edges(S, gray);
    if (multi) {
      // Unclosed Canny contours preserve narrow gaps between adjacent/tilted cards on multi-card pages.
      const eLight = S.mat();
      e.copyTo(eLight);
      cands = cands.concat(contourCandidates(eLight, W, H, 32, cv.RETR_LIST, cOpts));
    }
    cv.dilate(e, e, k3);
    cv.morphologyEx(e, e, cv.MORPH_CLOSE, k5);
    cands = cands.concat(contourCandidates(e, W, H, multi ? 24 : 6, cv.RETR_LIST, cOpts));

    const rgb = S.mat(), hsv = S.mat(), sat = S.mat();
    if (small.channels() === 4) cv.cvtColor(small, rgb, cv.COLOR_RGBA2RGB); else small.copyTo(rgb);
    cv.cvtColor(rgb, hsv, cv.COLOR_RGB2HSV);
    const planes = S.add(new cv.MatVector());
    cv.split(hsv, planes);
    const sp = planes.get(1);
    sp.copyTo(sat);
    sp.delete();
    cv.GaussianBlur(sat, sat, new cv.Size(5, 5), 0);
    cv.Canny(sat, sat, 20, 80);
    if (multi) {
      const sLight = S.mat();
      sat.copyTo(sLight);
      cands = cands.concat(contourCandidates(sLight, W, H, 20, cv.RETR_LIST, cOpts));
    }
    cv.dilate(sat, sat, k3);
    cands = cands.concat(contourCandidates(sat, W, H, multi ? 16 : 3, cv.RETR_LIST, cOpts));

    const b = S.mat(), otsu = S.mat(), inv = S.mat();
    cv.GaussianBlur(gray, b, new cv.Size(5, 5), 0);
    cv.threshold(b, otsu, 0, 255, cv.THRESH_BINARY + cv.THRESH_OTSU);
    cv.bitwise_not(otsu, inv);
    for (const th of [otsu, inv]) {
      cv.morphologyEx(th, th, cv.MORPH_OPEN, k3);
      cands = cands.concat(contourCandidates(th, W, H, multi ? 20 : 2, multi ? cv.RETR_LIST : cv.RETR_EXTERNAL, cOpts));
    }

    // Border-relative color-distance + excess-chroma foreground pass: finds dark-bordered cards on dark
    // playmats (and dark/light cards on colored mats) whose outer border luminance blends into the background
    // while their interior artwork/text box stands out in RGB distance or chroma.
    const sc = small.channels();
    if (sc >= 3 && W >= 8 && H >= 8) {
      const sd = small.data;
      const step = Math.max(1, Math.floor((W + H) / 200));
      const rS = [], gS = [], bS = [];
      const addB = (x, y) => { const o = (y * W + x) * sc; rS.push(sd[o]); gS.push(sd[o + 1]); bS.push(sd[o + 2]); };
      for (let x = 0; x < W; x += step) { addB(x, 2); addB(x, H - 3); }
      for (let y = 0; y < H; y += step) { addB(2, y); addB(W - 3, y); }
      const nB = rS.length;
      if (nB >= 8) {
        const rSorted = rS.slice().sort((a, b) => a - b);
        const gSorted = gS.slice().sort((a, b) => a - b);
        const bSorted = bS.slice().sort((a, b) => a - b);
        const bgR = rSorted[nB >> 1], bgG = gSorted[nB >> 1], bgB = bSorted[nB >> 1];
        const bgMax = bgR > bgG ? (bgR > bgB ? bgR : bgB) : (bgG > bgB ? bgG : bgB);
        const bgMin = bgR < bgG ? (bgR < bgB ? bgR : bgB) : (bgG < bgB ? bgG : bgB);
        const bgChroma = bgMax - bgMin;
        const bFg = new Uint8Array(nB);
        for (let i = 0; i < nB; i++) {
          const r = rS[i], g = gS[i], bl = bS[i];
          const dr = r > bgR ? r - bgR : bgR - r;
          const dg = g > bgG ? g - bgG : bgG - g;
          const db = bl > bgB ? bl - bgB : bgB - bl;
          const dInf = dr > dg ? (dr > db ? dr : db) : (dg > db ? dg : db);
          const mx = r > g ? (r > bl ? r : bl) : (g > bl ? g : bl);
          const mn = r < g ? (r < bl ? r : bl) : (g < bl ? g : bl);
          const exChr = mx - mn > bgChroma ? mx - mn - bgChroma : 0;
          bFg[i] = dInf > exChr ? dInf : exChr;
        }
        bFg.sort();
        const bgP90 = bFg[Math.floor(nB * 0.9)];
        if (bgP90 <= 70) {
          const fg = S.add(new cv.Mat(H, W, cv.CV_8UC1));
          const fd = fg.data;
          const total = W * H;
          for (let i = 0, p = 0; i < total; i++, p += sc) {
            const r = sd[p], g = sd[p + 1], bl = sd[p + 2];
            const dr = r > bgR ? r - bgR : bgR - r;
            const dg = g > bgG ? g - bgG : bgG - g;
            const db = bl > bgB ? bl - bgB : bgB - bl;
            const dInf = dr > dg ? (dr > db ? dr : db) : (dg > db ? dg : db);
            const mx = r > g ? (r > bl ? r : bl) : (g > bl ? g : bl);
            const mn = r < g ? (r < bl ? r : bl) : (g < bl ? g : bl);
            const exChr = mx - mn > bgChroma ? mx - mn - bgChroma : 0;
            fd[i] = dInf > exChr ? dInf : exChr;
          }
          const fgBlur = S.mat(), fgBin = S.mat();
          cv.GaussianBlur(fg, fgBlur, new cv.Size(5, 5), 0);
          const otsuThr = cv.threshold(fgBlur, fgBin, 0, 255, cv.THRESH_BINARY + cv.THRESH_OTSU);
          const thr = Math.max(24, Math.min(44, Math.max(bgP90 * 1.05, otsuThr * 0.52)));
          cv.threshold(fgBlur, fgBin, thr, 255, cv.THRESH_BINARY);
          cv.morphologyEx(fgBin, fgBin, cv.MORPH_CLOSE, k5);
          cv.morphologyEx(fgBin, fgBin, cv.MORPH_OPEN, k3);
          cands = cands.concat(contourCandidates(fgBin, W, H, multi ? 20 : 3, multi ? cv.RETR_LIST : cv.RETR_EXTERNAL, cOpts));
        }
      }
    }

    cands = cands.map((q) => scaleQuad(q, 1 / s));
    if (lsd && features.hasLSD) {
      const lsdOpts = multi ? { maxLines: 48, topk: 28, minArea: MULTI_AREA_MIN, minSep: 0.055, minLenFrac: 0.028 } : undefined;
      cands = cands.concat(lsdQuads(gray, s, lsdOpts));
    }
    return dedupe(cands);
  } finally {
    S.free();
  }
}

function expandQuad(q, e) {
  const X = lineIntersect([q[0], [q[2][0] - q[0][0], q[2][1] - q[0][1]]], [q[1], [q[3][0] - q[1][0], q[3][1] - q[1][1]]]);
  if (!X) return null;
  return q.map((p) => [X[0] + (p[0] - X[0]) * (1 + e), X[1] + (p[1] - X[1]) * (1 + e)]);
}

function inside(q, p) {
  let sign = 0;
  for (let i = 0; i < 4; i++) {
    const a = q[i], b = q[(i + 1) % 4];
    const z = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
    const s = z > 0 ? 1 : z < 0 ? -1 : 0;
    if (s && sign && s !== sign) return false;
    if (s) sign = s;
  }
  return true;
}

// outer card edge vs the inner frame / art border of the same card (black borders put both in play)
function nestedPair(outer, inner) {
  const d = cornerDrift(outer, inner);
  return d > 0.015 && d < 0.12 && inner.every((p) => inside(outer, p));
}

// outer recessed scanning tray / holder vs the actual card sitting inside a bright uniform tray margin
export function isTrayPair(g, outer, inner) {
  if (!g?.data || !outer || !inner) return false;
  const d = cornerDrift(outer, inner);
  if (!(d >= 0.08 && d < 0.28 && inner.every((p) => inside(outer, p)))) return false;
  const ratio = polyArea(inner) / Math.max(1, polyArea(outer));
  if (!(ratio >= 0.35 && ratio <= 0.78)) return false;
  const { data, w, h } = g;
  const sample = (x, y) => data[Math.max(0, Math.min(h - 1, Math.round(y))) * w + Math.max(0, Math.min(w - 1, Math.round(x)))];
  let sum = 0, bright = 0, n = 0;
  for (let side = 0; side < 4; side++) {
    const oA = outer[side], oB = outer[(side + 1) % 4];
    const iA = inner[side], iB = inner[(side + 1) % 4];
    for (let k = 1; k <= 7; k++) {
      const s = k / 8;
      const ox = oA[0] + (oB[0] - oA[0]) * s, oy = oA[1] + (oB[1] - oA[1]) * s;
      const ix = iA[0] + (iB[0] - iA[0]) * s, iy = iA[1] + (iB[1] - iA[1]) * s;
      for (const f of [0.25, 0.5, 0.75]) {
        const v = sample(ox + (ix - ox) * f, oy + (iy - oy) * f);
        sum += v;
        if (v >= 135) bright++;
        n++;
      }
    }
  }
  return n > 0 && sum / n >= 135 && bright / n >= 0.65;
}

export function detectCandidates(frame, { det = null, maxCands = 8, refine = true, expand = true, lsd = true, multi = false, grayMat = null } = {}) {
  if (det == null) det = 384;
  const t0 = now();
  const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
  const useNativeRaw = Boolean(ncv?.detectRaw && !(lsd === true && features.hasLSD));
  const ownGm = !useNativeRaw && !grayMat;
  const gm = useNativeRaw ? null : (grayMat || new cv.Mat());
  const W = frame.cols, H = frame.rows;
  const items = [];
  const gateOpts = multi ? { areaMin: MULTI_AREA_MIN } : undefined;
  let rejected = 0, nraw = 0, lsdMs = 0, refineMs = 0, lsdRan = false, centeredRan = false;
  let g;
  const add = (q, minSup = 0) => {
    if (!q || !gateQuad(q, W, H, gateOpts).ok) return false;
    const support = edgeSupport(g, q);
    if (support < minSup) return false;
    const dupIdx = items.findIndex((it) => quadDrift(q, it.q) <= 0.02);
    if (dupIdx >= 0) {
      if (support > items[dupIdx].support + 0.05) {
        items[dupIdx] = { q, support, score: support * Math.sqrt(0.6 + (0.4 * quadScore(q, W, H)) / 0.9) };
      }
      return true;
    }
    items.push({ q, support, score: support * Math.sqrt(0.6 + (0.4 * quadScore(q, W, H)) / 0.9) });
    return true;
  };
  const addAll = (qs) => {
    const a = now();
    nraw += qs.length;
    if (refine && qs.length >= 2 && ncv?.refineEdgefitBatch && g?.data) {
      const qBuf = new Float64Array(qs.length * 8);
      for (let i = 0; i < qs.length; i++) {
        const q = qs[i];
        const o = i * 8;
        qBuf[o] = q[0][0]; qBuf[o + 1] = q[0][1];
        qBuf[o + 2] = q[1][0]; qBuf[o + 3] = q[1][1];
        qBuf[o + 4] = q[2][0]; qBuf[o + 5] = q[2][1];
        qBuf[o + 6] = q[3][0]; qBuf[o + 7] = q[3][1];
      }
      const res = ncv.refineEdgefitBatch(g.data, g.w, g.h, qBuf, qs.length);
      const ok = res.ok, out = res.out;
      for (let i = 0; i < qs.length; i++) {
        let r = null;
        if (ok[i]) {
          const o = i * 8;
          r = [[out[o], out[o + 1]], [out[o + 2], out[o + 3]], [out[o + 4], out[o + 5]], [out[o + 6], out[o + 7]]];
        }
        const rCw = r && clockwise(r);
        if (!add(rCw, CAND_MIN) && !add(qs[i], CAND_MIN) && !add(rCw, 0) && !add(qs[i], 0)) rejected++;
      }
    } else {
      for (const q of qs) {
        const r = refine ? refineEdgefit(g, q) : null;
        const rCw = r && clockwise(r);
        if (!add(rCw, CAND_MIN) && !add(q, CAND_MIN) && !add(rCw, 0) && !add(q, 0)) rejected++;
      }
    }
    refineMs += now() - a;
  };
  const addCenteredSeeds = () => {
    if (centeredRan || !refine) return;
    centeredRan = true;
    if (multi && items.filter((it) => it.support >= SOLID).length >= 2) return;
    if (!items.some((it) => it.support >= SOLID) || Math.min(W, H) / Math.max(W, H) > 0.75) {
      const a = now();
      const seeds = [];
      for (const my of [0.025, 0.06]) {
        const y0 = Math.round(my * H), y1 = Math.round((1 - my) * H) - 1;
        const ch = y1 - y0 + 1;
        const cw = Math.round(ch * (200 / 280));
        if (cw > 20 && cw <= W * 0.98) {
          const x0 = Math.round((W - cw) / 2), x1 = x0 + cw - 1;
          seeds.push([[x0, y0], [x1, y0], [x1, y1], [x0, y1]]);
        }
      }
      if (seeds.length >= 2 && ncv?.refineEdgefitBatch && g?.data) {
        const qBuf = new Float64Array(seeds.length * 8);
        for (let i = 0; i < seeds.length; i++) {
          const s = seeds[i], o = i * 8;
          qBuf[o] = s[0][0]; qBuf[o + 1] = s[0][1];
          qBuf[o + 2] = s[1][0]; qBuf[o + 3] = s[1][1];
          qBuf[o + 4] = s[2][0]; qBuf[o + 5] = s[2][1];
          qBuf[o + 6] = s[3][0]; qBuf[o + 7] = s[3][1];
        }
        const res = ncv.refineEdgefitBatch(g.data, g.w, g.h, qBuf, seeds.length, 0.04, 1);
        for (let i = 0; i < seeds.length; i++) {
          nraw++;
          let r = null;
          if (res.ok[i]) {
            const o = i * 8;
            r = [[res.out[o], res.out[o + 1]], [res.out[o + 2], res.out[o + 3]], [res.out[o + 4], res.out[o + 5]], [res.out[o + 6], res.out[o + 7]]];
          }
          const q = r && clockwise(r);
          if (q && gateQuad(q, W, H).ok && edgeSupport(g, q) >= SOLID && interiorContrast(g, q) >= CONTRAST_MIN) {
            add(q);
            break;
          } else {
            rejected++;
          }
        }
      } else {
        for (const seed of seeds) {
          nraw++;
          const r = refineEdgefit(g, seed, { search: 0.04, strict: true });
          const q = r && clockwise(r);
          if (q && gateQuad(q, W, H).ok && edgeSupport(g, q) >= SOLID && interiorContrast(g, q) >= CONTRAST_MIN) {
            add(q);
            break;
          } else {
            rejected++;
          }
        }
      }
      refineMs += now() - a;
    }
  };
  try {
    if (useNativeRaw) {
      const srcCh = typeof frame.channels === 'function' ? frame.channels() : (frame.channels || 4);
      const existingGray = (grayMat && grayMat.data && grayMat.w === W && grayMat.h === H) ? grayMat.data : null;
      const nat = existingGray
        ? ncv.detectRaw(frame.data, W, H, srcCh, det, multi ? 1 : 0, existingGray)
        : ncv.detectRaw(frame.data, W, H, srcCh, det, multi ? 1 : 0);
      g = existingGray ? grayMat : { data: nat.grayFull, w: W, h: H };
      const s = nat.scale;
      const dW = nat.W, dH = nat.H;
      const pMin = multi ? Math.min(nat.plausibleMin, MULTI_AREA_MIN) : nat.plausibleMin;
      let cands = [];
      for (const pass of nat.passes) {
        const out = [];
        const qf = pass.quads, af = pass.areas, hf = pass.hullAreas;
        const nq = af.length;
        for (let i = 0; i < nq; i++) {
          const o = i * 8;
          const q = clockwise([[qf[o], qf[o + 1]], [qf[o + 2], qf[o + 3]], [qf[o + 4], qf[o + 5]], [qf[o + 6], qf[o + 7]]]);
          if (plausible(q, dW, dH, { amin: pMin })) {
            const sol = af[i] / Math.max(hf[i], 1);
            out.push([quadScore(q, dW, dH) * (0.5 + 0.5 * sol), q]);
          }
        }
        out.sort((x, y) => y[0] - x[0]);
        const lim = Math.min(out.length, multi ? Math.max(pass.k, 24) : pass.k);
        for (let i = 0; i < lim; i++) cands.push(scaleQuad(out[i][1], 1 / s));
      }
      addAll(dedupe(cands));
      lsdRan = false;
    } else {
      if (ownGm) toGray(frame, gm);
      g = grayImage(gm);
      addAll(rawCandidates(frame, det, gm, { lsd: lsd === true, multi }));
      lsdRan = lsd === true && features.hasLSD;
    }
    // Fallback for square/wide single-card photos where heavy foil glare (e.g. Surge Foil) breaks internal
    // Canny/Otsu contours or causes LSD to latch onto the title bar instead of the outer top border:
    // probe centered card-aspect seeds with strict edgefit and accept only solid quads.
    // Pure-JS edgefit (<1 ms), independent of OpenCV LSD, so keep it active for both lsd:true and lsd:'auto'.
    if (lsd === true || lsd === 'auto') addCenteredSeeds();
    // When the highest-scoring quad is a wide bright tray/chute, probe a ~16% inset seed so contour-only passes
    // still lock onto the card inside the tray when its silver/yellow border has lower Canny contrast than the tray.
    if (refine && items.length) {
      const topByScore = items.reduce((best, it) => (!best || it.score > best.score ? it : best), null);
      if (topByScore && polyArea(topByScore.q) > 0.25 * W * H
        && !items.some((it) => it !== topByScore && it.support >= SOLID && isTrayPair(g, topByScore.q, it.q))) {
        const a = now();
        const seed = expandQuad(topByScore.q, -0.16);
        let maybeBrightTray = false;
        if (seed && g?.data) {
          const { data, w: gw, h: gh } = g;
          let sum = 0, bright = 0, n = 0;
          for (let side = 0; side < 4; side++) {
            const oA = topByScore.q[side], oB = topByScore.q[(side + 1) % 4];
            const iA = seed[side], iB = seed[(side + 1) % 4];
            for (let k = 1; k <= 7; k++) {
              const sf = k / 8;
              const ox = oA[0] + (oB[0] - oA[0]) * sf, oy = oA[1] + (oB[1] - oA[1]) * sf;
              const ix = iA[0] + (iB[0] - iA[0]) * sf, iy = iA[1] + (iB[1] - iA[1]) * sf;
              for (const f of [0.25, 0.5, 0.75]) {
                const px = Math.max(0, Math.min(gw - 1, Math.round(ox + (ix - ox) * f)));
                const py = Math.max(0, Math.min(gh - 1, Math.round(oy + (iy - oy) * f)));
                const v = data[py * gw + px];
                sum += v;
                if (v >= 120) bright++;
                n++;
              }
            }
          }
          maybeBrightTray = n > 0 && (sum / n >= 105) && (bright / n >= 0.40);
        }
        if (seed && maybeBrightTray) {
          nraw++;
          const r = refineEdgefit(g, seed, { search: 0.06, strict: true });
          const q = r && clockwise(r);
          if (q && gateQuad(q, W, H).ok && edgeSupport(g, q) >= SOLID && interiorContrast(g, q) >= CONTRAST_MIN && isTrayPair(g, topByScore.q, q)) {
            add(q);
          } else {
            rejected++;
          }
        }
        refineMs += now() - a;
      }
    }
  } finally {
    if (ownGm) gm.delete();
  }

  function finish(t1) {
    const its = items.slice().sort((a, b) => b.score - a.score);
    let trayPromoted = false;
    if (its.length > 1) {
      const tk = its.findIndex((it, i) => i > 0 && it.support >= SOLID && interiorContrast(g, it.q) >= CONTRAST_MIN
        && isTrayPair(g, its[0].q, it.q));
      if (tk > 0) {
        its.unshift(its.splice(tk, 1)[0]);
        trayPromoted = true;
      }
    }
    if (its.length > 2 && !trayPromoted) {
      const k = its.findIndex((it, i) => i > 0 && it.support >= SOLID
        && (nestedPair(it.q, its[0].q) || nestedPair(its[0].q, it.q)));
      if (k > 1) its.splice(1, 0, its.splice(k, 1)[0]);
    }
    const voted = its.filter((it) => it.support >= CAND_MIN);
    const present = its.some((it) => it.support >= SOLID && interiorContrast(g, it.q) >= CONTRAST_MIN);
    let keptWhite = false;
    if (voted[0] && voted[0].support >= SOLID && !trayPromoted) {
      const grown = includeWhiteBorder(g, voted[0].q);
      let q = grown && clockwise(grown);
      const fitted = q && refineEdgefit(g, q, { search: 0.012, strict: true });
      if (fitted && cornerDrift(fitted, q) < 0.02) q = clockwise(fitted);
      if (q && gateQuad(q, W, H, { border: 4, areaMax: 1.08 }).ok && cornerDrift(q, voted[0].q) > 0.012) {
        if (!hasThickDarkBorder(g, voted[0].q)) {
          voted.unshift({ ...voted[0], q, support: Math.max(voted[0].support, edgeSupport(g, q)) });
        } else {
          const dup = voted.findIndex((v) => cornerDrift(q, v.q) <= 0.01);
          if (dup < 0) voted.splice(1, 0, { q, support: edgeSupport(g, q), derived: true });
          else if (dup > 1) voted.splice(1, 0, voted.splice(dup, 1)[0]);
        }
        keptWhite = true;
      }
    }
    if (expand && multi && present) {
      // Multi-card pages (e.g. black-bordered MTG cards on a dark binder/playmat) often lock onto
      // the inner frame of multiple cards, while voted[0] may be the outer binder page itself.
      // Expand every solid card-sized quad so dark borders are recovered across the whole page.
      const baseVoted = voted.slice();
      const candBase = [];
      for (const v of baseVoted) {
        if (v.support < SOLID) continue;
        const areaFrac = polyArea(v.q) / (W * H);
        if (areaFrac > 0.35 || areaFrac < MULTI_AREA_MIN) continue;
        const grown = includeWhiteBorder(g, v.q);
        const wq = grown && clockwise(grown);
        candBase.push({ v, wq });
      }
      const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
      const runBatchStrict = (qList) => {
        if (!qList.length) return [];
        if (qList.length >= 2 && ncv?.refineEdgefitBatch) {
          const qBuf = new Float64Array(qList.length * 8);
          for (let i = 0; i < qList.length; i++) {
            const q = qList[i], o = i * 8;
            qBuf[o] = q[0][0]; qBuf[o + 1] = q[0][1];
            qBuf[o + 2] = q[1][0]; qBuf[o + 3] = q[1][1];
            qBuf[o + 4] = q[2][0]; qBuf[o + 5] = q[2][1];
            qBuf[o + 6] = q[3][0]; qBuf[o + 7] = q[3][1];
          }
          const res = ncv.refineEdgefitBatch(g.data, g.w, g.h, qBuf, qList.length, 0.012, 1);
          const out = new Array(qList.length);
          for (let i = 0; i < qList.length; i++) {
            if (!res.ok[i]) { out[i] = null; continue; }
            const o = i * 8;
            out[i] = [
              [res.out[o], res.out[o + 1]], [res.out[o + 2], res.out[o + 3]],
              [res.out[o + 4], res.out[o + 5]], [res.out[o + 6], res.out[o + 7]],
            ];
          }
          return out;
        }
        return qList.map((q) => refineEdgefit(g, q, { search: 0.012, strict: true }));
      };
      const wqIdx = [], wqList = [];
      for (let i = 0; i < candBase.length; i++) {
        if (candBase[i].wq) { wqIdx.push(i); wqList.push(candBase[i].wq); }
      }
      const wfits = runBatchStrict(wqList);
      const wfitMap = new Map();
      for (let i = 0; i < wqIdx.length; i++) wfitMap.set(wqIdx[i], wfits[i]);

      const expPending = [];
      for (let i = 0; i < candBase.length; i++) {
        const { v } = candBase[i];
        let wq = candBase[i].wq;
        const wfit = wfitMap.get(i) || null;
        if (wfit && cornerDrift(wfit, wq) < 0.02) wq = clockwise(wfit);
        if (wq && gateQuad(wq, W, H, { areaMin: MULTI_AREA_MIN, border: 4, areaMax: 1.08 }).ok && quadDrift(wq, v.q) > 0.012) {
          if (voted.every((x) => quadDrift(wq, x.q) > 0.012)) {
            voted.push({ q: wq, support: Math.max(v.support, edgeSupport(g, wq)), derived: true });
          }
          continue;
        }
        const e = expandQuad(v.q, EXPAND);
        if (e) expPending.push(e);
      }
      const efits = runBatchStrict(expPending);
      for (let i = 0; i < expPending.length; i++) {
        const r = efits[i] || expPending[i];
        const q = r && clockwise(r);
        if (q && gateQuad(q, W, H, { areaMin: MULTI_AREA_MIN, border: 4, areaMax: 1.08 }).ok
          && voted.every((x) => quadDrift(q, x.q) > 0.012)) {
          voted.push({ q, support: edgeSupport(g, q), derived: true });
        }
      }
    } else if (expand && !keptWhite && !trayPromoted && present && voted[0].support >= SOLID) {
      // The grown outer edge of an inner-frame fit has no edge support of its own and may sit
      // slightly past the crop. The relaxed gate is only for this derived quad.
      const e = expandQuad(voted[0].q, EXPAND);
      const r = e && (refineEdgefit(g, e, { search: 0.012, strict: true }) || e);
      const q = r && clockwise(r);
      if (q && gateQuad(q, W, H, { border: 4, areaMax: 1.08 }).ok && its.every((it) => cornerDrift(q, it.q) > 0.01)) {
        voted.splice(1, 0, { q, support: edgeSupport(g, q), derived: true });
      }
    }
    const cands = [];
    voted.forEach((r, base) => {
      orientVariants(r.q).forEach((quad, orient) => cands.push({ quad, base, orient, support: r.support, derived: !!r.derived }));
    });
    const t2 = now();
    const out = {
      cands: cands.slice(0, maxCands + (voted[1]?.derived ? 2 : 0)),
      quads: voted.map((r) => r.q),
      support: voted.map((r) => r.support),
      present,
      raw: nraw,
      rejected,
      lsd: lsdRan,
      ms: { cand: t1 - t0 - refineMs, refine: refineMs + t2 - t1, lsd: lsdMs, total: t2 - t0 },
    };
    if (lsd === 'auto' && !lsdRan && features.hasLSD) out.withLSD = withLSD;
    return out;
  }

  // the same detection plus the LSD source (contours and their refits are reused)
  function withLSD() {
    const a = now();
    const useShared = !ownGm && grayMat && typeof grayMat.isDeleted === 'function' && !grayMat.isDeleted();
    const gl = useShared ? grayMat : new cv.Mat();
    let extra;
    try {
      if (!useShared) toGray(frame, gl);
      const lsdOpts = multi ? { maxLines: 48, topk: 28, minArea: MULTI_AREA_MIN, minSep: 0.055, minLenFrac: 0.028 } : undefined;
      extra = lsdCandidates(gl, det, lsdOpts);
    } finally {
      if (!useShared) gl.delete();
    }
    lsdMs = now() - a;
    lsdRan = true;
    addAll(extra);
    addCenteredSeeds();
    const t1 = now();
    const out = finish(t1);
    out.ms = { cand: lsdMs, refine: now() - a - lsdMs, lsd: lsdMs, total: now() - a };
    return out;
  }

  return finish(now());
}

// Re-fit last frame's card quads (card order, frame px) instead of searching the whole frame: the caller vouches
// that the scene is still (motion gate + a recent accepted match). Each seed is edge-fitted, gated, must keep
// support >= SOLID and stay within drift of the seed; the first seed must also pass the interior contrast test.
// Returns detectCandidates' shape (cands ordered with the seed's orientation first) or null -> full detection.
export function trackCandidates(frame, seeds, { drift = 0.04 } = {}) {
  const t0 = now();
  const W = frame.cols, H = frame.rows;
  const gm = new cv.Mat();
  let g;
  try {
    toGray(frame, gm);
    g = grayImage(gm);
  } finally {
    gm.delete();
  }
  const voted = [];
  for (const [k, s] of seeds.entries()) {
    const cw = clockwise(s);
    const r = refineEdgefit(g, cw);
    const q = r ? clockwise(r) : cw;
    const ok = gateQuad(q, W, H).ok && cornerDrift(q, cw) <= drift;
    const support = ok ? edgeSupport(g, q) : 0;
    if (!ok || support < SOLID || (k === 0 && interiorContrast(g, q) < CONTRAST_MIN)) {
      if (k === 0) return null;
      continue;
    }
    if (voted.some((v) => cornerDrift(q, v.q) <= 0.01)) continue;
    const vs = orientVariants(q);
    if (cornerDrift(vs[1], s) < cornerDrift(vs[0], s)) vs.reverse();
    voted.push({ q, support, vs });
  }
  const cands = [];
  voted.forEach((v, base) => v.vs.forEach((quad, orient) => cands.push({ quad, base, orient, support: v.support, derived: false })));
  const t1 = now();
  return {
    cands, quads: voted.map((v) => v.q), support: voted.map((v) => v.support), present: true, raw: 0, rejected: 0,
    lsd: false, tracked: true, ms: { cand: 0, refine: t1 - t0, lsd: 0, total: t1 - t0 },
  };
}

export function fastQuad(frame, { det = 320, k = 3, solid = SOLID } = {}) {
  const S = new Scope();
  try {
    const gray = S.mat();
    let s = 1;
    if (Math.max(frame.cols, frame.rows) <= det * 1.1) {
      toGray(frame, gray);
    } else {
      const gf = S.mat();
      toGray(frame, gf);
      s = resizeLong(gf, gray, det);
    }
    const W = gray.cols, H = gray.rows;
    const k3 = S.add(cv.Mat.ones(3, 3, cv.CV_8U));
    const k5 = S.add(cv.Mat.ones(5, 5, cv.CV_8U));
    const g = grayImage(gray);
    const pickSolid = (qs) => {
      const valid = [];
      for (const q of qs) {
        if (!gateQuad(q, W, H).ok) continue;
        const sup = edgeSupport(g, q, { n: 32 });
        if (sup >= solid && interiorContrast(g, q) >= CONTRAST_MIN) valid.push({ q, sup });
      }
      if (!valid.length) return null;
      let best = valid[0];
      for (const v of valid.slice(1)) {
        if (v.sup > best.sup + 0.05) best = v;
      }
      const inner = valid.find((v) => v !== best && isTrayPair(g, best.q, v.q));
      return inner || best;
    };
    const e = edges(S, gray);
    cv.dilate(e, e, k3);
    cv.morphologyEx(e, e, cv.MORPH_CLOSE, k5);
    let best = pickSolid(contourCandidates(e, W, H, k, cv.RETR_LIST));
    if (!best) {
      const b = S.mat(), th = S.mat();
      cv.GaussianBlur(gray, b, new cv.Size(5, 5), 0);
      cv.threshold(b, th, 0, 255, cv.THRESH_BINARY + cv.THRESH_OTSU);
      for (let pass = 0; pass < 2 && !best; pass++) {
        if (pass) cv.bitwise_not(th, th);
        const t = S.mat();
        cv.morphologyEx(th, t, cv.MORPH_OPEN, k3);
        best = pickSolid(contourCandidates(t, W, H, 2, cv.RETR_EXTERNAL));
      }
    }
    return best ? scaleQuad(best.q, 1 / s) : null;
  } finally {
    S.free();
  }
}
