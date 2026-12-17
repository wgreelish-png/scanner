/**
 * pack.js - per-game client hash packs (formats: scripts/build-pack.php; v2 per-set shards, v1 legacy).
 *
 * Exports
 *   loadPackIndex() -> Promise<{games: {key: {name, n, bin_bytes, meta_bytes, v2?: {manifest, shards, ...}, ...}}}>
 *     Network first (no-store). If index.json is unreachable, the last index seen is served from IndexedDB
 *     (result.offline = true); throws only when nothing was ever cached.
 *   loadPack(gameKey, onProgress?(loaded, total, stats?), {groups?: number[], cacheFirst?: boolean}) -> Promise<Pack>
 *     groups: optional set filter (group_ids); only those sets are downloaded/assembled (v2 packs only).
 *     onProgress counts bytes still to download. The optional stats object is
 *       {downloaded, total, hashBytes, metaBytes, hashShards, metaShards, cachedHashShards, cachedMetaShards,
 *        upToDate, label, cache, storage}
 *     label is "up to date · 0 MB" when this call fetched nothing, otherwise "downloaded N MB · …".
 *     cache is 'ok', 'failed' (IndexedDB rejected a write; this load still finishes), or 'unavailable'.
 *     storage is {persisted, reason} from navigator.storage.persist(); a denial does not fail the load.
 *     When the cache already held the pack, loaded/total are (1, 1) so an older progress bar still completes.
 *   listPackGroups(gameKey) -> Promise<Array<{group_id, name, abbr, n, bytes, meta_bytes}>>   [] for v1 packs
 *   parsePack(game, buf, refs) -> Pack   (v1 NSPK buffer)
 *
 * Pack: {game, ver, n, lo: Uint32Array(n*36), hi: Uint8Array(n*36), cl: Int32Array(2n), pg, flags, refs, groups, format}
 *   hi is unpacked to one 4-bit value per block. refs[i] = [ref, name, number, group_abbr, group_name, rarity,
 *   image, variants]. cl[0..n) = art cluster id (-1 none). v2 shards store each ref's own art_cluster (smallest ref_id
 *   of that cluster, singletons included) so the id compares across sets and does not renumber when another set
 *   changes; assemble() then sets clusters with a single loaded ref to -1, as v1 did. cl[n..2n) = printing group, a stable 31-bit hash of the normalized base name (-1 if the name is
 *   empty). assemble() and parseV1() recompute that hash from each ref name, so a cached shard picks up base-name fixes without a re-download. pg is a view of that second half. Compare ids for equality only.
 *   The printing groups ride in cl so the existing worker plumbing ({n, lo, hi, cl}) carries them; index cl only
 *   below n for clusters. groups = loaded group_ids (v2) or null (v1). format = 1 | 2.
 *
 * App adaptation: a nonce-authenticated loopback binary store saves data in native Application Support.
 * IndexedDB 'nsp-packs'/'packs' remains a read-through migration source. Standalone/browser use keeps IndexedDB.
 * Cache keys are unchanged: v2 files are keyed by their content-addressed name ('h:'/'m:'/'M:' +
 * path), so a rebuild that leaves a set unchanged costs nothing; only missing shards are fetched. After a
 * complete load, entries of that game no longer listed by its manifest are dropped, and 'cur:{game}' remembers
 * the manifest so a failed download falls back to the last complete pack. v1 packs are cached per game+version.
 */

import { staticUrl } from './static.js';

const BASE = '/newscanplus/packs/';
const DB_NAME = 'nsp-packs';

function packBase() {
    return staticUrl(BASE);
}
const STORE = 'packs';
const FETCH_PARALLEL = 16;
const NATIVE_CACHE_PARALLEL = 12;

// Values whose IndexedDB write failed. The load still assembles from here; the next visit downloads again.
const sessionCache = new Map();

function emptyStats() {
    return {
        downloaded: 0, total: 0, hashBytes: 0, metaBytes: 0, hashShards: 0, metaShards: 0,
        cachedHashShards: 0, cachedMetaShards: 0, upToDate: false, label: '', cache: 'ok', storage: null, cacheBackend: nativeAvailable() ? 'native' : 'indexeddb',
    };
}

function formatBytes(n) {
    if (!n) return '0 MB';
    const mb = n / 1048576;
    return mb >= 0.1 ? `${mb.toFixed(1)} MB` : `${Math.max(1, Math.round(n / 1024))} KB`;
}

function finishStats(stats) {
    if (stats.cacheBackend === 'native' && stats.storage) stats.storage = { persisted: stats.cache === 'ok', reason: stats.cache === 'ok' ? 'native_application_support' : 'native_write_failed' };
    stats.downloaded = stats.hashBytes + stats.metaBytes;
    stats.upToDate = stats.downloaded === 0;
    if (stats.downloaded === 0) {
        stats.label = 'up to date · 0 MB';
        return;
    }
    const parts = [];
    if (stats.hashShards) parts.push(`${stats.hashShards} hash`);
    if (stats.metaShards) parts.push(`${stats.metaShards} meta`);
    stats.label = parts.length ? `downloaded ${formatBytes(stats.downloaded)} · ${parts.join(', ')}` : `downloaded ${formatBytes(stats.downloaded)}`;
}

