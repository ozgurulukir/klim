# frozen_string_literal: true

require "rbconfig"

module AuditManager
  # Cross-platform OS detection and user-level data directory resolution.
  module Platform
    module_function

    def os(host_os: RbConfig::CONFIG["host_os"])
      case host_os.to_s.downcase
      when /mswin|mingw|cygwin/ then :windows
      when /darwin/             then :macos
      else :linux
      end
    end

    def windows?(host_os: RbConfig::CONFIG["host_os"])
      os(host_os: host_os) == :windows
    end

    def macos?(host_os: RbConfig::CONFIG["host_os"])
      os(host_os: host_os) == :macos
    end

    def linux?(host_os: RbConfig::CONFIG["host_os"])
      os(host_os: host_os) == :linux
    end

    # Resolves the user-level application data directory following OS conventions:
    # - Env overrides: KLIM_DATA_DIR, AUDIT_DATA_DIR
    # - Windows: %LOCALAPPDATA%\klim (fallback: %APPDATA%\klim, ~/AppData/Local/klim)
    # - macOS:   ~/Library/Application Support/klim
    # - Linux:   $XDG_DATA_HOME/klim (fallback: ~/.local/share/klim)
    def default_data_dir(app_name: "klim", env: ENV, host_os: RbConfig::CONFIG["host_os"], home: nil)
      override = env["KLIM_DATA_DIR"].to_s.strip
      override = env["AUDIT_DATA_DIR"].to_s.strip if override.empty?
      return File.expand_path(override) unless override.empty?

      home_dir = home || resolve_home(env)

      case os(host_os: host_os)
      when :windows
        base = env["LOCALAPPDATA"].to_s.strip
        base = env["APPDATA"].to_s.strip if base.empty?
        base = File.join(home_dir, "AppData", "Local") if base.empty?
        File.join(base, app_name)
      when :macos
        File.join(home_dir, "Library", "Application Support", app_name)
      else
        xdg = env["XDG_DATA_HOME"].to_s.strip
        base = xdg.empty? ? File.join(home_dir, ".local", "share") : xdg
        File.join(base, app_name)
      end
    end

    def resolve_home(env = ENV)
      env["HOME"] || env["USERPROFILE"] || Dir.home
    rescue ArgumentError
      Dir.pwd
    end
  end
end
