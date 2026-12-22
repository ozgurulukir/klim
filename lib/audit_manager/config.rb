# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "log_sanitizer"

module AuditManager
  class Config
    ROOT_DIR = File.expand_path("../..", __dir__)
    DEFAULT_TIMEOUT_SEC = 300
    DEFAULT_CRON_EXPR = "0 2 * * *"
    BARE_BIN_REGEX = /\A[A-Za-z0-9._+-]+\z/

    attr_reader :root_dir, :data_dir

    def initialize(root_dir: ROOT_DIR, data_dir: nil)
      @root_dir = File.expand_path(root_dir)
      explicit = data_dir.to_s.strip
      @data_dir =
        if explicit.empty?
          Platform.default_data_dir
        else
          File.expand_path(explicit)
        end
    end

    def jobs_file = File.join(data_dir, "jobs.json")
    def prompts_file = File.join(data_dir, "prompts.json")
    def chains_file = File.join(data_dir, "chains.json")
    def scripts_dir = File.join(data_dir, "scripts")
    def inline_scripts_dir = File.join(scripts_dir, "inline")
    def reports_dir = File.join(data_dir, "reports")
    def chains_dir = File.join(data_dir, "chains")
    def worktrees_dir = File.join(data_dir, "worktrees")
    def worktree_meta_dir = File.join(data_dir, "worktree_meta")
    def locks_dir = File.join(data_dir, "locks")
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
      env_type = ENV["AUDIT_DEFAULT_AGENT_TYPE"].to_s.strip
      AgentRegistry.valid?(env_type) ? env_type : "agy"
    end

    # Environment overrides are trusted input, but they are also hand-edited:
    # reject values that smuggle arguments or point outside known roots, and
    # make a non-registry override visible instead of silently changing argv[0].
    def default_agent_bin
      raw = ENV["AUDIT_DEFAULT_AGENT_BIN"] || ENV["AUDIT_DEFAULT_AGY_BIN"]
      override = raw.to_s.strip
      return AgentRegistry.default_bin_for(default_agent_type) if override.empty?

      validate_agent_bin_override!(override)
      unless AgentRegistry.default_bins.include?(override)
        warn("Klim: using agent binary override '#{LogSanitizer.sanitize_message(override)}' from AUDIT_DEFAULT_AGENT_BIN/AUDIT_DEFAULT_AGY_BIN.")
      end
      override
    end

    def default_inline_script(windows: Platform.windows?)
      File.read(default_runner_script_path(windows: windows))
    end

    def ensure_directories!
      [data_dir, scripts_dir, inline_scripts_dir, reports_dir, chains_dir, worktrees_dir, worktree_meta_dir, locks_dir, logs_dir].each do |dir|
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
      roots = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.expand_path(dir) }
      roots.push(data_dir, root_dir)
      separators = [File::SEPARATOR, File::ALT_SEPARATOR].compact.uniq
      candidate = File.expand_path(path)
      roots.any? do |root|
        separators.any? { |sep| candidate.start_with?(root.end_with?(sep) ? root : "#{root}#{sep}") }
      end
    end
  end
end
