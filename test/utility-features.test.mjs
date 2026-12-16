// test/utility-features.test.mjs —— 开机自启、语义版本比较/更新校验、一键切回 Agent 窗口与轮换逻辑测试
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const testDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(testDir, '..');
const ps1Path = path.join(repoRoot, 'AgentPet.ps1');

// Extract pure helper functions from AgentPet.ps1 without launching the GUI
function extractFunctions(source, fnNames) {
  const blocks = [];
  for (const name of fnNames) {
    const rx = new RegExp(`function\\s+${name}\\b`);
    const match = rx.exec(source);
    assert.ok(match, `Function ${name} must exist in AgentPet.ps1`);
    let i = match.index;
    const braceStart = source.indexOf('{', i);
    assert.ok(braceStart > i, `Opening brace for ${name}`);
    let depth = 0;
    let inSingle = false;
    let inDouble = false;
    let end = -1;
    for (let j = braceStart; j < source.length; j++) {
      const ch = source[j];
      const prev = j > 0 ? source[j - 1] : '';
      if (!inDouble && ch === "'") { inSingle = !inSingle; continue; }
      if (!inSingle && ch === '"' && prev !== '`') { inDouble = !inDouble; continue; }
      if (inSingle || inDouble) continue;
      if (ch === '{') depth++;
      else if (ch === '}') {
        depth--;
        if (depth === 0) { end = j + 1; break; }
      }
    }
    assert.ok(end > braceStart, `Closing brace for ${name}`);
    blocks.push(source.slice(i, end));
  }
  return blocks.join('\n\n');
}

const psSource = fs.readFileSync(ps1Path, 'utf8');
const extracted = extractFunctions(psSource, [
  'Get-ValidDefaultBubbleMode',
  'Build-ClaudeQuotaFooterText',
  'Test-IsValidTaskCompletionCandidate',
  'Get-NextBubbleCycleMode',
  'Read-SettingsObject',
  'Load-Config',
  'Save-Config',
  'Test-BubbleModeEnabled',
  'Ensure-ValidDefaultBubbleMode',
  'Get-AutoStartCommand',
  'Get-AutoStartEnabled',
  'Set-AutoStartEnabled',
  'Compare-SemVer',
  'Test-SafeGitHubReleaseUrl',
  'Format-ReleaseNotesPreview',
  'Normalize-AgentSourceKey',
  'Get-AgentSourceDisplayName',
  'Resolve-WaitingAgentTarget',
  'Get-AgentWindowMatchScore',
  'Find-WaitingAgentWindow',
  'Set-BubbleFeedbackText',
  'Get-WaitingBubbleFeedbackKey',
  'Get-ClaudeQuotaRetryText',
  'Show-ClaudeQuotaRetryFeedback',
  'Update-BubbleActionFeedback',
  'Request-ClaudeQuotaRefresh'
]);

