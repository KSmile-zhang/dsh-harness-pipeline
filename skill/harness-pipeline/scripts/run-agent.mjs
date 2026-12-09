#!/usr/bin/env node
/**
 * run-agent.mjs — 把 codex / claude 的 JSON 事件流渲染成人类可读的实时进度。
 *
 * 用法：
 *   node run-agent.mjs --agent codex  --cwd <dir> --prompt-file <TASK.md> --log <run.log> [--model gpt-6.2-astra]
 *   node run-agent.mjs --agent claude --cwd <dir> --prompt-file <REVIEW.md> --log <run.log> [--model claude-sonnet-5-5] [--perm dontAsk]
 *
 * 设计目标：让人（和父 agent）能看见"它在干什么"，而不是只拿到最终答案。
 * 每一行同时写到 stdout 和日志文件，因此作为 DSH 后台 job 运行时，
 * Jobs 面板里就是一条实时流水。
 */

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawn, spawnSync } from 'node:child_process';
import { visionInput } from './vision-input.mjs';

function parseArgs(argv) {
  const out = { agent: 'codex', perm: '', model: '', cwd: process.cwd() };
  for (let i = 2; i < argv.length; i += 2) {
    const k = argv[i].replace(/^--/, '');
    out[k] = argv[i + 1];
  }
  return out;
}

const args = parseArgs(process.argv);
const usesClaudeCli = ['claude', 'minimax'].includes(args.agent);
if (!args['prompt-file'] || !args.log) {
  console.error('usage: run-agent.mjs --agent codex|claude|minimax --cwd DIR --prompt-file FILE --log FILE [--model M] [--perm P]');
  process.exit(2);
}

const promptFile = path.resolve(args['prompt-file']);
const logPath = path.resolve(args.log);
const cwd = path.resolve(args.cwd);
const prompt = fs.readFileSync(promptFile, 'utf8');
fs.mkdirSync(path.dirname(logPath), { recursive: true });
fs.writeFileSync(logPath, '');

const started = Date.now();
const runBase = path.basename(logPath).replace(/\.log$/i, '');
const runsDir = path.dirname(logPath);
let logLines = 0;
const stamp = (date) => date.toTimeString().slice(0, 8);
const emit = (line, withDate = false) => {
  const now = new Date();
  const day = withDate ? now.toLocaleDateString('sv-SE') + ' ' : '';
  const text = `[${day}${stamp(now)}] ${line}`;
  process.stdout.write(text + '\n');
  fs.appendFileSync(logPath, text + '\n');
  logLines += text.split('\n').length;
};
const clip = (s, n = 220) => {
  const one = String(s ?? '').replace(/\s+/g, ' ').trim();
  return one.length > n ? one.slice(0, n) + ' …' : one;
};
const seenWarn = new Set();
const emitOnce = (key, line) => {
  if (seenWarn.has(key)) return;
  seenWarn.add(key);
  emit(line);
};

/**
 * 权限档位统一成三档，再映射到各自的开关：
 *   read-only  只读（评审用）
 *   workspace  只能改工作目录（默认）
 *   full       完全权限（不沙箱、不审批）
 * 也接受各家原生取值（dontAsk / acceptEdits / bypassPermissions / danger-full-access…）以便手工调用。
 */
function permissionFlags() {
  const raw = String(args.perm || '').trim();
  const native = raw !== '' && !['read-only', 'readonly', 'workspace', 'full'].includes(raw);
  if (native) return usesClaudeCli ? ['--permission-mode', raw] : ['-s', raw];
  const tier = raw === 'read-only' || raw === 'readonly' ? 'read-only' : raw === 'full' ? 'full' : 'workspace';
  if (usesClaudeCli) {
    return ['--permission-mode', tier === 'read-only' ? 'dontAsk' : tier === 'full' ? 'bypassPermissions' : 'acceptEdits'];
  }
  return ['-s', tier === 'read-only' ? 'read-only' : tier === 'full' ? 'danger-full-access' : 'workspace-write'];
}

