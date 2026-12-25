// ============================================================================
// dsh-shot-ask · 宿主半区（lib/index.js）
// ----------------------------------------------------------------------------
// 职责：
//   · 看 $DSH_HOME\shot-ask\ask.request（桌面端 shot-hud.ps1 写），解析目标会话，
//     把「提示词 + 截图绝对路径 + 回传文件路径」作为一条 user 消息 followup 给目标会话。
//   · 维护 sessions.json（给 HUD 的选择框用）、shot-state.json、answer-path。
//   · 拉起 / 停掉桌宠 HUD（shot-hud.ps1）。
//   · 注册 /dsh-shot-ask/* 下的几个 HTTP 路由（可选入口，带信任栅栏）。
//
// 协议文件（全部在 DATA_DIR 下，UTF-8 无 BOM）：
//   ask.request  HUD→宿主   'region' | 'noshot' | 'shot' | {"mode":"batch","shots":[...]}
//   _ask.png     HUD→宿主   单张选区截图（老协议 'region' 直接用它）
//   _ask-batch-*.png HUD→宿主 批量模式的各张截图
//   ask.text     HUD→宿主   可选补充文字（宿主读完删）
//   ask.target   HUD→宿主   用户选的会话 id
//   sessions.json 宿主→HUD  {at, items:[{id,cwd,ws,title,depth,updatedAt}]}
//   answer-path  宿主→HUD   本轮答案文件（绝对路径）
//   shot-state.json 宿主→HUD {text,kind,ruleId,at}；kind=ask-failed 时 HUD 提前结束等待
//   shot-hud.pid HUD→宿主   HUD 进程 PID
//   stop.flag    宿主→HUD   时间戳；HUD 定时器读到后优雅关闭
//   sessions.want HUD→宿主  一次性刷新信号（宿主删掉并立刻重 dump）
//   shot-host.log 宿主写；shot-hud.log HUD 写
// ============================================================================
import fs from 'node:fs'
import path from 'node:path'
import { spawn, spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import {
  DSH_HOME,
  DATA_DIR,
  CONFIG_FILE,
  DEFAULTS,
  CONFIG,
  loadConfig,
  explainConfig,
} from './config.js'

// ---------------------------------------------------------------------------
// 常量
// ---------------------------------------------------------------------------
const PLUGIN_NAME = 'dsh-shot-ask'
const MODULE_LOADED_AT = Date.now()
const PKG_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')

function readPkgVersion() {
  try {
    const j = JSON.parse(fs.readFileSync(path.join(PKG_ROOT, 'package.json'), 'utf8').replace(/^\uFEFF/, ''))
    if (j && typeof j.version === 'string' && j.version) return j.version
  } catch {}
  return '0.4.6'
}
const PKG_VERSION = readPkgVersion()

const ASK_REQUEST = path.join(DATA_DIR, 'ask.request')
const ASK_TEXT = path.join(DATA_DIR, 'ask.text')
const ASK_TARGET = path.join(DATA_DIR, 'ask.target')
const SHOT_FILE = path.join(DATA_DIR, '_ask.png')
const SESSIONS_FILE = path.join(DATA_DIR, 'sessions.json')
const SESSIONS_WANT = path.join(DATA_DIR, 'sessions.want')
const ANSWER_PATH_FILE = path.join(DATA_DIR, 'answer-path')
const STATE_FILE = path.join(DATA_DIR, 'shot-state.json')
const PID_FILE = path.join(DATA_DIR, 'shot-hud.pid')
const STOP_FILE = path.join(DATA_DIR, 'stop.flag')
const HOST_LOG = path.join(DATA_DIR, 'shot-host.log')
const HUD_LOG = path.join(DATA_DIR, 'shot-hud.log')
const SHOT_FULL_SCRIPT = path.join(PKG_ROOT, 'assets', 'shot-full.ps1')
const HUD_SCRIPT = path.join(PKG_ROOT, 'assets', 'shot-hud.ps1')

const PROJ_CACHE_DIR = path.join(DSH_HOME, 'storages', 'session_projcache', 'sessions')
const WORKSPACE_FILE = path.join(DSH_HOME, 'storages', 'workspace.json')
const BOT_STATE_FILE = path.join(DSH_HOME, 'bot', 'state.json')

const ROUTE_PREFIX = '/dsh-shot-ask'
const WRITE_METHODS = new Set(['POST', 'PUT', 'PATCH', 'DELETE'])

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------
function ensureDir(dir) {
  try {
    fs.mkdirSync(dir, { recursive: true })
    return true
  } catch {
    return false
  }
}

function errMsg(e) {
  if (e === null || e === undefined) return 'unknown error'
  if (typeof e === 'string') return e
  if (typeof e === 'object' && typeof e.message === 'string' && e.message) return e.message
  try {
    return String(e)
  } catch {
    return 'unknown error'
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function hostLog(msg) {
  try {
    ensureDir(DATA_DIR)
    fs.appendFileSync(HOST_LOG, new Date().toISOString() + ' ' + String(msg) + '\n', 'utf8')
  } catch {
    // 日志失败绝不影响主流程
  }
}

// ---------------------------------------------------------------------------
// v0.5.0 改名（数据目录 pet → shot-ask）的一次性迁移。
// 旧目录整个搬过来，再把几个带旧前缀的文件名改掉；hud.json / config.json /
// ask.target / sessions.json 等文件名没变，直接保留。
// ---------------------------------------------------------------------------
function migrateLegacyData() {
  try {
    const legacyDir = path.join(DSH_HOME, 'pet')
    if (legacyDir !== DATA_DIR && !fs.existsSync(DATA_DIR) && fs.existsSync(legacyDir)) {
      try {
        fs.renameSync(legacyDir, DATA_DIR)
      } catch (e) {
        hostLog('迁移旧数据目录失败：' + errMsg(e))
        return
      }
    }
    if (!fs.existsSync(DATA_DIR)) return
    const pairs = [
      ['pet-state.json', 'shot-state.json'],
      ['pet-ball.pid', 'shot-hud.pid'],
      ['pet-host.log', 'shot-host.log'],
      ['pet-ball.log', 'shot-hud.log'],
    ]
    for (const [a, b] of pairs) {
      const pa = path.join(DATA_DIR, a)
      const pb = path.join(DATA_DIR, b)
      try {
        if (fs.existsSync(pa) && !fs.existsSync(pb)) fs.renameSync(pa, pb)
      } catch {}
    }
  } catch {}
}

// 原子写：先写临时文件再 rename，HUD 轮询时不会读到半截 JSON；失败退化为直接写
function writeFileAtomic(file, text) {
  try {
    ensureDir(path.dirname(file))
    const tmp = file + '.tmp-' + process.pid + '-' + Math.random().toString(36).slice(2, 8)
    try {
      fs.writeFileSync(tmp, text, 'utf8')
      fs.renameSync(tmp, file)
    } catch {
      try { fs.unlinkSync(tmp) } catch {}
      fs.writeFileSync(file, text, 'utf8')
    }
    return true
  } catch {
    return false
  }
}

function writeJsonFile(file, obj) {
  let text
  try {
    text = JSON.stringify(obj)
  } catch {
    return false
  }
  return writeFileAtomic(file, text)
}

function readTextTrim(file) {
  try {
    return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '').trim()
  } catch {
    return ''
  }
}

function readTextFile(file) {
  try {
    return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '')
  } catch {
    return ''
  }
}

function readSessionsItems() {
  try {
    const j = JSON.parse(fs.readFileSync(SESSIONS_FILE, 'utf8').replace(/^\uFEFF/, ''))
    return j && Array.isArray(j.items) ? j.items : []
  } catch {
    return []
  }
}

function bareId(id) {
  return String(id === null || id === undefined ? '' : id).trim().replace(/^session-/, '')
}

// 会话 id 的候选写法：原样 + 带/不带 session- 前缀的另一种。
// 只用于 lookup 兜底（先试原样）；ask.target 校验 / 答案路径也兼容两种写法。
function idCandidates(id) {
  const s = String(id === null || id === undefined ? '' : id).trim()
  const out = []
  if (!s) return out
  out.push(s)
  if (s.startsWith('session-')) {
    const b = s.replace(/^session-/, '')
    if (b && !out.includes(b)) out.push(b)
  } else {
    const p = 'session-' + s
    if (!out.includes(p)) out.push(p)
  }
  return out
}

// 工作区路径归一化：反斜杠→斜杠、去尾斜杠、小写
function normPath(p) {
  return String(p === null || p === undefined ? '' : p)
    .replace(/\\/g, '/')
    .replace(/\/+$/, '')
    .toLowerCase()
}

function toMs(v) {
  if (typeof v === 'number') return Number.isFinite(v) ? v : 0
  if (typeof v === 'string') {
    const s = v.trim()
    if (!s) return 0
    const n = Number(s)
    if (Number.isFinite(n)) return n
    const t = Date.parse(s)
    if (Number.isFinite(t)) return t
  }
  return 0
}

function stringVal(v) {
  if (typeof v === 'string') return v
  if (typeof v === 'number' || typeof v === 'boolean') return String(v)
  if (v && typeof v === 'object') {
    for (const k of ['title', 'text', 'name', 'value']) {
      if (typeof v[k] === 'string') return v[k]
    }
  }
  return ''
}

function safeGet(ctx, name) {
  try {
    if (ctx && typeof ctx.get === 'function') return ctx.get(name)
  } catch {}
  try {
    if (ctx && ctx[name] !== undefined) return ctx[name]
  } catch {}
  return undefined
}

// 统一的 root.effect 注册（兼容 fake root：立即调用 fn，忽略返回的清理函数）
function effectRoot(root, fn) {
  try {
    if (root && typeof root.effect === 'function') root.effect(fn)
    else fn()
  } catch (e) {
    hostLog('effect 注册失败：' + errMsg(e))
  }
}

// ---------------------------------------------------------------------------
// 模块状态
// ---------------------------------------------------------------------------
let rootRef = null
let startedAt = 0
let setupDone = false
let serviceReady = false
let registeredRoutes = []
let disposers = []
let lastDumpSig = ''
let dumpChain = Promise.resolve()
let projCacheFiles = new Map() // file -> { mtimeMs, size, info }
let workspaceCache = { key: '', info: null }
let llmPromise = null
let hudStarting = null
const askInFlight = new Map() // key -> Promise
// P0-B：shot_answer 工具回传。doAskInner 在投递前写入；工具 execute 时按 sessionId 取。
const pendingShotAnswers = new Map() // sessionId/bareId -> { path, at }
let shotAnswerToolRegistered = false
let shotAnswerDisposer = null

// ---------------------------------------------------------------------------
// 状态文件
// ---------------------------------------------------------------------------
function writeState(text, kind) {
  try {
    ensureDir(DATA_DIR)
    const obj = {
      text: String(text || ''),
      kind: kind || 'info',
      ruleId: null,
      at: Date.now(),
    }
    return writeFileAtomic(STATE_FILE, JSON.stringify(obj))
  } catch {
    return false
  }
}

function readStateFile() {
  try {
    const j = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8').replace(/^\uFEFF/, ''))
    if (j && typeof j === 'object') {
      return {
        text: String(j.text === null || j.text === undefined ? '' : j.text),
        kind: String(j.kind || 'idle'),
        ruleId: j.ruleId === undefined ? null : j.ruleId,
        at: toMs(j.at),
      }
    }
  } catch {}
  return { text: '', kind: 'idle', ruleId: null, at: 0 }
}

// ---------------------------------------------------------------------------
// 会话列表：投影缓存 + workspace.json
// ---------------------------------------------------------------------------
function rowVal(rows, name) {
  if (!rows || typeof rows !== 'object') return undefined
  const r = rows[name]
  if (r && typeof r === 'object' && Object.prototype.hasOwnProperty.call(r, 'val')) return r.val
  return r
}

function parseProjRecord(j, key) {
  if (!j || typeof j !== 'object') return null
  const rec = j.record && typeof j.record === 'object' ? j.record : j
  const identity =
    rec.identity && typeof rec.identity === 'object'
      ? rec.identity
      : j.identity && typeof j.identity === 'object'
        ? j.identity
        : {}
  const rows =
    rec.rows && typeof rec.rows === 'object'
      ? rec.rows
      : j.rows && typeof j.rows === 'object'
        ? j.rows
        : {}
  const titleVal = rowVal(rows, 'title')
  const metaVal = rowVal(rows, 'sessionListMetadata')
  const meta = metaVal && typeof metaVal === 'object' ? metaVal : {}
  const statsVal = rowVal(rows, 'sessionStats')
  const stats = statsVal && typeof statsVal === 'object' ? statsVal : {}
  const cwd =
    typeof identity.cwd === 'string'
      ? identity.cwd
      : typeof rec.cwd === 'string'
        ? rec.cwd
        : ''
  return {
    key,
    title: stringVal(titleVal),
    cwd,
    blank: meta.blank === true,
    lastPromptAt: toMs(meta.lastPromptAt),
    turns: typeof stats.turns === 'number' ? stats.turns : 0,
  }
}

// 读投影缓存目录；文件 mtime+size 没变就复用上次解析结果（不每 20 秒重读全部）
function readProjCache() {
  let names = []
  try {
    names = fs.readdirSync(PROJ_CACHE_DIR).filter((n) => /\.json$/i.test(n))
  } catch {
    return new Map()
  }
  const out = new Map()
  const seen = new Set()
  for (const name of names) {
    const file = path.join(PROJ_CACHE_DIR, name)
    seen.add(file)
    let st
    try {
      st = fs.statSync(file)
    } catch {
      continue
    }
    if (!st.isFile()) continue
    const key = bareId(name.replace(/\.json$/i, ''))
    if (!key) continue
    let ent = projCacheFiles.get(file)
    if (!ent || ent.mtimeMs !== st.mtimeMs || ent.size !== st.size) {
      let info = null
      try {
        const j = JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''))
        info = parseProjRecord(j, key)
      } catch (e) {
        hostLog('projcache 解析失败 ' + name + '：' + errMsg(e))
      }
      ent = { mtimeMs: st.mtimeMs, size: st.size, info }
      projCacheFiles.set(file, ent)
    }
    if (ent.info) out.set(key, ent.info)
  }
  for (const f of Array.from(projCacheFiles.keys())) {
    if (!seen.has(f)) projCacheFiles.delete(f)
  }
  return out
}