async function requestPersistence() {
    if (nativeAvailable()) return { persisted: true, reason: 'native_application_support' };
    const storage = globalThis.navigator?.storage;
    if (!storage?.persist) return { persisted: false, reason: 'unsupported' };
    try {
        if (typeof storage.persisted === 'function' && await storage.persisted()) return { persisted: true, reason: 'already' };
        const ok = await storage.persist();
        return { persisted: !!ok, reason: ok ? 'granted' : 'denied' };
    } catch {
        return { persisted: false, reason: 'error' };
    }
}

async function remember(key, value) {
    try {
        await idbPut(key, value);
        sessionCache.delete(key);
        return true;
    } catch {
        sessionCache.set(key, value);
        return false;
    }
}

async function rememberWebBatch(entries) {
    try {
        await webIdbPutMany(entries);
        return true;
    } catch {
        for (const [k, v] of entries) sessionCache.set(k, v);
        return false;
    }
}

export async function loadPackIndex({ requireNetwork = false, cacheResult = true } = {}) {
    const primary = packBase() + 'index.json';
    try {
        const res = await fetch(primary, { cache: 'no-store' });
        if (!res.ok) throw new Error(`pack index ${res.status}`);
        const index = await res.json();
        if (cacheResult) await idbPut('index', index).catch(() => {});
        return index;
    } catch (err) {
        // The static host can be unreachable while Cloudways is fine (content
        // blocker, R2/edge blip): retry the same file first-party before
        // falling back to the last cached index.
        const sameOrigin = `${BASE}index.json`;
        if (primary !== sameOrigin && globalThis.location?.origin === 'https://tcgtracking.com') {
            try {
                const res = await fetch(sameOrigin, { cache: 'no-store' });
                if (!res.ok) throw new Error(`pack index ${res.status}`);
                const index = await res.json();
                if (cacheResult) await idbPut('index', index).catch(() => {});
                return index;
            } catch { /* fall through to the cached index */ }
        }
        if (requireNetwork) throw err;
        const cached = await idbGet('index').catch(() => null);
        if (!cached) throw err;
        return { ...cached, offline: true };
    }
}

export async function loadPack(gameKey, onProgress, { groups = null, cacheFirst = false } = {}) {
    // Capture before selecting a cached path or waiting for the remote index:
    // native maintenance may publish a newer selection during either await.
    const expectedMarker = !groups ? await idbGet(`cur:${gameKey}`).catch(() => null) : null;
    // App adaptation: reopening the camera should use a complete saved database
    // without checking the network. Updates are an explicit user action.
    if (cacheFirst) {
        const cachedIndex = await idbGet('index').catch(() => null);
        const entry = cachedIndex?.games?.[gameKey];
        const previous = groups ? await idbGet(`cur:${gameKey}`).catch(() => null) : expectedMarker;
        const path = previous || entry?.v2?.manifest;
        try {
            if (path) return await loadV2(gameKey, path, onProgress, groups, { cacheOnly: true, expectedMarker });
            if (entry && !entry.v2?.manifest) return await loadV1(gameKey, entry, onProgress, { cacheOnly: true });
        } catch { /* A missing, evicted or damaged cache is repaired below. */ }
    }
    const index = await loadPackIndex();
    const entry = index.games?.[gameKey];
    if (entry?.v2?.manifest) {
        try {
            return await loadV2(gameKey, entry.v2.manifest, onProgress, groups, { expectedMarker });
        } catch (err) {
            const last = await idbGet(`cur:${gameKey}`).catch(() => null);
            if (!last || last === entry.v2.manifest) throw err;
            console.warn('[pack] using the last complete pack:', err);
            return loadV2(gameKey, last, onProgress, groups, { cacheOnly: true, expectedMarker });
        }
    }
    if (!entry) {
        const last = await idbGet(`cur:${gameKey}`).catch(() => null);
        if (last) return loadV2(gameKey, last, onProgress, groups, { cacheOnly: true, expectedMarker });
        throw new Error('no pack for this game yet');
    }
    return loadV1(gameKey, entry, onProgress);
}

export async function listPackGroups(gameKey) {
    const index = await loadPackIndex();
    const path = index.games?.[gameKey]?.v2?.manifest;
    if (!path) return [];
    const manifest = await getManifest(path, false);
    return manifest.shards.map(({ group_id, name, abbr, n, bytes, meta_bytes }) => ({ group_id, name, abbr, n, bytes, meta_bytes }));
}

export const PACK_FLAG_OP_BORDER_ALT = 1;
export const PACK_FLAG_MTG_ART = 2;
export const PACK_FLAG_MTG_SINK_85 = 4;
export const PACK_FLAG_MTG_SINK_95 = 8;

const FLAG_OP_BORDER_ALT_RE = /\b(?:Dash Pack|Set Sail Deck Set|Learn Together Deck Set)\b|\((?:Luffy|Ace|Zoro|Nami|Koby|Sabo|Shanks|Buggy|Blackbeard|Sanji|Law|Kid)\s+Deck\)/i;
const FLAG_MTG_ART_RE = /\bArt Card\b|^Art Series:/i;
const FLAG_MTG_SINK_85_RE = /\b(?:art card|art series|unknown event)\b/i;