const harness = `
$ErrorActionPreference = 'Stop'
$BaseDir = '${repoRoot.replace(/'/g, "''")}'
$Config = @{
    CodexQuotaEnabled = $true; ClaudeQuotaEnabled = $true; DeepSeekBalanceEnabled = $true; DshPort = 43210
    AntigravityTranscriptCompleteEnabled = $true; CodexTaskCompleteEnabled = $true; DshTaskCompleteEnabled = $true; ClaudeTaskCompleteEnabled = $true
}
$script:AutoStartRegPath = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run'
$script:AutoStartRegName = 'AgentPet'
$script:GitHubRepoSlug   = 'uoweme325/AgentPet'
function Log-Throttled($k, $m, $s) {}

${extracted}

$results = [ordered]@{}

# 1. Auto-start registry roundtrip on isolated temporary test key
$tmpKey = "HKCU:\\Software\\AgentPet_UnitTest_Run_$PID"
try {
    $results.autoStartInitial = Get-AutoStartEnabled -RegistryPath $tmpKey -ValueName 'AgentPet'
    $results.autoStartSetOn   = Set-AutoStartEnabled -Enable $true -RegistryPath $tmpKey -ValueName 'AgentPet'
    $results.autoStartAfterOn = Get-AutoStartEnabled -RegistryPath $tmpKey -ValueName 'AgentPet'
    Set-ItemProperty -LiteralPath $tmpKey -Name 'OldInstall' -Value 'wscript.exe "D:\\OldAgentPet\\launch.vbs"'
    $results.oldInstallEnabled = Get-AutoStartEnabled -RegistryPath $tmpKey -ValueName 'OldInstall'
    $results.autoStartCmd     = [string](Get-ItemProperty -Path $tmpKey -Name 'AgentPet').AgentPet
    $results.autoStartSetOff  = Set-AutoStartEnabled -Enable $false -RegistryPath $tmpKey -ValueName 'AgentPet'
    $results.autoStartAfterOff = Get-AutoStartEnabled -RegistryPath $tmpKey -ValueName 'AgentPet'
} finally {
    if (Test-Path $tmpKey) { Remove-Item -Path $tmpKey -Recurse -Force -ErrorAction SilentlyContinue }
}

# 2. SemVer comparison & safe GitHub release URL checks
$results.semver = @{
    newer   = Compare-SemVer '1.7.0' 'v1.8.0'
    same    = Compare-SemVer '1.7.0' 'v1.7.0'
    older   = Compare-SemVer '1.7.0' 'v1.6.9'
    preCur  = Compare-SemVer '1.7.0-beta.1' '1.7.0'
    preLat  = Compare-SemVer '1.7.0' '1.7.0-rc.1'
    major   = Compare-SemVer '2.0.0' '1.99.99'
    preNumeric = Compare-SemVer '2.1.0-beta.10' '2.1.0-beta.2'
    preMetadata = Compare-SemVer '2.1.0-beta.2+build.1' '2.1.0-beta.2+build.9'
    coreMetadata = Compare-SemVer '2.1.0+build-dev' '2.1.0'
    invalid = Compare-SemVer '2.1.0' 'not-a-version'
    invalidPre = Compare-SemVer '2.1.0' '2.2.0-beta.01'
}
$results.urls = @{
    okRelease = Test-SafeGitHubReleaseUrl 'https://github.com/uoweme325/AgentPet/releases/tag/v1.8.0'
    badHttp   = Test-SafeGitHubReleaseUrl 'http://github.com/uoweme325/AgentPet/releases/tag/v1.8.0'
    badHost   = Test-SafeGitHubReleaseUrl 'https://evil.example.com/uoweme325/AgentPet/releases'
    badRepo   = Test-SafeGitHubReleaseUrl 'https://github.com/other/repo/releases'
    badRepoPath = Test-SafeGitHubReleaseUrl 'https://github.com/uoweme325/AgentPet/issues/1'
    badPort = Test-SafeGitHubReleaseUrl 'https://github.com:8443/uoweme325/AgentPet/releases/tag/v1.8.0'
    badProto  = Test-SafeGitHubReleaseUrl 'cmd.exe /c calc'
}
$results.notesPreview = Format-ReleaseNotesPreview ("# v1.8.0\`n- Added Claude quota\`n- Added auto-start\`n") 4

# 3. The click targets the same source as the work bubble, even when other agents wait.
$stDshApproval = (@{
    source = 'dsh'
    state  = 'approval'
    agents = @{
        antigravity = @{ source = 'Antigravity'; state = 'working'; task = '编辑代码中'; at = 2000 }
        dsh         = @{ source = 'dsh'; state = 'approval'; task = '确认写入文件'; at = 1500 }
    }
} | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
$tDsh = Resolve-WaitingAgentTarget $stDshApproval

$stClaudeOverCodex = (@{
    source = 'Claude Code'
    state  = 'waiting'
    task   = '选择 Claude 方案'
    agents = @{
        claude      = @{ source = 'Claude Code'; state = 'waiting'; task = '选择 Claude 方案'; at = 12000 }
        codex       = @{ source = 'Codex'; state = 'approval'; task = '执行命令确认'; at = 2500 }
    }
} | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
$tClaude = Resolve-WaitingAgentTarget $stClaudeOverCodex
$tWorking = Resolve-WaitingAgentTarget @{ source = 'Codex'; state = 'working'; agents = $stClaudeOverCodex.agents }

$results.targets = @{
    dshKey   = $tDsh.Key
    dshName  = $tDsh.DisplayName
    claudeKey = $tClaude.Key
    claudeHint = $tClaude.Hint
    workingIsNull = ($null -eq $tWorking)
}

# 4. Window matching scores
$results.scores = @{
    agExact    = Get-AgentWindowMatchScore 'antigravity' 'Antigravity' 'AgentPet - Antigravity' ''
    agColon    = Get-AgentWindowMatchScore 'antigravity' 'pwsh' 'Antigravity: project' ''
    codexColon = Get-AgentWindowMatchScore 'codex' 'WindowsTerminal' 'Codex: project' ''
    claudeColon = Get-AgentWindowMatchScore 'claude' 'WindowsTerminal' 'Claude Code: project' ''
    claudeWideColon = Get-AgentWindowMatchScore 'claude' 'WindowsTerminal' 'Claude Code：项目' ''
    colonInEditor = Get-AgentWindowMatchScore 'codex' 'Code' 'Codex: project' ''
    longerProduct = Get-AgentWindowMatchScore 'claude' 'pwsh' 'Claude Codebook: project' ''
    agSelfSkip = Get-AgentWindowMatchScore 'antigravity' 'powershell' 'AgentPet' ''
    codexApp   = Get-AgentWindowMatchScore 'codex' 'Codex' 'Codex' ''
    codexMsix  = Get-AgentWindowMatchScore 'codex' 'ChatGPT' 'ChatGPT' '' 'C:\\Program Files\\WindowsApps\\OpenAI.Codex_26.1201.5006.0_x64__2p2nqsd0c76g0\\app\\ChatGPT.exe'
    chatgptOnly = Get-AgentWindowMatchScore 'codex' 'ChatGPT' 'ChatGPT' '' 'C:\\Program Files\\WindowsApps\\OpenAI.ChatGPT-Desktop_1.2025.0.0_x64__2p2nqsd0c76g0\\app\\ChatGPT.exe'
    codexOtherDir = Get-AgentWindowMatchScore 'codex' 'DeviceCenter' 'DeviceCenter' '' 'D:\\codex\\outputs\\DeviceCenter.exe'
    codexTerm  = Get-AgentWindowMatchScore 'codex' 'WindowsTerminal' 'PowerShell 7' ''
    codexNamed = Get-AgentWindowMatchScore 'codex' 'WindowsTerminal' 'Codex - Windows Terminal' ''
    claudeTerm = Get-AgentWindowMatchScore 'claude' 'WindowsTerminal' 'PowerShell Dev Logs' ''
    desktopClaude = Get-AgentWindowMatchScore 'claude' 'Claude' 'Claude' ''
    editorFile = Get-AgentWindowMatchScore 'codex' 'Code' 'codex.md - Visual Studio Code' ''
    docsPage = Get-AgentWindowMatchScore 'dsh' 'Chrome' 'GitHub - DeepSeek Harness documentation' ''
    claudeNamed = Get-AgentWindowMatchScore 'claude' 'WindowsTerminal' 'Claude Code - project' ''
    dshApp     = Get-AgentWindowMatchScore 'dsh' 'DeepSeekHub' 'DeepSeek Hub' ''
    dshHarness = Get-AgentWindowMatchScore 'dsh' 'DeepSeek Harness' '有什么任务最消耗token — DeepSeek Harness' ''
    dshPetSkip = Get-AgentWindowMatchScore 'dsh' 'electron' 'dsh-pet 桌宠（桌面模式）' ''
    dshPort    = Get-AgentWindowMatchScore 'dsh' 'msedge' '127.0.0.1:43210 - Edge' ''
    dshOtherHost = Get-AgentWindowMatchScore 'dsh' 'msedge' 'otherhost:43210 - Edge' ''
    unrelated  = Get-AgentWindowMatchScore 'antigravity' 'notepad' 'notes.txt - Notepad' ''
}
$genericTerm = @{ ProcessName = 'WindowsTerminal'; Title = 'PowerShell Dev Logs'; Hwnd = 1 }
$claudeTerm = @{ ProcessName = 'WindowsTerminal'; Title = 'Claude Code - project'; Hwnd = 2 }
$otherClaudeTerm = @{ ProcessName = 'WindowsTerminal'; Title = 'Claude Code - other'; Hwnd = 3 }
$noWindow = Find-WaitingAgentWindow $tClaude @($genericTerm)
$matchedWindow = Find-WaitingAgentWindow $tClaude @($genericTerm, $claudeTerm)
$tiedWindows = Find-WaitingAgentWindow $tClaude @($claudeTerm, $otherClaudeTerm)
$tCodex = Resolve-WaitingAgentTarget @{ source = 'Codex'; state = 'done'; task = 'finished' }
$chatgptDesktop = @{ ProcessName = 'ChatGPT'; Title = 'ChatGPT'; ProcessPath = 'C:\\Program Files\\WindowsApps\\OpenAI.ChatGPT-Desktop_1.0_x64\\app\\ChatGPT.exe'; Hwnd = 10 }
$codexMsixWin = @{ ProcessName = 'ChatGPT'; Title = 'ChatGPT'; ProcessPath = 'C:\\Program Files\\WindowsApps\\OpenAI.Codex_26.1201.5006.0_x64__2p2nqsd0c76g0\\app\\ChatGPT.exe'; Hwnd = 11 }
$codexMsixChoice = Find-WaitingAgentWindow $tCodex @($chatgptDesktop, $codexMsixWin)
$hiddenBrowserDsh = @{ ProcessName = 'msedge'; Title = '127.0.0.1:43210 - Edge'; Hwnd = 20 }
$hiddenDesktopDsh = @{ ProcessName = 'DeepSeek Harness'; Title = '会话 — DeepSeek Harness'; Hwnd = 21 }
$hiddenDshMinScore = Find-WaitingAgentWindow $tDsh @($hiddenBrowserDsh, $hiddenDesktopDsh) -MinScore 95
$hiddenBrowserOnly = Find-WaitingAgentWindow $tDsh @($hiddenBrowserDsh) -MinScore 95
$results.windowChoice = @{
    genericOnly = ($null -eq $noWindow.Window -and -not $noWindow.Ambiguous)
    uniqueMatch = $matchedWindow.Window.Hwnd
    tiedMatch = ($null -eq $tiedWindows.Window -and $tiedWindows.Ambiguous)
    codexMsixMatch = $codexMsixChoice.Window.Hwnd
    hiddenDshDesktopMatch = $hiddenDshMinScore.Window.Hwnd
    hiddenDshBrowserSkipped = ($null -eq $hiddenBrowserOnly.Window -and -not $hiddenBrowserOnly.Ambiguous)
}

# 5. Bubble cycle order with Codex/Claude/DeepSeek toggles
$Config.CodexQuotaEnabled = $true
$Config.ClaudeQuotaEnabled = $true
$Config.DeepSeekBalanceEnabled = $true
$results.cycleOn = @(
    (Get-NextBubbleCycleMode 'quota'),
    (Get-NextBubbleCycleMode 'claude'),
    (Get-NextBubbleCycleMode 'deepseek'),
    (Get-NextBubbleCycleMode 'quote')
)
$Config.ClaudeQuotaEnabled = $false
$results.cycleOff = @(
    (Get-NextBubbleCycleMode 'quota'),
    (Get-NextBubbleCycleMode 'deepseek'),
    (Get-NextBubbleCycleMode 'quote')
)
$Config.CodexQuotaEnabled = $false
$Config.DeepSeekBalanceEnabled = $false
$results.cycleQuoteOnly = @(
    (Get-NextBubbleCycleMode 'quote'),
    (Get-NextBubbleCycleMode 'quota')
)

# Legacy disabled default must be normalized when loaded and when changed while inspecting it
& {
    $Config = @{}
    $DefaultConfig = @{ Character = 'claude'; CodexQuotaEnabled = $true; ClaudeQuotaEnabled = $true; DeepSeekBalanceEnabled = $true; BubbleMode = 'quota' }
    $BaseDir = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString('N')))).FullName
    $ConfigPath = Join-Path $BaseDir 'config.json'
    $ConfigBakPath = $ConfigPath + '.bak'
    try {
        @{ BubbleMode = 'deepseek'; DeepSeekBalanceEnabled = $false } | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
        Load-Config
        $results.legacyDisabledDefault = $Config.BubbleMode
        function Write-PetLog($text) {}
        try {
            [IO.File]::Copy($ConfigPath, $ConfigBakPath)
            $partial = '{"Character":"dragon","BubbleMode":"quota","CodexQuotaEnabled":"false","ClaudeQuotaEnabled":false,"DeepSeekBalanceEnabled":true}'
            [IO.File]::WriteAllText($ConfigPath, $partial)
            Load-Config
            if ($Config.Character -ne 'dragon' -or $Config.BubbleMode -ne 'deepseek' -or $Config.CodexQuotaEnabled -or $Config.ClaudeQuotaEnabled) {
                throw 'Bad Codex switch replaced unrelated settings'
            }
            if ([IO.File]::ReadAllText($ConfigPath) -ne $partial) { throw 'Unexpected rewrite of readable settings' }
            [IO.File]::WriteAllText($ConfigPath, '{"ClaudeQuotaEnabled":null,"DeepSeekBalanceEnabled":1}')
            Load-Config
            if (!$Config.CodexQuotaEnabled -or $Config.ClaudeQuotaEnabled -or $Config.DeepSeekBalanceEnabled) { throw 'Bad switch defaults' }
            [IO.File]::WriteAllText($ConfigPath, '[]')
            Load-Config
            if ($Config.DeepSeekBalanceEnabled -or !$Config.ClaudeQuotaEnabled) { throw 'Invalid primary bypassed backup' }
        } finally { [IO.File]::Delete($ConfigBakPath) }
        $Config.DeepSeekBalanceEnabled = $true
        $Config.BubbleMode = 'deepseek'
        $script:agentBusy = $true
        $script:currentBubblePanel = 'deepseek'
        $script:isBubbleOpen = $true
        $script:userInspectPanel = 'deepseek'
        $script:userInspectUntil = [DateTime]::MaxValue
        function Set-ActiveBubblePanel($mode) { $script:currentBubblePanel = $mode }
        function Show-Bubble($hold) { $results.disabledWhileBusyHold = $hold }
        function Stop-UserBubbleInspection {
            $script:userInspectPanel = $null
            $script:userInspectUntil = [DateTime]::MinValue
        }
        $Config.DeepSeekBalanceEnabled = $false
        Ensure-ValidDefaultBubbleMode
        $results.disabledWhileBusy = $script:currentBubblePanel
        $results.disabledInspectionEnded = ($null -eq $script:userInspectPanel -and $script:userInspectUntil -eq [DateTime]::MinValue)

        [IO.File]::WriteAllText($ConfigPath, 'null')
        [IO.File]::WriteAllText($ConfigBakPath, '[]')
        Load-Config
        $saved = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($Config.BubbleMode -ne 'quote' -or $saved.BubbleMode -ne 'quote') {
            throw "Recovery mode mismatch: memory=$($Config.BubbleMode), disk=$($saved.BubbleMode)"
        }
        foreach ($key in @('CodexQuotaEnabled','ClaudeQuotaEnabled','DeepSeekBalanceEnabled')) {
            if ($saved.$key -ne $false) { throw "Corrupt configuration enabled $key" }
        }
        if (-not [IO.Directory]::GetFiles($BaseDir, 'config.json.corrupt.*').Length) { throw 'Lost corrupt configuration' }
    } finally {
        foreach ($file in [IO.Directory]::GetFiles($BaseDir)) { [IO.File]::Delete($file) }
        [IO.Directory]::Delete($BaseDir)
    }
}

# 6. Claude quota 0% exhausted wording vs low wording
$results.claudeFooter = @{
    fiveExhausted = Build-ClaudeQuotaFooterText @{ isLow = $true; isFiveHourLow = $true; isSevenDayLow = $false; fiveHour = @{ remainingPercent = 0 }; sevenDay = @{ remainingPercent = 58 }; sonnet = @{ remainingPercent = 78 } }
    weekExhausted = Build-ClaudeQuotaFooterText @{ isLow = $true; isFiveHourLow = $false; isSevenDayLow = $true; fiveHour = $null; sevenDay = @{ remainingPercent = 0 }; sonnet = $null }
    bothExhausted = Build-ClaudeQuotaFooterText @{ isLow = $true; isFiveHourLow = $true; isSevenDayLow = $true; fiveHour = @{ remainingPercent = 0 }; sevenDay = @{ remainingPercent = 0 } }
    fiveLow       = Build-ClaudeQuotaFooterText @{ isLow = $true; isFiveHourLow = $true; isSevenDayLow = $false; fiveHour = @{ remainingPercent = 14 }; sevenDay = @{ remainingPercent = 58 } }
}

# 7. Per-source task completion sound filters across all 4 agents
$cAg     = [pscustomobject]@{ source = 'Antigravity'; outcome = 'completed'; strictTurnEnd = $false; eligibleForAntigravityFinalReply = $true }
$cCodex  = [pscustomobject]@{ source = 'Codex';       outcome = 'completed'; strictTurnEnd = $true }
$cDsh    = [pscustomobject]@{ source = 'dsh';         outcome = 'completed'; strictTurnEnd = $true }
$cClaude = [pscustomobject]@{ source = 'Claude Code'; outcome = 'completed'; strictTurnEnd = $true }

$Config.AntigravityTranscriptCompleteEnabled = $true; $Config.CodexTaskCompleteEnabled = $true; $Config.DshTaskCompleteEnabled = $true; $Config.ClaudeTaskCompleteEnabled = $true
$results.taskSourceFilter = @{
    allOnAg     = Test-IsValidTaskCompletionCandidate $cAg
    allOnCodex  = Test-IsValidTaskCompletionCandidate $cCodex
    allOnDsh    = Test-IsValidTaskCompletionCandidate $cDsh
    allOnClaude = Test-IsValidTaskCompletionCandidate $cClaude
}
$Config.CodexTaskCompleteEnabled = $false
$Config.ClaudeTaskCompleteEnabled = $false
$results.taskSourceFilter.codexOff  = Test-IsValidTaskCompletionCandidate $cCodex
$results.taskSourceFilter.claudeOff = Test-IsValidTaskCompletionCandidate $cClaude
$results.taskSourceFilter.dshStillOn = Test-IsValidTaskCompletionCandidate $cDsh

# Feedback is rendered by the real XAML without measuring a larger card or moving its anchor.
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$testWindow = [Windows.Markup.XamlReader]::Parse((Get-Content -LiteralPath (Join-Path $BaseDir 'AgentPet.xaml') -Raw -Encoding UTF8))
$layoutRoot = $testWindow.Content
$bubble = $testWindow.FindName('Bubble')
$bubble.Visibility = 'Visible'
$card = $testWindow.FindName('BubbleBorder')
$work = $testWindow.FindName('WorkStatusPanel')
$claude = $testWindow.FindName('ClaudeQuotaPanel')
$testWindow.FindName('QuotaPanel').Visibility = 'Collapsed'
$WorkTask = $testWindow.FindName('WorkTask')
$WorkFocusFeedbackText = $testWindow.FindName('WorkFocusFeedbackText')
$ClaudeUpdatedText = $testWindow.FindName('ClaudeUpdatedText')
$ClaudeRetryFeedbackText = $testWindow.FindName('ClaudeRetryFeedbackText')
function Read-BubbleBounds {
    $layoutRoot.Measure([Windows.Size]::new(390, 390))
    $layoutRoot.Arrange([Windows.Rect]::new(0, 0, 390, 390))
    $layoutRoot.UpdateLayout()
    $origin = $card.TranslatePoint([Windows.Point]::new(0, 0), $layoutRoot)
    return "$($card.ActualWidth),$($card.ActualHeight),$($origin.X),$($origin.Y)"
}
function Test-FeedbackFits($overlay) {
    $label = New-Object Windows.Controls.TextBlock
    $label.Text = $overlay.Text
    $label.FontFamily = $overlay.FontFamily
    $label.FontSize = $overlay.FontSize
    $label.Measure([Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity))
    return ($label.DesiredSize.Width -le $overlay.ActualWidth -and $label.DesiredSize.Height -le $overlay.Parent.ActualHeight + 0.5)
}

$time = [DateTime]::UtcNow
$script:isBubbleOpen = $true
$script:currentBubblePanel = 'work'
$script:lastWorkStatusObj = $stClaudeOverCodex
$script:workFocusFeedbackUntil = $time.AddSeconds(3)
$script:workFocusFeedbackKey = Get-WaitingBubbleFeedbackKey $script:lastWorkStatusObj
$work.Visibility = 'Visible'
$WorkTask.FontSize = 17.5
$WorkTask.LineHeight = 26
$WorkTask.Text = '请选择需要继续执行的方案，再确认是否恢复工作。'
$beforeWork = Read-BubbleBounds
Set-BubbleFeedbackText $WorkFocusFeedbackText $WorkTask '多个窗口，请手动切换'
$afterWork = Read-BubbleBounds
$results.workFeedback = @{
    unchanged = ($beforeWork -eq $afterWork -and $card.ActualWidth -gt 0)
    visible = ($WorkTask.Opacity -eq 0 -and (Test-FeedbackFits $WorkFocusFeedbackText) -and -not $WorkFocusFeedbackText.IsHitTestVisible)
}
Update-BubbleActionFeedback $time.AddSeconds(3)
$results.workFeedback.restored = ($WorkTask.Opacity -eq 1 -and -not $WorkFocusFeedbackText.Text)
$script:workFocusFeedbackUntil = $time.AddSeconds(3)
Set-BubbleFeedbackText $WorkFocusFeedbackText $WorkTask '未找到对应窗口'
$script:lastWorkStatusObj = @{ source = 'Codex'; state = 'approval'; task = '另一个请求' }
Update-BubbleActionFeedback $time.AddSeconds(1)
$results.workFeedback.changedSourceClears = ($WorkTask.Opacity -eq 1 -and -not $WorkFocusFeedbackText.Text)

$work.Visibility = 'Collapsed'
$claude.Visibility = 'Visible'
$Config.ClaudeQuotaEnabled = $true
$script:currentBubblePanel = 'claude'
$ClaudeUpdatedText.Text = '缓存'
$ClaudeUpdatedText.FontSize = 9.72
$testWindow.FindName('ClaudePlanBadge').Visibility = 'Visible'
$testWindow.FindName('ClaudePlanText').Text = 'Max 20×'
$script:lastClaudeQuotaObj = @{ errorCode = 'HTTP_429'; retryAfterUntil = ([DateTimeOffset]$time).ToUnixTimeMilliseconds() + 118000 }
$script:claudeRetryFeedbackUntil = $null
$script:claudeQuotaRequestTimeout = $null
$script:lastClaudeQuotaRefreshAt = [DateTime]::MinValue
$RefreshClaudeQuotaFlagPath = Join-Path ([IO.Path]::GetTempPath()) "agentpet-feedback-$PID.flag"
$beforeClaude = Read-BubbleBounds
try {
    Request-ClaudeQuotaRefresh
    $afterClaude = Read-BubbleBounds
    $results.claudeFeedback = @{
        unchanged = ($beforeClaude -eq $afterClaude -and $card.ActualWidth -gt 0)
        text = $ClaudeRetryFeedbackText.Text
        visible = ($ClaudeUpdatedText.Opacity -eq 0 -and (Test-FeedbackFits $ClaudeRetryFeedbackText) -and -not $ClaudeRetryFeedbackText.IsHitTestVisible)
        noRefreshFlag = (-not (Test-Path -LiteralPath $RefreshClaudeQuotaFlagPath))
    }
    Update-BubbleActionFeedback $time.AddSeconds(4)
    $results.claudeFeedback.restored = ($ClaudeUpdatedText.Text -eq '缓存' -and $ClaudeUpdatedText.Opacity -eq 1 -and -not $ClaudeRetryFeedbackText.Text)
    [void](Show-ClaudeQuotaRetryFeedback $script:lastClaudeQuotaObj $time)
    $script:currentBubblePanel = 'work'
    Update-BubbleActionFeedback $time
    $results.claudeFeedback.changedPanelClears = (-not $ClaudeRetryFeedbackText.Text)
    $script:currentBubblePanel = 'claude'
    $testWindow.FindName('ClaudePlanBadge').Visibility = 'Collapsed'
    $testWindow.FindName('ClaudeStatusChip').Visibility = 'Visible'
    $script:lastClaudeQuotaObj = @{ ok = $true }
    $script:lastClaudeQuotaRefreshAt = [DateTime]::UtcNow
    Request-ClaudeQuotaRefresh
    Update-BubbleActionFeedback $script:lastClaudeQuotaRefreshAt.AddSeconds(3)
    $results.cooldownText = $ClaudeRetryFeedbackText.Text
    Update-BubbleActionFeedback $script:lastClaudeQuotaRefreshAt.AddSeconds(5)
    $results.cooldownRestored = ($ClaudeUpdatedText.Text -eq '缓存' -and $ClaudeUpdatedText.Opacity -eq 1 -and -not $ClaudeRetryFeedbackText.Text)
    $script:lastClaudeQuotaObj = @{ errorCode = 'HTTP_429'; retryAfterUntil = ([DateTimeOffset]$time).ToUnixTimeMilliseconds() + 118000 }
    $testWindow.FindName('ClaudeStatusChipText').Text = '限流退避'
    $ClaudeUpdatedText.Text = ''
    $beforeEmpty = Read-BubbleBounds
    [void](Show-ClaudeQuotaRetryFeedback $script:lastClaudeQuotaObj $time)
    $afterEmpty = Read-BubbleBounds
    $results.claudeFeedback.emptyUnchanged = ($beforeEmpty -eq $afterEmpty -and (Test-FeedbackFits $ClaudeRetryFeedbackText))
} finally {
    if (Test-Path -LiteralPath $RefreshClaudeQuotaFlagPath) { Remove-Item -LiteralPath $RefreshClaudeQuotaFlagPath }
}

$results | ConvertTo-Json -Depth 5
`;

