# frozen_string_literal: true

require "json"
require "rbconfig"
require "time"
require "uri"

require_relative "helpers/security_helpers"
require_relative "helpers/formatting_helpers"
require_relative "helpers/url_helpers"
require_relative "helpers/analytics_helpers"
require_relative "helpers/process_helpers"

module AuditManager
  module Web
    module Helpers
      # Compatibility aliases: the canonical constants live in the submodules
      # that use them so each helper file loads standalone.
      SAFE_HTTP_METHODS = SecurityHelpers::SAFE_HTTP_METHODS
      LOOPBACK_HOSTS = SecurityHelpers::LOOPBACK_HOSTS
      MAX_DISPLAY_DURATION_SEC = FormattingHelpers::MAX_DISPLAY_DURATION_SEC
      MAX_JSON_BODY_BYTES = 2 * 1024 * 1024

      include SecurityHelpers
      include FormattingHelpers
      include UrlHelpers
      include AnalyticsHelpers
      include ProcessHelpers

      def current_locale
        AuditManager::I18n.locale
      end

      def t(key, **vars)
        AuditManager::I18n.t(key, locale: current_locale, **vars)
      end

      def config
        @config ||= if settings.respond_to?(:config_factory)
                      factory = settings.config_factory
                      factory.respond_to?(:call) ? factory.call : factory
                    else
                      AuditManager::Config.new
                    end
      end

      def job_store
        @job_store ||= AuditManager::JobStore.new(config)
      end

      def prompt_store
        @prompt_store ||= AuditManager::PromptStore.new(config)
      end

      def script_store
        @script_store ||= AuditManager::ScriptStore.new(config)
      end

      def chain_store
        @chain_store ||= AuditManager::ChainStore.new(config)
      end

      def report_store
        @report_store ||= AuditManager::ReportStore.new(config)
      end

      def chain_drafter
        @chain_drafter ||= AuditManager::ChainDrafter.new(config: config)
      end

      def resource_drafter
        @resource_drafter ||= AuditManager::ResourceDrafter.new(config: config)
      end

      def history_store
        @history_store ||= AuditManager::HistoryStore.new(config)
      end

      def cron_manager
        @cron_manager ||= AuditManager::Scheduler.new(config)
      end

      def inspector
        @inspector ||= AuditManager::SystemInspector.new(config)
      end

      def update_checker
        @update_checker ||= AuditManager::UpdateChecker.new(config)
      end

      def cached_update_status
        @cached_update_status ||= begin
          status = update_checker.cached_status
          update_checker.refresh_async_if_stale! unless settings.test?
          status
        end
      end

      # Rack/Rack::Test turn `?page[]=1` into an Array; calling to_i/path
      # helpers on it raises TypeError. Every scalar param is normalized
      # once in the app's before filter (multi-value `steps` excluded).
      def scalar_param(value)
        case value
        when Array then value.first
        when Hash then nil
        else value
        end
      end

      # True only when `path` is the root itself or lies below it. Inputs are
      # normalized so path prefixes cannot be confused ("/tmp/a" vs
      # "/tmp/ab") and mixed separators do not slip through.
      def path_within_root?(path, root)
        candidate = File.expand_path(path.to_s)
        base = File.expand_path(root.to_s)
        return true if candidate == base

        prefix = base.end_with?(File::SEPARATOR) ? base : "#{base}#{File::SEPARATOR}"
        candidate.start_with?(prefix)
      end

      # ScriptStore returns realpaths while JobStore stores expanded paths.
      # Resolve both (falling back to the expanded path) so a symlinked data
      # dir still matches jobs referencing the same script in views.
      def same_script_path?(stored_path, script_path)
        return false if stored_path.to_s.empty? || script_path.to_s.empty?

        resolved = lambda do |path|
          expanded = File.expand_path(path.to_s)
          File.realpath(expanded)
        rescue StandardError
          expanded
        end
        resolved.call(stored_path) == resolved.call(script_path)
      end

      def parse_json_or_params
        return params unless request.content_type.to_s.include?("application/json")

        io = request.body
        begin
          raw = +"".b
          if io
            # Rack permits short reads, so a single read(MAX + 1) may return
            # only part of a valid body. Accumulate until EOF (nil/empty
            # chunk) or the limit is exceeded, requesting at most the
            # remaining bytes plus one to detect an oversized body. Chunks
            # are forced to binary so appending cannot raise an encoding
            # compatibility error; UTF-8 validation happens below.
            while raw.bytesize <= MAX_JSON_BODY_BYTES
              chunk = io.read(MAX_JSON_BODY_BYTES + 1 - raw.bytesize)
              break if chunk.nil? || chunk.empty?

              raw << chunk.b
            end
          end
          if raw.bytesize > MAX_JSON_BODY_BYTES
            halt 413, json_response(
              {
                "ok" => false,
                "error" => "Cannot parse JSON request body because it exceeds #{MAX_JSON_BODY_BYTES} bytes. To fix, reduce the payload size and retry."
              },
              status: 413
            )
          end

          # Rack hands us raw bytes. JSON.parse accepts invalid UTF-8 inside
          # JSON strings and returns UTF-8-tagged invalid strings that later
          # raise ArgumentError from .strip/regex (HTTP 500). Reject undecodable
          # bodies once here so every JSON route takes the existing 400 path.
          body = raw.to_s.dup.force_encoding(Encoding::UTF_8)
          raise EncodingError, "Invalid UTF-8 in JSON request body." unless body.valid_encoding?

          JSON.parse(body)
        ensure
          io.rewind if io.respond_to?(:rewind)
        end
      end

      def api_request?
        request.path_info.start_with?("/api/") || request.content_type.to_s.include?("application/json")
      end

      def render_error(status, message)
        if api_request?
          halt status, json_response({ "ok" => false, "error" => message }, status: status)
        else
          content_type :text
          halt status, message
        end
      end

      def json_response(payload, status: 200)
        content_type :json
        self.status(status)
        JSON.generate(payload)
      end

      def handle_draft_request
        payload = parse_json_or_params
        unless payload.is_a?(Hash)
          return json_response({ "ok" => false, "error" => "Request body must be a JSON object." }, status: 400)
        end

        result = yield(payload)
        json_response(result, status: result["ok"] ? 200 : 422)
      # ArgumentError covers non-JSON bodies such as NUL bytes that
      # JSON.parse rejects before it can raise JSON::ParserError.
      rescue JSON::ParserError, EncodingError, ArgumentError
        json_response({ "ok" => false, "error" => "Invalid JSON request body." }, status: 400)
      rescue AuditManager::ValidationError => e
        json_response({ "ok" => false, "error" => e.message }, status: 422)
      end

      def allowed_report_roots
        # Only server-configured roots grant report access. Job attributes
        # are client-influenced and must never widen this allowlist.
        report_store.allowed_roots
      end

      def resolve_safe_report_path(requested_path)
        report_store.resolve_safe_path(requested_path, allowed_roots: allowed_report_roots)
      end

      def load_job_form_helpers
        @sample_file_script = File.join(settings.root, "examples", "sample_file_audit.sh")
        @saved_scripts = begin
          script_store.all
        rescue SystemCallError => e
          @error ||= LogSanitizer.sanitize_message(e.message)
          []
        end
        @saved_prompts = prompt_store.all
        @local_repos = GitInspector.discover_local_repos
        @agents = AgentRegistry.all_with_status
      end
    end
  end
end
