/*
 * Nafx 入口网关（负载均衡 + 监控 + 异常处理）
 *
 *   80  ──┬─ /、/api/*、静态资源                    → 8090（面板 monitor.ps1）
 *         ├─ /v1/*、/health、/props、/slots、/metrics  → 按 config.modelMode 选下面两条之一
 *         ├─ /local/v1/*、/local/health …            → 8080（本地 llama-server，强制）
 *         └─ /ext/v1/*、/ext/health …                → 外部接口（apiBase，强制）
 *
 * 为什么不是"轮询两台一样的服务器"：8090 和 8080 是两个不同角色，
 * 轮流丢只会把请求送给不会处理的对方。所以这里做的是**按路径分流的
 * 前置网关**，再加上每个后端各自的并发闸门（自适应限流）、健康检查、
 * 队列、熔断和请求级日志 —— 这才是这套架构里"均衡负载"该有的样子。
 *
 * 实时调整：
 *   · 每个后端维护 EWMA 延迟 + 错误率 + 在途请求数
 *   · 延迟变慢 → 并发上限乘以 0.7（最低 2）；恢复变快 → 每 10 秒 +1（封顶）
 *   · 错误率 > 35% → 熔断 20 秒，期间直接 503（不把坏请求继续压给后端）
 *
 * 异常处理：后端没起 / 连接被拒 → 502 + 中文提示；超时 → 504；
 * 队列排太久 → 503；客户端提前断开 → 中止上游请求，不泄漏连接。
 *
 * 用法：
 *   node scripts/gateway.js                        # 监听 127.0.0.1:80（只本机可达）
 *   node scripts/gateway.js --port 8088            # 换端口调试
 *   node scripts/gateway.js --bind 0.0.0.0         # 局域网可达（必须同时给 --token，否则拒绝启动）
 *   node scripts/gateway.js --bind 192.168.1.5 --token <一长串>   # 只绑某张网卡，带鉴权
 *   node scripts/gateway.js --dry                  # 只打印路由表，不监听
 *
 * 常用接口（仅本机可访问）：
 *   GET /__gateway/health   存活
 *   GET /__gateway/stats    实时指标（JSON）
 */

'use strict';

const http = require('http');
const https = require('https');
const net = require('net');
const fs = require('fs');
const path = require('path');
const os = require('os');

// ---------------- 参数 ----------------

function argOf(name, def) {
  const i = process.argv.indexOf('--' + name);
  if (i >= 0 && i + 1 < process.argv.length) return process.argv[i + 1];
  return def;
}

const ROOT = path.resolve(__dirname, '..');
const LOG_DIR = path.join(ROOT, 'logs');
const LOG_FILE = path.join(LOG_DIR, 'gateway.jsonl');
const STATS_FILE = path.join(LOG_DIR, 'gateway-stats.json');
const LOG_MAX_BYTES = 8 * 1024 * 1024;

const CONFIG = {
  port: parseInt(argOf('port', process.env.NFX_GATEWAY_PORT || '80'), 10),
  // 默认只听本机：网关主代理没有登录态，一绑到 0.0.0.0 就是同网段谁都能投任务。
  // 真要对外，必须显式 --bind 0.0.0.0 并且带上 --token（启动时强校验，见文件末尾）。
  bind: argOf('bind', '127.0.0.1'),
  token: argOf('token', process.env.NFX_GATEWAY_TOKEN || ''),
  dry: process.argv.includes('--dry'),
  panel: { host: '127.0.0.1', port: 8090, limit: 24, max: 24, slowMs: 1200, ewmAlpha: 0.3 },
  // 本地 llama：单进程 + 槽位有限，闸门收得比较紧
  local: { limit: 6, max: 8, slowMs: 2500, ewmAlpha: 0.2 },
  // 外部接口：延迟天生高（一次对话 1~2 秒），阈值放宽，并发可以比本地高
  api: { limit: 8, max: 16, slowMs: 3500, ewmAlpha: 0.2 },
  queueMax: 40,
  // 日志上限：8 MB × 5 份最多 48 MB（原来只留 1 份 .1，滚两次就把历史冲掉了；
  // 而且每次写入都 stat 一次，每秒几十条请求时等于每秒几十次磁盘 IO）
  logMaxBytes: LOG_MAX_BYTES,
  logKeep: 5,
  queueWaitMs: { panel: 8000, local: 20000, api: 30000 },
  proxyTimeoutMs: { panel: 30000, local: 120000, api: 180000 },
  healthIntervalMs: 5000,
  sampleIntervalMs: 10000,
  breakerMs: 20000,
  breakerErrorRate: 0.35,
  slowRatioDown: 1.5,
  slowRatioUp: 0.6,
};

// 两条模型通道同时在岗，config.json 的 modelMode 只决定「默认」走哪条：
//   local → /v1/* 进本地 llama-server（config.host:config.port，默认 8080）
//   api   → /v1/* 进外部接口（config.apiBase，比如 https://open.bigmodel.cn/api/paas/v4）
// 另一条也没闲着：/local/… 和 /ext/… 可以强制指定，用来对比、兜底、A/B。
const CFG_FILE = path.join(ROOT, 'config.json');
const KEY_FILE = path.join(ROOT, 'api-key.json');

