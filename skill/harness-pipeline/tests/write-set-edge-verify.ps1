$ErrorActionPreference = 'Stop'
$plugin = (Resolve-Path "$PSScriptRoot/../../../plugins/harness-board/index.js").Path
@'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import cp from 'node:child_process';
import {once} from 'node:events';
import {syncBuiltinESMExports} from 'node:module';
import {pathToFileURL} from 'node:url';
const plugin = pathToFileURL(process.argv[2]);
const {writeScope,writeConflict} = await import(new URL('write-set.mjs',plugin));
const temp = fs.mkdtempSync(path.join(os.tmpdir(),'board-edge-'));
const cwd = path.join(temp,'repo'), dir = 'LongDirectoryName', target = path.join(cwd,dir);
const children = [], servers = [], spawn = cp.spawn;
try {
  fs.mkdirSync(target,{recursive:true});
  fs.writeFileSync(path.join(target,'existing'),'x');
  const scope = (...files) => writeScope(cwd,true,files);
  const owner = {...scope(dir+'/existing'),status:'running',id:'owner',cwd};
  const invalid = file => {
    const s = scope('ok',file);
    assert.equal(s.writeSetDeclared,false,file); assert.deepEqual(s.writeSet,[]);
    assert.match(writeConflict(s,[owner]).error,/undeclared/i);
  };
  for (const file of ['name.','name ','dir./leaf','dir \\leaf','x:ads','x::$DATA']) invalid(file);
  console.log('PASS invalid components and ADS invalidate the entire declaration');
  function alias(name) {
    for (const tail of ['existing','missing/deep/file']) {
      const s = scope(name+'/'+tail);
      assert.equal(s.writeSetDeclared,true); assert.deepEqual(s.writeSet,scope(dir+'/'+tail).writeSet);
    }
  }
  if (process.platform === 'win32') {
    fs.symlinkSync(target,path.join(cwd,'junction'),'junction'); alias('junction');
    fs.symlinkSync(temp,path.join(cwd,'outside'),'junction'); invalid('outside/new');
    console.log('PASS junction: existing target, missing descendants and outside-root rejection');
    const short = cp.execFileSync('cmd.exe',['/d','/c','for %I in (LongDirectoryName) do @echo %~snxI'],{cwd,encoding:'utf8',windowsVerbatimArguments:true}).trim();
    if (short && short.toLowerCase() !== dir.toLowerCase()) {
      assert.ok(fs.existsSync(path.join(cwd,short))); alias(short); console.log('PASS 8.3 alias: '+short);
    } else console.log('SKIP 8.3: no distinct short name');
  }
  let linked = false;
  try { fs.symlinkSync(target,path.join(cwd,'link'),'dir'); linked = true; }
  catch(e) { if (!['EPERM','EACCES','ENOTSUP'].includes(e.code)) throw e; console.log('SKIP symlink: '+e.code); }
  if (linked) { alias('link'); console.log('PASS directory symlink: existing and missing targets'); }

  cp.spawn = () => { const c = spawn(process.execPath,['-e','setInterval(()=>{},60000)'],{windowsHide:true}); children.push(c); return c; };
  syncBuiltinESMExports();
  const {apply} = await import(plugin), labRoot = path.join(temp,'labs'), lab = 'fixture';
  fs.mkdirSync(path.join(labRoot,lab),{recursive:true});
  async function board() {
    let server;
    apply({effect(){},webServer:{registerHttpHandler(_,handler){server=http.createServer(handler);}}},{labRoot});
    servers.push(server); server.listen(0,'127.0.0.1'); await once(server,'listening');
    return async (extra={}) => {
      const r = await fetch('http://127.0.0.1:'+server.address().port+'/harness-board/dispatch',{method:'POST',headers:{'x-harness-board':'1'},body:JSON.stringify({lab,cwd,text:'fixture',writeSetDeclared:true,writeSet:['file'],...extra})});
      return [r.status,await r.json()];
    };
  }
  const first = await board(); const [status,body] = await first(); assert.equal(status,200);
  const state = () => JSON.parse(fs.readFileSync(path.join(labRoot,'.board-state.json'))).runs;
  assert.equal(state()[0].pid,children[0].pid);
  const restarted = await board(); const [blocked,reason] = await restarted();
  assert.equal(blocked,409); assert.equal(reason.runId,body.run.id);
  assert.equal((await restarted({perm:'read-only'}))[0],200);
  assert.equal(state().find(r=>r.id===body.run.id).status,'interrupted');
  const exited = once(children[0],'exit'); children[0].kill(); await exited;
  assert.equal((await restarted())[0],200);
  console.log('PASS persisted runner PID, restarted writer blocked, read-only allowed, exit releases reservation');
} finally {
  for (const server of servers) await new Promise(resolve=>server.close(resolve));
  for (const c of children) if (c.exitCode===null && c.signalCode===null) {const done=once(c,'exit'); c.kill(); await done;}
  fs.rmSync(temp,{recursive:true,force:true});
}
'@ | node --input-type=module - $plugin
exit $LASTEXITCODE
