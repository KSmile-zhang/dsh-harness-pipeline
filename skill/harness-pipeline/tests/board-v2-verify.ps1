param()
$ErrorActionPreference = 'Stop'

$pluginDir = 'C:\deepseek\.dsh\plugins\harness-board'
$skillRoot = Join-Path $env:USERPROFILE '.dsh\skills\harness-pipeline'
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..\..')
$failed = 0

function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) {
    Write-Output "PASS $name"
  } else {
    Write-Output "FAIL $name$(if ($detail) { " :: $detail" })"
    $script:failed++
  }
}

# 1. JS syntax checks
$client = Get-Content (Join-Path $repoRoot 'plugins\harness-board\client.js') -Raw -Encoding UTF8
Check 'visible filter labels name both groups' ($client.Contains("'按执行端筛选', '执行端'") -and $client.Contains("'按状态筛选', '状态'"))
Check 'error filter names both included states' ($client.Contains("['error', '失败/中止']"))
foreach ($jsFile in @(
  (Join-Path $repoRoot 'plugins\harness-board\client.js'),
  (Join-Path $pluginDir 'index.js'),
  (Join-Path $repoRoot 'plugins\harness-board\index.js'),
  (Join-Path $skillRoot 'scripts\run-agent.mjs'),
  (Join-Path $repoRoot 'skill\harness-pipeline\scripts\run-agent.mjs')
)) {
  $out = & node --check $jsFile 2>&1
  Check "node --check $(Split-Path $jsFile -Leaf) ($jsFile)" ($LASTEXITCODE -eq 0) ($out -join ' ')
}

