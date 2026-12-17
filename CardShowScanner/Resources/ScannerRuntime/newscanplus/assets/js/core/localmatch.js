/**
 * localmatch.js - on-device bh1 matching against a loaded pack (same scoring as the service matcher).
 *
 * Exports
 *   GAP_MIN = 1.5, PRINT_WIN = 1.5, PRINT_MARGIN = 1.0
 *   queryFromHex(bh1hex) -> {lo: Uint32Array(36), hi: Uint8Array(36)}
 *   confidence(d, gap) -> 0..97   calibrated P(card identity correct) in % (see CONF_W)
 *   refDistance(pack, query, i) -> d of one pack ref against one query (no prefilter)
 *   matchFrames(pack, frames, {k=5, prefilter=400, glare=0, allow=null}) -> Result
 *     allow: optional Uint8Array(n); refs with allow[i] = 0 (set lock / exclusions) never enter the pool, so they
 *     can neither win nor count as the gap rival. Same-art siblings outside it are left out of the printing rank.
 *     frames: Array<Array<query>> (candidates per frame). Per frame each ref takes its best candidate;
 *     frames are fused by mean. Gray-only prefilter per candidate, then full d on the union.
 *     Result: {accepted, gap, hint, confidence, best: {i, d, cand, frame, match_pct, confidence, siblings: i[], printing},
 *              top: [{i, d, match_pct, confidence}]}
 *     top[].confidence: the winner's confidence for its own art cluster, else scaled by exp(-(d - d1) / RIVAL_TAU)
 *     so a candidate 1.5 bits worse (the accept gap) shows ~8% of the winner's value.
 *     The prefilter pool is cached on each query object (per pack), so re-matching a query in later fused
 *     frames or a wider candidate stage costs only the full-d pass. Queries must not be mutated.
 * d = (g + 0.5a + 0.5b) / 2 in mean bits per block (0..36). Siblings (same art cluster) and refs of the
 * winner's printing group (same base name) never count against the gap: the gap accepts the card, and which
 * printing it is goes to the printing rank below (ambiguous -> the picker).
 * match_pct = 100(1 - d/18) is the raw distance on a 0..100 scale (real correct photos sit at 40-70%); show
 * confidence to users, keep match_pct for diagnostics.
 *
 * Printing re-rank. Candidates = the bh1 winner, its art-cluster siblings, and refs of its printing group
 * (same base name; pack.cl[n + i], see pack.js) whose fused d is within PRINT_WIN of the winner. They are ranked
 * by fused gray-channel bh1 (mean bits per gray block). best.printing = {state, margin, cands: i[]}:
 *   'single'    no other printing in play
 *   'likely'    runner-up is >= PRINT_MARGIN worse: best.i = the ranked winner. A result accepted only through
 *               same-name refs (the art gap alone is under GAP_MIN) is 'ambiguous' instead.
 *   'ambiguous' best.i stays the bh1 winner; the UI should offer cands as "printing: pick"
 * cands is best-first and includes best.i; siblings = cands without best.i (max 6). The gap rule is unchanged.
 */

// bh1-only equivalent of the service's fused gap 2.0 (phase-3 calibration: <= 0.6% wrong accepts in-set, 1.3% category-wide)
export const GAP_MIN = 1.5;
// Real MTG pack captures (lab reports/sibrank.md): gray-bh1 margin >= 1.0 names the right printing 85-91% of the
// time on 4-13% of scans; below it the printings are a coin toss (54% vs 38% chance), so they are left to the user.
export const PRINT_WIN = 1.5;
export const PRINT_MARGIN = 1.0;
const PRINT_MAX = 16;
const RANDOM_D = 18;
// Logistic P(correct | gap, d), g = min(gap, 6): fit on 12,037 real phase-3 captures (pack warps, raw photos,
// glare singles/bursts, corpus) re-scored bh1-only against the whole game pack; same-art siblings count as
// correct (lab scripts/quickconf, reports/quickconf.md). A frames term was left out: its only evidence is one
// glare-burst set with no fused failures, and it would push 3-frame guesses with tiny gaps above 95%.
// CONF_MAX: raw phone-like captures (MTG + Pokemon) top out at 96-97% observed even at large gaps.
const CONF_W = [-2.1722, -0.9135, 5.1298, -0.0537];
const CONF_GAP_CAP = 6;
const CONF_MAX = 97;
const RIVAL_TAU = 0.6;

export function rivalConfidence(bestConf, dBest, d) {
    return Math.max(0, Math.round(bestConf * Math.exp(-Math.max(0, d - dBest) / RIVAL_TAU)));
}

export function confidence(d, gap) {
    const g = Math.min(Math.max(gap, 0), CONF_GAP_CAP);
    const z = CONF_W[0] + CONF_W[1] * g + CONF_W[2] * Math.sqrt(g) + CONF_W[3] * d;
    return Math.min(CONF_MAX, Math.round(100 / (1 + Math.exp(-z))));
}

function popcnt(x) {
    x -= (x >>> 1) & 0x55555555;
    x = (x & 0x33333333) + ((x >>> 2) & 0x33333333);
    return (((x + (x >>> 4)) & 0x0f0f0f0f) * 0x01010101) >>> 24;
}

const NIB = new Uint8Array([0, 1, 1, 2, 1, 2, 2, 3, 1, 2, 2, 3, 2, 3, 3, 4]);
const POP16 = new Uint8Array(65536);
for (let i = 1; i < 65536; i++) POP16[i] = POP16[i >> 1] + (i & 1);
const GW = 14;
const GRAY_MAX = 12 * 36;

// Gray blocks of every ref packed contiguously for the prefilter scan: 12 low words, then the 12 high nibbles
// in two words (6 each). Built once per pack (keyed on pack.lo). When WebAssembly is available, the packed
// words live directly inside a WebAssembly.Memory so topByGray runs hardware i64.popcnt + inline histogram
// (~10x faster than JS POP16 table lookups, bit-exact, zero extra dependencies).
const grayCache = new WeakMap();
const nativePackCache = new WeakMap();

