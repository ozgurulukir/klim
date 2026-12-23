# frozen_string_literal: true

require "json"

module AuditManager
  # Drafts a linear chain (and optional suggested_new_jobs for missing steps) via AgentDrafter.
  # Read-only: never writes files or persists jobs/chains; returns a normalized draft for user approval.
  class ChainDrafter
    DEFAULT_TIMEOUT_SEC = AgentDrafter::DEFAULT_TIMEOUT_SEC

    def initialize(config: Config.new, agent_drafter: nil)
      @config = config
      @config.bootstrap!
      @job_store = JobStore.new(@config)
      @agent_drafter = agent_drafter || AgentDrafter.new(config: @config)
    end

    def draft(intent:, agent_type: nil, agent_args: nil, timeout_sec: DEFAULT_TIMEOUT_SEC)
      clean_intent = intent.to_s.strip
      if clean_intent.empty?
        raise ValidationError, "Cannot draft chain because intent is empty. To fix, describe what you want the chain to do."
      end

      chosen_agent = @agent_drafter.resolve_agent(agent_type)
      jobs = @job_store.all
      if @config.dry_run?
        return build_dry_run_response(clean_intent, chosen_agent, jobs)
      end

      prompt = build_draft_prompt(clean_intent, jobs)
      res = @agent_drafter.request_json(
        prompt: prompt,
        agent_type: chosen_agent,
        fence_tag: "klim-chain-draft",
        agent_args: agent_args.to_s.strip,
        timeout_sec: timeout_sec
      )
      unless res[:ok]
        out = { "ok" => false, "error" => res[:error] }
        out["raw_excerpt"] = res[:raw_excerpt] if res[:raw_excerpt]
        return out
      end

      normalize_response(res[:parsed], chosen_agent, jobs)
    end

    private

    def build_draft_prompt(intent, jobs)
      jobs_catalog = jobs.map do |j|
        {
          "id" => j["id"],
          "name" => j["name"],
          "agent_type" => j["agent_type"],
          "repo_dir" => j["repo_dir"],
          "enabled" => j["enabled"]
        }
      end
      default_repo = @job_store.default_repo_dir
      installed_agents = AgentRegistry.all_with_status.select { |a| a["installed"] }.map { |a| a["id"] }

      <<~PROMPT
        You are helping configure a linear job chain in Klim (following the `klim` skill and `chains.json` contract).
        DO NOT read, modify, or create any files. Respond ONLY with a single fenced `json klim-chain-draft` block.

        User Intent:
        #{intent}

        Available Existing Jobs in Klim:
        #{JSON.pretty_generate(jobs_catalog)}

        Installed Local Agents: #{installed_agents.join(", ")}
        Default Target Repo: #{default_repo}

        Rules:
        - `id`: lowercase slug matching `[a-z0-9][a-z0-9_-]{0,63}`.
        - `name`: clear short display name.
        - `description`: 1 sentence describing the workflow.
        - `steps`: ordered array of job IDs for the chain. Reuse existing job IDs whenever they match.
        - `suggested_new_jobs`: if the user's intent requires step(s) that do NOT exist in Available Existing Jobs (e.g., a 2nd-opinion reviewer, an isolated `worktree_write` fix step, or an action-plan step), define those new jobs here and include their `id` in `steps`. Use `"workspace_mode": "worktree_autonomous"` ONLY for steps where the user explicitly asks for remote push/PR/merge automation; use `"workspace_mode": "worktree_write"` for local code edits; otherwise `"#{Config::DEFAULT_WORKSPACE_MODE}"`. Otherwise return `[]`.
        - `cron_expr`: 5-field cron expression if the user asked for a schedule, otherwise "".
        - `handoff_mode`: "strict" if the user asked for strict JSON validation, otherwise "#{Config::DEFAULT_HANDOFF_MODE}".
        - `stop_on_error`: #{Config::DEFAULT_CHAIN_STOP_ON_ERROR} (default) unless user explicitly wants to continue on error.
        - `enabled`: #{Config::DEFAULT_CHAIN_ENABLED} unless user wants it paused/disabled.
        - `notes`: concise note for the user (in the same language as User Intent).

        Output format:
        ```json klim-chain-draft
        {
          "id": "example-chain",
          "name": "Example Chain",
          "description": "Short description",
          "steps": ["existing-job-1", "new-review-step"],
          "suggested_new_jobs": [
            {
              "id": "new-review-step",
              "name": "Second Opinion Review",
              "repo_dir": "#{default_repo}",
              "agent_type": "opencode",
              "agent_args": "",
              "audit_prompt": "READ-ONLY 2nd opinion: review previous step findings and prioritize actions.",
              "timeout_sec": #{Config::DEFAULT_TIMEOUT_SEC}
            }
          ],
          "cron_expr": "",
          "handoff_mode": "#{Config::DEFAULT_HANDOFF_MODE}",
          "stop_on_error": #{Config::DEFAULT_CHAIN_STOP_ON_ERROR},
          "enabled": #{Config::DEFAULT_CHAIN_ENABLED},
          "notes": ""
        }
        ```
      PROMPT
    end

    def normalize_response(parsed, agent_type, jobs)
      existing_ids = jobs.map { |j| j["id"] }
      default_repo = @job_store.default_repo_dir

      suggested_jobs = normalize_suggested_jobs(parsed["suggested_new_jobs"], existing_ids, default_repo)
      suggested_ids = suggested_jobs.map { |j| j["id"] }
      known_ids = existing_ids + suggested_ids

      raw_steps = Array(parsed["steps"]).map { |s| s.to_s.strip }.reject(&:empty?)
      planned_steps = raw_steps.select { |id| known_ids.include?(id) }
      existing_steps = raw_steps.select { |id| existing_ids.include?(id) }
      missing_steps = raw_steps.reject { |id| known_ids.include?(id) }.uniq

      existing_steps = [existing_ids.first] if existing_steps.empty? && suggested_jobs.empty? && !existing_ids.empty?
      planned_steps = existing_steps if planned_steps.empty?

      slug = @agent_drafter.slugify(parsed["id"].to_s)
      slug = "ai-draft-chain" if slug.empty?

      handoff = parsed["handoff_mode"].to_s.strip
      handoff = Config::DEFAULT_HANDOFF_MODE unless ChainStore::ALLOWED_HANDOFF_MODES.include?(handoff)

      draft = {
        "id" => slug,
        "name" => parsed["name"].to_s.strip.empty? ? slug : parsed["name"].to_s.strip,
        "description" => parsed["description"].to_s.strip,
        "steps" => existing_steps,
        "planned_steps" => planned_steps,
        "cron_expr" => parsed["cron_expr"].to_s.strip,
        "handoff_mode" => handoff,
        "stop_on_error" => parsed.key?("stop_on_error") ? (parsed["stop_on_error"] != false) : Config::DEFAULT_CHAIN_STOP_ON_ERROR,
        "enabled" => parsed.key?("enabled") ? (parsed["enabled"] != false) : Config::DEFAULT_CHAIN_ENABLED
      }

      {
        "ok" => true,
        "agent_type" => agent_type,
        "draft" => draft,
        "suggested_new_jobs" => suggested_jobs,
        "missing_steps" => missing_steps,
        "notes" => parsed["notes"].to_s.strip
      }
    end

    def normalize_suggested_jobs(raw_list, existing_ids, default_repo)
      seen = {}
      Array(raw_list).filter_map do |item|
        next unless item.is_a?(Hash)

        id = @agent_drafter.slugify(item["id"].to_s)
        next if id.empty? || existing_ids.include?(id) || seen[id]

        agent = item["agent_type"].to_s.strip
        agent = @config.default_agent_type unless AgentRegistry.valid?(agent)
        repo = item["repo_dir"].to_s.strip
        repo = default_repo if repo.empty?
        timeout = AgentDrafter.timeout_sec_value(item["timeout_sec"])
        timeout = Config::DEFAULT_TIMEOUT_SEC unless timeout.between?(Config::MIN_TIMEOUT_SEC, Config::MAX_TIMEOUT_SEC)
        prompt = item["audit_prompt"].to_s.strip
        next if prompt.empty?

        # Only claim the id once the suggestion survives every rejection guard.
        seen[id] = true
        workspace_mode = item["workspace_mode"].to_s.strip
        workspace_mode = Config::DEFAULT_WORKSPACE_MODE unless JobStore::ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

        {
          "id" => id,
          "name" => item["name"].to_s.strip.empty? ? id : item["name"].to_s.strip,
          "repo_dir" => repo,
          "workspace_mode" => workspace_mode,
          "agent_type" => agent,
          "agent_bin" => @config.default_agent_bin_for(agent),
          "agent_model" => item["agent_model"].to_s.strip,
          "agent_args" => validated_draft_args(item["agent_args"]),
          "source_type" => Config::DEFAULT_SOURCE_TYPE,
          "audit_prompt" => prompt,
          "timeout_sec" => timeout,
          "cron_expr" => "",
          "enabled" => false
        }
      end
    end

    def validated_draft_args(raw)
      AuditManager::AgentDrafter.validate_draft_agent_args!(raw)
      raw.to_s.strip
    end

    def build_dry_run_response(intent, agent_type, jobs)
      first_id = jobs.first&.dig("id")
      default_repo = @job_store.default_repo_dir
      steps = first_id ? [first_id] : []
      suggested = []
      planned = steps.dup

      if intent.match?(/2nd|second|2\.|görüş|review/i)
        new_id = "second-opinion-review"
        unless jobs.any? { |j| j["id"] == new_id }
          suggested << {
            "id" => new_id,
            "name" => "Second Opinion Review",
            "repo_dir" => default_repo,
            "workspace_mode" => Config::DEFAULT_WORKSPACE_MODE,
            "agent_type" => "opencode",
            "agent_bin" => @config.default_agent_bin_for("opencode"),
            "agent_model" => "",
            "agent_args" => "--pure",
            "source_type" => Config::DEFAULT_SOURCE_TYPE,
            "audit_prompt" => "READ-ONLY 2nd opinion: review previous step findings and prioritize actions.",
            "timeout_sec" => Config::DEFAULT_TIMEOUT_SEC,
            "cron_expr" => "",
            "enabled" => false
          }
          planned << new_id
        end
      end

      {
        "ok" => true,
        "agent_type" => agent_type,
        "draft" => {
          "id" => @agent_drafter.prefixed_slug("draft", intent, max_len: 24),
          "name" => "Draft: #{intent[0, 48]}",
          "description" => intent[0, 140],
          "steps" => steps,
          "planned_steps" => planned,
          "cron_expr" => intent.match?(/03:00|3:00|gece|nightly/i) ? "0 3 * * *" : "",
          "handoff_mode" => intent.match?(/strict/i) ? "strict" : Config::DEFAULT_HANDOFF_MODE,
          "stop_on_error" => Config::DEFAULT_CHAIN_STOP_ON_ERROR,
          "enabled" => Config::DEFAULT_CHAIN_ENABLED
        },
        "suggested_new_jobs" => suggested,
        "missing_steps" => [],
        "notes" => "Dry-run draft generated without calling external agent."
      }
    end
  end
end
