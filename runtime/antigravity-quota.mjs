import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import https from 'node:https';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const SERVICE_PREFIX = '/exa.language_server_pb.LanguageServerService/';
const HUB_FILE_PATTERN = /^hub_\d+\.json$/;
const METADATA = { ideName: 'antigravity', extensionName: 'antigravity', locale: 'en' };
const CASCADE_TYPE = 'CORTEX_TRAJECTORY_TYPE_CASCADE';

export const QUOTA_POOLS = [
  { id: 'gemini', label: 'Gemini', shortLabel: 'Gemini', themeColor: '#40C4FF', fiveHourBucketId: 'gemini-5h', weeklyBucketId: 'gemini-weekly' },
  { id: 'non-google', label: 'Claude & GPT', shortLabel: 'Claude', themeColor: '#FFAB40', fiveHourBucketId: '3p-5h', weeklyBucketId: '3p-weekly' },
  { id: 'argon', label: 'Argon', shortLabel: 'Argon', themeColor: '#B388FF', weeklyBucketId: 'gemini-argon-wtu-weekly', hideWhenEmpty: true },
];

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === 'EPERM';
  }
}

function validPort(port) {
  return typeof port === 'number' && Number.isInteger(port) && port > 0 && port <= 65535 ? port : null;
}

function clamp(n, min, max) {
  const num = Number(n);
  if (!Number.isFinite(num)) return min;
  return Math.min(max, Math.max(min, num));
}

function toCount(value) {
  const num = Number(value ?? 0);
  return Number.isFinite(num) && num >= 0 ? Math.floor(num) : 0;
}

function extractFlag(cmdline, flag) {
  const escaped = flag.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const re = new RegExp(`(?:^|\\s)--${escaped}(?:=|\\s+)(?:"([^"]+)"|'([^']+)'|([^\\s]+))(?=\\s|$)`, 'i');
  const match = String(cmdline || '').match(re);
  return match?.[1] ?? match?.[2] ?? match?.[3] ?? '';
}

function normalizeModelKey(value = '') {
  return String(value || '').toLowerCase().replace(/[^a-z0-9]+/g, '');
}

/**
 * Redact a CSRF token for diagnostics.
 */
export function redactToken(token) {
  if (!token || typeof token !== 'string') return '';
  return token.slice(0, 8) + '...';
}

/**
 * Format a millisecond duration into a compact countdown string.
 */
export function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms <= 0) return 'Ready';
  const totalMinutes = Math.ceil(ms / 60000);
  if (totalMinutes < 60) return `${totalMinutes}m`;
  const hours = Math.floor(totalMinutes / 60);
  if (hours >= 24) {
    const days = Math.floor(hours / 24);
    const remHours = hours % 24;
    if (days >= 7) {
      const weeks = Math.floor(days / 7);
      const remDays = days % 7;
      if (remDays === 0 && remHours === 0) return `${weeks}w`;
      if (remDays === 0) return `${weeks}w ${remHours}h`;
      if (remHours === 0) return `${weeks}w ${remDays}d`;
      return `${weeks}w ${remDays}d ${remHours}h`;
    }
    return `${days}d ${remHours}h`;
  }
  return `${hours}h ${totalMinutes % 60}m`;
}

/**
 * Classify a model identifier and label into an Antigravity quota pool.
 */
export function classifyModelPool(modelId = '', label = '', { hasArgonBucket = false, apiProvider = '' } = {}) {
  const text = `${modelId} ${label} ${apiProvider}`.toLowerCase();
  if (hasArgonBucket && text.includes('argon')) return 'argon';
  if (text.includes('claude') || text.includes('gpt') || text.includes('openai') || text.includes('anthropic') || text.includes('opus') || text.includes('sonnet')) return 'non-google';
  if (text.includes('gemini') || text.includes('google_gemini') || text.includes('orchestrator')) return 'gemini';
  return 'non-google';
}

/**
 * Strip trailing effort/thinking qualifiers from a model display label.
 */