function getNativeMatcher() {
    const m = typeof globalThis !== 'undefined' ? globalThis.nspNativeMatcher : null;
    return m && typeof m.preparePack === 'function' && typeof m.topByGray === 'function' && typeof m.scoreIds === 'function' ? m : null;
}

function nativePackHandle(pack, native) {
    let entry = nativePackCache.get(pack.lo);
    if (!entry || entry.native !== native || entry.n !== pack.n) {
        entry = { native, n: pack.n, handle: native.preparePack(pack.lo, pack.hi, pack.n) };
        nativePackCache.set(pack.lo, entry);
    }
    return entry.handle;
}

let grayWasmMod = undefined;
function getGrayWasmMod() {
    if (grayWasmMod !== undefined) return grayWasmMod;
    try {
        if (typeof WebAssembly !== 'object' || typeof WebAssembly.Module !== 'function') {
            grayWasmMod = null;
            return null;
        }
        const lebU = (n) => {
            const a = [];
            do { let b = n & 0x7f; n >>>= 7; if (n) b |= 0x80; a.push(b); } while (n);
            return a;
        };
        const sec = (id, body) => [id, ...lebU(body.length), ...body];
        // func scan(0:n, 1:gOff, 2:qOff, 3:dOff, 4:hOff)
        // locals: 5..11 = q0..q6 (i64), 12 = end (i32), 13 = s (i32), 14 = p (i32), 15 = hEnd (i32)
        const types = sec(1, [1, 0x60, 5, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0]);
        const imports = sec(2, [1, 1, 0x65, 1, 0x6d, 0x02, 0x00, 1]); // env e.m memory min=1
        const funcs = sec(3, [1, 0]);
        const exports = sec(7, [1, 4, 0x73, 0x63, 0x61, 0x6e, 0x00, 0]); // "scan"
        const b = [];
        // zero hist[0..GRAY_MAX] (433 u32s = 1732 bytes)
        b.push(0x20, 4, 0x21, 14); // p = hOff
        b.push(0x20, 4, 0x41, ...lebU((GRAY_MAX + 1) * 4), 0x6a, 0x21, 15); // hEnd = hOff + 1732
        b.push(0x02, 0x40, 0x03, 0x40);
        b.push(0x20, 14, 0x20, 15, 0x4f, 0x0d, 1); // if p >= hEnd break
        b.push(0x20, 14, 0x41, 0, 0x36, 0x02, 0x00); // i32.store(p, 0)
        b.push(0x20, 14, 0x41, 4, 0x6a, 0x21, 14); // p += 4
        b.push(0x0c, 0, 0x0b, 0x0b);
        // load q0..q6 into locals 5..11
        for (let k = 0; k < 7; k++) {
            b.push(0x20, 2, 0x29, 0x03, ...lebU(k * 8), 0x21, 5 + k);
        }
        // end = dOff + (n << 1) -> local 12
        b.push(0x20, 3, 0x20, 0, 0x41, 1, 0x74, 0x6a, 0x21, 12);
        // main loop over cards
        b.push(0x02, 0x40, 0x03, 0x40);
        b.push(0x20, 3, 0x20, 12, 0x4f, 0x0d, 1); // if dOff >= end break
        for (let k = 0; k < 7; k++) {
            b.push(0x20, 1, 0x29, 0x03, ...lebU(k * 8), 0x20, 5 + k, 0x85, 0x7b); // load ^ qk; i64.popcnt
            if (k > 0) b.push(0x7c); // i64.add
        }
        b.push(0xa7, 0x21, 13); // s = i32.wrap_i64(sum)
        b.push(0x20, 3, 0x20, 13, 0x3b, 0x01, 0x00); // i32.store16(dOff, s)
        // p = hOff + (s << 2); i32.store(p, i32.load(p) + 1)
        b.push(0x20, 4, 0x20, 13, 0x41, 2, 0x74, 0x6a, 0x22, 14);
        b.push(0x20, 14, 0x28, 0x02, 0x00, 0x41, 1, 0x6a, 0x36, 0x02, 0x00);
        b.push(0x20, 1, 0x41, 56, 0x6a, 0x21, 1); // gOff += 56
        b.push(0x20, 3, 0x41, 2, 0x6a, 0x21, 3);  // dOff += 2
        b.push(0x0c, 0, 0x0b, 0x0b, 0x0b); // br 0; end loop; end block; end func
        const locals = [2, 7, 0x7e, 4, 0x7f]; // 7 i64 (5..11), 4 i32 (12..15)
        const fnBody = [...locals, ...b];
        const code = sec(10, [1, ...lebU(fnBody.length), ...fnBody]);
        const bytes = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...types, ...imports, ...funcs, ...exports, ...code]);
        grayWasmMod = new WebAssembly.Module(bytes);
    } catch {
        grayWasmMod = null;
    }
    return grayWasmMod;
}

function grayWords(lo, hi, o, out, at) {
    for (let b = 0; b < 12; b++) out[at + b] = lo[o + b];
    let w0 = 0, w1 = 0;
    for (let b = 0; b < 6; b++) {
        w0 |= hi[o + b] << (4 * b);
        w1 |= hi[o + 6 + b] << (4 * b);
    }
    out[at + 12] = w0 >>> 0;
    out[at + 13] = w1 >>> 0;
}