export function buildPackFlags(game, refs) {
    const n = Array.isArray(refs) ? refs.length : 0;
    const flags = new Uint8Array(n);
    const g = String(game || '');
    if (!n || (g !== 'tcgp:1' && g !== 'tcgp:68')) return flags;
    if (g === 'tcgp:68') {
        for (let i = 0; i < n; i++) {
            const name = refs[i]?.[1] || '';
            if (FLAG_OP_BORDER_ALT_RE.test(name)) flags[i] = PACK_FLAG_OP_BORDER_ALT;
        }
        return flags;
    }
    for (let i = 0; i < n; i++) {
        const r = refs[i];
        if (!r) continue;
        const name = r[1] || '';
        const abbr = String(r[3] || '');
        const grp = r[4] || '';
        let f = 0;
        if (FLAG_MTG_ART_RE.test(name) || FLAG_MTG_ART_RE.test(grp)) f |= PACK_FLAG_MTG_ART;
        if (FLAG_MTG_SINK_85_RE.test(`${name} ${grp}`) || /^UNK$/i.test(abbr)) f |= PACK_FLAG_MTG_SINK_85;
        if (/^SLD$/i.test(abbr)) f |= PACK_FLAG_MTG_SINK_95;
        flags[i] = f;
    }
    return flags;
}

export function parsePack(game, buf, refs) {
    return parseV1(game, buf, refs);
}

// App-only maintenance stages an already downloaded V2 game's replacement.
// It does not change the active marker/index or prune anything. Native code
// publishes the verified marker only while its idle/camera gate permits it.
// Ordinary camera/manual loads retain their existing behavior and fallbacks.
export async function prepareCachedPackUpdate(gameKey) {
    if (typeof gameKey !== 'string' || !/^tcgp:[1-9][0-9]{0,5}$/.test(gameKey) || !nativeAvailable()) throw new Error('Automatic update unavailable');
    const current = await readNativeValue(`cur:${gameKey}`);
    if (current == null) return { status: 'skipped', downloadedBytes: 0, cachedShards: 0 };
    validateManifestPath(current);
    await verifyNativePack(current);
    const index = await loadPackIndex({ requireNetwork: true, cacheResult: false });
    const proposed = index?.games?.[gameKey]?.v2?.manifest;
    validateManifestPath(proposed);
    let finalStats = null;
    await loadV2(gameKey, proposed, (_loaded, _total, stats) => { finalStats = { ...stats }; }, null,
        { prepareOnly: true });
    if (!finalStats || finalStats.cache !== 'ok' || finalStats.cacheBackend !== 'native') throw new Error('Automatic update was not saved');
    // sessionCache can make an ordinary camera load usable after failed writes.
    // Maintenance must instead read every required value from durable storage.
    await verifyNativePack(proposed);
    const downloadedBytes = finalStats.downloaded;
    const cachedShards = finalStats.cachedHashShards + finalStats.cachedMetaShards;
    return { status: proposed !== current || downloadedBytes > 0 ? 'updated' : 'upToDate',
        downloadedBytes, cachedShards, proposedManifestPath: proposed, previousManifestPath: current };
}

function validateManifestPath(path) {
    if (typeof path !== 'string' || path.length > 512 || !/^[A-Za-z0-9][A-Za-z0-9_./-]*$/.test(path) ||
        path.split('/').some(part => !part || part === '.' || part === '..')) throw new Error('Invalid pack manifest path');
}

function validateUpdateManifest(manifest) {
    if (manifest?.v !== 2 || !Array.isArray(manifest.shards) || !manifest.shards.length || manifest.shards.length > 4094 ||
        manifest.shards.some(shard => !shard || !['hash', 'meta'].every(key =>
            typeof shard[key] === 'string' && /^[A-Za-z0-9][A-Za-z0-9_.-]{0,199}$/.test(shard[key])))) {
        throw new Error('Invalid pack manifest');
    }
}

async function readNativeValue(key) {
    const response = await nativeRequest('entry?key=' + encodeURIComponent(key));
    return response.status === 404 ? null : decodeNative(await response.arrayBuffer());
}

async function verifyNativePack(path) {
    const manifest = await readNativeValue(`M:${path}`);
    validateUpdateManifest(manifest);
    const dir = path.slice(0, path.lastIndexOf('/') + 1);
    let next = 0;
    await Promise.all(Array.from({ length: Math.min(NATIVE_CACHE_PARALLEL / 2, manifest.shards.length) }, async () => {
        while (next < manifest.shards.length) {
            const shard = manifest.shards[next++];
            const [bin, meta] = await Promise.all([readNativeValue(`h:${dir}${shard.hash}`), readNativeValue(`m:${dir}${shard.meta}`)]);
            if (!validShardPair(bin, meta)) throw new Error('Incomplete saved pack');
        }
    }));
}

// ---------------------------------------------------------------- v2

async function getManifest(path, cacheOnly, cacheFailed) {
    const key = `M:${path}`;
    const cached = await idbGet(key).catch(() => null);
    if (cached?.v === 2 && Array.isArray(cached.shards)) return cached;
    if (cached) await idbDelete((key) => key === `M:${path}`);
    if (cacheOnly) throw new Error('pack not cached');
    const manifest = JSON.parse(new TextDecoder().decode(await gunzipIfNeeded(await fetchBytes(packBase() + path))));
    if (manifest.v !== 2 || !Array.isArray(manifest.shards)) throw new Error('bad pack manifest');
    await idbPut(key, manifest).catch(() => cacheFailed?.());
    return manifest;
}

