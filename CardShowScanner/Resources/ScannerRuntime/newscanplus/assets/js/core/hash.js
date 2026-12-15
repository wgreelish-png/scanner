/*
 * hash.js - bh1 (block pHash, primary) and ph1 (region pHash set) exactly per NEWSCANPLUS.md.
 *
 * Exports
 *   bh1(rgb) -> string   324 lowercase hex (36 x 9 chars: gray[0..11], a[0..11], b[0..11])
 *   ph1(rgb) -> string   96 lowercase hex (6 x 16 chars: full, art, top, bottom, dhash, ahash)
 *   hashCard(rgb) -> {bh, ph, glare}
 *   bh1Blocks(hex) -> Array<[hi,lo]>    36 blocks as (4-bit hi, 32-bit lo) pairs
 *   bh1Distance(hexA, hexB) -> {g, a, b, d}   d = (g + 0.5a + 0.5b) / 2, 0..36
 *   ph1Distance(hexA, hexB) -> number[6]      per-region Hamming (f, a, t, b, d, ah)
 *   glareScore                re-export from quality.js
 *
 * rgb: CV_8UC3 RGB Mat, 200x280 (warp.js output). Not deleted here.
 * 36/64-bit values never pass through a JS number above 2^32: bits are packed into hi/lo uint32
 * halves and formatted per half. DCT is float64 in JS (cv.dct is not in the vendored build).
 */
import { cv } from './cv.js';
import { glareScore } from './quality.js';

export { glareScore };

const BH_W = 96, BH_H = 128, BS = 32, BK = 6;
const C6 = new Float64Array(BK * BS);
for (let k = 0; k < BK; k++) for (let s = 0; s < BS; s++) C6[k * BS + s] = Math.cos(Math.PI * k * (2 * s + 1) / 64);
const C32 = new Float64Array(8 * 32);
for (let k = 0; k < 8; k++) for (let s = 0; s < 32; s++) C32[k * 32 + s] = Math.cos(Math.PI * k * (2 * s + 1) / 64);

// wire order f, a(art), t(top), b
const REGIONS = [[0, 0, 1, 1], [0.05, 0.12, 0.90, 0.45], [0.05, 0.02, 0.90, 0.14], [0.05, 0.80, 0.90, 0.18]];
const DH_R = [0.10, 0.14, 0.80, 0.38];
const AH_R = [0.15, 0.18, 0.70, 0.30];

const T = new Float64Array(BK * BS);
const D = new Float64Array(BK * BK);
const D180 = new Float64Array(BK * BK);
const SORT35 = new Float64Array(35);
const BITS36 = new Uint8Array(36);
const SIGN180 = new Int8Array(BK * BK);
for (let k = 0; k < BK; k++) for (let l = 0; l < BK; l++) SIGN180[k * BK + l] = ((k + l) & 1) ? -1 : 1;

// Fast median of 35 floats (indices 1..35 of D) using inline insertion sort (avoids TypedArray.prototype.sort overhead).
function median35(arr) {
  for (let i = 0; i < 35; i++) {
    const v = arr[i + 1];
    let j = i;
    while (j > 0 && SORT35[j - 1] > v) {
      SORT35[j] = SORT35[j - 1];
      j--;
    }
    SORT35[j] = v;
  }
  return SORT35[17];
}

// bits: array-like of 0/1, MSB first, length n <= 64 -> hex of ceil(n/4) chars
function packHex(bits, n) {
  const loBits = Math.min(32, n);
  const hiBits = n - loBits;
  let hi = 0, lo = 0;
  for (let i = 0; i < hiBits; i++) hi = (hi * 2 + bits[i]) >>> 0;
  for (let i = hiBits; i < n; i++) lo = (lo * 2 + bits[i]) >>> 0;
  const hiHex = hiBits ? hi.toString(16).padStart(Math.ceil(hiBits / 4), '0') : '';
  return hiHex + lo.toString(16).padStart(8, '0');
}

function packBlock36(coeff) {
  const m = median35(coeff);
  for (let i = 0; i < 36; i++) BITS36[i] = coeff[i] > m ? 1 : 0;
  return packHex(BITS36, 36);
}

