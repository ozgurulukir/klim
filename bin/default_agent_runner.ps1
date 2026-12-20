# Klim standard multi-agent runner for Windows (compatible with Windows PowerShell 5.1 and PowerShell 7+).
# Environment variables provided by the runner:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT, AUDIT_WORKSPACE_MODE,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN
#   KLIM_CHAIN_PROMPT_SUFFIX (chain steps only): appended to the prompt.

$ErrorActionPreference = "Stop"

$AgentType = if ($env:AUDIT_AGENT_TYPE) { $env:AUDIT_AGENT_TYPE } else { "agy" }
$AgentBin = if ($env:AUDIT_AGENT_BIN) { $env:AUDIT_AGENT_BIN } elseif ($env:AUDIT_AGY_BIN) { $env:AUDIT_AGY_BIN } else { "agy" }
$AgentModel = if ($env:AUDIT_AGENT_MODEL) { $env:AUDIT_AGENT_MODEL } else { "" }
$AgentArgsRaw = if ($env:AUDIT_AGENT_ARGS) { $env:AUDIT_AGENT_ARGS } else { "" }
$WorkspaceMode = if ($env:AUDIT_WORKSPACE_MODE) { $env:AUDIT_WORKSPACE_MODE } else { "read_only" }
$RepoDir = if ($env:AUDIT_REPO_DIR) { $env:AUDIT_REPO_DIR } else { (Get-Location).Path }
$JobName = if ($env:AUDIT_JOB_NAME) { $env:AUDIT_JOB_NAME } else { "Repo Job" }
$PromptBody = if ($env:AUDIT_PROMPT) { $env:AUDIT_PROMPT } else { "Produce a read-only repository audit report in Markdown." }

Set-Location -LiteralPath $RepoDir
$env:PWD = (Get-Location).Path
foreach ($leakVar in @("OLDPWD", "INIT_CWD", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_SUPER_PREFIX")) {
  Remove-Item -Path "Env:$leakVar" -ErrorAction SilentlyContinue
}

$GitBranch = "(not a git repository)"
$GitStatus = "(not a git repository)"
$GitLastCommit = "(none)"

$null = & git rev-parse --is-inside-work-tree 2>$null
if ($LASTEXITCODE -eq 0) {
  $branchOut = (& git rev-parse --abbrev-ref HEAD 2>$null)
  $GitBranch = if ($branchOut) { ($branchOut | Out-String).Trim() } else { "detached" }

  $statusOut = (& git status --short 2>$null | Select-Object -First 50 | Out-String).Trim()
  $GitStatus = if ($statusOut) { $statusOut } else { "(clean)" }

  $commitOut = (& git log -1 --pretty="%h %s" 2>$null | Out-String).Trim()
  $GitLastCommit = if ($commitOut) { $commitOut } else { "(no commits)" }
}

$LargeFiles = "(none over 1MB)"
try {
  $foundLarge = Get-ChildItem -Path . -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' -and $_.Length -gt 1MB } |
    Select-Object -First 20
  if ($foundLarge) { $LargeFiles = ($foundLarge | ForEach-Object { $_.FullName }) -join "`n" }
} catch { }

$TodoHits = "(none)"
try {
  $foundTodo = Get-ChildItem -Path . -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch '[\\/](\.git|node_modules|vendor|data)[\\/]' } |
    Select-String -Pattern 'TODO|FIXME|HACK' -ErrorAction SilentlyContinue |
    Select-Object -First 30
  if ($foundTodo) { $TodoHits = ($foundTodo | ForEach-Object { "$($_.Path):$($_.LineNumber):$($_.Line.Trim())" }) -join "`n" }
} catch { }

