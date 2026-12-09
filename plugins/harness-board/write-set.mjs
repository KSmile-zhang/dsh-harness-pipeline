import path from 'node:path'
import { lstatSync, realpathSync, statSync } from 'node:fs'
import { execFileSync } from 'node:child_process'

const key = p => process.platform === 'win32' ? p.toLowerCase() : p
const contains = (a, b) => a === '.' || a === b || b.startsWith(a + '/')

function targetPath(target) {
  const missing = []
  for (;;) {
    try { lstatSync(target); break } catch (error) {
      if (error.code !== 'ENOENT') throw error
    }
    const parent = path.dirname(target)
    if (parent === target) throw new Error('Missing root')
    missing.push(path.basename(target))
    target = parent
  }
  // A dangling link exists: fail rather than treating it as a new file.
  const resolved = realpathSync.native(target)
  if (missing.length && !statSync(resolved).isDirectory()) throw new Error('Invalid ancestor')
  return path.join(resolved, ...missing.reverse())
}

export function writeScope(cwd, declared, files) {
  try { cwd = realpathSync.native(cwd) } catch { /* start validates cwd */ }
  let root = cwd, common = cwd
  try {
    const [gitDir, topLevel] = execFileSync('git', ['-C', root, 'rev-parse', '--path-format=absolute', '--git-common-dir', '--show-toplevel'],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], windowsHide: true }).trimEnd().split(/\r?\n/)
    common = realpathSync.native(gitDir)
    root = realpathSync.native(topLevel)
  } catch { /* non-Git cwd is its own namespace */ }
  const scope = { repository: key(path.resolve(common)) }
  if (declared === undefined && files === undefined) return scope // old client, no declaration
  const paths = []
  if (declared === true && Array.isArray(files)) {
    for (const file of files) {
      if (typeof file !== 'string' || !file.trim() || /[\x00-\x1f:*?<>"|]/.test(file) ||
          file.split(/[\\/]/).some(s => s !== '.' && s !== '..' && /[. ]$/.test(s))) { paths.length = 0; break }
      let rel
      try { rel = path.relative(root, targetPath(path.resolve(cwd, file))) }
      catch { paths.length = 0; break }
      if (rel === '..' || rel.startsWith('..' + path.sep) || path.isAbsolute(rel)) { paths.length = 0; break }
      paths.push(key(rel.split(path.sep).join('/') || '.'))
    }
  }
  return { ...scope, writeSetDeclared: paths.length > 0, writeSet: [...new Set(paths)] }
}

export function holdsRun(run) {
  if (run.status === 'running') return true
  if (run.status !== 'interrupted' || run.readOnlyInstruction || run.perm === 'read-only' ||
      !Number.isSafeInteger(run.pid) || run.pid <= 0) return false
  // PID reuse may conservatively retain the reservation until the replacement exits.
  try { process.kill(run.pid, 0); return true } catch (error) { return error.code !== 'ESRCH' }
}

export function writeConflict(next, runs) {
  if (next.readOnlyInstruction || next.perm === 'read-only') return
  for (const run of runs) {
    if (run.readOnlyInstruction || run.perm === 'read-only' || !holdsRun(run)) continue
    if (next.repository !== (run.repository ?? writeScope(run.cwd).repository)) continue
    const conflict = { code: 'WRITE_SET_CONFLICT', runId: run.id, cwd: run.cwd }
    if (!run.writeSetDeclared || !run.writeSet?.length || !next.writeSetDeclared) {
      return { ...conflict, error: `Undeclared write set: declare targets or run serially with ${run.id} (${run.cwd})` }
    }
    for (const file of next.writeSet) for (const existing of run.writeSet) {
      if (contains(file, existing) || contains(existing, file)) {
        return { ...conflict, file, existing, error: `${file} overlaps ${existing} in ${run.id} (${run.cwd})` }
      }
    }
  }
}
