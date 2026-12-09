import {SENSORS,SCENARIOS,DEFAULT_POLICY,simulate,createIdentities,signFrame,processFrame,createReceipt,errorCm} from './ecai-sensor-fusion-model.js';
import {GRID,START,GOAL,NAV_POLICY,TERRAIN_MODES,makeTerrain,cellAt,poseCell,planRoute,checkRoute,advanceRover,navigationReceipt,replayNavigation,traversable} from './ecai-sensor-navigation-model.js';

const instances=new WeakMap();
const icon=(name)=>`<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${{
  play:'<path d="m8 5 11 7-11 7Z"/>',pause:'<path d="M8 5v14M16 5v14"/>',reset:'<path d="M3 10a9 9 0 1 1 2 8M3 4v6h6"/>',
  export:'<path d="M12 3v12m-5-5 5 5 5-5M4 16v5h16v-5"/>',check:'<path d="m5 12 4 4L19 6"/>',
  layers:'<path d="m12 3 10 6-10 6L2 9Zm-9 11 9 5 9-5M3 18l9 5 9-5"/>',target:'<circle cx="12" cy="12" r="8"/><circle cx="12" cy="12" r="3"/><path d="M12 1v3m0 16v3M1 12h3m16 0h3"/>',
  step:'<path d="m5 5 10 7-10 7ZM19 5v14"/>',info:'<circle cx="12" cy="12" r="9"/><path d="M12 11v6m0-10v1"/>',terrain:'<path d="m2 20 7-14 5 8 3-5 5 11ZM7 10l2 3 2-3"/>',bolt:'<path d="m13 2-9 12h7l-1 8 10-12h-8Z"/>'
}[name]||''}</svg>`;
const fmt=(n,d=1)=>n===null||n===undefined?'—':Number(n).toFixed(d);
const metre=n=>fmt(n/100,2);
const labels={accepted:'Accepted',signature:'Signature failed',stale:'Stale',missing:'Offline',outlier:'Outlier',ambiguous:'Ambiguous',insufficient:'No quorum',duplicate:'Duplicate',future:'Future timestamp',replay:'Replay rejected',malformed:'Invalid input'};
const navLabels={planned:'Route ready',arrived:'Goal cell reached',no_pose:'Waiting for pose',goal_blocked:'Goal blocked',pose_blocked:'Pose in exclusion zone',no_route:'No safe route'};
const logo=new URL('../img/ecai-brain.svg',import.meta.url).href;
function markup(){return `
  <div class="sf-heading"><div><div class="sf-eyebrow"><img src="${logo}" alt=""/>ECAI <span>/</span> PERCEPTION LAB</div><h1 id="sfTitle">Sensor fusion <span>&amp; navigation.</span></h1><p>Six perspectives. One defensible position. A path through changing terrain.</p></div><div class="sf-head-actions"><span class="sf-badge">SIMULATED INPUTS</span><button type="button" class="sf-button" id="sfReset">${icon('reset')}Reset mission</button></div></div>
  <div class="sf-metrics" aria-label="Current simulation measurements"><div><span>Fused position error</span><strong id="sfError">—<small>m</small></strong><p>Against simulation ground truth</p></div><div><span>Contributing sensors</span><strong id="sfAccepted">—<small>/ 6</small></strong><p id="sfAgreement">Checking evidence</p></div><div><span>Remaining route</span><strong id="sfDistance">—<small>m</small></strong><p id="sfRouteSummary">Planning from the fused pose</p></div><div><span>Navigation state</span><strong id="sfNavState" class="sf-word-metric">Initializing</strong><p id="sfNavNote">Deterministic reference engine</p></div></div>
  <div class="sf-workspace"><section class="sf-panel sf-map-panel" aria-labelledby="sfMapTitle"><div class="sf-panel-head"><div><span class="sf-eyebrow">TERRAIN / LOCAL COORDINATES</span><h2 id="sfMapTitle">A route grounded in evidence</h2></div><div class="sf-segment" aria-label="Map view"><button type="button" id="sfTerrainView" aria-pressed="true">${icon('layers')}Terrain</button><button type="button" id="sfSensorView" aria-pressed="false">${icon('target')}Sensors</button></div></div>
    <div class="sf-map-stage"><div class="sf-map-top"><span id="sfMapState" class="sf-live">Initializing</span><span class="sf-mono" id="sfFrame">FRAME 0000</span></div><svg id="sfMap" viewBox="0 0 760 470" role="img" aria-labelledby="sfMapAccessibleTitle sfMapAccessibleDescription"><title id="sfMapAccessibleTitle">Rover terrain and route</title><desc id="sfMapAccessibleDescription">An isometric synthetic terrain grid, planned route, simulated rover and goal. Use goal controls below as a keyboard alternative to clicking a tile.</desc></svg><div class="sf-map-bottom"><span id="sfMapHint">Click a traversable tile to set a goal</span><span class="sf-mono">2 m / TILE</span></div></div>
    <div class="sf-map-legend"><span><i class="sf-key route"></i>Planned route</span><span><i class="sf-key pose"></i>Fused pose</span><span><i class="sf-key truth"></i>Ground truth</span><span><i class="sf-key gravel"></i>Rough ground</span><span><i class="sf-key water"></i>Water / blocked</span></div>
    <div class="sf-playback"><div><button type="button" id="sfPlay" class="sf-button sf-primary">${icon('pause')}Pause</button><button type="button" id="sfStep" class="sf-button sf-icon-button" aria-label="Advance one simulation step">${icon('step')}</button><label class="sf-speed">Speed<select id="sfSpeed" aria-label="Simulation speed"><option value="1">1×</option><option value="2">2×</option><option value="4">4×</option></select></label></div><span class="sf-small">Seed 42 <b>·</b> 0.5 s simulation step</span></div>
    <div class="sf-profile"><div><span class="sf-eyebrow">ROUTE ELEVATION</span><svg id="sfProfile" viewBox="0 0 450 76" role="img" aria-label="Elevation profile of the checked route"></svg></div><dl><div><dt>Total ascent</dt><dd id="sfAscent">—</dd></div><div><dt>Peak slope</dt><dd id="sfPeakSlope">—</dd></div><div><dt>Rough cells</dt><dd id="sfRough">—</dd></div></dl></div>
  </section><aside class="sf-panel sf-controls" aria-labelledby="sfControlTitle"><span class="sf-eyebrow">EXPERIMENT CONTROLS</span><h2 id="sfControlTitle">Change the conditions.</h2><p>Challenge the inputs. Inspect what survives.</p><label class="sf-label" for="sfScenario">Sensor fault</label><div class="sf-select-wrap"><select id="sfScenario">${Object.entries(SCENARIOS).map(([k,s])=>`<option value="${k}">${s.name}</option>`).join('')}</select></div><p id="sfScenarioDescription" class="sf-control-note"></p>
    <label class="sf-label" for="sfTerrain">Terrain event</label><div class="sf-select-wrap"><select id="sfTerrain">${Object.entries(TERRAIN_MODES).map(([k,s])=>`<option value="${k}">${s.name}</option>`).join('')}</select></div><p id="sfTerrainDescription" class="sf-control-note"></p>
    <label class="sf-label" for="sfObjective">Route objective</label><div class="sf-select-wrap"><select id="sfObjective"><option value="balanced">Balance distance &amp; effort</option><option value="smooth">Prefer smoother terrain</option><option value="shortest">Shortest feasible route</option></select></div>
    <div class="sf-rule"></div><label class="sf-range-label" for="sfSlope">Maximum slope<output id="sfSlopeValue">35%</output></label><input id="sfSlope" type="range" min="5" max="70" step="5" value="35"/><label class="sf-range-label" for="sfGate">Agreement radius<output id="sfGateValue">1.80 m</output></label><input id="sfGate" type="range" min="50" max="500" step="10" value="180"/>
    <div class="sf-goal-row"><span class="sf-label">Goal cell</span><label>Column<input id="sfGoalCol" type="number" min="0" max="31" value="29"/></label><label>Row<input id="sfGoalRow" type="number" min="0" max="19" value="3"/></label><button type="button" id="sfSetGoal" class="sf-button">Set goal</button></div><div id="sfStatus" class="sf-status" role="status" aria-live="polite">Preparing signed sensor messages…</div>
  </aside></div>
  <section id="sfSensorSection" class="sf-sensors-section" aria-labelledby="sfSensorsTitle"><div class="sf-section-head"><div><span class="sf-eyebrow">SOURCES &amp; TRUST</span><h2 id="sfSensorsTitle">Every sensor gets a hearing.</h2></div><p>Toggle a source to test resilience.</p></div><div class="sf-sensors" id="sfSensorCards">${SENSORS.map(s=>`<article class="sf-sensor" id="sfCard-${s.id}" style="--sensor:${s.color}"><div class="sf-sensor-head"><span class="sf-sensor-name"><i></i>${s.name}</span><label class="sf-toggle"><input type="checkbox" data-sensor="${s.id}" checked aria-label="Enable ${s.name}"/><span></span></label></div><span class="sf-sensor-detail">${s.detail}</span><strong class="sf-sensor-error" id="sfSensorError-${s.id}">— <small>m error</small></strong><div class="sf-sensor-meta"><span id="sfSensorAge-${s.id}">— ms</span><span id="sfSensorWeight-${s.id}">weight —</span></div><div class="sf-sensor-status" id="sfSensorStatus-${s.id}">Initializing</div></article>`).join('')}</div></section>
  <div class="sf-bottom-grid"><section class="sf-panel sf-chart-panel" aria-labelledby="sfChartTitle"><div class="sf-panel-head"><div><span class="sf-eyebrow">MEASURED IN THIS SIMULATION</span><h2 id="sfChartTitle">Position error over time</h2></div><span class="sf-small">Last 60 frames</span></div><svg id="sfChart" viewBox="0 0 640 190" role="img" aria-label="Fused position error and raw GNSS error in metres over recent simulation frames"></svg><div class="sf-chart-legend"><span><i style="background:#5ce0c1"></i>Fused position</span><span><i style="background:#f4b866"></i>Raw GNSS</span><span>Gaps = no fused pose</span></div></section>
  <section class="sf-panel sf-evidence" id="sfEvidenceSection" aria-labelledby="sfEvidenceTitle"><div class="sf-panel-head"><div><span class="sf-eyebrow">REPLAYABLE DECISIONS</span><h2 id="sfEvidenceTitle">Follow the evidence.</h2></div>${icon('check')}</div><div class="sf-pipeline"><span>Signatures</span><i></i><span>Freshness</span><i></i><span>Consensus</span><i></i><span>Route check</span></div><div class="sf-evidence-stats"><span id="sfSigned">— verified messages</span><span id="sfChecked">Route pending</span></div><label class="sf-eyebrow">SHA-256 RECEIPT</label><code id="sfDigest">Preparing snapshot…</code><div class="sf-evidence-actions"><button type="button" id="sfReplay" class="sf-button sf-primary" disabled>${icon('check')}Replay &amp; verify</button><button type="button" id="sfExport" class="sf-button" disabled>${icon('export')}Export JSON</button><button type="button" id="sfImport" class="sf-text-button">Verify a file</button><input id="sfFile" type="file" accept=".json,application/json" hidden/></div><p id="sfVerifyStatus" class="sf-small" role="status" aria-live="polite">Same captured inputs. Same fusion and route decision.</p></section></div>
  <details class="sf-method"><summary>${icon('info')}How the model works &amp; what the evidence means</summary><div class="sf-method-grid"><div><h3>Position first. Navigation follows.</h3><p>Six simulated sensor-derived position estimates use a common local frame, integer centimetres and a fixed 500 ms clock. The engine rejects invalid signatures, expired readings and duplicate or mismatched sequences. It selects a unique largest pairwise-consistent group of at least three sensors, then computes a fixed-weight mean. Equal groups cause abstention.</p><p>Terrain is a known synthetic fixture, not a reconstructed live map. Dijkstra search starts at the fused pose and checks water, obstacles, a one-cell (2 m) exclusion margin, adjacent-cell slope and roughness. It minimizes the selected integer cost on this four-neighbour grid. A separate path check recalculates constraints and cost. The rover pauses when no pose or route is available.</p></div><div><h3>A transparent reference implementation.</h3><p>This public browser demo does not call a native ECAI retrieval engine, DamageBDD execution or physical robot controls. IMU, camera and LiDAR signals are already reduced to simulated position observations; raw image, point-cloud and inertial processing are outside this model. Ground truth is used only by the simulator and error display, never as a fusion or planner input.</p><p>Real <a href="https://www.w3.org/TR/webcrypto-1/#ecdsa" target="_blank" rel="noopener noreferrer">P-256 ECDSA signatures</a> detect message changes relative to temporary demo keys. Keys are generated in this browser session; exported public keys are not independently trusted device identities. SHA-256 binds the receipt contents. Neither signatures nor a replay prove sensor truth, collision-free continuous motion or quantum resistance.</p></div></div></details>
`}

