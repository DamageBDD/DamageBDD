import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';
import vm from 'node:vm';
const modelSource = readFileSync(new URL('../priv/static/js/ntfy-model.js',import.meta.url),'utf8');
const {validTopic,serverURL,connection,fromSetupURL,topicList,accountTopics} =
  await import(`data:text/javascript;base64,${Buffer.from(modelSource).toString('base64')}`);

const asset = name => readFileSync(new URL(`../priv/static/${name}`,import.meta.url),'utf8');
const base = 'https://damage.example.invalid/ntfy';
test('prefixed connection and mobile setup round trip',() => {
  const c=connection(base,'damage-system');
  assert.equal(c.server,base); assert.equal(c.topicURL,base+'/damage-system');
  assert.equal(c.setupURL,base+'/v1/connect#topic=damage-system');
  assert.deepEqual(fromSetupURL(c.setupURL),c);
});
test('nonstandard HTTPS port survives the mobile setup link',() => {
  const c=connection('https://example.invalid:8443/ntfy','my-topic');
  assert.deepEqual(fromSetupURL(c.setupURL),c);
});
test('localhost HTTP is only a development exception',() => {
  assert.equal(serverURL('http://127.0.0.1:8080/ntfy').port,'8080');
  assert.equal(serverURL('http://[::1]:8080/ntfy').hostname,'[::1]');
  assert.throws(() => serverURL('http://example.invalid/ntfy'));
});
for (const bad of ['https://u:p@example.invalid/ntfy','https://example.invalid/ntfy?token=x',
  'https://example.invalid/ntfy#x','https://example.invalid/ntfy/',
  'https://example.invalid/ntfy/topic','//example.invalid/ntfy','javascript:alert(1)',
  'https://example.invalid/ntfy\n','https://example.invalid\\ntfy']) {
  test(`reject unsafe or incorrect base: ${JSON.stringify(bad)}`,() => assert.throws(() => serverURL(bad)));
}
test('topic names are one bounded path segment',() => {
  assert(validTopic('damage-LLM_7'));
  for (const t of ['', 'v1','docs','file','app','a/b','../a','a,b','a'.repeat(65),'<script>']) assert(!validTopic(t));
});
test('mobile fragments cannot import credentials or a different server',() => {
  for (const tail of ['#topic=x&token=secret','#topic=a&topic=b','#topic=x&server=https://evil.invalid',
    '?token=secret#topic=a','#topic=..%2Fa','#topic=']) {
    assert.throws(() => fromSetupURL(base+'/v1/connect'+tail));
  }
});
test('topics and mappings are validated without wildcards',() => {
  assert.deepEqual(topicList('a, b a\nc'),['a','b','c']);
  assert.deepEqual(topicList(''),[]); assert.throws(() => topicList('',false));
  assert.throws(() => topicList('*'));
  assert.deepEqual(accountTopics('ak_A = private-a\nuser@example.invalid = private-a'),[
    {account:'ak_A',topic:'private-a'},{account:'user@example.invalid',topic:'private-a'}]);
  assert.throws(() => accountTopics('a = b\na = c'));
  assert.throws(() => accountTopics('a = ../b'));
});

// Minimal DOM harness: executes the actual dashboard script without replacing
// its event handlers. This is not a browser/CSS/layout test.
class Element {
  constructor(tag='div') { this.tagName=tag;this.children=[];this.dataset={};this.events={};this.style={};this.hidden=false;this._value='';this.type='text';this.textContent='';this.attrs={}; }
  get value(){return this.tagName==='select' && !this._value ? (this.children[0]?.value||'') : this._value;}
  set value(v){this._value=String(v);}
  setAttribute(k,v){this.attrs[k]=v;}
  setAttributeNS(_,k,v){this.setAttribute(k,v);}
  append(...xs){this.children.push(...xs);}
  appendChild(x){this.append(x);return x;}
  replaceChildren(...xs){this.children=xs;this.textContent='';if(this.tagName==='select') this._value='';}
  hasChildNodes(){return this.children.length>0;}
  get lastChild(){return this.children.at(-1);}
  removeChild(x){this.children.splice(this.children.indexOf(x),1);}
  addEventListener(k,f){(this.events[k]||=[]).push(f);}
  emit(k){for(const f of this.events[k]||[]) f({preventDefault(){}});}
  querySelectorAll(tag){return this.children.flatMap(c=>[...(c.tagName===tag?[c]:[]),...c.querySelectorAll(tag)]);}
  focus(){} select(){}
}
const snapshot = () => ({version:'v1',config_file:'/private/damage.config',pending_apply:false,
  active_public_url:base,operator_probe_count:0,config_preview:'{ntfy, [{enabled,false}]}.',devices:[],
  runtime:{enabled:false,ready:false,messages:0,subscribers:0},values:{enabled:false,public_url:base,
    cache_file:'/private/messages.dets',system_topic:'damage-system',llm_topic:'damage-llm',
    retention_seconds:86400,max_messages:2000,health_failure_threshold:2,health_recovery_threshold:2,
    event_cooldown_seconds:300,supervisor_notifications:true,account_topics:[],account_publish:false}});
