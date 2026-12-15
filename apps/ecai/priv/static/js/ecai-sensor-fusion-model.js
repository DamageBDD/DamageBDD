export const SENSORS = Object.freeze([
  {id:'gnss', name:'GNSS', detail:'Satellite position', color:'#f4b866', noise:65, weight:1},
  {id:'imu', name:'IMU', detail:'Inertial odometry', color:'#b69cfc', noise:25, weight:2},
  {id:'lidar', name:'LiDAR', detail:'Scan matching', color:'#50dcba', noise:12, weight:4},
  {id:'uwb', name:'UWB', detail:'Anchor ranging', color:'#6fbaff', noise:20, weight:3},
  {id:'wheel', name:'Wheel', detail:'Encoder odometry', color:'#ed90b2', noise:18, weight:3},
  {id:'vision', name:'Vision', detail:'Visual odometry', color:'#ccd578', noise:22, weight:3},
]);
export const SCENARIOS = Object.freeze({
  normal:{name:'All signals healthy', short:'Healthy', target:null, description:'Six simulated position estimates agree. Watch the reference path and the fused position travel together.'},
  drift:{name:'GNSS drift', short:'GNSS drift', target:'gnss', description:'A signed GNSS reading is displaced by 9 m. The spatial consensus gate should exclude it even though its signature is valid.'},
  stale:{name:'Stale UWB', short:'Stale UWB', target:'uwb', description:'The UWB message is 4 seconds old. The freshness gate excludes it before spatial fusion.'},
  dropout:{name:'LiDAR dropout', short:'LiDAR dropout', target:'lidar', description:'LiDAR stops sending. Five remaining estimates can still satisfy the minimum quorum.'},
  tamper:{name:'Tampered vision', short:'Tampered vision', target:'vision', description:'The vision position is changed after signing. Signature verification rejects the altered message.'},
  disagreement:{name:'Sensor disagreement', short:'Disagreement', target:null, description:'Three sources shift together by 9 m. Two equally sized clusters remain; the engine abstains instead of choosing a side.'},
});
export const DEFAULT_POLICY = Object.freeze({id:'ecai-fusion-demo-v1', maxAgeMs:1500, maxFutureMs:100, radiusCm:180, quorum:3});
export const RUN_ID = 'ecai-yard-seed-42-v1';

