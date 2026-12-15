/**
 * variants/fab.js — Flesh and Blood TCG (`tcgp:62`) pitch (Red / Yellow / Blue) resolver.
 *
 * Flesh and Blood cards with pitch variants share identical artwork and card names except for the
 * `(Red)` (pitch 1), `(Yellow)` (pitch 2), and `(Blue)` (pitch 3) suffix. Real cards render a
 * top-left 3-socket triangle pitch badge whose filled sockets are always red (1=Red top,
 * 2=Yellow top+bottom-left, 3=Blue all three) and empty sockets are dark, plus a thin colored
 * top pitch bar (which washes out on Rainbow Foil webcam scans).
 */
import { toWorkSurface, baseCardName } from './common.js';
import { setPenalty } from '../../core/setrank.js';

export const GAME_KEY = 'tcgp:62';

const PITCH_RE = /\((Red|Yellow|Blue)\)(?:\s*-\s*[A-Za-z0-9-]+)?\s*$/i;
const FAB_PROMO_TAIL_RE = /\s+-\s*(?:LGS|FAB|HER|ENG|WIN|JDG)\d{2,4}\s*$/i;
const PITCH_BAR_ROI = [0.06, 0.038, 0.30, 0.086];
const PITCH_TOP_ROI = [0.20, 0.005, 0.80, 0.068];

export function fabPitchOfName(name) {
    const m = PITCH_RE.exec(String(name || '').trim());
    return m ? m[1].toLowerCase() : '';
}

/** Drop a trailing promo code so pitch siblings compare as one card. */
function fabComparableName(name) {
    return String(name || '').replace(FAB_PROMO_TAIL_RE, '').trim();
}

function pitchInRoi(surf, roi, { ignoreBeige = false } = {}) {
    const x0 = Math.max(0, Math.round(roi[0] * surf.W));
    const y0 = Math.max(0, Math.round(roi[1] * surf.H));
    const x1 = Math.min(surf.W, Math.round(roi[2] * surf.W));
    const y1 = Math.min(surf.H, Math.round(roi[3] * surf.H));

    let redVotes = 0;
    let yellowVotes = 0;
    let blueVotes = 0;
    let colored = 0;

    for (let y = y0; y < y1; y++) {
        const row = y * surf.W;
        if (ignoreBeige && x1 > x0) {
            let dark = 0;
            const span = x1 - x0;
            for (let x = x0; x < x1; x++) {
                const i = row + x;
                if (Math.max(surf.R[i], surf.G[i], surf.Bl[i]) < 45) dark++;
            }
            if (dark / span >= 0.7) continue;
        }
        for (let x = x0; x < x1; x++) {
            const i = row + x;
            const r = surf.R[i];
            const g = surf.G[i];
            const b = surf.Bl[i];
            if (ignoreBeige && r > 175 && g > 170 && b > 150) continue;
            const maxC = Math.max(r, g, b);
            const minC = Math.min(r, g, b);
            const sat = maxC - minC;
            if (sat < 35 || maxC < 55) continue;
            colored++;
            if (b > r + 25 && b >= g - 10) {
                blueVotes++;
            } else if (r > b + 35 && g > b + 25 && Math.abs(r - g) < 65 && g >= r * 0.58) {
                yellowVotes++;
            } else if (r > g + 30 && r > b + 30) {
                redVotes++;
            }
        }
    }

    if (colored < 8) return { pitch: '', confidence: 0 };
    const best = Math.max(redVotes, yellowVotes, blueVotes);
    const ratio = best / colored;
    if (ratio < 0.45) return { pitch: '', confidence: 0 };

    let pitch = '';
    if (best === blueVotes) pitch = 'blue';
    else if (best === yellowVotes) pitch = 'yellow';
    else if (best === redVotes) pitch = 'red';

    return {
        pitch,
        confidence: Math.min(0.96, 0.70 + ratio * 0.25),
        votes: { red: redVotes, yellow: yellowVotes, blue: blueVotes, colored },
    };
}