function packBlock36Into(coeff, loArr, hiArr, idx) {
  const m = median35(coeff);
  let hi = 0, lo = 0;
  for (let i = 0; i < 4; i++) hi = (hi << 1) | (coeff[i] > m ? 1 : 0);
  for (let i = 4; i < 36; i++) lo = (lo << 1) | (coeff[i] > m ? 1 : 0);
  hiArr[idx] = hi;
  loArr[idx] = lo >>> 0;
}

// one channel, 96x128 uint8 laid out with `stride` bytes per pixel and channel offset `off`
function blockHashes(data, stride, off, out, out180 = null) {
  const baseIdx = out180 ? out180.length : 0;
  if (out180) out180.length += 12;
  for (let br = 0; br < 4; br++) {
    for (let bc = 0; bc < 3; bc++) {
      T.fill(0);
      const y0 = br * BS;
      const x0 = bc * BS;
      for (let s = 0; s < BS; s++) {
        const row = ((y0 + s) * BH_W + x0) * stride + off;
        for (let k = 0; k < BK; k++) {
          const c = C6[k * BS + s];
          const tk = k * BS;
          for (let t = 0; t < BS; t++) T[tk + t] += c * data[row + t * stride];
        }
      }
      for (let k = 0; k < BK; k++) {
        const tk = k * BS;
        const dk = k * BK;
        for (let l = 0; l < BK; l++) {
          const cl = l * BS;
          let v = 0;
          for (let t = 0; t < BS; t++) v += T[tk + t] * C6[cl + t];
          D[dk + l] = v;
        }
      }
      out.push(packBlock36(D));
      if (out180) {
        // Exact 180° DCT symmetry: flipping a 32x32 block both horizontally & vertically multiplies
        // DCT coefficient (k, l) by (-1)^(k+l), and moves block (br, bc) -> (3 - br, 2 - bc).
        for (let i = 0; i < 36; i++) D180[i] = D[i] * SIGN180[i];
        out180[baseIdx + (3 - br) * 3 + (2 - bc)] = packBlock36(D180);
      }
    }
  }
}

function blockHashesInto(data, stride, off, baseIdx, q0, q180 = null) {
  let idx = baseIdx;
  for (let br = 0; br < 4; br++) {
    for (let bc = 0; bc < 3; bc++) {
      T.fill(0);
      const y0 = br * BS;
      const x0 = bc * BS;
      for (let s = 0; s < BS; s++) {
        const row = ((y0 + s) * BH_W + x0) * stride + off;
        for (let k = 0; k < BK; k++) {
          const c = C6[k * BS + s];
          const tk = k * BS;
          for (let t = 0; t < BS; t++) T[tk + t] += c * data[row + t * stride];
        }
      }
      for (let k = 0; k < BK; k++) {
        const tk = k * BS;
        const dk = k * BK;
        for (let l = 0; l < BK; l++) {
          const cl = l * BS;
          let v = 0;
          for (let t = 0; t < BS; t++) v += T[tk + t] * C6[cl + t];
          D[dk + l] = v;
        }
      }
      packBlock36Into(D, q0.lo, q0.hi, idx++);
      if (q180) {
        for (let i = 0; i < 36; i++) D180[i] = D[i] * SIGN180[i];
        packBlock36Into(D180, q180.lo, q180.hi, baseIdx + (3 - br) * 3 + (2 - bc));
      }
    }
  }
}

export function bh1(rgb) {
  const gray = new cv.Mat();
  const lab = new cv.Mat();
  const gs = new cv.Mat();
  const ls = new cv.Mat();
  try {
    const size = new cv.Size(BH_W, BH_H);
    cv.cvtColor(rgb, gray, cv.COLOR_RGB2GRAY);
    cv.cvtColor(rgb, lab, cv.COLOR_RGB2Lab);
    cv.resize(gray, gs, size, 0, 0, cv.INTER_AREA);
    cv.resize(lab, ls, size, 0, 0, cv.INTER_AREA);
    const out = [];
    blockHashes(gs.data, 1, 0, out);
    const ld = ls.data;
    blockHashes(ld, 3, 1, out);
    blockHashes(ld, 3, 2, out);
    return out.join('');
  } finally {
    gray.delete(); lab.delete(); gs.delete(); ls.delete();
  }
}

