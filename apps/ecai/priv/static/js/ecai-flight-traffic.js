/* Read-only traffic context. No keys, cross-origin fetches, synthetic aircraft,
 * inferred itineraries, or calls to the routing/dispatch APIs. */
const nf=new Intl.NumberFormat('en-AU');
const STATES={disabled:'NOT CONNECTED',license_required:'PERMISSION REQUIRED',starting:'CONNECTING',live:'LIVE SNAPSHOT',cached:'CACHED SNAPSHOT',stale:'STALE SNAPSHOT',degraded:'FEED DEGRADED',unavailable:'UNAVAILABLE',test_fixture:'TEST FIXTURE'};
const MESSAGES={disabled:'Live observations are not enabled. A node administrator can connect a permitted OpenSky feed in Settings → External services; the dated traffic context remains available.',license_required:'The operator must confirm the required OpenSky licence or permission before enabling provider requests.',starting:'The shared server is retrieving its first observation snapshot.',live:'Provider-observed positions. These are not flight plans or aircraft commands.',cached:'Showing a cached provider snapshot. It is not a current position report.',stale:'This observation snapshot is stale. Do not treat these positions as current.',degraded:'The latest provider request failed. The last successful snapshot is retained with its original timestamp.',unavailable:'No usable provider snapshot is available. Check connectivity, credentials, permission and provider quotas.',test_fixture:'GENERATED TEST OBSERVATIONS. Used only by the test harness, never an actual provider count.'};
function el(tag,cls='',text=null){const e=document.createElement(tag);if(cls)e.className=cls;if(text!==null)e.textContent=String(text);return e;}
function number(v){return Number.isFinite(v)?nf.format(v):'—';}
function age(s){return !Number.isFinite(s)?'—':s<60?`${Math.floor(s)} s`:s<3600?`${Math.floor(s/60)} min ${Math.floor(s%60)} s`:`${(s/3600).toFixed(1)} h`;}
function link(text,url){const e=el('a','',text);e.href=url;e.target='_blank';e.rel='noopener noreferrer';return e;}
export function initTraffic(root){
  if(!root||!root.querySelector('#efTrafficPanel'))return {dispose(){}};
  const $=id=>root.querySelector(`#${id}`),abort=new AbortController();
  let context=null,land=[],feed=null,receivedAt=0,serverAt=0,pollTimer=0,clockTimer=0,request=null,seq=0,disposed=false,selected=null,plots=[],staticLoaded=false;
  const canvas=$('efRadar'),ctx=canvas.getContext('2d');
  const active=()=>!disposed&&!root.hidden&&!$('efTrafficPanel').hidden&&!document.hidden&&root.getClientRects().length>0;
  const on=(node,name,fn)=>node?.addEventListener(name,fn,{signal:abort.signal});
  function snapshotAge(){if(!feed?.snapshot?.time)return null;return Math.max(0,serverAt-feed.snapshot.time+(performance.now()-receivedAt)/1000);}
  function state(){if(!feed)return 'starting';if(!feed.snapshot)return feed.status||'unavailable';if(feed.status==='test_fixture')return 'test_fixture';const a=snapshotAge();if(a>1800)return 'stale';if(feed.error_code)return 'degraded';return a>120?'cached':'live';}
  async function get(path,signal){const s=AbortSignal.any([signal,AbortSignal.timeout(15000)]);const r=await fetch(path,{headers:{Accept:'application/json'},credentials:'omit',cache:'no-store',signal:s});if(!r.ok)throw new Error(`HTTP ${r.status}`);return r.json();}
  function metric(label,value,note){const e=el('div','ef-metric');e.append(el('span','ef-metric-label',label),el('strong','',value),el('span','',note));return e;}
  function renderContext(){
    const s=state(),count=feed?.snapshot?.counts?.airborne_observed;
    const label=s==='test_fixture'?'Test airborne observations':s==='live'?'Airborne observed':'Airborne in snapshot';
    const note=feed?.snapshot?`${STATES[s]||s} · provider coverage only`:'No feed connected · not estimated';
    $('efTrafficMetrics').replaceChildren(metric(label,number(count),note),metric('Tracked flights / day',number(context?.daily_flights),context?`7-day average to ${context.period_end}`:'Loading dated source context'),metric('International / day',number(context?.daily_international),'Same seven-day tracked-flight dataset'),metric('Domestic / day',number(context?.daily_domestic),'Daily activity, not airborne right now'));
    const source=$('efTrafficSource');source.replaceChildren();
    if(context){source.append(link(context.provider,context.source_url),el('span','',`Retrieved ${context.retrieved_on} · ${context.licence} · not a live counter`));if(context.forecast)source.append(link(`IATA 2026 forecast: ≈${number(context.forecast.daily_average_rounded)}/day (annual average)`,context.forecast.source_url));}
  }
  function renderFeed(){
    const s=state(),snap=feed?.snapshot,c=snap?.counts,badge=$('efFeedBadge');badge.dataset.state=s;badge.textContent=STATES[s]||'UNAVAILABLE';
    $('efFeedMessage').textContent=(MESSAGES[s]||MESSAGES.unavailable)+(feed?.error_code?` Provider status: ${feed.error_code}.`:'');
    $('efFeedTime').textContent=snap?.time?new Date(snap.time*1000).toISOString().replace('T',' ').replace('.000Z',' UTC'):'—';
    $('efFeedAge').textContent=age(snapshotAge());
    $('efObservedCount').textContent=number(c?.airborne_observed);$('efPositionedCount').textContent=number(c?.positioned_airborne);
    const now=serverAt+(performance.now()-receivedAt)/1000;
    $('efNextPoll').textContent=feed?.next_poll_at?age(Math.max(0,feed.next_poll_at-now)):'Not scheduled';
    $('efRadarCount').textContent=snap?`${number(snap.aircraft.length)} plotted / ${number(c?.positioned_airborne)} positioned · ${snap.truncated?'display subset; not a sample estimate':'all retained positions'}`:'No positions plotted';
    $('efRadarEmpty').hidden=!!snap?.aircraft?.length;
    const empty=$('efRadarEmpty');empty.firstElementChild.textContent=snap?'No usable positions in this snapshot':'No live snapshot loaded';
    empty.lastElementChild.textContent=snap?'The provider may have no fresh, positioned airborne observations. Zero is valid; no aircraft are invented.':'Enable a permitted feed on the server to see provider observations. Dated daily-flight context is available above.';
    renderContext();draw();
  }
  function aircraft(){return feed?.snapshot?.aircraft||[];}
  function describe(a){const t=serverAt+(performance.now()-receivedAt)/1000;return `${a.callsign||a.icao24} · ${a.latitude.toFixed(3)}, ${a.longitude.toFixed(3)} · ${a.altitude_m===null?'altitude unavailable':`${number(Math.round(a.altitude_m))} m barometric altitude`} · position ${age(Math.max(0,t-a.time_position))} old. Observation only; itinerary and fuel unknown.`;}
  function choose(a){selected=a.icao24;$('efObservationDetail').textContent=describe(a);draw();}
  function renderRows(){
    const rows=$('efTrafficRows'),q=$('efTrafficSearch').value.trim().toUpperCase();
    const matches=aircraft().filter(a=>`${a.callsign||''} ${a.icao24}`.toUpperCase().includes(q));rows.replaceChildren();
    $('efObservationSummary').textContent=feed?.snapshot?`${number(matches.length)} matching · showing first ${Math.min(matches.length,25)}`:'No snapshot';
    const now=serverAt+(performance.now()-receivedAt)/1000;
    for(const a of matches.slice(0,25)){const tr=el('tr'),id=el('td'),b=el('button','ef-flight-button',a.callsign||'No callsign');b.type='button';b.setAttribute('aria-label',`Inspect observation ${a.icao24}`);b.addEventListener('click',()=>choose(a));id.append(b,el('small','',a.icao24));tr.append(id,el('td','',`${a.latitude.toFixed(2)}, ${a.longitude.toFixed(2)}`),el('td','',a.altitude_m===null?'—':`${number(Math.round(a.altitude_m))} m`),el('td','',a.velocity_mps===null?'—':`${number(Math.round(a.velocity_mps*3.6))} km/h`),el('td','',age(Math.max(0,now-a.time_position))));rows.append(tr);}
    if(!matches.length){const tr=el('tr'),td=el('td','ef-empty',feed?.snapshot?'No observations match this filter.':'No provider snapshot. The synthetic routing lab is available separately.');td.colSpan=5;tr.append(td);rows.append(tr);}
  }
  function draw(){
    if(!ctx)return;const rect=canvas.getBoundingClientRect();if(!rect.width||!rect.height)return;
    const dpr=Math.min(devicePixelRatio||1,2),w=rect.width,h=rect.height;canvas.width=Math.round(w*dpr);canvas.height=Math.round(h*dpr);ctx.setTransform(dpr,0,0,dpr,0,0);ctx.fillStyle='#0b1a2b';ctx.fillRect(0,0,w,h);
    const project=(lon,lat)=>[(lon+180)/360*w,(90-lat)/180*h];
    ctx.strokeStyle='#1a3248';ctx.lineWidth=.5;
    for(let lon=-180;lon<=180;lon+=30){const [x]=project(lon,0);ctx.beginPath();ctx.moveTo(x,0);ctx.lineTo(x,h);ctx.stroke();}
    for(let lat=-60;lat<=60;lat+=30){const [,y]=project(0,lat);ctx.beginPath();ctx.moveTo(0,y);ctx.lineTo(w,y);ctx.stroke();}
    ctx.fillStyle='#172e42';ctx.strokeStyle='#355168';ctx.lineWidth=.7;
    for(const ring of land){ctx.beginPath();for(let i=0;i<ring.length;i++){const [x,y]=project(...ring[i]);if(i)ctx.lineTo(x,y);else ctx.moveTo(x,y);}ctx.closePath();ctx.fill();ctx.stroke();}
    const s=state(),stale=['stale','cached','degraded'].includes(s);ctx.fillStyle=stale?'#e4bf7d':'#53d6c9';ctx.globalAlpha=stale?.55:.86;plots=[];
    const all=aircraft();const radius=all.length>5000?1.05:all.length>1500?1.45:2.2;
    ctx.beginPath();for(const a of all){const [x,y]=project(a.longitude,a.latitude);ctx.moveTo(x+radius,y);ctx.arc(x,y,radius,0,2*Math.PI);plots.push({x,y,a});}ctx.fill();ctx.globalAlpha=1;
    const chosen=plots.find(p=>p.a.icao24===selected);if(chosen){ctx.beginPath();ctx.arc(chosen.x,chosen.y,7,0,2*Math.PI);ctx.strokeStyle='#ffffff';ctx.lineWidth=1.5;ctx.stroke();}
    ctx.fillStyle='#a4bfd4';ctx.font='10px ui-sans-serif,system-ui';ctx.fillText('ECAI / GLOBAL OBSERVATION LAYER',15,22);
    if(s==='test_fixture'){ctx.fillStyle='#ffd28c';ctx.font='bold 12px ui-sans-serif,system-ui';ctx.fillText('GENERATED TEST DATA — NOT LIVE',15,h-16);}
    canvas.setAttribute('aria-label',`World overview: ${all.length} plotted observations; ${STATES[s]||s}. An accessible observation table follows.`);
  }
  function validateFeed(result){
    if(!result||typeof result.status!=='string'||!Object.hasOwn(STATES,result.status))throw new Error('Malformed traffic status');
    const s=result.snapshot;if(s==null)return;
    if(!Array.isArray(s.aircraft)||s.aircraft.length>12000||!Number.isFinite(s.time)||!s.counts)throw new Error('Malformed snapshot');
    for(const k of ['airborne_observed','positioned_airborne'])if(!Number.isInteger(s.counts[k])||s.counts[k]<0||s.counts[k]>60000)throw new Error('Malformed count');
    if(s.counts.airborne_observed<s.counts.positioned_airborne||s.counts.positioned_airborne<s.aircraft.length)throw new Error('Inconsistent counts');
    const ids=new Set();
    for(const a of s.aircraft){
      if(!a||typeof a.icao24!=='string'||!/^[a-f0-9]{6}$/.test(a.icao24)||ids.has(a.icao24)||typeof a.callsign!=='string'||a.callsign.length>16)throw new Error('Malformed aircraft identity');
      ids.add(a.icao24);
      if(!Number.isFinite(a.latitude)||a.latitude<-90||a.latitude>90||!Number.isFinite(a.longitude)||a.longitude<-180||a.longitude>180||!Number.isInteger(a.time_position))throw new Error('Malformed aircraft position');
      if(![a.altitude_m,a.velocity_mps,a.heading_deg].every(n=>n===null||Number.isFinite(n)))throw new Error('Malformed aircraft values');
    }
  }
  function pause(){clearTimeout(pollTimer);seq++;request?.abort();request=null;$('efTrafficRefresh').disabled=false;}
  function schedule(){clearTimeout(pollTimer);if(active())pollTimer=setTimeout(refresh,feed?.status==='starting'?3000:30000);}
  async function refresh(){
    if(!active()||request)return;const id=++seq;request=new AbortController();$('efTrafficRefresh').disabled=true;
    try{const result=await get('/ecai/flights/traffic',request.signal);if(disposed||id!==seq)return;
      validateFeed(result);
      feed=result;receivedAt=performance.now();serverAt=Number.isFinite(result.server_time)?result.server_time:Date.now()/1000;
      selected=null;$('efObservationDetail').textContent='Select an observation on the map or in the table. Departure, destination, passenger counts and fuel are not inferred from a position report.';renderFeed();renderRows();
    }catch(e){if(disposed||id!==seq||e.name==='AbortError')return;
      if(feed?.snapshot){feed={...feed,error_code:'traffic_endpoint_unavailable'};}
      else{feed={status:'unavailable',snapshot:null,error_code:e.name==='TimeoutError'?'traffic_endpoint_timeout':'traffic_endpoint_unavailable'};receivedAt=performance.now();serverAt=Date.now()/1000;}
      renderFeed();renderRows();
    }finally{if(id===seq){request=null;$('efTrafficRefresh').disabled=false;schedule();}}
  }
  async function loadStatic(){if(staticLoaded||disposed)return;staticLoaded=true;
    const [c,l]=await Promise.allSettled([get('/static/js/ecai-flight-traffic-context.json?v=flight-v3',abort.signal),get('/static/js/ecai-flight-land.json?v=flight-v3',abort.signal)]);
    if(disposed)return;if(c.status==='fulfilled')context=c.value;if(l.status==='fulfilled'&&Array.isArray(l.value.rings))land=l.value.rings;renderContext();draw();
  }
  function selectTab(which){const traffic=which==='traffic';for(const [id,onState] of [['efTrafficTab',traffic],['efRoutingTab',!traffic]]){$(id).setAttribute('aria-selected',String(onState));$(id).tabIndex=onState?0:-1;}
    $('efTrafficPanel').hidden=!traffic;$('efRoutingPanel').hidden=traffic;
    if(traffic){loadStatic();draw();refresh();}else{pause();}root.dispatchEvent(new CustomEvent('ef-tab-change',{detail:{traffic}}));
  }
  on($('efTrafficTab'),'click',()=>selectTab('traffic'));on($('efRoutingTab'),'click',()=>selectTab('routing'));
  for(const id of ['efTrafficTab','efRoutingTab'])on($(id),'keydown',e=>{if(['ArrowLeft','ArrowRight','Home','End'].includes(e.key)){e.preventDefault();const target=e.key==='Home'?'traffic':e.key==='End'?'routing':$('efTrafficTab').getAttribute('aria-selected')==='true'?'routing':'traffic';selectTab(target);$(target==='traffic'?'efTrafficTab':'efRoutingTab').focus();}});
  on($('efTrafficRefresh'),'click',refresh);on($('efTrafficSearch'),'input',renderRows);
  on(canvas,'pointermove',e=>{const r=canvas.getBoundingClientRect(),x=e.clientX-r.left,y=e.clientY-r.top;let nearest=null,best=49;for(const p of plots){const d=(p.x-x)**2+(p.y-y)**2;if(d<best){nearest=p;best=d;}}const t=$('efRadarTooltip');t.hidden=!nearest;if(nearest)t.textContent=describe(nearest.a);});
  on(canvas,'pointerleave',()=>{$('efRadarTooltip').hidden=true;});on(canvas,'click',e=>{const r=canvas.getBoundingClientRect(),x=e.clientX-r.left,y=e.clientY-r.top;let found=null,best=100;for(const p of plots){const d=(p.x-x)**2+(p.y-y)**2;if(d<best){found=p;best=d;}}if(found)choose(found.a);});
  const resize=new ResizeObserver(draw);resize.observe(canvas);
  const observer=new MutationObserver(()=>{if(active()){loadStatic();refresh();draw();}else{pause();}});observer.observe(root,{attributes:true,attributeFilter:['hidden','class']});
  on(document,'visibilitychange',()=>{if(active()){refresh();draw();}else{pause();}});
  clockTimer=setInterval(()=>{if(active()){renderFeed();if(!$('efTrafficRows').contains(document.activeElement))renderRows();if(selected){const a=aircraft().find(x=>x.icao24===selected);if(a)$('efObservationDetail').textContent=describe(a);}}},15000);
  renderContext();renderRows();if(active()){loadStatic();refresh();}
  return {refresh,dispose(){disposed=true;seq++;abort.abort();request?.abort();clearTimeout(pollTimer);clearInterval(clockTimer);resize.disconnect();observer.disconnect();}};
}
