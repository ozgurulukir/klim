# frozen_string_literal: true

require "json"
require "shellwords"
require "tmpdir"

module AuditManager
  # Reusable read-only seam for invoking a local headless coding agent on the fly
  # to draft structured JSON payloads (chains, jobs, prompts, etc.) without touching any repo files.
  class AgentDrafter
    DEFAULT_TIMEOUT_SEC = 60
    FORBIDDEN_ARG_FLAGS = %w[--dir -C --cwd --workdir --add-dir --project-dir].freeze
    # Draft-generated args must never reconfigure the agent's sandbox or
    # approval mode: a draft can flow straight into a saved job and run.
    DANGEROUS_ARG_FLAGS = %w[
      --dangerously-bypass-approvals-and-sandbox
      --dangerously-skip-permissions
      --permission-mode --approval-mode --mode
      --sandbox -s --yolo -y
    ].freeze

    def initialize(config: Config.new)
      @config = config
    end

    # Shared gate for AI-produced agent_args: drafts and API-ingested jobs
    # must not carry directory overrides or sandbox/approval bypass flags.
    def self.validate_draft_agent_args!(raw_args)
      tokens = raw_args.to_s.strip.empty? ? [] : Shellwords.split(raw_args.to_s)
      tokens.each do |tok|
        flag = tok.split("=", 2).first
        # Attached short forms hide a single-letter flag behind a value with no
        # separating space (e.g. -sdanger-full-access, -C/etc).
        short_flag = flag.match?(/\A-[A-Za-z]/) && !flag.start_with?("--") ? flag[0, 2] : nil
        effective_flags = [flag, short_flag].compact
        if effective_flags.any? { |f| FORBIDDEN_ARG_FLAGS.include?(f) }
          raise ValidationError, "Cannot use directory override flag '#{flag}' in AI draft agent_args."
        end
        if flag.start_with?("--dangerously-") || effective_flags.any? { |f| DANGEROUS_ARG_FLAGS.include?(f) }
          raise ValidationError, "Cannot use sandbox/approval override flag '#{flag}' in AI draft agent_args."
        end
      end
    rescue ArgumentError => e
      raise ValidationError, "Invalid agent_args syntax: #{e.message}"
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

      stdout, stderr, exit_code, timed_out = execute_readonly(
        agent_type: chosen,
        agent_bin: resolved,
        agent_args: agent_args.to_s.strip,
        prompt: prompt,
        timeout_sec: timeout_sec.to_i
      )
      if timed_out
        return { ok: false, error: "Agent '#{chosen}' timed out after #{timeout_sec}s while drafting." }
      end
      if exit_code != 0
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
      tag = fence_tag.to_s.strip
      fenced =
        if !tag.empty?
          ChainHandoff.extract_last_fenced_json(content, required_tag: tag) ||
            ChainHandoff.extract_last_fenced_json(content)
        else
          ChainHandoff.extract_last_fenced_json(content)
        end

      candidate =
        if fenced
          fenced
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

    def slugify(str, max_len: 64)
      cleaned = str.to_s.downcase.gsub(/[^a-z0-9_-]+/, "-")
      trimmed = strip_edge_chars(cleaned, "-_")
      strip_trailing_chars(trimmed[0, max_len].to_s, "-_")
    end

    def prefixed_slug(prefix, str, max_len: 24)
      body = slugify(str, max_len: max_len)
      body.empty? ? strip_trailing_chars(prefix.to_s, "-") : "#{prefix}-#{body}"
    end

    private

    def strip_edge_chars(str, chars)
      s = str.to_s
      start_idx = 0
      start_idx += 1 while start_idx < s.length && chars.include?(s[start_idx])
      end_idx = s.length - 1
      end_idx -= 1 while end_idx >= start_idx && chars.include?(s[end_idx])
      start_idx > end_idx ? "" : s[start_idx..end_idx]
    end

    def strip_trailing_chars(str, chars)
      s = str.to_s
      end_idx = s.length - 1
      end_idx -= 1 while end_idx >= 0 && chars.include?(s[end_idx])
      end_idx < 0 ? "" : s[0..end_idx]
    end

    def validate_agent_args!(raw_args)
      self.class.validate_draft_agent_args!(raw_args)
    end

    def execute_readonly(agent_type:, agent_bin:, agent_args:, prompt:, timeout_sec:)
      Dir.mktmpdir("klim-draft-") do |empty_dir|
        File.chmod(0o700, empty_dir) unless Platform.windows?
        cmd = AgentRegistry.build_command(
          agent_type: agent_type,
          agent_bin: agent_bin,
          agent_model: "",
          agent_args: agent_args,
          prompt: prompt,
          workdir: empty_dir
        )
        res = ProcessRunner.run(cmd, chdir: empty_dir, timeout_sec: timeout_sec)
        [res[:stdout], res[:stderr], res[:exit_code], res[:timed_out]]
      end
    end
  end
end
