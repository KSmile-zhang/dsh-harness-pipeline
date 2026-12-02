window.__ModuleLoader__.load({
  id: '@local/harness-board',
  factory(require) {
    const React = require('react')
    const h = React.createElement
    const { useState, useEffect, useRef, useCallback } = React

    const ID = 'harness-board'
    const KIND = 'harness-board'
    const API = '/harness-board'

    // 诊断：把客户端每个阶段发回 Host，写到 <labRoot>/.board-client.log，
    // 这样在看不到页面的情况下也能定位到底哪一步没跑起来。
    const ping = (stage, extra) => {
      try {
        const msg = encodeURIComponent(JSON.stringify(extra ?? null))
        fetch(`${API}/ping?stage=${encodeURIComponent(stage)}&msg=${msg}`, {
          headers: { 'x-harness-board': '1' },
          cache: 'no-store',
        }).catch(() => {})
      } catch { /* 忽略 */ }
    }

    const call = async (path) => {
      const response = await fetch(`${API}${path}`, {
        headers: { 'x-harness-board': '1' },
        cache: 'no-store',
      })
      const body = await response.json().catch(() => ({}))
      if (!response.ok && response.status !== 400) throw new Error(body.error || `HTTP ${response.status}`)
      return body
    }

    const styles = {
      wrap: { display: 'flex', flexDirection: 'column', height: '100%', minHeight: 160, fontSize: 12, gap: 6, padding: 8, boxSizing: 'border-box' },
      row: { display: 'flex', gap: 6, alignItems: 'center', flexWrap: 'wrap' },
      label: { opacity: 0.7, fontSize: 11 },
      select: { fontSize: 11, padding: '2px 4px', borderRadius: 4, border: '1px solid var(--dsw-alias-border, #444)', background: 'transparent', color: 'inherit', maxWidth: 150 },
      button: { fontSize: 11, padding: '3px 8px', borderRadius: 4, border: '1px solid var(--dsw-alias-border, #444)', background: 'transparent', color: 'inherit', cursor: 'pointer' },
      run: { border: '1px solid var(--dsw-alias-border, #333)', borderRadius: 6, padding: 6, display: 'flex', flexDirection: 'column', gap: 4 },
      log: { fontFamily: 'ui-monospace, Consolas, monospace', fontSize: 10.5, lineHeight: 1.45, whiteSpace: 'pre-wrap', wordBreak: 'break-word', overflowY: 'auto', maxHeight: 200, margin: 0, padding: 4, borderRadius: 4, background: 'rgba(127,127,127,0.08)' },
      badge: { fontSize: 10, padding: '1px 6px', borderRadius: 999, border: '1px solid var(--dsw-alias-border, #444)' },
      hint: { fontSize: 10.5, opacity: 0.65 },
    }

    const statusText = { running: '运行中', done: '完成', failed: '失败', stopped: '已终止', interrupted: '已中断' }
    const statusColor = { running: '#d6a419', done: '#3fa45b', failed: '#c9534f', stopped: '#8a8a8a', interrupted: '#8a8a8a' }

    const modelLabel = (value) => (value === 'auto' ? '自动（按规模/风险）' : value)
    const permLabel = (value) => (value === 'read-only' ? '只读' : value === 'full' ? '完全权限' : '可写（工作目录）')
    const permColor = (value) => (value === 'full' ? '#c9534f' : value === 'read-only' ? '#8a8a8a' : '#3fa45b')

    /** 把运行记录按「实验室/工单系列」聚合成轮次时间线。 */
    const groupBySeries = (runs) => {
      const groups = new Map()
      for (const run of runs) {
        const key = `${run.lab} / ${run.series || '任务'}`
        if (!groups.has(key)) groups.set(key, [])
        groups.get(key).push(run)
      }
      return [...groups.entries()].map(([key, list]) => ({
        key,
        runs: list.slice().sort((a, b) => String(a.startedAt).localeCompare(String(b.startedAt))),
      }))
    }

    function Board(props) {
      const ctx = props.ctx
      const sessionId = props.sessionId
      const [state, setState] = useState(null)
      const [lab, setLab] = useState('')
      const [prompt, setPrompt] = useState('')
      const [agent, setAgent] = useState('codex')
      const [models, setModels] = useState({ codex: '', claude: '' })
      const [perm, setPerm] = useState('')
      const [draftOpen, setDraftOpen] = useState(false)
      const [draftTitle, setDraftTitle] = useState('')
      const [draftText, setDraftText] = useState('')
      const [draftTarget, setDraftTarget] = useState('')
      const [draftCwd, setDraftCwd] = useState('')
      const [logs, setLogs] = useState({})
      const [expanded, setExpanded] = useState({})
      const [notice, setNotice] = useState('')
      const offsets = useRef({})
      const activeRef = useRef([])
      const sayTimer = useRef(null)

      useEffect(() => {
        ping('mount', { sessionId: String(sessionId) })
        // 右栏可能处于收起状态：面板已挂载但用户看不见，这里主动展开一次。
        try {
          const sidebarRight = ctx?.get?.('sidebarRight')
          if (sidebarRight?.isExpanded && !sidebarRight.isExpanded()) {
            sidebarRight.toggleExpanded()
            ping('auto-expanded', {})
          }
        } catch { /* 忽略 */ }
      }, [sessionId])

      const say = (message) => {
        setNotice(message)
        clearTimeout(sayTimer.current)
        sayTimer.current = setTimeout(() => setNotice(''), 6000)
      }

      const load = useCallback(async () => {
        try {
          const data = await call('')
          setState(data)
          setModels((current) => ({
            codex: current.codex || data.selected.codex,
            claude: current.claude || data.selected.claude,
          }))
          setPerm((current) => current || data.selected.perm || 'workspace')
          setLab((current) => current || data.labs?.[0]?.id || '')
          setPrompt((current) => current || data.labs?.[0]?.prompts?.[0] || '')
          activeRef.current = (data.runs ?? []).filter((run) => run.status === 'running')
        } catch (error) {
          setNotice(`看板连接失败：${String(error.message || error)}`)
          ping('state-error', { message: String(error.message || error) })
        }
      }, [])

      useEffect(() => { load() }, [load])

      useEffect(() => {
        let ticks = 0
        const pull = async () => {
          ticks += 1
          const active = activeRef.current
          // 没有运行中的任务时降低刷新频率，避免空转
          if (active.length === 0 && ticks % 4 !== 0) return
          for (const run of active) {
            try {
              const from = offsets.current[run.id] ?? 0
              const chunk = await call(`/log?run=${encodeURIComponent(run.id)}&offset=${from}`)
              if (chunk.lines?.length) {
                offsets.current[run.id] = chunk.next
                setLogs((current) => ({
                  ...current,
                  [run.id]: [...(current[run.id] ?? []), ...chunk.lines].slice(-500),
                }))
              } else if (chunk.status && chunk.status !== 'running') {
                // 刚结束的那一轮，把最后几行也补上
                const finish = await call(`/log?run=${encodeURIComponent(run.id)}&offset=${offsets.current[run.id] ?? 0}`)
                if (finish.lines?.length) {
                  offsets.current[run.id] = finish.next
                  setLogs((current) => ({
                    ...current,
                    [run.id]: [...(current[run.id] ?? []), ...finish.lines].slice(-500),
                  }))
                }
              }
            } catch { /* 下次轮询重试 */ }
          }
          await load()
        }
        const timer = setInterval(pull, 2000)
        pull()
        return () => clearInterval(timer)
      }, [load])

      const startRun = async () => {
        if (!lab || !prompt) { say('先选实验室与工单'); return }
        try {
          const result = await call(`/start?agent=${agent}&lab=${encodeURIComponent(lab)}&prompt=${encodeURIComponent(prompt)}&model=${encodeURIComponent(models[agent])}`)
          setNotice(result.error ? result.error : `已启动 ${agent} · ${prompt}`)
          await load()
        } catch (error) {
          say(String(error.message || error))
        }
      }

      const stopRun = async (id) => {
        try {
          const result = await call(`/stop?run=${encodeURIComponent(id)}`)
          say(result.error ? result.error : '已请求终止')
          await load()
        } catch (error) { say(String(error.message || error)) }
      }

      const rerun = async (id) => {
        try {
          const result = await call(`/rerun?run=${encodeURIComponent(id)}`)
          setNotice(result.error ? result.error : `已重跑 ${result.run?.prompt ?? ''}`)
          await load()
        } catch (error) { say(String(error.message || error)) }
      }

      const rework = async (id) => {
        try {
          const result = await call(`/rework?run=${encodeURIComponent(id)}`)
          setNotice(result.error ? result.error : `已按评审生成 ${result.promptWritten} 并启动返工`)
          await load()
        } catch (error) { say(String(error.message || error)) }
      }

      const resume = (run) => {
        // 两家都支持按原生会话 id 回到 TUI 并带上历史：
        //   claude --resume <id> / codex resume <id>
        const command = run.agent === 'codex'
          ? `codex resume ${run.sessionId}`
          : `claude --resume ${run.sessionId}${run.model ? ` --model ${run.model}` : ''}`
        openTerminal(command)
      }

      const toggleFull = async (run) => {
        const shown = expanded[run.id]
        if (shown) {
          setExpanded((current) => ({ ...current, [run.id]: false }))
          return
        }
        setExpanded((current) => ({ ...current, [run.id]: true }))
        try {
          const chunk = await call(`/full?run=${encodeURIComponent(run.id)}&limit=1500`)
          setLogs((current) => ({ ...current, [run.id]: chunk.lines ?? [] }))
        } catch (error) { say(String(error.message || error)) }
      }

      const remember = async (next) => {
        setModels(next)
        try {
          await call(`/set?codex=${encodeURIComponent(next.codex)}&claude=${encodeURIComponent(next.claude)}&perm=${encodeURIComponent(next.perm ?? perm ?? 'workspace')}`)
        } catch { /* 忽略 */ }
      }

      const rememberPerm = async (value) => {
        setPerm(value)
        try {
          await call(`/set?perm=${encodeURIComponent(value)}`)
          say(`权限档位：${permLabel(value)}`)
        } catch { /* 忽略 */ }
      }

      const dispatchTask = async () => {
        if (!draftTitle.trim() || !draftText.trim()) { say('标题和任务内容都要填'); return }
        try {
          const response = await fetch(`${API}/dispatch`, {
            method: 'POST',
            headers: { 'x-harness-board': '1', 'content-type': 'application/json' },
            body: JSON.stringify({
              lab,
              title: draftTitle,
              text: draftText,
              target: draftTarget,
              cwd: draftCwd.trim(),
              agent,
              model: models[agent] || 'auto',
              perm: perm || 'workspace',
            }),
          })
          const result = await response.json().catch(() => ({}))
          if (result.error) { say(result.error); return }
          say(`已派单 ${result.promptWritten} → ${result.run.model}`)
          setDraftTitle('')
          setDraftText('')
          setDraftTarget('')
          setDraftOpen(false)
          await load()
        } catch (error) { say(String(error.message || error)) }
      }

      const openTerminal = async (explicit) => {
        const model = models[agent]
        const command = explicit || (agent === 'codex'
          ? `codex${model ? ` -m ${model}` : ''}`
          : `claude${model ? ` --model ${model}` : ''}`)
        try {
          if (!ctx || !sessionId) throw new Error('no ctx')
          const sidebarRight = ctx.get('sidebarRight')
          const webTerminals = ctx.get('webTerminals')
          if (!sidebarRight || !webTerminals) throw new Error('terminal service missing')
          const before = new Set(sidebarRight.tabsIn(sessionId).map((tab) => tab.id))
          sidebarRight.openTabIn(sessionId, 'terminal', {})
          const opened = sidebarRight.tabsIn(sessionId).find((tab) => tab.kind === 'terminal' && !before.has(tab.id))
          if (!opened) throw new Error('no tab')
          const view = webTerminals.view(sessionId, opened.id, opened.contentId)
          setTimeout(() => { try { view.write(`${command}\r`) } catch { /* 用户可手输 */ } }, 2500)
          setNotice(`已打开终端并输入 ${command}；若没出现，手动输入即可`)
        } catch (error) {
          setNotice(`请打开右侧「终端」标签页，手动输入 ${command}`)
          ping('terminal-error', { message: String(error.message || error) })
        }
      }

      const labs = state?.labs ?? []
      const currentLab = labs.find((item) => item.id === lab)
      const runs = state?.runs ?? []

      return h('div', { style: styles.wrap },
        h('div', { style: styles.row },
          h('strong', { style: { fontSize: 12 } }, '跨 harness 看板'),
          h('span', { style: { flex: 1 } }),
          h('button', { style: styles.button, onClick: load, title: '刷新' }, '刷新'),
        ),

        h('div', { style: styles.row },
          h('span', { style: styles.label }, 'Codex 模型'),
          h('select', {
            style: styles.select,
            value: models.codex,
            onChange: (event) => remember({ ...models, codex: event.target.value }),
          }, (state?.codexModels ?? []).map((model) => h('option', { key: model, value: model }, modelLabel(model)))),
        ),
        h('div', { style: styles.row },
          h('span', { style: styles.label }, 'Claude 模型'),
          h('select', {
            style: styles.select,
            value: models.claude,
            onChange: (event) => remember({ ...models, claude: event.target.value }),
          }, (state?.claudeModels ?? []).map((model) => h('option', { key: model, value: model }, modelLabel(model)))),
        ),

        h('div', { style: styles.row },
          h('select', {
            style: styles.select,
            value: lab,
            onChange: (event) => {
              setLab(event.target.value)
              const next = labs.find((item) => item.id === event.target.value)
              setPrompt(next?.prompts?.[0] ?? '')
            },
          }, labs.length === 0
            ? [h('option', { key: 'none', value: '' }, '（暂无实验室）')]
            : labs.map((item) => h('option', { key: item.id, value: item.id }, item.id))),
          h('select', {
            style: styles.select,
            value: prompt,
            onChange: (event) => setPrompt(event.target.value),
          }, (currentLab?.prompts ?? []).map((name) => h('option', { key: name, value: name }, name))),
        ),

        h('div', { style: styles.row },
          h('span', { style: styles.label }, '权限'),
          h('select', {
            style: { ...styles.select, color: permColor(perm) },
            value: perm || 'workspace',
            onChange: (event) => rememberPerm(event.target.value),
            title: '只读=不给写权限；可写=只能改工作目录；完全权限=不沙箱不审批',
          }, [
            h('option', { key: 'read-only', value: 'read-only' }, '只读'),
            h('option', { key: 'workspace', value: 'workspace' }, '可写（工作目录）'),
            h('option', { key: 'full', value: 'full' }, '完全权限'),
          ]),
          perm === 'full' ? h('span', { style: { ...styles.hint, color: '#c9534f' } }, '不加沙箱、不问审批') : null,
        ),

        h('div', { style: styles.row },
          h('select', {
            style: styles.select,
            value: agent,
            onChange: (event) => setAgent(event.target.value),
          }, [
            h('option', { key: 'codex', value: 'codex' }, 'Codex 执行'),
            h('option', { key: 'claude', value: 'claude' }, 'Claude 审查'),
          ]),
          h('button', { style: styles.button, onClick: startRun }, '启动'),
          h('button', { style: styles.button, onClick: openTerminal, title: '在终端里交互运行' }, '交互终端'),
          h('button', {
            style: { ...styles.button, background: draftOpen ? 'rgba(127,127,127,0.2)' : 'transparent' },
            onClick: () => setDraftOpen((open) => !open),
            title: '用一句话把任务派给 worker：自动写成 TASK-0N.md 并启动',
          }, draftOpen ? '收起派单' : '派单'),
        ),

        draftOpen ? h('div', { style: { display: 'flex', flexDirection: 'column', gap: 4, border: '1px solid var(--dsw-alias-border, #444)', borderRadius: 6, padding: 6 } },
          h('input', {
            style: { ...styles.select, maxWidth: 'none', padding: '3px 6px' },
            placeholder: '标题（会成为 TASK-0N.md 的一级标题）',
            value: draftTitle,
            onChange: (event) => setDraftTitle(event.target.value),
          }),
          h('input', {
            style: { ...styles.select, maxWidth: 'none', padding: '3px 6px' },
            placeholder: '主要改动文件（可选）',
            value: draftTarget,
            onChange: (event) => setDraftTarget(event.target.value),
          }),
          h('input', {
            style: { ...styles.select, maxWidth: 'none', padding: '3px 6px' },
            placeholder: '工作目录（留空=在 lab 副本里跑；填项目绝对路径则直接改那个项目）',
            value: draftCwd,
            onChange: (event) => setDraftCwd(event.target.value),
          }),
          h('textarea', {
            style: { ...styles.select, maxWidth: 'none', minHeight: 72, padding: '3px 6px', fontFamily: 'inherit' },
            placeholder: '任务内容：要做什么、边界、验收标准。写清这三样，worker 就很少返工。',
            value: draftText,
            onChange: (event) => setDraftText(event.target.value),
          }),
          h('div', { style: styles.row },
            h('span', { style: styles.hint }, `将派给 ${agent === 'codex' ? 'Codex' : 'Claude'} · ${modelLabel(models[agent] || 'auto')} · ${permLabel(perm || 'workspace')}`),
            h('span', { style: { flex: 1 } }),
            h('button', { style: styles.button, onClick: dispatchTask }, '派单并启动'),
          ),
        ) : null,

        notice ? h('div', { style: styles.hint }, notice) : null,

        h('div', { style: styles.hint }, `运行记录（${runs.length}）`),
        h('div', { style: { display: 'flex', flexDirection: 'column', gap: 10, overflowY: 'auto', minHeight: 0, flex: 1 } },
          runs.length === 0
            ? h('div', { style: styles.hint }, '还没有运行记录')
            : groupBySeries(runs).map((group) => h('div', { key: group.key, style: { display: 'flex', flexDirection: 'column', gap: 6 } },
              // 轮次时间线：一条工单系列的各轮次按时间排开
              h('div', { style: { ...styles.row, fontSize: 10.5, opacity: 0.85 } },
                h('span', { style: { fontWeight: 600 } }, group.key),
                h('span', { style: styles.hint }, `${group.runs.length} 轮`),
                h('span', { style: { flex: 1 } }),
                h('span', { style: styles.hint },
                  group.runs.map((run) => (statusText[run.status] ?? run.status).slice(0, 2)).join(' → ')),
              ),
              h('div', { style: { ...styles.row, gap: 4 } },
                group.runs.map((run, index) => h('span', {
                  key: run.id,
                  title: `${run.prompt} · ${run.model || ''} · ${statusText[run.status] ?? run.status}`,
                  style: {
                    ...styles.badge,
                    fontSize: 9.5,
                    padding: '1px 5px',
                    color: statusColor[run.status] ?? 'inherit',
                    borderColor: statusColor[run.status] ?? undefined,
                  },
                }, `${index + 1}. ${run.prompt.replace(/\.md$/i, '')}`)),
              ),
              group.runs.map((run) => {
                const live = logs[run.id]
                // 展开过"全过程"就用抓全的；运行中优先累积流；结束后用 Host 的权威尾部
                const lines = expanded[run.id] && Array.isArray(live)
                  ? live
                  : (run.status === 'running' && Array.isArray(live) ? live : (run.tail?.length ? run.tail : live))
                return h('div', { key: run.id, style: styles.run },
                  h('div', { style: styles.row },
                    h('span', { style: { ...styles.badge, color: statusColor[run.status] ?? 'inherit' } }, statusText[run.status] ?? run.status),
                    h('span', { style: { fontSize: 11 } }, run.agent === 'codex' ? 'Codex' : 'Claude'),
                  h('span', { style: { ...styles.badge, fontSize: 9, color: permColor(run.perm || 'workspace') } }, permLabel(run.perm || 'workspace')),
                    h('span', { style: styles.hint, title: run.decision || '' }, run.model ? (run.decision ? `自动→${run.model}` : run.model) : ''),
                    h('span', { style: { flex: 1 } }),
                    h('span', { style: styles.hint }, `${run.prompt} · ${run.lines} 行`),
                  run.cwd && !/[\\/]\.dsh[\\/]lab[\\/]/i.test(run.cwd)
                    ? h('span', { style: { ...styles.hint, opacity: 0.85 }, title: run.cwd }, '📁 ' + run.cwd.split(/[\\/]/).slice(-2).join('/'))
                    : null,
                    ...[
                      h('button', {
                        key: 'full',
                        style: { ...styles.button, padding: '1px 6px' },
                        title: '展开/收起这一轮的完整过程',
                        onClick: () => toggleFull(run),
                      }, expanded[run.id] ? '收起' : '全过程'),
                      run.sessionId
                        ? h('button', {
                          key: 'resume',
                          style: { ...styles.button, padding: '1px 6px' },
                          title: run.agent === 'codex'
                            ? '在终端里 codex resume 接着这一轮继续（带历史）'
                            : '在终端里 claude --resume 接着这一轮继续（带历史）',
                          onClick: () => resume(run),
                        }, '续接')
                        : null,
                      run.status === 'running'
                        ? h('button', { key: 'stop', style: { ...styles.button, padding: '1px 6px' }, onClick: () => stopRun(run.id) }, '终止')
                        : h('button', { key: 'rerun', style: { ...styles.button, padding: '1px 6px' }, onClick: () => rerun(run.id) }, '重跑'),
                      (run.status === 'done' || run.status === 'failed')
                        ? h('button', {
                          key: 'rework',
                          style: { ...styles.button, padding: '1px 6px' },
                          title: '把这一轮的评审意见变成 TASK-0N.md 并让 Codex 返工',
                          onClick: () => rework(run.id),
                        }, '据此返工')
                        : null,
                    ],
                  ),
                  run.decision ? h('div', { style: styles.hint }, run.decision) : null,
                  run.summary ? h('div', { style: styles.hint }, run.summary) : null,
                  h('pre', { style: expanded[run.id] ? { ...styles.log, maxHeight: 520 } : styles.log }, (lines ?? []).join('\n') || '（等待输出…）'),
                )
              }),
            )),
        ),
      )
    }

    /** 会话头部 / 输入框下方的小入口：打开并展开右栏看板。 */
    function BoardButton(props) {
      const open = () => {
        const attempt = () => {
          const ctx = props.ctx
          const sessionId = props.sessionId
          const sidebarRight = ctx.get('sidebarRight')
          if (!sidebarRight) throw new Error('sidebarRight missing')
          if (sidebarRight.isExpanded && !sidebarRight.isExpanded()) sidebarRight.toggleExpanded()
          sidebarRight.openTabIn(sessionId, KIND, {})
        }
        try {
          attempt()
          ping('header-open', { sessionId: String(props.sessionId) })
        } catch (error) {
          // 标签类型可能还没注册好：稍等再试一次，并把失败原因记下来
          ping('header-open-error', { message: String(error.message || error) })
          setTimeout(() => { try { attempt(); ping('header-open-retry-ok', {}) } catch { /* 放弃 */ } }, 500)
        }
      }
      return h('button', {
        style: { fontSize: 11, padding: '2px 8px', borderRadius: 4, border: '1px solid var(--dsw-alias-border, #555)', background: 'rgba(127,127,127,0.14)', color: 'inherit', cursor: 'pointer' },
        onClick: open,
        title: '打开跨 harness 看板（Codex / Claude Code 实时运行）',
      }, '看板')
    }

    /** 右栏类型选择菜单里的小图标。 */
    function BoardIcon() {
      return h('svg', { viewBox: '0 0 16 16', width: 14, height: 14, 'aria-hidden': true, style: { display: 'block' } },
        h('rect', { x: 1.5, y: 2, width: 13, height: 12, rx: 2, fill: 'none', stroke: 'currentColor', strokeWidth: 1.2 }),
        h('path', { d: 'M1.5 6h13M6 6v8', fill: 'none', stroke: 'currentColor', strokeWidth: 1.2 }),
      )
    }

    const report = (stage, error) => ping(stage, { message: String(error?.message || error), stack: String(error?.stack || '').slice(0, 300) })

    return {
      // 只声明真正必须的服务，其余用 ctx.get 探测：避免某个服务缺失时插件静默挂起。
      inject: ['slots'],
      apply(ctx) {
        ping('apply-start', {})
        const tried = {}

        // 关键：sidebarRightTabs 可能在插件 apply 之后才由 sidebar-right 注册，
        // 必须等它就绪，否则标签类型永远注册不上（点按钮会报
        // "no tab type is registered as harness-board"，面板也就再也打不开）。
        const registerKind = (scoped) => {
          try {
            const tabs = scoped.get('sidebarRightTabs')
            if (!tabs) throw new Error('sidebarRightTabs still missing')
            scoped.effect(() => tabs.register({
              id: ID,
              kind: KIND,
              multiple: false,
              priority: 'builtin',
              title: () => '跨 harness 看板',
              guide: [{
                id: 'board',
                order: 30,
                title: () => '跨 harness 看板',
                description: () => '查看 Codex / Claude Code 的运行并选择模型',
                icon: BoardIcon,
              }],
            }), 'harness-board: kind')
            tried.kind = 'ok'
            ping('kind-ready', {})
          } catch (error) {
            tried.kind = String(error?.message || error)
            report('kind-error', error)
          }
        }

        if (typeof ctx.inject === 'function') {
          ctx.inject(['sidebarRightTabs'], registerKind)
        } else {
          // 兜底：老版本没有 ctx.inject 时轮询等待
          let attempts = 0
          const timer = setInterval(() => {
            attempts += 1
            if (ctx.get('sidebarRightTabs')) { clearInterval(timer); registerKind(ctx) }
            else if (attempts > 40) { clearInterval(timer); report('kind-timeout', new Error('sidebarRightTabs never appeared')) }
          }, 250)
          ctx.effect(() => () => clearInterval(timer))
        }

        // 快捷键注册在 Web 端被 ShortcutRegistry 拒绝（Unsupported Web shortcut），
        // 这里不做快捷键，入口改为会话头部按钮 + 输入框下方药丸 + 右栏标签页。
        tried.shortcut = 'skipped'

        try {
          ctx.effect(() => ctx.slots.inject('sidebar.right.pane.tab', () => ctx.slots.register(
            { name: 'sidebar.right.pane.tab', key: ID, inject: (() => ({ ctx })) },
            Board,
          )), 'harness-board: body')
          tried.body = 'ok'
        } catch (error) { tried.body = String(error?.message || error); report('body-error', error) }

        try {
          ctx.effect(() => ctx.slots.inject('sidebar.right.pane.tab.title', () => ctx.slots.register(
            { name: 'sidebar.right.pane.tab.title', key: ID },
            () => h('span', { style: { fontSize: 11 } }, '跨 harness 看板'),
          )), 'harness-board: title')
          tried.title = 'ok'
        } catch (error) { tried.title = String(error?.message || error); report('title-error', error) }

        try {
          ctx.effect(() => ctx.slots.inject('conversation.session.header.actions', () => ctx.slots.register(
            {
              name: 'conversation.session.header.actions',
              id: 'harness-board-open',
              inject: (sessionId) => ({ ctx, sessionId }),
            },
            BoardButton,
          )), 'harness-board: header')
          tried.header = 'ok'
        } catch (error) { tried.header = String(error?.message || error); report('header-error', error) }

        try {
          ctx.effect(() => ctx.slots.inject('conversation.composer.dock', () => ctx.slots.register(
            {
              name: 'conversation.composer.dock',
              id: 'harness-board-dock',
              inject: (sessionId) => ({ ctx, sessionId }),
            },
            BoardButton,
          )), 'harness-board: dock')
          tried.dock = 'ok'
        } catch (error) { tried.dock = String(error?.message || error); report('dock-error', error) }

        ping('apply-done', tried)
      },
    }
  },
})
