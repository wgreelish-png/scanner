import { canonNumber } from '../newscanplus/assets/js/core/ocr/layouts.js';
import {
    CARD_W, CARD_H, cardBaseName, extractReprintFeatures,
    decideReprintFromFeatures, restrictedReprintDecision, SPECIAL_PRINTING_RE,
} from '../newscanplus/assets/js/app/reprint-rerank.js';
import { decidePokemonReprintStage3 } from '../newscanplus/assets/js/app/variants/pokemon.js';
import { detectMtgCollectorStar } from '../newscanplus/assets/js/app/variants/mtg.js';
import { GAME_RESOLVERS, resolveVariantForGame } from '../newscanplus/assets/js/app/variants/index.js';

const REPRINT_GAMES = new Set(['tcgp:1', 'tcgp:2', 'tcgp:3', 'tcgp:77', 'tcgp:80', 'tcgp:86']);
const POKEMON = 'tcgp:3';
const POKEMON_CENTER = /\bpokemon center\b/i;
const PRODUCT = /^p:[1-9][0-9]{0,11}$/;
const JPEG_PREFIX = 'data:image/jpeg;base64,';
const PNG_PREFIX = 'data:image/png;base64,';
const MAX_IMAGE_BASE64 = 699_052; // 512 KiB, matching ScannerReferenceArtwork
const MAX_DIMENSION = 2048;
const MAX_REFERENCES = 4;

function usableDimensions(width, height) {
    return Number.isInteger(width) && Number.isInteger(height)
        && width >= 140 && height >= 196 && width <= MAX_DIMENSION && height <= MAX_DIMENSION
        && width / height >= 0.58 && width / height <= 0.85;
}

// Match the two image types validated by the native artwork provider.
function boundedImage(url) {
    if (typeof url !== 'string') return false;
    const prefix = url.startsWith(PNG_PREFIX) ? PNG_PREFIX : JPEG_PREFIX;
    if (!url.startsWith(prefix) || url.length > prefix.length + MAX_IMAGE_BASE64) return false;
    const bytes = atob(url.slice(prefix.length));
    const byte = index => bytes.charCodeAt(index);
    if (prefix === PNG_PREFIX) {
        if (bytes.length < 24 || !bytes.startsWith('\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR')) return false;
        const uint32 = i => byte(i) * 16777216 + byte(i+1) * 65536 + byte(i+2) * 256 + byte(i+3);
        return usableDimensions(uint32(16), uint32(20));
    }
    if (byte(0) !== 0xff || byte(1) !== 0xd8) return false;
    for (let i = 2; i + 4 <= bytes.length;) {
        if (byte(i++) !== 0xff) return false;
        while (byte(i) === 0xff) i++;
        const marker = byte(i++);
        if (marker === 0xda || marker === 0xd9) return false;
        const length = byte(i) * 256 + byte(i + 1);
        if (!(length >= 2 && i + length <= bytes.length)) return false;
        if (marker === 0xc0 || marker === 0xc1 || marker === 0xc2) {
            return length >= 8 && usableDimensions(byte(i + 5) * 256 + byte(i + 6), byte(i + 3) * 256 + byte(i + 4));
        }
        i += length;
    }
    return false;
}

function loadImage(url, signal) {
    if (signal?.aborted || !boundedImage(url)) return null;
    return new Promise(resolve => {
        const image = new Image();
        const finish = result => {
            image.onload = image.onerror = null;
            signal?.removeEventListener('abort', cancel);
            resolve(result);
        };
        const cancel = () => { finish(null); image.src = ''; };
        image.onload = () => finish(image);
        image.onerror = () => finish(null);
        signal?.addEventListener('abort', cancel, { once: true });
        image.src = url;
    });
}

async function pixels(source, signal, game = null) {
    const image = typeof source === 'string' ? await loadImage(source, signal) : source;
    if (!image || signal?.aborted || !usableDimensions(image.naturalWidth ?? image.width, image.naturalHeight ?? image.height)) return null;
    const canvas = document.createElement('canvas');
    try {
        canvas.width = CARD_W;
        canvas.height = CARD_H;
        const context = canvas.getContext('2d', { alpha: false, willReadFrequently: true });
        if (!context) return null;
        context.drawImage(image, 0, 0, CARD_W, CARD_H);
        const result = { rgba: context.getImageData(0, 0, CARD_W, CARD_H).data, w: CARD_W, h: CARD_H };
        // Star vs dot is unreadable at 200 × 280. Read it on the same
        // settled Magic still, then release the larger buffer before fetching
        // references. Never enlarge a low-resolution crop to infer a finish.
        const w = image.naturalWidth ?? image.width, h = image.naturalHeight ?? image.height;
        if (game === 'tcgp:1' && w >= 320 && h >= 440) {
            const scale = Math.min(1, 1200 / h);
            canvas.width = Math.round(w * scale);
            canvas.height = Math.round(h * scale);
            context.drawImage(image, 0, 0, canvas.width, canvas.height);
            const data = context.getImageData(0, 0, canvas.width, canvas.height).data;
            result.scanHi = { preCollectorStar: detectMtgCollectorStar(data, canvas.width, canvas.height) };
        }
        return result;
    } finally {
        canvas.width = canvas.height = 1;
    }
}

const fold = text => String(text ?? '').normalize('NFD').replace(/\p{M}/gu, '');
const candidateText = candidate => fold(`${candidate.tuple[1] || ''} ${candidate.tuple[4] || ''}`);

