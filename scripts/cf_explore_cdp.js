#!/usr/bin/env node
// The exploratory engine's session daemon. `cf_explore.rb start` launches one
// per session, detached. It alone owns the CDP connection to the session's
// browserless container and its one persistent page, so the page, the refs and
// the network guard survive across the many short CLI turns that drive it.
// No Chrome extension and no npm dependency: it speaks raw CDP over the
// WebSocket and fetch that ship with Node. The protocol, charter safety and
// finalization order are in skills/qa/reference/engine-contract.md.
//
// Wire: newline-delimited JSON over <session dir>/daemon.sock.
//   request  { id, op, args, generation }
//   response { id, ok, result } | { id, ok: false, error: { code, message } }
import net from 'node:net'
import fs from 'node:fs'
import path from 'node:path'
import { spawn } from 'node:child_process'

const argv = process.argv.slice(2)
const flag = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined }
const DIR = flag('--session-dir') ? path.resolve(flag('--session-dir')) : undefined
const HANDOFF = flag('--handoff')
const RUBY = flag('--ruby') || 'ruby'
const WS_URL = process.env.CF_EXPLORE_WS
delete process.env.CF_EXPLORE_WS
if (!DIR || !WS_URL) {
  console.error('usage: CF_EXPLORE_WS=<ws> cf_explore_cdp.js --session-dir <dir> [--handoff <rb>] [--ruby <ruby>]')
  process.exit(2)
}

const sessionFile = path.join(DIR, 'session.json')
const stepsFile = path.join(DIR, 'steps.jsonl')
// Unix socket paths are capped near 100 bytes and a session dir can be deeper,
// so the daemon binds a relative name from inside its own dir.
const sockName = 'daemon.sock'
const sockPath = path.join(DIR, sockName)
const shotsDir = path.join(DIR, 'screenshots')
const framesDir = path.join(DIR, 'frames')
const framesFile = path.join(DIR, 'frames.jsonl')
const charter = JSON.parse(fs.readFileSync(path.join(DIR, 'charter.json'), 'utf8'))

const IDLE_MS = Number(process.env.CF_EXPLORE_IDLE_MS) || 15 * 60 * 1000
const WATCHDOG_MS = Number(process.env.CF_EXPLORE_WATCHDOG_MS) || (charter.timebox_min + 5) * 60 * 1000
const NAV_WAIT_MS = 15000
// Each CDP command answers in well under a second (a whole boot measured 0.5 s
// idle, 3.3 s with every core saturated); a call silent this long is stuck.
const CDP_CALL_MS = Number(process.env.CF_EXPLORE_CDP_CALL_MS) || 15000
const DRAIN_MS = 30000
const TEXT_LIMIT = 512
const NODE_LIMIT = 200
const SAFE_METHODS = new Set(['GET', 'HEAD', 'OPTIONS'])
const LOCAL_ALIASES = new Set(['localhost', '127.0.0.1', '[::1]'])
const SECRET_PARAMS = ['token', 'code', 'key', 'secret', 'session', 'sig', ...(charter.redact_params || [])].map((p) => String(p).toLowerCase())
const secretParam = (name) => { const k = String(name).toLowerCase(); return SECRET_PARAMS.some((s) => k === s || k.endsWith(`_${s}`) || k.endsWith(`-${s}`)) }
// Screencast frames kept per session, and the least gap between two of them.
const FRAME_CAP = 600
const FRAME_GAP_MS = 250
const RISKY_LABEL = /\b(delete|remove|pay|purchase|buy|send|invite|publish)\b/i
const INTERACTIVE = new Set(['button', 'link', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox',
  'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'switch', 'slider', 'spinbutton', 'option',
  'treeitem', 'listbox'])
