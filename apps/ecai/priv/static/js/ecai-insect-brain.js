/** ECAI Insect Lab. Public, self-initialising, bounded browser demo. */
import {createSimulation, verifyTrace, INSECT_SCENARIOS, CURVE, FIXED_DT, INSECT_MODEL_VERSION} from './ecai-insect-model.js';
import {createBrainRenderer, createArenaRenderer, createFallbackRenderer} from './ecai-insect-renderer.js';
import {sha256Hex} from './ecai-math-3d.js';

const instances = new WeakMap();
const NUMBER = new Intl.NumberFormat('en');
const fmt = value => NUMBER.format(value || 0);
const clamp = (value, min, max) => Math.max(min, Math.min(max, value));
const MAX_BYTES = 12 * 1024 * 1024;
const pointLabel = point => point === null ? '𝒪' : `(${point[0]}, ${point[1]})`;
const icon = (name, size = 18) => {
  const paths = {
    play: '<path d="m8 5 11 7-11 7Z"/>', pause: '<path d="M8 5v14M16 5v14"/>',
    reset: '<path d="M3 10a9 9 0 1 1 2 8M3 4v6h6"/>',
    expand: '<path d="M8 3H3v5m13-5h5v5M3 16v5h5m13-5v5h-5"/>',
    download: '<path d="M12 3v12m-5-5 5 5 5-5M4 16v5h16v-5"/>',
    check: '<path d="m5 12 4 4L19 6"/>', info: '<circle cx="12" cy="12" r="9"/><path d="M12 10v7m0-11v1"/>',
    orbit: '<circle cx="12" cy="12" r="3"/><ellipse cx="12" cy="12" rx="10" ry="5" transform="rotate(-35 12 12)"/>',
    arrow: '<path d="M5 12h14m-6-6 6 6-6 6"/>', brain: '<path d="M12 5C6 0 2 6 5 9c-5 4-1 9 3 8 1 4 4 3 4 0V5Zm0 0c6-5 10 1 7 4 5 4 1 9-3 8-1 4-4 3-4 0M7 8l3 3m7-3-3 3M6 14l4-1m8 1-4-1"/>'
  };
  return `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths[name] || paths.info}</svg>`;
};

export function validateBrainData(data) {
  if (!data || data.schema !== 'ecai.insect-brain.v1' || !data.meta) throw new Error('Unsupported anatomy dataset.');
  if (!Array.isArray(data.nodes) || data.nodes.length > 25000 || !Array.isArray(data.edges) || data.edges.length > 100000) throw new Error('Invalid connectome size.');
  const ids = new Set();
  for (const node of data.nodes) {
    if (typeof node.id !== 'string' || ids.has(node.id) || ![node.x, node.y, node.z].every(Number.isFinite)) throw new Error('Invalid neuron coordinates or identifier.');
    ids.add(node.id);
  }
  for (const edge of data.edges) if (!ids.has(edge.source) || !ids.has(edge.target) || !Number.isSafeInteger(edge.weight) || edge.weight < 1) throw new Error('Invalid anatomical connection.');
  if (!Array.isArray(data.morphologies) || data.morphologies.length > 100) throw new Error('Invalid morphology list.');
  let total = 0;
  for (const morphology of data.morphologies) {
    if (typeof morphology.id !== 'string' || !ids.has(morphology.id) || !Array.isArray(morphology.points)) throw new Error('Invalid morphology.');
    total += morphology.points.length;
    for (const [i, point] of morphology.points.entries()) {
      if (point.length !== 4 || !point.slice(0, 3).every(Number.isFinite) || !Number.isInteger(point[3]) || point[3] < -1 || point[3] >= morphology.points.length || point[3] === i) throw new Error('Invalid reconstructed arbor.');
    }
  }
  const pairs = data.synapses?.points;
  if (total > 250000 || !Array.isArray(pairs) || pairs.length > 100000 || !pairs.length) throw new Error('Invalid synapse sample.');
  for (const point of pairs) if (!Array.isArray(point) || point.length !== 6 || !point.every(Number.isFinite)) throw new Error('Invalid measured synaptic site.');
  return data;
}

async function fetchBounded(url, signal, maximum) {
  const response = await fetch(url, {signal, cache: 'no-cache', credentials: 'same-origin', redirect: 'error'});
  if (!response.ok) throw new Error(`Dataset request failed (${response.status}).`);
  if (Number(response.headers.get('content-length')) > maximum) throw new Error('Dataset exceeds the supported size.');
  if (!response.body) throw new Error('The dataset response was empty.');
  const reader = response.body.getReader(), chunks = []; let length = 0;
  try {
    while (true) {
      const {done, value} = await reader.read(); if (done) break;
      length += value.byteLength;
      if (length > maximum) { await reader.cancel(); throw new Error('Dataset exceeds the supported size.'); }
      chunks.push(value);
    }
  } finally { reader.releaseLock(); }
  const buffer = new Uint8Array(length); let offset = 0;
  for (const chunk of chunks) { buffer.set(chunk, offset); offset += chunk.byteLength; }
  return new TextDecoder('utf-8', {fatal: true}).decode(buffer);
}

