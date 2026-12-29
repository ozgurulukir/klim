# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "log_sanitizer"

module AuditManager
  class Config
    ROOT_DIR = File.expand_path("../..", __dir__)
    # Headless agent jobs are multi-minute inspections; 5 minutes is a safe
    # default, while the 24h ceiling caps lock/process lifetime for stuck runs.
    DEFAULT_TIMEOUT_SEC = 300
    MIN_TIMEOUT_SEC = 1
    MAX_TIMEOUT_SEC = 86_400
    # Nightly off-peak default schedule; matches the established user workflow.
    DEFAULT_CRON_EXPR = "0 2 * * *"
    # Provider default for new jobs when AUDIT_DEFAULT_AGENT_TYPE is unset.
    DEFAULT_AGENT_TYPE = "agy"
    # Safe-by-default execution: inspect without touching the repo unless the
    # operator explicitly opts into an isolated worktree or a script.
    DEFAULT_WORKSPACE_MODE = "read_only"
    DEFAULT_SOURCE_TYPE = "prompt"
    # A chain falls back to the previous report excerpt when an agent omits the
    # handoff JSON; strict validation is opt-in per chain.
    DEFAULT_HANDOFF_MODE = "best_effort"
    # Persisted jobs stay paused until explicitly enabled; chains are active
    # unless the operator pauses them, matching existing chain behavior.
    DEFAULT_JOB_ENABLED = false
    DEFAULT_CHAIN_ENABLED = true
    DEFAULT_CHAIN_STOP_ON_ERROR = true
    # 0 means unlimited; 7 days caps a chain's total wall-clock budget.
    DEFAULT_CHAIN_MAX_DURATION_SEC = 0
    MAX_CHAIN_DURATION_SEC = 604_800
    # Cap on report context inlined into a prompt; prevents prompt blow-up.
    DEFAULT_INLINE_REPORT_MAX_BYTES = 16_384
    # Cap on the `data` object of a klim-handoff envelope; keeps manifests and
    # inlined previous-step context bounded even when an agent emits huge data.
    DEFAULT_HANDOFF_DATA_MAX_BYTES = 8192
    MIN_HANDOFF_DATA_MAX_BYTES = 1024
    MAX_HANDOFF_DATA_MAX_BYTES = 65_536
    # Slow local or reasoning CLIs (e.g. opencode) can exceed 60s when drafting
    # structured JSON; override via KLIM_DRAFT_TIMEOUT_SEC.
    DEFAULT_DRAFT_TIMEOUT_SEC = 120
    BARE_BIN_REGEX = /\A[A-Za-z0-9._+-]+\z/

    attr_reader :root_dir, :data_dir

    def initialize(root_dir: ROOT_DIR, data_dir: nil, env: ENV, dry_run: nil)
      @env = env
      @dry_run_override = dry_run
      @root_dir = File.expand_path(root_dir)
      explicit = data_dir.to_s.strip
      @data_dir =
        if explicit.empty?
          Platform.default_data_dir(env: @env)
        else
          File.expand_path(explicit)
        end
    end

    def jobs_file = File.join(data_dir, "jobs.json")
    def prompts_file = File.join(data_dir, "prompts.json")
    def chains_file = File.join(data_dir, "chains.json")
    def repos_file = File.join(data_dir, "repos.json")
    def scripts_dir = File.join(data_dir, "scripts")
    def inline_scripts_dir = File.join(scripts_dir, "inline")
    def reports_dir = File.join(data_dir, "reports")
    def chains_dir = File.join(data_dir, "chains")
    def worktrees_dir = File.join(data_dir, "worktrees")
    def worktree_meta_dir = File.join(data_dir, "worktree_meta")
    def locks_dir = File.join(data_dir, "locks")
    # Separate namespaces so a valid `chain-*` job ID can never collide with a chain lock.
    def job_locks_dir = File.join(locks_dir, "jobs")
    def chain_locks_dir = File.join(locks_dir, "chains")
    def logs_dir = File.join(data_dir, "logs")
    def history_file = File.join(data_dir, "history.jsonl")
    def update_check_file = File.join(data_dir, "update_check.json")

    def default_script_ext(windows: Platform.windows?)
      windows ? ".ps1" : ".sh"
    end

    def default_runner_script_path(windows: Platform.windows?)
      filename = windows ? "default_agent_runner.ps1" : "default_agent_runner.sh"
      File.join(root_dir, "bin", filename)
    end

    def default_agent_type
      env_type = @env["AUDIT_DEFAULT_AGENT_TYPE"].to_s.strip
      return DEFAULT_AGENT_TYPE if env_type.empty?
      return env_type if AgentRegistry.valid?(env_type)

      raise ValidationError, "Cannot use default agent type '#{LogSanitizer.sanitize_message(env_type)}' because it is unsupported. To fix, set AUDIT_DEFAULT_AGENT_TYPE to one of: #{AgentRegistry::ALLOWED_IDS.join(", ")}."
    end

    # Environment overrides are trusted input, but they are also hand-edited:
    # reject values that smuggle arguments or point outside known roots, and
    # make a non-registry override visible instead of silently changing argv[0].
    def default_agent_bin
      raw = @env["AUDIT_DEFAULT_AGENT_BIN"].to_s.strip
      raw = @env["AUDIT_DEFAULT_AGY_BIN"].to_s.strip if raw.empty?
      override = raw
      return AgentRegistry.default_bin_for(default_agent_type) if override.empty?

      validate_agent_bin_override!(override)
      unless AgentRegistry.default_bins.include?(override)
        warn("Klim: using agent binary override '#{LogSanitizer.sanitize_message(override)}' from AUDIT_DEFAULT_AGENT_BIN/AUDIT_DEFAULT_AGY_BIN.")
      end
      override
    end

    # Resolves the default binary for a chosen provider: an explicit
    # AUDIT_DEFAULT_AGENT_BIN override applies to the default provider, while
    # other providers keep their registry binary.
    def default_agent_bin_for(agent_type)
      chosen = agent_type.to_s.strip
      if chosen.empty? || chosen == default_agent_type
        default_agent_bin
      else
        AgentRegistry.default_bin_for(chosen)
      end
    end

    # Dry-run is opt-in and must only activate on the explicit "1" sentinel.
    def self.dry_run?(env: ENV)
      env["AUDIT_DRY_RUN"] == "1"
    end

    def dry_run?
      return !!@dry_run_override unless @dry_run_override.nil?

      self.class.dry_run?(env: @env)
    end

    # Opt-in safety gates: only the explicit "1" sentinel enables them.
    def self.fetch_before_run?(env: ENV)
      env["KLIM_FETCH_BEFORE_RUN"] == "1"
    end

    def fetch_before_run?
      self.class.fetch_before_run?(env: @env)
    end

    def self.require_clean_repo?(env: ENV)
      env["KLIM_REQUIRE_CLEAN_REPO"] == "1"
    end

    def require_clean_repo?
      self.class.require_clean_repo?(env: @env)
    end

    # Autocommit is on by default; only "0" disables it.
    def autocommit?
      @env["KLIM_AUTOCOMMIT"] != "0"
    end

    # Repo hooks stay off by default; only "1" opts into running them on the
    # finalize commit.
    def run_hooks?
      @env["KLIM_RUN_HOOKS"] == "1"
    end

    # Unparseable or non-positive values fall back to the documented cap so a
    # malformed env value cannot disable prompt-context bounding.
    def inline_report_max_bytes
      raw = @env["KLIM_INLINE_REPORT_MAX_BYTES"].to_s.strip
      limit = Integer(raw, 10, exception: false)
      limit&.positive? ? limit : DEFAULT_INLINE_REPORT_MAX_BYTES
    end

    # Unparseable or out-of-range values fall back to the default so a
    # malformed env value cannot disable handoff data bounding.
    def handoff_data_max_bytes
      raw = @env["KLIM_HANDOFF_DATA_MAX_BYTES"].to_s.strip
      limit = Integer(raw, 10, exception: false)
      limit&.between?(MIN_HANDOFF_DATA_MAX_BYTES, MAX_HANDOFF_DATA_MAX_BYTES) ? limit : DEFAULT_HANDOFF_DATA_MAX_BYTES
    end

    # Unparseable or out-of-range values fall back to the default so a
    # malformed env value cannot disable or unbind the drafter timeout.
    def draft_timeout_sec
      raw = @env["KLIM_DRAFT_TIMEOUT_SEC"].to_s.strip
      limit = Integer(raw, 10, exception: false)
      limit&.between?(MIN_TIMEOUT_SEC, MAX_TIMEOUT_SEC) ? limit : DEFAULT_DRAFT_TIMEOUT_SEC
    end

    def default_inline_script(windows: Platform.windows?)
      File.read(default_runner_script_path(windows: windows))
    end

    def ensure_directories!
      [data_dir, scripts_dir, inline_scripts_dir, reports_dir, chains_dir, worktrees_dir, worktree_meta_dir,
       locks_dir, job_locks_dir, chain_locks_dir, logs_dir].each do |dir|
        FileUtils.mkdir_p(dir)
        begin
          File.chmod(0o700, dir)
        rescue SystemCallError
          nil
        end
      end
    end

    def bootstrap!
      ensure_directories!
      return if File.exist?(jobs_file)

      AtomicFile.with_lock(File.join(locks_dir, "_bootstrap.lock")) do
        AtomicFile.write_text(jobs_file, "[]\n", mode: 0o600) unless File.exist?(jobs_file)
      end
    end

    private

    def validate_agent_bin_override!(value)
      if value.match?(/\s/)
        raise ValidationError, "Cannot use agent binary override '#{LogSanitizer.sanitize_message(value)}' because it contains whitespace or arguments. To fix, set a bare executable name or a single absolute path."
      end

      return if value.match?(BARE_BIN_REGEX) && !%w[. ..].include?(value)

      separated = value.include?(File::SEPARATOR) || (File::ALT_SEPARATOR && value.include?(File::ALT_SEPARATOR))
      return unless !separated || !File.absolute_path?(value) || !trusted_agent_bin_root?(value)

      raise ValidationError, "Cannot use agent binary override '#{LogSanitizer.sanitize_message(value)}' because it is not a bare executable name or an absolute path under a trusted root. To fix, use a PATH directory, the Klim data dir, or the Klim install dir."
    end

    def trusted_agent_bin_root?(path)
      roots = @env.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.expand_path(dir) }
      roots.push(data_dir, root_dir)
      separators = [File::SEPARATOR, File::ALT_SEPARATOR].compact.uniq
      candidate = File.expand_path(path)
      roots.any? do |root|
        separators.any? { |sep| candidate.start_with?(root.end_with?(sep) ? root : "#{root}#{sep}") }
      end
    end
  end
end
