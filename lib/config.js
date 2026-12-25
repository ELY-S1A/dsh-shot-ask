// ============================================================================
// lib/config.js — dsh-shot-ask 配置
// ----------------------------------------------------------------------------
// 优先级：环境变量 > $DSH_HOME\shot-ask\config.json > DEFAULTS。
// 环境变量在模块加载时读一次（CONFIG = loadConfig()）；文件不存在时不创建。
// ============================================================================
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

export const DSH_HOME = process.env.DSH_HOME || path.join(os.homedir(), '.dsh')
export const DATA_DIR = path.join(DSH_HOME, 'shot-ask')
export const CONFIG_FILE = path.join(DATA_DIR, 'config.json')

export const DEFAULTS = {
  v: 1,
  askSession: '',
  askPrompt: '',
  pickWorkspaces: [],
  autoPickNewest: false,
  trustedHosts: [],
  ball: {
    useRegion: false,
    autoStart: true,
  },
}

const ENV_NAMES = {
  askSession: 'DSHW_SHOT_ASK_SESSION',
  askPrompt: 'DSHW_SHOT_ASK_PROMPT',
  pickWorkspaces: 'DSHW_SHOT_PICK_WORKSPACES',
  trustedHosts: 'DSHW_SHOT_TRUSTED_HOSTS',
  autoPickNewest: 'DSHW_SHOT_AUTO_PICK_NEWEST',
  useRegion: 'DSHW_SHOT_USE_REGION',
  autoStart: 'DSHW_SHOT_AUTO_START_BALL',
}

function envRaw(name) {
  const v = process.env[name]
  if (v === undefined || v === null) return undefined
  const s = String(v)
  // 空字符串（含纯空白）视作“没给”，继续用文件值/默认
  if (s.trim() === '') return undefined
  return s
}

// '0' / 'false' / 'no' -> false；其它非空字符串 -> true；空/无效 -> undefined
function toBool(v) {
  if (typeof v === 'boolean') return v
  if (typeof v === 'number') return v !== 0
  if (typeof v === 'string') {
    const s = v.trim().toLowerCase()
    if (s === '') return undefined
    if (s === '0' || s === 'false' || s === 'no') return false
    return true
  }
  return undefined
}

function strOrUndef(v) {
  if (typeof v === 'string') return v
  if (typeof v === 'number' || typeof v === 'boolean') return String(v)
  return undefined
}

function splitList(v) {
  return String(v)
    .split(/[,，]/)
    .map((x) => x.trim())
    .filter(Boolean)
}

function normList(v) {
  if (Array.isArray(v)) {
    return v
      .filter((x) => x !== null && x !== undefined)
      .map((x) => String(x).trim())
      .filter(Boolean)
  }
  if (typeof v === 'string') return splitList(v)
  return undefined
}

function readConfigFile() {
  try {
    const txt = fs.readFileSync(CONFIG_FILE, 'utf8').replace(/^\uFEFF/, '')
    const j = JSON.parse(txt)
    if (j && typeof j === 'object' && !Array.isArray(j)) return j
  } catch {
    // 不存在 / 读失败 / 不是 JSON：当 {} 处理，不创建文件
  }
  return {}
}

