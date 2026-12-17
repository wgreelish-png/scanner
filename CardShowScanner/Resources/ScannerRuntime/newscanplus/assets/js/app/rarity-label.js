/**
 * rarity-label.js - canonical rarity labels shared between desktop scan options,
 * post-match rarity scoping, and Direct to Stock summaries.
 *
 * Safe to import in Node unit tests (no DOM access).
 */

/** Magic catalog drift (C / Common, M / Mythic / Mythic Rare) collapsed to one label. */
export const MTG_RARITY_GROUPS = [
    ['Common', 'C'],
    ['Uncommon', 'U', 'UC'],
    ['Rare', 'R'],
    ['Mythic Rare', 'M', 'MR', 'Mythic'],
    ['Special', 'S', 'Bonus'],
    ['Promo', 'P', 'PR'],
    ['Token', 'T'],
    ['Land', 'L', 'Basic Land'],
];

export const MTG_RARITY_ORDER = MTG_RARITY_GROUPS.map((group) => group[0]);

export function isMtgGame(gameKey) {
    const key = String(gameKey || '').toLowerCase();
    return key === 'tcgp:1' || key === '1' || key.includes('magic');
}

export function isYgoGame(gameKey) {
    const key = String(gameKey || '').toLowerCase();
    return key === 'tcgp:2' || key === '2' || key.includes('yu-gi-oh') || key.includes('yugioh');
}

function normRarityText(raw) {
    return String(raw || '').replace(/[\u2018\u2019]/g, "'").trim().replace(/\s+/g, ' ');
}

const YGO_EXTENDED_ART_NAME_RE = /\(\s*(?:extended\s+art|over-frame)\s*\)|\b(?:extended\s+art|over-frame)\b/i;
const YGO_EXTENDED_ART_CODE_RE = /^(?:BLGG-EN1(?:3[7-9]|4[0-6])|RA05-EN1(?:4[1-9]|50))$/i;

/** True for Yu-Gi-Oh! over-frame / Extended Art cards (named or untagged BLGG/RA05 over-frames). */
export function isYgoExtendedArt(name, number = '') {
    if (YGO_EXTENDED_ART_NAME_RE.test(String(name || ''))) return true;
    const code = String(number || '').trim().toUpperCase();
    return !!code && YGO_EXTENDED_ART_CODE_RE.test(code);
}

/** Magic summary label: collapses aliases and maps blank / Unknown / None to 'Unknown'. */
export function canonicalMtgRarity(raw) {
    const label = normRarityText(raw);
    if (!label || /^unknown$/i.test(label) || /^none$/i.test(label)) return 'Unknown';
    const dashed = label.match(/^[A-Za-z]{1,3}\s*[-–:]\s*(.+)$/);
    if (dashed) return canonicalMtgRarity(dashed[1]);
    const lower = label.toLowerCase();
    for (const group of MTG_RARITY_GROUPS) {
        if (group.some((name) => name.toLowerCase() === lower)) return group[0];
    }
    return label;
}

/**
 * Filter / display label for a pack ref's rarity.
 * Normalizes curly apostrophes globally, collapses MTG aliases and Yu-Gi-Oh! Common / Short Print,
 * and preserves literal catalog 'None' as 'None' (distinct from blank 'Unknown').
 * Does NOT collapse Prismatic Collector's Rare with Collector's Rare or Prismatic Ultimate Rare with Ultimate Rare.
 */
export function rarityLabel(gameKey, raw) {
    const label = normRarityText(raw);
    if (!label || /^unknown$/i.test(label)) return 'Unknown';
    if (/^none$/i.test(label)) return 'None';
    if (isMtgGame(gameKey)) return canonicalMtgRarity(label);
    if (isYgoGame(gameKey) && /^common\s*\/\s*short\s+print$/i.test(label)) return 'Common';
    return label;
}

/**
 * Non-exclusive rarity facets for a card ref: always includes its canonical rarityLabel,
 * plus secondary facets like 'Extended Art' for Yu-Gi-Oh! over-frame / extended art cards.
 */
export function rarityFacets(gameKey, meta) {
    const raw = (meta && typeof meta === 'object') ? meta.rarity : meta;
    const base = rarityLabel(gameKey, raw);
    const out = [base];
    if (isYgoGame(gameKey) && meta && typeof meta === 'object') {
        if (isYgoExtendedArt(meta.name, meta.number) && !out.includes('Extended Art')) {
            out.push('Extended Art');
        }
    }
    return out;
}

/** Distinct rarities in a pack with card counts, ordered for the desktop Rarity picker. */
export function packRarities(pack) {
    const game = pack?.game || '';
    const counts = new Map();
    for (const t of pack?.refs || []) {
        const lbl = rarityLabel(game, t?.[5]);
        counts.set(lbl, (counts.get(lbl) || 0) + 1);
    }
    const entries = [...counts.entries()].map(([label, count]) => ({ label, count }));
    if (isMtgGame(game)) {
        const rank = new Map(MTG_RARITY_ORDER.map((l, i) => [l, i]));
        entries.sort((a, b) => {
            const ra = rank.has(a.label) ? rank.get(a.label) : MTG_RARITY_ORDER.length;
            const rb = rank.has(b.label) ? rank.get(b.label) : MTG_RARITY_ORDER.length;
            if (ra !== rb) return ra - rb;
            return b.count - a.count || a.label.localeCompare(b.label);
        });
    } else {
        entries.sort((a, b) => b.count - a.count || a.label.localeCompare(b.label));
    }
    return entries;
}

/** True when selected is empty (Any) or raw's rarityLabel (or optional meta facets) is in selected. */
export function rarityMatches(gameKey, raw, selected, meta = null) {
    if (!selected) return true;
    const labels = meta && typeof meta === 'object'
        ? rarityFacets(gameKey, { rarity: raw, ...meta })
        : [rarityLabel(gameKey, raw)];
    if (selected instanceof Set) {
        if (!selected.size) return true;
        return labels.some((lbl) => selected.has(lbl));
    }
    if (!Array.isArray(selected) || !selected.length) return true;
    return labels.some((lbl) => selected.includes(lbl));
}