function buildCommand() {
  if (usesClaudeCli) {
    const a = ['claude', '-p', '--output-format', 'stream-json', '--verbose'];
    if (imageInput !== null) a.push('--input-format', 'stream-json');
    // 续跑：在同一会话上继续，省掉重新读文件的那几轮
    if (args.resume) a.push('--resume', args.resume);
    // MiniMax selects the exact model via ANTHROPIC_MODEL, outside the shell command.
    if (args.model && args.agent === 'claude') a.push('--model', args.model);
    a.push(...permissionFlags());
    return a.join(' ');
  }
  if (args.resume) {
    // codex exec resume 不支持 -C/-s：目录与沙箱沿用原会话，只能改模型/权限旁路
    const a = ['codex', 'exec', 'resume', args.resume, '--json', '--skip-git-repo-check'];
    if (args.model) a.push('-m', args.model);
    if (String(args.perm || '') === 'full') a.push('--dangerously-bypass-approvals-and-sandbox');
    a.push('-');
    return a.join(' ');
  }
  const a = ['codex', 'exec', '--json', '--skip-git-repo-check', '-C', cwd];
  if (args.model) a.push('-m', args.model);
  a.push(...permissionFlags());
  return a.join(' ');
}

emit(`▶ 启动 ${args.agent} | perm=${args.perm || "workspace"} | cwd=${cwd} | prompt=${path.basename(promptFile)} (${prompt.length} 字符)`, true);
if (args.note) emit(`🎯 ${args.note}`);

let imageInput;
try {
  imageInput = visionInput(prompt, path.dirname(promptFile), args.agent, args.resume);
} catch (error) {
  emit(`DSH_VISION_IMAGE: ${error.message}`);
  process.exit(2);
}
const command = buildCommand();

/**
 * Claude 的 API 配置以 ~/.claude/settings.json 的 env 块为准。
 * DSH 宿主进程可能带着过期的 ANTHROPIC_BASE_URL / 旧 token，子进程继承后会覆盖 CLI 自己的配置，
 * 所以这里把 settings.json 的 env 显式合进来（settings 优先）。
 */
function childEnv() {
  const env = { ...process.env, NO_COLOR: '1', FORCE_COLOR: '0' };
  if (!usesClaudeCli) return env;
  try {
    const p = path.join(os.homedir(), '.claude', 'settings.json');
    const cfg = JSON.parse(fs.readFileSync(p, 'utf8'));
    for (const [k, v] of Object.entries(cfg.env || {})) {
      if (typeof v === 'string' && v) env[k] = v;
    }
  } catch (e) {
    emit(`⚠️ 读 ~/.claude/settings.json 失败（沿用宿主环境）：${e.message}`);
  }
  if (args.agent === 'minimax') {
    const file = path.join(process.env.USERPROFILE || os.homedir(), '.dsh', 'secrets', 'minimax.json');
    let config;
    try {
      config = JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
    } catch { /* Report only the path, never the contents of a secrets file. */ }
    if (!config || typeof config.apiKey !== 'string' || !config.apiKey.trim() ||
        typeof config.baseUrl !== 'string' || !config.baseUrl.trim()) {
      console.error(`MINIMAX_CONFIG_MISSING ${file}`);
      process.exit(2);
    }
    // 前端任务写死 MiniMax-M4：其他 MiniMax 模型实测效果不行，一律拒绝。
    // 模型只由 --model 决定（缺省 auto），不再读取 minimax.json 的 model 字段，避免旧配置把非 M4 带进来。
    const model = (args.model || 'auto').trim();
    if (/^(auto|flash|m3(?:\.1|-1)?|m4|minimax-m4)$/i.test(model)) args.model = 'MiniMax-M4';
    else if (/minimax/i.test(model)) {
      console.error(`MINIMAX_MODEL_NOT_ALLOWED ${model}（前端任务只允许 MiniMax-M4）`);
      process.exit(2);
    } else {
      console.error('可用模型：auto, flash, m3, m4, MiniMax-M4');
      process.exit(2);
    }
    Object.assign(env, {
      ANTHROPIC_BASE_URL: config.baseUrl,
      ANTHROPIC_AUTH_TOKEN: config.apiKey,
      ANTHROPIC_API_KEY: config.apiKey,
      ANTHROPIC_MODEL: args.model,
      ANTHROPIC_DEFAULT_SONNET_MODEL: args.model,
      ANTHROPIC_DEFAULT_OPUS_MODEL: args.model,
      ANTHROPIC_DEFAULT_HAIKU_MODEL: config.smallModel || args.model,
      ANTHROPIC_SMALL_FAST_MODEL: config.smallModel || args.model,
      API_TIMEOUT_MS: '3000000',
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1',
    });
  }
  return env;
}