const KEYS = {
  Enter: [13, '\r'], Tab: [9], Escape: [27], Backspace: [8], Delete: [46], ArrowUp: [38], ArrowDown: [40],
  ArrowLeft: [37], ArrowRight: [39], Home: [36], End: [35], PageUp: [33], PageDown: [34], Space: [32, ' '],
}
const MODIFIERS = { Alt: 1, Control: 2, Ctrl: 2, Meta: 4, Shift: 8 }
const THROTTLE = {
  slow3g: { offline: false, latency: 2000, downloadThroughput: 50 * 1024, uploadThroughput: 50 * 1024 },
  fast3g: { offline: false, latency: 562, downloadThroughput: 180 * 1024, uploadThroughput: 84 * 1024 },
  offline: { offline: true, latency: 0, downloadThroughput: 0, uploadThroughput: 0 },
  none: { offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1 },
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const clip = (text) => String(text ?? '').slice(0, TEXT_LIMIT)
const now = () => new Date().toISOString()

function readSession() { return JSON.parse(fs.readFileSync(sessionFile, 'utf8')) }
function patchSession(patch) {
  const next = { ...readSession(), ...patch }
  const tmp = `${sessionFile}.tmp`
  fs.writeFileSync(tmp, JSON.stringify(next, null, 2), { mode: 0o600 })
  fs.renameSync(tmp, sessionFile)
  return next
}

// Hosts a container cannot reach as written map to the host alias, for goto
// targets and for the allowed-origin list alike.
function containerize(raw) {
  try {
    const url = new URL(raw)
    if (LOCAL_ALIASES.has(url.hostname)) url.hostname = 'host.docker.internal'
    return url.toString()
  } catch { return raw }
}
const originOf = (raw) => { try { return new URL(raw).origin } catch { return null } }
const allowedOrigins = new Set(charter.allowed_origins.map((o) => originOf(containerize(o))))
const writesOpen = charter.allow_writes === true
const isLocal = charter.environment === 'local'

function redactUrl(raw) {
  try {
    const url = new URL(raw)
    for (const key of [...url.searchParams.keys()]) {
      if (secretParam(key)) url.searchParams.set(key, 'redacted')
    }
    return url.toString()
  } catch { return clip(raw) }
}

// Evidence policy for free text (console errors, failed requests, step values):
// no bearer tokens, no Authorization or Cookie header text, no secret query
// values, no SSN or card shaped numbers, then truncated. Mirrors
// scripts/cf_explore_redact.rb, which applies it again when the bundle is built.
const SSN_RE = /\b\d{3}-\d{2}-\d{4}\b/g
const CARD_RE = /\b\d(?:[ -]?\d){12,18}\b/g
function scrubText(raw) {
  let out = String(raw ?? '')
  out = out.replace(/\b(Authorization|Proxy-Authorization|Cookie|Set-Cookie|X-Api-Key)\s*[:=][^\r\n]*/gi, '$1: [redacted]')
  out = out.replace(/\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{6,}/gi, '$1 [redacted]')
  out = out.replace(/https?:\/\/[^\s)>\]"'<]*/g, (m) => {
    const trail = (m.match(/[.,;:]+$/) || [''])[0]
    return redactUrl(trail ? m.slice(0, -trail.length) : m) + trail
  })
  out = out.replace(/(?<=[?&;\s])([A-Za-z0-9_.-]+)=([^&\s"'<>]+)/g, (m, k) => (secretParam(k) ? `${k}=redacted` : m))
  out = out.replace(SSN_RE, '[redacted]').replace(CARD_RE, '[redacted]')
  return clip(out)
}

function globToRegExp(glob) {
  const body = glob.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.')
  return new RegExp(`^${body}$`)
}
const offLimitsUrls = (charter.off_limits || []).filter((e) => e.startsWith('url:')).map((e) => globToRegExp(containerize(e.slice(4).trim())))
const offLimitsSelectors = (charter.off_limits || []).filter((e) => e.startsWith('selector:')).map((e) => e.slice(9).trim())
const offLimitsText = (charter.off_limits || []).filter((e) => !/^(url|selector):/.test(e))
const matchesOffLimits = (raw) => offLimitsUrls.some((re) => re.test(raw))

// Why a request must not leave the browser, or null to let it through.
function verdict(raw, method) {
  if (/^(data|blob|about):/i.test(raw)) return null
  const origin = originOf(raw)
  if (!origin || !allowedOrigins.has(origin)) return 'origin_not_allowed'
  if (matchesOffLimits(raw)) return 'off_limits'
  if (!isLocal && !writesOpen && !SAFE_METHODS.has(method.toUpperCase())) return 'write_blocked'
  return null
}

// ---- CDP over a WebSocket -------------------------------------------------

class Cdp {
  constructor(url) { this.url = url; this.nextId = 1; this.pending = new Map(); this.handlers = []; this.closed = false }
  open() {
    return new Promise((resolve, reject) => {
      this.ws = new WebSocket(this.url)
      this.ws.onopen = () => resolve()
      this.ws.onerror = (event) => reject(new Error(`cdp connect failed: ${event.message || 'error'}`))
      this.ws.onmessage = (event) => this.dispatch(JSON.parse(event.data))
      this.ws.onclose = () => {
        this.closed = true
        for (const { reject: fail } of this.pending.values()) fail(new Error('cdp closed'))
        this.pending.clear()
        this.onclose?.()
      }
    })
  }
  dispatch(msg) {
    if (msg.id) {
      const waiter = this.pending.get(msg.id)
      if (!waiter) return
      this.pending.delete(msg.id)
      msg.error ? waiter.reject(new Error(`${waiter.method}: ${msg.error.message}`)) : waiter.resolve(msg.result)
    } else if (msg.method) {
      for (const handler of this.handlers) handler(msg.method, msg.params || {}, msg.sessionId)
    }
  }
  send(method, params = {}, sessionId) {
    if (this.closed) return Promise.reject(new Error('cdp closed'))
    const id = this.nextId++
    const started = Date.now()
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id)
        const err = new CdpTimeout(method, Date.now() - started)
        console.error(err.message)
        reject(err)
      }, CDP_CALL_MS)
      const settle = (fn) => (value) => { clearTimeout(timer); fn(value) }
      this.pending.set(id, { resolve: settle(resolve), reject: settle(reject), method })
      this.ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }))
    })
  }
  on(handler) { this.handlers.push(handler); return handler }
  off(handler) { this.handlers = this.handlers.filter((h) => h !== handler) }
  close() { try { this.ws.close() } catch { /* already gone */ } }
}

const cdp = new Cdp(WS_URL)
let sid = null
let mainTargetId = null
const page = (method, params) => cdp.send(method, params, sid)

