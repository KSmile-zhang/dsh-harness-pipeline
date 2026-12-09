import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync, spawn } from 'node:child_process'
import { writeScope, writeConflict, holdsRun } from './write-set.mjs'

export const inject = ['webServer']
export const name = 'harness-board'

const RUNNER = 'C:\\Users\\jason\\.dsh\\skills\\harness-pipeline\\scripts\\run-agent.mjs'
const MAX_RUNS = 120
const TAIL_LINES = 60

const json = (body, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  })

function resolveInside(root, rel) {
  const full = path.resolve(root, rel)
  const rootFull = path.resolve(root)
  if (full !== rootFull && !full.startsWith(rootFull + path.sep)) throw new Error('path escapes lab root')
  return full
}

const normalizeAgent = (agent) => ['claude', 'minimax'].includes(agent) ? agent : 'codex'
const sourceLabels = { codex: 'Codex', claude: 'Claude Code', dsh: 'DSH' }

function logEntry(line, index) {
  const match = line.match(/^\[([^\]]+)\]\s*(.*)$/)
  const text = (match?.[2] ?? line).trim()
  let kind = 'text'
  if (/^❌|turn\.failed|VERIFY_FAIL|^⚠/.test(text)) kind = 'error'
  else if (/^✅|ALL CHECKS PASSED|VERIFY_PASS/.test(text)) kind = 'success'
  else if (/^🧠/.test(text)) kind = 'thought'
  else if (/^(?:\$|🖥|🔌|✏)/.test(text)) kind = 'tool'
  else if (/^↳/.test(text)) kind = 'result'
  else if (/^(?:▶|·|■|🧵|🎯|ℹ)/.test(text)) kind = 'system'
  return { index, time: match?.[1] ?? null, kind, text }
}

function previewOf(entries, title, time) {
  const preview = entries.filter(entry => entry.text).slice(-4)
  if (!preview.length) return [{ kind: 'system', text: title, time }]
  return preview.map(({ kind, text, time }) => ({ kind, text: text.slice(0, 400), time }))
}

/** tool/call 参数摘要：优先提取常见关键字段，去掉 JSON 外壳与双反斜杠转义；摘要无损时不带原始 JSON，有损时把完整 JSON 放到后置行由前端折叠。 */
const TOOL_ARG_KEYS = ['file_path', 'path', 'description', 'command', 'pattern', 'query', 'url', 'name', 'agent']
const readableArg = (value) => String(value ?? '').replace(/\\\\/g, '\\').replace(/\s+/g, ' ').trim()
function summarizeToolArgs(raw) {
  const source = typeof raw === 'string' ? raw : JSON.stringify(raw ?? {})
  const text = readableArg(source)
  let parsed = null
  try { parsed = JSON.parse(source) } catch { return { summary: text.slice(0, 200), raw: '' } }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return { summary: text.slice(0, 200), raw: text.slice(0, 800) }
  const keys = Object.keys(parsed)
  const pickedKeys = TOOL_ARG_KEYS.filter(key => typeof parsed[key] === 'string' && parsed[key].trim()).slice(0, 2)
  const picked = pickedKeys.map(key => readableArg(parsed[key]).slice(0, 140))
  if (picked.length) {
    const truncated = pickedKeys.some(key => readableArg(parsed[key]).length > 140)
    const lossy = pickedKeys.length < keys.length || truncated
    return { summary: picked.join(' · '), raw: lossy ? text.slice(0, 800) : '' }
  }
  // 取不到关键字段：退化成紧凑 key=value 摘要。
  const pairs = Object.entries(parsed)
    .filter(([, value]) => ['string', 'number', 'boolean'].includes(typeof value))
    .slice(0, 4)
    .map(([key, value]) => key + '=' + readableArg(value).slice(0, 60))
  return { summary: pairs.join(' ') || text.slice(0, 200), raw: text.slice(0, 800) }
}

/** turn/end 原因 → 自然中文，避免英文 reason 裸露在中文界面里。 */
const TURN_END_TEXT = {
  completed: '已完成',
  cancelled: '已取消',
  aborted: '已中断',
  error: '执行异常',
  interrupted: '已中断',
}
const turnEndText = (kind) => TURN_END_TEXT[kind] || ('已结束（' + String(kind) + '）')

