import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';

export const DEFAULT_CLAUDE_USAGE_URL = 'https://api.anthropic.com/api/oauth/usage';
export const CLAUDE_QUOTA_POLL_MS = 180_000; // 3 minutes
export const CLAUDE_QUOTA_STALE_MS = 600_000; // 10 minutes
export const CLAUDE_QUOTA_TIMEOUT_MS = 10_000;
export const CLAUDE_QUOTA_BACKOFF_MS = [60_000, 120_000, 300_000, 600_000, 900_000];
export const LOW_QUOTA_THRESHOLD = 20;

function clamp(v, min, max) {
  return Math.max(min, Math.min(max, v));
}

function normalizeEpochMs(val) {
  if (typeof val === 'number' && Number.isFinite(val) && val > 0) {
    return val < 1e12 ? Math.round(val * 1000) : Math.round(val);
  }
  if (typeof val === 'string' && val.trim()) {
    const asNum = Number(val.trim());
    if (Number.isFinite(asNum) && asNum > 0) {
      return asNum < 1e12 ? Math.round(asNum * 1000) : Math.round(asNum);
    }
    const parsed = Date.parse(val);
    if (Number.isFinite(parsed)) return parsed;
  }
  return null;
}

export function resolveClaudePlanLabel(subscriptionType, rateLimitTier) {
  const sub = typeof subscriptionType === 'string' ? subscriptionType.trim().toLowerCase() : '';
  const tier = typeof rateLimitTier === 'string' ? rateLimitTier.trim().toLowerCase() : '';
  if (tier.includes('ultra') || sub === 'ultra') return 'Ultra';
  if (tier.includes('20x')) return 'Max 20×';
  if (tier.includes('5x')) return 'Max 5×';
  if (sub === 'max' || tier.includes('claude_max')) return 'Max';
  if (sub === 'pro' || tier.includes('claude_pro')) return 'Pro';
  if (sub === 'team' || tier.includes('team')) return 'Team';
  if (sub === 'enterprise' || tier.includes('enterprise')) return 'Enterprise';
  return '';
}

export function resolveClaudeCredentialsPath(options = {}) {
  const cfgDir = (typeof options.configDir === 'string' && options.configDir.trim())
    ? options.configDir.trim()
    : (process.env.CLAUDE_CONFIG_DIR && process.env.CLAUDE_CONFIG_DIR.trim()
      ? process.env.CLAUDE_CONFIG_DIR.trim()
      : path.join(options.homeDir || os.homedir(), '.claude'));
  return path.join(cfgDir, '.credentials.json');
}

export function fingerprintToken(token) {
  if (typeof token !== 'string' || !token) return '';
  return crypto.createHash('sha256').update(token).digest('hex');
}

export function readClaudeCredentials(options = {}) {
  const now = options.now ?? Date.now();
  const credPath = options.credentialsPath || resolveClaudeCredentialsPath(options);
  try {
    if (!fs.existsSync(credPath)) {
      return { ok: false, status: 'unauthenticated', errorCode: 'NO_CREDENTIALS', credentialsPath: credPath };
    }
    const rawText = fs.readFileSync(credPath, 'utf8').replace(/^\uFEFF/, '');
    if (!rawText.trim()) {
      return { ok: false, status: 'unauthenticated', errorCode: 'EMPTY_CREDENTIALS', credentialsPath: credPath };
    }
    const parsed = JSON.parse(rawText);
    const oauth = parsed?.claudeAiOauth;
    if (!oauth || typeof oauth !== 'object') {
      return { ok: false, status: 'unauthenticated', errorCode: 'NO_OAUTH_BLOCK', credentialsPath: credPath };
    }
    const accessToken = typeof oauth.accessToken === 'string' ? oauth.accessToken.trim() : '';
    if (!accessToken) {
      return { ok: false, status: 'unauthenticated', errorCode: 'NO_ACCESS_TOKEN', credentialsPath: credPath };
    }
    const planLabel = resolveClaudePlanLabel(oauth.subscriptionType, oauth.rateLimitTier);
    const expiresAtMs = normalizeEpochMs(oauth.expiresAt);
    const fingerprint = fingerprintToken(accessToken);

    if (expiresAtMs !== null && expiresAtMs <= now) {
      return {
        ok: false,
        status: 'expired',
        errorCode: 'TOKEN_EXPIRED',
        planLabel,
        fingerprint,
        expiresAtMs,
        credentialsPath: credPath
      };
    }

    return {
      ok: true,
      accessToken,
      fingerprint,
      planLabel,
      expiresAtMs,
      credentialsPath: credPath
    };
  } catch (err) {
    return {
      ok: false,
      status: 'unauthenticated',
      errorCode: 'INVALID_CREDENTIALS',
      credentialsPath: credPath
    };
  }
}

