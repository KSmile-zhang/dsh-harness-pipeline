$ErrorActionPreference = 'Stop'
$template = Join-Path $PSScriptRoot '../templates/frontend'
$base = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd('\')
$root = Join-Path $base ('web template test ' + [guid]::NewGuid().ToString('N'))
$node = (Get-Command node.exe -CommandType Application).Source
$runs = @()
$external = $lock = $null

function Put($path, $text) { [IO.File]::WriteAllText((Join-Path $root $path), $text) }
function Assert($condition, $message) { if (!$condition) { throw $message } }
function Wait-File($path) {
    $until = [DateTime]::UtcNow.AddSeconds(25)
    while (!(Test-Path -LiteralPath $path)) {
        if ([DateTime]::UtcNow -gt $until) { throw "Timed out waiting for $path" }
        Start-Sleep -Milliseconds 50
    }
}
function Record($name, $phase) {
    Get-Content -LiteralPath (Join-Path $root "$name-$phase.json") -Raw | ConvertFrom-Json
}
function Start-Run($name) {
    $command = @"
`$before = @(`$env:TEMP, `$env:TMP, `$env:PW_PORT) -join '|'
& './verify.ps1' -Spec 'tests/[group].spec.ts' -PlaywrightArgs @('-g', 'a title (one|two)')
`$code = `$LASTEXITCODE
if ((@(`$env:TEMP, `$env:TMP, `$env:PW_PORT) -join '|') -cne `$before) { throw 'Parent environment changed' }
Write-Output 'PARENT ENV OK'
exit `$code
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path, "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded")
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.EnvironmentVariables['PATH'] = "$root;$env:PATH"
    $info.EnvironmentVariables['FIXTURE_CASE'] = $name
    $info.EnvironmentVariables['TEMP'] = Join-Path $root 'parent-temp'
    $info.EnvironmentVariables['TMP'] = Join-Path $root 'parent-tmp'
    $info.EnvironmentVariables['PW_PORT'] = '4173'
    $process = [Diagnostics.Process]::Start($info)
    $result = [pscustomobject]@{
        Process = $process; Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync()
    }
    $script:runs += $result
    $result
}
function Done($run, $code, $message) {
    Assert ($run.Process.WaitForExit(35000)) 'Runner did not exit'
    Assert ($run.Out.Wait(5000) -and $run.Err.Wait(5000)) 'A descendant kept the runner output handles open'
    $output = $run.Out.Result + $run.Err.Result
    Assert ($run.Process.ExitCode -eq $code -and $output.Contains($message) -and
        $output.Contains('PARENT ENV OK') -and (($output -match '(?m)^VERIFY OK\r?$') -eq ($code -eq 0))) $output
    $output
}
function Check-Environment($name, $phases, [bool]$removed = $true) {
    $build = Record $name 'build'
    foreach ($phase in $phases) {
        $record = Record $name $phase
        Assert ($record.temp -eq $build.temp -and $record.tmp -eq $build.temp -and
            $record.port -eq $build.port -and [int]$record.port -gt 0 -and [int]$record.port -ne 4173 -and
            (Split-Path -Parent $record.temp) -eq $root -and
            (Split-Path -Leaf $record.temp) -cmatch '^\.web-verify-[a-f0-9]{32}$') "Bad environment for $name/$phase"
    }
    Assert ((Test-Path -LiteralPath $build.temp) -ne $removed) "Unexpected cleanup status for $name"
    $build
}

try {
    $null = New-Item -ItemType Directory -Path $root
    foreach ($dir in @('node_modules/@playwright/test', 'node_modules/vite', 'tests', 'parent-temp', 'parent-tmp')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $root $dir) -Force
    }
    foreach ($file in @('verify.ps1', 'playwright.config.ts')) {
        Copy-Item -LiteralPath (Join-Path $template $file) -Destination $root
    }
    Put 'tests/[group].spec.ts' ''
    Put 'npm.cmd' "@echo off`r`nnode fixture.cjs build %*`r`nexit /b %errorlevel%`r`n"
    Put 'node_modules/@playwright/test/package.json' '{"bin":{"playwright":"cli.cjs"}}'
    Put 'node_modules/@playwright/test/cli.cjs' "require('../../../fixture.cjs');"
    Put 'node_modules/vite/package.json' '{"type":"module","exports":"./preview.js"}'
    Put 'node_modules/vite/preview.js' @"
import http from 'node:http';
export async function preview({ preview: {port, host, strictPort} }) {
  if (!strictPort) throw Error('strictPort missing');
  const httpServer = http.createServer((_, res) => res.end('owned'));
  await new Promise((resolve, reject) => httpServer.once('error', reject).listen(port, host, resolve));
  return {httpServer};
}
"@
    Put 'fixture.cjs' @"
const fs = require('node:fs');
const http = require('node:http');
const {spawn} = require('node:child_process');
const {TEMP: temp, TMP: tmp, PW_PORT: port, FIXTURE_CASE: name, PW_VERIFY_RUN: run} = process.env;
const argv = process.argv.slice(2);
const phase = argv[0] === 'build' ? 'build' : argv.includes('--list') ? 'list' : 'test';
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const write = (file, value) => {
  fs.writeFileSync(file + '.tmp', JSON.stringify(value));
  fs.renameSync(file + '.tmp', file);
};
async function wait(file) {
  for (let i = 0; i < 400 && !fs.existsSync(file); i++) await sleep(50);
  if (!fs.existsSync(file)) throw Error('Timed out waiting for ' + file);
}
async function main() {
  if (argv[0] === 'external') {
    const respond = (_, res) => {
      res.setHeader('Content-Type', 'text/plain');
      res.end('external');
    };
    const service = http.createServer(respond);
    service.once('error', e => {
      if (e.code !== 'EADDRINUSE') throw e;
      service.listen(0, '127.0.0.1');
    });
    service.once('listening', () => write('external.json', service.address().port));
    service.listen(4173, '127.0.0.1');
    await wait('race-test.json');
    const {port} = JSON.parse(fs.readFileSync('race-test.json'));
    http.createServer(respond).listen(Number(port), '127.0.0.1', () => write('race-bound.json', Number(port)));
    return;
  }
  write(name + '-' + phase + '.json', {temp, tmp, port, argv});
  if (phase === 'build') {
    if (argv.join(' ') !== 'build run build') throw Error('Expected npm run build');
    if (name.startsWith('parallel-')) await wait((name.endsWith('a') ? 'parallel-b' : 'parallel-a') + '-build.json');
    if (name === 'build-fail') process.exitCode = 23;
  } else if (phase === 'list') {
    const tests = name === 'zero' ? [] : [{projectName: 'fixture'}];
    write(process.env.PLAYWRIGHT_JSON_OUTPUT_FILE, {suites: [{suites: [{specs: [{tests}]}]}]});
  } else {
    const helper = './' + run + '/run.cjs';
    if (name === 'race') {
      await wait('race-bound.json');
      // Model a successful URL probe against the wrong server before Vite binds.
      if (await (await fetch('http://127.0.0.1:' + port)).text() !== 'external') throw Error('Race fixture broken');
      const preview = spawn(process.execPath, [helper, 'preview', port], {stdio: 'ignore'});
      const code = await new Promise(resolve => preview.once('exit', resolve));
      if (code !== 1) throw Error('Expected strict preview bind failure');
    } else {
      // Intentionally leave a real listening preview behind after the CLI exits.
      const preview = spawn(process.execPath, [helper, 'preview', port], {stdio: 'ignore'});
      preview.unref();
      await wait(temp + '/preview.pid');
      write(name + '-preview.json', preview.pid);
    }
    await require(helper)();
    if (name === 'lock') await wait('lock-release');
    if (name === 'test-fail') process.exitCode = 29;
  }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
"@

    $info = [Diagnostics.ProcessStartInfo]::new($node, 'fixture.cjs external')
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $external = [Diagnostics.Process]::Start($info)
    Wait-File (Join-Path $root 'external.json')
    $externalPort = Get-Content -LiteralPath (Join-Path $root 'external.json') -Raw

    $a = Start-Run 'parallel-a'
    $b = Start-Run 'parallel-b'
    $null = Done $a 0 'test exit: 0'
    $null = Done $b 0 'test exit: 0'
    $first = Check-Environment 'parallel-a' @('build', 'list', 'test')
    $second = Check-Environment 'parallel-b' @('build', 'list', 'test')
    Assert ($first.port -ne $second.port -and $first.temp -ne $second.temp) 'Concurrent resources collided'
    Write-Output 'PASS occupied 4173, concurrent ports and TEMP/TMP, and unchanged parent environment'

    foreach ($name in @('parallel-a', 'parallel-b')) {
        foreach ($phase in @('list', 'test')) {
            $argsSeen = (Record $name $phase).argv
            $filter = $argsSeen[-1]
            Assert ($argsSeen -ccontains 'a title (one|two)' -and $argsSeen[-2] -eq '--' -and
                (Join-Path $root 'tests/[group].spec.ts') -match $filter -and
                (Join-Path $root 'tests/group.spec.ts') -notmatch $filter) "Selection lost in $phase"
        }
        $ownedPid = Get-Content -LiteralPath (Join-Path $root "$name-preview.json") -Raw
        Assert (!(Get-Process -Id $ownedPid -ErrorAction SilentlyContinue)) 'Owned preview survived successful cleanup'
    }
    Write-Output 'PASS selection forwarded to both phases and owned preview descendants stopped'

    $null = Done (Start-Run 'build-fail') 23 'build exit: 23'
    $null = Check-Environment 'build-fail' @('build')
    Assert (!(Test-Path -LiteralPath (Join-Path $root 'build-fail-list.json'))) 'Discovery ran after failed build'
    $null = Done (Start-Run 'zero') 1 'Playwright discovered zero tests'
    $null = Check-Environment 'zero' @('build', 'list')
    Assert (!(Test-Path -LiteralPath (Join-Path $root 'zero-test.json'))) 'Test ran after zero discovery'
    $null = Done (Start-Run 'test-fail') 29 'test exit: 29'
    $null = Check-Environment 'test-fail' @('build', 'list', 'test')
    $null = Done (Start-Run 'race') 1 'Owned Vite preview never became ready'
    $null = Check-Environment 'race' @('build', 'list', 'test')
    Write-Output 'PASS build failure, zero discovery, test failure, and port handoff race fail closed'

    $running = Start-Run 'lock'
    Wait-File (Join-Path $root 'lock-preview.json')
    $lockedDir = (Record 'lock' 'test').temp
    $lock = [IO.File]::Open((Join-Path $lockedDir 'in-use.txt'), 'CreateNew', 'ReadWrite', 'None')
    Put 'lock-release' ''
    $output = Done $running 1 "cannot remove '$lockedDir': "
    $null = Check-Environment 'lock' @('build', 'list', 'test') $false
    Assert ($output -match 'test exit: 0') 'Expected a passing test followed by cleanup failure'
    $ownedPid = Get-Content -LiteralPath (Join-Path $root 'lock-preview.json') -Raw
    Assert (!(Get-Process -Id $ownedPid -ErrorAction SilentlyContinue)) 'Owned preview survived failed directory cleanup'
    Assert (!$external.HasExited -and
        (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$externalPort" -TimeoutSec 5).Content -eq 'external') 'External service was stopped'
    $racePort = (Record 'race' 'test').port
    Assert ((Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$racePort" -TimeoutSec 5).Content -eq 'external') 'Racing external service was stopped'
    Write-Output 'PASS locked temp fails with diagnostics; owned preview stopped; external PID and HTTP service survived'
    Write-Output 'VERIFY_PASS'
} finally {
    if ($lock) { $lock.Dispose() }
    foreach ($run in $runs) {
        if (!$run.Process.HasExited) { $run.Process.Kill(); $run.Process.WaitForExit() }
        $run.Process.Dispose()
    }
    if ($external) {
        if (!$external.HasExited) { $external.Kill(); $external.WaitForExit() }
        $external.Dispose()
    }
    if (Test-Path -LiteralPath $root) {
        $target = (Resolve-Path -LiteralPath $root).ProviderPath
        Assert ($target -eq $root -and (Split-Path -Parent $target) -eq $base -and
            !((Get-Item -LiteralPath $target).Attributes -band [IO.FileAttributes]::ReparsePoint)) 'Unexpected fixture cleanup target'
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
