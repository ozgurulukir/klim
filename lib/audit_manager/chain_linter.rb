# frozen_string_literal: true

require_relative "git_inspector"
require_relative "log_sanitizer"
require_relative "worktree_manager"

module AuditManager
  # Read-only static checks for chain definitions and candidate chains.
  # ChainStore#lint validates structure first and delegates findings here so
  # lint logic stays separate from persistence.
  class ChainLinter
    WRITE_COMMAND = /\bgit\s+(?:commit|push)\b|\bgh\s+pr\s+(?:create|merge)\b/i
    NEGATED_WRITE = /\b(?:do\s+not|don't|never|avoid|without)\b/i
    PR_MERGE_COMMAND = /\bgh\s+pr\s+merge\b/i
    HANDOFF_REFERENCE = /KLIM_CHAIN_PROMPT_SUFFIX|klim-handoff/
    WRITER_MODES = %w[worktree_write worktree_autonomous].freeze
    SCRIPT_SOURCES = %w[inline file].freeze
    CRON_FIELDS = [
      { min: 0, max: 59, modulus: 60 },
      { min: 0, max: 23, modulus: 24 },
      { min: 1, max: 31, modulus: 31 },
      { min: 1, max: 12, modulus: 12 },
      { min: 0, max: 7, modulus: 7 }
    ].freeze
    DAILY_MIN_INTERVAL_SEC = 86_400

    def initialize(config, job_store = JobStore.new(config))
      @config = config
      @job_store = job_store
    end

    def lint(chain, check_refs: false)
      findings = []
      jobs_by_id = @job_store.all.to_h { |job| [job["id"], job] }
      steps = Array(chain["steps"])
      texts = steps.to_h do |job_id|
        job = jobs_by_id[job_id]
        [job_id, job ? @job_store.script_content(job) : nil]
      end

      steps.each_with_index do |job_id, index|
        step_index = index + 1
        job = jobs_by_id[job_id]
        next unless job

        text = texts[job_id]
        if text.nil? && SCRIPT_SOURCES.include?(job["source_type"].to_s)
          findings << finding(
            "error", "script_unreadable",
            "Step #{step_index} (#{job_id}) script could not be read.",
            "To fix, check the script path and permissions before saving or running this chain.",
            job_id: job_id, step_index: step_index
          )
        end

        if job["workspace_mode"].to_s == "read_only" && write_command?(text, prompt_job: job["source_type"].to_s == "prompt")
          findings << finding(
            "error", "readonly_step_writes",
            "Step #{step_index} (#{job_id}) is read_only but its prompt/script instructs a write (git commit/push or gh pr create/merge).",
            "To fix, switch the job to worktree_write or worktree_autonomous, or remove the write instruction.",
            job_id: job_id, step_index: step_index
          )
        end

        if chain["handoff_mode"] == "strict" && SCRIPT_SOURCES.include?(job["source_type"].to_s) &&
           !text.to_s.match?(HANDOFF_REFERENCE)
          findings << finding(
            "error", "strict_script_without_handoff",
            "Step #{step_index} (#{job_id}) is an inline/file script in strict handoff mode without a handoff reference.",
            "To fix, reference KLIM_CHAIN_PROMPT_SUFFIX or include the klim-handoff JSON contract in the script, or use handoff_mode best_effort.",
            job_id: job_id, step_index: step_index
          )
        end

        next unless check_refs && !job["base_ref"].to_s.strip.empty? && !base_ref_exists?(job)

        findings << finding(
          "error", "base_ref_missing",
          "Step #{step_index} (#{job_id}) base_ref '#{job["base_ref"]}' does not resolve to a commit in #{job["repo_dir"]}.",
          "To fix, fetch the ref with --fetch / git fetch or correct base_ref.",
          job_id: job_id, step_index: step_index
        )
      end

      findings.concat(aggregate_findings(chain, steps, jobs_by_id, texts))
      findings
    end

    private

    def aggregate_findings(chain, steps, jobs_by_id, texts)
      findings = []
      last_id = steps.last
      last_job = jobs_by_id[last_id]
      if last_job && texts[last_id].to_s.match?(PR_MERGE_COMMAND) &&
         steps[0...-1].none? { |id| writer_step?(jobs_by_id[id], texts[id]) }
        findings << finding(
          "error", "merge_without_writer",
          "The last step (#{last_id}) merges a PR, but no earlier step can push or create a branch/PR.",
          "To fix, add an earlier worktree_write/worktree_autonomous or non-read-only script step, or remove the merge step."
        )
      end

      cron_expr = chain["cron_expr"].to_s.strip
      unless cron_expr.empty?
        if steps.all? { |id| jobs_by_id[id] && jobs_by_id[id]["enabled"] == false }
          findings << finding(
            "warning", "cron_all_jobs_disabled",
            "Chain '#{chain["id"]}' has cron_expr '#{cron_expr}' but every step job is disabled.",
            "To fix, enable at least one step job or remove cron_expr."
          )
        end

        if chain["enabled"] == true
          findings << finding(
            "warning", "cron_overlap",
            "Enabled chain '#{chain["id"]}' has cron_expr '#{cron_expr}'; a scheduled run can overlap while the chain lock is held.",
            "To fix, stagger cron schedules or use an external ordering runner for scheduled chains; " \
            "--exclusive only affects opt-in manual runs (LOCK_EX vs LOCK_SH on <data_dir>/locks/chains.lock), " \
            "and scheduled commands do not pass it."
          )
        end

        interval_sec = cron_min_interval_sec(cron_expr)
        timeout_sum = steps.sum { |id| jobs_by_id[id].to_h["timeout_sec"].to_i }
        if interval_sec && timeout_sum > interval_sec
          findings << finding(
            "warning", "timeout_sum_exceeds_cron",
            "Step timeout sum (#{timeout_sum}s) exceeds the minimum cron interval (#{interval_sec}s) for '#{cron_expr}'.",
            "To fix, shorten step timeouts or widen the cron schedule."
          )
        end
      end

      seen_writers = {}
      steps.each_with_index do |job_id, index|
        job = jobs_by_id[job_id]
        next unless job && WRITER_MODES.include?(job["workspace_mode"].to_s)
        next if job["repo_dir"].to_s.strip.empty?

        repo_key = WorktreeManager.canonical_candidate(job["repo_dir"].to_s)
        previous = seen_writers[repo_key]
        if previous
          findings << finding(
            "warning", "duplicate_repo_writer",
            "Steps #{previous[:step_index]} (#{previous[:job_id]}) and #{index + 1} (#{job_id}) both write in worktree mode on #{job["repo_dir"]}.",
            "To fix, verify worktree inheritance assumptions or use distinct repos for parallel writers.",
            job_id: job_id, step_index: index + 1
          )
        else
          seen_writers[repo_key] = { step_index: index + 1, job_id: job_id }
        end
      end

      findings
    end

    def writer_step?(job, text)
      return false unless job
      return true if WRITER_MODES.include?(job["workspace_mode"].to_s)
      return false unless SCRIPT_SOURCES.include?(job["source_type"].to_s)
      return false if job["workspace_mode"].to_s == "read_only"

      !text.to_s.strip.empty?
    end

    def base_ref_exists?(job)
      repo_dir = job["repo_dir"].to_s
      ref = job["base_ref"].to_s.strip
      return false if repo_dir.strip.empty? || ref.empty?

      out, _err, status = GitInspector.capture_inert_git(
        "rev-parse", "--verify", "--quiet", "#{ref}^{commit}", chdir: repo_dir
      )
      status.success? && !out.to_s.strip.empty?
    rescue SystemCallError, ArgumentError
      false
    end

    # Conservative minimum seconds between two fires of a 5-field cron expr:
    # use the smallest gap in the finest field that varies, else one day.
    def cron_min_interval_sec(expr)
      fields = expr.to_s.strip.split(/\s+/)
      return nil unless fields.size == 5

      minutes = expand_cron_field(fields[0], CRON_FIELDS[0])
      return min_circular_gap(minutes, 60) * 60 if minutes.size > 1

      hours = expand_cron_field(fields[1], CRON_FIELDS[1])
      return min_circular_gap(hours, 24) * 3600 if hours.size > 1

      DAILY_MIN_INTERVAL_SEC
    end

    def expand_cron_field(field, limits)
      values = []
      field.split(",", -1).each do |segment|
        main, step_text = segment.split("/", 2)
        step = step_text ? step_text.to_i : 1
        start, finish =
          if main == "*"
            [limits[:min], limits[:max]]
          elsif main.include?("-")
            first, last = main.split("-", 2).map(&:to_i)
            [first, last]
          else
            [main.to_i, step_text ? limits[:max] : main.to_i]
          end
        values.concat((start..finish).step(step).to_a)
      end
      values.uniq.sort
    end

    def min_circular_gap(values, modulus)
      gaps = values.each_cons(2).map { |a, b| b - a }
      gaps << (values.first + modulus - values.last)
      gaps.min || modulus
    end

    # Prompt text often states what NOT to do ("Do NOT run git push"); only
    # script bodies are treated as unconditional write instructions.
    def write_command?(text, prompt_job:)
      return text.to_s.match?(WRITE_COMMAND) unless prompt_job

      text.to_s.each_line.any? { |line| line.match?(WRITE_COMMAND) && !line.match?(NEGATED_WRITE) }
    end

    def finding(severity, code, message, hint, job_id: nil, step_index: nil)
      result = {
        "severity" => severity,
        "code" => code,
        "message" => LogSanitizer.sanitize_message(message),
        "hint" => LogSanitizer.sanitize_message(hint)
      }
      result["job_id"] = job_id if job_id
      result["step_index"] = step_index if step_index
      result
    end
  end
end
