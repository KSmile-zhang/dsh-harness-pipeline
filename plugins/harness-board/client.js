/*
 * 跨 harness 实时看板 · 客户端模块（board v2）
 *
 * 设计目标：对话隔离 + 一级紧凑卡片流 + 二级全过程详情。
 * 技术约束：纯浏览器可执行 JS（无 JSX / TypeScript / 打包依赖 / iframe），
 *           全部 UI 用 const h = React.createElement 手写；样式通过动态注入的
 *           <style id="hb-v2-styles"> 提供，颜色一律取 DSH --dsw-alias-* token，
 *           明暗双主题自适应。
 *
 * 平台适配说明（重要，勿删）：
 *   当前 DSH 以 classic script 加载 client 入口（dsh-client-modules 的 lazy-CJS 模块表），
 *   且本机安装的 @deepseek-ai 包里并没有 defineClientModule 这个导出，
 *   所以这里不能写 ESM import/export（写了会直接语法报错、看板整体不加载）。
 *   折中方案：文件内自带一个 defineClientModule({ id, mount }) 适配层，
 *   mount({ React }) 返回 { inject: ['slots'], apply(ctx) }，再交给
 *   window.__ModuleLoader__.load({ id, factory }) 注册；React 走 require('react')。
 *   将来平台提供真正的 defineClientModule 时，只需把适配层换成 import，
 *   mount() 内部的组件与 slot 注册逻辑完全不用动。
 */