/**
 * Classify the dominant pitch stripe (`'red' | 'yellow' | 'blue' | ''`).
 * Real cards put the color in a horizontal top bar. Crops that clip that bar, and the
 * synthetic corner stripe used by older tests, fall back to `PITCH_BAR_ROI`.
 */
function pitchDecisive(det) {
    if (!det?.pitch || !det.votes) return false;
    const counts = [det.votes.red, det.votes.yellow, det.votes.blue].sort((a, b) => b - a);
    return det.votes.colored > 0 && (counts[0] - counts[1]) / det.votes.colored >= 0.15;
}

function pitchUncontested(det) {
    if (!det?.pitch || !det.votes || !det.votes.colored) return false;
    const counts = [det.votes.red, det.votes.yellow, det.votes.blue].sort((a, b) => b - a);
    return counts[0] / det.votes.colored >= 0.75 && counts[1] / det.votes.colored < 0.10;
}

function diskRgb(surf, cx, cy, rad) {
    let sR = 0;
    let sG = 0;
    let sB = 0;
    let n = 0;
    const r2 = rad * rad + 0.25;
    const x0 = Math.max(0, Math.floor(cx - rad));
    const x1 = Math.min(surf.W - 1, Math.ceil(cx + rad));
    const y0 = Math.max(0, Math.floor(cy - rad));
    const y1 = Math.min(surf.H - 1, Math.ceil(cy + rad));
    for (let y = y0; y <= y1; y++) {
        const dy = y - cy;
        const row = y * surf.W;
        for (let x = x0; x <= x1; x++) {
            const dx = x - cx;
            if (dx * dx + dy * dy > r2) continue;
            const i = row + x;
            sR += surf.R[i];
            sG += surf.G[i];
            sB += surf.Bl[i];
            n++;
        }
    }
    if (!n) return { R: 0, C: 0, red: 0 };
    const R = sR / n;
    const C = 0.5 * (sG + sB) / n;
    return { R, C, red: R - C };
}

function ringRgb(surf, cx, cy, rIn, rOut) {
    let sR = 0;
    let sG = 0;
    let sB = 0;
    let n = 0;
    const rIn2 = rIn * rIn;
    const rOut2 = rOut * rOut;
    const x0 = Math.max(0, Math.floor(cx - rOut));
    const x1 = Math.min(surf.W - 1, Math.ceil(cx + rOut));
    const y0 = Math.max(0, Math.floor(cy - rOut));
    const y1 = Math.min(surf.H - 1, Math.ceil(cy + rOut));
    for (let y = y0; y <= y1; y++) {
        const dy = y - cy;
        const row = y * surf.W;
        for (let x = x0; x <= x1; x++) {
            const dx = x - cx;
            const d2 = dx * dx + dy * dy;
            if (d2 < rIn2 || d2 > rOut2) continue;
            const i = row + x;
            sR += surf.R[i];
            sG += surf.G[i];
            sB += surf.Bl[i];
            n++;
        }
    }
    if (!n) return { R: 0, C: 0, red: 0 };
    const R = sR / n;
    const C = 0.5 * (sG + sB) / n;
    return { R, C, red: R - C };
}

function redDotMetrics(surf, cx, cy) {
    const core = diskRgb(surf, cx, cy, 2.0);
    const ring = ringRgb(surf, cx, cy, 3.8, 5.2);
    // Probe 4 outer flanks at 5px so solid red bars/stripes cannot masquerade as circular pips.
    const dU = core.red - diskRgb(surf, cx, cy - 5.0, 1.0).red;
    const dD = core.red - diskRgb(surf, cx, cy + 5.0, 1.0).red;
    const dL = core.red - diskRgb(surf, cx - 5.0, cy, 1.0).red;
    const dR = core.red - diskRgb(surf, cx + 5.0, cy, 1.0).red;
    const minFlank = Math.min(dU, dD, dL, dR);
    const contrast = core.red - ring.red;
    return { core, ring, contrast, minFlank };
}

