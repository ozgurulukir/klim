# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  class Config
    ROOT_DIR = File.expand_path("../..", __dir__)
    DEFAULT_TIMEOUT_SEC = 300
    DEFAULT_CRON_EXPR = "0 2 * * *"

    attr_reader :root_dir, :data_dir

    def initialize(root_dir: ROOT_DIR, data_dir: nil)
      @root_dir = File.expand_path(root_dir)
      explicit = data_dir.to_s.strip
      @data_dir =
        if !explicit.empty?
          File.expand_path(explicit)
        else
          Platform.default_data_dir
        end
    end

    def jobs_file = File.join(data_dir, "jobs.json")
    def prompts_file = File.join(data_dir, "prompts.json")
    def chains_file = File.join(data_dir, "chains.json")
    def scripts_dir = File.join(data_dir, "scripts")
    def reports_dir = File.join(data_dir, "reports")
    def chains_dir = File.join(data_dir, "chains")
    def worktrees_dir = File.join(data_dir, "worktrees")
    def locks_dir = File.join(data_dir, "locks")
    def logs_dir = File.join(data_dir, "logs")
    def history_file = File.join(data_dir, "history.jsonl")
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

    def default_agent_bin
      env_bin = ENV["AUDIT_DEFAULT_AGENT_BIN"] || ENV["AUDIT_DEFAULT_AGY_BIN"]
      env_bin && !env_bin.strip.empty? ? env_bin.strip : AgentRegistry.default_bin_for(default_agent_type)
    end

    alias default_agy_bin default_agent_bin

    def default_audit_prompt
      I18n.t("defaults.audit_prompt")
    end

    def default_inline_script(windows: Platform.windows?)
      File.read(default_runner_script_path(windows: windows))
    end

    def ensure_directories!
      [data_dir, scripts_dir, reports_dir, chains_dir, worktrees_dir, locks_dir, logs_dir].each do |dir|
        FileUtils.mkdir_p(dir)
      end
    end

    def bootstrap!
      ensure_directories!
      return if File.exist?(jobs_file)

      default_job_id = "sample-local-audit"
      sample_jobs = [
        {
          "id" => default_job_id,
          "name" => I18n.t("defaults.sample_job_name"),
          "enabled" => true,
          "repo_dir" => Dir.pwd,
          "agent_type" => default_agent_type,
          "agent_bin" => default_agent_bin,
          "agent_model" => "",
          "agent_args" => "",
          "agy_bin" => default_agent_bin,
          "audit_prompt" => default_audit_prompt,
          "source_type" => "prompt",
          "script_path" => nil,
          "timeout_sec" => DEFAULT_TIMEOUT_SEC,
          "report_dir" => reports_dir,
          "cron_expr" => DEFAULT_CRON_EXPR
        }
      ]

      File.write(jobs_file, JSON.pretty_generate(sample_jobs) + "\n")
    end
  end
end
