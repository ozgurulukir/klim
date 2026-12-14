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

    def draft_job(intent:, agent_type: nil, agent_args: nil, timeout_sec: DEFAULT_TIMEOUT_SEC)
      clean = require_intent!(intent, "job")
      chosen = @agent_drafter.resolve_agent(agent_type)
      default_repo = @job_store.all.first&.dig("repo_dir") || Dir.pwd

      if ENV["AUDIT_DRY_RUN"] == "1"
        return dry_run_job(clean, chosen, default_repo)
      end

      installed = AgentRegistry.all_with_status.select { |a| a["installed"] }.map { |a| a["id"] }
      prompt = <<~PROMPT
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
        - `workspace_mode`: "worktree_write" ONLY if the user explicitly asks to fix, implement, edit, refactor, or write code; otherwise "read_only".
        - `cron_expr`: 5-field cron expression (default "0 2 * * *" if schedule not mentioned).
        - `timeout_sec`: integer between 30 and 3600 (default 300).
        - `enabled`: true unless user wants it paused/disabled.
        - `audit_prompt`: well-structured Markdown-producing prompt matching the user's intent. If `workspace_mode` is "worktree_write", instruct the agent to implement fixes and run tests inside the isolated Git worktree (never `git push`). If `workspace_mode` is "read_only", keep it strictly READ-ONLY.
        - `notes`: 1 short sentence for the user in the same language as User Intent (mention isolated `klim/...` worktree branch when `worktree_write` is selected).

        ```json klim-job-draft
        {
          "id": "example-audit",
          "name": "Example Audit",
          "agent_type": "#{chosen}",
          "agent_model": "",
          "agent_args": "",
          "repo_dir": "#{default_repo}",
          "workspace_mode": "read_only",
          "cron_expr": "0 2 * * *",
          "timeout_sec": 300,
          "enabled": true,
          "audit_prompt": "Perform a READ-ONLY check...",
          "notes": ""
        }
        ```
      PROMPT

      res = @agent_drafter.request_json(
        prompt: prompt,
        agent_type: chosen,
        fence_tag: "klim-job-draft",
        agent_args: agent_args.to_s.strip,
        timeout_sec: timeout_sec
      )
      return error_response(res) unless res[:ok]

      p = res[:parsed]
      slug = @agent_drafter.slugify(p["id"].to_s)
      slug = "ai-draft-job" if slug.empty?
      target_agent = p["agent_type"].to_s.strip
      target_agent = chosen unless AgentRegistry.valid?(target_agent)
      timeout = p["timeout_sec"].to_i
      timeout = Config::DEFAULT_TIMEOUT_SEC unless timeout.between?(1, 86_400)
      repo = p["repo_dir"].to_s.strip
      repo = default_repo if repo.empty?
      workspace_mode = p["workspace_mode"].to_s.strip
      workspace_mode = "read_only" unless JobStore::ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "id" => slug,
          "name" => p["name"].to_s.strip.empty? ? slug : p["name"].to_s.strip,
          "agent_type" => target_agent,
          "agent_bin" => AgentRegistry.default_bin_for(target_agent),
          "agent_model" => p["agent_model"].to_s.strip,
          "agent_args" => p["agent_args"].to_s.strip,
          "repo_dir" => repo,
          "workspace_mode" => workspace_mode,
          "cron_expr" => p["cron_expr"].to_s.strip.empty? ? Config::DEFAULT_CRON_EXPR : p["cron_expr"].to_s.strip,
          "timeout_sec" => timeout,
          "enabled" => p.key?("enabled") ? (p["enabled"] != false) : true,
          "audit_prompt" => p["audit_prompt"].to_s.strip.empty? ? @config.default_audit_prompt : p["audit_prompt"].to_s.strip
        },
        "notes" => p["notes"].to_s.strip
      }
    end

    def draft_prompt(intent:, agent_type: nil, agent_args: nil, timeout_sec: DEFAULT_TIMEOUT_SEC)
      clean = require_intent!(intent, "prompt")
      chosen = @agent_drafter.resolve_agent(agent_type)

      if ENV["AUDIT_DRY_RUN"] == "1"
        return dry_run_prompt(clean, chosen)
      end

      prompt = <<~PROMPT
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

      res = @agent_drafter.request_json(
        prompt: prompt,
        agent_type: chosen,
        fence_tag: "klim-prompt-draft",
        agent_args: agent_args.to_s.strip,
        timeout_sec: timeout_sec
      )
      return error_response(res) unless res[:ok]

      p = res[:parsed]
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

    def draft_script(intent:, agent_type: nil, agent_args: nil, timeout_sec: DEFAULT_TIMEOUT_SEC)
      clean = require_intent!(intent, "script")
      chosen = @agent_drafter.resolve_agent(agent_type)

      if ENV["AUDIT_DRY_RUN"] == "1"
        return dry_run_script(clean, chosen)
      end

      ext = @config.default_script_ext
      is_ps1 = ext == ".ps1"
      shell_rule =
        if is_ps1
          "Must be valid PowerShell compatible with Windows PowerShell 5.1 and PowerShell 7+ (`$ErrorActionPreference = \"Stop\"`)."
        else
          "Must start with `#!/usr/bin/env bash` and `set -euo pipefail`."
        end
      example_content = is_ps1 ? "$ErrorActionPreference = \"Stop\"\\n..." : "#!/usr/bin/env bash\\nset -euo pipefail\\n..."

      prompt = <<~PROMPT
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
          "content": "#{example_content}",
          "notes": ""
        }
        ```
      PROMPT

      res = @agent_drafter.request_json(
        prompt: prompt,
        agent_type: chosen,
        fence_tag: "klim-script-draft",
        agent_args: agent_args.to_s.strip,
        timeout_sec: timeout_sec
      )
      return error_response(res) unless res[:ok]

      p = res[:parsed]
      slug = @agent_drafter.slugify(p["name"].to_s.sub(/\.(sh|ps1)\z/i, ""))
      slug = "ai-draft-script" if slug.empty?
      content = p["content"].to_s
      syntax = @script_store.check_syntax(content)

      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "name" => slug,
          "content" => content
        },
        "syntax" => syntax,
        "notes" => p["notes"].to_s.strip
      }
    end

    private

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
      slug = "draft-#{@agent_drafter.slugify(intent)[0, 24]}".sub(/-+\z/, "")
      is_write = intent.match?(/fix|implement|refactor|düzelt|duzelt|implemente|yaz/i)
      mode = is_write ? "worktree_write" : "read_only"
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
          "agent_bin" => AgentRegistry.default_bin_for(chosen),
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
      slug = "prompt-#{@agent_drafter.slugify(intent)[0, 24]}".sub(/-+\z/, "")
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

    def dry_run_script(intent, chosen)
      slug = "script-#{@agent_drafter.slugify(intent)[0, 24]}".sub(/-+\z/, "")
      content = <<~SH
        #!/usr/bin/env bash
        set -euo pipefail

        echo "# Wrapper Report (${AUDIT_JOB_ID:-local})"
        echo "- Repo: ${AUDIT_REPO_DIR:-$(pwd)}"
        echo "- Branch: $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo N/A)"
        echo "- Intent: #{intent.gsub('"', "'")}"
      SH
      {
        "ok" => true,
        "agent_type" => chosen,
        "draft" => {
          "name" => slug,
          "content" => content
        },
        "syntax" => @script_store.check_syntax(content),
        "notes" => "Dry-run script draft generated without calling external agent."
      }
    end
  end
end