// 逐字段拼一个全新的普通对象（数组也是新数组；ball 是新对象）。
// 这样 DEFAULTS 的嵌套对象不会被改到，新加字段也不会因为共享引用而丢。
function loadConfigWithSources() {
  const file = readConfigFile()
  const has = (k) => Object.prototype.hasOwnProperty.call(file, k)
  const sources = {}

  // v -------------------------------------------------------------------------
  let v = DEFAULTS.v
  sources.v = 'default'
  if (has('v') && Number.isFinite(Number(file.v))) {
    v = Number(file.v)
    sources.v = 'config.json'
  }

  // askSession ----------------------------------------------------------------
  let askSession = DEFAULTS.askSession
  sources.askSession = 'default'
  if (has('askSession')) {
    const s = strOrUndef(file.askSession)
    if (s !== undefined) {
      askSession = s
      sources.askSession = 'config.json'
    }
  }
  {
    const e = envRaw(ENV_NAMES.askSession)
    if (e !== undefined) {
      askSession = e
      sources.askSession = 'env:' + ENV_NAMES.askSession
    }
  }

  // askPrompt -----------------------------------------------------------------
  let askPrompt = DEFAULTS.askPrompt
  sources.askPrompt = 'default'
  if (has('askPrompt')) {
    const s = strOrUndef(file.askPrompt)
    if (s !== undefined) {
      askPrompt = s
      sources.askPrompt = 'config.json'
    }
  }
  {
    const e = envRaw(ENV_NAMES.askPrompt)
    if (e !== undefined) {
      askPrompt = e
      sources.askPrompt = 'env:' + ENV_NAMES.askPrompt
    }
  }

  // pickWorkspaces ------------------------------------------------------------
  let pickWorkspaces = []
  sources.pickWorkspaces = 'default'
  if (has('pickWorkspaces')) {
    const arr = normList(file.pickWorkspaces)
    if (arr !== undefined) {
      pickWorkspaces = arr
      sources.pickWorkspaces = 'config.json'
    }
  }
  {
    const e = envRaw(ENV_NAMES.pickWorkspaces)
    if (e !== undefined) {
      pickWorkspaces = splitList(e)
      sources.pickWorkspaces = 'env:' + ENV_NAMES.pickWorkspaces
    }
  }

  // autoPickNewest ------------------------------------------------------------
  let autoPickNewest = DEFAULTS.autoPickNewest
  sources.autoPickNewest = 'default'
  if (has('autoPickNewest')) {
    const b = toBool(file.autoPickNewest)
    if (b !== undefined) {
      autoPickNewest = b
      sources.autoPickNewest = 'config.json'
    }
  }
  {
    const e = toBool(envRaw(ENV_NAMES.autoPickNewest))
    if (e !== undefined) {
      autoPickNewest = e
      sources.autoPickNewest = 'env:' + ENV_NAMES.autoPickNewest
    }
  }

  // trustedHosts --------------------------------------------------------------
  let trustedHosts = []
  sources.trustedHosts = 'default'
  if (has('trustedHosts')) {
    const arr = normList(file.trustedHosts)
    if (arr !== undefined) {
      trustedHosts = arr
      sources.trustedHosts = 'config.json'
    }
  }
  {
    const e = envRaw(ENV_NAMES.trustedHosts)
    if (e !== undefined) {
      trustedHosts = splitList(e)
      sources.trustedHosts = 'env:' + ENV_NAMES.trustedHosts
    }
  }

  // ball.useRegion ------------------------------------------------------------
  const ballFile =
    has('ball') && file.ball && typeof file.ball === 'object' && !Array.isArray(file.ball) ? file.ball : {}
  let useRegion = DEFAULTS.ball.useRegion
  sources['ball.useRegion'] = 'default'
  {
    // 兼容可能存在的旧顶层 useRegion（没有嵌套字段时才看）
    const raw = ballFile.useRegion !== undefined ? ballFile.useRegion : has('useRegion') ? file.useRegion : undefined
    if (raw !== undefined) {
      const b = toBool(raw)
      if (b !== undefined) {
        useRegion = b
        sources['ball.useRegion'] = 'config.json'
      }
    }
  }
  {
    const e = toBool(envRaw(ENV_NAMES.useRegion))
    if (e !== undefined) {
      useRegion = e
      sources['ball.useRegion'] = 'env:' + ENV_NAMES.useRegion
    }
  }

  // ball.autoStart ------------------------------------------------------------
  let autoStart = DEFAULTS.ball.autoStart
  sources['ball.autoStart'] = 'default'
  if (ballFile.autoStart !== undefined) {
    const b = toBool(ballFile.autoStart)
    if (b !== undefined) {
      autoStart = b
      sources['ball.autoStart'] = 'config.json'
    }
  }
  {
    const e = toBool(envRaw(ENV_NAMES.autoStart))
    if (e !== undefined) {
      autoStart = e
      sources['ball.autoStart'] = 'env:' + ENV_NAMES.autoStart
    }
  }

  return {
    cfg: {
      v,
      askSession,
      askPrompt,
      pickWorkspaces,
      autoPickNewest,
      trustedHosts,
      ball: {
        useRegion,
        autoStart,
      },
    },
    sources,
  }
}

// 记住最近一次 loadConfig() 的来源，explainConfig() 用来说明 CONFIG 各字段从哪来
let bootSources = {}

export function loadConfig() {
  const r = loadConfigWithSources()
  bootSources = r.sources
  return r.cfg
}

export const CONFIG = loadConfig()

function displayValue(v) {
  if (Array.isArray(v)) return v.join(', ')
  if (typeof v === 'boolean') return v ? 'true' : 'false'
  if (v === null || v === undefined) return ''
  return String(v)
}

// 给人看的生效配置表：[名字, 生效值, 来源]
export function explainConfig() {
  const c = CONFIG
  const s = bootSources
  const rows = [
    ['v', displayValue(c.v), s.v || 'default'],
    ['askSession', displayValue(c.askSession), s.askSession || 'default'],
    ['askPrompt', displayValue(c.askPrompt), s.askPrompt || 'default'],
    ['pickWorkspaces', displayValue(c.pickWorkspaces), s.pickWorkspaces || 'default'],
    ['autoPickNewest', displayValue(c.autoPickNewest), s.autoPickNewest || 'default'],
    ['trustedHosts', displayValue(c.trustedHosts), s.trustedHosts || 'default'],
    ['ball.useRegion', displayValue(c.ball.useRegion), s['ball.useRegion'] || 'default'],
    ['ball.autoStart', displayValue(c.ball.autoStart), s['ball.autoStart'] || 'default'],
  ]
  return {
    CONFIG_FILE,
    DSH_HOME,
    DATA_DIR,
    rows,
    exists: fs.existsSync(CONFIG_FILE),
  }
}
