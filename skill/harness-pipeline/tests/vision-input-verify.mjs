import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

if (process.argv[2] === '--fake') {
  fs.writeFileSync('capture.json', JSON.stringify({ args: process.argv.slice(3), stdin: fs.readFileSync(0, 'utf8') }));
  console.log(JSON.stringify({ type: 'result', subtype: 'success', result: 'offline result' }));
  process.exit(0);
}

const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'vision-input-'));
const lab = path.join(temp, 'lab');
const cwd = path.join(temp, 'project');
const win = process.platform === 'win32';
const runner = fileURLToPath(new URL('../scripts/run-agent.mjs', import.meta.url));
const self = fileURLToPath(import.meta.url);
const capture = path.join(cwd, 'capture.json');
function run(text, agent = 'claude', extra = [], error) {
  const prompt = path.join(lab, 'TASK.md');
  fs.writeFileSync(prompt, text);
  fs.rmSync(capture, { force: true });
  const result = spawnSync(process.execPath, [runner, '--cwd', cwd, '--prompt-file', prompt, '--agent', agent,
    '--log', path.join(temp, 'run.log'), ...extra], { cwd: temp, encoding: 'utf8', timeout: 10000,
    env: { PATH: cwd, HOME: temp, USERPROFILE: temp, SystemRoot: process.env.SystemRoot, ComSpec: process.env.ComSpec } });
  assert.ifError(result.error);
  if (error) {
    assert.equal(result.status, 2, result.stdout + result.stderr);
    assert.match(result.stdout, error);
    assert.equal(fs.existsSync(capture), false);
    return;
  }
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.equal(fs.readFileSync(path.join(temp, 'run.result.md'), 'utf8'), 'offline result\n');
  return JSON.parse(fs.readFileSync(capture));
}

try {
  fs.mkdirSync(path.join(lab, 'shots'), { recursive: true });
  fs.mkdirSync(cwd);
  fs.writeFileSync(path.join(cwd, win ? 'claude.cmd' : 'claude'), win
    ? `@"${process.execPath}" "${self}" --fake %*\r\n` : `#!/bin/sh\nexec "${process.execPath}" "${self}" --fake "$@"\n`, { mode: 0o755 });
  const plain = '\uFEFFtask\r\ninline DSH_VISION_IMAGE: absent.png\r\n';
  const baseline = ['-p', '--output-format', 'stream-json', '--verbose'];
  assert.deepEqual(run(plain), { stdin: plain, args: [...baseline, '--permission-mode', 'acceptEdits'] });
  const fixtures = [ ['shots/a b.PNG', 'png', '89504e470d0a1a0a01'], ['shots/two.jpg', 'jpeg', 'ffd8ff02'],
    ['shots/three.webp', 'webp', '52494646000000005745425003'], ['shots/four.gif', 'gif', '47494638396104'] ];
  for (const [name, , hex] of fixtures) fs.writeFileSync(path.join(lab, name), Buffer.from(hex, 'hex'));
  for (const count of [1, fixtures.length]) {
    const files = fixtures.slice(0, count);
    const text = ['inspect', ...files.map(([name]) => `DSH_VISION_IMAGE: ${name}`)].join('\r\n');
    const resume = count === 1 ? [] : ['--resume', '7bb41963-6122-4d19-8900-3e6d69071725'];
    const { args, stdin } = run(text, 'claude', resume);
    assert.deepEqual(args, [...baseline, '--input-format', 'stream-json', ...resume, '--permission-mode', 'acceptEdits']);
    const lines = stdin.split('\n');
    assert.equal(lines.pop(), '');
    assert.equal(lines.length, 1);
    const [event] = lines.map(line => JSON.parse(line));
    assert.equal(event.type, 'user');
    assert.equal(event.session_id, resume[1] || '');
    assert.equal(event.message.role, 'user');
    const blocks = event.message.content;
    assert.equal(blocks.length, 1 + count * 2);
    assert.deepEqual(blocks[0], { type: 'text', text });
    files.forEach(([name, mime, hex], i) => {
      const label = blocks[1 + 2 * i];
      assert.deepEqual(label, { type: 'text', text: `The following image is from lab-relative path ${JSON.stringify(name)}:` });
      assert.deepEqual(blocks[2 + 2 * i], { type: 'image', source: { type: 'base64', media_type: `image/${mime}`,
        data: Buffer.from(hex, 'hex').toString('base64') } });
    });
  }
  fs.mkdirSync(path.join(lab, 'dir.png'));
  fs.writeFileSync(path.join(lab, 'bad.png'), 'not an image');
  fs.writeFileSync(path.join(temp, 'outside.png'), fs.readFileSync(path.join(lab, fixtures[0][0])));
  fs.symlinkSync(temp, path.join(lab, 'escape'), win ? 'junction' : 'dir');
  for (const name of ['', 'missing.png', '/absolute.png', 'C:\\abs.png', '../outside.png', 'foo/../two.jpg',
    'dir.png', 'wrong.svg', 'bad.png']) {
    run(`DSH_VISION_IMAGE: shots/two.jpg\nDSH_VISION_IMAGE: ${name}`, 'claude', [], /DSH_VISION_IMAGE:/);
  }
  run('DSH_VISION_IMAGE: shots/../shots/two.jpg', 'claude', [], /DSH_VISION_IMAGE: expected a lab-relative image path/);
  run('DSH_VISION_IMAGE: escape/outside.png', 'claude', [], /DSH_VISION_IMAGE: outside lab:/);
  for (const agent of ['codex', 'minimax']) run('DSH_VISION_IMAGE: shots/two.jpg', agent, [], /unsupported agent/);
  console.log('PASS: plain stdin, lab-relative single/multiple images with separate cwd, JSONL, resume, result, path/type rejection, unsupported agents');
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