const tmpPs1 = path.join(os.tmpdir(), `agentpet-utility-test-${process.pid}.ps1`);
fs.writeFileSync(tmpPs1, '\uFEFF' + harness, 'utf8');
let res;
try {
  res = spawnSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', tmpPs1], {
    encoding: 'utf8',
    timeout: 30_000
  });
} finally {
  try { fs.unlinkSync(tmpPs1); } catch {}
}

if (res.status !== 0) {
  console.error('PowerShell error:', res.error);
  console.error('PowerShell stderr:', res.stderr);
  console.error('PowerShell stdout:', res.stdout);
  throw new Error(`PowerShell harness exited with code ${res.status}`);
}

const data = JSON.parse(res.stdout.trim());

// Assertions
assert.equal(data.autoStartInitial, false);
assert.equal(data.autoStartSetOn, true);
assert.equal(data.autoStartAfterOn, true);
assert.equal(data.oldInstallEnabled, false);
assert.match(data.autoStartCmd, /^wscript\.exe ".*launch\.vbs"$/i);
assert.equal(data.autoStartSetOff, true);
assert.equal(data.autoStartAfterOff, false);

assert.equal(data.semver.newer, -1);
assert.equal(data.semver.same, 0);
assert.equal(data.semver.older, 1);
assert.equal(data.semver.preCur, -1);
assert.equal(data.semver.preLat, 1);
assert.equal(data.semver.major, 1);
assert.equal(data.semver.preNumeric, 1);
assert.equal(data.semver.preMetadata, 0);
assert.equal(data.semver.coreMetadata, 0);
assert.equal(data.semver.invalid, null);
assert.equal(data.semver.invalidPre, null);