function grayPackEntry(pack) {
    let entry = grayCache.get(pack.lo);
    if (!entry) {
        const n = pack.n;
        const mod = getGrayWasmMod();
        if (mod && n > 0) {
            try {
                const gBytes = n * GW * 4;
                const qOff = (gBytes + 7) & ~7;
                const hOff = qOff + 64;
                const dOff = hOff + (GRAY_MAX + 1) * 4;
                const totalBytes = dOff + n * 2 + 64;
                const pages = Math.max(1, Math.ceil(totalBytes / 65536));
                const mem = new WebAssembly.Memory({ initial: pages });
                const inst = new WebAssembly.Instance(mod, { e: { m: mem } });
                const G = new Uint32Array(mem.buffer, 0, n * GW);
                for (let i = 0; i < n; i++) grayWords(pack.lo, pack.hi, i * 36, G, i * GW);
                entry = {
                    G,
                    wasm: {
                        scan: inst.exports.scan,
                        qOff,
                        hOff,
                        dOff,
                        qView: new Uint32Array(mem.buffer, qOff, GW),
                        hView: new Uint32Array(mem.buffer, hOff, GRAY_MAX + 1),
                        dView: new Uint16Array(mem.buffer, dOff, n),
                    },
                };
            } catch {
                entry = null;
            }
        }
        if (!entry) {
            const G = new Uint32Array(n * GW);
            for (let i = 0; i < n; i++) grayWords(pack.lo, pack.hi, i * 36, G, i * GW);
            entry = { G, wasm: null };
        }
        grayCache.set(pack.lo, entry);
    }
    return entry;
}

function grayPack(pack) {
    return grayPackEntry(pack).G;
}

let scratchDist = new Uint16Array(0);
let scratchMark = new Uint8Array(0);
let scratchIds = new Int32Array(0);
let scratchScores = new Float64Array(0);
let scratchBestD = new Float64Array(0);
let scratchBestC = new Int32Array(0);
const hist = new Uint32Array(GRAY_MAX + 1);

export function queryFromHex(hex) {
    const lo = new Uint32Array(36);
    const hi = new Uint8Array(36);
    for (let b = 0; b < 36; b++) {
        const s = hex.slice(b * 9, b * 9 + 9);
        hi[b] = parseInt(s[0], 16);
        lo[b] = parseInt(s.slice(1), 16) >>> 0;
    }
    return { lo, hi };
}

function grayDist(pack, q, i) {
    const o = i * 36;
    let s = 0;
    for (let b = 0; b < 12; b++) s += popcnt(pack.lo[o + b] ^ q.lo[b]) + NIB[pack.hi[o + b] ^ q.hi[b]];
    return s;
}

/** Full bh1 distance d of pack ref i to query q, as matchFrames scores it (one frame, one candidate). */
export function refDistance(pack, q, i) {
    return fullDist(pack, q, i);
}

function fullDist(pack, q, i) {
    const lo = pack.lo, hi = pack.hi, ql = q.lo, qh = q.hi;
    const o = i * 36;
    let g = 0, a = 0, c = 0;
    for (let b = 0; b < 12; b++) {
        const x = lo[o + b] ^ ql[b], y = lo[o + b + 12] ^ ql[b + 12], z = lo[o + b + 24] ^ ql[b + 24];
        g += POP16[x & 0xffff] + POP16[x >>> 16] + NIB[hi[o + b] ^ qh[b]];
        a += POP16[y & 0xffff] + POP16[y >>> 16] + NIB[hi[o + b + 12] ^ qh[b + 12]];
        c += POP16[z & 0xffff] + POP16[z >>> 16] + NIB[hi[o + b + 24] ^ qh[b + 24]];
    }
    return (g / 12 + 0.5 * (a / 12) + 0.5 * (c / 12)) / 2;
}

export function warmGrayPack(pack) {
    if (pack?.lo && pack?.n) {
        const native = getNativeMatcher();
        if (native) nativePackHandle(pack, native);
        else grayPack(pack);
    }
    if (pack?.cl && pack?.n) clusterMap(pack);
}

const clusterCache = new WeakMap();

function clusterMap(pack) {
    const cl = pack?.cl;
    if (!cl) return null;
    let map = clusterCache.get(cl);
    if (!map) {
        map = new Map();
        const n = pack.n;
        for (let i = 0; i < n; i++) {
            const c = cl[i];
            if (c >= 0) {
                let list = map.get(c);
                if (!list) {
                    list = [];
                    map.set(c, list);
                }
                list.push(i);
            }
        }
        clusterCache.set(cl, map);
    }
    return map;
}

function normalizeAllow(allow, n) {
    if (!allow || allow.length < n) return null;
    if (allow instanceof Uint8Array) {
        const view = allow.length === n ? allow : allow.subarray(0, n);
        if (view.indexOf(0) < 0) return null;
        return allow;
    }
    for (let i = 0; i < n; i++) {
        if (!allow[i]) return allow;
    }
    return null;
}

