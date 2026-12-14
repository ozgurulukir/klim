# frozen_string_literal: true

require "open3"
require "securerandom"
require "fileutils"
require "time"

module AuditManager
  class Runner
    def initialize(config: Config.new)
      @config = config
      @config.bootstrap!
      @job_store = JobStore.new(@config)
      @history_store = HistoryStore.new(@config)
    end

    def run_all
      jobs = @job_store.enabled_jobs
      jobs.map { |job| run_job(job["id"]) }
    end

    def run_job(job_id, chain_context: nil)
      job = @job_store.find(job_id)
      unless job
        raise ValidationError, "Cannot run job '#{job_id}' because it was not found in #{@config.jobs_file}."
      end

      @config.ensure_directories!
      lock_path = File.join(@config.locks_dir, "#{job["id"]}.lock")
      lock_file = File.open(lock_path, File::RDWR | File::CREAT, 0o644)

      unless lock_file.flock(File::LOCK_EX | File::LOCK_NB)
        lock_file.close
        return record_skipped_locked(job, chain_context: chain_context)
      end

      begin
        execute_locked_job(job, chain_context: chain_context)
      ensure
        lock_file.flock(File::LOCK_UN)
        lock_file.close
      end
    end

    private

    def record_skipped_locked(job, chain_context: nil)
      git_info = GitInspector.inspect_repo(job["repo_dir"])
      record = build_history_record(
        job: job,
        duration_sec: 0.0,
        exit_code: nil,
        status: "skipped_locked",
        git_info: git_info,
        report_file: nil,
        chain_context: chain_context
      )
      @history_store.append(record)
    end

    def execute_locked_job(job, chain_context: nil)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      timestamp_tag = Time.now.strftime("%Y%m%d-%H%M%S")
      report_dir = File.expand_path(job["report_dir"] || @config.reports_dir)
      FileUtils.mkdir_p(report_dir)

      report_filename = "audit-#{job["id"]}-#{timestamp_tag}.md"
      report_path = File.join(report_dir, report_filename)
      err_log_path = File.join(report_dir, "audit-#{job["id"]}-#{timestamp_tag}.err.log")
      latest_path = File.join(report_dir, "latest-#{job["id"]}.md")

      git_info = GitInspector.inspect_repo(job["repo_dir"])
      worktree_result = nil

      if job["workspace_mode"] == "worktree_write" && ENV["AUDIT_DRY_RUN"] != "1"
        stdout = ""
        stderr = ""
        exit_code = nil
        status = "error"
        begin
          same_repo = chain_context &&
                      !chain_context[:prev_repo_dir].to_s.strip.empty? &&
                      File.expand_path(chain_context[:prev_repo_dir]) == File.expand_path(job["repo_dir"])
          base_ref = same_repo && !chain_context[:prev_worktree_branch].to_s.strip.empty? ? chain_context[:prev_worktree_branch] : "HEAD"
          worktree_result = WorktreeManager.new(@config).with_isolated_worktree(
            repo_dir: job["repo_dir"],
            job_id: job["id"],
            timestamp_tag: timestamp_tag,
            base_ref: base_ref
          ) do |wt|
            stdout, stderr, exit_code, status = run_script(job, chain_context: chain_context, worktree: wt)
          end
        rescue ValidationError => e
          stdout = ""
          stderr = "#{e.message}\n"
          exit_code = 1
          status = "error"
        end
      else
        stdout, stderr, exit_code, status = run_script(job, chain_context: chain_context)
      end

      duration_sec = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).round(2)

      report_body = format_report_body(job, stdout, stderr, status, exit_code, duration_sec, git_info, worktree_result: worktree_result)
      File.write(report_path, report_body)
      link_latest_report(report_path, latest_path)
      File.write(err_log_path, stderr) unless stderr.to_s.empty?

      record = build_history_record(
        job: job,
        duration_sec: duration_sec,
        exit_code: exit_code,
        status: status,
        git_info: git_info,
        report_file: report_path,
        chain_context: chain_context,
        worktree_result: worktree_result
      )
      @history_store.append(record)
    end

    def run_script(job, chain_context: nil, worktree: nil)
      repo_dir = worktree ? worktree[:path] : job["repo_dir"]
      workspace_mode = job["workspace_mode"].to_s.empty? ? "read_only" : job["workspace_mode"].to_s
      timeout_sec = (job["timeout_sec"] || Config::DEFAULT_TIMEOUT_SEC).to_i

      unless Dir.exist?(repo_dir)
        return ["", "Cannot run audit because repo_dir does not exist: #{repo_dir}\n", 127, "error"]
      end

      agent_type = job["agent_type"].to_s.strip
      agent_type = @config.default_agent_type if agent_type.empty?
      agent_bin = job["agent_bin"].to_s.strip
      agent_bin = job["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = @config.default_agent_bin if agent_bin.empty?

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
      end

      if job["source_type"] == "prompt" || job["script_path"].to_s.strip.empty?
        return run_prompt_directly(job, env, repo_dir, agent_type, agent_bin, timeout_sec, chain_context: chain_context, worktree: worktree)
      end

      script_path = job["script_path"]
      unless script_path && File.file?(script_path)
        return ["", "Cannot run audit because script_path does not exist: #{script_path}\n", 127, "error"]
      end

      cmd = resolve_script_command(script_path)
      execute_with_timeout(env, cmd, repo_dir, timeout_sec)
    rescue StandardError => e
      ["", "Runner error: #{e.class}: #{e.message}\n", 1, "error"]
    end

    def run_prompt_directly(job, env, repo_dir, agent_type, agent_bin, timeout_sec, chain_context: nil, worktree: nil)
      git_info = GitInspector.inspect_repo(repo_dir)
      if ENV["AUDIT_DRY_RUN"] == "1"
        commit_hash = git_info.dig("commit", "hash") || "N/A"
        body = <<~MD
          # #{I18n.t("defaults.dry_run_title")} (#{job["id"]})

          - **Repo:** `#{repo_dir}`
          - **Workspace Mode:** `#{job["workspace_mode"] || "read_only"}`
          - **Agent:** `#{agent_type}` (`#{agent_bin}`)
          - **Commit:** `#{commit_hash}` (#{git_info["dirty_tree"] ? "dirty" : "clean"})
          - **Mode:** `#{I18n.t("defaults.dry_run_mode")}`
        MD
        if chain_context
          is_last = chain_context[:step_index].to_i >= chain_context[:total_steps].to_i
          handoff_json = JSON.pretty_generate(
            "continue" => !is_last,
            "severity" => "info",
            "summary" => "Dry-run completed for #{job["id"]} (step #{chain_context[:step_index]}/#{chain_context[:total_steps]}).",
            "next_focus" => [],
            "data" => { "dry_run" => true }
          )
          body += "\n```json klim-handoff\n#{handoff_json}\n```\n"
        end
        return [body, "", 0, "ok"]
      end

      resolved = AgentRegistry.resolve_binary(agent_bin)
      unless resolved
        return ["", "Cannot run job because agent binary '#{agent_bin}' (#{agent_type}) was not found in PATH.\n", 127, "error"]
      end

      full_prompt = build_contextual_prompt(job["audit_prompt"].to_s, repo_dir, git_info, worktree: worktree)
      if chain_context && !chain_context[:prompt_suffix].to_s.strip.empty?
        full_prompt = "#{full_prompt}\n#{chain_context[:prompt_suffix]}"
      end
      cmd = AgentRegistry.build_command(
        agent_type: agent_type,
        agent_bin: resolved,
        agent_model: job["agent_model"],
        agent_args: job["agent_args"],
        prompt: full_prompt,
        workspace_mode: job["workspace_mode"] || "read_only"
      )
      execute_with_timeout(env, cmd, repo_dir, timeout_sec)
    end

    def build_contextual_prompt(prompt, repo_dir, git_info, worktree: nil)
      commit_hash = git_info.dig("commit", "hash") || "N/A"
      commit_msg = git_info.dig("commit", "message").to_s
      if worktree
        <<~PROMPT
          #{prompt}

          ---
          Isolated Git Worktree Context (workspace_mode: worktree_write):
          - Worktree Directory (cwd): #{repo_dir}
          - Isolated Branch: #{worktree[:branch]}
          - Base Commit: #{commit_hash} #{commit_msg}
          - Rules: You may edit files and run tests inside this isolated worktree. Do NOT run `git push`, `git reset --hard`, or modify files outside this directory. Klim will commit any changes on this isolated branch for human review.
        PROMPT
      else
        <<~PROMPT
          #{prompt}

          ---
          Local Repo Context (read-only):
          - Directory: #{repo_dir}
          - Commit: #{commit_hash} #{commit_msg}
          - Working tree: #{git_info["dirty_tree"] ? "dirty" : "clean"}
        PROMPT
      end
    end

    def resolve_script_command(script_path)
      return [script_path] if File.executable?(script_path) && !Platform.windows?

      if Platform.windows?
        ext = File.extname(script_path).downcase
        return ["pwsh", "-NoProfile", "-File", script_path] if ext == ".ps1"
        return ["cmd.exe", "/c", script_path] if %w[.bat .cmd].include?(ext)
        return ["bash", script_path]
      end

      ["/bin/bash", script_path]
    end

    def link_latest_report(report_path, latest_path)
      FileUtils.ln_sf(File.basename(report_path), latest_path)
    rescue Errno::EACCES, Errno::EPERM, NotImplementedError
      FileUtils.cp(report_path, latest_path)
    end

    def execute_with_timeout(env, cmd, chdir, timeout_sec)
      stdout_str = +""
      stderr_str = +""
      timed_out = false
      exit_code = nil

      spawn_opts = { chdir: chdir }
      if Platform.windows?
        spawn_opts[:new_pgroup] = true
      else
        spawn_opts[:pgroup] = true
      end

      Open3.popen3(env, *cmd, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        out_reader = Thread.new { stdout.read }
        err_reader = Thread.new { stderr.read }

        if wait_thr.join(timeout_sec).nil?
          timed_out = true
          terminate_process_group(wait_thr.pid)
          wait_thr.join(2)
        end

        stdout_str = out_reader.value.to_s
        stderr_str = err_reader.value.to_s
        exit_code = timed_out ? nil : wait_thr.value.exitstatus
      end

      status =
        if timed_out
          "timeout"
        elsif exit_code == 0
          "ok"
        else
          "error"
        end

      [stdout_str, stderr_str, exit_code, status]
    end

    def terminate_process_group(pid)
      if Platform.windows?
        Open3.capture3("taskkill", "/T", "/F", "/PID", pid.to_s)
      else
        Process.kill("TERM", -pid)
        sleep 0.5
        Process.kill("KILL", -pid)
      end
    rescue Errno::ESRCH, Errno::EPERM, Errno::ENOENT
      begin
        Process.kill("KILL", pid)
      rescue StandardError
        nil
      end
    end

    def format_report_body(job, stdout, stderr, status, exit_code, duration_sec, git_info, worktree_result: nil)
      base =
        if !stdout.to_s.strip.empty?
          stdout.to_s
        else
          <<~MD
            # #{job["name"]} (`#{job["id"]}`)

            - **Status:** `#{status}`
            - **Exit Code:** `#{exit_code.nil? ? "N/A" : exit_code}`
            - **Duration:** `#{duration_sec}s`
            - **Repo:** `#{job["repo_dir"]}`
            - **Commit:** `#{git_info.dig("commit", "hash") || "N/A"}` #{git_info.dig("commit", "message")}

            ## Output
            No standard output was produced.

            #{stderr.to_s.strip.empty? ? "" : "## Error Output (stderr)\n```text\n#{stderr.strip}\n```\n"}
          MD
        end

      return base unless worktree_result

      wt_section =
        if worktree_result["kept_branch"]
          <<~WT

            ---
            ## Worktree Summary
            - **Branch:** `#{worktree_result["branch"]}` (`#{worktree_result["base_commit"]}..#{worktree_result["head_commit"]}`)
            - **Changed Files:** #{worktree_result["changed_files"].size}
            - **Inspect Diff:** `git diff #{worktree_result["base_commit"]}..#{worktree_result["branch"]}`

            ```text
            #{worktree_result["diff_stat"]}
            ```
          WT
        else
          "\n---\n## Worktree Summary\n- No file changes were made; temporary worktree and branch were cleaned up.\n"
        end

      "#{base.rstrip}\n#{wt_section}"
    end

    def build_history_record(job:, duration_sec:, exit_code:, status:, git_info:, report_file:, chain_context: nil, worktree_result: nil)
      record = {
        "run_id" => SecureRandom.uuid,
        "timestamp" => Time.now.iso8601,
        "job_id" => job["id"],
        "job_name" => job["name"],
        "repo_dir" => job["repo_dir"],
        "workspace_mode" => job["workspace_mode"] || "read_only",
        "agent_type" => job["agent_type"] || "agy",
        "source_type" => job["source_type"],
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