export function shortenModelLabel(label = '') {
  const text = String(label || '').trim();
  if (!text) return '';
  return text.replace(/\s*\((?:XHigh|High|Medium|Low|Thinking)\)\s*$/i, '').trim() || text;
}

/**
 * Parse and validate an Antigravity daemon hub_*.json file.
 */
export function parseHubFile(raw, expectedPid = 0) {
  try {
    const parsed = JSON.parse(String(raw || '').replace(/^\uFEFF/, ''));
    if (!parsed || typeof parsed !== 'object') return null;
    const csrfToken = typeof parsed.csrfToken === 'string' ? parsed.csrfToken.trim() : '';
    if (!csrfToken) return null;
    const pid = Number.isInteger(parsed.pid) && parsed.pid > 0 ? parsed.pid : null;
    if (expectedPid > 0 && pid !== null && pid !== expectedPid) return null;
    const httpPort = validPort(parsed.httpPort);
    const httpsPort = validPort(parsed.httpsPort);
    if (!httpPort && !httpsPort) return null;
    return {
      pid,
      httpPort,
      httpsPort,
      csrfToken,
      lsVersion: typeof parsed.lsVersion === 'string' ? parsed.lsVersion : '',
    };
  } catch {
    return null;
  }
}

/**
 * Send a Connect-protocol JSON POST request to the local Antigravity Language Server.
 */
export function directRpcRequest({ protocol = 'http', host = '127.0.0.1', port, rpcPath, body = {}, csrfToken, timeoutMs = 5000 }) {
  return new Promise((resolve, reject) => {
    const payload = typeof body === 'string' ? body : JSON.stringify(body);
    const client = protocol === 'https' ? https : http;
    const options = {
      hostname: host,
      port,
      path: rpcPath,
      method: 'POST',
      agent: false,
      timeout: timeoutMs,
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(payload),
        'Connect-Protocol-Version': '1',
        'X-Codeium-Csrf-Token': csrfToken,
      },
      ...(protocol === 'https' ? { rejectUnauthorized: false } : {}),
    };
    const req = client.request(options, res => {
      const chunks = [];
      res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        const statusCode = res.statusCode || 0;
        try {
          const data = text ? JSON.parse(text) : {};
          resolve({ statusCode, data, protocol });
        } catch {
          if (statusCode >= 400) {
            resolve({ statusCode, data: { error: `HTTP ${statusCode}: ${text.slice(0, 120)}` }, protocol });
          } else {
            reject(new Error(`Invalid JSON response from ${protocol}://${host}:${port}${rpcPath}`));
          }
        }
      });
    });
    req.on('error', err => reject(err));
    req.on('timeout', () => { req.destroy(new Error(`${protocol.toUpperCase()} request timeout (${timeoutMs}ms)`)); });
    req.write(payload);
    req.end();
  });
}

/**
 * Discovers and communicates with a running local Antigravity Language Server.
 */
export class AntigravityDiscovery {
  constructor({
    env = process.env,
    geminiHome,
    fsImpl = fs,
    execFn = execFileAsync,
    probeTimeoutMs = 2500,
    platform = process.platform,
  } = {}) {
    this.env = env;
    this.explicitGeminiHome = geminiHome !== undefined;
    this.geminiHome = this.explicitGeminiHome ? geminiHome : (env.GEMINI_HOME || path.join(os.homedir(), '.gemini'));
    this.fs = fsImpl;
    this.exec = execFn;
    this.probeTimeoutMs = probeTimeoutMs;
    this.platform = platform;
    this.serverInfo = null;
    this.pending = null;
  }

  invalidate() {
    this.serverInfo = null;
  }

  getGeminiRoots() {
    const roots = [];
    if (this.geminiHome) roots.push(this.geminiHome);
    if (!this.explicitGeminiHome) {
      const defaultRoot = path.join(os.homedir(), '.gemini');
      if (!this.geminiHome || path.resolve(defaultRoot) !== path.resolve(this.geminiHome)) {
        roots.push(defaultRoot);
      }
    }
    return roots;
  }