export function parseUsageWindow(win) {
  if (!win || typeof win !== 'object') return null;
  const raw = win.utilization;
  if (typeof raw !== 'number' && !(typeof raw === 'string' && raw.trim())) return null;
  const util = Number(raw);
  if (!Number.isFinite(util)) return null;
  // A positive remainder must survive integer rendering so only an exhausted window shows 0%.
  const usedPercent = clamp(Math.round(util), 0, util < 100 ? 99 : 100);
  const remainingPercent = 100 - usedPercent;
  const resetsAt = typeof win.resets_at === 'string' && win.resets_at.trim() ? win.resets_at.trim() : null;
  const resetsAtMs = resetsAt ? normalizeEpochMs(resetsAt) : null;
  return {
    usedPercent,
    remainingPercent,
    resetsAt,
    resetsAtMs
  };
}

export function parseExtraUsage(extra) {
  if (!extra || typeof extra !== 'object') return null;
  const isEnabled = Boolean(extra.is_enabled);
  const usedCents = typeof extra.used_credits === 'number' || (typeof extra.used_credits === 'string' && extra.used_credits.trim()) ? Number(extra.used_credits) : NaN;
  const limitCents = typeof extra.monthly_limit === 'number' || (typeof extra.monthly_limit === 'string' && extra.monthly_limit.trim()) ? Number(extra.monthly_limit) : NaN;
  const usedUsd = Number.isFinite(usedCents) ? Math.round(usedCents) / 100 : null;
  const monthlyLimitUsd = Number.isFinite(limitCents) ? Math.round(limitCents) / 100 : null;
  return {
    isEnabled,
    usedUsd,
    monthlyLimitUsd
  };
}

export function parseClaudeUsagePayload(raw, options = {}) {
  if (!raw || typeof raw !== 'object') return null;
  const observedAt = options.observedAt ?? Date.now();
  const fiveHour = parseUsageWindow(raw.five_hour);
  const sevenDay = parseUsageWindow(raw.seven_day);
  const sonnet = parseUsageWindow(raw.seven_day_sonnet);
  const opus = parseUsageWindow(raw.seven_day_opus);
  const extraUsage = parseExtraUsage(raw.extra_usage);

  let layoutMode = null;
  if (fiveHour && sevenDay) {
    layoutMode = 'dual';
  } else if (sevenDay) {
    layoutMode = 'weekly_only';
  } else if (fiveHour) {
    layoutMode = 'five_hour_only';
  } else {
    return null;
  }

  const isFiveHourLow = Boolean(fiveHour && fiveHour.remainingPercent <= LOW_QUOTA_THRESHOLD);
  const isSevenDayLow = Boolean(sevenDay && sevenDay.remainingPercent <= LOW_QUOTA_THRESHOLD);

  return {
    type: 'claude_quota',
    ok: true,
    status: 'ok',
    layoutMode,
    planLabel: options.planLabel || '',
    fiveHour,
    sevenDay,
    sonnet,
    opus,
    extraUsage,
    isLow: isFiveHourLow || isSevenDayLow,
    isFiveHourLow,
    isSevenDayLow,
    fetchedAt: observedAt,
    observedAt,
    errorCode: null,
    message: null
  };
}

export function buildClaudeQuotaStatus({ status, planLabel = '', errorCode = null, message = null, observedAt = Date.now() }) {
  return {
    type: 'claude_quota',
    ok: false,
    status,
    layoutMode: 'empty',
    planLabel,
    fiveHour: null,
    sevenDay: null,
    sonnet: null,
    opus: null,
    extraUsage: null,
    isLow: false,
    isFiveHourLow: false,
    isSevenDayLow: false,
    fetchedAt: null,
    observedAt,
    errorCode,
    message
  };
}

