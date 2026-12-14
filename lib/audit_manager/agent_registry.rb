# frozen_string_literal: true

require "shellwords"

module AuditManager
  # Single source of truth for supported headless coding-agent CLIs.
  module AgentRegistry
    PROFILES = {
      "agy" => {
        "id" => "agy",
        "label" => "AGY (Antigravity CLI)",
        "default_bin" => "agy",
        "description" => "Antigravity non-interactive print mode (--disable-slash-commands -p=<prompt>).",
        "command_preview" => 'agy --disable-slash-commands [--model MODEL] [ARGS] -p="<prompt>"'
      },
      "claude" => {
        "id" => "claude",
        "label" => "Claude Code CLI",
        "default_bin" => "claude",
        "description" => "Anthropic Claude Code non-interactive print mode (-p).",
        "command_preview" => 'claude [--model MODEL] [ARGS] -p "<prompt>"'
      },
      "codex" => {
        "id" => "codex",
        "label" => "OpenAI Codex CLI",
        "default_bin" => "codex",
        "description" => "Codex non-interactive sandbox mode (exec -s read-only or workspace-write).",
        "command_preview" => 'codex exec -s read-only [--model MODEL] [ARGS] "<prompt>"'
      },
      "opencode" => {
        "id" => "opencode",
        "label" => "OpenCode CLI",
        "default_bin" => "opencode",
        "description" => "OpenCode single-shot headless execution (run).",
        "command_preview" => 'opencode run [--model PROVIDER/MODEL] [ARGS] "<prompt>"'
      },
      "gemini" => {
        "id" => "gemini",
        "label" => "Gemini CLI",
        "default_bin" => "gemini",
        "description" => "Google Gemini CLI non-interactive print mode (-p).",
        "command_preview" => 'gemini [--model MODEL] [ARGS] -p "<prompt>"'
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

    module_function

    def valid?(agent_type)
      ALLOWED_IDS.include?(agent_type.to_s)
    end

    def profile(agent_type)
      PROFILES[agent_type.to_s] || PROFILES["agy"]
    end

    def default_bin_for(agent_type)
      profile(agent_type)["default_bin"]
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

    def build_command(agent_type:, agent_bin:, prompt:, agent_model: nil, agent_args: nil, workspace_mode: "read_only")
      bin = agent_bin.to_s.strip
      bin = default_bin_for(agent_type) if bin.empty?
      extra = agent_args.to_s.strip.empty? ? [] : Shellwords.split(agent_args.to_s)
      model = agent_model.to_s.strip

      case agent_type.to_s
      when "agy"
        cmd = [bin, "--disable-slash-commands"]
        cmd += ["--model", model] unless model.empty?
        cmd + extra + ["-p=#{prompt}"]
      when "claude", "gemini"
        cmd = [bin]
        cmd += ["--model", model] unless model.empty?
        cmd + extra + ["-p", prompt]
      when "codex"
        sandbox = workspace_mode.to_s == "worktree_write" ? "workspace-write" : "read-only"
        cmd = [bin, "exec", "-s", sandbox]
        cmd += ["--model", model] unless model.empty?
        cmd + extra + [prompt]
      when "opencode"
        cmd = [bin, "run"]
        cmd += ["--model", model] unless model.empty?
        cmd + extra + [prompt]
      else
        [bin] + extra + [prompt]
      end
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
          return candidate if File.file?(candidate) && File.executable?(candidate)
        end
      end
      nil
    end
  end
end