const runtime = {
  mode: 'local',   // 默认路由：local / api
  label: '',       // 默认通道的模型名
  apiKey: '',
  local: { protocol: 'http', host: '127.0.0.1', port: 8080, basePath: '', origin: 'http://127.0.0.1:8080', label: '本地模型' },
  api: { protocol: 'https', host: '', port: 443, basePath: '', origin: '', label: '接口模型' },
  loadedAt: 0,
};

function chan(name) {
  return name === 'api' ? runtime.api : runtime.local;
}

function loadRuntime() {
  let cfg = null;
  try { cfg = JSON.parse(fs.readFileSync(CFG_FILE, 'utf8')); } catch { }
  if (!cfg) return false;

  const mode = String(cfg.modelMode || 'local').toLowerCase() === 'api' ? 'api' : 'local';

  // 本地通道：永远按 config 的 host:port 算（API 模式下 8080 可能没起，那就显示挂）
  const lh = String(cfg.host || '127.0.0.1');
  const lp = parseInt(cfg.port || 8080, 10);
  runtime.local = {
    protocol: 'http', host: lh, port: lp, basePath: '',
    origin: 'http://' + lh + ':' + lp,
    label: String(cfg.modelLabel || '本地模型'),
  };

  // 接口通道：没配 apiBase 就是空目标（探活直接判挂，不会乱连）
  let au = null;
  try { au = cfg.apiBase ? new URL(String(cfg.apiBase).trim()) : null; } catch { }
  runtime.api = au ? {
    protocol: au.protocol.replace(':', '') || 'https',
    host: au.hostname,
    port: parseInt(au.port || (au.protocol === 'https:' ? '443' : '80'), 10),
    basePath: au.pathname.replace(/\/+$/, ''),
    origin: au.origin,
    label: String(cfg.apiModel || '接口模型'),
  } : { protocol: 'https', host: '', port: 443, basePath: '', origin: '', label: '未配置 apiBase' };

  const prevMode = runtime.mode;
  runtime.mode = mode;
  runtime.label = mode === 'api' ? runtime.api.label : runtime.local.label;

  // api-key.json 里带 # 注释（和 agent 的 Read-JsonFile 一个风格），
  // 直接 JSON.parse 会失败，得先把注释行去掉。
  try {
    const raw = fs.readFileSync(KEY_FILE, 'utf8');
    const clean = raw.split(/\r?\n/).filter((l) => !l.trimStart().startsWith('#')).join('\n');
    const kj = JSON.parse(clean);
    runtime.apiKey = String(kj.apiKey || '').trim();
  } catch { runtime.apiKey = ''; }

  runtime.loadedAt = Date.now();
  if (prevMode !== runtime.mode) {
    logLine({ t: nowStr(), ev: 'mode-switch', from: prevMode, to: runtime.mode, target: chan(mode).origin, label: runtime.label });
  }
  return true;
}

// 路由：谁该接这个请求
//   /local/…  → 本地 llama（强制）
//   /ext/…    → 外部接口（强制）   （/api 前缀被面板占了，不能拿来当接口通道）
//   其余按 config.modelMode 决定 /v1/* 等模型路径
const LOCAL_PREFIX = '/local';
const API_PREFIX = '/ext';
const MODEL_PREFIXES = ['/v1', '/props', '/slots', '/metrics', '/completion', '/tokenize', '/detokenize', '/infill', '/embedding', '/rerank'];


function pickBackend(pathname) {
  if (pathname === API_PREFIX || pathname.startsWith(API_PREFIX + '/')) return 'api';
  if (pathname === LOCAL_PREFIX || pathname.startsWith(LOCAL_PREFIX + '/')) return 'local';
  if (pathname === '/health') return 'gateway'; // 网关自己的聚合状态，两条通道都能看到
  if (runtime.mode === 'api') {
    // 接口模式没有 /props /slots 这些 llama 专有端点，只把 /v1/* 送出去
    return (pathname === '/v1' || pathname.startsWith('/v1/')) ? 'api' : 'panel';
  }
  for (const p of MODEL_PREFIXES) {
    if (pathname === p || pathname.startsWith(p + '/') || pathname.startsWith(p)) return 'local';
  }
  return 'panel';
}

// ---------------- 后端状态 ----------------

function mkBackend(name, cfg) {
  return {
    name,
    host: cfg.host,
    port: cfg.port,
    limit: cfg.limit,
    max: cfg.max,
    slowMs: cfg.slowMs,
    alpha: cfg.ewmAlpha,
    inflight: 0,
    ewmaMs: null,
    windowReq: 0,
    windowErr: 0,
    totalReq: 0,
    totalErr: 0,
    bytesIn: 0,
    bytesOut: 0,
    alive: false,
    lastCheckAt: 0,
    breakerUntil: 0,
    breakerJustClosed: false,
    lastError: '',
    queue: [],
  };
}

const BACKENDS = {
  panel: mkBackend('panel', CONFIG.panel),
  local: mkBackend('local', CONFIG.local),
  api: mkBackend('api', CONFIG.api),
};

// ---------------- 日志 ----------------

function ensureDir(p) {
  try { fs.mkdirSync(p, { recursive: true }); } catch { }
}

// 轮转：gateway.jsonl → .1 → .2 … .N（N = logKeep），最老的一份直接删。
// 只在「写这一行会越界」时才轮转一次，平时只跟内存里的字节数比，不 stat。
let LOG_BYTES = -1;