// A deliberately bounded canonical JSON subset: integers, strings, booleans,
// null, arrays and plain objects. No floating-point measurements enter receipts.
export function canonical(value) {
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return JSON.stringify(value);
  if (typeof value === 'number') {
    if (!Number.isSafeInteger(value)) throw new TypeError('Canonical numbers must be safe integers');
    return String(value);
  }
  if (Array.isArray(value)) return '['+value.map(canonical).join(',')+']';
  if (typeof value === 'object' && Object.getPrototypeOf(value) === Object.prototype) {
    return '{'+Object.keys(value).sort().map(k=>JSON.stringify(k)+':'+canonical(value[k])).join(',')+'}';
  }
  throw new TypeError('Unsupported canonical value');
}
const encoder = new TextEncoder();
const bytes = value => encoder.encode(canonical(value));
const hex = buffer => Array.from(new Uint8Array(buffer),b=>b.toString(16).padStart(2,'0')).join('');
const unhex = str => {
  if (typeof str !== 'string' || str.length !== 128 || !/^[0-9a-f]+$/.test(str)) throw new TypeError('Invalid signature');
  return Uint8Array.from(str.match(/../g),n=>parseInt(n,16));
};
export async function digest(value) { return hex(await crypto.subtle.digest('SHA-256',bytes(value))); }
export function truthAt(tick) {
  const a = tick * 0.026 + 3.55;
  return {x:Math.round(4000+2900*Math.cos(a)), y:Math.round(2400+1600*Math.sin(a))};
}
function noise(tick,channel) {
  let n = ((tick+1)*2654435761 + (channel+1)*2246822519 + 42) >>> 0;
  n ^= n >>> 16; n = Math.imul(n,0x45d9f3b); n ^= n >>> 16;
  return ((n >>> 0) / 4294967295)*2-1;
}
export function simulate(tick,scenario='normal',disabled=[],pose=null) {
  if (!Number.isSafeInteger(tick) || tick < 0 || !SCENARIOS[scenario]) throw new Error('Invalid simulation state');
  const now = tick*500, truth = pose ? {...pose} : truthAt(tick);
  return {runId:RUN_ID,tick,now,scenario,truth,observations:SENSORS.filter(s=>!disabled.includes(s.id)&&!(scenario==='dropout'&&s.id==='lidar')).map((s,i)=>{
    const p = {sensor:s.id,runId:RUN_ID,seq:tick,at:now-60-i*18, x:truth.x+Math.round(noise(tick,i*2)*s.noise),y:truth.y+Math.round(noise(tick,i*2+1)*s.noise)};
    if (scenario==='drift' && s.id==='gnss') { p.x+=900; p.y-=200; }
    if (scenario==='stale' && s.id==='uwb') p.at-=4000;
    if (scenario==='disagreement' && ['gnss','imu','lidar'].includes(s.id)) p.x+=900;
    return p;
  })};
}
export async function createIdentities() {
  const keys={},publicKeys={};
  await Promise.all(SENSORS.map(async s=>{
    const pair = await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);
    keys[s.id] = pair; publicKeys[s.id] = await crypto.subtle.exportKey('jwk',pair.publicKey);
  }));
  return {keys,publicKeys};
}
export async function signFrame(frame,keys) {
  const envelopes = await Promise.all(frame.observations.map(async payload=>{
    const signature = hex(await crypto.subtle.sign({name:'ECDSA',hash:'SHA-256'},keys[payload.sensor].privateKey,bytes(payload)));
    const copy={...payload};
    if (frame.scenario==='tamper' && copy.sensor==='vision') copy.x+=900;
    return {payload:copy,signature};
  }));
  return {runId:frame.runId,tick:frame.tick,now:frame.now,scenario:frame.scenario,truth:frame.truth,envelopes};
}
export async function importIdentities(publicKeys) {
  const keys={};
  await Promise.all(SENSORS.map(async s=>{ keys[s.id]=await crypto.subtle.importKey('jwk',publicKeys[s.id],{name:'ECDSA',namedCurve:'P-256'},false,['verify']); }));
  return keys;
}
export async function verifyEnvelopes(envelopes,keys) {
  return Promise.all(envelopes.map(async e=>{
    let valid=false;
    try { const k=keys[e.payload.sensor]; valid=!!k && await crypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},k.publicKey||k,unhex(e.signature),bytes(e.payload)); } catch {}
    return {...e.payload,valid};
  }));
}
const sqDistance = (a,b)=>(a.x-b.x)**2+(a.y-b.y)**2;
export function validatePolicy(p) {
  if (p.id!==DEFAULT_POLICY.id || !Number.isSafeInteger(p.maxAgeMs) || p.maxAgeMs<100 || p.maxAgeMs>10000 || !Number.isSafeInteger(p.radiusCm) || p.radiusCm<50 || p.radiusCm>500 || p.quorum!==3 || p.maxFutureMs!==100) throw new Error('Invalid fusion policy');
}
export function fuse(readings,context,policy=DEFAULT_POLICY) {
  validatePolicy(policy);
  const rows=[],eligible=[];
  const counts=new Map();
  for (const r of readings) counts.set(r.sensor,(counts.get(r.sensor)||0)+1);
  for (const sensor of SENSORS) {
    const r=readings.find(r=>r.sensor===sensor.id), ageMs=r?context.now-r.at:null;
    let reason='eligible';
    if (!r) reason='missing';
    else if (counts.get(sensor.id)!==1) reason='duplicate';
    else if (!r.valid) reason='signature';
    else if (![r.x,r.y,r.at,r.seq].every(Number.isSafeInteger) || Math.abs(r.x)>1000000 || Math.abs(r.y)>1000000) reason='malformed';
    else if (r.runId!==context.runId || r.seq!==context.tick) reason='replay';
    else if (ageMs < -policy.maxFutureMs) reason='future';
    else if (ageMs > policy.maxAgeMs) reason='stale';
    const row={id:sensor.id,reason,ageMs,valid:!!r?.valid,x:r?.x??null,y:r?.y??null,weight:0};
    rows.push(row);
    if (reason==='eligible') eligible.push(row);
  }
  // Enumerate all pairwise-consistent subsets (at most 2^6 = 64).
  // Prefer the unique largest group. Equal alternatives cause abstention.
  let clusters=[],largest=0;
  for (let mask=1;mask<(1<<eligible.length);mask++) {
    const group=eligible.filter((_,i)=>mask&(1<<i));
    if (group.length<largest) continue;
    if (!group.every((a,i)=>group.slice(i+1).every(b=>sqDistance(a,b)<=policy.radiusCm**2))) continue;
    if (group.length>largest) {largest=group.length;clusters=[];}
    clusters.push(group);
  }
  const enough=largest>=policy.quorum;
  const status=!enough?'insufficient':clusters.length!==1?'ambiguous':'fused';
  const group=status==='fused'?clusters[0]:[];
  for (const row of eligible) {
    row.reason=group.includes(row)?'accepted':status==='fused'?'outlier':status;
    if (row.reason==='accepted') row.weight=SENSORS.find(s=>s.id===row.id).weight;
  }
  const weight=group.reduce((n,r)=>n+r.weight,0);
  const position=weight?{x:Math.round(group.reduce((n,r)=>n+r.x*r.weight,0)/weight),y:Math.round(group.reduce((n,r)=>n+r.y*r.weight,0)/weight)}:null;
  return {status,position,accepted:group.length,verified:readings.filter(r=>r.valid).length,received:readings.length,rows};
}
export async function processFrame(frame,keys,policy=DEFAULT_POLICY) {
  const readings=await verifyEnvelopes(frame.envelopes,keys);
  return fuse(readings,frame,policy);
}
export async function createReceipt(frame,result,policy,publicKeys) {
  const body={schema:'ecai-sensor-fusion-receipt-v1',frame,policy:{...policy},publicKeys,result};
  return {...body,sha256:await digest(body)};
}
export async function replayReceipt(receipt) {
  const {sha256,...body}=receipt;
  const hashMatches=await digest(body)===sha256;
  const keys=await importIdentities(receipt.publicKeys);
  const result=await processFrame(receipt.frame,keys,receipt.policy);
  const resultMatches=canonical(result)===canonical(receipt.result);
  return {ok:hashMatches&&resultMatches,hashMatches,resultMatches,result};
}
export const errorCm=(position,truth)=>position?Math.round(Math.sqrt(sqDistance(position,truth))):null;