  locateFromHubFiles() {
    const results = [];
    for (const root of this.getGeminiRoots()) {
      for (const appDir of ['antigravity', 'antigravity-ide']) {
        const daemonDir = path.join(root, appDir, 'daemon');
        let entries;
        try {
          entries = this.fs.readdirSync(daemonDir).filter(name => HUB_FILE_PATTERN.test(name));
        } catch {
          continue;
        }
        for (const name of entries) {
          const filePath = path.join(daemonDir, name);
          try {
            const raw = this.fs.readFileSync(filePath, 'utf8');
            const parsed = parseHubFile(raw);
            if (!parsed) continue;
            if (parsed.pid && !isPidAlive(parsed.pid)) continue;
            let mtimeMs = 0;
            try { mtimeMs = this.fs.statSync(filePath).mtimeMs; } catch {}
            results.push({ ...parsed, filePath, appDir, mtimeMs });
          } catch {}
        }
      }
    }
    return results.sort((a, b) => b.mtimeMs - a.mtimeMs);
  }

  locateFromEnv() {
    const addr = String(this.env.ANTIGRAVITY_LS_ADDRESS || '').trim();
    const csrfToken = String(this.env.ANTIGRAVITY_CSRF_TOKEN || '').trim();
    if (!addr || !csrfToken) return null;
    const parts = addr.split(':');
    if (parts.length !== 2) return null;
    const port = Number(parts[1]);
    if (!Number.isInteger(port) || port <= 0 || port > 65535) return null;
    return { host: parts[0] || '127.0.0.1', port, csrfToken, source: 'env' };
  }