const child = spawn(command, {
  cwd,
  shell: true,
  windowsHide: true,
  stdio: ['pipe', 'pipe', 'pipe'],
  env: childEnv(),
});
child.stdin.end(imageInput ?? prompt);

function writeAborted() {
  fs.writeFileSync(path.join(runsDir, `${runBase}.aborted.md`),
    `aborted: ${runBase}\n终止时间：${new Date().toISOString()}\n已产出的日志行数：${logLines}\n`);
}

for (const [signal, exitCode] of [['SIGINT', 130], ['SIGTERM', 143]]) {
  process.once(signal, () => {
    if (process.platform === 'win32' && child.pid) {
      spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { windowsHide: true });
    } else {
      child.kill(signal);
    }
    writeAborted();
    process.exit(exitCode);
  });
}

let buf = '';
let stderrTail = '';
let resultSeen = null;
/** Codex 没有单一 result 字段，取最后一条 agent_message 作为最终答复 */
const lastCodexAnswers = [];
/** Claude 的 result 缺失时，用助手正文兜底 */
const assistantTexts = [];

function renderCodex(ev) {
  switch (ev.type) {
    case 'thread.started':
      emit(`🧵 Codex 会话 ${ev.thread_id} 已建立`);
      break;
    case 'turn.started':
      emit('▶ Codex 轮次开始');
      break;
    case 'item.completed': {
      const it = ev.item || {};
      switch (it.type) {
        case 'agent_message': emit(`💬 Codex: ${clip(it.text, 400)}`); if (it.text) lastCodexAnswers.push(it.text); break;
        case 'reasoning': emit(`🧠 思考: ${clip(it.text, 160)}`); break;
        case 'command_execution':
          emit(`🖥️  $ ${clip(it.command, 160)}${it.exit_code != null ? `  → exit ${it.exit_code}` : ''}`);
          break;
        case 'file_change': {
          const files = (it.changes || []).map((c) => `${c.kind || 'edit'} ${c.path}`).join(', ');
          emit(`✏️  改文件: ${clip(files || it.path || '', 160)}`);
          break;
        }
        case 'mcp_tool_call': emit(`🔌 MCP: ${clip(it.tool || it.name, 120)}`); break;
        case 'error': emitOnce(clip(it.message, 120), `⚠️  ${clip(it.message, 200)}`); break;
        default: emit(`· ${it.type || 'item'}: ${clip(JSON.stringify(it), 160)}`);
      }
      break;
    }
    case 'turn.completed': {
      const u = ev.usage || {};
      emit(`✅ Codex 完成 | in=${u.input_tokens ?? '?'} out=${u.output_tokens ?? '?'} cached=${u.cached_input_tokens ?? '?'}`);
      break;
    }
    default:
      if (ev.type) emit(`· ${ev.type}`);
  }
}

