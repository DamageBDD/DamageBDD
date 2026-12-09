/**
 * ECAI Insect Lab: a deterministic, illustrative navigation controller.
 *
 * The controller does not simulate measured neural dynamics. The anatomical
 * dataset is rendered separately; activity values below are explanatory signals.
 * The finite-field compass checks a specified algebraic encoding, not cognition.
 */
export const INSECT_MODEL_VERSION = 'ecai-insect-controller-v1';
export const FIXED_DT = 1 / 60;
export const HISTORY_STEPS = 7200;
export const CURVE = Object.freeze({p:359,a:0,b:7,generator:Object.freeze([5,173]),order:360});
export const INSECT_SCENARIOS = Object.freeze({
  foraging:Object.freeze({label:'Odor-guided foraging',description:'An illustrative controller follows a food cue across the arena.'}),
  landmark:Object.freeze({label:'Visual orientation',description:'A moving landmark changes the modeled heading command.'}),
  homing:Object.freeze({label:'Path integration',description:'The controller integrates its movement and returns toward its starting position.'})
});
export const MODEL_CONFIG = Object.freeze({
  dt:FIXED_DT,arenaRadius:4.7,headingBins:360,historySteps:HISTORY_STEPS,
  units:'dimensionless arena units',activity:'illustrative sensory and controller signals',
  stepping:'fixed 60 Hz; no wall clock input',rounding:'9 decimal places after each step'
});
export const INSECT_EVIDENCE_SCOPE = Object.freeze({
  synthetic_behavior:true,measured_neural_activity:false,biologically_validated:false,
  native_ecai_retrieval:false,damagebdd_execution:false,cryptographically_signed:false,
  verification:'replay from declared checkpoint and exact finite-field heading transitions'
});
const TAU=2*Math.PI, RAD=Math.PI/180, EPS=1e-9;
const clamp=(x,a,b)=>Math.max(a,Math.min(b,x));
const mod=(n,m)=>((n%m)+m)%m;
const round=n=>Math.round(n*1e9)/1e9;
const wrap=a=>mod(a+Math.PI,TAU)-Math.PI;
const copy=value=>JSON.parse(JSON.stringify(value));
const same=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
const validSeed=n=>Number.isSafeInteger(n)&&n>=0&&n<=0xffffffff;
const validScenario=id=>Object.hasOwn(INSECT_SCENARIOS,id);
const pointEqual=(a,b)=>a===null?b===null:b!==null&&a[0]===b[0]&&a[1]===b[1];

export function isCurvePoint(point) {
  return point===null||(Array.isArray(point)&&point.length===2&&
    point.every(n=>Number.isInteger(n)&&n>=0&&n<CURVE.p)&&
    mod(point[1]*point[1]-point[0]**3-CURVE.a*point[0]-CURVE.b,CURVE.p)===0);
}
function inverse(n) {
  let a=mod(n,CURVE.p),b=CURVE.p,x=1,y=0;
  if(a===0)throw new RangeError('Zero has no field inverse');
  while(b){const q=Math.floor(a/b);[a,b]=[b,a-q*b];[x,y]=[y,x-q*y];}
  return mod(x,CURVE.p);
}
export function pointAdd(P,Q) {
  if(!isCurvePoint(P)||!isCurvePoint(Q))throw new TypeError('Expected points on the demo curve');
  if(P===null)return Q===null?null:[...Q];
  if(Q===null)return [...P];
  const [x,y]=P,[u,v]=Q;
  if(x===u&&mod(y+v,CURVE.p)===0)return null;
  const slope=mod((x===u?(3*x*x+CURVE.a)*inverse(2*y):(v-y)*inverse(u-x)),CURVE.p);
  const nextX=mod(slope*slope-x-u,CURVE.p);
  return [nextX,mod(slope*(x-nextX)-y,CURVE.p)];
}
export function pointMultiply(k,P=CURVE.generator) {
  if(!Number.isSafeInteger(k)||!isCurvePoint(P))throw new TypeError('Expected an integer scalar and curve point');
  if(P===null)return null;
  let n=Math.abs(k),base=k<0?[P[0],mod(-P[1],CURVE.p)]:[...P],result=null;
  while(n>0){if(n%2===1)result=pointAdd(result,base);base=pointAdd(base,base);n=Math.floor(n/2);}
  return result;
}
const HEADING_POINTS=Array.from({length:CURVE.order},(_,i)=>pointMultiply(i));
// Explicitly verify the chosen generator has order 360, not merely a divisor.
if(pointMultiply(360)!==null||[2,3,5].some(q=>pointMultiply(360/q)===null)||
   new Set(HEADING_POINTS.map(JSON.stringify)).size!==360)throw Error('Invalid demo compass group');