export async function loadBrainData({signal, embedded, onProgress = () => {}} = {}) {
  const controller = new AbortController();
  const abort = () => controller.abort(signal?.reason);
  if (signal?.aborted) abort(); else signal?.addEventListener('abort', abort, {once: true});
  const timeout = setTimeout(() => controller.abort(), 25000);
  try {
    onProgress('Loading the anatomy manifest…');
    const base = new URL('../data/insect-brain/', import.meta.url);
    const manifest = embedded?.manifest || JSON.parse(await fetchBounded(new URL('manifest.json', base), controller.signal, 256000));
    if (manifest.schema !== 'ecai.insect-brain.manifest.v1' || !/^[a-f0-9]{64}$/.test(manifest.sha256) || manifest.dataset !== `brain-${manifest.sha256}.json` || !Number.isSafeInteger(manifest.byteLength) || manifest.byteLength < 1 || manifest.byteLength > MAX_BYTES) throw new Error('Invalid anatomy manifest.');
    onProgress('Loading measured neurons and synaptic sites…');
    const raw = embedded?.raw || await fetchBounded(new URL(manifest.dataset, base), controller.signal, MAX_BYTES);
    if (new TextEncoder().encode(raw).byteLength !== manifest.byteLength) throw new Error('Anatomy file size does not match its manifest.');
    onProgress('Checking data integrity…');
    const hash = await sha256Hex(raw);
    if (hash !== manifest.sha256) throw new Error('Anatomy checksum mismatch. Refresh the bundled dataset and retry.');
    return {data: validateBrainData(JSON.parse(raw)), manifest, hash};
  } catch (error) {
    if (controller.signal.aborted && !signal?.aborted) throw new Error('The dataset took too long to load. Check the connection and retry.');
    throw error;
  } finally { clearTimeout(timeout); signal?.removeEventListener('abort', abort); }
}

