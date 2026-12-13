const human = value => typeof value === 'string' ? value.replaceAll('_',' ') : '—';
const num = value => Number.isSafeInteger(value) && value >= 0 ? value.toLocaleString() : '—';
const utc = value => Number.isSafeInteger(value) && value > 0 && value < 253402300800 ? new Date(value*1000).toISOString().replace('T',' ').replace('.000Z',' UTC') : 'Never';
const yn = value => typeof value === 'boolean' ? (value ? 'Yes' : 'No') : '—';
export function deriveBitcoinL2(snapshot, now = Math.floor(Date.now()/1000)) {
  const fresh = snapshot?.fresh === true && Number.isSafeInteger(snapshot.updated_at) && snapshot.updated_at >= now-15 && snapshot.updated_at <= now+5;
  const core = snapshot?.bitcoin || {}, peers = Array.isArray(snapshot?.peers) ? snapshot.peers : [];
  const observed = fresh ? peers.filter(p => Number.isSafeInteger(p.last_seen) && p.last_seen > 0 && p.last_seen >= now-120 && p.last_seen <= now+5) : [];
  const heights = observed.map(p=>p.remote_height).filter(h=>Number.isSafeInteger(h)&&h>=0);
  const max = heights.length ? Math.max(...heights) : null;
  const local = fresh && core.state === 'ready' && Number.isSafeInteger(core.height) && core.height>=0 && Number.isSafeInteger(core.checked_at) && core.checked_at>=now-30 && core.checked_at<=now+5 ? core.height : null;
  const comparison = max!==null && local!==null ? {local,peer:max,remaining:Math.max(0,max-local),fraction:max===0?1:Math.min(1,local/max)} : null;
  return {fresh,core,peers,observed,local,comparison};
}

export function initBitcoinL2({request,canManage}) {
  const $ = id => document.getElementById(id);
  const text = (id,v) => { const el=$(id); if(el) el.textContent=v; };
  let visible=false, timer=null, controller=null, epoch=0, registration=null;
  function fields(id,pairs) {
    const root=$(id); root.replaceChildren();
    for(const [k,v] of pairs){ const dt=document.createElement('dt'),dd=document.createElement('dd');dt.textContent=k;dd.textContent=String(v??'—');root.append(dt,dd); }
  }
  function render(snapshot) {
    const d=deriveBitcoinL2(snapshot), c=d.core, r=snapshot?.registration||{}, l=snapshot?.link||{}, m=snapshot?.metrics||{};
    text('btcL2State',snapshot ? (d.fresh?human(snapshot.state):human(snapshot.state==='service_not_reporting'?'service_not_reporting':snapshot.state==='invalid_status'?'invalid_status':'stale_or_unavailable')) : '—');
    text('btcL2LinkSummary',d.fresh?`${l.interface||'No interface'} · ${l.carrier===true?'carrier up':l.carrier===false?'no carrier':'waiting'} · 0x88B6`:'No live status');
    text('btcL2Height',d.local===null?'—':num(d.local));text('btcL2CoreSummary',d.fresh?human(c.state):'No live RPC status');
    text('btcL2Peers',d.fresh?num(d.peers.length):'—');text('btcL2PeerSummary',`${d.observed.length} recently observed (120s)`);
    text('btcL2Submitted',d.fresh?num(m.submitted_blocks):'—');text('btcL2Bytes',d.fresh&&Number.isSafeInteger(m.received_block_bytes)?`${num(m.received_block_bytes)} block bytes since daemon start`:'Since daemon start');
    fields('btcL2Identity',[['Transport node ID',r.node_id],['Public key',r.public_key],['Realm',r.realm],['Interface',l.interface],['MAC',r.mac],['MTU',l.mtu],['Administratively up',yn(l.admin_up)],['Carrier',yn(l.carrier)]]);
    fields('btcL2Chain',[['Configured network',r.network],['Core state',human(c.state)],['Active height',num(c.height)],['Known headers',num(c.headers)],['Active tip',c.tip],['Initial block download',yn(c.ibd)],['Pruned',yn(c.pruned)],['RPC checked',utc(c.checked_at)],['Served replies',num(m.served_replies)]]);
    registration=d.fresh&&r.mac&&r.node_id&&r.protocol==='ecai-btc-ethernet-v1'?r:null; $('btcL2Copy').disabled=!registration;
    const progress=$('btcL2Progress'); progress.hidden=!d.comparison; progress.value=d.comparison?.fraction??0;
    text('btcL2ProgressText',d.comparison?`${num(d.comparison.local)} / ${num(d.comparison.peer)} reported height · ${num(d.comparison.remaining)} height difference (not a verified global lag)`:'No current comparison.');
    const tbody=$('btcL2PeerRows'); tbody.replaceChildren();
    for(const peer of d.peers){const tr=document.createElement('tr');for(const value of [`${peer.node_id||'—'} · ${peer.mac||'—'}`,utc(peer.last_seen),num(peer.remote_height),`${human(peer.state)}${peer.error?' · '+human(peer.error):''}`,num(peer.submitted)]){const td=document.createElement('td');td.textContent=value;tr.append(td);}tbody.append(tr);}
    text('btcL2Empty',d.peers.length?(d.fresh?'Registered peers; observations may be old.':'Historical snapshot only; do not treat as live.'):'No registered peers in this snapshot.');
  }
  function reset(){epoch++;clearTimeout(timer);timer=null;controller?.abort();controller=null;render(null);text('btcL2Notice',canManage()?'Waiting for node status.':'A node-administrator session is required.');}
  async function refresh(){
    if(!visible||!canManage()){reset();return;}
    if(controller)return;
    clearTimeout(timer);timer=null;const token=epoch; const ctl=new AbortController();controller=ctl;
    try{
      const data=await request('/ecai/admin/bitcoin-l2',{signal:ctl.signal});
      if(token!==epoch||!visible||!canManage())return;
      render(data); const d=deriveBitcoinL2(data);
      text('btcL2Notice',d.fresh?`Live daemon heartbeat · ${utc(data.updated_at)}`:data?.state==='service_not_reporting'?'Service not reporting. Install/start ecai-bitcoin-l2 on this node.':'No fresh status. Check the service journal.');
    }catch(_){if(token===epoch){render(null);text('btcL2Notice','Status unavailable or access denied.');}}
    finally{if(token===epoch){controller=null;if(visible&&canManage())timer=setTimeout(refresh,5000);}}
  }
  $('btcL2Refresh').addEventListener('click',()=>{void refresh();});
  $('btcL2Copy').addEventListener('click',async()=>{if(!registration||!canManage()||!visible)return;const token=epoch;try{await navigator.clipboard.writeText(JSON.stringify(registration,null,2));if(token===epoch)text('btcL2Notice','Public registration card copied.');}catch(_){if(token===epoch)text('btcL2Notice','Clipboard unavailable. Use ecai-bitcoin-l2 identity.');}});
  return {refresh,reset,setVisible(next){if(visible===next)return;visible=next;if(!visible)reset();else void refresh();},accessChanged(){if(!canManage())reset();else if(visible)void refresh();}};
}
