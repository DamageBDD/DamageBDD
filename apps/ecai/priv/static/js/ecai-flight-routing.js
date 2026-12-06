import {initTraffic} from './ecai-flight-traffic.js?v=flight-v3';
/* Synthetic, sessionless flight-routing UI. All decisions come from the backend.
 * Optional live traffic is isolated in a separate read-only component; keys remain server-side.
 */
const NS = 'http://www.w3.org/2000/svg';
const LABELS = {on_plan:'On plan',rerouted:'Rerouted',diverted:'Alternate proposed',arrived:'Arrived',stale_tracking:'Stale track',no_feasible_route:'No feasible route',search_limit:'Search limit'};
const REASONS = {telemetry_expired:'Tracking is too old',corridor_closed:'A corridor is closed',landing_airport_closed:'Landing airport is closed',fuel_reserve:'Fuel reserve would be breached',remaining_time_budget:'Remaining time limit exceeded',runway_requirement:'Runway requirement not met',corridor_capacity:'Corridor capacity is full',arrival_capacity:'Arrival capacity is full'};
function el(tag, cls='', text=null) {const e=document.createElement(tag); if(cls)e.className=cls; if(text!==null)e.textContent=String(text); return e;}
function svg(tag, attrs={}, text=null) {const e=document.createElementNS(NS,tag); for(const [k,v] of Object.entries(attrs))e.setAttribute(k,String(v));if(text!==null)e.textContent=String(text);return e;}
function option(value,text){const o=el('option','',text);o.value=value;return o;}
function format(n){return Number(n).toLocaleString('en-AU');}
function routeText(route){return route?.nodes?.join(' → ')||'No proposal';}
export function initFlightRouting(root=document.getElementById('flightRouting')) {
  if(!root)return null;
  if(root._flightController)return root._flightController;
  const $=id=>root.querySelector(`#${id}`);
  const traffic=initTraffic(root);
  let fixture=null, report=null, selected='ECA101', controller=null, requestId=0, loaded=false, disposed=false;
  let options={scenario:'normal',objective:'time',tick:0,closed_edges:[],closed_airports:[],congestion:false,stale_tracking:false,tight_fuel:false};
  let frame=0, projection=false, verifying=false;
  const events=new AbortController();
  const on=(node,event,fn)=>node.addEventListener(event,fn,{signal:events.signal});
  function visible(){return !root.hidden&&!document.hidden&&root.getClientRects().length>0;}
  function routingVisible(){return visible()&&!$('efRoutingPanel')?.hidden;}
  function status(message,bad=false){$('efStatus').textContent=message;$('efStatus').classList.toggle('is-error',bad);}
  async function api(path,body,signal){
    const timeout=AbortSignal.timeout(12000);
    const combined=signal?AbortSignal.any([signal,timeout]):timeout;
    const r=await fetch(`/ecai/flights/${path}`,{method:body===undefined?'GET':'POST',credentials:'omit',cache:'no-store',signal:combined,
      headers:body===undefined?{'Accept':'application/json'}:{'Accept':'application/json','Content-Type':'application/json'},
      body:body===undefined?undefined:JSON.stringify(body)});
    const data=await r.json();
    if(!r.ok)throw new Error(r.status===429?'Demo rate limit reached. Retry after the server’s 60-second limit window.':data.error==='cross_origin_rejected'?'Origin check rejected this request. Configure the exact public origin in Settings → External services, or check the node’s origin configuration.':String(data.error||`HTTP ${r.status}`));
    return data;
  }
  function preset(id){
    const airportIds=fixture.nodes.filter(n=>n.kind==='airport').map(n=>n.id);
    options={...options,scenario:id,closed_edges:id==='storm'?['CTR-CST','CST-SYD']:[],closed_airports:id==='airport'?['SYD']:id==='isolated'?airportIds:[],
      congestion:id==='congestion',stale_tracking:id==='stale',tight_fuel:id==='fuel'};
    syncControls();void refresh();
  }
  function syncControls(){
    $('efObjective').value=options.objective;$('efTick').value=String(options.tick);
    $('efCongestion').checked=options.congestion;$('efStale').checked=options.stale_tracking;$('efFuel').checked=options.tight_fuel;
    for(const b of $('efPresets').children)b.setAttribute('aria-pressed',String(b.dataset.scenario===options.scenario));
    $('efScenarioDescription').textContent=fixture.scenarios.find(s=>s.id===options.scenario)?.description||'';
    $('efClosures').replaceChildren();
    for(const [field,ids] of [['closed_edges',options.closed_edges],['closed_airports',options.closed_airports]]){
      for(const id of ids){const b=el('button','',`${id} ×`);b.type='button';b.setAttribute('aria-label',`Reopen ${id}`);b.addEventListener('click',()=>toggleClosure(field,id));$('efClosures').append(b);}
    }
  }
  function toggleClosure(field,id){options={...options,[field]:options[field].includes(id)?options[field].filter(x=>x!==id):[...options[field],id].sort()};syncControls();void refresh();}
  async function boot(){
    if(loaded||disposed)return;
    loaded=true;status('Loading the synthetic network…');
    try{
      const data=await api('demo');if(disposed)return;
      fixture=data.fixture;
      $('efPresets').replaceChildren();
      for(const s of fixture.scenarios){const b=el('button','',s.name);b.type='button';b.dataset.scenario=s.id;b.setAttribute('aria-pressed','false');b.addEventListener('click',()=>preset(s.id));$('efPresets').append(b);}
      $('efClosure').replaceChildren(option('','Choose a corridor or airport…'));
      for(const n of fixture.nodes.filter(n=>n.kind==='airport'))$('efClosure').append(option(`closed_airports:${n.id}`,`Airport · ${n.id} (${n.name})`));
      for(const e of fixture.edges)$('efClosure').append(option(`closed_edges:${e.id}`,`Corridor · ${e.id}`));
      syncControls();await refresh();
    }catch(e){loaded=false;status(`Demo unavailable: ${e.message}`,true);}
  }
  function clearOutputs(){
    report=null;stopProjection();root.setAttribute('aria-busy','true');
    $('efRun').disabled=true;$('efExport').disabled=true;$('efVerify').disabled=true;$('efProject').disabled=true;
    $('efRows').replaceChildren();const tr=el('tr'),td=el('td','ef-empty','Evaluating the new snapshot…');td.colSpan=6;tr.append(td);$('efRows').append(tr);
    $('efDetails').replaceChildren(el('p','ef-muted','No current proposal while conditions are being evaluated.'));
    $('efEvidence').replaceChildren();$('efVerifyStatus').textContent='';renderMetrics();drawMap();
  }
  async function refresh(){
    if(disposed)return;
    if(!fixture){await boot();return;}
    const id=++requestId;controller?.abort();controller=new AbortController();clearOutputs();status('Retrieving candidates and checking constraints…');
    try{
      const result=await api('plan',options,controller.signal);
      if(id!==requestId||disposed)return;
      if(!result.receipt?.result?.flights||!result.snapshot)throw new Error('Malformed flight response');
      report=result;options={...report.receipt.request};syncControls();
      if(!report.receipt.result.flights.some(f=>f.id===selected))selected=report.receipt.result.flights[0]?.id;
      render();
      const count=report.receipt.result.summary;
      const engine=report.index_identity?.mode==='native_ecai'?'Native ECAI index':report.index_identity?.mode==='python_reference'?'Local reference engine (not native ECAI)':'Hash-only fallback (native ECAI unavailable)';
      status(`${engine} · ${count.proposals} proposals · ${count.blocked} blocked. No flight instructions issued.`);
    }catch(e){
      if(id!==requestId||disposed)return;
      report=null;render();status(`No current result: ${e.name==='TimeoutError'?'The demo request timed out.':e.message}`,true);
    }finally{if(id===requestId){root.removeAttribute('aria-busy');$('efRun').disabled=false;}}
  }
  function render(){renderMetrics();renderRows();renderDetails();renderEvidence();drawMap();$('efExport').disabled=!report;$('efVerify').disabled=!report||verifying;$('efProject').disabled=!current()?.selected?.edges?.length;}
  function current(){return report?.receipt.result.flights.find(f=>f.id===selected);}
  function renderMetrics(){
    const s=report?.receipt.result.summary;
    const metrics=[['Feasible proposals',s?`${s.proposals} / ${s.active}`:'—','Active flights in this synthetic snapshot'],['Routes changed',s?s.rerouted+s.diverted:'—',s?`${s.rerouted} rerouted · ${s.diverted} alternate landings`:'Reroutes and alternate landings'],['Blocked decisions',s?s.blocked:'—','Failures remain visible; no invented paths'],['People on proposed routes',s?format(s.passengers_on_proposed_routes):'—','Synthetic manifest; not a claim of lives saved']];
    $('efMetrics').replaceChildren(...metrics.map(([label,value,note])=>{const d=el('div','ef-metric');d.append(el('span','ef-metric-label',label),el('strong','',value),el('span','',note));return d;}));
  }
  function renderRows(){
    $('efRows').replaceChildren();
    if(!report){const t=el('tr'),d=el('td','ef-empty','No evaluated flight data.');d.colSpan=6;t.append(d);$('efRows').append(t);return;}
    for(const f of report.receipt.result.flights){
      const tr=el('tr',f.id===selected?'is-selected':'');tr.dataset.flight=f.id;
      const id=el('td'),button=el('button','ef-flight-button',f.id);button.type='button';button.setAttribute('aria-label',`Inspect ${f.id}`);button.setAttribute('aria-pressed',String(f.id===selected));
      button.addEventListener('click',()=>{selected=f.id;stopProjection();render();});id.append(button,el('small','',`${f.passengers} people (demo)`));tr.append(id);
      tr.append(el('td','',`${f.current} → ${f.destination}`));const age=el('td','',`${f.age_s} s`);age.append(el('small','',f.age_s>120?'Expired snapshot':'Demo telemetry age'));tr.append(age);
      const base=el('td','',`${f.baseline.minutes} min`);base.append(el('small','',f.baseline.feasible?'Within declared limits':f.baseline.reasons.map(x=>REASONS[x]||x).join(' · ')));tr.append(base);
      const proposed=el('td','',f.selected?`${f.selected.landing} · ${f.selected.minutes} min`:'—');proposed.append(el('small','',f.selected?`${format(f.selected.fuel_kg)} kg modelled fuel`:'No routing proposal'));tr.append(proposed);
      const state=el('td');state.append(el('span',`ef-badge ${f.status}`,LABELS[f.status]||f.status));tr.append(state);$('efRows').append(tr);
    }
  }
  function routeCard(title,r,chosen=false){const box=el('div',`ef-route-card${chosen?' is-choice':''}`);box.append(el('div','ef-eyebrow',title),el('div','ef-route-line',routeText(r)));
    if(r)box.append(el('div','ef-route-stats',`${r.minutes} min · ${format(r.fuel_kg)} kg burn · ${format(r.landing_fuel_kg)} kg remaining at landing (all modelled)`));return box;}
  function renderDetails(){
    const f=current(),box=$('efDetails');box.replaceChildren();
    if(!f){$('efDetailTitle').textContent='No current decision';box.append(el('p','ef-muted','Evaluate a snapshot, then select a flight.'));return;}
    $('efDetailTitle').textContent=`${f.id} · ${f.current} → ${f.destination}`;
    box.append(el('span',`ef-badge ${f.status}`,LABELS[f.status]),routeCard('SCHEDULED REMAINING PATH',f.baseline));
    if(f.selected){
      box.append(routeCard(f.status==='diverted'?'ALTERNATE LANDING PROPOSAL':'SELECTED PROPOSAL',f.selected,true));
      const delta=f.selected.minutes-f.baseline.minutes;
      box.append(el('p','ef-muted',`${delta>=0?'+':''}${delta} modelled minutes versus the scheduled path. ${f.status==='diverted'?'The original destination is not reached. ':''}Best feasible catalogue entry for this flight at its allocation turn; not a global fleet optimum.`));
      const checks=el('div','ef-checks');for(const t of ['Fresh track','Open corridors','Fuel reserve','Time envelope','Runway fit','Capacity'])checks.append(el('span','ef-check',`✓ ${t}`));box.append(checks);
      if(f.alternatives.length){box.append(el('h3','','Other feasible candidates'));f.alternatives.forEach((r,i)=>box.append(routeCard(`ALTERNATIVE ${i+1} · NOT RESERVED`,r)));}
    } else {
      box.append(el('p','ef-reason-list',f.status==='arrived'?'Already at the destination in this simulated snapshot. No new route is allocated.':f.status==='search_limit'?'Catalogue search budget exhausted. No optimality or feasibility proposal is issued.':f.rejections.map(x=>REASONS[x]||x).join(' · ')||'No candidate within the declared catalogue bounds.'));
    }
    if(f.baseline.reasons.length)box.append(el('p','ef-small',`Scheduled-path failures: ${f.baseline.reasons.map(x=>REASONS[x]||x).join('; ')}.`));
    if(f.rejections.length&&f.selected)box.append(el('p','ef-small',`Rejected candidate reasons: ${f.rejections.map(x=>REASONS[x]||x).join('; ')}.`));
    box.append(el('p','ef-small',`${f.candidate_count} candidate paths checked · at most ${fixture.policy.max_legs} legs · ${f.catalogue_complete?'pair searches completed within budget':'search budget exhausted'}. Reserve threshold: ${format(f.reserve_kg)} kg (synthetic).`));
  }
  function renderEvidence(){
    const box=$('efEvidence');box.replaceChildren();if(!report)return;
    const identity=report.index_identity||{},dl=el('dl');
    const fields=[['Index mode',identity.mode||'unknown'],['Snapshot',report.receipt.snapshot_sha256],['Result',report.receipt.result_sha256],['Index key',identity.key||'—'],['Catalogue',`${report.catalogue_pairs} endpoint pairs; ≤ ${fixture.policy.max_legs} legs`],['Evaluation',`${report.cache_hit?'Exact demo snapshot cache hit':'Evaluated'} · ${format(report.engine_microseconds||0)} µs (not a benchmark)`]];
    if(identity.x_le_hex)fields.push(['Point X / Y',`${identity.x_le_hex} / ${identity.y_le_hex}`]);
    for(const [k,v] of fields)dl.append(el('dt','',k),el('dd','',v));box.append(dl);
    if(identity.mode!=='native_ecai')box.append(el('p','ef-small','Native curve retrieval is not active in this result. No elliptic-curve execution is claimed.'));
  }
  function drawMap(){
    const map=$('efMap');map.replaceChildren();if(!fixture)return;
    const nodes=new Map(fixture.nodes.map(n=>[n.id,n])),f=current();
    const defs=svg('defs');const pattern=svg('pattern',{id:'efGrid',width:40,height:40,patternUnits:'userSpaceOnUse'});pattern.append(svg('path',{d:'M40 0H0V40',fill:'none',stroke:'#254057','stroke-width':.7}));defs.append(pattern);
    const marker=svg('marker',{id:'efArrow',viewBox:'0 0 10 10',refX:9,refY:5,markerWidth:5,markerHeight:5,orient:'auto-start-reverse'});marker.append(svg('path',{d:'M0 0L10 5L0 10Z',fill:'#4ce0cd'}));defs.append(marker);map.append(defs,svg('rect',{width:960,height:590,fill:'url(#efGrid)'}));
    map.append(svg('text',{x:28,y:36,fill:'#9eb0c0','font-size':11,'letter-spacing':2},'ECAI / SYNTHETIC AIRSPACE'));
    const pairs=new Map();
    for(const edge of fixture.edges){
      const a=nodes.get(edge.source),b=nodes.get(edge.target),closed=options.closed_edges.includes(edge.id),k=[edge.source,edge.target].sort().join(':');
      const other=pairs.get(k)||0;pairs.set(k,other+1);
      // Slight directional offset prevents opposite corridors from overlapping.
      const dx=b.x-a.x,dy=b.y-a.y,len=Math.hypot(dx,dy)||1,offset=fixture.edges.some(e=>e.source===edge.target&&e.target===edge.source)?5:0;
      const ox=-dy/len*offset,oy=dx/len*offset,d=`M${a.x+ox},${a.y+oy} L${b.x+ox},${b.y+oy}`;
      const group=svg('g',{role:'button',tabindex:0,'aria-label':`${closed?'Reopen':'Close'} corridor ${edge.id}`});
      group.append(svg('path',{d,stroke:closed?'#ed7881':'#36556c','stroke-width':closed?2.4:1.5,'stroke-dasharray':closed?'5 4':'none',fill:'none'}),svg('path',{d,class:'ef-edge-hit'}),svg('title',{},`${edge.id} · ${edge.minutes} min (synthetic). Click to ${closed?'reopen':'close'}.`));
      if(closed)group.append(svg('text',{x:(a.x+b.x)/2+ox,y:(a.y+b.y)/2+oy,fill:'#ff96a0','font-size':16,'text-anchor':'middle','paint-order':'stroke',stroke:'#0d2339','stroke-width':4},'×'));
      const toggle=()=>toggleClosure('closed_edges',edge.id);group.addEventListener('click',toggle);group.addEventListener('keydown',e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();toggle();}});map.append(group);
    }
    const drawRoute=(r,base)=>{if(!r?.nodes?.length)return;const pts=r.nodes.map(id=>nodes.get(id));
      const line=svg('polyline',{points:pts.map(p=>`${p.x},${p.y}`).join(' '),fill:'none',stroke:base?'#d7e0ea':f?.status==='diverted'?'#f7c36d':'#4ce0cd','stroke-width':base?3:4,'stroke-dasharray':base?'8 7':'none',opacity:base?.6:1,'stroke-linejoin':'round',class:'ef-route-visual'});
      if(!base)line.setAttribute('marker-end','url(#efArrow)');map.append(line);};
    if(f){drawRoute(f.baseline,true);drawRoute(f.selected,false);}
    for(const n of fixture.nodes){
      const closed=options.closed_airports.includes(n.id),airport=n.kind==='airport';
      const g=svg('g',airport?{role:'button',tabindex:0,'aria-label':`${closed?'Reopen':'Close'} airport ${n.id}`}:{}) ;
      if(airport)g.append(svg('circle',{cx:n.x,cy:n.y,r:12,fill:closed?'#5c2c42':'#153c50',stroke:closed?'#e67d8d':'#47758a','stroke-width':1}));
      g.append(svg('circle',{cx:n.x,cy:n.y,r:airport?4:3,fill:closed?'#f996a0':'#b1d2df'}),svg('text',{x:n.x,y:n.y+(airport?29:19),fill:airport?'#e2edf5':'#89a8bb','font-size':airport?13:10,'font-weight':airport?650:400,'text-anchor':'middle'},n.id));
      if(airport){g.append(svg('text',{x:n.x,y:n.y+42,fill:'#8099ae','font-size':9,'text-anchor':'middle'},n.name));g.addEventListener('click',()=>toggleClosure('closed_airports',n.id));g.addEventListener('keydown',e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();toggleClosure('closed_airports',n.id);}});}
      map.append(g);
    }
    if(f){const p=nodes.get(f.current);if(p){const aircraft=svg('g',{id:'efAircraft',transform:`translate(${p.x},${p.y})`,class:'ef-aircraft'});aircraft.append(svg('circle',{r:20,fill:'#4ce0cd',opacity:.14}),svg('path',{d:'M0 -13 L4 -2 L14 4 L14 7 L3 4 L3 10 L7 13 L7 15 L0 12 L-7 15 L-7 13 L-3 10 L-3 4 L-14 7 L-14 4 L-4 -2 Z',fill:f.age_s>120?'#f996a0':'#6df0df',stroke:'#0d2339','stroke-width':1.2,transform:'rotate(75)'}));map.append(aircraft);map.append(svg('text',{x:28,y:60,fill:'#64d6cf','font-size':12},`${f.id} · ${LABELS[f.status]} · snapshot T${options.tick}`));}}
  }
  function stopProjection(){cancelAnimationFrame(frame);frame=0;projection=false;$('efProject').textContent='Play route projection ▷';$('efProjectionLabel').textContent='Select a flight below. Click a corridor or airport to toggle a simulated closure.';}
  function playProjection(){
    if(projection){stopProjection();drawMap();return;}
    const f=current();if(!f?.selected?.edges.length)return;
    if(matchMedia('(prefers-reduced-motion: reduce)').matches){$('efProjectionLabel').textContent='Route projection is disabled by your reduced-motion preference.';return;}
    const nodes=new Map(fixture.nodes.map(n=>[n.id,n]));const points=f.selected.nodes.map(id=>nodes.get(id));const start=performance.now();projection=true;$('efProject').textContent='Stop projection □';$('efProjectionLabel').textContent='Visual projection only. The pinned tracking snapshot and route decision do not change.';
    const tick=now=>{if(!projection||!routingVisible()){stopProjection();return;}const progress=Math.min((now-start)/6500,1)*(points.length-1),i=Math.min(Math.floor(progress),points.length-2),t=progress-i,a=points[i],b=points[i+1];
      $('efAircraft')?.setAttribute('transform',`translate(${a.x+(b.x-a.x)*t},${a.y+(b.y-a.y)*t})`);
      if(progress>=points.length-1){stopProjection();drawMap();}else frame=requestAnimationFrame(tick);};frame=requestAnimationFrame(tick);
  }
  async function verify(){
    if(!report||verifying)return;verifying=true;const id=requestId,receipt=report.receipt;$('efVerify').disabled=true;$('efVerifyStatus').textContent='Replaying the declared snapshot…';
    try{const r=await api('verify',receipt);if(id!==requestId)return;$('efVerifyStatus').textContent=r.verified?'✓ Exact replay matched the packaged fixture and declared constraints. This is not safety certification.':'Replay did not match.';}
    catch(e){if(id===requestId)$('efVerifyStatus').textContent=`Replay failed: ${e.message}`;}
    finally{verifying=false;$('efVerify').disabled=!report;}
  }
  function exportReceipt(){if(!report)return;const blob=new Blob([JSON.stringify({receipt:report.receipt,index_identity:report.index_identity,notice:report.notice},null,2)+'\n'],{type:'application/json'});const url=URL.createObjectURL(blob),a=el('a');a.href=url;a.download=`ecai-flight-${options.scenario}-t${options.tick}.json`;document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),1000);}
  on($('efRun'),'click',()=>void refresh());on($('efReset'),'click',()=>{options.objective='time';options.tick=0;selected='ECA101';preset('normal');});
  on($('efObjective'),'change',e=>{options.objective=e.target.value;void refresh();});on($('efTick'),'change',e=>{options.tick=Number(e.target.value);void refresh();});
  on($('efClosure'),'change',e=>{if(!e.target.value)return;const [field,id]=e.target.value.split(':');e.target.value='';toggleClosure(field,id);});
  for(const [id,key] of [['efCongestion','congestion'],['efStale','stale_tracking'],['efFuel','tight_fuel']])on($(id),'change',e=>{options[key]=e.target.checked;void refresh();});
  on($('efProject'),'click',playProjection);on($('efVerify'),'click',()=>void verify());on($('efExport'),'click',exportReceipt);
  const observer=new MutationObserver(()=>{if(visible()){if(!fixture)void boot();}else{stopProjection();}});observer.observe(root,{attributes:true,attributeFilter:['hidden','class']});
  on(document,'visibilitychange',()=>{if(!routingVisible())stopProjection();});
  on(root,'ef-tab-change',()=>{if(!routingVisible())stopProjection();});
  const publicApi={refresh,dispose(){traffic.dispose();disposed=true;requestId++;controller?.abort();stopProjection();events.abort();observer.disconnect();},setVisible(value){if(value&&!fixture)void boot();else if(!value)stopProjection();}};
  root._flightController=publicApi;if(visible())void boot();return publicApi;
}
if(document.getElementById('flightRouting'))window.EcaiFlightRouting=initFlightRouting();

const previewTheme=document.getElementById('efPreviewTheme');
if(previewTheme)previewTheme.addEventListener('change',e=>{document.documentElement.dataset.theme=e.target.value;});