  async locateFromProcesses() {
    const candidates = [];
    try {
      if (this.platform === 'win32') {
        const ps = `$p = Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'agy\\.exe|language_server' -or $_.CommandLine -match 'app_data_dir' } -ErrorAction SilentlyContinue; if ($p) { @($p) | Select-Object ProcessId,CommandLine | ConvertTo-Json -Compress } else { '[]' }`;
        const { stdout } = await this.exec('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ps], { timeout: 6000, windowsHide: true });
        const raw = JSON.parse((stdout || '[]').trim() || '[]');
        const list = Array.isArray(raw) ? raw : [raw];
        for (const item of list) {
          const cmd = String(item?.CommandLine || '');
          const pid = Number(item?.ProcessId || 0);
          if (!pid || !cmd) continue;
          const appDir = extractFlag(cmd, 'app_data_dir').toLowerCase();
          if (appDir && !['antigravity', 'antigravity-ide'].includes(appDir)) continue;
          const csrfToken = extractFlag(cmd, 'csrf_token');
          const hubPort = Number(extractFlag(cmd, 'hub-port') || 0) || null;
          const extPort = Number(extractFlag(cmd, 'extension_server_port') || 0) || null;
          const ports = await this.lookupListeningPorts(pid);
          const allPorts = [...new Set([hubPort, extPort, ...ports].filter(p => Number.isInteger(p) && p > 0))];
          if (csrfToken && allPorts.length) candidates.push({ pid, csrfToken, ports: allPorts, source: 'process' });
        }
      } else {
        const { stdout } = await this.exec('ps', ['-A', '-ww', '-o', 'pid,args'], { timeout: 5000 });
        for (const line of String(stdout || '').split('\n')) {
          if (!line.includes('app_data_dir')) continue;
          const match = line.trim().match(/^(\d+)\s+(.+)$/);
          if (!match) continue;
          const pid = Number(match[1]);
          const cmd = match[2];
          const appDir = extractFlag(cmd, 'app_data_dir').toLowerCase();
          if (appDir && !['antigravity', 'antigravity-ide'].includes(appDir)) continue;
          const csrfToken = extractFlag(cmd, 'csrf_token');
          const hubPort = Number(extractFlag(cmd, 'hub-port') || 0) || null;
          const extPort = Number(extractFlag(cmd, 'extension_server_port') || 0) || null;
          const ports = await this.lookupListeningPorts(pid);
          const allPorts = [...new Set([hubPort, extPort, ...ports].filter(p => Number.isInteger(p) && p > 0))];
          if (csrfToken && allPorts.length) candidates.push({ pid, csrfToken, ports: allPorts, source: 'process' });
        }
      }
    } catch {}
    return candidates;
  }

  async lookupListeningPorts(pid) {
    try {
      if (this.platform === 'win32') {
        const { stdout } = await this.exec(
          'powershell.exe',
          ['-NoProfile', '-Command', `Get-NetTCPConnection -State Listen -OwningProcess ${pid} -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalPort`],
          { timeout: 4000, windowsHide: true }
        );
        return String(stdout || '').split(/\r?\n/).map(s => Number(s.trim())).filter(n => Number.isInteger(n) && n > 0 && n <= 65535);
      }
      const cmd = this.platform === 'darwin' ? 'lsof' : 'ss';
      const args = this.platform === 'darwin' ? ['-nP', '-a', '-iTCP', '-sTCP:LISTEN', '-p', String(pid)] : ['-tlnp'];
      const { stdout } = await this.exec(cmd, args, { timeout: 4000 });
      const ports = [];
      for (const line of String(stdout || '').split('\n')) {
        if (this.platform !== 'darwin' && !line.includes(`pid=${pid},`)) continue;
        const m = line.match(/:(\d+)\b/);
        if (m) ports.push(Number(m[1]));
      }
      return [...new Set(ports)];
    } catch {
      return [];
    }
  }

  async probePort({ host = '127.0.0.1', port, csrfToken, preferredProtocol = 'http' }) {
    const order = preferredProtocol === 'https' ? ['https', 'http'] : ['http', 'https'];
    for (const protocol of order) {
      try {
        const res = await directRpcRequest({
          protocol,
          host,
          port,
          rpcPath: SERVICE_PREFIX + 'GetUserStatus',
          body: { wrapper_data: {} },
          csrfToken,
          timeoutMs: this.probeTimeoutMs,
        });
        if (res.statusCode === 200 && res.data?.userStatus) {
          return { ok: true, protocol, statusCode: 200, userStatus: res.data.userStatus };
        }
        if (res.statusCode === 401 || res.statusCode === 403) {
          return { ok: false, protocol, statusCode: res.statusCode, error: `AUTH_FAILED_${res.statusCode}` };
        }
      } catch {}
    }
    return { ok: false, protocol: preferredProtocol, statusCode: 0, error: 'UNREACHABLE' };
  }

  async discover({ force = false } = {}) {
    if (!force && this.serverInfo) return this.serverInfo;
    if (this.pending && !force) return this.pending;
    this.pending = this.#runDiscover().finally(() => { this.pending = null; });
    return this.pending;
  }

  async #runDiscover() {
    const hubs = this.locateFromHubFiles();
    for (const hub of hubs) {
      const candidates = [
        ...(hub.httpPort ? [{ port: hub.httpPort, preferredProtocol: 'http' }] : []),
        ...(hub.httpsPort ? [{ port: hub.httpsPort, preferredProtocol: 'https' }] : []),
      ];
      for (const candidate of candidates) {
        const probe = await this.probePort({ port: candidate.port, csrfToken: hub.csrfToken, preferredProtocol: candidate.preferredProtocol });
        if (probe.ok) {
          this.serverInfo = {
            protocol: probe.protocol,
            host: '127.0.0.1',
            port: candidate.port,
            csrfToken: hub.csrfToken,
            pid: hub.pid,
            lsVersion: hub.lsVersion,
            source: path.basename(hub.filePath),
            discoveredAt: Date.now(),
          };
          return this.serverInfo;
        }
      }
    }

    const envInfo = this.locateFromEnv();
    if (envInfo) {
      const probe = await this.probePort({ host: envInfo.host, port: envInfo.port, csrfToken: envInfo.csrfToken, preferredProtocol: 'http' });
      if (probe.ok) {
        this.serverInfo = {
          protocol: probe.protocol,
          host: envInfo.host,
          port: envInfo.port,
          csrfToken: envInfo.csrfToken,
          pid: null,
          lsVersion: '',
          source: 'env',
          discoveredAt: Date.now(),
        };
        return this.serverInfo;
      }
    }

    const procs = await this.locateFromProcesses();
    for (const proc of procs) {
      for (const port of proc.ports) {
        const probe = await this.probePort({ port, csrfToken: proc.csrfToken, preferredProtocol: 'http' });
        if (probe.ok) {
          this.serverInfo = {
            protocol: probe.protocol,
            host: '127.0.0.1',
            port,
            csrfToken: proc.csrfToken,
            pid: proc.pid,
            lsVersion: '',
            source: 'process',
            discoveredAt: Date.now(),
          };
          return this.serverInfo;
        }
      }
    }

    this.serverInfo = null;
    return null;
  }