assert.equal(data.urls.okRelease, true);
assert.equal(data.urls.badHttp, false);
assert.equal(data.urls.badHost, false);
assert.equal(data.urls.badRepo, false);
assert.equal(data.urls.badRepoPath, false);
assert.equal(data.urls.badPort, false);
assert.equal(data.urls.badProto, false);
assert.ok(data.notesPreview.includes('Added Claude quota'));

assert.equal(data.targets.dshKey, 'dsh');
assert.equal(data.targets.dshName, 'DSH');
assert.equal(data.targets.claudeKey, 'claude');
assert.equal(data.targets.claudeHint, '选择 Claude 方案');
assert.equal(data.targets.workingIsNull, true);

assert.ok(data.scores.agExact >= 120, 'Antigravity exact window must score high');
assert.equal(data.scores.agSelfSkip, 0, 'Must never match AgentPet own window');
assert.ok(data.scores.codexApp > data.scores.codexNamed && data.scores.codexNamed > 0);
assert.ok(data.scores.codexMsix >= 120, 'WindowsApps OpenAI.Codex ChatGPT.exe must match codex');
assert.equal(data.scores.chatgptOnly, 0, 'Standalone ChatGPT desktop app must not match codex');
assert.equal(data.scores.codexOtherDir, 0, 'Unrelated exe under D:\\codex must not match codex');
assert.equal(data.scores.codexTerm, 0, 'generic terminal does not identify Codex');
assert.ok(data.scores.claudeNamed > 0);
assert.equal(data.scores.agColon, 80);
assert.equal(data.scores.codexColon, data.scores.codexNamed);
assert.equal(data.scores.claudeColon, data.scores.claudeNamed);
assert.equal(data.scores.claudeWideColon, data.scores.claudeNamed);
assert.equal(data.scores.colonInEditor, 0);
assert.equal(data.scores.longerProduct, 0);
assert.equal(data.scores.desktopClaude, 0);
assert.equal(data.scores.editorFile, 0);
assert.equal(data.scores.docsPage, 0);
assert.equal(data.scores.claudeTerm, 0, 'generic terminal does not identify Claude Code');
assert.ok(data.scores.dshApp >= 120);
assert.ok(data.scores.dshHarness >= 120, 'DeepSeek Harness desktop exe must match dsh');
assert.equal(data.scores.dshPetSkip, 0, 'dsh-pet electron helper must not match dsh');
assert.ok(data.scores.dshPort >= 70);
assert.equal(data.scores.dshOtherHost, 0);
assert.equal(data.scores.unrelated, 0);
assert.deepEqual(data.windowChoice, { genericOnly: true, uniqueMatch: 2, tiedMatch: true, codexMsixMatch: 11, hiddenDshDesktopMatch: 21, hiddenDshBrowserSkipped: true });

