// test/claude-quota.test.mjs —— Claude 额度采集、安全脱敏与状态机自动化测试
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import {
  ClaudeQuotaPoller,
  DEFAULT_CLAUDE_USAGE_URL,
  parseClaudeUsagePayload,
  parseRetryAfterMs,
  resolveClaudePlanLabel,
  readClaudeCredentials
} from '../runtime/claude-quota.mjs';

function makeTempDir(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeCreds(dir, obj) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, '.credentials.json'), JSON.stringify(obj), 'utf8');
}

async function runTests() {
  const tempRoot = makeTempDir('agentpet-claude-quota-');
  let server = null;

  try {
    // 1. Unit assertions for plan labels & payload parsing (including cents -> USD)
    assert.equal(resolveClaudePlanLabel('max', 'default_claude_max_5x'), 'Max 5×');
    assert.equal(resolveClaudePlanLabel('max', 'default_claude_max_20x'), 'Max 20×');
    assert.equal(resolveClaudePlanLabel('max', 'claude_ultra_weekly'), 'Ultra');
    assert.equal(resolveClaudePlanLabel('pro', 'default_claude_pro'), 'Pro');
    assert.equal(resolveClaudePlanLabel(null, null), '');

    const dualParsed = parseClaudeUsagePayload({
      five_hour: { utilization: 16.2, resets_at: '2026-12-07T12:18:00+00:00' },
      seven_day: { utilization: 39.4, resets_at: '2026-12-10T06:00:00+00:00' },
      seven_day_sonnet: { utilization: 22.0, resets_at: '2026-12-10T06:00:00+00:00' },
      extra_usage: { is_enabled: true, used_credits: 420, monthly_limit: 5000 }
    }, { planLabel: 'Max 5×', observedAt: 1700000000000 });

    assert.equal(dualParsed.ok, true);
    assert.equal(dualParsed.layoutMode, 'dual');
    assert.equal(dualParsed.fiveHour.remainingPercent, 84);
    assert.equal(dualParsed.sevenDay.remainingPercent, 61);
    assert.equal(dualParsed.sonnet.remainingPercent, 78);
    assert.equal(dualParsed.extraUsage.isEnabled, true);
    assert.equal(dualParsed.extraUsage.usedUsd, 4.2);
    assert.equal(dualParsed.extraUsage.monthlyLimitUsd, 50);
    assert.equal(dualParsed.isLow, false);

    // Weekly-only Ultra payload (no five_hour)
    const weeklyParsed = parseClaudeUsagePayload({
      five_hour: null,
      seven_day: { utilization: 21.0, resets_at: '2026-12-10T06:00:00+00:00' },
      seven_day_sonnet: { utilization: 18.0, resets_at: '2026-12-10T06:00:00+00:00' },
      extra_usage: { is_enabled: false, used_credits: null, monthly_limit: null }
    }, { planLabel: 'Ultra', observedAt: 1700000000000 });

    assert.equal(weeklyParsed.layoutMode, 'weekly_only');
    assert.equal(weeklyParsed.fiveHour, null);
    assert.equal(weeklyParsed.sevenDay.remainingPercent, 79);
    assert.equal(weeklyParsed.sonnet.remainingPercent, 82);
    assert.equal(weeklyParsed.isLow, false);

    // Low quota alert threshold (<= 20%)
    const lowParsed = parseClaudeUsagePayload({
      five_hour: { utilization: 86.0, resets_at: '2026-12-07T11:05:00+00:00' },
      seven_day: { utilization: 42.0, resets_at: '2026-12-10T06:00:00+00:00' }
    }, { planLabel: 'Pro', observedAt: 1700000000000 });
    assert.equal(lowParsed.fiveHour.remainingPercent, 14);
    assert.equal(lowParsed.isLow, true);
    assert.equal(lowParsed.isFiveHourLow, true);
    assert.equal(lowParsed.isSevenDayLow, false);

    const partial = parseClaudeUsagePayload({
      five_hour: { utilization: null },
      seven_day: { utilization: 99.7 },
      seven_day_sonnet: { utilization: '' },
      seven_day_opus: { utilization: 100 }
    });
    assert.equal(partial.layoutMode, 'weekly_only', 'unknown five-hour utilization must not look like a full window');
    assert.equal(partial.sonnet, null);
    assert.equal(partial.sevenDay.remainingPercent, 1, 'fractional positive quota must not say exhausted');
    assert.equal(partial.opus.remainingPercent, 0, 'true zero remaining still means exhausted');

    // 2. Local Mock HTTP Server for full ClaudeQuotaPoller lifecycle tests
    let requestCount = 0;
    let lastHeaders = null;
    let nextResponse = { status: 200, headers: {}, body: {} };
    let responseHeadersSent;

    server = http.createServer((req, res) => {
      requestCount++;
      lastHeaders = req.headers;
      const bodyStr = typeof nextResponse.body === 'string' ? nextResponse.body : JSON.stringify(nextResponse.body);
      res.writeHead(nextResponse.status, {
        'Content-Type': 'application/json',
        ...(nextResponse.headers || {})
      });
      if (nextResponse.holdBody) {
        res.flushHeaders();
        responseHeadersSent?.(res);
      } else {
        res.end(bodyStr);
      }
    });

    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    const port = server.address().port;
    const mockUrl = `http://127.0.0.1:${port}/api/oauth/usage`;

    const credDir = path.join(tempRoot, 'claude-home');
    let nowMs = 1_796_630_000_000;
    const events = [];
    const logs = [];
    const secretA = 'sk-ant-oat01-SECRET-TOKEN-ALPHA-999999';
    const secretB = 'sk-ant-oat01-SECRET-TOKEN-BETA-888888';

    const savedUsageUrl = process.env.AGENTPET_CLAUDE_USAGE_URL;
    process.env.AGENTPET_CLAUDE_USAGE_URL = 'https://example.invalid/usage';
    const poller = new ClaudeQuotaPoller({
      configDir: credDir,
      fetchImpl: (url, init) => {
        assert.equal(url, DEFAULT_CLAUDE_USAGE_URL, 'environment cannot change the destination');
        assert.equal(init.redirect, 'error', 'OAuth request must reject redirects');
        return fetch(mockUrl, init);
      },
      nowFn: () => nowMs,
      onChange: (ev) => events.push(ev),
      logError: (msg) => logs.push(String(msg))
    });
    if (savedUsageUrl === undefined) delete process.env.AGENTPET_CLAUDE_USAGE_URL;
    else process.env.AGENTPET_CLAUDE_USAGE_URL = savedUsageUrl;

    // Case A: Missing credentials -> unauthenticated, ZERO HTTP requests
    await poller.poll(true);
    assert.equal(requestCount, 0, 'missing credentials must make zero network requests');
    assert.equal(events.at(-1).status, 'unauthenticated');
    assert.equal(events.at(-1).ok, false);

    const missingCount = events.length;
    poller.checkTrigger();
    assert.equal(events.length, missingCount);
    poller.checkTrigger({ force: true });
    assert.equal(events.length, missingCount + 1);
    assert.equal(events.at(-1).status, 'unauthenticated');
    assert.equal(requestCount, 0);

    // Case B: Expired local credentials -> expired, ZERO HTTP requests
    writeCreds(credDir, {
      claudeAiOauth: {
        accessToken: secretA,
        expiresAt: nowMs - 60_000,
        subscriptionType: 'pro',
        rateLimitTier: 'default_claude_pro'
      }
    });
    const expCheck = readClaudeCredentials({ configDir: credDir, now: nowMs });
    assert.equal(expCheck.ok, false);
    assert.equal(expCheck.status, 'expired');
    await poller.poll(true);
    assert.equal(requestCount, 0, 'locally expired credentials must make zero network requests');
    assert.equal(events.at(-1).status, 'expired');

    // Case C: Valid credentials -> dual window fetch + exact required headers
    writeCreds(credDir, {
      claudeAiOauth: {
        accessToken: secretA,
        expiresAt: nowMs + 3_600_000,
        subscriptionType: 'max',
        rateLimitTier: 'default_claude_max_5x'
      }
    });
    nextResponse = {
      status: 200,
      body: {
        five_hour: { utilization: 16.0, resets_at: '2026-12-07T14:00:00Z' },
        seven_day: { utilization: 39.0, resets_at: '2026-12-10T06:00:00Z' },
        seven_day_sonnet: { utilization: 22.0, resets_at: '2026-12-10T06:00:00Z' },
        extra_usage: { is_enabled: true, used_credits: 420, monthly_limit: 5000 }
      }
    };
    await poller.poll(true);
    assert.equal(requestCount, 1);
    assert.equal(lastHeaders['authorization'], `Bearer ${secretA}`);
    assert.equal(lastHeaders['anthropic-beta'], 'oauth-2025-04-20');
    assert.match(lastHeaders['user-agent'], /^claude-code\//);
    assert.equal(events.at(-1).ok, true);
    assert.equal(events.at(-1).planLabel, 'Max 5×');
    assert.equal(events.at(-1).fiveHour.remainingPercent, 84);
    assert.equal(events.at(-1).extraUsage.usedUsd, 4.2);

    // Case D: 429 rate limit -> respects Retry-After, degrades same-fingerprint fresh cache to stale
    nextResponse = {
      status: 429,
      headers: { 'Retry-After': '1800' },
      body: { error: { message: 'rate limited' } }
    };
    nowMs += 200_000;
    await poller.poll(true);
    assert.equal(requestCount, 2);
    assert.equal(events.at(-1).status, 'stale', 'fresh same-account cache degrades to stale on 429');
    assert.equal(events.at(-1).errorCode, 'HTTP_429');
    const firstDeadline = nowMs + 1800_000;
    assert.equal(events.at(-1).retryAfterUntil, firstDeadline);

    // Automatic and manual triggers wait for the entire server interval.
    assert.equal(parseRetryAfterMs(new Date(nowMs + 1800_000).toUTCString(), nowMs), 1800_000);
    nowMs += 30_000;
    const publishedBeforeManualRefresh = events.length;
    poller.checkTrigger({ enabled: true, force: true });
    assert.equal(events.length, publishedBeforeManualRefresh + 1);
    assert.equal(events.at(-1).status, 'stale');
    assert.equal(events.at(-1).retryAfterUntil, firstDeadline);
    assert.equal(events.at(-1).observedAt, nowMs);

    nowMs += 920_000;
    poller.checkTrigger({ enabled: true, force: false });
    poller.checkTrigger({ enabled: true, force: true });
    assert.equal(events.at(-1).status, 'rate_limited', 'expired cache yields the empty rate-limit card');
    assert.equal(events.at(-1).retryAfterUntil, firstDeadline);
    const publishedBeforeEmptyRefresh = events.length;
    await poller.poll(true);
    assert.equal(events.length, publishedBeforeEmptyRefresh + 1, 'manual refresh republishes the existing cooldown');
    assert.equal(requestCount, 2, 'even manual refresh must respect the full 429 Retry-After period');

    nowMs = firstDeadline;
    nextResponse.headers = { 'Retry-After': '120' };
    await poller.poll();
    assert.equal(requestCount, 3);
    assert.equal(events.at(-1).status, 'rate_limited');
    assert.equal(events.at(-1).retryAfterUntil, nowMs + 120_000, 'a later 429 publishes the new deadline');

    // Case E: Account switch (different token fingerprint) -> never leaks Account A cache even if Account B fails
    writeCreds(credDir, {
      claudeAiOauth: {
        accessToken: secretB,
        expiresAt: nowMs + 3_600_000,
        subscriptionType: 'max',
        rateLimitTier: 'claude_ultra_weekly'
      }
    });
    nextResponse = { status: 500, body: { error: 'server error' } };
    nowMs += 1000;
    await poller.poll(true);
    assert.equal(requestCount, 4);
    assert.equal(events.at(-1).ok, false, 'account switch must clear Account A cache instead of serving stale cross-account data');
    assert.equal(events.at(-1).status, 'error');
    assert.equal(events.at(-1).retryAfterUntil, undefined, 'unrelated errors must not show the old cooldown');

    // Account B succeeds with weekly-only Ultra payload
    nextResponse = {
      status: 200,
      body: {
        five_hour: null,
        seven_day: { utilization: 21.0, resets_at: '2026-12-10T06:00:00Z' },
        extra_usage: { is_enabled: false }
      }
    };
    await poller.poll(true);
    assert.equal(events.at(-1).ok, true);
    assert.equal(events.at(-1).layoutMode, 'weekly_only');
    assert.equal(events.at(-1).planLabel, 'Ultra');
    assert.equal(events.at(-1).sevenDay.remainingPercent, 79);
    assert.equal(events.at(-1).retryAfterUntil, undefined, 'a successful response clears rate-limit feedback');

    // Case F: 401 -> clears cache immediately and publishes expired
    nextResponse = { status: 401, body: { error: 'unauthorized' } };
    await poller.poll(true);
    assert.equal(events.at(-1).ok, false);
    assert.equal(events.at(-1).status, 'expired');
    assert.equal(poller.cachedData, null);

    const countBeforeRedirect = requestCount;
    nextResponse = { status: 302, headers: { Location: '/redirected' } };
    await poller.poll(true);
    assert.equal(requestCount, countBeforeRedirect + 1, 'the redirect target must receive no request');
    assert.equal(events.at(-1).errorCode, 'NETWORK_ERROR');

    // Case G: Disabling via config switch -> emits disabled and performs zero requests
    const countBeforeDisable = requestCount;
    poller.checkTrigger({ enabled: true, force: false });
    poller.checkTrigger({ enabled: false, force: false });
    assert.equal(events.at(-1).status, 'disabled');
    nowMs += 600_000;
    poller.checkTrigger({ enabled: false, force: false });
    await new Promise(r => setTimeout(r, 30));
    assert.equal(requestCount, countBeforeDisable, 'disabled state must make zero network requests');

    // Case H: No auth response may be published after the local account changes.
    const raceEvents = [];
    let finishOld;
    const racePoller = new ClaudeQuotaPoller({
      configDir: credDir,
      nowFn: () => nowMs,
      onChange: (ev) => raceEvents.push(ev),
      fetchImpl: () => new Promise(resolve => { finishOld = resolve; })
    });
    const oldRequest = racePoller.poll(true);
    writeCreds(credDir, { claudeAiOauth: { accessToken: secretA, expiresAt: nowMs + 3_600_000, subscriptionType: 'pro' } });
    finishOld(Response.json({ seven_day: { utilization: 12 } }));
    await oldRequest;
    assert.equal(raceEvents.some(ev => ev.ok), false, 'late account B response must not be published');
    racePoller.checkTrigger();
    finishOld(Response.json({ seven_day: { utilization: 32 } }));
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(raceEvents.at(-1).sevenDay.remainingPercent, 68, 'account A can refresh immediately on the next scan');

    for (const invalidate of ['remove', 'expire']) {
      const pendingRequest = racePoller.poll(true);
      if (invalidate === 'remove') fs.unlinkSync(path.join(credDir, '.credentials.json'));
      else writeCreds(credDir, { claudeAiOauth: { accessToken: secretA, expiresAt: nowMs - 1000 } });
      racePoller.checkTrigger();
      finishOld(Response.json({ seven_day: { utilization: 61 } }));
      await pendingRequest;
      assert.equal(raceEvents.at(-1).status, invalidate === 'remove' ? 'unauthenticated' : 'expired');
      assert.equal(racePoller.cachedData, null);
      writeCreds(credDir, { claudeAiOauth: { accessToken: secretA, expiresAt: nowMs + 3_600_000 } });
      const previousRequest = finishOld;
      racePoller.checkTrigger();
      assert.notEqual(finishOld, previousRequest, 'login recovery must start on the next scan');
      finishOld(Response.json({ seven_day: { utilization: 25 } }));
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(raceEvents.at(-1).sevenDay.remainingPercent, 75);
    }

    // Case I: HTTP headers arrive successfully but the body never finishes.
    const timeoutEvents = [];
    const timeoutPoller = new ClaudeQuotaPoller({
      configDir: credDir,
      timeoutMs: 250,
      nowFn: () => nowMs,
      onChange: (ev) => timeoutEvents.push(ev),
      fetchImpl: (_url, init) => fetch(mockUrl, init)
    });
    nextResponse = { status: 200, holdBody: true };
    const headersSent = new Promise(resolve => { responseHeadersSent = resolve; });
    const hungRequest = timeoutPoller.poll(true);
    const heldResponse = await headersSent;
    try {
      await Promise.race([hungRequest, new Promise(resolve => setTimeout(resolve, 650))]);
      assert.equal(timeoutEvents.at(-1)?.errorCode, 'TIMEOUT', 'timeout remains armed while reading the response body');
      assert.equal(timeoutPoller.busy, false);
    } finally {
      heldResponse.destroy();
      await hungRequest;
    }
    nextResponse = { status: 200, body: { seven_day: { utilization: 7 } } };
    await timeoutPoller.poll(true);
    assert.equal(timeoutEvents.at(-1).sevenDay.remainingPercent, 93);

    const limits = [];
    let calls = 0;
    const limited = new ClaudeQuotaPoller({
      configDir: credDir, nowFn: () => nowMs, onChange: ev => limits.push(ev),
      fetchImpl: async () => new Response(null, {
        status: ++calls === 1 ? 429 : 503, headers: { 'Retry-After': '120' }
      })
    });
    const login = accessToken => writeCreds(credDir, { claudeAiOauth: { accessToken, expiresAt: nowMs + 3600000 } });
    login(secretA);
    await limited.poll(true);
    login(secretB);
    limited.readCurrentCredentials(nowMs);
    login(secretA);
    limited.checkTrigger();
    assert.equal(calls, 1);
    assert.equal(limits.at(-1).errorCode, 'HTTP_429');
    login(secretB);
    await limited.poll(true);
    assert.equal(calls, 2);
    login(secretA);
    limited.checkTrigger();
    assert.equal(limits.at(-1).status, 'rate_limited');
    assert.equal(limits.at(-1).retryAfterUntil, nowMs + 120000);
    login('third-test-account');
    limited.checkTrigger();
    assert.equal(limits.at(-1).status, 'rate_limited');
    assert.equal(limits.at(-1).errorCode, 'HTTP_503');
    assert.equal(calls, 2, 'service cooldown survives account changes');

    // Case J: Token redaction check across all emitted events and error logs.
    const serializedAll = JSON.stringify([events, raceEvents, timeoutEvents]) + '\n' + logs.join('\n');
    assert.equal(serializedAll.includes(secretA), false, 'secretA must never appear in emitted data or logs');
    assert.equal(serializedAll.includes(secretB), false, 'secretB must never appear in emitted data or logs');

    console.log('PASS: claude-quota.test.mjs (credential, rate-limit, quota parsing and timeout scenarios verified)');
  } finally {
    if (server) await new Promise(resolve => server.close(resolve));
    fs.rmSync(tempRoot, { recursive: true, force: true });
  }
}

runTests().catch(err => {
  console.error('FAIL: claude-quota.test.mjs:', err);
  process.exitCode = 1;
});
