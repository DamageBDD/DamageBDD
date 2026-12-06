import {FlowClient,verifyEnvelope} from './api.mjs';
const $=s=>document.querySelector(s);
const esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const labels={practice_approve:'Practice review',challenge:'Evidence challenge',propose_scenario:'Scenario draft'};
const api=new FlowClient();
const state={view:'flow',catalog:[],bundles:new Map(),session:null,runs:new Map(),filter:'All',busy:false};
const errorText={connection_failed:'Connection interrupted. Retry the same action; its submission key is preserved.',
  session_expired:'This practice session has expired. Start a new session to continue.',
  stale_bundle:'The evidence bundle has changed. Reload and inspect the current version.',
  fresh_run_required:'Replay the current checks before recording this practice review.',
  session_complete:'This session is complete. Your contributions are in Impact.',
  already_contributed:'You already recorded this type of contribution for this mission.',
  rate_limited:'Too many new sessions. Try again after a minute.',
  demo_capacity_full:'The sandbox is at capacity. Try again later.',
  replay_limit:'This session has reached its bounded replay limit.',
  note_required:'Add a specific note of at least eight characters.',
  scenario_required:'Complete Given, When and Then with at least three characters each.'};
function status(message,error=false){$('#status').textContent=message;$('#status').classList.toggle('error',error);}
function showError(e){if(e.status===401){state.session=null;api.token='';saveToken('');render();}status(errorText[e.code]||e.message||'Something went wrong.',true);}
function saveToken(token){try{token?sessionStorage.setItem('ecai-flow-demo-token',token):sessionStorage.removeItem('ecai-flow-demo-token');}catch{/* In-memory mode remains usable. */}}
function hasSession(){return state.session&&!state.session.complete;}
function done(id,kind){return state.session?.receipts.some(r=>r.mission_id===id&&r.kind===kind);}
function header(title,eyebrow='SANDBOX · NO PRODUCTION AUTHORITY'){
 return `<div class="dialog-head"><div><div class="eyebrow">${esc(eyebrow)}</div><h2 id="inspector-title">${esc(title)}</h2></div><button class="close" data-close aria-label="Close dialog">×</button></div>`;
}
function sessionCard(){
 const s=state.session;
 if(!s)return `<aside class="session"><div class="eyebrow">A SMALL, FINITE SESSION</div><h2>One useful thing is enough.</h2><p>Choose a contribution budget. Stop when you’re done. There’s no streak to protect.</p><label for="budget">Today’s practice</label><select id="budget"><option value="1">1 contribution</option><option value="3" selected>3 contributions</option><option value="5">5 contributions</option></select><button class="primary" data-start>Start a sandbox session <span aria-hidden="true">↗</span></button><small>No account. No payment. Session history expires after two hours or a server restart.</small></aside>`;
 return `<aside class="session"><div class="eyebrow">${s.complete?'A GOOD PLACE TO STOP':'YOUR SESSION'}</div><h2>${s.complete?'You made a contribution.':'Small actions add up.'}</h2><div class="session-counter">${s.contribution_count} <small>/ ${s.budget} recorded</small></div><progress class="progress" max="${s.budget}" value="${s.contribution_count}" aria-label="Session contributions"></progress><p>${s.complete?'Review your receipts, then leave feeling finished.':'A challenge and a missing scenario count just as much as a practice review.'}</p><button class="primary" data-view="impact">${s.complete?'See your receipts':'View session impact'} <span aria-hidden="true">↗</span></button><small>Practice contributions only. No public reputation or real-world impact is claimed.</small></aside>`;
}
function card(entry){
 const b=state.bundles.get(entry.id),r=state.runs.get(entry.id);if(!b)return '';
 return `<article class="card" id="mission-${esc(b.id)}"><div class="card-body"><div class="card-meta"><span class="mission-label">${esc(b.mission)}</span><span>~${b.estimated_minutes} min · Fixed fixture</span></div><h2>${esc(b.title)}</h2><p>${esc(b.summary)}</p><div class="comparison"><div><strong>BEFORE</strong>${esc(b.before)}</div><div><strong>CANDIDATE</strong>${esc(b.after)}</div></div><div class="evidence-line"><span class="evidence-dot" aria-hidden="true"></span>${r?`${r.candidate_passed}/${r.total} bounded candidate checks passed · Sandbox`:'Versioned bundle · Checks not replayed in this session'}</div></div><div class="card-actions"><button class="primary" data-inspect="${b.id}">Inspect evidence <span aria-hidden="true">↗</span></button><button class="quiet" data-action="propose_scenario" data-id="${b.id}" ${!hasSession()||done(b.id,'propose_scenario')?'disabled':''}>Add a scenario</button><button class="quiet" data-action="challenge" data-id="${b.id}" ${!hasSession()||done(b.id,'challenge')?'disabled':''}>Challenge</button></div></article>`;
}
function flow(){
 const selected=state.filter==='All'?state.catalog:state.catalog.filter(x=>x.mission===state.filter);
 return `<div class="hero-grid"><section class="hero"><div class="eyebrow">YOUR ATTENTION, PUT TO WORK</div><h1>Scroll less.<br>Make something better.</h1><p>Inspect a claim. Find the missing case. Practice a careful review.<br>Small actions, with evidence you can actually open.</p><div class="hero-tags"><span>Evidence before approval</span><span>Finite sessions</span><span>No production access</span></div></section>${sessionCard()}</div><div class="section-heading"><h2>Something worth your attention</h2><p>Four missions. No manufactured urgency.</p></div><div class="filters" role="group" aria-label="Filter missions">${['All',...state.catalog.map(x=>x.mission)].map(f=>`<button class="filter ${state.filter===f?'active':''}" data-filter="${esc(f)}" aria-pressed="${state.filter===f}">${esc(f==='All'?'All missions':f)}</button>`).join('')}</div><div class="cards">${selected.map(card).join('')}</div><p class="end-note">You’ve reached the end of this fixture set.<br>There is no hidden next page, automatic approval or reward for staying longer.</p>`;
}
function missions(){return `<div class="page-intro"><div class="eyebrow">CHOOSE WHAT YOU CARE ABOUT</div><h1>Different systems.<br>The same careful questions.</h1><p>Every mission has an explicit claim, an illustrative patch, bounded examples and visible limitations. No live operational data is connected.</p></div><div class="mission-grid">${state.catalog.map(x=>`<article class="mission-tile"><div class="eyebrow">FIXED SANDBOX MISSION</div><h2>${esc(x.mission)}</h2><p>${esc(x.summary)}</p><button class="secondary" data-inspect="${x.id}">Open mission ↗</button></article>`).join('')}</div>`;}
function receiptRows(){const rs=state.session?.receipts||[];return rs.length?rs.map(r=>`<article class="receipt-row"><div><h3>${esc(labels[r.kind])} · ${esc(r.mission)}</h3><p>Recorded for practice · No maintainer acceptance or production authority</p></div><button class="secondary" data-receipt="${esc(r.receipt_id)}">Open receipt ↗</button></article>`).join(''):`<div class="empty">No contributions recorded yet. Start a session, inspect a mission, and ask a useful question.</div>`;}
function inbox(){return `<div class="page-intro"><div class="eyebrow">YOUR ACTIVITY, WITHOUT THE NOISE</div><h1>Inbox</h1><p>This first version records your own sandbox contributions. No one is pretending a maintainer reviewed them, and nothing is waiting on a production approval.</p></div>${receiptRows()}`;}
function impact(){const rs=state.session?.receipts||[];return `<div class="page-intro"><div class="eyebrow">A RECORD, NOT A SCOREBOARD</div><h1>${state.session?.complete?'A good place to stop.':'What your attention produced.'}</h1><p>These receipts describe practice contributions—not accepted repairs, saved money or measured real-world outcomes. Export what you want to keep before the session expires.</p></div><div class="metrics"><div class="metric"><strong>${rs.length}</strong><span>Practice contributions</span></div><div class="metric"><strong>${new Set(rs.map(x=>x.mission_id)).size}</strong><span>Missions explored through contributions</span></div><div class="metric"><strong>0</strong><span>Production actions authorized</span></div></div>${receiptRows()}<div class="end-note">No streak. No penalty for stopping.<br><button class="quiet" data-view="flow">Back to discovery</button>${state.session?'<button class="quiet" data-reset>Start another session</button>':''}</div>`;}
function render(){
 $('#page-label').textContent=state.view[0].toUpperCase()+state.view.slice(1);
 $('#inbox-count').textContent=state.session?.contribution_count||0;
 document.querySelectorAll('#navigation [data-view]').forEach(b=>{const on=b.dataset.view===state.view;b.classList.toggle('active',on);on?b.setAttribute('aria-current','page'):b.removeAttribute('aria-current');});
 $('#view').innerHTML=({flow,missions,inbox,impact}[state.view])();
}
async function start(){if(state.busy)return;state.busy=true;const button=$('[data-start]');if(button)button.disabled=true;
 try{const s=await api.request('/sessions',{budget:Number($('#budget')?.value||3)});api.token=s.token;saveToken(s.token);state.session=s;state.runs.clear();render();status('Session started. Inspect a mission before contributing.');}
 catch(e){showError(e);if(button)button.disabled=false;}finally{state.busy=false;}}
