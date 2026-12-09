/* ECAI Insect Lab — measured anatomy, illustrative activity, local Three.js r180. */
import * as THREE from '../vendor/three-r180/three.module.min.js';
import {OrbitControls} from '../vendor/three-r180/OrbitControls.js';

const COLORS = [0x79e2d0, 0xf3bd78, 0xa59af8, 0xf48b9a, 0x82baf2];
const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
const validPoint = p => Array.isArray(p) && p.length >= 3 && p.slice(0, 3).every(Number.isFinite);

function makeRenderer(canvas, quality = 'auto') {
  const renderer = new THREE.WebGLRenderer({canvas, antialias: true, alpha: true, powerPreference: 'high-performance'});
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, quality === 'high' ? 2 : 1.5));
  renderer.setClearColor(0x000000, 0);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.ACESFilmicToneMapping;
  renderer.toneMappingExposure = 1.18;
  return renderer;
}

function releaseScene(scene, renderer, controls) {
  controls?.dispose();
  const geometries = new Set(), materials = new Set();
  scene.traverse(object => {
    if (object.geometry) geometries.add(object.geometry);
    for (const material of Array.isArray(object.material) ? object.material : [object.material]) {
      if (material) materials.add(material);
    }
  });
  geometries.forEach(geometry => geometry.dispose());
  materials.forEach(material => material.dispose());
  renderer.dispose();
}

function pointMaterial(size, opacity = 1) {
  return new THREE.ShaderMaterial({
    transparent: true, depthWrite: false, blending: THREE.AdditiveBlending,
    uniforms: {uSize: {value: size}, uOpacity: {value: opacity}, uTime: {value: 0}, uActivity: {value: 0}},
    vertexShader: `attribute vec3 color; attribute float phase;
      varying vec3 vColor; varying float vPulse;
      uniform float uSize; uniform float uTime; uniform float uActivity;
      void main(){
        vColor=color; vPulse=1.0+uActivity*0.55*pow(max(0.0,sin(phase+uTime*1.7)),8.0);
        vec4 pos=modelViewMatrix*vec4(position,1.0);
        gl_PointSize=clamp(uSize*(350.0/max(1.0,-pos.z))*vPulse,1.0,22.0);
        gl_Position=projectionMatrix*pos;
      }`,
    fragmentShader: `varying vec3 vColor; varying float vPulse; uniform float uOpacity;
      void main(){
        float r=length(gl_PointCoord-0.5)*2.0; if(r>1.0)discard;
        float a=exp(-r*r*5.0)*(1.0-smoothstep(0.75,1.0,r));
        gl_FragColor=vec4(vColor*vPulse,a*uOpacity);
      }`
  });
}

function pointCloud(points, colors, size, opacity = 1) {
  const geometry = new THREE.BufferGeometry();
  geometry.setAttribute('position', new THREE.Float32BufferAttribute(points, 3));
  geometry.setAttribute('color', new THREE.Float32BufferAttribute(colors, 3));
  geometry.setAttribute('phase', new THREE.Float32BufferAttribute(Array.from({length: points.length / 3}, (_, i) => (i * 2.399963) % (Math.PI * 2)), 1));
  return new THREE.Points(geometry, pointMaterial(size, opacity));
}