(function () {
  'use strict'

  /* ───────────────────────────── 常量 ───────────────────────────── */

  const MODULE_ID = '@local/harness-board'
  const TAB_ID = 'harness-board' // sidebarRightTabs.register 的 id，同时是右栏两个 slot 的 key
  const KIND = 'harness-board'
  const API = '/harness-board'
  const STYLE_ID = 'hb-v2-styles'
  const HEADERS = { 'x-harness-board': '1' }

  const LIST_POLL_BUSY_MS = 2000 // 有运行中任务时的一级列表轮询
  const LIST_POLL_IDLE_MS = 6000 // 全部结束后的降频轮询
  const DETAIL_POLL_MS = 1200 // 二级过程流增量轮询
  const MAX_ENTRIES = 4000 // 过程流最多保留的条数（超出丢弃最旧的）
  const COLLAPSE_CHARS = 420 // 单条超过该字符数默认折叠
  const COLLAPSE_LINES = 8 // 单条超过该行数默认折叠
  const PREVIEW_LINES = 4 // 一级卡片微过程预览行数上限（窄栏由 CSS 收成 3 行）

  const STATUS = {
    running: { label: '运行中', tone: 'busy' },
    done: { label: '已完成', tone: 'ok' },
    error: { label: '失败', tone: 'bad' },
    aborted: { label: '已中止', tone: 'idle' },
  }

  const HARNESS = {
    codex: { label: 'Codex', cls: 'codex' },
    claude: { label: 'Claude Code', cls: 'claude' },
    dsh: { label: 'DSH', cls: 'dsh' },
  }

  const SOURCE_FILTERS = [['all', '全部'], ['codex', 'Codex'], ['claude', 'Claude Code'], ['dsh', 'DSH']]
  const STATUS_FILTERS = [['all', '全部'], ['running', '运行中'], ['done', '已完成'], ['error', '失败/中止']]

  /* ───────────────────────────── 基础设施 ───────────────────────────── */

  /** 诊断：把客户端阶段发回 Host，写进 <labRoot>/.board-client.log。 */
  const ping = (stage, extra) => {
    try {
      const msg = encodeURIComponent(JSON.stringify(extra === undefined ? null : extra))
      fetch(API + '/ping?stage=' + encodeURIComponent(stage) + '&msg=' + msg, {
        headers: HEADERS,
        cache: 'no-store',
      }).catch(() => {})
    } catch { /* 忽略：诊断上报不影响主流程 */ }
  }

  const call = async (path) => {
    const response = await fetch(API + path, { headers: HEADERS, cache: 'no-store' })
    const body = await response.json().catch(() => ({}))
    if (!response.ok && response.status !== 400) throw new Error(body.error || 'HTTP ' + response.status)
    return body
  }

  /* ───────────────────────────── 格式化 ───────────────────────────── */

  const pad2 = (value) => (value < 10 ? '0' + value : String(value))

  /** 完整日期时间：YYYY-MM-DD HH:mm:ss（本地时区）。 */
  const fmtDateTime = (value) => {
    if (!value) return '—'
    const date = new Date(value)
    if (Number.isNaN(date.getTime())) return '—'
    return (
      date.getFullYear() + '-' + pad2(date.getMonth() + 1) + '-' + pad2(date.getDate()) +
      ' ' + pad2(date.getHours()) + ':' + pad2(date.getMinutes()) + ':' + pad2(date.getSeconds())
    )
  }

  /** 过程流里的时间戳：ISO / 日期串 → HH:mm:ss；本来就是时钟串则原样补齐。 */
  const fmtClock = (value) => {
    if (!value) return ''
    const text = String(value)
    if (/^\d{1,2}:\d{2}(:\d{2})?$/.test(text)) return text.length === 5 ? text + ':00' : text
    const date = new Date(text)
    if (!Number.isNaN(date.getTime())) {
      return pad2(date.getHours()) + ':' + pad2(date.getMinutes()) + ':' + pad2(date.getSeconds())
    }
    return text.slice(0, 19)
  }

  const fmtDuration = (ms) => {
    if (ms === null || ms === undefined || Number.isNaN(ms)) return '—'
    const total = Math.max(0, Math.round(ms / 1000))
    const hours = Math.floor(total / 3600)
    const minutes = Math.floor((total % 3600) / 60)
    const seconds = total % 60
    if (hours > 0) return hours + 'h ' + pad2(minutes) + 'm ' + pad2(seconds) + 's'
    if (minutes > 0) return minutes + 'm ' + pad2(seconds) + 's'
    return seconds + 's'
  }

  const statusMeta = (status) => STATUS[status] || { label: String(status || '未知'), tone: 'idle' }

  const harnessMeta = (item) => {
    const known = HARNESS[item && item.harness]
    const label = String((item && item.sourceLabel) || (known && known.label) || '未知')
    return { label, cls: known ? known.cls : 'other' }
  }

  const permClass = (perm) => {
    if (perm === 'full') return ' hb-chip--perm-full'
    if (perm === 'read-only') return ' hb-chip--perm-ro'
    if (perm === 'workspace') return ' hb-chip--perm-ws'
    return ''
  }

  const modelText = (item) => (item && item.model ? String(item.model) : '默认模型')

  const elapsedOf = (item, now) => {
    const started = item && item.startedAt ? new Date(item.startedAt).getTime() : NaN
    if (Number.isNaN(started)) return null
    const ended = item && item.endedAt ? new Date(item.endedAt).getTime() : NaN
    return Number.isNaN(ended) ? Math.max(0, now - started) : Math.max(0, ended - started)
  }

  const flat = (value) => String(value === null || value === undefined ? '' : value).replace(/\s+/g, ' ').trim()

  /** 剥掉日志行开头冗余的 [HH:MM:SS] 前缀：时间戳已经由外层时间列单独展示，避免双重时间戳。 */
  const stripStamp = (value) => String(value === null || value === undefined ? '' : value)
    .replace(/^\s*\[\d{1,2}:\d{2}(?::\d{2})?\]\s*/, '')

  /* ───────────────────────────── 过程流工具 ───────────────────────────── */

  /** 增量合并：pipeline 用 index 去重，subagent 用 seq 去重，保持原有对象引用（利于 memo）。 */
  const mergeEntries = (prev, incoming, isSub) => {
    const key = isSub ? 'seq' : 'index'
    const map = new Map()
    let fallback = 0
    for (const entry of prev) map.set(entry[key] === undefined ? 'p' + fallback++ : entry[key], entry)
    for (const entry of incoming) map.set(entry[key] === undefined ? 'i' + fallback++ : entry[key], entry)
    const merged = Array.from(map.values())
    if (merged.every((entry) => typeof entry[key] === 'number')) {
      merged.sort((a, b) => a[key] - b[key])
    }
    return merged.length > MAX_ENTRIES ? merged.slice(merged.length - MAX_ENTRIES) : merged
  }

  const entryKey = (entry, index) => {
    if (entry && entry.seq !== undefined && entry.seq !== null) return 's' + entry.seq
    if (entry && entry.index !== undefined && entry.index !== null) return 'i' + entry.index
    return 'k' + index
  }

  /** 折叠长输出：优先按行截断，其次按字符截断。 */
  const collapseText = (text, lines) => {
    if (lines.length > COLLAPSE_LINES) return lines.slice(0, 5).join('\n') + '\n…'
    return text.slice(0, COLLAPSE_CHARS) + '…'
  }

  /** 工具行拆出「符号 + 命令/工具名」，用于在过程流里突出显示。 */
  const splitToolHead = (text) => {
    const matched = /^(\S+)([ \t]+)([^\s(]+)/.exec(text)
    if (!matched) return null
    return { sigil: matched[1], gap: matched[2], head: matched[3], rest: text.slice(matched[0].length) }
  }

  const buildLogText = (entries, item) => {
    const head = []
    if (item) {
      head.push('# ' + String(item.title || item.id || '任务'))
      head.push('# 执行端：' + harnessMeta(item).label + ' · 模型：' + modelText(item) + ' · 权限：' + String(item.perm || '—'))
      head.push('# 开始：' + fmtDateTime(item.startedAt) + (item.endedAt ? ' · 结束：' + fmtDateTime(item.endedAt) : ''))
      head.push('')
    }
    const body = entries.map((entry) => {
      const stamp = fmtClock(entry.time)
      const label = entry.label ? String(entry.label) + ' ' : ''
      const text = stripStamp(entry.text === null || entry.text === undefined ? '' : String(entry.text))
      return '[' + (stamp || '--:--:--') + '] ' + label + '(' + String(entry.kind || 'text') + ') ' + text
    })
    return head.concat(body).join('\n')
  }

  const legacyCopy = (text) => {
    try {
      const doc = typeof document === 'undefined' ? null : document
      if (!doc || !doc.body) return false
      const area = doc.createElement('textarea')
      area.value = text
      area.setAttribute('readonly', 'readonly')
      area.style.position = 'fixed'
      area.style.top = '-9999px'
      area.style.opacity = '0'
      doc.body.appendChild(area)
      area.select()
      const ok = typeof doc.execCommand === 'function' ? !!doc.execCommand('copy') : false
      doc.body.removeChild(area)
      return ok
    } catch { return false }
  }

  /* ───────────────────────────── 样式 ───────────────────────────── */

  const CSS = `
.hb-root, .hb-entry-btn {
  --hb-codex: color-mix(in srgb, var(--dsw-alias-state-business-primary, #4d6bfe) 68%, var(--dsw-alias-state-success-primary, #2ea06a) 32%);
  --hb-claude: color-mix(in srgb, var(--dsw-alias-state-warn-primary, #d9902a) 66%, var(--dsw-alias-state-error-primary, #c0392b) 34%);
  --hb-dsh: color-mix(in srgb, var(--dsw-alias-state-done-primary, #7c5cf5) 78%, var(--dsw-alias-state-success-primary, #2ea06a) 22%);
  --hb-busy: var(--dsw-alias-state-business-primary, #4d6bfe);
  --hb-ok: var(--dsw-alias-state-success-primary, #2ea06a);
  --hb-bad: var(--dsw-alias-state-error-primary, #c0392b);
  --hb-warn: var(--dsw-alias-state-warn-primary, #d9902a);
  --hb-idle: var(--dsw-alias-state-idle-primary, #8a8f98);
  --hb-hair: var(--dsw-alias-border-l2, rgba(128, 128, 128, 0.18));
  --hb-hair-strong: var(--dsw-alias-border-l3, rgba(128, 128, 128, 0.26));
  --hb-text: var(--dsw-alias-label-primary, inherit);
  --hb-text-2: var(--dsw-alias-label-secondary, inherit);
  --hb-text-3: var(--dsw-alias-label-tertiary, inherit);
  --hb-text-4: var(--dsw-alias-label-caption, inherit);
  /* 关键可读元信息（耗时 / 开始时间）：比 tertiary 再提一档，明暗双主题都 ≥ 4.5:1。 */
  --hb-meta: color-mix(in srgb, var(--hb-text-2) 78%, transparent);
  --hb-surface: var(--dsw-alias-card-fill, transparent);
  --hb-surface-hover: var(--dsw-alias-card-fill-hover, rgba(127, 127, 127, 0.08));
  --hb-code-bg: var(--dsw-alias-markdown-code-block, rgba(127, 127, 127, 0.1));
  --hb-panel: var(--dsw-alias-bg-base, var(--dsw-alias-bg-layer-1, transparent));
  --hb-mono: var(--ds-font-family-code, ui-monospace, SFMono-Regular, Menlo, Consolas, monospace);
  --hb-r-xs: var(--dsw-radius-xs, 4px);
  --hb-r-sm: var(--dsw-radius-sm, 8px);
  --hb-r-md: var(--dsw-radius-md, 12px);
  --hb-ease: cubic-bezier(0.2, 0.7, 0.3, 1);
}

.hb-root {
  position: relative;
  display: flex;
  flex-direction: column;
  gap: 8px;
  height: 100%;
  min-height: 0;
  box-sizing: border-box;
  padding: 10px 10px 8px;
  overflow: hidden;
  font-family: var(--dsw-font-family, inherit);
  font-size: 12px;
  line-height: 1.45;
  color: var(--hb-text);
  container: hb / inline-size;
}
.hb-root *, .hb-root *::before, .hb-root *::after { box-sizing: border-box; }
.hb-root--detail { gap: 0; padding: 0; }

.hb-scroll { scrollbar-width: thin; scrollbar-color: var(--hb-hair-strong) transparent; }
.hb-scroll::-webkit-scrollbar { width: 8px; height: 8px; }
.hb-scroll::-webkit-scrollbar-track { background: transparent; }
.hb-scroll::-webkit-scrollbar-thumb {
  background: var(--hb-hair-strong);
  border: 2px solid transparent;
  border-radius: 999px;
  background-clip: content-box;
}
.hb-scroll::-webkit-scrollbar-thumb:hover { background: var(--dsw-alias-border-selected, var(--hb-hair-strong)); background-clip: content-box; }

.hb-root button { font-family: inherit; }
.hb-root :focus-visible, .hb-entry-btn:focus-visible {
  outline: 2px solid color-mix(in srgb, var(--hb-busy) 55%, transparent);
  outline-offset: 1px;
}

/* ── 一级：顶部 ── */
.hb-top { display: flex; flex-direction: column; gap: 7px; flex: 0 0 auto; min-width: 0; }
.hb-top-row { display: flex; align-items: center; gap: 8px; min-width: 0; }
.hb-title { font-size: 12.5px; font-weight: 600; letter-spacing: 0.01em; white-space: nowrap; }
.hb-counts { display: flex; align-items: center; gap: 5px; flex: 1 1 auto; min-width: 0; overflow: hidden; }
.hb-count {
  display: inline-flex; align-items: center; gap: 4px;
  height: 18px; padding: 0 7px;
  border-radius: 999px;
  background: color-mix(in srgb, var(--hb-text) 5%, transparent);
  color: var(--hb-text-3);
  font-size: 10.5px; white-space: nowrap;
  font-variant-numeric: tabular-nums;
}
.hb-count b { font-weight: 600; color: var(--hb-text-2); }
.hb-count--busy { color: color-mix(in srgb, var(--hb-busy) 88%, var(--hb-text)); background: color-mix(in srgb, var(--hb-busy) 12%, transparent); }
.hb-count--busy b, .hb-count--bad b { color: inherit; }
.hb-count--bad { color: color-mix(in srgb, var(--hb-bad) 88%, var(--hb-text)); background: color-mix(in srgb, var(--hb-bad) 10%, transparent); }

.hb-icon-btn {
  flex: 0 0 auto;
  display: inline-flex; align-items: center; justify-content: center;
  width: 22px; height: 22px; padding: 0;
  border: 1px solid transparent; border-radius: var(--hb-r-xs);
  background: transparent; color: var(--hb-text-3);
  cursor: pointer;
  transition: background-color 0.14s var(--hb-ease), color 0.14s var(--hb-ease), transform 0.08s var(--hb-ease);
}
.hb-icon-btn:hover { background: color-mix(in srgb, var(--hb-text) 7%, transparent); color: var(--hb-text); }
.hb-icon-btn:active { transform: scale(0.92); }
.hb-icon-btn.is-busy svg { animation: hb-spin 0.7s linear infinite; }
@keyframes hb-spin { to { transform: rotate(360deg); } }

.hb-filters { display: flex; flex-wrap: wrap; align-items: center; gap: 6px 8px; min-width: 0; max-width: 100%; overflow-x: hidden; }
.hb-seg {
  display: inline-flex; align-items: center; flex-wrap: wrap; gap: 2px;
  max-width: 100%; min-width: 0; padding: 2px;
  border: 1px solid var(--hb-hair); border-radius: var(--hb-r-sm);
  background: color-mix(in srgb, var(--hb-text) 4%, transparent);
}
.hb-seg-tag {
  flex: 0 0 auto; padding: 0 1px 0 4px;
  color: var(--hb-text-3); font-size: 10px; line-height: 20px; white-space: nowrap;
  user-select: none;
}
.hb-seg-btn {
  height: 20px; padding: 0 7px;
  border: 0; border-radius: calc(var(--hb-r-sm) - 3px);
  background: transparent; color: var(--hb-text-3);
  font-size: 11px; line-height: 1; white-space: nowrap;
  cursor: pointer;
  transition: background-color 0.14s var(--hb-ease), color 0.14s var(--hb-ease), box-shadow 0.14s var(--hb-ease);
}
.hb-seg-btn:hover { color: var(--hb-text); background: color-mix(in srgb, var(--hb-text) 6%, transparent); }
.hb-seg-btn[aria-pressed="true"] {
  background: var(--hb-surface); color: var(--hb-text);
  box-shadow: 0 0 0 1px var(--hb-hair), 0 1px 2px rgba(0, 0, 0, 0.08);
}

.hb-banner {
  display: flex; align-items: center; gap: 6px;
  padding: 5px 8px;
  border: 1px solid color-mix(in srgb, var(--hb-bad) 30%, transparent);
  border-radius: var(--hb-r-xs);
  background: color-mix(in srgb, var(--hb-bad) 10%, transparent);
  color: color-mix(in srgb, var(--hb-bad) 88%, var(--hb-text));
  font-size: 11px;
}

/* ── 一级：卡片流 ── */
.hb-list { flex: 1 1 auto; min-height: 0; overflow-x: hidden; overflow-y: auto; padding: 1px 2px 4px; margin: 0 -2px; }
.hb-grid { display: grid; grid-template-columns: minmax(0, 1fr); gap: 8px; align-content: start; }
@container hb (min-width: 600px) { .hb-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }

.hb-card {
  position: relative;
  display: flex; flex-direction: column; gap: 4px;
  min-width: 0; padding: 8px 10px;
  border: 1px solid var(--hb-hair); border-radius: var(--hb-r-sm);
  background: var(--hb-surface);
  text-align: left;
  cursor: pointer;
  transition: border-color 0.16s var(--hb-ease), background-color 0.16s var(--hb-ease), box-shadow 0.16s var(--hb-ease), transform 0.1s var(--hb-ease);
}
.hb-card:hover {
  border-color: var(--hb-hair-strong);
  background: var(--hb-surface-hover);
  box-shadow: 0 1px 2px rgba(0, 0, 0, 0.06), 0 6px 16px -10px rgba(0, 0, 0, 0.22);
}
.hb-card:active { transform: translateY(1px); }
.hb-card--busy { border-color: color-mix(in srgb, var(--hb-busy) 28%, var(--hb-hair)); }
.hb-card--bad { border-color: color-mix(in srgb, var(--hb-bad) 22%, var(--hb-hair)); }

.hb-card-head, .hb-card-meta { display: flex; align-items: center; gap: 5px; min-width: 0; }
.hb-spacer { flex: 1 1 auto; min-width: 0; }

.hb-status { display: inline-flex; align-items: center; gap: 5px; flex: 0 0 auto; font-size: 11px; font-weight: 500; white-space: nowrap; }
.hb-status--busy { color: color-mix(in srgb, var(--hb-busy) 90%, var(--hb-text)); }
.hb-status--ok { color: color-mix(in srgb, var(--hb-ok) 84%, var(--hb-text)); }
.hb-status--bad { color: color-mix(in srgb, var(--hb-bad) 88%, var(--hb-text)); }
.hb-status--idle { color: var(--hb-text-3); }
.hb-dot { width: 6px; height: 6px; border-radius: 50%; background: currentColor; flex: 0 0 auto; }
.hb-status--busy .hb-dot { animation: hb-breathe 1.6s ease-in-out infinite; }
/* 圆点本体始终 100% 饱和度，只让外圈光晕呼吸。 */
@keyframes hb-breathe {
  0%, 100% { box-shadow: 0 0 0 0 color-mix(in srgb, var(--hb-busy) 55%, transparent); }
  50% { box-shadow: 0 0 0 4px color-mix(in srgb, var(--hb-busy) 0%, transparent); }
}
.hb-elapsed { flex: 0 0 auto; font-size: 10.5px; color: var(--hb-meta); font-variant-numeric: tabular-nums; white-space: nowrap; }

.hb-chip {
  display: inline-flex; align-items: center; gap: 4px;
  height: 17px; min-width: 0; max-width: 100%; padding: 0 6px;
  border: 1px solid var(--hb-hair); border-radius: var(--hb-r-xs);
  background: color-mix(in srgb, var(--hb-text) 4%, transparent);
  color: var(--hb-text-2);
  font-size: 10.5px; line-height: 1; white-space: nowrap;
}
.hb-chip > span { flex: 0 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
.hb-chip--codex, .hb-chip--claude, .hb-chip--dsh { flex: 0 0 auto; font-weight: 500; }
.hb-chip--codex { color: color-mix(in srgb, var(--hb-codex) 90%, var(--hb-text)); background: color-mix(in srgb, var(--hb-codex) 13%, transparent); border-color: color-mix(in srgb, var(--hb-codex) 32%, transparent); }
.hb-chip--claude { color: color-mix(in srgb, var(--hb-claude) 90%, var(--hb-text)); background: color-mix(in srgb, var(--hb-claude) 13%, transparent); border-color: color-mix(in srgb, var(--hb-claude) 32%, transparent); }
.hb-chip--dsh { color: color-mix(in srgb, var(--hb-dsh) 90%, var(--hb-text)); background: color-mix(in srgb, var(--hb-dsh) 13%, transparent); border-color: color-mix(in srgb, var(--hb-dsh) 32%, transparent); }
.hb-chip--other { flex: 0 0 auto; }
.hb-chip--model { flex: 0 1 auto; font-family: var(--hb-mono); font-size: 10px; }
/* 权限 chip：带盾牌图标 + 语义色，和「模型名」chip 一眼可区分。 */
.hb-chip--perm { flex: 0 0 auto; gap: 3px; font-family: var(--hb-mono); font-size: 10px; }
.hb-chip--perm svg { flex: 0 0 auto; width: 10px; height: 10px; opacity: 0.85; }
.hb-chip--perm-full {
  color: color-mix(in srgb, var(--hb-bad) 92%, var(--hb-text));
  background: color-mix(in srgb, var(--hb-bad) 12%, transparent);
  border-color: color-mix(in srgb, var(--hb-bad) 34%, transparent);
}
.hb-chip--perm-ws {
  color: color-mix(in srgb, var(--hb-busy) 80%, var(--hb-text));
  background: color-mix(in srgb, var(--hb-busy) 9%, transparent);
  border-color: color-mix(in srgb, var(--hb-busy) 26%, transparent);
}
.hb-chip--perm-ro { color: var(--hb-text-3); }

.hb-card-title {
  font-size: 12.5px; font-weight: 550; line-height: 1.35;
  display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2;
  overflow: hidden; white-space: normal; word-break: break-word;
}
.hb-time { flex: 0 0 auto; margin-left: auto; font-size: 10.5px; color: var(--hb-meta); font-variant-numeric: tabular-nums; white-space: nowrap; }
/* 整张卡片可点进二级详情：头部右侧的细腻箭头，hover 时轻微右移并提亮。 */
.hb-card-go {
  flex: 0 0 auto; display: inline-flex; align-items: center;
  margin-left: 2px; color: var(--hb-text-3); font-size: 12px; line-height: 1;
  transition: transform 0.16s var(--hb-ease), color 0.16s var(--hb-ease);
}
.hb-card:hover .hb-card-go, .hb-card:focus-visible .hb-card-go { transform: translateX(2px); color: var(--hb-text); }

.hb-preview {
  display: flex; flex-direction: column; gap: 1px;
  min-width: 0; padding: 4px 7px;
  border: 1px solid color-mix(in srgb, var(--hb-hair) 60%, transparent);
  border-radius: var(--hb-r-xs);
  background: var(--hb-code-bg);
}
.hb-pv { display: flex; align-items: baseline; gap: 6px; min-width: 0; font-family: var(--hb-mono); font-size: 10.5px; line-height: 1.4; color: var(--hb-text-3); }
.hb-pv-t { flex: 0 0 auto; color: var(--hb-text-3); font-variant-numeric: tabular-nums; }
.hb-pv-x { flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.hb-pv--text .hb-pv-x, .hb-pv--tool .hb-pv-x { color: var(--hb-text-2); }
.hb-pv--thought .hb-pv-x { font-style: italic; color: var(--hb-text-3); }
.hb-pv--success .hb-pv-x { color: color-mix(in srgb, var(--hb-ok) 84%, var(--hb-text)); }
.hb-pv--error .hb-pv-x { color: color-mix(in srgb, var(--hb-bad) 88%, var(--hb-text)); }
/* 窄栏只保留最后 3 行：最早的那一行先收起来，保证最新一行永远可见。 */
@container hb (max-width: 479px) { .hb-preview .hb-pv:nth-last-child(n + 4) { display: none; } }

/* ── 空态 ── */
/* 空态占满列表高度：内容在面板垂直居中偏上（下内边距大于上内边距）。 */
.hb-empty {
  display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 6px;
  min-height: 100%; padding: 24px 16px 72px; text-align: center;
}
.hb-empty-icon { display: inline-flex; align-items: center; justify-content: center; width: 30px; height: 30px; border-radius: var(--hb-r-sm); background: color-mix(in srgb, var(--hb-text) 6%, transparent); color: var(--hb-text-3); }
.hb-empty-title { font-size: 12.5px; font-weight: 600; color: var(--hb-text-2); }
.hb-empty-text { max-width: 250px; font-size: 11px; color: var(--hb-text-3); }

/* ── 二级：吸顶导航 ── */
.hb-dhead {
  position: sticky; top: 0; z-index: 3;
  display: flex; flex-direction: column; gap: 6px;
  flex: 0 0 auto; min-width: 0;
  padding: 8px 10px;
  border-bottom: 1px solid var(--hb-hair);
  background: color-mix(in srgb, var(--hb-panel) 88%, transparent);
  backdrop-filter: blur(8px);
}
.hb-dhead-row { display: flex; align-items: center; gap: 6px; min-width: 0; }
.hb-back {
  flex: 0 0 auto;
  display: inline-flex; align-items: center; gap: 4px;
  height: 22px; padding: 0 7px 0 5px;
  border: 1px solid transparent; border-radius: var(--hb-r-xs);
  background: transparent; color: var(--hb-text-2);
  font-size: 11.5px; line-height: 1; white-space: nowrap;
  cursor: pointer;
  transition: background-color 0.14s var(--hb-ease), color 0.14s var(--hb-ease), transform 0.08s var(--hb-ease);
}
.hb-back:hover { background: color-mix(in srgb, var(--hb-text) 7%, transparent); color: var(--hb-text); }
.hb-back:active { transform: scale(0.97); }
.hb-dtitle { flex: 1 1 auto; min-width: 0; font-size: 12.5px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.hb-dtools { display: flex; flex-wrap: wrap; align-items: center; gap: 4px; min-width: 0; }
.hb-tool {
  display: inline-flex; align-items: center; gap: 4px;
  height: 22px; padding: 0 7px;
  border: 1px solid var(--hb-hair); border-radius: var(--hb-r-xs);
  background: transparent; color: var(--hb-text-2);
  font-size: 11px; line-height: 1; white-space: nowrap;
  cursor: pointer;
  transition: background-color 0.14s var(--hb-ease), border-color 0.14s var(--hb-ease), color 0.14s var(--hb-ease), transform 0.08s var(--hb-ease);
}
.hb-tool:hover { background: color-mix(in srgb, var(--hb-text) 6%, transparent); border-color: var(--hb-hair-strong); color: var(--hb-text); }
.hb-tool:active { transform: scale(0.97); }
.hb-tool[aria-pressed="true"] {
  color: color-mix(in srgb, var(--hb-busy) 90%, var(--hb-text));
  border-color: color-mix(in srgb, var(--hb-busy) 36%, transparent);
  background: color-mix(in srgb, var(--hb-busy) 10%, transparent);
}
.hb-tool--danger { color: color-mix(in srgb, var(--hb-bad) 90%, var(--hb-text)); border-color: color-mix(in srgb, var(--hb-bad) 32%, transparent); }
.hb-tool--danger:hover { background: color-mix(in srgb, var(--hb-bad) 12%, transparent); border-color: color-mix(in srgb, var(--hb-bad) 44%, transparent); color: color-mix(in srgb, var(--hb-bad) 96%, var(--hb-text)); }
.hb-tool--solid { color: var(--hb-panel); background: var(--hb-bad); border-color: transparent; }
.hb-tool--solid:hover { background: color-mix(in srgb, var(--hb-bad) 88%, var(--hb-text)); border-color: transparent; color: var(--hb-panel); }
.hb-tool[disabled] { opacity: 0.6; cursor: default; transform: none; }

/* ── 二级：元数据栏 ── */
.hb-dmeta {
  display: grid; grid-template-columns: repeat(auto-fit, minmax(132px, 1fr)); gap: 5px 10px;
  flex: 0 0 auto; min-width: 0;
  padding: 7px 10px;
  border-bottom: 1px solid var(--hb-hair);
  background: color-mix(in srgb, var(--hb-text) 2.5%, transparent);
}
.hb-kv { display: flex; flex-direction: column; gap: 1px; min-width: 0; }
.hb-kv-k { font-size: 10px; letter-spacing: 0.02em; color: var(--hb-text-3); white-space: nowrap; }
.hb-kv-v { font-size: 11px; color: var(--hb-text-2); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-variant-numeric: tabular-nums; }
.hb-kv-v--mono { font-family: var(--hb-mono); font-size: 10.5px; }
/* 工作目录：最多 2 行断词显示，保证能看清末段目录名；完整路径走 title 悬浮。 */
.hb-kv-v--wrap {
  display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2;
  white-space: normal; word-break: break-all; overflow: hidden; text-overflow: clip;
}
.hb-kv-note { margin-left: 5px; font-size: 10px; color: var(--hb-text-3); }
/* 路由理由：独立小徽章，不再裸拼在模型名后面造成粘连。 */
.hb-kv-badge {
  display: inline-block; margin-left: 6px; padding: 1px 5px;
  border-radius: var(--hb-r-xs);
  background: color-mix(in srgb, var(--hb-text) 7%, transparent);
  color: var(--hb-text-3);
  font-family: var(--dsw-font-family, inherit); font-size: 10px; line-height: 1.4; white-space: nowrap;
}
/* 模型名 + 路由徽章：徽章放不下时整体折到下一行，不被省略号吞掉。 */
.hb-kv-v--model { display: flex; flex-wrap: wrap; align-items: center; white-space: normal; overflow: visible; text-overflow: clip; }
.hb-kv-model { min-width: 0; max-width: 100%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }

/* ── 二级：全过程流 ── */
.hb-stream { flex: 1 1 auto; min-height: 120px; overflow-x: hidden; overflow-y: auto; padding: 6px 10px 12px; font-size: 11.5px; }
.hb-hint { padding: 14px 2px; font-size: 11px; color: var(--hb-text-3); }
.hb-e { display: flex; align-items: baseline; gap: 6px; min-width: 0; padding: 1px 0; border-left: 2px solid transparent; }
.hb-e-time { flex: 0 0 auto; width: 54px; text-align: right; font-family: var(--hb-mono); font-size: 10px; color: var(--hb-text-3); font-variant-numeric: tabular-nums; }
.hb-e-label { flex: 0 0 auto; display: inline-flex; align-items: center; height: 15px; padding: 0 5px; border-radius: var(--hb-r-xs); background: color-mix(in srgb, var(--hb-text) 7%, transparent); color: var(--hb-text-3); font-size: 10px; line-height: 1; white-space: nowrap; }
.hb-e-label--strong { color: var(--hb-text); background: color-mix(in srgb, var(--hb-busy) 14%, transparent); font-family: var(--hb-mono); }
.hb-e-main { flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 2px; }
.hb-e-body { min-width: 0; white-space: pre-wrap; word-break: break-word; }
.hb-e-sigil { color: var(--hb-text-3); }
.hb-e-cmd { font-weight: 600; color: var(--hb-text); }
.hb-e-more { align-self: flex-start; padding: 0; border: 0; background: transparent; color: color-mix(in srgb, var(--hb-busy) 88%, var(--hb-text)); font-size: 10.5px; cursor: pointer; }
.hb-e-more:hover { text-decoration: underline; }

.hb-e--system .hb-e-body { font-family: var(--hb-mono); font-size: 10.5px; color: var(--hb-text-3); }
.hb-e--thought { border-left-color: color-mix(in srgb, var(--hb-text) 14%, transparent); }
.hb-e--thought .hb-e-body { font-style: italic; color: var(--hb-text-3); }
.hb-e--tool, .hb-e--error { margin: 1px 0; padding: 2px 6px 2px 4px; border-radius: 0 var(--hb-r-xs) var(--hb-r-xs) 0; }
.hb-e--tool { border-left-color: color-mix(in srgb, var(--hb-busy) 48%, transparent); background: color-mix(in srgb, var(--hb-text) 3.5%, transparent); }
.hb-e--tool .hb-e-body { font-family: var(--hb-mono); font-size: 10.5px; color: var(--hb-text-2); }
.hb-e--result .hb-e-body { margin-left: 10px; padding: 2px 6px; border-radius: var(--hb-r-xs); background: var(--hb-code-bg); font-family: var(--hb-mono); font-size: 10.5px; color: var(--hb-text-3); }
.hb-e--text .hb-e-body { color: var(--hb-text); }
.hb-e--success .hb-e-body { font-weight: 500; color: color-mix(in srgb, var(--hb-ok) 86%, var(--hb-text)); }
.hb-e--error { border-left-color: var(--hb-bad); background: color-mix(in srgb, var(--hb-bad) 9%, transparent); }
.hb-e--error .hb-e-body { font-family: var(--hb-mono); font-size: 10.5px; color: color-mix(in srgb, var(--hb-bad) 90%, var(--hb-text)); }

.hb-jump {
  position: absolute; left: 50%; bottom: 14px; z-index: 4;
  display: inline-flex; align-items: center; gap: 5px;
  height: 26px; padding: 0 12px;
  border: 1px solid var(--hb-hair-strong); border-radius: 999px;
  background: var(--hb-surface); color: var(--hb-text-2);
  font-size: 11.5px; line-height: 1; white-space: nowrap;
  cursor: pointer;
  box-shadow: 0 8px 20px -10px rgba(0, 0, 0, 0.4), 0 1px 2px rgba(0, 0, 0, 0.12);
  transform: translateX(-50%);
  transition: opacity 0.16s var(--hb-ease), transform 0.16s var(--hb-ease), color 0.14s var(--hb-ease);
}
.hb-jump:hover { color: var(--hb-text); transform: translateX(-50%) translateY(-1px); }
.hb-jump.is-hidden { opacity: 0; pointer-events: none; transform: translateX(-50%) translateY(6px); }

/* ── 会话头部 / 输入框下方入口 ── */
.hb-entry-btn {
  display: inline-flex; align-items: center; gap: 5px;
  height: 24px; padding: 0 8px;
  border: 1px solid var(--hb-hair); border-radius: var(--hb-r-xs);
  background: color-mix(in srgb, var(--hb-text) 4%, transparent);
  color: var(--hb-text-2);
  font-family: var(--dsw-font-family, inherit); font-size: 12px; line-height: 1; white-space: nowrap;
  cursor: pointer;
  transition: background-color 0.14s var(--hb-ease), border-color 0.14s var(--hb-ease), color 0.14s var(--hb-ease), transform 0.08s var(--hb-ease);
}
.hb-entry-btn:hover { background: color-mix(in srgb, var(--hb-text) 8%, transparent); border-color: var(--hb-hair-strong); color: var(--hb-text); }
.hb-entry-btn:active { transform: scale(0.97); }
.hb-entry-btn svg { width: 12px; height: 12px; opacity: 0.8; }

@media (prefers-reduced-motion: reduce) {
  .hb-root *, .hb-root *::before, .hb-root *::after, .hb-entry-btn {
    animation-duration: 0.01ms !important;
    animation-iteration-count: 1 !important;
    transition-duration: 0.01ms !important;
  }
}
`

  /* ───────────────────────────── 组件（依赖 React，全部在工厂里创建） ───────────────────────────── */

  const createComponents = (React) => {
    const h = React.createElement
    const { useState, useEffect, useRef, useMemo, useCallback } = React

    const emptyBlock = (icon, title, text, action) => h('div', { className: 'hb-empty' },
      icon ? h('div', { className: 'hb-empty-icon' }, icon) : null,
      h('div', { className: 'hb-empty-title' }, title),
      text ? h('div', { className: 'hb-empty-text' }, text) : null,
      action || null)

    /** 右栏类型选择菜单里的小图标。 */
    function BoardIcon() {
      return h('svg', {
        viewBox: '0 0 16 16', width: 14, height: 14, 'aria-hidden': true,
        fill: 'none', stroke: 'currentColor', strokeWidth: 1.2, strokeLinecap: 'round', strokeLinejoin: 'round',
        style: { display: 'block' },
      },
        h('rect', { x: 1.5, y: 2, width: 13, height: 12, rx: 2 }),
        h('path', { d: 'M1.5 6h13M6 6v8' }))
    }

    const RefreshIcon = () => h('svg', {
      viewBox: '0 0 24 24', width: 13, height: 13, 'aria-hidden': true,
      fill: 'none', stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round', strokeLinejoin: 'round',
    },
      h('polyline', { points: '23 4 23 10 17 10' }),
      h('polyline', { points: '1 20 1 14 7 14' }),
      h('path', { d: 'M3.51 9a9 9 0 0 1 14.85-3.36L23 10M1 14l4.64 4.36A9 9 0 0 0 20.49 15' }))

    /** 权限范围 chip 的 10×10 单色盾牌图标：一眼把它和「模型名」chip 区分开。 */
    const PermIcon = () => h('svg', {
      viewBox: '0 0 10 10', width: 10, height: 10, 'aria-hidden': true,
      fill: 'none', stroke: 'currentColor', strokeWidth: 1.1, strokeLinecap: 'round', strokeLinejoin: 'round',
      style: { display: 'block' },
    },
      h('path', { d: 'M5 1.1 8.4 2.3v2.5c0 2.1-1.4 3.6-3.4 4.2-2-.6-3.4-2.1-3.4-4.2V2.3z' }))

    class ErrorBoundary extends React.Component {
      constructor(props) {
        super(props)
        this.state = { error: null }
      }

      static getDerivedStateFromError(error) {
        return { error }
      }

      componentDidCatch(error) {
        ping('render-error', {
          message: String((error && error.message) || error),
          stack: String((error && error.stack) || '').slice(0, 300),
        })
      }

      render() {
        if (!this.state.error) return this.props.children
        return h('div', { className: 'hb-root' },
          h('div', { className: 'hb-empty' },
            h('div', { className: 'hb-empty-title' }, '看板渲染出错'),
            h('div', { className: 'hb-empty-text' }, String((this.state.error && this.state.error.message) || this.state.error)),
            h('button', {
              type: 'button',
              className: 'hb-tool',
              onClick: () => {
                this.setState({ error: null })
                if (this.props.onReset) this.props.onReset()
              },
            }, '重试')))
      }
    }

    /** 一级卡片：状态 / 耗时 / 执行端 / 标题 / 模型 / 权限 / 完整开始时间 / 微过程预览。整卡可点。 */
    function Card(props) {
      const item = props.item
      const status = statusMeta(item.status)
      const source = harnessMeta(item)
      const title = String(item.title || '（无标题任务）')
      const perm = String(item.perm || '—')
      const model = modelText(item)
      const elapsed = elapsedOf(item, props.now)
      const preview = Array.isArray(item.preview) ? item.preview.slice(-PREVIEW_LINES) : []
      const open = () => props.onOpen(item.id)
      const onKeyDown = (event) => {
        if (event.key === 'Enter' || event.key === ' ') {
          event.preventDefault()
          open()
        }
      }
      return h('div', {
        className: 'hb-card hb-card--' + status.tone,
        role: 'button',
        tabIndex: 0,
        'aria-label': title + '，' + status.label + '，点击查看全过程',
        onClick: open,
        onKeyDown,
      },
        h('div', { className: 'hb-card-head' },
          h('span', { className: 'hb-status hb-status--' + status.tone },
            h('i', { className: 'hb-dot', 'aria-hidden': true }),
            status.label),
          h('span', { className: 'hb-elapsed', title: '已耗时' }, fmtDuration(elapsed)),
          h('span', { className: 'hb-spacer' }),
          h('span', { className: 'hb-chip hb-chip--' + source.cls, title: '执行端：' + source.label },
            h('span', null, source.label)),
          h('span', { className: 'hb-card-go', 'aria-hidden': true, title: '查看全过程' }, '›')),
        h('div', { className: 'hb-card-title', title }, title),
        h('div', { className: 'hb-card-meta' },
          h('span', { className: 'hb-chip hb-chip--model', title: '模型：' + model }, h('span', null, model)),
          h('span', { className: 'hb-chip hb-chip--perm' + permClass(item.perm), title: '权限范围：' + perm },
            h(PermIcon),
            h('span', null, perm)),
          h('span', { className: 'hb-time', title: '开始时间' }, fmtDateTime(item.startedAt))),
        h('div', { className: 'hb-preview' },
          preview.length
            ? preview.map((line, index) => h('div', { key: index, className: 'hb-pv hb-pv--' + String((line && line.kind) || 'text') },
              h('span', { className: 'hb-pv-t' }, fmtClock(line && line.time)),
              h('span', { className: 'hb-pv-x' }, flat(stripStamp(line && line.text)))))
            : h('div', { className: 'hb-pv hb-pv--system' },
              h('span', { className: 'hb-pv-x' }, item.status === 'running' ? '（等待输出…）' : '（无过程输出）'))))
    }

    /** 过程流单行：按 kind 分层着色，长输出默认折叠。 */
    function EntryRow(props) {
      const entry = props.entry || {}
      const [open, setOpen] = useState(false)
      const kind = String(entry.kind || 'text')
      const text = stripStamp(entry.text === null || entry.text === undefined ? '' : String(entry.text))
      const lines = text.split('\n')
      const long = text.length > COLLAPSE_CHARS || lines.length > COLLAPSE_LINES
      const shown = !long || open ? text : collapseText(text, lines)
      const head = kind === 'tool' && !entry.label ? splitToolHead(shown) : null
      return h('div', { className: 'hb-e hb-e--' + kind },
        h('span', { className: 'hb-e-time' }, fmtClock(entry.time)),
        entry.label
          ? h('span', { className: 'hb-e-label' + (kind === 'tool' ? ' hb-e-label--strong' : '') }, String(entry.label))
          : null,
        h('div', { className: 'hb-e-main' },
          h('div', { className: 'hb-e-body' },
            head
              ? [
                h('span', { key: 'sigil', className: 'hb-e-sigil' }, head.sigil),
                h('span', { key: 'gap' }, head.gap),
                h('b', { key: 'head', className: 'hb-e-cmd' }, head.head),
                h('span', { key: 'rest' }, head.rest),
              ]
              : shown),
          long
            ? h('button', {
              type: 'button',
              className: 'hb-e-more',
              onClick: () => setOpen(!open),
            }, open ? '收起' : '展开全部 · ' + lines.length + ' 行')
            : null))
    }

    /** 二级看板：吸顶导航 + 元数据栏 + 全量过程流（增量拉取、智能自动滚底）。 */
    function Detail(props) {
      const id = String(props.id || '')
      const isSub = id.indexOf('subagent:') === 0
      const now = props.now
      const Row = props.Row
      const [fetched, setFetched] = useState(null)
      const [entries, setEntries] = useState([])
      const [loading, setLoading] = useState(true)
      const [error, setError] = useState('')
      const [autoScroll, setAutoScroll] = useState(true)
      const [hideThought, setHideThought] = useState(false)
      const [atBottom, setAtBottom] = useState(true)
      const [copied, setCopied] = useState('')
      const [confirmStop, setConfirmStop] = useState(false)
      const [stopping, setStopping] = useState(false)
      const [nonce, setNonce] = useState(0)
      const cursorRef = useRef({ offset: 0, seq: -1 })
      const settledRef = useRef(false)
      const stickRef = useRef(true)
      const scrollerRef = useRef(null)
      const copyTimerRef = useRef(null)

      const item = fetched || props.item || null

      // 增量拉取：pipeline 用 offset，subagent 用 afterSeq；settled 后停止高频轮询。
      useEffect(() => {
        let cancelled = false
        let timer = null
        let busy = false
        const pull = async () => {
          if (busy) return
          busy = true
          try {
            const cursor = cursorRef.current
            const path = '/detail?id=' + encodeURIComponent(id) + (isSub ? '&afterSeq=' + cursor.seq : '&offset=' + cursor.offset)
            const data = await call(path)
            if (cancelled) return
            const incoming = Array.isArray(data.entries) ? data.entries : []
            if (data.item) setFetched(data.item)
            if (incoming.length) setEntries((prev) => mergeEntries(prev, incoming, isSub))
            // 游标始终推进：后端已过滤空白行，优先用 nextOffset（按行推进），否则退回 offset + 条数。
            if (isSub) {
              cursorRef.current.seq = typeof data.lastSeq === 'number' ? data.lastSeq : cursor.seq
            } else {
              cursorRef.current.offset = typeof data.nextOffset === 'number'
                ? data.nextOffset
                : (typeof data.offset === 'number' ? data.offset : cursor.offset) + incoming.length
            }
            settledRef.current = !!data.settled
            setError('')
          } catch (e) {
            if (!cancelled) setError('过程流读取失败：' + String((e && e.message) || e))
          } finally {
            busy = false
            if (!cancelled) setLoading(false)
          }
        }
        const loop = async () => {
          await pull()
          if (cancelled) return
          if (!settledRef.current) timer = setTimeout(loop, DETAIL_POLL_MS)
        }
        loop()
        return () => {
          cancelled = true
          if (timer) clearTimeout(timer)
        }
      }, [id, isSub, nonce])

      // 智能自动滚底：只有「开着自动滚底且本来就在底部」时才跟随新内容。
      useEffect(() => {
        const el = scrollerRef.current
        if (!el) return
        if (autoScroll && stickRef.current) el.scrollTop = el.scrollHeight
      }, [entries, autoScroll, hideThought])

      useEffect(() => () => {
        if (copyTimerRef.current) clearTimeout(copyTimerRef.current)
      }, [])

      const onScroll = useCallback(() => {
        const el = scrollerRef.current
        if (!el) return
        const bottom = el.scrollHeight - el.scrollTop - el.clientHeight < 28
        stickRef.current = bottom
        setAtBottom((prev) => (prev === bottom ? prev : bottom))
      }, [])

      const jumpToBottom = useCallback(() => {
        const el = scrollerRef.current
        if (el) el.scrollTop = el.scrollHeight
        stickRef.current = true
        setAtBottom(true)
        setAutoScroll(true)
      }, [])

      const visible = useMemo(
        () => (hideThought ? entries.filter((entry) => entry.kind !== 'thought') : entries),
        [entries, hideThought],
      )

      const copyLog = useCallback(async () => {
        const text = buildLogText(entries, item)
        let ok = false
        try {
          if (typeof navigator !== 'undefined' && navigator.clipboard && navigator.clipboard.writeText) {
            await navigator.clipboard.writeText(text)
            ok = true
          }
        } catch { ok = false }
        if (!ok) ok = legacyCopy(text)
        setCopied(ok ? 'ok' : 'fail')
        if (copyTimerRef.current) clearTimeout(copyTimerRef.current)
        copyTimerRef.current = setTimeout(() => setCopied(''), 1600)
      }, [entries, item])

      const stop = useCallback(async () => {
        setStopping(true)
        try {
          await call('/stop?run=' + encodeURIComponent(id))
          setConfirmStop(false)
          setNonce((value) => value + 1)
          if (props.onRefresh) props.onRefresh()
        } catch (e) {
          setError('终止失败：' + String((e && e.message) || e))
        } finally {
          setStopping(false)
        }
      }, [id, props.onRefresh])

      const status = statusMeta(item ? item.status : 'running')
      const source = harnessMeta(item || {})
      const canStop = !!(item && item.status === 'running' && item.canStop)
      const titleText = String((item && item.title) || id || '任务详情')
      const perm = String((item && item.perm) || '—')
      const elapsed = elapsedOf(item, now)

      const kv = (key, value, note, mono, wrap) => h('div', { className: 'hb-kv', key },
        h('span', { className: 'hb-kv-k' }, key),
        h('span', {
          className: 'hb-kv-v' + (mono ? ' hb-kv-v--mono' : '') + (wrap ? ' hb-kv-v--wrap' : ''),
          title: String(value) + (note ? '\n' + String(note) : ''),
        }, String(value), note ? h('span', { className: 'hb-kv-note' }, String(note)) : null))

      /** 模型 + 路由理由：decision 做成独立小徽章，不再裸拼在模型名后面造成粘连。 */
      const modelCell = (target) => {
        const decision = target && target.decision ? flat(target.decision) : ''
        const model = modelText(target)
        return h('div', { className: 'hb-kv', key: '模型' },
          h('span', { className: 'hb-kv-k' }, '模型'),
          h('span', {
            className: 'hb-kv-v hb-kv-v--mono hb-kv-v--model',
            title: model + (decision ? '\n路由：' + decision : ''),
          }, h('span', { className: 'hb-kv-model' }, model),
            decision ? h('span', { className: 'hb-kv-badge', title: '路由理由：' + decision }, decision) : null))
      }

      const isSubagent = !!(item && item.kind === 'subagent')
      const filled = (value) => value !== null && value !== undefined && String(value).trim() !== ''
      const ended = !!(item && item.endedAt)
      const metaCells = [
        kv('执行端', source.label + (isSubagent ? ' · 子智能体' : ' · 流水线')),
        modelCell(item),
        kv('权限范围', perm, '', true),
        kv('开始时间', fmtDateTime(item && item.startedAt)),
      ]
      // 已结束任务：结束时间与总耗时同时保留，不要用结束时间顶掉耗时。
      if (ended) {
        metaCells.push(kv('结束时间', fmtDateTime(item.endedAt)))
        metaCells.push(kv('总耗时', fmtDuration(elapsed)))
      } else {
        metaCells.push(kv('已耗时', fmtDuration(elapsed)))
      }
      // 子智能体的 lab / 退出码 / 工单 为空时直接省略，避免一整行 — 占位；其余类型保持字段齐全。
      const exitCode = item && item.exitCode !== null && item.exitCode !== undefined ? String(item.exitCode) : '—'
      if (!(isSubagent && !filled(item && item.exitCode))) metaCells.push(kv('退出码', exitCode, '', true))
      if (!(isSubagent && !filled(item && item.lab))) metaCells.push(kv('Lab', filled(item && item.lab) ? flat(item.lab) : '—', '', true))
      if (!(isSubagent && !filled(item && item.prompt))) metaCells.push(kv('工单', filled(item && item.prompt) ? flat(item.prompt) : '—'))
      // 工作目录：最多 2 行断词显示，完整路径走 title 悬浮，保证能看清末段目录名。
      if (item && item.cwd) metaCells.push(kv('工作目录', flat(item.cwd), '', true, true))

      return h('div', { className: 'hb-root hb-root--detail' },
        h('div', { className: 'hb-dhead' },
          h('div', { className: 'hb-dhead-row' },
            h('button', { type: 'button', className: 'hb-back', onClick: props.onBack, title: '返回一级看板' },
              h('span', { 'aria-hidden': true }, '←'), '返回'),
            h('div', { className: 'hb-dtitle', title: titleText }, titleText),
            h('span', { className: 'hb-status hb-status--' + status.tone },
              h('i', { className: 'hb-dot', 'aria-hidden': true }),
              status.label)),
          h('div', { className: 'hb-dtools' },
            h('button', {
              type: 'button',
              className: 'hb-tool',
              'aria-pressed': autoScroll ? 'true' : 'false',
              onClick: () => setAutoScroll(!autoScroll),
              title: '新内容到达时自动滚到底部',
            }, '自动滚底'),
            h('button', {
              type: 'button',
              className: 'hb-tool',
              'aria-pressed': hideThought ? 'true' : 'false',
              onClick: () => setHideThought(!hideThought),
              title: '折叠 / 展开思考过程',
            }, hideThought ? '显示思考' : '隐藏思考'),
            h('button', { type: 'button', className: 'hb-tool', onClick: copyLog, title: '复制全过程到剪贴板' },
              copied === 'ok' ? '已复制' : copied === 'fail' ? '复制失败' : '复制全过程'),
            canStop
              ? (confirmStop
                ? [
                  h('button', {
                    key: 'confirm',
                    type: 'button',
                    className: 'hb-tool hb-tool--danger hb-tool--solid',
                    onClick: stop,
                    disabled: stopping,
                  }, stopping ? '终止中…' : '确认终止'),
                  h('button', {
                    key: 'cancel',
                    type: 'button',
                    className: 'hb-tool',
                    onClick: () => setConfirmStop(false),
                    disabled: stopping,
                  }, '取消'),
                ]
                : h('button', {
                  key: 'stop',
                  type: 'button',
                  className: 'hb-tool hb-tool--danger',
                  onClick: () => setConfirmStop(true),
                  title: '终止该任务（需二次确认）',
                }, '终止'))
              : null),
          error ? h('div', { className: 'hb-banner' }, error) : null),
        h('div', { className: 'hb-dmeta' }, metaCells),
        h('div', { className: 'hb-stream hb-scroll', ref: scrollerRef, onScroll },
          visible.length
            ? visible.map((entry, index) => h(Row, { key: entryKey(entry, index), entry }))
            : h('div', { className: 'hb-hint' },
              loading ? '正在读取过程流…' : (item && item.status === 'running' ? '（等待输出…）' : '（暂无过程输出）'))),
        h('button', {
          type: 'button',
          className: 'hb-jump' + (atBottom ? ' is-hidden' : ''),
          onClick: jumpToBottom,
          'aria-hidden': atBottom ? 'true' : 'false',
          tabIndex: atBottom ? -1 : 0,
        }, '↓ 回到底部'))
    }

    /** 右栏面板主体：一级卡片流 ↔ 二级详情。 */
    function Board(props) {
      const ctx = props.ctx
      const sessionId = props.sessionId ? String(props.sessionId) : ''
      const Row = props.Row
      const [items, setItems] = useState([])
      const [counts, setCounts] = useState(null)
      const [loading, setLoading] = useState(true)
      const [error, setError] = useState('')
      const [sourceFilter, setSourceFilter] = useState('all')
      const [statusFilter, setStatusFilter] = useState('all')
      const [selectedId, setSelectedId] = useState(null)
      const [nonce, setNonce] = useState(0)
      const [now, setNow] = useState(() => Date.now())
      const [spinning, setSpinning] = useState(false)
      const spinTimerRef = useRef(null)

      useEffect(() => {
        ping('mount', { sessionId })
        // 右栏可能处于收起状态：面板已挂载但用户看不见，这里主动展开一次。
        try {
          const sidebarRight = ctx && typeof ctx.get === 'function' ? ctx.get('sidebarRight') : null
          if (sidebarRight && sidebarRight.isExpanded && !sidebarRight.isExpanded()) {
            sidebarRight.toggleExpanded()
            ping('auto-expanded', {})
          }
        } catch { /* 忽略 */ }
      }, [ctx, sessionId])

      // 切换对话：清空旧数据与二级选中态，立即拉新对话。
      useEffect(() => {
        setSelectedId(null)
        setItems([])
        setCounts(null)
        setError('')
        setLoading(!!sessionId)
      }, [sessionId])

      const hasRunning = useMemo(() => items.some((item) => item && item.status === 'running'), [items])
      const pollMs = hasRunning ? LIST_POLL_BUSY_MS : LIST_POLL_IDLE_MS

      // 对话隔离：永远带 sessionId 请求，绝不拉无作用域的全量列表。
      useEffect(() => {
        if (!sessionId) return undefined
        let cancelled = false
        let timer = null
        let busy = false
        const pull = async () => {
          if (busy) return
          busy = true
          try {
            const data = await call('?sessionId=' + encodeURIComponent(sessionId))
            if (cancelled) return
            setItems(Array.isArray(data.items) ? data.items : [])
            setCounts(data.counts && typeof data.counts === 'object' ? data.counts : null)
            setError('')
          } catch (e) {
            const message = String((e && e.message) || e)
            if (!cancelled) setError('看板连接失败：' + message)
            ping('list-error', { sessionId, message })
          } finally {
            busy = false
            if (!cancelled) setLoading(false)
          }
        }
        const loop = () => {
          pull()
          timer = setTimeout(loop, pollMs)
        }
        pull()
        timer = setTimeout(loop, pollMs)
        return () => {
          cancelled = true
          if (timer) clearTimeout(timer)
        }
      }, [sessionId, pollMs, nonce])

      // 运行中任务才需要每秒刷新耗时显示。
      useEffect(() => {
        if (!hasRunning) return undefined
        const timer = setInterval(() => setNow(Date.now()), 1000)
        return () => clearInterval(timer)
      }, [hasRunning])

      useEffect(() => () => {
        if (spinTimerRef.current) clearTimeout(spinTimerRef.current)
      }, [])

      const refresh = useCallback(() => {
        setNonce((value) => value + 1)
        setSpinning(true)
        if (spinTimerRef.current) clearTimeout(spinTimerRef.current)
        spinTimerRef.current = setTimeout(() => setSpinning(false), 450)
      }, [])

      const visible = useMemo(() => items.filter((item) => {
        if (!item) return false
        if (sourceFilter !== 'all' && item.harness !== sourceFilter) return false
        if (statusFilter === 'running' && item.status !== 'running') return false
        if (statusFilter === 'done' && item.status !== 'done') return false
        if (statusFilter === 'error' && item.status !== 'error' && item.status !== 'aborted') return false
        return true
      }), [items, sourceFilter, statusFilter])

      const selected = selectedId ? items.find((item) => item && item.id === selectedId) || null : null

      if (selectedId) {
        return h(ErrorBoundary, { onReset: () => setSelectedId(null) },
          h(Detail, {
            id: selectedId,
            item: selected,
            now,
            Row,
            onBack: () => setSelectedId(null),
            onRefresh: refresh,
          }))
      }

      const total = counts && typeof counts.total === 'number' ? counts.total : items.length
      const running = counts && typeof counts.running === 'number'
        ? counts.running
        : items.filter((item) => item && item.status === 'running').length
      const bad = counts && typeof counts.error === 'number'
        ? counts.error + (typeof counts.aborted === 'number' ? counts.aborted : 0)
        : items.filter((item) => item && (item.status === 'error' || item.status === 'aborted')).length

      const seg = (group, label, tag, options, value, onChange) => h('div', { className: 'hb-seg', role: 'group', 'aria-label': label },
        tag ? h('span', { className: 'hb-seg-tag', 'aria-hidden': true }, tag) : null,
        options.map((option) => h('button', {
          key: group + option[0],
          type: 'button',
          className: 'hb-seg-btn',
          'aria-pressed': value === option[0] ? 'true' : 'false',
          onClick: () => onChange(option[0]),
        }, option[1])))

      const header = h('div', { className: 'hb-top' },
        h('div', { className: 'hb-top-row' },
          h('span', { className: 'hb-title' }, '跨 harness 看板'),
          h('div', { className: 'hb-counts' },
            h('span', { className: 'hb-count' }, '总计 ', h('b', null, String(total))),
            h('span', { className: 'hb-count' + (running ? ' hb-count--busy' : '') }, '运行中 ', h('b', null, String(running))),
            bad ? h('span', { className: 'hb-count hb-count--bad' }, '失败/中止 ', h('b', null, String(bad))) : null),
          h('button', {
            type: 'button',
            className: 'hb-icon-btn' + (spinning ? ' is-busy' : ''),
            onClick: refresh,
            title: '立即刷新',
            'aria-label': '立即刷新',
          }, h(RefreshIcon))),
        // 当前对话没有任何任务时不显示筛选栏：没有可筛的东西。
        items.length
          ? h('div', { className: 'hb-filters' },
            seg('src', '按执行端筛选', '执行端', SOURCE_FILTERS, sourceFilter, setSourceFilter),
            seg('st', '按状态筛选', '状态', STATUS_FILTERS, statusFilter, setStatusFilter))
          : null,
        error ? h('div', { className: 'hb-banner' }, error) : null)

      let body
      if (!sessionId) {
        body = emptyBlock(h(BoardIcon), '打开一个对话开始监控', '看板只显示当前对话派出的 Codex / Claude Code / DSH 任务。')
      } else if (loading && !items.length) {
        body = emptyBlock(null, '正在读取当前对话的任务…', '')
      } else if (!items.length) {
        body = emptyBlock(h(BoardIcon), '当前对话无任务', '当前对话还没有派出的任务。派出 Codex / Claude Code / DSH 任务后，这里会实时显示运行状态与过程。')
      } else if (!visible.length) {
        body = emptyBlock(h(BoardIcon), '筛选无匹配结果', '当前筛选条件下没有匹配的任务，放宽筛选或重置后即可看到全部任务。',
          h('button', {
            type: 'button',
            className: 'hb-tool',
            onClick: () => { setSourceFilter('all'); setStatusFilter('all') },
          }, '重置筛选'))
      } else {
        body = h('div', { className: 'hb-grid' },
          visible.map((item) => h(Card, { key: item.id, item, now, onOpen: setSelectedId })))
      }

      return h(ErrorBoundary, { onReset: () => setSelectedId(null) },
        h('div', { className: 'hb-root' },
          header,
          h('div', { className: 'hb-list hb-scroll' }, body)))
    }

    /** 会话头部 / 输入框下方的小入口：打开并展开右栏看板。 */
    function BoardButton(props) {
      const open = useCallback(() => {
        const attempt = () => {
          const ctx = props.ctx
          const sessionId = props.sessionId
          const sidebarRight = ctx && typeof ctx.get === 'function' ? ctx.get('sidebarRight') : null
          if (!sidebarRight) throw new Error('sidebarRight missing')
          if (sidebarRight.isExpanded && !sidebarRight.isExpanded()) sidebarRight.toggleExpanded()
          sidebarRight.openTabIn(sessionId, KIND, {})
        }
        try {
          attempt()
          ping('header-open', { sessionId: String(props.sessionId) })
        } catch (error) {
          // 标签类型可能还没注册好：稍等再试一次，并把失败原因记下来。
          ping('header-open-error', { message: String((error && error.message) || error) })
          setTimeout(() => {
            try {
              attempt()
              ping('header-open-retry-ok', {})
            } catch { /* 放弃 */ }
          }, 500)
        }
      }, [props.ctx, props.sessionId])
      return h('button', {
        type: 'button',
        className: 'hb-entry-btn',
        onClick: open,
        title: '打开跨 harness 看板（当前对话的 Codex / Claude Code / DSH 任务）',
      }, h(BoardIcon), h('span', null, '看板'))
    }

    return { Board, BoardButton, BoardIcon, Card, Detail, EntryRow, ErrorBoundary }
  }

  /* ───────────────────────────── 模块入口 ───────────────────────────── */

  const defineClientModule = (definition) => {
    const scope = typeof globalThis !== 'undefined' ? globalThis : (typeof window !== 'undefined' ? window : null)
    const loader = scope && scope.__ModuleLoader__
    if (!loader || typeof loader.load !== 'function') return definition
    loader.load({
      id: definition.id,
      factory(require) {
        return definition.mount({ React: require('react') })
      },
    })
    return definition
  }

  defineClientModule({
    id: MODULE_ID,
    mount({ React }) {
      const h = React.createElement
      const { Board, BoardButton, BoardIcon, EntryRow } = createComponents(React)

      const Row = typeof React.memo === 'function' ? React.memo(EntryRow) : EntryRow
      const PanelBoard = (props) => h(Board, Object.assign({}, props, { Row }))

      const report = (stage, error) => ping(stage, {
        message: String((error && error.message) || error),
        stack: String((error && error.stack) || '').slice(0, 300),
      })

      return {
        // 只声明真正必须的服务，其余用 ctx.get 探测：避免某个服务缺失时插件静默挂起。
        inject: ['slots'],
        apply(ctx) {
          ping('apply-start', {})
          const tried = {}

          // 样式：动态注入，卸载时移除。
          try {
            ctx.effect(() => {
              const doc = typeof document === 'undefined' ? null : document
              if (!doc || !doc.head) return undefined
              const stale = doc.getElementById(STYLE_ID)
              if (stale && stale.parentNode) stale.parentNode.removeChild(stale)
              const style = doc.createElement('style')
              style.id = STYLE_ID
              style.textContent = CSS
              doc.head.appendChild(style)
              return () => {
                if (style.parentNode) style.parentNode.removeChild(style)
              }
            }, 'harness-board: styles')
            tried.styles = 'ok'
          } catch (error) { tried.styles = String((error && error.message) || error); report('styles-error', error) }

          // 关键：sidebarRightTabs 可能在插件 apply 之后才由 sidebar-right 注册，
          // 必须等它就绪，否则标签类型永远注册不上（点按钮会报
          // "no tab type is registered as harness-board"，面板也就再也打不开）。
          const registerKind = (scoped) => {
            try {
              const tabs = scoped.get('sidebarRightTabs')
              if (!tabs) throw new Error('sidebarRightTabs still missing')
              scoped.effect(() => tabs.register({
                id: TAB_ID,
                kind: KIND,
                multiple: false,
                priority: 'builtin',
                title: () => '跨 harness 看板',
                guide: [{
                  id: 'board',
                  order: 30,
                  title: () => '跨 harness 看板',
                  description: () => '实时查看当前对话派出的 Codex / Claude Code / DSH 任务',
                  icon: BoardIcon,
                }],
              }), 'harness-board: kind')
              tried.kind = 'ok'
              ping('kind-ready', {})
            } catch (error) {
              tried.kind = String((error && error.message) || error)
              report('kind-error', error)
            }
          }

          if (typeof ctx.inject === 'function') {
            ctx.inject(['sidebarRightTabs'], registerKind)
          } else {
            // 兜底：老版本没有 ctx.inject 时轮询等待。
            let attempts = 0
            const timer = setInterval(() => {
              attempts += 1
              if (ctx.get('sidebarRightTabs')) { clearInterval(timer); registerKind(ctx) } else if (attempts > 40) { clearInterval(timer); report('kind-timeout', new Error('sidebarRightTabs never appeared')) }
            }, 250)
            ctx.effect(() => () => clearInterval(timer), 'harness-board: kind-poll')
          }

          // 快捷键注册在 Web 端被 ShortcutRegistry 拒绝（Unsupported Web shortcut），
          // 这里不做快捷键，入口改为会话头部按钮 + 输入框下方药丸 + 右栏标签页。
          tried.shortcut = 'skipped'

          try {
            ctx.effect(() => ctx.slots.inject('sidebar.right.pane.tab', () => ctx.slots.register(
              { name: 'sidebar.right.pane.tab', key: TAB_ID, inject: (() => ({ ctx })) },
              PanelBoard,
            )), 'harness-board: body')
            tried.body = 'ok'
          } catch (error) { tried.body = String((error && error.message) || error); report('body-error', error) }

          try {
            ctx.effect(() => ctx.slots.inject('sidebar.right.pane.tab.title', () => ctx.slots.register(
              { name: 'sidebar.right.pane.tab.title', key: TAB_ID },
              () => h('span', { style: { fontSize: 11 } }, '跨 harness 看板'),
            )), 'harness-board: title')
            tried.title = 'ok'
          } catch (error) { tried.title = String((error && error.message) || error); report('title-error', error) }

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
          } catch (error) { tried.header = String((error && error.message) || error); report('header-error', error) }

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
          } catch (error) { tried.dock = String((error && error.message) || error); report('dock-error', error) }

          ping('apply-done', tried)
        },
      }
    },
  })
})()
