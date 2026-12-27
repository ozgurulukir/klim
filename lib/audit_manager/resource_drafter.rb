# frozen_string_literal: true

require "json"

module AuditManager
  # Uses the shared AgentDrafter seam to draft jobs, prompts, and wrapper scripts on the fly.
  # Read-only: never writes files or persists resources; returns normalized JSON for form autofill.
  class ResourceDrafter
    DEFAULT_TIMEOUT_SEC = AgentDrafter::DEFAULT_TIMEOUT_SEC

    def initialize(config: Config.new, agent_drafter: nil)
      @config = config
      @config.bootstrap!
      @job_store = JobStore.new(@config)
      @script_store = ScriptStore.new(@config)
      @agent_drafter = agent_drafter || AgentDrafter.new(config: @config)
    end

    def draft_job(intent:, agent_type: nil, agent_args: nil, timeout_sec: nil)
      execute_draft(
        kind: "job",
        intent: intent,
        agent_type: agent_type,
        agent_args: agent_args,
        timeout_sec: timeout_sec,
        fence_tag: "klim-job-draft",
        default_repo: -> { @job_store.default_repo_dir },
        dry_run: ->(clean, chosen, repo) { dry_run_job(clean, chosen, repo) },
        build_prompt: ->(clean, chosen, repo) { build_job_prompt(clean, chosen, repo) },
        normalize: ->(parsed, chosen, repo) { normalize_job_draft(parsed, chosen, repo) }
      )
    end

    def draft_prompt(intent:, agent_type: nil, agent_args: nil, timeout_sec: nil)
      execute_draft(
        kind: "prompt",
        intent: intent,
        agent_type: agent_type,
        agent_args: agent_args,
        timeout_sec: timeout_sec,
        fence_tag: "klim-prompt-draft",
        dry_run: ->(clean, chosen, _repo) { dry_run_prompt(clean, chosen) },
        build_prompt: ->(clean, _chosen, _repo) { build_prompt_template_prompt(clean) },
        normalize: ->(parsed, chosen, _repo) { normalize_prompt_draft(parsed, chosen) }
      )
    end

    def draft_script(intent:, agent_type: nil, agent_args: nil, timeout_sec: nil)
      execute_draft(
        kind: "script",
        intent: intent,
        agent_type: agent_type,
        agent_args: agent_args,
        timeout_sec: timeout_sec,
        fence_tag: "klim-script-draft",
        dry_run: ->(clean, chosen, _repo) { dry_run_script(clean, chosen) },
        build_prompt: ->(clean, _chosen, _repo) { build_script_prompt(clean) },
        normalize: ->(parsed, chosen, _repo) { normalize_script_draft(parsed, chosen) }
      )
    end

    private

    def execute_draft(kind:, intent:, agent_type:, agent_args:, timeout_sec:, fence_tag:, dry_run:, build_prompt:, normalize:, default_repo: nil)
      clean = require_intent!(intent, kind)
      chosen = @agent_drafter.resolve_agent(agent_type)
      repo = default_repo&.call
      return dry_run.call(clean, chosen, repo) if @config.dry_run?

      res = @agent_drafter.request_json(
        prompt: build_prompt.call(clean, chosen, repo),
        agent_type: chosen,
        fence_tag: fence_tag,
        agent_args: agent_args.to_s.strip,
        timeout_sec: timeout_sec
      )
      return error_response(res) unless res[:ok]

      normalize.call(res[:parsed], chosen, repo)
    end

    def build_job_prompt(clean, chosen, default_repo)
      installed = AgentRegistry.all_with_status.select { |a| a["installed"] }.map { |a| a["id"] }
      <<~PROMPT
        You are helping configure a Klim coding-agent job (following the `klim` skill and `jobs.json` contract).
        DO NOT read, modify, or create any files. Respond ONLY with a single fenced `json klim-job-draft` block.

        User Intent:
        #{clean}

        Installed Local Agents: #{installed.join(", ")}
        Default Target Repo: #{default_repo}

        Rules:
        - `id`: lowercase slug matching `[a-z0-9][a-z0-9_-]{0,63}`.
        - `name`: clear short display name.
        - `agent_type`: one of #{AgentRegistry::ALLOWED_IDS.join(", ")} (prefer installed agents).
        - `agent_model`: optional model string or "".
        - `agent_args`: optional extra CLI flags or "".
        - `repo_dir`: local repository path if mentioned, otherwise "#{default_repo}".
        - `workspace_mode`: "worktree_autonomous" ONLY if the user explicitly asks to push to a remote or open/update/merge PRs; "worktree_write" if the user asks to fix, implement, edit, refactor, or write code locally; otherwise "#{Config::DEFAULT_WORKSPACE_MODE}".
        - `cron_expr`: 5-field cron expression (default "#{Config::DEFAULT_CRON_EXPR}" if schedule not mentioned).
        - `timeout_sec`: integer between #{Config::MIN_TIMEOUT_SEC} and #{Config::MAX_TIMEOUT_SEC} (default #{Config::DEFAULT_TIMEOUT_SEC}).
        - `enabled`: true unless user wants it paused/disabled.
        - `audit_prompt`: well-structured Markdown-producing prompt matching the user's intent. If `workspace_mode` is "worktree_autonomous", instruct the agent to work in the isolated `klim/...` branch and push/manage PRs only on that branch (never force-push or push directly to `main`/`master`). If `workspace_mode` is "worktree_write", instruct the agent to implement fixes and run tests inside the isolated Git worktree (never `git push`). If `workspace_mode` is "#{Config::DEFAULT_WORKSPACE_MODE}", keep it strictly READ-ONLY.
        - `notes`: 1 short sentence for the user in the same language as User Intent (mention isolated `klim/...` worktree branch when `worktree_write` is selected).

        ```json klim-job-draft
        {
          "id": "example-audit",
          "name": "Example Audit",
          "agent_type": "#{chosen}",
          "agent_model": "",
          "agent_args": "",
          "repo_dir": "#{default_repo}",
          "workspace_mode": "#{Config::DEFAULT_WORKSPACE_MODE}",
          "cron_expr": "#{Config::DEFAULT_CRON_EXPR}",
          "timeout_sec": #{Config::DEFAULT_TIMEOUT_SEC},
          "enabled": true,
          "audit_prompt": "Perform a READ-ONLY check...",
          "notes": ""
        }
        ```
      PROMPT
    end

    def validated_draft_args(raw, agent_type)
      AuditManager::AgentDrafter.validate_draft_agent_args!(raw, agent_type: agent_type)
      raw.to_s.strip
    end

    def normalize_job_draft(p, chosen, default_repo)
      slug = @agent_drafter.slugify(p["id"].to_s)
      slug = "ai-draft-job" if slug.empty?
      target_agent = p["agent_type"].to_s.strip
      target_agent = chosen unless AgentRegistry.valid?(target_agent)
      timeout = AgentDrafter.timeout_sec_value(p["timeout_sec"])
      timeout = Config::DEFAULT_TIMEOUT_SEC unless timeout.between?(Config::MIN_TIMEOUT_SEC, Config::MAX_TIMEOUT_SEC)
      repo = p["repo_dir"].to_s.strip
      repo = default_repo if repo.empty?
      workspace_mode = p["workspace_mode"].to_s.strip
      workspace_mode = Config::DEFAULT_WORKSPACE_MODE unless JobStore::ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "id" => slug,
          "name" => p["name"].to_s.strip.empty? ? slug : p["name"].to_s.strip,
          "agent_type" => target_agent,
          "agent_bin" => @config.default_agent_bin_for(target_agent),
          "agent_model" => p["agent_model"].to_s.strip,
          "agent_args" => validated_draft_args(p["agent_args"], target_agent),
          "repo_dir" => repo,
          "workspace_mode" => workspace_mode,
          "cron_expr" => p["cron_expr"].to_s.strip.empty? ? Config::DEFAULT_CRON_EXPR : p["cron_expr"].to_s.strip,
          "timeout_sec" => timeout,
          "enabled" => p.key?("enabled") ? (p["enabled"] != false) : true,
          "audit_prompt" => p["audit_prompt"].to_s.strip
        },
        "notes" => p["notes"].to_s.strip
      }
    end

    def build_prompt_template_prompt(clean)
      <<~PROMPT
        You are helping author a reusable prompt template for Klim's Prompt Library (`prompts.json`).
        DO NOT read, modify, or create any files. Respond ONLY with a single fenced `json klim-prompt-draft` block.

        User Intent:
        #{clean}

        Rules:
        - `id`: lowercase slug matching `[a-z0-9][a-z0-9_-]{0,63}`.
        - `title`: concise human-readable title.
        - `description`: 1-sentence summary of when to use this prompt.
        - `content`: clean, reusable, READ-ONLY prompt template requesting structured Markdown output (summary table, findings, prioritized actions).
        - `notes`: 1 short sentence for the user in the same language as User Intent.

        ```json klim-prompt-draft
        {
          "id": "example-prompt",
          "title": "Example Prompt",
          "description": "Short description.",
          "content": "Perform a READ-ONLY check...",
          "notes": ""
        }
        ```
      PROMPT
    end

    def normalize_prompt_draft(p, chosen)
      slug = @agent_drafter.slugify(p["id"].to_s)
      slug = "ai-draft-prompt" if slug.empty?

      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "id" => slug,
          "title" => p["title"].to_s.strip.empty? ? slug : p["title"].to_s.strip,
          "description" => p["description"].to_s.strip,
          "content" => p["content"].to_s.strip
        },
        "notes" => p["notes"].to_s.strip
      }
    end

    def build_script_prompt(clean)
      ext = @config.default_script_ext
      is_ps1 = ext.to_s.downcase == ".ps1"
      shell_rule =
        if is_ps1
          "Must be valid PowerShell compatible with Windows PowerShell 5.1 and PowerShell 7+ (`$ErrorActionPreference = \"Stop\"`)."
        else
          "Must start with `#!/usr/bin/env bash` and `set -euo pipefail`."
        end
      example_content = is_ps1 ? "$ErrorActionPreference = \"Stop\"\n..." : "#!/usr/bin/env bash\nset -euo pipefail\n..."
      # The example is interpolated into a JSON block below: quote it as JSON so
      # inner quotes/newlines cannot produce an unparseable prompt example.
      example_content_json = JSON.generate(example_content)

      <<~PROMPT
        You are helping author a safe, READ-ONLY #{is_ps1 ? "PowerShell" : "Bash"} wrapper script for Klim's Script Library.
        DO NOT read, modify, or create any files. Respond ONLY with a single fenced `json klim-script-draft` block.

        User Intent:
        #{clean}

        Klim Script Contract:
        - Working directory is target `repo_dir`.
        - Available env vars: `AUDIT_JOB_ID`, `AUDIT_JOB_NAME`, `AUDIT_REPO_DIR`, `AUDIT_AGENT_TYPE`, `AUDIT_AGENT_BIN`, `AUDIT_AGENT_MODEL`, `AUDIT_AGENT_ARGS`, `AUDIT_PROMPT` (and optional `KLIM_CHAIN_INPUT_FILE`, `KLIM_PREV_REPORT_FILE` inside chains).
        - Output Markdown to `stdout` (saved as the report); exit 0 on success.
        - #{shell_rule}
        - Must be READ-ONLY against target repo (never delete/modify files or run git reset/clean/commit).

        Rules:
        - `name`: lowercase filename slug without `#{ext}` matching `[a-z0-9][a-z0-9_-]{0,63}`.
        - `content`: full valid #{is_ps1 ? "PowerShell" : "Bash"} script string.
        - `notes`: 1 short sentence for the user in the same language as User Intent.

        ```json klim-script-draft
        {
          "name": "example-wrapper",
          "content": #{example_content_json},
          "notes": ""
        }
        ```
      PROMPT
    end

    def normalize_script_draft(p, chosen)
      slug = @agent_drafter.slugify(p["name"].to_s.sub(/\.(sh|ps1)\z/i, ""))
      slug = "ai-draft-script" if slug.empty?
      content = p["content"].to_s
      ext = @config.default_script_ext

      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "name" => slug,
          "content" => content
        },
        "syntax" => @script_store.check_syntax(content, ext: ext),
        "notes" => p["notes"].to_s.strip
      }
    end

    def require_intent!(intent, kind)
      clean = intent.to_s.strip
      if clean.empty?
        raise ValidationError, "Cannot draft #{kind} because intent is empty. To fix, describe what you want to create."
      end

      clean
    end

    def error_response(res)
      out = { "ok" => false, "error" => res[:error] }
      out["raw_excerpt"] = res[:raw_excerpt] if res[:raw_excerpt]
      out
    end

    def dry_run_job(intent, chosen, default_repo)
      slug = @agent_drafter.prefixed_slug("draft", intent, max_len: 24)
      is_write = intent.match?(/fix|implement|refactor|düzelt|duzelt|implemente|yaz/i)
      mode = is_write ? "worktree_write" : Config::DEFAULT_WORKSPACE_MODE
      prompt_body =
        if is_write
          "Work inside the isolated Git worktree to: #{intent}\n\nRun relevant tests and output a concise Markdown summary of changes."
        else
          "Perform a READ-ONLY check: #{intent}\n\nOutput a structured Markdown report."
        end
      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "id" => slug,
          "name" => "Draft: #{intent[0, 48]}",
          "agent_type" => chosen,
          "agent_bin" => @config.default_agent_bin_for(chosen),
          "agent_model" => "",
          "agent_args" => "",
          "repo_dir" => default_repo,
          "workspace_mode" => mode,
          "cron_expr" => intent.match?(/09:00|9:00|pazartesi|monday/i) ? "0 9 * * 1" : Config::DEFAULT_CRON_EXPR,
          "timeout_sec" => Config::DEFAULT_TIMEOUT_SEC,
          "enabled" => true,
          "audit_prompt" => prompt_body
        },
        "notes" => "Dry-run job draft generated without calling external agent."
      }
    end

    def dry_run_prompt(intent, chosen)
      slug = @agent_drafter.prefixed_slug("prompt", intent, max_len: 24)
      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "id" => slug,
          "title" => "Draft: #{intent[0, 48]}",
          "description" => intent[0, 140],
          "content" => "Perform a READ-ONLY audit focused on:\n- #{intent}\n\nOutput:\n# Summary\n## Findings\n## Action Items"
        },
        "notes" => "Dry-run prompt draft generated without calling external agent."
      }
    end

    def dry_run_bash_script(intent)
      # Collapse CR/LF first so the intent cannot break out of its line, then
      # build a true single-quoted literal (' needs the bash '\'' escape) and
      # interpolate only the variable, mirroring dry_run_powershell_script.
      flat_intent = intent.to_s.gsub(/[\r\n]+/, " ")
      quoted_intent = "'#{flat_intent.gsub("'") { "'\\''" }}'"
      <<~SH
        #!/usr/bin/env bash
        set -euo pipefail

        Intent=#{quoted_intent}

        echo "# Wrapper Report (${AUDIT_JOB_ID:-local})"
        echo "- Repo: ${AUDIT_REPO_DIR:-$(pwd)}"
        echo "- Branch: $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo N/A)"
        echo "- Intent: $Intent"
      SH
    end

    def dry_run_powershell_script(intent)
      # Collapse CR/LF first so the intent cannot break out of its line, then
      # build a true single-quoted literal (only ' needs doubling, no
      # interpolation of $(...), $var, backtick, or "). Assign it to a
      # variable on its own line and interpolate only the variable, mirroring
      # the $RepoDir/$JobName assignment style in ScriptStore templates.
      flat_intent = intent.to_s.gsub(/[\r\n]+/, " ")
      quoted_intent = "'#{flat_intent.gsub("'", "''")}'"
      <<~PS1
        $ErrorActionPreference = "Stop"
        $Intent = #{quoted_intent}

        Write-Output "# Wrapper Report ($($env:AUDIT_JOB_ID -as [string] | ForEach-Object { if ($_) { $_ } else { 'local' } }))"
        Write-Output "- Repo: $(if ($env:AUDIT_REPO_DIR) { $env:AUDIT_REPO_DIR } else { (Get-Location).Path })"
        Write-Output "- Branch: $(git rev-parse --abbrev-ref HEAD 2>$null; if ($LASTEXITCODE -ne 0) { 'N/A' })"
        Write-Output "- Intent: $Intent"
      PS1
    end

    def dry_run_script(intent, chosen)
      slug = @agent_drafter.prefixed_slug("script", intent, max_len: 24)
      ext = @config.default_script_ext
      content = ext.to_s.downcase == ".ps1" ? dry_run_powershell_script(intent) : dry_run_bash_script(intent)
      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "name" => slug,
          "content" => content
        },
        "syntax" => @script_store.check_syntax(content, ext: ext),
        "notes" => "Dry-run script draft generated without calling external agent."
      }
    end
  end
end
