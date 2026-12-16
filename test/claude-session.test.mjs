// test/claude-session.test.mjs —— Claude Code 会话工作状态、等待确认与任务完成监控测试
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ClaudeSessionMonitor, parseClaudeSessionJsonl } from '../runtime/claude-session.mjs';

const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'agentpet-claude-sess-'));
process.argv.push('--log-file', path.join(tempRoot, 'monitor.log'));

try {
  const { isStateFresh } = await import('../runtime/agent-monitor.mjs');
  const baseNow = 1_796_640_000_000;
  const iso = (offsetMs) => new Date(baseNow + offsetMs).toISOString();

  // 1. Missing projects dir returns null with zero errors
  const emptyMon = new ClaudeSessionMonitor({ projectsDir: path.join(tempRoot, 'missing') });
  assert.equal(emptyMon.check(baseNow), null);

  // 2. Full turn lifecycle: user -> thinking -> Bash working -> AskUserQuestion waiting -> answered -> ExitPlanMode approval -> end_turn success
  const lines = [
    JSON.stringify({ type: 'user', uuid: 'u1', timestamp: iso(-10_000), message: { role: 'user', content: '帮我修一下登录逻辑' } }),
  ];
  let st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.source, 'Claude Code');
  assert.equal(st.state, 'thinking');

  lines.push(JSON.stringify({
    type: 'assistant', uuid: 'a1', timestamp: iso(-8_000),
    message: {
      role: 'assistant', stop_reason: 'tool_use',
      content: [{ type: 'tool_use', id: 'tu1', name: 'Bash', input: { command: 'npm test' } }]
    }
  }));
  st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.state, 'working');
  assert.ok(st.task.includes('npm test'));

  lines.push(JSON.stringify({
    type: 'user', uuid: 'u2', timestamp: iso(-7_000),
    message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'tu1', content: 'ok' }] }
  }));
  lines.push(JSON.stringify({
    type: 'assistant', uuid: 'a2', timestamp: iso(-6_000),
    message: {
      role: 'assistant', stop_reason: 'tool_use',
      content: [{ type: 'tool_use', id: 'tu2', name: 'AskUserQuestion', input: { questions: [{ question: '要走方案A还是方案B？' }] } }]
    }
  }));
  st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.state, 'waiting');
  assert.ok(st.task.includes('方案A'));

  // Answer AskUserQuestion -> waiting clears
  lines.push(JSON.stringify({
    type: 'user', uuid: 'u3', timestamp: iso(-5_000),
    message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'tu2', content: '方案B' }] }
  }));
  st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.state, 'thinking');

  // ExitPlanMode -> approval
  lines.push(JSON.stringify({
    type: 'assistant', uuid: 'a3', timestamp: iso(-4_000),
    message: {
      role: 'assistant', stop_reason: 'tool_use',
      content: [{ type: 'tool_use', id: 'tu3', name: 'ExitPlanMode', input: { plan: '升级菜单结构' } }]
    }
  }));
  st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.state, 'approval');

  // Approve plan & complete turn -> success with strictTurnEnd completion
  lines.push(JSON.stringify({
    type: 'user', uuid: 'u4', timestamp: iso(-3_000),
    message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'tu3', content: 'approved' }] }
  }));
  lines.push(JSON.stringify({
    type: 'assistant', uuid: 'a4', timestamp: iso(-2_000),
    message: {
      role: 'assistant', stop_reason: 'end_turn',
      content: [{ type: 'text', text: '已经全部修改并测试通过。' }]
    }
  }));
  st = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow });
  assert.equal(st.state, 'success');
  assert.equal(st.completion.source, 'Claude Code');
  assert.equal(st.completion.strictTurnEnd, true);
  assert.equal(st.completion.outcome, 'completed');
  const duplicate = JSON.stringify({type:'user',timestamp:iso(-1000),message:{content:[{type:'tool_result',tool_use_id:'tu3',content:'approved'}]}});
  const duplicateResultState = parseClaudeSessionJsonl([...lines,duplicate],{rawId:'sess-1.jsonl',now:baseNow});
  assert.equal(duplicateResultState.state,'success');
  assert.equal(duplicateResultState.completion.eventId,st.completion.eventId);

  // After TERMINAL_HOLD_MS (8s), completed session expires cleanly
  const expired = parseClaudeSessionJsonl(lines, { rawId: 'sess-1.jsonl', now: baseNow + 12_000 });
  assert.equal(expired, null);

  // 3. Disk discovery across project subdirectories + multi-session priority (approval outranks working)
  const projA = path.join(tempRoot, 'projects', '-d-demo-a');
  const projB = path.join(tempRoot, 'projects', '-d-demo-b');
  fs.mkdirSync(projA, { recursive: true });
  fs.mkdirSync(projB, { recursive: true });

  const workFile = path.join(projA, 'work-sess.jsonl');
  fs.writeFileSync(workFile, [
    JSON.stringify({ type: 'user', uuid: 'w1', timestamp: iso(-3_000), message: { role: 'user', content: 'run' } }),
    JSON.stringify({ type: 'assistant', uuid: 'wa1', timestamp: iso(-1_000), message: { role: 'assistant', stop_reason: 'tool_use', content: [{ type: 'tool_use', id: 'w-tu', name: 'Edit', input: { file_path: 'src/app.ts' } }] } })
  ].join('\n'), 'utf8');

  const appFile = path.join(projB, 'approval-sess.jsonl');
  fs.writeFileSync(appFile, [
    JSON.stringify({ type: 'user', uuid: 'p1', timestamp: iso(-4_000), message: { role: 'user', content: 'plan' } }),
    JSON.stringify({ type: 'assistant', uuid: 'pa1', timestamp: iso(-2_000), message: { role: 'assistant', stop_reason: 'tool_use', content: [{ type: 'tool_use', id: 'p-tu', name: 'ExitPlanMode', input: {} }] } })
  ].join('\n'), 'utf8');

  // Set file mtimes near baseNow
  const mtimeSec = baseNow / 1000;
  fs.utimesSync(workFile, mtimeSec, mtimeSec);
  fs.utimesSync(appFile, mtimeSec, mtimeSec);

  const diskMon = new ClaudeSessionMonitor({ projectsDir: path.join(tempRoot, 'projects') });
  const agg = diskMon.check(baseNow);
  assert.ok(agg, 'must discover Claude Code sessions from projects dir');
  assert.equal(agg.source, 'Claude Code');
  assert.equal(agg.state, 'approval', 'approval session must outrank working session');
  assert.equal(agg.sessionCount, 2);

  const tool = (name, id, input = {}) => ({ type: 'tool_use', name, id, input });
  const result = (id, isError = false) => ({ type: 'tool_result', tool_use_id: id, is_error: isError });
  const event = (type, offset, content) => JSON.stringify({
    type,
    timestamp: iso(offset),
    message: { content, ...(type === 'assistant' ? { stop_reason: 'tool_use' } : {}) }
  });
  const replay = (...events) => parseClaudeSessionJsonl(events, { rawId: 'concurrent.jsonl', now: baseNow });
  const question = tool('AskUserQuestion', 'question', { question: '如何继续？' });
  const plan = tool('ExitPlanMode', 'plan');
  const read = tool('Read', 'read');

  // A concurrent tool or its result does not answer a question or approve a plan.
  for (const [request, state] of [[question, 'waiting'], [plan, 'approval']]) {
    const requests = event('assistant', -5_000, [request, read]);
    const unrelatedResult = event('user', -3_000, [result(read.id)]);
    assert.equal(replay(requests)?.state, state, 'ordinary tool must not hide a concurrent request');
    assert.equal(replay(requests, unrelatedResult)?.state, state, 'ordinary result must not clear a pending request');
    assert.equal(replay(requests, unrelatedResult)?.at, baseNow - 5_000, 'ordinary result must not extend request lifetime');
    const errorResult = event('user', -2_000, [result(request.id, true)]);
    const afterError = replay(requests, unrelatedResult, errorResult);
    assert.equal(afterError?.state, 'thinking', 'failed request must clear waiting');
    assert.equal(afterError?.completion, undefined, 'failed request is not task completion');
  }

  const first = event('assistant', -5000, [question]);
  const repeat = event('assistant', -1000, [{ ...question, id: 'repeat' }]);
  assert.ok(replay(first).questionId);
  assert.equal(replay(first).questionId, replay(first).questionId);
  assert.notEqual(replay(first).questionId, replay(first, event('user', -2000, [result(question.id)]), repeat).questionId);
  const olderQuestion = event('assistant', -301_000, [question]);
  const progress = event('progress', -1_000);
  assert.equal(replay(olderQuestion, progress), null, 'fresh progress must not revive an expired request');
  assert.equal(replay(olderQuestion, event('assistant', -2_000, [read]))?.state, 'working', 'expired request must release new work');

  const latestQuestion = tool('AskUserQuestion', 'new-question', { question: '新的问题' });
  const followup = replay(event('assistant', -10_000, [question]), event('assistant', -2_000, [latestQuestion, read]));
  assert.equal(followup?.taskDetail, '新的问题', 'newer live question must be visible');
  assert.equal(followup?.at, baseNow - 2_000);

  const futureQuestion = event('assistant', 86_400_000, [question]);
  assert.equal(replay(futureQuestion), null, 'future request must be ignored');
  assert.equal(isStateFresh({ source: 'Claude Code', state: 'waiting', at: baseNow + 86_400_000 }, baseNow), false,
    'the shared status aggregator must reject a future Claude state');
  const futureSession = path.join(projB, 'future-session.jsonl');
  fs.writeFileSync(futureSession, futureQuestion, 'utf8');
  fs.utimesSync(futureSession, mtimeSec, mtimeSec);
  const withFuture = diskMon.check(baseNow + 3_000);
  assert.equal(withFuture?.rawId, 'approval-sess.jsonl');
  assert.equal(withFuture?.sessionCount, 2, 'future request must not enter the concurrent session set');

  const cacheRoot = path.join(tempRoot, 'cache-projects');
  const cacheProject = path.join(cacheRoot, 'sample');
  fs.mkdirSync(cacheProject, { recursive: true });
  const cacheFile = path.join(cacheProject, 'session.jsonl');
  const writeSession = (file, records, mtime = baseNow) => {
    fs.writeFileSync(file, records.join('\n'), 'utf8');
    fs.utimesSync(file, mtime / 1000, mtime / 1000);
  };

  // Reuse unchanged parses until a time boundary requires reevaluating the same log.
  const cacheMon = new ClaudeSessionMonitor({ projectsDir: cacheRoot, stallMs: 3_000 });
  writeSession(cacheFile, [event('assistant', 0, [read])]);
  assert.equal(cacheMon.check(baseNow)?.state, 'working');
  const firstParse = cacheMon.fileCache.get(cacheFile).parsed;
  const warm = cacheMon.check(baseNow + 2_999);
  assert.equal(cacheMon.fileCache.get(cacheFile).parsed, firstParse, 'warm check reuses the parsed snapshot');
  warm.sessions[0].state = 'idle';
  assert.equal(cacheMon.check(baseNow + 2_999).sessions[0].state, 'working', 'callers cannot change the cached snapshot');
  assert.equal(cacheMon.check(baseNow + 3_000)?.state, 'stalled');
  assert.equal(cacheMon.check(baseNow + 180_001), null, 'unchanged work expires on schedule');
  assert.equal(cacheMon.check(baseNow)?.state, 'working', 'backward clock jump invalidates the warm snapshot');

  const replacement = path.join(cacheProject, 'replacement.tmp');
  writeSession(replacement, [event('assistant', 0, [tool('Bash', read.id)])]);
  assert.equal(fs.statSync(replacement).size, fs.statSync(cacheFile).size);
  fs.renameSync(replacement, cacheFile);
  assert.equal(cacheMon.check(baseNow + 1)?.task, '正在执行终端命令', 'same-size, same-mtime replacement invalidates a cached parse');

  writeSession(cacheFile, [
    event('assistant', -299_000, [question]), event('assistant', -1_000, [read])
  ]);
  assert.equal(cacheMon.check(baseNow)?.state, 'waiting');
  assert.equal(cacheMon.check(baseNow + 999)?.state, 'waiting');
  assert.equal(cacheMon.check(baseNow + 1_000)?.state, 'working', 'an expired prompt releases other work without a file change');

  writeSession(cacheFile, [JSON.stringify({
    type: 'assistant', timestamp: iso(0), message: { content: 'done', stop_reason: 'end_turn' }
  })]);
  assert.equal(cacheMon.check(baseNow)?.state, 'success');
  assert.equal(cacheMon.check(baseNow + 8_000)?.state, 'success');
  assert.equal(cacheMon.check(baseNow + 8_001), null, 'unchanged terminal state expires on schedule');

  writeSession(cacheFile, [event('assistant', 4_000, [question])]);
  assert.equal(cacheMon.check(baseNow), null, 'future event does not qualify on first scan');
  assert.equal(cacheMon.check(baseNow + 1_999), null);
  assert.equal(cacheMon.check(baseNow + 2_000)?.at, baseNow + 2_000, 'future event becomes eligible at the tolerance boundary');
  assert.equal(cacheMon.check(baseNow + 2_500)?.at, baseNow + 2_500, 'clamp uses the current clock until the event time');
  assert.equal(cacheMon.check(baseNow + 4_001)?.at, baseNow + 4_000);

  const emptyRoot = path.join(tempRoot, 'empty-cache');
  const idle = new ClaudeSessionMonitor({ projectsDir: emptyRoot });
  assert.equal(idle.check(baseNow), null);
  fs.mkdirSync(path.join(emptyRoot, 'p'), { recursive: true });
  writeSession(path.join(emptyRoot, 'p', 'new.jsonl'), [event('assistant', 0, [question])]);
  assert.equal(idle.check(baseNow + 2999), null);
  assert.equal(idle.lastDirScanAt, baseNow);
  assert.equal(idle.check(baseNow + 3000)?.state, 'waiting');

  const crowded = path.join(path.dirname(cacheRoot), 'crowded');
  fs.mkdirSync(path.join(crowded, 'p'), { recursive: true });
  for (let i = 0; i < 15; i++) {
    writeSession(path.join(crowded, 'p', i + '.jsonl'), [event('assistant', 0, [read])], baseNow);
  }
  const busy = new ClaudeSessionMonitor({ projectsDir: crowded });
  busy.check(baseNow + 4000);
  assert.equal(busy.overflowChecks.size, 7);
  for (const meta of busy.overflowChecks.values()) assert.equal(meta.recheckAt, Infinity);
  const boundedMon = new ClaudeSessionMonitor({ projectsDir: cacheRoot });
  for (let i = 0; i < 7; i++) {
    writeSession(path.join(cacheProject, `newer-${i}.jsonl`), [event('assistant', 0, [read])], baseNow + i + 1_000);
  }
  boundedMon.check(baseNow + 4_000);
  assert.equal(boundedMon.fileCache.size, 8);
  assert.ok(boundedMon.fileCache.has(cacheFile));
  writeSession(path.join(cacheProject, 'latest.jsonl'), [event('assistant', 0, [read])], baseNow + 2_000);
  boundedMon.check(baseNow + 8_000);
  assert.equal(boundedMon.check(baseNow + 8000)?.state, 'waiting', 'keep the ninth pending question');
  writeSession(cacheFile, [event('assistant', 0, [{ ...question, padding:'x'.repeat(140000) }]), ...Array(500).fill(JSON.stringify({type:'progress',padding:'m'.repeat(220)})), '{}'], baseNow);
  const cold = new ClaudeSessionMonitor({ projectsDir: cacheRoot });
  assert.equal(cold.check(baseNow + 8000)?.state, 'waiting', 'discover older prompts at startup');
  const shortRead = new ClaudeSessionMonitor({ projectsDir: cacheRoot });
  const originalRead = fs.readSync;
  try {
    fs.readSync = (...args) => originalRead(...args) - 1;
    shortRead.check(baseNow + 8000);
  } finally { fs.readSync = originalRead; }
  assert.equal(shortRead.check(baseNow + 11000)?.state, 'waiting', 'retry on unchanged fingerprint after short read');
  writeSession(cacheFile, [event('assistant', 0, [plan])]);
  assert.equal(boundedMon.check(baseNow + 8100)?.state, 'approval');
  writeSession(cacheFile, [event('assistant', 0, [plan]), event('user', 8200, [result(plan.id)])]);
  assert.equal(boundedMon.check(baseNow + 8300)?.state, 'working');
  writeSession(path.join(cacheProject, 'future.jsonl'), [event('assistant', 0, [plan])], baseNow + 86400000);
  assert.equal(cold.check(baseNow + 11100)?.state, 'working');
  assert.equal(boundedMon.fileCache.size, 8, 'cache is bounded by current candidates');
  assert.ok(!boundedMon.fileCache.has(cacheFile), 'fallen out candidate is evicted');
  fs.renameSync(cacheProject, path.join(tempRoot, 'moved-project'));
  assert.equal(boundedMon.check(baseNow + 12_000), null);
  assert.equal(boundedMon.fileCache.size, 0, 'empty scan clears candidate caches');
  fs.renameSync(path.join(tempRoot, 'moved-project'), cacheProject);
  boundedMon.check(baseNow + 16_000);
  assert.equal(boundedMon.fileCache.size, 8);
  fs.renameSync(cacheRoot, path.join(tempRoot, 'moved-cache-projects'));
  assert.equal(boundedMon.check(baseNow + 20_000), null);
  assert.equal(boundedMon.fileCache.size, 0, 'missing projects directory clears candidate caches');

  console.log('PASS: claude-session.test.mjs (lifecycle, priority, cache reuse, invalidation & bounds verified)');
} catch (error) {
  console.error('[claude-session.test.mjs FAILURE]', error);
  process.exitCode = 1;
} finally {
  fs.rmSync(tempRoot, { recursive: true, force: true });
}
