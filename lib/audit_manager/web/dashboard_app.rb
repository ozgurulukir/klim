# frozen_string_literal: true

require "ipaddr"
require "logger"
require "socket"
require "sinatra/base"
require_relative "../../audit_manager"
require_relative "helpers"
require_relative "log_parser"
require_relative "middleware/request_context"
require_relative "middleware/security_headers"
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
    resolved_port = Platform.ui_port
    Platform.validate_ui_port!(resolved_port)
    set :port, Integer(resolved_port, 10)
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
    LOG_MESSAGE_MAX_CHARS = LogSanitizer::MAX_CHARS

    # Sinatra serves static files (public/) before `before` filters run, so
    # the filter-set headers never reached /app.js or /style.css. Applying
    # the same headers to static responses keeps the coverage claim complete.
    set :static_headers, SECURITY_HEADERS
    use Web::Middleware::RequestContext
    use Web::Middleware::SecurityHeaders, headers: SECURITY_HEADERS

    # Reject non-loopback Host headers when bound to loopback. Under DNS
    # rebinding the Host header is attacker-controlled, so the same-origin
    # Origin check in Web::Helpers (which compares against request.host)
    # can be satisfied by a rebinding page. Sinatra's HostAuthorization
    # middleware runs before routing (including static files) and checks
    # both the raw Host and any forwarded host. Intentional non-loopback
    # binds (0.0.0.0, a LAN address, ...) keep permitting every host.
    set :host_authorization, lambda {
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
    }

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

    # Delegates to LogSanitizer (lib/audit_manager/log_sanitizer.rb) for
    # the full rules: UTF-8 normalization, escape-sequence stripping,
    # CR/LF collapsing, control and bidi stripping, and truncation. The
    # caller-owned "Class: message" prefix shape is outside this method
    # and therefore unaffected.
    def self.sanitize_log_message(message)
      LogSanitizer.sanitize_message(message)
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

    @bootstrap_mutex = Mutex.new
    @bootstrapped_data_dir = nil

    def self.inherited(subclass)
      super
      subclass.instance_variable_set(:@bootstrap_mutex, Mutex.new)
      subclass.instance_variable_set(:@bootstrapped_data_dir, nil)
    end

    # Sinatra::Base already defines .build(app) to wrap a Rack instance in
    # middleware; forward positional calls to super while zero-arg keyword
    # calls act as an isolated app-class factory.
    def self.build(*args, config: nil, env: ENV, **overrides, &)
      return super(*args, &) unless args.empty?

      Class.new(self) do
        set :config_factory, -> { config || AuditManager::Config.new(env: env) }
        overrides.each { |key, value| set key, value }
      end
    end

    def self.ensure_bootstrapped!(config)
      target = config.data_dir
      return if @bootstrapped_data_dir == target && Dir.exist?(target)

      @bootstrap_mutex.synchronize do
        return if @bootstrapped_data_dir == target && Dir.exist?(target)

        config.bootstrap!
        @bootstrapped_data_dir = target
      end
    end

    helpers Web::Helpers

    before do
      verify_same_origin!
      reject_invalid_param_encoding!
      # Normalize array-shaped query params after UTF-8 validation so invalid
      # bytes in nested params (page[]=%FF, foo[bar]=%FF, foo[%FF]=val) are
      # rejected with 400 before scalar_param drops them.
      params.each do |key, value|
        # Chain step IDs and report bulk-delete checkboxes are multi-value fields.
        next if %w[steps report_files].include?(key)

        params[key] = scalar_param(value) if value.is_a?(Array) || value.is_a?(Hash)
      end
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
      self.class.ensure_bootstrapped!(config)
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

      if api_request?
        json_response({ "ok" => false, "error" => "Not found." }, status: 404)
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>404</title>" \
          "<link rel=\"stylesheet\" href=\"/style.css\"></head>" \
          "<body class=\"error-page\"><h1>404</h1><p>Not found.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end

    error JSON::ParserError, EncodingError do
      render_error(400, "Invalid JSON request body.")
    end

    error AuditManager::JobLockedError do
      render_error(409, env["sinatra.error"].message)
    end

    error do
      # Log server-side; the response stays generic so internals never leak.
      handled_error = env["sinatra.error"]
      begin
        # Logging must never mask the generic 500: a #message that raises
        # or a logger whose write raises would otherwise replace it.
        if handled_error
          req_id = env["klim.request_id"]
          prefix = req_id ? "req_id=#{req_id} " : ""
          logger.error("#{prefix}Unhandled error: #{handled_error.class}: #{DashboardApp.sanitize_log_message(handled_error.message)}")
        end
      rescue StandardError
        # Drop the log line on failure.
      end

      if api_request?
        json_response({ "ok" => false, "error" => "Internal server error." }, status: 500)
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