export function createBrainRenderer(canvas, data, {reducedMotion = false, onSelect = () => {}} = {}) {
  const renderer = makeRenderer(canvas);
  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(40, 1, .1, 1600);
  camera.position.set(15, 18, 340);
  const controls = new OrbitControls(camera, canvas);
  controls.enableDamping = true; controls.dampingFactor = .065;
  controls.minDistance = 125; controls.maxDistance = 650;
  controls.enablePan = true; controls.autoRotate = !reducedMotion; controls.autoRotateSpeed = .38;
  const group = new THREE.Group(); group.rotation.set(.06, -.18, -.03); scene.add(group);

  const rawSites = data.synapses?.points || [];
  const all = rawSites.flatMap(p => [p.slice(0, 3), p.slice(3, 6)]).filter(validPoint);
  if (!all.length) for (const m of data.morphologies || []) for (const p of m.points) if (validPoint(p)) all.push(p.slice(0, 3));
  if (!all.length) throw new Error('The dataset contains no anatomical coordinates.');
  const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  all.forEach(p => p.forEach((v, i) => { min[i] = Math.min(min[i], v); max[i] = Math.max(max[i], v); }));
  const center = min.map((v, i) => (v + max[i]) / 2);
  const scale = 180 / Math.max(...max.map((v, i) => v - min[i]));
  const convert = p => [(p[0] - center[0]) * scale, -(p[1] - center[1]) * scale, (p[2] - center[2]) * scale];
  const positions = [], colors = [];
  const preColor = new THREE.Color(0x78cbd2), postColor = new THREE.Color(0x9dacc8);
  for (const p of rawSites) {
    if (!validPoint(p) || !validPoint(p.slice(3))) continue;
    positions.push(...convert(p), ...convert(p.slice(3, 6)));
    colors.push(preColor.r, preColor.g, preColor.b, postColor.r, postColor.g, postColor.b);
  }
  const sites = pointCloud(positions, colors, 2.3, .7); group.add(sites);

  const arborGroup = new THREE.Group(); group.add(arborGroup);
  const morphologyObjects = [], pulseSegments = [], nodePicking = [];
  for (const [mi, morphology] of (data.morphologies || []).entries()) {
    const vertices = [], color = new THREE.Color(COLORS[mi % COLORS.length]);
    const points = morphology.points || [];
    for (let i = 0; i < points.length; i++) {
      const p = points[i], parent = p[3];
      if (!validPoint(p) || !Number.isInteger(parent) || parent < 0 || !validPoint(points[parent])) continue;
      const a = convert(p), b = convert(points[parent]);
      vertices.push(...a, ...b);
      if (i % 5 === 0) pulseSegments.push({a, b, color, mi, phase: i * .618});
    }
    const geometry = new THREE.BufferGeometry(); geometry.setAttribute('position', new THREE.Float32BufferAttribute(vertices, 3));
    const object = new THREE.LineSegments(geometry, new THREE.LineBasicMaterial({color, transparent: true, opacity: .56, depthWrite: false}));
    object.userData.neuronId = String(morphology.id); arborGroup.add(object); morphologyObjects.push(object);
    const sample = points.filter((_, i) => i % 17 === 0).filter(validPoint);
    const pick = pointCloud(sample.flatMap(convert), sample.flatMap(() => [color.r, color.g, color.b]), 2.1, .12);
    pick.userData.neuronId = String(morphology.id); arborGroup.add(pick); nodePicking.push(pick);
  }

  const nodeMap = new Map((data.nodes || []).map(n => [String(n.id), n]));
  const connections = [];
  for (const edge of (data.edges || []).slice(0, 10000)) {
    const a = nodeMap.get(String(edge.source)), b = nodeMap.get(String(edge.target));
    if (a && b && validPoint([a.x, a.y, a.z]) && validPoint([b.x, b.y, b.z])) connections.push(...convert([a.x, a.y, a.z]), ...convert([b.x, b.y, b.z]));
  }
  const linkGeometry = new THREE.BufferGeometry(); linkGeometry.setAttribute('position', new THREE.Float32BufferAttribute(connections, 3));
  const links = new THREE.LineSegments(linkGeometry, new THREE.LineBasicMaterial({color: 0x769fae, opacity: .08, transparent: true, depthWrite: false, blending: THREE.AdditiveBlending}));
  links.visible = false; group.add(links);

  const pulseCount = Math.min(90, pulseSegments.length);
  const pulsePositions = new Float32Array(pulseCount * 3), pulseColors = new Float32Array(pulseCount * 3);
  const pulses = pointCloud(pulsePositions, pulseColors, 4.5, .48); pulses.frustumCulled = false; group.add(pulses);
  const frame = new THREE.Box3Helper(new THREE.Box3(new THREE.Vector3(-99, -98, -98), new THREE.Vector3(99, 98, 98)), 0x2f4753);
  frame.material.transparent = true; frame.material.opacity = .28; scene.add(frame);
  const grid = new THREE.GridHelper(360, 24, 0x27414c, 0x142b36); grid.position.y = -110;
  grid.material.transparent = true; grid.material.opacity = .36; scene.add(grid);

  const raycaster = new THREE.Raycaster(); raycaster.params.Points.threshold = 2;
  const pointer = new THREE.Vector2(); let down = null, width = 0, height = 0, disposed = false, aspectFit = 1;
  let selected = '', activityEnabled = true, lastTime = 0;
  const abort = new AbortController();
  canvas.addEventListener('pointerdown', event => { down = [event.clientX, event.clientY]; }, {signal: abort.signal});
  canvas.addEventListener('pointerup', event => {
    if (!down || Math.hypot(event.clientX - down[0], event.clientY - down[1]) > 5) return;
    const rect = canvas.getBoundingClientRect();
    pointer.set((event.clientX - rect.left) / rect.width * 2 - 1, -(event.clientY - rect.top) / rect.height * 2 + 1);
    raycaster.setFromCamera(pointer, camera);
    const hit = raycaster.intersectObjects(nodePicking, false)[0];
    if (hit) onSelect(hit.object.userData.neuronId);
  }, {signal: abort.signal});
  canvas.addEventListener('keydown', event => {
    if (event.key === 'Home') { reset(); event.preventDefault(); }
    if (event.key === '+' || event.key === '=') { camera.position.multiplyScalar(.9); event.preventDefault(); }
    if (event.key === '-') { camera.position.multiplyScalar(1.1); event.preventDefault(); }
    if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(event.key)) {
      const offset = camera.position.clone().sub(controls.target);
      const spherical = new THREE.Spherical().setFromVector3(offset);
      if (event.key === 'ArrowLeft') spherical.theta -= .12;
      if (event.key === 'ArrowRight') spherical.theta += .12;
      if (event.key === 'ArrowUp') spherical.phi = clamp(spherical.phi - .12, .1, Math.PI - .1);
      if (event.key === 'ArrowDown') spherical.phi = clamp(spherical.phi + .12, .1, Math.PI - .1);
      camera.position.copy(controls.target).add(new THREE.Vector3().setFromSpherical(spherical)); controls.autoRotate = false; event.preventDefault();
    }
  }, {signal: abort.signal});

  function resize() {
    const rect = canvas.getBoundingClientRect();
    if (!rect.width || !rect.height) return;
    if (rect.width === width && rect.height === height) return;
    width = rect.width; height = rect.height; renderer.setSize(width, height, false);
    camera.aspect = width / height;
    const nextFit = Math.max(1, 1.15 / camera.aspect);
    camera.position.sub(controls.target).multiplyScalar(nextFit / aspectFit).add(controls.target); aspectFit = nextFit;
    camera.updateProjectionMatrix();
  }
  function reset() { controls.target.set(0, 0, 0); camera.position.set(15, 18, 340).multiplyScalar(aspectFit); controls.update(); }
  function update(state, elapsed = 0) {
    if (disposed) return;
    resize(); const delta = clamp(elapsed - lastTime, 0, .05); lastTime = elapsed;
    controls.update(delta);
    sites.material.uniforms.uTime.value = state.time;
    sites.material.uniforms.uActivity.value = activityEnabled ? .25 : 0;
    const position = pulses.geometry.getAttribute('position'), color = pulses.geometry.getAttribute('color');
    for (let i = 0; i < pulseCount; i++) {
      const segment = pulseSegments[(i * 13 + Math.floor(state.time * .8) * 29) % pulseSegments.length];
      const t = (state.time * .55 + segment.phase) % 1;
      position.setXYZ(i, segment.a[0] + (segment.b[0] - segment.a[0]) * t, segment.a[1] + (segment.b[1] - segment.a[1]) * t, segment.a[2] + (segment.b[2] - segment.a[2]) * t);
      const id = String(data.morphologies[segment.mi].id), bright = !selected || id === selected ? 1 : .1;
      color.setXYZ(i, segment.color.r * bright, segment.color.g * bright, segment.color.b * bright);
    }
    position.needsUpdate = true; color.needsUpdate = true; renderer.render(scene, camera);
  }
  return {
    type: 'WebGL 2', update, resize, reset,
    setLayer(name, visible) { if (name === 'sites') sites.visible = visible; if (name === 'arbors') arborGroup.visible = visible; if (name === 'connections') links.visible = visible; if (name === 'activity') { activityEnabled = visible; pulses.visible = visible; } },
    setSelected(id) { selected = String(id || ''); morphologyObjects.forEach(object => { object.material.opacity = !selected || object.userData.neuronId === selected ? .56 : .05; }); nodePicking.forEach(object => { object.material.uniforms.uOpacity.value = !selected || object.userData.neuronId === selected ? .12 : .02; }); },
    setOrbit(on) { controls.autoRotate = on; },
    setQuality(mode) { renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, mode === 'high' ? 2 : mode === 'low' ? 1 : 1.5)); width = 0; resize(); },
    dispose() { if (disposed) return; disposed = true; abort.abort(); releaseScene(scene, renderer, controls); }
  };
}