export function parseRetryAfterMs(headerVal, now = Date.now()) {
  if (!headerVal || typeof headerVal !== 'string') return 0;
  const trimmed = headerVal.trim();
  if (/^\d+$/.test(trimmed)) {
    const ms = Number(trimmed) * 1000;
    return Number.isFinite(ms) ? ms : 0;
  }
  const dateMs = Date.parse(trimmed);
  return Number.isFinite(dateMs) && dateMs > now ? dateMs - now : 0;
}

export class ClaudeQuotaPoller {
  constructor(options = {}) {
    this.onChange = options.onChange || (() => {});
    this.logError = options.logError || (() => {});
    this.configDir = options.configDir || null;
    this.homeDir = options.homeDir || null;
    this.fetchImpl = options.fetchImpl || globalThis.fetch;
    this.nowFn = options.nowFn || (() => Date.now());
    this.pollMs = options.pollMs ?? CLAUDE_QUOTA_POLL_MS;
    this.staleMs = options.staleMs ?? CLAUDE_QUOTA_STALE_MS;
    this.timeoutMs = options.timeoutMs ?? CLAUDE_QUOTA_TIMEOUT_MS;
    this.backoffMs = options.backoffMs || CLAUDE_QUOTA_BACKOFF_MS;

    this.busy = false;
    this.requestController = null;
    this.generation = 0;
    this.lastEnabled = undefined;
    this.disabledPublished = false;
    this.lastAttemptAt = -Infinity;
    this.retryAfterUntil = 0;
    this.backoffIndex = -1;
    this.activeFingerprint = '';
    this.accountDeadlines = new Map();
    this.serviceDeadline = 0;
    this.cachedData = null;
    this.lastPublishedKey = '';
  }

  emit(payload) {
    // Dedup repeated non-ok identical status writes while still publishing timestamped fresh ok fetches
    const key = payload.ok
      ? `ok:${payload.status}:${payload.fetchedAt}:${payload.fiveHour?.remainingPercent}:${payload.sevenDay?.remainingPercent}`
      : `err:${payload.status}:${payload.errorCode}:${payload.planLabel}:${payload.message || ''}:${payload.retryAfterUntil ?? ''}`;
    if (!payload.ok && key === this.lastPublishedKey && payload.status !== 'disabled') {
      return;
    }
    this.lastPublishedKey = key;
    this.onChange(payload);
  }

  shiftClock(delta) {
    this.lastAttemptAt += delta;
    for (const [key, until] of this.accountDeadlines) this.accountDeadlines.set(key, until + delta);
    if (this.serviceDeadline) this.serviceDeadline += delta;
    if (this.retryAfterUntil) {
      this.retryAfterUntil += delta;
      if (this.activeFingerprint && this.retryAfterUntil > this.nowFn()) {
        this.publishRateLimited(this.nowFn(), this.cachedData?.planLabel || '');
      }
    }
  }

  clearCache() {
    this.cachedData = null;
  }

  invalidate(reason) {
    this.generation++;
    this.requestController?.abort();
    this.clearCache();
    this.activeFingerprint = '';
    this.backoffIndex = -1;
    this.lastAttemptAt = -Infinity;
    this.lastPublishedKey = '';
    if (reason) this.logError(`Claude quota invalidated: ${reason}`);
  }

  readCurrentCredentials(now, verify = false) {
    const opts = { configDir: this.configDir, homeDir: this.homeDir, now };
    const file = resolveClaudeCredentialsPath(opts);
    let key;
    try {
      const st = fs.statSync(file);
      key = [file, st.ino, st.size, st.mtimeMs, st.ctimeMs].join('|');
    } catch {}
    const cred = !verify && key && key === this.credentialKey && now < this.checkAgain
      ? this.lastCredential : readClaudeCredentials(opts);
    if (cred !== this.lastCredential) {
      this.lastCredential = {...cred,accessToken:undefined};
      this.credentialKey = cred.ok ? key : null;
      this.checkAgain = Math.min(now + 5000, cred.expiresAtMs ?? Infinity);
    }
    const changed = this.activeFingerprint && (!cred.ok || cred.fingerprint !== this.activeFingerprint);
    if (changed) this.invalidate('CREDENTIAL_CHANGED');

    if (!cred.ok) {
      this.clearCache();
      this.emit(buildClaudeQuotaStatus({
        status: cred.status,
        planLabel: cred.planLabel || '',
        errorCode: cred.errorCode,
        observedAt: now
      }));
    } else if (cred.fingerprint !== this.activeFingerprint) {
      for (const [key, deadline] of this.accountDeadlines) {
        if (deadline <= now) this.accountDeadlines.delete(key);
      }
      this.activeFingerprint = cred.fingerprint;
      this.retryAfterUntil = Math.max(this.serviceDeadline, this.accountDeadlines.get(cred.fingerprint) || 0);
      this.lastAttemptAt = -Infinity;
      if (this.retryAfterUntil > now) {
        this.publishRateLimited(now, cred.planLabel);
        return cred;
      }
      this.emit(buildClaudeQuotaStatus({
        status: 'refreshing',
        planLabel: cred.planLabel,
        observedAt: now
      }));
    }
    return cred;
  }