function inspect(id){const b=state.bundles.get(id);if(!b)return;const d=$('#inspector');d.dataset.id=id;
 d.innerHTML=header(b.title)+`<div class="dialog-content"><div class="notice"><strong>${esc(b.mission)} · Illustrative fixture, not a repository change</strong><p>No real assets or systems are affected. These examples are not a proof of general correctness.</p></div><p>${esc(b.question)}</p><div class="behavior"><div><strong>Given</strong>${esc(b.given)}</div><div><strong>When</strong>${esc(b.when)}</div><div><strong>Then</strong>${esc(b.then)}</div></div><div id="run-area">${runArea(id)}</div><details><summary>Inspect the illustrative patch</summary><pre>${esc(b.patch)}</pre><p>The diff illustrates the fixed evaluator’s baseline and candidate rules. It is not queued for merging.</p></details><details><summary>Read the DamageBDD scenario</summary><pre>${esc(b.feature)}</pre><p>The packaged Damage step adapter can execute these same fixed checks. The replay button uses the fixture evaluator directly, not the Damage feature runner.</p></details><details open><summary>What this does not establish</summary><ul>${b.limitations.map(x=>`<li>${esc(x)}</li>`).join('')}</ul></details><details><summary>Version identity and exact fixture data</summary><p class="hash">Bundle SHA-256: ${esc(b.bundle_sha256)}<br>Runner: ${esc(b.runner_version)}<br>Policy: ${esc(b.policy_version)}</p><pre>${esc(JSON.stringify(b.cases,null,2))}</pre></details></div><div class="dialog-actions"><button class="secondary" data-action="propose_scenario" data-id="${id}" ${!hasSession()||done(id,'propose_scenario')?'disabled':''}>Add a scenario</button><button class="secondary" data-action="challenge" data-id="${id}" ${!hasSession()||done(id,'challenge')?'disabled':''}>Challenge evidence</button><button class="primary" id="review-button" data-action="practice_approve" data-id="${id}" ${!hasSession()||!state.runs.get(id)?.all_candidate_passed||done(id,'practice_approve')?'disabled':''}>Practice review</button></div>`;
 if(!d.open)d.showModal();else d.querySelector('[data-run]')?.focus({preventScroll:true});
}
function runArea(id){const r=state.runs.get(id);
 const rows=r?`<div class="checks"><div class="check check-heading"><span>${r.total} bounded examples</span><span>Baseline</span><span>Candidate</span></div>${r.checks.map(c=>`<div class="check"><span>${esc(c.name)}<small>Expected: ${esc(JSON.stringify(c.expected))}</small></span><span class="${c.baseline_pass?'pass':'fail'}">${c.baseline_pass?'Pass':'Fail'}<small>${esc(JSON.stringify(c.baseline))}</small></span><span class="${c.candidate_pass?'pass':'fail'}">${c.candidate_pass?'Pass':'Fail'}<small>${esc(JSON.stringify(c.candidate))}</small></span></div>`).join('')}</div><p class="hash">Run ${esc(r.run_id)} · ${esc(r.engine)}<br>DamageBDD runner executed: no · Production outcome: not measured</p>`:'';
 return `<h3>Replay the fixed examples</h3><p>${hasSession()?'This evaluates packaged fixtures. It does not execute uploaded code or scenario drafts.':'Start a session from Flow to replay the fixed examples.'}</p><button class="primary" data-run="${id}" ${!hasSession()?'disabled':''}>${r?'Replay checks again':'Run fixed checks'} ↗</button>${rows}`;
}
async function run(id,button){button.disabled=true;button.textContent='Replaying fixed checks…';
 try{const b=state.bundles.get(id),r=await api.request(`/missions/${id}/run`,{bundle_sha256:b.bundle_sha256});
  if(!await verifyEnvelope(r,'run_sha256'))throw new Error('Run envelope failed its byte-integrity check.');
  state.runs.set(id,r);render();if($('#inspector').open&&$('#inspector').dataset.id===id)inspect(id);status(`${r.candidate_passed}/${r.total} candidate checks passed in the sandbox. Review the limitations too.`);
 }catch(e){showError(e);button.disabled=false;button.textContent='Retry fixed checks';}}