// ---- session state --------------------------------------------------------

const startedAt = Date.now()
let generation = 0
let refs = new Map() // index -> { backend, role, name }
let stepN = 0
let acts = 0
let shotN = 0
let lastRequestAt = Date.now()
let consoleErrors = []
let failedRequests = []
let currentUrl = ''
let frameN = 0
let lastFrameAt = 0
const seenBlocks = new Set()
let throttleProfile = 'none'
let finalizing = null
let closing = false

function appendStep(row) {
  stepN += 1
  const full = { n: stepN, ts: now(), ...row }
  fs.appendFileSync(stepsFile, `${JSON.stringify(full)}\n`, { mode: 0o600 })
  return full
}

function recordBlock(reason, method, raw) {
  const url = redactUrl(raw)
  const key = `${reason} ${method} ${url}`
  if (seenBlocks.has(key) || seenBlocks.size >= 200) return
  seenBlocks.add(key)
  appendStep({ op: 'blocked', reason, method, url })
}

function wireEvents() {
  cdp.on((method, params, fromSession) => {
    if (method === 'Fetch.requestPaused') return onPaused(params, fromSession)
    if (method === 'Page.screencastFrame') return onFrame(params)
    // Nothing is captured while the page matches an off-limits pattern.
    const capture = !matchesOffLimits(currentUrl)
    if (method === 'Runtime.exceptionThrown') {
      if (capture) consoleErrors.push({ kind: 'exception', text: scrubText(params.exceptionDetails?.exception?.description || params.exceptionDetails?.text) })
    } else if (method === 'Runtime.consoleAPICalled' && params.type === 'error') {
      if (capture) consoleErrors.push({ kind: 'console', text: scrubText((params.args || []).map((a) => a.value ?? a.description ?? '').join(' ')) })
    } else if (method === 'Log.entryAdded' && params.entry?.level === 'error') {
      if (capture) consoleErrors.push({ kind: 'log', text: scrubText(params.entry.text) })
    } else if (method === 'Network.loadingFailed' && params.errorText && !params.blockedReason && params.errorText !== 'net::ERR_BLOCKED_BY_CLIENT') {
      if (capture) failedRequests.push({ error: scrubText(params.errorText), request_id: params.requestId })
    } else if (method === 'Network.responseReceived' && params.response?.status >= 400) {
      if (capture) failedRequests.push({ url: redactUrl(params.response.url), status: params.response.status })
    } else if (method === 'Page.navigatedWithinDocument') {
      currentUrl = params.url || currentUrl
    } else if (method === 'Page.frameNavigated' && !params.frame?.parentId) {
      currentUrl = params.frame?.url || currentUrl
      generation += 1
      refs = new Map()
    } else if (method === 'Target.attachedToTarget') {
      onNewTarget(params)
    } else if (method === 'Page.javascriptDialogOpening') {
      appendStep({ op: 'dialog', dialog: params.type, text: clip(params.message) })
      page('Page.handleJavaScriptDialog', { accept: params.type === 'alert' }).catch(() => {})
    }
  })
}

// A new top-level target (a popup, a worker) is a second browser the guard has
// not seen. It arrives paused; close a page before it runs a single request,
// and put the same interception on anything else before letting it start.
async function onNewTarget(params) {
  const info = params.targetInfo || {}
  if (info.targetId === mainTargetId) return
  const child = params.sessionId
  try {
    if (info.type === 'page') {
      if (info.openerId) appendStep({ op: 'popup_blocked', reason: 'new_target', url: redactUrl(info.url || '') })
      await cdp.send('Target.closeTarget', { targetId: info.targetId })
      return
    }
    await cdp.send('Fetch.enable', { patterns: [{ urlPattern: '*' }] }, child).catch(() => {})
    await cdp.send('Runtime.runIfWaitingForDebugger', {}, child)
  } catch { /* the target went away */ }
}

