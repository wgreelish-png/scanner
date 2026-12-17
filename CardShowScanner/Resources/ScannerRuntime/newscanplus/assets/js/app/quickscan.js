/**
 * quickscan.js - solo price-check live loop (never locks). The main thread only reads a 320 px frame, runs the
 * motion gate on its 160 px thumbnail, smooths and draws the outline and decides what the info panel shows;
 * detection, hashing and matching run in the backend (scan-backends.js: worker, or main-thread fallback).
 *
 * startQuickScan({video, overlay, backend, pack, onShow, onHide, onHint, onStats, onTentative, retainAcceptedBorder=false,
 *                 verifyLiveCapture=false, reader?, frame?, now?}) -> stop()
 *   onShow(view)  view: {same, ref, siblings, confidence, match_pct, d, accepted, gap, frames, thumb, matches}
 *                 confidence: calibrated P(correct) 0..99 (show this); match_pct/d: raw bh1 distance (diagnostics)
 *                 same=true only refreshes confidence/match_pct/accepted of the card already on the panel
 *                 (ref/siblings unset). A missing or provisional thumbnail may also be replaced.
 *                 a new view (same=false) includes thumb (JPEG of the card, warped upright to the match) and matches
 *                 (up to 5 candidates, same order as a desktop upload)
 *                 accepted=false is a low-confidence guess: render it as a subtle "?" state, never as a result
 *   onHide()      accepted card not confirmed for HOLD_MS, or the guess lost its solid card
 *   onHint(text)  DOM hint ('' when the overlay or panel already says enough)
 *   onStats({kind, tickMs, scanMs, captureMs, frames, stage, tracked, ms})
 *   reader/frame/now: test seams (frame reader, frame scheduler, clock)
 *   verifyLiveCapture: onShow's third argument and onTentative's prepareReview method
 *   verify and crop a review synchronously while its frozen source is still owned here.
 *
 * The backend only ever returns quads that passed geom.gateQuad with edge support >= detect.SOLID (outline and
 * scan alike), and only matches when such a quad exists (scan.solid). Every quad goes through core/quadtrack.js
 * (one-euro smoothing, switch hysteresis, OUTLINE_HOLD_MS hold on misses) before it is drawn.
 *
 * Per video frame: gate.update(thumb).
 *   moving   -> fusion marked dirty, scan view dropped, a shown guess is hidden, outline requested
 *               (backend.quadEveryMs)
 *   stable   -> scan (one request in flight, scan or outline); the first scan after movement sends reset:true
 *   settling -> keeps scanning only while a solid scan quad is on screen, else outline requests
 *   While the scene is still, the last solid scan quad keeps feeding the tracker (the motion gate vouches that
 *   it has not moved). scan results: no solid card -> NO_CARD_MS backoff; not accepted -> next frame at once
 *   (worker fuses up to 3); accepted -> rescan every ACCEPTED_REPEAT_MS. Results of scans that overlapped
 *   movement are dropped.
 * App adaptation (opt-in): a recently accepted card border can be retried for up to 650 ms after brief motion.
 * Only geometry crosses that reset. During retry its outline is searching, not matched; a fresh accepted scan
 * is required before green returns. Expiry, incompatible pose, no-card scan or stopping releases the border.
 * Panel: an accepted card replaces anything not the same art and is held HOLD_MS after its last confirmation.
 * A non-accepted guess shows only while nothing accepted is held, after GUESS_CONFIRM consecutive scans agree on
 * its art, and only while a solid card is in view: hidden at once on movement or on a no-card scan, and after
 * GUESS_HOLD_MS without confirmation.
 */
import { createMotionGate, thumbFromImageData } from '../core/motion.js';
import { STATES } from '../core/overlay.js';
import { createQuadTracker } from '../core/quadtrack.js';
import { createCardWatcher, lumaFromImageData, WATCH_SIZE } from '../core/card-watch.js';
import { createFrameReader } from './video-frames.js';
import { rankTies, setPenalty } from '../core/setrank.js';
import { candidatesFrom, resolveScanCands, applyResolvedToView } from './desk-results.js';
import { quadJpeg, quadWarpRgba } from './desk-images.js';
import { clockwise, polyArea, quadAspect } from '../core/geom.js';