const iso=(col,row,elevation=0)=>({x:291+(col-row)*13.1,y:48+(col+row)*7.2-elevation*.055});
const point=p=>`${p.x.toFixed(2)},${p.y.toFixed(2)}`;
const polygon=(col,row,h)=>[iso(col,row,h),iso(col+1,row,h),iso(col+1,row+1,h),iso(col,row+1,h)].map(point).join(' ');
function projectPose(p,terrain){const c=poseCell(p),cell=cellAt(terrain,c.col,c.row);return iso(p.x/200,p.y/200,cell?.elevationCm||0)}
const clamp=(n,min,max)=>Math.max(min,Math.min(max,n));

export function initSensorFusion({root=document.getElementById('sensorFusion')}={}) {
  if (!root) return null;if(instances.has(root))return instances.get(root);
  root.classList.add('sf-root');root.innerHTML=markup();const $=id=>root.querySelector('#'+id);
  let active=false,disposed=false,running=true,busy=false,requested=false,timer=null,tick=0,epoch=0,keys=null,publicKeys=null,bootPromise=null;
  let truth={...START},goal={...GOAL},scenario='normal',terrain=makeTerrain(),policy={...DEFAULT_POLICY},navPolicy={...NAV_POLICY};
  let result=null,route=null,receipt=null,history=[],disabled=[],speed=1,mapView='terrain',terrainDirty=true,verificationBusy=false;
  const events=new AbortController();const on=(node,type,fn)=>node.addEventListener(type,fn,{signal:events.signal});
  const status=(message,bad=false)=>{ $('sfStatus').textContent=message;$('sfStatus').classList.toggle('is-error',bad); };
  function clearTimer(){clearTimeout(timer);timer=null;}
  function schedule(){clearTimer();if(active&&running&&!disposed&&!document.hidden&&!verificationBusy)timer=setTimeout(()=>void update(true),500/speed);}
  function updateDescriptions(){ $('sfScenarioDescription').textContent=SCENARIOS[scenario].description;$('sfTerrainDescription').textContent=TERRAIN_MODES[terrain.mode].description; }
  function playLabel(){ $('sfPlay').innerHTML=icon(running?'pause':'play')+(running?'Pause':'Run mission'); }
  async function boot(){
    if(keys)return true;if(bootPromise)return bootPromise;
    bootPromise=(async()=>{
      try{if(!globalThis.crypto?.subtle)throw new Error('Open this demo over HTTPS or localhost to enable sensor signature verification.');
        const identities=await createIdentities();if(disposed)return false;keys=identities.keys;publicKeys=identities.publicKeys;return true;
      }catch(e){status(e.message,true);$('sfPlay').disabled=true;$('sfStep').disabled=true;return false;}
    })();return bootPromise;
  }
  async function update(move=false){
    clearTimer();if(disposed||!active)return;if(busy){requested=true;return;}busy=true;const generation=epoch;
    try{
      if(!await boot())return;
      if(disposed||generation!==epoch)return;
      if(move){if(route&&result?.position)truth=advanceRover(truth,route,terrain,navPolicy);tick++;}
      const frame=await signFrame(simulate(tick,scenario,disabled,truth),keys);
      const next=await processFrame(frame,keys,policy);
      const nextRoute=planRoute(terrain,next.position,goal,navPolicy);
      const fusion=await createReceipt(frame,next,policy,publicKeys);
      const snapshot=await navigationReceipt(fusion,terrain,goal,navPolicy,nextRoute);
      if(disposed||generation!==epoch)return;
      result=next;route=nextRoute;receipt=snapshot;
      const gnss=next.rows.find(s=>s.id==='gnss');
      const item={tick,fused:errorCm(next.position,truth),gnss:gnss.x===null?null:errorCm(gnss,truth)};
      if(history.at(-1)?.tick===tick)history[history.length-1]=item;else history.push(item);history=history.slice(-60);
      render();
      if(route.status==='arrived'&&running){running=false;playLabel();status('Goal cell reached. Set another destination or reset the mission.');}
    }catch(e){receipt=null;result=null;route=null;running=false;playLabel();$('sfReplay').disabled=true;$('sfExport').disabled=true;status('Demo stopped: '+e.message,true);renderMetrics();}
    finally{busy=false;if(requested){requested=false;void update(false);}else schedule();}
  }
  function invalidate(){epoch++;receipt=null;result=null;route=null;$('sfReplay').disabled=true;$('sfExport').disabled=true;$('sfDigest').textContent='Recomputing current evidence…';$('sfVerifyStatus').textContent='Conditions changed. A new receipt will be created.';status('Checking the new conditions…');renderMetrics();updateDescriptions();void update(false);}
  function renderMetrics(){
    $('sfError').innerHTML=`${result?.position?metre(errorCm(result.position,truth)):'—'}<small>m</small>`;
    $('sfAccepted').innerHTML=`${result?result.accepted:'—'}<small>/ 6</small>`;
    $('sfAgreement').textContent=result?`${result.rows.filter(r=>r.reason!=='accepted').length} excluded · minimum quorum 3`:'Checking evidence';
    $('sfDistance').innerHTML=`${route?.path.length?fmt(route.distanceCm/100,0):'—'}<small>m</small>`;
    $('sfRouteSummary').textContent=route?.path.length?`${route.path.length} cells · cost ${route.cost}`:'No movement without a checked route';
    $('sfNavState').textContent=route?navLabels[route.status]:'Recomputing';$('sfNavState').classList.toggle('is-warning',!!route&&!route.path.length);
    $('sfNavNote').textContent=route?.path.length?'Terrain constraints checked':'Position and terrain gates enforced';
  }
  function render(){
    renderMetrics();
    $('sfFrame').textContent=`FRAME ${String(tick).padStart(4,'0')} · T+${fmt(tick*.5,1)} s`;
    $('sfMapState').textContent=route.path.length?(running?'SIMULATION RUNNING':'SIMULATION PAUSED'):'MOVEMENT WITHHELD';
    $('sfMapState').classList.toggle('is-warning',!route.path.length);
    for(const r of result.rows){
      $('sfSensorError-'+r.id).innerHTML=`${r.x===null?'—':metre(errorCm(r,truth))}<small>m error</small>`;
      $('sfSensorAge-'+r.id).textContent=r.ageMs===null?'No message':r.ageMs+' ms';
      $('sfSensorWeight-'+r.id).textContent='weight '+r.weight;
      $('sfSensorStatus-'+r.id).textContent=(r.reason==='accepted'?'✓ ':'')+labels[r.reason];
      $('sfCard-'+r.id).dataset.state=r.reason;
    }
    $('sfSigned').textContent=`${result.verified} / ${result.received} signatures valid`;
    const checked=checkRoute(terrain,route,result.position,goal,navPolicy);
    $('sfChecked').textContent=checked.ok?'✓ Route constraints pass':'No route authorized';
    $('sfDigest').textContent=receipt.sha256;$('sfReplay').disabled=verificationBusy;$('sfExport').disabled=false;
    const rejected=result.rows.filter(r=>!['accepted','missing'].includes(r.reason));
    status(route.path.length?rejected.length?rejected.map(r=>`${SENSORS.find(s=>s.id===r.id).name}: ${labels[r.reason].toLowerCase()}`).join(' · '):'All available evidence is consistent. Route checks pass.':navLabels[route.status]+'. The rover holds position.',!route.path.length);
    renderMap();renderChart();renderProfile();
  }
  function renderProfile(){
    const cells=route.path.map(c=>cellAt(terrain,c.col,c.row));let ascent=0,slope=0;
    for(let i=1;i<cells.length;i++){const d=cells[i].elevationCm-cells[i-1].elevationCm;ascent+=Math.max(0,d);slope=Math.max(slope,Math.abs(d)*100/GRID.cellCm);}
    $('sfAscent').textContent=cells.length?metre(ascent)+' m':'—';$('sfPeakSlope').textContent=cells.length?fmt(slope,1)+'%':'—';$('sfRough').textContent=cells.length?cells.filter(c=>c.roughness>50).length+' / '+cells.length:'—';
    const max=Math.max(100,...cells.map(c=>c.elevationCm));const points=cells.map((c,i)=>`${8+i*424/Math.max(1,cells.length-1)},${56-c.elevationCm/max*44}`);
    $('sfProfile').innerHTML='<path d="M8 56H432" stroke="#3d5856" stroke-dasharray="3 4"/>'+(points.length?`<polygon points="8,56 ${points.join(' ')} 432,56" fill="#5adeb8" fill-opacity=".09"/><polyline points="${points.join(' ')}" fill="none" stroke="#77cbb0" stroke-width="2"/>`:'<text x="8" y="33" fill="#9cacae" font-size="12">No current route to profile</text>')+`<text x="8" y="73" fill="#8ba3a7" font-size="10">0 m</text><text x="387" y="73" fill="#8ba3a7" font-size="10">${route.distanceCm/100} m</text>`;
  }
  function terrainMarkup(){
    let html='<defs><radialGradient id="sfGlow"><stop stop-color="#4cd5b8" stop-opacity=".2"/><stop offset="1" stop-color="#4cd5b8" stop-opacity="0"/></radialGradient></defs><ellipse cx="390" cy="280" rx="340" ry="180" fill="url(#sfGlow)"/>';
    for(const c of terrain.cells){
      const fill=c.kind==='water'?'#25465d':c.kind==='rock'?'#6c7178':c.kind==='gravel'?'#4d5144':c.kind==='ridge'?`hsl(160 13% ${24+c.elevationCm/52}%)`:'#203e38';
      const height=c.elevationCm+(c.kind==='rock'?125:0);
      if(height>0){const top=[iso(c.col+1,c.row,height),iso(c.col+1,c.row+1,height),iso(c.col,c.row+1,height)];const low=[iso(c.col+1,c.row),iso(c.col+1,c.row+1),iso(c.col,c.row+1)];html+=`<polygon points="${[top[0],top[1],low[1],low[0]].map(point).join(' ')}" fill="#172c29"/><polygon points="${[top[1],top[2],low[2],low[1]].map(point).join(' ')}" fill="#122622"/>`;}
      html+=`<polygon data-col="${c.col}" data-row="${c.row}" points="${polygon(c.col,c.row,height)}" fill="${fill}" stroke="#769988" stroke-opacity=".17" stroke-width=".65"><title>Cell ${c.col}, ${c.row}: ${c.kind}, elevation ${metre(c.elevationCm)} m, roughness ${c.roughness}/100</title></polygon>`;
    }
    return html;
  }
  function renderMap(){
    if(!result)return;
    if(mapView==='sensors'){renderSensorMap();return;}
    const map=$('sfMap');
    if(terrainDirty||!map.querySelector('#sfTerrainLayer')){map.innerHTML=`<title id="sfMapAccessibleTitle">Terrain-aware rover navigation</title><desc id="sfMapAccessibleDescription">Simulated terrain, the checked route, fused pose and ground truth. Click a terrain tile or use goal controls to choose the destination.</desc><g id="sfTerrainLayer">${terrainMarkup()}</g><g id="sfRouteLayer" pointer-events="none"></g>`;terrainDirty=false;}
    let overlay='';
    if(route.path.length){const points=route.path.map(c=>iso(c.col+.5,c.row+.5,cellAt(terrain,c.col,c.row).elevationCm+10)).map(point).join(' ');overlay+=`<polyline points="${points}" fill="none" stroke="#0b201b" stroke-width="7" stroke-linejoin="round"/><polyline points="${points}" fill="none" stroke="#65f3cd" stroke-width="3" stroke-linejoin="round"/>`;}
    const g=iso(goal.col+.5,goal.row+.5,cellAt(terrain,goal.col,goal.row)?.elevationCm||0);
    overlay+=`<circle cx="${g.x}" cy="${g.y}" r="11" fill="#101d22" stroke="#e9d88a" stroke-width="2"/><path d="M${g.x} ${g.y+3}v-22m0 0 12 4-12 5" fill="#e9d88a" stroke="#e9d88a"/><text x="${g.x+16}" y="${g.y-14}" fill="#e9d88a" font-size="12" font-family="monospace">GOAL</text>`;
    const t=projectPose(truth,terrain);overlay+=`<circle cx="${t.x}" cy="${t.y}" r="8" fill="none" stroke="#e2e6df" stroke-width="1.5" stroke-dasharray="3 3"/>`;
    if(result.position){const p=projectPose(result.position,terrain);overlay+=`<circle cx="${p.x}" cy="${p.y}" r="23" fill="#58e5c0" opacity=".10"/><circle cx="${p.x}" cy="${p.y}" r="12" fill="#58e5c0" opacity=".18"/><rect x="${p.x-7}" y="${p.y-6}" width="14" height="12" rx="3" fill="#c4fff0" stroke="#103c31" stroke-width="2" transform="rotate(-29 ${p.x} ${p.y})"/><path d="M${p.x+11} ${p.y-13}h53" stroke="#7ee4cd" stroke-opacity=".7"/><text x="${p.x+15}" y="${p.y-18}" fill="#b5efde" font-size="12" font-family="monospace">ROVER 01</text>`;}
    map.querySelector('#sfRouteLayer').innerHTML=overlay;
    $('sfMapHint').textContent='Click a traversable tile to set a goal';
  }
  function renderSensorMap(){
    const p=result.position||truth;const map=$('sfMap'),scale=22,xy=r=>({x:380+(r.x-p.x)/100*scale,y:235-(r.y-p.y)/100*scale});
    let html='<title>Sensor position estimates</title><desc>Raw sensor estimates around the fused position, in metres. Labels match the sensor cards below.</desc>';
    for(let n=-7;n<=7;n++){const x=380+n*scale*2,y=235+n*scale*2;html+=`<path d="M${x} 50V420M40 ${y}H720" stroke="#203b3a" stroke-width="1"/>`;if(n%2===0)html+=`<text x="${x+4}" y="410" font-size="12" fill="#8caba4">${n*2} m</text>`;}
    html+=`<circle cx="380" cy="235" r="${policy.radiusCm/100*scale}" fill="#53d5b8" fill-opacity=".045" stroke="#60dfc2" stroke-opacity=".6" stroke-dasharray="5 5"/>`;
    for(const r of result.rows.filter(r=>r.x!==null)){const s=SENSORS.find(s=>s.id===r.id),v=xy(r);html+=`<path d="M380 235L${v.x} ${v.y}" stroke="${s.color}" stroke-opacity=".4" ${r.reason==='accepted'?'':'stroke-dasharray="4 4"'}/><circle cx="${v.x}" cy="${v.y}" r="5" fill="${s.color}"/><text x="${clamp(v.x+12,60,650)}" y="${clamp(v.y-10,65,400)}" font-family="monospace" font-size="13" fill="${s.color}">${s.name}</text>`;}
    const t=xy(truth);html+=`<circle cx="${t.x}" cy="${t.y}" r="10" fill="none" stroke="#e0e4df" stroke-dasharray="3 3"/>`;
    if(result.position)html+='<circle cx="380" cy="235" r="5" fill="#a3ffe7"/>';
    map.innerHTML=html;terrainDirty=true;$('sfMapHint').textContent='Dashed ring: configured agreement radius (pairwise gate)';
  }
  function renderChart(){
    const max=Math.max(1,...history.flatMap(h=>[h.fused||0,h.gnss||0]).map(x=>x/100));const top=Math.ceil(max*1.15);
    const x=i=>48+i*(570/Math.max(59,history.length-1)),y=v=>150-(v/100/top)*124;
    let html='';for(let i=0;i<=3;i++){const yy=150-i*124/3;html+=`<path d="M48 ${yy}H620" stroke="#25343b"/><text x="8" y="${yy+4}" fill="#94a5af" font-size="12">${fmt(top*i/3,1)}</text>`;}
    for(const [field,color] of [['gnss','#f4b866'],['fused','#5ce0c1']]){let d='',last=false;history.forEach((h,i)=>{if(h[field]===null){last=false;return;}d+=`${last?'L':'M'}${x(i)},${y(h[field])} `;last=true;});html+=`<path d="${d}" fill="none" stroke="${color}" stroke-width="2" stroke-linejoin="round"/>`;if(history.length===1&&history[0][field]!==null)html+=`<circle cx="48" cy="${y(history[0][field])}" r="3" fill="${color}"/>`;}
    html+='<text x="48" y="177" fill="#94a5af" font-size="12">metres</text><text x="568" y="177" fill="#94a5af" font-size="12">frames</text>';$('sfChart').innerHTML=html;
  }
  function setGoal(col,row){if(!Number.isInteger(col)||!Number.isInteger(row)||!cellAt(terrain,col,row)){status('Choose a column from 0–31 and a row from 0–19.',true);return;}goal={col,row};$('sfGoalCol').value=String(col);$('sfGoalRow').value=String(row);invalidate();}
  async function verify(snapshot,fromFile=false){
    if(verificationBusy||!snapshot)return;verificationBusy=true;clearTimer();running=false;playLabel();$('sfReplay').disabled=true;
    $('sfVerifyStatus').textContent='Rechecking signatures, fusion and terrain route…';
    try{const checked=await replayNavigation(snapshot);if(disposed)return;$('sfVerifyStatus').textContent=checked.ok?`✓ ${fromFile?'Imported':'Captured'} frame ${snapshot.fusion.frame.tick}: digest, fusion and route replay match. ${snapshot.route.path.length?'Path constraints pass.':'Withheld-route decision reproduced.'}`:'Verification failed: the digest, sensor decision or route differs.';
      $('sfVerifyStatus').classList.toggle('is-error',!checked.ok);
    }catch(e){$('sfVerifyStatus').textContent='Verification failed: '+e.message;$('sfVerifyStatus').classList.add('is-error');}
    finally{verificationBusy=false;$('sfReplay').disabled=!receipt;}
  }
  on($('sfPlay'),'click',()=>{running=!running;playLabel();if(running)void update(true);else{clearTimer();if(result)render();}});
  on($('sfStep'),'click',()=>{running=false;playLabel();void update(true);});
  on($('sfSpeed'),'change',e=>{speed=Number(e.target.value);schedule();});
  on($('sfScenario'),'change',e=>{scenario=e.target.value;invalidate();});
  on($('sfTerrain'),'change',e=>{terrain=makeTerrain(e.target.value);terrainDirty=true;invalidate();});
  on($('sfObjective'),'change',e=>{navPolicy={...navPolicy,objective:e.target.value};invalidate();});
  on($('sfSlope'),'input',e=>{$('sfSlopeValue').textContent=e.target.value+'%';});
  on($('sfSlope'),'change',e=>{navPolicy={...navPolicy,maxSlopePct:Number(e.target.value)};invalidate();});
  on($('sfGate'),'input',e=>{$('sfGateValue').textContent=metre(Number(e.target.value))+' m';});
  on($('sfGate'),'change',e=>{policy={...policy,radiusCm:Number(e.target.value)};invalidate();});
  on($('sfSetGoal'),'click',()=>setGoal(Number($('sfGoalCol').value),Number($('sfGoalRow').value)));
  for(const input of root.querySelectorAll('[data-sensor]'))on(input,'change',()=>{disabled=[...root.querySelectorAll('[data-sensor]:not(:checked)')].map(e=>e.dataset.sensor);invalidate();});
  on($('sfMap'),'click',event=>{const tile=event.target.closest('[data-col]');if(tile&&mapView==='terrain')setGoal(Number(tile.dataset.col),Number(tile.dataset.row));});
  on($('sfTerrainView'),'click',()=>{mapView='terrain';$('sfTerrainView').setAttribute('aria-pressed','true');$('sfSensorView').setAttribute('aria-pressed','false');renderMap();});
  on($('sfSensorView'),'click',()=>{mapView='sensors';$('sfTerrainView').setAttribute('aria-pressed','false');$('sfSensorView').setAttribute('aria-pressed','true');renderMap();});
  on($('sfReset'),'click',()=>{truth={...START};goal={...GOAL};tick=0;history=[];scenario='normal';terrain=makeTerrain();policy={...DEFAULT_POLICY};navPolicy={...NAV_POLICY};disabled=[];terrainDirty=true;running=true;
    $('sfScenario').value='normal';$('sfTerrain').value='normal';$('sfObjective').value='balanced';$('sfSlope').value='35';$('sfSlopeValue').textContent='35%';$('sfGate').value='180';$('sfGateValue').textContent='1.80 m';$('sfGoalCol').value='29';$('sfGoalRow').value='3';root.querySelectorAll('[data-sensor]').forEach(e=>e.checked=true);playLabel();invalidate();});
  on($('sfReplay'),'click',()=>void verify(receipt));
  on($('sfExport'),'click',()=>{if(!receipt)return;const blob=new Blob([JSON.stringify(receipt,null,2)],{type:'application/json'}),url=URL.createObjectURL(blob),link=document.createElement('a');link.href=url;link.download=`ecai-fusion-navigation-frame-${tick}.json`;link.click();setTimeout(()=>URL.revokeObjectURL(url),1000);});
  on($('sfImport'),'click',()=>$('sfFile').click());
  on($('sfFile'),'change',async e=>{const f=e.target.files?.[0];e.target.value='';if(!f)return;if(f.size>2*1024*1024){$('sfVerifyStatus').textContent='Evidence file exceeds the 2 MB limit.';return;}try{await verify(JSON.parse(await f.text()),true);}catch(error){$('sfVerifyStatus').textContent='Cannot read evidence: '+error.message;}});
  on(document,'visibilitychange',()=>{if(document.hidden)clearTimer();else if(active)schedule();});
  const controller={setVisible(value){active=!!value;clearTimer();if(active&&!disposed){if(!receipt)void update(false);else schedule();}},refresh(){if(active)void update(false);},dispose(){disposed=true;epoch++;clearTimer();events.abort();instances.delete(root);}};
  instances.set(root,controller);updateDescriptions();return controller;
}
