# frozen_string_literal: true

require "fileutils"
require "open3"
require "tempfile"
require_relative "resource_id"
require_relative "text_normalizer"

module AuditManager
  # Manages executable bash scripts stored under data/scripts/.
  class ScriptStore
    # Compatibility alias kept for external callers; ResourceId::PATTERN is
    # the single source of truth and no internal caller uses this constant.
    SCRIPT_NAME_REGEX = ResourceId::PATTERN

    def initialize(config, command_runner: ->(*args, **kwargs) { Open3.capture3(*args, **kwargs) })
      @config = config
      @command_runner = command_runner
      @config.ensure_directories!
    end

    def all
      return [] unless Dir.exist?(@config.scripts_dir)

      # Dir.children + extension checks instead of Dir.glob: glob
      # metacharacters ([ ] * ? { }) in KLIM_DATA_DIR would otherwise
      # silently hide every saved script. Dotfiles stay excluded, matching
      # glob's leading-dot rule. The extension match is case-insensitive,
      # mirroring case_insensitive_script_entry below (Windows glob was
      # case-insensitive too).
      Dir.children(@config.scripts_dir).filter_map do |entry|
        next unless entry.valid_encoding?
        next if entry.start_with?(".")

        ext = File.extname(entry)
        # :ascii avoids ArgumentError on extensions containing invalid
        # byte sequences, which plain downcase raises on.
        next unless %w[.sh .ps1].include?(ext.downcase(:ascii))

        path = File.join(@config.scripts_dir, entry)
        real = contained_realpath(path)
        next unless real

        name = File.basename(path, ext)
        stat = File.stat(real)
        {
          "name" => name,
          "filename" => File.basename(path),
          "path" => real,
          "size" => stat.size,
          "executable" => File.executable?(real),
          "mtime" => stat.mtime.iso8601
        }
      rescue SystemCallError
        nil
      end
    rescue Errno::ENOENT
      # The directory vanished between the exist? check and enumeration;
      # like glob, list nothing instead of raising. Permission and I/O errors
      # propagate so callers can surface them instead of masking an outage.
      []
    end

    def find(name)
      path = existing_or_default_path_for(name)
      real = contained_realpath(path)
      return nil unless real

      {
        "name" => name,
        "filename" => File.basename(path),
        "path" => real,
        "content" => TextNormalizer.to_utf8(File.binread(real))
      }
    rescue SystemCallError
      nil
    end

    def save(name, content, creating: false)
      validate_name!(name)
      body = normalize_content(content)
      raise ValidationError, "Cannot save script because content is empty. To fix, write a script body." if body.strip.empty?

      with_lock do
        path = existing_or_default_path_for(name)
        if creating && File.exist?(path)
          raise ValidationError, "Cannot create script '#{name}' because it already exists. To fix, choose another name or edit it."
        end

        clash = case_insensitive_script_entry(name)
        if clash && File.basename(clash, File.extname(clash)) != name
          raise ValidationError, "Cannot save script '#{name}' because it conflicts with existing script '#{File.basename(clash, File.extname(clash))}' on case-insensitive filesystems. To fix, choose a different script name."
        end

        syntax = check_syntax(body, ext: File.extname(path))
        unless syntax[:ok]
          raise ValidationError, "Cannot save script because syntax check failed: #{LogSanitizer.sanitize_message(syntax[:error])}"
        end

        @config.ensure_directories!
        AtomicFile.write_text(path, body, mode: 0o755)
        find(name)
      end
    end

    def delete(name)
      validate_name!(name)
      with_lock do
        path = existing_or_default_path_for(name)
        # Dangling symlinks have no target file but must still be removable,
        # otherwise one broken link permanently breaks the library listing.
        return false unless File.symlink?(path) || File.file?(path)

        FileUtils.rm_f(path)
        true
      end
    end

    def check_syntax(content, ext: @config.default_script_ext)
      normalized = normalize_content(content)
      return check_powershell_syntax(normalized) if ext.to_s.downcase == ".ps1"

      bash_bin = AgentRegistry.resolve_binary("bash") || (File.executable?("/bin/bash") ? "/bin/bash" : nil)
      unless bash_bin
        return { ok: true, error: nil, skipped: true }
      end

      Tempfile.create(["audit-syntax-", ".sh"]) do |tf|
        tf.write(normalized)
        tf.flush
        _out, err, status = @command_runner.call(bash_bin, "-n", tf.path)
        if status.success?
          { ok: true, error: nil }
        else
          { ok: false, error: TextNormalizer.to_utf8(err).gsub(tf.path, "script.sh").strip }
        end
      end
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def templates(windows: Platform.windows?)
      if windows
        {
          "agy_readonly" => @config.default_inline_script(windows: true),
          "quick_git_summary" => <<~PS1
            $ErrorActionPreference = "Stop"

            $RepoDir = if ($env:AUDIT_REPO_DIR) { $env:AUDIT_REPO_DIR } else { (Get-Location).Path }
            $JobName = if ($env:AUDIT_JOB_NAME) { $env:AUDIT_JOB_NAME } else { "Quick Git Summary" }
            Set-Location -LiteralPath $RepoDir

            $Branch = (& git rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
            if (-not $Branch) { $Branch = "none" }
            $Status = (& git status --short 2>$null | Select-Object -First 50 | Out-String).Trim()
            if (-not $Status) { $Status = "(clean)" }

            Write-Output @"
            # $JobName

            - **Repository:** ``$RepoDir``
            - **Branch:** ``$Branch``

            ## Git Working Tree
            ``````text
            $Status
            ``````
            "@
          PS1
        }
      else
        {
          "agy_readonly" => @config.default_inline_script(windows: false),
          "quick_git_summary" => <<~'BASH'
            #!/usr/bin/env bash
            set -euo pipefail

            REPO_DIR="${AUDIT_REPO_DIR:-$(pwd)}"
            JOB_NAME="${AUDIT_JOB_NAME:-Quick Git Summary}"
            cd "$REPO_DIR"

            BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'none')"
            STATUS="$(git status --short 2>/dev/null | head -n 50 || true)"
            [ -z "$STATUS" ] && STATUS="(clean)"

            cat <<EOF
            # ${JOB_NAME}

            - **Repository:** \`${REPO_DIR}\`
            - **Branch:** \`${BRANCH}\`

            ## Git Working Tree
            \`\`\`text
            ${STATUS}
            \`\`\`
            EOF
          BASH
        }
      end
    end

    private

    # Resolves path only when it stays inside the real scripts directory.
    # Symlinks escaping the directory and dangling links resolve to nil so
    # one bad entry never breaks (or leaks through) the whole listing.
    def contained_realpath(path)
      return nil unless File.file?(path)

      root = File.realpath(@config.scripts_dir)
      real = File.realpath(path)
      real.start_with?("#{root}#{File::SEPARATOR}") ? real : nil
    rescue SystemCallError
      nil
    end

    def with_lock(&)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "_scripts_store.lock"), &)
    end

    def validate_name!(name)
      ResourceId.validate!(name, label: "script name")
    end

    def case_insensitive_script_entry(name)
      return nil unless Dir.exist?(@config.scripts_dir)

      Dir.children(@config.scripts_dir).find do |entry|
        next unless entry.valid_encoding?
        next unless [".sh", ".ps1"].include?(File.extname(entry).downcase(:ascii))

        ResourceId.same_ignoring_case?(File.basename(entry, File.extname(entry)), name)
      end
    end

    def safe_path_for(name, ext: @config.default_script_ext)
      validate_name!(name)
      File.join(@config.scripts_dir, "#{name}#{ext}")
    end

    def existing_or_default_path_for(name)
      default_path = safe_path_for(name)
      return default_path if File.file?(default_path) || File.symlink?(default_path)

      alt_ext = @config.default_script_ext == ".ps1" ? ".sh" : ".ps1"
      alt_path = safe_path_for(name, ext: alt_ext)
      File.file?(alt_path) || File.symlink?(alt_path) ? alt_path : default_path
    end

    def check_powershell_syntax(normalized)
      ps_bin = AgentRegistry.resolve_binary("pwsh") || AgentRegistry.resolve_binary("powershell")
      return { ok: true, error: nil, skipped: true } unless ps_bin

      tf = Tempfile.new(["audit-syntax-", ".ps1"])
      begin
        tf.write(normalized)
        tf.flush
        # Close before spawning PowerShell: on Windows an open Tempfile handle
        # prevents another process from reading the temporary script.
        tf.close
        # `-Command <string>` does not populate $args from trailing arguments,
        # so embed the temp path as a single-quoted PowerShell literal (in
        # PowerShell single-quoted strings, '' is an escaped quote).
        quoted_path = "'#{tf.path.gsub("'", "''")}'"
        script = "$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile(#{quoted_path}, [ref]$null, [ref]$e); if ($e.Count -gt 0) { $e | ForEach-Object { [Console]::Error.WriteLine($_.Message) }; exit 1 }"
        args = [ps_bin, "-NoProfile", "-NonInteractive"]
        # -WindowStyle Hidden is Windows PowerShell only; pwsh rejects it on
        # Linux/macOS with exit 64.
        if Platform.windows? && File.basename(ps_bin).match?(/\Apowershell(?:\.exe)?\z/i)
          args.push("-WindowStyle", "Hidden")
        end
        args.push("-Command", script)
        _out, err, status = @command_runner.call(*args)
        if status.success?
          { ok: true, error: nil }
        else
          { ok: false, error: TextNormalizer.to_utf8(err).gsub(tf.path, "script.ps1").strip }
        end
      ensure
        tf.close!
      end
    end

    def normalize_content(content)
      text = TextNormalizer.to_utf8(content).gsub("\r\n", "\n")
      text += "\n" unless text.empty? || text.end_with?("\n")
      text
    end
  end
end