/**
 * Count filled red sockets in the top-left 3-socket triangle pitch badge on a 200x280 card warp:
 *   1 filled (top) -> 'red', 2 filled (top + bottom-left) -> 'yellow', 3 filled -> 'blue'.
 * Abstains cleanly on blurry/glared scans and on synthetic solid-stripe test surfaces.
 */
function detectFabPitchPips(surf) {
    if (!surf || surf.W !== 200 || surf.H !== 280) return { pitch: '', confidence: 0 };

    const topDots = [];
    const dotGrid = new Map();
    for (let cy = 8; cy <= 31; cy++) {
        for (let cx = 14; cx <= 34; cx++) {
            const m = redDotMetrics(surf, cx, cy);
            if (m.core.red >= 42 && m.core.R >= 85 && m.contrast >= 20 && m.minFlank >= 5) {
                const score = m.contrast * 0.7 + m.minFlank * 0.3;
                const entry = { cx, cy, ...m, score };
                topDots.push(entry);
                dotGrid.set(cy * 200 + cx, entry);
            }
        }
    }
    if (!topDots.length) return { pitch: '', confidence: 0 };

    const hasDotAbove = (cx, cy) => {
        for (const sgn of [-1, 1]) {
            for (let oy = -11; oy <= -7; oy++) {
                for (let ox = sgn * 3; ox !== sgn * 8; ox += sgn) {
                    const d = dotGrid.get((cy + oy) * 200 + (cx + ox));
                    if (d && d.score >= 20) return true;
                }
            }
        }
        return false;
    };

    let best = null;
    for (const top of topDots) {
        if (hasDotAbove(top.cx, top.cy)) continue;
        for (const dx of [4.5, 5.0, 5.5]) {
            for (const dy of [8.0, 8.5, 9.0, 9.5]) {
                const blx = top.cx - dx;
                const bly = top.cy + dy;
                const brx = top.cx + dx;
                const bry = top.cy + dy;
                if (blx < 4 || brx >= surf.W - 4 || bry >= surf.H - 4) continue;
                const bl = diskRgb(surf, blx, bly, 2.0);
                const br = diskRgb(surf, brx, bry, 2.0);
                const mid = diskRgb(surf, top.cx, top.cy + dy * 0.60, 1.3);
                const blRing = ringRgb(surf, blx, bly, 3.8, 5.2);
                const brRing = ringRgb(surf, brx, bry, 3.8, 5.2);
                const blRedC = bl.red - blRing.red;
                const brRedC = br.red - brRing.red;
                const blDarkC = Math.max(mid.C - bl.C, blRing.C - bl.C);
                const brDarkC = Math.max(mid.C - br.C, brRing.C - br.C);
                const triScore = top.score * 1.4
                    + Math.max(blRedC, blDarkC) * 0.65
                    + Math.max(brRedC, brDarkC) * 0.65
                    + (top.core.red - mid.red) * 0.25;
                if (!best || triScore > best.triScore) {
                    best = { top, dx, dy, bl, br, mid, blRing, brRing, blRedC, brRedC, blDarkC, brDarkC, triScore };
                }
            }
        }
    }
    if (!best) return { pitch: '', confidence: 0 };

    // The gap at the triangle centroid must be distinctly less red than the top pip.
    if (best.top.core.red - best.mid.red < 18) return { pitch: '', confidence: 0 };

    const topRed = best.top.core.red;
    const topR = best.top.core.R;
    const classifySocket = (sock, ring, redC, darkC) => {
        const redRatio = sock.red / topRed;
        const rRatio = sock.R / topR;
        const vsMid = sock.red - best.mid.red;
        if (redRatio >= 0.68 && rRatio >= 0.76 && (redC >= 12 || vsMid >= 18)) {
            return { state: 'filled', redRatio, rRatio };
        }
        if (redRatio <= 0.58 && (rRatio <= 0.74 || redRatio <= 0.38)) {
            const hasSocketDip = darkC >= 12
                || best.mid.R - sock.R >= 25
                || (sock.R < 110 && (darkC >= 2 || best.mid.R - sock.R >= 2 || ring.R - sock.R >= 2));
            if (hasSocketDip) return { state: 'empty', redRatio, rRatio };
        }
        return { state: 'unknown', redRatio, rRatio };
    };

    const blCls = classifySocket(best.bl, best.blRing, best.blRedC, best.blDarkC);
    const brCls = classifySocket(best.br, best.brRing, best.brRedC, best.brDarkC);
    if (blCls.state === 'unknown' || brCls.state === 'unknown') return { pitch: '', confidence: 0 };

    let pitch = '';
    let filled = 1;
    if (blCls.state === 'filled' && brCls.state === 'filled') {
        pitch = 'blue';
        filled = 3;
    } else if (blCls.state === 'filled' && brCls.state === 'empty') {
        pitch = 'yellow';
        filled = 2;
    } else if (blCls.state === 'empty' && brCls.state === 'empty') {
        pitch = 'red';
        filled = 1;
    } else {
        // Invalid FAB layout (top + bottom-right without bottom-left) -> abstain.
        return { pitch: '', confidence: 0 };
    }

    return {
        pitch,
        confidence: 0.94,
        pips: {
            filled,
            cx: best.top.cx,
            cy: best.top.cy,
            dx: best.dx,
            dy: best.dy,
            topRed: Math.round(topRed),
            blRedRatio: Number(blCls.redRatio.toFixed(2)),
            brRedRatio: Number(brCls.redRatio.toFixed(2)),
            blRRatio: Number(blCls.rRatio.toFixed(2)),
            brRRatio: Number(brCls.rRatio.toFixed(2)),
        },
    };
}