  publishRateLimited(now, planLabel) {
    const retryAfterUntil = this.retryAfterUntil;
    const serviceUnavailable = this.serviceDeadline > now;
    const errorCode = serviceUnavailable ? 'HTTP_503' : 'HTTP_429';
    if (this.cachedData && (now - this.cachedData.fetchedAt <= this.staleMs)) {
      this.cachedData = { ...this.cachedData, status: 'stale', errorCode, observedAt: now };
      this.emit({ ...this.cachedData, retryAfterUntil });
      return;
    }
    this.clearCache();
    const status = buildClaudeQuotaStatus({
      status: 'rate_limited',
      planLabel,
      errorCode,
      message: serviceUnavailable ? '服务暂时不可用，稍后自动重试' : '请求过于频繁，稍后自动重试',
      observedAt: now
    });
    this.emit({ ...status, retryAfterUntil });
  }

  publishDisabled(now = this.nowFn()) {
    this.clearCache();
    this.disabledPublished = true;
    this.lastAttemptAt = now;
    this.lastPublishedKey = '';
    this.emit(buildClaudeQuotaStatus({
      status: 'disabled',
      errorCode: 'CLAUDE_QUOTA_DISABLED',
      message: 'Claude 额度已停用',
      observedAt: now
    }));
  }

  checkTrigger({ enabled = true, force = false } = {}) {
    const now = this.nowFn();
    const isEnabled = enabled !== false;
    const configChanged = this.lastEnabled !== undefined && this.lastEnabled !== isEnabled;
    this.lastEnabled = isEnabled;

    if (!isEnabled) {
      if (configChanged || this.activeFingerprint) this.invalidate('CONFIG_DISABLED');
      if (force || !this.disabledPublished) {
        this.publishDisabled(now);
      }
      return;
    }
    if (configChanged) {
      this.disabledPublished = false;
      this.invalidate('CONFIG_ENABLED');
    }

    // Manual refresh must acknowledge even an unchanged sign-in error.
    if (force) this.lastPublishedKey = '';
    if (!this.readCurrentCredentials(now).ok) return;

    // 10-minute staleness marking when cached ok data ages out
    if (this.cachedData && now - this.cachedData.fetchedAt > this.staleMs) {
      this.cachedData = null;
      this.emit({...buildClaudeQuotaStatus({status:'unavailable',errorCode:'CACHE_EXPIRED',observedAt:now}),retryAfterUntil:this.retryAfterUntil,refreshing:force});
    }

    if (!force && this.retryAfterUntil > now) {
      return;
    }

    const interval = this.backoffIndex >= 0
      ? this.backoffMs[Math.min(this.backoffIndex, this.backoffMs.length - 1)]
      : this.pollMs;

    if (force || (now - this.lastAttemptAt >= interval)) {
      void this.poll(force);
    }
  }