const SMALL = 320;
const THUMB = 160;
const SNAP_MAX = 2048;
const NO_CARD_MS = 450;
const ACCEPTED_REPEAT_MS = 400;
const HOLD_MS = 2500;
const GUESS_HOLD_MS = 1200;
const GUESS_CONFIRM = 2;
const OUTLINE_HOLD_MS = 300;
const SCAN_FRESH_MS = 1500;
const ACCEPTED_BORDER_MS = 650;
const MAX_CAPTURE_AGE_MS = 750;
const CAPTURE_RETRY_MS = 180;
const MAX_CROP_RETRIES = 3;
const SHARP_MIN = 165;
const SHARP_PLATEAU_MIN = 115;
const GATE = { stableMs: 160, lowDiff: 4, highDiff: 9 };
const HINTS = { tilt: 'Tilt the card - glare', retry: 'Hold steady' };

// App diagnostic only: sample the already-read small frame on demand. This is
// whole-frame luma, not the detector's card-interior contrast. No pixels change.
function frameQuality(image) {
    const { data, width, height } = image || {};
    if (!Number.isInteger(width) || !Number.isInteger(height) || width < 1 || height < 1 || !data || data.length < width * height * 4) return {};
    const sx = Math.max(1, Math.floor(width / 32)), sy = Math.max(1, Math.floor(height / 32));
    let sum = 0, square = 0, count = 0;
    for (let y = 0; y < height; y += sy) {
        for (let x = 0; x < width; x += sx) {
            const i = (y * width + x) * 4;
            const luma = 0.299 * data[i] + 0.587 * data[i + 1] + 0.114 * data[i + 2];
            sum += luma; square += luma * luma; count++;
        }
    }
    const meanLuma = sum / count;
    return { meanLuma, lumaStd: Math.sqrt(Math.max(0, square / count - meanLuma * meanLuma)) };
}

function defaultFrame(video, fn) {
    if (typeof video.requestVideoFrameCallback === 'function') {
        const id = video.requestVideoFrameCallback(fn);
        return () => video.cancelVideoFrameCallback(id);
    }
    const id = requestAnimationFrame(fn);
    return () => cancelAnimationFrame(id);
}

/** SSOT still-frame snapshot helper shared by quickscan.js and mobile-instant.js. */
export function createStillCapturer(maxLong = SNAP_MAX, strict = false) {
    let snapCanvas = null;
    let snapCtx = null;
    return {
        capture(src) {
            const fallback = strict ? null : src;
            if (typeof document === 'undefined' || !src) return fallback;
            const vw = src.videoWidth ?? src.width;
            const vh = src.videoHeight ?? src.height;
            if (!vw || !vh || (src.readyState ?? 4) < 2) return fallback;
            const s = Math.min(1, maxLong / Math.max(vw, vh));
            const dw = Math.max(1, Math.round(vw * s));
            const dh = Math.max(1, Math.round(vh * s));
            try {
                if (!snapCanvas) snapCanvas = document.createElement('canvas');
                if (snapCanvas.width !== dw || snapCanvas.height !== dh) {
                    snapCanvas.width = dw;
                    snapCanvas.height = dh;
                }
                if (!snapCtx) snapCtx = snapCanvas.getContext('2d');
                if (!snapCtx || typeof snapCtx.drawImage !== 'function') return fallback;
                snapCtx.imageSmoothingEnabled = true;
                if ('imageSmoothingQuality' in snapCtx) snapCtx.imageSmoothingQuality = 'high';
                snapCtx.drawImage(src, 0, 0, vw, vh, 0, 0, dw, dh);
                snapCanvas.videoWidth = dw;
                snapCanvas.videoHeight = dh;
                snapCanvas.readyState = 4;
                return snapCanvas;
            } catch {
                return fallback;
            }
        },
        dispose() {
            if (snapCanvas) {
                snapCanvas.width = 0;
                snapCanvas.height = 0;
                snapCanvas.videoWidth = 0;
                snapCanvas.videoHeight = 0;
                snapCanvas.readyState = 0;
                snapCanvas = null;
                snapCtx = null;
            }
        },
    };
}

