# frozen_string_literal: true

require "open3"
require "securerandom"
require "fileutils"
require "time"
require_relative "resource_id"

module AuditManager
  class Runner
    def initialize(config: Config.new, clock: -> { Time.now }, id_generator: -> { SecureRandom.uuid })
      @config = config
      @clock = clock
      @id_generator = id_generator
      @config.bootstrap!
      @job_store = JobStore.new(@config)
      @history_store = HistoryStore.new(@config)
      @report_store = ReportStore.new(@config)
    end

    def run_all
      jobs = @job_store.enabled_jobs
      jobs.each { |job| validate_job_id!(job["id"]) }
      jobs.map { |job| run_job(job["id"]) }
    end

    def run_job(job_id, chain_context: nil)
      validate_job_id!(job_id)

      job = @job_store.find(job_id)
      unless job
        raise ValidationError, "Cannot run job '#{job_id}' because it was not found in #{@config.jobs_file}."
      end

      validate_job_id!(job["id"])

      @config.ensure_directories!
      # Scheduled cron/launchd/task-scheduler runs append straight to cron.log
      # without ever calling Scheduler#install!, so rotate on each run to keep
      # the log and its bounded archives from growing without limit.
      LogWriter.rotate_if_needed!(File.join(@config.logs_dir, "cron.log"))
      lock_path = File.join(@config.locks_dir, "#{job["id"]}.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock_file|
        unless AtomicFile.try_exclusive_lock(lock_file)
          return record_skipped_locked(job, chain_context: chain_context)
        end

        begin
          # Re-read under the lock: a concurrent delete or edit may have
          # changed the job definition between the pre-lock find and acquiring
          # the lock.
          live_job = @job_store.find(job_id)
          unless live_job
            raise ValidationError, "Cannot run job '#{job_id}' because it was not found in #{@config.jobs_file}."
          end

          execute_locked_job(live_job, chain_context: chain_context)
        ensure
          lock_file.flock(File::LOCK_UN)
        end
      end
    end

    private

    def validate_job_id!(job_id)
      text = job_id.to_s
      return if ResourceId.valid?(text)

      raise ValidationError, "Cannot run job '#{LogSanitizer.sanitize_message(job_id)}' because its ID is invalid. To fix, use letters, numbers, hyphens (-), or underscores (_) in #{@config.jobs_file}."
    end

    def record_skipped_locked(job, chain_context: nil)
      git_info, = safe_git_info(job["repo_dir"])
      record = build_history_record(
        job: job,
        duration_sec: 0.0,
        exit_code: nil,
        status: "skipped_locked",
        git_info: git_info,
        report_file: nil,
        chain_context: chain_context
      )
      append_history(record)
    end

    def execute_locked_job(job, chain_context: nil)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      timestamp_tag = @clock.call.strftime("%Y%m%d-%H%M%S")

      git_info, inspection_error = safe_git_info(job["repo_dir"])
      worktree_result = nil
      err_log_detail = ""
      interrupt_context = (chain_context && chain_context[:interrupt_context]) || {}
      # Fresh per job: a reused chain context must not carry a previous
      # step's preserved worktree into this job's interrupted record.
      interrupt_context.clear

      begin
        workspace_mode = job["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : job["workspace_mode"].to_s
        if WorktreeManager.worktree_mode?(workspace_mode) && !@config.dry_run?
          stdout = ""
          stderr = ""
          exit_code = nil
          status = "error"
          begin
            same_repo = chain_context &&
                        !chain_context[:prev_repo_dir].to_s.strip.empty? &&
                        canonical_path(chain_context[:prev_repo_dir]) == canonical_path(job["repo_dir"])
            prev_branch = same_repo ? chain_context[:prev_worktree_branch].to_s.strip : ""
            continue_branch = WorktreeManager.autonomous_mode?(workspace_mode) && WorktreeManager.klim_branch?(prev_branch) ? prev_branch : nil
            # Base priority: a continued chain branch wins (its commits are the
            # work), then an earlier step's branch (the chain stacks on it), then
            # the job's own `base_ref` (e.g. origin/main instead of whatever HEAD
            # happens to point at), then HEAD. `base_source` records which rule
            # fired so history/reports can explain a run's starting point.
            job_base_ref = job["base_ref"].to_s.strip
            if continue_branch
              base_ref = continue_branch
              base_source = "continue"
            elsif !prev_branch.empty?
              base_ref = prev_branch
              base_source = "prev"
            elsif !job_base_ref.empty?
              base_ref = job_base_ref
              base_source = "job"
            else
              base_ref = "HEAD"
              base_source = "head"
            end
            worktree_result = WorktreeManager.new(@config).with_isolated_worktree(
              repo_dir: job["repo_dir"],
              job_id: job["id"],
              timestamp_tag: timestamp_tag,
              base_ref: base_ref,
              continue_branch: continue_branch,
              base_source: base_source,
              interrupt_context: interrupt_context
            ) do |wt|
              stdout, stderr, exit_code, status = run_script(job, chain_context: chain_context, worktree: wt)
            end
          rescue StandardError => e
            stdout = ""
            stderr = "Runner error: #{e.class}: #{LogSanitizer.sanitize_message(e.message)}\n"
            # Keep the one-line summary for the report body, but preserve the
            # full untruncated git output in the run's .err.log.
            err_log_detail = e.respond_to?(:raw_output) ? e.raw_output.to_s : ""
            exit_code = 1
            status = "error"
          end
        else
          stdout, stderr, exit_code, status = run_script(
            job,
            chain_context: chain_context,
            git_info: git_info,
            inspection_error: inspection_error
          )
        end

        duration_sec = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).round(2)
        if inspection_error
          msg = inspection_error_message(inspection_error)
          stderr += msg unless stderr.include?(msg)
        end
        err_log_text = err_log_detail.empty? ? stderr : "#{stderr}#{err_log_detail}"

        begin
          persist_run_result(job, timestamp_tag, stdout, stderr, status, exit_code, duration_sec, git_info, chain_context, worktree_result, err_log_text: err_log_text)
        rescue StandardError => e
          persist_error_result(job, timestamp_tag, e, duration_sec, git_info, chain_context)
        end
      rescue SignalException => e
        # Signal handling covers persistence too: an interrupt during the
        # normal report/history write must still produce an interrupted record
        # (and expose its report to ChainRunner) instead of unwinding silently.
        duration_sec = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).round(2)
        persist_interrupted_result(job, timestamp_tag, e, duration_sec, git_info, chain_context, interrupt_context)
        raise
      end
    end

    def persist_run_result(job, timestamp_tag, stdout, stderr, status, exit_code, duration_sec, git_info, chain_context, worktree_result, err_log_text: nil)
      report_body = format_report_body(job, stdout, stderr, status, exit_code, duration_sec, git_info, worktree_result: worktree_result)
      written = @report_store.write_report(
        job: job,
        timestamp_tag: timestamp_tag,
        report_body: report_body,
        stderr: err_log_text || stderr
      )
      if chain_context && chain_context[:interrupt_context]
        chain_context[:interrupt_context][:report_file] = written[:report_path]
      end
      record = build_history_record(
        job: job,
        duration_sec: duration_sec,
        exit_code: exit_code,
        status: status,
        git_info: git_info,
        report_file: written[:report_path],
        chain_context: chain_context,
        worktree_result: worktree_result
      )
      append_history(record)
    end

    # Last-resort persistence for failures during report/history writes:
    # emits a sanitized error report + history record so the run is never
    # lost silently. Re-raises the original error if even this fails.
    def persist_error_result(job, timestamp_tag, error, duration_sec, git_info, chain_context)
      stderr = "Runner error: #{error.class}: #{LogSanitizer.sanitize_message(error.message)}\n"
      report_body = format_report_body(job, "", stderr, "error", 1, duration_sec, git_info)
      written = @report_store.write_report(
        job: job,
        timestamp_tag: timestamp_tag,
        report_body: report_body,
        stderr: stderr
      )
      if chain_context && chain_context[:interrupt_context]
        chain_context[:interrupt_context][:report_file] = written[:report_path]
      end
      record = build_history_record(
        job: job,
        duration_sec: duration_sec,
        exit_code: 1,
        status: "error",
        git_info: git_info,
        report_file: written[:report_path],
        chain_context: chain_context
      )
      append_history(record)
    rescue StandardError
      raise error
    end

    # SignalException (SIGINT/SIGTERM) bypasses the normal error path, so an
    # interrupted run would otherwise vanish without a report or history row.
    # Persist a minimal record naming the preserved worktree/branch and child
    # pid, then let the signal continue unwinding to the caller.
    def persist_interrupted_result(job, timestamp_tag, error, duration_sec, git_info, chain_context, interrupt_context)
      child_pid = ProcessRunner.interrupted_child_pid(error)
      worktree_result = interrupt_context[:worktree_result]
      details = ["signal=#{LogSanitizer.sanitize_message(error.class.name)}"]
      details << "child_pid=#{child_pid}" if child_pid
      if worktree_result
        details << "worktree=#{LogSanitizer.sanitize_message(worktree_result["worktree_dir"].to_s)}" if worktree_result["worktree_dir"]
        details << "branch=#{LogSanitizer.sanitize_message(worktree_result["branch"].to_s)}" if worktree_result["branch"]
      end
      preserved_note = worktree_result ? " preserved worktree and branch remain for inspection." : ""
      stderr = "Run interrupted (#{details.join("; ")}).#{preserved_note}\n"

      interrupt_context[:child_pid] = child_pid
      interrupt_context[:signal] = error.class.name
      interrupt_context[:worktree_dir] = worktree_result && worktree_result["worktree_dir"]
      interrupt_context[:branch] = worktree_result && worktree_result["branch"]

      # A signal landing just after append_history must not create a second
      # history row for the same run; expose the committed record instead.
      committed = find_persisted_record(job, interrupt_context[:report_file])
      if committed
        interrupt_context[:completed_record] = committed
        return committed
      end

      report_body = <<~MD
        # #{job["name"]} (`#{job["id"]}`)

        - **Status:** `interrupted`
        - **Exit Code:** `N/A`
        - **Duration:** `#{duration_sec}s`
        - **Repo:** `#{job["repo_dir"]}`
        - **Commit:** `#{git_info.dig("commit", "hash") || "N/A"}` #{git_info.dig("commit", "message")}

        ## Interrupted Run
        #{stderr}
      MD
      written = @report_store.write_report(job: job, timestamp_tag: timestamp_tag, report_body: report_body, stderr: stderr)
      interrupt_context[:report_file] = written[:report_path]
      record = build_history_record(
        job: job,
        duration_sec: duration_sec,
        exit_code: nil,
        status: "interrupted",
        git_info: git_info,
        report_file: written[:report_path],
        chain_context: chain_context,
        worktree_result: worktree_result
      )
      append_history(record)
      unless chain_context
        warn("Klim: #{LogSanitizer.sanitize_message("Job '#{job["id"]}' interrupted (#{details.join("; ")}).")}")
      end
      record
    rescue StandardError => e
      # A persistence failure must never mask the original signal.
      warn("Klim: #{LogSanitizer.sanitize_message("Could not persist interrupted run: #{e.class}: #{e.message}")}")
      nil
    end

    def find_persisted_record(job, report_file)
      return nil unless report_file

      @history_store.all(limit: 20).find do |record|
        record["job_id"] == job["id"] && record["report_file"] == report_file
      end
    end

    # Appending the record is the durable part of persistence; retention is
    # housekeeping that runs afterwards. A retention failure must not turn a
    # persisted run into an error or abort the batch.
    def append_history(record)
      @history_store.append(record)
      record
    rescue RetentionError => e
      warn_retention_failure(e)
      record
    end

    # Retention is housekeeping after the run is already durable. Surface it
    # as a sanitized warning so a disk-full during trim cannot corrupt a
    # successful run's status or abort the remaining jobs in a batch.
    def warn_retention_failure(error)
      warn("Klim: #{LogSanitizer.sanitize_message(error.message)}")
    end

    def canonical_path(path)
      WorktreeManager.canonical_path(path)
    end

    # A bad repository must not abort the run before any report/history
    # persistence. Fall back to default info and return the error so the
    # caller can record it alongside the script/agent result.
    def safe_git_info(repo_dir)
      return [{}, nil] if @config.dry_run?

      [GitInspector.inspect_repo(repo_dir), nil]
    rescue StandardError => e
      [GitInspector.default_info, e]
    end

    def inspection_error_message(error)
      "Git inspection error: #{error.class}: #{LogSanitizer.sanitize_message(error.message)}\n"
    end

    # Hand-edited jobs.json can carry 0/-5/"abc" timeouts that bypass
    # JobStore validation; fall back to the default instead of an
    # immediate Thread#join(0) timeout.
    def sanitize_timeout_sec(raw)
      parsed = Float(raw.to_s.strip, exception: false)
      return parsed if parsed&.finite? && parsed.positive? && parsed <= Config::MAX_TIMEOUT_SEC

      Config::DEFAULT_TIMEOUT_SEC
    end

    def run_script(job, chain_context: nil, worktree: nil, git_info: nil, inspection_error: nil)
      repo_dir = worktree ? worktree[:path] : job["repo_dir"]
      workspace_mode = job["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : job["workspace_mode"].to_s
      timeout_sec = sanitize_timeout_sec(job["timeout_sec"])
      agent_type = job["agent_type"].to_s.strip
      agent_type = @config.default_agent_type if agent_type.empty?
      AgentRegistry.validate_agent_args!(job["agent_args"], agent_type: agent_type)

      unless Dir.exist?(repo_dir)
        return ["", "Cannot run audit because repo_dir does not exist: #{repo_dir}\n", 127, "error"]
      end

      agent_bin = job["agent_bin"].to_s.strip
      agent_bin = job["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = @config.default_agent_bin_for(agent_type) if agent_bin.empty?

      env = {
        "AUDIT_JOB_ID" => job["id"].to_s,
        "AUDIT_JOB_NAME" => job["name"].to_s,
        "AUDIT_REPO_DIR" => repo_dir.to_s,
        "AUDIT_WORKSPACE_MODE" => workspace_mode,
        "AUDIT_AGENT_TYPE" => agent_type,
        "AUDIT_AGENT_BIN" => agent_bin,
        "AUDIT_AGENT_MODEL" => job["agent_model"].to_s,
        "AUDIT_AGENT_ARGS" => job["agent_args"].to_s,
        "AUDIT_AGY_BIN" => agent_bin,
        "AUDIT_PROMPT" => job["audit_prompt"].to_s
      }

      if worktree
        env["AUDIT_WORKTREE_DIR"] = worktree[:path].to_s
        env["AUDIT_WORKTREE_BRANCH"] = worktree[:branch].to_s
        env["AUDIT_SOURCE_REPO_DIR"] = job["repo_dir"].to_s
        env["AUDIT_BASE_REF"] = worktree[:base_ref].to_s
      end

      if chain_context
        env.merge!(
          "KLIM_CHAIN_ID" => chain_context[:chain_id].to_s,
          "KLIM_CHAIN_RUN_ID" => chain_context[:chain_run_id].to_s,
          "KLIM_CHAIN_STEP_INDEX" => chain_context[:step_index].to_s,
          "KLIM_CHAIN_TOTAL_STEPS" => chain_context[:total_steps].to_s,
          "KLIM_CHAIN_INPUT_FILE" => chain_context[:input_file].to_s,
          "KLIM_PREV_JOB_ID" => chain_context[:prev_job_id].to_s,
          "KLIM_PREV_STATUS" => chain_context[:prev_status].to_s,
          "KLIM_PREV_REPORT_FILE" => chain_context[:prev_report_file].to_s,
          "KLIM_PREV_HANDOFF_FILE" => chain_context[:prev_handoff_file].to_s,
          "KLIM_PREV_WORKTREE_BRANCH" => chain_context[:prev_worktree_branch].to_s
        )
        unless chain_context[:prompt_suffix].to_s.strip.empty?
          env["KLIM_CHAIN_PROMPT_SUFFIX"] = chain_context[:prompt_suffix].to_s
        end
      end

      script_path = job["script_path"]
      is_prompt_job = job["source_type"] == "prompt"

      # Validate custom script jobs before the dry-run short-circuit so a
      # missing script_path fails identically in dry-run and real runs.
      unless is_prompt_job
        if script_path.to_s.strip.empty?
          return ["", "Cannot run audit because script_path is empty for '#{job["source_type"]}' job.\n", 127, "error"]
        end
        unless File.file?(script_path)
          return ["", "Cannot run audit because script_path does not exist: #{script_path}\n", 127, "error"]
        end
      end

      # In dry-run mode, custom scripts are not executed: a --source
      # file/inline script may have side effects and cannot be trusted to
      # inspect AUDIT_DRY_RUN itself. Emit the same synthetic report/handoff
      # as prompt jobs instead of executing any script.
      if @config.dry_run? || is_prompt_job
        return run_prompt_directly(
          job,
          env,
          repo_dir,
          agent_type,
          agent_bin,
          timeout_sec,
          chain_context: chain_context,
          worktree: worktree,
          git_info: git_info,
          inspection_error: inspection_error
        )
      end

      cmd = resolve_script_command(script_path)
      execute_with_timeout(env, cmd, repo_dir, timeout_sec)
    rescue MissingInterpreterError => e
      ["", "#{e.message}\n", 127, "error"]
    rescue StandardError => e
      ["", "Runner error: #{e.class}: #{LogSanitizer.sanitize_message(e.message)}\n", 1, "error"]
    end

    def run_prompt_directly(job, env, repo_dir, agent_type, agent_bin, timeout_sec,
                            chain_context: nil, worktree: nil, git_info: nil, inspection_error: nil)
      return dry_run_report(job, agent_type, agent_bin, chain_context: chain_context) if @config.dry_run?

      inspected_here = worktree || (git_info.nil? && inspection_error.nil?)
      if inspected_here
        git_info, local_inspection_error = safe_git_info(repo_dir)
      else
        git_info ||= GitInspector.default_info
        local_inspection_error = inspection_error
      end

      resolved = AgentRegistry.resolve_binary(agent_bin)
      unless resolved
        stderr = "Cannot run job because agent binary '#{agent_bin}' (#{agent_type}) was not found in PATH.\n"
        stderr += inspection_error_message(local_inspection_error) if local_inspection_error
        return ["", stderr, 127, "error"]
      end

      workspace_mode = job["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : job["workspace_mode"].to_s
      full_prompt = build_contextual_prompt(
        job["audit_prompt"].to_s,
        repo_dir,
        git_info,
        worktree: worktree,
        workspace_mode: workspace_mode
      )
      inline_report = inline_context_report(job)
      full_prompt = "#{full_prompt}\n#{inline_report}" if inline_report

      if chain_context && !chain_context[:prompt_suffix].to_s.strip.empty?
        full_prompt = "#{full_prompt}\n#{chain_context[:prompt_suffix]}"
      end
      cmd = AgentRegistry.build_command(
        agent_type: agent_type,
        agent_bin: resolved,
        agent_model: job["agent_model"],
        agent_args: job["agent_args"],
        prompt: full_prompt,
        workspace_mode: job["workspace_mode"] || Config::DEFAULT_WORKSPACE_MODE,
        workdir: repo_dir
      )
      stdout, stderr, exit_code, status = execute_with_timeout(env, cmd, repo_dir, timeout_sec)
      stderr += inspection_error_message(local_inspection_error) if local_inspection_error
      [stdout, stderr, exit_code, status]
    end

    # Synthetic dry-run report (plus handoff envelope for chain steps) shared
    # by prompt jobs and skipped custom scripts.
    def dry_run_report(job, agent_type, agent_bin, chain_context: nil)
      body = <<~MD
        # #{I18n.t("defaults.dry_run_title")} (#{job["id"]})

        - **Workspace Mode:** `#{job["workspace_mode"] || Config::DEFAULT_WORKSPACE_MODE}`
        - **Agent:** `#{agent_type}` (`#{agent_bin}`)
        - **Mode:** `#{I18n.t("defaults.dry_run_mode")}`
        - **Repo Inspection:** Skipped in dry-run mode; no repository state or commit was read.
      MD
      if chain_context
        is_last = chain_context[:step_index].to_i >= chain_context[:total_steps].to_i
        handoff_json = JSON.pretty_generate(
          "continue" => !is_last,
          "severity" => ChainHandoff::DEFAULT_SEVERITY,
          "summary" => "Dry-run completed for #{job["id"]} (step #{chain_context[:step_index]}/#{chain_context[:total_steps]}).",
          "next_focus" => [],
          "data" => { "dry_run" => true }
        )
        body += "\n```json klim-handoff\n#{handoff_json}\n```\n"
      end
      [body, "", 0, "ok"]
    end

    # Resolves the opt-in context_report_path through the same realpath +
    # allowed-roots + extension guard used by GET /reports, then truncates
    # it so a huge report cannot blow up the agent prompt.
    def inline_context_report(job)
      requested = job["context_report_path"].to_s.strip
      return nil if requested.empty?

      safe = @report_store.resolve_safe_path(requested, allowed_roots: @report_store.allowed_roots(@job_store.all))
      unless safe&.end_with?(".md")
        raise ValidationError, "Cannot run job '#{job["id"]}' because context_report_path '#{requested}' is not an allowed Markdown report. To fix, choose a report under the configured report directories."
      end

      limit = @config.inline_report_max_bytes
      body = ChainHandoff.truncate_bytes(@report_store.read_safe_text(safe).strip, limit)
      "---\nReferenced Report Context (#{File.basename(safe)}):\n#{body}\n---"
    rescue SystemCallError => e
      raise ValidationError, "Cannot run job '#{job["id"]}' because context_report_path could not be read (#{e.message}). To fix, check the path and permissions."
    end

    def build_contextual_prompt(prompt, repo_dir, git_info, worktree: nil, workspace_mode: Config::DEFAULT_WORKSPACE_MODE)
      commit_hash = git_info.dig("commit", "hash") || "N/A"
      commit_msg = git_info.dig("commit", "message").to_s
      # Trailer/commit-identity rules are opt-in (default OFF): an operator's
      # own global agent instructions (e.g. a personal AGENTS.md) may require
      # `Co-Authored-By:` trailers, and Klim must not override that. Only
      # operators who explicitly set KLIM_NO_COMMIT_TRAILERS=1 get the ban
      # sentence appended; by default the prompt says nothing about trailers
      # or commit identity.
      trailer_rule = if %w[1 true yes on].include?(ENV["KLIM_NO_COMMIT_TRAILERS"].to_s.strip.downcase)
                       " Do NOT add `Co-Authored-By:` / `Signed-off-by:` (or other) trailers to your commits, and do NOT change the repository's commit identity (`git config user.name`/`user.email`)."
                     end.to_s
      if worktree && WorktreeManager.autonomous_mode?(workspace_mode)
        branch_note = worktree[:reused_branch] ? " (continued chain branch)" : ""
        <<~PROMPT
          #{prompt}

          ---
          Isolated Git Worktree Context (workspace_mode: worktree_autonomous):
          - Worktree Directory (cwd): #{repo_dir}
          - Isolated Branch: #{worktree[:branch]}#{branch_note}
          - Base Ref: #{worktree[:base_ref]}
          - Base Commit: #{commit_hash} #{commit_msg}
          - Rules: You may edit files, run tests, commit, push to THIS isolated branch (`#{worktree[:branch]}`), and open/update/merge pull requests via `gh`/`glab` when requested by the task. Do NOT force-push (`git push --force`), do NOT push directly to `main`/`master` or the default branch, do NOT run `git reset --hard`, and do NOT modify files outside this directory.#{trailer_rule} Klim will commit any remaining uncommitted changes on this branch.
        PROMPT
      elsif worktree
        <<~PROMPT
          #{prompt}

          ---
          Isolated Git Worktree Context (workspace_mode: worktree_write):
          - Worktree Directory (cwd): #{repo_dir}
          - Isolated Branch: #{worktree[:branch]}
          - Base Ref: #{worktree[:base_ref]}
          - Base Commit: #{commit_hash} #{commit_msg}
          - Rules: You may edit files and run tests inside this isolated worktree. Do NOT run `git push`, `git reset --hard`, or modify files outside this directory.#{trailer_rule} Klim will commit any changes on this isolated branch for human review.
        PROMPT
      else
        <<~PROMPT
          #{prompt}

          ---
          Local Repo Context (read-only):
          - Directory (cwd): #{repo_dir}
          - Commit: #{commit_hash} #{commit_msg}
          - Working tree: #{git_info["dirty_tree"] ? "dirty" : "clean"}
          - Rules: Scope your inspection strictly to this directory. Do NOT inspect, modify, or report on other repositories outside this directory.
        PROMPT
      end
    end

    def resolve_script_command(script_path, windows: Platform.windows?)
      ext = File.extname(script_path).downcase

      if windows
        if ext == ".ps1"
          ps_bin = AgentRegistry.resolve_binary("pwsh") || AgentRegistry.resolve_binary("powershell") || "powershell.exe"
          return [ps_bin, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", script_path]
        end
        return cmd_script_command(script_path) if %w[.bat .cmd].include?(ext)

        bash_bin = AgentRegistry.resolve_binary("bash")
        raise MissingInterpreterError, interpreter_missing_message("bash") unless bash_bin

        return [bash_bin, script_path]
      end

      if ext == ".ps1"
        pwsh_bin = AgentRegistry.resolve_binary("pwsh") || AgentRegistry.resolve_binary("powershell")
        raise MissingInterpreterError, interpreter_missing_message("pwsh") unless pwsh_bin

        return [pwsh_bin, "-NoProfile", "-NonInteractive", "-File", script_path]
      end
      return [script_path] if File.executable?(script_path)

      ["/bin/bash", script_path]
    end

    # cmd.exe re-parses everything after /c as a command line, and Ruby's
    # Windows argv quoting escapes embedded quotes as \" (which cmd.exe treats
    # literally), so passing script_path alone misparses or injects paths with
    # spaces, &, ^, % or !. Caret-escape cmd metacharacters and prefix a space
    # so Ruby wraps the argument in quotes that /s strips, leaving one literal
    # command. /d disables AutoRun registry commands.
    def cmd_script_command(script_path)
      if script_path.match?(/[\r\n"]/)
        raise ValidationError, "Cannot run script because script_path contains disallowed control or quote characters. To fix, move or rename the script so its path has no CR, LF, or double quotes."
      end

      escaped = script_path.gsub(/[&|<>^()%!";=,\s@]/) { |ch| "^#{ch}" }
      ["cmd.exe", "/d", "/s", "/c", " #{escaped}"]
    end

    def interpreter_missing_message(bin)
      "Cannot run audit because interpreter '#{bin}' was not found in PATH. To fix, install #{bin} or add it to PATH, or set the job's script to use an installed interpreter."
    end

    def execute_with_timeout(env, cmd, chdir, timeout_sec)
      res = ProcessRunner.run(cmd, env: env, chdir: chdir, timeout_sec: timeout_sec)
      [res[:stdout], res[:stderr], res[:exit_code], res[:status]]
    end

    def format_report_body(job, stdout, stderr, status, exit_code, duration_sec, git_info, worktree_result: nil)
      base =
        if stdout.to_s.strip.empty?
          <<~MD
            # #{job["name"]} (`#{job["id"]}`)

            - **Status:** `#{status}`
            - **Exit Code:** `#{exit_code.nil? ? "N/A" : exit_code}`
            - **Duration:** `#{duration_sec}s`
            - **Repo:** `#{job["repo_dir"]}`
            - **Commit:** `#{git_info.dig("commit", "hash") || "N/A"}` #{git_info.dig("commit", "message")}

            ## Output
            No standard output was produced.

            #{"## Error Output (stderr)\n```text\n#{stderr.strip}\n```\n" unless stderr.to_s.strip.empty?}
          MD
        else
          stdout.to_s
        end

      return base unless worktree_result

      wt_section =
        if worktree_result["kept_branch"] && !worktree_result["changed_files"].empty?
          branch_suffix = worktree_result["reused_branch"] ? " (continued chain branch)" : ""
          <<~WT

            ---
            ## Worktree Summary
            - **Branch:** `#{worktree_result["branch"]}`#{branch_suffix} (`#{worktree_result["base_commit"]}..#{worktree_result["head_commit"]}`)
            - **Base Ref:** `#{worktree_result["base_ref"]}` (source: #{worktree_result["base_source"]})
            - **Changed Files:** #{worktree_result["changed_files"].size}
            - **Inspect Diff:** `git diff #{worktree_result["base_commit"]}..#{worktree_result["branch"]}`

            ```text
            #{worktree_result["diff_stat"]}
            ```
          WT
        elsif worktree_result["kept_branch"] && worktree_result["reused_branch"]
          base_line = ""
          unless worktree_result["base_ref"].to_s.strip.empty?
            base_line = "\n- **Base Ref:** `#{worktree_result["base_ref"]}` (source: #{worktree_result["base_source"]})"
          end
          "\n---\n## Worktree Summary\n- **Branch:** `#{worktree_result["branch"]}` (continued chain branch preserved; no additional local file changes were committed in this step)#{base_line}\n"
        else
          "\n---\n## Worktree Summary\n- No file changes were made; temporary worktree and branch were cleaned up.\n"
        end

      "#{base.rstrip}\n#{wt_section}"
    end

    def build_history_record(job:, duration_sec:, exit_code:, status:, git_info:, report_file:, chain_context: nil, worktree_result: nil)
      record = {
        "run_id" => @id_generator.call,
        "timestamp" => @clock.call.iso8601,
        "job_id" => job["id"],
        "job_name" => job["name"],
        "repo_dir" => job["repo_dir"],
        "workspace_mode" => job["workspace_mode"] || Config::DEFAULT_WORKSPACE_MODE,
        "agent_type" => job["agent_type"] || @config.default_agent_type,
        "source_type" => job["source_type"] || Config::DEFAULT_SOURCE_TYPE,
        "duration_sec" => duration_sec,
        "exit_code" => exit_code,
        "status" => status,
        "dirty_tree" => git_info["dirty_tree"],
        "commit" => git_info["commit"],
        "report_file" => report_file
      }
      if worktree_result && worktree_result["kept_branch"]
        record["worktree_branch"] = worktree_result["branch"]
        record["changed_files_count"] = worktree_result["changed_files"].size
        record["worktree_base_ref"] = worktree_result["base_ref"] unless worktree_result["base_ref"].to_s.strip.empty?
        record["worktree_base_source"] = worktree_result["base_source"] unless worktree_result["base_source"].to_s.strip.empty?
      end
      if chain_context
        record["chain_id"] = chain_context[:chain_id]
        record["chain_run_id"] = chain_context[:chain_run_id]
        record["step_index"] = chain_context[:step_index]
      end
      record
    end
  end
end
