# frozen_string_literal: true

require "shellwords"
require_relative "config"
require_relative "log_sanitizer"

module AuditManager
  # Single source of truth for supported headless coding-agent CLIs.
  module AgentRegistry
    PROFILES = {
      "agy" => {
        "id" => "agy",
        "label" => "AGY (Antigravity CLI)",
        "default_bin" => "agy",
        "description" => "Antigravity non-interactive print mode (--disable-slash-commands -p=<prompt>).",
        "command_preview" => 'agy --disable-slash-commands [--mode accept-edits] [--model MODEL] [ARGS] -p="<prompt>"'
      },
      "claude" => {
        "id" => "claude",
        "label" => "Claude Code CLI",
        "default_bin" => "claude",
        "description" => "Anthropic Claude Code non-interactive print mode (-p -- <prompt>).",
        "command_preview" => 'claude [--permission-mode acceptEdits] [--model MODEL] [ARGS] -p -- "<prompt>"'
      },
      "codex" => {
        "id" => "codex",
        "label" => "OpenAI Codex CLI",
        "default_bin" => "codex",
        "description" => "Codex non-interactive sandbox mode (exec -s read-only or workspace-write).",
        "command_preview" => 'codex exec -s read-only [--model MODEL] [ARGS] -- "<prompt>"'
      },
      "opencode" => {
        "id" => "opencode",
        "label" => "OpenCode CLI",
        "default_bin" => "opencode",
        "description" => "OpenCode single-shot headless execution (run).",
        "command_preview" => 'opencode run [--model PROVIDER/MODEL] [ARGS] -- "<prompt>"'
      },
      "gemini" => {
        "id" => "gemini",
        "label" => "Gemini CLI",
        "default_bin" => "gemini",
        "description" => "Google Gemini CLI non-interactive print mode (-p).",
        "command_preview" => 'gemini [--approval-mode auto_edit] [--model MODEL] [ARGS] -p "<prompt>"'
      },
      "custom" => {
        "id" => "custom",
        "label" => "Custom Headless Agent",
        "default_bin" => "",
        "description" => "Any custom CLI command (binary + extra args + prompt).",
        "command_preview" => '<agent_bin> [ARGS] "<prompt>"'
      }
    }.freeze

    ALLOWED_IDS = PROFILES.keys.freeze

    # Agent args are untrusted job data: these flags reconfigure the sandbox,
    # approval mode, or working directory that Klim enforces for a run.
    FORBIDDEN_ARG_FLAGS = %w[--dir -C --cd --cwd --workdir --add-dir --project-dir].freeze
    DANGEROUS_ARG_FLAGS = %w[
      --dangerously-bypass-approvals-and-sandbox
      --dangerously-skip-permissions
      --allow-dangerously-skip-permissions
      --permission-mode --approval-mode --mode
      --permission-prompt-tool
      --allowedTools --allowed-tools
      --settings --config -c
      --sandbox -s --no-sandbox --bypass-sandbox
      --yolo -y --full-auto --skip-permissions --auto-approve --trust
      -a --ask-for-approval --approval-policy
    ].freeze

    # Short options that consume an immediately attached value (`-mopus`,
    # `-tfast`, `-C/tmp/evil`, `-sdanger`, `-cfoo=bar`, `-anever`). Letters
    # after one of these belong to its value, not to further combined short
    # flags; the value-taking flag itself is still checked against the
    # forbidden/dangerous lists.
    SHORT_VALUE_FLAGS = %w[-m -t -p -C -s -c -a].freeze

    module_function

    def valid?(agent_type)
      ALLOWED_IDS.include?(agent_type.to_s)
    end

    def profile(agent_type)
      PROFILES[agent_type.to_s] || PROFILES[Config::DEFAULT_AGENT_TYPE]
    end

    def default_bin_for(agent_type)
      profile(agent_type)["default_bin"]
    end

    def default_bins
      PROFILES.values.map { |item| item["default_bin"] }.reject(&:empty?).freeze
    end

    def all_with_status
      PROFILES.values.map do |item|
        bin = item["default_bin"]
        resolved = bin.empty? ? nil : resolve_binary(bin)
        id = item["id"]
        localized_label = id == "custom" ? I18n.t("agents.custom_label") : item["label"]
        item.merge(
          "label" => localized_label,
          "description" => I18n.t("agents.#{id}"),
          "installed" => !resolved.nil?,
          "resolved_path" => resolved
        )
      end
    end

    def build_command(agent_type:, agent_bin:, prompt:, agent_model: nil, agent_args: nil, workspace_mode: Config::DEFAULT_WORKSPACE_MODE, workdir: nil)
      bin = agent_bin.to_s.strip
      bin = default_bin_for(agent_type) if bin.empty?
      extra = agent_args.to_s.strip.empty? ? [] : Shellwords.split(agent_args.to_s)
      ensure_no_argument_separator!(extra)
      model = agent_model.to_s.strip
      write_mode = WorktreeManager.worktree_mode?(workspace_mode)
      target_dir = workdir.to_s.strip

      # Isolation flags are appended after extra args so a last-flag-wins
      # agent cannot be reconfigured by job data even if validation is bypassed.
      case agent_type.to_s
      when "agy"
        cmd = [bin, "--disable-slash-commands"]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--mode", "accept-edits"] if write_mode && !flag_present?(extra, "--mode", "--dangerously-skip-permissions")
        cmd + ["-p=#{prompt}"]
      when "claude"
        cmd = [bin]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--permission-mode", "acceptEdits"] if write_mode && !flag_present?(extra, "--permission-mode", "--dangerously-skip-permissions")
        cmd + ["-p", "--", prompt]
      when "gemini"
        cmd = [bin]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--approval-mode", "auto_edit"] if write_mode && !flag_present?(extra, "--approval-mode", "--yolo", "-y")
        cmd + ["-p", prompt]
      when "codex"
        sandbox = write_mode ? "workspace-write" : "read-only"
        cmd = [bin, "exec"]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["-s", sandbox] unless flag_present?(extra, "-s", "--sandbox", "--dangerously-bypass-approvals-and-sandbox", "--yolo")
        cmd += ["-C", target_dir] if !target_dir.empty? && !flag_present?(extra, "-C", "--cd")
        cmd + ["--", prompt]
      when "opencode"
        cmd = [bin, "run"]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--dir", target_dir] if !target_dir.empty? && !flag_present?(extra, "--dir")
        cmd + ["--", prompt]
      else
        [bin] + extra + [prompt]
      end
    end

    # Normalizes one token into the flags it could represent: long flags with
    # `=value`, attached short forms (`-C/path`, `-sdanger`), and the leading
    # short flag of a combined group (`-yC/path` exposes `-y`).
    def normalize_arg_flags(token)
      head = token.to_s.split("=", 2).first.to_s
      return [] if head.empty?
      return [head] if head.start_with?("--")
      return [] unless head.match?(/\A-[A-Za-z]/)

      short = head[0, 2]
      head == short ? [head] : [head, short]
    end

    def flag_present?(args, *names)
      args.any? do |arg|
        normalize_arg_flags(arg).intersect?(names)
      end
    end

    # Validation-only expansion of a combined short-option token: every leading
    # short flag is checked, not just the first one (`-vC/path` exposes `-C`).
    # Expansion stops at the first non-letter or after a short option that
    # consumes an attached value (`-mopus` -> `-m`, never `-o`, `-p`, `-u`, `-s`).
    # Kept separate from normalize_arg_flags so flag_present? keeps its
    # leading-flag semantics: treating attached values as flags there would
    # suppress the isolation flags build_command appends as a last line of
    # defence.
    def expand_short_flags(token)
      head = token.to_s.split("=", 2).first.to_s
      return [] unless head.match?(/\A-[A-Za-z]/)

      flags = []
      index = 1
      while index < head.length && head[index].match?(/[A-Za-z]/)
        flag = "-#{head[index]}"
        flags << flag
        break if SHORT_VALUE_FLAGS.include?(flag)

        index += 1
      end
      flags
    end

    def ensure_no_argument_separator!(args)
      return unless args.include?("--")

      raise ValidationError, "Cannot use '--' in agent_args: it turns Klim's isolation flags into positional operands. To fix, remove '--' from the job's agent_args."
    end

    def validate_agent_args!(raw_args)
      tokens = raw_args.to_s.strip.empty? ? [] : Shellwords.split(raw_args.to_s)
      ensure_no_argument_separator!(tokens)
      tokens.each do |token|
        normalized = normalize_arg_flags(token)
        flag = normalized.first
        flags = (normalized + expand_short_flags(token)).uniq
        if flags.any? { |f| FORBIDDEN_ARG_FLAGS.include?(f) }
          raise ValidationError, "Cannot use directory override flag '#{LogSanitizer.sanitize_message(flag)}' in agent_args. To fix, remove it from the job's agent_args."
        end
        if flag.to_s.start_with?("--dangerously-") || flags.any? { |f| DANGEROUS_ARG_FLAGS.include?(f) }
          raise ValidationError, "Cannot use sandbox/approval override flag '#{LogSanitizer.sanitize_message(flag)}' in agent_args. To fix, remove it from the job's agent_args."
        end
      end
    rescue ArgumentError => e
      raise ValidationError, "Invalid agent_args syntax: #{e.message}"
    end

    def resolve_binary(name)
      return nil if name.to_s.strip.empty?

      if name.include?(File::SEPARATOR) || (File::ALT_SEPARATOR && name.include?(File::ALT_SEPARATOR))
        return File.executable?(name) ? File.expand_path(name) : nil
      end

      exts = Platform.windows? ? ENV.fetch("PATHEXT", ".EXE;.CMD;.BAT;.COM").split(";") : [""]
      exts = [""] + exts unless exts.include?("")

      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        next if dir.empty?

        exts.each do |ext|
          candidate = File.join(dir, "#{name}#{ext}")
          # PATH entries may be relative; resolve against the current working
          # directory now so a later chdir cannot point the job at another binary.
          return File.expand_path(candidate) if File.file?(candidate) && File.executable?(candidate)
        end
      end
      nil
    end
  end
end