// Pages are made to open in place, so a click on target=_blank or a
// window.open stays in the one guarded page instead of spawning another.
// The same script blurs fields that hold secrets (password, autocomplete
// cc-*, secret-named, or holding an SSN or card shaped value), so screenshots
// and screencast frames never carry them. It is a function so its regexes
// survive being sent to the page as source text.
function inPageGuard(allowed) {
  window.open = function (url) { if (url) location.href = url; return null }
  const strip = (event) => {
    const el = event.target && event.target.closest ? event.target.closest('a[target], form[target]') : null
    if (el) el.removeAttribute('target')
  }
  addEventListener('click', strip, true)
  addEventListener('submit', strip, true)
  // Fetch interception does not see WebSocket traffic, so the constructor
  // refuses origins outside the charter (best effort, in the page itself).
  const Native = window.WebSocket
  window.WebSocket = function (url, protocols) {
    const origin = new URL(url, location.href).origin.replace(/^ws/, 'http')
    if (!allowed.includes(origin)) throw new DOMException('blocked by the exploratory charter', 'SecurityError')
    return protocols === undefined ? new Native(url) : new Native(url, protocols)
  }
  window.WebSocket.prototype = Native.prototype
  Object.assign(window.WebSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 })
  const style = document.createElement('style')
  const nameParts = ['pass', 'secret', 'token', 'card', 'ssn', 'cvv', 'cvc']
  const namedSelectors = nameParts.flatMap((w) => ['name', 'id', 'aria-label', 'placeholder'].map((a) => `:is(input,textarea)[${a}*="${w}" i]`))
  style.textContent = `input[type=password],input[autocomplete^="cc-"],input[autocomplete="one-time-code"],input[autocomplete$="-password"],[data-cf-redact],${namedSelectors.join(',')}{filter:blur(8px)!important}`
  const addStyle = () => { if (document.documentElement) { document.documentElement.appendChild(style); return true } return false }
  if (!addStyle()) document.addEventListener('readystatechange', addStyle, { once: true })
  const named = /(pass|secret|token|card|ssn|cvv|cvc)/i
  const shaped = /\b\d{3}-\d{2}-\d{4}\b|\b\d(?:[ -]?\d){12,18}\b/
  // The one sensitivity check: used by the marker, the snapshot, fill and the
  // keystroke log. It reads the type, autocomplete hints, the full accessible
  // name (for and wrapping labels, aria-label, aria-labelledby), name, id and
  // the redact mark. When the node is not a field it cannot read, it is a secret.
  window.__cfIsSensitive = (el) => {
    try {
      if (!el || !el.getAttribute) return true
      if (el.hasAttribute('data-cf-redact')) return true
      const ac = String(el.getAttribute('autocomplete') || '').toLowerCase()
      if (String(el.type || '').toLowerCase() === 'password' || /^cc-/.test(ac) || ['current-password', 'new-password', 'one-time-code'].includes(ac)) return true
      const labelled = (el.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean).map((id) => document.getElementById(id)?.textContent || '')
      const labels = el.labels ? [...el.labels].map((l) => l.textContent || '') : []
      const hay = [el.name, el.id, el.getAttribute('aria-label'), el.getAttribute('placeholder'), ...labelled, ...labels].join(' ')
      return named.test(hay)
    } catch { return true }
  }
  window.__cfMark = () => {
    for (const el of document.querySelectorAll('input,textarea')) {
      if (window.__cfIsSensitive(el) || shaped.test(el.value || '')) el.setAttribute('data-cf-redact', '')
    }
  }
  addEventListener('input', () => window.__cfMark(), true)
  addEventListener('change', () => window.__cfMark(), true)
  setInterval(() => window.__cfMark(), 400)
  // Mark prefilled values as soon as they land in the DOM, before the 400 ms
  // tick, so no screencast frame shows an unmarked secret.
  const watch = () => {
    window.__cfMark()
    if (document.documentElement) new MutationObserver(() => window.__cfMark()).observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['value', 'for', 'aria-label', 'aria-labelledby'] })
  }
  if (document.documentElement) watch()
  else document.addEventListener('readystatechange', watch, { once: true })
  document.addEventListener('DOMContentLoaded', () => window.__cfMark(), { once: true })
}
const IN_PLACE = `(${inPageGuard.toString()})(${JSON.stringify([...allowedOrigins])})`

async function onPaused(params, fromSession) {
  const { requestId, request } = params
  const reason = verdict(request.url, request.method)
  try {
    if (reason) {
      recordBlock(reason, request.method, request.url)
      await cdp.send('Fetch.failRequest', { requestId, errorReason: 'BlockedByClient' }, fromSession)
    } else {
      await cdp.send('Fetch.continueRequest', { requestId }, fromSession)
    }
  } catch { /* the request died while paused */ }
}

function waitEvent(name, ms) {
  return new Promise((resolve) => {
    const done = (hit) => { clearTimeout(timer); cdp.off(handler); resolve(hit) }
    const timer = setTimeout(() => done(false), ms)
    const handler = cdp.on((method) => { if (method === name) done(true) })
  })
}

async function evalPage(expression) {
  const res = await page('Runtime.evaluate', { expression, returnByValue: true })
  return res.result?.value
}

class OpError extends Error {
  constructor(code, message, extra = {}) { super(message); this.code = code; this.extra = extra }
}

// A timed-out command is not cancelled in the browser and may still land, so
// it is never retried or replaced by a fallback that would act a second time.
class CdpTimeout extends OpError {
  constructor(method, ms) { super('cdp_timeout', `cdp ${method} timed out after ${ms} ms`, { method }) }
}

// ---- observe --------------------------------------------------------------

function prop(node, name) {
  const found = (node.properties || []).find((p) => p.name === name)
  return found ? found.value?.value : undefined
}