export function encodeHeading(degrees) {
  if(!Number.isFinite(degrees))throw new TypeError('Heading must be finite');
  const bin=mod(Math.round(degrees),360);
  return {bin,point:HEADING_POINTS[bin]===null?null:[...HEADING_POINTS[bin]]};
}
function random(state) {
  let x=state.rng|0;x^=x<<13;x^=x>>>17;x^=x<<5;
  state.rng=x>>>0;return state.rng/4294967296;
}
function initialState(seed,scenario) {
  const heading=.63,encoded=encodeHeading(heading/RAD);
  return {
    seed,scenario,tick:0,rng:(seed^0x9e3779b9)>>>0||1,
    x:-2.65,y:-1.55,heading,speed:.8,food:{x:2.5,y:1.4},home:{x:-2.65,y:-1.55},
    memoryX:0,memoryY:0,wander:0,phase:'exploring',returned:false,
    stimulus:{angle:null,odor:1,landmark:true},
    sensors:{left:0,right:0,odor:0},activity:{visual:0,olfactory:0,compass:0,motor:0,memory:0},
    targetHeading:heading,headingBin:encoded.bin,point:encoded.point,previousPoint:encoded.point,
    delta:0,curveValid:true,checks:{passed:0,total:0,failures:0},
    metrics:{distance:0,foodFound:0,returns:0,headingError:0,homeError:0},
    trail:[[-2.65,-1.55]]
  };
}
function concentration(state,x,y) {
  const d2=(state.food.x-x)**2+(state.food.y-y)**2;
  return Math.exp(-d2/10)*state.stimulus.odor;
}
function nextFood(state) {
  const a=random(state)*TAU,r=1.5+random(state)*2.2;
  state.food={x:round(Math.cos(a)*r),y:round(Math.sin(a)*r)};
}
function advance(state) {
  const prevX=state.x,prevY=state.y,previousBin=state.headingBin,previousPoint=state.point;
  const time=state.tick*FIXED_DT;
  if(state.tick%45===0)state.wander=(random(state)-.5)*.5;
  const antenna=.43,spread=.52;
  const left=concentration(state,state.x+Math.cos(state.heading+spread)*antenna,state.y+Math.sin(state.heading+spread)*antenna);
  const right=concentration(state,state.x+Math.cos(state.heading-spread)*antenna,state.y+Math.sin(state.heading-spread)*antenna);
  const odor=concentration(state,state.x,state.y);
  // Estimate a local odor gradient from sample points around the body. This
  // makes odor removal affect the controller, rather than just its display.
  const front=concentration(state,state.x+Math.cos(state.heading)*antenna,state.y+Math.sin(state.heading)*antenna);
  const rear=concentration(state,state.x-Math.cos(state.heading)*antenna,state.y-Math.sin(state.heading)*antenna);
  const lateral=(left-right)/(2*antenna*Math.sin(spread));
  const longitudinal=(front-rear)/(2*antenna);
  let target=odor>.006?state.heading+Math.atan2(lateral,longitudinal):state.heading+state.wander+.4*Math.sin(time*.35);
  let phase=odor>.006?'seeking food':'exploring without odor';
  if(state.scenario==='landmark') {
    const angle=Math.floor(time/10)*Math.PI/2+.35;
    target=state.stimulus.landmark?angle:state.heading+state.wander*.12;
    phase=state.stimulus.landmark?'tracking landmark':'landmark hidden';
  } else if(state.scenario==='homing') {
    const cycle=state.tick%1800;
    if(cycle===0)state.returned=false;
    if(cycle>=840){
      target=Math.atan2(-state.memoryY,-state.memoryX);phase='returning home';
      if(Math.hypot(state.x-state.home.x,state.y-state.home.y)<.28){
        if(!state.returned){state.metrics.returns++;state.returned=true;}
        phase='home reached';target=state.heading;
      }
    } else {phase='outbound exploration';}
  }
  if(state.stimulus.angle!==null){target=state.stimulus.angle;phase='following stimulus';}
  const radial=Math.hypot(state.x,state.y);
  if(radial>4.2){target=Math.atan2(-state.y,-state.x);phase='arena boundary';}
  const error=wrap(target-state.heading);
  const turn=clamp(error*.055+state.wander*.008,-.034,.034);
  state.heading=round(mod(state.heading+turn,TAU));
  state.speed=round(phase==='home reached'?0:1.02-.36*Math.min(1,Math.abs(error)/Math.PI));
  state.x=round(state.x+Math.cos(state.heading)*state.speed*FIXED_DT);
  state.y=round(state.y+Math.sin(state.heading)*state.speed*FIXED_DT);
  const distance=Math.hypot(state.x,state.y);
  if(distance>MODEL_CONFIG.arenaRadius){state.x=round(state.x*MODEL_CONFIG.arenaRadius/distance);state.y=round(state.y*MODEL_CONFIG.arenaRadius/distance);}
  const traveled=Math.hypot(state.x-prevX,state.y-prevY),encoded=encodeHeading(state.heading/RAD);
  state.memoryX=round(state.memoryX+Math.cos(encoded.bin*RAD)*traveled);
  state.memoryY=round(state.memoryY+Math.sin(encoded.bin*RAD)*traveled);
  state.metrics.distance=round(state.metrics.distance+traveled);
  state.metrics.headingError=round(Math.abs(wrap(target-state.heading))/RAD);
  state.metrics.homeError=round(Math.hypot(state.x-state.home.x-state.memoryX,state.y-state.home.y-state.memoryY));
  if(state.scenario!=='landmark'&&Math.hypot(state.x-state.food.x,state.y-state.food.y)<.32){state.metrics.foodFound++;nextFood(state);}
  state.previousPoint=previousPoint;
  state.headingBin=encoded.bin;state.point=encoded.point;
  state.delta=mod(encoded.bin-previousBin+180,360)-180;
  const transition=pointAdd(previousPoint,pointMultiply(state.delta));
  const checks=[isCurvePoint(encoded.point),pointEqual(transition,encoded.point),pointEqual(pointMultiply(encoded.bin),encoded.point)];
  const passed=checks.filter(Boolean).length;
  state.curveValid=passed===3;state.checks.passed+=passed;state.checks.total+=3;state.checks.failures+=3-passed;
  state.targetHeading=round(mod(target,TAU));state.phase=phase;
  state.sensors={left:round(clamp(left,0,1)),right:round(clamp(right,0,1)),odor:round(clamp(odor,0,1))};
  state.activity={
    visual:round(state.stimulus.landmark?clamp(.2+Math.abs(turn)*16,.05,1):.04),
    olfactory:round(clamp(odor,.02,1)),compass:round(.42+Math.abs(turn)*12),
    motor:round(clamp(state.speed/1.15,.05,1)),memory:round(clamp(Math.hypot(state.memoryX,state.memoryY)/7,.08,1))
  };
  state.tick++;
  if(state.tick%5===0){state.trail.push([state.x,state.y]);if(state.trail.length>480)state.trail.shift();}
}
function frame(state) {
  return {
    tick:state.tick,position:[state.x,state.y],heading:state.heading,heading_bin:state.headingBin,
    curve_point:state.point,curve_delta:state.delta,speed:state.speed,phase:state.phase,
    food:[state.food.x,state.food.y],memory:[state.memoryX,state.memoryY],rng:state.rng,
    sensors:state.sensors,stimulus:state.stimulus,metrics:state.metrics,checks:state.checks
  };
}
function publicState(state) {
  const compass=Array.from({length:32},(_,i)=>round(Math.exp(-(wrap(i*TAU/32-state.heading)**2)/.13)));
  return {
    ...copy(state),time:round(state.tick*FIXED_DT),headingDegrees:round(state.heading/RAD),
    compass,curve:{point:state.point===null?null:[...state.point],previous:state.previousPoint===null?null:[...state.previousPoint],delta:state.delta,valid:state.curveValid,bin:state.headingBin},
    memory:{x:state.memoryX,y:state.memoryY},scope:'illustrative navigation; activity is not measured neural activity'
  };
}
function validateStimulus(input,current) {
  if(!input||typeof input!=='object'||Array.isArray(input))throw new TypeError('Expected a stimulus object');
  const result={...current};
  for(const key of Object.keys(input)) {
    if(key==='angle'){
      if(input.angle!==null&&!Number.isFinite(input.angle))throw new TypeError('Stimulus angle must be finite or null');
      result.angle=input.angle===null?null:round(mod(input.angle,TAU));
    }else if(key==='odor'){
      if(!Number.isFinite(input.odor)||input.odor<0||input.odor>2)throw new RangeError('Odor strength must be between 0 and 2');
      result.odor=input.odor;
    }else if(key==='landmark'){
      if(typeof input.landmark!=='boolean')throw new TypeError('Landmark visibility must be a boolean');
      result.landmark=input.landmark;
    }else throw new TypeError('Unknown stimulus field: '+key);
  }
  return result;
}
export function createSimulation({seed=1729,scenario='foraging'}={}) {
  if(!validSeed(seed))throw new RangeError('Seed must be a uint32');
  if(!validScenario(scenario))throw new RangeError('Unknown insect scenario');
  let state=initialState(seed,scenario),checkpoint=copy(state),frames=[],events=[],segment=0;
  function reset(options={}) {
    const nextSeed=options.seed??state.seed,nextScenario=options.scenario??state.scenario;
    if(!validSeed(nextSeed)||!validScenario(nextScenario))throw new RangeError('Invalid seed or scenario');
    state=initialState(nextSeed,nextScenario);checkpoint=copy(state);frames=[];events=[];segment=0;
    return publicState(state);
  }
  return {
    step(count=1){
      if(!Number.isInteger(count)||count<1||count>600)throw new RangeError('Step count must be an integer between 1 and 600');
      for(let i=0;i<count;i++){
        if(frames.length>=HISTORY_STEPS){checkpoint=copy(state);frames=[];events=[];segment++;}
        advance(state);frames.push(copy(frame(state)));
      }
      return publicState(state);
    },
    reset,
    setScenario(id){return reset({scenario:id});},
    setStimulus(input){
      state.stimulus=validateStimulus(input,state.stimulus);
      const event={tick:state.tick,stimulus:{...state.stimulus}};
      if(events.at(-1)?.tick===state.tick)events[events.length-1]=event;else events.push(event);
      return publicState(state);
    },
    getState(){return publicState(state);},
    exportTrace({dataset=null}={}){
      return copy({
        schema:'ecai-insect-evidence-v1',model:INSECT_MODEL_VERSION,
        scope:INSECT_EVIDENCE_SCOPE,
        curve:CURVE,config:MODEL_CONFIG,seed:state.seed,scenario:state.scenario,
        segment,checkpoint,events,frames,final:frame(state),dataset
      });
    },
    verifyTrace
  };
}