function rotateIfNeeded(file) {
  const keep = Math.max(1, CONFIG.logKeep | 0);
  try {
    for (let i = keep - 1; i >= 1; i--) {
      const from = file + '.' + i;
      if (fs.existsSync(from)) {
        try { fs.renameSync(from, file + '.' + (i + 1)); } catch { }
      }
    }
    if (fs.existsSync(file)) fs.renameSync(file, file + '.1');
  } catch { }
  LOG_BYTES = 0;
}

function logLine(obj) {
  const line = JSON.stringify(obj) + '\n';
  ensureDir(LOG_DIR);
  if (LOG_BYTES < 0) {
    try { LOG_BYTES = fs.statSync(LOG_FILE).size; } catch { LOG_BYTES = 0; }
  }
  if (LOG_BYTES + line.length > CONFIG.logMaxBytes) rotateIfNeeded(LOG_FILE);
  LOG_BYTES += line.length;
  fs.appendFile(LOG_FILE, line, () => { });
  if (process.env.NFX_GATEWAY_ECHO === '1') console.log(line.trim());
}

// ---------------- 自适应限流 ----------------

function currentLimit(b) {
  return Math.max(1, b.limit);
}

// 刚熔断完的那一轮，恢复的下限：熔断会把上限压到 1，之后要爬好几分钟才让人用；
// 而限流本身不解决下游挂掉的问题（那是熔断管的事），太狠只会自己卡自己。
function openFloor(b) {
  return Math.max(1, Math.floor(b.max * 0.25));
}

function noteLatency(b, ms) {
  b.ewmaMs = b.ewmaMs === null ? ms : (b.ewmaMs * (1 - b.alpha) + ms * b.alpha);
}

function noteResult(b, ok) {
  b.windowReq++;
  b.totalReq++;
  if (!ok) { b.windowErr++; b.totalErr++; }
}

function adapt() {
  for (const b of Object.values(BACKENDS)) {
    const errRate = b.windowReq > 0 ? b.windowErr / b.windowReq : 0;
    const floor = Math.max(2, Math.floor(b.max * 0.15));
    if (errRate >= CONFIG.breakerErrorRate && b.windowReq >= 5) {
      b.breakerUntil = Date.now() + CONFIG.breakerMs;
      b.limit = 1;
      b.healthyStreak = 0;
      b.breakerJustClosed = false;
      logLine({ t: nowStr(), ev: 'breaker', backend: b.name, errRate: round(errRate, 3), ms: CONFIG.breakerMs });
    } else if (b.ewmaMs !== null && b.ewmaMs > b.slowMs * CONFIG.slowRatioDown) {
      // 熔断刚结束的那一轮：从熔断留下的 1 恢复到一个能用的下限，再按慢样本收敛
      if (b.breakerJustClosed) {
        b.breakerJustClosed = false;
        b.limit = Math.max(b.limit, openFloor(b));
      }
      b.healthyStreak = 0;
      const next = Math.max(floor, Math.floor(b.limit * 0.7));
      if (next !== b.limit) {
        logLine({ t: nowStr(), ev: 'limit-down', backend: b.name, from: b.limit, to: next, ewma: Math.round(b.ewmaMs) });
        b.limit = next;
      }
    } else if (b.ewmaMs !== null && b.ewmaMs < b.slowMs * CONFIG.slowRatioUp) {
      // 恢复用乘法：之前每次只 +1，降到 2 之后要爬 4 分钟才回得去，
      // 这 4 分钟里所有请求都在排队，等于自己把自己限死。现在连续 2 个
      // 采样都健康就 ×1.5，约 1 分钟回到上限。
      b.healthyStreak = (b.healthyStreak || 0) + 1;
      if (b.breakerJustClosed) {
        b.breakerJustClosed = false;
        b.limit = Math.max(b.limit, openFloor(b));
      }
      if (b.healthyStreak >= 2 && b.limit < b.max) {
        const next = Math.min(b.max, Math.ceil(b.limit * 1.5));
        logLine({ t: nowStr(), ev: 'limit-up', backend: b.name, from: b.limit, to: next, ewma: Math.round(b.ewmaMs) });
        b.limit = next;
      }
    } else {
      b.healthyStreak = 0;
      if (b.breakerJustClosed) {
        b.breakerJustClosed = false;
        b.limit = Math.max(b.limit, openFloor(b));
      }
    }
    b.windowReq = 0;
    b.windowErr = 0;
  }
}

// ---------------- 健康检查 ----------------

function checkPanel(b) {
  return new Promise((resolve) => {
    const sock = net.connect({ host: b.host, port: b.port });
    let done = false;
    const finish = (ok) => {
      if (done) return;
      done = true;
      try { sock.destroy(); } catch { }
      resolve(ok);
    };
    sock.setTimeout(1500);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false));
    sock.once('error', () => finish(false));
  });
}