async function observe() {
  generation += 1
  refs = new Map()
  const url = await evalPage('location.href')
  const title = await evalPage('document.title')
  if (matchesOffLimits(url)) {
    consoleErrors = []
    failedRequests = []
    appendStep({ op: 'observe', generation, url: redactUrl(url), off_limits: true })
    return { generation, url: redactUrl(url), title: '', off_limits: true, nodes: [], console_errors: [], failed_requests: [], screenshot: null }
  }
  const { nodes } = await page('Accessibility.getFullAXTree')
  const out = []
  for (const node of nodes) {
    if (node.ignored || !node.backendDOMNodeId || out.length >= NODE_LIMIT) continue
    const role = node.role?.value
    const isHeading = role === 'heading'
    if (!INTERACTIVE.has(role) && !isHeading) continue
    const entry = { role, name: clip(String(node.name?.value || '').trim()) }
    if (isHeading) entry.level = prop(node, 'level')
    else {
      const ref = `${generation}.${refs.size + 1}`
      refs.set(refs.size + 1, { backend: node.backendDOMNodeId, role, name: entry.name })
      entry.ref = ref
      if (node.value?.value !== undefined && node.value.value !== '') {
        if (await sensitiveNode(node.backendDOMNodeId)) { entry.value = '[redacted]'; entry.sensitive = true }
        else entry.value = scrubText(node.value.value)
      }
      for (const key of ['disabled', 'checked', 'expanded', 'focused', 'required', 'invalid']) {
        const value = prop(node, key)
        if (value !== undefined && value !== false && value !== 'false') entry[key] = value
      }
    }
    out.push(entry)
  }
  const shot = await screenshot('observe')
  const consoleOut = consoleErrors
  const failedOut = failedRequests
  consoleErrors = []
  failedRequests = []
  appendStep({ op: 'observe', generation, url: redactUrl(url), title: clip(title), screenshot: shot, nodes: out.length,
    console_errors: consoleOut.length, failed_requests: failedOut.length,
    console_error_records: consoleOut.slice(0, 20), failed_request_records: failedOut.slice(0, 20) })
  return { generation, url: redactUrl(url), title: clip(title), nodes: out, console_errors: consoleOut,
    failed_requests: failedOut, screenshot: shot, guidance: offLimitsText, throttle: throttleProfile }
}

// Sensitivity is decided in the page by window.__cfIsSensitive, the one copy
// the visual marker also uses. A page that cannot answer counts as sensitive.
const SENSITIVE_FN = `function () {
  if (!window.__cfIsSensitive) return true
  if (window.__cfMark) window.__cfMark()
  return window.__cfIsSensitive(this)
}`

async function isSensitive(objectId) {
  try { return Boolean(await call(objectId, SENSITIVE_FN)) } catch { return true }
}

async function sensitiveNode(backendNodeId) {
  try {
    const { object } = await page('DOM.resolveNode', { backendNodeId })
    return await isSensitive(object.objectId)
  } catch { return true }
}

async function focusedSensitive() {
  try {
    const { result } = await page('Runtime.evaluate', { expression: 'document.activeElement' })
    return result?.objectId ? await isSensitive(result.objectId) : true
  } catch { return true }
}

async function screenshot(label) {
  // No capture while the page matches an off-limits pattern, and the secret
  // fields are blurred in the page before the pixels are taken.
  if (matchesOffLimits(await evalPage('location.href'))) return null
  await evalPage('window.__cfMark && window.__cfMark()')
  const { data } = await page('Page.captureScreenshot', { format: 'png' })
  shotN += 1
  const rel = path.join('screenshots', `${String(shotN).padStart(3, '0')}-${label}.png`)
  fs.writeFileSync(path.join(DIR, rel), Buffer.from(data, 'base64'), { mode: 0o600 })
  return rel
}

// ---- screencast ------------------------------------------------------------

// Frames feed session.webm. They are written in the page's blurred state, never
// while the page matches an off-limits pattern, and at most one per FRAME_GAP_MS:
// a frame that arrives too soon waits and is written then, so the last visible
// state is never dropped.
let pendingFrame = null
let pendingTimer = null

function writeFrame(data, frameUrl) {
  if (frameN >= FRAME_CAP || matchesOffLimits(frameUrl)) return
  const t = Date.now()
  lastFrameAt = t
  frameN += 1
  const file = path.join('frames', `${String(frameN).padStart(6, '0')}.jpg`)
  fs.writeFileSync(path.join(DIR, file), Buffer.from(data, 'base64'), { mode: 0o600 })
  fs.appendFileSync(framesFile, `${JSON.stringify({ n: frameN, t: t - startedAt, file, url: redactUrl(frameUrl) })}\n`, { mode: 0o600 })
}

function flushFrame() {
  clearTimeout(pendingTimer)
  pendingTimer = null
  if (pendingFrame) { const { data, url } = pendingFrame; pendingFrame = null; try { writeFrame(data, url) } catch { /* disk full or dir gone */ } }
}

function onFrame(params) {
  page('Page.screencastFrameAck', { sessionId: params.sessionId }).catch(() => {})
  if (closing) return
  // The URL is bound when the frame arrives: an off-limits frame is dropped
  // here, and an allowed one keeps its own URL even if the page moves on.
  if (matchesOffLimits(currentUrl)) { pendingFrame = null; return }
  pendingFrame = { data: params.data, url: currentUrl }
  if (Date.now() - lastFrameAt >= FRAME_GAP_MS) flushFrame()
  else if (!pendingTimer) pendingTimer = setTimeout(flushFrame, FRAME_GAP_MS)
}

// ---- act ------------------------------------------------------------------

