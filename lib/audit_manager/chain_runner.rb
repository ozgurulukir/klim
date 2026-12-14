# frozen_string_literal: true

require "json"
require "fileutils"
require "securerandom"
require "time"

module AuditManager
  # Executes a linear chain of existing jobs with deterministic structured handoff storage.
  class ChainRunner
    def initialize(config: Config.new)
      @config = config
      @config.bootstrap!
      @chain_store = ChainStore.new(@config)
      @job_store = JobStore.new(@config)
      @runner = Runner.new(config: @config)
    end

    def run_chain(chain_id)
      chain = @chain_store.find(chain_id)
      unless chain
        raise ValidationError, "Cannot run chain '#{chain_id}' because it was not found in #{@config.chains_file}."
      end

      @config.ensure_directories!
      lock_path = File.join(@config.locks_dir, "chain-#{chain["id"]}.lock")
      lock_file = File.open(lock_path, File::RDWR | File::CREAT, 0o644)

      unless lock_file.flock(File::LOCK_EX | File::LOCK_NB)
        lock_file.close
        return build_locked_manifest(chain)
      end

      begin
        execute_locked_chain(chain)
      ensure
        lock_file.flock(File::LOCK_UN)
        lock_file.close
      end
    end

    private

    def execute_locked_chain(chain)
      started_mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      started_at = Time.now.utc.iso8601
      chain_run_id = "#{Time.now.strftime("%Y%m%d-%H%M%S")}-#{SecureRandom.hex(3)}"

      run_dir = File.join(@chain_store.runs_dir(chain["id"]), chain_run_id)
      FileUtils.mkdir_p(run_dir)

      steps = chain["steps"]
      total_steps = steps.size
      step_records = []
      prev_step = nil
      latest_worktree_by_repo = {}
      overall_status = "ok"
      stop_reason = nil
      stopped = false

      steps.each_with_index do |job_id, idx|
        step_index = idx + 1
        unless job_id.to_s.match?(JobStore::JOB_ID_REGEX)
          raise ValidationError, "Cannot execute chain step because job_id '#{job_id}' is invalid."
        end
        step_slug = format("step-%02d-%s", step_index, job_id)
        step_dir = File.expand_path(File.join(run_dir, step_slug))
        unless step_dir.start_with?("#{File.expand_path(run_dir)}#{File::SEPARATOR}")
          raise ValidationError, "Cannot create chain step directory outside '#{run_dir}'."
        end

        if stopped
          step_records << {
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
          next
        end

        FileUtils.mkdir_p(step_dir)
        input_path = File.join(step_dir, "input.json")
        handoff_path = File.join(step_dir, "handoff.json")

        step_job = @job_store.find(job_id)
        step_repo_key = step_job && !step_job["repo_dir"].to_s.strip.empty? ? File.expand_path(step_job["repo_dir"]) : nil
        inherited_worktree_branch = step_repo_key ? latest_worktree_by_repo[step_repo_key] : nil
        effective_prev_branch = inherited_worktree_branch || (prev_step ? prev_step["worktree_branch"] : nil)
        effective_prev_repo = inherited_worktree_branch ? step_job["repo_dir"] : (prev_step ? prev_step["repo_dir"] : nil)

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

        prev_excerpt = read_prev_excerpt(prev_step)
        prompt_suffix = [
          ChainHandoff.build_previous_context(input_payload, prev_report_excerpt: prev_excerpt),
          ChainHandoff.build_output_instructions(step_index: step_index, total_steps: total_steps)
        ].reject(&:empty?).join("\n")

        chain_context = {
          chain_id: chain["id"],
          chain_run_id: chain_run_id,
          step_index: step_index,
          total_steps: total_steps,
          input_file: input_path,
          prev_job_id: prev_step ? prev_step["job_id"] : nil,
          prev_status: prev_step ? prev_step["status"] : nil,
          prev_report_file: prev_step ? prev_step["report_file"] : nil,
          prev_handoff_file: prev_step ? prev_step["handoff_file"] : nil,
          prev_worktree_branch: effective_prev_branch,
          prev_repo_dir: effective_prev_repo,
          prompt_suffix: prompt_suffix
        }

        begin
          run_record = @runner.run_job(job_id, chain_context: chain_context)
          report_body = run_record["report_file"] && File.file?(run_record["report_file"]) ? File.read(run_record["report_file"]) : ""
          extracted = ChainHandoff.extract(report_body)
        rescue ValidationError => e
          run_record = {
            "run_id" => nil,
            "status" => "error",
            "duration_sec" => 0.0,
            "exit_code" => nil,
            "report_file" => nil,
            "repo_dir" => step_job ? step_job["repo_dir"] : nil,
            "worktree_branch" => nil
          }
          extracted = { found: false, valid: false, error: e.message, data: nil }
        end

        handoff_envelope = {
          "chain_id" => chain["id"],
          "chain_run_id" => chain_run_id,
          "step_index" => step_index,
          "job_id" => job_id,
          "status" => run_record["status"],
          "report_file" => run_record["report_file"],
          "found" => extracted[:found],
          "valid" => extracted[:valid],
          "error" => extracted[:error],
          "data" => extracted[:data]
        }
        AtomicFile.write_json(handoff_path, handoff_envelope)

        if run_record["worktree_branch"] && !run_record["repo_dir"].to_s.strip.empty?
          latest_worktree_by_repo[File.expand_path(run_record["repo_dir"])] = run_record["worktree_branch"]
        end

        step_status = run_record["status"]
        if step_status == "ok" && chain["handoff_mode"] == "strict" && !extracted[:valid]
          step_status = "invalid_output"
        end

        step_entry = {
          "step_index" => step_index,
          "job_id" => job_id,
          "run_id" => run_record["run_id"],
          "status" => step_status,
          "duration_sec" => run_record["duration_sec"],
          "exit_code" => run_record["exit_code"],
          "report_file" => run_record["report_file"],
          "repo_dir" => run_record["repo_dir"],
          "worktree_branch" => run_record["worktree_branch"],
          "input_file" => input_path,
          "handoff_file" => handoff_path,
          "handoff_valid" => extracted[:valid],
          "handoff_error" => extracted[:error],
          "handoff" => extracted[:data]
        }
        step_records << step_entry
        prev_step = step_entry

        if step_status == "invalid_output"
          overall_status = "error"
          stop_reason = "invalid_handoff"
          stopped = true
        elsif %w[error timeout skipped_locked].include?(step_status)
          overall_status = step_status == "timeout" ? "timeout" : "error"
          if chain["stop_on_error"]
            stop_reason = "step_failed"
            stopped = true
          end
        elsif extracted[:valid] && extracted[:data]["continue"] == false && step_index < total_steps
          stop_reason = "stopped_by_handoff"
          stopped = true
        end
      end

      duration_sec = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_mono).round(2)
      manifest = {
        "chain_id" => chain["id"],
        "chain_name" => chain["name"],
        "chain_run_id" => chain_run_id,
        "status" => overall_status,
        "stop_reason" => stop_reason,
        "handoff_mode" => chain["handoff_mode"],
        "stop_on_error" => chain["stop_on_error"],
        "started_at" => started_at,
        "finished_at" => Time.now.utc.iso8601,
        "duration_sec" => duration_sec,
        "run_dir" => run_dir,
        "steps" => step_records
      }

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
        "prev_worktree_branch" => prev_worktree_branch || (prev_step ? prev_step["worktree_branch"] : nil),
        "prev_handoff" => prev_step ? prev_step["handoff"] : nil
      }
    end

    def read_prev_excerpt(prev_step)
      return nil unless prev_step && prev_step["handoff"].nil?
      path = prev_step["report_file"]
      return nil unless path && File.file?(path)

      File.read(path)
    rescue StandardError
      nil
    end

    def build_locked_manifest(chain)
      now = Time.now.utc.iso8601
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
        "run_dir" => nil,
        "steps" => []
      }
    end
  end
end