async function loadV2(gameKey, manifestPath, onProgress, groups, { cacheOnly = false, prepareOnly = false, expectedMarker = null } = {}) {
    const persistP = requestPersistence();
    const stats = emptyStats();
    const manifest = await getManifest(manifestPath, cacheOnly, () => { stats.cache = 'failed'; });
    if (prepareOnly) validateUpdateManifest(manifest);
    const dir = manifestPath.slice(0, manifestPath.lastIndexOf('/') + 1);
    const want = groups ? new Set(groups.map(Number)) : null;
    const shards = manifest.shards.filter((s) => !want || want.has(Number(s.group_id)));
    if (!shards.length) throw new Error('no cards in the chosen sets');

    const hKey = (s) => `h:${dir}${s.hash}`;
    const mKey = (s) => `m:${dir}${s.meta}`;
    let listed = null;
    try {
        listed = await idbKeys();
    } catch {
        stats.cache = 'unavailable';
    }
    const have = new Set(listed ?? []);
    const allKeys = shards.flatMap(s => [hKey(s), mKey(s)]);
    // Retry a failed durable write from memory before declaring this manifest complete.
    for (const key of allKeys) {
        if (!sessionCache.has(key)) continue;
        if (!(await remember(key, sessionCache.get(key)))) stats.cache = 'failed';
        have.add(key);
    }
    const jobs = [];
    for (const s of shards) {
        if (!have.has(hKey(s))) jobs.push({ key: hKey(s), url: `${packBase()}${dir}${s.hash}.bin`, bytes: s.bytes, kind: 'h' });
        if (!have.has(mKey(s))) jobs.push({ key: mKey(s), url: `${packBase()}${dir}${s.meta}.json.gz`, bytes: s.meta_bytes, kind: 'm' });
    }
    stats.cachedHashShards = shards.length - jobs.filter((j) => j.kind === 'h').length;
    stats.cachedMetaShards = shards.length - jobs.filter((j) => j.kind === 'm').length;
    if (jobs.length && cacheOnly) throw new Error('pack not cached');
    // Web downloads stay readable for this assembly while their IndexedDB writes are batched.
    // Native writes are individually committed and read back through the bounded loopback transport.
    const values = new Map();
    await runJobs(jobs, onProgress, stats, values);
    const missingKeys = allKeys.filter(k => !sessionCache.has(k) && !values.has(k));
    if (missingKeys.length) {
        try {
            const vals = await idbGetMany(missingKeys);
            for (let i = 0; i < missingKeys.length; i++) values.set(missingKeys[i], vals[i]);
        } catch {
            stats.cache = 'unavailable';
        }
    }
    const parts = [];
    for (const s of shards) {
        let bin = sessionCache.get(hKey(s)) ?? values.get(hKey(s)) ?? null;
        let meta = sessionCache.get(mKey(s)) ?? values.get(mKey(s)) ?? null;
        if (!validShardPair(bin, meta)) {
            if (cacheOnly) throw new Error('pack cache damaged');
            // Cache evicted or damaged between the key listing and now: refetch this pair once.
            values.delete(hKey(s));
            values.delete(mKey(s));
            sessionCache.delete(hKey(s));
            sessionCache.delete(mKey(s));
            await runJobs([
                { key: hKey(s), url: `${packBase()}${dir}${s.hash}.bin`, bytes: s.bytes, kind: 'h' },
                { key: mKey(s), url: `${packBase()}${dir}${s.meta}.json.gz`, bytes: s.meta_bytes, kind: 'm' },
            ], onProgress, stats, values);
            bin = sessionCache.get(hKey(s)) ?? values.get(hKey(s)) ?? await idbGet(hKey(s)).catch(() => null);
            meta = sessionCache.get(mKey(s)) ?? values.get(mKey(s)) ?? await idbGet(mKey(s)).catch(() => null);
            if (!validShardPair(bin, meta)) throw new Error('pack meta mismatch');
        }
        parts.push({ bin, refs: meta.refs, group: Number(s.group_id) });
    }
    // Maintenance validates the same shard pairs but does not need the extra
    // full-game recognition arrays while running in its headless page.
    const pack = prepareOnly ? null : assemble(gameKey, manifestPath, parts);
    if (!want && !prepareOnly && stats.cache === 'ok') {
        // Wait for the complete-pack marker before the camera may navigate away.
        const committed = await idbCommitMarker(gameKey, manifestPath, expectedMarker).then(() => true, () => { stats.cache = 'failed'; return false; });
        // Never prune the previous complete pack when its replacement marker failed.
        if (committed) await idbPruneV2(dir, manifestPath, manifest, gameKey).catch(() => {});
    }
    stats.storage = await persistP;
    finishStats(stats);
    if (stats.downloaded === 0) onProgress?.(1, 1, stats);
    else onProgress?.(stats.downloaded, Math.max(stats.downloaded, stats.total), stats);

    return pack;
}