  async request(rpcMethod, payload = {}, { timeoutMs = 10000 } = {}) {
    let info = await this.discover();
    if (!info) throw new Error('未检测到运行中的 Antigravity Language Server');
    const rpcPath = rpcMethod.startsWith('/') ? rpcMethod : SERVICE_PREFIX + rpcMethod;
    try {
      const res = await directRpcRequest({
        protocol: info.protocol,
        host: info.host,
        port: info.port,
        rpcPath,
        body: payload,
        csrfToken: info.csrfToken,
        timeoutMs,
      });
      if (res.statusCode === 401 || res.statusCode === 403) {
        this.invalidate();
        info = await this.discover({ force: true });
        if (!info) throw new Error(`Antigravity 鉴权失败 (HTTP ${res.statusCode})`);
        return directRpcRequest({
          protocol: info.protocol,
          host: info.host,
          port: info.port,
          rpcPath,
          body: payload,
          csrfToken: info.csrfToken,
          timeoutMs,
        });
      }
      return res;
    } catch (error) {
      this.invalidate();
      info = await this.discover({ force: true });
      if (!info) throw error;
      return directRpcRequest({
        protocol: info.protocol,
        host: info.host,
        port: info.port,
        rpcPath,
        body: payload,
        csrfToken: info.csrfToken,
        timeoutMs,
      });
    }
  }
}

/**
 * Parse GetUserStatus RPC payload into user info, credits, raw model configs, and default model ID.
 */
export function parseAntigravityUserStatus(data) {
  const us = data?.userStatus || {};
  const planInfo = us.planStatus?.planInfo;
  const planStatus = us.planStatus;
  const tier = us.userTier;

  let promptCredits = null;
  if (planStatus && planStatus.availablePromptCredits !== undefined) {
    const available = Math.max(0, toCount(planStatus.availablePromptCredits));
    const monthly = toCount(planInfo?.monthlyPromptCredits);
    promptCredits = {
      available,
      monthly: monthly || null,
      remainingPercent: monthly > 0 ? clamp((available / monthly) * 100, 0, 100) : null,
    };
  }

  let flowCredits = null;
  if (planStatus && planStatus.availableFlowCredits !== undefined) {
    const available = Math.max(0, toCount(planStatus.availableFlowCredits));
    const monthly = toCount(planInfo?.monthlyFlowCredits);
    flowCredits = {
      available,
      monthly: monthly || null,
      remainingPercent: monthly > 0 ? clamp((available / monthly) * 100, 0, 100) : null,
    };
  }

  const userCredits = (tier?.availableCredits || []).map(item => ({
    creditType: String(item.creditType || 'UNKNOWN'),
    creditAmount: String(item.creditAmount ?? item.minimumCreditAmountForUsage ?? '0'),
  }));

  const userInfo = {
    name: us.name || '',
    email: us.email || '',
    tier: tier?.name || planInfo?.teamsTier || '',
    planName: planInfo?.planName || '',
  };

  const rawModels = (us.cascadeModelConfigData?.clientModelConfigs || []).filter(m => m && m.quotaInfo && !m.disabled);
  const defaultModelId = us.cascadeModelConfigData?.defaultOverrideModelConfig?.modelOrAlias?.model || '';
  return { userInfo, credits: { promptCredits, flowCredits, userCredits }, rawModels, defaultModelId };
}

