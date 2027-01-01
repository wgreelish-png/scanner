/* App-owned adapter for the user-authorized TCGTracking module integration.
 * Uses module exports observed in the supplied source; no DOM scraping or endpoint reimplementation.
 * Loaded from bundled resources on the app's stable loopback origin.
 */
(() => {
  const referencePattern = /^(?:p|t|ts|u):\d{1,12}$/;
  const text = value => typeof value === 'string' ? value.slice(0, 1000) : '';
  const confidence = value => typeof value === 'number' && Number.isFinite(value) ? Math.max(0, Math.min(100, value)) : 0;
  const price = value => typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : null;
  const sku = value => (typeof value === 'number' && Number.isSafeInteger(value) && value > 0) || (typeof value === 'string' && /^\d{1,20}$/.test(value)) ? String(value) : null;
  const httpsImage = value => {
    if (typeof value !== 'string' || !value.trim()) return null;
    try {
      const url = new URL(value, 'https://tcgtracking.com');
      return url.protocol === 'https:' && url.hostname && !url.username && !url.password ? url.href : null;
    }
    catch { return null; }
  };
  function candidateFromTuple(tuple, score, printingState) {
    if (!Array.isArray(tuple) || !referencePattern.test(tuple[0])) return null;
    const variants = (Array.isArray(tuple[7]) ? tuple[7] : []).slice(0, 30).map(v => ({
      label: text(v?.label) || 'Default', skuID: sku(v?.id), marketPrice: price(v?.nm), primary: v?.primary === true
    }));
    const primary = variants.find(v => v.primary) || variants[0] || { label: 'Default', skuID: null, marketPrice: null };
    // The bundled catalog defines a generated CDN rendition only for p: references.
    const imageURL = httpsImage(tuple[6]) ?? (/^p:/.test(tuple[0]) ? `https://cdn.tcgtracking.com/product/${tuple[0].slice(2)}_200w.jpg` : null);
    return {
      ref: tuple[0], name: text(tuple[1]) || tuple[0], number: text(tuple[2]), set: text(tuple[4]) || text(tuple[3]),
      imageURL,
      confidence: confidence(score), printing: primary.label, skuID: primary.skuID,
      marketPrice: primary.marketPrice, printings: variants,
      requiresPrintingSelection: printingState === 'ambiguous'
    };
  }
  function normalizeView(view) {
    if (view?.same === true) return { kind: 'scan', same: true, accepted: view.accepted === true, confidence: confidence(view.confidence) };
    const rows = [];
    const seen = new Set();
    const add = (tuple, score, state) => {
      const candidate = candidateFromTuple(tuple, score, state);
      if (!candidate || seen.has(candidate.ref) || rows.length >= 5) return;
      seen.add(candidate.ref); rows.push(candidate);
    };
    // Winner first; preserve resolved candidates and their complete tuples.
    add(view?.ref, view?.confidence, view?.printing?.state);
    for (const c of view?.cands || []) add(c.tuple, c.confidence, c.printingState);
    // Older views can carry complete sibling tuples instead of resolved cands.
    for (const tuple of view?.siblings || []) add(tuple, 0, 'ambiguous');
    return { kind: 'scan', same: false, accepted: view?.accepted === true, confidence: confidence(view?.confidence), candidates: rows };
  }
  // Crop the holder around the card’s upper-right corner. The card quad is
  // ordered TL/TR/BR/BL in recognition pixels, which may be downsampled.
  function priceTagImage({ source, quad, w, h } = {}) {
    const width = source?.width, height = source?.height;
    if (![width, height, w, h].every(v => Number.isFinite(v) && v > 0) ||
        quad?.length !== 4 || !quad.every(p => p?.length === 2 && p.every(Number.isFinite))) return null;
    const points = [[0.42, -0.16], [1.18, -0.16], [1.18, 0.26], [0.42, 0.26]].map(([u, v]) =>
      [0, 1].map(i => (1 - v) * ((1 - u) * quad[0][i] + u * quad[1][i]) +
        v * ((1 - u) * quad[3][i] + u * quad[2][i])));
    const x = Math.max(0, Math.floor(Math.min(...points.map(p => p[0])) * width / w));
    const y = Math.max(0, Math.floor(Math.min(...points.map(p => p[1])) * height / h));
    const sw = Math.min(width, Math.ceil(Math.max(...points.map(p => p[0])) * width / w)) - x;
    const sh = Math.min(height, Math.ceil(Math.max(...points.map(p => p[1])) * height / h)) - y;
    if (sw < 32 || sh < 32) return null;
    const canvas = document.createElement('canvas');
    try {
      const scale = Math.min(1, 768 / Math.max(sw, sh));
      canvas.width = Math.round(sw * scale); canvas.height = Math.round(sh * scale);
      const context = canvas.getContext('2d', { alpha: false });
      if (!context) return null;
      context.drawImage(source, x, y, sw, sh, 0, 0, canvas.width, canvas.height);
      const encoded = canvas.toDataURL('image/jpeg', 0.88), prefix = 'data:image/jpeg;base64,';
      return encoded.startsWith(prefix) && encoded.length <= 170_000 + prefix.length ? encoded.slice(prefix.length) : null;
    } catch (_) { return null; }
    finally { canvas.width = canvas.height = 1; canvas.remove(); }
  }

  // Diagnostic metadata is a separate scalar-only channel. Never forward an
  // arbitrary backend object, image, card tuple or free-form error text.
  function scanMetadata(value) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
    const fields = {};
    for (const key of ['solid', 'tracked', 'borderRetry', 'borderRetained']) if (typeof value[key] === 'boolean') fields[key] = value[key];
    for (const [key, allowed] of [['scanStage', ['none', 'one', 'quick', 'full']], ['quadSource', ['none', 'detected', 'selected']]]) {
      if (allowed.includes(value[key])) fields[key] = value[key];
    }
    for (const key of ['rawQuads', 'rejectedQuads', 'candidateQuads', 'selectedBase']) {
      if (Number.isInteger(value[key]) && value[key] >= 0 && value[key] <= 1_000_000) fields[key] = value[key];
    }
    for (const [key, maximum] of [['quadAspect', 1], ['quadArea', 1], ['quadSupport', 1], ['meanLuma', 255], ['lumaStd', 128], ['matchDistance', 100], ['matchGap', 100]]) {
      const n = value[key];
      if (typeof n === 'number' && Number.isFinite(n) && n >= 0 && n <= maximum) fields[key] = Math.round(n * 1000) / 1000;
    }
    return fields;
  }
  function scanStats(stats) {
    if (!stats || typeof stats !== 'object' || Array.isArray(stats)) return {};
    const fields = scanMetadata(stats.diagnostics);
    if (['worker', 'main'].includes(stats.kind)) fields.backend = stats.kind;
    if (['', 'one', 'quick', 'full'].includes(stats.stage)) fields.scanStage = stats.stage || 'none';
    if (typeof stats.tracked === 'boolean') fields.tracked = stats.tracked;
    for (const [key, input, maximum] of [['scanMS', 'scanMs', 86400000], ['captureMS', 'captureMs', 86400000], ['frames', 'frames', 1_000_000]]) {
      const n = stats[input];
      if (typeof n === 'number' && Number.isFinite(n) && n >= 0 && n <= maximum && (key !== 'frames' || Number.isInteger(n))) fields[key] = n;
    }
    return fields;
  }
  let dispose = () => {};
  let resetRecognition = () => {};
  let releaseReview = () => {};
  let resumeAfterManualSearchPrompt = () => {};
  let comparePossibleMatches = () => false;
  let comparisonSequence = 0;
  let suspendForManualSearch = () => false;
  let resumeAfterManualSearch = () => false;
  let refreshDatabase = () => {};
  let markScanIssue = () => false;
  let setSteadyCardBorder = () => {};
  let setResourceMode = () => false;
  let setDeliveryDiagnostics = () => false;
  let setPriceTagCapture = () => false;
  let setCaptureMode = () => false;
  let selectCamera = () => false;
  let refocusCamera = () => false;
  let capturePhoto = async () => false;
  let prepareHostedPhoto = () => false;
  let retakePhoto = async () => false;
  let holdPhotoReview = () => false;
  let captureTextImage = async () => null;
  let finishTextRecognition = () => false;
  async function install(config) {
    dispose();
    globalThis.CardShowNativeCache = typeof config.cacheToken === 'string' && config.cacheToken.length >= 32 ? { token: config.cacheToken } : null;
    let pending = null;
    let heldRef = null, removalRef = null, removalAbsentSince = null;
    let ambiguousRefs = null;
    let steadyCardBorder = config.steadyCardBorder === true;
    let manualAttempt = null, manualPromptPending = false;
    let comparison = null, comparisonTimer = null;
    const comparisonLifetime = 15000;
    let manualSearchSuspended = config.manualSearchSuspended === true;
    let captureMode = config.captureMode === 'photo' ? 'photo' : 'live';
    let priceTagCaptureEnabled = config.priceTagCaptureEnabled === true;
    setPriceTagCapture = (enabled, expectedNonce) => {
      if (!running || expectedNonce !== config.nonce || typeof enabled !== 'boolean') return false;
      priceTagCaptureEnabled = enabled;
      if (enabled) photoStill = null;
      if (!enabled && comparison) delete comparison.result.priceTagImageBase64;
      return true;
    };
    let photoRestState = ['ready', 'noMatch', 'failed'].includes(config.photoReviewState) ? config.photoReviewState : 'failed';
    let photoFramingRequested = captureMode === 'photo' && !['ready', 'noMatch', 'failed'].includes(config.photoReviewState);
    let photoGeneration = 0, photoOperation = null, photoState = 'off', imageCandidates = null, photoStill = null;
    let cameraGeneration = 0, cameraModules = null;
    // Native identifies the physical autofocus rear camera in the device's own
    // language. Device IDs are WebKit-origin scoped and stay in this install.
    let cameraFacing = config.cameraFacing === 'user' ? 'user' : 'environment';
    let explicitCameraSelection = config.explicitCameraSelection === true;
    const rear = () => cameraFacing === 'environment';
    const cameraLabels = labels => Array.isArray(labels) ? labels.filter(label => typeof label === 'string' && label) : [];
    const labels = { environment: cameraLabels(config.rearCameraLabels), user: cameraLabels(config.frontCameraLabels) };
    const rearPhotoLabel = typeof config.preferredPhotoCameraLabel === 'string' ? config.preferredPhotoCameraLabel : '';
    let preferredPhotoLabel = rear() ? rearPhotoLabel : '';
    let preferredPhotoDevice = null, checkedPhotoDevices = false, lastRearDevice = null, provisionalCamera = null;
    let cancelDeviceLookup = null;
    const videoTrack = camera => camera?.getVideoTracks?.()[0] ?? camera?.getTracks?.()[0];
    const cameraSettings = track => {
      try { return track?.getSettings?.() || {}; } catch (_) { return {}; }
    };
    // Some WebKit versions omit facingMode. Check a localized physical
    // camera name as well, and otherwise rely on the mandatory constraint.
    const detectedFacing = camera => {
      const track = videoTrack(camera);
      const { facingMode } = cameraSettings(track);
      const opposite = rear() ? 'user' : 'environment';
      if (facingMode === opposite || (labels[opposite].includes(track?.label) && !labels[cameraFacing].includes(track.label))) return opposite;
      if (!facingMode) {
        try {
          const modes = track?.getCapabilities?.().facingMode;
          if (Array.isArray(modes) && modes.length === 1 && ['environment', 'user'].includes(modes[0])) return modes[0];
        } catch (_) { /* Some WebKit tracks omit camera capabilities. */ }
      }
      if (facingMode === cameraFacing || (labels[cameraFacing].includes(track?.label) && !labels[opposite].includes(track.label))) return cameraFacing;
      return 'unknown';
    };
    const wrongFacing = camera => detectedFacing(camera) === (rear() ? 'user' : 'environment');
    const rememberPhotoCamera = camera => {
      if (!rear()) return;
      const settings = cameraSettings(videoTrack(camera));
      if (settings.facingMode === 'environment' && typeof settings.deviceId === 'string' && settings.deviceId) lastRearDevice = settings.deviceId;
    };
    const discoverDevice = async (labels, excluded = new Set()) => {
      if (!labels.length || typeof navigator.mediaDevices?.enumerateDevices !== 'function') return null;
      // Device discovery is optional. A suspended/slow WebKit callback must
      // never keep a pending camera start or a provisional capture alive.
      cancelDeviceLookup?.();
      let timer, cancel;
      const timeout = new Promise(resolve => { cancel = () => resolve(null); timer = setTimeout(cancel, 350); });
      cancelDeviceLookup = cancel;
      try {
        const devices = await Promise.race([navigator.mediaDevices.enumerateDevices(), timeout]);
        if (!Array.isArray(devices)) return null;
        for (const label of labels) {
          const matches = devices.filter(device => device.kind === 'videoinput' && device.label === label);
          if (matches.length !== 1) continue;
          const id = matches[0].deviceId;
          if (typeof id === 'string' && id && !excluded.has(id)) return id;
        }
        return null;
      } catch (_) { return null; }
      finally { clearTimeout(timer); if (cancelDeviceLookup === cancel) cancelDeviceLookup = null; }
    };
    const discoverPhotoDevice = () => discoverDevice(preferredPhotoLabel ? [preferredPhotoLabel] : []);
    const isPreferredPhotoDevice = (camera, id) => {
      const track = videoTrack(camera), settings = cameraSettings(track);
      return rear() && !wrongFacing(camera) && (settings.deviceId ? settings.deviceId === id : track?.label === preferredPhotoLabel);
    };
    let textCapture = null, textPhotoGeneration = null;

    const validResourceMode = value => ['normal', 'reduced', 'cooling'].includes(value);
    let resourceMode = validResourceMode(config.resourceMode) ? config.resourceMode : 'normal';
    let foreground = config.foreground !== false;
    let deliveryDiagnosticsEnabled = typeof config.diagnosticsEnabled === 'boolean' ? config.diagnosticsEnabled : true;
    let thermalResumePending = resourceMode === 'cooling' || !foreground;
    let resumeRequested = false, startupFailed = false, loopGeneration = 0;
    let pack = null, backendPack = null, cacheWarning = false;
    let latestScan = null, heldScan = null;
    let running = true, stopLoop = null, stream = null, backend = null, overlay = null, starting = false, held = false, awaitingRemoval = false, beginLoop = null;
    const post = message => { if (running) window.webkit?.messageHandlers?.scanResult?.postMessage({ ...message, nonce: config.nonce }); };
    const diagnostic = (event, fields = {}) => post({ kind: 'diagnostic', event, ...fields });
    const cameraEvent = (cameraAction, camera = stream, cameraFailure) => {
      if (config.previewAssist === true) post({ kind: 'cameraEvent', cameraAction, captureMode,
        requestedFacing: cameraFacing, detectedFacing: detectedFacing(camera), ...(cameraFailure && { cameraFailure }) });
    };
    const clock = () => globalThis.performance?.now?.() ?? Date.now();
    const cooling = () => resourceMode === 'cooling';
    const coolingMessage = 'Cooling down… Scanning resumes when your iPhone is ready.';
    const eligible = () => running && foreground && !manualSearchSuspended && !cooling() && !document.hidden;
    const recognitionEligible = () => eligible() && captureMode === 'live' && !held && !manualPromptPending;
    // Optional, local post-processing. The base matcher remains usable if a
    // plugin fails, is unsupported by this build, or times out. No plugin runs
    // inside the live frame loop. Keep the original identity for removal checks.
    let refinement = null, suggestedRef = null;
    const cancelRefinement = () => {
      if (!refinement) return;
      if (refinement.mode === 'live') held = false;
      refinement.abort.abort();
      refinement = null;
    };
    const refine = (view, result, photo = null) => {
      const handlers = window.webkit?.messageHandlers;
      const collector = handlers?.cardShowCollector, artwork = handlers?.cardShowReference;
      const started = clock(), mode = captureMode, recording = deliveryDiagnosticsEnabled;
      // Only emit bounded, enumerated fields. In particular, plugin errors,
      // image data, text reads and product references never cross this channel.
      const report = (decision, index) => {
        if (recording && deliveryDiagnosticsEnabled) diagnostic('recognition_review', {
          captureMode: mode, decision, elapsedMS: Math.max(0, Math.round(clock() - started)),
          ...(index > 0 ? { candidateIndex: index } : {})
        });
      };
      if (!collector && !artwork) { report('unavailable'); return null; }
      if (result.candidates.length < 2) { report('single'); return null; }
      if (!photo && !view.thumb) { report('missing_input'); return null; }
      const candidates = result.candidates.map(row => {
        const match = view.cands?.find(c => c.tuple?.[0] === row.ref);
        const tuple = match?.tuple || (view.ref?.[0] === row.ref ? view.ref : view.siblings?.find(t => t[0] === row.ref));
        return { ...match, tuple, ref: row.ref, confidence: row.confidence,
          printingState: row.requiresPrintingSelection ? 'ambiguous' : match?.printingState };
      }).filter(c => c.tuple);
      if (candidates.length < 2 || candidates[0].ref !== result.candidates[0].ref) {
        report('missing_input'); return null;
      }
      const owner = { mode, abort: new AbortController() };
      refinement = owner;
      const signal = owner.abort.signal;
      const request = (handler, fields) => signal.aborted ? null : handler.postMessage({ nonce: config.nonce, ...fields });
      let timedOut = false, failed = false;
      const reported = new Set();
      const onDiagnostic = ({ plugin, decision, elapsedMS, candidateIndex }) => {
        if (owner !== refinement || !recording || !deliveryDiagnosticsEnabled || reported.has(plugin) ||
            !['collector', 'variants'].includes(plugin) ||
            !['unsupported', 'unavailable', 'unchanged', 'suggested', 'conflict', 'timeout', 'cancelled', 'error', 'missing_input'].includes(decision) ||
            !Number.isInteger(elapsedMS) || elapsedMS < 0 || elapsedMS > 60000) return;
        const fields = { plugin, decision, elapsedMS, captureMode: mode };
        // The plugin sees only rows with usable metadata. Report its vote in
        // the original unfiltered order, before the UI moves a candidate.
        if ((decision === 'suggested' || decision === 'conflict') && Number.isInteger(candidateIndex) &&
            candidateIndex > 0 && candidateIndex < candidates.length) {
          fields.candidateIndex = result.candidates.findIndex(c => c.ref === candidates[candidateIndex].ref);
        }
        if (decision === 'suggested' && !(fields.candidateIndex > 0)) return;
        reported.add(plugin);
        diagnostic('recognition_plugin', fields);
      };
      const input = {
        mode: owner.mode, pack, candidates, accepted: result.accepted, signal, photo, thumb: view.thumb,
        onDiagnostic: recording ? onDiagnostic : undefined, didTimeout: () => timedOut,
        getArtwork: artwork && (ref => request(artwork, { ref })),
        readCollector: collector && (jpeg => request(collector, { jpeg }))
      };
      const expired = new Promise(resolve => signal.addEventListener('abort', () => resolve(null), { once: true }));
      const timer = setTimeout(() => { timedOut = true; owner.abort.abort(); }, 1200);
      const check = import('/features/review.js').then(module => signal.aborted ? null : module.recommend(input)).catch(() => {
        failed = true; return null;
      });
      return Promise.race([check, expired]).then(ref => {
        if (owner !== refinement || !eligible() || captureMode !== owner.mode) {
          report('cancelled'); return false;
        }
        const index = result.candidates.findIndex(c => c.ref === ref);
        // Carry the selected tuple's own score, SKU and finish into confirmation.
        // A tiebreaker must never promote a weak match to automatic acceptance.
        if (!signal.aborted && index > 0 && result.candidates[index].confidence >= 50) {
          const [lead] = result.candidates.splice(index, 1);
          lead.requiresPrintingSelection = true;
          result.candidates.unshift(lead);
          result.confidence = lead.confidence;
          result.accepted = false;
          if (!photo) suggestedRef = lead.ref;
          report('promoted', index);
        } else {
          report(timedOut ? 'timeout' : failed ? 'error' : index > 0 ? 'below_threshold' : 'unchanged');
        }
        return true;
      }).finally(() => {
        clearTimeout(timer);
        owner.abort.abort();
        if (refinement === owner) refinement = null;
      });
    };
    const emitPhotoState = state => {
      if (!running || (captureMode !== 'photo' && state !== 'off')) return;
      photoState = state;
      if (['ready', 'noMatch', 'failed'].includes(state)) photoRestState = state;
      post({ kind: 'photoState', photoState: state });
    };
    const cancelPhoto = () => {
      if (refinement?.mode === 'photo') cancelRefinement();
      cancelTextCapture();
      photoGeneration++;
      photoStill = null;
      // The worker can be stopped; a main-thread synchronous OpenCV pass cannot
      // be preempted, but its result is still fenced. Keep the already-loaded pack.
      const owner = photoOperation;
      photoOperation = null;
      if (owner && !owner.cancelled) {
        owner.cancelled = true; owner.backend?.dispose();
        if (backend === owner.backend) { backend = null; backendPack = null; }
      }
    };

    const cancelTextCapture = () => {
      // Retire the RPC owner before a later frame can be captured. An old native
      // OCR completion can never release or replace another review.
      if (textCapture?.source === 'live') held = false;
      textCapture = null;
    };

    const clearComparison = () => {
      clearTimeout(comparisonTimer); comparisonTimer = null;
      comparison = null;
    };
    const stopRecognition = () => {
      clearComparison();
      if (refinement?.mode === 'live') cancelRefinement();
      loopGeneration++; stopLoop?.(); stopLoop = null;
    };
    // One active track operation and one latest pending request. Camera promises
    // cannot be cancelled; stream/owner fences prevent a retired completion from
    // changing a replacement stream or announcing a stale setting as applied.
    let cameraWorkload = null, pendingCameraWorkload = null, cameraWorkloadOwner = null, appliedCameraTarget = null;
    let focusPreview = null, focusRevision = 0, skippedFocusRevision = 0, liveFocusRequested = false;
    // A native sheet pauses recognition, not the camera visible behind it.
    // Keep its preview responsive while retaining the reduced-power policy.
    const previewFPS = () => resourceMode === 'reduced' ? 10 : 30;
    const workloadFields = (request, constraintState) => {
      const fields = { resourceMode: request.mode, captureState: request.state, targetFPS: request.fps,
        processingActive: request.processing, constraintState };
      try {
        const actual = request.track?.getSettings?.().frameRate;
        if (typeof actual === 'number' && Number.isFinite(actual) && actual >= 0 && actual <= 240) fields.cameraFPS = Math.round(actual * 1000) / 1000;
      } catch (_) { /* Optional camera facts must never interrupt scanning. */ }
      return fields;
    };
    const currentWorkload = request => running && cameraWorkload === request && stream === request.stream && request.track?.readyState !== 'ended';
    const drainCameraWorkload = async () => {
      if (cameraWorkloadOwner) return;
      const owner = {}; cameraWorkloadOwner = owner;
      try {
        while (cameraWorkloadOwner === owner && pendingCameraWorkload) {
          const request = pendingCameraWorkload; pendingCameraWorkload = null;
          if (!currentWorkload(request)) continue;
          const focus = request.focus && request.focus !== skippedFocusRevision;
          if (appliedCameraTarget?.stream === request.stream && appliedCameraTarget.track === request.track && appliedCameraTarget.fps === request.fps &&
              (!focus || appliedCameraTarget.focus === request.focus)) {
            diagnostic('camera_workload', workloadFields(request, 'applied')); continue;
          }
          if (typeof request.track?.applyConstraints !== 'function') {
            diagnostic('camera_workload', workloadFields(request, 'unsupported')); continue;
          }
          try {
            // A rejected change leaves its effective state uncertain. A later
            // request must not reuse a successful target from before that try.
            appliedCameraTarget = null;
            const constraints = { frameRate: { ideal: request.fps, max: request.fps } };
            if (focus) {
              // applyConstraints replaces the track's constraints. Keep the FPS
              // policy on focus changes and allow an optional focus mode to fail.
              try {
                await request.track.applyConstraints({ ...constraints, advanced: [request.tapFocus || { focusMode: 'continuous' }] });
                if (request.tapFocus && currentWorkload(request)) cameraEvent('refocus_applied');
              }
              catch (_) {
                if (cameraWorkloadOwner !== owner || stream !== request.stream || request.track.readyState === 'ended') continue;
                skippedFocusRevision = request.focus;
                if (!currentWorkload(request)) continue;
                if (request.tapFocus) cameraEvent('refocus_failed');
                await request.track.applyConstraints(constraints);
              }
            } else await request.track.applyConstraints(constraints);
            if (cameraWorkloadOwner === owner && running && stream === request.stream && request.track.readyState !== 'ended') {
              appliedCameraTarget = { stream: request.stream, track: request.track, fps: request.fps, focus: request.focus };
            }
            if (currentWorkload(request)) diagnostic('camera_workload', workloadFields(request, 'applied'));
          } catch (_) {
            if (currentWorkload(request)) diagnostic('camera_workload', workloadFields(request, 'failed'));
          }
        }
      } finally {
        if (cameraWorkloadOwner === owner) cameraWorkloadOwner = null;
      }
    };
    const updateCameraWorkload = () => {
      const state = !running || !stream || cooling() || !foreground || document.hidden ? 'stopped'
        : manualSearchSuspended ? 'manual' : held ? 'review' : manualPromptPending ? 'prompt' : 'live';
      const fps = state === 'stopped' ? 0 : previewFPS();
      const processing = !!stopLoop && recognitionEligible();
      if (state === 'live' && ['manual', 'review', 'prompt'].includes(cameraWorkload?.state)) liveFocusRequested = true;
      const track = videoTrack(stream) ?? null;
      const focusVisible = state === 'live' && deliveryPlaybackStream === stream &&
        (captureMode === 'photo' ? photoFramingRequested : liveFocusRequested);
      if (!focusVisible) focusPreview = null;
      else if (focusPreview?.track !== track || focusPreview.mode !== captureMode) {
        focusPreview = { track, mode: captureMode, revision: 0 };
        try {
          const modes = track?.getCapabilities?.().focusMode;
          if (Array.isArray(modes) && modes.includes('continuous')) focusPreview.revision = ++focusRevision;
        } catch (_) { /* Optional on WebKit; retain the device's default autofocus. */ }
      }
      const focus = focusPreview?.revision || 0;
      const key = [resourceMode, state, fps, processing, focus].join('|');
      if (cameraWorkload?.stream === stream && cameraWorkload.key === key) return;
      const request = { stream, track, mode: resourceMode, state, fps, processing, focus, key, tapFocus: focusPreview?.tapFocus };
      if (focusPreview) focusPreview.tapFocus = null;
      cameraWorkload = request; pendingCameraWorkload = fps > 0 ? request : null;
      diagnostic('camera_workload', workloadFields(request, fps > 0 ? 'pending' : 'inactive'));
      if (fps > 0) void drainCameraWorkload();
    };
    // The existing frame seam bounds capture, motion analysis, recognition and
    // overlay work together. Normal mode keeps the runtime's own scheduler.
    const reducedFrame = (source, callback) => {
      let cancelled = false, cancelFrame = () => {};
      const timer = setTimeout(() => {
        if (cancelled || !recognitionEligible()) return;
        if (typeof source.requestVideoFrameCallback === 'function') {
          const id = source.requestVideoFrameCallback(callback);
          cancelFrame = () => source.cancelVideoFrameCallback(id);
        } else {
          const id = requestAnimationFrame(callback);
          cancelFrame = () => cancelAnimationFrame(id);
        }
      }, 200);
      return () => { cancelled = true; clearTimeout(timer); cancelFrame(); };
    };
    // Follow a continuously observed card, not camera-open time. Brief tracking
    // gaps retain the attempt; a longer absence begins another physical attempt.
    const clearManualAttempt = () => { clearComparison(); manualAttempt = null; manualPromptPending = false; };
    setSteadyCardBorder = enabled => {
      if (!running || typeof enabled !== 'boolean' || held || manualPromptPending || enabled === steadyCardBorder) return;
      steadyCardBorder = enabled;
      // The option can be changed during startup, before a loop exists. Later
      // changes re-arm geometry in the same already-authorized camera stream.
      if (recognitionEligible() && stream && beginLoop && backend) {
        pending = null; clearManualAttempt(); stopRecognition(); backend?.reset?.(); stopLoop = beginLoop(); updateCameraWorkload();
      }
    };
    const endRemovalWait = (rearm = false) => {
      if (!awaitingRemoval) return;
      awaitingRemoval = false; removalRef = null; removalAbsentSince = null;
      ambiguousRefs = null;
      if (rearm) {
        // The upstream loop can still hold the saved art for 2.5 seconds and
        // emit only same:true for the next copy/reprint. A verified absence is
        // a new physical episode: require a fresh full candidate payload.
        pending = null; stopRecognition(); backend?.reset?.();
        if (recognitionEligible() && stream && beginLoop) { stopLoop = beginLoop(); updateCameraWorkload(); }
      }
      post({ kind: 'hide' });
    };
    const canOfferManualSearch = attempt => attempt && manualAttempt === attempt && !attempt.offered &&
      eligible() && captureMode === 'live' && stream && !held && !awaitingRemoval && !manualPromptPending && clock() - attempt.last <= 1000;
    const offerManualSearch = (attempt, match = null) => {
      if (!canOfferManualSearch(attempt)) return;
      attempt.offered = true; manualPromptPending = true; pending = null;
      stopRecognition(); updateCameraWorkload();
      if (match) {
        const id = ++comparisonSequence;
        comparison = { ...match, id, until: clock() + comparisonLifetime };
        comparisonTimer = setTimeout(() => {
          if (comparison?.id !== id) return;
          clearComparison();
          post({ kind: 'comparisonExpired', comparisonID: id });
        }, comparisonLifetime);
        post({ kind: 'manualSearchSuggested', comparisonID: id });
      } else post({ kind: 'manualSearchSuggested' });
    };
    comparePossibleMatches = (expectedNonce, id) => {
      if (expectedNonce !== config.nonce || !Number.isSafeInteger(id) || id <= 0 || comparison?.id !== id ||
          !manualPromptPending || !eligible() || !stream || captureMode !== 'live' || held || awaitingRemoval || pending) return false;
      if (clock() >= comparison.until) { clearComparison(); return false; }
      const { refs, result } = comparison;
      clearComparison(); manualPromptPending = false;
      held = true; heldRef = result.candidates[0].ref; ambiguousRefs = refs; suggestedRef = null;
      heldScan = latestScan ? { at: latestScan.at, fields: { ...latestScan.fields } } : null;
      updateCameraWorkload();
      return { ...result, nonce: config.nonce, comparisonID: id };
    };
    const observeCard = () => {
      if (!eligible() || !stream || held || awaitingRemoval) return;
      const now = clock();
      if (!manualAttempt || now - manualAttempt.last > 1000) manualAttempt = { since: now, last: now, offered: false, queued: false };
      manualAttempt.last = now;
      if (manualPromptPending || manualAttempt.offered || manualAttempt.queued || now - manualAttempt.since < 4000) return;
      const attempt = manualAttempt;
      attempt.queued = true;
      // Stats precede onShow in a scan callback. Let a settled recognition from
      // that same callback take priority over showing the manual-search prompt.
      Promise.resolve().then(() => {
        if (manualAttempt !== attempt) return;
        attempt.queued = false;
        offerManualSearch(attempt);
      });
    };
    const issueFields = () => {
      const snapshot = held ? heldScan : latestScan;
      if (!snapshot) return {};
      const age = clock() - snapshot.at;
      if (!Number.isFinite(age) || age < 0) return {};
      return { ...(age <= 15000 ? snapshot.fields : {}), sampleAgeMS: Math.min(600000, Math.floor(age)) };
    };
    markScanIssue = reason => {
      if (!running || !stream || !backend || !beginLoop || !['top_loader', 'dark_card', 'wrong_border'].includes(reason)) return false;
      diagnostic('scan_issue', { issueReason: reason, ...issueFields() });
      return true;
    };
    const errorKind = error => ['NotAllowedError', 'NotFoundError', 'NotReadableError', 'OverconstrainedError', 'AbortError', 'SecurityError', 'TypeError', 'RangeError'].includes(error?.name) ? error.name : 'Error';
    const wrongCamera = new Error('Requested camera unavailable.');
    // Do not forward WebKit messages, constraint values or localized camera names.
    const cameraFailureKind = (error, stage) => {
      if (error === wrongCamera) return 'wrong_facing';
      if (stage === 'video') return 'playback';
      if (stage !== 'camera') return 'unknown';
      if (['NotAllowedError', 'SecurityError'].includes(error?.name) || /permission denied/i.test(text(error?.message))) return 'permission';
      if (error?.name === 'OverconstrainedError') return 'constraints';
      if (error?.name === 'NotFoundError') return 'not_found';
      if (['NotReadableError', 'AbortError'].includes(error?.name)) return 'busy';
      return 'unknown';
    };
    const cameraFailureText = {
      permission: 'Camera permission denied. Allow camera access and retry.',
      wrong_facing: 'Could not verify the selected camera. Retry or choose another camera.',
      constraints: 'This camera could not use the requested settings. Retry or choose another camera.',
      not_found: 'The selected camera was not found. Retry or choose another camera.',
      busy: 'Camera is busy or interrupted. Close other camera apps and retry.',
      playback: 'Camera preview stopped. Retry the scanner.',
      unknown: 'Camera could not start. Retry or choose another camera.'
    };
    const recover = () => {
      if (!running || !stream) return;
      startupFailed = true;
      pending = null; stopCamera(); backend?.dispose(); backend = null;
      report('Camera interrupted. Tap Retry Scanner to continue.');
      button.disabled = false; button.hidden = false; button.textContent = 'Retry Scanner';
    };
    const onError = event => { diagnostic('javascript_error', { errorKind: errorKind(event.error) }); recover(); };
    const onRejection = event => { diagnostic('javascript_rejection', { errorKind: errorKind(event.reason) }); recover(); };
    window.addEventListener?.('error', onError);
    window.addEventListener?.('unhandledrejection', onRejection);
    diagnostic('bridge_ready');
    const root = document.createElement('section');
    root.style.cssText = 'position:fixed;inset:0;overflow:hidden;z-index:2147483647;background:#000;color:white;font:16px system-ui;box-sizing:border-box';
    const button = document.createElement('button');
    button.textContent = 'Open Game Database & Start Camera';
    // Native UI already shows startup progress. Keep the camera surface clear;
    // this page button is needed only for explicit manual startup or recovery.
    button.hidden = config.autoStart === true;
    button.style.cssText = 'position:absolute;top:42%;left:24px;right:24px;z-index:2;font:600 17px system-ui;min-height:52px;border-radius:12px';
    const hint = document.createElement('div'); hint.setAttribute('role', 'status'); hint.style.cssText = 'position:absolute;top:calc(42% + 68px);left:24px;right:24px;z-index:2;text-align:center;pointer-events:none';
    const frame = document.createElement('div'); frame.style.cssText = 'position:absolute;inset:0;overflow:hidden;background:#000';
    const video = document.createElement('video'); video.muted = true; video.autoplay = true; video.playsInline = true;
    // Resolve the preview box before metadata/first playback; intrinsic video
    // dimensions and the inline baseline must never size the camera surface.
    const previewStyle = 'position:absolute;inset:0;width:100%;height:100%;object-fit:cover;object-position:center;background:#000';
    video.style.cssText = `${previewStyle};display:block`;
    const canvas = document.createElement('canvas'); canvas.style.cssText = 'position:absolute;inset:0;display:block;width:100%;height:100%;pointer-events:none';
    const still = document.createElement('canvas'); still.hidden = true;
    still.style.cssText = `${previewStyle};display:none;pointer-events:none`;
    frame.append(video, canvas, still); root.append(frame, button, hint); document.body.append(root);
    const clearStill = () => { photoStill = null; still.hidden = true; still.style.display = 'none'; still.width = still.height = 1; };

    // play() can resolve before WebKit presents the new lens's first frames.
    // Let its autofocus start tracking without running recognition on the preview.
    let cancelPreviewWait = null;
    const waitForPhotoPreview = captured => {
      const hasPicture = () => eligible() && captureMode === 'photo' && video.srcObject === captured && video.readyState >= 2 &&
        video.videoWidth > 0 && video.videoHeight > 0;
      const showLivePreview = () => { if (!still.hidden) clearStill(); };
      const supportsFrames = typeof video.requestVideoFrameCallback === 'function';
      if (!supportsFrames && hasPicture()) {
        showLivePreview(); return Promise.resolve(true);
      }
      const settleMS = 200, started = clock(), initialTime = video.currentTime;
      return new Promise(resolve => {
        let frameID, deadline, frames = 0;
        const finish = ready => {
          if (cancelPreviewWait !== cancel) return;
          cancelPreviewWait = null;
          clearTimeout(deadline);
          if (frameID !== undefined) {
            try { video.cancelVideoFrameCallback?.(frameID); } catch (_) { /* Already retired by WebKit. */ }
          }
          if (ready) showLivePreview();
          resolve(ready);
        };
        const cancel = () => finish(false);
        const requestFrame = () => {
          try { frameID = video.requestVideoFrameCallback(onFrame); } catch (_) { /* Fall back to the playhead check. */ }
        };
        const onFrame = () => {
          if (cancelPreviewWait !== cancel) return;
          if (hasPicture()) {
            // Warm retakes keep the captured frame visible until the new
            // stream delivers pixels. The shutter still waits for focus.
            showLivePreview();
            if (++frames >= 2 && clock() - started >= settleMS) { finish(true); return; }
          }
          requestFrame();
        };
        cancelPreviewWait = cancel;
        // An advancing playhead also supports WebKit versions that expose the
        // callback but omit notifications. A frozen stream goes through Retry.
        deadline = setTimeout(() => finish(hasPicture() && (video.currentTime - initialTime) * 1000 >= settleMS), 1200);
        if (supportsFrames) requestFrame();
      });
    };

    // Video delivery is separate from requested camera settings and recognition.
    // This observer only retains counters/timestamps: no pixels, image copies or
    // per-frame bridge messages. Aggregate windows and stop flushes do not overlap.
    let deliveryOwner = null, deliveryPlaybackStream = null;
    const deliveryClock = () => {
      try {
        const at = globalThis.performance?.now?.();
        return typeof at === 'number' && Number.isFinite(at) && at >= 0 ? at : null;
      } catch (_) { return null; }
    };
    const deliveryCurrent = owner => deliveryDiagnosticsEnabled && running && deliveryOwner === owner && stream === owner.stream;
    const flushDelivery = (owner, stopping = false) => {
      if (!deliveryCurrent(owner)) return;
      const at = deliveryClock(), windowMS = at === null || owner.windowAt === null ? null : at - owner.windowAt;
      if (windowMS === null || !Number.isFinite(windowMS) || windowMS < 1 || windowMS > 86400000) {
        owner.windowAt = at; owner.base = owner.latest; return;
      }
      if (!stopping && windowMS < 5000) return;
      const fields = { captureMode: owner.mode, deliveryState: owner.supported ? 'pending' : 'unavailable',
        windowMS: Math.floor(windowMS), cameraOnMS: Math.floor(windowMS) };
      if (owner.supported && owner.base && owner.latest) {
        const frames = owner.latest.frames - owner.base.frames;
        const frameWindowMS = owner.latest.at - owner.base.at;
        const fps = frames * 1000 / frameWindowMS;
        if (Number.isSafeInteger(frames) && frames >= 0 && frames <= 1_000_000 &&
            Number.isFinite(frameWindowMS) && frameWindowMS >= 1 && frameWindowMS <= 86400000 &&
            Number.isFinite(fps) && fps >= 0 && fps <= 240) {
          Object.assign(fields, { deliveryState: 'measured', deliveredFrames: frames,
            frameWindowMS: Math.floor(frameWindowMS), deliveredFPS: Math.round(fps * 1000) / 1000 });
        }
      }
      diagnostic('camera_delivery', fields);
      owner.windowAt = at; owner.base = owner.latest;
    };
    const stopDelivery = (flush = true) => {
      const owner = deliveryOwner;
      if (!owner) return;
      if (flush) flushDelivery(owner, true);
      deliveryOwner = null;
      clearTimeout(owner.timer);
      if (owner.callback !== null) {
        try { video.cancelVideoFrameCallback(owner.callback); } catch (_) { /* Optional telemetry cannot interrupt capture. */ }
      }
    };
    const startDelivery = ownedStream => {
      stopDelivery();
      if (!deliveryDiagnosticsEnabled) return;
      const at = deliveryClock();
      if (at === null) { diagnostic('camera_delivery', { captureMode, deliveryState: 'unavailable' }); return; }
      const owner = { stream: ownedStream, mode: captureMode, windowAt: at, base: null, latest: null,
        supported: typeof video.requestVideoFrameCallback === 'function' && typeof video.cancelVideoFrameCallback === 'function',
        callback: null, timer: null };
      deliveryOwner = owner;
      const frameDelivered = (_, metadata) => {
        owner.callback = null;
        if (!deliveryCurrent(owner) || !foreground || document.hidden || cooling()) return;
        const at = deliveryClock(), frames = metadata?.presentedFrames;
        if (at !== null && Number.isSafeInteger(frames) && frames >= 0) {
          const sample = { at, frames };
          if (!owner.base || !owner.latest || at < owner.latest.at || frames < owner.latest.frames) owner.base = sample;
          owner.latest = sample; owner.supported = true;
        } else {
          owner.base = owner.latest = null; owner.supported = false;
          if (at === null) owner.windowAt = null;
        }
        requestDelivery();
      };
      const requestDelivery = () => {
        if (!deliveryCurrent(owner) || !foreground || document.hidden || cooling()) return;
        try { owner.callback = video.requestVideoFrameCallback(frameDelivered); }
        catch (_) { owner.supported = false; owner.base = owner.latest = null; owner.callback = null; }
      };
      const sampleWindow = () => {
        if (!deliveryCurrent(owner)) return;
        flushDelivery(owner);
        owner.timer = setTimeout(sampleWindow, 5000);
      };
      if (owner.supported) requestDelivery();
      owner.timer = setTimeout(sampleWindow, 5000);
    };
    setDeliveryDiagnostics = (enabled, expectedNonce) => {
      if (!running || typeof enabled !== 'boolean' || expectedNonce !== config.nonce) return false;
      if (enabled === deliveryDiagnosticsEnabled) return true;
      deliveryDiagnosticsEnabled = enabled;
      // Opting out discards the partial window without producing a last log.
      // Re-enabling starts now; time/frames from the disabled period stay absent.
      if (!enabled) stopDelivery(false);
      else if (stream && deliveryPlaybackStream === stream && foreground && !document.hidden && !cooling()) startDelivery(stream);
      return true;
    };

    // Preview assistance never runs the matcher or sends a frame to native.
    // Sample the middle of the card at most twice a second. Strong, narrow
    // edges suggest detail; this is a hint, never a gate on the shutter.
    let monitor = null, recoveryUsed = false, cancelRecoveryWait = null;
    // The camera API has no cancellation token. Don't leave the retry button
    // disabled forever if WebKit stalls during automatic reacquisition.
    const boundedRecovery = async operation => {
      let expired = false, cancel, timer;
      const timeout = new Promise((_, reject) => {
        cancel = () => { expired = true; reject(new Error('Camera recovery interrupted.')); };
        timer = setTimeout(cancel, 6000);
      });
      cancelRecoveryWait = cancel;
      try {
        return await Promise.race([operation.then(result => {
          if (expired) result?.getTracks?.().forEach(track => track.stop());
          return result;
        }), timeout]);
      } finally {
        clearTimeout(timer);
        if (cancelRecoveryWait === cancel) cancelRecoveryWait = null;
      }
    };
    const activePreview = () => eligible() && !starting && !!stream && !held && !manualPromptPending &&
      !textCapture && !photoOperation && (captureMode === 'live' || photoState === 'framing');
    const measureDetail = owner => {
      if (!owner.context || video.readyState < 2 || !video.videoWidth || !video.videoHeight) return 'unknown';
      const w = 112, h = 84;
      const sample = Math.min(video.videoWidth, video.videoHeight) * 0.55;
      try {
        const ctx = owner.context;
        ctx.drawImage(video, (video.videoWidth - sample) / 2, (video.videoHeight - sample * h / w) / 2,
          sample, sample * h / w, 0, 0, w, h);
        const pixels = ctx.getImageData(0, 0, w, h).data;
        const luma = owner.luma;
        for (let i = 0; i < luma.length; i++) {
          const p = i * 4;
          luma[i] = (pixels[p] + 2 * pixels[p + 1] + pixels[p + 2]) >> 2;
        }
        let edges = 0;
        for (let y = 1; y < h - 1; y++) {
          for (let x = 1; x < w - 1; x++) {
            const i = y * w + x;
            if (Math.abs(4 * luma[i] - luma[i-1] - luma[i+1] - luma[i-w] - luma[i+w]) > 45) edges++;
          }
        }
        return edges >= (owner.quality === 'clear' ? 240 : 360) ? 'clear' : 'steady';
      } catch (_) { owner.context = null; return 'unknown'; }
    };
    const showQuality = (owner, quality) => {
      if (owner.quality === quality) return;
      owner.quality = quality;
      post({ kind: 'preview', quality });
    };
    const stopMonitor = () => {
      const owner = monitor;
      if (!owner) return;
      monitor = null;
      clearTimeout(owner.timer);
      if (owner.frame != null) {
        try { video.cancelVideoFrameCallback?.(owner.frame); } catch (_) { /* Already retired. */ }
      }
      showQuality(owner, 'unknown');
      owner.context = null;
      owner.luma.fill(0);
      owner.canvas.width = owner.canvas.height = 1;
    };
    const startMonitor = (captured, recovering) => {
      if (config.previewAssist !== true) return;
      stopMonitor();
      const sample = document.createElement('canvas');
      sample.width = 112; sample.height = 84;
      const owner = { stream: captured, canvas: sample, context: null, luma: new Uint8Array(112 * 84),
        quality: 'unknown', frame: null, timer: null, delivered: false };
      monitor = owner;
      try { owner.context = sample.getContext('2d', { willReadFrequently: true }); } catch (_) { /* Timing still works. */ }
      let lastProgress = clock(), stableSince = null, position = video.currentTime, hasFrameSignal = false;
      let candidate = 'unknown';
      const schedule = () => {
        // One frame notification per sample, independent of diagnostic logging.
        if (owner.frame == null && typeof video.requestVideoFrameCallback === 'function') {
          try {
            owner.frame = video.requestVideoFrameCallback(() => {
              if (monitor === owner) { owner.frame = null; owner.delivered = true; hasFrameSignal = true; }
            });
          } catch (_) { hasFrameSignal = false; }
        }
        owner.timer = setTimeout(tick, resourceMode === 'reduced' ? 1000 : 500);
      };
      const tick = () => {
        if (monitor !== owner || stream !== captured) return;
        // A media clock can advance even when the screen stops displaying
        // frames. Prefer actual video callbacks once WebKit has delivered one.
        const at = clock(), advanced = hasFrameSignal ? owner.delivered :
          Number.isFinite(video.currentTime) && video.currentTime !== position;
        position = video.currentTime;
        owner.delivered = false;
        if (!activePreview()) {
          lastProgress = at; stableSince = null; candidate = 'unknown';
          showQuality(owner, 'unknown');
        } else if (advanced) {
          if (recovering) { recovering = false; cameraEvent('recovered'); }
          lastProgress = at;
          stableSince ??= at;
          if (at - stableSince >= 10000) recoveryUsed = false;
          const quality = measureDetail(owner);
          if (quality === candidate) showQuality(owner, quality);
          candidate = quality;
        } else {
          stableSince = null; candidate = 'unknown';
          showQuality(owner, 'unknown');
          if (at - lastProgress >= 4000) { interruptPreview(); return; }
        }
        schedule();
      };
      schedule();
    };
    // The preview itself receives taps. Native chrome has its own center-focus
    // button for VoiceOver, Switch Control and devices without point selection.
    if (config.previewAssist === true) video.addEventListener?.('click', event => {
      const rect = video.getBoundingClientRect();
      if (rect.width > 0 && rect.height > 0) {
        refocusCamera((event.clientX - rect.left) / rect.width, (event.clientY - rect.top) / rect.height, config.nonce);
      }
    });
    refocusCamera = (x, y, expectedNonce) => {
      if (config.previewAssist !== true || expectedNonce !== config.nonce || !activePreview() ||
          ![x, y].every(n => Number.isFinite(n) && n >= 0 && n <= 1)) return false;
      const track = videoTrack(stream);
      let modes, canPoint = false;
      try {
        const capabilities = track?.getCapabilities?.();
        modes = capabilities?.focusMode;
        canPoint = !!capabilities?.pointsOfInterest || navigator.mediaDevices?.getSupportedConstraints?.().pointsOfInterest === true;
      } catch (_) { /* Optional on WebKit. */ }
      const focusMode = ['continuous', 'single-shot'].find(mode => Array.isArray(modes) && modes.includes(mode));
      if (!focusMode || typeof track?.applyConstraints !== 'function') {
        cameraEvent('refocus_unsupported'); return false;
      }
      const tapFocus = { focusMode };
      if (canPoint && video.clientWidth && video.clientHeight && video.videoWidth && video.videoHeight) {
        // Convert a tap in the aspect-fill preview back to the uncropped sensor.
        const scale = Math.max(video.clientWidth / video.videoWidth, video.clientHeight / video.videoHeight);
        tapFocus.pointsOfInterest = [{ x: 0.5 + (x - 0.5) * video.clientWidth / (scale * video.videoWidth),
          y: 0.5 + (y - 0.5) * video.clientHeight / (scale * video.videoHeight) }];
      }
      cameraEvent('refocus_requested');
      liveFocusRequested = true;
      focusPreview = { track, mode: captureMode, revision: ++focusRevision, tapFocus };
      updateCameraWorkload();
      return true;
    };
    const report = value => { value = cooling() ? coolingMessage : value; hint.hidden = config.autoStart === true || !!stream; hint.textContent = text(value); post({ kind: 'status', message: text(value) }); };
    const stopCamera = (preserveReview = false) => {
      stopMonitor();
      cancelRecoveryWait?.();
      cancelDeviceLookup?.();
      cameraGeneration++;
      cancelPreviewWait?.();
      cancelTextCapture();
      stopDelivery();
      deliveryPlaybackStream = null;
      loopGeneration++;
      const promptPending = preserveReview && manualPromptPending;
      clearManualAttempt(); manualPromptPending = promptPending; removalAbsentSince = null;
      if (!preserveReview) { heldRef = removalRef = ambiguousRefs = null; heldScan = null; }
      stopRecognition(); stream?.getTracks().forEach(t => t.stop()); stream = null;
      provisionalCamera?.getTracks().forEach(t => t.stop()); provisionalCamera = null;
      // A hung browser operation on a stopped track cannot block its replacement.
      cameraWorkloadOwner = null; pendingCameraWorkload = null; appliedCameraTarget = null;
      video.srcObject = null; overlay?.destroy?.(); overlay = null; latestScan = null; updateCameraWorkload();
    };
    const visibility = () => {
      if (document.hidden) {
        diagnostic('camera_backgrounded'); pending = null;
        if (captureMode === 'photo') {
          cancelPhoto();
          if (photoState === 'processing') photoRestState = 'failed';
          if (photoFramingRequested && !startupFailed) resumeRequested = true;
        }
        stopCamera(); post({ kind: 'hide' });
        if (captureMode === 'photo') emitPhotoState(photoFramingRequested ? 'off' : photoRestState);

        button.disabled = false; button.hidden = false; button.textContent = 'Resume Camera';
      } else if (eligible() && (resumeRequested || thermalResumePending) && !starting) {
        resumeRequested = false;
        void resumeAfterManualSearch(config.nonce);
      }
    };
    document.addEventListener('visibilitychange', visibility);
    dispose = () => { diagnostic('bridge_stopped'); cancelPhoto(); clearStill(); pending = null; stopCamera(); running = false; backend?.dispose(); backend = null; pack = null; root.remove(); document.removeEventListener('visibilitychange', visibility); window.removeEventListener?.('error', onError); window.removeEventListener?.('unhandledrejection', onRejection); };
    suspendForManualSearch = expectedNonce => {
      if (!running || (expectedNonce !== undefined && expectedNonce !== config.nonce)) return false;
      cancelTextCapture();
      manualSearchSuspended = true; resumeRequested = false; loopGeneration++;
      clearManualAttempt(); pending = null; held = false; heldRef = removalRef = removalAbsentSince = ambiguousRefs = null;
      heldScan = latestScan = null; awaitingRemoval = false;
      stopRecognition(); backend?.reset?.(); overlay?.clear(); updateCameraWorkload();
      if (captureMode === 'photo') {
        cancelPhoto(); if (photoState === 'processing') photoRestState = 'failed';
        stopCamera(); emitPhotoState(photoFramingRequested ? 'off' : photoRestState);
      } else if (starting) {
        // Retire a pending acquisition. A ready live preview remains mounted.
        stopCamera();
      }
      return true;
    };
    resumeAfterManualSearch = async expectedNonce => {
      if (!running || startupFailed || (expectedNonce !== undefined && expectedNonce !== config.nonce)) return false;
      if (manualSearchSuspended && captureMode === 'live') liveFocusRequested = true;
      manualSearchSuspended = false;
      if (cooling()) { thermalResumePending = true; report(coolingMessage); if (captureMode === 'photo') emitPhotoState('cooling'); return true; }
      if (captureMode === 'photo' && !photoFramingRequested) { emitPhotoState(photoRestState); return true; }
      // Sheet dismissal can precede WebKit's visibility notification. Remember
      // this explicit resume, without acquiring a camera in a hidden document.
      if (document.hidden || !foreground) { resumeRequested = true; return true; }
      if (starting) { resumeRequested = true; return true; }
      if (stream && beginLoop && backend) {
        stopRecognition(); backend.reset?.(); if (recognitionEligible()) stopLoop = beginLoop(); updateCameraWorkload();
        if (captureMode === 'photo') { clearStill(); emitPhotoState('framing'); }
      } else await button.onclick({ warmPhoto: captureMode === 'photo' });
      return true;
    };
    setResourceMode = (mode, expectedNonce, isForeground = foreground) => {
      if (!running || !validResourceMode(mode) || expectedNonce !== config.nonce || typeof isForeground !== 'boolean') return false;
      const previous = resourceMode, wasForeground = foreground;
      resourceMode = mode; foreground = isForeground;
      if (cooling() || !foreground) {
        if (captureMode === 'photo') {
          cancelPhoto(); if (photoState === 'processing') photoRestState = 'failed';
          emitPhotoState(cooling() ? 'cooling' : (photoFramingRequested ? 'off' : photoRestState));
        }
        thermalResumePending = true; pending = null;
        stopCamera(true); backend?.reset?.(); if (cooling()) report(coolingMessage);
      } else if ((previous === 'cooling' || !wasForeground) && thermalResumePending) {
        if (eligible() && !startupFailed) void resumeAfterManualSearch(config.nonce);
      } else if (previous !== mode && eligible() && stream && beginLoop && backend) {
        pending = null; stopRecognition(); backend.reset?.(); if (recognitionEligible()) stopLoop = beginLoop();
      }
      updateCameraWorkload();
      return true;
    };
    const photoCurrent = (token, sourcePack) => running && captureMode === 'photo' && eligible() &&
      photoGeneration === token && pack === sourcePack;
    captureTextImage = async (expectedNonce, operationID) => {
      // Native requests one bounded frame only after visual recognition fails,
      // or after an explicit live-camera action. There is no text frame loop.
      await Promise.resolve();
      if (!running || expectedNonce !== config.nonce || typeof operationID !== 'string' ||
          !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(operationID) ||
          !eligible() || starting || textCapture || !backend) return null;
      const source = captureMode;
      if (source === 'photo') {
        if (photoState !== 'noMatch' || photoFramingRequested || photoOperation ||
            textPhotoGeneration === photoGeneration || still.width < 2 || still.height < 2) return null;
      } else if (!stream || held || manualPromptPending || !beginLoop) return null;
      const owner = { id: operationID, source, photo: photoGeneration }; textCapture = owner;
      if (source === 'photo') textPhotoGeneration = photoGeneration;
      else {
        clearManualAttempt(); awaitingRemoval = false; removalRef = removalAbsentSince = ambiguousRefs = null;
        held = true; heldRef = null; pending = null;
        stopRecognition(); updateCameraWorkload();
      }
      const snapshot = document.createElement('canvas');
      try {
        const image = source === 'photo' ? still : video;
        const width = source === 'photo' ? still.width : video.videoWidth;
        const height = source === 'photo' ? still.height : video.videoHeight;
        if (!Number.isFinite(width) || !Number.isFinite(height) || width < 2 || height < 2) throw new Error('No frame');
        const scale = Math.min(1, 2048 / Math.max(width, height));
        snapshot.width = Math.max(1, Math.floor(width * scale)); snapshot.height = Math.max(1, Math.floor(height * scale));
        const context = snapshot.getContext('2d', { alpha: false });
        if (!context) throw new Error('No canvas');
        context.drawImage(image, 0, 0, snapshot.width, snapshot.height);
        const encoded = snapshot.toDataURL('image/jpeg', 0.88), prefix = 'data:image/jpeg;base64,';
        if (typeof encoded !== 'string' || !encoded.startsWith(prefix) || encoded.length > 2_800_000 + prefix.length) throw new Error('Frame too large');
        if (textCapture !== owner || !eligible() || captureMode !== source) return null;
        // The image is returned only to the authenticated native RPC caller.
        // It never enters postMessage diagnostics or persistent storage.
        return { imageBase64: encoded.slice(prefix.length), source };
      } catch (_) {
        finishTextRecognition(expectedNonce, operationID, false); return null;
      } finally {
        snapshot.width = snapshot.height = 1; snapshot.remove();
      }
    };
    finishTextRecognition = (expectedNonce, operationID, matched) => {
      const owner = textCapture;
      if (!running || expectedNonce !== config.nonce || typeof matched !== 'boolean' || !owner ||
          owner.id !== operationID || owner.source !== captureMode || !eligible() ||
          (owner.source === 'photo' && owner.photo !== photoGeneration)) return false;
      textCapture = null;
      if (owner.source === 'photo') {
        if (matched) { held = true; emitPhotoState('ready'); }
      } else if (!matched) {
        held = false; heldRef = null; pending = null;
        stopRecognition(); backend?.reset?.();
        if (recognitionEligible() && stream && beginLoop) stopLoop = beginLoop();
        updateCameraWorkload();
      }
      return true;
    };
    const photoMatch = (sourcePack, detected) => {
      const match = detected?.result;
      const cands = match?.best ? imageCandidates(sourcePack, match, 5) : [];
      const winner = cands[0];
      const update = winner ? normalizeView({ ref: winner.tuple, cands,
        confidence: winner.confidence ?? match.confidence ?? match.best.confidence,
        accepted: match.accepted === true, printing: { state: winner.printingState ?? match.best.printing?.state } }) : null;
      return { match, cands, winner, update };
    };

    // The image scanner suppresses overlapping quads and returns reading order.
    // Preserve distinct pockets, even when they contain the same product.
    const binderCards = (result, sourcePack, images) => {
      const cards = [], prefix = 'data:image/jpeg;base64,';
      const usable = jpeg => typeof jpeg === 'string' && jpeg.startsWith(prefix) &&
        jpeg.length > prefix.length && jpeg.length <= prefix.length + 80_000;
      if (!Array.isArray(result?.cards) || ![result.w, result.h].every(n => Number.isFinite(n) && n > 0)) return cards;
      for (const detected of result.cards.slice(0, 20)) {
        const q = detected?.quad;
        if (!Array.isArray(q) || q.length !== 4 || !q.every(p => Array.isArray(p) && p.length === 2 && p.every(Number.isFinite))) continue;
        const { update } = photoMatch(sourcePack, detected);
        if (!update?.candidates?.length || update.confidence < 50) continue;
        // A worker thumbnail can be missing or fall back to PNG in WebKit.
        // Re-crop that pocket from this frozen page if a JPEG is unavailable.
        let jpeg = detected.thumb && images.thumbUrl(detected.thumb, 0.82);
        if (!usable(jpeg)) jpeg = images.quadJpeg(still, q, result.w, result.h, 60_000);
        if (!usable(jpeg)) continue;
        cards.push({ ...update, nonce: config.nonce, quad: q, capturedImageBase64: jpeg.slice(prefix.length) });
      }
      return cards;
    };
    const freezePhoto = maxSide => {
      // Copy pixels before stopping tracks. The canvas holds the oriented frame
      // and its JPEG export has no source file EXIF or location metadata.
      const w = video.videoWidth, h = video.videoHeight;
      if (!Number.isFinite(w) || !Number.isFinite(h) || w < 2 || h < 2 || video.readyState < 2) throw new Error('No frame');
      const scale = Math.min(1, maxSide / Math.max(w, h));
      still.width = Math.max(1, Math.floor(w * scale)); still.height = Math.max(1, Math.floor(h * scale));
      const context = still.getContext('2d', { alpha: false });
      if (!context) throw new Error('No canvas');
      context.drawImage(video, 0, 0, still.width, still.height); still.hidden = false; still.style.display = 'block';
    };
    const encodePhotoJPEG = (binder, overview = false) => {
      const maxSide = overview ? 1024 : binder ? 2048 : 1600;
      const limit = overview ? 480_000 : binder ? 1_600_000 : 800_000;
      const prefix = 'data:image/jpeg;base64,';
      let resized = null;
      try {
        if (still.width < 2 || still.height < 2) return null;
        let image = still;
        const scale = maxSide / Math.max(still.width, still.height);
        if (scale < 1) {
          resized = document.createElement('canvas');
          resized.width = Math.floor(still.width * scale); resized.height = Math.floor(still.height * scale);
          const context = resized.getContext('2d', { alpha: false });
          if (!context) return null;
          context.imageSmoothingQuality = 'high';
          context.drawImage(still, 0, 0, resized.width, resized.height);
          image = resized;
        }
        for (const quality of [0.87, 0.70]) {
          const url = image.toDataURL('image/jpeg', quality);
          if (url.startsWith(prefix) && url.length > prefix.length && url.length <= prefix.length + limit) {
            return url.slice(prefix.length);
          }
        }
        return null;
      } catch { return null; }
      finally { if (resized) { resized.width = resized.height = 1; resized.remove(); } }
    };
    prepareHostedPhoto = (expectedNonce, binder, reuseStill) => {
      if (!running || expectedNonce !== config.nonce || typeof binder !== 'boolean' || typeof reuseStill !== 'boolean' ||
          captureMode !== 'photo' || !eligible() || starting || photoOperation || textCapture || priceTagCaptureEnabled) return false;
      if (reuseStill) {
        if (!['ready', 'noMatch'].includes(photoState) || photoFramingRequested || !photoStill ||
            photoStill.generation !== photoGeneration || photoStill.binder !== binder) return false;
        const jpeg = encodePhotoJPEG(binder);
        return jpeg ? { kind: 'hostedPhoto', nonce: config.nonce, binder, jpeg } : false;
      }
      if (!photoFramingRequested || !stream || photoState !== 'framing') return false;
      photoGeneration++; photoStill = null; photoFramingRequested = false;
      pending = null; held = false; awaitingRemoval = false; clearManualAttempt();
      photoState = 'processing'; photoRestState = 'failed';
      try {
        freezePhoto(binder ? 2048 : 1600);
        stopCamera(true);
        const jpeg = encodePhotoJPEG(binder);
        if (!jpeg) { photoState = 'failed'; return false; }
        held = true; heldRef = null;
        photoState = photoRestState = 'ready';
        return { kind: 'hostedPhoto', nonce: config.nonce, binder, jpeg };
      } catch {
        stopCamera(true); photoState = 'failed'; return false;
      }
    };
    capturePhoto = async (expectedNonce, { binder = false, includePreview = false, allowPageWithoutTags = false }) => {
      // Native Binder inventory may request one local page without sticker reads.
      // Keep the tag setting for single shots and the restriction on hosted photos.
      if (binder && priceTagCaptureEnabled && !allowPageWithoutTags) return false;
      if (!running || expectedNonce !== config.nonce || captureMode !== 'photo' || !eligible() || starting ||
          photoOperation || !photoFramingRequested || !stream || photoState !== 'framing' || !backend || !imageCandidates) return false;
      const token = ++photoGeneration, sourcePack = pack, owner = { backend, cancelled: false }; photoOperation = owner;
      let bitmap = null;
      photoFramingRequested = false; pending = null; held = false; awaitingRemoval = false;
      clearManualAttempt(); post({ kind: 'hide' });
      try {
        freezePhoto(2048);
        photoStill = priceTagCaptureEnabled ? null : { generation: token, binder };
        stopCamera(true); emitPhotoState('processing'); report(binder ? 'Finding cards on this page…' : 'Scanning photo…');
        bitmap = await createImageBitmap(still);
        if (!photoCurrent(token, sourcePack)) return false;
        const result = await owner.backend.scanImage(bitmap, { maxCards: binder ? 20 : 1 });
        // The backend owns/closes the submitted bitmap. close() below is also
        // safe on a detached bitmap and covers a backend throwing before transfer.
        if (!photoCurrent(token, sourcePack)) return false;
        if (binder) {
          const images = await import('/newscanplus/assets/js/app/desk-images.js');
          if (!photoCurrent(token, sourcePack) || (priceTagCaptureEnabled && !allowPageWithoutTags)) return false;
          const cards = binderCards(result, sourcePack, images);
          // Consecutive scan events can coalesce. Return one page directly to
          // the current shutter command and let native review own the queue.
          held = cards.length > 0; heldRef = null;
          photoState = photoRestState = held ? 'ready' : 'noMatch';
          // One bounded, metadata-free preview shared by the whole review.
          // A failed preview export still allows ordered per-card review.
          const preview = held ? encodePhotoJPEG(true, true) : null;
          return { kind: 'binderPage', nonce: config.nonce, cards, w: result?.w, h: result?.h,
            ...(preview ? { preview } : {}) };
        }
        const detected = result?.cards?.[0];
        const { match, cands, winner, update } = photoMatch(sourcePack, detected);
        if (!update?.candidates?.length || update.confidence < 50) {
          emitPhotoState('noMatch'); report('No clear match. Take another photo or search manually.'); return true;
        }
        const reviewing = refine({ ref: winner.tuple, cands }, update,
          { source: still, quad: detected.quad, w: result.w, h: result.h });
        if (reviewing && (!(await reviewing) || !photoCurrent(token, sourcePack))) return false;
        // A finite still-image pass is its own observation. Do not synthesize
        // repeated live frames or raise acceptance/confidence from a single image.
        held = true; heldRef = update.candidates[0].ref;
        heldScan = { at: clock(), fields: scanMetadata({ matchDistance: match.best.d, matchGap: match.gap }) };
        if (priceTagCaptureEnabled) {
          const jpeg = priceTagImage({ source: still, quad: detected.quad, w: result.w, h: result.h });
          if (jpeg) update.priceTagImageBase64 = jpeg;
        } else if (includePreview && photoStill?.generation === token) {
          const jpeg = encodePhotoJPEG(false);
          if (jpeg) update.capturedImageBase64 = jpeg;
        }
        diagnostic('recognition_snapshot', issueFields());
        emitPhotoState('ready'); post(update); report('Photo ready for review.'); return true;
      } catch (_) {
        if (!photoCurrent(token, sourcePack)) return false;
        if (binder) {
          stopCamera(true); photoState = photoRestState = 'failed';
          return false;
        }
        stopCamera(true); emitPhotoState('failed'); report('Photo could not be scanned. Take another photo or search manually.'); return true;
      } finally {
        try { bitmap?.close(); } catch (_) { /* Detached/closed bitmaps own no pixels. */ }
        if (photoOperation === owner) photoOperation = null;
      }
    };
    retakePhoto = async expectedNonce => {
      if (!running || expectedNonce !== config.nonce || captureMode !== 'photo' || photoOperation || startupFailed) return false;
      if (photoFramingRequested) {
        // A rejected local JPEG command may leave the existing preview in
        // framing while Swift has moved to failure. Acknowledge the real state.
        if (photoState === 'framing' && stream && !starting && eligible()) emitPhotoState('framing');
        return true;
      }
      cancelPhoto(); photoFramingRequested = true;
      held = false; heldRef = removalRef = null; awaitingRemoval = false; pending = null; clearManualAttempt();
      post({ kind: 'hide' }); backend?.reset?.();
      // Native review dismissal can lead the foreground/visibility event.
      // Keep the reframe intent while hidden, cooling, or in manual search.
      if (!eligible() || starting) {
        resumeRequested = true;
        emitPhotoState(cooling() ? 'cooling' : 'off');
        return true;
      }
      if (stream) { clearStill(); emitPhotoState('framing'); return true; }
      emitPhotoState('off');
      await button.onclick({ warmPhoto: true });
      // A camera startup error has its own typed failure diagnostic.
      return true;
    };
    holdPhotoReview = expectedNonce => {
      if (!running || expectedNonce !== config.nonce || captureMode !== 'photo') return false;
      photoFramingRequested = false; resumeRequested = false; photoRestState = 'ready';
      cancelPhoto(); clearStill(); held = true; pending = null;
      stopCamera(true);
      emitPhotoState(cooling() ? 'cooling' : 'ready');
      return true;
    };
    const selectPhotoDeviceOnMountedPreview = async mounted => {
      const generation = photoGeneration;
      const id = preferredPhotoLabel && !checkedPhotoDevices ? await discoverPhotoDevice() : preferredPhotoDevice;
      if (generation !== photoGeneration || !eligible() || stream !== mounted || captureMode !== 'photo' || !photoFramingRequested) return;
      preferredPhotoDevice = id; checkedPhotoDevices = true;
      const settings = cameraSettings(videoTrack(mounted));
      const differentRear = lastRearDevice && (settings.facingMode === 'user' || (settings.deviceId && settings.deviceId !== lastRearDevice));
      if (id ? !isPreferredPhotoDevice(mounted, id) : differentRear) {
        stopCamera(); await button.onclick({ warmPhoto: true });
      } else {
        rememberPhotoCamera(mounted); updateCameraWorkload(); clearStill(); emitPhotoState('framing');
      }
    };
    setCaptureMode = (mode, expectedNonce) => {
      if (!running || expectedNonce !== config.nonce || !['live', 'photo'].includes(mode)) return false;
      if (mode === captureMode) return true;
      cancelPhoto(); clearStill(); stopRecognition(); backend?.reset?.();
      captureMode = mode; photoFramingRequested = mode === 'photo';
      if (mode === 'live') { cancelDeviceLookup?.(); cancelPreviewWait?.(); }
      held = false; heldRef = removalRef = ambiguousRefs = null; awaitingRemoval = false; pending = null; clearManualAttempt(); post({ kind: 'hide' });
      // Retire a pending generic Live acquisition before Photo selects its lens.
      if (mode === 'photo' && (preferredPhotoLabel || lastRearDevice)) {
        if (starting) stopCamera();
        else if (stream && eligible()) {
          emitPhotoState('off'); void selectPhotoDeviceOnMountedPreview(stream); return true;
        }
      } else if (mode === 'photo' && stream && !starting && eligible()) {
        rememberPhotoCamera(stream);
      }
      if (mode === 'photo') emitPhotoState(cooling() ? 'cooling' : stream && !starting ? 'framing' : 'off');
      else emitPhotoState('off');
      if (eligible() && !starting) {
        if (stream && beginLoop && backend) { if (recognitionEligible()) stopLoop = beginLoop(); updateCameraWorkload(); }
        else void button.onclick();
      } else if (!startupFailed) {
        resumeRequested = true;
      }
      return true;
    };
    // These remain safe even if a restored photo review needs no camera startup.
    resetRecognition = () => {
      cancelTextCapture();
      if (captureMode !== 'photo') return;
      photoStill = null;
      held = false; heldRef = null; pending = null; post({ kind: 'hide' }); emitPhotoState(photoRestState);
    };
    releaseReview = () => {
      if (captureMode !== 'photo') return;
      held = false; heldRef = null; pending = null; awaitingRemoval = false;
      if (!photoFramingRequested && !photoOperation) emitPhotoState(photoRestState);
    };
    report('Ready. Saved databases are reused; the first download may be large.');
    button.onclick = async (options = {}) => {
      if (starting || !running) return;
      if (cooling()) { thermalResumePending = true; report(coolingMessage); return; }
      if (!foreground || document.hidden) { thermalResumePending = true; return; }
      starting = true; startupFailed = false; button.disabled = true; button.hidden = true;
      let stage = 'modules', began = clock(), lastStats = -Infinity, acquisitionGeneration;
      diagnostic('startup_started');
      try {
        if (!(options.warmPhoto && captureMode === 'photo' && cameraModules && backend && backendPack === pack)) {
          report('Loading scanner modules…');
          const base = '/newscanplus/assets/js/';
          const [packs, backends, overlays, quick, shared, imageResults] = await Promise.all([
            import(base + 'core/pack.js'), import(base + 'app/scan-backends.js'), import(base + 'core/overlay.js'),
            import(base + 'app/quickscan.js'), import(base + 'app/shared.js'), import(base + 'app/desk-results.js')
          ]);
          if (!running) { pack = null; return; }
          diagnostic('modules_ready', { elapsedMS: clock() - began });
          shared.useScope('price'); imageCandidates = imageResults.candidatesFrom;
          if (!pack || options.refreshDatabase) {
            stage = 'pack'; began = clock();
            report(options.refreshDatabase ? 'Checking for database updates…' : 'Opening saved game database…');
            let packStats = null;
            pack = await packs.loadPack(config.game, (loaded, total, stats) => {
              if (!running) return;
              if (stats) packStats = { ...stats };
              if (stats?.downloaded === 0 && stats?.total === 0) report('Using saved game database');
              else report(stats?.label || `Downloading database: ${Math.round(100 * loaded / Math.max(1, total))}%`);
            }, { cacheFirst: !options.refreshDatabase });
            if (!running) { pack = null; return; }
            const cachedShards = (packStats?.cachedHashShards || 0) + (packStats?.cachedMetaShards || 0);
            const cacheFields = {
              downloadedBytes: Number.isFinite(packStats?.downloaded) ? packStats.downloaded : 0,
              cachedShards,
              cacheState: ['ok', 'failed', 'unavailable'].includes(packStats?.cache) ? packStats.cache : 'unknown',
              cacheSource: !packStats ? 'unknown' : !packStats.downloaded ? 'cache' : cachedShards ? 'mixed' : 'download',
              storagePersisted: packStats?.storage?.persisted === true,
              cacheBackend: packStats?.cacheBackend === 'native' ? 'native' : 'indexeddb'
            };
            diagnostic('pack_ready', { elapsedMS: clock() - began, ...cacheFields });
            cacheWarning = ['failed', 'unavailable'].includes(cacheFields.cacheState);
            if (cacheWarning) diagnostic('pack_cache_warning', cacheFields);
          }
          stage = 'backend'; began = clock();
          if (!backend) { backend = await backends.createBackend(); backendPack = null; }
          if (!running) { backend.dispose(); return; }
          if (backendPack !== pack) { backend.setPack(pack); backendPack = pack; }
          diagnostic('backend_ready', { elapsedMS: clock() - began, backend: backend.kind });
          cameraModules = { overlays, quick };
        }
        const { overlays, quick } = cameraModules;
        if (!eligible()) { if (cooling()) { report(coolingMessage); if (captureMode === 'photo') emitPhotoState('cooling'); } return; }
        if (captureMode === 'photo' && !photoFramingRequested) {
          emitPhotoState(photoRestState); diagnostic('scanner_ready');
          button.hidden = true; report('Take another photo when you are ready.'); return;
        }
        stage = 'camera'; began = clock(); diagnostic('camera_requested');
        report(rear() ? 'Starting rear camera…' : 'Starting front camera…');
        acquisitionGeneration = cameraGeneration;
        const currentCamera = () => acquisitionGeneration === cameraGeneration && eligible() && (captureMode !== 'photo' || photoFramingRequested);
        const acquisitionFPS = previewFPS();
        let verifiedDeviceID = null;
        const matchesSelection = camera => {
          if (wrongFacing(camera)) return false;
          if (!verifiedDeviceID) return true;
          // A device-only retry needs positive evidence before playback and again
          // before recognition. Reject conflicting IDs even if facingMode agrees.
          const { deviceId } = cameraSettings(videoTrack(camera));
          return deviceId ? deviceId === verifiedDeviceID : detectedFacing(camera) === cameraFacing;
        };
        const acquire = async (deviceID, exact) => {
          const constraints = { facingMode: { exact: cameraFacing }, width: { ideal: 1920 }, height: { ideal: 1080 },
            frameRate: { ideal: acquisitionFPS, max: acquisitionFPS } };
          if (deviceID) constraints.deviceId = exact ? { exact: deviceID } : { ideal: deviceID };
          let triedGeneric = !deviceID, triedReplacement = false;
          const rejected = new Set();
          const dropDeviceHint = () => {
            delete constraints.deviceId;
            preferredPhotoDevice = lastRearDevice = null;
            triedGeneric = true;
          };
          while (currentCamera()) {
            try {
              const opening = navigator.mediaDevices.getUserMedia({ audio: false, video: { ...constraints } });
              const acquired = options.recovering || verifiedDeviceID ? await boundedRecovery(opening) : await opening;
              if (!currentCamera()) { acquired.getTracks().forEach(t => t.stop()); return null; }
              const settings = cameraSettings(videoTrack(acquired));
              if (!matchesSelection(acquired)) {
                cameraEvent('wrong_facing', acquired);
                acquired.getTracks().forEach(t => t.stop());
                if (verifiedDeviceID) throw wrongCamera;
                rejected.add(settings.deviceId);
                if (!triedGeneric) {
                  rejected.add(deviceID);
                  dropDeviceHint();
                  continue;
                }
                // Permission may have revealed the correct camera's name.
                // Try one unambiguous replacement, never relax the side.
                const id = triedReplacement ? null : await discoverDevice(labels[cameraFacing], rejected);
                if (!currentCamera()) return null;
                if (!id) throw wrongCamera;
                triedReplacement = true;
                constraints.deviceId = { exact: id };
                continue;
              }
              if (constraints.deviceId?.exact && settings.deviceId && settings.deviceId !== constraints.deviceId.exact) preferredPhotoDevice = null;
              return acquired;
            } catch (error) {
              if (!currentCamera()) return null;
              const failure = cameraFailureKind(error, 'camera');
              if (verifiedDeviceID || !['constraints', 'not_found'].includes(failure)) throw error;
              // WebKit may omit the offending constraint. Release only the
              // frame-rate ceiling first, keeping the requested direction exact.
              if (failure === 'constraints' && (!error.constraint || error.constraint === 'frameRate') && constraints.frameRate.max) {
                constraints.frameRate = { ideal: acquisitionFPS };
              } else if (!triedGeneric && (failure === 'not_found' || !error.constraint || ['deviceId', 'facingMode'].includes(error.constraint))) {
                // A remembered camera can disappear. Relax this hint once;
                // permission and hardware failures still use normal recovery.
                if (failure === 'not_found' || error.constraint === 'deviceId') rejected.add(deviceID);
                dropDeviceHint();
                checkedPhotoDevices = false;
              } else if (rear() && (failure === 'not_found' || !error.constraint || error.constraint === 'facingMode')) {
                // Some rear cameras cannot satisfy exact facingMode. Try one
                // exact device identified by a unique native rear name instead.
                // Never request an unconstrained camera or guess by list order.
                const names = labels.environment.filter(label => !labels.user.includes(label));
                const id = await discoverDevice(names, rejected);
                if (!currentCamera()) return null;
                if (!id) throw error;
                verifiedDeviceID = id;
                delete constraints.facingMode;
                constraints.deviceId = { exact: id };
                constraints.frameRate = { ideal: acquisitionFPS };
              } else throw error;
            }
          }
          return null;
        };
        const choosePhotoDevice = captureMode === 'photo' && preferredPhotoLabel && !checkedPhotoDevices;
        if (choosePhotoDevice) {
          const id = await discoverPhotoDevice();
          if (!currentCamera()) return;
          preferredPhotoDevice = id; checkedPhotoDevices = !!id;
        }
        const previousRearDevice = lastRearDevice;
        const photoDevice = captureMode === 'photo' ? (preferredPhotoDevice || previousRearDevice) : null;
        const lookupAfterGrant = choosePhotoDevice && !preferredPhotoDevice;
        const selectedDevice = explicitCameraSelection && !photoDevice ? await discoverDevice(labels[cameraFacing]) : null;
        if (!currentCamera()) return;
        let captured = await acquire(photoDevice || selectedDevice, !!(preferredPhotoDevice || selectedDevice));
        if (!captured) return;
        if (!currentCamera()) { captured.getTracks().forEach(t => t.stop()); return; }
        // Before the initial grant, WebKit may conceal all camera names. Keep
        // the authorized provisional track stoppable during the second lookup.
        if (captureMode === 'photo' && lookupAfterGrant && !verifiedDeviceID) {
          provisionalCamera = captured;
          const id = await discoverPhotoDevice();
          if (provisionalCamera !== captured) return;
          if (!currentCamera()) { provisionalCamera = null; captured.getTracks().forEach(t => t.stop()); return; }
          provisionalCamera = null; preferredPhotoDevice = id; checkedPhotoDevices = true;
          if (captureMode === 'photo' && id && !isPreferredPhotoDevice(captured, id)) {
            captured.getTracks().forEach(t => t.stop());
            captured = await acquire(id, true);
            if (!captured) return;
          }
        }
        if (!currentCamera()) { captured.getTracks().forEach(t => t.stop()); return; }
        diagnostic('camera_acquired', { elapsedMS: clock() - began });
        stage = 'video'; began = clock();
        stream = captured;
        for (const track of stream.getTracks()) track.addEventListener?.('ended', () => {
          if (stream !== captured) return;
          interruptPreview();
        }, { once: true });
        video.srcObject = stream;
        if (options.recovering || verifiedDeviceID) await boundedRecovery(video.play());
        else await video.play();
        if (!currentCamera() || stream !== captured) {
          if (stream === captured) stopCamera(cooling());
          return;
        }
        if (!matchesSelection(captured)) {
          cameraEvent('wrong_facing', captured);
          throw wrongCamera;
        }
        const playback = { elapsedMS: clock() - began };
        if (captureMode === 'photo') {
          const settings = cameraSettings(videoTrack(captured));
          const hasRearID = settings.facingMode === 'environment' && typeof settings.deviceId === 'string' && !!settings.deviceId;
          playback.captureMode = 'photo';
          playback.photoLens = 'system_selected';
          if (preferredPhotoDevice && isPreferredPhotoDevice(captured, preferredPhotoDevice)) playback.photoLens = 'native_preferred';
          else if (previousRearDevice && settings.deviceId === previousRearDevice && settings.facingMode !== 'user') playback.photoLens = 'previous_rear';
          else if (previousRearDevice && hasRearID) playback.photoLens = 'different_rear';
        }
        diagnostic('video_playing', playback);
        deliveryPlaybackStream = captured;
        updateCameraWorkload();
        startDelivery(captured);
        if (captureMode === 'photo') {
          const ready = await waitForPhotoPreview(captured);
          if (!currentCamera() || stream !== captured) return;
          if (!ready && captureMode === 'photo') throw new Error('No fresh camera preview. Retry Scanner.');
        }
        if (captureMode === 'photo') rememberPhotoCamera(captured);
        stage = 'scan';
        overlay = overlays.createOverlay(canvas, { fit: 'cover' });
        // The camera outlines a detection; only the candidate sheet names a card.
        // Avoid flashing an upstream tentative name or cached NM price over video.
        const scanOverlay = {
          setSource: (...args) => overlay?.setSource(...args),
          clear: () => overlay?.clear(),
          draw: options => { if (options?.quad) observeCard(); overlay?.draw({ ...options, label: null }); }
        };
        beginLoop = () => {
          const generation = ++loopGeneration;
          const current = () => recognitionEligible() && generation === loopGeneration;
          let tentative = null;
          const isRemovedRef = ref => ref === removalRef || ambiguousRefs?.includes(ref) === true;
          const publishReview = (settledCard, reviewFrame, nearTie = null) => {
            if (awaitingRemoval) endRemovalWait();
            held = true;
            heldRef = settledCard.ref;
            ambiguousRefs = nearTie;
            suggestedRef = null;
            heldScan = latestScan ? { at: latestScan.at, fields: { ...latestScan.fields } } : null;
            if (priceTagCaptureEnabled) {
              const jpeg = priceTagImage(reviewFrame);
              if (jpeg) settledCard.result.priceTagImageBase64 = jpeg;
            }
            stopRecognition(); updateCameraWorkload();
            const fields = { elapsedMS: clock() - settledCard.since, frames: settledCard.observations };
            if (nearTie) diagnostic('ambiguous_review', fields);
            diagnostic('recognition_settled', fields);
            diagnostic('recognition_snapshot', issueFields());
            pending = null;
            if (settledCard.thumb) settledCard.result.capturedImageBase64 = settledCard.thumb.slice('data:image/jpeg;base64,'.length);
            const reviewing = refine({ ...settledCard.view, thumb: settledCard.thumb }, settledCard.result);
            if (!reviewing) post(settledCard.result);
            else {
              const token = loopGeneration;
              reviewing.then(deliver => {
                if (!deliver || !held || !eligible() || token !== loopGeneration) return;
                if (!priceTagCaptureEnabled) delete settledCard.result.priceTagImageBase64;
                post(settledCard.result);
              });
            }
          };
          const liveOverlay = {
            setSource: (...args) => { if (current()) scanOverlay.setSource(...args); },
            clear: () => { if (current()) scanOverlay.clear(); },
            draw: options => { if (current()) scanOverlay.draw(options); }
          };
          return quick.startQuickScan({ verifyLiveCapture: true, video, overlay: liveOverlay, backend, pack, fetchDetails: null, resolveCandidates: false, retainAcceptedBorder: steadyCardBorder,
          ...(resourceMode === 'reduced' ? { frame: reducedFrame } : {}),
          // Retain camera pixels only once registration is close to settling.
          // The JPEG is made only for the frame that actually opens review.
          shouldRetainFrame: () => priceTagCaptureEnabled &&
            ((pending?.observations ?? 0) >= 2 || (tentative?.observations ?? 0) >= (tentative?.weak ? 4 : 2)),
          onTentative: (raw, capture) => {
            if (!current()) return;
            if (capture?.reset) tentative = null;
            const [first, second] = raw?.top || [];
            // Use the engine's closest two real catalog refs and distances. Display ordering
            // can prefer a particular printing, and the runner-up's calibrated score can be low.
            const refs = [pack.refs[first?.i]?.[0], pack.refs[second?.i]?.[0]];
            if (!capture || !Number.isFinite(first?.d) || first.d < 0 || !Number.isFinite(second?.d) ||
                second.d < first.d || raw.hint === 'tilt' || !refs.every(ref => referencePattern.test(ref)) || refs[0] === refs[1]) {
              tentative = null;
              return;
            }
            const score = confidence(raw.confidence);
            const gap = second.d - first.d;
            const weak = score < 50 || first.d > 11.5;
            if (weak ? config.compareWeakMatches !== true || score < 10 || first.d > 15 || gap > 0.5 ||
                       pending?.observations > 0 || !canOfferManualSearch(manualAttempt)
                     : gap > 1.5 || (awaitingRemoval && refs.some(isRemovedRef))) {
              tentative = null;
              return;
            }
            const now = clock();
            if (!tentative || tentative.weak !== weak || now < tentative.last || now - tentative.last > 1000 ||
                !refs.every(ref => tentative.refs.includes(ref))) {
              tentative = { refs, weak, since: now, last: now, observations: 0 };
            }
            tentative.last = now;
            tentative.observations++;
            if (tentative.observations < (weak ? 5 : 3) || now - tentative.since < (weak ? 2000 : 850)) return;
            const view = capture.makeView();
            const result = normalizeView(view);
            const ref = result.candidates?.[0]?.ref;
            if (result.same || result.accepted || !refs.includes(ref)) return;
            const pair = result.candidates.filter(row => refs.includes(row.ref));
            if (pair.length !== 2) return;
            const prepared = capture.prepareReview?.();
            if (capture.prepareReview && !prepared) return;
            const frame = prepared ? prepared.reviewFrame : capture.reviewFrame;
            const jpeg = prepared ? prepared.thumb : capture.makeThumb();
            const thumb = typeof jpeg === 'string' && jpeg.startsWith('data:image/jpeg;base64,') && jpeg.length <= 1_000_000
              ? jpeg : undefined;
            if (weak) {
              result.candidates = pair;
              if (thumb) result.capturedImageBase64 = thumb.slice('data:image/jpeg;base64,'.length);
              if (priceTagCaptureEnabled) {
                const tag = priceTagImage(frame);
                if (tag) result.priceTagImageBase64 = tag;
              }
              offerManualSearch(manualAttempt, { refs, result });
              return;
            }
            publishReview({ ref, result, view, thumb, since: tentative.since, observations: tentative.observations }, frame, refs);
          },
          onShow: (view, reviewFrame, prepareReview) => {
            if (!current() || held || manualPromptPending) return;
            const update = normalizeView(view);
            if (!update.same && !update.candidates?.length) return;
            if (awaitingRemoval) {
              if (update.confidence < 50 ||
                  (!update.same && isRemovedRef(update.candidates[0].ref))) { pending = null; return; }
              if (!removalRef || (update.same && (!pending || isRemovedRef(pending.ref)))) return;
            }
            const now = clock();
            if (!update.same) {
              const ref = update.candidates[0].ref;
              if (!pending || pending.ref !== ref || now - pending.last > 1200) {
                pending = { ref, since: now, observations: 0, last: now, result: update };
              }
              pending.result = update;
              pending.view = view;
            }
            if (!pending) return;
            if (typeof view.thumb === 'string' && view.thumb.startsWith('data:image/jpeg;base64,') && view.thumb.length <= 1_000_000) {
              pending.thumb = view.thumb;
            }
            if (now - pending.last > 1200) { pending.since = now; pending.observations = 0; }
            pending.last = now;
            if (update.confidence < 50) { pending.observations = 0; pending.since = now; return; }
            pending.observations++;
            pending.result.accepted = update.accepted;
            pending.result.confidence = update.confidence;
            // same:true contains no tuples: retain the full candidate snapshot.
            // Require repeated observations, never a timer firing on a stale frame.
            const settled = pending.observations >= 3 && now - pending.since >= (update.accepted ? 600 : 1500);
            if (!settled || update.confidence < 50) return;
            // Another card can replace the saved one without an empty frame.
            // Use the normal accepted/guess settling gates for this different
            // full reference; saving must not disable tentative-card review.
            if (prepareReview) {
              const prepared = prepareReview();
              if (!prepared) return;
              pending.thumb = prepared.thumb;
              reviewFrame = prepared.reviewFrame;
            }
            publishReview(pending, reviewFrame);
          }, onHide: () => {
            if (!current()) return;
            if (!held) {
              pending = null; tentative = null;
              // Motion or an expired guess can hide the upstream panel without
              // removing the physical card. Only observed absence or another
              // settled accepted card releases the post-save wait.
              if (!awaitingRemoval && !manualPromptPending) post({ kind: 'hide' });
            }
          },
          onHint: value => { if (current()) report(value); }, onStats: stats => {
            if (!current()) return;
            const now = clock();
            const fields = scanStats(stats);
            if (stats?.evidenceCurrent !== false && awaitingRemoval) {
              if (fields.solid === false) {
                if (removalAbsentSince === null) removalAbsentSince = now;
                else if (now - removalAbsentSince >= 300) endRemovalWait(true);
              } else if (fields.solid === true) removalAbsentSince = null;
            }
            if (stats?.evidenceCurrent !== false && fields.solid === true) observeCard();
            if (!Object.keys(fields).length) return;
            latestScan = { at: now, fields };
            if (fields.borderRetry === true) diagnostic('border_retry', fields);
            if (now - lastStats < 5000) return;
            lastStats = now;
            // Whole-frame quality is sampled only for this five-second event.
            // The callback reads the existing small frame without retaining it.
            let quality = {};
            if (typeof stats.frameQuality === 'function') {
              try {
                const sampled = scanMetadata(stats.frameQuality());
                for (const key of ['meanLuma', 'lumaStd']) if (key in sampled) quality[key] = sampled[key];
              } catch (_) { /* diagnostics must not interrupt recognition */ }
            }
            diagnostic('scan_stats', { ...fields, ...quality });
          } });
        };
        resetRecognition = () => {
          cancelTextCapture();
          if (captureMode === 'photo') { photoStill = null; held = false; pending = null; emitPhotoState(photoRestState); return; }
          clearManualAttempt(); pending = null; held = false; heldRef = removalRef = removalAbsentSince = ambiguousRefs = null; heldScan = null; latestScan = null; awaitingRemoval = false; stopRecognition(); backend?.reset?.();
          if (recognitionEligible() && stream) stopLoop = beginLoop();
          updateCameraWorkload();
        };
        releaseReview = ref => {
          if (captureMode === 'photo') {
            held = false; heldRef = null; pending = null; awaitingRemoval = false;
            if (!photoFramingRequested && !photoOperation) emitPhotoState(photoRestState);
            return;
          }
          if (awaitingRemoval) return;
          clearManualAttempt(); pending = null;
          // A corrected printing can have a different ref from the unchanged
          // physical card's first hash result. Suppress that initial match too.
          removalRef = ref !== suggestedRef && typeof ref === 'string' && referencePattern.test(ref) ? ref : heldRef;
          suggestedRef = null;
          heldRef = null; removalAbsentSince = null;
          held = false; heldScan = null; awaitingRemoval = true;
          // Re-arm full payloads after the frozen review without reopening the
          // mounted, already-authorized camera or reloading the database.
          stopRecognition(); backend?.reset?.();
          if (recognitionEligible() && stream) stopLoop = beginLoop();
          updateCameraWorkload();
        };
        resumeAfterManualSearchPrompt = () => {
          manualPromptPending = false; pending = null;
          // A match reached while the popup was open may now emit only partial
          // same:true updates. Re-arm the loop for a full payload, retaining this
          // attempt's offered flag and the already-authorized camera stream.
          stopRecognition(); backend?.reset?.();
          if (recognitionEligible() && stream) stopLoop = beginLoop();
          updateCameraWorkload();
        };
        if (recognitionEligible()) stopLoop = beginLoop();
        updateCameraWorkload();
        thermalResumePending = false;
        cameraEvent('playing');
        startMonitor(captured, options.recovering === true);
        diagnostic('scanner_ready');
        if (captureMode === 'photo') emitPhotoState('framing');
        button.hidden = true; report(cacheWarning ? 'Camera ready. Database could not be saved; it may download again next time.' : captureMode === 'photo' ? 'Photo Scan ready.' : 'Live camera ready — hold a card steady.'); hint.hidden = true;
      } catch (error) {
        if (!running || (acquisitionGeneration !== undefined && acquisitionGeneration !== cameraGeneration)) return;
        startupFailed = true; resumeRequested = false;
        const cameraFailure = cameraFailureKind(error, stage);
        if (options.recovering) cameraEvent('recovery_failed', stream, cameraFailure);
        else if (stage === 'camera' || stage === 'video') cameraEvent('unavailable', stream, cameraFailure);
        diagnostic('startup_failed', { stage, errorKind: errorKind(error), elapsedMS: clock() - began });
        stopCamera(); backend?.dispose(); backend = null;
        if (captureMode === 'photo') emitPhotoState('failed');
        // Browser camera errors can include device IDs and localized labels.
        const reason = stage === 'camera' || stage === 'video'
          ? cameraFailureText[cameraFailure]
          : text(error?.message) || 'Check your connection and camera permission.';
        report(`Scanner unavailable: ${reason}`);
        button.hidden = false; button.textContent = 'Retry Scanner';
      } finally {
        starting = false; button.disabled = false;
        if (!running || stream) resumeRequested = false;
        if ((resumeRequested || thermalResumePending) && eligible() && !stream && !startupFailed && (captureMode !== 'photo' || photoFramingRequested)) {
          resumeRequested = false;
          await button.onclick({ warmPhoto: captureMode === 'photo' });
        }
      }
    };
    const restartPreview = (facing, recovering) => {
      // Retire only the preview. Keep the database and the post-save removal
      // check, and never carry a physical device hint across a side change.
      stopCamera(true);
      pending = null;
      backend?.reset?.();
      cameraFacing = facing;
      explicitCameraSelection = true;
      preferredPhotoLabel = rear() ? rearPhotoLabel : '';
      preferredPhotoDevice = lastRearDevice = null;
      checkedPhotoDevices = false;
      if (captureMode === 'photo') emitPhotoState('off');
      void button.onclick({ warmPhoto: captureMode === 'photo', recovering });
    };
    const interruptPreview = () => {
      if (config.previewAssist === true && activePreview() && !recoveryUsed) {
        recoveryUsed = true;
        cameraEvent('recovery_started');
        restartPreview(cameraFacing, true);
        return;
      }
      cameraEvent(recoveryUsed ? 'recovery_failed' : 'unavailable', stream, 'playback');
      diagnostic('camera_interrupted');
      recover();
    };
    selectCamera = (facing, expectedNonce) => {
      if (expectedNonce !== config.nonce || !['environment', 'user'].includes(facing) || !activePreview()) return false;
      recoveryUsed = false;
      restartPreview(facing, false);
      return true;
    };
    refreshDatabase = () => {
      if (!eligible() || starting || held) return;
      stopCamera(); pending = null; awaitingRemoval = false;
      backend?.dispose(); backend = null;
      return button.onclick({ refreshDatabase: true });
    };
    if (captureMode === 'photo') emitPhotoState(cooling() ? 'cooling' : (photoFramingRequested ? 'off' : photoRestState));
    if (config.autoStart) await button.onclick();
  }
  globalThis.CardShowBridge = { install, stop: () => dispose(), resetRecognition: () => resetRecognition(), releaseReview: ref => releaseReview(ref), resumeAfterManualSearchPrompt: () => resumeAfterManualSearchPrompt(), comparePossibleMatches: (nonce, id) => comparePossibleMatches(nonce, id), suspendForManualSearch: nonce => suspendForManualSearch(nonce), resumeAfterManualSearch: nonce => resumeAfterManualSearch(nonce), setResourceMode: (mode, nonce, foreground) => setResourceMode(mode, nonce, foreground), setDeliveryDiagnostics: (enabled, nonce) => setDeliveryDiagnostics(enabled, nonce), setPriceTagCapture: (enabled, nonce) => setPriceTagCapture(enabled, nonce), refreshDatabase: () => refreshDatabase(), markScanIssue: reason => markScanIssue(reason), setSteadyCardBorder: enabled => setSteadyCardBorder(enabled), setCaptureMode: (mode, nonce) => setCaptureMode(mode, nonce),
    selectCamera: (facing, nonce) => selectCamera(facing, nonce),
    refocusCamera: (x, y, nonce) => refocusCamera(x, y, nonce),
    capturePhoto: (nonce, includePreview) => capturePhoto(nonce, { includePreview: includePreview === true }),
    captureBinderPage: (nonce, allowPageWithoutTags) => capturePhoto(nonce, { binder: true, allowPageWithoutTags: allowPageWithoutTags === true }),
    prepareHostedPhoto: (nonce, binder, reuseStill) => prepareHostedPhoto(nonce, binder, reuseStill), retakePhoto: nonce => retakePhoto(nonce), holdPhotoReview: nonce => holdPhotoReview(nonce), captureTextImage: (nonce, operationID) => captureTextImage(nonce, operationID), finishTextRecognition: (nonce, operationID, matched) => finishTextRecognition(nonce, operationID, matched), normalizeView };
})();
