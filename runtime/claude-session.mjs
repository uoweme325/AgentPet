import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const ACTIVE_MAX_AGE_MS = 180_000;
const WAITING_MAX_AGE_MS = 300_000;
const FUTURE_TOLERANCE_MS = 2_000;
const TERMINAL_HOLD_MS = 8_000;
const CANDIDATE_LOOKBACK_MS = 15 * 60_000;
const DIR_RESCAN_MS = 3_000;
const TAIL_BYTES = 128 * 1024;
const TASK_TEXT_MAX = 40;
const DETAIL_MAX_CHARS = 700;

const STATE_PRIORITY = {
  approval: 60,
  waiting: 50,
  working: 40,
  thinking: 35,
  stalled: 25,
  success: 20
};

export function redactDetailSecrets(text) {
  if (!text) return '';
  let s = String(text);
  // 1. Bearer tokens (case-insensitive, supports quotes & bare tokens)
  s = s.replace(/(\bBearer[ \t]+)(?:(["'])(?:(?!\2)[^\r\n]){6,}\2|[^\s"'`]{6,})/gi, (_, prefix, quote) => {
    return quote ? `${prefix}${quote}[REDACTED]${quote}` : `${prefix}[REDACTED]`;
  });
  // 2. Major API key & VCS token prefixes
  s = s.replace(/\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{8,}\b/gi, 'sk-[REDACTED]');
  s = s.replace(/\b(?:gh[pousr]_|github_pat_|glpat-)[A-Za-z0-9_-]{8,}\b/gi, '[REDACTED_TOKEN]');
  // 3. URL basic auth user:pass@
  s = s.replace(/(https?:\/\/)([^:\s/@]+):([^@\s/@]+)@/gi, '$1[REDACTED]@');
  // 4. Named credential assignments (= or :) with optional quotes
  s = s.replace(
    /(["']?\b(?:DEEPSEEK_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|API[-_]?KEY|ACCESS[-_]?TOKEN|AUTH[-_]TOKEN|REFRESH[-_]TOKEN|SECRET[-_]KEY|CLIENT[-_]SECRET|PASSWORD|SECRET|TOKEN)\b["']?\s*[:=]\s*)(?:(["'])(?:(?!\2)[^\r\n])+\2|[^\s,;'"`}\]]+)/gi,
    (_, prefix, quote) => quote ? `${prefix}${quote}[REDACTED]${quote}` : `${prefix}[REDACTED]`
  );
  // 5. CLI credential flags (--api-key xyz, --token=xyz, --password 'abc', etc.)
  s = s.replace(
    /(--(?:api[-_]?key|access[-_]?token|auth[-_]?token|refresh[-_]?token|secret[-_]?key|client[-_]?secret|password|token)\b(?:[ \t]+|[ \t]*=[ \t]*))(?:(["'])(?:(?!\2)[^\r\n])+\2|[^\s,;'"`}\]]+)/gi,
    (_, prefix, quote) => quote ? `${prefix}${quote}[REDACTED]${quote}` : `${prefix}[REDACTED]`
  );
  return s;
}

function truncate(str, max = TASK_TEXT_MAX) {
  if (typeof str !== 'string') return '';
  const clean = redactDetailSecrets(str).replace(/\s+/g, ' ').trim();
  if (!clean) return '';
  const chars = Array.from(clean);
  return chars.length > max ? chars.slice(0, max - 1).join('') + '…' : clean;
}

function parseTimestampMs(ts) {
  if (typeof ts === 'number' && Number.isFinite(ts) && ts > 0) {
    return ts < 1e12 ? Math.round(ts * 1000) : Math.round(ts);
  }
  if (typeof ts === 'string' && ts.trim()) {
    const parsed = Date.parse(ts);
    if (Number.isFinite(parsed)) return parsed;
  }
  return 0;
}

function summarizeClaudeTool(name, input) {
  const n = String(name || '').trim();
  const baseFile = (p) => {
    if (typeof p !== 'string' || !p.trim()) return '';
    return path.basename(p.trim());
  };
  switch (n) {
    case 'AskUserQuestion': {
      const q = input?.questions?.[0]?.question || input?.question || '';
      return {
        state: 'waiting',
        task: truncate(q ? `等待回答：${q}` : '需要主人回答问题'),
        detail: q ? truncate(q, DETAIL_MAX_CHARS) : null
      };
    }
    case 'ExitPlanMode':
      return {
        state: 'approval',
        task: '等待主人确认执行计划',
        detail: input?.plan ? truncate(String(input.plan), DETAIL_MAX_CHARS) : null
      };
    case 'Bash': {
      const cmd = typeof input?.command === 'string' ? input.command.trim() : '';
      return {
        state: 'working',
        task: truncate(cmd ? `执行命令：${cmd}` : '正在执行终端命令'),
        detail: cmd ? truncate(cmd, DETAIL_MAX_CHARS) : null
      };
    }
    case 'Edit':
    case 'MultiEdit':
    case 'Write':
    case 'NotebookEdit': {
      const fn = baseFile(input?.file_path || input?.path || input?.notebook_path);
      return {
        state: 'working',
        task: truncate(fn ? `正在编辑 ${fn}` : '正在修改代码文件'),
        detail: fn || null
      };
    }
    case 'Read': {
      const fn = baseFile(input?.file_path || input?.path);
      return {
        state: 'working',
        task: truncate(fn ? `正在阅读 ${fn}` : '正在读取项目文件'),
        detail: fn || null
      };
    }
    case 'Grep':
    case 'Glob': {
      const pat = typeof input?.pattern === 'string' ? input.pattern.trim() : '';
      return {
        state: 'working',
        task: truncate(pat ? `正在检索 ${pat}` : '正在检索代码库'),
        detail: pat || null
      };
    }
    case 'WebSearch':
    case 'WebFetch': {
      const q = typeof input?.query === 'string' ? input.query : (typeof input?.url === 'string' ? input.url : '');
      return {
        state: 'working',
        task: truncate(q ? `联网查询：${q}` : '正在联网检索资料'),
        detail: q ? truncate(q, DETAIL_MAX_CHARS) : null
      };
    }
    default:
      return {
        state: 'working',
        task: truncate(n ? `正在调用 ${n}` : '正在执行任务'),
        detail: null
      };
  }
}

export function resolveClaudeProjectsDir(options = {}) {
  if (typeof options.projectsDir === 'string' && options.projectsDir.trim()) {
    return options.projectsDir.trim();
  }
  const cfgDir = (typeof options.configDir === 'string' && options.configDir.trim())
    ? options.configDir.trim()
    : (process.env.CLAUDE_CONFIG_DIR && process.env.CLAUDE_CONFIG_DIR.trim()
      ? process.env.CLAUDE_CONFIG_DIR.trim()
      : path.join(options.homeDir || os.homedir(), '.claude'));
  return path.join(cfgDir, 'projects');
}

function readTailLines(filePath, size, promptsOnly, limit = TAIL_BYTES) {
  const start = Math.max(0, size - Math.min(limit + 1, 2097152));
  const len = size - start;
  if (len <= 0) return [];
  const fd = fs.openSync(filePath, 'r');
  try {
    const buf = Buffer.alloc(len);
    const bytesRead = fs.readSync(fd, buf, 0, len, start);
    if (bytesRead !== len) throw new Error('Incomplete session read');
    let text = buf.subarray(0, bytesRead).toString('utf8').replace(/^\uFEFF/, '');
    if (start > 0 && limit < 2097152) {
      const firstNl = text.indexOf('\n');
      const complete = firstNl < 0 ? '' : text.slice(firstNl + 1);
      if (!complete.split('\n').some(line => {
        try { return /^(user|assistant)$/.test(JSON.parse(line).type); } catch { return false; }
      })) return readTailLines(filePath, size, promptsOnly, 2097152);
    }
    // Check for a prompt only after recovering a split tool name.
    if (promptsOnly && !/AskUserQuestion|ExitPlanMode|\\u/.test(text)) return [];
    const lines = text.split(/\r?\n/);

    if (start > 0 && lines.length > 0) {
      lines.shift(); // Drop potentially truncated leading partial line
    }
    return lines.filter(l => l.trim().length > 0);
  } finally {
    fs.closeSync(fd);
  }
}

function selectPendingTool(pendingTools, now) {
  let best = null;
  for (const tool of pendingTools.values()) {
    if (tool.state !== 'working' && now - tool.at >= WAITING_MAX_AGE_MS) continue;
    const priority = STATE_PRIORITY[tool.state];
    const bestPriority = best ? STATE_PRIORITY[best.state] : 0;
    if (priority > bestPriority || (priority === bestPriority && tool.at >= best.at)) best = tool;
  }
  return best;
}

export function parseClaudeSessionJsonl(lines, {
  rawId, now = Date.now(), stallMs = 45_000, stallEnabled = true, recheckAt
} = {}) {
  if (!Array.isArray(lines) || lines.length === 0) return null;

  let turnSeq = 0;
  let turnId = '';
  let turnStartedAtMs = 0;
  let latestAt = 0;
  let lastState = null;
  let lastTask = '';
  let lastDetail = null;
  let lastStopReason = null;
  let latestCompletion = null;
  const pendingTools = new Map();
  const answered = new Set(), owners = new Map();
  let questionId;

  const setState = (state, task, detail, at, toolId) => {
    questionId = toolId && (state === 'waiting' || state === 'approval') ? rawId + ':' + toolId : undefined;
    lastState = state;
    lastTask = task;
    lastDetail = detail;
    latestAt = at;
  };

  for (const line of lines) {
    let entry;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    if (!entry || typeof entry !== 'object') continue;
    if (entry.isSidechain) continue;

    const type = String(entry.type || '').toLowerCase();
    if (type !== 'user' && type !== 'assistant') continue;
    if (type === 'user' && entry.isMeta) continue;
    const timestamp = parseTimestampMs(entry.timestamp);
    if (timestamp <= 0) continue;
    if (timestamp > now + FUTURE_TOLERANCE_MS) {
      recheckAt?.(timestamp - FUTURE_TOLERANCE_MS);
      continue;
    }
    // A tolerated future event uses the current clock until it reaches its actual timestamp.
    if (timestamp > now) recheckAt?.(now);
    const at = Math.min(timestamp, now);
    const content = entry.message?.content;
    const parent = owners.get(entry.parentUuid);
    if (at < turnStartedAtMs || (parent && parent !== turnId && (type === 'assistant' || (Array.isArray(content) && content.some(b => b?.type === 'tool_result'))))) continue;

    if (type === 'user') {
      let hasToolResult = false;
      let hasUserText = false;

      if (Array.isArray(content)) {
        for (const blk of content) {
          if (!blk || typeof blk !== 'object') continue;
          if (blk.type === 'tool_result') {
          if (blk.tool_use_id && answered.has(blk.tool_use_id)) continue;
            hasToolResult = true;
          if (blk.tool_use_id) { answered.add(blk.tool_use_id); pendingTools.delete(blk.tool_use_id); }
          } else if (blk.type === 'text' && typeof blk.text === 'string' && blk.text.trim()) {
            hasUserText = true;
          }
        }
      } else if (typeof content === 'string' && content.trim()) {
        hasUserText = true;
      }

      if (hasToolResult) {
        const remaining = selectPendingTool(pendingTools, now);
        if (!remaining) {
          setState('thinking', '正在消化工具输出…', null, at);
        } else {
          setState(remaining.state, remaining.task, remaining.detail, remaining.state === 'working' ? at : remaining.at, remaining.id);
        }
      } else if (hasUserText) {
        turnSeq++;
        turnId = String(entry.uuid || `t${turnSeq}`);
        turnStartedAtMs = at;
        pendingTools.clear();
        latestCompletion = null;
        lastStopReason = null;
        setState('thinking', '正在理解需求并构思方案…', null, at);
      }
      if (entry.uuid) owners.set(entry.uuid, turnId);
      continue;
    }

    if (type === 'assistant') {
      const stopReason = entry.message?.stop_reason ?? null;
      lastStopReason = stopReason;
      if (!turnId) {
        turnSeq++;
        turnId = String(entry.uuid || `t${turnSeq}`);
        turnStartedAtMs = at;
      }
      if (entry.uuid) owners.set(entry.uuid, turnId);

      let foundThinking = false;
      let foundText = '';

      if (Array.isArray(content)) {
        for (const blk of content) {
          if (!blk || typeof blk !== 'object') continue;
          if (blk.type === 'tool_use') {
            const info = summarizeClaudeTool(blk.name, blk.input);
            const id = blk.id || `${blk.name}:${at}`;
          if (answered.has(id)) continue;
            const startedAt = pendingTools.get(id)?.at ?? at;
            pendingTools.set(id, { ...info, id, at: startedAt });
            if (info.state !== 'working' && startedAt + WAITING_MAX_AGE_MS > now) {
              recheckAt?.(startedAt + WAITING_MAX_AGE_MS);
            }
          } else if (blk.type === 'thinking') {
            foundThinking = true;
          } else if (blk.type === 'text' && typeof blk.text === 'string' && blk.text.trim()) {
            foundText = blk.text.trim();
          }
        }
      } else if (typeof content === 'string' && content.trim()) {
        foundText = content.trim();
      }

      const activeTool = selectPendingTool(pendingTools, now);
      if (stopReason && !['end_turn','tool_use','stop_sequence'].includes(stopReason)) {
        pendingTools.clear();
        latestCompletion = null;
        setState('error', stopReason === 'refusal' ? '请求被拒绝' : '回答未完成', truncate(foundText, DETAIL_MAX_CHARS), at);
        continue;
      }
      if (['end_turn','stop_sequence'].includes(stopReason) && pendingTools.size === 0) {
        setState('success', truncate(foundText || '回答生成完成'), foundText ? truncate(foundText, DETAIL_MAX_CHARS) : null, at);
        const normTurn = `cc-turn:${turnId}`;
        latestCompletion = {
          source: 'Claude Code',
          rawId,
          sessionKey: `Claude Code|${rawId}`,
          turnId: normTurn,
          outcome: 'completed',
          strictTurnEnd: true,
          eventAt: at,
          completedAtMs: at,
          turnStartedAtMs: turnStartedAtMs || at,
          eventId: `Claude Code|${rawId}|${normTurn}|completed`
        };
      } else if (activeTool) {
        latestCompletion = null;
        setState(activeTool.state, activeTool.task, activeTool.detail, activeTool.state === 'working' ? at : activeTool.at, activeTool.id);
      } else if (foundThinking) {
        latestCompletion = null;
        setState('thinking', '正在深度思考与规划…', null, at);
      } else if (foundText && stopReason === null) {
        latestCompletion = null;
        setState('working', truncate(foundText), truncate(foundText, DETAIL_MAX_CHARS), at);
      }
    }
  }

  if (!lastState || latestAt <= 0) return null;
  const age = now - latestAt;

  if (lastState === 'success') {
    if (age > TERMINAL_HOLD_MS) return null;
    recheckAt?.(latestAt + TERMINAL_HOLD_MS + 1, true);
    return {
      source: 'Claude Code',
      rawId,
      sessionId: rawId,
      sessionKey: `Claude Code|${rawId}`,
      state: 'success',
      task: lastTask || '回答生成完成',
      baseTask: lastTask || '回答生成完成',
      taskDetail: lastDetail,
      at: latestAt,
      turnId: latestCompletion?.turnId || `cc-turn:${turnId}`,
      turnStartedAtMs,
      completion: latestCompletion
    };
  }

  if (lastState === 'waiting' || lastState === 'approval') {
    if (age > WAITING_MAX_AGE_MS) return null;
    recheckAt?.(latestAt + WAITING_MAX_AGE_MS + 1);
    return {
      source: 'Claude Code',
      rawId,
      sessionId: rawId,
      sessionKey: `Claude Code|${rawId}`,
      state: lastState,
      questionId,
      task: lastTask,
      baseTask: lastTask,
      taskDetail: lastDetail,
      at: latestAt,
      turnId: `cc-turn:${turnId}`,
      turnStartedAtMs
    };
  }

  if (age > ACTIVE_MAX_AGE_MS) return null;
  recheckAt?.(latestAt + ACTIVE_MAX_AGE_MS + 1, true);

  let finalState = lastState;
  if (stallEnabled && stallMs > 0 && (lastState === 'working' || lastState === 'thinking') && lastStopReason !== 'end_turn') {
    if (age >= stallMs) finalState = 'stalled';
    else recheckAt?.(latestAt + stallMs, true);
  }

  return {
    source: 'Claude Code',
    rawId,
    sessionId: rawId,
    sessionKey: `Claude Code|${rawId}`,
    state: finalState,
    task: lastTask || '正在处理任务…',
    baseTask: lastTask || '正在处理任务…',
    taskDetail: lastDetail,
    at: latestAt,
    turnId: `cc-turn:${turnId}`,
    turnStartedAtMs
  };
}

export class ClaudeSessionMonitor {
  constructor(options = {}) {
    this.projectsDir = options.projectsDir || null;
    this.configDir = options.configDir || null;
    this.homeDir = options.homeDir || null;
    this.stallEnabled = options.stallEnabled !== false;
    this.stallMs = options.stallMs ?? 45_000;
    this.lastDirScanAt = -Infinity;
    this.overflowChecks = new Map();
    this.candidateFiles = [];
    this.fileCache = new Map();
  }

  discoverCandidateFiles(now) {
    const scanAge = now - this.lastDirScanAt;
    if (scanAge >= 0 && scanAge < DIR_RESCAN_MS) {
      return this.candidateFiles;
    }
    this.lastDirScanAt = now;
    const dir = resolveClaudeProjectsDir({
      projectsDir: this.projectsDir,
      configDir: this.configDir,
      homeDir: this.homeDir
    });
    if (!fs.existsSync(dir)) {
      this.candidateFiles = [];
      this.overflowChecks.clear();
      this.fileCache.clear();
      return this.candidateFiles;
    }
    const found = [];
    try {
      const projDirs = fs.readdirSync(dir, { withFileTypes: true });
      for (const pd of projDirs) {
        if (!pd.isDirectory()) continue;
        const projPath = path.join(dir, pd.name);
        let entries;
        try {
          entries = fs.readdirSync(projPath, { withFileTypes: true });
        } catch {
          continue;
        }
        for (const ent of entries) {
          if (!ent.isFile() || !ent.name.endsWith('.jsonl')) continue;
          const full = path.join(projPath, ent.name);
          try {
            const st = fs.statSync(full);
            if (st.mtimeMs <= now + FUTURE_TOLERANCE_MS && now - st.mtimeMs <= CANDIDATE_LOOKBACK_MS) {
              found.push({ file: full, rawId: ent.name, mtimeMs: st.mtimeMs, ctimeMs: st.ctimeMs, size: st.size, ino: st.ino });
            }
          } catch {}
        }
      }
    } catch {}

    found.sort((a, b) => b.mtimeMs - a.mtimeMs);
    this.candidateFiles = found.slice(0, 8);
    // Outside the normal eight sessions, keep only live prompts. Remember
    // unchanged negative results without retaining their log contents.
    const overflow = new Map();
    for (const file of found.slice(8)) {
      if (now - file.mtimeMs > WAITING_MAX_AGE_MS && !this.fileCache.has(file.file)) continue;
      const prior = this.overflowChecks.get(file.file);
      if (prior && scanAge >= 0 && now < prior.recheckAt && prior.mtimeMs === file.mtimeMs &&
          prior.ctimeMs === file.ctimeMs && prior.size === file.size && prior.ino === file.ino) {
        overflow.set(file.file, prior);
        continue;
      }
      this.candidateFiles.push(file);
    }
    this.overflowChecks = overflow;
    const candidatePaths = new Set(this.candidateFiles.map(({ file }) => file));
    for (const file of this.fileCache.keys()) {
      if (!candidatePaths.has(file)) this.fileCache.delete(file);
    }
    return this.candidateFiles;
  }

  check(now = Date.now()) {
    const candidates = this.discoverCandidateFiles(now);
    if (candidates.length === 0) return null;

    const activeSessions = [];
    for (const [index, c] of candidates.entries()) {
      let st;
      try {
        st = fs.statSync(c.file);
      } catch {
        this.fileCache.delete(c.file);
        continue;
      }

      let cached = this.fileCache.get(c.file);
      const unchanged = cached && cached.mtimeMs === st.mtimeMs && cached.ctimeMs === st.ctimeMs
        && cached.size === st.size && cached.ino === st.ino;
      if (!unchanged || now < cached.checkedAt || now >= cached.recheckAt) {
        let lines;
        try {
          lines = unchanged ? cached.lines : readTailLines(c.file, st.size, index >= 8);
        } catch {
          this.fileCache.delete(c.file);
          continue;
        }
        let nextCheckAt = Infinity;
        const parsed = parseClaudeSessionJsonl(lines, {
          rawId: c.rawId,
          now,
          stallMs: this.stallMs,
          stallEnabled: index < 8 && this.stallEnabled,
          // Overflow entries only need time-based rechecks for pending or future prompts.
          recheckAt: (at, ordinary) => {
            if (index < 8 || !ordinary) nextCheckAt = Math.min(nextCheckAt, at);
          }
        });
        cached = { mtimeMs: st.mtimeMs, ctimeMs: st.ctimeMs, size: st.size, ino: st.ino, lines,
          checkedAt: now, recheckAt: nextCheckAt, parsed };
        this.fileCache.set(c.file, cached);
      }
      if (index >= 8 && !['waiting', 'approval'].includes(cached.parsed?.state)) {
        this.overflowChecks.set(c.file, { ...c, recheckAt: cached.recheckAt });
        this.fileCache.delete(c.file);
        continue;
      }
      if (cached.parsed) {
        const session = { ...cached.parsed };
        if (session.completion) session.completion = { ...session.completion };
        activeSessions.push(session);
      }
    }

    if (candidates.length > 8) {
      this.candidateFiles = candidates.filter((c, index) => index < 8 || this.fileCache.has(c.file));
    }
    if (activeSessions.length === 0) return null;

    activeSessions.sort((a, b) => {
      const pa = STATE_PRIORITY[a.state] || 0;
      const pb = STATE_PRIORITY[b.state] || 0;
      if (pa !== pb) return pb - pa;
      return (b.at || 0) - (a.at || 0);
    });

    const winner = activeSessions[0];
    return {
      ...winner,
      sessions: activeSessions,
      sessionCount: activeSessions.length
    };
  }
}
