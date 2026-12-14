# frozen_string_literal: true

require "json"
require "open3"
require "shellwords"
require "tmpdir"

module AuditManager
  # Reusable read-only seam for invoking a local headless coding agent on the fly
  # to draft structured JSON payloads (chains, jobs, prompts, etc.) without touching any repo files.
  class AgentDrafter
    DEFAULT_TIMEOUT_SEC = 60
    FORBIDDEN_ARG_FLAGS = %w[--dir -C --cwd --workdir --add-dir --project-dir].freeze

    def initialize(config: Config.new)
      @config = config
    end

    def resolve_agent(agent_type)
      chosen = agent_type.to_s.strip
      chosen = @config.default_agent_type if chosen.empty?
      unless AgentRegistry.valid?(chosen)
        raise ValidationError, "Cannot draft because agent_type '#{chosen}' is unsupported."
      end

      chosen
    end

    # Execute a read-only prompt in Dir.tmpdir and parse a fenced (or raw) JSON object from stdout.
    # Returns { ok: true, agent_type:, parsed:, stdout: } or { ok: false, error:, raw_excerpt: }.
    def request_json(prompt:, agent_type:, fence_tag: nil, agent_args: "", timeout_sec: DEFAULT_TIMEOUT_SEC)
      chosen = resolve_agent(agent_type)
      validate_agent_args!(agent_args)
      default_bin = AgentRegistry.default_bin_for(chosen)
      resolved = AgentRegistry.resolve_binary(default_bin)
      unless resolved
        raise ValidationError, "Cannot draft because agent binary '#{default_bin}' (#{chosen}) was not found in PATH."
      end

      cmd = AgentRegistry.build_command(
        agent_type: chosen,
        agent_bin: resolved,
        agent_model: "",
        agent_args: agent_args.to_s.strip,
        prompt: prompt
      )

      stdout, stderr, exit_code, timed_out = execute_readonly(cmd, timeout_sec.to_i)
      if timed_out
        return { ok: false, error: "Agent '#{chosen}' timed out after #{timeout_sec}s while drafting." }
      end
      if exit_code != 0 && stdout.strip.empty?
        return { ok: false, error: "Agent '#{chosen}' exited with code #{exit_code}: #{stderr.strip}" }
      end

      parsed = extract_json(stdout, fence_tag: fence_tag)
      unless parsed.is_a?(Hash)
        return {
          ok: false,
          error: "Could not parse structured JSON draft from '#{chosen}' output.",
          raw_excerpt: stdout.strip[0, 400]
        }
      end

      { ok: true, agent_type: chosen, parsed: parsed, stdout: stdout }
    end

    def extract_json(text, fence_tag: nil)
      content = text.to_s
      regex =
        if fence_tag && !fence_tag.to_s.empty?
          /```[ \t]*json(?:[ \t]+#{Regexp.escape(fence_tag.to_s)})?[^\n]*\r?\n(.*?)```/im
        else
          /```[ \t]*json[^\n]*\r?\n(.*?)```/im
        end

      matches = content.scan(regex)
      candidate =
        if !matches.empty?
          matches.last.first.to_s.strip
        else
          stripped = content.strip
          start_idx = stripped.index("{")
          end_idx = stripped.rindex("}")
          start_idx && end_idx && end_idx > start_idx ? stripped[start_idx..end_idx] : nil
        end
      return nil unless candidate

      JSON.parse(candidate)
    rescue JSON::ParserError
      nil
    end

    def slugify(str)
      str.to_s.downcase.gsub(/[^a-z0-9_-]+/, "-").gsub(/\A[^a-z0-9]+|[-_]+\z/, "")[0, 64].to_s
    end

    private

    def validate_agent_args!(raw_args)
      tokens = raw_args.to_s.strip.empty? ? [] : Shellwords.split(raw_args.to_s)
      tokens.each do |tok|
        flag = tok.split("=", 2).first
        if FORBIDDEN_ARG_FLAGS.include?(flag)
          raise ValidationError, "Cannot use directory override flag '#{flag}' in AI draft agent_args."
        end
      end
    rescue ArgumentError => e
      raise ValidationError, "Invalid agent_args syntax: #{e.message}"
    end

    def execute_readonly(cmd, timeout_sec)
      stdout_str = +""
      stderr_str = +""
      timed_out = false
      exit_code = nil

      Dir.mktmpdir("klim-draft-") do |empty_dir|
        File.chmod(0o700, empty_dir) unless Platform.windows?
        spawn_opts = { chdir: empty_dir }
        if Platform.windows?
          spawn_opts[:new_pgroup] = true
        else
          spawn_opts[:pgroup] = true
        end

        Open3.popen3(*cmd, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
          stdin.close
          out_reader = Thread.new { stdout.read }
          err_reader = Thread.new { stderr.read }

          if wait_thr.join(timeout_sec).nil?
            timed_out = true
            terminate_group(wait_thr.pid)
            wait_thr.join(2)
          end

          stdout_str = out_reader.value.to_s
          stderr_str = err_reader.value.to_s
          exit_code = timed_out ? nil : wait_thr.value.exitstatus
        end
      end

      [stdout_str, stderr_str, exit_code, timed_out]
    end

    def terminate_group(pid)
      if Platform.windows?
        Open3.capture3("taskkill", "/T", "/F", "/PID", pid.to_s)
      else
        Process.kill("TERM", -pid)
        sleep 0.3
        Process.kill("KILL", -pid)
      end
    rescue StandardError
      nil
    end
  end
end