function checkpointError(cp) {
  if(!cp||!validSeed(cp.seed)||!validScenario(cp.scenario))return 'Invalid checkpoint identity';
  const reference=initialState(cp.seed,cp.scenario);
  if(Object.keys(cp).sort().join(',')!==Object.keys(reference).sort().join(','))return 'Invalid checkpoint fields';
  for(const key of ['tick','rng','headingBin','delta'])if(!Number.isSafeInteger(cp[key]))return 'Invalid checkpoint integer: '+key;
  if(cp.tick<0||cp.rng<1||cp.rng>0xffffffff||cp.headingBin<0||cp.headingBin>=360||Math.abs(cp.delta)>180)return 'Checkpoint integer out of range';
  for(const key of ['x','y','heading','speed','memoryX','memoryY','wander','targetHeading'])if(!Number.isFinite(cp[key]))return 'Invalid checkpoint number: '+key;
  if(Math.hypot(cp.x,cp.y)>MODEL_CONFIG.arenaRadius+EPS||cp.heading<0||cp.heading>=TAU+EPS)return 'Checkpoint position or heading out of range';
  for(const name of ['food','home'])if(!cp[name]||!Number.isFinite(cp[name].x)||!Number.isFinite(cp[name].y)||Math.hypot(cp[name].x,cp[name].y)>5)return 'Invalid checkpoint '+name;
  for(const name of ['sensors','activity','checks','metrics']){
    if(!cp[name]||Object.keys(cp[name]).sort().join(',')!==Object.keys(reference[name]).sort().join(','))return 'Invalid checkpoint '+name;
    if(Object.values(cp[name]).some(n=>!Number.isFinite(n)||n<0))return 'Invalid checkpoint '+name+' value';
  }
  if(typeof cp.returned!=='boolean'||typeof cp.curveValid!=='boolean'||typeof cp.phase!=='string'||cp.phase.length>80)return 'Invalid checkpoint flags';
  if(!Array.isArray(cp.trail)||cp.trail.length>480||cp.trail.some(p=>!Array.isArray(p)||p.length!==2||p.some(n=>!Number.isFinite(n))))return 'Invalid checkpoint trail';
  const encoded=encodeHeading(cp.heading/RAD);
  if(cp.headingBin!==encoded.bin||!pointEqual(cp.point,encoded.point)||!isCurvePoint(cp.previousPoint))return 'Checkpoint curve encoding mismatch';
  try{if(!same(validateStimulus(cp.stimulus,{angle:null,odor:1,landmark:true}),cp.stimulus))return 'Invalid checkpoint stimulus';}catch{return 'Invalid checkpoint stimulus';}
  if(cp.tick===0&&!same(cp,reference))return 'Initial checkpoint differs from seeded model';
  return null;
}
export function verifyTrace(evidence) {
  const errors=[];let checked=0,firstFailureTick=null;
  const fail=(message,tick=null)=>{if(errors.length<12)errors.push(message);if(firstFailureTick===null)firstFailureTick=tick;};
  try {
    if(!evidence||evidence.schema!=='ecai-insect-evidence-v1'||evidence.model!==INSECT_MODEL_VERSION)throw Error('Unsupported evidence version');
    if(!same(evidence.curve,CURVE)||!same(evidence.config,MODEL_CONFIG))throw Error('Evidence uses different curve or model configuration');
    if(!same(evidence.scope,INSECT_EVIDENCE_SCOPE))throw Error('Evidence scope does not match this illustrative model');
    if(!Array.isArray(evidence.frames)||evidence.frames.length>HISTORY_STEPS||!Array.isArray(evidence.events)||evidence.events.length>HISTORY_STEPS+1)throw Error('Invalid or oversized evidence history');
    const issue=checkpointError(evidence.checkpoint);if(issue)throw Error(issue);
    if(evidence.seed!==evidence.checkpoint.seed||evidence.scenario!==evidence.checkpoint.scenario||!Number.isSafeInteger(evidence.segment)||evidence.segment<0)throw Error('Evidence identity does not match checkpoint');
    if(evidence.checkpoint.tick!==evidence.segment*HISTORY_STEPS)throw Error('Evidence segment does not match its checkpoint');
    const replay=copy(evidence.checkpoint),endTick=replay.tick+evidence.frames.length;
    let lastEventTick=-1;
    for(const event of evidence.events){
      if(!event||!Number.isSafeInteger(event.tick)||event.tick<replay.tick||event.tick>endTick||event.tick<=lastEventTick)throw Error('Invalid event order');
      validateStimulus(event.stimulus,replay.stimulus);lastEventTick=event.tick;
    }
    let eventIndex=0;
    for(const observed of evidence.frames){
      if(evidence.events[eventIndex]?.tick===replay.tick)replay.stimulus=validateStimulus(evidence.events[eventIndex++].stimulus,replay.stimulus);
      const previous=replay.point;
      advance(replay);
      if(!same(frame(replay),observed))fail('Replayed state does not match recorded state',replay.tick);
      if(!isCurvePoint(observed?.curve_point)||!pointEqual(pointMultiply(replay.headingBin),observed?.curve_point))fail('Heading point is not the expected group element',replay.tick);
      if(!pointEqual(pointAdd(previous,pointMultiply(replay.delta)),replay.point))fail('Curve transition failed',replay.tick);
      checked++;
    }
    if(evidence.events[eventIndex]?.tick===replay.tick){replay.stimulus=validateStimulus(evidence.events[eventIndex++].stimulus,replay.stimulus);}
    if(eventIndex!==evidence.events.length)fail('Not all input events were replayed');
    if(!same(frame(replay),evidence.final))fail('Final state does not match replay',replay.tick);
  }catch(error){fail(error.message||'Invalid evidence');}
  return {valid:errors.length===0,steps:checked,checks:checked*3+1,errors,firstFailureTick,
    scope:'Reproducibility of the declared illustrative model and exact compass encoding; not biological validation.'};
}
