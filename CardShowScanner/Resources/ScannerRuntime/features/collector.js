// The website supplies layouts, parsing and tie-breaking. The OCR provider on
// iPhone is Vision. It receives only the collector regions, once per review.
import { layoutFor, cropPixels, parseNumber, canonNumber } from '../newscanplus/assets/js/core/ocr/layouts.js';
import { shouldTieBreak, decideTieBreakFromOcr } from '../newscanplus/assets/js/core/ocr/tiebreak.js';
import { nameGroupId } from '../newscanplus/assets/js/core/pack.js';
import {
    matchYugiohCopyrightYear, ygoCopyrightCrops, ygoHasCopyrightYearSplit,
    ygoSetCodeCrops, ygoVerifiedSetCodeText, YGO_COPYRIGHT_OCR_REGION,
} from '../newscanplus/assets/js/app/variants/yugioh.js';

const yearSplit = (game, candidates) => game === 'tcgp:2' && ygoHasCopyrightYearSplit(candidates);

function optionsFor(candidates) {
    return candidates.map(({ ref, tuple }) => ({
        ref, number: String(tuple[2] || ''), set_abbr: String(tuple[3] || ''),
        name_id: nameGroupId(tuple[1]),
    }));
}

export function supportsCollector(pack, candidates, accepted) {
    const layout = layoutFor(pack.game);
    if (!layout?.ocr || !layout.region) return false;
    const lead = candidates[0];
    if (yearSplit(pack.game, candidates)) return true;
    const options = optionsFor(candidates);
    // Unrelated runners-up should not force an OCR pass on every strong hit.
    return (!accepted || lead.printingState === 'ambiguous' ||
        options.slice(1).some(c => c.name_id >= 0 && c.name_id === options[0].name_id))
        && shouldTieBreak(options);
}

function collectorVotes(game, candidates, lines) {
    const decisions = new Set();
    if (!Array.isArray(lines) || !layoutFor(game)) return decisions;
    const options = optionsFor(candidates);
    const text = lines.filter(s => typeof s === 'string' && s.length <= 100).slice(0, 32);
    if (game === 'tcgp:2') {
        // No pack expansion. Copyright evidence may distinguish same-code
        // reprints. A set code alone must never resolve two rarities.
        const distinct = shouldTieBreak(options);
        let verified;
        if (distinct) {
            const code = ygoVerifiedSetCodeText(options, text.map(text => ({ text })), candidates);
            if (code) {
                verified = decideTieBreakFromOcr({ text: code }, game, options);
                if (verified.decided_ref) decisions.add(verified.decided_ref);
            }
        }
        // A copyright year identifies a printing only after the set is known.
        if ((!distinct || (verified?.number && canonNumber(verified.number) === canonNumber(options[0].number)))
            && yearSplit(game, candidates)) {
            const year = matchYugiohCopyrightYear(candidates, {}, text);
            if (year?.ref) decisions.add(year.ref);
        }
        return decisions;
    }
    if (!shouldTieBreak(options)) return decisions;
    const joined = text.join('\n');
    for (const line of [...text, joined]) {
        const number = parseNumber(line, game);
        if (!number) continue;
        const hit = decideTieBreakFromOcr({ number, text: joined }, game, options);
        if (hit.decided_ref) decisions.add(hit.decided_ref);
    }
    return decisions;
}

// Different corners may give conflicting reads. Never pick the first in a tie.
export function collectorChoice(game, candidates, lines) {
    const decisions = collectorVotes(game, candidates, lines);
    return decisions.size === 1 ? [...decisions][0] : null;
}

async function cropSheet(thumb, layout, includeYear, signal) {
    const image = new Image();
    image.src = thumb;
    await image.decode();
    if (signal.aborted || image.naturalWidth < 160 || image.naturalHeight < 220) return null;
    const canvas = document.createElement('canvas');
    try {
        canvas.height = Math.max(840, Math.min(1200, image.naturalHeight));
        canvas.width = Math.round(canvas.height * 5 / 7);
        const ctx = canvas.getContext('2d', { alpha: false, willReadFrequently: true });
        ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
        const rgba = ctx.getImageData(0, 0, canvas.width, canvas.height);
        const regions = [layout.region, ...(layout.altRegions || [])];
        // Native Vision gets a single sheet. Include both polarities of the
        // narrow modern Pokémon number strip alongside both original corners.
        if (layout.key === 'pokemon') {
            for (const mode of ['poke-pos', 'poke-inv']) regions.push([0.125, 0.926, 0.165, 0.046, mode]);
        }
        if (includeYear) regions.push(YGO_COPYRIGHT_OCR_REGION);
        const crops = regions.map(region => cropPixels(rgba, region));
        if (layout.key === 'yugioh') crops.push(...ygoSetCodeCrops(rgba));
        if (includeYear) crops.push(...ygoCopyrightCrops(rgba));
        const tiles = [];
        let height = 0;
        for (const crop of crops) {
            if (height + crop.height + 12 > 1800 || crop.width > 1800) continue;
            tiles.push(crop);
            height += crop.height + 12;
        }
        if (!tiles.length) return null;
        canvas.width = Math.max(...tiles.map(t => t.width));
        canvas.height = height;
        let y = 0;
        for (const tile of tiles) {
            ctx.putImageData(new ImageData(new Uint8ClampedArray(tile.data), tile.width, tile.height), 0, y);
            y += tile.height + 12;
        }
        const encoded = canvas.toDataURL('image/jpeg', 0.92);
        return encoded.startsWith('data:image/jpeg;base64,') && encoded.length <= 700000
            ? encoded.slice('data:image/jpeg;base64,'.length) : null;
    } finally {
        canvas.width = canvas.height = 1;
    }
}

export async function refineCollector({ pack, candidates, thumb, signal, readCollector, reportDecision }) {
    const layout = layoutFor(pack.game);
    const includeYear = yearSplit(pack.game, candidates);
    if (!layout?.ocr || !layout.region || signal.aborted || (!includeYear && !shouldTieBreak(optionsFor(candidates)))) return candidates;
    const jpeg = await cropSheet(thumb, layout, includeYear, signal);
    if (signal.aborted) return candidates;
    if (!jpeg) {
        reportDecision?.('missing_input');
        return candidates;
    }
    const lines = await readCollector(jpeg);
    if (signal.aborted) return candidates;
    if (!Array.isArray(lines)) {
        reportDecision?.('unavailable');
        return candidates;
    }
    const decisions = collectorVotes(pack.game, candidates, lines);
    if (decisions.size > 1) {
        reportDecision?.('conflict');
        return candidates;
    }
    const [ref] = decisions;
    const winner = candidates.find(c => c.ref === ref);
    return winner && winner !== candidates[0] ? [winner, ...candidates.filter(c => c !== winner)] : candidates;
}