/**
 * Parse RetrieveUserQuotaSummary RPC payload into normalized 5h / weekly buckets.
 * Returns resetsAt in Unix seconds (matching AgentPet Format-ResetCountdown) and resetsAtMs in Unix milliseconds.
 */
export function parseAntigravitySummaryBuckets(data, now = Date.now()) {
  const groups = data?.response?.groups;
  if (!Array.isArray(groups)) return [];
  const buckets = [];
  for (const group of groups) {
    for (const b of group?.buckets || []) {
      if (typeof b.bucketId !== 'string' || !['weekly', '5h'].includes(b.window)) continue;
      if (b.remainingFraction === undefined && b.remainingAmount !== undefined) continue;
      const frac = clamp(b.remainingFraction ?? 0, 0, 1);
      const resetMs = b.resetTime ? Date.parse(b.resetTime) : NaN;
      const hasReset = Number.isFinite(resetMs);
      const resetText = hasReset ? formatDuration(resetMs - now) : 'N/A';
      const remainingPercent = resetText === 'Ready' ? 100 : Math.round(frac * 1000) / 10;
      buckets.push({
        bucketId: b.bucketId,
        window: b.window,
        displayName: b.displayName || b.bucketId,
        description: b.description || '',
        remainingPercent,
        usedPercent: Math.round((100 - remainingPercent) * 10) / 10,
        resetsAt: hasReset ? Math.floor(resetMs / 1000) : null,
        resetsAtMs: hasReset ? resetMs : null,
        resetText,
      });
    }
  }
  return buckets;
}

function resolveActiveModel({ models = [], pools = [], defaultModelId = '', hasArgonBucket = false, lastModelHint = null } = {}) {
  const candId = lastModelHint?.modelId || defaultModelId || '';
  const candDisplay = lastModelHint?.modelDisplayName || '';
  const candModel = lastModelHint?.model || '';
  const candProvider = lastModelHint?.apiProvider || '';

  let matched = candId ? models.find(m => m.modelId === candId) || null : null;
  if (!matched && (candDisplay || candModel)) {
    const key = normalizeModelKey(candDisplay || candModel);
    if (key) {
      matched = models.find(m => {
        const mk = normalizeModelKey(m.label);
        return mk && (mk === key || mk.startsWith(key) || mk.includes(key) || key.includes(mk));
      }) || null;
    }
  }

  const guessedPoolId = matched?.poolId
    || ((candId || candDisplay || candModel || candProvider)
      ? classifyModelPool(candId || candModel, `${candDisplay} ${candModel}`, { hasArgonBucket, apiProvider: candProvider })
      : '');

  const pool = (guessedPoolId && (pools.find(p => p.id === guessedPoolId && p.hasData) || pools.find(p => p.id === guessedPoolId)))
    || pools.find(p => p.hasData)
    || pools[0]
    || null;

  if (!matched && pool) {
    const poolModels = models.filter(m => m.poolId === pool.id);
    if (poolModels.length === 1) matched = poolModels[0];
  }

  const label = matched?.label || candDisplay || candModel || pool?.label || 'Antigravity';
  const shortLabel = shortenModelLabel(label) || pool?.shortLabel || pool?.label || 'Antigravity';
  return {
    modelId: matched?.modelId || candId || '',
    responseModel: candModel || '',
    label,
    shortLabel,
    poolId: pool?.id || guessedPoolId || '',
    poolLabel: pool?.label || 'Antigravity',
    poolShortLabel: pool?.shortLabel || pool?.label || 'Antigravity',
    remainingPercent: pool?.fiveHour?.remainingPercent ?? matched?.remainingPercent ?? pool?.weekly?.remainingPercent ?? null,
    usedPercent: pool?.fiveHour?.usedPercent ?? matched?.usedPercent ?? pool?.weekly?.usedPercent ?? null,
    resetText: pool?.fiveHour?.resetText ?? matched?.resetText ?? pool?.weekly?.resetText ?? 'N/A',
    resetsAt: pool?.fiveHour?.resetsAt ?? matched?.resetsAt ?? pool?.weekly?.resetsAt ?? null,
    weeklyRemainingPercent: pool?.weekly?.remainingPercent ?? null,
    weeklyResetText: pool?.weekly?.resetText ?? null,
  };
}