function makeFly() {
  const fly = new THREE.Group();
  const dark = new THREE.MeshStandardMaterial({color: 0x493c32, roughness: .47, metalness: .18});
  const shell = new THREE.MeshStandardMaterial({color: 0x8d6640, roughness: .43, metalness: .24});
  const eye = new THREE.MeshStandardMaterial({color: 0xa4472e, roughness: .36, metalness: .1});
  const wing = new THREE.MeshPhysicalMaterial({color: 0xc4e0df, transparent: true, opacity: .28, roughness: .2, metalness: .04, side: THREE.DoubleSide, depthWrite: false});
  const unitSphere = new THREE.SphereGeometry(1, 20, 14);
  const ellipsoid = (position, scale, material) => { const mesh = new THREE.Mesh(unitSphere, material); mesh.position.set(...position); mesh.scale.set(...scale); mesh.castShadow = true; fly.add(mesh); return mesh; };
  ellipsoid([0, .25, 0], [.22, .19, .19], dark);
  ellipsoid([.27, .28, 0], [.16, .14, .19], shell);
  ellipsoid([.3, .29, .145], [.105, .11, .065], eye);
  ellipsoid([.3, .29, -.145], [.105, .11, .065], eye);
  ellipsoid([-.32, .23, 0], [.29, .14, .16], shell);
  for (let i = 0; i < 4; i++) {
    const ring = new THREE.Mesh(new THREE.TorusGeometry(.145 - i * .016, .009, 5, 20), dark);
    ring.rotation.y = Math.PI / 2; ring.position.set(-.2 - i * .09, .23, 0); fly.add(ring);
  }
  const wings = [];
  for (const sign of [-1, 1]) {
    const w = ellipsoid([-.22, .39, sign * .23], [.43, .012, .17], wing); w.rotation.y = sign * -.3; wings.push(w);
    const antenna = new THREE.BufferGeometry().setFromPoints([new THREE.Vector3(.37, .35, sign * .07), new THREE.Vector3(.52, .39, sign * .12), new THREE.Vector3(.56, .42, sign * .13)]);
    fly.add(new THREE.Line(antenna, new THREE.LineBasicMaterial({color: 0xc7ac79})));
  }
  const legMaterial = new THREE.MeshStandardMaterial({color: 0xa9946c, roughness: .6});
  const legs = [];
  for (const sign of [-1, 1]) for (let i = 0; i < 3; i++) {
    const geometry = new THREE.BufferGeometry(); geometry.setAttribute('position', new THREE.Float32BufferAttribute(new Float32Array(18), 3));
    const line = new THREE.LineSegments(geometry, new THREE.LineBasicMaterial({color: 0xc1ad85})); fly.add(line);
    const joints = [0, 1].map(() => { const mesh = new THREE.Mesh(new THREE.SphereGeometry(.022, 7, 6), legMaterial); fly.add(mesh); return mesh; });
    legs.push({sign, i, line, joints});
  }
  const animate = (time, speed) => {
    const amount = Math.min(1, speed * 1.2);
    for (const leg of legs) {
      const phase = time * 21 + leg.i * Math.PI * .7 + (leg.sign > 0 ? Math.PI : 0);
      const x = .14 - leg.i * .16, swing = Math.sin(phase) * .12 * amount;
      const a = [x, .23, leg.sign * .1], b = [x + swing + (1 - leg.i) * .14, .15 + Math.max(0, Math.cos(phase)) * .08 * amount, leg.sign * .34];
      const c = [x + swing + (1 - leg.i) * .25, .025 + Math.max(0, Math.cos(phase)) * .09 * amount, leg.sign * .52];
      leg.line.geometry.attributes.position.set([...a, ...b, ...b, ...c, ...c, ...c]); leg.line.geometry.attributes.position.needsUpdate = true;
      leg.joints[0].position.set(...b); leg.joints[1].position.set(...c);
    }
    wings.forEach((w, i) => { w.rotation.x = (i ? 1 : -1) * (.04 + Math.sin(time * 44) * .025 * amount); });
  };
  return {fly, animate};
}