function emptyWorkspaceInfo() {
  return { bySession: new Map(), byPath: new Map(), archived: new Set() }
}

// 读 workspace.json（mtime+size 缓存）：会话→工作区名、归档集合
function readWorkspaceInfo() {
  let st
  try {
    st = fs.statSync(WORKSPACE_FILE)
  } catch {
    workspaceCache = { key: '', info: null }
    return emptyWorkspaceInfo()
  }
  const key = st.mtimeMs + ':' + st.size
  if (workspaceCache.key === key && workspaceCache.info) return workspaceCache.info
  const info = emptyWorkspaceInfo()
  try {
    const j = JSON.parse(fs.readFileSync(WORKSPACE_FILE, 'utf8').replace(/^\uFEFF/, ''))
    const wsObj = j && j.tables && j.tables.workspaces
    if (wsObj && typeof wsObj === 'object') {
      for (const [wid, w] of Object.entries(wsObj)) {
        if (!w || typeof w !== 'object') continue
        const title = typeof w.title === 'string' ? w.title.trim() : ''
        const wpath = typeof w.path === 'string' ? w.path.trim() : ''
        const name = title || wpath || wid || '未分组'
        if (Array.isArray(w.sessionIds)) {
          for (const sid of w.sessionIds) {
            const k = bareId(sid)
            if (k && !info.bySession.has(k)) info.bySession.set(k, name)
          }
        }
        if (wpath) {
          const np = normPath(wpath)
          if (np && !info.byPath.has(np)) info.byPath.set(np, name)
        }
      }
    }
    const arch = j && j.global && j.global.archivedSessionIds
    if (Array.isArray(arch)) {
      for (const sid of arch) {
        const k = bareId(sid)
        if (k) info.archived.add(k)
      }
    }
  } catch (e) {
    hostLog('workspace.json 解析失败：' + errMsg(e))
  }
  workspaceCache = { key, info }
  return info
}

// listSessions 的记录 → 统一头部；拿不到 id 返回 null
function extractHeader(r) {
  if (!r || typeof r !== 'object') return null
  const h = r.header && typeof r.header === 'object' ? r.header : null
  const idRaw = h ? h.id || h.sessionId || r.sessionId || r.id : r.sessionId || r.id || ''
  const id = idRaw === null || idRaw === undefined ? '' : String(idRaw).trim()
  if (!id) return null
  const cwdRaw = (h && h.cwd) || r.cwd || ''
  const depthRaw = h && h.delegationDepth !== undefined ? h.delegationDepth : r.delegationDepth
  const parentRaw = h && h.parentSession !== undefined ? h.parentSession : r.parentSession
  const createdRaw = h && h.createdAt !== undefined ? h.createdAt : r.createdAt
  const depthN = Number(depthRaw)
  return {
    id,
    cwd: cwdRaw === null || cwdRaw === undefined ? '' : String(cwdRaw),
    depth: Number.isFinite(depthN) && depthN > 0 ? depthN : 0,
    parent: parentRaw === null || parentRaw === undefined ? '' : String(parentRaw),
    createdAt: createdRaw,
  }
}

function logDumpOnce(sig, msg) {
  if (sig === lastDumpSig) return
  lastDumpSig = sig
  hostLog(msg)
}