function buildPoolWindows(pool) {
  const windows = [];
  if (pool?.fiveHour) {
    windows.push({
      id: 'fiveHour',
      label: '5h',
      key: 'primary',
      minutes: 300,
      used: pool.fiveHour.usedPercent,
      usedPercent: pool.fiveHour.usedPercent,
      remaining: pool.fiveHour.remainingPercent,
      remainingPercent: pool.fiveHour.remainingPercent,
      resetsAt: pool.fiveHour.resetsAt ?? null,
    });
  }
  if (pool?.weekly) {
    windows.push({
      id: 'weekly',
      label: 'Weekly',
      key: 'secondary',
      minutes: 10080,
      used: pool.weekly.usedPercent,
      usedPercent: pool.weekly.usedPercent,
      remaining: pool.weekly.remainingPercent,
      remainingPercent: pool.weekly.remainingPercent,
      resetsAt: pool.weekly.resetsAt ?? null,
    });
  }
  return windows;
}

/**
 * Fetch the live Antigravity quota snapshot from the local Language Server.
 */
export async function fetchAntigravityQuota({ discovery = new AntigravityDiscovery(), now = () => Date.now() } = {}) {
  const nowMs = now();
  try {
    const statusRes = await discovery.request('GetUserStatus', { wrapper_data: {} }, { timeoutMs: 8000 });
    if (statusRes.statusCode !== 200 || !statusRes.data?.userStatus) {
      throw new Error(`GetUserStatus 返回异常 (HTTP ${statusRes.statusCode})`);
    }
    const { userInfo, credits, rawModels, defaultModelId } = parseAntigravityUserStatus(statusRes.data);

    let buckets = [];
    try {
      const summaryRes = await discovery.request('RetrieveUserQuotaSummary', { metadata: METADATA }, { timeoutMs: 6000 });
      if (summaryRes.statusCode === 200) buckets = parseAntigravitySummaryBuckets(summaryRes.data, nowMs);
    } catch {}

    const hasArgonBucket = buckets.some(b => b.bucketId === 'gemini-argon-wtu-weekly');
    const models = rawModels.map(m => {
      const modelId = m.modelOrAlias?.model || 'unknown';
      const label = m.label || modelId;
      const poolId = classifyModelPool(modelId, label, { hasArgonBucket });
      const frac = clamp(m.quotaInfo?.remainingFraction ?? 0, 0, 1);
      const resetMs = m.quotaInfo?.resetTime ? Date.parse(m.quotaInfo.resetTime) : NaN;
      const hasReset = Number.isFinite(resetMs);
      const resetText = hasReset ? formatDuration(resetMs - nowMs) : 'N/A';
      const remainingPercent = resetText === 'Ready' ? 100 : Math.round(frac * 1000) / 10;
      return {
        label,
        modelId,
        poolId,
        remainingPercent,
        usedPercent: Math.round((100 - remainingPercent) * 10) / 10,
        isExhausted: frac === 0 && resetText !== 'Ready',
        resetsAt: hasReset ? Math.floor(resetMs / 1000) : null,
        resetsAtMs: hasReset ? resetMs : null,
        resetText,
      };
    });

    const pools = [];
    for (const def of QUOTA_POOLS) {
      const fiveHour = def.fiveHourBucketId ? buckets.find(b => b.bucketId === def.fiveHourBucketId) || null : null;
      const weekly = def.weeklyBucketId ? buckets.find(b => b.bucketId === def.weeklyBucketId) || null : null;
      const poolModels = models.filter(m => m.poolId === def.id);
      const minModel = poolModels.length ? poolModels.reduce((a, b) => (b.remainingPercent < a.remainingPercent ? b : a)) : null;

      let effectiveFiveHour = fiveHour;
      if (!effectiveFiveHour && minModel) {
        effectiveFiveHour = {
          bucketId: `${def.id}-models-min`,
          window: '5h',
          displayName: def.label,
          description: '',
          remainingPercent: minModel.remainingPercent,
          usedPercent: minModel.usedPercent,
          resetsAt: minModel.resetsAt,
          resetsAtMs: minModel.resetsAtMs,
          resetText: minModel.resetText,
        };
      }
      const hasData = !!(effectiveFiveHour || weekly);
      if (def.hideWhenEmpty && !hasData && !poolModels.length) continue;
      pools.push({
        id: def.id,
        label: def.label,
        shortLabel: def.shortLabel,
        themeColor: def.themeColor,
        hasData,
        fiveHour: effectiveFiveHour,
        weekly,
      });
    }

    let lastModelHint = null;
    try {
      const trajRes = await discovery.request('GetAllCascadeTrajectories', { metadata: METADATA }, { timeoutMs: 5000 });
      if (trajRes.statusCode === 200) {
        const entries = Object.entries(trajRes.data?.trajectorySummaries || {})
          .filter(([, s]) => s && (s.trajectoryType === undefined || s.trajectoryType === CASCADE_TYPE))
          .map(([cascadeId, s]) => ({ cascadeId, modifiedMs: Date.parse(s.lastModifiedTime || '') || 0 }))
          .sort((a, b) => b.modifiedMs - a.modifiedMs);
        if (entries.length > 0) {
          const metaRes = await discovery.request(
            'GetCascadeTrajectoryGeneratorMetadata',
            { metadata: METADATA, cascadeId: entries[0].cascadeId },
            { timeoutMs: 5000 }
          );
          if (metaRes.statusCode === 200) {
            const metas = metaRes.data?.generatorMetadata || [];
            const lastChat = [...metas].reverse().find(m => m?.chatModel)?.chatModel;
            if (lastChat) {
              lastModelHint = {
                modelId: lastChat.model || lastChat.usage?.model || '',
                model: lastChat.responseModel || '',
                modelDisplayName: lastChat.modelDisplayName || '',
                apiProvider: lastChat.usage?.apiProvider || '',
              };
            }
          }
        }
      }
    } catch {}

    const activeModel = resolveActiveModel({ models, pools, defaultModelId, hasArgonBucket, lastModelHint });
    const activePool = pools.find(p => p.id === activeModel?.poolId) || pools.find(p => p.hasData) || pools[0] || null;
    const windows = buildPoolWindows(activePool);
    const planLabel = userInfo.planName || userInfo.tier || null;

    return {
      ok: true,
      provider: 'antigravity',
      source: discovery.serverInfo?.source || 'language-server',
      planLabel,
      tier: userInfo.tier || '',
      userInfo,
      observedAt: nowMs,
      activePoolId: activePool?.id || null,
      activeModel,
      credits,
      pools,
      windows,
    };
  } catch (error) {
    return {
      ok: false,
      provider: 'antigravity',
      source: 'unavailable',
      planLabel: null,
      tier: '',
      userInfo: null,
      observedAt: nowMs,
      error: error?.message || '未检测到运行中的 Antigravity Language Server',
      activePoolId: null,
      activeModel: null,
      credits: null,
      pools: [],
      windows: [],
    };
  }
}