export function createArenaRenderer(canvas, {onTarget = () => {}} = {}) {
  const renderer = makeRenderer(canvas);
  const scene = new THREE.Scene(); scene.fog = new THREE.FogExp2(0x0b1720, .025);
  const camera = new THREE.PerspectiveCamera(38, 1, .1, 100); camera.position.set(0, 12.2, 12.2); camera.lookAt(0, 0, 0);
  scene.add(new THREE.HemisphereLight(0xd6edf4, 0x4a3b24, 2.3));
  const light = new THREE.DirectionalLight(0xffedce, 3); light.position.set(-3, 8, 5); scene.add(light);
  const blue = new THREE.PointLight(0x68d9d2, 25, 20); blue.position.set(4, 3, -3); scene.add(blue);
  const floor = new THREE.Mesh(new THREE.CylinderGeometry(5.4, 5.4, .12, 96), new THREE.MeshStandardMaterial({color: 0x152b32, roughness: .92, metalness: .08})); floor.position.y = -.08; scene.add(floor);
  const rings = [];
  for (const r of [1, 2, 3, 4, 5.35]) {
    const vertices = Array.from({length: 129}, (_, i) => new THREE.Vector3(Math.cos(i / 128 * Math.PI * 2) * r, .005, Math.sin(i / 128 * Math.PI * 2) * r));
    const ring = new THREE.Line(new THREE.BufferGeometry().setFromPoints(vertices), new THREE.LineBasicMaterial({color: 0x41666b, transparent: true, opacity: r === 5.35 ? .8 : .28})); scene.add(ring); rings.push(ring);
  }
  const cross = new THREE.BufferGeometry().setFromPoints([new THREE.Vector3(-5.3, .01, 0), new THREE.Vector3(5.3, .01, 0), new THREE.Vector3(0, .01, -5.3), new THREE.Vector3(0, .01, 5.3)]);
  scene.add(new THREE.LineSegments(cross, new THREE.LineBasicMaterial({color: 0x34515a, transparent: true, opacity: .4})));
  const {fly, animate} = makeFly(); scene.add(fly);
  const food = new THREE.Group();
  const target = new THREE.Mesh(new THREE.SphereGeometry(.15, 16, 12), new THREE.MeshStandardMaterial({color: 0xf5c273, emissive: 0x6b3813, emissiveIntensity: .5, roughness: .38})); target.position.y = .14; food.add(target);
  for (let i = 0; i < 3; i++) {
    const ring = new THREE.Mesh(new THREE.RingGeometry(.24 + i * .2, .252 + i * .2, 64), new THREE.MeshBasicMaterial({color: 0xf2bf79, transparent: true, opacity: .4 / (i + 1), side: THREE.DoubleSide, depthWrite: false})); ring.rotation.x = -Math.PI / 2; ring.position.y = .015; food.add(ring);
  }
  scene.add(food);
  const home = new THREE.Mesh(new THREE.RingGeometry(.2, .23, 48), new THREE.MeshBasicMaterial({color: 0x8dacf6, side: THREE.DoubleSide, transparent: true, opacity: .9})); home.rotation.x = -Math.PI / 2; home.position.y = .02; scene.add(home);
  const trailGeometry = new THREE.BufferGeometry(); const trailPositions = new Float32Array(1800 * 3); trailGeometry.setAttribute('position', new THREE.BufferAttribute(trailPositions, 3)); trailGeometry.setDrawRange(0, 0);
  const trail = new THREE.Line(trailGeometry, new THREE.LineBasicMaterial({color: 0x71dcc7, transparent: true, opacity: .65})); trail.frustumCulled = false; scene.add(trail);
  const landmark = new THREE.Mesh(new THREE.BoxGeometry(.12, .75, .8), new THREE.MeshStandardMaterial({color: 0x80b4ed, emissive: 0x1d4767, emissiveIntensity: .5})); landmark.position.set(4.95, .35, 0); scene.add(landmark);
  const raycaster = new THREE.Raycaster(), pointer = new THREE.Vector2(); const abort = new AbortController();
  canvas.addEventListener('click', event => {
    const rect = canvas.getBoundingClientRect(); pointer.set((event.clientX - rect.left) / rect.width * 2 - 1, -(event.clientY - rect.top) / rect.height * 2 + 1); raycaster.setFromCamera(pointer, camera);
    const hit = raycaster.intersectObject(floor)[0];
    if (hit) onTarget(Math.atan2(hit.point.z, hit.point.x));
  }, {signal: abort.signal});
  let width = 0, height = 0, disposed = false;
  function resize() {
    const rect = canvas.getBoundingClientRect(); if (!rect.width || !rect.height || (rect.width === width && rect.height === height)) return;
    width = rect.width; height = rect.height; renderer.setSize(width, height, false); camera.aspect = width / height;
    const distance = 12.2 * Math.max(1, 1.1 / camera.aspect); camera.position.set(0, distance, distance); camera.lookAt(0, 0, 0); camera.updateProjectionMatrix();
  }
  return {type: 'WebGL 2', resize,
    update(state) {
      if (disposed) return; resize(); fly.position.set(state.x, 0, state.y); fly.rotation.y = -state.heading; animate(state.time, state.speed);
      food.position.set(state.food.x, 0, state.food.y); home.position.set(state.home.x, .02, state.home.y);
      const cue = state.stimulus.angle ?? (Math.floor(state.time / 10) * Math.PI / 2 + .35);
      landmark.visible = state.stimulus.landmark; landmark.position.set(Math.cos(cue) * 5.1, .35, Math.sin(cue) * 5.1);
      const points = (state.trail || []).slice(-1800); for (let i = 0; i < points.length; i++) { trailPositions[i * 3] = points[i][0]; trailPositions[i * 3 + 1] = .035; trailPositions[i * 3 + 2] = points[i][1]; }
      trailGeometry.setDrawRange(0, points.length); trailGeometry.attributes.position.needsUpdate = true;
      renderer.render(scene, camera);
    },
    setQuality(mode) { renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, mode === 'high' ? 2 : mode === 'low' ? 1 : 1.5)); width = 0; resize(); },
    dispose() { if (disposed) return; disposed = true; abort.abort(); releaseScene(scene, renderer); }
  };
}

