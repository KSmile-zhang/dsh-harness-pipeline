$ErrorActionPreference = 'Stop'
$plugin = (Resolve-Path "$PSScriptRoot/../../../plugins/harness-board/index.js").Path
$test = @"
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import cp from 'node:child_process';
import { once } from 'node:events';
import { syncBuiltinESMExports } from 'node:module';
import { pathToFileURL } from 'node:url';
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'write-conflict-'));
const children = [], spawn = cp.spawn;
// Observe every runner launch, substituting a real idle child for the agent.
cp.spawn = () => { const c = spawn(process.execPath,['-e','setInterval(()=>{},60000)'],{windowsHide:true}); children.push(c); return c; };
syncBuiltinESMExports();
let server;
try {
  const repo = path.join(root,'repo'), tree = path.join(root,'tree'), other = path.join(root,'other');
  const git = (...args) => cp.execFileSync('git',args,{stdio:'pipe'});
  git('init',repo); git('-C',repo,'worktree','add','--orphan','-b','fixture',tree); git('init',other);
  const labRoot = path.join(root,'labs'), lab = 'tasks';
  fs.mkdirSync(path.join(labRoot,lab),{recursive:true});
  const {apply} = await import(pathToFileURL(process.argv[2]));
  apply({effect(){},webServer:{registerHttpHandler(_,handler){server=http.createServer(handler);}}},{labRoot});
  server.listen(0,'127.0.0.1'); await once(server,'listening');
  const url = 'http://127.0.0.1:'+server.address().port+'/harness-board/';
  const post = async (route,body) => { const r = await fetch(url+route,{method:'POST',headers:{'x-harness-board':'1'},body:JSON.stringify(body)}); return [r.status,await r.json()]; };
  const dispatch = (cwd,files,extra={}) => post('dispatch',{lab,text:'fixture',cwd,...(files && {writeSetDeclared:true,writeSet:files}),...extra});
  const state = () => JSON.parse(fs.readFileSync(path.join(labRoot,'.board-state.json'))).runs;
  const counts = () => [children.length,state().length,fs.readdirSync(path.join(labRoot,lab)).filter(x=>x.endsWith('.md')).length];
  const ok = async request => {const [status,b] = await request; assert.equal(status,200,JSON.stringify(b)); return b.run;};
  const blocked = async (fn,owner,pattern) => {const before=counts(); const [status,b]=await fn(); assert.equal(status,409,JSON.stringify(b)); assert.equal(b.code,'WRITE_SET_CONFLICT'); assert.equal(b.runId,owner.id); assert.equal(b.cwd,owner.cwd); assert.match(b.error,pattern); assert.deepEqual(counts(),before);};
  const owner = await ok(dispatch(repo,['src/main.js','docs']));
  const same = process.platform==='win32' ? 'SRC\\MAIN.js' : 'src/main.js';
  await blocked(()=>dispatch(tree,[same]),owner,/main\.js/i);
  const sub = path.join(tree,'src'); fs.mkdirSync(sub);
  await blocked(()=>dispatch(sub,['main.js']),owner,/main\.js/i);
  await blocked(()=>dispatch(tree,['docs/sub/file']),owner,/docs/);
  await blocked(()=>dispatch(tree,['src']),owner,/src/);
  await blocked(()=>dispatch(tree,[]),owner,/serial/i);
  await blocked(()=>post('start?'+new URLSearchParams({lab,prompt:owner.prompt,cwd:tree,writeSetDeclared:'true',writeSet:JSON.stringify([same])}),{}),owner,/main\.js/i);
  await ok(dispatch(tree,['docs2/file'])); await ok(dispatch(other,['src/main.js']));
  await ok(dispatch(tree,null,{perm:'read-only'})); await ok(dispatch(tree,null,{readOnlyInstruction:true,perm:'full'}));
  const race = await Promise.all([dispatch(tree,['race']),dispatch(repo,['race'])]);
  assert.deepEqual(race.map(x=>x[0]).sort(),[200,409]);
  const plain = path.join(root,'plain'); fs.mkdirSync(plain);
  const legacy = await ok(dispatch(plain,null));
  assert.ok(!Object.hasOwn(state().find(r=>r.id===legacy.id),'writeSet'));
  await blocked(()=>dispatch(plain,['fresh']),legacy,/serial/i);
  console.log('PASS worktree overlap, directory boundaries, separate repo, read-only, undeclared/legacy, direct start, racing dispatches; rejected requests created no runner/run/prompt');
} finally {
  if(server) await new Promise(resolve=>server.close(resolve));
  await Promise.all(children.map(async child=>{const exit=once(child,'exit'); child.kill(); await exit;}));
  fs.rmSync(root,{recursive:true,force:true});
}
"@
$test | node --input-type=module - $plugin
exit $LASTEXITCODE
