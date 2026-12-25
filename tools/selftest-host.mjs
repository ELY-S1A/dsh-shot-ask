// ============================================================================
// selftest-host.mjs —— 不用 DSH，用假 ctx 跑一遍宿主半边（验多张模式的投递）
// ----------------------------------------------------------------------------
// 验：
//   ① {"mode":"batch","shots":[a,b,c]} → 一条消息，提示词列出 3 张并要求逐张读
//   ② 老协议 'region' 仍然正常（单张）
//   ③ 越界路径（不在数据目录下）会被丢弃
// 用法：在包根执行 node tools/selftest-host.mjs
// ⚠️ 路径里含中文时 node 的 fileURLToPath/import() 会二次编码，所以本脚本用 cwd 定位包根，
//    并且请从**纯英文路径**的副本里跑（工作区路径含中文）。
// ============================================================================
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

const pkgDir = path.resolve(process.cwd())
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsa-host-'))
process.env.DSH_HOME = tmp
process.env.DSHW_SHOT_AUTO_START_BALL = '0'
process.env.DSHW_SHOT_ASK_SESSION = ''
const dataDir = path.join(tmp, 'shot-ask')
fs.mkdirSync(dataDir, { recursive: true })
const sid = 'session-selftest'
fs.writeFileSync(path.join(dataDir, 'sessions.json'), JSON.stringify({
  at: Date.now(), items: [{ id: sid, title: '自检会话', ws: 'ws', cwd: tmp }],
}))
fs.writeFileSync(path.join(dataDir, 'ask.target'), sid)

const delivered = []
const toolsReg = { def: null }
const ctx = {
  get(name) {
    if (name === 'webServer') return { register: () => () => {} }
    if (name === 'agents') return { get: () => ({ followup: (m) => { delivered.push(m) } }) }
    if (name === 'sessionController') return { resolveAgent: async () => null }
    if (name === 'tools') return { register: (def) => { toolsReg.def = def; return () => {} } }
    return undefined
  },
}
const root = {
  on() {},
  effect(fn) { try { fn() } catch (e) {} },
  inject(names, cb) { cb(ctx) },
  get(name) { return ctx.get(name) },
}

const mod = await import(pathToFileURL(path.join(pkgDir, 'lib', 'index.js')).href)
mod.default.apply(root)
await new Promise((r) => setTimeout(r, 400))

const png = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0, 0, 0, 0])
const shots = [1, 2, 3].map((i) => {
  const p = path.join(dataDir, '_ask-batch-test-' + i + '.png')
  fs.writeFileSync(p, png)
  return p
})
// 越界路径（应被丢弃）
const evil = path.join(os.tmpdir(), 'evil-outside.png')
fs.writeFileSync(evil, png)

fs.writeFileSync(path.join(dataDir, 'ask.request'),
  JSON.stringify({ mode: 'batch', shots: [...shots, evil] }))
await new Promise((r) => setTimeout(r, 800))

// 再发一个老的单张协议，确认没被改坏
fs.writeFileSync(path.join(dataDir, '_ask.png'), png)
fs.writeFileSync(path.join(dataDir, 'ask.request'), 'region')
await new Promise((r) => setTimeout(r, 800))

// P0-B：模型调用 shot_answer，宿主把 text 写进 answer-path 记录的那个文件
let toolRes = null
if (toolsReg.def) {
  try {
    toolRes = await toolsReg.def.execute({ text: '自检答案' }, { agent: { id: sid } })
  } catch (e) {
    toolRes = { error: String((e && e.message) || e) }
  }
}
let ansFile = ''
try { ansFile = fs.readFileSync(path.join(dataDir, 'answer-path'), 'utf8').trim() } catch {}

const results = []
const ok = (name, cond) => { results.push(cond); console.log((cond ? 'PASS  ' : 'FAIL  ') + name) }

console.log('== 投递数 =', delivered.length, '(期望 2：一条多张 + 一条单张)')
ok('投递 2 条', delivered.length === 2)
const batchText = delivered[0] ? String(delivered[0].content[0].text) : ''
const singleText = delivered[1] ? String(delivered[1].content[0].text) : ''
ok('多张那条提到 3 张', batchText.includes('连着截了 3 张'))
ok('多张那条列出 3 个路径', shots.every((p) => batchText.includes(p)))
ok('多张那条要求逐张读完', batchText.includes('全部逐张读完'))
ok('越界路径被丢弃', !batchText.includes(evil))
ok('多张那条仍有回传提示', batchText.includes('[悬浮球回传]'))
ok('单张那条走 region 老协议', singleText.includes('这是截图文件') && singleText.includes('_ask.png'))
ok('提示词要求用 shot_answer 提交', batchText.includes('shot_answer') && singleText.includes('shot_answer'))
ok('提示词保留写文件兜底路径', singleText.includes('shot-answer.txt'))
ok('shot_answer 工具已注册', !!toolsReg.def && toolsReg.def.name === 'shot_answer')
ok('shot_answer 返回 ok', !!(toolRes && toolRes.ok === true))
ok('shot_answer 写入了答案文件', fs.existsSync(ansFile) && fs.readFileSync(ansFile, 'utf8') === '自检答案')

console.log('\n== 多张那条提示词（截断 400 字） ==')
console.log(batchText.slice(0, 400))
console.log('\nRESULT:', results.every(Boolean) ? 'PASS' : 'FAIL')
fs.rmSync(tmp, { recursive: true, force: true })
process.exit(results.every(Boolean) ? 0 : 1)