async function dumpSessionsInner(ctx) {
  ensureDir(DATA_DIR)

  let api = null
  try {
    api = ctx && typeof ctx.get === 'function' ? ctx.get('sessionQuery') : undefined
  } catch {
    api = null
  }
  const listFn = api && typeof api.listSessions === 'function' ? api.listSessions.bind(api) : null
  if (!listFn) {
    writeJsonFile(SESSIONS_FILE, { at: Date.now(), items: [], err: 'no-api' })
    logDumpOnce('no-api', 'sessions dump: no-api（sessionQuery.listSessions 不可用），写空列表')
    return
  }

  let rawList
  try {
    rawList = await listFn()
  } catch (e) {
    const msg = errMsg(e)
    writeJsonFile(SESSIONS_FILE, { at: Date.now(), items: [], err: 'list-failed' })
    logDumpOnce('list-failed|' + msg, 'sessions dump: listSessions 失败：' + msg)
    return
  }
  if (rawList && !Array.isArray(rawList)) {
    if (Array.isArray(rawList.sessions)) rawList = rawList.sessions
    else if (Array.isArray(rawList.items)) rawList = rawList.items
    else if (Array.isArray(rawList.records)) rawList = rawList.records
    else rawList = []
  }
  const list = Array.isArray(rawList) ? rawList : []

  const cache = readProjCache()
  const ws = readWorkspaceInfo()
  const pick = CONFIG.pickWorkspaces || []

  const items = []
  let skippedArchived = 0
  let skippedOtherWs = 0
  let skippedChild = 0
  let skippedBlank = 0

  for (const r of list) {
    const h = extractHeader(r)
    if (!h || !h.id) continue
    const key = bareId(h.id)
    if (ws.archived.has(key)) {
      skippedArchived++
      continue
    }
    const ce = cache.get(key) || null
    const cwd = h.cwd || (ce && ce.cwd) || ''
    const wsName = ws.bySession.get(key) || ws.byPath.get(normPath(cwd)) || '未分组'
    if (pick.length > 0 && !pick.includes(wsName)) {
      skippedOtherWs++
      continue
    }
    if (h.depth > 0 || h.parent) {
      skippedChild++
      continue
    }
    if (ce && ce.blank === true) {
      skippedBlank++
      continue
    }
    const title = ce ? String(ce.title || '') : ''
    const updatedAt = toMs(ce && ce.lastPromptAt) || toMs(h.createdAt) || 0
    items.push({ id: h.id, cwd, ws: wsName, title, depth: h.depth, updatedAt })
  }

  items.sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0))

  const wrote = writeJsonFile(SESSIONS_FILE, { at: Date.now(), items })
  if (!wrote) hostLog('sessions dump: 写 sessions.json 失败：' + SESSIONS_FILE)

  const titled = items.filter((x) => x.title).length
  const sig = [items.length, titled, skippedArchived, skippedOtherWs, skippedChild, skippedBlank].join('|')
  logDumpOnce(
    sig,
    'sessions dump: ' + items.length + ' 段（有标题 ' + titled + '，跳过归档 ' + skippedArchived + '、其他工作区 ' + skippedOtherWs + '、子会话 ' + skippedChild + '、空会话 ' + skippedBlank + '）',
  )
}

// 串行化 dump，避免 20 秒定时器和 sessions.want 同时写
function dumpSessions(ctx) {
  const run = () =>
    dumpSessionsInner(ctx).catch((e) => {
      hostLog('sessions dump 异常：' + errMsg(e))
    })
  dumpChain = dumpChain.then(run, run)
  return dumpChain
}

// ---------------------------------------------------------------------------
// 目标会话 / 答案路径
// ---------------------------------------------------------------------------
function resolveBotSession() {
  let j = null
  try {
    j = JSON.parse(fs.readFileSync(BOT_STATE_FILE, 'utf8').replace(/^\uFEFF/, ''))
  } catch {
    return ''
  }
  if (!j || typeof j !== 'object') return ''
  const mainIds = Array.isArray(j.mainBotIds) ? j.mainBotIds.map((x) => String(x)) : []
  const entries = []
  const bots = j.bots
  if (Array.isArray(bots)) {
    bots.forEach((b, i) => {
      if (b && typeof b === 'object') entries.push({ key: b.id !== null && b.id !== undefined ? String(b.id) : String(i), bot: b })
    })
  } else if (bots && typeof bots === 'object') {
    for (const [k, b] of Object.entries(bots)) {
      if (b && typeof b === 'object') entries.push({ key: String(k), bot: b })
    }
  }
  if (entries.length === 0) return ''
  let hit = entries.find(
    (e) => mainIds.includes(e.key) || (e.bot.id !== null && e.bot.id !== undefined && mainIds.includes(String(e.bot.id))),
  )
  if (!hit) hit = entries.find((e) => /chief|首席/i.test(String(e.bot.name || '')))
  if (!hit) return ''
  const id = hit.bot.sessionId || hit.bot.id || hit.key
  return id ? String(id).trim() : ''
}

// 返回 { id, how }
function resolveAskSession() {
  const items = readSessionsItems()

  // 1) 用户选的 ask.target：必须校验它还活着（items 非空且没有它 → 忽略）
  const targetId = readTextTrim(ASK_TARGET)
  if (targetId) {
    const alive =
      items.length === 0 ||
      items.some((it) => it && (String(it.id) === targetId || bareId(it.id) === bareId(targetId)))
    if (alive) return { id: targetId, how: 'ask.target' }
    hostLog('ask: ask.target 不在当前会话列表里（可能已归档/删除），忽略：' + targetId)
  }

  // 2) 备用配置 askSession（how 按规格固定叫 'env'）
  const cfgId = String(CONFIG.askSession || '').trim()
  if (cfgId) return { id: cfgId, how: 'env' }

  // 3) $DSH_HOME\bot\state.json 的主 bot
  const botId = resolveBotSession()
  if (botId) return { id: botId, how: 'bot/state.json' }

  // 4) 配置允许时才自动选最近活跃的
  if (CONFIG.autoPickNewest && items.length > 0 && items[0] && items[0].id) {
    return { id: String(items[0].id), how: 'newest' }
  }

  return { id: '', how: 'none' }
}

function resolveAnswerPath(sessionId) {
  const sid = String(sessionId || '')
  const items = readSessionsItems()
  let hit = items.find((it) => it && String(it.id) === sid)
  if (!hit) hit = items.find((it) => it && bareId(it.id) === bareId(sid))
  if (hit && typeof hit.cwd === 'string' && hit.cwd.trim()) {
    return path.join(hit.cwd, 'shot-answer.txt')
  }
  return path.join(DATA_DIR, 'shot-answer.txt')
}

// ---------------------------------------------------------------------------
// 提示词
// ---------------------------------------------------------------------------
const BUILTIN_ASK_PROMPT =
  '请仔细看这张截图。如果里面有题目（含作业/试卷/代码题），直接给出答案和必要的解题步骤；如果是界面、报错或弹窗，指出问题并给出可照做的解决办法。'

function buildAskText({ noShot, shots, shot, note, answerPath }) {
  const askPrompt = String(CONFIG.askPrompt || '').trim() || BUILTIN_ASK_PROMPT
  let body = ''
  if (Array.isArray(shots) && shots.length > 0) {
    const n = shots.length
    body = '[截图提问] 用户连着截了 ' + n + ' 张图，作为一个问题一起发来。'
    if (note) body += '\n用户补充：' + note
    body += '\n\n' + askPrompt + '\n\n这几张截图（按顺序，共 ' + n + ' 张）：\n'
    body += shots.map((p, i) => '  ' + (i + 1) + ') ' + p).join('\n')
    body += '\n\n请用 read_image 把 ' + n + ' 张**全部逐张读完**（缺一张就可能答错），再合起来回答。'
  } else if (noShot) {
    body = '[截图提问] 用户从悬浮窗直接发来一条消息（没有截图）：\n' + (note || '（空消息）')
  } else {
    body = '[截图提问] 用户框选了一块屏幕区域发来提问。'
    if (note) body += '\n用户补充：' + note
    body += '\n\n' + askPrompt + '\n\n这是截图文件：' + shot + '\n请用 read_image 读它，再按上面的要求回答。'
  }
  return (
    body +
    '\n[悬浮球回传] 回答完，把答案原文（不要前言、不要解释）通过 shot_answer 工具提交（参数 text）。' +
    '\n（只有 shot_answer 工具不可用时，才把答案原文覆盖写进：' + answerPath + '）'
  )
}

// 读 ask.text，读完删掉（读不到/删失败都忽略）
function readAskNote() {
  let note = ''
  try {
    note = fs.readFileSync(ASK_TEXT, 'utf8').replace(/^\uFEFF/, '').trim()
  } catch {}
  try {
    fs.unlinkSync(ASK_TEXT)
  } catch {}
  return note
}

// ---------------------------------------------------------------------------
// 用户消息构造（优先 @deepseek-ai/dsh-llm，失败用内置兜底）
// ---------------------------------------------------------------------------
function loadLlmModule() {
  if (!llmPromise) {
    llmPromise = (async () => {
      try {
        const mod = await import('@deepseek-ai/dsh-llm')
        if (mod && typeof mod.createUserMessage === 'function') return mod
        hostLog('ask: @deepseek-ai/dsh-llm 没有 createUserMessage，用内置消息构造')
        return null
      } catch (e) {
        hostLog('ask: 动态加载 @deepseek-ai/dsh-llm 失败，用内置消息构造：' + errMsg(e))
        return null
      }
    })()
  }
  return llmPromise
}

async function makeUserMessage(text) {
  try {
    const mod = await loadLlmModule()
    if (mod && typeof mod.createUserMessage === 'function') {
      let m = mod.createUserMessage({
        content: [{ type: 'text', text }],
        source: { kind: 'dsh-shot-ask', form: 'ask' },
      })
      if (m && typeof m.then === 'function') m = await m
      if (m && typeof m === 'object' && Array.isArray(m.content) && m.content.length > 0) return m
      hostLog('ask: createUserMessage 返回空消息，用内置消息构造')
    }
  } catch (e) {
    hostLog('ask: createUserMessage 抛错，用内置消息构造：' + errMsg(e))
  }
  const rand = Math.random().toString(36).slice(2, 10) || 'r'
  return {
    id: 'shot-ask-' + Date.now().toString(36) + '-' + rand,
    role: 'user',
    createdAt: Date.now(),
    content: [{ type: 'text', text }],
    source: { kind: 'dsh-shot-ask', form: 'ask' },
  }
}