/** Direct {lo, hi} bh1 query from a 200x280 RGB Mat (skips hex encode/decode). */
export function bh1Query(rgb) {
  const gray = new cv.Mat();
  const lab = new cv.Mat();
  const gs = new cv.Mat();
  const ls = new cv.Mat();
  try {
    const size = new cv.Size(BH_W, BH_H);
    cv.cvtColor(rgb, gray, cv.COLOR_RGB2GRAY);
    cv.cvtColor(rgb, lab, cv.COLOR_RGB2Lab);
    cv.resize(gray, gs, size, 0, 0, cv.INTER_AREA);
    cv.resize(lab, ls, size, 0, 0, cv.INTER_AREA);
    const q0 = { lo: new Uint32Array(36), hi: new Uint8Array(36) };
    blockHashesInto(gs.data, 1, 0, 0, q0);
    const ld = ls.data;
    blockHashesInto(ld, 3, 1, 12, q0);
    blockHashesInto(ld, 3, 2, 24, q0);
    return q0;
  } finally {
    gray.delete(); lab.delete(); gs.delete(); ls.delete();
  }
}

/**
 * Compute [bh1(rgb), bh1(rot180(rgb))] in a single cvtColor + resize + DCT pass via 180° DCT symmetry.
 */
export function bh1Pair(rgb) {
  const gray = new cv.Mat();
  const lab = new cv.Mat();
  const gs = new cv.Mat();
  const ls = new cv.Mat();
  try {
    const size = new cv.Size(BH_W, BH_H);
    cv.cvtColor(rgb, gray, cv.COLOR_RGB2GRAY);
    cv.cvtColor(rgb, lab, cv.COLOR_RGB2Lab);
    cv.resize(gray, gs, size, 0, 0, cv.INTER_AREA);
    cv.resize(lab, ls, size, 0, 0, cv.INTER_AREA);
    const out0 = [];
    const out180 = [];
    blockHashes(gs.data, 1, 0, out0, out180);
    const ld = ls.data;
    blockHashes(ld, 3, 1, out0, out180);
    blockHashes(ld, 3, 2, out0, out180);
    return [out0.join(''), out180.join('')];
  } finally {
    gray.delete(); lab.delete(); gs.delete(); ls.delete();
  }
}

/** Direct [{lo, hi}, {lo, hi}] pair for 0° and 180° (skips hex encode/decode). */
export function bh1PairQueries(rgb) {
  const gray = new cv.Mat();
  const lab = new cv.Mat();
  const gs = new cv.Mat();
  const ls = new cv.Mat();
  try {
    const size = new cv.Size(BH_W, BH_H);
    cv.cvtColor(rgb, gray, cv.COLOR_RGB2GRAY);
    cv.cvtColor(rgb, lab, cv.COLOR_RGB2Lab);
    cv.resize(gray, gs, size, 0, 0, cv.INTER_AREA);
    cv.resize(lab, ls, size, 0, 0, cv.INTER_AREA);
    const q0 = { lo: new Uint32Array(36), hi: new Uint8Array(36) };
    const q180 = { lo: new Uint32Array(36), hi: new Uint8Array(36) };
    blockHashesInto(gs.data, 1, 0, 0, q0, q180);
    const ld = ls.data;
    blockHashesInto(ld, 3, 1, 12, q0, q180);
    blockHashesInto(ld, 3, 2, 24, q0, q180);
    return [q0, q180];
  } finally {
    gray.delete(); lab.delete(); gs.delete(); ls.delete();
  }
}

const SRGB_LIN = new Float64Array(256);
for (let i = 0; i < 256; i++) {
  const v = i / 255;
  SRGB_LIN[i] = v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}
const GRAY96 = new Uint8Array(BH_W * BH_H);
const A96 = new Uint8Array(BH_W * BH_H);
const B96 = new Uint8Array(BH_W * BH_H);
const INV_XN = 1 / 0.950456;
const INV_ZN = 1 / 1.088754;
const LAB_OFF = 16 / 116;

/**
 * Pure-JS zero-OpenCV bh1 pair + glare + monochrome check directly from RGBA image pixels.
 * Area-averages width×height RGBA directly into 96×128 gray + CIE Lab and packs {lo, hi} queries.
 */