function matchedPool(candidates, game) {
    if (!Array.isArray(candidates) || candidates.length < 2
        || (!REPRINT_GAMES.has(game) && !Object.hasOwn(GAME_RESOLVERS, game))) return [];
    const lead = candidates[0];
    if (!lead || !PRODUCT.test(lead.ref) || lead.ref !== lead.tuple?.[0]) return [];
    const base = cardBaseName(lead.tuple[1]);
    const number = canonNumber(lead.tuple[2]);
    if (!base || !number) return [];
    const seen = new Set([lead.ref]);
    const pool = candidates.slice(1).filter(candidate => {
        if (!candidate || !PRODUCT.test(candidate.ref) || candidate.ref !== candidate.tuple?.[0] || seen.has(candidate.ref)
            || cardBaseName(candidate.tuple[1]) !== base || canonNumber(candidate.tuple[2]) !== number) return false;
        if (Number.isFinite(lead.d) && Number.isFinite(candidate.d) && candidate.d - lead.d > 2.5) return false;
        seen.add(candidate.ref);
        return true;
    });
    // A stamped/ordinary pair takes priority over other same-number alternatives.
    if (game === POKEMON) {
        const leadCenter = POKEMON_CENTER.test(candidateText(lead));
        const preferred = pool.filter(candidate => leadCenter
            ? !SPECIAL_PRINTING_RE.test(candidateText(candidate)) : POKEMON_CENTER.test(candidateText(candidate)));
        if (preferred.length) {
            const refs = new Set(preferred.map(candidate => candidate.ref));
            return [lead, ...preferred, ...pool.filter(candidate => !refs.has(candidate.ref))].slice(0, MAX_REFERENCES);
        }
    }
    return [lead, ...pool].slice(0, MAX_REFERENCES);
}

export function supportsVariants(pack, candidates) {
    return matchedPool(candidates, pack?.game).length >= 2;
}

function artworkDecision(game, pool, { rgba, scanHi }, artwork) {
    const [lead] = pool;
    const details = Object.fromEntries(pool.map(({ ref, tuple }) => [ref, {
        name: fold(tuple[1]), number: tuple[2], group_abbr: tuple[3], group_name: fold(tuple[4]),
    }]));
    if (REPRINT_GAMES.has(game)) {
        const extract = data => extractReprintFeatures(data, CARD_W, CARD_H, { mtg: game === 'tcgp:1' });
        const features = new Map([...artwork].map(([ref, image]) => [ref, extract(image.rgba)]));
        const query = extract(rgba);
        const decision = game === POKEMON
            ? decidePokemonReprintStage3(query, pool, features, details)
            : decideReprintFromFeatures(query, pool, features, details, false, game);
        const target = pool.find(candidate => candidate.ref === decision?.ref);
        if (target && restrictedReprintDecision(decision, candidateText(lead), candidateText(target), game)) return target.ref;
        // Do not substitute a foil rule when visual stamp evidence was inconclusive.
        if (game === POKEMON && pool.some(candidate => SPECIAL_PRINTING_RE.test(candidateText(candidate)))) return null;
    }

    const candidates = pool.map(({ ref, tuple, d, confidence, ocr }) => ({
        ref, d, score: confidence, ocr,
        name: tuple[1], num: tuple[2], abbr: tuple[3], set_name: tuple[4], rarity: tuple[5],
        variants: Array.isArray(tuple[7]) ? tuple[7] : [],
    }));
    const result = resolveVariantForGame(game, {
        scanRgba: rgba, scanW: CARD_W, scanH: CARD_H, scanHi, candidates, refImages: artwork,
    });
    return result?.changedRef && result.confidence >= 0.85 ? result.ref : null;
}

async function readArtwork(pool, getArtwork, signal) {
    const requests = Promise.all(pool.map(async ({ ref }) => {
        if (signal?.aborted) return [ref, null];
        const url = await getArtwork(ref);
        const image = typeof url === 'string' ? await pixels(url, signal) : null;
        return [ref, image];
    }));
    if (!signal) return requests;
    let cancel;
    try {
        return await Promise.race([requests, new Promise(resolve => {
            cancel = () => resolve(null);
            signal.addEventListener('abort', cancel, { once: true });
            if (signal.aborted) cancel();
        })]);
    } finally {
        signal.removeEventListener('abort', cancel);
    }
}

/** Use only the recognized choices and trusted public product artwork supplied by the caller. */
export async function refineVariants({ pack, candidates, thumb, mode, getArtwork, signal, reportDecision }) {
    const game = pack?.game;
    if (!thumb || typeof getArtwork !== 'function' || signal?.aborted || (mode !== 'live' && mode !== 'photo')) return candidates;

    try {
        const pool = matchedPool(candidates, game);
        if (pool.length < 2) return candidates;
        const scan = await pixels(thumb, signal, game);
        if (signal?.aborted) return candidates;
        if (!scan) {
            reportDecision?.('missing_input');
            return candidates;
        }
        const references = await readArtwork(pool, getArtwork, signal);
        if (!references || signal?.aborted) return candidates;
        if (references.some(([, image]) => !image)) {
            reportDecision?.('unavailable');
            return candidates;
        }
        const winner = artworkDecision(game, pool, scan, new Map(references));
        const target = pool.find(candidate => candidate.ref === winner);
        if (signal?.aborted || !target || target === candidates[0]) return candidates;
        return [target, ...candidates.filter(candidate => candidate !== target)];
    } catch {
        if (!signal?.aborted) reportDecision?.('error');
        return candidates;
    }
}