async function runJobs(jobs, onProgress, stats, downloaded) {
    if (!jobs.length) return;
    const total = jobs.reduce((a, j) => a + j.bytes, 0);
    stats.total += total;
    const done = new Map();
    // Set on the first failure so the other workers stop fetching and stop reporting progress after the reject.
    let failed = false;
    const report = () => {
        if (failed) return;
        const loaded = [...done.values()].reduce((a, b) => a + b, 0);
        finishStats(stats);
        if (loaded > 0 && stats.downloaded === 0) {
            stats.upToDate = false;
            stats.label = `downloaded ${formatBytes(loaded)}`;
        }
        onProgress?.(loaded, total, stats);
    };
    const WRITE_CHUNK = 48;
    let next = 0;
    const pendingWrites = [];
    let writeChain = Promise.resolve();
    const flushWrites = (force = false) => {
        while (pendingWrites.length >= WRITE_CHUNK || (force && pendingWrites.length > 0)) {
            const batch = pendingWrites.splice(0, WRITE_CHUNK);
            writeChain = writeChain.then(async () => {
                if (!(await rememberWebBatch(batch))) stats.cache = 'failed';
            });
        }
        return writeChain;
    };
    async function worker() {
        while (!failed && next < jobs.length) {
            const job = jobs[next++];
            const bytes = await fetchBytes(job.url, (n) => { done.set(job.key, n); report(); });
            if (failed) return;
            let value;
            if (job.kind === 'h') {
                value = bytes.buffer.byteLength === bytes.length ? bytes.buffer : bytes.slice().buffer;
                checkShard(value);
                stats.hashBytes += bytes.length;
                stats.hashShards += 1;
            } else {
                const meta = JSON.parse(new TextDecoder().decode(await gunzipIfNeeded(bytes)));
                value = { k: meta.k, refs: meta.refs };
                stats.metaBytes += bytes.length;
                stats.metaShards += 1;
            }
            stats.downloaded = stats.hashBytes + stats.metaBytes;
            if (nativeAvailable()) {
                if (!(await remember(job.key, value))) stats.cache = 'failed';
            } else {
                downloaded.set(job.key, value);
                pendingWrites.push([job.key, value]);
                if (pendingWrites.length >= WRITE_CHUNK) void flushWrites(false);
            }
        }
    }
    const guarded = () => worker().catch((err) => { failed = true; throw err; });
    const outcomes = await Promise.allSettled(Array.from({ length: Math.min(FETCH_PARALLEL, jobs.length) }, guarded));
    await flushWrites(true);
    const failure = outcomes.find(result => result.status === 'rejected');
    if (failure) throw failure.reason;
}

function checkShard(buf) {
    const magic = String.fromCharCode(...new Uint8Array(buf, 0, 4));
    if (magic !== 'NSPS' || new DataView(buf).getUint32(4, true) !== 2) throw new Error('bad pack shard');
}

function validShardPair(bin, meta) {
    try {
        if (!bin || !Array.isArray(meta?.refs)) return false;
        checkShard(bin);
        const layout = shardLayout(bin);
        return layout.n === meta.refs.length && layout.pg + layout.n * 4 <= bin.byteLength && shardKeysum(bin) === meta.k;
    } catch { return false; }
}

function shardKeysum(buf) {
    return new DataView(buf).getUint32(16, true);
}

function shardLayout(buf) {
    const n = new DataView(buf).getUint32(8, true);
    let off = 24 + n * 144 + n * 18;
    off += (4 - (off % 4)) % 4;
    return { n, lo: 24, hi: 24 + n * 144, cl: off, pg: off + n * 4 };
}

const CRC32_TABLE = (() => {
    const t = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
        let c = i;
        for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
        t[i] = c >>> 0;
    }
    return t;
})();

/** Same base string as desk-results.baseName, including deck / promo / token / double-sided-token marks. */
export function nameGroupId(name) {
    let s = String(name || '');
    if (/\bdouble-sided token\b/i.test(s) && s.includes(' // ')) s = `${s.split(' // ')[0]} token`;
    else if (s.includes(' // ') && /\b(?:battle droid|clone trooper|shield|experience|x-wing|tie fighter)\b/i.test(s.split(' // ')[1])) s = s.split(' // ')[0];
    const base = s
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
    if (!base) return -1;
    const bytes = new TextEncoder().encode(base);
    let c = 0xffffffff;
    for (let i = 0; i < bytes.length; i++) c = CRC32_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
    return ((c ^ 0xffffffff) >>> 0) & 0x7fffffff;
}

