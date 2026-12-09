import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {SENSORS,DEFAULT_POLICY,SCENARIOS,canonical,digest,simulate,createIdentities,signFrame,processFrame,verifyEnvelopes,fuse,createReceipt,errorCm} from '../priv/static/js/ecai-sensor-fusion-model.js';
import {GRID,START,GOAL,NAV_POLICY,makeTerrain,planRoute,checkRoute,advanceRover,navigationReceipt,replayNavigation,edgeCost,traversable} from '../priv/static/js/ecai-sensor-navigation-model.js';
const identities=await createIdentities();
const fixture=async(scenario='normal',disabled=[])=>{
  const frame=await signFrame(simulate(10,scenario,disabled,START),identities.keys);
  return {frame,result:await processFrame(frame,identities.keys)};
};
test('canonical payload serialization is ordered and rejects ambiguous numbers',()=>{
  assert.equal(canonical({z:2,a:[1,true]}),canonical({a:[1,true],z:2}));
  assert.throws(()=>canonical({x:NaN}));assert.throws(()=>canonical({x:1.1}));assert.throws(()=>canonical({x:Infinity}));
});
test('same seed, frame and pose produce identical measurement payloads',()=>assert.deepEqual(simulate(32,'drift',[],START),simulate(32,'drift',[],START)));
test('P-256 signed healthy readings produce six contributors and bounded error',async()=>{
  const {result}=await fixture();assert.equal(result.status,'fused');assert.equal(result.accepted,6);assert.equal(result.verified,6);assert.ok(errorCm(result.position,START)<30);
});
for(const [scenario,sensor,reason] of [['drift','gnss','outlier'],['stale','uwb','stale'],['dropout','lidar','missing'],['tamper','vision','signature']]){
  test(`${scenario}: ${sensor} excluded for ${reason}, quorum retained`,async()=>{const {result}=await fixture(scenario);assert.equal(result.accepted,5);assert.equal(result.rows.find(r=>r.id===sensor).reason,reason);assert.equal(result.status,'fused');assert.ok(errorCm(result.position,START)<30);});
}
test('equally large conflicting clusters abstain',async()=>{const {result}=await fixture('disagreement');assert.equal(result.status,'ambiguous');assert.equal(result.position,null);assert.equal(result.accepted,0);});
test('loss of quorum with two remaining sensors returns no pose',async()=>{const {result}=await fixture('normal',SENSORS.slice(2).map(s=>s.id));assert.equal(result.status,'insufficient');assert.equal(result.position,null);});
test('all sensors disabled is an explicit no-pose result',async()=>{const {result}=await fixture('normal',SENSORS.map(s=>s.id));assert.equal(result.status,'insufficient');assert.equal(result.received,0);});
test('reading order cannot change the deterministic decision',async()=>{const {frame}=await fixture();const readings=await verifyEnvelopes(frame.envelopes,identities.keys);assert.deepEqual(fuse(readings,frame),fuse([...readings].reverse(),frame));});
test('duplicated sensor identities cannot manufacture quorum',async()=>{const {frame}=await fixture();const r=(await verifyEnvelopes(frame.envelopes,identities.keys))[0];const result=fuse([r,{...r},{...r}],frame);assert.equal(result.status,'insufficient');assert.equal(result.rows[0].reason,'duplicate');});
test('previous frame and different run identifiers cannot be replayed',async()=>{const {frame}=await fixture();const readings=await verifyEnvelopes(frame.envelopes,identities.keys);for(const changed of [{...readings[0],seq:9},{...readings[0],runId:'other'}]){const r=fuse([changed,...readings.slice(1)],frame);assert.equal(r.rows[0].reason,'replay');}});
test('freshness accepts the boundary and rejects future / expired data',async()=>{const {frame}=await fixture();const readings=await verifyEnvelopes(frame.envelopes,identities.keys);for(const [age,reason] of [[1500,'accepted'],[1501,'stale'],[-100,'accepted'],[-101,'future']]){const r=fuse([{...readings[0],at:frame.now-age},...readings.slice(1)],frame);assert.equal(r.rows[0].reason,reason);}});
test('ground truth is excluded from fusion and navigation calculations',async()=>{const {frame,result}=await fixture();const modified={...frame,truth:{x:99999,y:-99999}};const reprocessed=await processFrame(modified,identities.keys);assert.deepEqual(reprocessed,result);assert.deepEqual(planRoute(makeTerrain(),reprocessed.position),planRoute(makeTerrain(),result.position));});
test('normal terrain has a checked route obeying clearance and slope',()=>{const t=makeTerrain(),route=planRoute(t,START);assert.equal(route.status,'planned');assert.ok(checkRoute(t,route,START,GOAL).ok);for(let i=1;i<route.path.length;i++)assert.notEqual(edgeCost(t,route.path[i-1],route.path[i]),null);assert.ok(route.expanded<=GRID.width*GRID.height);});
test('rockfall and flooding change the route from the same fused pose',()=>{const base=planRoute(makeTerrain(),START);for(const mode of ['rockfall','flood']){const t=makeTerrain(mode),r=planRoute(t,START);assert.equal(r.status,'planned');assert.notDeepEqual(r.path,base.path);assert.ok(checkRoute(t,r,START,GOAL).ok);}});
test('full barrier, blocked goal, blocked pose and absent pose are explicit stops',()=>{
  assert.equal(planRoute(makeTerrain('blocked'),START).status,'no_route');
  assert.equal(planRoute(makeTerrain(),START,{col:22,row:9}).status,'goal_blocked');
  assert.equal(planRoute(makeTerrain(),{x:4500,y:1900}).status,'pose_blocked');
  assert.equal(planRoute(makeTerrain(),null).status,'no_pose');
});
test('route structural checker rejects jumps, false costs and obstacles',()=>{const t=makeTerrain(),r=planRoute(t,START);for(const modified of [{...r,cost:r.cost-1},{...r,path:[r.path[0],...r.path.slice(2)]},{...r,path:[r.path[0],{col:22,row:9},...r.path.slice(2)]}])assert.equal(checkRoute(t,modified,START,GOAL).ok,false);});
test('slope and roughness gates are enforced at actual route edges',()=>{const t=makeTerrain();const a={col:15,row:6},b={col:16,row:6};assert.equal(edgeCost(t,a,b,{...NAV_POLICY,maxSlopePct:5}),null);assert.equal(traversable(t,6,6,{...NAV_POLICY,maxRoughness:30}),false);});
test('routing is deterministic across all objectives and terrain scenarios',()=>{for(const mode of ['normal','rockfall','flood','blocked'])for(const objective of ['balanced','smooth','shortest']){const t=makeTerrain(mode),p={...NAV_POLICY,objective};assert.deepEqual(planRoute(t,START,GOAL,p),planRoute(t,START,GOAL,p));}});
test('simulated mission reaches the goal using sensor-derived navigation',async()=>{let position={...START},arrived=false;const terrain=makeTerrain();for(let tick=1;tick<300;tick++){const frame=await signFrame(simulate(tick,'normal',[],position),identities.keys),result=await processFrame(frame,identities.keys),route=planRoute(terrain,result.position);if(route.status==='arrived'){arrived=true;break;}assert.equal(route.status,'planned');assert.ok(checkRoute(terrain,route,result.position,GOAL).ok);position=advanceRover(position,route,terrain);}assert.ok(arrived);});
test('a withheld navigation decision never advances the simulated rover',()=>{assert.deepEqual(advanceRover(START,planRoute(makeTerrain('blocked'),START),makeTerrain('blocked')),START);});
test('portable evidence replays healthy, faulted and withheld outcomes',async()=>{for(const scenario of Object.keys(SCENARIOS)){const {frame,result}=await fixture(scenario),terrain=makeTerrain(scenario==='dropout'?'blocked':'normal');const fusion=await createReceipt(frame,result,DEFAULT_POLICY,identities.publicKeys),route=planRoute(terrain,result.position);const receipt=await navigationReceipt(fusion,terrain,GOAL,NAV_POLICY,route);assert.equal((await replayNavigation(JSON.parse(JSON.stringify(receipt)))).ok,true);}});
test('changed receipt, changed route and forged decision are rejected',async()=>{const {frame,result}=await fixture(),terrain=makeTerrain();const fusion=await createReceipt(frame,result,DEFAULT_POLICY,identities.publicKeys),route=planRoute(terrain,result.position);const original=await navigationReceipt(fusion,terrain,GOAL,NAV_POLICY,route);
  const terrainChange=structuredClone(original);terrainChange.terrain.cells[0].roughness++;assert.equal((await replayNavigation(terrainChange)).ok,false);
  const routeChange=structuredClone(original);routeChange.route.cost--;const {sha256,...body}=routeChange;routeChange.sha256=await digest(body);assert.equal((await replayNavigation(routeChange)).ok,false);
  const forged=structuredClone(original);forged.fusion.frame.envelopes[0].payload.x+=400;const {sha256:innerHash,...inner}=forged.fusion;forged.fusion.sha256=await digest(inner);const {sha256:outerHash,...outer}=forged;forged.sha256=await digest(outer);assert.equal((await replayNavigation(forged)).ok,false);
});
test('dashboard exposes a public panel and stops its controller when hidden',async()=>{
  const js=await readFile(new URL('../priv/static/js/ecai-console.js',import.meta.url),'utf8');const html=await readFile(new URL('../priv/templates/ui/dashboard/ecai_console.mustache',import.meta.url),'utf8');
  assert.ok(html.includes('data-view="sensor-fusion"'));assert.ok(html.includes('data-panel="sensor-fusion"'));assert.ok(html.includes('ecai-sensor-fusion.css'));
  const refresh=js.slice(js.indexOf('async function refreshView()'));
  assert.ok(refresh.indexOf('state.view === "sensor-fusion"')<refresh.indexOf('state.sessionMode === "wallet"'));
  assert.ok(js.includes('sensorFusion?.setVisible(view === "sensor-fusion")'));assert.ok(js.includes('sensorFusion?.dispose()'));
});
