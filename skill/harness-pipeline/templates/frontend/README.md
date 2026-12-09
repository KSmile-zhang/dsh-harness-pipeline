# Isolated Web Verification

For Windows PowerShell 5.1 or PowerShell 7 on Windows. The destination must
already have Node.js, npm, Vite, `@playwright/test`, the required Playwright
browser, and an `npm run build` script that produces a Vite previewable build.
The runner does not install anything. Use a separate project copy or worktree
for each worker if builds or tests write to the same output paths.

From the harness worktree, copy the two files to a Vite project or lab copy
without an existing Playwright config, then run from that project:

```powershell
$project = 'C:\lab\my-vite-project'
Copy-Item -LiteralPath .\skill\harness-pipeline\templates\frontend\playwright.config.ts, .\skill\harness-pipeline\templates\frontend\verify.ps1 -Destination $project
Set-Location -LiteralPath $project
.\verify.ps1
.\verify.ps1 -Spec 'tests\checkout.spec.ts'
.\verify.ps1 -PlaywrightArgs @('-g', 'checkout.*empty cart', '--workers=1')
.\verify.ps1 -Spec 'tests\checkout.spec.ts' -PlaywrightArgs @('-g', 'empty cart')
```

`-ProjectRoot` can point to a different copy with the same config. If invoking
from another shell, use `powershell.exe -NoProfile -File .\verify.ps1` for the
default run. Use a PowerShell call (as above) for array arguments.

Playwright discovers `tests/**/*.spec.ts`; keep `test(...)` entry points in
those files. Import shared helpers and fixtures from ordinary `.ts` modules;
they are not independent discovery targets. `-Spec` selects one existing
project-relative spec path; `-g` matches a test's full title by regex, not a
file path. When combined, both filters apply to discovery and execution.
Accepted extra options are `-g`/`--grep`, `--grep-invert`, `--project`,
`-j`/`--workers`, `--retries`, `--repeat-each`, `--timeout`,
`--global-timeout`, `--shard`, `--headed` and `--forbid-only`. Options that
could replace the config, discovery reporter, or run mode are not forwarded.

The config defaults to port 4173 when `PW_PORT` is absent, but the runner is
the supported entry point: it supplies a free loopback port and the per-run
preview ownership check. The same port drives `baseURL`, the Vite preview
command and the Playwright health URL. The runner does not reuse servers or
allow Vite to fall back to another port. If a third party wins the bind race,
rerun rather than stopping that service.

Only build, discovery, test, and their descendants receive the run-specific
`TEMP`/`TMP`. The Windows job waits for owned processes before deleting that
directory. A `VERIFY OK` requires a successful build, a nonempty JSON discovery
report, successful tests, and successful cleanup. If cleanup reports a locked
path, release the lock outside the runner before removing the reported path.

## Screenshot Inventory

Store screenshots outside `.web-verify-*` and list each one in the acceptance
report. Include a relative image path, viewport in CSS pixels, and exact route
and page state. For example:

| Screenshot path | Viewport | Route and page state |
| --- | --- | --- |
| `artifacts/checkout-empty.png` | 390 x 844 | `/checkout`, empty cart after initial load |

## Limits

Use this with a trusted project and tests. It is not a browser sandbox and
does not isolate `dist`, `test-results`, browser installs, npm caches, or
paths chosen by the project. The host must allow Windows Job Object assignment
and the built-in PowerShell `Add-Type`. A forced host termination can leave
the temporary directory behind. The harness fixture needs Node.js, but no
installed Playwright package, Vite package, or browser.