export function detectFabPitchColor(surf) {
    if (!surf) return { pitch: '', confidence: 0 };
    // Real FAB cards encode pitch directly in the top-left 3-socket pip cluster; prefer it over
    // the thin top hue bar, which washes out to grey-white on webcam Rainbow Foil scans.
    const pips = detectFabPitchPips(surf);
    if (pips.pitch) return pips;

    // A Rainbow Foil top bar contains multi-hue red/yellow/green/cyan bands, not a monochromatic pitch color.
    if (detectFabTopBarRainbow(surf).isRainbow) return { pitch: '', confidence: 0 };

    const top = pitchInRoi(surf, PITCH_TOP_ROI, { ignoreBeige: true });
    const corner = pitchInRoi(surf, PITCH_BAR_ROI);
    // A yellow title illustration (Break of Dawn) can edge out the red pitch pip.
    // Trust the top bar only when one color leads by a clear margin.
    if (pitchDecisive(top)) return top;
    // Empty/washed-out top bar falls back to a decisive corner stripe.
    if (!top.pitch && pitchDecisive(corner)) return corner;
    // When the top bar is contested (e.g. Break of Dawn Red has yellow title art competing
    // with the red pip in both ROIs), only fall back if the corner is overwhelmingly clean.
    if (top.pitch && corner.pitch === top.pitch && pitchUncontested(corner)) return corner;
    return { pitch: '', confidence: 0 };
}

/**
 * Detect holographic multi-hue rainbow sheen across the thin top FAB pitch bar (`y=8..19, x=44..156`).
 * Flat FAB pitch bars are strictly monochromatic (Red, Yellow, Blue, or neutral grey) and NEVER contain
 * green/cyan (`85°..195°`) alongside multiple hue bins. Verified 0/29 FP on flat FAB scans.
 */