function assemble(game, ver, parts) {
    let n = 0;
    for (const p of parts) {
        const sn = new DataView(p.bin).getUint32(8, true);
        if (sn !== p.refs.length) throw new Error('pack meta mismatch');
        n += sn;
    }
    const lo = new Uint32Array(n * 36);
    const hi = new Uint8Array(n * 36);
    const cl = new Int32Array(2 * n);
    const refs = new Array(n);
    let at = 0;
    for (const p of parts) {
        const L = shardLayout(p.bin);
        lo.set(new Uint32Array(p.bin, L.lo, L.n * 36), at * 36);
        const packed = new Uint8Array(p.bin, L.hi, L.n * 18);
        for (let i = 0, o = at * 36; i < L.n * 18; i++) {
            hi[o + 2 * i] = packed[i] & 0xf;
            hi[o + 2 * i + 1] = packed[i] >> 4;
        }
        cl.set(new Int32Array(p.bin, L.cl, L.n), at);
        cl.set(new Int32Array(p.bin, L.pg, L.n), n + at);
        for (let i = 0; i < L.n; i++) {
            const r = p.refs[i];
            refs[at + i] = r;
            if (typeof r?.[1] === 'string' && r[1]) cl[n + at + i] = nameGroupId(r[1]);
        }
        at += L.n;
    }
    // Shards store every ref's own art_cluster id; consumers read cl < 0 as "no same-art siblings" (v1 semantics).
    const size = new Map();
    for (let i = 0; i < n; i++) if (cl[i] >= 0) size.set(cl[i], (size.get(cl[i]) || 0) + 1);
    for (let i = 0; i < n; i++) if (cl[i] >= 0 && size.get(cl[i]) === 1) cl[i] = -1;
    const flags = buildPackFlags(game, refs);
    return { game, ver, n, lo, hi, cl, pg: cl.subarray(n), flags, refs, groups: parts.map((p) => p.group), format: 2 };
}

// ---------------------------------------------------------------- v1

async function loadV1(gameKey, entry, onProgress, { cacheOnly = false } = {}) {
    const persistP = requestPersistence();
    const stats = emptyStats();
    const key = `${gameKey}@${entry.ver}`;
    let cached = await idbGet(key).catch(() => { stats.cache = 'unavailable'; return null; }) ?? sessionCache.get(key);
    let pack;
    if (cached) {
        try {
            pack = parseV1(gameKey, cached.bin, cached.refs);
            stats.cachedHashShards = 1;
            stats.cachedMetaShards = 1;
        }
        catch { cached = null; await idbDelete((savedKey) => savedKey === key); }
    }
    if (!cached) {
        if (cacheOnly) throw new Error('pack not cached');
        const total = entry.bin_bytes + entry.meta_bytes;
        stats.total = total;
        let metaLoaded = 0;
        const [bin, metaBytes] = await Promise.all([
            fetchBytes(packBase() + entry.bin, (n) => onProgress?.(n + metaLoaded, total, stats)),
            fetchBytes(packBase() + entry.meta, (n) => { metaLoaded = n; }),
        ]);
        const meta = JSON.parse(new TextDecoder().decode(await gunzipIfNeeded(metaBytes)));
        cached = { bin: bin.buffer, refs: meta.refs };
        pack = parseV1(gameKey, cached.bin, cached.refs);
        stats.hashBytes = bin.length;
        stats.metaBytes = metaBytes.length;
        stats.hashShards = 1;
        stats.metaShards = 1;
        if (await remember(key, cached)) await idbPruneV1(gameKey, key).catch(() => {});
        else stats.cache = 'failed';
    }
    stats.storage = await persistP;
    finishStats(stats);
    if (stats.downloaded === 0) onProgress?.(1, 1, stats);
    else onProgress?.(stats.downloaded, Math.max(stats.downloaded, stats.total), stats);
    return pack;
}

function parseV1(game, buf, refs) {
    const head = new DataView(buf, 0, 16);
    const magic = String.fromCharCode(...new Uint8Array(buf, 0, 4));
    if (magic !== 'NSPK' || head.getUint32(4, true) !== 1) throw new Error('bad pack');
    const n = head.getUint32(8, true);
    const ver = head.getUint32(12, true);
    const lo = new Uint32Array(buf, 16, n * 36);
    const packed = new Uint8Array(buf, 16 + n * 144, n * 18);
    const hi = new Uint8Array(n * 36);
    for (let i = 0; i < n * 18; i++) {
        hi[2 * i] = packed[i] & 0xf;
        hi[2 * i + 1] = packed[i] >> 4;
    }
    let off = 16 + n * 144 + n * 18;
    off += (4 - (off % 4)) % 4;
    if (refs.length !== n) throw new Error('pack meta mismatch');
    const cl = new Int32Array(2 * n).fill(-1);
    cl.set(new Int32Array(buf, off, n));
    for (let i = 0; i < n; i++) {
        const name = refs[i]?.[1];
        if (typeof name === 'string' && name) cl[n + i] = nameGroupId(name);
    }
    const flags = buildPackFlags(game, refs);
    return { game, ver, n, lo, hi, cl, pg: cl.subarray(n), flags, refs, groups: null, format: 1 };
}

// ---------------------------------------------------------------- io

const FETCH_TRIES = 3;

async function fetchBytes(url, onBytes) {
    const base = packBase();
    // The website can retry its own /newscanplus/packs route. The app's local server serves bundled assets only.
    const isStaticPack = globalThis.location?.origin === 'https://tcgtracking.com' && base !== BASE && url.startsWith(base);
    const sameOriginUrl = isStaticPack ? BASE + url.slice(base.length) : url;
    for (let attempt = 1; ; attempt++) {
        const targetUrl = (isStaticPack && attempt > 1) ? sameOriginUrl : url;
        try {
            return await fetchBytesOnce(targetUrl, onBytes);
        } catch (err) {
            // Network errors (TypeError, including a CORS-less edge error page), 429, and 5xx are worth retrying.
            const status = err.status ?? 0;
            const transient = !status || status === 429 || status >= 500;
            if (!transient || attempt >= FETCH_TRIES) throw err;
            onBytes?.(0);
            await new Promise((r) => setTimeout(r, 400 * attempt));
        }
    }
}

