# Klim standard multi-agent runner for Windows (compatible with Windows PowerShell 5.1 and PowerShell 7+).
# Environment variables provided by the runner:
#   AUDIT_JOB_ID, AUDIT_JOB_NAME, AUDIT_REPO_DIR, AUDIT_PROMPT, AUDIT_WORKSPACE_MODE,
#   AUDIT_AGENT_TYPE, AUDIT_AGENT_BIN, AUDIT_AGENT_MODEL, AUDIT_AGENT_ARGS, AUDIT_AGY_BIN
#   KLIM_CHAIN_PROMPT_SUFFIX (chain steps only): appended to the prompt.
#
# Trusted wrapper: Klim validates a job's agent_args in Ruby
# (AgentRegistry.validate_agent_args!) before invoking this script, so this
# script does NOT re-enforce the forbidden/dangerous flag denylist. Run jobs
# through `klim run` / `bin/runner.rb` (which validates), and never pass
# untrusted AUDIT_AGENT_ARGS to this script directly: a dangerous flag here
# both suppresses the isolation default below and reaches the agent.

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

# Mirror GitInspector::INERT_GIT_OPTIONS and neutralize repo-local hooks,
# fsmonitor, signature checks, and clean/smudge/process filters so read-only
# git probes cannot execute untrusted repository config.
$InertHooksDir = Join-Path ([System.IO.Path]::GetTempPath()) ("klim-inert-hooks-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $InertHooksDir -Force | Out-Null
$InertGitOptions = @("-c", "core.fsmonitor=false", "--no-optional-locks", "--no-pager", "-c", "log.showSignature=false", "-c", "core.hooksPath=$InertHooksDir")

# Quote arguments for Windows CommandLineToArgvW so both ProcessStartInfo
# calls (inert git probes and agent dispatch) preserve empty args and quotes
# under Windows PowerShell 5.1's Legacy argument passing.
function ConvertTo-NativeArgument {
  param(
    [string]$Value,
    [string]$QuotePattern = '[\s"]'
  )
  if ($Value.Length -eq 0 -or $Value -match $QuotePattern) {
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
      if ($ch -eq '\') { $backslashes++; continue }
      if ($ch -eq '"') {
        [void]$sb.Append('\', ($backslashes * 2 + 1))
        [void]$sb.Append('"')
        $backslashes = 0
        continue
      }
      if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes); $backslashes = 0 }
      [void]$sb.Append($ch)
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\', ($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
  }
  return $Value
}

# For .cmd/.bat shims, CreateProcess re-parses the command line through
# cmd.exe, which does NOT treat \" as an escaped quote, still expands
# %VAR% (and !VAR! under delayed expansion) inside double quotes, and
# truncates arguments at embedded newlines. A token containing a quote,
# percent, exclamation mark, or newline therefore cannot be represented
# safely for cmd.exe: fail closed instead of permitting quote breakout /
# command injection from untrusted repository content (commit messages,
# TODO hits, filenames). Callers prefer a sibling .ps1 shim (npm/pnpm
# install one next to the .cmd) or a native .exe before reaching this.
function ConvertTo-CmdArgument {
  param([string]$Value)
  if ($Value -match '[\r\n"%!]') {
    [Console]::Error.WriteLine("Cannot invoke .cmd/.bat agent because an argument contains a newline, quote, percent, or exclamation character that cmd.exe cannot represent safely. To fix, point AUDIT_AGENT_BIN at a native .exe or .ps1 agent shim (npm/pnpm install a sibling .ps1 next to the .cmd shim) or invoke the underlying entrypoint directly.")
    exit 2
  }
  return ConvertTo-NativeArgument -Value $Value -QuotePattern '[\s&|<>^()]'
}

# GIT_CONFIG_* overrides (highest precedence) neutralize every configured
# clean/smudge/process filter, including driver names containing '=' that
# cannot be expressed with `-c key=value` (matching GitInspector). Empty
# values are set on ProcessStartInfo.EnvironmentVariables, which unlike
# [Environment]::SetEnvironmentVariable can hold empty values on Windows.
$InertFilterEnv = @{}

function Resolve-ExecutablePath {
  param([string]$Command)
  if ([string]::IsNullOrWhiteSpace($Command)) { return $Command }
  try {
    $literal = [System.Management.Automation.WildcardPattern]::Escape($Command)
    $found = Get-Command -Name $literal -CommandType Application -ErrorAction Stop |
      Select-Object -First 1
    if ($found -and $found.Source) { return $found.Source }
  } catch { }
  return $Command
}

# Match the current PowerShell host so PS 7+-only syntax in .ps1 shims
# runs under pwsh when hosted in pwsh and powershell.exe under 5.1.
function Resolve-PowerShellHost {
  $hostExe = $null
  try { $hostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
  if (-not $hostExe -or [System.IO.Path]::GetFileName($hostExe) -inotmatch '^(pwsh|powershell)(\.exe)?$') {
    $fallbackHost = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh" } else { "powershell.exe" }
    $hostExe = Resolve-ExecutablePath $fallbackHost
  }
  return $hostExe
}

# Direct Process.Start avoids PS 5.1 promoting native stderr to terminating
# ErrorRecords under $ErrorActionPreference="Stop"; stderr is drained async.
$InertGitBin = Resolve-ExecutablePath "git"
function Invoke-InertGit {
  param([string[]]$GitArgs)
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $InertGitBin
  $psi.Arguments = (($InertGitOptions + $GitArgs) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join " "
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.WorkingDirectory = (Get-Location).Path
  foreach ($entry in $InertFilterEnv.GetEnumerator()) {
    $psi.EnvironmentVariables[$entry.Key] = $entry.Value
  }
  try {
    $proc = [System.Diagnostics.Process]::Start($psi)
  } catch [System.ComponentModel.Win32Exception], [System.InvalidOperationException] {
    return [pscustomobject]@{ Output = @(); RawOutput = ""; ExitCode = 127 }
  }
  $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
  $stderrTask = $proc.StandardError.ReadToEndAsync()
  $proc.WaitForExit()
  $stdout = $stdoutTask.GetAwaiter().GetResult()
  [void]$stderrTask.GetAwaiter().GetResult()
  $code = $proc.ExitCode
  $proc.Dispose()
  $lines = @($stdout -split "`r?`n" | Where-Object { $_ -ne "" })
  return [pscustomobject]@{ Output = $lines; RawOutput = $stdout; ExitCode = $code }
}

try {
  # GIT_CONFIG_* overrides (highest precedence) require git >= 2.31.
  $versionRes = Invoke-InertGit @("--version")
  $versionLine = if ($versionRes.Output.Count -gt 0) { $versionRes.Output[0].Trim() } else { "" }
  $gitVersionOk = $false
  if ($versionRes.ExitCode -eq 0 -and $versionLine -match '^git version (\d+)\.(\d+)') {
    $gitMajor = 0
    $gitMinor = 0
    if ([int]::TryParse($Matches[1], [ref]$gitMajor) -and [int]::TryParse($Matches[2], [ref]$gitMinor)) {
      $gitVersionOk = ($gitMajor -gt 2) -or ($gitMajor -eq 2 -and $gitMinor -ge 31)
    }
  }

  $InertGitReady = $false
  $GitSkipReason = ""
  if (-not $gitVersionOk) {
    [Console]::Error.WriteLine("Warning: skipping repository git probes because git >= 2.31 is required for GIT_CONFIG_* overrides.")
    $GitSkipReason = "skipped: git < 2.31"
  } else {
    # Use NUL-delimited output (matching Bash/Ruby) so filter names or values
    # containing literal newlines cannot split across entries.
    $configRes = Invoke-InertGit @("config", "--list", "--null")
    if ($configRes.ExitCode -ne 0) {
      [Console]::Error.WriteLine("Warning: skipping repository git probes because git config --list --null failed.")
      $GitSkipReason = "skipped: git config unavailable"
    } else {
      $seenFilterKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
      $filterIdx = 0
      $InertFilterEnv["GIT_CONFIG_COUNT"] = "0"
      if ($configRes.RawOutput) {
        foreach ($entry in ($configRes.RawOutput -split "`0")) {
          if ($entry -eq "") { continue }
          $cfgKey = ($entry -split "`n", 2)[0]
          if ($cfgKey -imatch '^filter\.(.+)\.(clean|smudge|process|required)$') {
            $setting = $Matches[2].ToLowerInvariant()
            $normalizedKey = "filter.$($Matches[1]).$setting"
            if ($seenFilterKeys.Add($normalizedKey)) {
              $value = if ($setting -eq "required") { "false" } else { "" }
              $InertFilterEnv["GIT_CONFIG_KEY_$filterIdx"] = $normalizedKey
              $InertFilterEnv["GIT_CONFIG_VALUE_$filterIdx"] = $value
              $InertFilterEnv["GIT_CONFIG_COUNT"] = "$($filterIdx + 1)"
              $filterIdx++
            }
          }
        }
      }
      $InertGitReady = $true
    }
  }

  if ($InertGitReady) {
    $GitBranch = "(not a git repository)"
    $GitStatus = "(not a git repository)"
    $GitLastCommit = "(none)"

    $insideRes = Invoke-InertGit @("rev-parse", "--is-inside-work-tree")
    if ($insideRes.ExitCode -eq 0 -and ($insideRes.Output | Out-String).Trim() -eq "true") {
      $branchRes = Invoke-InertGit @("symbolic-ref", "--quiet", "--short", "HEAD")
      $branchOut = ($branchRes.Output | Out-String).Trim()
      $GitBranch = if ($branchRes.ExitCode -eq 0 -and $branchOut) { $branchOut } else { "detached" }

      $statusRes = Invoke-InertGit @("status", "--short")
      $statusOut = ($statusRes.Output | Select-Object -First 50 | Out-String).Trim()
      $GitStatus = if ($statusOut) { $statusOut } else { "(clean)" }

      $commitRes = Invoke-InertGit @("log", "-1", "--pretty=%h %s")
      $commitOut = ($commitRes.Output | Out-String).Trim()
      $GitLastCommit = if ($commitRes.ExitCode -eq 0 -and $commitOut) { $commitOut } else { "(no commits)" }
    }
  } else {
    $GitBranch = "unknown"
    $GitStatus = "($GitSkipReason)"
    $GitLastCommit = "unknown"
  }

  $LargeFiles = "(none over 1MB)"
  try {
    # Parity with `find . -maxdepth 4 -not -path '*/.git/*' -type f -size +1M`
    # (PowerShell -Depth 3 counts recursion levels below the starting dir).
    $foundLarge = Get-ChildItem -Path . -Force -Recurse -Depth 3 -File -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' -and $_.Length -gt 1MB } |
      Select-Object -First 20
    if ($foundLarge) { $LargeFiles = ($foundLarge | ForEach-Object { $_.FullName }) -join "`n" }
  } catch { }

  $ExcludedScanDirs = @(".git", "node_modules", "vendor", "data")
  function Get-PrunedFiles {
    # Prune excluded directories before recursing, matching POSIX
    # `grep -rnE ... --exclude-dir=...` (hidden files included, unbounded depth).
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue((Get-Location).Path)
    while ($queue.Count -gt 0) {
      $dirPath = $queue.Dequeue()
      Get-ChildItem -LiteralPath $dirPath -Force -File -ErrorAction SilentlyContinue
      foreach ($child in (Get-ChildItem -LiteralPath $dirPath -Force -Directory -ErrorAction SilentlyContinue)) {
        if ($ExcludedScanDirs -ccontains $child.Name) { continue }
        if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
        $queue.Enqueue($child.FullName)
      }
    }
  }

  $TodoHits = "(none)"
  try {
    $foundTodo = Get-PrunedFiles |
      Select-String -Pattern 'TODO|FIXME|HACK' -CaseSensitive -ErrorAction SilentlyContinue |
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

# Quote-aware tokenizer matching AgentRegistry (Shellwords.split): ASCII
# whitespace splits tokens; single/double quotes group one argument; backslash
# escapes the next character outside single quotes (a dangling trailing
# backslash is kept literally, as Shellwords does).
function ConvertTo-ArgList {
  param([string]$Raw)
  $list = @()
  $current = [System.Text.StringBuilder]::new()
  $inSingle = $false; $inDouble = $false; $hasToken = $false
  $asciiSpace = [char[]]@("` ", "`t", "`r", "`n", "`f", "`v")
  for ($i = 0; $i -lt $Raw.Length; $i++) {
    $ch = $Raw[$i]
    if ($inSingle) {
      if ($ch -eq "'") { $inSingle = $false } else { [void]$current.Append($ch) }
      continue
    }
    if ($inDouble) {
      if ($ch -eq '"') { $inDouble = $false }
      elseif ($ch -eq '\' -and $i + 1 -lt $Raw.Length) {
        $next = $Raw[$i + 1]
        if (@('$', '`', '"', '\', "`n") -ccontains $next) {
          # Shellwords drops the backslash and keeps the escaped character.
          $i++
          [void]$current.Append($next)
        } else { [void]$current.Append($ch) }
      }
      else { [void]$current.Append($ch) }
      continue
    }
    if ($ch -eq "'") { $inSingle = $true; $hasToken = $true }
    elseif ($ch -eq '"') { $inDouble = $true; $hasToken = $true }
    elseif ($ch -eq '\') {
      if ($i + 1 -lt $Raw.Length) {
        $i++
        if ($Raw[$i] -eq "`n") {
          # Shellwords keeps backslash + newline outside quotes and stays in the token.
          [void]$current.Append('\')
          [void]$current.Append("`n")
        } else { [void]$current.Append($Raw[$i]) }
      } else { [void]$current.Append($ch) }
      $hasToken = $true
    }
    elseif ($asciiSpace -ccontains $ch) {
      if ($hasToken -or $current.Length -gt 0) { $list += $current.ToString(); [void]$current.Clear(); $hasToken = $false }
    }
    else { [void]$current.Append($ch); $hasToken = $true }
  }
  if ($hasToken -or $current.Length -gt 0) { $list += $current.ToString() }
  if ($inSingle -or $inDouble) {
    [Console]::Error.WriteLine("Cannot parse AUDIT_AGENT_ARGS: unbalanced quotes")
    exit 2
  }
  return $list
}

$ExtraArgs = @()
if ($AgentArgsRaw.Trim().Length -gt 0) {
  $ExtraArgs = ConvertTo-ArgList $AgentArgsRaw
  if ($ExtraArgs -ccontains "--") {
    [Console]::Error.WriteLine("Cannot parse AUDIT_AGENT_ARGS: bare -- is not allowed")
    exit 2
  }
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
    if (-not $IsWorktreeWrite) {
      $CmdArgs += @("--settings", '{"permissions":{"deny":["write_file(*)"]}}')
    }
    $CmdArgs += "-p=$FullPrompt"
  }
  "claude" {
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    if ($IsWorktreeWrite -and -not (Test-ExtraFlag @("--permission-mode", "--dangerously-skip-permissions"))) {
      $CmdArgs += @("--permission-mode", "acceptEdits")
    }
    if (-not $IsWorktreeWrite) {
      $CmdArgs += @("--permission-mode", "dontAsk")
    }
    $CmdArgs += @("-p", "--", $FullPrompt)
  }
  "codex" {
    $CodexSandbox = if ($IsWorktreeWrite) { "workspace-write" } else { "read-only" }
    $CmdArgs += "exec"
    if ($AgentModel) { $CmdArgs += @("--model", $AgentModel) }
    if ($ExtraArgs.Count -gt 0) { $CmdArgs += $ExtraArgs }
    # In read-only mode the pin is unconditional: a last-flag-wins sandbox
    # override in agent_args must never widen the run.
    if (-not $IsWorktreeWrite -or -not (Test-ExtraFlag @("-s", "--sandbox", "--dangerously-bypass-approvals-and-sandbox", "--yolo"))) {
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
    if (-not $IsWorktreeWrite) {
      $CmdArgs += @("--approval-mode", "default")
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

# Resolve $AgentBin the same way PowerShell's `&` does (PATHEXT .cmd/.bat
# shims and .ps1 scripts), then start the executable directly with a
# CommandLineToArgvW-compatible command line so both PS 5.1 and 7+ receive
# the exact argv.
$agentFileName = $AgentBin
$agentPrefixArgs = @()
$isPs1Shim = $false
if (-not [string]::IsNullOrWhiteSpace($AgentBin)) {
  try {
    $literalAgent = [System.Management.Automation.WildcardPattern]::Escape($AgentBin)
    $agentLookup = Get-Command -Name $literalAgent -ErrorAction Stop | Select-Object -First 1
    if ($agentLookup.CommandType -eq "ExternalScript") {
      $agentFileName = Resolve-PowerShellHost
      $agentPrefixArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $agentLookup.Source)
      $isPs1Shim = $true
    } elseif ($agentLookup.Source) {
      $agentFileName = $agentLookup.Source
    }
  } catch { }

  # npm/pnpm install a sibling .ps1 next to every .cmd shim. Prefer it:
  # dispatching through the PowerShell host avoids cmd.exe re-parsing
  # (quote breakout, %VAR% expansion, newline truncation) entirely. A
  # bare .cmd/.bat without a sibling falls through to
  # ConvertTo-CmdArgument, which fails closed for the multi-line prompt.
  # Match trailing dots/spaces because Win32 strips them when resolving paths.
  # Runs outside the lookup try/catch so a trailing-dot path whose
  # Get-Command threw still finds its sibling .ps1.
  if (-not $isPs1Shim -and $agentFileName -imatch '\.(cmd|bat)[\s.]*$') {
    $normalizedAgentPath = $agentFileName -replace '[\s.]+$', ''
    $siblingPs1 = [System.IO.Path]::ChangeExtension([System.IO.Path]::GetFullPath($normalizedAgentPath), "ps1")
    if (Test-Path -LiteralPath $siblingPs1 -PathType Leaf) {
      $agentFileName = Resolve-PowerShellHost
      $agentPrefixArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $siblingPs1)
      $isPs1Shim = $true
    }
  }
}

# Shims launch under -NoProfile, so the parent session's native
# argument-passing setting says nothing about the shim host. Infer Legacy
# native argument passing from the resolved host executable itself:
# powershell.exe (5.1) is always Legacy; pwsh >= 7.3 defaults to Standard.
function Test-LegacyNativeArgumentPassing {
  param([string]$HostExe)
  if ([string]::IsNullOrWhiteSpace($HostExe)) { return $true }
  $hostExeName = [System.IO.Path]::GetFileName($HostExe)
  if ($hostExeName -imatch '^powershell(\.exe)?$') { return $true }
  try {
    $version = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($HostExe)
    $major = [int]$version.ProductMajorPart
    $minor = [int]$version.ProductMinorPart
    if ($major -gt 7 -or ($major -eq 7 -and $minor -ge 3)) { return $false }
  } catch { }
  return $true
}

# Under Legacy native argument passing, forwarding $args from a .ps1 shim to
# a native executable re-parses double quotes/spaces. Fail closed when the
# prompt is not placed after '--' (agy/gemini/custom) or any ExtraArgs token
# or the model could be re-split before the separator.
if ($isPs1Shim) {
  $usesLegacyNativeArgs = Test-LegacyNativeArgumentPassing $agentFileName
  if ($usesLegacyNativeArgs) {
    $riskyReason = $null
    if ($AgentType -in @("agy", "gemini", "custom")) {
      $riskyReason = "'$AgentType' does not place '--' before the prompt"
    } elseif ($AgentModel -match '[\s"]') {
      $riskyReason = "the model argument contains whitespace or quotes"
    } else {
      foreach ($extraArg in $ExtraArgs) {
        if ($extraArg -match '[\s"]') {
          $riskyReason = "an AUDIT_AGENT_ARGS token contains whitespace or quotes"
          break
        }
      }
    }
    if ($riskyReason) {
      [Console]::Error.WriteLine("Cannot safely invoke .ps1 agent shim for '$AgentType' under Windows PowerShell 5.1 / Legacy native argument passing because $riskyReason. To fix, run under PowerShell 7.3+ (pwsh) or point AUDIT_AGENT_BIN at a native executable.")
      exit 2
    }
  }
}

$isCmdShim = $agentFileName -imatch '\.(cmd|bat)[\s.]*$'
$psi = [System.Diagnostics.ProcessStartInfo]::new()
$psi.FileName = $agentFileName
$formattedArgs = ($agentPrefixArgs + $CmdArgs) | ForEach-Object {
  if ($isCmdShim) { ConvertTo-CmdArgument $_ } else { ConvertTo-NativeArgument $_ }
}
$psi.Arguments = $formattedArgs -join ' '
$psi.UseShellExecute = $false
$psi.WorkingDirectory = (Get-Location).Path
foreach ($entry in $InertFilterEnv.GetEnumerator()) {
  $psi.EnvironmentVariables[$entry.Key] = $entry.Value
}
try {
  $proc = [System.Diagnostics.Process]::Start($psi)
} catch [System.ComponentModel.Win32Exception], [System.InvalidOperationException] {
  [Console]::Error.WriteLine("Cannot start agent '$AgentBin': $($_.Exception.Message)")
  exit 127
}
$proc.WaitForExit()
$agentExitCode = $proc.ExitCode
$proc.Dispose()
exit $agentExitCode
} finally {
  Remove-Item -LiteralPath $InertHooksDir -Recurse -Force -ErrorAction SilentlyContinue
}