// ---------------------------------------------------------------------------
// 拿 agent
// ---------------------------------------------------------------------------
async function getAgentFor(ctx, id) {
  let agent = null
  let why = ''
  const ids = idCandidates(id)

  // 1) agents.get（原样 id 先试；不行再试带/不带 session- 前缀的写法）
  const agents = safeGet(ctx, 'agents')
  try {
    if (agents && typeof agents.get === 'function') {
      for (const cid of ids) {
        let a = agents.get(cid)
        if (a && typeof a.then === 'function') a = await a
        if (a && typeof a.followup === 'function') {
          agent = a
          why = 'agents.get'
          break
        }
        if (a && a.agent && typeof a.agent.followup === 'function') {
          agent = a.agent
          why = 'agents.get'
          break
        }
      }
    }
  } catch (e) {
    hostLog('ask: agents.get 抛错：' + errMsg(e))
  }

  // 2) sessionController.resolveAgent（同样先原样 id）
  if (!agent) {
    const sc = safeGet(ctx, 'sessionController')
    if (sc && typeof sc.resolveAgent === 'function') {
      for (const cid of ids) {
        let r = null
        try {
          r = await sc.resolveAgent(cid)
        } catch (e) {
          hostLog('ask: resolveAgent 抛错：' + errMsg(e))
        }
        let cand = r
        if (r && typeof r === 'object' && typeof r.followup !== 'function' && r.agent) cand = r.agent
        if (cand && typeof cand.followup === 'function') {
          agent = cand
          why = 'sessionController.resolveAgent'
          break
        }
        if (r && typeof r === 'object' && r.error) {
          hostLog('ask: resolveAgent 返回 error：' + errMsg(r.error))
        }
      }
      if (!agent) hostLog('ask: resolveAgent 没拿到可用 agent（id=' + id + '）')
    }
  }

  if (!agent) {
    throw new Error('目标会话拿不到可投递的 agent: ' + id + '（看 shot-host.log 里的 ask diag 那几行）')
  }

  const fnList = ['followup', 'steer', 'inject', 'send'].filter((k) => typeof agent[k] === 'function')
  let diag = '(unserializable)'
  try {
    const info = { keys: Object.keys(agent).slice(0, 24) }
    for (const k of ['id', 'sessionId', 'name', 'status', 'state', 'cwd']) {
      const v = agent[k]
      if (v === null || typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') info[k] = v
    }
    diag = JSON.stringify(info)
  } catch {}
  hostLog('ask diag: 拿到 agent（来源 ' + why + '）→ ' + diag + ' fn=[' + fnList.join('/') + ']')
  return { agent, why }
}

// ---------------------------------------------------------------------------
// 老式整屏截图（shot-full.ps1 兜底；30 秒超时）
// ---------------------------------------------------------------------------
function runProcess(cmd, args, timeoutMs) {
  return new Promise((resolve) => {
    let child
    try {
      child = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true })
    } catch (e) {
      resolve({ code: -1, signal: null, stdout: '', stderr: '', timedOut: false, error: e })
      return
    }
    let stdout = ''
    let stderr = ''
    let timedOut = false
    let settled = false
    let forceTimer = null
    let timer = null
    const done = (r) => {
      if (settled) return
      settled = true
      try { clearTimeout(timer) } catch {}
      try { if (forceTimer) clearTimeout(forceTimer) } catch {}
      resolve(r)
    }
    timer = setTimeout(() => {
      timedOut = true
      try { child.kill() } catch {}
      forceTimer = setTimeout(() => {
        try {
          if (child.pid && process.platform === 'win32') {
            spawnSync('taskkill', ['/F', '/T', '/PID', String(child.pid)], { windowsHide: true, stdio: 'ignore' })
          }
        } catch {}
        done({ code: -1, signal: null, stdout, stderr, timedOut: true })
      }, 1500)
      forceTimer.unref?.()
    }, Math.max(1, timeoutMs))
    timer.unref?.()
    try {
      child.stdout?.on('data', (d) => {
        stdout += Buffer.isBuffer(d) ? d.toString('utf8') : String(d)
        if (stdout.length > 4 * 1024 * 1024) stdout = stdout.slice(-2 * 1024 * 1024)
      })
      child.stderr?.on('data', (d) => {
        stderr += Buffer.isBuffer(d) ? d.toString('utf8') : String(d)
        if (stderr.length > 4 * 1024 * 1024) stderr = stderr.slice(-2 * 1024 * 1024)
      })
    } catch {}
    child.on('error', (e) => done({ code: -1, signal: null, stdout, stderr, timedOut, error: e }))
    child.on('close', (code, signal) => done({ code: code === null || code === undefined ? -1 : code, signal: signal || null, stdout, stderr, timedOut }))
  })
}

async function captureScreen(outFile) {
  let st = null
  try {
    st = fs.statSync(SHOT_FULL_SCRIPT)
  } catch {}
  if (!st || !st.isFile()) throw new Error('整屏截图脚本不存在：' + SHOT_FULL_SCRIPT)

  const args = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', SHOT_FULL_SCRIPT, '-Out', outFile]
  hostLog('ask: 老式整屏截图（shot-full.ps1）-> ' + outFile)
  const r = await runProcess('powershell', args, 30000)
  const stdout = String(r.stdout || '')
  const stderr = String(r.stderr || '')

  // stdout 尾部：OK:<path>:<bytes>:<W>x<H>（path 可带冒号，正则贪婪吃掉盘符）
  const okm = stdout.match(/OK:([\s\S]+):(\d+):(\d+)x(\d+)\s*$/)
  if (okm) {
    let fst = null
    try {
      fst = fs.statSync(outFile)
    } catch {}
    if (fst && fst.isFile() && fst.size > 0) {
      hostLog('ask: 整屏截图成功 ' + fst.size + 'B ' + okm[3] + 'x' + okm[4] + '（脚本报 ' + okm[2] + 'B）')
      return
    }
    throw new Error('整屏截图脚本报告成功，但文件不存在或为空：' + outFile)
  }

  const errSrc = stdout + '\n' + stderr
  const errm = errSrc.match(/ERROR:([\s\S]*)$/)
  if (errm) throw new Error('整屏截图失败：' + errm[1].trim().replace(/\s+/g, ' '))
  if (r.timedOut) throw new Error('整屏截图超时（30 秒）：' + outFile)

  const tailRaw =
    (stderr && stderr.trim()) ||
    (stdout && stdout.trim()) ||
    (r.error && r.error.message) ||
    'powershell exit=' + r.code
  throw new Error('整屏截图失败：' + String(tailRaw).replace(/\s+/g, ' ').slice(-300))
}