if ($env:AUDIT_DRY_RUN -eq "1") {
  Write-Output @"
# $JobName (Dry-Run Report)

## Summary
| Category | Status | Value |
|---|---|---|
| Agent | Info | ``$AgentType`` (``$AgentBin``) |
| Git Branch | Info | ``$GitBranch`` |
| Last Commit | Info | ``$GitLastCommit`` |

## Git Working Tree
``````text
$GitStatus
``````

## Files Over 1MB
``````text
$LargeFiles
``````

## TODO / FIXME / HACK (first 30)
``````text
$TodoHits
``````
"@
  if ($env:KLIM_CHAIN_ID) {
    $stepNum = 0; $totalNum = 0
    [void][int]::TryParse($env:KLIM_CHAIN_STEP_INDEX, [ref]$stepNum)
    [void][int]::TryParse($env:KLIM_CHAIN_TOTAL_STEPS, [ref]$totalNum)
    $continueVal = if ($totalNum -gt 0 -and $stepNum -ge $totalNum) { "false" } else { "true" }
    $handoffJson = '{{"continue": {0}, "severity": "info", "summary": "Dry-run completed.", "next_focus": [], "data": {{"dry_run": true}}}}' -f $continueVal
    Write-Output ""
    Write-Output '```json klim-handoff'
    Write-Output $handoffJson
    Write-Output '```'
  }
  exit 0
}

$FullPrompt = @"
$PromptBody

---
### Automatically Collected Repository Context
- Job Name: $JobName
- Repository Directory: $RepoDir
- Branch: $GitBranch
- Last Commit: $GitLastCommit

#### Git Status (first 50 lines)
``````
$GitStatus
``````

#### Files Over 1MB (first 20)
``````
$LargeFiles
``````

#### TODO / FIXME / HACK Matches (first 30)
``````
$TodoHits
``````
"@

if ($env:KLIM_CHAIN_PROMPT_SUFFIX) {
  $FullPrompt = "$FullPrompt`n`n$env:KLIM_CHAIN_PROMPT_SUFFIX"
}