  async poll(force = false) {
    if (this.busy || this.lastEnabled === false) return;
    const now = this.nowFn();
    if (force) this.lastPublishedKey = '';
    const cred = this.readCurrentCredentials(now, true);
    if (!cred.ok) {
      this.lastAttemptAt = now;
      return;
    }
    if (this.retryAfterUntil > now) {
      if (force) this.publishRateLimited(now, cred.planLabel);
      return;
    }

    this.busy = true;
    this.lastAttemptAt = now;
    const gen = this.generation;
    const controller = new AbortController();
    this.requestController = controller;
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    const responseIsCurrent = (at) => {
      if (gen !== this.generation) return false;
      const latest = this.readCurrentCredentials(at, true);
      return latest.ok && gen === this.generation;
    };

    try {
      const res = await this.fetchImpl(DEFAULT_CLAUDE_USAGE_URL, {
        method: 'GET',
        redirect: 'error',
        headers: {
          'Authorization': `Bearer ${cred.accessToken}`,
          'anthropic-beta': 'oauth-2025-04-20',
          'User-Agent': 'claude-code/2.1.0',
          'Accept': 'application/json'
        },
        signal: controller.signal
      });
      const json = res.ok ? await res.json() : null;
      const doneNow = this.nowFn();
      if (!responseIsCurrent(doneNow)) return;

      if (res.status === 401 || res.status === 403) {
        this.clearCache();
        this.backoffIndex = -1;
        this.retryAfterUntil = 0;
        this.lastPublishedKey = '';
        this.emit(buildClaudeQuotaStatus({
          status: 'expired',
          planLabel: cred.planLabel,
          errorCode: `HTTP_${res.status}`,
          message: '登录凭证已失效，请重新登录 Claude Code',
          observedAt: doneNow
        }));
        return;
      }

      const headerWait = parseRetryAfterMs(res.headers?.get?.('retry-after'), doneNow);
      if (res.status === 429 || (res.status === 503 && headerWait > 0)) {
        this.backoffIndex = Math.min(this.backoffIndex + 1, this.backoffMs.length - 1);
        const waitMs = Math.max(headerWait, this.backoffMs[this.backoffIndex]);
        this.retryAfterUntil = doneNow + waitMs;
        if (res.status === 503) this.serviceDeadline = this.retryAfterUntil;
        else this.accountDeadlines.set(cred.fingerprint, this.retryAfterUntil);

        this.publishRateLimited(doneNow, cred.planLabel);
        return;
      }

      if (!res.ok) {
        this.backoffIndex = Math.min(this.backoffIndex + 1, this.backoffMs.length - 1);
        if (this.cachedData && this.activeFingerprint === cred.fingerprint && (doneNow - (this.cachedData.fetchedAt || 0) <= this.staleMs)) {
          this.cachedData = { ...this.cachedData, status: 'stale', errorCode: `HTTP_${res.status}`, observedAt: doneNow };
          this.emit(this.cachedData);
        } else {
          this.clearCache();
          this.emit(buildClaudeQuotaStatus({
            status: 'error',
            planLabel: cred.planLabel,
            errorCode: `HTTP_${res.status}`,
            message: `查询失败 (HTTP ${res.status})`,
            observedAt: doneNow
          }));
        }
        return;
      }

      const parsed = parseClaudeUsagePayload(json, { planLabel: cred.planLabel, observedAt: doneNow });
      if (!parsed) {
        this.clearCache();
        this.emit(buildClaudeQuotaStatus({
          status: 'error',
          planLabel: cred.planLabel,
          errorCode: 'INVALID_PAYLOAD',
          message: '返回数据格式异常',
          observedAt: doneNow
        }));
        return;
      }

      this.backoffIndex = -1;
      this.retryAfterUntil = 0;
      this.cachedData = parsed;
      this.emit(parsed);
    } catch (err) {
      const doneNow = this.nowFn();
      if (!responseIsCurrent(doneNow)) return;
      const errCode = err?.name === 'AbortError' ? 'TIMEOUT' : 'NETWORK_ERROR';
      this.backoffIndex = Math.min(this.backoffIndex + 1, this.backoffMs.length - 1);
      // Never log raw error objects that might embed auth headers
      this.logError(`Claude quota poll failed: ${errCode}`);

      if (this.cachedData && this.activeFingerprint && (doneNow - (this.cachedData.fetchedAt || 0) <= this.staleMs)) {
        this.cachedData = { ...this.cachedData, status: 'stale', errorCode: errCode, observedAt: doneNow };
        this.emit(this.cachedData);
      } else {
        this.clearCache();
        this.emit(buildClaudeQuotaStatus({
          status: 'error',
          errorCode: errCode,
          message: errCode === 'TIMEOUT' ? '查询超时，请稍后重试' : '网络异常，请检查连接后重试',
          observedAt: doneNow
        }));
      }
    } finally {
      clearTimeout(timer);
      this.requestController = null;
      this.busy = false;
    }
  }
}