async function settle(){for(let n=0;n<5;n++) await new Promise(setImmediate);}
async function harness(responses=[snapshot()]) {
  const els=new Map(),inputs=[],html=asset('ntfy/index.html');
  for(const m of html.matchAll(/<([a-z][\w-]*)\b([^>]*?)>/g)) {
    const attrs=Object.fromEntries([...m[2].matchAll(/([\w-]+)="([^"]*)"/g)].map(a=>[a[1],a[2]]));
    const e=new Element(m[1]);e.type=attrs.type||'text';e.min=attrs.min;e.max=attrs.max;e.hidden=/\bhidden\b/.test(m[2]);
    if(attrs['data-key']) {e.dataset.key=attrs['data-key'];inputs.push(e);}
    if(attrs.id) els.set(attrs.id,e);
  }
  const calls=[],qrs=[],timers=new Map(),w=new Element('window');
  w.QRCode=function(_el,opts){qrs.push(opts.text);};w.QRCode.CorrectLevel={M:0};
  const context={window:w,document:{getElementById:id=>{assert(els.has(id),id);return els.get(id);},
    createElement:tag=>new Element(tag),querySelectorAll:sel=>sel==='[data-key]'?inputs:[]},
    navigator:{clipboard:{writeText:async()=>{}}},confirm:()=>true,console,
    connection,serverURL,topicList,accountTopics,
    setTimeout:(f,ms)=>{const k={};timers.set(k,{f,ms});return k;},clearTimeout:k=>timers.delete(k),
    fetch:async(url,opts)=>{
      calls.push({url,opts});const item=responses.shift();assert(item,'unexpected fetch');
      if(item instanceof Error) throw item;
      return {ok:!item.httpError,status:item.httpError||200,json:async()=>item.httpError?{error:item.error}:item};
    }};
  vm.runInNewContext(asset('js/ntfy-dashboard.js').replace(/^import[^\n]*\n/,''),context);
  await settle();return {els,inputs,calls,qrs,timers,w,responses};
}
test('dashboard usable while publishing disabled; QR has no credential',async()=>{
  const h=await harness();
  assert.equal(h.els.get('config-fields').disabled,false);
  assert.equal(h.els.get('send-test').disabled,true);
  assert.equal(h.qrs[0],connection(base,'damage-system').setupURL);
  assert(!/password|token|Bearer|ntfy:/.test(h.qrs[0]));
  assert.equal(h.calls[0].url,'/api/admin/ntfy');
});
test('authorization failure leaves configuration controls disabled',async()=>{
  const h=await harness([{httpError:403,error:'node_admin_required'}]);
  assert.equal(h.els.get('config-fields').disabled,true);
  assert.equal(h.els.get('device-fields').disabled,true);
  assert.equal(h.els.get('notice').textContent,'node_admin_required');
});
test('device creation is versioned, read-only by default, token shown once',async()=>{
  const h=await harness();const token='ntfy_'+'a'.repeat(64);
  h.els.get('device-label').value='Phone';h.els.get('device-days').value='90';
  h.responses.push({saved:true,applied:true,device_token:token},snapshot());
  h.els.get('device-form').emit('submit');await settle();
  const post=h.calls[1],j=JSON.parse(post.opts.body);
  assert.equal(j.action,'create_device');assert.equal(j.version,'v1');assert.deepEqual(j.write,[]);
  assert.equal(post.opts.headers['X-Damage-Settings-Action'],'1');
  assert.equal(h.els.get('device-token').value,token);assert.equal(h.els.get('secret-panel').hidden,false);
  assert(h.qrs.every(x=>!x.includes(token)));
  h.els.get('show-token').emit('click');assert.equal(h.els.get('device-token').type,'text');
  h.w.emit('pagehide');assert.equal(h.els.get('device-token').value,'');assert.equal(h.timers.size,0);
});
test('a refresh failure does not erase a newly returned one-time credential',async()=>{
  const h=await harness(),token='ntfy_'+'b'.repeat(64);
  h.els.get('device-label').value='Phone';h.els.get('device-days').value='30';
  h.responses.push({saved:true,applied:true,device_token:token},new Error('refresh offline'));
  h.els.get('device-form').emit('submit');await settle();
  assert.equal(h.els.get('device-token').value,token);
  assert.equal(h.els.get('notice').textContent,'refresh offline');
  const timer=[...h.timers.values()][0];assert.equal(timer.ms,300000);timer.f();
  assert.equal(h.els.get('device-token').value,'');
});
test('conflicts preserve unsaved form edits and do not retry mutation',async()=>{
  const h=await harness();h.inputs.find(i=>i.dataset.key==='max_messages').value='1234';
  h.responses.push({httpError:409,error:'conflict'});
  h.els.get('config-form').emit('submit');await settle();
  assert.equal(h.calls.length,2);
  assert.equal(h.inputs.find(i=>i.dataset.key==='max_messages').value,'1234');
  assert.match(h.els.get('notice').textContent,/Refresh/);
  assert.deepEqual(JSON.parse(h.calls[1].opts.body).changes,{max_messages:1234});
});
test('no token persistence and no remote QR provider in frontend source',()=>{
  const js=asset('js/ntfy-dashboard.js');
  assert(!/localStorage|sessionStorage|document\.cookie|innerHTML/.test(js));
  assert(!/https:\/\/.*(qr|google|cdn)/i.test(asset('ntfy/index.html')));
  assert(!/fetch\(/.test(asset('js/ntfy-connect.js')));
});

// Use the existing QR encoder, not a separately implemented replacement.
function realQR(text) {
  const host=new Element(),context={navigator:{userAgent:'node-test'},
    document:{documentElement:{tagName:'svg'},createElementNS:(_,tag)=>new Element(tag)},window:{}};
  vm.runInNewContext(asset('js/qrcode.min.js'),context);
  const qr=new context.QRCode(host,{text,width:256,height:256,correctLevel:context.QRCode.CorrectLevel.M});
  const model=qr._oQRCode,n=model.getModuleCount();
  return {text,matrix:Array.from({length:n},(_,r)=>Array.from({length:n},(_,c)=>model.isDark(r,c)?1:0))};
}
test('bundled QR encoder produces matrices for prefixed connection URLs',()=>{
  const fixtures=[connection(base,'damage-system').setupURL,
    connection('https://example.invalid:8443/ntfy','account-abcdefghijklmnopqrstuvwxyz0123456789').setupURL,
    connection('http://127.0.0.1:8080/ntfy','damage-test').setupURL].map(realQR);
  for(const q of fixtures){assert(q.matrix.length>=21);assert(q.matrix.every(r=>r.length===q.matrix.length));}
  // Optional artifact for an independent scanner round-trip, not a browser test.
  if(process.env.NTFY_QR_FIXTURES) writeFileSync(process.env.NTFY_QR_FIXTURES,JSON.stringify(fixtures));
});

test('inherited URL generates QR without persisting an override',async()=>{
  const s=snapshot();s.values.public_url='';s.default_public_url=base;s.effective_public_url=base;
  const h=await harness([s]);
  assert.equal(h.els.get('public-url').value,'');
  assert.equal(h.els.get('public-url').placeholder,base);
  assert.equal(h.qrs[0],connection(base,'damage-system').setupURL);
  h.inputs.find(x=>x.dataset.key==='enabled').checked=true;
  h.responses.push({saved:true,applied:true},s);
  h.els.get('config-form').emit('submit');await settle();
  assert(!Object.hasOwn(JSON.parse(h.calls[1].opts.body).changes,'public_url'));
});