function resolveRef(ref, reqGeneration) {
  const match = /^(\d+)\.(\d+)$/.exec(String(ref || ''))
  if (!match) throw new OpError('bad_ref', `ref must look like <generation>.<n>, got "${ref}"`)
  const gen = reqGeneration ?? Number(match[1])
  if (Number(match[1]) !== generation || gen !== generation) {
    throw new OpError('stale_ref', `ref ${ref} is from an older observe; observe again`, { current_generation: generation })
  }
  const entry = refs.get(Number(match[2]))
  if (!entry) throw new OpError('stale_ref', `ref ${ref} is not in this snapshot`, { current_generation: generation })
  return entry
}

async function nodeObject(entry) {
  try {
    const { object } = await page('DOM.resolveNode', { backendNodeId: entry.backend })
    return object.objectId
  } catch (err) {
    if (err instanceof CdpTimeout) throw err
    throw new OpError('stale_ref', `ref for "${entry.name}" no longer exists; observe again`, { current_generation: generation })
  }
}

async function call(objectId, fn, args = []) {
  const res = await page('Runtime.callFunctionOn', { objectId, functionDeclaration: fn, arguments: args.map((value) => ({ value })), returnByValue: true })
  return res.result?.value
}

async function guardElement(entry, objectId, approved) {
  for (const selector of offLimitsSelectors) {
    const hit = await call(objectId, 'function(sel){ return this.matches(sel) || !!this.closest(sel) }', [selector])
    if (hit) throw new OpError('off_limits', `"${entry.name}" is inside an off-limits selector (${selector})`)
  }
  if ((isLocal || writesOpen) && RISKY_LABEL.test(entry.name) && !approved) {
    throw new OpError('needs_approval', `"${entry.name}" looks like a destructive or outward-facing action; ask the human, then repeat with --approved`, { name: entry.name })
  }
}