async function fetchBytesOnce(url, onBytes) {
    const res = await fetch(url);
    if (!res.ok) throw Object.assign(new Error(`${url} ${res.status}`), { status: res.status });
    if (!res.body?.getReader) return new Uint8Array(await res.arrayBuffer());
    const reader = res.body.getReader();
    const chunks = [];
    let size = 0;
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        chunks.push(value);
        size += value.length;
        onBytes?.(size);
    }
    const out = new Uint8Array(size);
    let pos = 0;
    for (const c of chunks) { out.set(c, pos); pos += c.length; }
    return out;
}

async function gunzipIfNeeded(bytes) {
    if (bytes[0] !== 0x1f || bytes[1] !== 0x8b) return bytes;
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'));
    return new Uint8Array(await new Response(stream).arrayBuffer());
}

// The app's native store is the primary cache. IndexedDB is retained for older
// installs and as a read-through migration source, not relied on for durability.
function nativeAvailable() {
    return globalThis.location?.origin === 'http://127.0.0.1:18764' &&
        typeof globalThis.CardShowNativeCache?.token === 'string' && globalThis.CardShowNativeCache.token.length >= 32;
}
async function nativeRequest(path, { method = 'GET', body, prune = false, previousManifest } = {}) {
    const controller = new AbortController(), timer = setTimeout(() => controller.abort(), 10000);
    try {
        const result = await fetch('/scanner-cache/' + path, {
            method, body, cache: 'no-store', credentials: 'same-origin', signal: controller.signal,
            headers: { 'X-Scanner-Cache': globalThis.CardShowNativeCache.token,
                ...(previousManifest !== undefined ? { 'X-Scanner-Previous-Manifest': encodeURIComponent(JSON.stringify(previousManifest)) } : {}),
                ...(prune ? { 'X-Scanner-Prune': '1' } : {}), ...(body ? { 'Content-Type': 'application/octet-stream' } : {}) }
        });
        if (!result.ok && result.status !== 404) throw new Error('Native database cache unavailable');
        const length = Number(result.headers.get('Content-Length'));
        if (Number.isFinite(length) && length > 32 * 1024 * 1024) throw new RangeError('Native database entry too large');
        const bytes = await result.arrayBuffer();
        if (bytes.byteLength > 32 * 1024 * 1024) throw new RangeError('Native database entry too large');
        return { status: result.status, arrayBuffer: async () => bytes, json: async () => JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes)) };
    } finally { clearTimeout(timer); }
}
function encodeNative(value) {
    if (value instanceof ArrayBuffer) {
        const bytes = new Uint8Array(1 + value.byteLength); bytes[0] = 1; bytes.set(new Uint8Array(value), 1); return bytes;
    }
    if (value?.bin instanceof ArrayBuffer && Array.isArray(value.refs)) {
        const meta = new TextEncoder().encode(JSON.stringify(value.refs));
        const bytes = new Uint8Array(5 + meta.byteLength + value.bin.byteLength); bytes[0] = 2;
        new DataView(bytes.buffer).setUint32(1, meta.byteLength, false);
        bytes.set(meta, 5); bytes.set(new Uint8Array(value.bin), 5 + meta.byteLength); return bytes;
    }
    const json = JSON.stringify(value);
    if (json === undefined) throw new TypeError('Invalid database value');
    const data = new TextEncoder().encode(json), bytes = new Uint8Array(1 + data.byteLength);
    bytes.set(data, 1); return bytes;
}
function decodeNative(buffer) {
    const bytes = new Uint8Array(buffer), decoder = new TextDecoder('utf-8', { fatal: true });
    if (bytes[0] === 0) return JSON.parse(decoder.decode(bytes.subarray(1)));
    if (bytes[0] === 1) return buffer.slice(1);
    if (bytes[0] === 2 && bytes.length >= 5) {
        const count = new DataView(buffer).getUint32(1, false);
        if (count > bytes.length - 5) throw new Error('Invalid native database entry');
        const refs = JSON.parse(decoder.decode(bytes.subarray(5, 5 + count)));
        if (!Array.isArray(refs)) throw new Error('Invalid native database metadata');
        return { refs, bin: buffer.slice(5 + count) };
    }
    throw new Error('Invalid native database entry');
}
async function nativePut(key, value, { previousManifest } = {}) {
    const bytes = encodeNative(value);
    if (bytes.byteLength > 32 * 1024 * 1024) throw new RangeError('Database entry too large');
    const response = await nativeRequest('entry?key=' + encodeURIComponent(key), { method: 'PUT', body: bytes, previousManifest });
    if (response.status !== 204) throw new Error('Native database cache did not commit');
}
async function idbGet(key) {
    if (!nativeAvailable()) return webIdbGet(key);
    try {
        const response = await nativeRequest('entry?key=' + encodeURIComponent(key));
        if (response.status !== 404) return decodeNative(await response.arrayBuffer());
    } catch { /* Repair damaged native entries or migrate an older website cache below. */ }
    const previous = await webIdbGet(key).catch(() => null);
    if (previous != null) {
        if (key.startsWith('cur:')) {
            try { await nativePut(key, previous, { previousManifest: null }); }
            catch { return (await readNativeValue(key).catch(() => null)) ?? previous; }
        } else await nativePut(key, previous).catch(() => {});
    }
    return previous;
}
async function idbGetMany(keys) {
    if (!nativeAvailable()) return webIdbGetMany(keys);
    const results = new Array(keys.length); let next = 0;
    await Promise.all(Array.from({ length: Math.min(NATIVE_CACHE_PARALLEL, keys.length) }, async () => {
        while (next < keys.length) { const index = next++; results[index] = await idbGet(keys[index]); }
    }));
    return results;
}
async function idbKeys() {
    if (!nativeAvailable()) return webIdbKeys();
    const response = await nativeRequest('keys'), native = await response.json();
    if (!Array.isArray(native) || native.length > 8192 || native.some(key => typeof key !== 'string')) throw new Error('Invalid native database index');
    const previous = await webIdbKeys().catch(() => []);
    return [...new Set([...native, ...previous])];
}
async function idbPut(key, value) { return nativeAvailable() ? nativePut(key, value) : webIdbPut(key, value); }
async function idbCommitMarker(gameKey, manifestPath, expectedMarker) {
    const key = `cur:${gameKey}`;
    return nativeAvailable() ? nativePut(key, manifestPath, { previousManifest: expectedMarker ?? null }) : webIdbPut(key, manifestPath);
}
async function idbDelete(test, { prune = false } = {}) {
    if (!nativeAvailable()) return webIdbDelete(test);
    for (const key of (await idbKeys()).filter(test)) await nativeRequest('entry?key=' + encodeURIComponent(key), { method: 'DELETE', prune });
    await webIdbDelete(test).catch(() => {});
}

