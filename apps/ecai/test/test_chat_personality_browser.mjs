/** Chromium tests execute the shipped console chat functions with synthetic HTTP.
 * No live LLM calls, NFTs or accounts. Set ECAI_PERSONALITIES_CHROMIUM if needed.
 * ECAI_CHAT_PERSONALITY_SCREENSHOTS optionally saves internal desktop/mobile previews.
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
const require=createRequire(import.meta.url);
const {chromium}=require(process.env.CODEX_PRIMARY_RUNTIME_NODE_MODULES?path.join(process.env.CODEX_PRIMARY_RUNTIME_NODE_MODULES,'playwright'):'playwright');
const app=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const read=p=>fs.readFileSync(path.join(app,p),'utf8');
const template=read('priv/templates/ui/dashboard/ecai_console.mustache');
const markup=template.slice(template.indexOf('<section class="view" data-panel="chat"'),template.indexOf('</section>',template.indexOf('<section class="view" data-panel="chat"'))+10);
const css=read('priv/static/css/ecai-console.css');
let logic=read('priv/static/js/ecai-console.js').replace(/^import .*;\n/gm,'');
logic=logic.slice(0,logic.lastIndexOf('  if (document.readyState === "loading")'))+`
window.chatTest={state,resetChat,refreshChatWorkspace,refreshChatPersonalities,openChatConversation,changeChatPersonality,sendChat,
switchAccount(token){fixture.token=token;state.authEpoch++;state.authenticated=!!token;state.sessionMode=token?'custodial':'anonymous';resetChat();},
};
state.authenticated=true;state.sessionMode='custodial';state.view='chat';resetChat();
$('chatPersonality').addEventListener('change',()=>void changeChatPersonality());
$('chatForm').addEventListener('submit',sendChat);$('newChatBtn').addEventListener('click',resetChat);
$('chatPersonalityRefresh').addEventListener('click',()=>void task(refreshChatWorkspace));
window.loaded=refreshChatWorkspace();
})();`;
// Use the shipping conversation selector. Only the unrelated search page,
// sample catalog and public demo classifier are absent from this fixture.
const chooser = read('priv/static/js/ecai-knowledge-search.js').split('export function initKnowledgeSearch(')[0].replaceAll('export function ', 'function ');
const fixture=chooser+`
const initKnowledgeSearch=()=>({}),initIndexSamples=()=>{},isPublicSupplyChainRequest=()=>false;
window.fixture={token:'alice',calls:[],choices:[{ref:'default',name:'ECAI default',version:'built-in'},{ref:'purchase:order-math',personality_id:'mathematician',name:'The Mathematician',version:'1.0.0',package_sha256:'a'.repeat(64)},{ref:'purchase:order-builder',personality_id:'builder',name:'The Builder',version:'1.0.0',package_sha256:'b'.repeat(64)}],conversations:[],projects:[],delay:0,delayMatch:'',patchFailure:false,patchCommitThenFail:false,readFailure:false,listFailure:false};
const TokenManager={getToken:()=>fixture.token,logout(){fixture.token=null;}};
window.fetch=async(url,opt={})=>{const p=new URL(url,location.origin).pathname,f=fixture,b=opt.body?JSON.parse(opt.body):null,method=opt.method||'GET';f.calls.push({path:p,body:b,method,token:f.token});let data,status=200;
if(p==='/ecai/projects'){data={ok:true,projects:structuredClone(f.projects)};if(f.listFailure)status=503;}
else if(p==='/ecai/conversations/personalities')data={ok:true,items:structuredClone(f.choices)};
else if(p==='/ecai/conversations'&&method==='GET'){data={ok:true,conversations:structuredClone(f.conversations)};if(f.listFailure)status=503;}
else if(p==='/ecai/conversations'&&method==='POST'){const c={id:'chat-'+(f.conversations.length+1),title:'New chat',personality_ref:b.personality_ref||'default',project_id:b.project_id||'',updated_at:Date.now()};f.conversations.push(c);data={ok:true,conversation:structuredClone(c)};}
else if(p==='/ecai/chat')data={ok:true,reply:'Guest fixture reply'};
else {const id=p.split('/')[3],c=f.conversations.find(x=>x.id===id);if(!c){status=404;data={ok:false,error:'not_found'};}
else if(p.endsWith('/messages'))data={ok:true,conversation:structuredClone(c),reply:'Reply with '+c.personality_ref};
else if(method==='PATCH'){if(!f.patchFailure)Object.assign(c,b);if(f.patchFailure||f.patchCommitThenFail){status=503;data={ok:false,error:'patch_response_failed'};}else data={ok:true,conversation:structuredClone(c)};}
else {if(f.readFailure){status=503;data={ok:false,error:'read_unavailable'};}else data={ok:true,conversation:structuredClone(c),messages:[{role:'assistant',content:'History for '+c.title}]};}}
const delay=f.delay&&p.includes(f.delayMatch)?f.delay:0;if(delay)await new Promise(r=>setTimeout(r,delay));return new Response(JSON.stringify(data),{status,headers:{'Content-Type':'application/json'}});};
`;
const browser=await chromium.launch({headless:true,args:['--no-sandbox'],...(process.env.ECAI_PERSONALITIES_CHROMIUM?{executablePath:process.env.ECAI_PERSONALITIES_CHROMIUM}:{})});
const page=await browser.newPage({viewport:{width:1360,height:1000}}),errors=[];page.on('pageerror',e=>errors.push(e.message));
await page.route('https://ecai-chat.test/**',route=>route.fulfill({status:200,contentType:'text/html',body:'<html></html>'}));
async function load(){await page.goto('https://ecai-chat.test/');await page.setContent(`<html><head><style>${css}</style><style>main{max-width:1200px;margin:auto;padding:24px;min-width:0}@media(max-width:650px){main{padding:12px}}</style></head><body><main>${markup}</main><div id="consoleToast" hidden></div></body></html>`);await page.addScriptTag({content:fixture+'\n'+logic});await page.evaluate(()=>window.loaded);assert.deepEqual(errors,[]);await page.evaluate(()=>{document.querySelector('[data-panel=chat]').hidden=false;document.querySelector('[data-panel=chat]').classList.add('is-visible');});}
async function choose(ref){await page.selectOption('#chatPersonality',ref);}
async function saved(ref='purchase:order-math'){await page.evaluate(ref=>{fixture.conversations=[{id:'existing',title:'Existing mathematical conversation',personality_ref:ref,updated_at:Date.now()}];},ref);await page.evaluate(()=>chatTest.openChatConversation('existing'));}
async function send(){await page.fill('#chatPrompt','Explain this result');await page.locator('#chatSend').click();}
let count=0;async function test(name,fn){await load();await fn();assert.deepEqual(errors,[]);count++;console.log('PASS '+name);}
try{
await test('new conversation persists selected owned reference before first message',async()=>{await choose('purchase:order-math');await page.evaluate(()=>{fixture.delay=160;fixture.delayMatch='/messages';});await send();assert.equal(await page.locator('#chatPersonality').isDisabled(),true);await page.waitForFunction(()=>!chatTest.state.chatBusy);const calls=await page.evaluate(()=>fixture.calls);const create=calls.find(x=>x.path==='/ecai/conversations'&&x.method==='POST');assert.equal(create.body.personality_ref,'purchase:order-math');assert.deepEqual(calls.find(x=>x.path.endsWith('/messages')).body,{message:'Explain this result'});assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-math');});
await test('saved conversation restores selection and patches future replies',async()=>{await saved();assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-math');await choose('purchase:order-builder');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-builder');assert.deepEqual(await page.evaluate(()=>fixture.calls.filter(x=>x.method==='PATCH').at(-1).body),{personality_ref:'purchase:order-builder'});});
await test('failed patch restores authoritative selection and lost success is reconciled',async()=>{await saved();await page.evaluate(()=>fixture.patchFailure=true);await choose('purchase:order-builder');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-math');assert.match(await page.textContent('#chatPersonalityStatus'),/not changed/);await page.evaluate(()=>{fixture.patchFailure=false;fixture.patchCommitThenFail=true;});await choose('purchase:order-builder');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-builder');assert.match(await page.textContent('#chatPersonalityStatus'),/initial response was interrupted/);});
await test('unconfirmed patch blocks messages until explicit refresh',async()=>{await saved();await page.evaluate(()=>{fixture.patchFailure=true;fixture.readFailure=true;});await choose('purchase:order-builder');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);assert.equal(await page.locator('#chatSend').isDisabled(),true);assert.match(await page.textContent('#chatPersonalityStatus'),/could not be confirmed/);await page.evaluate(()=>{fixture.patchFailure=false;fixture.readFailure=false;});await page.locator('#chatPersonalityRefresh').click();await page.waitForFunction(()=>!chatTest.state.chatPersonalityUncertain);assert.equal(await page.inputValue('#chatPersonality'),'purchase:order-math');assert.equal(await page.locator('#chatSend').isDisabled(),false);});
await test('unavailable saved personality requires explicit switch to default',async()=>{await saved('purchase:removed-edition');assert.equal(await page.inputValue('#chatPersonality'),'purchase:removed-edition');assert.match(await page.textContent('#chatPersonalityStatus'),/unavailable/);assert.equal(await page.locator('#chatSend').isDisabled(),true);await choose('default');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);assert.equal(await page.inputValue('#chatPersonality'),'default');assert.equal(await page.locator('#chatSend').isDisabled(),false);assert.equal(await page.evaluate(()=>fixture.conversations[0].personality_ref),'default');});
await test('guests only use default and no owned choices survive account reset',async()=>{await saved();await page.evaluate(()=>{chatTest.switchAccount(null);fixture.calls=[];});await page.evaluate(()=>chatTest.refreshChatWorkspace());assert.equal(await page.locator('#chatPersonality option').count(),1);assert.equal(await page.inputValue('#chatPersonality'),'default');assert.equal(await page.locator('#chatPersonality').isDisabled(),true);assert.equal(await page.textContent('#chatHistoryList').then(x=>x.includes('Existing mathematical')),false);await send();await page.waitForFunction(()=>!chatTest.state.chatBusy);const calls=await page.evaluate(()=>fixture.calls);assert.equal(calls.filter(x=>x.path==='/ecai/conversations/personalities').length,0);assert.equal(calls.at(-1).path,'/ecai/chat');});
await test('late account requests cannot refill choices history or transcript',async()=>{await saved();await page.evaluate(()=>{fixture.delay=160;fixture.delayMatch='/ecai/';window.oldRequest=chatTest.refreshChatWorkspace().catch(()=>{});chatTest.switchAccount('bob');fixture.conversations=[];fixture.projects=[];fixture.choices=[{ref:'default',name:'ECAI default'}];});assert.equal(await page.locator('#chatPersonality option').count(),1);assert.equal(await page.textContent('#chatHistoryList').then(x=>x.includes('Existing mathematical')),false);await page.evaluate(()=>window.oldRequest);assert.equal(await page.locator('#chatPersonality option').count(),1);assert.equal(await page.textContent('#chatMessages').then(x=>x.includes('History for')),false);});
await test('late patch and generation cannot modify new account UI',async()=>{await saved();await page.evaluate(()=>{fixture.delay=160;fixture.delayMatch='/existing';});await choose('purchase:order-builder');await page.evaluate(()=>{chatTest.switchAccount('bob');fixture.conversations=[];fixture.choices=[];});await page.waitForTimeout(220);assert.equal(await page.inputValue('#chatPersonality'),'default');assert.equal(await page.locator('#chatPersonality option').count(),1);await page.evaluate(()=>{fixture.delay=0;chatTest.switchAccount('alice');fixture.choices=[{ref:'purchase:order-math',name:'The Mathematician',version:'1'}];});await page.evaluate(()=>chatTest.refreshChatWorkspace());await choose('purchase:order-math');await page.evaluate(()=>{fixture.delay=160;fixture.delayMatch='/messages';});await send();await page.evaluate(()=>{chatTest.switchAccount('bob');fixture.conversations=[];fixture.choices=[];});await page.waitForTimeout(220);assert.equal(await page.textContent('#chatMessages').then(x=>x.includes('Reply with')),false);assert.equal(await page.inputValue('#chatPersonality'),'default');});
await test('opening thread renders its transcript even if list refresh fails',async()=>{await saved();await page.evaluate(()=>{fixture.conversations.push({id:'second',title:'Second thread',personality_ref:'default'});fixture.listFailure=true;});await page.evaluate(()=>chatTest.openChatConversation('second').catch(()=>{}));assert.match(await page.textContent('#chatMessages'),/History for Second thread/);assert.doesNotMatch(await page.textContent('#chatMessages'),/Existing mathematical/);assert.equal(await page.inputValue('#chatPersonality'),'default');});
await test('stale pre-save workspace cannot resolve uncertain selection with old data',async()=>{await saved();await page.evaluate(()=>{fixture.delay=160;fixture.delayMatch='/ecai/projects';window.oldWorkspace=chatTest.refreshChatWorkspace();});await page.waitForFunction(()=>!chatTest.state.chatPersonalityLoading);await page.evaluate(()=>{fixture.patchCommitThenFail=true;fixture.readFailure=true;});await choose('purchase:order-builder');await page.waitForFunction(()=>!chatTest.state.chatPersonalitySaving);await page.evaluate(()=>window.oldWorkspace);assert.equal(await page.locator('#chatSend').isDisabled(),true);assert.equal(await page.evaluate(()=>chatTest.state.chatPersonalityUncertain),true);});
await test('identity reset closes and clears private search and project dialogs',async()=>{await page.evaluate(()=>{document.getElementById('chatSearchQuery').value='private search';document.getElementById('chatSearchResults').textContent='private result';document.getElementById('chatProjectInstructions').value='private project instructions';document.getElementById('chatProjectName').value='private project';document.getElementById('chatProjectId').value='private id';document.getElementById('chatProjectDialog').showModal();chatTest.switchAccount('bob');});assert.equal(await page.locator('#chatProjectDialog').isVisible(),false);for(const id of ['chatSearchQuery','chatProjectInstructions','chatProjectName','chatProjectId'])assert.equal(await page.inputValue('#'+id),'');assert.equal(await page.textContent('#chatSearchResults'),'');});
await test('a history-disabled node skips history operations for signed-in users',async()=>{
  await page.evaluate(async()=>{
    fixture.calls=[];
    document.getElementById('chatWorkspace').dataset.history='off';
    await chatTest.refreshChatWorkspace();
  });
  assert.equal(await page.locator('#chatSearchBtn').isVisible(),false);
  assert.equal(await page.locator('#chatPersonality').isVisible(),false);
  await send();
  await page.waitForFunction(()=>!chatTest.state.chatBusy);
  assert.deepEqual(await page.evaluate(()=>fixture.calls.map(c=>[c.method,c.path,c.token])),[['POST','/ecai/chat','alice']]);
  assert.equal(await page.textContent('#chatStatus'),'Reply received');
});
await test('selector and notice fit desktop and mobile',async()=>{await saved();const out=process.env.ECAI_CHAT_PERSONALITY_SCREENSHOTS;await page.waitForTimeout(250);if(out){fs.mkdirSync(out,{recursive:true});await page.screenshot({path:path.join(out,'chat-personality-desktop.png'),fullPage:true});}await page.setViewportSize({width:390,height:844});await page.waitForTimeout(250);assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth),false);if(out)await page.screenshot({path:path.join(out,'chat-personality-mobile.png'),fullPage:true});});
console.log(count+' chat personality browser tests passed.');
}finally{await browser.close();}
