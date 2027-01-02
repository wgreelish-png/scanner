// Offline regression for the shipped still-image scanner. The frozen test
// references come from these photos, so this measures repeatability on known
// artwork. An independent catalog is required for an accuracy benchmark.
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import OpenCV from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/vendor/opencv-nsp-412.js';
import { setCv, settle } from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/core/cv.js';
import { warpCard } from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/core/warp.js';
import { bh1 } from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/core/hash.js';
import { queryFromHex } from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/core/localmatch.js';
import { createImageScanner, scanImagePasses } from '../CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/app/image-scan.js';

function validateFrames(pages) {
    if (!Array.isArray(pages) || !pages.length) throw new Error('Missing binder frames');
    for (const { width, height, rgba } of pages) {
        if (!Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width < 1 || height < 1 ||
            width > 2048 || height > 2048 || !(rgba instanceof Uint8Array) || width * height * 4 !== rgba.length) {
            throw new Error('Invalid RGBA frame. Supply four bytes per pixel at binder capture size (up to 2048 px).');
        }
    }
}

function validName(name) {
    return typeof name === 'string' && name.trim() !== '' && name === name.trim();
}

// Invoked only via --make-reference. Save the initial annotated card hashes
// once and review any intentional change separately from scoring.
async function makeReference(pages) {
    validateFrames(pages);
    const cv = setCv(await settle(OpenCV));
    const hashes = new Map();
    for (const { width, height, rgba, pockets } of pages) {
        if (!Array.isArray(pockets)) throw new Error('Missing reference annotations');
        const frame = new cv.Mat(height, width, cv.CV_8UC4);
        try {
            frame.data.set(rgba);
            for (const { name, quad } of pockets) {
                if (name === null) continue;
                if (!validName(name) || !Array.isArray(quad) || quad.length !== 4 ||
                    !quad.every(p => Array.isArray(p) && p.length === 2 && p.every(Number.isFinite) &&
                        p[0] >= 0 && p[0] <= width && p[1] >= 0 && p[1] <= height)) {
                    throw new Error('Invalid binder reference annotation');
                }
                if (hashes.has(name)) continue;
                const rgb = warpCard(frame, quad);
                try { hashes.set(name, bh1(rgb)); }
                finally { rgb.delete(); }
            }
        } finally { frame.delete(); }
    }
    if (!hashes.size) throw new Error('No labeled binder references');
    return Array.from(hashes, ([name, hash]) => ({ name, hash }));
}

function referencePack(reference) {
    if (!Array.isArray(reference) || !reference.length) throw new Error('Missing frozen binder reference');
    const n = reference.length;
    const lo = new Uint32Array(n * 36);
    const hi = new Uint8Array(n * 36);
    const names = [];
    reference.forEach(({ name, hash }, i) => {
        // Each BH1 reference has 36 blocks of 9 hexadecimal digits.
        if (!validName(name) || names.includes(name) || typeof hash !== 'string' || !/^[a-f0-9]{324}$/.test(hash)) {
            throw new Error(`Invalid or duplicate binder reference at index ${i}`);
        }
        const query = queryFromHex(hash);
        lo.set(query.lo, i * 36);
        hi.set(query.hi, i * 36);
        names.push(name);
    });
    // In the v1 pack, -1 denotes a singleton with no art or printing siblings.
    return { names, pack: { game: 'tcgp:3', n, lo, hi, cl: new Int32Array(2 * n).fill(-1) } };
}

export async function scanPages(pages, reference, maxCards = 20) {
    // Mirror TCGTrackingBridge.capturePhoto for both shutter buttons.
    if (maxCards !== 1 && maxCards !== 20) throw new Error('Expected a single card or binder scan');
    validateFrames(pages);
    const { names, pack } = referencePack(reference);
    setCv(await settle(OpenCV));
    const scanner = createImageScanner();
    try {
        scanner.setPack(pack);
        // Send only pixels to the detector. Preserve scanner output order.
        return pages.map(({ width, height, rgba }) => {
            const { cards, w, h } = scanImagePasses(scanner, { data: rgba, width, height }, { maxCards });
            const found = [];
            for (const { quad, result } of cards) {
                const confidence = result.confidence ?? result.best?.confidence;
                // TCGTrackingBridge.binderCards applies the same review threshold.
                if (!Number.isFinite(confidence) || confidence < 50) continue;
                found.push({ quad, ref: names[result.best?.i] ?? null, confidence });
            }
            return { cards: found, w, h };
        });
    } finally { scanner.dispose(); }
}

async function main() {
    const mode = process.argv[2];
    if (process.argv.length > 3 || (mode !== undefined && mode !== '--make-reference')) {
        throw new Error('Usage: node scripts/binder_recognition.mjs [--make-reference] < pages.json');
    }
    const { pages, reference, maxCards } = JSON.parse(readFileSync(0, 'utf8'));
    if (!Array.isArray(pages)) throw new Error('Expected a pages array');
    for (const page of pages) {
        if (typeof page.rgba !== 'string') throw new Error('Expected a base64 frame');
        const bytes = Buffer.from(page.rgba, 'base64');
        if (bytes.toString('base64') !== page.rgba) throw new Error('Invalid base64 frame');
        page.rgba = bytes;
    }
    const output = mode === '--make-reference' ? await makeReference(pages) : await scanPages(pages, reference, maxCards);
    process.stdout.write(JSON.stringify(output) + '\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    main().catch(error => {
        // Avoid printing a fragment of an input frame on JSON parse errors.
        console.error(error instanceof SyntaxError ? 'Invalid binder input JSON' : error.message);
        process.exitCode = 1;
    });
}