function contribute(id,kind){if(!hasSession())return status('Start a sandbox session before contributing.',true);
 const b=state.bundles.get(id),r=state.runs.get(id),d=$('#contribution');
 if(kind==='practice_approve'&&!r)return status('Replay the current checks first.',true);
 d.innerHTML=`<form id="contribution-form"><div class="dialog-head"><div><div class="eyebrow">${esc(b.mission)} · PRACTICE ONLY</div><h2 id="contribution-title">${esc(labels[kind])}</h2></div><button type="button" class="close" data-close aria-label="Close contribution">×</button></div><div class="dialog-content"><p>${kind==='practice_approve'?'Record that you reviewed these exact bounded examples. This is not permission to merge, deploy or spend.':kind==='challenge'?'Point out missing evidence, an untested assumption or an unclear requirement. A well-supported “not ready” matters.':'Describe a missing behavior in plain language. This is a draft; it will not be executed or silently added to the accepted specification.'}</p>${kind==='propose_scenario'?['given','when','then'].map(k=>`<label class="field">${k[0].toUpperCase()+k.slice(1)}<input name="${k}" minlength="3" maxlength="500" required placeholder="${({given:'an important starting situation',when:'a specific event occurs',then:'the expected observable behavior'})[k]}"></label>`).join(''):''}<label class="field">${kind==='practice_approve'?'What did you inspect, and what remains out of scope?':'Why does this matter?'}<textarea name="note" minlength="8" maxlength="2000" required rows="3" placeholder="Be specific. A useful observation is enough."></textarea></label>${kind==='practice_approve'?`<p class="hash">Bundle: ${esc(b.bundle_sha256)}<br>Run: ${esc(r.run_id)}<br>Evidence: ${esc(r.run_sha256)}</p><label class="scope-check"><input type="checkbox" name="ack" required><span>I reviewed this bundle, these checks and their limitations. I understand this is an unsigned sandbox practice record, not a production approval.</span></label>`:''}<div id="form-error" class="form-error" role="alert"></div></div><div class="dialog-actions"><button type="button" class="secondary" data-close>Keep inspecting</button><button type="submit" class="primary">${kind==='practice_approve'?'Record practice review':kind==='challenge'?'Record challenge':'Save scenario draft'}</button></div></form>`;
 d.showModal();const form=$('#contribution-form');
 form.addEventListener('submit',async event=>{event.preventDefault();if(!form.reportValidity())return;const button=form.querySelector('[type=submit]');button.disabled=true;$('#form-error').textContent='';
  const fd=new FormData(form);const body={kind,bundle_sha256:b.bundle_sha256,note:fd.get('note')};
  if(kind==='propose_scenario')body.scenario=Object.fromEntries(['given','when','then'].map(k=>[k,fd.get(k)]));
  if(kind==='practice_approve')Object.assign(body,{run_id:r.run_id,run_sha256:r.run_sha256,acknowledge_scope:fd.get('ack')==='on'});
  try{const result=await api.request(`/missions/${id}/contributions`,body);if(!await verifyEnvelope(result.receipt))throw new Error('Receipt integrity check failed.');state.session=result.session;d.close();$('#inspector').close();if(state.session.complete)state.view='impact';render();$('#main').focus({preventScroll:true});status(`${labels[kind]} recorded for practice. Nothing was merged, deployed or paid.`);}
  catch(e){$('#form-error').textContent=errorText[e.code]||e.message;button.disabled=false;}
 });
}
async function receipt(id){const r=state.session?.receipts.find(x=>x.receipt_id===id);if(!r)return;const valid=await verifyEnvelope(r);const d=$('#receipt');
 d.innerHTML=`<div class="dialog-head"><div><div class="eyebrow">UNSIGNED SANDBOX RECORD</div><h2 id="receipt-title">Your contribution receipt</h2></div><button class="close" data-close aria-label="Close receipt">×</button></div><div class="dialog-content"><div class="notice"><strong>${valid?'Byte-integrity check passed':'Byte-integrity check did not pass'}</strong><p>A matching SHA-256 detects changes to these bytes. It is not a signature, proof of identity, independent acceptance or proof of correctness.</p></div><h3>${esc(labels[r.kind])} · ${esc(r.mission)}</h3><p>${esc(r.note)}</p><p class="hash">Receipt: ${esc(r.receipt_id)}<br>SHA-256: ${esc(r.receipt_sha256)}<br>Outcome: not measured · Authority: none</p><details><summary>Inspect the complete receipt</summary><pre>${esc(JSON.stringify(r,null,2))}</pre></details><div class="receipt-actions"><button class="primary" data-export="${esc(id)}">Export receipt JSON</button></div></div>`;d.showModal();
}
function exportReceipt(id){const r=state.session?.receipts.find(x=>x.receipt_id===id);if(!r)return;const blob=new Blob([JSON.stringify(r,null,2)+'\n'],{type:'application/json'});const url=URL.createObjectURL(blob);const a=document.createElement('a');a.href=url;a.download=`ecai-flow-${id}.json`;a.click();setTimeout(()=>URL.revokeObjectURL(url),5000);}
document.addEventListener('click',event=>{const b=event.target.closest('button');if(!b||b.disabled)return;
 if(b.hasAttribute('data-close'))return b.closest('dialog').close();
 if(b.dataset.view){state.view=b.dataset.view;render();window.scrollTo({top:0});return;}
 if(b.hasAttribute('data-start'))return void start();
 if(b.dataset.filter){state.filter=b.dataset.filter;render();return;}
 if(b.dataset.inspect)return inspect(b.dataset.inspect);
 if(b.dataset.run)return void run(b.dataset.run,b);
 if(b.dataset.action)return contribute(b.dataset.id,b.dataset.action);
 if(b.dataset.receipt)return void receipt(b.dataset.receipt);
 if(b.dataset.export)return exportReceipt(b.dataset.export);
 if(b.hasAttribute('data-reset')){if(confirm('Starting another session replaces the history shown in this browser tab. Export any receipts you want to keep first. Continue?')){state.session=null;state.runs.clear();api.token='';saveToken('');state.view='flow';render();status('Choose a new contribution budget. There is no need to start another session.');}}
});
async function boot(){status('Loading the sandbox missions…');
 try{const catalog=await api.request('/catalog');state.catalog=catalog.missions;
  const bs=await Promise.all(state.catalog.map(x=>api.request(`/missions/${x.id}`)));bs.forEach(b=>state.bundles.set(b.id,b));
  try{api.token=sessionStorage.getItem('ecai-flow-demo-token')||'';}catch{}
  if(api.token){try{state.session=await api.request('/session');}catch(e){if(e.status===401){api.token='';saveToken('');}else throw e;}}
  render();status('All missions use synthetic data. No production access is available.');
 }catch(e){$('#view').innerHTML='<div class="empty"><h2>The sandbox is unavailable.</h2><p>Check the ECAI Flow service or run the included local reference server, then reload this page.</p></div>';showError(e);}
}
boot();