// The m refs with the lowest gray distance (ties at the cut-off: lowest index first). One linear pass with a
// distance histogram instead of a running top-m list. When m < 1600 and pack.n > 1600, also extracts the top
// 1600 ids from the same distance array so a widening fallback (400 -> 1600) costs 0 extra 116k scans.
function topByGray(pack, q, m, allow = null, wantWide = false) {
    const n = pack.n;
    const native = getNativeMatcher();
    if (native && pack?.lo && pack?.hi && q?.lo && q?.hi) {
        const allowU8 = allow
            ? (allow instanceof Uint8Array ? allow : Uint8Array.from({ length: n }, (_, i) => (allow[i] ? 1 : 0)))
            : null;
        return native.topByGray(nativePackHandle(pack, native), q.lo, q.hi, m, allowU8, Boolean(wantWide));
    }
    if (allow) {
        let allowed = 0;
        for (let i = 0; i < n; i++) if (allow[i]) allowed++;
        if (allowed <= m) {
            const out = new Int32Array(allowed);
            for (let i = 0, k = 0; i < n; i++) if (allow[i]) out[k++] = i;
            return { ids: out, wideIds: out, wideM: allowed };
        }
    } else if (n <= m) {
        const out = Int32Array.from({ length: n }, (_, i) => i);
        return { ids: out, wideIds: out, wideM: n };
    }
    const entry = grayPackEntry(pack);
    const G = entry.G;
    let dist;
    let hArr;
    if (!allow && entry.wasm) {
        const w = entry.wasm;
        grayWords(q.lo, q.hi, 0, w.qView, 0);
        w.scan(n, 0, w.qOff, w.dOff, w.hOff);
        dist = w.dView;
        hArr = w.hView;
    } else {
        const qw = new Uint32Array(GW);
        grayWords(q.lo, q.hi, 0, qw, 0);
        if (scratchDist.length < n) scratchDist = new Uint16Array(n);
        dist = scratchDist;
        hist.fill(0);
        hArr = hist;
        const q0 = qw[0], q1 = qw[1], q2 = qw[2], q3 = qw[3], q4 = qw[4], q5 = qw[5], q6 = qw[6];
        const q7 = qw[7], q8 = qw[8], q9 = qw[9], q10 = qw[10], q11 = qw[11], q12 = qw[12], q13 = qw[13];
        const P = POP16;
        for (let i = 0, o = 0; i < n; i++, o += GW) {
            let x, s;
            x = G[o] ^ q0; s = P[x & 0xffff] + P[x >>> 16];
            x = G[o + 1] ^ q1; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 2] ^ q2; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 3] ^ q3; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 4] ^ q4; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 5] ^ q5; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 6] ^ q6; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 7] ^ q7; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 8] ^ q8; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 9] ^ q9; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 10] ^ q10; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 11] ^ q11; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 12] ^ q12; s += P[x & 0xffff] + P[x >>> 16];
            x = G[o + 13] ^ q13; s += P[x & 0xffff] + P[x >>> 16];
            if (allow && !allow[i]) {
                dist[i] = 0xffff;
                continue;
            }
            dist[i] = s;
            hArr[s]++;
        }
    }
    const findCut = (target) => {
        let cut = 0, below = 0;
        while (cut <= GRAY_MAX && below + hArr[cut] < target) below += hArr[cut++];
        return { cut, atCut: target - below };
    };
    const wideM = wantWide && m < 1600 && n > m ? Math.min(1600, n) : 0;
    if (!wideM) {
        const { cut, atCut: initAt } = findCut(m);
        let atCut = initAt, k = 0;
        const out = new Int32Array(m);
        for (let i = 0; i < n && k < m; i++) {
            const d = dist[i];
            if (d <= cut) {
                if (d < cut) out[k++] = i;
                else if (atCut > 0) { out[k++] = i; atCut--; }
            }
        }
        return { ids: k === m ? out : out.subarray(0, k), wideIds: null, wideM: 0 };
    }
    const c1 = findCut(m);
    const c2 = findCut(wideM);
    const out1 = new Int32Array(m);
    const out2 = new Int32Array(wideM);
    let k1 = 0, a1 = c1.atCut;
    let k2 = 0, a2 = c2.atCut;
    const cut1 = c1.cut, cut2 = c2.cut;
    for (let i = 0; i < n && k2 < wideM; i++) {
        const d = dist[i];
        if (d <= cut2) {
            if (d < cut2) out2[k2++] = i;
            else if (a2 > 0) { out2[k2++] = i; a2--; }
            if (k1 < m && d <= cut1) {
                if (d < cut1) out1[k1++] = i;
                else if (a1 > 0) { out1[k1++] = i; a1--; }
            }
        }
    }
    return {
        ids: k1 === m ? out1 : out1.subarray(0, k1),
        wideIds: k2 === wideM ? out2 : out2.subarray(0, k2),
        wideM,
    };
}

function poolOf(pack, q, m, allow, wantWide = m === 400) {
    const c = q.pool;
    if (c && c.lo === pack.lo && c.allow === allow) {
        if (c.m === m) return c.ids;
        if (c.wideIds && c.wideM === m) return c.wideIds;
    }
    const { ids, wideIds, wideM } = topByGray(pack, q, m, allow, wantWide);
    Object.defineProperty(q, 'pool', { value: { lo: pack.lo, m, allow, ids, wideIds, wideM }, writable: true, configurable: true, enumerable: false });
    return ids;
}

/**
 * Batch-precompute gray prefilter pools for an array of query objects ({ lo, hi }) in ONE 4-core AVX-512
 * native pass over pack->grayTiles. Bit-exact with individual topByGray/topByGrayPair calls!
 */
export function prewarmGrayPools(pack, loList, hiList, allow = null, m = 400, wantWide = true) {
    const native = getNativeMatcher();
    if (!native?.topByGrayBatch || !pack?.lo || !pack?.hi || !Array.isArray(loList) || !Array.isArray(hiList) || loList.length < 2 || loList.length !== hiList.length) return null;
    const normAllow = normalizeAllow(allow, pack.n);
    const handle = nativePackHandle(pack, native);
    const raw = native.topByGrayBatch(handle, loList, hiList, normAllow, m, Boolean(wantWide));
    if (!Array.isArray(raw) || raw.length !== loList.length) return null;
    const out = new Array(raw.length);
    for (let i = 0; i < raw.length; i++) {
        const r = raw[i];
        out[i] = { lo: pack.lo, m, allow: normAllow, ids: r.ids, wideIds: r.wideIds, wideM: r.wideM };
    }
    return out;
}

const pct = (d) => Math.max(0, Math.min(100, 100 * (1 - d / RANDOM_D)));

function printingCands(pack, order, top1, allow) {
    const { n, cl } = pack;
    const cluster = cl[top1.i];
    const group = cl.length >= 2 * n ? cl[n + top1.i] : -1;
    const out = [top1.i];
    const seen = new Set(out);
    for (const o of order) {
        if (o.d - top1.d > PRINT_WIN || out.length >= PRINT_MAX) break;
        if (seen.has(o.i)) continue;
        if ((cluster >= 0 && cl[o.i] === cluster) || (group >= 0 && cl[n + o.i] === group)) {
            out.push(o.i);
            seen.add(o.i);
        }
    }
    if (cluster >= 0 && out.length < PRINT_MAX) {
        const members = clusterMap(pack)?.get(cluster);
        if (members) {
            for (let k = 0; k < members.length && out.length < PRINT_MAX; k++) {
                const i = members[k];
                if (!seen.has(i) && (!allow || allow[i])) {
                    out.push(i);
                    seen.add(i);
                }
            }
        }
    }
    return out;
}

