import fs from 'node:fs';
import path from 'node:path';

const types = new Map(Object.entries({
  '.png': 'png', '.jpg': 'jpeg', '.jpeg': 'jpeg', '.gif': 'gif', '.webp': 'webp',
}));
const signatures = { png: /^89504e470d0a1a0a/, jpeg: /^ffd8ff/, gif: /^474946383[79]61/, webp: /^52494646.{8}57454250/ };

function imageBlock(root, name) {
  if (!name || path.win32.isAbsolute(name) || /[:\x00-\x1f]/.test(name) || name.split(/[\\/]/).includes('..')) {
    throw new Error(`expected a lab-relative image path without '..': ${JSON.stringify(name)}`);
  }
  const type = types.get(path.extname(name).toLowerCase());
  if (!type) throw new Error(`unsupported image extension: ${name}`);
  const file = fs.realpathSync.native(path.resolve(root, name));
  const rel = path.relative(root, file);
  if (rel === '..' || rel.startsWith(`..${path.sep}`) || path.isAbsolute(rel)) throw new Error(`outside lab: ${name}`);
  if (!fs.statSync(file).isFile()) throw new Error(`not a regular file: ${name}`);
  const bytes = fs.readFileSync(file);
  if (!signatures[type].test(bytes.subarray(0, 12).toString('hex'))) throw new Error(`image signature does not match extension: ${name}`);
  return { type: 'image', source: { type: 'base64', media_type: `image/${type}`, data: bytes.toString('base64') } };
}

export function visionInput(prompt, labDir, agent, resume) {
  const names = Array.from(prompt.matchAll(/^[\t \uFEFF]*DSH_VISION_IMAGE:([^\r\n]*)/gm), m => m[1].trim());
  if (!names.length) return null;
  if (agent !== 'claude') throw new Error(`unsupported agent ${agent}; image input requires claude`);
  const root = fs.realpathSync.native(labDir);
  const content = [{ type: 'text', text: prompt }];
  for (const name of names) {
    content.push({ type: 'text', text: `The following image is from lab-relative path ${JSON.stringify(name)}:` }, imageBlock(root, name));
  }
  return JSON.stringify({ type: 'user', session_id: resume || '', parent_tool_use_id: null, message: { role: 'user', content } }) + '\n';
}