let dbP = null;
function idb() {
    dbP ||= new Promise((resolve, reject) => {
        const req = indexedDB.open(DB_NAME, 1);
        req.onupgradeneeded = () => req.result.createObjectStore(STORE);
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => { dbP = null; reject(req.error); };
    });
    return dbP;
}

async function webIdbGet(key) {
    const db = await idb();
    return new Promise((resolve, reject) => {
        const req = db.transaction(STORE).objectStore(STORE).get(key);
        req.onsuccess = () => resolve(req.result ?? null);
        req.onerror = () => reject(req.error);
    });
}

async function webIdbGetMany(keys) {
    const db = await idb();
    return new Promise((resolve, reject) => {
        const store = db.transaction(STORE).objectStore(STORE);
        const out = new Array(keys.length).fill(null);
        let left = keys.length;
        if (!left) resolve(out);
        keys.forEach((k, i) => {
            const req = store.get(k);
            req.onsuccess = () => { out[i] = req.result ?? null; if (--left === 0) resolve(out); };
            req.onerror = () => reject(req.error);
        });
    });
}

async function webIdbKeys() {
    const db = await idb();
    return new Promise((resolve, reject) => {
        const req = db.transaction(STORE).objectStore(STORE).getAllKeys();
        req.onsuccess = () => resolve(req.result.map(String));
        req.onerror = () => reject(req.error);
    });
}

async function webIdbPut(key, value) {
    const db = await idb();
    return new Promise((resolve, reject) => {
        const tx = db.transaction(STORE, 'readwrite');
        tx.objectStore(STORE).put(value, key);
        tx.oncomplete = resolve;
        tx.onerror = () => reject(tx.error);
        tx.onabort = () => reject(tx.error);
    });
}

async function webIdbPutMany(entries) {
    if (!entries.length) return;
    const db = await idb();
    return new Promise((resolve, reject) => {
        const tx = db.transaction(STORE, 'readwrite');
        const store = tx.objectStore(STORE);
        for (const [key, value] of entries) store.put(value, key);
        tx.oncomplete = resolve;
        tx.onerror = () => reject(tx.error);
        tx.onabort = () => reject(tx.error);
    });
}

async function webIdbDelete(test) {
    const db = await idb();
    return new Promise((resolve) => {
        const tx = db.transaction(STORE, 'readwrite');
        const store = tx.objectStore(STORE);
        const req = store.getAllKeys();
        req.onsuccess = () => { for (const k of req.result) if (test(String(k))) store.delete(k); };
        tx.oncomplete = resolve;
        tx.onerror = resolve;
    });
}

function idbPruneV1(gameKey, keepKey) {
    return idbDelete((k) => k.startsWith(gameKey + '@') && k !== keepKey);
}

function idbPruneV2(dir, manifestPath, manifest, gameKey) {
    const keep = new Set([`M:${manifestPath}`]);
    for (const s of manifest.shards) {
        keep.add(`h:${dir}${s.hash}`);
        keep.add(`m:${dir}${s.meta}`);
    }
    const prefixes = ['h:', 'm:', 'M:'].map((p) => p + dir);
    // A cancelled scanner's asynchronous cleanup can outlive its page. Native
    // pruning rechecks every current marker before deleting an unreferenced key.
    return idbDelete((k) => (prefixes.some((p) => k.startsWith(p)) && !keep.has(k)) || k.startsWith(gameKey + '@'), { prune: true });
}