function rankPrintings(pack, frames, cands) {
    if (cands.length < 2) return { state: 'single', margin: 0, cands };
    const score = cands.map((i) => {
        let s = 0;
        for (const qs of frames) {
            let b = Infinity;
            for (const q of qs) b = Math.min(b, grayDist(pack, q, i));
            s += b;
        }
        return { i, g: s / frames.length / 12 };
    }).sort((x, y) => x.g - y.g);
    const margin = score[1].g - score[0].g;
    return { state: margin >= PRINT_MARGIN ? 'likely' : 'ambiguous', margin, cands: score.map((s) => s.i) };
}

function fusedD(pack, frames, i, grayOnly = false) {
    let s = 0;
    for (const qs of frames) {
        let b = Infinity;
        for (const q of qs) b = Math.min(b, grayOnly ? grayDist(pack, q, i) / 12 : fullDist(pack, q, i));
        s += b;
    }
    return s / frames.length;
}

export function matchFrames(pack, frames, opts = {}) {
    const prefilterIn = opts.prefilter ?? 400;
    const result = matchFramesScored(pack, frames, { ...opts, prefilter: prefilterIn });
    const topD = result.top?.[0]?.d;
    // A weak gray-prefilter winner can drop a true bh1 neighbor whose contrast is in a/b (rank ~450 on gray).
    // One wider pass stays under a millisecond and only runs when the first answer is not already strong.
    if (
        !opts.noWiden
        && Array.isArray(frames) && frames.length === 1 && Number.isFinite(topD)
        && prefilterIn < 1600 && pack?.n > prefilterIn
        && (topD > 11.5 || (!result.accepted && topD > 10.5))
    ) {
        return matchFramesScored(pack, frames, { ...opts, prefilter: 1600 });
    }
    return result;
}