// ---------------------------------------------------------------------------
// doAsk：按 key（batch / noshot / shot）互斥；doAskInner 不往外抛，失败写 state
// ---------------------------------------------------------------------------
async function doAskInner(ctx, source, opts = {}) {
  const noShot = !!(opts && opts.noShot)
  const preShot = !!(opts && opts.preShot)
  const rawShots = Array.isArray(opts && opts.shots) ? opts.shots.map((x) => String(x)) : []

  const result = { ok: false, msg: '', shot: '', shots: [], session: '', how: '', reason: '' }

  try {
    // ---- 1) 准备截图：batch > noShot > preShot > 老式自己截屏 -------------------
    if (rawShots.length > 0) {
      const dataDirLower = path.resolve(DATA_DIR).toLowerCase()
      const kept = []
      for (const p0 of rawShots) {
        let abs
        try {
          abs = path.resolve(p0)
        } catch {
          hostLog('ask: 丢弃无法解析的截图路径：' + p0)
          continue
        }
        // 只收 DATA_DIR 直属文件（小写比较目录）；越界路径静默丢弃
        if (path.dirname(abs).toLowerCase() !== dataDirLower) {
          hostLog('ask: 丢弃越界截图路径（不在数据目录）：' + p0)
          continue
        }
        let fst = null
        try {
          fst = fs.statSync(abs)
        } catch {}
        if (!fst || !fst.isFile() || fst.size <= 0) {
          hostLog('ask: 丢弃不存在或为空的截图：' + abs)
          continue
        }
        kept.push(abs)
      }
      if (kept.length === 0) throw new Error('这一批截图都不见了（看 ' + HUD_LOG + '）')
      result.shots = kept
      hostLog('ask: 多张模式，带 ' + kept.length + ' 张：' + kept.map((p) => path.basename(p)).join(', '))
    } else if (noShot) {
      // 纯文字，不截图
    } else if (preShot) {
      let fst = null
      try {
        fst = fs.statSync(SHOT_FILE)
      } catch {}
      if (!fst || !fst.isFile() || fst.size <= 0) {
        throw new Error('选区截图文件不存在或为空：' + SHOT_FILE + '（看 ' + HUD_LOG + '）')
      }
      result.shot = SHOT_FILE
      hostLog('ask: 用球裁好的选区图 ' + SHOT_FILE + ' (' + fst.size + 'B)')
    } else {
      try { fs.unlinkSync(SHOT_FILE) } catch {}
      await captureScreen(SHOT_FILE)
      result.shot = SHOT_FILE
    }

    // ---- 2) 选目标会话 -------------------------------------------------------
    const target = resolveAskSession()
    result.session = target.id || ''
    result.how = target.how || 'none'
    if (!target.id) {
      throw new Error(
        '还没选会话 —— 右键胶囊 →「选择会话…」选一段再发（不会自动往你正在写的对话里发，这是刻意的）',
      )
    }
    const sessionId = target.id

    // ---- 3) 拿 agent ---------------------------------------------------------
    const got = await getAgentFor(ctx, sessionId)
    const agent = got.agent

    // ---- 4) 答案路径：写 answer-path、删旧答案 --------------------------------
    const answerPath = resolveAnswerPath(sessionId)
    try {
      fs.unlinkSync(answerPath)
    } catch (e) {
      if (e && e.code !== 'ENOENT') hostLog('ask: 删旧答案失败（忽略）：' + errMsg(e))
    }
    if (!writeFileAtomic(ANSWER_PATH_FILE, answerPath)) {
      throw new Error('写 answer-path 失败：' + ANSWER_PATH_FILE)
    }
    hostLog('ask: answer path -> ' + answerPath + '（会话 ' + sessionId + '，来源 ' + target.how + '）')
    // P0-B：记下这次提问的答案落点，shot_answer 工具按 sessionId 找它
    {
      const rec = { path: answerPath, at: Date.now() }
      pendingShotAnswers.set(String(sessionId), rec)
      const b = bareId(sessionId)
      if (b) pendingShotAnswers.set(b, rec)
    }

    // ---- 5) 攒 prompt --------------------------------------------------------
    const note = readAskNote()
    const text = buildAskText({ noShot, shots: result.shots, shot: result.shot, note, answerPath })

    // ---- 6) 构造消息并投递 ----------------------------------------------------
    const userMsg = await makeUserMessage(text)
    hostLog('ask: 投递 → session=' + sessionId + ' via ' + got.why + '（source=' + (source || 'manual') + '）')
    await agent.followup(userMsg)

    writeState(noShot ? '消息已发出，等回复…' : '已发送截图，等回复…', 'ask-sent')
    result.ok = true
    result.msg = 'sent'
    result.reason = ''
    return result
  } catch (e) {
    const msg = errMsg(e)
    result.ok = false
    result.msg = msg
    result.reason = msg
    hostLog('ask: 失败：' + msg)
    writeState('问一下失败：' + msg, 'ask-failed')
    return result
  }
}

function doAsk(ctx, source, opts = {}) {
  const o = opts || {}
  const noShot = !!o.noShot
  const rawShots = Array.isArray(o.shots) ? o.shots : []
  const key = noShot ? 'noshot' : rawShots.length > 0 ? 'batch' : 'shot'

  const existing = askInFlight.get(key)
  if (existing) {
    hostLog('ask: 同 key 请求正在处理中，直接复用（key=' + key + '）')
    return existing
  }

  let p
  p = (async () => {
    try {
      return await doAskInner(ctx, source, o)
    } catch (e) {
      // doAskInner 自己会 catch；这里是最后一道保险，仍按失败写 state
      const msg = errMsg(e)
      hostLog('ask: 未捕获异常（key=' + key + '）：' + msg)
      writeState('问一下失败：' + msg, 'ask-failed')
      return { ok: false, msg, shot: '', shots: [], session: '', how: '', reason: msg }
    } finally {
      if (askInFlight.get(key) === p) askInFlight.delete(key)
    }
  })()
  askInFlight.set(key, p)
  return p
}

// ask.request → doAsk；raw 读完先删再处理（防重复）
function handleAskRequest(ctx) {
  try {
    try {
      fs.statSync(ASK_REQUEST)
    } catch {
      return
    }
    let raw = ''
    try {
      raw = fs.readFileSync(ASK_REQUEST, 'utf8').replace(/^\uFEFF/, '').trim()
    } catch (e) {
      hostLog('ask.request 读取失败：' + errMsg(e))
      return
    }
    try {
      fs.unlinkSync(ASK_REQUEST)
    } catch (e) {
      hostLog('ask.request 删除失败（可能被重复处理）：' + errMsg(e))
    }

    // 解析：以 { 开头 → JSON；解析失败按字符串处理（→ 老式截图）
    let mode = 'region'
    let shots = []
    let parsed = null
    const startsJson = raw.startsWith('{')
    if (startsJson) {
      try {
        const j = JSON.parse(raw)
        if (j && typeof j === 'object' && !Array.isArray(j)) parsed = j
      } catch {
        parsed = null
      }
    }
    if (parsed) {
      mode = String(parsed.mode || 'region').trim() || 'region'
      shots = Array.isArray(parsed.shots) ? parsed.shots.map((x) => String(x)) : []
    } else if (startsJson) {
      mode = 'shot'
    } else {
      mode = raw || 'shot'
    }

    const batch = shots.length > 0
    const noShot = !batch && mode === 'noshot'
    const preShot = !batch && mode === 'region'
    const logMode = batch ? 'batch shots=' + shots.length : noShot ? 'noshot' : preShot ? 'region' : 'shot'
    hostLog('ask.request seen (mode=' + logMode + ')')

    doAsk(ctx, 'manual', { noShot, preShot, shots })
      .then((r) => {
        hostLog('ask.request result ok=' + !!(r && r.ok) + ' msg=' + (r && r.msg ? r.msg : ''))
      })
      .catch((e) => {
        hostLog('ask.request result ok=false msg=' + errMsg(e))
      })
  } catch (e) {
    hostLog('handleAskRequest 异常：' + errMsg(e))
  }
}

function handleSessionsWant(ctx) {
  try {
    try {
      fs.unlinkSync(SESSIONS_WANT)
    } catch (e) {
      if (e && e.code === 'ENOENT') return
      hostLog('sessions.want 删除失败：' + errMsg(e))
    }
    hostLog('sessions.want → 立即刷新会话列表')
    dumpSessions(ctx)
  } catch (e) {
    hostLog('handleSessionsWant 异常：' + errMsg(e))
  }
}

// ---------------------------------------------------------------------------
// 桌宠 HUD 进程管理
// ---------------------------------------------------------------------------
function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

function hudPidRaw() {
  let raw = ''
  try {
    raw = fs.readFileSync(PID_FILE, 'utf8').replace(/^\uFEFF/, '').trim()
  } catch {
    return 0
  }
  if (!/^\d+$/.test(raw)) return 0
  const pid = Number(raw)
  if (!Number.isSafeInteger(pid) || pid <= 0) return 0
  return isPidAlive(pid) ? pid : 0
}

async function startHudInner(tag) {
  // 清掉可能残留的 pid / stop.flag（脏 stop.flag 会让新 HUD 一启动就自己关）
  try { fs.unlinkSync(PID_FILE) } catch {}
  try { fs.unlinkSync(STOP_FILE) } catch {}

  let child
  try {
    child = spawn(
      'powershell',
      ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', HUD_SCRIPT, '-Log'],
      { stdio: 'ignore', windowsHide: true, detached: false },
    )
  } catch (e) {
    const msg = 'spawn 失败：' + errMsg(e)
    hostLog(tag + ' spawn failed: ' + msg)
    return { ok: false, running: false, msg }
  }
  try {
    child.on('error', (e) => hostLog(tag + ' child error: ' + errMsg(e)))
  } catch {}
  try { child.unref() } catch {}
  hostLog(tag + ' spawned pid=' + (child.pid === undefined ? '?' : child.pid) + ' file=' + HUD_SCRIPT)

  // 50 × 250ms = 12.5 秒轮询 pid 文件
  for (let i = 0; i < 50; i++) {
    await sleep(250)
    const pid = hudPidRaw()
    if (pid > 0) {
      hostLog(tag + ' up pid=' + pid + '（第 ' + (i + 1) + ' 次轮询）')
      return { ok: true, running: true, msg: 'started', pid }
    }
  }
  const msg = 'spawned but never came up（看 ' + HOST_LOG + '）'
  hostLog(tag + ' ' + msg)
  return { ok: false, running: false, msg }
}

function hudStart(tag = 'hudStart') {
  if (process.env.DSHW_SHOT_DRY_RUN === '1') {
    hostLog(tag + ': dry-run:started')
    return Promise.resolve({ ok: true, running: true, msg: 'dry-run:started' })
  }
  if (hudStarting) return hudStarting
  const existing = hudPidRaw()
  if (existing) {
    return Promise.resolve({ ok: true, running: true, msg: 'already-running', pid: existing })
  }
  let p
  p = (async () => {
    try {
      return await startHudInner(tag)
    } catch (e) {
      const msg = '起球失败：' + errMsg(e)
      hostLog(tag + ' failed: ' + msg)
      return { ok: false, running: false, msg }
    } finally {
      if (hudStarting === p) hudStarting = null
    }
  })()
  hudStarting = p
  return p
}