function checkChannel(b) {
  return new Promise((resolve) => {
    const m = chan(b.name);
    if (!m.host) { resolve(false); return; }
    const mod = m.protocol === 'https' ? https : http;
    // 本地探 llama 的 /health；接口探 apiBase 的 /models：401/403 也说明网络通了，
    // 只有连不上或 5xx 才算挂（key 失效不是网关该管的事）
    const probePath = b.name === 'api' ? (m.basePath + '/models') : '/health';
    const headers = {};
    if (b.name === 'api' && runtime.apiKey) headers.Authorization = 'Bearer ' + runtime.apiKey;
    const req = mod.request({
      host: m.host, port: m.port, path: probePath, method: 'GET', timeout: 3000,
      headers, servername: m.protocol === 'https' ? m.host : undefined,
    }, (res) => {
      res.resume();
      resolve(res.statusCode < 500);
    });
    req.on('timeout', () => { req.destroy(); resolve(false); });
    req.on('error', () => resolve(false));
    req.end();
  });
}

async function healthLoop() {
  loadRuntime(); // 跟着 config.json 走：面板里切 local/api，这里 30 秒内自动跟过去
  BACKENDS.local.host = runtime.local.host;
  BACKENDS.local.port = runtime.local.port;
  for (const b of Object.values(BACKENDS)) {
    const was = b.alive;
    b.alive = b.name === 'panel' ? await checkPanel(b) : await checkChannel(b);
    b.lastCheckAt = Date.now();
    if (was !== b.alive) {
      logLine({ t: nowStr(), ev: b.alive ? 'backend-up' : 'backend-down', backend: b.name, target: b.name === 'panel' ? (b.host + ':' + b.port) : chan(b.name).origin });
    }
    if (!b.alive) drainQueue(b, 'backend_down');
  }
}

// ---------------- 队列 ----------------

function drainQueue(b, reason) {
  while (b.queue.length) {
    const item = b.queue.shift();
    replyError(item.res, 503, b.name, reason, '后端当前不可用');
  }
}

function enqueue(b, item) {
  if (b.queue.length >= CONFIG.queueMax) {
    replyError(item.res, 503, b.name, 'queue_full', '排队的人太多了，稍后再试');
    return false;
  }
  item.queuedAt = Date.now();
  b.queue.push(item);
  const waited = Date.now() - item.queuedAt;
  const maxWait = CONFIG.queueWaitMs[b.name];
  const timer = setTimeout(() => {
    const i = b.queue.indexOf(item);
    if (i >= 0) {
      b.queue.splice(i, 1);
      replyError(item.res, 503, b.name, 'queue_timeout', '等了 ' + Math.round(maxWait / 1000) + ' 秒还没轮到');
    }
  }, Math.max(0, maxWait - waited));
  if (timer.unref) timer.unref();
  item.queueTimer = timer;
  return true;
}

function pumpQueue(b) {
  while (b.queue.length && b.inflight < currentLimit(b) && Date.now() >= b.breakerUntil) {
    const item = b.queue.shift();
    clearTimeout(item.queueTimer);
    forward(item, b);
  }
}

// ---------------- 响应工具 ----------------

function round(n, d = 1) {
  const f = Math.pow(10, d);
  return Math.round(n * f) / f;
}