function markup() {
  return `<div class="ib-heading">
    <div><div class="ib-eyebrow"><span class="ib-brand-mark">${icon('brain', 16)}</span>ECAI <span>/</span> EXPERIMENTS</div>
      <h1 id="ibTitle">Insect brain<span class="ib-title-period">.</span></h1>
      <p>Explore measured anatomy. Watch a model navigate.</p></div>
    <div class="ib-heading-actions"><span class="ib-public"><span></span>Interactive demo</span><button type="button" class="ib-button ib-quiet" id="ibAbout">${icon('info', 16)}Data &amp; model</button></div>
  </div>
  <div class="ib-lab" id="ibLab" aria-busy="true">
    <div class="ib-lab-top"><div class="ib-specimen"><span class="ib-specimen-mark">01</span><div><strong>Drosophila melanogaster</strong><span>JANELIA HEMIBRAIN <b>·</b> CONNECTOME EXPLORER</span></div></div><span class="ib-running" id="ibRunStatus"><i></i>INITIALIZING</span></div>
    <div class="ib-stat-strip" aria-label="Displayed anatomy"><div><strong id="ibSiteCount">—</strong><span>Measured synaptic sites</span></div><div><strong id="ibNeuronCount">—</strong><span>Selected neurons</span></div><div><strong id="ibEdgeCount">—</strong><span>Directed connections</span></div><div><strong id="ibArborCount">—</strong><span>Reconstructed arbors</span></div></div>
    <div class="ib-workspace">
      <div class="ib-anatomy">
        <div class="ib-viewport" id="ibViewport">
          <canvas id="ibBrainCanvas" tabindex="0" role="img" aria-label="Interactive 3D hemibrain anatomy. Drag to orbit, scroll to zoom, or use arrow keys and plus/minus. Home resets the view."></canvas>
          <div class="ib-viewport-heading"><span class="ib-micro">ANATOMY</span><strong>Inside the hemibrain</strong><span id="ibViewCaption">Measured synapses &amp; traced neurons</span></div>
          <div class="ib-viewport-tools"><button type="button" class="ib-icon-button" id="ibOrbit" aria-label="Auto orbit" aria-pressed="true" title="Auto orbit">${icon('orbit')}</button><button type="button" class="ib-icon-button" id="ibResetView" aria-label="Reset camera" title="Reset camera">${icon('reset')}</button><button type="button" class="ib-icon-button" id="ibFullscreen" aria-label="Expand anatomy viewer" title="Expand viewer">${icon('expand')}</button></div>
          <div class="ib-loading" id="ibLoading" role="status"><div class="ib-loader-mark">${icon('brain', 38)}</div><strong id="ibLoadTitle">Preparing the specimen</strong><span id="ibLoadText">Loading the anatomy manifest…</span><button type="button" id="ibRetry" class="ib-button ib-primary" hidden>Retry loading</button></div>
          <div class="ib-neuron-label" id="ibNeuronLabel" hidden><i></i><div><span>SELECTED NEURON</span><strong id="ibSelectedType">All traced arbors</strong><code id="ibSelectedId"></code></div></div>
          <div class="ib-viewport-footer"><span class="ib-drag-hint">${icon('orbit', 13)}Drag to orbit <span>·</span> Scroll to zoom</span><span class="ib-renderer" id="ibRenderer">3D RENDERER</span></div>
        </div>
        <div class="ib-layer-bar"><div class="ib-layer-options" aria-label="Anatomy layers"><label><input type="checkbox" data-layer="sites" checked><i class="ib-dot-sites"></i>Synapses</label><label><input type="checkbox" data-layer="arbors" checked><i class="ib-dot-arbors"></i>Arbors</label><label title="Straight lines between sampled neuron reference positions; not axon trajectories"><input type="checkbox" data-layer="connections"><i class="ib-dot-connections"></i>Connections</label><label title="Illustrative signal animation, not recorded neural activity"><input type="checkbox" data-layer="activity" checked><i class="ib-dot-activity"></i>Signals</label></div><label class="ib-quality"><span class="ib-sr-only">Rendering quality</span><select id="ibQuality"><option value="auto">Auto quality</option><option value="high">High quality</option><option value="low">Low power</option></select></label></div>
        <div class="ib-anatomy-detail"><label for="ibNeuronSelect">Inspect an arbor</label><select id="ibNeuronSelect"><option value="">All reconstructed neurons</option></select><span class="ib-detail-meta" id="ibDataState">Checking provenance</span></div>
      </div>
      <aside class="ib-side">
        <section class="ib-arena-card" aria-labelledby="ibArenaTitle"><div class="ib-panel-heading"><div><span class="ib-micro">BEHAVIOR</span><h2 id="ibArenaTitle">A world to navigate</h2></div><div class="ib-arena-tools"><span class="ib-model-tag">MODELED</span><button type="button" class="ib-icon-button" id="ibArenaExpand" aria-label="Expand behavior arena" title="Expand behavior arena">${icon('expand', 14)}</button></div></div><div class="ib-arena" id="ibArenaViewport"><canvas id="ibArenaCanvas" role="img" aria-label="An illustrative fly controller navigating a circular arena. Click to set a heading cue; equivalent controls are below."></canvas><div class="ib-arena-key"><span><i></i>Food cue</span><span><i></i>Home</span><span><i></i>Path</span></div></div><div class="ib-arena-caption"><span id="ibPhase">Seeking food</span><span id="ibDistance">0.00 units</span></div></section>
        <section class="ib-compass-panel" aria-labelledby="ibCompassTitle"><div class="ib-panel-heading"><div><span class="ib-micro">INTERNAL COMPASS</span><h2 id="ibCompassTitle">Heading representation</h2></div><strong class="ib-heading-value" id="ibHeading">036<span>°</span></strong></div><div class="ib-compass-row"><svg id="ibCompass" viewBox="0 0 140 140" role="img" aria-label="Model heading compass"><circle cx="70" cy="70" r="58" fill="none" stroke="#263e48"/><circle cx="70" cy="70" r="39" fill="none" stroke="#1b303b"/><g id="ibCompassBins"></g><path id="ibCompassNeedle" d="M70 70L106 70" stroke="#8be4d2" stroke-width="2"/><circle cx="70" cy="70" r="4" fill="#c4f1e7"/><text x="70" y="12" text-anchor="middle">270°</text><text x="128" y="74" text-anchor="middle">0</text><text x="70" y="137" text-anchor="middle">90°</text></svg><div class="ib-compass-copy"><span class="ib-micro">CURVE POINT</span><code id="ibCurvePoint">(—, —)</code><span class="ib-formula">P<sub>θ</sub> = [θ]G</span><span class="ib-state-check" id="ibCurveCheck">${icon('check', 13)}On curve</span></div></div></section>
        <section class="ib-senses" aria-labelledby="ibSensesTitle"><div class="ib-panel-heading"><h2 id="ibSensesTitle">Sensory drive</h2><span class="ib-muted">MODEL SIGNALS</span></div><div class="ib-sense"><span>Left antenna</span><div><i id="ibSenseLeft"></i></div><b id="ibSenseLeftValue">0.00</b></div><div class="ib-sense"><span>Right antenna</span><div><i id="ibSenseRight"></i></div><b id="ibSenseRightValue">0.00</b></div><div class="ib-sense ib-odor"><span>Odor intensity</span><div><i id="ibSenseOdor"></i></div><b id="ibSenseOdorValue">0.00</b></div></section>
      </aside>
    </div>
    <div class="ib-controls">
      <div class="ib-playback"><button type="button" class="ib-play" id="ibPlay" aria-label="Pause simulation" disabled>${icon('pause')}</button><button type="button" class="ib-icon-button" id="ibReset" aria-label="Reset simulation" title="Reset simulation" disabled>${icon('reset')}</button><div class="ib-time"><strong id="ibTime">00:00.0</strong><span id="ibTick">STEP 000000</span></div><label class="ib-speed"><span class="ib-sr-only">Playback speed</span><select id="ibSpeed"><option value="0.5">0.5×</option><option value="1" selected>1× speed</option><option value="2">2× speed</option></select></label></div>
      <div class="ib-scenario-control"><label for="ibScenario">EXPERIMENT</label><select id="ibScenario"><option value="foraging">Odor-guided foraging</option><option value="landmark">Visual orientation</option><option value="homing">Path integration</option></select></div>
      <div class="ib-seed-control"><label for="ibSeed">SEED</label><input id="ibSeed" type="number" min="0" max="4294967295" step="1" value="1729" aria-label="Simulation seed"></div>
    </div>
    <div class="ib-experiment-bar"><div class="ib-experiment-description"><span class="ib-micro">TRY AN INPUT</span><p id="ibScenarioDescription">Adjust the odor cue and watch the controller respond.</p></div><label class="ib-stimulus"><span>Odor strength <b id="ibOdorValue">100%</b></span><input id="ibOdor" type="range" min="0" max="200" step="5" value="100"></label><label class="ib-stimulus"><span>Heading cue <b id="ibAngleValue">Auto</b></span><input id="ibAngle" type="range" min="0" max="359" step="1" value="0"></label><button type="button" class="ib-button ib-quiet" id="ibAutoCue">Auto cue</button><label class="ib-toggle"><input id="ibLandmark" type="checkbox" checked><span></span>Landmark</label></div>
    <div class="ib-evidence-bar"><div class="ib-evidence-status"><span class="ib-evidence-icon">${icon('check', 16)}</span><div><strong id="ibCheckCount">Ready for state checks</strong><span id="ibCheckDetail">Exact group arithmetic · reproducible model</span></div></div><div class="ib-evidence-actions"><button type="button" class="ib-button ib-quiet" id="ibVerify" disabled>${icon('check', 15)}Verify replay</button><button type="button" class="ib-button ib-export" id="ibExport" disabled>${icon('download', 15)}Export evidence</button></div></div>
  </div>
  <div class="ib-footnote"><span><i></i>Measured anatomy <b>+</b> illustrative behavior</span><span>Hemibrain v1.2 · CC BY 4.0 · HHMI Janelia / FlyEM</span></div>
  <div class="ib-toast" id="ibToast" role="status" aria-live="polite" hidden></div>
  <dialog class="ib-dialog" id="ibInfoDialog" aria-labelledby="ibInfoTitle"><div class="ib-dialog-header"><div><span class="ib-eyebrow">DATA &amp; MODEL</span><h2 id="ibInfoTitle">What you are seeing</h2></div><button type="button" class="ib-icon-button" id="ibCloseInfo" aria-label="Close data and model details">×</button></div><div class="ib-dialog-body">
    <h3>Measured anatomy</h3><p>The 3D view uses a sampled set of synaptic sites from Janelia’s hemibrain volume, genuine directed connections between selected neurons, and five reconstructed olfactory projection-neuron arbors. Neuron reference positions are centroids of displayed samples, not somata. Straight connection lines represent a graph, not traced axons.</p>
    <h3>Illustrative behavior</h3><p>The fly follows a seeded navigation controller. Sensory bars, compass activity and traveling lights are model signals, not recorded spikes. The displayed connectome does not drive a neuron-by-neuron brain simulation. The model uses fixed 60 Hz steps; playback speed only changes presentation.</p>
    <h3>Exact geometric compass</h3><p>A 360-element subgroup of y² = x³ + 7 over F₃₅₉ represents quantized heading, with G = (5, 173). Each step checks group membership, heading encoding and P′ = P + [Δθ]G. Replay checks reproduce the declared controller and inputs. This toy finite field is an explanation of geometric state encoding, not a cryptographic security primitive.</p>
    <p>The demo runs in your browser. Native ECAI retrieval, distributed DamageBDD execution and biological validation are outside this demonstration. A matching file hash verifies integrity against the supplied manifest; it is not an independent signature of provenance. Replay exports retain up to two minutes of steps with an explicit checkpoint.</p>
    <h3>Dataset and attribution</h3><dl id="ibProvenance"></dl><div class="ib-source-links"><a href="https://www.janelia.org/project-team/flyem/hemibrain" target="_blank" rel="noopener noreferrer">Janelia hemibrain ${icon('arrow', 14)}</a><a href="https://navis-org.github.io/navis/" target="_blank" rel="noopener noreferrer">NAVis sample morphologies ${icon('arrow', 14)}</a><a href="https://creativecommons.org/licenses/by/4.0/" target="_blank" rel="noopener noreferrer">CC BY 4.0 ${icon('arrow', 14)}</a></div>
    <h3>Viewer controls</h3><p>Drag to orbit, scroll or pinch to zoom. The anatomy canvas also accepts arrow keys, +, − and Home. Select an arbor in the menu or click its traced points. Reduced-motion preferences start the model paused. Rendering falls back to a 2D anatomical projection if WebGL 2 is unavailable.</p>
  </div></dialog>`;
}