# 2. package.json no longer injects terminal-controller
$pkgLocal = Get-Content (Join-Path $pluginDir 'package.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$pkgRepo = Get-Content (Join-Path $repoRoot 'plugins\harness-board\package.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Check 'local package.json removed terminal-controller' (-not ($pkgLocal.dsh.client.inject -contains '@deepseek-ai/dsh-api-terminal-controller'))
Check 'repo package.json removed terminal-controller' (-not ($pkgRepo.dsh.client.inject -contains '@deepseek-ai/dsh-api-terminal-controller'))

# 3. Repo/local sync checks
$delegateLocal = Get-Content (Join-Path $skillRoot 'scripts\delegate.ps1') -Raw -Encoding UTF8
$delegateRepo = Get-Content (Join-Path $repoRoot 'skill\harness-pipeline\scripts\delegate.ps1') -Raw -Encoding UTF8
Check 'delegate.ps1 synced between skill and repo' ($delegateLocal -eq $delegateRepo)

$runAgentLocal = Get-Content (Join-Path $skillRoot 'scripts\run-agent.mjs') -Raw -Encoding UTF8
$runAgentRepo = Get-Content (Join-Path $repoRoot 'skill\harness-pipeline\scripts\run-agent.mjs') -Raw -Encoding UTF8
Check 'run-agent.mjs synced between skill and repo' ($runAgentLocal -eq $runAgentRepo)

$idxLocal = Get-Content (Join-Path $pluginDir 'index.js') -Raw -Encoding UTF8
$idxRepo = Get-Content (Join-Path $repoRoot 'plugins\harness-board\index.js') -Raw -Encoding UTF8
Check 'repo index.js keeps default C:\\dsh-lab' ($idxRepo.Contains("C:\\dsh-lab"))
Check 'local index.js keeps default C:\\deepseek\\.dsh\\lab' ($idxLocal.Contains("C:\\deepseek\\.dsh\\lab"))
Check 'index.js synced except default labRoot' (($idxLocal -replace [regex]::Escape('C:\\deepseek\\.dsh\\lab'), 'C:\\dsh-lab') -eq $idxRepo)

# 4. delegate.ps1 forwards parentSessionId & title
$tempLabRoot = Join-Path ([IO.Path]::GetTempPath()) ('board-v2-' + [guid]::NewGuid().ToString('N'))
$prevLabRoot = $env:DSH_LAB_ROOT
$prevSessionId = $env:DSH_SESSION_ID
try {
  New-Item -ItemType Directory -Path $tempLabRoot -Force | Out-Null
  $env:DSH_LAB_ROOT = $tempLabRoot
  $env:DSH_SESSION_ID = 'session-test-alpha-001'
  Set-Content (Join-Path $tempLabRoot '.board-port') '1'
  $capture = @{}
  function Invoke-WebRequest($Uri, $Method, $Body, $Headers, $ContentType, [switch]$UseBasicParsing, $TimeoutSec) {
    if ($Method -ne 'POST' -or $Uri -notlike '*/dispatch') { throw "unexpected request $Method $Uri" }
    $capture.Request = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
    @{ Content = '{"run":{"id":"run-alpha","log":"alpha.log","agent":"codex","model":"gpt-6.2-astra","perm":"workspace","cwd":"C:\\tmp"}}' }
  }
  $null = & (Join-Path $skillRoot 'scripts\delegate.ps1') -Title '验证标题A' -Task '验证任务内容' -Agent codex -Lab 'lab-alpha'
  Check 'delegate.ps1 sends parentSessionId from DSH_SESSION_ID' ($capture.Request.parentSessionId -eq 'session-test-alpha-001')
  Check 'delegate.ps1 sends title' ($capture.Request.title -eq '验证标题A')

  $env:DSH_SESSION_ID = ''
  $capture.Request = $null
  $null = & (Join-Path $skillRoot 'scripts\delegate.ps1') -Title '无会话标题' -Task '验证任务内容' -Agent codex -Lab 'lab-beta'
  Check 'delegate.ps1 handles empty DSH_SESSION_ID gracefully' ([string]::IsNullOrEmpty($capture.Request.parentSessionId))

  $delegate = Join-Path $repoRoot 'skill\harness-pipeline\scripts\delegate.ps1'
  $dispatch = @{ Title = 'review'; Task = 'inspect'; Agent = 'codex'; Lab = 'contract' }
  $source = Join-Path $tempLabRoot 'source.txt'
  Set-Content -LiteralPath $source -Value 'snapshot'
  foreach ($perm in 'read-only', 'full', 'workspace') {
    $capture.Request = $null
    $null = & $delegate @dispatch -Perm $perm -Stage "sample=$source" -Verify 'check.ps1'
    $r = $capture.Request
    Check "POST $perm keeps permission, Verify and boolean" ($r.perm -eq $perm -and $r.verify -eq 'check.ps1' -and $r.readOnlyInstruction -is [bool] -and $r.readOnlyInstruction -eq ($perm -eq 'read-only'))
  }
  $null = & $delegate @dispatch -Perm full -ReadOnlyReview
  $r = $capture.Request
  Check 'POST full review keeps full permission' ($r.perm -eq 'full' -and $r.readOnlyInstruction -is [bool] -and $r.readOnlyInstruction)
  $otherSpelling = Join-Path $tempLabRoot '.\SOURCE.txt'
  $out = & $delegate @dispatch -Perm read-only -Stage "candidate=$source;baseline=$otherSpelling"
  $warnings = @($out -match '^WARN ')
  Check 'Stage warns once with both aliases and absolute source' ($warnings.Count -eq 1 -and $warnings[0].Contains('candidate') -and $warnings[0].Contains('baseline') -and $warnings[0] -match [regex]::Escape($source))
  foreach ($alias in 'candidate', 'baseline') {
    $copy = Join-Path $tempLabRoot "contract\$alias"
    Check "Stage copied $alias" ((Test-Path -LiteralPath $copy -PathType Leaf) -and (Get-Content -LiteralPath $copy -Raw).Trim() -ceq 'snapshot')
  }
  $capture.Request = $null
  $dispatch.Lab = 'conflict'
  $stderr = [Console]::Error
  $reason = New-Object IO.StringWriter
  try {
    [Console]::SetError($reason)
    $null = & $delegate @dispatch -ReadOnlyReview -Verify 'check.ps1'
    $conflictCode = $LASTEXITCODE
  } finally { [Console]::SetError($stderr); $reason.Dispose() }
  Check 'review + Verify explains conflict before lab or POST' ($conflictCode -eq 2 -and $reason.ToString() -match 'ReadOnlyReview.*Verify' -and !$capture.Request -and !(Test-Path (Join-Path $tempLabRoot 'conflict')))
} finally {
  $env:DSH_LAB_ROOT = $prevLabRoot
  $env:DSH_SESSION_ID = $prevSessionId
  if (Test-Path -LiteralPath $tempLabRoot) { Remove-Item -LiteralPath $tempLabRoot -Recurse -Force }
}

# 5. Functional Node harness testing index.js routes, isolation, subagent aggregation, detail, stop, removed legacy endpoints
$nodeTest = @'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const pluginPath = 'C:\\deepseek\\.dsh\\plugins\\harness-board\\index.js';
const mod = await import(pathToFileURL(pluginPath).href);

const labRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'hb-v2-'));
try {
  // Seed pre-existing board state with:
  // - legacy run without parentSessionId
  // - run belonging to session-A
  // - run belonging to session-B
  const labA = path.join(labRoot, 'lab-a');
  const runsA = path.join(labA, 'runs');
  fs.mkdirSync(runsA, { recursive: true });
  const logA = path.join(runsA, 'run-a1.log');
  fs.writeFileSync(logA, [
    '[2026-12-06 10:00:00] ▶ 启动 codex (gpt-6.2-astra, perm=workspace)',
    '[10:00:01] · system init',
    '[10:00:02] $ npm test',
    '[10:00:05] 💬 ALL CHECKS PASSED',
    '[10:00:06] ✅ Codex 完成',
  ].join('\n'), 'utf8');

  fs.writeFileSync(path.join(labRoot, '.board-state.json'), JSON.stringify({
    selected: { codex: 'auto', claude: 'auto' },
    runs: [
      {
        id: 'run-legacy',
        agent: 'codex',
        model: 'gpt-6.2-astra',
        perm: 'workspace',
        lab: 'lab-old',
        prompt: 'TASK-01.md',
        status: 'done',
        settled: true,
        startedAt: '2026-12-05T08:00:00.000Z',
        endedAt: '2026-12-05T08:05:00.000Z',
        exitCode: 0,
        log: path.join(labRoot, 'lab-old', 'runs', 'run-legacy.log'),
        cwd: path.join(labRoot, 'lab-old'),
      },
      {
        id: 'run-a1',
        parentSessionId: 'session-A',
        title: '修复支付超时',
        agent: 'codex',
        model: 'gpt-6.2-astra',
        decision: 'auto -> gpt-6.2-astra',
        perm: 'workspace',
        lab: 'lab-a',
        prompt: 'TASK-01.md',
        status: 'done',
        settled: true,
        startedAt: '2026-12-06T02:00:00.000Z',
        endedAt: '2026-12-06T02:01:00.000Z',
        exitCode: 0,
        log: logA,
        cwd: labA,
      },
      {
        id: 'run-b1',
        parentSessionId: 'session-B',
        title: '会话B的任务',
        agent: 'claude',
        model: 'claude-sonnet-5-5',
        perm: 'full',
        lab: 'lab-b',
        prompt: 'TASK-01.md',
        status: 'done',
        settled: true,
        startedAt: '2026-12-06T03:00:00.000Z',
        endedAt: '2026-12-06T03:02:00.000Z',
        exitCode: 0,
        log: path.join(labRoot, 'lab-b', 'runs', 'run-b1.log'),
        cwd: path.join(labRoot, 'lab-b'),
      },
    ],
  }, null, 2), 'utf8');

  const routes = [];
  const interrupted = [];
  const listeners = new Map();

  const fakeSubagents = {
    async listDescendants(rootId) {
      if (rootId === 'session-A') {
        return [
          {
            kind: 'child',
            id: 'child-mm-1',
            parentId: 'session-A',
            depth: 1,
            mode: 'continuable',
            label: '重构看板前端样式',
            name: 'ui-minimax',
            path: 'ui-minimax',
            activity: 'running',
            hasChildren: false,
          },
          {
            kind: 'child',
            id: 'child-corrupt',
            parentId: 'session-A',
            depth: 1,
            mode: 'continuable',
            label: '损坏子会话测试',
            name: 'broken-child',
            path: 'broken-child',
            activity: 'inactive',
            hasChildren: false,
          },
        ];
      }
      if (rootId === 'session-B') return [];
      throw new Error('session not found');
    },
    async interruptByUser(childId) {
      interrupted.push(childId);
    },
  };

  const fakeSessionQuery = {
    async readSession(id) {
      if (id === 'child-corrupt') throw new Error('corrupt log');
      if (id === 'child-mm-1') {
        return {
          session: { id: 'child-mm-1', createdAt: 1796523000000 },
          inheritedEventCount: 0,
          events: [
            {
              seq: 1,
              type: 'subagent/descriptor',
              time: 1796523000000,
              data: {
                version: 3,
                mode: 'continuable',
                provider: 'dsh',
                label: '重构看板前端样式',
                agentProvider: 'minimax',
                agentModel: 'MiniMax-M4',
              },
            },
            {
              seq: 2,
              type: 'turn/start',
              time: 1796523001000,
              data: { turn: 1 },
            },
            {
              seq: 3,
              type: 'user/message',
              time: 1796523001050,
              data: { content: '请重构 client.js 并使用 --dsw-alias-* token' },
            },
            {
              seq: 4,
              type: 'tool/call',
              time: 1796523002000,
              data: { turn: 1, step: 1, callId: 'c1', name: 'edit', arguments: '{"file_path":"client.js"}' },
            },
            {
              seq: 5,
              type: 'tool/result',
              time: 1796523003000,
              data: { turn: 1, step: 1, message: { content: 'edited client.js successfully', isError: false } },
            },
            {
              seq: 6,
              type: 'assistant/message',
              time: 1796523004000,
              data: {
                turn: 1,
                step: 1,
                message: { content: [{ type: 'text', text: '已完成一级卡片与二级全过程视图。' }] },
                stream: [],
              },
            },
          ],
        };
      }
      throw new Error('unknown session');
    },
  };

  const ctx = {
    webServer: {
      registerHttpHandler(prefix, handler) {
        routes.push({ prefix, handler });
        return () => {};
      },
    },
    get(name) {
      if (name === 'subagents') return fakeSubagents;
      if (name === 'sessionQuery') return fakeSessionQuery;
      return undefined;
    },
    on(event, fn) {
      listeners.set(event, fn);
      return () => listeners.delete(event);
    },
    effect(fn) { return fn; },
    logger: { info() {}, warn() {}, error() {}, debug() {} },
  };

  mod.apply(ctx, { labRoot });
  const handler = routes.find((r) => r.prefix === '/harness-board')?.handler;
  assert.ok(handler, 'registered /harness-board handler');

  async function callApi(method, urlPath, bodyObj = null, route = handler) {
    const bodyStr = bodyObj ? JSON.stringify(bodyObj) : '';
    const req = {
      method,
      url: urlPath,
      headers: { 'x-harness-board': '1', host: '127.0.0.1:52286' },
      async *[Symbol.asyncIterator]() {
        if (bodyStr) yield Buffer.from(bodyStr, 'utf8');
      },
    };
    let statusCode = 200;
    const headers = {};
    let payload = '';
    const res = {
      writeHead(code, hdrs) { statusCode = code; Object.assign(headers, hdrs || {}); },
      end(chunk) { if (chunk) payload += String(chunk); },
    };
    await route(req, res);
    let json = null;
    try { json = JSON.parse(payload); } catch {}
    return { statusCode, headers, payload, json };
  }

  // A. Backward compatibility: GET /harness-board without sessionId returns all pipeline runs
  const allRes = await callApi('GET', '/harness-board');
  assert.equal(allRes.statusCode, 200);
  assert.equal(allRes.json.ok, true);
  assert.equal(allRes.json.runs.length, 3, 'unscoped GET /harness-board keeps all runs for delegate.ps1');

  // B. Session isolation: session-A sees run-a1 + child-mm-1 (+ degraded child-corrupt), NEVER run-legacy or run-b1
  const aRes = await callApi('GET', '/harness-board?sessionId=session-A');
  assert.equal(aRes.statusCode, 200);
  const aItems = aRes.json.items || aRes.json.runs;
  const aIds = aItems.map((x) => x.id);
  assert.ok(aIds.includes('run-a1'), 'session-A includes run-a1');
  assert.ok(aIds.includes('subagent:child-mm-1'), 'session-A includes DSH subagent child-mm-1');
  assert.ok(!aIds.includes('run-legacy'), 'session-A excludes legacy unscoped run');
  assert.ok(!aIds.includes('run-b1'), 'session-A excludes session-B run');

  const runA1 = aItems.find((x) => x.id === 'run-a1');
  assert.equal(runA1.harness, 'codex');
  assert.equal(runA1.title, '修复支付超时');
  assert.equal(runA1.perm, 'workspace');
  assert.ok(Array.isArray(runA1.preview) && runA1.preview.length > 0 && runA1.preview.length <= 4, 'run-a1 has 1..4 preview items');

  const mm1 = aItems.find((x) => x.id === 'subagent:child-mm-1');
  assert.equal(mm1.harness, 'dsh');
  assert.equal(mm1.model, 'MiniMax-M4');
  assert.equal(mm1.status, 'running');
  assert.ok(mm1.startedAt, 'subagent has startedAt ISO');
  assert.ok(Array.isArray(mm1.preview) && mm1.preview.length > 0 && mm1.preview.length <= 4, 'subagent has preview');

  // C. Session isolation: session-B sees only run-b1
  const bRes = await callApi('GET', '/harness-board?sessionId=session-B');
  const bIds = (bRes.json.items || bRes.json.runs).map((x) => x.id);
  assert.deepEqual(bIds, ['run-b1'], 'session-B sees strictly run-b1');

  // D. Unknown session degrades cleanly to empty list
  const cRes = await callApi('GET', '/harness-board?sessionId=session-NONE');
  assert.equal(cRes.statusCode, 200);
  assert.equal((cRes.json.items || cRes.json.runs).length, 0);

  // E. Detail endpoint for pipeline run and subagent
  const detailPipeline = await callApi('GET', '/harness-board/detail?id=run-a1');
  assert.equal(detailPipeline.statusCode, 200);
  assert.equal(detailPipeline.json.ok, true);
  assert.ok(detailPipeline.json.entries.length >= 4, 'pipeline detail returns structured entries');

  const detailSub = await callApi('GET', '/harness-board/detail?id=subagent:child-mm-1');
  assert.equal(detailSub.statusCode, 200);
  assert.equal(detailSub.json.ok, true);
  assert.ok(detailSub.json.entries.length >= 3, 'subagent detail returns formatted events');
  const detailSubInc = await callApi('GET', `/harness-board/detail?id=subagent:child-mm-1&afterSeq=${detailSub.json.lastSeq}`);
  assert.equal(detailSubInc.statusCode, 200);
  assert.equal(detailSubInc.json.entries.length, 0, 'incremental afterSeq returns 0 when no new events');

  // F. Stop endpoint supports subagent:*
  const stopSub = await callApi('GET', '/harness-board/stop?run=subagent:child-mm-1');
  assert.equal(stopSub.statusCode, 200);
  assert.deepEqual(interrupted, ['child-mm-1'], 'stop invoked subagents.interruptByUser');

  // G. Legacy unused UI mutation endpoints removed (404)
  for (const legacy of ['/harness-board/start', '/harness-board/set', '/harness-board/rework', '/harness-board/rerun']) {
    const r = await callApi('POST', legacy, {});
    assert.equal(r.statusCode, 404, `legacy endpoint ${legacy} returns 404`);
  }

  // H. Full endpoint preserved for delegate.ps1
  const fullRes = await callApi('GET', '/harness-board/full?run=run-a1&limit=40');
  assert.equal(fullRes.statusCode, 200);
  assert.equal(fullRes.json.ok, true);
  assert.ok(Array.isArray(fullRes.json.lines) && fullRes.json.lines.length >= 4);

  const repo = await import(pathToFileURL(process.argv[2]).href);
  const repoRoutes = new Map();
  repo.apply({ ...ctx, webServer: { registerHttpHandler(prefix, fn) { repoRoutes.set(prefix, fn); return () => {}; } } }, { labRoot });
  const dispatch = repoRoutes.get('/harness-board');
  assert.ok(dispatch);
  for (const [perm, flag, review] of [['read-only', false, true], ['full', true, true], ['full', undefined, false], ['workspace', 'true', false]]) {
    const lab = `contract-${perm}-${flag}`;
    const cwd = path.join(labRoot, 'missing'); // TASK is written before start validates cwd; no worker runs.
    const r = await callApi('POST', '/harness-board/dispatch', { lab, cwd, text: 'inspect', perm, readOnlyInstruction: flag, verify: 'check.ps1' }, dispatch);
    assert.equal(r.statusCode, 400);
    assert.ok(r.json.error.includes(cwd));
    const task = fs.readFileSync(path.join(labRoot, lab, 'TASK-01.md'), 'utf8');
    if (review) {
      assert.match(task, /最终答复.*不要写入或修改任何文件/);
      assert.match(task, /父级验收.*check\.ps1/);
      assert.doesNotMatch(task, /RESULT\.md|运行上面那条验收脚本|编译 \/ 语法检查通过/);
    } else {
      assert.match(task, /验收脚本.*check\.ps1/);
      assert.match(task, /运行上面那条验收脚本.*RESULT\.md/);
      assert.match(task, /在 RESULT\.md 追加/);
    }
  }
  console.log('NODE_HARNESS_OK');
} finally {
  fs.rmSync(labRoot, { recursive: true, force: true });
}
'@

$tmpMjs = Join-Path ([IO.Path]::GetTempPath()) ('board-v2-test-' + [guid]::NewGuid().ToString('N') + '.mjs')
try {
  [IO.File]::WriteAllText($tmpMjs, $nodeTest, [Text.UTF8Encoding]::new($false))
  $nodeOut = & node $tmpMjs (Join-Path $repoRoot 'plugins\harness-board\index.js') 2>&1
  $nodeOk = ($LASTEXITCODE -eq 0) -and (($nodeOut -join "`n").Contains('NODE_HARNESS_OK'))
  Check 'index.js functional harness (isolation, subagents, detail, stop, legacy 404)' $nodeOk ($nodeOut -join ' | ')
} finally {
  if (Test-Path -LiteralPath $tmpMjs) { Remove-Item -LiteralPath $tmpMjs -Force }
}

if ($failed -gt 0) {
  Write-Output "VERIFY_FAIL ($failed failed)"
  exit 1
}
Write-Output 'VERIFY_PASS'
