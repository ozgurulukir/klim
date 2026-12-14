# frozen_string_literal: true

require "fileutils"
require "open3"
require "tempfile"

module AuditManager
  # Manages executable bash scripts stored under data/scripts/.
  class ScriptStore
    SCRIPT_NAME_REGEX = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

    def initialize(config)
      @config = config
      @config.ensure_directories!
    end

    def all
      Dir.glob(File.join(@config.scripts_dir, "*.sh")).sort.map do |path|
        name = File.basename(path, ".sh")
        stat = File.stat(path)
        {
          "name" => name,
          "filename" => File.basename(path),
          "path" => File.realpath(path),
          "size" => stat.size,
          "executable" => File.executable?(path),
          "mtime" => stat.mtime.iso8601
        }
      end
    end

    def find(name)
      path = safe_path_for(name)
      return nil unless File.file?(path)

      {
        "name" => name,
        "filename" => File.basename(path),
        "path" => File.realpath(path),
        "content" => File.read(path)
      }
    end

    def save(name, content, creating: false)
      validate_name!(name)
      body = normalize_content(content)
      raise ValidationError, "Cannot save script because content is empty. To fix, write a bash script." if body.strip.empty?

      path = safe_path_for(name)
      if creating && File.exist?(path)
        raise ValidationError, "Cannot create script '#{name}' because it already exists. To fix, choose another name or edit it."
      end

      syntax = check_syntax(body)
      unless syntax[:ok]
        raise ValidationError, "Cannot save script because bash syntax check failed: #{syntax[:error]}"
      end

      @config.ensure_directories!
      tmp = "#{path}.tmp.#{Process.pid}"
      File.write(tmp, body)
      File.chmod(0o755, tmp)
      File.rename(tmp, path)

      find(name)
    end

    def delete(name)
      path = safe_path_for(name)
      return false unless File.file?(path)

      FileUtils.rm_f(path)
      true
    end

    def check_syntax(content)
      normalized = normalize_content(content)
      bash_bin = AgentRegistry.resolve_binary("bash") || (File.executable?("/bin/bash") ? "/bin/bash" : nil)
      unless bash_bin
        return { ok: true, error: nil, skipped: true }
      end

      Tempfile.create(["audit-syntax-", ".sh"]) do |tf|
        tf.write(normalized)
        tf.flush
        _out, err, status = Open3.capture3(bash_bin, "-n", tf.path)
        if status.success?
          { ok: true, error: nil }
        else
          { ok: false, error: err.to_s.gsub(tf.path, "script.sh").strip }
        end
      end
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def templates
      {
        "agy_readonly" => @config.default_inline_script,
        "quick_git_summary" => <<~'BASH'
          #!/usr/bin/env bash
          set -euo pipefail

          REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
          JOB_NAME="${AUDIT_JOB_NAME:-Hizli Git Ozeti}"
          cd "$REPO_DIR"

          BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'yok')"
          STATUS="$(git status --short 2>/dev/null | head -n 50 || true)"
          [ -z "$STATUS" ] && STATUS="(temiz)"

          cat <<EOF
          # ${JOB_NAME}

          - **Depo:** \`${REPO_DIR}\`
          - **Branch:** \`${BRANCH}\`

          ## Git Calisma Agaci
          \`\`\`text
          ${STATUS}
          \`\`\`
          EOF
        BASH
      }
    end

    private

    def validate_name!(name)
      return if name.is_a?(String) && name.match?(SCRIPT_NAME_REGEX)

      raise ValidationError, "Cannot use script name '#{name}' because it contains invalid characters. To fix, use only letters, digits, '-' or '_'."
    end

    def safe_path_for(name)
      validate_name!(name)
      File.join(@config.scripts_dir, "#{name}.sh")
    end

    def normalize_content(content)
      text = content.to_s.gsub("\r\n", "\n")
      text += "\n" unless text.empty? || text.end_with?("\n")
      text
    end
  end
end