export function initInsectBrain({root = document.getElementById('insectBrain'), embedded} = {}) {
  if (!root) return {setVisible() {}, dispose() {}};
  if (instances.has(root)) return instances.get(root);
  root.innerHTML = markup(); root.dataset.status = 'loading';
  const $ = id => root.querySelector(`#${id}`);
  const text = (id, value) => { const node = $(id); if (node) node.textContent = String(value); };
  const abort = new AbortController(), media = window.matchMedia('(prefers-reduced-motion: reduce)');
  let visible = false, disposed = false, ready = false, loading = null, loaded = null;
  let simulation = createSimulation(), brain = null, arena = null, playing = !media.matches, orbit = !media.matches;
  let raf = 0, previousTime = 0, accumulator = 0, speed = 1, lastUiTime = 0, frameCount = 0, frameWindow = 0, fps = 0;
  let toastTimer = 0, lastRendered = 0;
  const on = (element, name, callback) => element.addEventListener(name, callback, {signal: abort.signal});
  const notify = (message, bad = false) => { clearTimeout(toastTimer); text('ibToast', message); $('ibToast').dataset.error = String(bad); $('ibToast').hidden = false; toastTimer = setTimeout(() => { $('ibToast').hidden = true; }, 5000); };
  const setLoading = message => text('ibLoadText', message);

  function updatePlayback() {
    $('ibPlay').innerHTML = icon(playing ? 'pause' : 'play');
    $('ibPlay').setAttribute('aria-label', playing ? 'Pause simulation' : 'Play simulation');
    $('ibOrbit').setAttribute('aria-pressed', String(orbit));
    $('ibRunStatus').innerHTML = `<i></i>${ready ? (playing ? 'RUNNING' : 'PAUSED') : 'INITIALIZING'}`;
    $('ibRunStatus').dataset.running = String(playing && ready);
    root.dataset.playing = String(playing && ready);
    brain?.setOrbit(orbit && playing);
  }
  function setCanvasFallback(id, data, kind) {
    const old = $(id), next = old.cloneNode(false); old.replaceWith(next);
    return createFallbackRenderer(next, data, kind);
  }
  function createRenderers() {
    brain?.dispose(); arena?.dispose();
    try { brain = createBrainRenderer($('ibBrainCanvas'), loaded.data, {reducedMotion: media.matches, onSelect: selectNeuron}); }
    catch (error) { brain = setCanvasFallback('ibBrainCanvas', loaded.data, 'brain'); }
    try { arena = createArenaRenderer($('ibArenaCanvas'), {onTarget: angle => { simulation.setStimulus({angle}); $('ibAngle').value = String(Math.round((angle * 180 / Math.PI + 360) % 360)); text('ibAngleValue', `${$('ibAngle').value}°`); renderNow(); }}); }
    catch (error) { arena = setCanvasFallback('ibArenaCanvas', loaded.data, 'arena'); }
    root.dataset.renderer = brain.type;
    for (const input of root.querySelectorAll('[data-layer]')) brain.setLayer(input.dataset.layer, input.checked);
    brain.setSelected($('ibNeuronSelect').value); brain.setOrbit(orbit && playing);
    const quality = $('ibQuality').value; brain.setQuality(quality); arena.setQuality(quality);
    if (brain.type !== 'WebGL 2') {
      text('ibViewCaption', 'Measured anatomy · 2D projection'); $('ibOrbit').disabled = true;
      $('ibResetView').disabled = true; $('ibQuality').disabled = true;
      root.querySelector('.ib-drag-hint').textContent = '2D anatomical projection';
      $('ibBrainCanvas').setAttribute('aria-label', 'Measured hemibrain anatomy in a two-dimensional projection. Select an arbor in the menu to inspect it.');
      for (const name of ['connections', 'activity']) {
        const input = root.querySelector(`[data-layer="${name}"]`); input.checked = false; input.disabled = true;
        input.parentElement.title = 'This layer requires WebGL 2; the measured anatomical projection remains available.';
      }
    }
    if (arena.type !== 'WebGL 2') $('ibArenaCanvas').setAttribute('aria-label', 'An illustrative fly controller navigating an arena. Use the heading-cue slider to change direction.');
    for (const id of ['ibBrainCanvas', 'ibArenaCanvas']) {
      on($(id), 'webglcontextlost', event => { event.preventDefault(); playing = false; updatePlayback(); notify('Graphics context paused. Restoring the view when the browser is ready.'); });
      on($(id), 'webglcontextrestored', () => { if (!disposed) { createRenderers(); renderNow(); notify('Graphics restored. Press play to continue.'); } });
    }
  }
  function selectNeuron(id) {
    const value = String(id || ''), morphology = loaded?.data.morphologies.find(item => item.id === value);
    $('ibNeuronSelect').value = value; brain?.setSelected(value);
    $('ibNeuronLabel').hidden = !morphology;
    if (morphology) { const node = loaded.data.nodes.find(item => item.id === value); text('ibSelectedType', node?.type || morphology.type || 'Traced neuron'); text('ibSelectedId', `BODY ${value}`); }
    renderNow();
  }
  function updateUi(state, now = 0) {
    root.dataset.tick = String(state.tick); root.dataset.scenario = state.scenario;
    const seconds = state.time, minutes = Math.floor(seconds / 60);
    text('ibTime', `${String(minutes).padStart(2, '0')}:${(seconds % 60).toFixed(1).padStart(4, '0')}`);
    text('ibTick', `STEP ${String(state.tick).padStart(6, '0')}`);
    text('ibPhase', state.phase.charAt(0).toUpperCase() + state.phase.slice(1));
    text('ibDistance', `${state.metrics.distance.toFixed(2)} units`);
    $('ibHeading').innerHTML = `${String(state.curve.bin).padStart(3, '0')}<span>°</span>`;
    text('ibCurvePoint', pointLabel(state.curve.point));
    const angle = state.heading;
    $('ibCompassNeedle').setAttribute('d', `M70 70L${70 + Math.cos(angle) * 34} ${70 + Math.sin(angle) * 34}`);
    $('ibCompass').setAttribute('aria-label', `Model heading ${state.curve.bin} degrees`);
    for (const [i, rect] of [...$('ibCompassBins').children].entries()) rect.setAttribute('opacity', String(.16 + .84 * state.compass[i]));
    for (const [key, id] of [['left', 'Left'], ['right', 'Right'], ['odor', 'Odor']]) {
      const value = state.sensors[key] || 0;
      $(`ibSense${id}`).style.width = `${clamp(value, 0, 1) * 100}%`; text(`ibSense${id}Value`, value.toFixed(2));
    }
    $('ibCurveCheck').classList.toggle('ib-failed', !state.curve.valid);
    $('ibCurveCheck').innerHTML = `${icon('check', 13)}${state.curve.valid ? 'On curve' : 'Check failed'}`;
    text('ibCheckCount', `${fmt(state.checks.passed)} state checks passed`);
    text('ibCheckDetail', state.checks.failures ? `${fmt(state.checks.failures)} failed checks` : `Exact compass encoding · ${fmt(state.tick)} model steps`);
    text('ibRenderer', `${brain?.type || '3D'}${fps ? ` · ${fps} FPS` : ''}`);
    lastUiTime = now;
  }
  function renderNow() {
    if (!ready || disposed || !visible || document.hidden) return;
    const state = simulation.getState(); brain.update(state, performance.now() / 1000); arena.update(state); updateUi(state, performance.now());
  }
  function frame(now) {
    raf = 0; if (!visible || document.hidden || disposed || !ready) return;
    if (!playing && now - lastRendered < 80) { raf = requestAnimationFrame(frame); return; }
    lastRendered = now;
    const dt = previousTime ? Math.min(.1, (now - previousTime) / 1000) : 0; previousTime = now;
    if (playing) { accumulator += dt * speed; const steps = Math.min(12, Math.floor(accumulator / FIXED_DT)); if (steps) { simulation.step(steps); accumulator -= steps * FIXED_DT; } }
    const state = simulation.getState(); brain.update(state, now / 1000); arena.update(state);
    frameCount++; if (now - frameWindow > 1000) { fps = Math.round(frameCount * 1000 / (now - frameWindow)); frameCount = 0; frameWindow = now; }
    if (now - lastUiTime > 120) updateUi(state, now);
    raf = requestAnimationFrame(frame);
  }
  function syncAnimation() {
    cancelAnimationFrame(raf); raf = 0; previousTime = 0; accumulator = 0;
    if (visible && ready && !document.hidden && !disposed) { frameWindow = performance.now(); frameCount = 0; renderNow(); raf = requestAnimationFrame(frame); }
  }
  function reset() {
    const seed = Number($('ibSeed').value);
    if (!Number.isSafeInteger(seed) || seed < 0 || seed > 4294967295) { notify('Choose a whole-number seed between 0 and 4,294,967,295.', true); $('ibSeed').focus(); return; }
    simulation.reset({seed, scenario: $('ibScenario').value}); accumulator = 0; previousTime = 0;
    $('ibOdor').value = '100'; text('ibOdorValue', '100%'); $('ibAngle').value = '0'; text('ibAngleValue', 'Auto'); $('ibLandmark').checked = true;
    const descriptions = {foraging: 'Adjust the odor cue and watch the controller respond.', landmark: 'Move the heading cue, or hide the visual landmark.', homing: 'Follow the outbound path and the modeled return home.'};
    text('ibScenarioDescription', descriptions[$('ibScenario').value]);
    renderNow();
  }
  async function ensureLoaded() {
    if (ready || disposed) return;
    if (loading) return loading;
    $('ibLoading').hidden = false; $('ibRetry').hidden = true; text('ibLoadTitle', 'Preparing the specimen'); root.dataset.status = 'loading';
    loading = (async () => {
      try {
        loaded = await loadBrainData({signal: abort.signal, embedded, onProgress: setLoading}); if (disposed) return;
        const {data, manifest} = loaded;
        text('ibSiteCount', fmt(data.synapses.points.length * 2)); text('ibNeuronCount', fmt(data.nodes.length)); text('ibEdgeCount', fmt(data.edges.length)); text('ibArborCount', fmt(data.morphologies.length));
        text('ibDataState', 'Dataset integrity checked');
        for (const morphology of data.morphologies) { const option = document.createElement('option'), node = data.nodes.find(item => item.id === morphology.id); option.value = morphology.id; option.textContent = `${node?.type || morphology.type || 'Neuron'} · ${morphology.id}`; $('ibNeuronSelect').append(option); }
        const details = [['Dataset', 'Janelia / FlyEM hemibrain v1.2'], ['Displayed sample', `${fmt(data.nodes.length)} neurons, ${fmt(data.edges.length)} connections`], ['Anatomical coordinates', 'Micrometers; sampled reference positions'], ['Source license', 'CC BY 4.0'], ['Model', INSECT_MODEL_VERSION], ['SHA-256', manifest.sha256]];
        for (const [label, value] of details) { const dt = document.createElement('dt'), dd = document.createElement('dd'); dt.textContent = label; dd.textContent = value; $('ibProvenance').append(dt, dd); }
        createRenderers(); ready = true; root.dataset.status = 'ready'; $('ibLab').setAttribute('aria-busy', 'false'); $('ibLoading').hidden = true;
        for (const id of ['ibPlay', 'ibReset', 'ibExport', 'ibVerify']) $(id).disabled = false;
        updatePlayback(); syncAnimation();
      } catch (error) {
        if (disposed) return;
        root.dataset.status = 'error'; $('ibLab').setAttribute('aria-busy', 'false'); text('ibLoadTitle', 'The specimen could not load'); setLoading(error.message || 'Check the bundled anatomy files and retry.'); $('ibRetry').hidden = false; text('ibDataState', 'Dataset unavailable');
      } finally { loading = null; }
    })();
    return loading;
  }
  for (let i = 0; i < 32; i++) {
    const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
    rect.setAttribute('x', '115'); rect.setAttribute('y', '67.5'); rect.setAttribute('width', '9'); rect.setAttribute('height', '5'); rect.setAttribute('rx', '1.5'); rect.setAttribute('fill', '#84dcca'); rect.setAttribute('transform', `rotate(${i * 360 / 32} 70 70)`); $('ibCompassBins').append(rect);
  }
  on($('ibPlay'), 'click', () => { playing = !playing; updatePlayback(); renderNow(); });
  on($('ibReset'), 'click', reset); on($('ibScenario'), 'change', reset);
  on($('ibSeed'), 'change', reset);
  on($('ibSpeed'), 'change', () => { speed = Number($('ibSpeed').value); accumulator = 0; });
  on($('ibOrbit'), 'click', () => { orbit = !orbit; updatePlayback(); renderNow(); });
  on($('ibResetView'), 'click', () => { brain?.reset(); renderNow(); });
  on($('ibNeuronSelect'), 'change', () => selectNeuron($('ibNeuronSelect').value));
  on($('ibQuality'), 'change', () => { brain?.setQuality($('ibQuality').value); arena?.setQuality($('ibQuality').value); renderNow(); });
  for (const input of root.querySelectorAll('[data-layer]')) on(input, 'change', () => { brain?.setLayer(input.dataset.layer, input.checked); renderNow(); });
  on($('ibOdor'), 'input', () => { const value = Number($('ibOdor').value); simulation.setStimulus({odor: value / 100}); text('ibOdorValue', `${value}%`); renderNow(); });
  on($('ibAngle'), 'input', () => { const value = Number($('ibAngle').value); simulation.setStimulus({angle: value * Math.PI / 180}); text('ibAngleValue', `${value}°`); renderNow(); });
  on($('ibAutoCue'), 'click', () => { simulation.setStimulus({angle: null}); text('ibAngleValue', 'Auto'); renderNow(); });
  on($('ibLandmark'), 'change', () => { simulation.setStimulus({landmark: $('ibLandmark').checked}); renderNow(); });
  on($('ibRetry'), 'click', () => { void ensureLoaded(); });
  on($('ibAbout'), 'click', () => { $('ibInfoDialog').showModal(); });
  on($('ibCloseInfo'), 'click', () => $('ibInfoDialog').close());
  on($('ibInfoDialog'), 'click', event => { if (event.target === $('ibInfoDialog')) { const r = $('ibInfoDialog').getBoundingClientRect(); if (event.clientX < r.left || event.clientX > r.right || event.clientY < r.top || event.clientY > r.bottom) $('ibInfoDialog').close(); } });
  on($('ibFullscreen'), 'click', async () => {
    try { if (document.fullscreenElement) await document.exitFullscreen(); else if ($('ibViewport').requestFullscreen) await $('ibViewport').requestFullscreen(); else $('ibViewport').classList.toggle('ib-expanded'); }
    catch (error) { $('ibViewport').classList.toggle('ib-expanded'); }
    renderNow();
  });
  on($('ibArenaExpand'), 'click', async () => {
    try { if (document.fullscreenElement) await document.exitFullscreen(); else if ($('ibArenaViewport').requestFullscreen) await $('ibArenaViewport').requestFullscreen(); else $('ibArenaViewport').classList.toggle('ib-expanded'); }
    catch (error) { $('ibArenaViewport').classList.toggle('ib-expanded'); }
    renderNow();
  });
  on(document, 'keydown', event => { if (event.key === 'Escape') { $('ibViewport').classList.remove('ib-expanded'); $('ibArenaViewport').classList.remove('ib-expanded'); renderNow(); } });
  function evidence() { return simulation.exportTrace({dataset: {schema: loaded.data.schema, version: 'hemibrain-v1.2', sha256: loaded.hash, manifest: 'manifest.json', sources: loaded.manifest.sources}}); }
  on($('ibVerify'), 'click', () => {
    const result = verifyTrace(evidence()); root.dataset.replay = String(result.valid);
    notify(result.valid ? `Replay verified: ${fmt(result.steps)} steps and ${fmt(result.checks)} checks.` : `Replay failed: ${result.errors[0]}`, !result.valid);
  });
  on($('ibExport'), 'click', async () => {
    const button = $('ibExport'); button.disabled = true;
    try {
      const trace = evidence(), verification = verifyTrace(trace), hash = await sha256Hex(JSON.stringify(trace));
      if (disposed) return;
      const payload = {format: 'ecai-insect-export-v1', evidence: trace, verification, sha256: hash, digest_scope: 'UTF-8 JSON.stringify(evidence); integrity checksum, not a signature'};
      const blob = new Blob([JSON.stringify(payload, null, 2) + '\n'], {type: 'application/json'}), url = URL.createObjectURL(blob);
      const link = document.createElement('a'); link.href = url; link.download = `ecai-insect-${trace.scenario}-${trace.seed}-step-${trace.final.tick}.json`; root.append(link); link.click(); link.remove(); setTimeout(() => URL.revokeObjectURL(url), 1000);
      notify(`Exported ${fmt(verification.steps)} replayable steps with a SHA-256 checksum.`);
    } catch (error) { notify(error.message || 'Evidence export failed.', true); } finally { button.disabled = false; }
  });
  on(document, 'visibilitychange', syncAnimation);
  on(media, 'change', () => { if (media.matches) { playing = false; orbit = false; updatePlayback(); renderNow(); } });
  const resize = typeof ResizeObserver === 'function' ? new ResizeObserver(() => renderNow()) : null; resize?.observe($('ibViewport')); resize?.observe($('ibArenaCanvas'));
  updatePlayback();
  const controller = {
    setVisible(value) { if (disposed) return; visible = !!value; if (visible) void ensureLoaded(); syncAnimation(); },
    dispose() { if (disposed) return; disposed = true; abort.abort(); cancelAnimationFrame(raf); clearTimeout(toastTimer); resize?.disconnect(); brain?.dispose(); arena?.dispose(); $('ibInfoDialog')?.close(); instances.delete(root); },
    getState() { return simulation.getState(); }
  };
  instances.set(root, controller); return controller;
}