function nowStr() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function replyJson(res, code, obj) {
  if (res.headersSent) { try { res.destroy(); } catch { } return; }
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

function replyError(res, code, backend, reason, hint) {
  replyJson(res, code, {
    ok: false,
    error: reason,
    backend,
    hint,
    where: 'nafx-gateway',
    at: nowStr(),
  });
}

function replyHtml(res, html) {
  const body = Buffer.from(html, 'utf8');
  res.writeHead(200, {
    'Content-Type': 'text/html; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

function tailLog(n) {
  // 只读文件尾巴，别把 8MB 全读进来
  try {
    const st = fs.statSync(LOG_FILE);
    const start = Math.max(0, st.size - 512 * 1024);
    const fd = fs.openSync(LOG_FILE, 'r');
    const buf = Buffer.alloc(st.size - start);
    try { fs.readSync(fd, buf, 0, buf.length, start); } finally { fs.closeSync(fd); }
    const lines = buf.toString('utf8').split(/\r?\n/).filter(Boolean);
    const out = [];
    for (const line of lines.slice(-n)) {
      try { out.push(JSON.parse(line)); } catch { }
    }
    return out;
  } catch {
    return [];
  }
}

// ---------------- 转发 ----------------

const HOP_HEADERS = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade',
]);

// 有几个接口天生就慢（面板自己注释里写着 30~3000ms：/api/system 要跑 CIM + 探模型，
// /api/logs /api/jobs 要读文件）。它们慢不是因为面板堵了，限它的并发也救不回来，
// 算进延迟均值只会把「页面 4ms」的通道误判成「1.1 秒很慢」，闸门一路降到 3。
// 所以这类请求照常计数、照常记日志，只是不进 EWMA。
const HEAVY_PATHS = new Set(['/api/system', '/api/logs', '/api/jobs', '/api/history']);

function cleanHeaders(raw) {
  const out = {};
  for (const [k, v] of Object.entries(raw)) {
    if (!HOP_HEADERS.has(k.toLowerCase())) out[k] = v;
  }
  return out;
}

function targetPathFor(b, req) {
  const q = req.url.indexOf('?');
  const p0 = q >= 0 ? req.url.slice(0, q) : req.url;
  const s = q >= 0 ? req.url.slice(q) : '';

  if (b.name === 'panel') return req.url;

  if (b.name === 'local') {
    // /local/v1/xxx → llama 的 /v1/xxx（llama 原生就是这个路径，不换算）
    const p = (p0 === LOCAL_PREFIX || p0.startsWith(LOCAL_PREFIX + '/')) ? (p0.slice(LOCAL_PREFIX.length) || '/') : p0;
    return p + s;
  }

  // 接口通道：/ext/v1/chat/completions → apiBase + /chat/completions
  // apiBase = https://open.bigmodel.cn/api/paas/v4 时 → /api/paas/v4/chat/completions
  let p = (p0 === API_PREFIX || p0.startsWith(API_PREFIX + '/')) ? (p0.slice(API_PREFIX.length) || '/') : p0;
  if (p === '/health') return runtime.api.basePath + '/models' + s; // 接口没有 /health，拿 /models 当探针
  p = p.replace(/^\/v1(?=\/|$)/, '');
  return runtime.api.basePath + p + s;
}

function isLoopback(req) {
  const ra = req.socket.remoteAddress || '';
  return ra === '127.0.0.1' || ra === '::1' || ra === '::ffff:127.0.0.1';
}

// 监听地址是不是只听本机（绑 0.0.0.0 / :: / 真实网卡都算对外）
function isPublicBind(bind) {
  const b = String(bind || '').trim().toLowerCase();
  return !(b === '127.0.0.1' || b === 'localhost' || b === '::1');
}

// 给了 token 就要求每个请求带上（本机管理端点不收口，控制台还要用）。
// 接受两种带法：Authorization: Bearer <token>（给模型接口调用方），
// 或 cookie nafx_gw=<token>（浏览器打开一次 /?token=xxx 就种下，之后页面内请求自动带上）。
function tokenOk(req) {
  if (!CONFIG.token) return true;
  const auth = String(req.headers.authorization || '');
  if (auth === 'Bearer ' + CONFIG.token) return true;
  const cookie = String(req.headers.cookie || '');
  return cookie.split(';').some((c) => c.trim() === 'nafx_gw=' + CONFIG.token);
}

function forward(item, b) {
  const { req, res, pathname } = item;
  const t0 = Date.now();
  const startedInflight = b.inflight;

  const m = b.name === 'panel' ? null : chan(b.name);
  const mod = (m && m.protocol === 'https') ? https : http;
  const headers = cleanHeaders(req.headers);
  delete headers.host;
  if (m) headers.host = m.port === 443 || m.port === 80 ? m.host : (m.host + ':' + m.port);
  // 接口通道下，本机来的请求如果没带 key，就用 api-key.json 里的那把补上
  // （浏览器直接打开 80 端口就能试模型）。局域网来的请求不代付，得自己带 key。
  if (b.name === 'api' && runtime.apiKey && !headers.authorization && isLoopback(req)) {
    headers.authorization = 'Bearer ' + runtime.apiKey;
  }
  // 网关自己的 token 只在网关这一层认，不能顺手转发给后端（否则面板日志、agent 的
  // run_*.txt、接口服务商的请求头里都会留下它）。带了 token 起来时，cookie 只在本机
  // 实现里放过一次，转发前一律剥掉。
  delete headers.cookie;
  if (CONFIG.token && headers.authorization === 'Bearer ' + CONFIG.token) delete headers.authorization;

  const proxyReq = mod.request({
    host: m ? m.host : b.host,
    port: m ? m.port : b.port,
    method: req.method,
    path: targetPathFor(b, req),
    headers,
    agent: false,
    servername: (m && m.protocol === 'https') ? m.host : undefined,
  });

  b.inflight++;
  let finished = false;

  const done = (ok, code, bytesOut) => {
    if (finished) return;
    finished = true;
    b.inflight = Math.max(0, b.inflight - 1);
    const ms = Date.now() - t0;
    noteResult(b, ok);
    // 只有成功请求才进延迟统计：502 是瞬间返回的，算进去会把"全挂"显示成"1ms 很快"；
    // 天生慢的接口（见 HEAVY_PATHS）也不进，否则一条 4 秒的 /api/system 就把整条通道判成慢
    if (ok && !HEAVY_PATHS.has(pathname)) noteLatency(b, ms);
    if (ok) b.bytesOut += bytesOut || 0;
    logLine({
      t: nowStr(),
      ev: 'req',
      backend: b.name,
      m: req.method,
      path: pathname,
      code,
      ms,
      out: bytesOut || 0,
      queued: item.queuedAt ? 0 : 1,
      inflight: startedInflight,
      limit: currentLimit(b),
    });
    pumpQueue(b);
  };

  proxyReq.on('response', (proxyRes) => {
    const code = proxyRes.statusCode || 502;
    // SSE / 流式：不能加 Content-Length，也不能攒着——直接边收边发
    const outHeaders = cleanHeaders(proxyRes.headers);
    if (proxyRes.headers['content-type'] === undefined) { /* 交给后端语义 */ }
    res.writeHead(code, outHeaders);
    let bytes = 0;
    proxyRes.on('data', (chunk) => {
      bytes += chunk.length;
      b.bytesIn += chunk.length;
      if (!res.write(chunk)) proxyRes.pause();
    });
    res.on('drain', () => proxyRes.resume());
    proxyRes.on('end', () => { res.end(); done(code < 500, code, bytes); });
    proxyRes.on('aborted', () => { try { res.destroy(); } catch { } done(false, 499, bytes); });
    proxyRes.on('error', () => { try { res.destroy(); } catch { } done(false, 502, bytes); });
  });

  proxyReq.on('error', (err) => {
    const msg = String(err && err.message || err);
    b.lastError = msg;
    if (!res.headersSent) {
      replyError(res, 502, b.name, 'backend_unreachable',
        b.name === 'panel' ? '面板没起来？看门狗会每 10 秒拉一次，也可以手动跑 launcher.ps1' :
          b.name === 'local' ? '本地模型没起来（llama-server 没在 ' + runtime.local.port + '），面板里点「启动模型」' :
            '连不上接口（' + (runtime.api.origin || 'apiBase 未配置') + '），检查网络和 config.apiBase');
    } else {
      try { res.destroy(); } catch { }
    }
    done(false, 502, 0);
  });

  // 后端长时间没响应（流式也不算，流式有自己的 data 事件续命）
  const timeoutMs = CONFIG.proxyTimeoutMs[b.name];
  let idleTimer = setTimeout(() => {
    proxyReq.destroy(new Error('gateway timeout'));
  }, timeoutMs);
  proxyReq.on('response', () => { clearTimeout(idleTimer); });
  const bump = () => {
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => proxyReq.destroy(new Error('gateway idle timeout')), timeoutMs);
  };
  proxyReq.on('socket', (s) => { s.on('data', bump); });

  req.on('aborted', () => { try { proxyReq.destroy(); } catch { } });
  req.on('error', () => { try { proxyReq.destroy(); } catch { } });

  if (req.method === 'GET' || req.method === 'HEAD' || req.method === 'OPTIONS') {
    proxyReq.end();
  } else {
    req.pipe(proxyReq);
  }
}

// ---------------- 控制台页面 ----------------
// 页面本体在 scripts/gateway-console.html（自包含、不引外部资源），
// 这里只负责读文件和吐出去。只在本机可访问，风格跟面板的深色玻璃一致。

const PAGE_FILE = path.join(__dirname, 'gateway-console.html');
let PAGE_CACHE = null;
let PAGE_MTIME = 0;
function pageHtml() {
  // 带 mtime 的缓存：手改 html 不用重启网关（只有控制台这一个页面，stat 一次很便宜）
  try {
    const st = fs.statSync(PAGE_FILE);
    if (!PAGE_CACHE || st.mtimeMs !== PAGE_MTIME) {
      PAGE_CACHE = fs.readFileSync(PAGE_FILE, 'utf8');
      PAGE_MTIME = st.mtimeMs;
    }
  } catch {
    if (!PAGE_CACHE) PAGE_CACHE = '<!DOCTYPE html><meta charset="utf-8"><body style="background:#070a10;color:#e8edf7;font:14px system-ui;padding:40px">控制台页面文件丢了：scripts/gateway-console.html</body>';
  }
  return PAGE_CACHE;
}

// ---------------- 主处理 ----------------

const T0 = Date.now();
const lastSample = { at: Date.now(), req: 0 };
let lastWindow = { sec: 0, req: 0, rpm: 0 };
// 最近 3 小时的采样点（10 秒一个，够画曲线了），控制台用
const HISTORY = [];
const HISTORY_MAX = 1080;

function handle(req, res) {
  const url = req.url || '/';
  const pathname = url.split('?')[0];

  // 带 token 起来时，所有请求先过鉴权。
  // 例外只有一条：/?token=<token> 用来把 token 种成 cookie，然后跳到干净地址。
  // /health 故意不例外 —— 只靠它做探活的，说明还没配 token，别对外开。
  if (CONFIG.token && !tokenOk(req)) {
    const q = (url.split('?')[1] || '');
    const tok = (q.match(/(?:^|&)token=([^&]*)/) || [])[1];
    if (tok && decodeURIComponent(tok) === CONFIG.token) {
      res.writeHead(302, {
        'Set-Cookie': 'nafx_gw=' + CONFIG.token + '; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000',
        'Location': '/',
        'Cache-Control': 'no-store',
      });
      res.end();
      return;
    }
    replyJson(res, 401, { ok: false, error: 'token_required' });
    return;
  }

  // 管理接口：只允许本机
  const isMgmt = pathname === '/__gateway' || pathname.startsWith('/__gateway/');
  if (isMgmt) {
    if (!isLoopback(req)) { replyJson(res, 403, { ok: false, error: 'loopback_only' }); return; }

    if (pathname === '/__gateway' || pathname === '/__gateway/') {
      replyHtml(res, pageHtml());
      return;
    }
    if (pathname === '/__gateway/health') {
      replyJson(res, 200, { ok: true, uptimeSec: Math.round(process.uptime()) });
      return;
    }
    if (pathname === '/__gateway/stats') {
      replyJson(res, 200, statsSnapshot());
      return;
    }
    if (pathname === '/__gateway/history') {
      replyJson(res, 200, { ok: true, mode: runtime.mode, points: HISTORY });
      return;
    }
    if (pathname === '/__gateway/log') {
      const n = Math.min(200, Math.max(1, parseInt((url.split('?')[1] || '').replace(/.*\bn=(\d+).*/, '$1'), 10) || 25));
      replyJson(res, 200, { ok: true, lines: tailLog(n) });
      return;
    }
    replyJson(res, 404, { ok: false, error: 'unknown_mgmt_path' });
    return;
  }

  // /health 就地回一份「网关 + 两条模型通道 + 面板」的聚合状态。
  // 本地 llama 的 /health 还能走 /local/health 透传（面板/agent 都直连 8080，不受影响）。
  if (pathname === '/health') {
    replyJson(res, 200, healthSnapshot());
    return;
  }

  const key = pickBackend(pathname);
  if (key === 'gateway') { replyJson(res, 200, healthSnapshot()); return; }
  const b = BACKENDS[key];
  const item = { req, res, pathname };

  if (req.headers.upgrade) {
    replyError(res, 426, b.name, 'upgrade_unsupported', '这个网关暂时不转发 WebSocket，面板用的是轮询/短连接');
    return;
  }

  if (Date.now() < b.breakerUntil) {
    replyError(res, 503, b.name, 'breaker_open', '后端刚连续出错，熔断 ' + Math.round(CONFIG.breakerMs / 1000) + ' 秒');
    return;
  }

  if (b.inflight >= currentLimit(b)) {
    enqueue(b, item);
    return;
  }

  forward(item, b);
}

function backendView(b, name) {
  const target = b.name === 'panel' ? (b.host + ':' + b.port) : chan(b.name).origin;
  return {
    alive: b.alive,
    active: name === runtime.mode,
    inflight: b.inflight,
    queued: b.queue.length,
    limit: currentLimit(b),
    max: b.max,
    ewmaMs: b.ewmaMs === null ? null : Math.round(b.ewmaMs),
    slowMs: b.slowMs,
    totalReq: b.totalReq,
    totalErr: b.totalErr,
    errRate: b.totalReq ? round(b.totalErr / b.totalReq, 3) : 0,
    bytesIn: b.bytesIn,
    bytesOut: b.bytesOut,
    breaker: Date.now() < b.breakerUntil,
    lastError: b.lastError,
    target,
    model: b.name === 'panel' ? undefined : chan(b.name).label,
  };
}

function healthSnapshot() {
  const local = backendView(BACKENDS.local, 'local');
  const api = backendView(BACKENDS.api, 'api');
  return {
    status: 'ok',
    ok: true,
    gateway: { port: CONFIG.port, uptimeSec: Math.round(process.uptime()) },
    // 默认路由走的那条，字段名沿用 model，方便老的探针继续读
    model: { mode: runtime.mode, model: runtime.label, target: chan(runtime.mode).origin, alive: (runtime.mode === 'api' ? api : local).alive, inflight: (runtime.mode === 'api' ? api : local).inflight, limit: (runtime.mode === 'api' ? api : local).limit, ewmaMs: (runtime.mode === 'api' ? api : local).ewmaMs, lastError: (runtime.mode === 'api' ? api : local).lastError },
    channels: { local, api },
    panel: { alive: BACKENDS.panel.alive, target: BACKENDS.panel.host + ':' + BACKENDS.panel.port },
    apiKeyLoaded: !!runtime.apiKey,
  };
}

function statsSnapshot() {
  const out = {
    ok: true,
    gateway: {
      port: CONFIG.port,
      uptimeSec: Math.round((Date.now() - T0) / 1000),
      now: nowStr(),
    },
    host: {
      freeMB: round(os.freemem() / 1048576, 0),
      totalMB: round(os.totalmem() / 1048576, 0),
      load1: round(os.loadavg()[0], 2),
    },
    // modelMode 是「默认走哪条」，两条通道本身都在 backends 里
    modelMode: runtime.mode,
    modelLabel: runtime.label,
    apiKeyLoaded: !!runtime.apiKey,
    window: lastWindow,
    backends: {},
  };
  for (const [name, b] of Object.entries(BACKENDS)) {
    out.backends[name] = backendView(b, name);
  }
  return out;
}

function sampleLoop() {
  const snap = statsSnapshot();
  const win = {
    sec: Math.round((Date.now() - lastSample.at) / 1000),
    req: lastSample.req,
    rpm: Math.round(lastSample.req / Math.max(1, (Date.now() - lastSample.at) / 60000)),
  };
  snap.window = win;
  lastWindow = win;
  lastSample.at = Date.now();
  lastSample.req = 0;

  // 给控制台存一份曲线数据（三条线：面板 / 本地 / 接口）
  const pb = snap.backends.panel;
  const lb = snap.backends.local;
  const ab = snap.backends.api;
  HISTORY.push({
    ts: Date.now(),
    panelMs: pb.ewmaMs,
    localMs: lb.ewmaMs,
    apiMs: ab.ewmaMs,
    panelInflight: pb.inflight,
    localInflight: lb.inflight,
    apiInflight: ab.inflight,
  });
  if (HISTORY.length > HISTORY_MAX) HISTORY.shift();

  ensureDir(LOG_DIR);
  try {
    const tmp = STATS_FILE + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(snap));
    fs.renameSync(tmp, STATS_FILE);
  } catch { }
}

