# frozen_string_literal: true

require "json"
require "rbconfig"
require "uri"

module AuditManager
  module Web
    module Helpers
      SAFE_HTTP_METHODS = %w[GET HEAD OPTIONS].freeze
      LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1 [::1]].freeze

      def h(text)
        Rack::Utils.escape_html(text.to_s)
      end

      def current_locale
        AuditManager::I18n.locale
      end

      def t(key, **vars)
        AuditManager::I18n.t(key, locale: current_locale, **vars)
      end

      def config
        @config ||= AuditManager::Config.new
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

      def parse_json_or_params
        if request.content_type.to_s.include?("application/json")
          JSON.parse(request.body.read.to_s)
        else
          params
        end
      end

      def handle_draft_request
        content_type :json
        payload = parse_json_or_params
        unless payload.is_a?(Hash)
          status 400
          return JSON.generate({ "ok" => false, "error" => "Request body must be a JSON object." })
        end

        result = yield(payload)
        status(result["ok"] ? 200 : 422)
        JSON.generate(result)
      rescue JSON::ParserError
        status 400
        JSON.generate({ "ok" => false, "error" => "Invalid JSON request body." })
      rescue AuditManager::ValidationError => e
        status 422
        JSON.generate({ "ok" => false, "error" => e.message })
      end

      def status_badge_class(status)
        case status.to_s
        when "ok" then "badge-ok"
        when "error", "invalid_output" then "badge-error"
        when "timeout" then "badge-timeout"
        when "skipped_locked", "skipped_by_handoff", "skipped" then "badge-locked"
        else "badge-neutral"
        end
      end

      def status_label(status)
        key = "status.#{status}"
        translated = t(key)
        translated == key ? status.to_s : translated
      end

      def source_type_label(source_type)
        key = "source_type.#{source_type}"
        translated = t(key)
        translated == key ? source_type.to_s : translated
      end

      def nav_active?(prefix)
        path = request.path_info
        return path == "/" if prefix == "/"

        path == prefix || path.start_with?("#{prefix}/")
      end

      def page_title
        base = "Klim · #{t("brand.subtitle")}"
        @page_title ? "#{@page_title} · #{base}" : base
      end

      def running_job_ids(jobs = job_store.all)
        jobs.each_with_object([]) do |job, list|
          list << job["id"] if inspector.job_running?(job["id"])
        end
      end

      def allowed_report_roots
        # Only server-configured roots grant report access. Job attributes
        # are client-influenced and must never widen this allowlist.
        report_store.allowed_roots
      end

      def resolve_safe_report_path(requested_path)
        report_store.resolve_safe_path(requested_path, allowed_roots: allowed_report_roots)
      end

      def report_url(report_file, raw: false, download: false)
        return nil unless report_file

        query = "file=#{URI.encode_www_form_component(report_file)}"
        query += "&view=raw" if raw
        query += "&download=1" if download
        "/reports?#{query}"
      end

      def format_bytes(bytes)
        n = bytes.to_i
        if n < 1024
          "#{n} B"
        elsif n < 1024 * 1024
          format("%.1f KB", n / 1024.0)
        else
          format("%.1f MB", n / (1024.0 * 1024.0))
        end
      end

      def dashboard_page_url(page_num)
        q = []
        q << "job_id=#{URI.encode_www_form_component(@filter_job_id)}" unless @filter_job_id.to_s.empty?
        q << "status=#{URI.encode_www_form_component(@filter_status)}" unless @filter_status.to_s.empty?
        q << "per_page=#{@per_page}" unless @per_page == 25
        q << "page=#{page_num}" if page_num > 1
        q.empty? ? "/" : "/?#{q.join("&")}"
      end

      def load_job_form_helpers
        @sample_file_script = File.join(settings.root, "examples", "sample_file_audit.sh")
        @saved_scripts = script_store.all
        @saved_prompts = prompt_store.all
        @local_repos = GitInspector.discover_local_repos
        @agents = AgentRegistry.all_with_status
      end

      def spawn_runner(*args, dry_run: false)
        runner_path = File.join(settings.root, "bin", "runner.rb")
        spawn_log = File.join(config.logs_dir, "ui-spawn.log")
        config.ensure_directories!
        LogWriter.rotate_if_needed!(spawn_log)

        env = build_spawn_env(dry_run: dry_run)

        pid = Process.spawn(
          env,
          RbConfig.ruby,
          runner_path,
          *args,
          chdir: settings.root,
          out: [spawn_log, "a"],
          err: [spawn_log, "a"]
        )
        Process.detach(pid)
        pid
      end

      def spawn_chain_runner(chain_id, dry_run: false)
        cli_path = File.join(settings.root, "exe", "klim")
        spawn_log = File.join(config.logs_dir, "ui-spawn.log")
        config.ensure_directories!
        LogWriter.rotate_if_needed!(spawn_log)

        env = build_spawn_env(dry_run: dry_run)

        pid = Process.spawn(
          env,
          RbConfig.ruby,
          cli_path,
          "chains",
          "run",
          chain_id.to_s,
          chdir: settings.root,
          out: [spawn_log, "a"],
          err: [spawn_log, "a"]
        )
        Process.detach(pid)
        pid
      end

      def build_spawn_env(dry_run: false)
        env = AuditManager::ProcessRunner::CONTEXT_UNSET_ENV_KEYS.each_with_object({}) { |key, h| h[key] = nil }
        env["PWD"] = File.expand_path(settings.root)
        env["KLIM_DATA_DIR"] = config.data_dir
        env["AUDIT_DATA_DIR"] = config.data_dir
        # nil unsets the key in the child; leaving it out would inherit an
        # AUDIT_DRY_RUN=1 from the dashboard process into normal runs.
        env["AUDIT_DRY_RUN"] = dry_run ? "1" : nil
        env
      end

      def verify_same_origin!
        return if SAFE_HTTP_METHODS.include?(request.request_method)

        # Fetch Metadata is authoritative when present: only same-origin is
        # trustworthy for a state-changing request. cross-site, same-site,
        # none, and unknown values are rejected rather than falling back to
        # client-supplied Origin/Referer.
        fetch_site = request.env["HTTP_SEC_FETCH_SITE"].to_s.strip.downcase
        unless fetch_site.empty?
          halt_csrf!("Cross-site request blocked.") unless fetch_site == "same-origin"
          return
        end

        origin = request.env["HTTP_ORIGIN"]
        if origin
          halt_csrf!("Cross-origin request blocked.") unless trusted_origin?(origin)
          return
        end

        referer = request.env["HTTP_REFERER"]
        if referer && !referer.empty?
          halt_csrf!("Cross-origin referer blocked.") unless trusted_origin?(referer)
          return
        end

        # No trustworthy signal: fail closed instead of accepting the mutation.
        halt_csrf!("Origin or Referer header required for state-changing requests.")
      end

      def trusted_origin?(raw_url)
        cleaned = raw_url.to_s.strip
        return false if cleaned.empty? || cleaned.downcase == "null"

        uri = URI.parse(cleaned)
        return false if uri.userinfo
        return false unless %w[http https].include?(uri.scheme)
        return false unless uri.scheme.to_s.downcase == request.scheme.to_s.downcase

        req_host = request.host.to_s.downcase
        uri_host = uri.host.to_s.downcase
        same_host = (uri_host == req_host) || (loopback_host?(uri_host) && loopback_host?(req_host))
        same_host && (uri.port == request.port)
      rescue URI::InvalidURIError
        false
      end

      def loopback_host?(host)
        LOOPBACK_HOSTS.include?(host.to_s.downcase)
      end

      def halt_csrf!(message)
        if request.path_info.start_with?("/api/") || request.content_type.to_s.include?("application/json")
          content_type :json
          halt 403, JSON.generate({ "ok" => false, "error" => message })
        else
          halt 403, message
        end
      end
    end
  end
end
