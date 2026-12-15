# frozen_string_literal: true

require "ipaddr"
require "json"
require "logger"
require "socket"
require "sinatra/base"
require_relative "../../audit_manager"
require_relative "helpers"
require_relative "routes/dashboard_routes"
require_relative "routes/job_routes"
require_relative "routes/library_routes"
require_relative "routes/chain_routes"
require_relative "routes/api_routes"

module AuditManager
  class DashboardApp < Sinatra::Base
    set :root, File.expand_path("../../..", __dir__)
    set :views, File.join(settings.root, "views")
    set :public_folder, File.join(settings.root, "public")
    set :bind, Platform.ui_host
    set :port, Integer(Platform.ui_port)
    set :server, :puma
    set :protection, except: :json_csrf
    set :show_exceptions, false
    # dump_errors would write the raw multi-line exception and backtrace
    # to rack.errors outside the test env, defeating the sanitized
    # single-line log in the error handler below.
    set :dump_errors, false

    SECURITY_HEADERS = {
      "X-Frame-Options" => "DENY",
      "X-Content-Type-Options" => "nosniff",
      "Referrer-Policy" => "same-origin",
      "Content-Security-Policy" => [
        "default-src 'self'",
        "script-src 'self'",
        "style-src 'self'",
        "img-src 'self' data:",
        "font-src 'self'",
        "connect-src 'self'",
        "object-src 'none'",
        "base-uri 'self'",
        "frame-ancestors 'none'"
      ].join("; ")
    }.freeze

    # Cap sanitized log messages so a huge exception message cannot flood
    # the local server log with one unbounded line.
    LOG_MESSAGE_MAX_CHARS = 1000

    # Sinatra serves static files (public/) before `before` filters run, so
    # the filter-set headers never reached /app.js or /style.css. Applying
    # the same headers to static responses keeps the coverage claim complete.
    set :static_headers, SECURITY_HEADERS

    # Reject non-loopback Host headers when bound to loopback. Under DNS
    # rebinding the Host header is attacker-controlled, so the same-origin
    # Origin check in Web::Helpers (which compares against request.host)
    # can be satisfied by a rebinding page. Sinatra's HostAuthorization
    # middleware runs before routing (including static files) and checks
    # both the raw Host and any forwarded host. Intentional non-loopback
    # binds (0.0.0.0, a LAN address, ...) keep permitting every host.
    set :host_authorization, ->() do
      if DashboardApp.loopback_bind?(bind)
        {
          permitted_hosts: [
            "localhost",
            ".localhost",
            "127.0.0.1",
            "[::1]",
            IPAddr.new("127.0.0.0/8"),
            IPAddr.new("::1/128")
          ]
        }
      else
        {}
      end
    end

    def self.loopback_bind?(value)
      host = value.to_s.strip.downcase.sub(/\A\[/, "").sub(/\]\z/, "").sub(/\.\z/, "")
      return true if %w[127.0.0.1 localhost ::1].include?(host)

      begin
        return true if IPAddr.new(host).loopback?
      rescue IPAddr::InvalidAddressError
        # IPAddr rejects shorthand loopback spellings (127.1, 2130706433,
        # 0x7f000001, ...) that Puma/getaddrinfo accept; fall through to
        # Addrinfo so such binds keep host authorization on instead of
        # silently permitting every Host header.
      end
      Addrinfo.getaddrinfo(host, nil, nil, :SOCK_STREAM).any? { |ai| IPAddr.new(ai.ip_address).loopback? }
    rescue SocketError, IPAddr::InvalidAddressError
      false
    end

    # Exception messages can embed newlines (e.g. multi-line git stderr)
    # and other control characters, including ANSI/OSC escape sequences
    # from attacker-influenced paths or tool output. Normalize to UTF-8
    # first (the \p{Cc} match below raises on non-UTF-8 encodings), strip
    # whole escape sequences, then collapse CR/LF and Unicode line
    # separators to a single space so one error stays one log line and
    # cannot inject fake log entries. Remaining C0/C1/DEL controls are
    # removed (tab becomes a space), and overlong messages are truncated
    # with an ellipsis. The caller-owned "Class: message" prefix shape
    # is outside this method and therefore unaffected. Escape-sequence
    # quantifiers are possessive so crafted ESC[000... input cannot
    # trigger polynomial backtracking.
    def self.sanitize_log_message(message)
      text = message.to_s
      begin
        # Encode before scrubbing: scrub raises on truncated UTF-16/32
        # input, while encode with replacement handles it.
        sanitized = text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: " ").scrub(" ")
      rescue EncodingError
        sanitized = text.dup.force_encoding(Encoding::UTF_8).scrub(" ")
      end
      sanitized = sanitized.gsub(/\x1B(?:\[[0-?]*+[ -\/]*+[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)?|[ -\/]*+[0-~])/, "")
      sanitized = sanitized.gsub(/[\r\n\u0085\u2028\u2029]+/, " ")
      sanitized = sanitized.gsub(/[\p{Cc}]/) { |char| char == "\t" ? " " : "" }
      return sanitized if sanitized.length <= LOG_MESSAGE_MAX_CHARS

      "#{sanitized[0, LOG_MESSAGE_MAX_CHARS - 3]}..."
    end

    # Sinatra::Base defaults :logging to false, which installs a FATAL-level
    # null logger as rack.logger and silently drops logger.error calls.
    # Bind a fresh ERROR-level logger to this request's rack.errors instead
    # (the same device Sinatra's own Logger middleware uses) so unhandled
    # errors reach the server log, without enabling Sinatra's per-request
    # CommonLogger access log. A fresh logger per call avoids capturing a
    # previous request's rack.errors through the dup'd request instance.
    # Fail-safe outside a request lifecycle and for exotic rack.errors
    # devices: Logger only accepts a device responding to both #write and
    # #close (anything else is treated as a filename), so fall back to
    # $stderr instead of raising and masking the original 500.
    def logger
      errors = request&.env&.[]("rack.errors")
      device = errors.respond_to?(:write) && errors.respond_to?(:close) ? errors : $stderr
      ::Logger.new(device, level: ::Logger::ERROR)
    rescue StandardError
      begin
        ::Logger.new($stderr, level: ::Logger::ERROR)
      rescue StandardError
        # Last resort (e.g. $stderr itself lacks #close): a null logger
        # drops the line instead of raising and masking the 500.
        ::Logger.new(nil, level: ::Logger::ERROR)
      end
    end

    helpers Web::Helpers

    before do
      headers(SECURITY_HEADERS)
      verify_same_origin!
      requested = AuditManager::I18n.normalize_locale(params["lang"])
      if requested
        response.set_cookie("klim_lang", value: requested, path: "/", same_site: :lax)
      end
      resolved = requested ||
                 AuditManager::I18n.normalize_locale(request.cookies["klim_lang"]) ||
                 AuditManager::I18n.normalize_locale(ENV["KLIM_LANG"]) ||
                 AuditManager::I18n.detect_from_accept_language(request.env["HTTP_ACCEPT_LANGUAGE"]) ||
                 AuditManager::I18n::DEFAULT_LOCALE
      AuditManager::I18n.locale = resolved
      config.bootstrap!
    end

    after do
      AuditManager::I18n.locale = nil
    end

    register Web::Routes::Dashboard
    register Web::Routes::Jobs
    register Web::Routes::Library
    register Web::Routes::Chains
    register Web::Routes::API

    not_found do
      existing = Array(response.body).join
      next existing unless existing.strip.empty?

      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Not found." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>404</title>" \
          "<link rel=\"stylesheet\" href=\"/style.css\"></head>" \
          "<body class=\"error-page\"><h1>404</h1><p>Not found.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end

    error do
      # Log server-side; the response stays generic so internals never leak.
      handled_error = env["sinatra.error"]
      begin
        # Logging must never mask the generic 500: a #message that raises
        # or a logger whose write raises would otherwise replace it.
        logger.error("Unhandled error: #{handled_error.class}: #{DashboardApp.sanitize_log_message(handled_error.message)}") if handled_error
      rescue StandardError
        # Drop the log line on failure.
      end

      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Internal server error." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>500</title>" \
          "<link rel=\"stylesheet\" href=\"/style.css\"></head>" \
          "<body class=\"error-page\"><h1>500</h1><p>Internal server error.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end
  end
end