function matchFramesScored(pack, frames, { k = 5, prefilter = 400, glare = 0, allow = null, grayOnly = false, noWiden = false } = {}) {
    allow = normalizeAllow(allow, pack.n);
    const wantWide = !noWiden && prefilter === 400;
    const native = getNativeMatcher();
    // Fused single-frame single/dual-orientation native fast path: union + AVX-512 VPOPCNTDQ scoring + summary in ONE call!
    if (native?.scorePairAndSummarize && frames.length === 1 && (frames[0].length === 1 || frames[0].length === 2) && pack?.lo && pack?.hi && pack?.cl) {
        const singleOri = frames[0].length === 1;
        const q0 = frames[0][0], q1 = singleOri ? q0 : frames[0][1];
        const c0 = q0.pool, c1 = q1.pool;
        let p0 = (c0 && c0.lo === pack.lo && c0.allow === allow)
            ? (c0.m === prefilter ? c0.ids : (c0.wideIds && c0.wideM === prefilter ? c0.wideIds : null))
            : null;
        let p1 = singleOri ? p0 : ((c1 && c1.lo === pack.lo && c1.allow === allow)
            ? (c1.m === prefilter ? c1.ids : (c1.wideIds && c1.wideM === prefilter ? c1.wideIds : null))
            : null);
        const handle = nativePackHandle(pack, native);
        if (!p0 || !p1) {
            if (singleOri && native.topByGray) {
                const pr0 = native.topByGray(handle, q0.lo, q0.hi, prefilter, allow, Boolean(wantWide));
                q0.pool = { lo: pack.lo, m: prefilter, allow, ids: pr0.ids, wideIds: pr0.wideIds, wideM: pr0.wideM };
                p0 = pr0.ids;
                p1 = pr0.ids;
            } else if (!p0 && p1 && native.topByGray) {
                const pr0 = native.topByGray(handle, q0.lo, q0.hi, prefilter, allow, Boolean(wantWide));
                q0.pool = { lo: pack.lo, m: prefilter, allow, ids: pr0.ids, wideIds: pr0.wideIds, wideM: pr0.wideM };
                p0 = pr0.ids;
            } else if (p0 && !p1 && native.topByGray) {
                const pr1 = native.topByGray(handle, q1.lo, q1.hi, prefilter, allow, Boolean(wantWide));
                q1.pool = { lo: pack.lo, m: prefilter, allow, ids: pr1.ids, wideIds: pr1.wideIds, wideM: pr1.wideM };
                p1 = pr1.ids;
            } else {
                const pr = native.topByGrayPair(handle, q0.lo, q0.hi, q1.lo, q1.hi, prefilter, allow, wantWide);
                q0.pool = { lo: pack.lo, m: prefilter, allow, ids: pr.ids0, wideIds: pr.wideIds0, wideM: pr.wideM };
                if (!singleOri) {
                    q1.pool = { lo: pack.lo, m: prefilter, allow, ids: pr.ids1, wideIds: pr.wideIds1, wideM: pr.wideM };
                }
                p0 = pr.ids0;
                p1 = singleOri ? pr.ids0 : pr.ids1;
            }
        }
        const sm = native.scorePairAndSummarize(handle, q0.lo, q0.hi, q1.lo, q1.hi, p0, p1, Boolean(grayOnly), pack.cl, k, PRINT_WIN, PRINT_MAX);
        if (!sm || !sm.topI?.length) return { accepted: false, gap: 0, hint: 'retry', confidence: 0, best: null, top: [] };
        const top1 = { i: sm.topI[0], d: sm.topD[0], c: sm.topC[0] };
        // Exact early return before rankPrintings / topArr when matchFrames will unconditionally widen!
        if (wantWide && pack.n > prefilter && top1.d > 11.5) {
            return { accepted: false, gap: 0, hint: 'retry', confidence: 0, best: null, top: [{ i: top1.i, d: top1.d }] };
        }
        const cluster = pack.cl[top1.i];
        const group = pack.cl.length >= 2 * pack.n ? pack.cl[pack.n + top1.i] : -1;
        const isArt = (i) => cluster >= 0 && pack.cl[i] === cluster;
        const isSib = (i) => isArt(i) || (group >= 0 && pack.cl[pack.n + i] === group);
        const gap = sm.rivalD >= 0 ? sm.rivalD - top1.d : RANDOM_D;
        const artGap = sm.artRivalD >= 0 ? sm.artRivalD - top1.d : RANDOM_D;
        const topFlags = pack.flags ? pack.flags[top1.i] : -1;
        const topRef = topFlags < 0 ? pack.refs?.[top1.i] : null;
        const mtgWeakSink = pack.game === 'tcgp:1' && (
            topFlags >= 0
                ? ((top1.d >= 8.5 && (topFlags & 4) !== 0) || (top1.d >= 9.5 && (topFlags & 8) !== 0))
                : Boolean(topRef && (
                    (top1.d >= 8.5 && (/\b(?:art card|art series|unknown event)\b/i.test(`${topRef[1] || ''} ${topRef[4] || ''}`) || /^UNK$/i.test(String(topRef[3] || ''))))
                    || (top1.d >= 9.5 && /^SLD$/i.test(String(topRef[3] || '')))
                ))
        );
        const accepted = !mtgWeakSink && gap >= GAP_MIN && (artGap >= GAP_MIN || top1.d <= 10.5);
        const pOut = Array.from(sm.printCands);
        const seen = new Set(pOut);
        if (cluster >= 0 && pOut.length < PRINT_MAX) {
            const members = clusterMap(pack)?.get(cluster);
            if (members) {
                for (let mi = 0; mi < members.length && pOut.length < PRINT_MAX; mi++) {
                    const id = members[mi];
                    if (seen.has(id) || (allow && !allow[id])) continue;
                    pOut.push(id);
                    seen.add(id);
                }
            }
        }
        const ranked = rankPrintings(pack, frames, pOut);
        if (ranked.state === 'likely' && accepted && artGap < GAP_MIN) ranked.state = 'ambiguous';
        if (ranked.state !== 'likely' && ranked.cands[0] !== top1.i) {
            ranked.cands = [top1.i, ...ranked.cands.filter((i) => i !== top1.i)];
        }
        const bestI = ranked.cands[0];
        let bestD = top1.d;
        let bestC = top1.c;
        if (bestI !== top1.i) {
            const d0 = grayOnly ? grayDist(pack, q0, bestI) / 12 : fullDist(pack, q0, bestI);
            const d1 = grayOnly ? grayDist(pack, q1, bestI) / 12 : fullDist(pack, q1, bestI);
            bestC = d1 < d0 ? 1 : 0;
            bestD = bestC ? d1 : d0;
        }
        const conf = confidence(top1.d, accepted ? gap : Math.min(gap, artGap));
        const topArr = [];
        for (let ti = 0; ti < sm.topI.length; ti++) {
            const oi = sm.topI[ti], od = sm.topD[ti];
            topArr.push({
                i: oi, d: od, match_pct: pct(od),
                confidence: isArt(oi) || oi === top1.i || (isSib(oi) && od - top1.d <= PRINT_WIN) ? conf : rivalConfidence(conf, top1.d, od),
            });
        }
        return {
            accepted,
            gap,
            hint: accepted ? null : (glare > 0.2 ? 'tilt' : 'retry'),
            confidence: conf,
            best: {
                i: bestI,
                d: bestD,
                match_pct: pct(bestD),
                confidence: conf,
                cand: bestC,
                frame: 0,
                siblings: ranked.cands.slice(1, 7),
                printing: ranked,
            },
            top: topArr,
        };
    }

    if (scratchMark.length < pack.n) scratchMark = new Uint8Array(pack.n);
    const mark = scratchMark;
    const ids = [];
    if (native?.topByGrayPair && frames.length === 1 && frames[0].length === 2 && pack?.lo && pack?.hi) {
        const q0 = frames[0][0], q1 = frames[0][1];
        const c0 = q0.pool, c1 = q1.pool;
        const p0 = (c0 && c0.lo === pack.lo && c0.allow === allow)
            ? (c0.m === prefilter ? c0.ids : (c0.wideIds && c0.wideM === prefilter ? c0.wideIds : null))
            : null;
        const p1 = (c1 && c1.lo === pack.lo && c1.allow === allow)
            ? (c1.m === prefilter ? c1.ids : (c1.wideIds && c1.wideM === prefilter ? c1.wideIds : null))
            : null;
        if (p0 && p1) {
            for (let x = 0; x < p0.length; x++) { const i = p0[x]; if (!mark[i]) { mark[i] = 1; ids.push(i); } }
            for (let x = 0; x < p1.length; x++) { const i = p1[x]; if (!mark[i]) { mark[i] = 1; ids.push(i); } }
        } else {
            const handle = nativePackHandle(pack, native);
            const pr = native.topByGrayPair(handle, q0.lo, q0.hi, q1.lo, q1.hi, prefilter, allow, wantWide);
            Object.defineProperty(q0, 'pool', { value: { lo: pack.lo, m: prefilter, allow, ids: pr.ids0, wideIds: pr.wideIds0, wideM: pr.wideM }, writable: true, configurable: true, enumerable: false });
            Object.defineProperty(q1, 'pool', { value: { lo: pack.lo, m: prefilter, allow, ids: pr.ids1, wideIds: pr.wideIds1, wideM: pr.wideM }, writable: true, configurable: true, enumerable: false });
            for (let x = 0; x < pr.ids0.length; x++) { const i = pr.ids0[x]; if (!mark[i]) { mark[i] = 1; ids.push(i); } }
            for (let x = 0; x < pr.ids1.length; x++) { const i = pr.ids1[x]; if (!mark[i]) { mark[i] = 1; ids.push(i); } }
        }
    } else {
        // Batch-prewarm all uncached queries across multi-orientation / multi-frame calls in ONE 4-core AVX-512 pass!
        if (native?.topByGrayBatch && pack?.lo && pack?.hi) {
            const missQ = [], missLo = [], missHi = [];
            for (const cands of frames) {
                for (const q of cands) {
                    const c = q.pool;
                    const hit = (c && c.lo === pack.lo && c.allow === allow)
                        && (c.m === prefilter || (c.wideIds && c.wideM === prefilter));
                    if (!hit) { missQ.push(q); missLo.push(q.lo); missHi.push(q.hi); }
                }
            }
            if (missQ.length >= 2) {
                const handle = nativePackHandle(pack, native);
                const raw = native.topByGrayBatch(handle, missLo, missHi, allow, prefilter, Boolean(wantWide));
                if (Array.isArray(raw) && raw.length === missQ.length) {
                    for (let mi = 0; mi < missQ.length; mi++) {
                        const r = raw[mi];
                        missQ[mi].pool = { lo: pack.lo, m: prefilter, allow, ids: r.ids, wideIds: r.wideIds, wideM: r.wideM };
                    }
                }
            }
        }
        for (const cands of frames) {
            for (const q of cands) {
                for (const i of poolOf(pack, q, prefilter, allow, wantWide)) {
                    if (!mark[i]) { mark[i] = 1; ids.push(i); }
                }
            }
        }
    }
    for (const i of ids) mark[i] = 0;

    const sum = new Float64Array(ids.length);
    const whereD = new Float64Array(ids.length).fill(Infinity);
    const whereC = new Int32Array(ids.length);
    const whereF = new Int32Array(ids.length);
    if (native && ids.length && pack?.lo && pack?.hi) {
        const handle = nativePackHandle(pack, native);
        const len = ids.length;
        if (scratchIds.length < len) scratchIds = new Int32Array(len);
        if (scratchScores.length < len) scratchScores = new Float64Array(len);
        if (scratchBestD.length < len) scratchBestD = new Float64Array(len);
        if (scratchBestC.length < len) scratchBestC = new Int32Array(len);
        for (let j = 0; j < len; j++) scratchIds[j] = ids[j];
        const idView = scratchIds.subarray(0, len);
        const scoreView = scratchScores.subarray(0, len);
        for (let f = 0; f < frames.length; f++) {
            const cands = frames[f];
            if (!cands.length) {
                for (let j = 0; j < len; j++) sum[j] += Infinity;
                continue;
            }
            for (let j = 0; j < len; j++) {
                scratchBestD[j] = Infinity;
                scratchBestC[j] = 0;
            }
            for (let c = 0; c < cands.length; c++) {
                native.scoreIds(handle, cands[c].lo, cands[c].hi, idView, Boolean(grayOnly), scoreView);
                for (let j = 0; j < len; j++) {
                    const d = scoreView[j];
                    if (d < scratchBestD[j]) { scratchBestD[j] = d; scratchBestC[j] = c; }
                }
            }
            for (let j = 0; j < len; j++) {
                const bestD = scratchBestD[j];
                sum[j] += bestD;
                if (bestD < whereD[j]) { whereD[j] = bestD; whereC[j] = scratchBestC[j]; whereF[j] = f; }
            }
        }
    } else {
        frames.forEach((cands, f) => {
            for (let j = 0; j < ids.length; j++) {
                const i = ids[j];
                let bestD = Infinity, bestC = 0;
                for (let c = 0; c < cands.length; c++) {
                    const d = grayOnly ? grayDist(pack, cands[c], i) / 12 : fullDist(pack, cands[c], i);
                    if (d < bestD) { bestD = d; bestC = c; }
                }
                sum[j] += bestD;
                if (bestD < whereD[j]) { whereD[j] = bestD; whereC[j] = bestC; whereF[j] = f; }
            }
        });
    }

    if (!ids.length) return { accepted: false, gap: 0, hint: 'retry', confidence: 0, best: null, top: [] };

    const ncv = typeof globalThis !== 'undefined' ? globalThis.nspNativeCv : null;
    if (ncv?.pickMatchSummary && pack?.cl) {
        const len = ids.length;
        if (scratchIds.length < len) scratchIds = new Int32Array(len);
        for (let j = 0; j < len; j++) scratchIds[j] = ids[j];
        const sm = ncv.pickMatchSummary(scratchIds, sum, len, 1 / frames.length, pack.cl, pack.n, k, PRINT_WIN, PRINT_MAX);
        const top1 = { i: sm.topI[0], d: sm.topD[0], j: sm.topJ[0] };
        const cluster = pack.cl[top1.i];
        const group = pack.cl.length >= 2 * pack.n ? pack.cl[pack.n + top1.i] : -1;
        const isArt = (i) => cluster >= 0 && pack.cl[i] === cluster;
        const isSib = (i) => isArt(i) || (group >= 0 && pack.cl[pack.n + i] === group);
        const gap = sm.rivalD >= 0 ? sm.rivalD - top1.d : RANDOM_D;
        const artGap = sm.artRivalD >= 0 ? sm.artRivalD - top1.d : RANDOM_D;
        const topFlags = pack.flags && top1.i >= 0 && top1.i < pack.flags.length ? pack.flags[top1.i] : -1;
        const topRef = topFlags < 0 ? pack.refs?.[top1.i] : null;
        const mtgWeakSink = pack.game === 'tcgp:1' && (
            topFlags >= 0
                ? ((top1.d >= 8.5 && (topFlags & 4) !== 0) || (top1.d >= 9.5 && (topFlags & 8) !== 0))
                : Boolean(topRef && (
                    (top1.d >= 8.5 && (/\b(?:art card|art series|unknown event)\b/i.test(`${topRef[1] || ''} ${topRef[4] || ''}`) || /^UNK$/i.test(String(topRef[3] || ''))))
                    || (top1.d >= 9.5 && /^SLD$/i.test(String(topRef[3] || '')))
                ))
        );
        const accepted = !mtgWeakSink && gap >= GAP_MIN && (artGap >= GAP_MIN || top1.d <= 10.5);

        const pOut = Array.from(sm.printCands);
        const seen = new Set(pOut);
        if (cluster >= 0 && pOut.length < PRINT_MAX) {
            const members = clusterMap(pack)?.get(cluster);
            if (members) {
                for (let mi = 0; mi < members.length && pOut.length < PRINT_MAX; mi++) {
                    const id = members[mi];
                    if (seen.has(id) || (allow && !allow[id])) continue;
                    pOut.push(id);
                    seen.add(id);
                }
            }
        }
        const ranked = rankPrintings(pack, frames, pOut);
        if (ranked.state === 'likely' && accepted && artGap < GAP_MIN) ranked.state = 'ambiguous';
        if (ranked.state !== 'likely' && ranked.cands[0] !== top1.i) {
            ranked.cands = [top1.i, ...ranked.cands.filter((i) => i !== top1.i)];
        }
        const bestI = ranked.cands[0];
        const bestD = bestI === top1.i ? top1.d : fusedD(pack, frames, bestI, grayOnly);
        let atJ = top1.j;
        if (bestI !== top1.i) {
            let found = false;
            for (let pi = 0; pi < sm.printCands.length; pi++) {
                if (sm.printCands[pi] === bestI) { atJ = sm.printCandJ[pi]; found = true; break; }
            }
            if (!found) {
                for (let j = 0; j < len; j++) {
                    if (ids[j] === bestI) { atJ = j; break; }
                }
            }
        }
        const conf = confidence(top1.d, accepted ? gap : Math.min(gap, artGap));
        const topArr = [];
        for (let ti = 0; ti < sm.topI.length; ti++) {
            const oi = sm.topI[ti], od = sm.topD[ti];
            topArr.push({
                i: oi, d: od, match_pct: pct(od),
                confidence: isArt(oi) || oi === top1.i || (isSib(oi) && od - top1.d <= PRINT_WIN) ? conf : rivalConfidence(conf, top1.d, od),
            });
        }
        return {
            accepted,
            gap,
            hint: accepted ? null : (glare > 0.2 ? 'tilt' : 'retry'),
            confidence: conf,
            best: {
                i: bestI,
                d: bestD,
                match_pct: pct(bestD),
                confidence: conf,
                cand: whereC[atJ],
                frame: whereF[atJ],
                siblings: ranked.cands.slice(1, 7),
                printing: ranked,
            },
            top: topArr,
        };
    }

    const order = ids.map((i, j) => ({ i, d: sum[j] / frames.length, j })).sort((x, y) => x.d - y.d);
    if (!order.length) return { accepted: false, gap: 0, hint: 'retry', confidence: 0, best: null, top: [] };

    const top1 = order[0];
    const cluster = pack.cl[top1.i];
    const group = pack.cl.length >= 2 * pack.n ? pack.cl[pack.n + top1.i] : -1;
    const isArt = (i) => cluster >= 0 && pack.cl[i] === cluster;
    const isSib = (i) => isArt(i) || (group >= 0 && pack.cl[pack.n + i] === group);
    const rival = order.find((o) => o.i !== top1.i && !isSib(o.i));
    const gap = rival ? rival.d - top1.d : RANDOM_D;
    const artRival = order.find((o) => o.i !== top1.i && !isArt(o.i));
    const artGap = artRival ? artRival.d - top1.d : RANDOM_D;
    // Same-name printings no longer shrink the gap. A weak hash (d > 10.5) that only clears that
    // gap because of them still has a different-art printing next to it: leave it unaccepted so an
    // inner-frame crop can be recropped and OCR can read the collector line.
    // Also never auto-accept MTG universal-sink cards (Art Series, UNK playtest, Secret Lair) at high d
    // (d >= 8.5 for Art/UNK, d >= 9.5 for SLD): upside-down or washed-out normal cards frequently fall into them.
    const topFlags = pack.flags && top1.i >= 0 && top1.i < pack.flags.length ? pack.flags[top1.i] : -1;
    const topRef = topFlags < 0 ? pack.refs?.[top1.i] : null;
    const mtgWeakSink = pack.game === 'tcgp:1' && (
        topFlags >= 0
            ? ((top1.d >= 8.5 && (topFlags & 4) !== 0) || (top1.d >= 9.5 && (topFlags & 8) !== 0))
            : Boolean(topRef && (
                (top1.d >= 8.5 && (/\b(?:art card|art series|unknown event)\b/i.test(`${topRef[1] || ''} ${topRef[4] || ''}`) || /^UNK$/i.test(String(topRef[3] || ''))))
                || (top1.d >= 9.5 && /^SLD$/i.test(String(topRef[3] || '')))
            ))
    );
    const accepted = !mtgWeakSink && gap >= GAP_MIN && (artGap >= GAP_MIN || top1.d <= 10.5);

    const ranked = rankPrintings(pack, frames, printingCands(pack, order, top1, allow));
    // Accepted only because the near rivals share the card's name: the gray margin names the wrong printing
    // ~12% of the time on real MTG warps (vs ~3% when the art gap also clears), so leave it to the picker.
    if (ranked.state === 'likely' && accepted && artGap < GAP_MIN) ranked.state = 'ambiguous';
    if (ranked.state !== 'likely' && ranked.cands[0] !== top1.i) {
        ranked.cands = [top1.i, ...ranked.cands.filter((i) => i !== top1.i)];
    }
    const bestI = ranked.cands[0];
    const bestD = bestI === top1.i ? top1.d : fusedD(pack, frames, bestI, grayOnly);
    const at = order.find((o) => o.i === bestI) || top1;
    const conf = confidence(top1.d, accepted ? gap : Math.min(gap, artGap));

    return {
        accepted,
        gap,
        hint: accepted ? null : (glare > 0.2 ? 'tilt' : 'retry'),
        confidence: conf,
        best: {
            i: bestI,
            d: bestD,
            match_pct: pct(bestD),
            confidence: conf,
            cand: whereC[at.j],
            frame: whereF[at.j],
            siblings: ranked.cands.slice(1, 7),
            printing: ranked,
        },
        top: order.slice(0, k).map((o) => ({
            i: o.i, d: o.d, match_pct: pct(o.d), confidence: isArt(o.i) || o.i === top1.i || (isSib(o.i) && o.d - top1.d <= PRINT_WIN) ? conf : rivalConfidence(conf, top1.d, o.d),
        })),
    };
}
