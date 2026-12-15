// App-owned review features work on settled candidates only. The capture
// pipeline owns the camera, confidence, episode identity and confirmation.
import { quadJpeg } from '../newscanplus/assets/js/app/desk-images.js';

const features = [
    {
        available: input => !!input.readCollector,
        load: async () => {
            const { supportsCollector, refineCollector } = await import('./collector.js');
            return { supports: supportsCollector, refine: refineCollector };
        },
    },
    {
        available: input => !!input.getArtwork,
        load: async () => {
            const { supportsVariants, refineVariants } = await import('./variants.js');
            return { supports: supportsVariants, refine: refineVariants };
        },
    },
];

// Plugins can nominate an existing choice. They never add a product, approve a
// scan or write prices. Conflicting nominations leave the original order intact.
export async function recommend(input, registry = features) {
    const { pack, candidates, accepted, signal, photo } = input;
    if (signal.aborted || candidates.length < 2) return null;
    const checks = await Promise.all(registry.filter(f => f.available(input)).map(async f => {
        try {
            const plugin = await f.load();
            if (plugin.supports(pack, candidates, accepted)) return plugin;
        } catch { /* A missing optional dependency cannot block the base match. */ }
        return null;
    }));
    const active = checks.filter(Boolean);
    if (!active.length || signal.aborted) return null;
    const thumb = photo ? quadJpeg(photo.source, photo.quad, photo.w, photo.h) : input.thumb;
    if (typeof thumb !== 'string' || !thumb.startsWith('data:image/jpeg;base64,') || thumb.length > 1000000) return null;
    const results = await Promise.all(active.map(async plugin => {
        try {
            const ranked = await plugin.refine({ ...input, candidates: candidates.slice(), photo: undefined, thumb });
            if (candidates.includes(ranked?.[0]) && ranked[0] !== candidates[0]) return ranked[0].ref;
        } catch { /* Failed or offline. Keep the original choices. */ }
        return null;
    }));
    const votes = new Set(results.filter(Boolean));
    return !signal.aborted && votes.size === 1 ? [...votes][0] : null;
}
