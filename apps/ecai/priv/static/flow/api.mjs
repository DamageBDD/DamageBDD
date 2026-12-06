export const key = () => Array.from(crypto.getRandomValues(new Uint8Array(16)), b=>b.toString(16).padStart(2,'0')).join('');
export class ApiError extends Error {constructor(code,status=0){super(code);this.code=code;this.status=status;}}
export class FlowClient {
  constructor(base='/ecai/flow/v1',fetcher=fetch) {this.base=base;this.fetcher=fetcher;this.token='';this.pending=new Map();}
  async request(path,body) {
    const fingerprint=body===undefined?'':path+JSON.stringify(body);
    const keyed=body!==undefined && path!=='/sessions';
    const id=keyed?(this.pending.get(fingerprint)||key()):null;
    if(keyed)this.pending.set(fingerprint,id);
    for(let attempt=0;attempt<2;attempt++) {
      const controller=new AbortController();const timer=setTimeout(()=>controller.abort(),12000);
      try {
        const response=await this.fetcher(this.base+path,{method:body===undefined?'GET':'POST',signal:controller.signal,
          credentials:'omit',cache:'no-store',headers:{Accept:'application/json',
            ...(body===undefined?{}:{'Content-Type':'application/json'}),
            ...(this.token?{Authorization:'Bearer '+this.token}:{}),...(id?{'Idempotency-Key':id}:{})},
          ...(body===undefined?{}:{body:JSON.stringify(body)})});
        const data=await response.json();
        if(!response.ok||!data.ok){if(response.status<500)this.pending.delete(fingerprint);throw new ApiError(data.error||'request_failed',response.status);}
        this.pending.delete(fingerprint);return data.data;
      } catch(e) {
        if(e instanceof ApiError)throw e;
        if(attempt===1||!keyed)throw new ApiError('connection_failed');
      } finally{clearTimeout(timer);}
    }
  }
}
export async function digest(text) {
  const bytes=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(text));
  return Array.from(new Uint8Array(bytes),b=>b.toString(16).padStart(2,'0')).join('');
}
const stable=x=>Array.isArray(x)?'['+x.map(stable).join(',')+']':x&&typeof x==='object'
  ?'{'+Object.keys(x).sort().map(k=>JSON.stringify(k)+':'+stable(x[k])).join(',')+'}':JSON.stringify(x);
export async function verifyEnvelope(envelope,digestField='receipt_sha256') {
  try {
    if(typeof envelope.payload_json!=='string'||await digest(envelope.payload_json)!==envelope[digestField])return false;
    const parsed=JSON.parse(envelope.payload_json);
    return Object.keys(parsed).every(k=>stable(parsed[k])===stable(envelope[k]));
  } catch{return false;}
}
