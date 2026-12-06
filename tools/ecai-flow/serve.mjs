#!/usr/bin/env node
/** Local reference API + web companion. Intentionally binds loopback only. */
import http from 'node:http';
import {readFile, stat} from 'node:fs/promises';
import {resolve, extname, sep} from 'node:path';
import {fileURLToPath} from 'node:url';
import {FlowStore, FlowError, staticRoot} from './core.mjs';
export function createServer(store = new FlowStore()) {
  const headers = {'Cache-Control':'no-store','X-Content-Type-Options':'nosniff','Referrer-Policy':'no-referrer',
    'Content-Security-Policy':"default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"};
  return http.createServer(async (req, res) => {
    const json = (status, data) => {res.writeHead(status, {...headers,'Content-Type':'application/json; charset=utf-8',
      ...(status===429?{'Retry-After':'60'}:{})}); res.end(JSON.stringify(data));};
    try {
      // Reject cross-origin writes and DNS rebinding. No cookies or CORS are used.
      const host = req.headers.host || '';
      if (!/^(localhost|127\.0\.0\.1|\[::1\])(?::\d+)?$/.test(host)) throw new FlowError(403,'host_rejected');
      const origin = req.headers.origin;
      if (req.headers['sec-fetch-site'] === 'cross-site' || origin && origin !== `http://${host}`) throw new FlowError(403,'origin_rejected');
      const path = new URL(req.url, `http://${host}`).pathname;
      if (path.startsWith('/ecai/flow/v1/')) {
        const token = req.headers.authorization?.match(/^Bearer ([0-9a-f]{64})$/)?.[1];
        const key = req.headers['idempotency-key'];
        if (!['GET','POST'].includes(req.method)) throw new FlowError(405,'method_not_allowed');
        let body = {};
        if (req.method === 'POST') {
          if (req.headers['content-type']?.split(';')[0].trim() !== 'application/json') throw new FlowError(415,'json_required');
          let size=0; const chunks=[];
          for await (const chunk of req) {
            size += chunk.length;
            if (size > 16384) throw new FlowError(413,'request_too_large');
            chunks.push(chunk);
          }
          try {body=JSON.parse(Buffer.concat(chunks).toString('utf8'));}
          catch {throw new FlowError(400,'invalid_json');}
        }
        const method = req.method;
        let result;
        if (path === '/ecai/flow/v1/catalog' && method === 'GET') result=store.catalog.index;
        else if (path === '/ecai/flow/v1/sessions' && method === 'POST') result=store.create(body,req.socket.remoteAddress);
        else if (path === '/ecai/flow/v1/session' && method === 'GET') result=store.public(store.session(token));
        else {
          const m=path.match(/^\/ecai\/flow\/v1\/missions\/([a-z0-9-]+)(?:\/(run|contributions))?$/);
          const r=path.match(/^\/ecai\/flow\/v1\/receipts\/([a-zA-Z0-9-]+)$/);
          if (m && !m[2] && method==='GET') result=store.bundle(m[1]);
          else if (m && m[2]==='run' && method==='POST') result=store.run(token,m[1],body,key);
          else if (m && m[2]==='contributions' && method==='POST') result=store.contribute(token,m[1],body,key);
          else if (r && method==='GET') result=store.receipt(token,r[1]);
          else throw new FlowError(404,'route_not_found');
        }
        json(200,{ok:true,data:result}); return;
      }
      if (req.method !== 'GET' && req.method !== 'HEAD') throw new FlowError(405,'method_not_allowed');
      let relative = path === '/' || path === '/flow' || path === '/flow/' ? 'index.html'
        : path.startsWith('/static/flow/') ? decodeURIComponent(path.slice('/static/flow/'.length)) : null;
      if (relative === null) throw new FlowError(404,'not_found');
      const file=resolve(staticRoot,relative);
      if (!file.startsWith(resolve(staticRoot)+sep)) throw new FlowError(403,'path_rejected');
      try {if (!(await stat(file)).isFile()) throw Error();} catch {throw new FlowError(404,'not_found');}
      const mime={'.html':'text/html','.css':'text/css','.mjs':'text/javascript','.json':'application/json','.svg':'image/svg+xml'};
      res.writeHead(200,{...headers,'Content-Type':`${mime[extname(file)]||'application/octet-stream'}; charset=utf-8`});
      res.end(req.method==='HEAD'?undefined:await readFile(file));
    } catch (e) {
      if (e instanceof FlowError) json(e.status,{ok:false,error:e.code});
      else {console.error(e); json(500,{ok:false,error:'internal_error'});}
    }
  });
}
if (process.argv[1] && resolve(process.argv[1])===fileURLToPath(import.meta.url)) {
  const port=Number(process.env.PORT||8787);
  if (!Number.isInteger(port)||port<1024||port>65535) throw Error('PORT must be 1024..65535');
  const server=createServer(); server.requestTimeout=10000; server.headersTimeout=10000;
  server.listen(port,'127.0.0.1',()=>console.log(`ECAI Flow reference demo: http://127.0.0.1:${port}/flow\nFixed fixtures only. This is not the Damage runtime.`));
}
