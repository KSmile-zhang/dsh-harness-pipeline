/**
 * Host half of @local/harness-board.
 *
 * 提供看板需要的只读/可控 HTTP 接口（同源、仅本机、要求自定义请求头）：
 *   GET  /harness-board/state            看板整体状态（实验室列表、运行记录、模型候选、当前选择）
 *   GET  /harness-board/start?agent&lab&prompt&model   启动一次 Codex / Claude Code 运行
 *   GET  /harness-board/log?run&offset   增量读取某次运行的实时日志
 *   GET  /harness-board/set?codex&claude 记住看板上的模型选择
 *
 * 进程本身由 run-agent.mjs 承担（渲染 JSON 事件流），这里只负责拉起与记账。
 */
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync, spawn } from 'node:child_process'

export const inject = ['webServer']
export const name = 'harness-board'

const RUNNER = 'C:\\Users\\jason\\.dsh\\skills\\harness-pipeline\\scripts\\run-agent.mjs'
const MAX_RUNS = 40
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

  // 上次退出时还在 running 的记录，进程早已不存在：标记为中断，否则看板会一直显示运行中。
  for (const run of runs) {
    if (run.status === 'running') {
      run.status = 'interrupted'
      run.endedAt = run.endedAt ?? run.startedAt
    }
  }

  const persist = () => {
    try {
      fs.mkdirSync(labRoot, { recursive: true })
      // baseline 是内存里的文件快照，绝不能落盘
      const plain = runs.slice(-MAX_RUNS).map(({ baseline, ...rest }) => rest)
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
    const title = String(body.title || '').trim()
    const text = String(body.text || '').trim()
    if (!lab) return { error: '缺少 lab（请传 -Lab，或先建一个 lab 目录）' }
    if (!title) return { error: '缺少 title（工单标题不能为空）' }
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
      target ? `- 主要改动文件：${target}` : '- 只改与本目标直接相关的文件',
      '- 不引入新依赖；不改变无关行为；不 git commit',
      // 预置脚本是本流水线最省事的一环：worker 不用碰 Gradle / 环境，直接跑它
      verify ? `- 验收脚本（父已预置，禁止修改它本身）：\`${verify}\`` : '- 没有预置验收脚本时，用项目自带的检查命令',
      '',
      '## 验收',
      '1. 按上面的目标逐条交付，每条都能核对',
      verify
        ? `2. 运行上面那条验收脚本，退出码必须为 0；把它的完整输出贴进${permTier === 'read-only' ? '最终答复' : ' RESULT.md'}`
        : '2. 编译 / 语法检查通过（按项目实际情况执行）',
      '3. 改动范围可控，不做与目标无关的重构',
      '',
      '## 交付',
      // 只读档位写不了文件，要求它写 RESULT.md 只会浪费轮次
      permTier === 'read-only'
        ? '直接在最终答复里给出结论（结论 / 依据 / 风险），不要尝试写任何文件。'
        : '在 RESULT.md 追加一节：改了什么 → 为什么 → 怎么自测（贴验收脚本输出）→ 阻断/可跟进分列 → 遗留风险。',
      '',
    ].join('\n')

    try {
      fs.writeFileSync(path.join(labDir, name), content, 'utf8')
    } catch (error) {
      return { error: `写工单失败：${String(error?.message ?? error)}` }
    }

    const params = new URLSearchParams({
      agent: body.agent === 'claude' ? 'claude' : 'codex',
      lab,
      prompt: name,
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
    return { ...start(params), promptWritten: name }
  }

  const dispatchHandler = (req, res) => {
    const reply = (status, payload) => {
      res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })
      res.end(JSON.stringify(payload))
    }
    if (req.headers['x-harness-board'] !== '1') return reply(403, { error: 'forbidden' })
    if (req.method !== 'POST') { res.writeHead(405, { allow: 'POST' }); return res.end() }
    let raw = ''
    req.on('data', (chunk) => {
      raw += chunk
      if (raw.length > 256 * 1024) req.destroy()
    })
    req.on('end', () => {
      try {
        const result = dispatch(JSON.parse(raw || '{}'))
        reply(result.error ? 400 : 200, result)
      } catch (error) {
        reply(400, { error: String(error?.message ?? error) })
      }
    })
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

  const publicRun = (run) => {
    const { tail, total } = readTail(run)
    // Codex 在 turn.completed 之后还要约 10 秒才退出（与沙箱无关，空转也要）。
    // 只要日志里出现了完成行，就先把状态翻成完成，不必等进程退出。
    const finishedEarly = run.status === 'running' && /✅ (?:Codex|Claude) 完成/.test(readLogFile(run.log))
    return {
      id: run.id,
      agent: run.agent,
      model: run.model,
      decision: run.decision ?? null,
      perm: run.perm ?? null,
      lab: run.lab,
      prompt: run.prompt,
      series: run.series ?? seriesOf(run.prompt),
      sessionId: sessionIdOf(run),
      // 现有卡片用 stopped 显示“已终止”，持久化保留 aborted。
      status: finishedEarly ? 'done' : run.status === 'aborted' ? 'stopped' : run.status,
      settled: Boolean(finishedEarly) === false,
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

  const start = (query) => {
    const agent = query.get('agent') === 'claude' ? 'claude' : 'codex'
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

    const duplicated = runs.find(
      (item) => item.status === 'running' && item.agent === agent && item.lab === lab && item.prompt === prompt,
    )
    if (duplicated) return { error: `同一工单已在运行中：${duplicated.id}` }

    // 自动档：读工单正文后按规模/风险打分解算，解算结果与理由随运行记录一起返回
    let model = query.get('model') || saved[agent]
    let decision = null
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
      id, agent, model, lab, prompt, log, perm, cwd: workDir,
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
    if (runs.length > MAX_RUNS) runs = runs.slice(-MAX_RUNS)
    persist()
    return { run: publicRun(run) }
  }

  const handler = (request) => {
    const url = new URL(request.url)
    if (url.pathname === '/harness-board' || url.pathname === '/harness-board/') {
      return json({
        ok: true,
        labRoot,
        codexModels,
        claudeModels,
        selected: saved,
        labs: listLabs(),
        runs: runs.slice().reverse().map(publicRun),
      })
    }
    if (url.pathname === '/harness-board/start') {
      const result = start(url.searchParams)
      return json(result, result.error ? 400 : 200)
    }
    if (url.pathname === '/harness-board/full') {
      const id = url.searchParams.get('run')
      const run = runs.find((item) => item.id === id)
      if (!run) return json({ error: 'unknown run' }, 404)
      const lines = readLogFile(run.log).split(/\r?\n/).filter(Boolean)
      const limit = Math.min(3000, Number(url.searchParams.get('limit') ?? '1500') || 1500)
      return json({ id: run.id, status: run.status, total: lines.length, lines: lines.slice(-limit) })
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
    if (url.pathname === '/harness-board/set') {
      const codex = url.searchParams.get('codex')
      const claude = url.searchParams.get('claude')
      const perm = url.searchParams.get('perm')
      if (codex && codexModels.includes(codex)) saved.codex = codex
      if (claude && claudeModels.includes(claude)) saved.claude = claude
      if (perm && ['read-only', 'workspace', 'full'].includes(perm)) saved.perm = perm
      persist()
      return json({ selected: saved })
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
    if (url.pathname === '/harness-board/rework') {
      const id = url.searchParams.get('run')
      const source = runs.find((item) => item.id === id)
      if (!source) return json({ error: 'unknown run' }, 404)

      const labDir = resolveInside(labRoot, source.lab)
      let reviewText = ''
      try {
        reviewText = fs.readFileSync(source.log.replace(/\.log$/i, '') + '.result.md', 'utf8').trim()
      } catch { /* 回退到日志 */ }
      if (!reviewText) {
        const text = readLogFile(source.log)
        const messages = text.match(/💬 (?:Claude|Codex): .*/g) ?? []
        reviewText = messages.slice(-6).join('\n\n')
      }
      if (!reviewText.trim()) return json({ error: '这一轮没有可引用的评审正文' }, 400)

      // 下一轮编号：沿用本 lab 已有的 TASK-N 最大编号 +1
      const existing = fs.readdirSync(labDir).filter((file) => /^TASK-(\d+)\.md$/i.test(file))
      const maxRound = existing.reduce((max, file) => Math.max(max, Number(file.match(/(\d+)/)?.[1] ?? 0)), 0)
      const round = maxRound + 1
      const suffix = String(round).padStart(2, '0')

      // 边界：沿用最近一份工单里的「## 边界」段；没有就用通用边界
      let boundary = [
        `- 工作目录：${labDir}`,
        '- 只改本目录下的源文件；严禁修改工作区里的原件',
        '- 不引入新依赖；不改变现有 CLI 参数与对外行为',
        '- 不跑真实网络/真实副作用操作；不 git commit',
      ].join('\n')
      const previous = fs.readdirSync(labDir)
        .filter((file) => /^TASK.*\.md$/i.test(file))
        .map((file) => {
          const full = path.join(labDir, file)
          let mtime = 0
          try { mtime = fs.statSync(full).mtimeMs } catch { mtime = 0 }
          return { file, mtime, text: readLogFile(full) }
        })
        // 取最近改过的那份工单的边界段，比"最短的一份"更贴近当前任务
        .sort((a, b) => b.mtime - a.mtime)
      for (const item of previous) {
        const match = item.text.match(/##\s*边界\s*\n([\s\S]*?)(?=\n##\s|\n*$)/)
        if (match?.[1]?.trim()) { boundary = match[1].trim(); break }
      }

      const taskName = `TASK-${suffix}.md`
      const reviewName = `REVIEW-${suffix}.md`
      const content = [
        `# TASK-${suffix}：按评审意见返工（来源 ${source.id}）`,
        '',
        `评审方（${source.agent === 'claude' ? 'Claude Code' : 'Codex'}，只读）对上一轮改动给出如下意见。`,
        '',
        '**只修下面「阻断」清单；「可跟进」只记录、不修**，避免为一个非阻断项反复来回。',
        '',
        '## 评审原文',
        '',
        '```text',
        reviewText.slice(0, 12000),
        '```',
        '',
        '## 本轮要求',
        '1. 先自己从评审原文里分出两类，写进 RESULT.md：`阻断`（不修就不算完成）/ `可跟进`（不影响本次交付）',
        '2. 只实现「阻断」项；「可跟进」写成 TODO 列在 RESULT.md，不要顺手改',
        '3. 若你认为某条「阻断」其实不成立，**写明理由并给出反证**，不要默默跳过',
        '',
        '## 边界',
        boundary,
        '',
        '## 验收',
        '1. 逐条对应上方「必须修」：每条都要在 RESULT.md 里写清改了哪、为什么',
        '2. 不引入新依赖，不改变现有对外行为',
        '3. 编译/语法检查通过（按项目实际情况执行）',
        '4. 改动量应明显小于上一轮；只改与评审意见直接相关的代码',
        '',
        '## 交付',
        `在 RESULT.md 追加「TASK-${suffix} 返工记录」：每条评审意见 → 怎么改的 → 怎么自测。`,
        '',
      ].join('\n')

      try {
        fs.writeFileSync(path.join(labDir, taskName), content, 'utf8')
        fs.writeFileSync(path.join(labDir, reviewName), reviewText + '\n', 'utf8')
      } catch (error) {
        return json({ error: `写返工工单失败：${String(error?.message ?? error)}` }, 400)
      }

      const replay = new URLSearchParams({
        agent: 'codex',
        lab: source.lab,
        prompt: taskName,
      })
      if (saved.codex) replay.set('model', saved.codex)
      const result = start(replay)
      return json({ ...result, promptWritten: taskName, reviewWritten: reviewName }, result.error ? 400 : 200)
    }
    if (url.pathname === '/harness-board/stop') {
      const id = url.searchParams.get('run')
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
    if (url.pathname === '/harness-board/rerun') {
      const id = url.searchParams.get('run')
      const source = runs.find((item) => item.id === id)
      if (!source) return json({ error: 'unknown run' }, 404)
      const replay = new URLSearchParams({
        agent: source.agent,
        lab: source.lab,
        prompt: source.prompt,
      })
      if (source.model) replay.set('model', source.model)
      const result = start(replay)
      return json(result, result.error ? 400 : 200)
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

  ctx.effect(() =>
    ctx.webServer.register({
      kind: 'prefix',
      path: '/harness-board',
      resource: (request) => {
        // 只接受同源页面带自定义头的请求：跨站页面无法在简单请求里伪造该头。
        if (request.headers.get('x-harness-board') !== '1') return json({ error: 'forbidden' }, 403)
        const origin = request.headers.get('origin')
        if (origin && origin !== ctx.webServer.getOrigin()) return json({ error: 'forbidden' }, 403)
        try {
          // 让外部脚本（delegate.ps1 / 主模型）能找到当前端口：端口每次启动都会变
          fs.writeFileSync(path.join(labRoot, '.board-port'), String(ctx.webServer.port ?? ''), 'utf8')
        } catch { /* 端口文件写不进去不影响请求 */ }
        try {
          return handler(request)
        } catch (error) {
          return json({ error: String(error?.message ?? error) }, 400)
        }
      },
    }),
  )

  ctx.effect(() =>
    ctx.webServer.register({
      kind: 'exact',
      path: '/harness-board/dispatch',
      handler: dispatchHandler,
    }),
  )
}