export function detectFabTopBarRainbow(surf) {
    if (!surf || surf.W !== 200 || surf.H !== 280) {
        return { isRainbow: false, activeBins: 0, greenCyanCols: 0 };
    }
    const { W, R, G, Bl } = surf;
    const bins = new Int32Array(12);
    let greenCyanCols = 0;
    for (let x = 44; x < 156; x++) {
        let bR = 0, bG = 0, bB = 0, bSat = -1;
        for (let y = 8; y < 19; y++) {
            const i = y * W + x;
            const r = R[i], g = G[i], b = Bl[i];
            const sat = Math.max(r, g, b) - Math.min(r, g, b);
            if (sat > bSat) { bSat = sat; bR = r; bG = g; bB = b; }
        }
        const mx = Math.max(bR, bG, bB);
        if (bSat >= 45 && mx >= 80) {
            let h = mx === bR ? ((bG - bB) / bSat) % 6 : mx === bG ? (bB - bR) / bSat + 2 : (bR - bG) / bSat + 4;
            if (h < 0) h += 6;
            const deg = h * 60;
            bins[Math.min(11, Math.floor(h * 2))]++;
            if (deg >= 85 && deg <= 195) greenCyanCols++;
        }
    }
    let activeBins = 0;
    for (let i = 0; i < 12; i++) if (bins[i] >= 6) activeBins++;
    return {
        isRainbow: activeBins >= 3 && greenCyanCols >= 12,
        activeBins,
        greenCyanCols,
    };
}

export function resolveFabVariant({
    scanRgba,
    scanW = 200,
    scanH = 280,
    candidates = [],
}) {
    if (!candidates.length || !scanRgba) return null;
    const top = candidates[0];
    const surf = toWorkSurface(scanRgba, scanW, scanH);

    const topPitch = fabPitchOfName(fabComparableName(top.name));
    if (topPitch) {
        const topBase = baseCardName(fabComparableName(top.name));
        const pitchPool = candidates.filter((c) => baseCardName(fabComparableName(c.name)) === topBase && fabPitchOfName(fabComparableName(c.name)));
        if (pitchPool.length >= 2) {
            const det = detectFabPitchColor(surf);
            if (det.pitch && det.pitch !== topPitch) {
                const matches = pitchPool.filter((c) => fabPitchOfName(fabComparableName(c.name)) === det.pitch);
                const sameSet = matches.filter((c) => (c.set_name && c.set_name === top.set_name) || (c.abbr && c.abbr === top.abbr));
                const ranked = (sameSet.length ? sameSet : matches).slice();
                ranked.sort((a, b) => setPenalty(a.tuple || ['', a.name, a.num || '', a.abbr || '', a.set_name || '']) - setPenalty(b.tuple || ['', b.name, b.num || '', b.abbr || '', b.set_name || '']));
                const target = ranked[0];
                if (target) {
                    const rb = detectFabTopBarRainbow(surf);
                    const tVars = Array.isArray(target.variants) ? target.variants : [];
                    const rfVars = tVars.filter((v) => String(v.label) === 'Rainbow Foil');
                    const rfOnly = rb.isRainbow && rfVars.length === 1 && tVars.some((v) => String(v.label) === 'Normal') ? rfVars[0] : null;
                    // Pitch detection carries no finish/foil evidence unless top-bar rainbow sheen is explicit.
                    return {
                        game: GAME_KEY,
                        ref: target.ref,
                        variantId: rfOnly ? rfOnly.id : null,
                        printing: rfOnly ? rfOnly.label : null,
                        changedRef: target.ref !== top.ref,
                        reason: rfOnly ? `fab_pitch_${det.pitch}_rainbow` : `fab_pitch_${det.pitch}`,
                        confidence: det.confidence,
                        metrics: det.pips || det.votes,
                    };
                }
            }
        }
    }

    // Same-card Rainbow Foil detection via unmistakable multi-hue green/cyan rainbow sheen on the top pitch bar.
    const vars = Array.isArray(top.variants) ? top.variants : [];
    const rfVar = vars.find((v) => String(v.label) === 'Rainbow Foil');
    const hasNormal = vars.some((v) => String(v.label) === 'Normal');
    if (rfVar && hasNormal && !vars.some((v) => /1st Edition|Unlimited Edition/i.test(String(v.label)))) {
        const rb = detectFabTopBarRainbow(surf);
        if (rb.isRainbow) {
            return {
                game: GAME_KEY,
                ref: top.ref,
                variantId: rfVar.id,
                printing: rfVar.label,
                changedRef: false,
                reason: 'fab_top_bar_rainbow_foil',
                confidence: 0.94,
                metrics: rb,
            };
        }
    }

    return null;
}