// A key that acts on whatever has focus must pass the same guards as a click,
// even when the caller named no ref. Navigation keys stay free, so a guarded
// element can still be left; the destructive-label prompt applies only to the
// keys that activate (Enter, Space).
const ACTIVATION_KEYS = new Set(['Enter', 'Space'])
const FREE_KEYS = new Set(['Tab', 'Escape', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End', 'PageUp', 'PageDown'])
async function guardFocused(spec, approved) {
  const last = String(spec).split('+').pop()
  if (FREE_KEYS.has(last)) return
  const { result } = await page('Runtime.evaluate', { expression: 'document.activeElement' })
  if (!result?.objectId) return
  const label = await call(result.objectId, `function () {
    return (this.getAttribute && (this.getAttribute('aria-label') || this.getAttribute('title'))) || this.innerText || this.value || ''
  }`)
  await guardElement({ name: String(label).trim().slice(0, 200) }, result.objectId, ACTIVATION_KEYS.has(last) ? approved : true)
}

async function center(entry) {
  await page('DOM.scrollIntoViewIfNeeded', { backendNodeId: entry.backend }).catch(() => {})
  const { model } = await page('DOM.getBoxModel', { backendNodeId: entry.backend })
  const q = model.content
  return { x: (q[0] + q[2] + q[4] + q[6]) / 4, y: (q[1] + q[3] + q[5] + q[7]) / 4 }
}

async function key(spec) {
  const parts = String(spec).split('+')
  const name = parts.pop()
  const modifiers = parts.reduce((bits, part) => bits | (MODIFIERS[part] || 0), 0)
  const known = KEYS[name]
  const code = known ? known[0] : (name.length === 1 ? name.toUpperCase().charCodeAt(0) : 0)
  const text = known ? known[1] : (name.length === 1 && !(modifiers & 6) ? name : undefined)
  const base = { key: name === 'Space' ? ' ' : name, windowsVirtualKeyCode: code, nativeVirtualKeyCode: code, modifiers }
  await page('Input.dispatchKeyEvent', { type: text ? 'keyDown' : 'rawKeyDown', ...base, ...(text ? { text } : {}) })
  await page('Input.dispatchKeyEvent', { type: 'keyUp', ...base })
}

async function navigate(raw, how) {
  const loaded = waitEvent('Page.loadEventFired', NAV_WAIT_MS)
  if (how === 'goto') {
    const target = containerize(raw)
    const reason = verdict(target, 'GET')
    if (reason) { recordBlock(reason, 'GET', target); throw new OpError(reason, `navigation to ${redactUrl(target)} is blocked (${reason})`) }
    const res = await page('Page.navigate', { url: target })
    if (res.errorText) throw new OpError('navigation_failed', res.errorText)
  } else if (how === 'reload') {
    await page('Page.reload')
  } else {
    const { currentIndex, entries } = await page('Page.getNavigationHistory')
    const entry = entries[currentIndex + (how === 'back' ? -1 : 1)]
    if (!entry) throw new OpError('no_history', `nothing to go ${how} to`)
    await page('Page.navigateToHistoryEntry', { entryId: entry.id })
  }
  await loaded
  generation += 1
  refs = new Map()
}

function stepValue(op, entry, value, secret = false) {
  if (op === 'goto' && value) return redactUrl(value)
  if (op === 'fill') return secret || entry.sensitive ? '[redacted]' : scrubText(value)
  if (op === 'press') return secret ? '[redacted]' : value
  return value
}

async function act(args, reqGeneration) {
  const elapsedMin = (Date.now() - startedAt) / 60000
  if (acts >= charter.step_budget) throw new OpError('budget_exhausted', `step budget of ${charter.step_budget} is spent`)
  if (elapsedMin >= charter.timebox_min) throw new OpError('timebox_exceeded', `timebox of ${charter.timebox_min} minutes is spent`)
  const op = args.do
  const value = args.value
  let entry = null
  if (args.ref) {
    entry = resolveRef(args.ref, reqGeneration)
    const objectId = await nodeObject(entry)
    await guardElement(entry, objectId, args.approved === true)
    entry.objectId = objectId
  } else if (op === 'click' || op === 'fill') {
    throw new OpError('bad_args', `${op} needs --ref`)
  }
  const detail = {}
  if (op === 'click') {
    try {
      const { x, y } = await center(entry)
      await page('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y })
      await page('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 })
      await page('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 })
    } catch (err) {
      if (err instanceof CdpTimeout) throw err
      await call(entry.objectId, 'function(){ this.click() }')
    }
    await sleep(400)
  } else if (op === 'fill') {
    if (value === undefined) throw new OpError('bad_args', 'fill needs --value')
    entry.sensitive = await isSensitive(entry.objectId)
    await page('DOM.focus', { backendNodeId: entry.backend })
    await call(entry.objectId, `function(){ this.focus(); if (this.select) this.select(); else { const r = document.createRange(); r.selectNodeContents(this); const s = getSelection(); s.removeAllRanges(); s.addRange(r) } }`)
    if (String(value) === '') {
      // Real input: the field is already selected, so Backspace clears it the
      // way a user would and fires the events a framework's tracker expects.
      // Assigning the value would bypass a controlled input's own setter.
      await key('Backspace')
    } else {
      await page('Input.insertText', { text: String(value) })
    }
    // A field that became sensitive while typing (a shaped value) counts too.
    if (!entry.sensitive) entry.sensitive = await isSensitive(entry.objectId)
  } else if (op === 'press') {
    if (value === undefined) throw new OpError('bad_args', 'press needs --value (a key such as Enter or Shift+Tab)')
    if (entry) await page('DOM.focus', { backendNodeId: entry.backend })
    else await guardFocused(value, args.approved === true)
    if (String(value).length === 1 && await focusedSensitive()) detail.secret = true
    await key(value)
    if (String(value).length === 1 && !detail.secret && await focusedSensitive()) detail.secret = true
    await sleep(250)
  } else if (op === 'goto' || op === 'back' || op === 'reload') {
    if (op === 'goto' && !value) throw new OpError('bad_args', 'goto needs --value <url>')
    await navigate(value, op)
  } else if (op === 'throttle') {
    const profile = THROTTLE[value]
    if (!profile) throw new OpError('bad_args', `throttle value must be one of ${Object.keys(THROTTLE).join(', ')}`)
    await page('Network.emulateNetworkConditions', profile)
    throttleProfile = value
  } else {
    throw new OpError('bad_op', `unknown act "${op}"; use click, fill, press, goto, back, reload or throttle`)
  }
  acts += 1
  const url = await evalPage('location.href')
  const row = appendStep({ op, ref: args.ref, target: entry ? { role: entry.role, name: entry.name } : undefined,
    value: stepValue(op, entry, value, detail.secret === true),
    url: redactUrl(url), generation })
  return { n: row.n, acts, remaining: charter.step_budget - acts, url: redactUrl(url), generation }
}

// ---- finalization ---------------------------------------------------------

function run(cmd, cmdArgs, ms) {
  return new Promise((resolve) => {
    const child = spawn(cmd, cmdArgs, { stdio: 'ignore' })
    const timer = setTimeout(() => { child.kill('SIGKILL'); resolve(false) }, ms)
    child.on('exit', (code) => { clearTimeout(timer); resolve(code === 0) })
    child.on('error', () => { clearTimeout(timer); resolve(false) })
  })
}

// Idempotent: one promise per daemon, every stage recorded in session.json so
// a reader can see how far it got. Order: stop accepting actions, flush, persist
// the terminal status, build the bundle, tear the container down.
function finalize(reason, finalState = 'closed') {
  if (finalizing) return finalizing
  closing = true
  finalizing = (async () => {
    const hard = setTimeout(() => process.exit(1), 480000)
    hard.unref()
    const done = []
    const mark = (stage) => { done.push(stage); patchSession({ finalize: { reason, stages: done } }) }
    patchSession({ state: 'finalizing', finalize: { reason, stages: done } })
    mark('stop_accepting')
    await page('Page.stopScreencast').catch(() => {})
    flushFrame()
    // An action already running finishes and lands in steps.jsonl before the
    // bundle reads it; one still queued is refused (see serialize).
    await Promise.race([queue, sleep(DRAIN_MS)])
    mark('drain')
    mark('flush')
    const findingsFile = path.join(DIR, 'findings.jsonl')
    const findings = fs.existsSync(findingsFile) ? fs.readFileSync(findingsFile, 'utf8').split('\n').filter(Boolean).length : 0
    patchSession({ terminal: { reason, state: finalState, finished_at: now(), acts, steps: stepN, findings } })
    mark('terminal_status')
    const built = HANDOFF ? await run(RUBY, [HANDOFF, 'build', DIR], 420000) : false
    mark(built ? 'bundle' : 'bundle_failed')
    cdp.onclose = null
    cdp.close()
    const session = readSession()
    if (session.container) await run('docker', ['rm', '-f', session.container], 60000)
    mark('teardown')
    patchSession({ state: finalState, closed_at: now() })
    try { fs.unlinkSync(sockPath) } catch { /* already gone */ }
    process.exit(0)
  })()
  return finalizing
}

// ---- IPC ------------------------------------------------------------------

let queue = Promise.resolve()
const serialize = (fn) => {
  const guarded = () => {
    if (closing) throw new OpError('session_closing', 'the session is finalizing; this action was not run')
    return fn()
  }
  const run = queue.then(guarded, guarded)
  queue = run.catch(() => {})
  return run
}

async function handle(req) {
  lastRequestAt = Date.now()
  const { op, args = {}, generation: reqGeneration } = req
  if (op === 'ping') {
    return { pid: process.pid, state: closing ? 'finalizing' : 'ready', generation, acts, steps: stepN,
      step_budget: charter.step_budget, elapsed_s: Math.round((Date.now() - startedAt) / 1000) }
  }
  if (op === 'shutdown') {
    finalize(args.reason || 'stop')
    return { closing: true }
  }
  if (closing) throw new OpError('session_closing', 'the session is finalizing; no more actions')
  if (op === 'observe') return serialize(() => observe())
  if (op === 'act') return serialize(() => act(args, reqGeneration))
  throw new OpError('bad_op', `unknown op "${op}"`)
}

function serve() {
  process.chdir(DIR)
  try { fs.unlinkSync(sockName) } catch { /* none */ }
  const server = net.createServer((conn) => {
    let buffer = ''
    conn.on('data', (chunk) => {
      buffer += chunk
      let at
      while ((at = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, at)
        buffer = buffer.slice(at + 1)
        if (line.trim()) dispatch(conn, line)
      }
    })
    conn.on('error', () => {})
  })
  server.listen(sockName, () => fs.chmodSync(sockName, 0o600))
  return server
}

async function dispatch(conn, line) {
  let req
  try { req = JSON.parse(line) } catch { return conn.write(`${JSON.stringify({ id: null, ok: false, error: { code: 'bad_json', message: 'request is not JSON' } })}\n`) }
  let reply
  try {
    reply = { id: req.id, ok: true, result: await handle(req) }
  } catch (err) {
    const code = err instanceof OpError ? err.code : 'internal'
    reply = { id: req.id, ok: false, error: { code, message: String(err.message || err), ...(err.extra || {}) } }
  }
  conn.write(`${JSON.stringify(reply)}\n`)
}

// ---- boot -----------------------------------------------------------------

async function boot() {
  fs.mkdirSync(shotsDir, { recursive: true, mode: 0o700 })
  fs.mkdirSync(framesDir, { recursive: true, mode: 0o700 })
  fs.writeFileSync(framesFile, '', { flag: 'a', mode: 0o600 })
  fs.writeFileSync(stepsFile, '', { flag: 'a', mode: 0o600 })
  await cdp.open()
  cdp.onclose = () => { if (!finalizing) finalize('browser_lost', 'failed') }
  wireEvents()
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' })
  mainTargetId = targetId
  const attached = await cdp.send('Target.attachToTarget', { targetId, flatten: true })
  sid = attached.sessionId
  await cdp.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true })
  for (const domain of ['Page', 'Runtime', 'Network', 'Log', 'DOM', 'Accessibility']) await page(`${domain}.enable`)
  await page('Emulation.setDeviceMetricsOverride', { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false })
  await page('Fetch.enable', { patterns: [{ urlPattern: '*' }] })
  await page('Page.addScriptToEvaluateOnNewDocument', { source: IN_PLACE })
  // The first page is loaded before the session reports ready, so the caller's
  // first observe never sees about:blank or races a pending navigation.
  if (charter.start_url) {
    try {
      await navigate(charter.start_url, 'goto')
      appendStep({ op: 'goto', value: redactUrl(charter.start_url), url: redactUrl(containerize(charter.start_url)), start: true })
    } catch (err) { appendStep({ op: 'goto', ok: false, error: clip(err.message), url: redactUrl(charter.start_url), start: true }) }
  }
  await page('Page.startScreencast', { format: 'jpeg', quality: 60, maxWidth: 1280, maxHeight: 800, everyNthFrame: 1 }).catch(() => {})
  serve()
  patchSession({ state: 'ready', pid: process.pid, socket: sockPath, ready_at: now() })
  setTimeout(() => finalize('watchdog'), WATCHDOG_MS).unref()
  setInterval(() => { if (Date.now() - lastRequestAt >= IDLE_MS) finalize('idle') }, Math.min(5000, Math.max(100, IDLE_MS / 4))).unref()
}

for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => { finalize(signal.toLowerCase()) })
process.on('unhandledRejection', (err) => { console.error('unhandled', err) })

boot().catch((err) => {
  console.error('boot failed', err)
  try { patchSession({ state: 'failed', error: clip(err.message) }) } catch { /* session dir gone */ }
  process.exit(1)
})