export function bh1PairFromRgba(rgba, width, height) {
  const W = width | 0;
  const H = height | 0;
  const nh = globalThis.nspNativeHash;
  if (nh?.bh1PairFromRgba && W > 0 && H > 0) {
    const nat = nh.bh1PairFromRgba(rgba, W, H);
    if (nat) {
      return {
        queries: [{ lo: nat.lo0, hi: nat.hi0 }, { lo: nat.lo180, hi: nat.hi180 }],
        glare: nat.glare,
        grayOnly: nat.grayOnly,
      };
    }
  }
  const stride = W * 4;
  let glareN = 0;
  let chromaSum = 0;
  const totalPx = BH_W * BH_H;
  for (let oy = 0; oy < BH_H; oy++) {
    const sy0 = Math.floor((oy * H) / BH_H);
    const sy1 = Math.max(sy0 + 1, Math.floor(((oy + 1) * H) / BH_H));
    const stepY = Math.max(1, ((sy1 - sy0) / 4) | 0);
    const outRow = oy * BH_W;
    for (let ox = 0; ox < BH_W; ox++) {
      const sx0 = Math.floor((ox * W) / BH_W);
      const sx1 = Math.max(sx0 + 1, Math.floor(((ox + 1) * W) / BH_W));
      const stepX = Math.max(1, ((sx1 - sx0) / 4) | 0);
      let rs = 0, gs = 0, bs = 0, cnt = 0;
      for (let y = sy0; y < sy1; y += stepY) {
        const rowOff = y * stride;
        for (let x = sx0; x < sx1; x += stepX) {
          const p = rowOff + (x << 2);
          rs += rgba[p];
          gs += rgba[p + 1];
          bs += rgba[p + 2];
          cnt++;
        }
      }
      const inv = 1 / cnt;
      const r = Math.round(rs * inv);
      const g = Math.round(gs * inv);
      const b = Math.round(bs * inv);
      const idx = outRow + ox;
      GRAY96[idx] = Math.round(0.299 * r + 0.587 * g + 0.114 * b);
      const hi = r > g ? (r > b ? r : b) : (g > b ? g : b);
      const lo = r < g ? (r < b ? r : b) : (g < b ? g : b);
      const diff = hi - lo;
      chromaSum += diff;
      if (hi >= 225 && diff * 255 <= 60 * hi) glareN++;
      const R = SRGB_LIN[r], G = SRGB_LIN[g], B = SRGB_LIN[b];
      const X = (0.412453 * R + 0.357580 * G + 0.180423 * B) * INV_XN;
      const Y = 0.212671 * R + 0.715160 * G + 0.072169 * B;
      const Z = (0.019334 * R + 0.119193 * G + 0.950227 * B) * INV_ZN;
      const fX = X > 0.008856 ? Math.cbrt(X) : 7.787 * X + LAB_OFF;
      const fY = Y > 0.008856 ? Math.cbrt(Y) : 7.787 * Y + LAB_OFF;
      const fZ = Z > 0.008856 ? Math.cbrt(Z) : 7.787 * Z + LAB_OFF;
      const av = Math.round(500 * (fX - fY) + 128);
      const bv = Math.round(200 * (fY - fZ) + 128);
      A96[idx] = av < 0 ? 0 : (av > 255 ? 255 : av);
      B96[idx] = bv < 0 ? 0 : (bv > 255 ? 255 : bv);
    }
  }
  const q0 = { lo: new Uint32Array(36), hi: new Uint8Array(36) };
  const q180 = { lo: new Uint32Array(36), hi: new Uint8Array(36) };
  blockHashesInto(GRAY96, 1, 0, 0, q0, q180);
  blockHashesInto(A96, 1, 0, 12, q0, q180);
  blockHashesInto(B96, 1, 0, 24, q0, q180);
  return {
    queries: [q0, q180],
    glare: glareN / totalPx,
    grayOnly: (chromaSum / totalPx) < 2.0,
  };
}

