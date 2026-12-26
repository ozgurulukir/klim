# frozen_string_literal: true

require "shellwords"
require_relative "config"
require_relative "log_sanitizer"

module AuditManager
  # Single source of truth for supported headless coding-agent CLIs.
  module AgentRegistry
    # `preview_spec` is the declarative shape behind the dashboard's live
    # command preview: the UI renders previews from this spec (shipped via
    # `all_with_status`) instead of hardcoding per-agent flags in JS. The
    # components and their order mirror `build_command` below (and the
    # shipped runner scripts) so preview and execution cannot drift apart.
    PROFILES = {
      "agy" => {
        "id" => "agy",
        "label" => "AGY (Antigravity CLI)",
        "default_bin" => "agy",
        "description" => "Antigravity non-interactive print mode (--disable-slash-commands -p=<prompt>).",
        "preview_spec" => {
          "prefix" => ["--disable-slash-commands"].freeze,
          "model_flag" => "--model",
          "write_mode_flag" => ["--mode", "accept-edits"].freeze,
          "write_mode_suppress_flags" => ["--mode", "--dangerously-skip-permissions"].freeze,
          "read_only_flag" => ["--settings", '{"permissions":{"deny":["write_file(*)"]}}'].freeze,
          "prompt_args" => ['-p="<prompt>"'].freeze,
          "order" => %w[prefix model args write_mode read_only prompt].freeze
        }.freeze
      },
      "claude" => {
        "id" => "claude",
        "label" => "Claude Code CLI",
        "default_bin" => "claude",
        "description" => "Anthropic Claude Code non-interactive print mode (-p -- <prompt>).",
        "preview_spec" => {
          "prefix" => [].freeze,
          "model_flag" => "--model",
          "write_mode_flag" => ["--permission-mode", "acceptEdits"].freeze,
          "write_mode_suppress_flags" => ["--permission-mode", "--dangerously-skip-permissions"].freeze,
          "read_only_flag" => ["--permission-mode", "dontAsk"].freeze,
          "prompt_args" => ["-p", "--", '"<prompt>"'].freeze,
          "order" => %w[model args write_mode read_only prompt].freeze
        }.freeze
      },
      "codex" => {
        "id" => "codex",
        "label" => "OpenAI Codex CLI",
        "default_bin" => "codex",
        "description" => "Codex non-interactive sandbox mode (exec -s read-only or workspace-write).",
        "preview_spec" => {
          "prefix" => ["exec"].freeze,
          "model_flag" => "--model",
          "sandbox" => {
            "flag" => "-s",
            "write_value" => "workspace-write",
            "read_only_value" => "read-only",
            "suppress_flags" => ["-s", "--sandbox", "--dangerously-bypass-approvals-and-sandbox", "--yolo"].freeze
          }.freeze,
          "dir_flag" => "-C",
          "dir_suppress_flags" => ["-C", "--cd"].freeze,
          "prompt_args" => ["--", '"<prompt>"'].freeze,
          "order" => %w[prefix model args sandbox dir prompt].freeze
        }.freeze
      },
      "opencode" => {
        "id" => "opencode",
        "label" => "OpenCode CLI",
        "default_bin" => "opencode",
        "description" => "OpenCode single-shot headless execution (run).",
        "preview_spec" => {
          "prefix" => ["run"].freeze,
          "model_flag" => "--model",
          "dir_flag" => "--dir",
          "dir_suppress_flags" => ["--dir"].freeze,
          "prompt_args" => ["--", '"<prompt>"'].freeze,
          "order" => %w[prefix model args dir prompt].freeze
        }.freeze
      },
      "gemini" => {
        "id" => "gemini",
        "label" => "Gemini CLI",
        "default_bin" => "gemini",
        "description" => "Google Gemini CLI non-interactive print mode (-p).",
        "preview_spec" => {
          "prefix" => [].freeze,
          "model_flag" => "--model",
          "write_mode_flag" => ["--approval-mode", "auto_edit"].freeze,
          "write_mode_suppress_flags" => ["--approval-mode", "--yolo", "-y"].freeze,
          "read_only_flag" => ["--approval-mode", "default"].freeze,
          "prompt_args" => ["-p", '"<prompt>"'].freeze,
          "order" => %w[model args write_mode read_only prompt].freeze
        }.freeze
      },
      "custom" => {
        "id" => "custom",
        "label" => "Custom Headless Agent",
        "default_bin" => "",
        "description" => "Any custom CLI command (binary + extra args + prompt).",
        "preview_spec" => {
          "prefix" => [].freeze,
          "model_flag" => nil,
          "prompt_args" => ['"<prompt>"'].freeze,
          "order" => %w[args prompt].freeze
        }.freeze
      }
    }.freeze

    ALLOWED_IDS = PROFILES.keys.freeze

    # Agent args are untrusted job data: these flags reconfigure the sandbox,
    # approval mode, or working directory that Klim enforces for a run.
    FORBIDDEN_ARG_FLAGS = %w[--dir -C --cd --cwd --workdir --add-dir --project-dir].freeze
    DANGEROUS_ARG_FLAGS = %w[
      --dangerously-bypass-approvals-and-sandbox
      --bypass-approvals-and-sandbox
      --dangerously-bypass-hook-trust
      --dangerously-skip-permissions
      --allow-dangerously-skip-permissions
      --permission-mode --approval-mode --mode
      --permission-prompt-tool
      --allowedTools --allowed-tools --allowedtools
      --settings --config -c
      --sandbox -s --no-sandbox --bypass-sandbox
      --yolo -y --full-auto --skip-permissions --auto-approve --trust
      --trust-all --skip-trust
      -a --ask-for-approval --approval-policy
    ].freeze

    # Short options that consume an immediately attached value (`-mopus`,
    # `-tfast`, `-C/tmp/evil`, `-sdanger`, `-cfoo=bar`, `-anever`). Letters
    # after one of these belong to its value, not to further combined short
    # flags; the value-taking flag itself is still checked against the
    # forbidden/dangerous lists. Per-agent lists are more accurate: e.g.
    # gemini's `-s`/`-y` are booleans, so `-sy` must expose both.
    SHORT_VALUE_FLAGS = %w[-m -t -p -C -s -c -a].freeze
    AGENT_SHORT_VALUE_FLAGS = {
      "claude" => %w[-d],
      "codex" => %w[-c -m -p -s -C -i -o -a],
      "agy" => %w[-i -r],
      "gemini" => %w[-m -p -i -w -o],
      "opencode" => %w[-m -s -p -u -f]
    }.freeze

    module_function

    def valid?(agent_type)
      ALLOWED_IDS.include?(agent_type.to_s.strip)
    end

    def profile(agent_type)
      PROFILES[agent_type.to_s.strip] || PROFILES[Config::DEFAULT_AGENT_TYPE]
    end

    # Human-readable command shape for the system page, derived from the
    # same `preview_spec` that drives the job-form preview and mirrors
    # `build_command`, so the write-mode and read-only isolation flags it
    # shows can never drift from what a run actually passes. Optional
    # components render bracketed; the sandbox renders both mode values.
    def command_preview(agent_type)
      spec = preview_spec(agent_type)
      bin = default_bin_for(agent_type)
      chosen = agent_type.to_s.strip
      bin = "<agent_bin>" if bin.empty? || (!chosen.empty? && !PROFILES.key?(chosen))
      components = {
        "prefix" => Array(spec["prefix"]),
        "model" => spec["model_flag"] ? ["[#{spec["model_flag"]} MODEL]"] : [],
        "args" => ["[ARGS]"],
        "write_mode" => spec["write_mode_flag"] ? ["[#{Array(spec["write_mode_flag"]).join(" ")}]"] : [],
        "read_only" => spec["read_only_flag"] ? ["[#{Array(spec["read_only_flag"]).join(" ")}]"] : [],
        "sandbox" => [],
        "dir" => [],
        "prompt" => Array(spec["prompt_args"])
      }
      if (sandbox = spec["sandbox"]) && sandbox["flag"]
        components["sandbox"] = ["[#{sandbox["flag"]} #{sandbox["write_value"]} | #{sandbox["flag"]} #{sandbox["read_only_value"]}]"]
      end
      components["dir"] = ["[#{spec["dir_flag"]} DIR]"] if spec["dir_flag"]
      order = spec["order"] || %w[prefix model args write_mode read_only sandbox dir prompt]
      ([bin] + order.flat_map { |name| components[name] || [] }).join(" ")
    end

    def default_bin_for(agent_type)
      profile(agent_type)["default_bin"]
    end

    def preview_spec(agent_type)
      chosen = agent_type.to_s.strip
      return PROFILES["custom"]["preview_spec"] if !chosen.empty? && !PROFILES.key?(chosen)

      profile(agent_type)["preview_spec"]
    end

    # Resolves the effective agent type for validation: blank values inherit
    # the configured default (AUDIT_DEFAULT_AGENT_TYPE), matching JobStore.
    def effective_agent_type(agent_type, default: Config::DEFAULT_AGENT_TYPE)
      chosen = agent_type.to_s.strip
      chosen.empty? ? default.to_s.strip : chosen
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
          "command_preview" => command_preview(id),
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
      case agent_type.to_s.strip
      when "agy"
        cmd = [bin, "--disable-slash-commands"]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--mode", "accept-edits"] if write_mode && !flag_present?(extra, "--mode", "--dangerously-skip-permissions")
        # agy has no read-only switch and headless 1.5.7+ defaults to auto
        # mode; in read-only mode deny file-write tools via session settings.
        cmd += ["--settings", '{"permissions":{"deny":["write_file(*)"]}}'] unless write_mode
        cmd + ["-p=#{prompt}"]
      when "claude"
        cmd = [bin]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--permission-mode", "acceptEdits"] if write_mode && !flag_present?(extra, "--permission-mode", "--dangerously-skip-permissions")
        # Locked-down read-only CI mode: reads allowed, prompt-needing tools denied.
        cmd += ["--permission-mode", "dontAsk"] unless write_mode
        cmd + ["-p", "--", prompt]
      when "gemini"
        cmd = [bin]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        cmd += ["--approval-mode", "auto_edit"] if write_mode && !flag_present?(extra, "--approval-mode", "--yolo", "-y")
        # Headless default denies/omits prompt-needing shell/edit tools and
        # overriding the user-settings defaultApprovalMode.
        cmd += ["--approval-mode", "default"] unless write_mode
        cmd + ["-p", prompt]
      when "codex"
        sandbox = write_mode ? "workspace-write" : "read-only"
        cmd = [bin, "exec"]
        cmd += ["--model", model] unless model.empty?
        cmd += extra
        # In read-only mode the pin is unconditional: a last-flag-wins sandbox
        # override in agent_args must never widen the run.
        cmd += ["-s", sandbox] if !write_mode || !flag_present?(extra, "-s", "--sandbox", "--dangerously-bypass-approvals-and-sandbox", "--yolo")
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
    def short_value_flags_for(agent_type)
      AGENT_SHORT_VALUE_FLAGS.fetch(agent_type.to_s.strip, SHORT_VALUE_FLAGS)
    end

    def expand_short_flags(token, agent_type: nil)
      head = token.to_s.split("=", 2).first.to_s
      return [] unless head.match?(/\A-[A-Za-z]/)

      value_flags = short_value_flags_for(agent_type)
      flags = []
      index = 1
      while index < head.length && head[index].match?(/[A-Za-z]/)
        flag = "-#{head[index]}"
        flags << flag
        break if value_flags.include?(flag)

        index += 1
      end
      flags
    end

    def ensure_no_argument_separator!(args)
      return unless args.include?("--")

      raise ValidationError, "Cannot use '--' in agent_args: it turns Klim's isolation flags into positional operands. To fix, remove '--' from the job's agent_args."
    end

    # Long-style flags are `--foo`, any run of leading dashes (`---foo`), and
    # single-dash long tokens containing a hyphen after position 1 (`-full-auto`).
    def long_style_flag?(flag)
      text = flag.to_s
      return true if text.start_with?("--")

      text.start_with?("-") && text.length > 2 && text[1..].include?("-")
    end

    # Canonical comparison form for a long-style flag: strip leading dashes,
    # lowercase, and treat underscores as hyphens so `--FULL_AUTO`,
    # `--allowedTools`, and `--permission_mode` all match the denylist.
    def normalize_long_flag(flag)
      flag.to_s.sub(/\A-+/, "").downcase.tr("_", "-")
    end

    FORBIDDEN_LONG_NORMS = FORBIDDEN_ARG_FLAGS.select { |f| f.start_with?("-") && f.length > 2 }.map { |f| normalize_long_flag(f) }.freeze
    DANGEROUS_LONG_NORMS = DANGEROUS_ARG_FLAGS.select { |f| f.start_with?("-") && f.length > 2 }.map { |f| normalize_long_flag(f) }.freeze
    FORBIDDEN_SHORT_FLAGS = FORBIDDEN_ARG_FLAGS.reject { |f| f.start_with?("--") }.freeze

    def forbidden_flag?(flag)
      if long_style_flag?(flag)
        FORBIDDEN_LONG_NORMS.include?(normalize_long_flag(flag))
      else
        FORBIDDEN_SHORT_FLAGS.include?(flag)
      end
    end

    def dangerous_long_flag?(flag)
      name = normalize_long_flag(flag)
      return false if name.empty?

      name.start_with?("dangerously-") ||
        DANGEROUS_LONG_NORMS.any? { |denied| denied.start_with?(name) }
    end

    # Per-agent short-flag meanings: only meaningful when agent_type is a
    # known profile; nil/custom keep the prior conservative behavior.
    def dangerous_short_flag?(flag, agent_type)
      type = agent_type.to_s.strip
      case flag
      when "-y" then true
      when "-c" then !%w[claude agy opencode].include?(type)
      when "-a" then !%w[claude agy opencode gemini].include?(type)
      when "-s" then !%w[gemini opencode].include?(type)
      when "-p" then type == "codex"
      else false
      end
    end

    def dangerous_flag?(flag, agent_type)
      if long_style_flag?(flag)
        name = normalize_long_flag(flag)
        dangerous_long_flag?(flag) ||
          (name == "profile" && agent_type.to_s.strip == "codex")
      else
        dangerous_short_flag?(flag, agent_type) ||
          (DANGEROUS_ARG_FLAGS.include?(flag) && !%w[-c -a -s -y].include?(flag))
      end
    end

    def validate_agent_args!(raw_args, agent_type: nil)
      tokens = raw_args.to_s.strip.empty? ? [] : Shellwords.split(raw_args.to_s)
      ensure_no_argument_separator!(tokens)
      tokens.each do |token|
        normalized = normalize_arg_flags(token)
        flags = (normalized + expand_short_flags(token, agent_type: agent_type)).uniq
        forbidden = flags.find { |f| forbidden_flag?(f) }
        raise ValidationError, "Cannot use directory override flag '#{LogSanitizer.sanitize_message(forbidden)}' in agent_args. To fix, remove it from the job's agent_args." if forbidden

        dangerous = flags.find { |f| dangerous_flag?(f, agent_type) }
        raise ValidationError, "Cannot use sandbox/approval override flag '#{LogSanitizer.sanitize_message(dangerous)}' in agent_args. To fix, remove it from the job's agent_args." if dangerous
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