// Sample the interior of the rectified card, excluding borders and backdrop.
// Null means a clipped corner, transparent edge or unreadable snapshot.
function rectifiedSharpness(source, quad, frameW, frameH) {
    const pixels = quadWarpRgba(source, quad, frameW, frameH);
    if (!pixels) return null;
    const { data, width: w, height: h } = pixels;
    if (w < 8 || h < 8 || data.length < w * h * 4) return null;
    for (let x = 0; x < w; x += 2) {
        if (data[x * 4 + 3] < 200 || data[((h - 1) * w + x) * 4 + 3] < 200) return null;
    }
    for (let y = 0; y < h; y += 2) {
        if (data[y * w * 4 + 3] < 200 || data[(y * w + w - 1) * 4 + 3] < 200) return null;
    }
    const value = i => (data[i] * 77 + data[i + 1] * 150 + data[i + 2] * 29) / 256;
    let sum = 0, squares = 0, count = 0;
    for (let y = Math.ceil(h * 0.12); y < Math.floor(h * 0.88); y += 2) {
        for (let x = Math.ceil(w * 0.12); x < Math.floor(w * 0.88); x += 2) {
            const i = (y * w + x) * 4;
            const lap = 4 * value(i) - value(i - 4) - value(i + 4) - value(i - w * 4) - value(i + w * 4);
            sum += lap; squares += lap * lap; count++;
        }
    }
    return count ? Math.max(0, squares / count - (sum / count) ** 2) : null;
}

/**
 * SSOT view builder shared by quickscan.js and mobile-instant.js.
 * Printings the hash cannot separate are ordered by core/setrank.js (regular sets before promos / misc /
 * reprint lists); a 'likely' printing rank keeps its winner first.
 */
export function buildQuickView(pack, r, frames, same, thumb) {
    const base = { confidence: r.confidence ?? r.best.confidence, match_pct: r.best.match_pct, d: r.best.d, accepted: r.accepted, gap: r.gap, frames };
    if (same) return { ...base, same: true, ...(thumb ? { thumb } : {}) };
    const p = r.best.printing;
    const pool = [...new Set([r.best.i, ...(p?.cands || []), ...r.best.siblings])];
    const ranked = p?.state === 'likely' ? [r.best.i, ...rankTies(pack, pool.slice(1))] : rankTies(pack, pool);
    const topD = new Map((r.top || []).map((t) => [t.i, t.d]));
    const winnerD = topD.get(ranked[0]);
    const pinHash = p?.state !== 'likely'
        && setPenalty(pack.refs[r.best.i]) === 0
        && ranked[0] !== r.best.i
        && ranked.includes(r.best.i)
        && winnerD != null
        && winnerD - r.best.d > 0.35;
    const order = pinHash ? [r.best.i, ...ranked.filter((j) => j !== r.best.i)] : ranked;
    const printing = p ? { state: p.state, margin: p.margin, cands: order.filter((j) => (p.cands || []).includes(j)).map((j) => pack.refs[j]) } : null;
    const cands = candidatesFrom(pack, r, 5);
    const matches = cands.slice(0, 5).map((c) => ({
        ref: c.ref,
        confidence: Math.max(0, Math.min(100, Math.round(Number(c.confidence) || 0))),
        d: Number.isFinite(c.d) ? Math.round(c.d * 1000) / 1000 : null,
    }));
    return { ...base, same: false, ref: pack.refs[order[0]], siblings: order.slice(1).map((j) => pack.refs[j]), printing, thumb: thumb || '', matches, cands };
}