// ---------------- 启动 ----------------

// 对外监听必须有 token —— 否则同网段任何设备都能点面板、投任务、走本机的 key。
if (isPublicBind(CONFIG.bind) && !CONFIG.token) {
  console.error('拒绝启动：--bind ' + CONFIG.bind + ' 会把网关暴露到局域网，但没给 --token。');
  console.error('  只想本机用：node scripts/gateway.js            （默认 127.0.0.1）');
  console.error('  确实要对外：node scripts/gateway.js --bind ' + CONFIG.bind + ' --token <一长串随机字符>');
  console.error('  生成一串：powershell -c "[guid]::NewGuid().ToString(\'N\') + [guid]::NewGuid().ToString(\'N\')"');
  process.exit(1);
}

if (CONFIG.dry) {
  loadRuntime();
  console.log('监听：' + CONFIG.bind + ':' + CONFIG.port + (isPublicBind(CONFIG.bind) ? '（对外 · 已要求 token）' : '（仅本机）'));
  console.log('双通道（默认走 ' + runtime.mode + '）：');
  console.log('  /v1/*, /health, /props, /slots, /metrics  → ' + chan(runtime.mode).origin + (runtime.mode === 'api' ? chan('api').basePath : '') + '（' + runtime.label + '）');
  console.log('  /local/v1/* …   → ' + runtime.local.origin + '（' + runtime.local.label + '，强制本地）');
  console.log('  /ext/v1/* …     → ' + (runtime.api.origin || '未配置 apiBase') + runtime.api.basePath + '（' + runtime.api.label + '，强制接口）');
  console.log('  /、/api/*、静态 → ' + CONFIG.panel.host + ':' + CONFIG.panel.port + '（面板）');
  console.log('  /health        → 网关就地返回两条通道的聚合状态');
  process.exit(0);
}

