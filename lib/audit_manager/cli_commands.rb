# frozen_string_literal: true

require "json"
require "optparse"

module AuditManager
  # Subcommand handlers for AuditManager::CLI.
  module CLICommands
    private

    # Shared factory for every subcommand parser: keeps integer options decimal
    # (OptionParser's built-in Integer accepts octal/hex such as 010 or 0x10)
    # and replaces the officious --version/-v handler, which otherwise prints
    # "klim: version unknown" and exits 1 on subcommands.
    def build_option_parser(banner)
      OptionParser.new do |o|
        o.banner = banner
        o.accept(Integer, /\A\d+\z/) { |value| Integer(value, 10) }
        o.on("-v", "--version") do
          raise ValidationError,
                "Cannot use --version with this command. To fix, run 'klim version' or 'klim --version'."
        end
        yield o if block_given?
      end
    end

    def cmd_run(args)
      opts = { all: false, dry_run: false, fetch: false, require_clean: false, json: false }
      parser = build_option_parser("Usage: klim run [JOB_ID] [--all] [--dry-run] [--fetch] [--require-clean] [--json]") do |o|
        o.on("-a", "--all", "Run all enabled jobs") { opts[:all] = true }
        o.on("-n", "--dry-run", "Run without invoking the AI agent or custom scripts (AUDIT_DRY_RUN=1)") { opts[:dry_run] = true }
        o.on("--fetch", "Fetch origin before resolving the worktree base (KLIM_FETCH_BEFORE_RUN=1)") { opts[:fetch] = true }
        o.on("--require-clean", "Refuse worktree runs on dirty trees, non-default branches, or detached HEAD (KLIM_REQUIRE_CLEAN_REPO=1)") { opts[:require_clean] = true }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      unexpected = opts[:all] ? rest : rest.drop(1)
      raise ValidationError, "Unexpected arguments: #{unexpected.join(" ")}" unless unexpected.empty?

      job_id = rest.first

      results = with_dry_run(opts[:dry_run]) do
        with_env("KLIM_FETCH_BEFORE_RUN", "1", enabled: opts[:fetch]) do
          with_env("KLIM_REQUIRE_CLEAN_REPO", "1", enabled: opts[:require_clean]) do
            if job_id && !opts[:all]
              [runner.run_job(job_id)]
            else
              runner.run_all
            end
          end
        end
      end

      if opts[:json]
        results.each { |res| @stdout.puts JSON.generate(res) }
      elsif results.empty?
        @stdout.puts "No enabled jobs to run."
      else
        results.each do |res|
          @stdout.puts format(
            "%-22s %-14s exit=%-3s duration=%ss report=%s",
            res["job_id"],
            res["status"],
            res["exit_code"].nil? ? "-" : res["exit_code"],
            res["duration_sec"],
            res["report_file"] || "-"
          )
        end
      end

      failed = results.any? { |r| %w[error timeout].include?(r["status"]) }
      failed ? 1 : 0
    end

    def cmd_status(args)
      json_mode = parse_json_flag(args, "Usage: klim status [--json]")
      jobs = job_store.all
      summary = history_store.summary
      active_runs = AuditManager::SystemInspector.new(@config).active_runs
      payload = {
        "version" => AuditManager::VERSION,
        "data_dir" => @config.data_dir,
        "jobs_total" => jobs.size,
        "jobs_enabled" => jobs.count { |j| j["enabled"] == true },
        "summary" => summary,
        "active_runs" => active_runs
      }

      if json_mode
        @stdout.puts JSON.pretty_generate(payload)
      else
        @stdout.puts "Klim v#{AuditManager::VERSION} (data: #{@config.data_dir})"
        @stdout.puts "Jobs: #{payload["jobs_enabled"]}/#{payload["jobs_total"]} enabled"
        @stdout.puts format(
          "Runs: total=%d ok=%d error=%d timeout=%d locked=%d interrupted=%d avg=%ss",
          summary["total"], summary["ok"], summary["error"],
          summary["timeout"], summary["skipped_locked"], summary["interrupted"], summary["avg_duration_sec"]
        )
        @stdout.puts "Active Runs: #{active_runs.size}"
        @stdout.puts "Last run: #{summary["last_run_at"] || "never"}"
      end
      0
    end

    def cmd_locks(args)
      opts = { json: false, prune: false }
      parser = build_option_parser("Usage: klim locks [--json] [--prune]") do |o|
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
        o.on("--prune", "Remove unheld (stale) job and chain lock files") { opts[:prune] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      prune_result = opts[:prune] ? prune_stale_locks : { pruned: 0, skipped: 0 }
      entries = AuditManager::SystemInspector.new(@config).lock_entries
      active, stale = entries.partition { |entry| entry["active"] != false }

      if opts[:json]
        payload = { "active" => active, "stale" => stale }
        if opts[:prune]
          payload["pruned"] = prune_result[:pruned]
          payload["skipped"] = prune_result[:skipped]
        end
        @stdout.puts JSON.pretty_generate(payload)
      else
        print_lock_section("Active Locks", active)
        print_lock_section("Stale Locks", stale)
        if opts[:prune]
          message = "Pruned #{prune_result[:pruned]} stale lock(s)."
          message += " Skipped #{prune_result[:skipped]}." if prune_result[:skipped].positive?
          @stdout.puts message
        end
      end
      0
    end

    def prune_stale_locks
      result = { pruned: 0, skipped: 0 }
      AuditManager::SystemInspector.new(@config).lock_entries.each do |entry|
        next unless entry["active"] == false

        if prune_stale_lock_file(entry["lock_file"])
          result[:pruned] += 1
        else
          result[:skipped] += 1
        end
      end
      result
    end

    # Unlink only while holding LOCK_EX | LOCK_NB on the same inode, so a run
    # that claims the lock between the stale probe and prune cannot lose it.
    # On Unix a read-only descriptor is enough for flock; unlink depends on
    # directory permissions, and unprunable entries are skipped cleanly.
    def prune_stale_lock_file(path)
      return false if File.symlink?(path)

      pruned = false
      AtomicFile.with_locked_open(path, readonly: true) do |_file|
        next if File.symlink?(path)

        File.unlink(path)
        pruned = true
      end
      pruned
    rescue SystemCallError
      false
    end

    def print_lock_section(title, entries)
      @stdout.puts "#{title} (#{entries.size}):"
      if entries.empty?
        @stdout.puts "  (none)"
        return
      end

      @stdout.puts format("  %-6s %-22s %s", "KIND", "ID", "LOCK_FILE")
      entries.each do |entry|
        suffix = entry["status"] == "unknown" ? " [unknown]" : ""
        @stdout.puts format("  %-6s %-22s %s%s", entry["kind"], entry["id"], entry["lock_file"], suffix)
      end
    end

    def cmd_version(args)
      opts = { check: false, json: false }
      parser = build_option_parser("Usage: klim version [--check] [--json]") do |o|
        o.on("-c", "--check", "Check RubyGems for a newer release") { opts[:check] = true }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      unless opts[:check]
        if opts[:json]
          @stdout.puts JSON.pretty_generate({ "version" => AuditManager::VERSION })
        else
          @stdout.puts "klim #{AuditManager::VERSION}"
        end
        return 0
      end

      info = update_checker.check!(force: true)
      if opts[:json]
        @stdout.puts JSON.pretty_generate(info)
      else
        @stdout.puts "klim #{AuditManager::VERSION}"
        @stdout.puts "Update: #{format_update_status(info)}"
      end
      0
    end

    def cmd_doctor(args)
      opts = { json: false, no_update_check: false }
      parser = build_option_parser("Usage: klim doctor [--json] [--no-update-check]") do |o|
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
        o.on("--no-update-check", "Skip RubyGems update check") { opts[:no_update_check] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      sched = Scheduler.new(@config)
      update_info = opts[:no_update_check] ? update_checker.cached_status : update_checker.check!(force: false)

      base_report = SystemInspector.new(@config).doctor_report(scheduler: sched)
      installed_agents = base_report["agents"].select { |a| a["installed"] }.map { |a| a["id"] }
      report = base_report.merge(
        "installed_agents" => installed_agents,
        "update" => update_info
      )

      if opts[:json]
        @stdout.puts JSON.pretty_generate(report.except("agents", "installed_agents_count"))
      else
        @stdout.puts "Klim Doctor (v#{report["version"]})"
        @stdout.puts "  Platform:   #{report["platform"]} (#{report["host_os"]})"
        @stdout.puts "  Ruby:       #{report["ruby_version"]}"
        @stdout.puts "  Data dir:   #{report["data_dir"]} (writable: #{report["data_dir_writable"]})"
        @stdout.puts "  Git:        #{report["git_path"] || "missing"}"
        @stdout.puts "  Scheduler:  #{report["scheduler_backend"]} (#{report["scheduler_bin"]}: #{report["scheduler_available"] ? "ok" : "missing"})"
        @stdout.puts "  Agents:     #{installed_agents.empty? ? "none found in PATH" : installed_agents.join(", ")}"
        @stdout.puts "  Update:     #{format_update_status(update_info)}"
      end

      report["data_dir_writable"] ? 0 : 1
    end

    def format_update_status(info)
      case info["status"]
      when "update_available"
        "v#{info["latest_version"]} available (run: #{info["update_command"]})"
      when "up_to_date"
        if UpdateChecker.newer_version?(info["current_version"], info["latest_version"])
          "up to date"
        else
          "up to date (latest: v#{info["latest_version"]})"
        end
      when "disabled"
        "disabled (KLIM_NO_UPDATE_CHECK)"
      when "error"
        "unavailable (#{info["error"]})"
      else
        "not checked"
      end
    end

    def cmd_jobs(args)
      action = args.shift || "list"
      case action
      when "list", "ls" then jobs_list(args)
      when "show"       then jobs_show(args)
      when "create"     then jobs_create(args)
      when "update"     then jobs_update(args)
      when "delete", "rm" then jobs_delete(args)
      when "enable"     then jobs_toggle(args, true)
      when "disable"    then jobs_toggle(args, false)
      else
        raise ValidationError, "Unknown jobs subcommand '#{action}'. Expected: list, show, create, update, delete, enable, disable."
      end
    end

    def jobs_list(args)
      json_mode = parse_json_flag(args, "Usage: klim jobs list [--json]")
      jobs = job_store.all
      if json_mode
        @stdout.puts JSON.pretty_generate(jobs)
      elsif jobs.empty?
        @stdout.puts "No jobs configured."
      else
        @stdout.puts format("%-22s %-8s %-10s %-8s %-16s %s", "ID", "STATE", "AGENT", "SOURCE", "CRON", "REPO")
        jobs.each do |job|
          @stdout.puts format(
            "%-22s %-8s %-10s %-8s %-16s %s",
            job["id"],
            job["enabled"] == true ? "enabled" : "paused",
            job["agent_type"],
            job["source_type"],
            job["cron_expr"].to_s.empty? ? "-" : job["cron_expr"],
            job["repo_dir"]
          )
        end
      end
      0
    end

    def jobs_show(args)
      json_mode = parse_json_flag(args, "Usage: klim jobs show <JOB_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      job_id = args.first
      raise ValidationError, "Cannot show job because JOB_ID is missing. To fix, pass a job ID." if job_id.to_s.empty?

      job = job_store.find(job_id)
      raise ValidationError, "Job '#{job_id}' not found." unless job

      if json_mode
        @stdout.puts JSON.pretty_generate(job)
      else
        job.each { |k, v| @stdout.puts "#{k}: #{v}" }
      end
      0
    end

    def jobs_create(args)
      opts = {
        "enabled" => true,
        "agent_type" => @config.default_agent_type,
        "source_type" => Config::DEFAULT_SOURCE_TYPE,
        "workspace_mode" => Config::DEFAULT_WORKSPACE_MODE,
        "timeout_sec" => Config::DEFAULT_TIMEOUT_SEC,
        "cron_expr" => Config::DEFAULT_CRON_EXPR
      }
      prompt_id = nil
      inline_script = nil
      json_mode = false

      parser = build_option_parser("Usage: klim jobs create --id ID --name NAME --repo DIR [options]") do |o|
        o.on("--id ID", "Unique job ID") { |v| opts["id"] = v }
        o.on("--name NAME", "Display name") { |v| opts["name"] = v }
        o.on("--repo DIR", "Target repository directory") { |v| opts["repo_dir"] = v }
        o.on("--agent TYPE", "Headless agent (#{AgentRegistry::ALLOWED_IDS.join(", ")})") { |v| opts["agent_type"] = v }
        o.on("--bin BIN", "Agent CLI binary or path") { |v| opts["agent_bin"] = v }
        o.on("--model MODEL", "Optional model identifier") { |v| opts["agent_model"] = v }
        o.on("--args ARGS", "Optional extra CLI arguments") { |v| opts["agent_args"] = v }
        o.on("--source TYPE", "Execution source: prompt, inline, file") { |v| opts["source_type"] = v }
        o.on("--workspace MODE", "Workspace mode: read_only (default), worktree_write, or worktree_autonomous") { |v| opts["workspace_mode"] = v }
        o.on("--base-ref REF", "Worktree base ref for new runs (e.g. origin/main); empty = HEAD. Chain steps with an earlier branch ignore it") { |v| opts["base_ref"] = v }
        o.on("--script PATH", "Script file path (for --source file)") { |v| opts["script_path"] = v }
        o.on("--inline-file PATH", "Read inline script body from file") { |v| inline_script = read_text_file!(v, "inline script") }
        o.on("--prompt TEXT", "Task prompt text") { |v| opts["audit_prompt"] = v }
        o.on("--context-report PATH", "Inline a saved Markdown report into the prompt") { |v| opts["context_report_path"] = v }
        o.on("--prompt-id ID", "Load prompt content from PromptStore by ID") { |v| prompt_id = v }
        o.on("--cron EXPR", "Cron expression") { |v| opts["cron_expr"] = v }
        o.on("--timeout SEC", Integer, "Timeout in seconds") { |v| opts["timeout_sec"] = v }
        o.on("--report-dir DIR", "Report output directory") { |v| opts["report_dir"] = v }
        o.on("--disabled", "Create job in disabled state") { opts["enabled"] = false }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      if prompt_id
        if opts.key?("audit_prompt")
          raise ValidationError,
                "Cannot create job because --prompt-id and --prompt both define the job prompt. To fix, pass only one of them."
        end

        prompt = prompt_store.find(prompt_id)
        raise ValidationError, "Prompt '#{prompt_id}' not found." unless prompt

        opts["audit_prompt"] = prompt["content"]
      end

      job = job_store.save(opts, inline_script: inline_script, creating: true)

      if json_mode
        @stdout.puts JSON.pretty_generate(job)
      else
        @stdout.puts "Created job '#{job["id"]}' (#{job["agent_type"]}, #{job["source_type"]})."
      end
      0
    end

    # Read-modify-write edit of a saved job: flags that are not passed leave
    # the stored field untouched. Unlike the web form, `report_dir` is
    # settable here because the CLI runs on the operator's own machine.
    def jobs_update(args)
      opts = {}
      prompt_id = nil
      inline_script = nil
      inline_script_set = false
      confirm_workspace = false
      dry_run = false
      json_mode = false

      parser = build_option_parser("Usage: klim jobs update <JOB_ID> [options]") do |o|
        o.on("--name NAME", "Display name") { |v| opts["name"] = v }
        o.on("--repo DIR", "Target repository directory") { |v| opts["repo_dir"] = v }
        o.on("--agent TYPE", "Headless agent (#{AgentRegistry::ALLOWED_IDS.join(", ")})") { |v| opts["agent_type"] = v }
        o.on("--bin BIN", "Agent CLI binary or path") { |v| opts["agent_bin"] = v }
        o.on("--model MODEL", "Optional model identifier") { |v| opts["agent_model"] = v }
        o.on("--args ARGS", "Optional extra CLI arguments") { |v| opts["agent_args"] = v }
        o.on("--source TYPE", "Execution source: prompt, inline, file") { |v| opts["source_type"] = v }
        o.on("--workspace MODE", "Workspace mode: read_only (default), worktree_write, or worktree_autonomous") { |v| opts["workspace_mode"] = v }
        o.on("--base-ref REF", "Worktree base ref for new runs (e.g. origin/main); empty string clears it back to HEAD") { |v| opts["base_ref"] = v }
        o.on("--script PATH", "Script file path (implies --source file)") { |v| opts["script_path"] = v }
        o.on("--inline-file PATH", "Read inline script body from file (implies --source inline)") do |v|
          inline_script = read_text_file!(v, "inline script")
          inline_script_set = true
        end
        o.on("--prompt TEXT", "Task prompt text") { |v| opts["audit_prompt"] = v }
        o.on("--context-report PATH", "Inline a saved Markdown report into the prompt") { |v| opts["context_report_path"] = v }
        o.on("--prompt-id ID", "Load prompt content from PromptStore by ID") { |v| prompt_id = v }
        o.on("--cron EXPR", "Cron expression") { |v| opts["cron_expr"] = v }
        o.on("--timeout SEC", Integer, "Timeout in seconds") { |v| opts["timeout_sec"] = v }
        o.on("--report-dir DIR", "Report output directory") { |v| opts["report_dir"] = v }
        o.on("--disabled", "Disable job") { opts["enabled"] = false }
        o.on("--enabled", "Enable job") { opts["enabled"] = true }
        o.on("--confirm-workspace-mode", "Acknowledge a workspace-mode escalation") { confirm_workspace = true }
        o.on("-n", "--dry-run", "Print the merged record without writing") { dry_run = true }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      job_id = rest.first
      raise ValidationError, "Cannot update job because JOB_ID is missing. To fix, pass a job ID." if job_id.to_s.empty?

      existing = job_store.find(job_id)
      raise ValidationError, "Job '#{job_id}' not found." unless existing

      unless !opts.empty? || inline_script_set || !prompt_id.nil?
        raise ValidationError,
              "Cannot update job '#{job_id}' because no change was given. To fix, pass at least one field flag such as --prompt, --name, or --disabled."
      end

      if prompt_id
        if opts.key?("audit_prompt")
          raise ValidationError,
                "Cannot update job because --prompt-id and --prompt both define the job prompt. To fix, pass only one of them."
        end

        prompt = prompt_store.find(prompt_id)
        raise ValidationError, "Prompt '#{prompt_id}' not found." unless prompt

        opts["audit_prompt"] = prompt["content"]
      end

      if inline_script_set && opts.key?("script_path")
        raise ValidationError,
              "Cannot update job because --inline-file and --script both define the job script. To fix, pass only one of them."
      end

      if inline_script_set
        if opts.key?("source_type") && opts["source_type"].to_s.strip != "inline"
          raise ValidationError,
                "Cannot update job because --inline-file requires --source inline. To fix, pass --source inline or drop --inline-file."
        end

        opts["source_type"] = "inline"
      end

      if opts.key?("script_path") && !inline_script_set
        if opts.key?("source_type") && opts["source_type"].to_s.strip != "file"
          raise ValidationError,
                "Cannot update job because --script requires --source file. To fix, pass --source file or drop --script."
        end

        opts["source_type"] = "file"
      end

      merged = existing.merge(opts)
      merged["id"] = existing["id"]

      previous_mode = existing["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : existing["workspace_mode"].to_s
      if AuditManager::JobStore.requires_workspace_consent?(merged["workspace_mode"], previous_mode: previous_mode) && !confirm_workspace
        raise ValidationError,
              "Cannot update job '#{job_id}' because workspace mode '#{merged["workspace_mode"]}' escalates from '#{previous_mode}'. " \
              "To fix, pass --confirm-workspace-mode if you intend this escalation."
      end

      if opts.key?("agent_args") || opts.key?("agent_type")
        effective_agent = AuditManager::AgentRegistry.effective_agent_type(merged["agent_type"], default: @config.default_agent_type)
        AuditManager::AgentDrafter.validate_draft_agent_args!(merged["agent_args"], agent_type: effective_agent)
      end

      # An inline job that keeps its source keeps its stored script body
      # (or the default template when entering inline, matching the web
      # form); JobStore#save removes the file when leaving inline and
      # rolls the body back if the record write fails. A running job
      # raises JobLockedError here before any write, which the CLI entry
      # point surfaces as exit 2 with no backtrace.
      resolved_inline = inline_script
      resolved_inline = job_store.read_inline_script(job_id) if !inline_script_set && merged["source_type"] == "inline"

      if dry_run
        # Validate the merged record exactly like a real save would, but
        # keep printing the raw merged record so the preview shape is
        # unchanged.
        job_store.validate(merged, inline_script: resolved_inline)
        if json_mode
          @stdout.puts JSON.pretty_generate(merged)
        else
          merged.each { |k, v| @stdout.puts "#{k}: #{v}" }
        end
        return 0
      end

      job = job_store.save(merged, inline_script: resolved_inline, creating: false)

      if json_mode
        @stdout.puts JSON.pretty_generate(job)
      else
        @stdout.puts "Updated job '#{job["id"]}' (#{job["agent_type"]}, #{job["source_type"]})."
      end
      0
    end

    def jobs_delete(args)
      json_mode = parse_json_flag(args, "Usage: klim jobs delete <JOB_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      job_id = args.first
      raise ValidationError, "Cannot delete job because JOB_ID is missing. To fix, pass a job ID." if job_id.to_s.empty?

      deleted = job_store.delete(job_id)
      raise ValidationError, "Job '#{job_id}' not found." unless deleted

      if json_mode
        @stdout.puts JSON.pretty_generate({ "deleted" => deleted, "job_id" => job_id })
      else
        @stdout.puts "Deleted job '#{job_id}'."
      end
      0
    end

    def jobs_toggle(args, enabled)
      action = enabled ? "enable" : "disable"
      json_mode = parse_json_flag(args, "Usage: klim jobs #{action} <JOB_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      job_id = args.first
      raise ValidationError, "Cannot update job because JOB_ID is missing. To fix, pass a job ID." if job_id.to_s.empty?

      updated = job_store.set_enabled!(job_id, enabled)
      raise ValidationError, "Job '#{job_id}' not found." unless updated

      if json_mode
        @stdout.puts JSON.pretty_generate(updated)
      else
        @stdout.puts "Job '#{job_id}' #{enabled ? "enabled" : "disabled"}."
      end
      0
    end

    def cmd_prompts(args)
      action = args.shift || "list"
      case action
      when "list", "ls" then prompts_list(args)
      when "show"       then prompts_show(args)
      when "create"     then prompts_create(args)
      when "update"     then prompts_update(args)
      when "delete", "rm" then prompts_delete(args)
      else
        raise ValidationError, "Unknown prompts subcommand '#{action}'. Expected: list, show, create, update, delete."
      end
    end

    def prompts_list(args)
      json_mode = parse_json_flag(args, "Usage: klim prompts list [--json]")
      prompts = prompt_store.all
      if json_mode
        @stdout.puts JSON.pretty_generate(prompts)
      elsif prompts.empty?
        @stdout.puts "No prompts saved."
      else
        @stdout.puts format("%-22s %-28s %s", "ID", "TITLE", "DESCRIPTION")
        prompts.each do |p|
          @stdout.puts format("%-22s %-28s %s", p["id"], p["title"], p["description"].to_s)
        end
      end
      0
    end

    def prompts_show(args)
      json_mode = parse_json_flag(args, "Usage: klim prompts show <PROMPT_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      prompt_id = args.first
      raise ValidationError, "Cannot show prompt because PROMPT_ID is missing." if prompt_id.to_s.empty?

      prompt = prompt_store.find(prompt_id)
      raise ValidationError, "Prompt '#{prompt_id}' not found." unless prompt

      if json_mode
        @stdout.puts JSON.pretty_generate(prompt)
      else
        @stdout.puts "# #{prompt["title"]} (#{prompt["id"]})"
        @stdout.puts prompt["description"] unless prompt["description"].to_s.empty?
        @stdout.puts ""
        @stdout.puts prompt["content"]
      end
      0
    end

    def prompts_create(args)
      opts = {}
      json_mode = false
      parser = build_option_parser("Usage: klim prompts create --id ID --title TITLE --content TEXT [--description DESC] [--json]") do |o|
        o.on("--id ID", "Unique prompt ID") { |v| opts["id"] = v }
        o.on("--title TITLE", "Prompt title") { |v| opts["title"] = v }
        o.on("--description DESC", "Short description") { |v| opts["description"] = v }
        o.on("--content TEXT", "Prompt body") { |v| opts["content"] = v }
        o.on("--file PATH", "Read prompt body from file") { |v| opts["content"] = read_text_file!(v, "prompt body") }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      prompt = prompt_store.save(opts, creating: true)
      if json_mode
        @stdout.puts JSON.pretty_generate(prompt)
      else
        @stdout.puts "Created prompt '#{prompt["id"]}'."
      end
      0
    end

    def prompts_update(args)
      opts = {}
      dry_run = false
      json_mode = false
      parser = build_option_parser("Usage: klim prompts update <PROMPT_ID> [options]") do |o|
        o.on("--title TITLE", "Prompt title") { |v| opts["title"] = v }
        o.on("--description DESC", "Short description") { |v| opts["description"] = v }
        o.on("--content TEXT", "Prompt body") { |v| opts["content"] = v }
        o.on("--file PATH", "Read prompt body from file") { |v| opts["content"] = read_text_file!(v, "prompt body") }
        o.on("-n", "--dry-run", "Print the merged record without writing") { dry_run = true }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      prompt_id = rest.first
      raise ValidationError, "Cannot update prompt because PROMPT_ID is missing. To fix, pass a prompt ID." if prompt_id.to_s.empty?

      existing = prompt_store.find(prompt_id)
      raise ValidationError, "Prompt '#{prompt_id}' not found." unless existing

      if opts.empty?
        raise ValidationError,
              "Cannot update prompt '#{prompt_id}' because no change was given. To fix, pass at least one field flag such as --title or --content."
      end

      merged = existing.merge(opts)
      merged["id"] = existing["id"]

      if dry_run
        prompt_store.validate(merged)
        if json_mode
          @stdout.puts JSON.pretty_generate(merged)
        else
          @stdout.puts "# #{merged["title"]} (#{merged["id"]})"
          @stdout.puts merged["description"] unless merged["description"].to_s.empty?
          @stdout.puts ""
          @stdout.puts merged["content"]
        end
        return 0
      end

      prompt = prompt_store.save(merged, creating: false)
      if json_mode
        @stdout.puts JSON.pretty_generate(prompt)
      else
        @stdout.puts "Updated prompt '#{prompt["id"]}'."
      end
      0
    end

    def prompts_delete(args)
      json_mode = parse_json_flag(args, "Usage: klim prompts delete <PROMPT_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      prompt_id = args.first
      raise ValidationError, "Cannot delete prompt because PROMPT_ID is missing." if prompt_id.to_s.empty?

      deleted = prompt_store.delete(prompt_id)
      raise ValidationError, "Prompt '#{prompt_id}' not found." unless deleted

      if json_mode
        @stdout.puts JSON.pretty_generate({ "deleted" => deleted, "prompt_id" => prompt_id })
      else
        @stdout.puts "Deleted prompt '#{prompt_id}'."
      end
      0
    end

    def cmd_agents(args)
      json_mode = parse_json_flag(args, "Usage: klim agents [--json]")
      agents = AgentRegistry.all_with_status
      if json_mode
        @stdout.puts JSON.pretty_generate(agents)
      else
        @stdout.puts format("%-10s %-24s %-10s %s", "ID", "LABEL", "STATUS", "PATH")
        agents.each do |a|
          status = a["installed"] ? "installed" : "missing"
          @stdout.puts format("%-10s %-24s %-10s %s", a["id"], a["label"], status, a["resolved_path"] || "-")
        end
      end
      0
    end

    def cmd_history(args)
      opts = { job: nil, status: nil, limit: 20, json: false }
      parser = build_option_parser("Usage: klim history [--job ID] [--status STATUS] [--limit N] [--json]") do |o|
        o.on("--job ID", "Filter by job ID") { |v| opts[:job] = v }
        o.on("--status STATUS", "Filter by status (#{VALID_STATUSES.join(", ")})") { |v| opts[:status] = v }
        o.on("-l", "--limit N", Integer, "Maximum records to return (default: 20)") { |v| opts[:limit] = v }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      if opts[:status] && !VALID_STATUSES.include?(opts[:status])
        raise ValidationError,
              "Unknown status '#{LogSanitizer.sanitize_message(opts[:status])}'. Expected: #{VALID_STATUSES.join(", ")}."
      end

      limit = [opts[:limit].to_i, 1].max if opts[:limit]
      records = if opts[:job] || opts[:status]
                  history_store.filtered_page(limit: limit, job_id: opts[:job], status: opts[:status])
                else
                  history_store.all(limit: limit)
                end

      if opts[:json]
        @stdout.puts JSON.pretty_generate(records)
      elsif records.empty?
        @stdout.puts "No matching history records."
      else
        @stdout.puts format("%-20s %-20s %-14s %-6s %-8s %s", "TIMESTAMP", "JOB", "STATUS", "EXIT", "SEC", "REPORT")
        records.each do |r|
          @stdout.puts format(
            "%-20s %-20s %-14s %-6s %-8s %s",
            r["timestamp"].to_s[0, 19],
            r["job_id"],
            r["status"],
            r["exit_code"].nil? ? "-" : r["exit_code"],
            r["duration_sec"],
            r["report_file"] ? File.basename(r["report_file"]) : "-"
          )
        end
      end
      0
    end

    def cmd_reports(args)
      path_only = false
      parser = build_option_parser("Usage: klim reports [JOB_ID] [--path]") do |o|
        o.on("--path", "Print latest report file path only") { path_only = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      job_id = rest.first

      report_store = ReportStore.new(@config)

      if job_id
        job = job_store.find(job_id)
        raise ValidationError, "Job '#{job_id}' not found." unless job

        latest = report_store.latest_report_path(job)
        raise ValidationError, "No report found yet for job '#{job_id}'." unless latest

        if path_only
          @stdout.puts latest
        else
          @stdout.write report_store.read_safe_text(latest)
        end
      else
        jobs = job_store.all
        jobs.each do |job|
          target = report_store.latest_report_path(job) || "(none)"
          @stdout.puts format("%-22s %s", job["id"], target)
        end
      end
      0
    end

    def cmd_cron(args)
      action = args.shift || "preview"
      unless %w[preview install remove status].include?(action)
        raise ValidationError, "Unknown cron subcommand '#{action}'. Expected: preview, install, remove, status."
      end

      rest = build_option_parser("Usage: klim cron #{action}").parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      manager = Scheduler.new(@config)
      case action
      when "preview"
        res = manager.preview
        @stdout.write sanitize_stream(res[:stdout])
        @stderr.write LogSanitizer.sanitize_message(res[:stderr]) unless res[:stderr].empty?
        res[:ok] ? 0 : 1
      when "install"
        res = manager.install!
        @stdout.write sanitize_stream(res[:stdout])
        @stderr.write LogSanitizer.sanitize_message(res[:stderr]) unless res[:stderr].empty?
        res[:ok] ? 0 : 1
      when "remove"
        res = manager.remove!
        @stdout.write sanitize_stream(res[:stdout])
        @stderr.write LogSanitizer.sanitize_message(res[:stderr]) unless res[:stderr].empty?
        res[:ok] ? 0 : 1
      when "status"
        res = manager.status
        if res[:ok]
          @stdout.write sanitize_stream(res[:content])
          0
        else
          @stderr.puts LogSanitizer.sanitize_message(res[:error])
          1
        end
      end
    end

    def cmd_gc(args)
      opts = { dry_run: false, json: false }
      parser = build_option_parser("Usage: klim gc [--dry-run] [--json]") do |o|
        o.on("-n", "--dry-run", "Report stale worktrees without removing them") { opts[:dry_run] = true }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      summary = WorktreeGC.new(@config).run(dry_run: opts[:dry_run])
      if opts[:json]
        @stdout.puts JSON.pretty_generate(summary)
      else
        rows = [
          ["removed", "stale worktree", "Would remove", "Removed"],
          ["failed", "stale worktree", "Failed to remove", "Failed to remove"],
          ["failed_no_hooks", "orphan hooks dir", "Failed to remove", "Failed to remove"],
          ["removed_manifests", "orphan manifest", "Would remove", "Removed"],
          ["removed_incomplete_runs", "incomplete chain run", "Would remove", "Removed"],
          ["removed_no_hooks", "orphan hooks dir", "Would remove", "Removed"],
          ["skipped_active", "worktree", "Skipped active", "Skipped active"],
          ["skipped_active_no_hooks", "active or recent hooks dir", "Skipped", "Skipped"],
          ["skipped_unknown", "worktree with no metadata", "Skipped", "Skipped"],
          ["skipped_unsafe", "unsafe worktree path", "Skipped", "Skipped"],
          ["skipped_unsafe_no_hooks", "unsafe hooks path", "Skipped", "Skipped"]
        ]
        rows.each do |key, singular, dry_run_label, write_label|
          label = opts[:dry_run] ? dry_run_label : write_label
          summary[key].each do |entry|
            detail =
              if entry.is_a?(Hash)
                "#{LogSanitizer.sanitize_message(entry["name"])} (job #{LogSanitizer.sanitize_message(entry["job_id"].to_s)})"
              else
                LogSanitizer.sanitize_message(entry)
              end
            @stdout.puts "#{label} #{singular} #{detail}"
          end
        end
        @stdout.puts format(
          "GC complete: removed=%d skipped_active=%d skipped_unknown=%d skipped_unsafe=%d skipped_unsafe_no_hooks=%d failed=%d failed_no_hooks=%d%s",
          summary["removed"].size, summary["skipped_active"].size,
          summary["skipped_unknown"].size, summary["skipped_unsafe"].size,
          summary["skipped_unsafe_no_hooks"].size,
          summary["failed"].size, summary["failed_no_hooks"].size,
          opts[:dry_run] ? " (dry-run)" : ""
        )
      end
      summary["failed"].empty? && summary["failed_no_hooks"].empty? ? 0 : 1
    end

    def cmd_ui(args)
      host_override = nil
      port_override = nil
      parser = build_option_parser("Usage: klim ui [--host HOST] [--port PORT]") do |o|
        o.on("--host HOST", "Bind address (default: #{Platform::DEFAULT_UI_HOST})") { |v| host_override = v }
        o.on("--port PORT", "Listen port (default: #{Platform::DEFAULT_UI_PORT})") { |v| port_override = v }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      # Blank CLI values (e.g. --host "") fall back to the env-resolved
      # default instead of propagating "" into the exec env for bin/ui.rb.
      host = Platform.ui_host(override: host_override)
      port = Platform.ui_port(override: port_override)
      validate_ui_bind!(host, port)

      lang = I18n.locale

      ui_script = File.join(@config.root_dir, "bin", "ui.rb")
      exec(
        {
          "KLIM_UI_HOST" => host,
          "KLIM_UI_PORT" => port,
          "AUDIT_UI_HOST" => host,
          "AUDIT_UI_PORT" => port,
          "KLIM_DATA_DIR" => @config.data_dir,
          "AUDIT_DATA_DIR" => @config.data_dir,
          "KLIM_LANG" => lang
        },
        RbConfig.ruby,
        ui_script
      )
    end

    def sanitize_stream(text)
      TextNormalizer.to_utf8(text).split("\n", -1).map { |line| LogSanitizer.sanitize_message(line) }.join("\n")
    end

    def read_text_file!(path, label)
      text = File.binread(path).force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        raise ValidationError, "Cannot read #{label} from '#{path}' because it is not valid UTF-8 text. To fix, save the file using UTF-8 encoding."
      end

      text.gsub("\r\n", "\n")
    rescue SystemCallError => e
      raise ValidationError, "Cannot read #{label} from '#{path}' because #{e.message}. To fix, check the path and permissions."
    rescue ArgumentError => e
      raise ValidationError, "Cannot read #{label} from '#{path}' because #{e.message}. To fix, pass a valid file path."
    end

    def validate_ui_bind!(host, port)
      unless host.to_s.match?(/\A(?:[A-Za-z0-9_.-]+|\[[0-9A-Fa-f:.]+\])\z/)
        raise ValidationError, "Cannot start UI because --host '#{host}' is invalid. To fix, use a hostname, IPv4, or bracketed IPv6 address."
      end

      Platform.validate_ui_port!(port)
    end
  end
end