export function apply(ctx, config) {
  const labRoot = path.resolve(config?.labRoot ?? 'C:\\dsh-lab')
  const statePath = path.join(labRoot, '.board-state.json')
  const codexModels = config?.codexModels ?? ['gpt-6.2-astra']
  const claudeModels = config?.claudeModels ?? ['claude-sonnet-5-5']

  let saved = { codex: codexModels[0], claude: claudeModels[0], perm: 'workspace' }
  let runs = []
  /** id → ChildProcess：用于"终止运行" */
  const children = new Map()

  let persisted = null
  try {
    persisted = JSON.parse(fs.readFileSync(statePath, 'utf8'))
  } catch {
    // 首次运行没有状态文件
  }
  if (persisted?.selected) {
    if (codexModels.includes(persisted.selected.codex)) saved.codex = persisted.selected.codex
    if (claudeModels.includes(persisted.selected.claude)) saved.claude = persisted.selected.claude
    if (['read-only', 'workspace', 'full'].includes(persisted.selected.perm)) saved.perm = persisted.selected.perm
  }
  if (Array.isArray(persisted?.runs)) runs = persisted.runs.filter((r) => r && r.id)

  // A restart loses the child handle, but the saved PID may still own its write set.
  for (const run of runs) {
    if (run.status === 'running') {
      run.status = 'interrupted'
      run.endedAt = run.endedAt ?? run.startedAt
    }
  }

  const keepRun = (run, i) => i >= runs.length - MAX_RUNS || holdsRun(run)
  const persist = () => {
    try {
      fs.mkdirSync(labRoot, { recursive: true })
      // baseline 是内存里的文件快照，绝不能落盘
      const plain = runs.filter(keepRun).map(({ baseline, ...rest }) => rest)
      fs.writeFileSync(statePath, JSON.stringify({ selected: saved, runs: plain }, null, 2), 'utf8')
    } catch (error) {
      ctx.logger?.warn?.('harness-board: 状态写入失败', error)
    }
  }

  const AUTO = 'auto'
  const HIGH_RISK = /安全|鉴权|认证|权限|迁移|数据库|并发|计费|支付|加密|删除|security|auth(?:entication|orization)?|migration|concurren|billing|encrypt/i
  const LIGHT_TASK = /格式化|重命名|注释|文档|拼写|typo|format(?:ting)?|rename|comment|docs?\b/i
  const HEAVY_TASK = /重构|新功能|架构|多文件|refactor|architecture|feature/i

  /**
   * 自动档：按"工单文字 + 目标文件规模 + 轮次"给一个分数，再映射到具体模型。
   * 结果与理由都会随运行记录一起返回，卡片上能看到"为什么选它"。
   */
  const chooseModel = (agent, promptName, text, labDir) => {
    const IMAGE_TASK = /图像|插画|配图|海报|生图|画一张|image|illustration|poster/i
    const table = {
      claude: { 'high+': 'claude-fable-5-1', high: 'claude-opus-5-5', mid: 'claude-sonnet-5-5', low: 'claude-haiku-5-5' },
      codex: { 'high+': 'gpt-6.2-astra', high: 'gpt-6.2-astra', mid: 'gpt-6.2-astra', low: 'gpt-6.2-sol' },
    }
    if (IMAGE_TASK.test(text)) return { model: table[agent].high, reason: '图像任务 → high' }
    let score = 0
    const why = []
    // "不要重构 / 禁止重构" 这类否定句不算"重构任务"
    const body = text.replace(/不(?:要|必|需要|得)?重构|禁止重构|别重构|no refactor/gi, ' ')
    const risks = (body.match(HIGH_RISK) ?? []).length
    if (risks > 0) { score += Math.min(4, risks * 2); why.push(`风险词×${risks}`) }
    if (HEAVY_TASK.test(body)) { score += 2; why.push('重构/新功能') }
    if (LIGHT_TASK.test(body)) { score -= 2; why.push('轻量改动') }
    if (/^task[-_ ]?0?[2-9]/i.test(promptName)) { score -= 1; why.push('返工单，范围应更小') }
    if (text.length > 3000) { score += 1; why.push('工单较长') }
    try {
      const match = text.match(/唯一可改文件[：:]\s*`?([^`\n]+)`?/)
      if (match) {
        const target = match[1].trim()
        const full = path.isAbsolute(target) ? target : path.join(labDir, target)
        const size = fs.statSync(full).size
        if (size > 80 * 1024) { score += 1; why.push(`目标文件 ${Math.round(size / 1024)}KB`) }
      }
    } catch { /* 拿不到文件规模就不加分 */ }

    const tier = score >= 6 ? 'high+' : score >= 4 ? 'high' : score >= 2 ? 'mid' : 'low'
    const model = table[agent]?.[tier] ?? null
    return {
      model,
      reason: `自动: score=${score} → ${tier}${why.length > 0 ? ' · ' + why.join('，') : ''}`,
    }
  }

  /**
   * 快速派单：把一段自然语言任务写成 TASK-0N.md 并立刻起一次运行。
   * 这是给"主模型只做沟通与决策"用的——一句话就能把活交给 Codex。
   */
  const dispatch = (body) => {
    const lab = String(body.lab || listLabs()[0]?.id || '')
    const title = String(body.title || '').trim() || String(body.prompt || lab)
    const text = String(body.text || '').trim()
    if (!lab) return { error: '缺少 lab（请传 -Lab，或先建一个 lab 目录）' }
    if (!text) return { error: '缺少 text（任务正文不能为空）' }
    const labDir = resolveInside(labRoot, lab)
    // 目录不存在就建：以前这里返回错误、脚本却以为是空错误，白排一轮
    try {
      fs.mkdirSync(labDir, { recursive: true })
    } catch (error) {
      return { error: `无法创建 lab 目录 ${labDir}：${String(error?.message ?? error)}` }
    }

    const existing = fs.readdirSync(labDir).filter((file) => /^TASK-(\d+)\.md$/i.test(file))
    const round = existing.reduce((max, file) => Math.max(max, Number(file.match(/(\d+)/)?.[1] ?? 0)), 0) + 1
    const name = `TASK-${String(round).padStart(2, '0')}.md`
    const target = String(body.target || '').trim()
    const verify = String(body.verify || '').trim()
    const permTier = body.perm === 'read-only' || body.perm === 'readonly' ? 'read-only'
      : body.perm === 'full' ? 'full' : 'workspace'
    const review = body.readOnlyInstruction === true || permTier === 'read-only'

    const content = [
      `# ${name.replace(/\.md$/i, '')}：${title}`,
      '',
      '## 目标',
      '',
      text,
      '',
      '## 边界',
      ...(body.secretVars?.length ? [`- 凭证一律从环境变量读取：${body.secretVars.join(', ')}（不要在任何文件里写明文 key）`] : []),
      `- 工作目录：${labDir}`,
      review ? `- 只读评审范围：${target || '与本目标直接相关的文件'}`
        : target ? `- 主要改动文件：${target}` : '- 只改与本目标直接相关的文件',
      '- 不引入新依赖；不改变无关行为；不 git commit',
      // 预置脚本是本流水线最省事的一环：worker 不用碰 Gradle / 环境，直接跑它
      review ? (verify ? `- 父级验收（仅由父级执行）：\`${verify}\`` : '- 无需运行验收命令')
        : verify ? `- 验收脚本（父已预置，禁止修改它本身）：\`${verify}\`` : '- 没有预置验收脚本时，用项目自带的检查命令',
      '',
      '## 验收',
      '1. 按上面的目标逐条交付，每条都能核对',
      ...(review ? [] : [verify
        ? '2. 运行上面那条验收脚本，退出码必须为 0；把它的完整输出贴进 RESULT.md'
        : '2. 编译 / 语法检查通过（按项目实际情况执行）',
      '3. 改动范围可控，不做与目标无关的重构']),
      '',
      '## 交付',
      // 只读档位写不了文件，要求它写 RESULT.md 只会浪费轮次
      review
        ? '直接在最终答复里给出结论（结论 / 依据 / 风险），不要写入或修改任何文件。'
        : '在 RESULT.md 追加一节：改了什么 → 为什么 → 怎么自测（贴验收脚本输出）→ 阻断/可跟进分列 → 遗留风险。',
      '',
    ].join('\n')

    const params = new URLSearchParams({
      agent: normalizeAgent(body.agent),
      lab,
      prompt: name,
      title,
      parentSessionId: String(body.parentSessionId || '').trim(),
    })
    // 容忍短写：传 sonnet-5-5 自动补成 claude-sonnet-5-5，省掉一轮"模型不存在"的空跑
    let requestedModel = body.model ? String(body.model).trim() : ''
    if (requestedModel && requestedModel !== 'auto') {
      const pool = requestedModel.startsWith('gpt-') ? codexModels : claudeModels
      if (!pool.includes(requestedModel)) {
        const prefixed = requestedModel.startsWith('claude-') ? requestedModel : `claude-${requestedModel}`
        if (pool.includes(prefixed)) requestedModel = prefixed
      }
    }
    if (requestedModel) params.set('model', requestedModel)
    // 续跑：沿用上一轮的会话，省掉重新读文件的轮次
    if (body.resumeOf) {
      const source = runs.find((item) => item.id === String(body.resumeOf))
        ?? runs.slice().reverse().find((item) => item.lab === lab && sessionIdOf(item) === body.resumeOf)
      if (!source) return { error: `要续跑的运行不存在：${body.resumeOf}` }
      const sid = sessionIdOf(source)
      if (!sid) return { error: '那一轮没有可续跑的会话 id' }
      params.set('resume', sid)
      if (!body.cwd && source.cwd) params.set('cwd', source.cwd)
    }
    if (body.cwd) params.set('cwd', String(body.cwd))
    params.set('perm', permTier)
    const cwd = path.resolve(params.get('cwd')?.trim() || labDir)
    const scope = { ...writeScope(cwd, body.writeSetDeclared, body.writeSet), readOnlyInstruction: review, perm: permTier }
    const conflict = writeConflict(scope, runs)
    if (conflict) return conflict
    try {
      fs.writeFileSync(path.join(labDir, name), content, 'utf8')
    } catch (error) {
      return { error: `写工单失败：${String(error?.message ?? error)}` }
    }
    return { ...start(params, scope), promptWritten: name }
  }

  const dispatchHandler = async (req, res) => {
    const reply = (status, payload) => {
      res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })
      res.end(JSON.stringify(payload))
    }
    if (req.headers['x-harness-board'] !== '1') return reply(403, { error: 'forbidden' })
    if (req.method !== 'POST') { res.writeHead(405, { allow: 'POST' }); return res.end() }
    let raw = ''
    try {
      const chunks = []
      let bytes = 0
      for await (const chunk of req) {
        bytes += Buffer.byteLength(chunk)
        if (bytes > 256 * 1024) return reply(413, { error: 'body too large' })
        chunks.push(Buffer.from(chunk))
      }
      raw = Buffer.concat(chunks).toString('utf8')
      const result = dispatch(JSON.parse(raw || '{}'))
      reply(result.code === 'WRITE_SET_CONFLICT' ? 409 : result.error ? 400 : 200, result)
    } catch (error) {
      reply(400, { error: String(error?.message ?? error) })
    }
  }

  // ---- MANIFEST：每轮结束落一份"改了哪些文件、基线是哪一版" ----
  const IGNORED_DIRS = new Set(['.git', '.venv', 'venv', 'node_modules', '__pycache__', 'build', '.gradle', 'dist', 'target', '.idea', '.next', 'out', '.pytest_cache', '.mypy_cache'])
  const SNAPSHOT_MAX_FILES = 4000
  const SNAPSHOT_MAX_DEPTH = 6

  const snapshotTree = (root) => {
    const files = new Map()
    let count = 0
    const walk = (dir, depth, prefix) => {
      if (depth > SNAPSHOT_MAX_DEPTH || count >= SNAPSHOT_MAX_FILES) return
      let entries = []
      try { entries = fs.readdirSync(dir, { withFileTypes: true }) } catch { return }
      for (const entry of entries) {
        if (count >= SNAPSHOT_MAX_FILES) return
        const rel = prefix ? `${prefix}/${entry.name}` : entry.name
        if (entry.isDirectory()) {
          if (IGNORED_DIRS.has(entry.name)) continue
          walk(path.join(dir, entry.name), depth + 1, rel)
        } else if (entry.isFile()) {
          try {
            const stat = fs.statSync(path.join(dir, entry.name))
            files.set(rel, `${stat.size}:${Math.round(stat.mtimeMs)}`)
            count += 1
          } catch { /* 读不到就跳过 */ }
        }
      }
    }
    walk(root, 0, '')
    return files
  }

  const gitHeadOf = (dir) => {
    try {
      const head = fs.readFileSync(path.join(dir, '.git', 'HEAD'), 'utf8').trim()
      if (!head.startsWith('ref:')) return head
      const ref = head.slice(4).trim()
      return fs.readFileSync(path.join(dir, '.git', ref), 'utf8').trim()
    } catch {
      return null
    }
  }

  const writeManifest = (run) => {
    const baseline = run.baseline
    if (!baseline || !run.cwd) return
    const after = snapshotTree(run.cwd)
    // 看板自己写在 lab 里的东西（runs/、MANIFEST*）不算"改动"
    const isSelfArtifact = (file) => /^runs\//i.test(file) || /^MANIFEST/i.test(file)
    const added = []
    const modified = []
    const removed = []
    for (const [file, sig] of after) {
      if (isSelfArtifact(file)) continue
      if (!baseline.files.has(file)) added.push(file)
      else if (baseline.files.get(file) !== sig) modified.push(file)
    }
    for (const file of baseline.files.keys()) {
      if (isSelfArtifact(file)) continue
      if (!after.has(file)) removed.push(file)
    }

    const list = (items, limit = 200) => {
      const shown = items.slice(0, limit).map((file) => `- ${file}`)
      if (items.length > limit) shown.push(`- …（共 ${items.length} 项，已截断）`)
      return shown.length > 0 ? shown.join('\n') : '- 无'
    }

    const content = [
      `# MANIFEST · ${run.id}`,
      '',
      `- agent: ${run.agent} · model: ${run.model || 'native'} · perm: ${run.perm || 'workspace'}`,
      `- 工作目录: ${run.cwd}`,
      `- 工单: ${run.prompt}`,
      '- 口径: cwd 全量 start/end 差异，不归因到单个 run（并行时另一条 run 的改动也会出现）',
      `- 基线: ${baseline.at}（git: ${baseline.gitHead ?? '非 git 仓库'}）`,
      `- 结束: ${new Date().toISOString()}`,
      `- 统计: 新增 ${added.length} / 修改 ${modified.length} / 删除 ${removed.length}`,
      '',
      '## 新增',
      list(added),
      '',
      '## 修改',
      list(modified),
      '',
      '## 删除',
      list(removed),
      '',
      '## 说明',
      '- 非 git 目录只能按 文件大小+修改时间 判断：重命名会显示成"删除 + 新增"，内容未变的重写也会算修改。',
      `- 已忽略目录: ${[...IGNORED_DIRS].join(', ')}；最多扫描 ${SNAPSHOT_MAX_FILES} 个文件、${SNAPSHOT_MAX_DEPTH} 层。`,
      '',
    ].join('\n')

    const labDir = resolveInside(labRoot, run.lab)
    try {
      fs.writeFileSync(path.join(labDir, `MANIFEST-${run.id}.md`), content, 'utf8')
      // 固定名字的最新一份：父 agent 不需要 run id 也能读
      fs.writeFileSync(path.join(labDir, 'MANIFEST.md'), content, 'utf8')
    } catch { /* 写不进去不影响运行 */ }
    run.baseline = null
  }

  const listLabs = () => {
    let entries = []
    try {
      entries = fs.readdirSync(labRoot, { withFileTypes: true })
    } catch {
      return []
    }
    return entries
      .filter((e) => e.isDirectory() && !e.name.startsWith('.'))
      .map((e) => {
        const dir = path.join(labRoot, e.name)
        let prompts = []
        try {
          prompts = fs
            .readdirSync(dir)
            .filter((f) => /^(TASK|REVIEW)[A-Za-z0-9._-]*\.md$/i.test(f))
            .sort()
        } catch {
          // 忽略不可读目录
        }
        return { id: e.name, dir, prompts }
      })
      .filter((lab) => lab.prompts.length > 0)
  }

  // 日志读取缓存：按 (size, mtime) 命中，避免每次轮询把整份日志重读一遍
  const logCache = new Map()
  const readLogFile = (file) => {
    try {
      const stat = fs.statSync(file)
      const hit = logCache.get(file)
      if (hit && hit.size === stat.size && hit.mtimeMs === stat.mtimeMs) return hit.text
      const text = fs.readFileSync(file, 'utf8')
      logCache.set(file, { size: stat.size, mtimeMs: stat.mtimeMs, text })
      return text
    } catch {
      return ''
    }
  }

  const readTail = (run, lines = TAIL_LINES) => {
    const text = readLogFile(run.log)
    if (!text) return { tail: [], total: 0 }
    const all = text.split(/\r?\n/).filter(Boolean)
    return { tail: all.slice(-lines), total: all.length }
  }

  const readSummary = (run) => {
    const text = readLogFile(run.log)
    if (!text) return ''
    const done = text.match(/✅[^\n]*/g)
    const exit = text.match(/■[^\n]*/g)
    return [done?.[done.length - 1], exit?.[exit.length - 1]].filter(Boolean).join(' · ').slice(0, 260)
  }

  // TASK-02.md / REVIEW-3.md → TASK / REVIEW：看板按系列聚合轮次
  const seriesOf = (prompt) => String(prompt || '').replace(/\.md$/i, '').replace(/[-_ ]?\d+$/, '') || '任务'

  /** 从日志里取回原生会话 id：Claude Code 可用 `claude --resume <id>`，Codex 用 `codex resume <id>`。 */
  const sessionIdCache = new Map()
  const expandSessionId = (agent, short) => {
    if (!short || short.length >= 20) return short
    if (sessionIdCache.has(short)) return sessionIdCache.get(short)
    let found = short
    try {
      if (agent === 'claude') {
        // ~/.claude/projects/<project>/<uuid>.jsonl
        const root = path.join(os.homedir(), '.claude', 'projects')
        for (const project of fs.readdirSync(root)) {
          for (const file of fs.readdirSync(path.join(root, project))) {
            if (file.startsWith(short) && file.endsWith('.jsonl')) {
              found = file.replace(/\.jsonl$/i, '')
              break
            }
          }
          if (found !== short) break
        }
      } else {
        // ~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<uuid>.jsonl
        const root = path.join(os.homedir(), '.codex', 'sessions')
        const walk = (dir, depth) => {
          if (depth > 4) return null
          let entries = []
          try { entries = fs.readdirSync(dir, { withFileTypes: true }) } catch { return null }
          for (const entry of entries) {
            const full = path.join(dir, entry.name)
            if (entry.isDirectory()) {
              const hit = walk(full, depth + 1)
              if (hit) return hit
            } else if (entry.name.includes(short) && entry.name.endsWith('.jsonl')) {
              const match = entry.name.match(/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/i)
              if (match) return match[1]
            }
          }
          return null
        }
        const hit = walk(root, 0)
        if (hit) found = hit
      }
    } catch { /* 找不到就用短 id */ }
    sessionIdCache.set(short, found)
    return found
  }

  const sessionIdOf = (run) => {
    const text = readLogFile(run.log)
    const match = text.match(/🧵 (?:Claude Code|Codex) 会话 ([0-9a-zA-Z-]{8,})/)
    return match ? expandSessionId(run.agent, match[1]) : null
  }

  const publicRun = (run, legacy = false) => {
    const { tail, total } = readTail(run)
    // Codex 在 turn.completed 之后还要约 10 秒才退出（与沙箱无关，空转也要）。
    // 只要日志里出现了完成行，就先把状态翻成完成，不必等进程退出。
    const finishedEarly = run.status === 'running' && /✅ (?:Codex|Claude) 完成/.test(readLogFile(run.log))
    const status = finishedEarly ? 'done' : ({
      failed: 'error', stopped: 'aborted', interrupted: 'aborted',
    }[run.status] ?? run.status)
    const harness = run.agent === 'minimax' ? 'dsh' : run.agent
    const title = run.title || run.prompt || run.lab
    return {
      id: run.id, kind: 'pipeline', harness, sourceLabel: sourceLabels[harness],
      title, provider: run.agent, parentSessionId: run.parentSessionId || null,
      preview: previewOf(tail.map(logEntry), title, run.startedAt),
      canStop: status === 'running',
      agent: run.agent,
      model: run.model ?? null,
      decision: run.decision ?? null,
      perm: run.perm ?? null,
      lab: run.lab,
      prompt: run.prompt,
      series: run.series ?? seriesOf(run.prompt),
      sessionId: sessionIdOf(run),
      // 现有卡片用 stopped 显示“已终止”，持久化保留 aborted。
      status: legacy && !finishedEarly ? (run.status === 'aborted' ? 'stopped' : run.status) : status,
      settled: legacy ? !finishedEarly : run.status !== 'running',
      startedAt: run.startedAt,
      endedAt: run.endedAt ?? null,
      exitCode: run.exitCode ?? null,
      log: run.log,
      cwd: run.cwd ?? null,
      lines: total,
      summary: readSummary(run),
      tail,
    }
  }

  const start = (query, scope) => {
    const agent = normalizeAgent(query.get('agent'))
    const lab = query.get('lab') ?? ''
    const prompt = query.get('prompt') ?? ''
    const permRaw = query.get('perm') || saved.perm || 'workspace'
    const perm = permRaw === 'read-only' || permRaw === 'readonly' ? 'read-only'
      : permRaw === 'full' ? 'full' : 'workspace'

    const labDir = resolveInside(labRoot, lab)
    const promptPath = resolveInside(labDir, prompt)
    if (!fs.existsSync(promptPath)) return { error: `找不到工单：${promptPath}` }

    // 工作目录可以指向任意真实项目（工单仍留在 lab 里，历史不丢）
    let workDir = labDir
    const requestedCwd = String(query.get('cwd') ?? '').trim()
    if (requestedCwd) {
      const resolved = path.resolve(requestedCwd)
      if (!fs.existsSync(resolved) || !fs.statSync(resolved).isDirectory()) {
        return { error: `工作目录不存在：${resolved}` }
      }
      workDir = resolved
    }

    if (!scope) {
      let files
      try { files = JSON.parse(query.get('writeSet')) } catch { /* undeclared */ }
      scope = { ...writeScope(workDir, query.get('writeSetDeclared') === 'true', files), perm,
        readOnlyInstruction: query.get('readOnlyInstruction') === 'true' }
    }
    // Keep this check, spawn and insertion in one synchronous call.
    const conflict = writeConflict(scope, runs)
    if (conflict) return conflict
    const duplicated = runs.find(
      (item) => item.status === 'running' && item.agent === agent && item.lab === lab && item.prompt === prompt,
    )
    if (duplicated) return { error: `同一工单已在运行中：${duplicated.id}` }

    // 自动档：读工单正文后按规模/风险打分解算，解算结果与理由随运行记录一起返回
    let model = query.get('model') || saved[agent] || null
    let decision = null
    if (agent === 'minimax' && (!model || model === AUTO)) model = 'MiniMax-M4'
    if (model === AUTO) {
      let promptText = ''
      try { promptText = fs.readFileSync(promptPath, 'utf8') } catch { promptText = '' }
      const picked = chooseModel(agent, prompt, promptText, labDir)
      if (picked.model) {
        model = picked.model
        decision = picked.reason
      } else {
        model = null
      }
    }

    const stamp = new Date().toISOString().replace(/[-:T]/g, '').slice(0, 14)
    const id = `${agent}-${stamp}-${Math.random().toString(36).slice(2, 6)}`
    const runsDir = path.join(labDir, 'runs')
    fs.mkdirSync(runsDir, { recursive: true })
    const log = path.join(runsDir, `${id}.log`)

    const args = [RUNNER, '--agent', agent, '--cwd', workDir, '--prompt-file', promptPath, '--log', log]
    if (model) args.push('--model', model)
    args.push('--perm', perm)
    if (decision) args.push('--note', decision)
    const resumeId = String(query.get('resume') ?? '').trim()
    if (resumeId) args.push('--resume', resumeId)

    const run = {
      ...scope, id, agent, model, lab, prompt, log, perm, cwd: workDir,
      title: query.get('title') || prompt || lab,
      parentSessionId: query.get('parentSessionId') || null,
      resume: resumeId || null,
      series: seriesOf(prompt),
      decision,
      // 基线快照：只放内存，用来在收尾时算"改了哪些文件"
      baseline: { at: new Date().toISOString(), gitHead: gitHeadOf(workDir), files: snapshotTree(workDir) },
      status: 'running',
      startedAt: new Date().toISOString(),
    }

    let child
    try {
      child = spawn(process.env.DSH_NODE_EXECUTABLE || 'node', args, {
        cwd: labDir,
        stdio: 'ignore',
        windowsHide: true,
        detached: false,
      })
    } catch (error) {
      run.status = 'failed'
      run.endedAt = new Date().toISOString()
      run.exitCode = -1
      runs.push(run)
      persist()
      return { error: `启动失败：${String(error)}`, run: publicRun(run) }
    }

    run.pid = child.pid
    children.set(run.id, child)
    child.on('exit', (code) => {
      children.delete(run.id)
      const aborted = run.status === 'aborted' || fs.existsSync(path.join(runsDir, `${id}.aborted.md`))
      run.status = aborted ? 'aborted' : (code === 0 ? 'done' : 'failed')
      run.exitCode = code
      run.endedAt = new Date().toISOString()
      try { writeManifest(run) } catch { /* MANIFEST 失败不影响记账 */ }
      persist()
    })
    child.on('error', () => {
      children.delete(run.id)
      run.status = 'failed'
      run.endedAt = new Date().toISOString()
      try { writeManifest(run) } catch { /* 同上 */ }
      persist()
    })

    runs.push(run)
    if (runs.length > MAX_RUNS) runs = runs.filter(keepRun)
    persist()
    return { run: publicRun(run) }
  }

  // Direct creator links also cover external children with no durable transcript.
  const childIndex = new Map()
  const lifecycle = new Map()
  const observe = (info, ended) => {
    if (!info?.id || !info.parentSessionId) return
    const previous = lifecycle.get(info.id)
    if (ended && previous?.runId && previous.runId !== info.runId) return
    const now = new Date().toISOString()
    lifecycle.set(info.id, {
      ...info, startedAt: ended ? previous?.startedAt ?? now : now,
      endedAt: ended ? now : null,
    })
  }
  ctx.on?.('subagent/start', info => observe(info, false))
  ctx.on?.('subagent/end', info => observe(info, true))

  const terminalStatus = reason => {
    if (reason === 'aborted' || reason === 'cancelled') return 'aborted'
    return reason === 'completed' || !reason ? 'done' : 'error'
  }
  const blocksOf = content => typeof content === 'string' ? [{ type: 'text', text: content }]
    : Array.isArray(content) ? content : []
  const bodyText = content => blocksOf(content).filter(b => b?.type === 'text').map(b => b.text).join('\n').trim()

  const childDetail = async (id) => {
    let record
    try { record = await ctx.get?.('sessionQuery')?.readSession(id) } catch { /* use discovery metadata */ }
    const child = childIndex.get(id)
    const live = lifecycle.get(id)
    const events = (record?.events ?? []).slice(record?.inheritedEventCount ?? 0)
    const descriptor = events.find(e => e.type === 'subagent/descriptor')?.data
    if (!child && !live && !descriptor) return null
    const context = events.findLast(e => e.type === 'request/context')?.data ?? {}
    const provider = descriptor?.provider || live?.provider || context.provider || 'dsh'
    const providers = [provider, descriptor?.agentProvider].join(' ')
    const harness = /codex/i.test(providers) ? 'codex' : /claude/i.test(providers) ? 'claude' : 'dsh'
    const asIso = value => {
      const date = new Date(value)
      return value != null && Number.isFinite(date.getTime()) ? date.toISOString() : null
    }
    const startedAt = asIso(events[0]?.time) ?? asIso(record?.session?.createdAt) ?? live?.startedAt ?? child?.observedAt
    const running = live ? !live.endedAt : child?.activity === 'running'
    const reason = events.findLast(e => e.type === 'turn/end')?.data?.reason?.kind
    const status = running ? 'running' : terminalStatus(live?.stopReason ?? reason)
    const endedAt = running ? null : asIso(events.at(-1)?.time) ?? live?.endedAt ?? startedAt
    let lastSeq = -1
    let prompt = ''
    let summary = ''
    const entries = []
    for (const { seq, time, type, data = {} } of events) {
      lastSeq = Math.max(lastSeq, seq)
      const add = (kind, label, text) => {
        if (text?.trim()) entries.push({ seq, time: asIso(time) ?? startedAt, kind, label, text })
      }
      switch (type) {
        case 'user/message': {
          const text = bodyText(data.content ?? data.message?.content)
          prompt ||= text
          add('text', '用户', text)
          break
        }
        case 'assistant/message': {
          const content = data.message?.content
          summary = bodyText(content) || summary
          for (const block of blocksOf(content)) {
            if (block.type === 'text') add('text', '助手', block.text)
            if (['reasoning', 'thinking'].includes(block.type)) add('thought', '思考', block.text ?? block.thinking)
          }
          break
        }
        case 'tool/call': {
          // label 徽章已经是工具名，text 里不再重复 data.name；参数做可读摘要，摘要有损时把完整 JSON 后置由前端折叠。
          const { summary, raw } = summarizeToolArgs(data.arguments)
          const text = summary || '（无参数）'
          add('tool', data.name || '工具', raw && raw !== text ? text + '\n' + raw : text)
          break
        }
        case 'tool/result': {
          const failed = data.message?.isError
          const label = failed ? '工具失败' : '工具结果'
          add(failed ? 'error' : 'result', label, bodyText(data.message?.content).slice(0, 2000) || label)
          break
        }
        case 'turn/end': {
          const why = data.reason?.kind || 'completed'
          add(why === 'completed' ? 'success' : 'error', '轮次结束', turnEndText(why))
          break
        }
      }
    }
    const finalText = bodyText(live?.lastAssistantMessage)
    if (finalText && finalText !== summary) {
      entries.push({ seq: ++lastSeq, time: live.endedAt, kind: 'text', label: '助手', text: finalText })
      summary = finalText
    }
    const title = descriptor?.label || child?.label || child?.name || prompt.slice(0, 100) || id
    const item = {
      id: 'subagent:' + id, kind: 'subagent', harness, sourceLabel: sourceLabels[harness],
      agent: descriptor?.agentProvider || provider, title, model: descriptor?.agentModel || context.model || null,
      provider, decision: null, perm: (descriptor?.mode ?? child?.mode) === 'external' || live?.local === false ? 'external' : 'dsh-native',
      lab: null, prompt, status, settled: !running, startedAt, endedAt, exitCode: null,
      cwd: record?.session?.cwd ?? null, parentSessionId: child?.parentId ?? live?.parentSessionId ?? null,
      lines: entries.length, preview: previewOf(entries, title, startedAt), summary, canStop: running,
    }
    return { item, entries, lastSeq }
  }

  const scopedBoard = async sessionId => {
    const ids = new Set()
    let descendants = []
    try { descendants = await ctx.get?.('subagents')?.listDescendants(sessionId) ?? [] } catch { /* optional service */ }
    for (const child of descendants) {
      if (child.kind !== 'child') continue
      childIndex.set(child.id, { ...child, observedAt: childIndex.get(child.id)?.observedAt ?? new Date().toISOString() })
      ids.add(child.id)
    }
    // Include lifecycle-only grandchildren once their direct creator is in scope.
    const parents = [sessionId, ...ids]
    for (const parent of parents) {
      for (const info of lifecycle.values()) {
        if (info.parentSessionId !== parent || ids.has(info.id)) continue
        ids.add(info.id)
        parents.push(info.id)
      }
    }
    const items = runs.filter(r => r.parentSessionId && r.parentSessionId === sessionId).map(r => publicRun(r))
    for (const id of ids) {
      const detail = await childDetail(id)
      if (detail) items.push(detail.item)
    }
    items.sort((a, b) => Date.parse(b.startedAt) - Date.parse(a.startedAt))
    const counts = { total: items.length, running: 0, done: 0, error: 0, aborted: 0 }
    for (const item of items) counts[item.status]++
    return json({ ok: true, sessionId, items, runs: items, counts })
  }

  const handler = async (request) => {
    const url = new URL(request.url)
    if (url.pathname === '/harness-board/start' && request.method === 'POST' && url.searchParams.get('lab') && url.searchParams.get('prompt')) {
      const result = start(url.searchParams)
      return json(result, result.code === 'WRITE_SET_CONFLICT' ? 409 : result.error ? 400 : 200)
    }
    if (url.pathname === '/harness-board' || url.pathname === '/harness-board/') {
      if (url.searchParams.has('sessionId')) return scopedBoard(url.searchParams.get('sessionId'))
      return json({
        ok: true,
        labRoot,
        codexModels,
        claudeModels,
        selected: saved,
        labs: listLabs(),
        runs: runs.slice().reverse().map(run => publicRun(run, true)),
      })
    }
    if (url.pathname === '/harness-board/detail') {
      const id = url.searchParams.get('id') || ''
      if (id.startsWith('subagent:')) {
        const detail = await childDetail(id.slice(9))
        if (!detail) return json({ error: 'unknown subagent' }, 404)
        const afterSeq = Number(url.searchParams.get('afterSeq') ?? -1)
        return json({ ok: true, ...detail, entries: detail.entries.filter(e => e.seq > afterSeq), settled: detail.item.settled })
      }
      const run = runs.find(r => r.id === id)
      if (!run) return json({ error: 'unknown run' }, 404)
      const lines = readLogFile(run.log).split(/\r?\n/).filter(Boolean)
      const offset = Math.min(lines.length, Math.max(0, Math.trunc(Number(url.searchParams.get('offset'))) || 0))
      const item = publicRun(run)
      // 过滤掉只有时间戳的空行（text === ''），避免前端出现空白行；nextOffset 让前端游标按行推进，不受过滤影响。
      const entries = lines.slice(offset).map((line, i) => logEntry(line, offset + i)).filter(entry => entry.text)
      return json({ ok: true, item, entries, offset, nextOffset: lines.length, totalLines: lines.length, settled: item.settled })
    }
    if (url.pathname === '/harness-board/full') {
      const id = url.searchParams.get('run')
      const run = runs.find((item) => item.id === id)
      if (!run) return json({ error: 'unknown run' }, 404)
      const lines = readLogFile(run.log).split(/\r?\n/).filter(Boolean)
      const limit = Math.min(3000, Number(url.searchParams.get('limit') ?? '1500') || 1500)
      return json({ ok: true, id: run.id, status: run.status, total: lines.length, lines: lines.slice(-limit) })
    }
    if (url.pathname === '/harness-board/log') {
      const id = url.searchParams.get('run')
      const offset = Number(url.searchParams.get('offset') ?? '0') || 0
      const run = runs.find((r) => r.id === id)
      if (!run) return json({ error: 'unknown run' }, 404)
      let lines = readLogFile(run.log).split(/\r?\n/).filter(Boolean)
      const slice = lines.slice(Math.max(0, offset))
      return json({
        id: run.id,
        status: publicRun(run).status,
        exitCode: run.exitCode ?? null,
        lines: slice,
        next: offset + slice.length,
      })
    }
    if (url.pathname === '/harness-board/diag') {
      const clientModules = ctx.get('clientModules')
      let graph = null
      try {
        graph = clientModules?.graph?.() ?? null
      } catch (error) {
        graph = { error: String(error?.message ?? error) }
      }
      let clientPath = null
      try {
        clientPath = clientModules?.clientPath?.('@local/harness-board') ?? null
      } catch (error) {
        clientPath = String(error?.message ?? error)
      }
      const entries = Array.isArray(graph?.entries) ? graph.entries : []
      const mine = entries.find((entry) => entry?.id === '@local/harness-board') ?? null
      return json({
        hasClientModules: Boolean(clientModules),
        clientPath,
        entryCount: entries.length,
        hasEntry: Boolean(mine),
        myEntry: mine,
        allIds: entries.map((entry) => entry?.id).filter(Boolean),
      })
    }
    if (url.pathname === '/harness-board/stop') {
      const id = url.searchParams.get('run')
      if (id?.startsWith('subagent:')) {
        const service = ctx.get?.('subagents')
        if (!service?.interruptByUser) return json({ error: 'subagents unavailable' }, 503)
        await service.interruptByUser(id.slice(9))
        return json({ ok: true, id, stopped: true })
      }
      const run = runs.find((item) => item.id === id)
      if (!run) return json({ error: 'unknown run' }, 404)
      const child = children.get(id)
      if (run.status !== 'running' || fs.existsSync(run.log.replace(/\.log$/, '.final.md'))) return json({ run: publicRun(run) })
      try {
        // Windows 上子进程还有 codex/claude 孙进程，必须整棵树终止，否则会留下孤儿。
        if (process.platform === 'win32' && child?.pid) {
          execFileSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore', windowsHide: true })
        } else if (child && !child.kill('SIGTERM')) {
          throw new Error('进程未收到终止信号')
        }
        const endedAt = new Date().toISOString()
        const log = readLogFile(run.log)
        const lines = log ? log.replace(/\n$/, '').split('\n').length : 0
        fs.writeFileSync(run.log.replace(/\.log$/, '.aborted.md'),
          `aborted: ${id}\n终止时间：${endedAt}\n已产出的日志行数：${lines}\n`)
        run.status = 'aborted'
        run.endedAt = endedAt
        persist()
        return json({ run: publicRun(run) })
      } catch (error) {
        return json({ error: `终止失败：${String(error?.message ?? error)}` }, 400)
      }
    }
    if (url.pathname === '/harness-board/ping') {
      const stage = url.searchParams.get('stage') ?? 'unknown'
      const msg = url.searchParams.get('msg') ?? ''
      try {
        const clientLog = path.join(labRoot, '.board-client.log')
        let size = 0
        try { size = fs.statSync(clientLog).size } catch { size = 0 }
        if (size > 256 * 1024) fs.writeFileSync(clientLog, '', 'utf8')
        fs.appendFileSync(
          clientLog,
          `${new Date().toISOString()} ${stage} ${msg}\n`,
          'utf8',
        )
      } catch {
        // 诊断日志写不进去也不能影响页面
      }
      return json({ ok: true })
    }
    return json({ error: 'not found' }, 404)
  }

  const resource = async request => {
    if (request.headers.get('x-harness-board') !== '1') return json({ error: 'forbidden' }, 403)
    const origin = request.headers.get('origin')
    if (origin && origin !== (ctx.webServer.getOrigin?.() ?? new URL(request.url).origin)) return json({ error: 'forbidden' }, 403)
    try {
      fs.writeFileSync(path.join(labRoot, '.board-port'), String(ctx.webServer.port ?? ''), 'utf8')
    } catch { /* port discovery is best effort */ }
    try {
      return await handler(request)
    } catch (error) {
      return json({ error: String(error?.message ?? error) }, 400)
    }
  }

  if (!ctx.webServer.register) {
    const dispose = ctx.webServer.registerHttpHandler('/harness-board', async (req, res) => {
      const url = new URL(req.url, 'http://' + req.headers.host)
      if (url.pathname === '/harness-board/dispatch') return dispatchHandler(req, res)
      const response = await resource({ url: url.href, method: req.method, headers: new Headers(req.headers) })
      res.writeHead(response.status, Object.fromEntries(response.headers))
      res.end(await response.text())
    })
    ctx.effect(() => dispose)
    return
  }
  ctx.effect(() => ctx.webServer.register({ kind: 'prefix', path: '/harness-board', resource }))

  ctx.effect(() =>
    ctx.webServer.register({
      kind: 'exact',
      path: '/harness-board/dispatch',
      handler: dispatchHandler,
    }),
  )
}
