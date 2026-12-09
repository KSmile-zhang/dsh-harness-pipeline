param(
    [string]$ProjectRoot = $PSScriptRoot,
    [string]$Spec,
    [string[]]$PlaywrightArgs = @()
)

$ErrorActionPreference = 'Stop'

function Invoke-Phase($name, [string[]]$arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new($node, "$run/run.cjs $name")
    $info.WorkingDirectory = $project
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.EnvironmentVariables['TEMP'] = $temp
    $info.EnvironmentVariables['TMP'] = $temp
    $info.EnvironmentVariables['PW_PORT'] = "$port"
    $info.EnvironmentVariables['PW_VERIFY_RUN'] = $run
    if ($name -eq 'list') { $info.EnvironmentVariables['PLAYWRIGHT_JSON_OUTPUT_FILE'] = $report }

    $process = [Diagnostics.Process]::Start($info)
    $assigned = $false
    try {
        # The launcher cannot start descendants until it receives stdin.
        $job.Add($process.Handle)
        $assigned = $true
        $data = ConvertTo-Json -InputObject @($arguments) -Compress
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($data))
        $process.StandardInput.WriteLine($encoded)
        $process.StandardInput.Close()
        while (-not $process.WaitForExit(200)) { }
        $process.ExitCode
    } finally {
        if (-not $assigned -and -not $process.HasExited) {
            $process.Kill()
            $process.WaitForExit()
        }
        $process.Dispose()
    }
}

function Test-Discovered($suites) {
    foreach ($suite in $suites) {
        foreach ($item in $suite.specs) { if ($item.tests) { return $true } }
        if (Test-Discovered $suite.suites) { return $true }
    }
    return $false
}