async function hudStop(tag = 'hudStop') {
  if (process.env.DSHW_SHOT_DRY_RUN === '1') {
    hostLog(tag + ': dry-run:stopped')
    return { ok: true, running: false, msg: 'dry-run:stopped' }
  }
  // 如果正在起球，先等它落定再停
  if (hudStarting) {
    try { await hudStarting } catch {}
  }
  const pid = hudPidRaw()
  if (!pid) {
    try { fs.unlinkSync(PID_FILE) } catch {}
    return { ok: true, running: false, msg: 'not-running' }
  }
  writeFileAtomic(STOP_FILE, String(Date.now()))
  hostLog(tag + ': 写 stop.flag，等 HUD 优雅退出（pid=' + pid + '）')

  // 每 200ms 看一次，≤6 秒内死掉 = 优雅关闭
  const deadline = Date.now() + 6000
  while (Date.now() < deadline) {
    await sleep(200)
    if (!isPidAlive(pid)) {
      try { fs.unlinkSync(STOP_FILE) } catch {}
      try { fs.unlinkSync(PID_FILE) } catch {}
      hostLog(tag + ': HUD 已优雅退出 pid=' + pid)
      return { ok: true, running: false, msg: 'closed' }
    }
  }

  // 超时：强杀
  try {
    const r = await runProcess('taskkill', ['/F', '/PID', String(pid)], 5000)
    hostLog(tag + ': 6 秒没退，taskkill /F /PID ' + pid + ' code=' + r.code)
  } catch (e) {
    hostLog(tag + ': taskkill 失败：' + errMsg(e))
  }
  try { fs.unlinkSync(STOP_FILE) } catch {}
  try { fs.unlinkSync(PID_FILE) } catch {}
  return { ok: true, running: false, msg: 'killed-after-timeout' }
}

// ---------------------------------------------------------------------------
// HTTP 路由：响应 / 请求体 / 信任栅栏
// ---------------------------------------------------------------------------
function getHeader(req, name) {
  try {
    const h = req && req.headers ? req.headers[String(name).toLowerCase()] : undefined
    if (Array.isArray(h)) return h.length ? String(h[0]) : ''
    return h === undefined || h === null ? '' : String(h)
  } catch {
    return ''
  }
}

function sendBody(req, res, status, body, contentType, extraHeaders) {
  try {
    if (!res || res.writableEnded) return
    if (res.headersSent) {
      try { res.end() } catch {}
      return
    }
    const buf = Buffer.isBuffer(body) ? body : Buffer.from(String(body === null || body === undefined ? '' : body), 'utf8')
    res.statusCode = status
    if (contentType) res.setHeader('Content-Type', contentType)
    res.setHeader('Content-Length', String(buf.length))
    res.setHeader('Cache-Control', 'no-store')
    if (extraHeaders) {
      for (const k of Object.keys(extraHeaders)) {
        try { res.setHeader(k, extraHeaders[k]) } catch {}
      }
    }
    const isHead = String((req && req.method) || '').toUpperCase() === 'HEAD'
    if (isHead) res.end()
    else res.end(buf)
  } catch {
    try { res.end() } catch {}
  }
}

function sendJson(req, res, status, obj, extraHeaders) {
  let text
  try {
    text = JSON.stringify(obj)
  } catch {
    status = 500
    text = JSON.stringify({ ok: false, error: 'serialize-failed' })
  }
  sendBody(req, res, status, text, 'application/json; charset=utf-8', extraHeaders)
}

function sendText(req, res, status, text, contentType, extraHeaders) {
  sendBody(req, res, status, text, contentType || 'text/plain; charset=utf-8', extraHeaders)
}

// 读取请求体（上限 64KB）；超限返回带 statusCode=413 的错误
function readBody(req, limit = 64 * 1024) {
  return new Promise((resolve, reject) => {
    let chunks = []
    let total = 0
    let done = false
    const finish = (err, val) => {
      if (done) return
      done = true
      if (err) reject(err)
      else resolve(val)
    }
    try {
      req.on('data', (chunk) => {
        if (done) return
        const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
        total += b.length
        if (total > limit) {
          const e = new Error('body too large（上限 ' + limit + ' 字节）')
          e.statusCode = 413
          e.code = 'E_TOO_LARGE'
          finish(e)
          try { req.resume() } catch {}
          return
        }
        chunks.push(b)
      })
      req.on('end', () => finish(null, Buffer.concat(chunks).toString('utf8')))
      req.on('error', (e) => finish(e))
      req.on('aborted', () => finish(Object.assign(new Error('request aborted'), { statusCode: 400 })))
    } catch (e) {
      finish(e)
    }
  })
}

function isLoopbackHostname(hostname) {
  let s = String(hostname || '').trim().toLowerCase()
  if (s.startsWith('[') && s.endsWith(']')) s = s.slice(1, -1)
  s = s.replace(/\.$/, '')
  if (!s) return false
  if (s === 'localhost' || s.endsWith('.localhost')) return true
  if (s === '::1' || s === '0:0:0:0:0:0:0:1') return true
  const m = s.match(/^127\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/)
  if (m) return [m[1], m[2], m[3]].every((x) => Number(x) <= 255)
  return false
}

function normHostPort(u) {
  const proto = String((u && u.protocol) || 'http:').toLowerCase()
  const host = String((u && u.hostname) || '').toLowerCase().replace(/\.$/, '')
  let port = String((u && u.port) || '')
  if (!port) port = proto === 'https:' ? '443' : '80'
  return host + ':' + port
}

