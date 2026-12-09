import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';

// Import directly from the production ES module without imposing package type
// changes on the existing Erlang application's static asset tree.
const source=await readFile(new URL('../../priv/static/js/ecai-insect-model.js',import.meta.url),'utf8');
const model=await import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));
const {CURVE,encodeHeading,pointAdd,pointMultiply,createSimulation,verifyTrace,HISTORY_STEPS}=model;

test('heading subgroup has exactly 360 elements and exact wraparound/inverses',()=>{
  assert.equal(pointMultiply(360),null);
  assert.equal(new Set(Array.from({length:360},(_,i)=>JSON.stringify(pointMultiply(i)))).size,360);
  assert.deepEqual(pointMultiply(1),CURVE.generator);
  assert.deepEqual(encodeHeading(361),encodeHeading(1));
  assert.deepEqual(encodeHeading(-1),encodeHeading(359));
  for(const d of [-719,-180,-1,0,1,179,360,10000]){
    assert.equal(pointAdd(pointMultiply(d),pointMultiply(-d)),null);
    assert.deepEqual(pointAdd(pointMultiply(359),pointMultiply(d)),pointMultiply(359+d));
  }
});

test('recorded stimuli independently replay identical foraging states',()=>{
  const a=createSimulation({seed:71}),b=createSimulation({seed:71});
  a.step(300);b.step(300);
  a.setStimulus({angle:1.6,odor:.5});b.setStimulus({angle:1.6,odor:.5});
  a.step(200);b.step(200);
  a.setStimulus({angle:null});b.setStimulus({angle:null});
  a.step(120);b.step(120);
  assert.deepEqual(a.getState(),b.getState());
  const evidence=a.exportTrace({dataset:{name:'test',sha256:'declared provenance'}});
  assert.equal(verifyTrace(evidence).valid,true);
  assert.equal(verifyTrace(evidence).steps,620);
  assert.equal(a.getState().checks.total,1860);
  assert.equal(a.getState().checks.failures,0);
});

test('changed recorded position, input, point, sequence and final state fail replay',()=>{
  const sim=createSimulation();sim.step(100);sim.setStimulus({angle:2});sim.step(80);
  const original=sim.exportTrace();
  for(const mutate of [
    e=>{e.frames[20].position[0]+=.1;},
    e=>{e.events[0].stimulus.angle=4;},
    e=>{e.frames[25].curve_point=[5,173];},
    e=>{[e.frames[30],e.frames[31]]=[e.frames[31],e.frames[30]];},
    e=>{e.final.heading+=.2;},
    e=>{e.checkpoint.x+=.1;},
    e=>{e.segment=100;},
    e=>{e.scope.biologically_validated=true;},
    e=>{e.scope.native_ecai_retrieval=true;}
  ]){const evidence=structuredClone(original);mutate(evidence);assert.equal(verifyTrace(evidence).valid,false);}
});

test('a terminal input event is retained and tampering it is detected',()=>{
  const sim=createSimulation();sim.step(20);sim.setStimulus({odor:.4});
  const evidence=sim.exportTrace();assert.equal(verifyTrace(evidence).valid,true);
  evidence.events[0].stimulus.odor=.7;assert.equal(verifyTrace(evidence).valid,false);
});

test('all scenarios produce bounded motion and independent replay',()=>{
  const outputs=[];
  for(const scenario of ['foraging','landmark','homing']){
    const sim=createSimulation({scenario,seed:123});
    for(let i=0;i<4;i++)sim.step(600);
    const state=sim.getState();outputs.push([state.x,state.y]);
    assert.ok(Math.hypot(state.x,state.y)<=4.700000001);
    assert.ok(state.metrics.distance>15);
    assert.equal(state.checks.failures,0);
    assert.equal(verifyTrace(sim.exportTrace()).valid,true);
    assert.equal(state.compass.length,32);
    assert.ok(Math.max(...state.compass)>.9);
  }
  assert.equal(new Set(outputs.map(JSON.stringify)).size,3);
});

test('odor removal and landmark visibility change controller behavior',()=>{
  const scented=createSimulation(),unscented=createSimulation();
  unscented.setStimulus({odor:0});scented.step(600);unscented.step(600);
  assert.notDeepEqual([scented.getState().x,scented.getState().y],[unscented.getState().x,unscented.getState().y]);
  assert.equal(unscented.getState().sensors.odor,0);
  assert.equal(verifyTrace(unscented.exportTrace()).valid,true);
  const visible=createSimulation({scenario:'landmark'}),hidden=createSimulation({scenario:'landmark'});
  hidden.setStimulus({landmark:false});visible.step(600);hidden.step(600);
  assert.notEqual(visible.getState().heading,hidden.getState().heading);
});

test('history rolls to a bounded explicit checkpoint and replays correctly',()=>{
  const sim=createSimulation({scenario:'homing',seed:0});
  for(let n=0;n<HISTORY_STEPS/600;n++)sim.step(600);
  sim.setStimulus({odor:.4});sim.step(90);
  const evidence=sim.exportTrace();
  assert.equal(evidence.segment,1);assert.equal(evidence.checkpoint.tick,HISTORY_STEPS);
  assert.equal(evidence.frames.length,90);assert.equal(verifyTrace(evidence).valid,true);
});

test('scenario reset, public snapshots and invalid inputs do not corrupt simulation',()=>{
  const sim=createSimulation();sim.step(300);
  const exported=sim.getState();exported.x=100;exported.trail[0][0]=100;
  assert.notEqual(sim.getState().x,100);assert.notEqual(sim.getState().trail[0][0],100);
  sim.setScenario('landmark');assert.equal(sim.getState().tick,0);
  assert.equal(sim.getState().scenario,'landmark');assert.equal(verifyTrace(sim.exportTrace()).valid,true);
  assert.throws(()=>sim.step(.5));assert.throws(()=>sim.setStimulus({angle:Infinity}));
  assert.throws(()=>sim.setStimulus({odor:-1}));assert.throws(()=>sim.setScenario('unknown'));
  assert.throws(()=>pointAdd([0,0],CURVE.generator));assert.throws(()=>createSimulation({seed:-1}));
  assert.equal(verifyTrace({schema:'incorrect'}).valid,false);
});
