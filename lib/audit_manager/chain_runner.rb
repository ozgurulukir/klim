# frozen_string_literal: true

require "json"
require "fileutils"
require "securerandom"
require "time"
require_relative "resource_id"

module AuditManager
  # Executes a linear chain of existing jobs with deterministic structured handoff storage.
  class ChainRunner
    def initialize(config: Config.new, clock: -> { Time.now }, monotonic_clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, id_hex_generator: ->(n) { SecureRandom.hex(n) })
      @config = config
      @clock = clock
      @monotonic_clock = monotonic_clock
      @id_hex_generator = id_hex_generator
      @config.bootstrap!
      @chain_store = ChainStore.new(@config)
      @job_store = JobStore.new(@config)
      @repo_profile_store = RepoProfileStore.new(@config)
      @report_store = ReportStore.new(@config)
      @runner = Runner.new(config: @config, clock: @clock)
    end

    def run_chain(chain_id, exclusive: false, cleanup: nil)
      validate_chain_id!(chain_id)

      chain = @chain_store.find(chain_id)
      unless chain
        raise ValidationError, "Cannot run chain '#{chain_id}' because it was not found in #{@config.chains_file}."
      end

      validate_chain_id!(chain["id"])

      @config.ensure_directories!
      with_chain_gate(chain, exclusive: exclusive) do
        lock_path = File.join(@config.chain_locks_dir, "#{chain["id"]}.lock")
        result = nil
        claimed = AtomicFile.with_locked_open(lock_path) do |_lock_file|
          # Re-read under the lock: a concurrent delete may have removed the
          # chain definition between the pre-lock find and acquiring the lock.
          live_chain = @chain_store.find(chain_id)
          unless live_chain
            raise ValidationError, "Cannot run chain '#{chain_id}' because it was not found in #{@config.chains_file}."
          end

          result = execute_locked_chain(live_chain, cleanup: cleanup)
        end
        claimed ? result : build_locked_manifest(chain)
      end
    end

    private

    # Every chain run holds <locks_dir>/chains.lock before its per-chain lock:
    # LOCK_SH for normal runs (concurrent across distinct chains), LOCK_EX for
    # --exclusive (mutually excludes both exclusive and non-exclusive runs).
    def with_chain_gate(chain, exclusive:)
      gate_path = File.join(@config.locks_dir, "chains.lock")
      mode = exclusive ? File::LOCK_EX : File::LOCK_SH
      flags = File::RDWR | File::CREAT
      flags |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      File.open(gate_path, flags, 0o600) do |gate_file|
        unless try_gate_lock(gate_file, mode)
          return build_locked_manifest(chain) unless exclusive

          raise ValidationError,
                "Cannot run chain '#{LogSanitizer.sanitize_message(chain["id"])}' because another chain run is in progress. " \
                "To fix, wait for it to finish or run without --exclusive."
        end

        begin
          yield
        ensure
          gate_file.flock(File::LOCK_UN)
        end
      end
    end

    # Bounded retry mirrors AtomicFile.try_exclusive_lock so microsecond shared
    # probes do not cause false contention while a genuine holder still blocks.
    def try_gate_lock(file, mode, attempts: 8, retry_delay: 0.001)
      attempts.times do |attempt|
        return true if file.flock(mode | File::LOCK_NB)

        sleep(retry_delay) if attempt < attempts - 1
      end
      false
    end

    def validate_chain_id!(chain_id)
      text = chain_id.to_s
      return if ResourceId.valid?(text)

      raise ValidationError, "Cannot run chain '#{LogSanitizer.sanitize_message(chain_id)}' because its ID is invalid. To fix, use letters, numbers, hyphens (-), or underscores (_) in #{@config.chains_file}."
    end

    def execute_locked_chain(chain, cleanup: nil)
      started_mono = @monotonic_clock.call
      now = @clock.call
      started_at = now.utc.iso8601
      chain_run_id = "#{now.strftime("%Y%m%d-%H%M%S")}-#{@id_hex_generator.call(3)}"
      budget_sec = chain["max_duration_sec"].to_i

      run_dir = File.join(@chain_store.runs_dir(chain["id"]), chain_run_id)
      FileUtils.mkdir_p(run_dir)

      steps = chain["steps"]
      state = {
        step_records: [],
        prev_step: nil,
        latest_worktree_by_repo: {},
        overall_status: "ok",
        stop_reason: nil,
        stopped: false,
        interrupt_context: {},
        in_flight_step: nil
      }

      begin
        steps.each_with_index do |job_id, idx|
          step_index = idx + 1

          if state[:stopped]
            state[:step_records] << build_skipped_step(step_index, job_id, state[:stop_reason])
            next
          end

          elapsed = @monotonic_clock.call - started_mono
          if budget_exhausted?(budget_sec, elapsed, step_timeout_sec(job_id), first_step: step_index == 1)
            state[:stop_reason] = "budget_exhausted"
            state[:stopped] = true
            state[:step_records] << build_skipped_step(step_index, job_id, state[:stop_reason])
            next
          end

          step_dir = resolve_step_dir!(run_dir, step_index, job_id)
          remaining_budget_sec = budget_sec.positive? ? [(budget_sec - elapsed).floor, 0].max : nil
          state[:in_flight_step] = {
            step_index: step_index,
            job_id: job_id,
            step_dir: step_dir,
            started_mono: @monotonic_clock.call
          }
          # A previous step's preserved worktree must not leak into this
          # step's aborted record if the interrupt lands before Runner runs.
          state[:interrupt_context].clear
          step_entry, extracted = execute_step(
            chain: chain,
            chain_run_id: chain_run_id,
            step_index: step_index,
            total_steps: steps.size,
            job_id: job_id,
            step_dir: step_dir,
            state: state,
            remaining_budget_sec: remaining_budget_sec
          )

          apply_step_outcome!(state, chain: chain, step_entry: step_entry, extracted: extracted, total_steps: steps.size)
        end

        manifest = persist_manifest(
          chain: chain,
          chain_run_id: chain_run_id,
          run_dir: run_dir,
          started_at: started_at,
          started_mono: started_mono,
          state: state,
          budget_sec: budget_sec
        )
        if cleanup
          cleanup_result = cleanup_policy_matches?(cleanup, state) ? cleanup_run_artifacts!(state) : nil
          manifest = persist_manifest(
            chain: chain,
            chain_run_id: chain_run_id,
            run_dir: run_dir,
            started_at: started_at,
            started_mono: started_mono,
            state: state,
            budget_sec: budget_sec,
            cleanup: cleanup,
            cleanup_result: cleanup_result
          )
        end
        manifest
      rescue SignalException => e
        persist_interrupted_manifest(
          chain: chain,
          chain_run_id: chain_run_id,
          run_dir: run_dir,
          started_at: started_at,
          started_mono: started_mono,
          state: state,
          error: e,
          budget_sec: budget_sec
        )
        raise
      end
    end

    def budget_exhausted?(budget_sec, elapsed, step_timeout, first_step:)
      return false unless budget_sec.positive?
      return true if elapsed >= budget_sec
      # Step 1's timeout equals the budget in the common single-step case;
      # only reserve headroom for subsequent steps.
      return false if first_step

      elapsed + step_timeout > budget_sec
    end

    def step_timeout_sec(job_id)
      job = @job_store.find(job_id)
      parsed = Float(job && job["timeout_sec"].to_s.strip, exception: false)
      return parsed.to_i if parsed&.finite? && parsed.positive? && parsed <= Config::MAX_TIMEOUT_SEC

      Config::DEFAULT_TIMEOUT_SEC
    end

    def cleanup_policy_matches?(mode, state)
      return false unless %w[success always].include?(mode)

      mode == "always" || (state[:overall_status] == "ok" && state[:stop_reason].nil?)
    end

    def cleanup_run_artifacts!(state)
      worktree_pairs = state[:step_records].filter_map do |record|
        worktree_dir = record["worktree_dir"]
        repo_dir = record["repo_dir"]
        next if worktree_dir.to_s.strip.empty? || repo_dir.to_s.strip.empty?

        [repo_dir, worktree_dir]
      end.uniq
      branch_pairs = state[:step_records].filter_map do |record|
        branch = record["worktree_branch"]
        repo_dir = record["repo_dir"]
        next unless WorktreeManager.klim_branch?(branch) && !repo_dir.to_s.strip.empty?

        [repo_dir, branch]
      end.uniq

      cleaned_worktrees = []
      cleaned_branches = []
      cleanup_errors = []
      worktree_manager = WorktreeManager.new(@config)

      worktree_pairs.each do |repo_dir, worktree_dir|
        worktree_manager.cleanup_preserved_worktree!(repo_dir, worktree_dir)
        cleaned_worktrees << worktree_dir
      rescue StandardError => e
        cleanup_errors << LogSanitizer.sanitize_message("Cannot clean up worktree '#{worktree_dir}': #{e.message}")
      end

      branch_pairs.each do |repo_dir, branch|
        worktree_manager.delete_klim_branch!(repo_dir, branch)
        cleaned_branches << branch
      rescue StandardError => e
        cleanup_errors << LogSanitizer.sanitize_message("Cannot delete branch '#{branch}': #{e.message}")
      end

      cleanup_errors.each { |message| warn("Klim: #{message}") }
      { cleaned_worktrees: cleaned_worktrees, cleaned_branches: cleaned_branches, cleanup_errors: cleanup_errors }
    end

    def resolve_step_dir!(run_dir, step_index, job_id)
      unless ResourceId.valid?(job_id.to_s)
        raise ValidationError, "Cannot execute chain step because job_id '#{LogSanitizer.sanitize_message(job_id)}' is invalid."
      end

      step_slug = format("step-%02d-%s", step_index, job_id)
      step_dir = File.expand_path(File.join(run_dir, step_slug))
      unless step_dir.start_with?("#{File.expand_path(run_dir)}#{File::SEPARATOR}")
        raise ValidationError, "Cannot create chain step directory outside '#{run_dir}'."
      end

      step_dir
    end

    def build_skipped_step(step_index, job_id, stop_reason)
      {
        "step_index" => step_index,
        "job_id" => job_id,
        "status" => (stop_reason == "stopped_by_handoff" ? "skipped_by_handoff" : "skipped"),
        "duration_sec" => 0.0,
        "exit_code" => nil,
        "report_file" => nil,
        "input_file" => nil,
        "handoff_file" => nil,
        "handoff" => nil
      }
    end

    def append_aborted_steps!(state, step, steps)
      unless state[:step_records].any? { |record| record["step_index"] == step[:step_index] }
        interrupt_context = state[:interrupt_context]
        worktree = interrupt_context[:worktree_result]
        completed = interrupt_context[:completed_record]
        state[:step_records] << {
          "step_index" => step[:step_index],
          "job_id" => step[:job_id],
          "run_id" => completed && completed["run_id"],
          "status" => completed ? completed["status"] : "aborted",
          "duration_sec" => (@monotonic_clock.call - step[:started_mono]).round(2),
          "exit_code" => completed && completed["exit_code"],
          "report_file" => interrupt_context[:report_file],
          "repo_dir" => worktree && worktree["repo_dir"],
          "worktree_branch" => interrupt_context[:branch],
          "worktree_dir" => interrupt_context[:worktree_dir],
          "child_pid" => interrupt_context[:child_pid],
          "input_file" => File.join(step[:step_dir], "input.json"),
          "handoff_file" => nil,
          "handoff_valid" => false,
          "handoff_error" => nil,
          "handoff" => nil
        }
      end
      steps.drop(step[:step_index]).each_with_index do |job_id, idx|
        state[:step_records] << build_skipped_step(step[:step_index] + idx + 1, job_id, "interrupted")
      end
    end

    def persist_interrupted_manifest(chain:, chain_run_id:, run_dir:, started_at:, started_mono:, state:, error:, budget_sec: 0)
      state[:overall_status] = "aborted"
      state[:stop_reason] = "interrupted"
      if state[:in_flight_step]
        append_aborted_steps!(state, state[:in_flight_step], chain["steps"])
      else
        # Interrupt landed between steps, during a handoff envelope write,
        # or during the final manifest write: every step without a record is
        # skipped, never omitted or duplicated.
        recorded = state[:step_records].last ? state[:step_records].last["step_index"] : 0
        chain["steps"].drop(recorded).each_with_index do |job_id, idx|
          state[:step_records] << build_skipped_step(recorded + idx + 1, job_id, "interrupted")
        end
      end
      manifest = persist_manifest(
        chain: chain,
        chain_run_id: chain_run_id,
        run_dir: run_dir,
        started_at: started_at,
        started_mono: started_mono,
        state: state,
        budget_sec: budget_sec
      )
      log_interrupted_chain(chain: chain, step: state[:in_flight_step], interrupt_context: state[:interrupt_context], error: error)
      manifest
    rescue StandardError => e
      # Never mask the original signal even if manifest persistence fails.
      warn("Klim: #{LogSanitizer.sanitize_message("Could not persist aborted chain manifest: #{e.class}: #{e.message}")}")
      nil
    end

    def log_interrupted_chain(chain:, step:, interrupt_context:, error:)
      parts = ["Klim: Chain '#{chain["id"]}' interrupted"]
      parts << "step=#{step[:step_index]} job=#{step[:job_id]}" if step
      parts << "signal=#{error.class.name}"
      parts << "worktree=#{interrupt_context[:worktree_dir]}" if interrupt_context[:worktree_dir]
      parts << "branch=#{interrupt_context[:branch]}" if interrupt_context[:branch]
      parts << "child_pid=#{interrupt_context[:child_pid]}" if interrupt_context[:child_pid]
      parts << "preserved worktree/branch remain for inspection" if interrupt_context[:worktree_dir]
      parts << "agent child group terminated" if interrupt_context[:child_pid]
      warn(LogSanitizer.sanitize_message(parts.join("; ")))
    end

    def execute_step(chain:, chain_run_id:, step_index:, total_steps:, job_id:, step_dir:, state:, remaining_budget_sec: nil)
      FileUtils.mkdir_p(step_dir)
      input_path = File.join(step_dir, "input.json")
      handoff_path = File.join(step_dir, "handoff.json")

      step_job = @job_store.find(job_id)
      prev_step = state[:prev_step]
      effective_prev_branch, effective_prev_repo = resolve_prev_worktree(step_job, prev_step, state[:latest_worktree_by_repo])

      input_payload = build_input_payload(
        chain: chain,
        chain_run_id: chain_run_id,
        step_index: step_index,
        total_steps: total_steps,
        job_id: job_id,
        prev_step: prev_step,
        prev_worktree_branch: effective_prev_branch
      )
      AtomicFile.write_json(input_path, input_payload)

      chain_context = build_chain_context(
        chain: chain,
        chain_run_id: chain_run_id,
        step_index: step_index,
        total_steps: total_steps,
        input_path: input_path,
        input_payload: input_payload,
        prev_step: prev_step,
        prev_worktree_branch: effective_prev_branch,
        prev_repo_dir: effective_prev_repo,
        step_job: step_job,
        remaining_budget_sec: remaining_budget_sec
      )
      chain_context[:interrupt_context] = state[:interrupt_context]

      run_record, extracted = run_step_job(job_id, step_job, chain_context)
      if run_record["worktree_branch"] && !run_record["repo_dir"].to_s.strip.empty?
        state[:latest_worktree_by_repo][canonical_path(run_record["repo_dir"])] = run_record["worktree_branch"]
      end

      step_status = run_record["status"]
      if step_status == "ok" && chain["handoff_mode"] == "strict" && !extracted[:valid]
        step_status = "invalid_output"
      end

      handoff_data = extracted[:data]
      blocker = handoff_data && handoff_data["blocker"]
      step_entry = {
        "step_index" => step_index,
        "job_id" => job_id,
        "run_id" => run_record["run_id"],
        "status" => step_status,
        "duration_sec" => run_record["duration_sec"],
        "exit_code" => run_record["exit_code"],
        "report_file" => run_record["report_file"],
        "repo_dir" => run_record["repo_dir"],
        "default_branch" => run_record["default_branch"],
        "base_commit" => run_record["base_commit"],
        "dirty_tree" => run_record["dirty_tree"],
        "worktree_branch" => run_record["worktree_branch"],
        "worktree_dir" => run_record["worktree_dir"],
        "input_file" => input_path,
        "handoff_file" => nil,
        "handoff_valid" => extracted[:valid],
        "handoff_error" => extracted[:error],
        "handoff" => handoff_data,
        "blocker" => blocker.to_s.empty? ? nil : blocker,
        "handoff_data_keys" => (handoff_data && handoff_data["data"].is_a?(Hash) ? handoff_data["data"].keys.sort : []),
        "handoff_data_truncated" => handoff_data.is_a?(Hash) && handoff_data["data_truncated"] == true
      }
      step_entry["noop"] = true if extracted[:valid] && handoff_data && handoff_data["skip"] == true
      # Runner has already persisted the report and history row. Publish the
      # completed step before the handoff envelope write so an interrupt in
      # that window keeps the real status/report instead of relabeling it as
      # aborted, and cannot duplicate a step_index.
      state[:step_records] << step_entry
      state[:prev_step] = step_entry
      state[:in_flight_step] = nil
      state[:interrupt_context].clear

      write_handoff_envelope(handoff_path, chain: chain, chain_run_id: chain_run_id, step_index: step_index, job_id: job_id, run_record: run_record, extracted: extracted)
      step_entry["handoff_file"] = handoff_path

      [step_entry, extracted]
    end

    def canonical_path(path)
      WorktreeManager.canonical_path(path)
    end

    def resolve_prev_worktree(step_job, prev_step, latest_worktree_by_repo)
      step_repo_key = step_job && !step_job["repo_dir"].to_s.strip.empty? ? canonical_path(step_job["repo_dir"]) : nil
      inherited_branch = step_repo_key ? latest_worktree_by_repo[step_repo_key] : nil
      return [inherited_branch, step_job["repo_dir"]] if inherited_branch

      # Never carry a worktree branch across repositories: it does not exist in
      # the next step's repo and would produce a broken `git show` instruction.
      can_inherit_prev = !step_repo_key || same_repo?(step_job, prev_step)
      if can_inherit_prev && prev_step
        [prev_step["worktree_branch"], prev_step["repo_dir"]]
      else
        [nil, nil]
      end
    end

    def same_repo?(step_job, prev_step)
      return false unless step_job && prev_step

      step_repo = step_job["repo_dir"].to_s.strip
      prev_repo = prev_step["repo_dir"].to_s.strip
      return false if step_repo.empty? || prev_repo.empty?

      canonical_path(step_repo) == canonical_path(prev_repo)
    end

    def build_chain_context(chain:, chain_run_id:, step_index:, total_steps:, input_path:, input_payload:, prev_step:, prev_worktree_branch:, prev_repo_dir:, step_job: nil, remaining_budget_sec: nil)
      prev_excerpt = read_prev_excerpt(prev_step)
      token_values = build_token_values(
        chain: chain,
        step_index: step_index,
        total_steps: total_steps,
        job_id: input_payload["job_id"],
        step_job: step_job
      )
      prev_context = ChainHandoff.build_previous_context(
        input_payload,
        prev_report_excerpt: prev_excerpt,
        handoff_file: input_payload["prev_handoff_file"]
      )
      expanded_suffix = ChainHandoff.expand_tokens(chain["prompt_suffix"].to_s, token_values)
      output_instructions = ChainHandoff.build_output_instructions(step_index: step_index, total_steps: total_steps)
      # Keep the klim-handoff output contract LAST so token values cannot
      # accidentally place instructions after the contract.
      prompt_suffix = [prev_context, expanded_suffix, output_instructions].reject(&:empty?).join("\n")
      prompt_preamble = ChainHandoff.expand_tokens(chain["prompt_preamble"].to_s, token_values)

      strict = chain["handoff_mode"] == "strict"
      {
        chain_id: chain["id"],
        chain_run_id: chain_run_id,
        step_index: step_index,
        total_steps: total_steps,
        input_file: input_path,
        prev_job_id: prev_step ? prev_step["job_id"] : nil,
        prev_status: prev_step ? prev_step["status"] : nil,
        prev_report_file: prev_step ? prev_step["report_file"] : nil,
        prev_handoff_file: prev_step ? prev_step["handoff_file"] : nil,
        prev_worktree_branch: prev_worktree_branch,
        prev_repo_dir: prev_repo_dir,
        handoff_keys: strict ? chain["handoff_keys"] : nil,
        handoff_data_keys: strict ? chain["handoff_data_keys"] : nil,
        prompt_preamble: prompt_preamble,
        prompt_suffix: prompt_suffix,
        token_values: token_values,
        remaining_budget_sec: remaining_budget_sec
      }
    end

    def build_token_values(chain:, step_index:, total_steps:, job_id:, step_job:)
      repo_dir = step_job ? step_job["repo_dir"] : nil
      @repo_profile_store.token_values(repo_dir).merge(
        "chain_id" => chain["id"].to_s,
        "step_index" => step_index.to_s,
        "total_steps" => total_steps.to_s,
        "job_id" => job_id.to_s
      )
    end

    def run_step_job(job_id, step_job, chain_context)
      run_record = @runner.run_job(job_id, chain_context: chain_context)
      report_body = run_record["report_file"] && File.file?(run_record["report_file"]) ? @report_store.read_safe_text(run_record["report_file"]) : ""
      extracted = ChainHandoff.extract(
        report_body,
        max_data_bytes: @config.handoff_data_max_bytes,
        expected_keys: chain_context[:handoff_keys],
        expected_data_keys: chain_context[:handoff_data_keys]
      )
      [run_record, extracted]
    rescue StandardError => e
      failed_record = {
        "run_id" => nil,
        "status" => "error",
        "duration_sec" => 0.0,
        "exit_code" => nil,
        "report_file" => nil,
        "repo_dir" => step_job ? step_job["repo_dir"] : nil,
        "worktree_branch" => nil
      }
      [failed_record, { found: false, valid: false, error: LogSanitizer.sanitize_message(e.message), data: nil }]
    end

    def write_handoff_envelope(handoff_path, chain:, chain_run_id:, step_index:, job_id:, run_record:, extracted:)
      handoff_data = extracted[:data]
      AtomicFile.write_json(handoff_path, {
                              "chain_id" => chain["id"],
                              "chain_run_id" => chain_run_id,
                              "step_index" => step_index,
                              "job_id" => job_id,
                              "status" => run_record["status"],
                              "report_file" => run_record["report_file"],
                              "found" => extracted[:found],
                              "valid" => extracted[:valid],
                              "error" => extracted[:error],
                              "blocker" => handoff_data && handoff_data["blocker"],
                              "data_truncated" => !!(handoff_data && handoff_data["data_truncated"]),
                              "data" => handoff_data
                            })
    end

    def apply_step_outcome!(state, chain:, step_entry:, extracted:, total_steps:)
      state[:warnings] ||= []
      step_status = step_entry["status"]
      if step_status == "invalid_output"
        state[:overall_status] = "error"
        if chain["stop_on_error"]
          state[:stop_reason] = "invalid_handoff"
          state[:stopped] = true
        end
      elsif %w[error timeout skipped_locked].include?(step_status)
        state[:overall_status] = step_status == "timeout" ? "timeout" : "error"
        if chain["stop_on_error"]
          state[:stop_reason] = "step_failed"
          state[:stopped] = true
        end
      elsif extracted[:valid] && extracted[:data]["continue"] == false
        if step_entry["step_index"] >= total_steps
          message = "Step #{step_entry["step_index"]} (#{step_entry["job_id"]}) set continue: false on the final step; " \
                    "continue: false is ignored there and does not stop the chain."
          warn("Klim: #{LogSanitizer.sanitize_message(message)}")
        else
          state[:stop_reason] = "stopped_by_handoff"
          state[:stopped] = true
          data = extracted[:data]["data"]
          if extracted[:data]["severity"] == "info" && (!data.is_a?(Hash) || data.empty?)
            state[:warnings] << LogSanitizer.sanitize_message(
              "Step #{step_entry["step_index"]} (#{step_entry["job_id"]}) stopped the chain with severity=info and empty data; " \
              "this usually means 'nothing to do', not a real stop."
            )
          end
        end
      end
    end

    def persist_manifest(chain:, chain_run_id:, run_dir:, started_at:, started_mono:, state:, budget_sec: 0, cleanup: nil, cleanup_result: nil)
      duration_sec = (@monotonic_clock.call - started_mono).round(2)
      manifest = {
        "chain_id" => chain["id"],
        "chain_name" => chain["name"],
        "chain_run_id" => chain_run_id,
        "status" => state[:overall_status],
        "stop_reason" => state[:stop_reason],
        "handoff_mode" => chain["handoff_mode"],
        "stop_on_error" => chain["stop_on_error"],
        "started_at" => started_at,
        "finished_at" => @clock.call.utc.iso8601,
        "duration_sec" => duration_sec,
        "budget_sec" => budget_sec,
        "budget_spent_sec" => duration_sec,
        "run_dir" => run_dir,
        "steps" => state[:step_records]
      }
      manifest["warnings"] = state[:warnings] if state[:warnings] && !state[:warnings].empty?
      if cleanup
        manifest["cleanup"] = cleanup
        manifest["cleaned_worktrees"] = cleanup_result ? cleanup_result[:cleaned_worktrees] : []
        manifest["cleaned_branches"] = cleanup_result ? cleanup_result[:cleaned_branches] : []
        manifest["cleanup_errors"] = cleanup_result ? cleanup_result[:cleanup_errors] : []
      end

      AtomicFile.write_json(File.join(run_dir, "manifest.json"), manifest)
      AtomicFile.write_json(
        File.join(@chain_store.chain_dir(chain["id"]), "latest.json"),
        { "chain_id" => chain["id"], "chain_run_id" => chain_run_id, "updated_at" => manifest["finished_at"] }
      )
      manifest
    end

    def build_input_payload(chain:, chain_run_id:, step_index:, total_steps:, job_id:, prev_step:, prev_worktree_branch: nil)
      {
        "chain_id" => chain["id"],
        "chain_run_id" => chain_run_id,
        "step_index" => step_index,
        "total_steps" => total_steps,
        "job_id" => job_id,
        "prev_job_id" => prev_step ? prev_step["job_id"] : nil,
        "prev_status" => prev_step ? prev_step["status"] : nil,
        "prev_report_file" => prev_step ? prev_step["report_file"] : nil,
        "prev_handoff_file" => prev_step ? prev_step["handoff_file"] : nil,
        "prev_worktree_branch" => prev_worktree_branch,
        "prev_handoff" => prev_step ? prev_step["handoff"] : nil
      }
    end

    def read_prev_excerpt(prev_step)
      return nil unless prev_step && prev_step["handoff"].nil?

      path = prev_step["report_file"]
      return nil unless path && File.file?(path)

      safe = @report_store.resolve_safe_path(path, allowed_roots: @report_store.allowed_roots(@job_store.all))
      return nil unless safe

      @report_store.read_safe_text(safe)
    rescue StandardError
      nil
    end

    def build_locked_manifest(chain)
      now = @clock.call.utc.iso8601
      {
        "chain_id" => chain["id"],
        "chain_name" => chain["name"],
        "chain_run_id" => nil,
        "status" => "skipped_locked",
        "stop_reason" => "locked",
        "handoff_mode" => chain["handoff_mode"],
        "stop_on_error" => chain["stop_on_error"],
        "started_at" => now,
        "finished_at" => now,
        "duration_sec" => 0.0,
        "budget_sec" => chain["max_duration_sec"].to_i,
        "budget_spent_sec" => 0.0,
        "run_dir" => nil,
        "steps" => []
      }
    end
  end
end
