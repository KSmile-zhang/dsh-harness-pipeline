import { defineConfig } from '@playwright/test';

const port = Number(process.env.PW_PORT ?? '4173');
if (!Number.isInteger(port) || port < 1 || port > 65535)
  throw new Error('PW_PORT must be an integer TCP port');

const run = process.env.PW_VERIFY_RUN;
if (!run || !/^\.web-verify-[a-f0-9]{32}$/.test(run))
  throw new Error('Run this template through verify.ps1');

const url = `http://127.0.0.1:${port}`;
export default defineConfig({
  testDir: './tests',
  testMatch: '**/*.spec.ts',
  use: { baseURL: url },
  globalSetup: `./${run}/run.cjs`,
  webServer: {
    command: `node ./${run}/run.cjs preview ${port}`,
    url,
    reuseExistingServer: false,
  },
});