$exitCode = 1
$temp = $job = $listener = $lease = $null
try {
    $project = (Resolve-Path -LiteralPath $ProjectRoot).ProviderPath
    $node = (Get-Command node.exe -CommandType Application).Source
    $null = Get-Command npm.cmd -CommandType Application
    if (-not (Test-Path -LiteralPath (Join-Path $project 'playwright.config.ts') -PathType Leaf)) {
        throw 'Copy the template playwright.config.ts to the project root first.'
    }

    $filters = @()
    for ($i = 0; $i -lt $PlaywrightArgs.Count; $i++) {
        $arg = $PlaywrightArgs[$i]
        if ($arg -cin @('--headed', '--forbid-only')) {
            $filters += $arg
        } elseif ($arg -cmatch '^(?:-g|-j|--(?:grep|grep-invert|project|workers|retries|repeat-each|timeout|global-timeout|shard))(?:=.+)?$') {
            $filters += $arg
            if (!$arg.Contains('=')) {
                if (++$i -ge $PlaywrightArgs.Count -or $PlaywrightArgs[$i].StartsWith('-')) {
                    throw "Missing value for $arg (use --option=value for a value starting with '-')."
                }
                $filters += $PlaywrightArgs[$i]
            }
        } else { throw "Unsupported Playwright argument: $arg. See README.md." }
    }
    $selection = @('test', '--config=playwright.config.ts') + $filters
    $specFilter = @()
    if ($Spec) {
        $specPath = (Resolve-Path -LiteralPath (Join-Path $project $Spec)).ProviderPath
        $prefix = $project.TrimEnd('\') + '\'
        if (!$specPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
            $specPath -notlike '*.spec.ts' -or !(Test-Path -LiteralPath $specPath -PathType Leaf)) {
            throw 'Spec must be an existing project-relative *.spec.ts file.'
        }
        $pattern = (($specPath -split '[\\/]') | ForEach-Object { [regex]::Escape($_) }) -join '[\\/]'
        $specFilter = @('--', "$pattern`$")
    }

    if (-not ('WebVerifyJob' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class WebVerifyJob : SafeHandleZeroOrMinusOneIsInvalid {
    [DllImport("kernel32", SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr attributes, IntPtr name);
    [DllImport("kernel32", SetLastError=true)] static extern bool SetInformationJobObject(WebVerifyJob job, int kind, byte[] data, int size);
    [DllImport("kernel32", SetLastError=true)] static extern bool AssignProcessToJobObject(WebVerifyJob job, IntPtr process);
    [DllImport("kernel32", SetLastError=true)] static extern bool TerminateJobObject(WebVerifyJob job, uint code);
    [DllImport("kernel32", SetLastError=true)] static extern bool QueryInformationJobObject(WebVerifyJob job, int kind, byte[] data, int size, IntPtr returned);
    [DllImport("kernel32", SetLastError=true)] static extern bool CloseHandle(IntPtr handle);

    public WebVerifyJob() : base(true) {
        SetHandle(CreateJobObject(IntPtr.Zero, IntPtr.Zero));
        if (IsInvalid) throw new Win32Exception();
        // JOBOBJECT_EXTENDED_LIMIT_INFORMATION: LimitFlags at byte 16.
        byte[] limits = new byte[IntPtr.Size == 8 ? 144 : 112];
        BitConverter.GetBytes(0x2000).CopyTo(limits, 16); // KILL_ON_JOB_CLOSE
        if (!SetInformationJobObject(this, 9, limits, limits.Length)) {
            var error = new Win32Exception();
            Dispose();
            throw error;
        }
    }
    public void Add(IntPtr process) {
        if (!AssignProcessToJobObject(this, process)) throw new Win32Exception();
    }
    public void StopAndWait() {
        if (!TerminateJobObject(this, 1)) throw new Win32Exception();
        byte[] accounting = new byte[48]; // JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
        for (int i = 0; i < 200; i++) {
            if (!QueryInformationJobObject(this, 1, accounting, accounting.Length, IntPtr.Zero)) throw new Win32Exception();
            if (BitConverter.ToUInt32(accounting, 40) == 0) return; // ActiveProcesses
            Thread.Sleep(50);
        }
        throw new TimeoutException("Owned process tree did not stop within 10 seconds.");
    }
    protected override bool ReleaseHandle() { return CloseHandle(handle); }
}
"@
    }
    $job = [WebVerifyJob]::new()

    # Hold the socket through discovery and the runner-to-runner lease through cleanup.
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.ExclusiveAddressUse = $true
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $lease = [Threading.Mutex]::new($false, "Local\WebVerifyPort-$port")
        try { $reserved = $lease.WaitOne(0) } catch [Threading.AbandonedMutexException] { $reserved = $true }
        if (!$reserved) {
            $listener.Stop()
            $lease.Dispose()
            $lease = $null
        }
    } until ($reserved)

    $run = '.web-verify-' + [guid]::NewGuid().ToString('N')
    $directory = New-Item -ItemType Directory -Path (Join-Path $project $run)
    $temp = $directory.FullName
    $report = Join-Path $temp 'discovery.json'
    [IO.File]::WriteAllText((Join-Path $temp 'run.cjs'), @"
const fs = require('node:fs');
const path = require('node:path');
const ready = path.join(__dirname, 'preview.pid');

// A stranger can answer the URL probe between the first probe and Vite's bind.
module.exports = async () => {
  const until = Date.now() + 5000;
  while (!fs.existsSync(ready) && Date.now() < until)
    await new Promise(resolve => setTimeout(resolve, 50));
  if (!fs.existsSync(ready)) throw new Error('Owned Vite preview never became ready');
  process.kill(Number(fs.readFileSync(ready, 'utf8')), 0);
};

if (require.main === module) {
  const phase = process.argv[2];
  if (phase === 'preview') {
    const port = Number(process.argv[3]);
    import('vite').then(({ preview }) => preview({
      preview: { host: '127.0.0.1', port, strictPort: true, open: false },
    })).then(server => {
      if (server.httpServer.address()?.port !== port) throw new Error('Unexpected preview port');
      fs.writeFileSync(ready, String(process.pid), { flag: 'wx' });
    }).catch(error => { console.error(error); process.exit(1); });
  } else {
    process.stdin.setEncoding('ascii');
    let input = '';
    process.stdin.on('data', chunk => input += chunk);
    process.stdin.on('end', () => {
      if (!input.trim()) return;
      const args = JSON.parse(Buffer.from(input.trim(), 'base64').toString('utf8'));
      const { spawn } = require('node:child_process');
      const options = { stdio: ['ignore', 'inherit', 'inherit'], windowsHide: true };
      const manifest = () => require.resolve('@playwright/test/package.json');
      const child = phase === 'build'
        ? spawn(process.env.ComSpec || 'cmd.exe', ['/d', '/c', 'npm.cmd run build'], options)
        : spawn(process.execPath, [path.resolve(path.dirname(manifest()), require(manifest()).bin.playwright), ...args], options);
      child.on('error', error => { console.error(error); process.exitCode = 1; });
      child.on('exit', code => { process.exitCode = code ?? 1; });
    });
  }
}
"@)

    $exitCode = Invoke-Phase 'build' @()
    Write-Output "build exit: $exitCode"
    if ($exitCode -ne 0) { throw 'npm run build failed' }

    $exitCode = Invoke-Phase 'list' ($selection + @('--list', '--reporter=json') + $specFilter)
    Write-Output "list exit: $exitCode"
    if ($exitCode -ne 0) { throw 'Playwright discovery failed' }
    $discovered = Get-Content -LiteralPath $report -Raw -Encoding UTF8 | ConvertFrom-Json
    if (!(Test-Discovered $discovered.suites)) { throw 'Playwright discovered zero tests' }

    $listener.Stop()
    $exitCode = Invoke-Phase 'test' ($selection + $specFilter)
    Write-Output "test exit: $exitCode"
    if ($exitCode -ne 0) { throw 'Playwright test failed' }
} catch {
    if ($exitCode -eq 0) { $exitCode = 1 }
    Write-Output "VERIFY FAIL: $($_.Exception.Message)"
} finally {
    $stopped = $true
    if ($job) {
        try { $job.StopAndWait() } catch {
            $stopped = $false
            if ($exitCode -eq 0) { $exitCode = 1 }
            Write-Output "VERIFY FAIL: process cleanup before deleting '$temp': $($_.Exception.Message)"
        } finally { $job.Dispose() }
    }
    if ($listener) { $listener.Stop() }
    if ($lease) {
        if ($reserved) { $lease.ReleaseMutex() }
        $lease.Dispose()
    }
    # Environment overrides only exist on child ProcessStartInfo; no parent values to restore.
    if ($temp -and $stopped) {
        try {
            $target = (Resolve-Path -LiteralPath $temp).ProviderPath
            if ($target -ne (Join-Path $project $run) -or
                ((Get-Item -LiteralPath $target -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Cleanup target is not the original project-local directory.'
            }
            Remove-Item -LiteralPath $target -Recurse -Force
        } catch {
            if ($exitCode -eq 0) { $exitCode = 1 }
            Write-Output "VERIFY FAIL: cannot remove '$temp': $($_.Exception.Message)"
        }
    }
}
if ($exitCode -eq 0) { Write-Output 'VERIFY OK' }
exit $exitCode
