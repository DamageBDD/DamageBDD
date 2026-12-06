import test from 'node:test';
import assert from 'node:assert/strict';
import {FlowStore, FlowError, loadCatalog, replay, evaluate, sha} from './core.mjs';
import {FlowClient,verifyEnvelope} from '../../apps/ecai/priv/static/flow/api.mjs';
import {createServer} from './serve.mjs';
const KEY='test-idempotency-0001';
const bodyFor=b=>({bundle_sha256:b.bundle_sha256});
function setup(budget=3,options={}) {const store=new FlowStore(options), session=store.create({budget});const b=store.bundle('payment-retry');return {store,session,b};}
function errorCode(fn,code) {assert.throws(fn,e=>e instanceof FlowError&&e.code===code);}
function review(b,r,extra={}) {return {kind:'practice_approve',bundle_sha256:b.bundle_sha256,note:'Reviewed bounded examples and their limitations.',run_id:r.run_id,run_sha256:r.run_sha256,acknowledge_scope:true,...extra};}
const challenge=b=>({kind:'challenge',bundle_sha256:b.bundle_sha256,note:'Concurrent durable operations remain unspecified.'});
for(const [id,b] of loadCatalog().bundles) test(`fixed fixture ${id}: baseline reveals a fault; candidate passes`,()=>{
 const r=replay(b);assert.ok(r.baseline_failed>0);assert.equal(r.candidate_passed,r.total);assert.equal(r.all_candidate_passed,true);
});
test('unknown evaluator cannot execute arbitrary code',()=>assert.throws(()=>evaluate('shell','candidate',{cmd:'echo unsafe'})));
test('catalog consists of four unique byte-pinned bundles',()=>{const {index,bundles}=loadCatalog();assert.equal(bundles.size,4);assert.equal(index.mode,'sandbox');assert.ok(index.missions.every(x=>/^[0-9a-f]{64}$/.test(x.bundle_sha256)));});
test('guest sessions hold no production authority',()=>{const {session}=setup();assert.equal(session.authority,'none');assert.equal(session.storage,'volatile');assert.match(session.token,/^[0-9a-f]{64}$/);});
test('session token is not stored in plaintext',()=>{const {store,session}=setup();assert.equal(store.sessions.has(session.token),false);assert.equal(store.sessions.has(sha(session.token)),true);});
test('invalid budgets and extra actor fields are rejected',()=>{const s=new FlowStore();errorCode(()=>s.create({budget:100}),'invalid_budget');errorCode(()=>s.create({budget:1,actor:'admin'}),'unexpected_fields');});
test('missing bearer cannot read a session',()=>{const {store}=setup();errorCode(()=>store.session(''),'demo_session_required');});
test('unknown mission is rejected',()=>{const {store}=setup();errorCode(()=>store.bundle('../../secrets'),'mission_not_found');});
test('stale bundle cannot be replayed',()=>{const {store,session,b}=setup();errorCode(()=>store.run(session.token,b.id,{bundle_sha256:'0'.repeat(64)},KEY),'stale_bundle');});
test('run requires an idempotency key',()=>{const {store,session,b}=setup();errorCode(()=>store.run(session.token,b.id,bodyFor(b),'short'),'idempotency_key_required');});
test('exact run retry returns the same run without executing twice',()=>{const {store,session,b}=setup();const a=store.run(session.token,b.id,bodyFor(b),KEY);const z=store.run(session.token,b.id,bodyFor(b),KEY);assert.deepEqual(a,z);assert.equal(store.session(session.token).runCount,1);});
test('reused idempotency key cannot authorize a different operation',()=>{const {store,session,b}=setup();store.run(session.token,b.id,bodyFor(b),KEY);errorCode(()=>store.contribute(session.token,b.id,challenge(b),KEY),'idempotency_conflict');});
test('practice approval requires a real session replay',()=>{const {store,session,b}=setup();errorCode(()=>store.contribute(session.token,b.id,review(b,{run_id:'invented',run_sha256:'invented'}),KEY),'fresh_run_required');});
test('practice approval requires deliberate scope acknowledgement',()=>{const {store,session,b}=setup();const r=store.run(session.token,b.id,bodyFor(b),KEY);errorCode(()=>store.contribute(session.token,b.id,review(b,r,{acknowledge_scope:false}),KEY+'review'),'scope_acknowledgement_required');});
test('replaying invalidates a stale run reference',()=>{const {store,session,b}=setup();const r=store.run(session.token,b.id,bodyFor(b),KEY);store.run(session.token,b.id,bodyFor(b),KEY+'new');errorCode(()=>store.contribute(session.token,b.id,review(b,r),KEY+'review'),'fresh_run_required');});
test('wrong evidence digest is rejected even with the right run ID',()=>{const {store,session,b}=setup();const r=store.run(session.token,b.id,bodyFor(b),KEY);errorCode(()=>store.contribute(session.token,b.id,review(b,r,{run_sha256:'0'.repeat(64)}),KEY+'review'),'fresh_run_required');});
test('failing candidate cannot receive a practice approval',()=>{const {store,session,b}=setup();const r=store.run(session.token,b.id,bodyFor(b),KEY);store.session(session.token).runs.set(b.id,{...r,all_candidate_passed:false});errorCode(()=>store.contribute(session.token,b.id,review(b,r),KEY+'review'),'checks_not_passed');});
test('a contribution from one session cannot use another session’s evidence',()=>{const {store,session,b}=setup();const r=store.run(session.token,b.id,bodyFor(b),KEY);const other=store.create({budget:1});errorCode(()=>store.contribute(other.token,b.id,review(b,r),KEY+'review'),'fresh_run_required');});
test('receipts are owner-scoped',()=>{const {store,session,b}=setup();const x=store.contribute(session.token,b.id,challenge(b),KEY);const other=store.create({budget:1});errorCode(()=>store.receipt(other.token,x.receipt.receipt_id),'receipt_not_found');});
test('arbitrary production actions are rejected',()=>{const {store,session,b}=setup();for(const kind of ['merge','publish','deploy','pay','approve'])errorCode(()=>store.contribute(session.token,b.id,{...challenge(b),kind},KEY),'action_not_permitted');});
test('contribution requires a substantive bounded note',()=>{const {store,session,b}=setup();for(const note of ['','     ','short','x'.repeat(2001)])errorCode(()=>store.contribute(session.token,b.id,{...challenge(b),note},KEY),'note_required');});
test('scenario drafts are recorded, never executed or marked as accepted',()=>{const {store,session,b}=setup();const scenario={given:'a missing recall flag',when:'a lot is offered',then:'request more evidence'};const x=store.contribute(session.token,b.id,{...challenge(b),kind:'propose_scenario',scenario},KEY);assert.deepEqual(x.receipt.scenario,scenario);assert.equal(x.receipt.status,'recorded_for_practice');assert.equal(store.session(session.token).runCount,0);});
test('incomplete and unexpected scenario fields are rejected',()=>{const {store,session,b}=setup();errorCode(()=>store.contribute(session.token,b.id,{...challenge(b),kind:'propose_scenario',scenario:{given:'a',when:'something',then:'a result'}},KEY),'scenario_required');errorCode(()=>store.contribute(session.token,b.id,{...challenge(b),scenario:{}},KEY),'unexpected_scenario');});
test('repeat contributions do not inflate progress',()=>{const {store,session,b}=setup();store.contribute(session.token,b.id,challenge(b),KEY);errorCode(()=>store.contribute(session.token,b.id,challenge(b),KEY+'again'),'already_contributed');assert.equal(store.public(store.session(session.token)).contribution_count,1);});
test('completed sessions reject new work but preserve idempotent retry',()=>{const {store,session,b}=setup(1);const first=store.contribute(session.token,b.id,challenge(b),KEY);assert.equal(first.session.complete,true);assert.deepEqual(store.contribute(session.token,b.id,challenge(b),KEY),first);const next=store.bundle('food-recall');errorCode(()=>store.contribute(session.token,next.id,challenge(next),KEY+'new'),'session_complete');});
test('session expiration removes access and frees capacity',()=>{let now=0;const {store,session}=setup(1,{now:()=>now,maxSessions:1,ttl:10});errorCode(()=>store.create({budget:1}),'demo_capacity_full');now=11;errorCode(()=>store.session(session.token),'session_expired');assert.ok(store.create({budget:1}).token);});
test('session creation rate is bounded per peer and expires',()=>{let now=0;const s=new FlowStore({now:()=>now});for(let i=0;i<10;i++)s.create({budget:1},'peer');errorCode(()=>s.create({budget:1},'peer'),'rate_limited');now=60001;assert.ok(s.create({budget:1},'peer').token);});
test('replays are bounded per session',()=>{const {store,session,b}=setup();for(let i=0;i<24;i++)store.run(session.token,b.id,bodyFor(b),KEY+i);errorCode(()=>store.run(session.token,b.id,bodyFor(b),KEY+'end'),'replay_limit');});
test('receipt integrity validates exact bytes and rejects tampering',async()=>{const {store,session,b}=setup();const {receipt}=store.contribute(session.token,b.id,challenge(b),KEY);assert.equal(await verifyEnvelope(receipt),true);assert.equal(await verifyEnvelope({...receipt,note:'Forged note'}),false);assert.equal(await verifyEnvelope({...receipt,payload_json:receipt.payload_json+' '}),false);assert.equal(receipt.signature,'none');assert.equal(receipt.real_world_outcome,'not_measured');});
test('client reuses its submission key after transport failure',async()=>{const seen=[];let count=0;const c=new FlowClient('/ecai/flow/v1',async(_url,options)=>{seen.push(options.headers['Idempotency-Key']);if(count++===0)throw Error('lost reply');return new Response(JSON.stringify({ok:true,data:{recorded:true}}),{status:200});});const result=await c.request('/missions/payment-retry/contributions',{kind:'challenge'});assert.equal(result.recorded,true);assert.equal(seen[0],seen[1]);});
test('client does not retry creating sessions without idempotency',async()=>{let count=0;const c=new FlowClient('',async()=>{count++;throw Error('offline');});await assert.rejects(c.request('/sessions',{budget:1}));assert.equal(count,1);});
test('HTTP contract, origin rejection, size limit and path isolation',async t=>{
 const server=createServer();await new Promise(r=>server.listen(0,'127.0.0.1',r));t.after(()=>new Promise(r=>server.close(r)));
 const origin=`http://127.0.0.1:${server.address().port}`;const base=origin+'/ecai/flow/v1';
 const get=await fetch(base+'/catalog');assert.equal(get.status,200);assert.equal((await get.json()).data.missions.length,4);
 const cross=await fetch(base+'/sessions',{method:'POST',headers:{'Content-Type':'application/json',Origin:'https://evil.invalid'},body:'{}'});assert.equal(cross.status,403);
 const oversized=await fetch(base+'/sessions',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({note:'x'.repeat(17000)})});assert.equal(oversized.status,413);
 const invalid=await fetch(base+'/sessions',{method:'POST',headers:{'Content-Type':'application/json'},body:'['});assert.equal(invalid.status,400);
 const noType=await fetch(base+'/sessions',{method:'POST',body:'{}'});assert.equal(noType.status,415);
 const missing=await fetch(base+'/session');assert.equal(missing.status,401);
 const page=await fetch(origin+'/flow');assert.equal(page.status,200);assert.ok(page.headers.get('Content-Security-Policy').includes("frame-ancestors 'none'"));
 const path=await fetch(origin+'/static/flow/%2e%2e%2f%2e%2e%2fsource');assert.equal(path.status,403);
 const none=await fetch(base+'/missions/payment-retry/publish',{method:'POST',headers:{'Content-Type':'application/json'},body:'{}'});assert.equal(none.status,404);
});