// Host 头是否命中白名单条目（支持裸主机名 / host:port / *.suffix；容忍条目里带 scheme）
function hostMatchesList(hostHeader, hostname, list) {
  if (!Array.isArray(list) || list.length === 0) return false
  const hostL = String(hostHeader || '').trim().toLowerCase().replace(/\.$/, '')
  const nameL = String(hostname || '').trim().toLowerCase().replace(/\.$/, '')
  for (const raw of list) {
    let s = String(raw || '').trim().toLowerCase()
    if (!s) continue
    s = s.replace(/^[a-z][a-z0-9+.-]*:\/\//, '').replace(/\/.*$/, '').replace(/\.$/, '')
    if (!s) continue
    if (s === hostL || s === nameL) return true
    if (s.startsWith('*.') && nameL.endsWith(s.slice(1))) return true
  }
  return false
}

function parseCsv(v) {
  return String(v || '')
    .split(/[,，]/)
    .map((s) => s.trim())
    .filter(Boolean)
}

// 每个路由入口先过这里。返回 true 表示已经拒绝并写过响应。
function rejected(ctx, req, res, methods) {
  const method = String((req && req.method) || 'GET').toUpperCase()
  const allow = methods.join(', ')
  if (!methods.includes(method)) {
    sendJson(req, res, 405, { ok: false, error: 'method-not-allowed', message: '只允许 ' + allow }, { Allow: allow })
    return true
  }

  const hostHeader = getHeader(req, 'host').trim()
  let hostUrl = null
  try {
    if (hostHeader) hostUrl = new URL('http://' + hostHeader)
  } catch {
    hostUrl = null
  }
  const hostname = hostUrl ? String(hostUrl.hostname || '').replace(/^\[|\]$/g, '') : ''
  const loopback = !!hostUrl && !hostUrl.username && !hostUrl.password && isLoopbackHostname(hostname)
  if (!hostUrl || !hostHeader || (!loopback && !hostMatchesList(hostHeader, hostname, CONFIG.trustedHosts))) {
    sendJson(req, res, 403, { ok: false, error: 'host-not-allowed', message: 'Host 不在回环 / trustedHosts 白名单里' })
    return true
  }

  const sfs = getHeader(req, 'sec-fetch-site').trim().toLowerCase()
  if (sfs === 'cross-site') {
    sendJson(req, res, 403, { ok: false, error: 'cross-site', message: '跨站请求被拒绝' })
    return true
  }

  const origin = getHeader(req, 'origin').trim()
  if (origin) {
    let ou = null
    try {
      ou = new URL(origin)
    } catch {
      ou = null
    }
    if (!ou || normHostPort(ou) !== normHostPort(hostUrl)) {
      sendJson(req, res, 403, { ok: false, error: 'origin-mismatch', message: 'Origin 与 Host 不一致' })
      return true
    }
  }

  // 写方法：必须回环；或 Host 在 DSHW_SHOT_ADMIN_HOSTS 的 authority 列表里
  if (WRITE_METHODS.has(method)) {
    const adminHosts = parseCsv(process.env.DSHW_SHOT_ADMIN_HOSTS)
    const adminOk = hostMatchesList(hostHeader, hostname, adminHosts)
    if (!loopback && !adminOk) {
      sendJson(req, res, 403, {
        ok: false,
        error: 'admin-host-not-allowed',
        message: '写操作只允许回环或 DSHW_SHOT_ADMIN_HOSTS 里的 authority',
      })
      return true
    }
  }

  // DSH 连接层如果提供 requestRejection，就再委托它一层（返回值非空即拒；数字当状态码）
  let conn = null
  try {
    conn = ctx && typeof ctx.get === 'function' ? ctx.get('connection') : null
  } catch {
    conn = null
  }
  if (conn && typeof conn.requestRejection === 'function') {
    let rr
    try {
      rr = conn.requestRejection(req)
    } catch (e) {
      hostLog('connection.requestRejection 抛错：' + errMsg(e))
      rr = 403
    }
    if (rr) {
      let status = 403
      let message = 'request rejected'
      if (typeof rr === 'number') status = rr
      else if (typeof rr === 'string') message = rr
      else if (typeof rr === 'object') {
        const n = Number(rr.status || rr.statusCode)
        if (Number.isFinite(n) && n >= 100 && n <= 599) status = n
        message = String(rr.message || rr.reason || message)
      }
      sendJson(req, res, Number.isFinite(status) ? status : 403, { ok: false, error: 'rejected', message })
      return true
    }
  }
  return false
}

// ---------------------------------------------------------------------------
// HTTP 路由处理器（签名统一为 (ctx, req, res)）
// ---------------------------------------------------------------------------
async function routeState(ctx, req, res) {
  if (rejected(ctx, req, res, ['GET', 'HEAD'])) return
  const st = readStateFile()
  sendJson(req, res, 200, { text: st.text, kind: st.kind, at: Date.now() })
}

async function routeHudToggle(ctx, req, res) {
  if (rejected(ctx, req, res, ['POST'])) return
  let raw = ''
  try {
    raw = (await readBody(req, 64 * 1024)).trim()
  } catch (e) {
    sendJson(req, res, e && e.statusCode ? e.statusCode : 400, { ok: false, error: 'bad-body', message: errMsg(e) })
    return
  }

  let action = ''
  if (raw) {
    let j
    try {
      j = JSON.parse(raw)
    } catch {
      sendJson(req, res, 400, { ok: false, error: 'bad-json', message: 'body 需要是 JSON：{"action":"start"|"stop"}' })
      return
    }
    if (typeof j === 'string') action = j.trim().toLowerCase()
    else if (j && typeof j === 'object' && !Array.isArray(j)) {
      action = typeof j.action === 'string' ? j.action.trim().toLowerCase() : ''
    } else {
      sendJson(req, res, 400, { ok: false, error: 'bad-action', message: 'action 只能是 start / stop' })
      return
    }
    if (action && action !== 'start' && action !== 'stop' && action !== 'toggle') {
      sendJson(req, res, 400, { ok: false, error: 'bad-action', message: 'action 只能是 start / stop' })
      return
    }
  }

  let result
  if (action === 'start') result = await hudStart('hud/toggle')
  else if (action === 'stop') result = await hudStop('hud/toggle')
  else result = hudPidRaw() > 0 ? await hudStop('hud/toggle') : await hudStart('hud/toggle')
  sendJson(req, res, 200, result)
}

async function routeHudAsk(ctx, req, res) {
  if (rejected(ctx, req, res, ['POST'])) return
  try {
    await readBody(req, 64 * 1024)
  } catch (e) {
    if (e && (e.statusCode === 413 || e.code === 'E_TOO_LARGE')) {
      sendJson(req, res, 413, { ok: false, error: 'body-too-large', message: errMsg(e) })
      return
    }
    // 请求被中断之类：安静返回，不发结果
    return
  }
  const result = await doAsk(ctx, 'manual')
  sendJson(req, res, 200, result)
}

async function routeDiag(ctx, req, res) {
  if (rejected(ctx, req, res, ['GET', 'HEAD'])) return
  const pid = hudPidRaw()
  const st = readStateFile()
  let cfgInfo = null
  try {
    cfgInfo = explainConfig()
  } catch {}
  const diag = {
    plugin: { name: PLUGIN_NAME, version: PKG_VERSION },
    uptimeMs: Date.now() - (startedAt || MODULE_LOADED_AT),
    now: Date.now(),
    routes: registeredRoutes.map((r) => ({ path: r.path, methods: r.methods.slice() })),
    serviceReady,
    setupDone,
    processes: { hud: { pid, running: pid > 0 } },
    state: st,
    dataDir: DATA_DIR,
    dshHome: DSH_HOME,
    configFile: CONFIG_FILE,
    configExists: cfgInfo ? cfgInfo.exists : fs.existsSync(CONFIG_FILE),
    config: CONFIG,
    configRows: cfgInfo ? cfgInfo.rows : [],
    answerPath: readTextTrim(ANSWER_PATH_FILE),
    pendingAsks: Array.from(askInFlight.keys()),
    sessions: { count: readSessionsItems().length, lastDumpSig: lastDumpSig || '' },
    logFiles: { host: HOST_LOG, hud: HUD_LOG },
  }
  sendJson(req, res, 200, diag)
}

async function routeShotPng(ctx, req, res) {
  if (rejected(ctx, req, res, ['GET', 'HEAD'])) return
  let st = null
  try {
    st = fs.statSync(SHOT_FILE)
  } catch {}
  if (!st || !st.isFile() || st.size <= 0) {
    sendJson(req, res, 404, { ok: false, error: 'not-found', message: '还没有 _ask.png' })
    return
  }
  let buf
  try {
    buf = fs.readFileSync(SHOT_FILE)
  } catch (e) {
    const code = e && e.code === 'ENOENT' ? 404 : 500
    sendJson(req, res, code, { ok: false, error: code === 404 ? 'not-found' : 'read-failed', message: errMsg(e) })
    return
  }
  sendBody(req, res, 200, buf, 'image/png')
}

async function routeUiJs(ctx, req, res) {
  if (rejected(ctx, req, res, ['GET', 'HEAD'])) return
  sendJson(req, res, 404, { ok: false, error: 'gone', message: 'ui.js 已下线（历史遗留页面脚本）' })
}

function makeRouteDefs() {
  return [
    { path: ROUTE_PREFIX + '/state.json', methods: ['GET', 'HEAD'], handler: routeState },
    { path: ROUTE_PREFIX + '/hud/toggle', methods: ['POST'], handler: routeHudToggle },
    { path: ROUTE_PREFIX + '/hud/ask', methods: ['POST'], handler: routeHudAsk },
    { path: ROUTE_PREFIX + '/diag', methods: ['GET', 'HEAD'], handler: routeDiag },
    { path: ROUTE_PREFIX + '/shot.png', methods: ['GET', 'HEAD'], handler: routeShotPng },
    { path: ROUTE_PREFIX + '/ui.js', methods: ['GET', 'HEAD'], handler: routeUiJs },
  ]
}

function routeError(req, res, e) {
  const msg = errMsg(e)
  hostLog('HTTP 路由处理异常：' + msg)
  try {
    if (res && !res.headersSent && !res.writableEnded) {
      sendJson(req, res, 500, { ok: false, error: 'internal', message: msg })
    } else if (res && !res.writableEnded) {
      res.end()
    }
  } catch {}
}

function makeRouteHandler(ctx, def) {
  return (req, res) => {
    let p
    try {
      p = def.handler(ctx, req, res)
    } catch (e) {
      routeError(req, res, e)
      return
    }
    Promise.resolve(p).catch((e) => routeError(req, res, e))
  }
}

// ---------------------------------------------------------------------------
// runSetup / setupAll：只在这里用注入得到的带服务 ctx 注册路由
// ---------------------------------------------------------------------------
function setupAll(ctx) {
  ensureDir(DATA_DIR)

  let webServer = null
  try {
    if (ctx && ctx.webServer) webServer = ctx.webServer
    if (!webServer && ctx && typeof ctx.get === 'function') webServer = ctx.get('webServer')
  } catch (e) {
    hostLog('setupAll: 取 webServer 失败：' + errMsg(e))
  }
  if (!webServer || typeof webServer.register !== 'function') {
    hostLog('setupAll: webServer.register 不可用，跳过 HTTP 路由注册')
    return
  }

  const defs = makeRouteDefs()
  const okRoutes = []
  const ds = []
  for (const d of defs) {
    try {
      const ret = webServer.register({
        kind: 'exact',
        path: d.path,
        handler: makeRouteHandler(ctx, d),
      })
      if (typeof ret === 'function') ds.push(ret)
      else if (Array.isArray(ret)) {
        for (const x of ret) if (typeof x === 'function') ds.push(x)
      } else if (ret && typeof ret.dispose === 'function') {
        ds.push(() => ret.dispose())
      }
      okRoutes.push({ path: d.path, methods: d.methods.slice() })
    } catch (e) {
      hostLog('setupAll: 注册路由失败 ' + d.path + '：' + errMsg(e))
    }
  }

  registeredRoutes = okRoutes
  disposers = ds
  serviceReady = okRoutes.length > 0
  hostLog('服务就绪：HTTP 路由已注册 ' + okRoutes.length + '/' + defs.length + ' 条（前缀 ' + ROUTE_PREFIX + '）')

  const cleanup = () => {
    serviceReady = false
    registeredRoutes = []
    const list = disposers.splice(0)
    for (const fn of list) {
      try {
        fn()
      } catch (e) {
        hostLog('路由 disposer 抛错：' + errMsg(e))
      }
    }
  }
  try {
    if (ctx && typeof ctx.effect === 'function') ctx.effect(() => cleanup)
    else if (rootRef && typeof rootRef.effect === 'function') rootRef.effect(() => cleanup)
  } catch (e) {
    hostLog('setupAll: 注册路由清理失败：' + errMsg(e))
  }
}

function runSetup(ctx) {
  if (setupDone) return
  setupDone = true
  try {
    setupAll(ctx)
  } catch (e) {
    hostLog('runSetup/setupAll 异常：' + errMsg(e))
  }
}

// ---------------------------------------------------------------------------
// P0-B：shot_answer 工具 —— 模型调用它提交答案原文；宿主自己写 shot-answer.txt。
// 不再依赖目标会话有没有 write 工具 / 沙箱是否允许写文件。
// ---------------------------------------------------------------------------
function executeShotAnswer(args, exec) {
  const text = args && typeof args.text === 'string' ? args.text : ''
  if (!text.trim()) throw new Error('text 为空：没有可提交的答案')
  const sid = exec && exec.agent && exec.agent.id ? String(exec.agent.id) : ''
  let rec = sid ? pendingShotAnswers.get(sid) : null
  if (!rec && sid) rec = pendingShotAnswers.get(bareId(sid))
  if (!rec) {
    // 插件刚重载丢了内存记录：answer-path 文件里还是这一轮的路径，就用它兜底
    const ap = readTextTrim(ANSWER_PATH_FILE)
    if (ap) rec = { path: ap, at: 0 }
  }
  if (!rec || !rec.path) {
    throw new Error('当前没有等待回传的截图提问（可能已超时，或不是从悬浮球发起的）')
  }
  const ok = writeFileAtomic(rec.path, text)
  if (!ok) throw new Error('写入答案文件失败：' + rec.path)
  try { writeState('答案已提交', 'ask-answered') } catch {}
  hostLog('shot_answer: 已提交 ' + text.length + ' 字 -> ' + rec.path + '（session=' + sid + '）')
  return { ok: true, chars: text.length }
}

function registerShotAnswerTool(ctx) {
  if (shotAnswerToolRegistered) return
  let tools = null
  try { tools = ctx && ctx.tools } catch {}
  if (!tools || typeof tools.register !== 'function') {
    try { tools = ctx && typeof ctx.get === 'function' ? ctx.get('tools') : null } catch {}
  }
  if (!tools || typeof tools.register !== 'function') {
    hostLog('shot_answer: tools 服务不可用，未注册（仍可走旧的写文件回传）')
    return
  }
  try {
    const dispose = tools.register({
      name: 'shot_answer',
      description:
        '把「截图提问」的答案原文提交到悬浮球面板显示。收到 [截图提问] 消息并回答完后调用一次；text 填完整答案原文（不要前言、不要解释）。成功后面板会立刻显示答案。',
      parameters: {
        type: 'object',
        properties: {
          text: { type: 'string', description: '完整答案原文（不要前言、不要解释）' },
        },
        required: ['text'],
        additionalProperties: false,
      },
      output: {
        schema: {
          type: 'object',
          properties: { ok: { type: 'boolean' }, chars: { type: 'number' } },
          required: ['ok'],
          additionalProperties: false,
        },
        render: (_args, value) => [
          { type: 'text', text: '已提交给截图提问面板（' + ((value && typeof value.chars === 'number') ? value.chars : 0) + ' 字）。' },
        ],
      },
      async execute(args, exec) {
        return executeShotAnswer(args, exec)
      },
    })
    shotAnswerToolRegistered = true
    shotAnswerDisposer = typeof dispose === 'function' ? dispose : null
    hostLog('shot_answer 工具已注册（tools.register）')
  } catch (e) {
    hostLog('shot_answer 注册失败：' + errMsg(e))
  }
}

// ---------------------------------------------------------------------------
// 插件入口
// ---------------------------------------------------------------------------
function apply(root) {
  // 允许同一模块实例被重新 apply（DSH 重载插件时）：重置每实例的状态
  rootRef = root
  startedAt = Date.now()
  setupDone = false
  serviceReady = false
  registeredRoutes = []
  disposers = []
  shotAnswerToolRegistered = false
  shotAnswerDisposer = null
  try { pendingShotAnswers.clear() } catch {}

  migrateLegacyData()
  try { ensureDir(DATA_DIR) } catch {}
  hostLog('==== dsh-shot-ask v' + PKG_VERSION + ' apply（DSH_HOME=' + DSH_HOME + '，DATA_DIR=' + DATA_DIR + '）====')

  // 1) 自动起球：约 3 秒后，若 hudPidRaw() 为 0 则拉起 HUD（不依赖任何 DSH 服务）
  effectRoot(root, () => {
    if (!CONFIG.ball || !CONFIG.ball.autoStart) return () => {}
    const t = setTimeout(async () => {
      try {
        const pid = hudPidRaw()
        if (pid > 0) {
          hostLog('自动起球：已有活 pid=' + pid + '，跳过')
          return
        }
        hostLog('自动起球：直接把球拉起来（不依赖任何服务）')
        const r = await hudStart('自动起球')
        hostLog('自动起球结果 ok=' + !!(r && r.ok) + ' msg=' + (r && r.msg ? r.msg : '') + (r && r.pid ? ' pid=' + r.pid : ''))
      } catch (e) {
        hostLog('自动起球异常：' + errMsg(e))
      }
    }, 3000)
    t.unref?.()
    return () => {
      try { clearTimeout(t) } catch {}
    }
  })

  // 2) fs.watch DATA_DIR：ask.request → 处理；sessions.want → 删掉并立即 dump
  effectRoot(root, () => {
    let watcher = null
    try {
      watcher = fs.watch(DATA_DIR, { persistent: false }, (_evt, filename) => {
        try {
          const name = filename === null || filename === undefined ? '' : String(filename).toLowerCase()
          if (!name) {
            // 某些平台不给 filename：直接探一下两个文件
            if (fs.existsSync(ASK_REQUEST)) handleAskRequest(root)
            if (fs.existsSync(SESSIONS_WANT)) handleSessionsWant(root)
            return
          }
          if (name === 'ask.request') handleAskRequest(root)
          else if (name === 'sessions.want') handleSessionsWant(root)
        } catch (e) {
          hostLog('fs.watch 回调异常：' + errMsg(e))
        }
      })
      watcher.on('error', (e) => hostLog('fs.watch error：' + errMsg(e)))
      hostLog('fs.watch 已挂上：' + DATA_DIR)
    } catch (e) {
      hostLog('fs.watch 失败（ask.request 可能收不到；可改用 HTTP /hud/ask）：' + errMsg(e))
      watcher = null
    }
    return () => {
      try {
        if (watcher) watcher.close()
      } catch {}
    }
  })

  // 3) 会话列表：约 500ms 后 dump 一次，之后每 20 秒
  effectRoot(root, () => {
    const t0 = setTimeout(() => {
      dumpSessions(root)
    }, 500)
    const iv = setInterval(() => {
      dumpSessions(root)
    }, 20000)
    t0.unref?.()
    iv.unref?.()
    return () => {
      try { clearTimeout(t0) } catch {}
      try { clearInterval(iv) } catch {}
    }
  })

  // 4) 用 inject 拿带 webServer 的 ctx（只在这里注册路由）
  try {
    if (root && typeof root.inject === 'function') {
      root.inject(['webServer'], (ctx) => {
        try {
          runSetup(ctx)
        } catch (e) {
          hostLog('inject(webServer) 回调异常：' + errMsg(e))
        }
      })
    } else {
      hostLog('root.inject 不可用：无法注册 HTTP 路由（ask.request 主路径仍可用）')
    }
  } catch (e) {
    hostLog('root.inject(webServer) 调用失败：' + errMsg(e))
  }

  // 4b) P0-B：拿 tools 服务，注册 shot_answer 回传工具（拿不到也不影响旧的写文件回传）
  try {
    if (root && typeof root.inject === 'function') {
      root.inject(['tools'], (ctx) => {
        try {
          registerShotAnswerTool(ctx)
        } catch (e) {
          hostLog('inject(tools) 回调异常：' + errMsg(e))
        }
      })
    }
  } catch (e) {
    hostLog('root.inject(tools) 调用失败：' + errMsg(e))
  }

  // 5) 兜底：每 300ms 看 root.get('webServer')，30 秒还没等到就日志报警（绝不拿 root 去注册路由）
  effectRoot(root, () => {
    const t0 = Date.now()
    let warned = false
    let seen = false
    const iv = setInterval(() => {
      try {
        if (setupDone || warned) return
        let ws = null
        try {
          ws = root && typeof root.get === 'function' ? root.get('webServer') : null
        } catch {}
        if (ws) seen = true
        if (Date.now() - t0 >= 30000) {
          warned = true
          hostLog(
            '启动 30 秒还没等到 webServer 就绪（root.get 观察=' +
              (seen ? '有服务但 inject 回调没来' : '仍为空') +
              '）：HTTP 路由未注册；ask.request 主路径不受影响',
          )
          try { clearInterval(iv) } catch {}
        }
      } catch {}
    }, 300)
    iv.unref?.()
    return () => {
      try { clearInterval(iv) } catch {}
    }
  })

  // 6) 60 秒自检：服务没就绪就写日志
  effectRoot(root, () => {
    const t = setTimeout(() => {
      try {
        if (!serviceReady) {
          hostLog('启动 60 秒自检：HTTP 服务还没就绪（routes=' + registeredRoutes.length + '，setupDone=' + setupDone + '）')
        }
      } catch {}
    }, 60000)
    t.unref?.()
    return () => {
      try { clearTimeout(t) } catch {}
    }
  })
}

export default {
  name: PLUGIN_NAME,
  apply,
}

// 供可能的内部诊断/单测使用（默认导出才是插件契约）
export {
  hudPidRaw,
  hudStart,
  hudStop,
  resolveAskSession,
  buildAskText,
  handleAskRequest,
  dumpSessions,
  explainConfig,
  loadConfig,
  DEFAULTS,
}