/** Data-preserving 2D fallback for browsers without WebGL 2. */
export function createFallbackRenderer(canvas, data, kind = 'brain') {
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error('This browser cannot create a canvas renderer.');
  let selected = '', orbit = false;
  const layers = {sites: true, arbors: true, connections: false, activity: true};
  const points = (data?.synapses?.points || []).flatMap(p => [p.slice(0, 3), p.slice(3, 6)]);
  const bounds = points.length ? points : (data?.morphologies || []).flatMap(m => m.points);
  const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  bounds.forEach(p => p.slice(0, 3).forEach((v, i) => { min[i] = Math.min(min[i], v); max[i] = Math.max(max[i], v); }));
  const center = min.map((v, i) => (v + max[i]) / 2), span = Math.max(...max.map((v, i) => v - min[i])) || 1;
  function update(state) {
    const r = canvas.getBoundingClientRect(); if (!r.width || !r.height) return;
    const dpr = Math.min(1.5, window.devicePixelRatio || 1);
    if (canvas.width !== Math.round(r.width * dpr) || canvas.height !== Math.round(r.height * dpr)) { canvas.width = Math.round(r.width * dpr); canvas.height = Math.round(r.height * dpr); }
    const w = r.width, h = r.height; ctx.setTransform(dpr, 0, 0, dpr, 0, 0); ctx.clearRect(0, 0, w, h);
    if (kind === 'arena') {
      const s = Math.min(w, h) / 12, P = p => [w / 2 + p[0] * s, h / 2 + p[1] * s];
      ctx.strokeStyle = '#37505b'; ctx.fillStyle = '#12262e'; ctx.beginPath(); ctx.arc(w / 2, h / 2, 5.4 * s, 0, Math.PI * 2); ctx.fill(); ctx.stroke();
      ctx.strokeStyle = '#74d2c0'; ctx.beginPath(); (state.trail || []).forEach((p, i) => { const q = P(p); if (!i) ctx.moveTo(...q); else ctx.lineTo(...q); }); ctx.stroke();
      const f = P([state.food.x, state.food.y]); ctx.fillStyle = '#e7bd7f'; ctx.beginPath(); ctx.arc(...f, 5, 0, Math.PI * 2); ctx.fill();
      const p = P([state.x, state.y]); ctx.save(); ctx.translate(...p); ctx.rotate(state.heading); ctx.fillStyle = '#c19b68'; ctx.beginPath(); ctx.ellipse(0, 0, 9, 5, 0, 0, Math.PI * 2); ctx.fill(); ctx.fillStyle = '#efcdb1'; ctx.beginPath(); ctx.arc(7, 0, 3, 0, Math.PI * 2); ctx.fill(); ctx.restore(); return;
    }
    const angle = orbit ? state.time * .03 : -.15, scale = Math.min(w, h) / span * .8;
    const P = p => { const x = p[0] - center[0], z = p[2] - center[2]; return [w / 2 + (x * Math.cos(angle) + z * Math.sin(angle)) * scale, h / 2 + (p[1] - center[1]) * scale]; };
    if (layers.sites) { ctx.fillStyle = '#78cbd281'; for (const p of points) { const q = P(p); ctx.fillRect(q[0], q[1], 1, 1); } }
    if (layers.arbors) for (const [i, m] of (data?.morphologies || []).entries()) {
      ctx.strokeStyle = '#' + COLORS[i % COLORS.length].toString(16); ctx.globalAlpha = !selected || String(m.id) === selected ? .8 : .1; ctx.beginPath();
      m.points.forEach(p => { if (p[3] >= 0 && m.points[p[3]]) { ctx.moveTo(...P(p)); ctx.lineTo(...P(m.points[p[3]])); } }); ctx.stroke();
    }
    ctx.globalAlpha = 1;
  }
  return {type: 'Canvas 2D', update, resize() {}, reset() { orbit = false; }, setLayer(name, on) { layers[name] = on; }, setSelected(id) { selected = String(id); }, setOrbit(on) { orbit = on; }, setQuality() {}, dispose() {}};
}
