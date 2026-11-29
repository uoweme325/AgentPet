import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'agentpet-ag-quota-'));
const tmpLog = path.join(tmpRoot, 'test.log');
if (!process.argv.includes('--log-file')) {
  process.argv.push('--log-file', tmpLog);
}

const {
  parseHubFile,
  classifyModelPool,
  shortenModelLabel,
  formatDuration,
  AntigravityDiscovery,
  fetchAntigravityQuota
} = await import('../runtime/antigravity-quota.mjs');
const { AgentMonitor, dispatchRuntimeWrite } = await import('../runtime/agent-monitor.mjs');

let server = null;

try {
  // 1. Pure helpers
  {
    assert.equal(parseHubFile('bad json'), null);
    assert.equal(parseHubFile(JSON.stringify({ csrfToken: '', httpPort: 5000 })), null);
    const hub = parseHubFile('\uFEFF' + JSON.stringify({ pid: process.pid, httpPort: 5100, httpsPort: 5101, csrfToken: 'abc12345', lsVersion: '1.2.3' }), process.pid);
    assert.deepEqual(hub, { pid: process.pid, httpPort: 5100, httpsPort: 5101, csrfToken: 'abc12345', lsVersion: '1.2.3' });
    assert.equal(parseHubFile(JSON.stringify({ pid: 999, httpPort: 5100, csrfToken: 'abc' }), 1000), null);

    assert.equal(classifyModelPool('MODEL_GEMINI_4', 'Gemini 4 Neon'), 'gemini');
    assert.equal(classifyModelPool('MODEL_CLAUDE_SONNET', 'Claude Sonnet'), 'non-google');
    assert.equal(classifyModelPool('MODEL_ARGON', 'Argon Preview', { hasArgonBucket: true }), 'argon');
    assert.equal(shortenModelLabel('Gemini 4 Neon (Medium)'), 'Gemini 4 Neon');
    assert.equal(formatDuration(-5), 'Ready');
    assert.equal(formatDuration(45 * 60_000), '45m');
    assert.equal(formatDuration((2 * 60 + 15) * 60_000), '2h 15m');
    assert.equal(formatDuration((27) * 3600_000), '1d 3h');
  }

  // 2. End-to-end mock Language Server discovery + quota fetch
  const fixedNowMs = 1_795_872_000_000;
  const gemini5hIso = new Date(fixedNowMs + 90 * 60_000).toISOString();
  const geminiWeekIso = new Date(fixedNowMs + 4 * 86400_000).toISOString();
  const claudeWeekIso = new Date(fixedNowMs + 3 * 86400_000).toISOString();

  server = http.createServer((req, res) => {
    if (req.headers['x-codeium-csrf-token'] !== 'mock-csrf-token') {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'unauthorized' }));
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    if (req.url?.endsWith('/GetUserStatus')) {
      res.end(JSON.stringify({
        userStatus: {
          name: 'Test User',
          email: 'test@example.com',
          userTier: { name: 'Google AI Pro' },
          planStatus: {
            availablePromptCredits: 450,
            availableFlowCredits: 120,
            planInfo: { planName: 'Pro', monthlyPromptCredits: 500, monthlyFlowCredits: 200 }
          },
          cascadeModelConfigData: {
            defaultOverrideModelConfig: { modelOrAlias: { model: 'MODEL_GEMINI_NEON' } },
            clientModelConfigs: [
              { label: 'Gemini 4 Neon (Medium)', modelOrAlias: { model: 'MODEL_GEMINI_NEON' }, quotaInfo: { remainingFraction: 0.62, resetTime: gemini5hIso } },
              { label: 'Claude Sonnet 4.6', modelOrAlias: { model: 'MODEL_CLAUDE_46' }, quotaInfo: { remainingFraction: 0, resetTime: claudeWeekIso } }
            ]
          }
        }
      }));
    } else if (req.url?.endsWith('/RetrieveUserQuotaSummary')) {
      res.end(JSON.stringify({
        response: {
          groups: [{
            buckets: [
              { bucketId: 'gemini-5h', window: '5h', displayName: 'Five Hour', remainingFraction: 0.62, resetTime: gemini5hIso },
              { bucketId: 'gemini-weekly', window: 'weekly', displayName: 'Weekly', remainingFraction: 0.75, resetTime: geminiWeekIso },
              { bucketId: '3p-5h', window: '5h', displayName: 'Five Hour', remainingFraction: 1 },
              { bucketId: '3p-weekly', window: 'weekly', displayName: 'Weekly', remainingFraction: 0, resetTime: claudeWeekIso }
            ]
          }]
        }
      }));
    } else if (req.url?.endsWith('/GetAllCascadeTrajectories')) {
      res.end(JSON.stringify({
        trajectorySummaries: {
          'c-1': { trajectoryType: 'CORTEX_TRAJECTORY_TYPE_CASCADE', lastModifiedTime: new Date(fixedNowMs - 1000).toISOString() }
        }
      }));
    } else if (req.url?.endsWith('/GetCascadeTrajectoryGeneratorMetadata')) {
      res.end(JSON.stringify({
        generatorMetadata: [{
          chatModel: { model: 'MODEL_GEMINI_NEON', responseModel: 'gemini-4-neon', modelDisplayName: 'Gemini 4 Neon (Medium)' }
        }]
      }));
    } else {
      res.end('{}');
    }
  });

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;

  const geminiHome = path.join(tmpRoot, 'gemini-home');
  const daemonDir = path.join(geminiHome, 'antigravity', 'daemon');
  fs.mkdirSync(daemonDir, { recursive: true });
  fs.writeFileSync(
    path.join(daemonDir, 'hub_12345.json'),
    JSON.stringify({ pid: process.pid, httpPort: port, csrfToken: 'mock-csrf-token', lsVersion: '1.0.0' }),
    'utf8'
  );

  const discovery = new AntigravityDiscovery({ geminiHome, env: {}, execFn: async () => ({ stdout: '[]' }) });
  const snap = await fetchAntigravityQuota({ discovery, now: () => fixedNowMs });

  assert.equal(snap.ok, true);
  assert.equal(snap.provider, 'antigravity');
  assert.equal(snap.source, 'hub_12345.json');
  assert.equal(snap.planLabel, 'Pro');
  assert.equal(snap.activePoolId, 'gemini');
  assert.equal(snap.activeModel.shortLabel, 'Gemini 4 Neon');
  assert.equal(snap.credits.promptCredits.available, 450);
  assert.equal(snap.pools.length, 2);
  assert.equal(snap.windows.length, 2);
  assert.equal(snap.windows[0].id, 'fiveHour');
  assert.equal(snap.windows[0].remainingPercent, 62);
  assert.equal(snap.windows[0].resetsAt, Math.floor(Date.parse(gemini5hIso) / 1000), 'resetsAt must be Unix seconds');
  assert.equal(snap.windows[1].id, 'weekly');
  assert.equal(snap.windows[1].remainingPercent, 75);
  assert.equal(snap.windows[1].resetsAt, Math.floor(Date.parse(geminiWeekIso) / 1000));

  // 3. Unavailable Language Server returns structured ok:false snapshot
  const emptyDiscovery = new AntigravityDiscovery({
    geminiHome: path.join(tmpRoot, 'missing-gemini'),
    env: {},
    execFn: async () => ({ stdout: '[]' })
  });
  const unavail = await fetchAntigravityQuota({ discovery: emptyDiscovery, now: () => fixedNowMs });
  assert.equal(unavail.ok, false);
  assert.equal(unavail.source, 'unavailable');
  assert.deepEqual(unavail.pools, []);
  assert.deepEqual(unavail.windows, []);

  // 4. AgentMonitor integration: dispatchRuntimeWrite, refresh flag, and Antigravity -> idle trigger
  const runtimeDir = path.join(tmpRoot, 'runtime');
  fs.mkdirSync(runtimeDir, { recursive: true });
  const events = [];
  const monitor = new AgentMonitor({
    isProbe: true,
    antigravityDiscovery: discovery,
    onChange: ev => {
      events.push(ev);
      if (ev.type === 'antigravity_quota') {
        dispatchRuntimeWrite(runtimeDir, ev);
      }
    }
  });
  const flagPath = path.join(runtimeDir, 'refresh-antigravity-quota.flag');
  monitor.paths = {
    ...monitor.paths,
    appDir: runtimeDir,
    refreshAntigravityQuotaFlag: flagPath
  };

  fs.writeFileSync(flagPath, String(Date.now()), 'utf8');
  monitor.checkAntigravityQuotaTrigger();
  assert.equal(fs.existsSync(flagPath), false, 'refresh-antigravity-quota.flag must be consumed');

  for (let i = 0; i < 40 && !events.some(e => e.type === 'antigravity_quota'); i++) {
    await new Promise(r => setTimeout(r, 25));
  }
  const agEvent = events.find(e => e.type === 'antigravity_quota');
  assert.ok(agEvent, 'checkAntigravityQuotaTrigger must emit antigravity_quota event');
  assert.equal(agEvent.ok, true);

  const diskFile = path.join(runtimeDir, 'runtime-antigravity-quota.json');
  assert.equal(fs.existsSync(diskFile), true, 'dispatchRuntimeWrite must write runtime-antigravity-quota.json');
  assert.equal(JSON.parse(fs.readFileSync(diskFile, 'utf8')).activePoolId, 'gemini');

  // Verify Antigravity -> idle triggers pollAntigravityQuota(false) once
  let agPollCalls = 0;
  let fakeAg = { source: 'Antigravity', rawId: 'c-1', state: 'working', task: 'Coding', sessionCount: 1, at: Date.now() };
  monitor.pollQuota = () => {};
  monitor.pollAntigravityQuota = () => { agPollCalls++; };
  monitor.checkAntigravity = () => fakeAg;
  monitor.checkDsh = () => null;
  monitor.checkCodex = () => null;
  monitor.scan();
  assert.equal(agPollCalls, 0);
  fakeAg = null;
  monitor.scan();
  assert.equal(agPollCalls, 1, 'Antigravity -> idle must trigger pollAntigravityQuota once');

  console.log('antigravity-quota.test.mjs: All assertions passed.');
} catch (err) {
  process.exitCode = 1;
  console.error('[antigravity-quota.test.mjs FAILURE]', err);
} finally {
  try { server?.close(); } catch {}
  try { fs.rmSync(tmpRoot, { recursive: true, force: true }); } catch {}
}
