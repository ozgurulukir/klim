# frozen_string_literal: true

require "json"
require "fileutils"
require "pathname"

module AuditManager
  class JobStore
    JOB_ID_REGEX = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/
    ALLOWED_SOURCE_TYPES = %w[prompt inline file].freeze
    ALLOWED_WORKSPACE_MODES = %w[read_only worktree_write worktree_autonomous].freeze

    def initialize(config)
      @config = config
      @config.bootstrap!
    end

    def all
      return [] unless File.exist?(@config.jobs_file)

      JSON.parse(File.read(@config.jobs_file)).map { |job| hydrate_defaults(job) }
    rescue JSON::ParserError
      []
    end

    def find(job_id)
      all.find { |j| j["id"] == job_id }
    end

    def enabled_jobs
      all.select { |j| j["enabled"] == true }
    end

    def script_path_for(job_id)
      validate_job_id!(job_id)
      File.join(@config.scripts_dir, "#{job_id}#{@config.default_script_ext}")
    end

    def read_inline_script(job_id)
      path = script_path_for(job_id)
      return @config.default_inline_script unless File.exist?(path)

      File.read(path)
    end

    def save(attrs, inline_script: nil, creating: false)
      job = normalize_and_validate(attrs, inline_script: inline_script)

      with_lock do
        jobs = all
        idx = jobs.index { |j| j["id"] == job["id"] }
        if creating && idx
          raise ValidationError, "Cannot create job '#{job["id"]}' because it already exists. To fix, choose a unique job ID."
        end

        if job["source_type"] == "inline"
          write_inline_script!(job["id"], inline_script.to_s)
          job["script_path"] = script_path_for(job["id"])
        end

        if idx
          jobs[idx] = job
        else
          jobs << job
        end

        write_jobs!(jobs)
      end

      job
    end

    def delete(job_id)
      validate_job_id!(job_id)

      with_lock do
        jobs = all
        target = jobs.find { |j| j["id"] == job_id }
        return false unless target

        jobs.reject! { |j| j["id"] == job_id }
        write_jobs!(jobs)
        if target["source_type"] == "inline"
          inline_path = script_path_for(job_id)
          FileUtils.rm_f(inline_path) if File.exist?(inline_path)
        end
        true
      end
    end

    def toggle_enabled!(job_id)
      validate_job_id!(job_id)

      with_lock do
        jobs = all
        job = jobs.find { |j| j["id"] == job_id }
        return nil unless job

        job["enabled"] = !job["enabled"]
        write_jobs!(jobs)
        job
      end
    end

    private

    def normalize_and_validate(attrs, inline_script:)
      id = attrs["id"].to_s.strip
      validate_job_id!(id)

      name = require_present!(attrs["name"], "Cannot save job because name is empty. To fix, enter a job name.")
      repo_dir = require_present!(attrs["repo_dir"], "Cannot save job because repo_dir is empty. To fix, specify a local directory path.")
      source_type = validate_source_type!(attrs["source_type"])
      agent_type, agent_bin = resolve_agent_fields(attrs)
      timeout_sec = validate_timeout!(attrs["timeout_sec"])
      script_path = resolve_script_path(source_type, id: id, attrs: attrs, inline_script: inline_script)
      workspace_mode = validate_workspace_mode!(attrs["workspace_mode"])

      audit_prompt = attrs["audit_prompt"].to_s
      if source_type == "prompt" && audit_prompt.strip.empty?
        raise ValidationError, "Cannot save job because audit_prompt is empty. To fix, enter a prompt or pass --prompt / --prompt-id."
      end

      report_dir = validate_report_dir!(attrs["report_dir"])

      cron_expr = attrs["cron_expr"].to_s.strip
      cron_expr = Config::DEFAULT_CRON_EXPR if cron_expr.empty?

      {
        "id" => id,
        "name" => name,
        "enabled" => parse_bool(attrs["enabled"]),
        "repo_dir" => File.expand_path(repo_dir),
        "workspace_mode" => workspace_mode,
        "agent_type" => agent_type,
        "agent_bin" => agent_bin,
        "agent_model" => attrs["agent_model"].to_s.strip,
        "agent_args" => attrs["agent_args"].to_s.strip,
        "audit_prompt" => audit_prompt,
        "source_type" => source_type,
        "script_path" => script_path,
        "timeout_sec" => timeout_sec,
        "report_dir" => report_dir,
        "cron_expr" => cron_expr
      }
    end

    def require_present!(raw, message)
      val = raw.to_s.strip
      raise ValidationError, message if val.empty?

      val
    end

    def validate_report_dir!(raw)
      report_dir = raw.to_s.strip
      report_dir = @config.reports_dir if report_dir.empty?
      expanded = File.expand_path(report_dir)

      if Pathname.new(expanded).root?
        raise ValidationError, "Cannot save job because report_dir cannot be the filesystem root ('#{expanded}'). To fix, choose a dedicated directory."
      end

      if File.exist?(expanded) && !File.directory?(expanded)
        raise ValidationError, "Cannot save job because report_dir '#{expanded}' is a file, not a directory. To fix, choose a directory path."
      end

      expanded
    end

    def validate_source_type!(raw)
      source_type = raw.to_s.strip
      source_type = "prompt" if source_type.empty?
      return source_type if ALLOWED_SOURCE_TYPES.include?(source_type)

      raise ValidationError, "Cannot save job because source_type '#{source_type}' is invalid. To fix, choose 'prompt', 'inline', or 'file'."
    end

    def resolve_agent_fields(attrs)
      agent_type = attrs["agent_type"].to_s.strip
      agent_type = @config.default_agent_type if agent_type.empty?
      unless AgentRegistry.valid?(agent_type)
        raise ValidationError, "Cannot save job because agent_type '#{agent_type}' is invalid. To fix, choose one of: #{AgentRegistry::ALLOWED_IDS.join(", ")}."
      end

      agent_bin = attrs["agent_bin"].to_s.strip
      agent_bin = attrs["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = AgentRegistry.default_bin_for(agent_type) if agent_bin.empty?
      if agent_bin.empty?
        raise ValidationError, "Cannot save custom agent job because agent_bin is empty. To fix, enter a CLI executable name or path."
      end

      [agent_type, agent_bin]
    end

    def validate_timeout!(raw)
      timeout_sec = Integer(raw.to_s.strip, exception: false)
      return timeout_sec if timeout_sec && timeout_sec.positive? && timeout_sec <= 86_400

      raise ValidationError, "Cannot save job because timeout_sec must be between 1 and 86400. To fix, enter a valid number of seconds."
    end

    def validate_workspace_mode!(raw)
      workspace_mode = raw.to_s.strip
      workspace_mode = "read_only" if workspace_mode.empty?
      return workspace_mode if ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      raise ValidationError, "Cannot save job because workspace_mode '#{workspace_mode}' is invalid. To fix, choose one of: #{ALLOWED_WORKSPACE_MODES.join(', ')}."
    end

    def resolve_script_path(source_type, id:, attrs:, inline_script:)
      case source_type
      when "prompt"
        nil
      when "inline"
        if inline_script.to_s.strip.empty?
          raise ValidationError, "Cannot save inline job because script content is empty. To fix, provide a bash script."
        end
        script_path_for(id)
      else
        raw_path = attrs["script_path"].to_s.strip
        if raw_path.empty?
          raise ValidationError, "Cannot save file job because script_path is empty. To fix, provide an existing script path."
        end
        File.expand_path(raw_path)
      end
    end

    def hydrate_defaults(job)
      return job unless job.is_a?(Hash)

      agent_type = job["agent_type"].to_s.strip
      agent_type = "agy" unless AgentRegistry.valid?(agent_type)
      agent_bin = job["agent_bin"].to_s.strip
      agent_bin = job["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = AgentRegistry.default_bin_for(agent_type) if agent_bin.empty?

      workspace_mode = job["workspace_mode"].to_s.strip
      workspace_mode = "read_only" unless ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      job.reject { |k, _| k == "agy_bin" }.merge(
        "workspace_mode" => workspace_mode,
        "agent_type" => agent_type,
        "agent_bin" => agent_bin,
        "agent_model" => job["agent_model"].to_s,
        "agent_args" => job["agent_args"].to_s
      )
    end

    def validate_job_id!(job_id)
      return if job_id.is_a?(String) && job_id.match?(JOB_ID_REGEX)

      raise ValidationError, "Cannot use job ID '#{job_id}' because it contains invalid characters. To fix, use only letters, digits, '-' or '_'."
    end

    def parse_bool(val)
      return val if val == true || val == false

      %w[true 1 on yes].include?(val.to_s.strip.downcase)
    end

    def write_inline_script!(job_id, content)
      @config.ensure_directories!
      path = script_path_for(job_id)
      normalized = content.gsub("\r\n", "\n")
      normalized += "\n" unless normalized.end_with?("\n")
      AtomicFile.write_text(path, normalized, mode: 0o755)
    end

    def write_jobs!(jobs)
      @config.ensure_directories!
      AtomicFile.write_json(@config.jobs_file, jobs)
    end

    def with_lock(&block)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "_jobs_store.lock"), &block)
    end
  end
end