export function startQuickScan({
    video, overlay, backend, pack, onShow, onHide, onHint, onStats, onTentative, fetchDetails = null, resolveCandidates = true,
    retainAcceptedBorder = false, shouldRetainFrame, hidePrice = false, getFrameSource = null, verifyLiveCapture = false,
    reader = createFrameReader(), frame = defaultFrame, now = () => performance.now(),
    verificationReader = verifyLiveCapture ? createFrameReader() : null,
}) {
    const gate = createMotionGate(GATE);
    const tracker = createQuadTracker({ holdMs: OUTLINE_HOLD_MS });
    const still = createStillCapturer(SNAP_MAX, verifyLiveCapture);
    const cardWatcher = verifyLiveCapture ? createCardWatcher() : null;
    let running = true;
    let cancel = null;
    let inFlight = false;
    let dirty = true;
    let nextScanAt = 0;
    let lastOutlineAt = -Infinity;
    let scanView = null;
    let shown = null;
    let pending = null;
    let drawKey = '';
    let hintText = null;
    let tickMs = 0;
    let acceptedPose = null;
    let retryBorder = false;
    let captureHint = '';
    let cropRetries = 0;
    let captureRetry = null;
    let captureCandidate = null;
    let sharpnessSamples = [];

    backend.reset();

    const sameArt = (a, b) => a === b || (pack.cl[a] >= 0 && pack.cl[a] === pack.cl[b]);

    function clearAcceptedPose() { acceptedPose = null; retryBorder = false; }

    // The accepted timestamp belongs to a real scan, never a paint/outline update.
    function recentAccepted(t) {
        if (!retainAcceptedBorder || !acceptedPose) return false;
        const age = t - acceptedPose.at;
        if (age < 0 || age > ACCEPTED_BORDER_MS ||
            (acceptedPose.videoW && video.videoWidth !== acceptedPose.videoW) ||
            (acceptedPose.videoH && video.videoHeight !== acceptedPose.videoH)) {
            clearAcceptedPose(); return false;
        }
        return true;
    }

    function compatibleOutline(q, w, h) {
        const p = acceptedPose;
        if (!p || !q || !(w > 0 && h > 0) || Math.abs(w / h - p.w / p.h) > 0.01) return false;
        const a = clockwise(p.quad).map(([x, y]) => [x / p.w, y / p.h]);
        const b = clockwise(q).map(([x, y]) => [x / w, y / h]);
        let aligned = b, error = Infinity;
        for (let k = 0; k < 4; k++) {
            const shifted = b.map((_, i) => b[(i + k) % 4]);
            const e = shifted.reduce((sum, c, i) => sum + Math.hypot(c[0] - a[i][0], c[1] - a[i][1]), 0);
            if (e < error) { error = e; aligned = shifted; }
        }
        const centre = points => points.reduce((c, v) => [c[0] + v[0] / 4, c[1] + v[1] / 4], [0, 0]);
        const ac = centre(a), bc = centre(aligned), diagonal = Math.hypot(a[2][0] - a[0][0], a[2][1] - a[0][1]);
        if (!(diagonal > 0) || Math.hypot(ac[0] - bc[0], ac[1] - bc[1]) / diagonal > 0.06) return false;
        const av = [a[1][0] - a[0][0], a[1][1] - a[0][1]], bv = [aligned[1][0] - aligned[0][0], aligned[1][1] - aligned[0][1]];
        const cosine = (av[0] * bv[0] + av[1] * bv[1]) / (Math.hypot(...av) * Math.hypot(...bv));
        if (!Number.isFinite(cosine) || cosine < Math.cos(12 * Math.PI / 180)) return false;
        const drift = Math.max(...aligned.map((c, i) => Math.hypot(c[0] - a[i][0], c[1] - a[i][1]))) / diagonal;
        if (drift <= 0.04) return true;
        // A nearby, enclosing holder can look like a modest pose change to the
        // generic overlay tracker. Ignore that replacement only for this retry.
        const ratio = polyArea(aligned) / polyArea(a);
        const encloses = a.every(point => aligned.every((v, i) => {
            const next = aligned[(i + 1) % 4];
            return (next[0] - v[0]) * (point[1] - v[1]) - (next[1] - v[1]) * (point[0] - v[0]) >= -0.005 * diagonal * diagonal;
        }));
        return ratio >= 1.03 && ratio <= 1.8 && Math.abs(quadAspect(aligned) - quadAspect(a)) <= 0.1 && encloses;
    }

    function hide() {
        shown = null;
        onHide?.();
    }

    function resetCaptureCheck() {
        captureHint = '';
        cropRetries = 0;
        captureRetry = null;
        captureCandidate = null;
        sharpnessSamples = [];
    }

    function reviewLater(hint, retry = 'fresh') {
        captureHint = hint;
        captureRetry = retry;
        nextScanAt = now() + (cropRetries < MAX_CROP_RETRIES ? CAPTURE_RETRY_MS : NO_CARD_MS);
        return null;
    }

    function prepareCapture(source, scan, capturedAt) {
        const { result, quad, w, h, frames } = scan;
        // Fused matching may return an older frame's coordinates. Verify a new
        // single-frame result before using its geometry to crop either image.
        if (frames !== 1) return reviewLater('Hold steady', 'crop');
        if (!(w > 0 && h > 0) || quad?.length !== 4 || !quad.every(([x, y]) =>
            Number.isFinite(x) && Number.isFinite(y) && x >= 0 && y >= 0 && x <= w && y <= h)) {
            return reviewLater('Center the full card in the frame', 'crop');
        }
        const lumaVariance = rectifiedSharpness(source, quad, w, h);
        if (lumaVariance === null) return reviewLater('Center the full card in the frame', 'crop');
        sharpnessSamples.push(lumaVariance);
        if (sharpnessSamples.length > 3) sharpnessSamples.shift();
        const max = Math.max(...sharpnessSamples), min = Math.min(...sharpnessSamples);
        const detailPlateau = result.accepted && result.best.d <= 8 && result.gap >= 2.5 &&
            sharpnessSamples.length === 3 && min >= SHARP_PLATEAU_MIN && max - min <= Math.max(18, max * 0.15);
        if (lumaVariance < SHARP_MIN && !detailPlateau) return reviewLater('Hold steady while the camera focuses');
        const thumb = quadJpeg(source, quad, w, h);
        if (!thumb) return reviewLater('Hold steady while the camera focuses');
        // Read the preview after the warp and encode. A blocked main thread
        // does not receive video callbacks while either operation is running.
        let proof = false;
        try {
            const captured = verificationReader.read(source, WATCH_SIZE);
            const live = verificationReader.read(getFrameSource?.() || video, WATCH_SIZE);
            if (captured && live && captured.width === live.width && captured.height === live.height &&
                captured.width >= 8 && captured.height >= 8) {
                cardWatcher.update(live, now());
                proof = cardWatcher.validate(lumaFromImageData(captured), quad, w, h) === 'ok';
            }
        } catch { /* A failed read is no evidence of freshness. */ }
        if (!proof || now() - capturedAt > MAX_CAPTURE_AGE_MS) {
            sharpnessSamples = [];
            hide();
            return reviewLater('Hold steady');
        }
        captureHint = '';
        return { thumb, reviewFrame: { source, quad, w, h } };
    }

    function tick() {
        if (!running) return;
        cancel = frame(video, tick);
        const t = now();
        const small = reader.read(video, SMALL);
        if (!small) return;
        const m = gate.update(thumbFromImageData(small, THUMB), undefined, t);
        if (m.state === 'moving') {
            const wasDirty = dirty;
            retryBorder = recentAccepted(t);
            dirty = true;
            scanView = null;
            pending = null;
            if (verifyLiveCapture) resetCaptureCheck();
            if ((shown && !shown.accepted) || (verifyLiveCapture && !wasDirty)) hide();
        }
        if (scanView && t - scanView.at > SCAN_FRESH_MS) scanView = null;
        if (scanView) tracker.update(scanView.quad, t, scanView.w, scanView.h);
        if (!inFlight) {
            if (m.state === 'stable' || (m.state === 'settling' && !dirty && scanView)) {
                if (t >= nextScanAt) requestScan(small);
                else if (!scanView && t - lastOutlineAt >= backend.quadEveryMs) requestOutline(small, t);
            } else if (t - lastOutlineAt >= backend.quadEveryMs) {
                requestOutline(small, t);
            }
        }
        if (shown && t - shown.at > (shown.accepted ? HOLD_MS : GUESS_HOLD_MS)) hide();
        draw(t, m.state);
        tickMs = tickMs * 0.9 + (now() - t) * 0.1;
    }

    async function requestOutline(small, t) {
        inFlight = true;
        lastOutlineAt = t;
        try {
            const r = await backend.quad(small);
            if (running && r?.quad) {
                if (retryBorder && recentAccepted(now())) {
                    if (compatibleOutline(r.quad, r.w, r.h)) return;
                    clearAcceptedPose(); tracker.reset();
                }
                tracker.update(r.quad, now(), r.w, r.h);
            }
        } finally {
            inFlight = false;
        }
    }

    async function requestScan(small) {
        inFlight = true;
        const retry = captureRetry;
        captureRetry = null;
        const bestCrop = retry === 'crop' && cropRetries < MAX_CROP_RETRIES;
        if (retry && cropRetries < MAX_CROP_RETRIES) cropRetries++;
        const motionReset = dirty;
        const reset = motionReset || !!retry;
        const keepBorder = motionReset && retryBorder && recentAccepted(now());
        dirty = false;
        let s = null, scanSrc, rawSrc, capturedAt;
        try {
            rawSrc = getFrameSource?.() || video;
            capturedAt = now();
            scanSrc = still.capture(rawSrc);
            if (scanSrc) {
                const retainFrame = !verifyLiveCapture && shouldRetainFrame?.() === true;
                s = await backend.scan(scanSrc, { reset, retainAcceptedBorder: keepBorder,
                    ...(retainFrame ? { retainFrame } : {}), ...(bestCrop ? { bestCrop } : {}) });
            }
        } finally {
            inFlight = false;
        }
        if (!running) return;
        const t = now();
        if (!s) {
            onTentative?.(null);
            if (verifyLiveCapture && shown) hide();
            nextScanAt = t + NO_CARD_MS;
            return;
        }
        const captureAge = t - capturedAt;
        const evidenceCurrent = !dirty && (!verifyLiveCapture || (captureAge >= 0 && captureAge <= MAX_CAPTURE_AGE_MS));
        onStats?.({ kind: backend.kind, tickMs, scanMs: s.ms.total, captureMs: s.ms.capture || 0, frames: s.frames, stage: s.stage || '', tracked: !!s.tracked, ms: s.ms,
            diagnostics: s.diagnostics, frameQuality: () => frameQuality(small),
            ...(verifyLiveCapture && !evidenceCurrent ? { evidenceCurrent: false } : {}) });
        if (!running) return;
        if (!evidenceCurrent) {
            onTentative?.(null);
            if (verifyLiveCapture) { hide(); reviewLater('Hold steady'); }
            return;
        }
        if (!s.result || s.solid === false || !s.quad) {
            onTentative?.(null);
            clearAcceptedPose();
            scanView = null;
            pending = null;
            if (verifyLiveCapture) resetCaptureCheck();
            if (shown && (verifyLiveCapture || !shown.accepted)) hide();
            nextScanAt = t + NO_CARD_MS;
            return;
        }
        const r = s.result;
        if (verifyLiveCapture) {
            const pair = r.top?.slice(0, 2).map(candidate => candidate.i).sort((a, b) => a - b).join(',');
            const key = pair || String(r.best.i);
            if (captureCandidate !== key) {
                captureCandidate = key;
                sharpnessSamples = [];
                captureHint = '';
            }
        }
        retryBorder = false;
        if (retainAcceptedBorder && r.accepted) {
            acceptedPose = { quad: s.quad.map(p => p.slice()), w: s.w, h: s.h, at: t, i: r.best.i,
                videoW: video.videoWidth || 0, videoH: video.videoHeight || 0 };
        } else clearAcceptedPose();
        scanView = { quad: s.quad, w: s.w, h: s.h, accepted: r.accepted, hint: r.hint, i: r.best.i, at: t };
        tracker.update(s.quad, t, s.w, s.h);
        nextScanAt = t + (r.accepted ? ACCEPTED_REPEAT_MS : 0);
        // App review can follow a near tie before the panel's consecutive-lead gate.
        // Build a view and crop only for a settling frame, while its source is still owned here.
        const thumbSource = scanSrc === rawSrc ? s.frameSource : scanSrc;
        const reviewFrame = !verifyLiveCapture && s.frameSource
            ? { source: s.frameSource, quad: s.quad, w: s.w, h: s.h } : undefined;
        let sameFrame = true, prepared;
        const prepareReview = verifyLiveCapture ? () => {
            if (!sameFrame || !running || dirty) return null;
            if (prepared === undefined) prepared = prepareCapture(scanSrc, s, capturedAt);
            return prepared;
        } : undefined;
        try {
            if (onTentative) {
                if (r.accepted || s.solid !== true) onTentative(null);
                else onTentative(r, { reset: motionReset, reviewFrame, prepareReview,
                    makeView: () => buildQuickView(pack, r, s.frames, false, ''),
                    makeThumb: () => !verifyLiveCapture && thumbSource ? quadJpeg(thumbSource, s.quad, s.w, s.h) : '',
                });
                if (!running) return;
            }
            const held = shown && sameArt(shown.i, r.best.i) ? shown : null;
            // Legacy views receive their picture immediately. The app path
            // rectifies and encodes only once its separate review gate is met.
            const wantThumb = !verifyLiveCapture && (showsNew(r)
                || (r.accepted && held && (!held.accepted || held.thumbFromGuess))
                || (!r.accepted && held && !held.accepted)
                || (held && !held.thumb && !held.pendingView?.thumb));
            const thumb = wantThumb && thumbSource ? quadJpeg(thumbSource, s.quad, s.w, s.h) : '';
            decide(r, s.frames, t, thumb, reviewFrame, prepareReview);
        } finally {
            sameFrame = false;
        }
    }

    // True when decide() will open a new card, not refresh one already on the panel.
    function showsNew(r) {
        const i = r.best.i;
        const same = !!shown && sameArt(shown.i, i);
        if (r.accepted) return !(same && shown.accepted);
        if (same || shown?.accepted) return false;
        const n = (pending && sameArt(pending.i, i) ? pending.n : 0) + 1;
        return n >= GUESS_CONFIRM;
    }

    function emitSame(v, reviewFrame, prepareReview) {
        if (v.thumb) {
            shown.thumb = v.thumb;
            if (v.accepted) shown.thumbFromGuess = false;
        }
        if (shown?.resolving && shown.pendingView) {
            Object.assign(shown.pendingView, {
                confidence: v.confidence,
                match_pct: v.match_pct,
                d: v.d,
                accepted: v.accepted,
                gap: v.gap,
                frames: v.frames,
                ...(v.thumb ? { thumb: v.thumb } : {}),
            });
            return;
        }
        onShow?.(v, reviewFrame, prepareReview);
    }

    function emitNew(r, frames, thumb, slot, reviewFrame, prepareReview) {
        if (thumb) slot.thumb = thumb;
        const v = buildQuickView(pack, r, frames, false, thumb);
        // App adaptation: local hash candidates are enough for manual confirmation.
        // Bypass image/CDN-assisted reranking when recognition must stay on-device.
        if (!resolveCandidates || (!thumb && !fetchDetails)) {
            onShow?.(v, reviewFrame, prepareReview);
            return;
        }
        slot.resolving = true;
        slot.pendingView = v;
        const probe = {
            cands: v.cands || [],
            details: {},
            shot: thumb || '',
            photo: thumb || '',
            full: false,
            source: 'phone',
            query: r.query || null,
            d: v.d ?? null,
            accepted: !!v.accepted,
            gap: v.gap ?? null,
        };
        resolveScanCands(probe, { pack, fetchDetails, maxCands: 5 }).then(() => {
            if (!running || shown !== slot) return;
            applyResolvedToView(v, probe.cands);
            const winIdx = pack?.refs ? pack.refs.findIndex((tuple) => tuple[0] === v.ref?.[0]) : -1;
            if (winIdx >= 0) {
                slot.i = winIdx;
                if (scanView && sameArt(scanView.i, winIdx)) scanView.i = winIdx;
            }
            slot.resolving = false;
            slot.pendingView = null;
            onShow?.(v);
        }).catch(() => {
            if (!running || shown !== slot) return;
            slot.resolving = false;
            slot.pendingView = null;
            onShow?.(v);
        });
    }

    function decide(r, frames, t, thumb, reviewFrame, prepareReview) {
        const i = r.best.i;
        const same = !!shown && sameArt(shown.i, i);
        if (r.accepted) {
            pending = null;
            if (same && shown.accepted) {
                shown.at = t;
                emitSame(buildQuickView(pack, r, frames, true, thumb), reviewFrame, prepareReview);
            } else {
                const priorGuessThumb = same ? shown.thumb : '';
                shown = { i, accepted: true, at: t, thumbFromGuess: !thumb && !!priorGuessThumb };
                emitNew(r, frames, thumb || priorGuessThumb, shown, reviewFrame, prepareReview);
            }
            return;
        }
        if (same) {
            shown.at = t;
            if (!shown.accepted) emitSame(buildQuickView(pack, r, frames, true, thumb), reviewFrame, prepareReview);
            return;
        }
        if (shown?.accepted) return;
        pending = pending && sameArt(pending.i, i) ? { i, n: pending.n + 1 } : { i, n: 1 };
        if (pending.n < GUESS_CONFIRM) return;
        pending = null;
        shown = { i, accepted: false, at: t, thumbFromGuess: !!thumb };
        emitNew(r, frames, thumb, shown, reviewFrame, prepareReview);
    }

    // compact on-card chip: the info panel carries number, set, printings and confidence
    function label(i) {
        const [, name, , , , , , variants] = pack.refs[i];
        if (hidePrice) return { name };
        const primary = variants.find((v) => v.primary) || variants[0];
        return { name, price: primary?.nm };
    }

    function draw(t, motion) {
        // A retained outline is deliberately searching/white. Only the fresh
        // accepted scan below can make it green again.
        const heldPose = retryBorder && recentAccepted(t) ? acceptedPose : null;
        const tq = heldPose || tracker.current(t);
        let opts = null;
        let hint = captureHint || 'hold a card in frame';
        if (tq) {
            opts = { quad: tq.quad, state: STATES.SEARCHING };
            hint = captureHint;
            if (!captureHint && !heldPose && scanView && motion !== 'moving') {
                if (scanView.accepted && shown?.accepted && !shown.resolving && sameArt(shown.i, scanView.i)) {
                    opts = { quad: tq.quad, state: STATES.MATCHED, label: label(shown.i) };
                } else if (!scanView.accepted && !shown?.resolving) {
                    const text = HINTS[scanView.hint] || HINTS.retry;
                    const guess = !!shown && !shown.accepted && sameArt(shown.i, scanView.i);
                    opts = { quad: tq.quad, state: STATES.LOW, hint: text, badge: guess ? '?' : '' };
                    hint = shown ? text : '';
                }
            }
        }
        if (hint !== hintText) {
            hintText = hint;
            onHint?.(hint);
        }
        const key = opts ? `${tq.w}x${tq.h}|${opts.state}|${opts.hint || ''}|${opts.badge || ''}|${opts.label?.name || ''}|${opts.quad.flat().map(Math.round).join(',')}` : '';
        if (key === drawKey) return;
        drawKey = key;
        if (!opts) {
            overlay.clear();
            return;
        }
        overlay.setSource(tq.w, tq.h);
        overlay.draw(opts);
    }

    cancel = frame(video, tick);

    return () => {
        running = false;
        clearAcceptedPose();
        cancel?.();
        still.dispose();
        overlay.clear();
    };
}
