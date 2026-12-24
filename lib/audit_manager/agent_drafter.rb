# frozen_string_literal: true

require "json"
require "shellwords"
require "tmpdir"
require_relative "log_sanitizer"
require_relative "text_normalizer"

module AuditManager
  # Reusable read-only seam for invoking a local headless coding agent on the fly
  # to draft structured JSON payloads (chains, jobs, prompts, etc.) without touching any repo files.
  class AgentDrafter
    DEFAULT_TIMEOUT_SEC = Config::DEFAULT_DRAFT_TIMEOUT_SEC

    def initialize(config: Config.new)
      @config = config
    end

    # Shared gate for AI-produced agent_args: drafts and API-ingested jobs
    # must not carry directory overrides or sandbox/approval bypass flags.
    def self.validate_draft_agent_args!(raw_args, agent_type: nil)
      AgentRegistry.validate_agent_args!(raw_args, agent_type: agent_type)
    end

    # Untrusted agent JSON may put an Array/Hash/Boolean in a numeric field;
    # only String/Integer (and Float) are coerced, anything else becomes 0 so
    # the caller's range guard falls back to the default instead of raising
    # NoMethodError on an object that has no #to_i.
    def self.timeout_sec_value(raw)
      case raw
      when Integer then raw
      when String then raw.valid_encoding? ? (Integer(raw.strip, 10, exception: false) || 0) : 0
      when Float then raw.finite? ? raw.to_i : 0
      else 0
      end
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
    def request_json(prompt:, agent_type:, fence_tag: nil, agent_args: "", timeout_sec: nil)
      chosen = resolve_agent(agent_type)
      validate_agent_args!(agent_args, agent_type: chosen)
      default_bin = @config.default_agent_bin_for(chosen)
      resolved = AgentRegistry.resolve_binary(default_bin)
      unless resolved
        raise ValidationError, "Cannot draft because agent binary '#{default_bin}' (#{chosen}) was not found in PATH."
      end

      effective_timeout = timeout_sec.nil? ? @config.draft_timeout_sec : self.class.timeout_sec_value(timeout_sec)

      begin
        stdout, stderr, exit_code, timed_out = execute_readonly(
          agent_type: chosen,
          agent_bin: resolved,
          agent_args: agent_args.to_s.strip,
          prompt: prompt,
          timeout_sec: effective_timeout
        )
      rescue SystemCallError, ArgumentError, EncodingError => e
        return { ok: false, error: "Agent '#{chosen}' could not be executed: #{LogSanitizer.sanitize_message(e.message)}" }
      end
      if timed_out
        return { ok: false, error: "Agent '#{chosen}' timed out after #{effective_timeout}s while drafting." }
      end

      if exit_code != 0
        safe_stderr = AuditManager::TextNormalizer.to_utf8(stderr.to_s)
        return { ok: false, error: "Agent '#{chosen}' exited with code #{exit_code}: #{safe_stderr.strip}" }
      end

      parsed = extract_json(stdout, fence_tag: fence_tag)
      unless parsed.is_a?(Hash)
        return {
          ok: false,
          error: "Could not parse structured JSON draft from '#{chosen}' output.",
          raw_excerpt: AuditManager::TextNormalizer.to_utf8(stdout.to_s).strip[0, 400]
        }
      end

      { ok: true, agent_type: chosen, parsed: parsed, stdout: stdout }
    end

    def extract_json(text, fence_tag: nil)
      # Agent stdout is untrusted bytes: invalid UTF-8 would otherwise raise
      # from strip/index before the parse rescue and escape as an HTTP 500.
      content = AuditManager::TextNormalizer.to_utf8(text.to_s)
      tag = fence_tag.to_s.strip
      fenced =
        if tag.empty?
          ChainHandoff.extract_last_fenced_json(content)
        else
          ChainHandoff.extract_last_fenced_json(content, required_tag: tag) ||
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
    rescue JSON::ParserError, EncodingError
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

    def validate_agent_args!(raw_args, agent_type: nil)
      self.class.validate_draft_agent_args!(raw_args, agent_type: agent_type)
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
