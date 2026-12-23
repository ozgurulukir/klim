# frozen_string_literal: true

require "rbconfig"

module AuditManager
  # Cross-platform OS detection and user-level data directory resolution.
  module Platform
    # Loopback-only by default: the dashboard has no auth and must not be
    # exposed on the LAN unless the operator explicitly overrides the host.
    DEFAULT_UI_HOST = "127.0.0.1"
    DEFAULT_UI_PORT = "4567"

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

      home_dir = home.to_s.strip
      home_dir = resolve_home(env).to_s if home_dir.empty?
      raise ArgumentError, "Cannot resolve a user home directory for the Klim data dir. To fix, set HOME (or USERPROFILE on Windows)." if home_dir.empty?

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

    # Resolves the Web UI bind host. Empty or whitespace-only values are
    # treated as unset: "" is truthy in Ruby, but TCPServer/Puma treat an
    # empty bind as 0.0.0.0, which would silently expose the UI on the LAN
    # and disable loopback host authorization. An explicit non-blank
    # override (e.g. a CLI --host argument) wins over the environment.
    def ui_host(env: ENV, override: nil)
      candidate = override.to_s.strip
      return candidate unless candidate.empty?

      host = env["KLIM_UI_HOST"].to_s.strip
      host = env["AUDIT_UI_HOST"].to_s.strip if host.empty?
      host.empty? ? DEFAULT_UI_HOST : host
    end

    # Resolves the Web UI listen port with the same blank-as-unset rule;
    # Integer("") would otherwise crash boot with ArgumentError.
    def ui_port(env: ENV, override: nil)
      candidate = override.to_s.strip
      return candidate unless candidate.empty?

      port = env["KLIM_UI_PORT"].to_s.strip
      port = env["AUDIT_UI_PORT"].to_s.strip if port.empty?
      port.empty? ? DEFAULT_UI_PORT : port
    end

    # Validates a resolved UI listen port before it reaches Integer()/Puma.
    # Port 0 is rejected along with negative and out-of-range values: it is
    # not a usable bind port and the CLI already rejects it. ui_port itself
    # stays a plain string resolver so its pass-through contract is intact.
    def validate_ui_port!(port)
      text = port.to_s.strip
      number = text.match?(/\A\d+\z/) ? Integer(text, 10, exception: false) : nil
      return number if number&.between?(1, 65_535)

      raise ValidationError, "Cannot start UI because --port '#{port}' is invalid. To fix, use a port between 1 and 65535."
    end

    def resolve_home(env = ENV)
      # "" and whitespace are truthy in Ruby but mean "unset" for HOME:
      # File.join("", ".local/share/klim") would resolve to a root-level
      # directory outside the user's data area.
      home = env["HOME"].to_s.strip
      home = env["USERPROFILE"].to_s.strip if home.empty?
      return home unless home.empty?

      Dir.home
    rescue ArgumentError
      nil
    end
  end
end