# Quote-aware tokenizer matching AgentRegistry (Shellwords): single/double
# quotes group one argument; backslash escapes the next character outside
# single quotes. Whitespace splitting would corrupt quoted paths.
function ConvertTo-ArgList {
  param([string]$Raw)
  $list = @()
  $current = [System.Text.StringBuilder]::new()
  $inSingle = $false; $inDouble = $false; $hasToken = $false
  for ($i = 0; $i -lt $Raw.Length; $i++) {
    $ch = $Raw[$i]
    if ($inSingle) {
      if ($ch -eq "'") { $inSingle = $false } else { [void]$current.Append($ch) }
      continue
    }
    if ($inDouble) {
      if ($ch -eq '"') { $inDouble = $false }
      elseif ($ch -eq '\' -and $i + 1 -lt $Raw.Length -and @('"', '\', '$', '`') -contains $Raw[$i + 1]) { $i++; [void]$current.Append($Raw[$i]) }
      else { [void]$current.Append($ch) }
      continue
    }
    if ($ch -eq "'") { $inSingle = $true; $hasToken = $true }
    elseif ($ch -eq '"') { $inDouble = $true; $hasToken = $true }
    elseif ($ch -eq '\' -and $i + 1 -lt $Raw.Length) { $i++; [void]$current.Append($Raw[$i]); $hasToken = $true }
    elseif ([char]::IsWhiteSpace($ch)) {
      if ($hasToken -or $current.Length -gt 0) { $list += $current.ToString(); [void]$current.Clear(); $hasToken = $false }
    }
    else { [void]$current.Append($ch); $hasToken = $true }
  }
  if ($hasToken -or $current.Length -gt 0) { $list += $current.ToString() }
  if ($inSingle -or $inDouble) {
    [Console]::Error.WriteLine("Cannot parse AUDIT_AGENT_ARGS: unbalanced quotes")
    exit 2
  }
  # A trailing backslash outside single quotes is an escape with no target;
  # an even run is an escaped literal, so only an odd count is dangling.
  $trailing = 0
  for ($j = $Raw.Length - 1; $j -ge 0 -and $Raw[$j] -eq '\'; $j--) { $trailing++ }
  if ($trailing % 2 -eq 1) {
    [Console]::Error.WriteLine("Cannot parse AUDIT_AGENT_ARGS: unbalanced quotes")
    exit 2
  }
  return $list
}

$ExtraArgs = @()
if ($AgentArgsRaw.Trim().Length -gt 0) {
  $ExtraArgs = ConvertTo-ArgList $AgentArgsRaw
}

# Mirrors AgentRegistry.normalize_arg_flags/flag_present?: a token may be a
# long flag with `=value`, an attached short form (`-C/path`), or the leading
# short flag of a combined group (`-yC/path` exposes `-y`, not `-C`).
function Test-ExtraFlag {
  param([string[]]$Flags)
  foreach ($arg in $ExtraArgs) {
    $head = ($arg -split '=', 2)[0]
    if ([string]::IsNullOrEmpty($head)) { continue }
    $short = $null
    if ($head.StartsWith('--', [System.StringComparison]::Ordinal)) {
      # Long flag: the head is the flag itself.
    } elseif ($head -cmatch '^-[A-Za-z]') {
      $short = $head.Substring(0, 2)
    } else {
      continue
    }
    foreach ($flag in $Flags) {
      if ($flag -ceq $head -or ($null -ne $short -and $flag -ceq $short)) { return $true }
    }
  }
  return $false
}

$IsWorktreeWrite = ($WorkspaceMode -eq "worktree_write" -or $WorkspaceMode -eq "worktree_autonomous")
$CmdArgs = @()
switch ($AgentType) {
  "agy" {
    $CmdArgs += "--disable-slash-commands"
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    # Isolation flags go after extras so a last-flag-wins agent cannot be
    # reconfigured by job data: the injected safe default is the final one.
    if ($IsWorktreeWrite -and -not (Test-ExtraFlag @("--mode", "--dangerously-skip-permissions"))) {
      $CmdArgs += @("--mode", "accept-edits")
    }
    $CmdArgs += "-p=$FullPrompt"
  }
  "claude" {
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    if ($IsWorktreeWrite -and -not (Test-ExtraFlag @("--permission-mode", "--dangerously-skip-permissions"))) {
      $CmdArgs += @("--permission-mode", "acceptEdits")
    }
    $CmdArgs += @("-p", "--", $FullPrompt)
  }
  "codex" {
    $CodexSandbox = if ($IsWorktreeWrite) { "workspace-write" } else { "read-only" }
    $CmdArgs += "exec"
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    if (-not (Test-ExtraFlag @("-s", "--sandbox", "--dangerously-bypass-approvals-and-sandbox", "--yolo"))) {
      $CmdArgs += @("-s", $CodexSandbox)
    }
    if (-not (Test-ExtraFlag @("-C", "--cd"))) {
      $CmdArgs += @("-C", $env:PWD)
    }
    $CmdArgs += @("--", $FullPrompt)
  }
  "opencode" {
    $CmdArgs += "run"
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    if (-not (Test-ExtraFlag @("--dir"))) {
      $CmdArgs += @("--dir", $env:PWD)
    }
    $CmdArgs += @("--", $FullPrompt)
  }
  "gemini" {
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    if ($IsWorktreeWrite -and -not (Test-ExtraFlag @("--approval-mode", "--yolo", "-y"))) {
      $CmdArgs += @("--approval-mode", "auto_edit")
    }
    $CmdArgs += @("-p", $FullPrompt)
  }
  "custom" {
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    $CmdArgs += $FullPrompt
  }
  default {
    # Strip control chars so the value stays one inert diagnostic line.
    # Bidi controls pass through (accepted residual: AUDIT_AGENT_TYPE is
    # the operator's own env var, self-spoofing only).
    $SafeAgentType = $AgentType -replace '\p{Cc}', ''
    [Console]::Error.WriteLine("Unsupported AUDIT_AGENT_TYPE: $SafeAgentType")
    exit 2
  }
}

& $AgentBin @CmdArgs
exit $LASTEXITCODE