assert.deepEqual(data.cycleOn, ['claude', 'deepseek', 'quote', 'quota']);
assert.deepEqual(data.cycleOff, ['deepseek', 'quote', 'quota']);
assert.deepEqual(data.cycleQuoteOnly, ['quote', 'quote']);
assert.equal(data.legacyDisabledDefault, 'quota');
assert.equal(data.disabledWhileBusy, 'work');
assert.equal(data.disabledWhileBusyHold, 0);
assert.equal(data.disabledInspectionEnded, true);

assert.ok(data.claudeFooter.fiveExhausted.includes('5h 额度耗尽'), data.claudeFooter.fiveExhausted);
assert.ok(data.claudeFooter.weekExhausted.includes('每周额度耗尽'), data.claudeFooter.weekExhausted);
assert.ok(data.claudeFooter.bothExhausted.includes('5h 与每周额度耗尽'), data.claudeFooter.bothExhausted);
assert.ok(data.claudeFooter.fiveLow.includes('5h 额度紧张'), data.claudeFooter.fiveLow);

assert.equal(data.taskSourceFilter.allOnAg, true);
assert.equal(data.taskSourceFilter.allOnCodex, true);
assert.equal(data.taskSourceFilter.allOnDsh, true);
assert.equal(data.taskSourceFilter.allOnClaude, true);
assert.equal(data.taskSourceFilter.codexOff, false);
assert.equal(data.taskSourceFilter.claudeOff, false);
assert.equal(data.taskSourceFilter.dshStillOn, true);
assert.deepEqual(data.workFeedback, { unchanged: true, visible: true, restored: true, changedSourceClears: true });
assert.equal(data.cooldownText, '冷却 2s');
assert.equal(data.cooldownRestored, true);
assert.deepEqual(data.claudeFeedback, { unchanged: true, text: '2分后重试', visible: true, noRefreshFlag: true, restored: true, changedPanelClears: true, emptyUnchanged: true });

console.log('PASS: utility-features.test.mjs (auto-start, semver/update, focus-window, cycle & WPF feedback geometry verified)');
