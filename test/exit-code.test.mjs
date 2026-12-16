// test/exit-code.test.mjs —— 故障注入与退出码回归测试（交付件，覆盖 CLOSE-03 §2 与状态机回归）
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawnSync } from 'node:child_process';

const testDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(testDir, '..');
const monitorFileUrl = pathToFileURL(path.join(repoRoot, 'runtime', 'agent-monitor.mjs')).href;
const nodeExe = process.execPath;
// Keep the parent Node deadline longer than the nested PowerShell deadline.
const wpfTimeoutMs = 90_000;
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'agentpet-exitcode-'));

console.log('=== Running Exit Code & Failure Cleanup Regression ===\n');

// 辅助函数：在 os.tmpdir() 隔离目录下写入临时注入脚本并验证退出码与输出（不写仓库目录）
function runInjectedScenario({ label, baseFile, targetPattern, replacePattern, expectedStatus, expectStderr, forbidStdout, timeout = 30_000 }) {
  console.log(`>> [SCENARIO] ${label}`);
  const baseSrc = fs.readFileSync(path.join(testDir, baseFile), 'utf8');

  let modifiedSrc = baseSrc;
  if (targetPattern) {
    if (!baseSrc.includes(targetPattern)) {
      throw new Error(`[FAULT INJECTION ERROR] Target pattern not found in ${baseFile}: ${targetPattern}`);
    }
    modifiedSrc = baseSrc.replace(targetPattern, replacePattern);
  }

  // 将相对路径 ../runtime/agent-monitor.mjs 与 testDir 定位重写为绝对路径，支持在 os.tmpdir() 中直接运行
  modifiedSrc = modifiedSrc
    .replace(/(['"])\.\.\/runtime\/agent-monitor\.mjs\1/g, JSON.stringify(monitorFileUrl))
    .replace(
      'const testDir = path.dirname(fileURLToPath(import.meta.url));',
      `const testDir = ${JSON.stringify(testDir)};`
    );

  const tmpScript = path.join(tmpDir, `inject-test-${Date.now()}-${Math.random().toString(36).slice(2)}.mjs`);
  fs.writeFileSync(tmpScript, modifiedSrc, 'utf8');

  let res = null;
  try {
    // 先 node --check 确保注入后的代码语法有效（排除语法错误导致的非零退出）
    const checkRes = spawnSync(nodeExe, ['--check', tmpScript], { encoding: 'utf8', timeout: 5_000 });
    assert.ifError(checkRes.error);
    if (checkRes.status !== 0) {
      throw new Error(`[SYNTAX CHECK FAILED] Injected script syntax is invalid: ${checkRes.stderr}`);
    }

    // 运行故障子进程，在场景时限内捕获输出
    res = spawnSync(nodeExe, [tmpScript], {
      encoding: 'utf8',
      timeout
    });
  } finally {
    try { if (fs.existsSync(tmpScript)) fs.unlinkSync(tmpScript); } catch {}
  }

  console.log(`   Exit Code: ${res.status} (expected: ${expectedStatus})`);
  if (res.stdout) console.log(`   Stdout: ${res.stdout.trim().split('\n')[0]}`);
  if (res.stderr) console.log(`   Stderr: ${res.stderr.trim().split('\n')[0]}`);

  // 严格断言：res.error、信号终止、超时或空退出码均不能算通过
  assert.ifError(res.error);
  assert.strictEqual(res.signal, null, `Scenario '${label}' must not terminate by signal (got ${res.signal})`);
  assert.notStrictEqual(res.status, null, `Scenario '${label}' exit status must not be null`);

  // 断言退出码
  if (expectedStatus === 0) {
    assert.strictEqual(res.status, 0, `Scenario '${label}' should exit with 0`);
  } else {
    assert.strictEqual(res.status, expectedStatus, `Scenario '${label}' should exit with ${expectedStatus} (got ${res.status})`);
  }

  // 断言 stderr
  if (expectStderr) {
    assert.ok(res.stderr && res.stderr.includes(expectStderr), `Scenario '${label}' stderr must contain '${expectStderr}'`);
  }

  // 断言禁止 stdout 出现成功字样
  if (forbidStdout) {
    assert.ok(!res.stdout.includes(forbidStdout), `Scenario '${label}' stdout must NOT contain '${forbidStdout}'`);
  }

  console.log(`   [PASS] ${label}\n`);
}

try {
  for (const failure of ["throw Error('import-failure')", "Promise.reject(Error('import-failure'))"]) {
    const child = spawnSync(nodeExe, ['--input-type=module', '-e',
      'import ' + JSON.stringify(monitorFileUrl) + '; ' + failure], { encoding: 'utf8', timeout: 10000 });
    assert.equal(child.status, 1, child.stderr);
    assert.match(child.stderr, /import-failure/);
  }
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'pet-exit-'));
  const runtime = path.join(scratch, 'runtime');
  try {
    fs.mkdirSync(runtime);
    for (const file of ['claude-session.mjs', 'claude-quota.mjs']) {
      fs.copyFileSync(path.join(repoRoot, 'runtime', file), path.join(runtime, file));
    }
    const entry = path.join(runtime, 'agent-monitor.mjs');
    const source = fs.readFileSync(path.join(repoRoot, 'runtime', 'agent-monitor.mjs'), 'utf8');
    assert.ok(source.includes('  monitor.start();'));
    const pidFile = path.join(runtime, 'monitor.pid');
    const keep = { foreign: JSON.stringify({ pid: process.pid }), foreignPlain: String(process.pid), malformed: '{bad' };
    for (const mode of ['SIGINT', 'SIGTERM', 'fatal', 'plain', 'bom', ...Object.keys(keep)]) {
      // Use the daemon's own handlers on Windows without starting real agent scans.
      const probe = "if (JSON.parse(fs.readFileSync(monPidPath)).pid !== process.pid) throw Error('missing pid');\n" +
        "for (const sig of ['SIGTERM','SIGINT']) if (process.listenerCount(sig) !== 1) throw Error('duplicate handler');\n" +
        (mode === 'plain' ? "fs.writeFileSync(monPidPath, String(process.pid));" : '') +
        (mode === 'bom' ? "fs.writeFileSync(monPidPath, '\\uFEFF' + JSON.stringify({pid:process.pid}));" : '') +
        (keep[mode] ? "fs.writeFileSync(monPidPath, " + JSON.stringify(keep[mode]) + ");" : '') +
        (mode === 'fatal' ? "throw Error('daemon-failure')" : "process.emit('" + (mode === 'SIGINT' ? 'SIGINT' : 'SIGTERM') + "')");
      fs.writeFileSync(entry, source.replace('  monitor.start();', () => probe));
      const child = spawnSync(nodeExe, [entry, '--parent-pid', String(process.pid)], { encoding: 'utf8', timeout: 10000 });
      assert.equal(child.status, mode === 'fatal' ? 1 : 0, child.stderr);
      if (mode === 'fatal') assert.match(child.stderr, /daemon-failure/);
      if (keep[mode]) {
        assert.equal(fs.readFileSync(pidFile, 'utf8'), keep[mode], mode);
        fs.unlinkSync(pidFile);
      } else assert.ok(!fs.existsSync(pidFile), mode);
    }
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
  console.log('[PASS] Import errors, daemon signals, fatal exit and PID ownership');

  // 场景 1: 两个测试原样运行 → exit 0, 有成功输出
  runInjectedScenario({
    label: '1. balance-stale.test.mjs 原样运行',
    baseFile: 'balance-stale.test.mjs',
    expectedStatus: 0,
    forbidStdout: 'FAILURE'
  });

  runInjectedScenario({
    label: '1. port-cache.test.mjs 原样运行',
    baseFile: 'port-cache.test.mjs',
    expectedStatus: 0,
    forbidStdout: 'FAILURE'
  });

  // 场景 2: 端口第一组断言失败（第二组未创建）
  runInjectedScenario({
    label: '2. 端口第一组断言失败（第二组未创建）',
    baseFile: 'port-cache.test.mjs',
    targetPattern: "assert.notStrictEqual(urlInvalid, `http://127.0.0.1:${portInvalid}`",
    replacePattern: "assert.strictEqual(urlInvalid, `http://127.0.0.1:${portInvalid}`",
    expectedStatus: 1,
    expectStderr: '[port-cache.test.mjs FAILURE]',
    forbidStdout: 'All assertions passed'
  });

  // 场景 3: 端口第二组断言失败
  runInjectedScenario({
    label: '3. 端口第二组断言失败',
    baseFile: 'port-cache.test.mjs',
    targetPattern: "assert.strictEqual(urlValid, `http://127.0.0.1:${portValid}`",
    replacePattern: "assert.notStrictEqual(urlValid, `http://127.0.0.1:${portValid}`",
    expectedStatus: 1,
    expectStderr: '[port-cache.test.mjs FAILURE]',
    forbidStdout: 'All assertions passed'
  });

  // 场景 4: 余额断言失败
  runInjectedScenario({
    label: '4. 余额断言失败',
    baseFile: 'balance-stale.test.mjs',
    targetPattern: "assert.equal(m.cachedBalanceData.status, 'stale'",
    replacePattern: "assert.equal(m.cachedBalanceData.status, 'INVALID_STATUS'",
    expectedStatus: 1,
    expectStderr: '[balance-stale.test.mjs FAILURE]',
    forbidStdout: 'All assertions passed'
  });

  // 场景 5: 动态 import 之前抛错对照组
  runInjectedScenario({
    label: '5. 动态 import 之前抛错对照组',
    baseFile: 'balance-stale.test.mjs',
    targetPattern: "const { AgentMonitor } = await import",
    replacePattern: "throw new Error('PRE_IMPORT_CONTROL_ERROR'); const { AgentMonitor } = await import",
    expectedStatus: 1,
    expectStderr: 'PRE_IMPORT_CONTROL_ERROR',
    forbidStdout: 'All assertions passed'
  });

  // 场景 6: state-machine.test.mjs 原样运行与断言失败非零退出
  runInjectedScenario({
    label: '6a. state-machine.test.mjs 原样运行',
    timeout: 150_000,
    baseFile: 'state-machine.test.mjs',
    expectedStatus: 0,
    forbidStdout: 'FAILURE'
  });

  runInjectedScenario({
    label: '6b. state-machine.test.mjs 断言失败非零退出',
    baseFile: 'state-machine.test.mjs',
    targetPattern: "assert.strictEqual(dbCached0?.state, 'result');",
    replacePattern: "assert.strictEqual(dbCached0?.state, 'INTENTIONAL_FAIL');",
    expectedStatus: 1,
    expectStderr: '[state-machine.test.mjs FAILURE]',
    forbidStdout: 'All assertions passed'
  });

  // 场景 7: async-question.test.mjs 原样运行与断言失败非零退出
  runInjectedScenario({
    label: '7a. async-question.test.mjs 原样运行',
    baseFile: 'async-question.test.mjs',
    expectedStatus: 0,
    forbidStdout: 'FAILURE'
  });

  runInjectedScenario({
    label: '7b. async-question.test.mjs 断言失败非零退出',
    baseFile: 'async-question.test.mjs',
    targetPattern: "assert.equal(monitor.checkCodex(t0)?.state, 'waiting', 'accepted async prompt must outrank later work');",
    replacePattern: "assert.equal(monitor.checkCodex(t0)?.state, 'INTENTIONAL_FAIL', 'accepted async prompt must outrank later work');",
    expectedStatus: 1,
    expectStderr: '[async-question.test.mjs FAILURE]',
    forbidStdout: 'PASS: question and permission prompts'
  });

  {
    console.log('--- Scenario 8a: ui-layout-detail.test.mjs 正常通过零退出 ---');
    const cleanRes = spawnSync(process.execPath, [path.join(testDir, 'ui-layout-detail.test.mjs')], {
      encoding: 'utf8',
      timeout: wpfTimeoutMs
    });
    assert.ifError(cleanRes.error);
    assert.equal(cleanRes.status, 0, `expected status 0, got ${cleanRes.status}: ${cleanRes.stderr}`);
    assert.ok((cleanRes.stdout || '').includes('PASS: ui-layout-detail'), 'missing PASS line in 8a stdout');
    console.log('   [PASS] 8a. ui-layout-detail.test.mjs 原样运行');
  }

  runInjectedScenario({
    label: '8b. ui-layout-detail.test.mjs 断言失败非零退出',
    baseFile: 'ui-layout-detail.test.mjs',
    timeout: wpfTimeoutMs,
    targetPattern: "assert.equal(data.detailOnBadgeHover.visible, false, 'hovering inline WorkSourceBadge must NOT open DetailWindow');",
    replacePattern: "assert.equal(data.detailOnBadgeHover.visible, true, 'hovering inline WorkSourceBadge must NOT open DetailWindow');",
    expectedStatus: 1,
    expectStderr: '[ui-layout-detail.test.mjs FAILURE] AssertionError [ERR_ASSERTION]: hovering inline WorkSourceBadge must NOT open DetailWindow',
    forbidStdout: 'PASS: ui-layout-detail'
  });

  console.log('=== ALL EXIT-CODE REGRESSION SCENARIOS VERIFIED SUCCESSFULLY ===');
} catch (e) {
  console.error('[exit-code.test.mjs FAILURE]', (e && e.stack) || e);
  process.exitCode = 1;
} finally {
  try {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  } catch (e) {
    console.error('cleanup failed:', e && e.message);
    process.exitCode = 1;
  }
}
