// App-owned review features work on settled candidates only. The capture
// pipeline owns the camera, confidence, episode identity and confirmation.
import { quadJpeg } from '../newscanplus/assets/js/app/desk-images.js';

const features = [
    {
        id: 'collector',
        available: input => typeof input.readCollector === 'function',
        load: async () => {
            const { supportsCollector, refineCollector } = await import('./collector.js');
            return { supports: supportsCollector, refine: refineCollector };
        },
    },
    {
        id: 'variants',
        available: input => typeof input.getArtwork === 'function',
        load: async () => {
            const { supportsVariants, refineVariants } = await import('./variants.js');
            return { supports: supportsVariants, refine: refineVariants };
        },
    },
];

const clock = () => globalThis.performance?.now?.() ?? Date.now();
const abstentions = new Set(['unavailable', 'unchanged', 'conflict', 'error', 'missing_input']);

function stoppedDecision({ signal, didTimeout }) {
    try { if (didTimeout?.()) return 'timeout'; } catch { /* The deadline reporter is optional. */ }
    return signal.reason?.name === 'TimeoutError' ? 'timeout' : 'cancelled';
}

function checkFeature(feature, input, getThumb) {
    const { pack, candidates, accepted, signal, mode, readCollector, getArtwork } = input;
    const started = clock();
    let outcome;
    const finish = (decision, candidateIndex) => (outcome ??= {
        plugin: feature.id, decision, elapsedMS: Math.max(0, Math.round(clock() - started)),
        ...(candidateIndex === undefined ? {} : { candidateIndex }),
    });
    const cancel = () => outcome ?? finish(stoppedDecision(input));

    const run = async () => {
        try {
            if (signal.aborted) return cancel();
            if (!pack || !Array.isArray(candidates) || candidates.length < 2) return finish('missing_input');
            if (!feature.available(input)) return finish('unavailable');
            const plugin = await feature.load();
            if (signal.aborted) return cancel();
            if (!plugin.supports(pack, candidates, accepted)) return finish('unsupported');
            const thumb = await getThumb();
            if (signal.aborted) return cancel();
            if (typeof thumb !== 'string' || !thumb.startsWith('data:image/jpeg;base64,') || thumb.length > 1000000) {
                return finish('missing_input');
            }
            let abstention = 'unchanged';
            const ranked = await plugin.refine({ pack, candidates: candidates.slice(), accepted, signal, mode,
                thumb, readCollector, getArtwork,
                reportDecision(decision) { if (abstentions.has(decision)) abstention = decision; },
            });
            if (signal.aborted) return cancel();
            const candidateIndex = candidates.indexOf(ranked?.[0]);
            if (candidateIndex > 0) return candidates[candidateIndex].ref ? finish('suggested', candidateIndex) : finish('error');
            return finish(candidateIndex < 0 && ranked?.[0] ? 'error' : abstention);
        } catch {
            return signal.aborted ? cancel() : finish('error');
        }
    };
    return { run, cancel };
}

// Plugins can nominate an existing choice. They never add a product, approve a
// scan or write prices. Conflicting nominations leave the original order intact.
export async function recommend(input, registry = features) {
    const { candidates, signal, photo, onDiagnostic } = input;
    if (!signal) return null;
    let thumbnail;
    const getThumb = () => (thumbnail ??= Promise.resolve().then(() => {
        if (signal.aborted) return null;
        return photo ? quadJpeg(photo.source, photo.quad, photo.w, photo.h) : input.thumb;
    }));
    const checks = registry.map(feature => checkFeature(feature, input, getThumb));
    let reported = false;
    const report = outcomes => {
        if (reported) return null;
        reported = true;
        const votes = new Set(outcomes.filter(o => o.decision === 'suggested').map(o => candidates[o.candidateIndex].ref));
        const recommendation = !signal.aborted && votes.size === 1 ? [...votes][0] : null;
        for (const outcome of outcomes) {
            if (outcome.plugin !== 'collector' && outcome.plugin !== 'variants') continue;
            const decision = outcome.decision === 'suggested' && votes.size > 1 ? 'conflict' : outcome.decision;
            try { onDiagnostic?.({ ...outcome, decision }); } catch { /* Diagnostics must not influence review. */ }
        }
        return recommendation;
    };
    let stop;
    const stopped = new Promise(resolve => {
        stop = resolve;
    });
    const onAbort = () => {
        // The bridge can retire the review during abort(), before any Promise continuation runs.
        report(checks.map(check => check.cancel()));
        stop(null);
    };
    signal.addEventListener('abort', onAbort, { once: true });
    try {
        if (signal.aborted) {
            onAbort();
            return null;
        }
        const complete = Promise.all(checks.map(check => check.run())).then(report);
        return await Promise.race([complete, stopped]);
    } finally {
        signal.removeEventListener('abort', onAbort);
    }
}