const onRequest = (req, res) => {
  lastSample.req++;
  try {
    handle(req, res);
  } catch (e) {
    replyError(res, 500, 'gateway', 'gateway_internal', String(e && e.message || e));
  }
};

const server = http.createServer(onRequest);

server.keepAliveTimeout = 60 * 1000;
server.headersTimeout = 15 * 1000;

server.on('upgrade', (req, socket) => {
  try {
    socket.write('HTTP/1.1 426 Upgrade Required\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\n\r\n' +
      JSON.stringify({ ok: false, error: 'upgrade_unsupported' }));
  } catch { }
  socket.destroy();
});

server.on('clientError', (err, socket) => {
  try { socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'); } catch { }
});

server.on('error', (err) => {
  if (err.code === 'EACCES') {
    console.error('端口 ' + CONFIG.port + ' 需要管理员权限（<1024 是系统端口），用管理员 PowerShell 跑 gateway.ps1');
  } else if (err.code === 'EADDRINUSE') {
    console.error('端口 ' + CONFIG.port + ' 已被占用，先查是谁：Get-NetTCPConnection -LocalPort ' + CONFIG.port);
  } else {
    console.error('监听失败：' + err.message);
  }
  process.exit(1);
});

server.listen(CONFIG.port, CONFIG.bind, () => {
  ensureDir(LOG_DIR);
  loadRuntime();
  // 只绑 IPv4 回环时，浏览器访问 localhost 可能先试 ::1 然后被拒 —— 再开一个 v6 回环端口
  if (CONFIG.bind === '127.0.0.1' || CONFIG.bind === 'localhost') {
    const v6 = http.createServer(onRequest);
    v6.keepAliveTimeout = server.keepAliveTimeout;
    v6.headersTimeout = server.headersTimeout;
    v6.once('error', (e) => {
      if (e.code !== 'EADDRNOTAVAIL' && e.code !== 'EAFNOSUPPORT' && e.code !== 'EADDRINUSE') {
        console.error('IPv6 回环监听失败：' + e.message);
      }
    });
    v6.listen(CONFIG.port, '::1', () => {
      console.log('  同时监听 [::1]:' + CONFIG.port + '（浏览器走 localhost 的 IPv6 也能进）');
    });
  }
  logLine({
    t: nowStr(), ev: 'start', port: CONFIG.port, bind: CONFIG.bind, pid: process.pid, token: !!CONFIG.token,
    modelMode: runtime.mode, localTarget: runtime.local.origin, apiTarget: runtime.api.origin, model: runtime.label,
  });
  const shown = isPublicBind(CONFIG.bind) ? CONFIG.bind : '127.0.0.1';
  console.log('Nafx 网关已启动：http://' + shown + ':' + CONFIG.port + '  pid=' + process.pid
    + (isPublicBind(CONFIG.bind) ? '  （对外 · 需要 token）' : '  （仅本机可达）'));
  console.log('  默认通道（' + runtime.mode + '）→ ' + chan(runtime.mode).origin + '（' + runtime.label + '）');
  console.log('  另一条强制入口 → ' + (runtime.mode === 'api' ? ('/local/* 本地 ' + runtime.local.origin) : ('/ext/* 接口 ' + (runtime.api.origin || '未配置 apiBase'))));
  console.log('  面板 → ' + CONFIG.panel.host + ':' + CONFIG.panel.port);
  console.log('  指标 → /__gateway/stats  控制台 → /__gateway/');
  healthLoop().catch(() => { });
  setInterval(() => { healthLoop().catch(() => { }); }, CONFIG.healthIntervalMs).unref();
  setInterval(adapt, CONFIG.sampleIntervalMs).unref();
  setInterval(sampleLoop, CONFIG.sampleIntervalMs).unref();
});

function shutdown(sig) {
  logLine({ t: nowStr(), ev: 'stop', signal: sig });
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 3000).unref();
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('uncaughtException', (e) => {
  logLine({ t: nowStr(), ev: 'crash', msg: String(e && e.message || e), stack: String(e && e.stack || '') });
  console.error('网关异常：' + (e && e.message));
});