function renderClaude(ev) {
  if (ev.type === 'system' && ev.subtype === 'init') {
    emit(`🧵 Claude Code 会话 ${ev.session_id} | model=${ev.model} | perm=${ev.permissionMode}`);
    return;
  }
  if (ev.type === 'assistant') {
    for (const block of ev.message?.content || []) {
      if (block.type === 'text' && block.text?.trim()) { emit(`💬 Claude: ${clip(block.text, 400)}`); assistantTexts.push(block.text); }
      else if (block.type === 'thinking') emit(`🧠 思考: ${clip(block.thinking, 160)}`);
      else if (block.type === 'tool_use') {
        const input = block.input || {};
        const brief = input.command || input.file_path || input.pattern || input.path || JSON.stringify(input);
        emit(`🖥️  ${block.name}: ${clip(brief, 160)}`);
      }
    }
    return;
  }
  if (ev.type === 'user') {
    for (const block of ev.message?.content || []) {
      if (block.type === 'tool_result') {
        const err = block.is_error ? '❌' : '↳';
        const body = typeof block.content === 'string'
          ? block.content
          : (block.content || []).map((c) => c.text || '').join(' ');
        emit(`   ${err} 结果: ${clip(body, 140)}`);
      }
    }
    return;
  }
  if (ev.type === 'result') {
    emit(`✅ Claude 完成 | ${ev.subtype} | ${ev.num_turns} turns | $${ev.total_cost_usd ?? '?'} | ${Math.round((ev.duration_ms || 0) / 1000)}s`);
    resultSeen = ev;
    return;
  }
  if (ev.type) emit(`· ${ev.type}`);
}

const handler = usesClaudeCli ? renderClaude : renderCodex;

child.stdout.setEncoding('utf8');
child.stdout.on('data', (chunk) => {
  buf += chunk;
  let i;
  while ((i = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, i).trim();
    buf = buf.slice(i + 1);
    if (!line) continue;
    try {
      handler(JSON.parse(line));
    } catch {
      emit(`ℹ️  ${clip(line, 160)}`);
    }
  }
});

child.stderr.setEncoding('utf8');
child.stderr.on('data', (chunk) => {
  stderrTail = (stderrTail + chunk).slice(-2000);
});

child.on('close', (code) => {
  if (buf.trim()) {
    try { handler(JSON.parse(buf.trim())) } catch { emit(`ℹ️  ${clip(buf, 160)}`) }
  }
  const secs = Math.round((Date.now() - started) / 1000);
  if (code === null) {
    writeAborted();
    process.exit(1);
  }
  // 完整答复：Claude 用 result 字段，缺失时回退到助手正文；Codex 用最后一条 agent_message
  const answer = typeof resultSeen?.result === 'string' && resultSeen.result.trim()
    ? resultSeen.result
    : (assistantTexts.length > 0 ? assistantTexts.join('\n\n') : ([...lastCodexAnswers].pop() ?? ''));
  const stderrBody = stderrTail || '(空)';
  emit(`■ ${args.agent} 退出码=${code} 用时=${secs}s${answer ? ` | 结论: ${clip(answer, 200)}` : ''}`);
  if (code !== 0) {
    const block = `🔻 stderr（前 2000 字符）:\n${stderrBody}\n\n`;
    fs.appendFileSync(logPath, block);
    process.stdout.write(block);
  }
  const failure = code !== 0 ? `🔻 stderr（前 2000 字符）:\n${stderrBody}\n\n` : '';
  const header = `<!-- run: ${runBase} · agent: ${args.agent} · model: ${args.model || 'native'} · finished: ${new Date().toISOString()} -->\n`;
  fs.writeFileSync(path.join(runsDir, `${runBase}.final.md`), header + answer.trim() + '\n' + failure);
  try {
    if (String(answer).trim()) {
      // 2) 固定名字的最新一份：父 agent 不需要知道 run id 就能读
      fs.writeFileSync(
        path.join(runsDir, `${args.agent}-final.md`),
        `<!-- latest ${args.agent} answer · run: ${runBase} · ${new Date().toISOString()} -->\n\n` + String(answer).trim() + '\n',
        'utf8',
      );
      // 兼容旧路径（"据此返工"读的是 .result.md）
      fs.writeFileSync(path.join(runsDir, `${runBase}.result.md`), String(answer).trim() + '\n', 'utf8');
    }
  } catch {
    // 侧车文件写失败不影响主流程
  }
  process.exitCode = code;
});