function cropResize(rgb, r, w, h) {
  const W = rgb.cols, H = rgb.rows;
  const x = Math.floor(W * r[0]), y = Math.floor(H * r[1]);
  const rw = Math.min(Math.floor(W * r[2]), W - x), rh = Math.min(Math.floor(H * r[3]), H - y);
  const roi = rgb.roi(new cv.Rect(x, y, rw, rh));
  const small = new cv.Mat();
  try {
    cv.resize(roi, small, new cv.Size(w, h), 0, 0, cv.INTER_AREA);
    const d = small.data;
    const g = new Float64Array(w * h);
    for (let i = 0; i < w * h; i++) g[i] = 0.299 * d[i * 3] + 0.587 * d[i * 3 + 1] + 0.114 * d[i * 3 + 2];
    return g;
  } finally {
    roi.delete(); small.delete();
  }
}

function phashRegion(rgb, r) {
  const px = cropResize(rgb, r, 32, 32);
  for (let i = 0; i < px.length; i++) px[i] = Math.floor(px[i]);
  const t = new Float64Array(8 * 32);
  for (let s = 0; s < 32; s++) {
    for (let k = 0; k < 8; k++) {
      const c = C32[k * 32 + s];
      for (let x = 0; x < 32; x++) t[k * 32 + x] += c * px[s * 32 + x];
    }
  }
  const low = new Float64Array(64);
  for (let k = 0; k < 8; k++) {
    for (let l = 0; l < 8; l++) {
      let v = 0;
      for (let x = 0; x < 32; x++) v += t[k * 32 + x] * C32[l * 32 + x];
      low[k * 8 + l] = v;
    }
  }
  const sorted = low.slice(1).sort();
  const m = sorted[31];
  const bits = new Uint8Array(64);
  for (let i = 0; i < 64; i++) bits[i] = low[i] > m ? 1 : 0;
  return packHex(bits, 64);
}

function dhashRegion(rgb) {
  const g = cropResize(rgb, DH_R, 9, 8);
  const bits = new Uint8Array(64);
  for (let y = 0; y < 8; y++) for (let x = 0; x < 8; x++) bits[y * 8 + x] = g[y * 9 + x] > g[y * 9 + x + 1] ? 1 : 0;
  return packHex(bits, 64);
}

function ahashRegion(rgb) {
  const g = cropResize(rgb, AH_R, 8, 8);
  let sum = 0;
  for (let i = 0; i < 64; i++) sum += g[i];
  const mean = sum / 64;
  const bits = new Uint8Array(64);
  for (let i = 0; i < 64; i++) bits[i] = g[i] > mean ? 1 : 0;
  return packHex(bits, 64);
}

export function ph1(rgb) {
  return REGIONS.map((r) => phashRegion(rgb, r)).join('') + dhashRegion(rgb) + ahashRegion(rgb);
}

export function hashCard(rgb) {
  return { bh: bh1(rgb), ph: ph1(rgb), glare: glareScore(rgb) };
}

function pop32(x) {
  x -= (x >>> 1) & 0x55555555;
  x = (x & 0x33333333) + ((x >>> 2) & 0x33333333);
  return (((x + (x >>> 4)) & 0x0f0f0f0f) * 0x01010101) >>> 24;
}

export function bh1Blocks(hex) {
  const out = [];
  for (let i = 0; i < 36; i++) {
    const s = hex.slice(i * 9, i * 9 + 9);
    out.push([parseInt(s.slice(0, 1), 16), parseInt(s.slice(1), 16) >>> 0]);
  }
  return out;
}

export function bh1Distance(hexA, hexB) {
  const A = bh1Blocks(hexA), B = bh1Blocks(hexB);
  const ch = [0, 0, 0];
  for (let i = 0; i < 36; i++) ch[(i / 12) | 0] += pop32(A[i][0] ^ B[i][0]) + pop32(A[i][1] ^ B[i][1]);
  const g = ch[0] / 12, a = ch[1] / 12, b = ch[2] / 12;
  return { g, a, b, d: (g + 0.5 * a + 0.5 * b) / 2 };
}

export function ph1Distance(hexA, hexB) {
  const out = [];
  for (let r = 0; r < 6; r++) {
    let n = 0;
    for (let h = 0; h < 2; h++) {
      const o = r * 16 + h * 8;
      n += pop32((parseInt(hexA.slice(o, o + 8), 16) ^ parseInt(hexB.slice(o, o + 8), 16)) >>> 0);
    }
    out.push(n);
  }
  return out;
}
