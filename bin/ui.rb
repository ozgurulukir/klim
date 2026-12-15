#!/usr/bin/env ruby
# frozen_string_literal: true

require "pathname"
require "rbconfig"
require "uri"
require "sinatra/base"
require_relative "../lib/audit_manager"

module AuditManager
  class DashboardApp < Sinatra::Base
    set :root, File.expand_path("..", __dir__)
    set :views, File.join(settings.root, "views")
    set :public_folder, File.join(settings.root, "public")
    set :bind, ENV["KLIM_UI_HOST"] || ENV.fetch("AUDIT_UI_HOST", "127.0.0.1")
    set :port, Integer(ENV["KLIM_UI_PORT"] || ENV.fetch("AUDIT_UI_PORT", "4567"))
    set :server, :puma
    set :protection, except: :json_csrf
    set :show_exceptions, false

    SAFE_HTTP_METHODS = %w[GET HEAD OPTIONS].freeze
    LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1 [::1]].freeze
    SECURITY_HEADERS = {
      "X-Frame-Options" => "DENY",
      "X-Content-Type-Options" => "nosniff",
      "Referrer-Policy" => "same-origin",
      "Content-Security-Policy" => [
        "default-src 'self'",
        "script-src 'self' 'unsafe-inline'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data:",
        "font-src 'self'",
        "connect-src 'self'",
        "object-src 'none'",
        "base-uri 'self'",
        "frame-ancestors 'none'"
      ].join("; ")
    }.freeze

    helpers do
      def h(text)
        Rack::Utils.escape_html(text.to_s)
      end

      def js_str(text)
        Rack::Utils.escape_html(JSON.generate(text.to_s))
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

      def chain_drafter
        @chain_drafter ||= AuditManager::ChainDrafter.new(config: config)
      end

      def resource_drafter
        @resource_drafter ||= AuditManager::ResourceDrafter.new(config: config)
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

      def history_store
        @history_store ||= AuditManager::HistoryStore.new(config)
      end

      def cron_manager
        @cron_manager ||= AuditManager::CronManager.new(config)
      end

      def inspector
        @inspector ||= AuditManager::SystemInspector.new(config)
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
        roots = [config.reports_dir] + job_store.all.map { |j| j["report_dir"].to_s }
        roots.uniq.filter_map do |dir|
          next if dir.empty? || !Dir.exist?(dir)

          File.realpath(dir)
        rescue SystemCallError
          nil
        end
      end

      def resolve_safe_report_path(requested_path)
        return nil if requested_path.to_s.strip.empty?

        candidate =
          if Pathname.new(requested_path).absolute?
            requested_path
          else
            File.join(config.reports_dir, requested_path)
          end

        return nil unless File.file?(candidate)

        real = File.realpath(candidate)
        return nil unless real.end_with?(".md", ".err.log")

        permitted = allowed_report_roots.any? do |root|
          real.start_with?("#{root}#{File::SEPARATOR}")
        end
        permitted ? real : nil
      rescue SystemCallError, ArgumentError
        nil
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

        env = { "KLIM_DATA_DIR" => config.data_dir, "AUDIT_DATA_DIR" => config.data_dir }
        env["AUDIT_DRY_RUN"] = "1" if dry_run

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

        env = { "KLIM_DATA_DIR" => config.data_dir, "AUDIT_DATA_DIR" => config.data_dir }
        env["AUDIT_DRY_RUN"] = "1" if dry_run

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

      def verify_same_origin!
        return if SAFE_HTTP_METHODS.include?(request.request_method)

        fetch_site = request.env["HTTP_SEC_FETCH_SITE"].to_s.strip.downcase
        halt_csrf!("Cross-site request blocked.") if %w[cross-site same-site].include?(fetch_site)

        origin = request.env["HTTP_ORIGIN"]
        if origin
          halt_csrf!("Cross-origin request blocked.") unless trusted_origin?(origin)
          return
        end

        referer = request.env["HTTP_REFERER"]
        return if referer.nil? || referer.empty?

        halt_csrf!("Cross-origin referer blocked.") unless trusted_origin?(referer)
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

    get "/lang/:locale" do
      loc = AuditManager::I18n.normalize_locale(params["locale"]) || AuditManager::I18n::DEFAULT_LOCALE
      response.set_cookie("klim_lang", value: loc, path: "/", same_site: :lax)
      ref = request.referer.to_s
      target =
        if !ref.empty?
          uri = URI.parse(ref)
          safe_path = uri.path.to_s
          if safe_path.start_with?("/") && !safe_path.start_with?("//")
            uri.query ? "#{safe_path}?#{uri.query}" : safe_path
          else
            "/"
          end
        else
          "/"
        end
      redirect target
    rescue URI::InvalidURIError
      redirect "/"
    end

    get "/" do
      @page_title = t("ui.dashboard.title")
      @jobs = job_store.all
      @running_ids = running_job_ids(@jobs)
      all_runs = history_store.all
      @summary = history_store.summary(all_runs)

      @filter_job_id = params["job_id"].to_s.strip
      @filter_status = params["status"].to_s.strip

      filtered = all_runs
      filtered = filtered.select { |r| r["job_id"] == @filter_job_id } unless @filter_job_id.empty?
      filtered = filtered.select { |r| r["status"] == @filter_status } unless @filter_status.empty?

      @per_page = [25, 50, 100].include?(params["per_page"].to_i) ? params["per_page"].to_i : 25
      @total_filtered_runs = filtered.size
      @total_pages = [(@total_filtered_runs.to_f / @per_page).ceil, 1].max
      @page = [[params["page"].to_i, 1].max, @total_pages].min
      offset = (@page - 1) * @per_page
      @runs = filtered.slice(offset, @per_page) || []

      @notice = params["notice"]
      @error = params["error"]
      erb :dashboard
    end

    get "/health" do
      content_type :json
      JSON.generate({ status: "ok", jobs_count: job_store.all.size })
    end

    get "/api/status" do
      content_type :json
      jobs = job_store.all
      runs = history_store.all
      JSON.generate(
        {
          running_job_ids: running_job_ids(jobs),
          total_runs: runs.size,
          last_run_at: runs.first&.dig("timestamp")
        }
      )
    end

    get "/jobs/new" do
      @page_title = t("ui.jobs.new_title")
      @creating = true
      @prefill_intent = params["intent"].to_s.strip
      load_job_form_helpers

      clone_source = params["clone_from"].to_s.strip.empty? ? nil : job_store.find(params["clone_from"].to_s.strip)
      selected_prompt = params["prompt_id"].to_s.strip.empty? ? nil : prompt_store.find(params["prompt_id"].to_s.strip)
      requested_agent = params["agent_type"].to_s.strip
      requested_agent = nil unless AgentRegistry::ALLOWED_IDS.include?(requested_agent)

      if clone_source
        @job = clone_source.merge(
          "id" => "",
          "name" => "#{clone_source["name"]} (#{t("ui.jobs.copy_suffix")})"
        )
        @inline_script =
          if clone_source["source_type"] == "inline"
            job_store.read_inline_script(clone_source["id"])
          else
            config.default_inline_script
          end
      else
        agent_type = requested_agent || config.default_agent_type
        agent_bin = requested_agent ? AgentRegistry.default_bin_for(agent_type) : config.default_agent_bin
        @job = {
          "id" => "",
          "name" => "",
          "enabled" => true,
          "repo_dir" => config.root_dir,
          "workspace_mode" => "read_only",
          "agent_type" => agent_type,
          "agent_bin" => agent_bin,
          "agent_model" => "",
          "agent_args" => "",
          "agy_bin" => agent_bin,
          "audit_prompt" => selected_prompt ? selected_prompt["content"] : config.default_audit_prompt,
          "source_type" => "prompt",
          "script_path" => "",
          "timeout_sec" => Config::DEFAULT_TIMEOUT_SEC,
          "report_dir" => config.reports_dir,
          "cron_expr" => Config::DEFAULT_CRON_EXPR
        }
        @inline_script = config.default_inline_script
      end
      @error = nil
      erb :job_form
    end

    post "/jobs" do
      begin
        job = job_store.save(params, inline_script: params["inline_script"], creating: true)
        redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_created", name: job["name"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.jobs.new_title")
        @creating = true
        load_job_form_helpers
        @job = params
        @inline_script = params["inline_script"].to_s
        @error = e.message
        status 422
        erb :job_form
      end
    end

    post "/jobs/run-all" do
      enabled_count = job_store.enabled_jobs.size
      if enabled_count.zero?
        redirect "/?error=#{URI.encode_www_form_component(t("ui.jobs.error_no_enabled"))}"
      end

      dry_run = params["dry_run"] == "1"
      pid = spawn_runner(dry_run: dry_run)
      mode = dry_run ? " (dry-run)" : ""
      redirect "/?notice=#{URI.encode_www_form_component("#{t("ui.jobs.notice_started_all")} (#{enabled_count}#{mode}, PID #{pid})")}"
    end

    get "/jobs/:id/edit" do
      @job = job_store.find(params["id"])
      halt 404, t("ui.errors.job_not_found") unless @job

      @page_title = t("ui.jobs.edit_title", name: @job["name"])
      @creating = false
      load_job_form_helpers
      @inline_script =
        if @job["source_type"] == "inline"
          job_store.read_inline_script(@job["id"])
        else
          config.default_inline_script
        end
      @error = nil
      erb :job_form
    end

    post "/jobs/:id" do
      existing = job_store.find(params["id"])
      halt 404, t("ui.errors.job_not_found") unless existing

      begin
        merged = params.merge("id" => existing["id"])
        job = job_store.save(merged, inline_script: params["inline_script"], creating: false)
        redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_updated", name: job["name"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.jobs.edit_title", name: existing["name"])
        @creating = false
        load_job_form_helpers
        @job = params.merge("id" => existing["id"])
        @inline_script = params["inline_script"].to_s
        @error = e.message
        status 422
        erb :job_form
      end
    end

    post "/jobs/:id/toggle" do
      job = job_store.toggle_enabled!(params["id"])
      halt 404, t("ui.errors.job_not_found") unless job

      state = job["enabled"] ? t("status.enabled") : t("status.paused")
      redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_toggled", name: job["name"], state: state))}"
    end

    post "/jobs/:id/delete" do
      deleted = job_store.delete(params["id"])
      halt 404, t("ui.errors.job_not_found") unless deleted

      redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_deleted", id: params["id"]))}"
    end

    post "/jobs/:id/run" do
      job = job_store.find(params["id"])
      halt 404, t("ui.errors.job_not_found") unless job

      dry_run = params["dry_run"] == "1"
      pid = spawn_runner(job["id"], dry_run: dry_run)
      mode = dry_run ? " [dry-run]" : ""

      redirect "/?notice=#{URI.encode_www_form_component("#{t("ui.jobs.notice_started", name: job["name"])}#{mode} (PID #{pid})")}"
    end

    get "/reports" do
      if params["file"].to_s.strip.empty?
        @page_title = t("ui.reports.title")
        @jobs = job_store.all
        all_reports = inspector.list_reports(allowed_report_roots, jobs: @jobs, runs: history_store.all)

        @reports_total = all_reports.size
        @reports_total_bytes = all_reports.sum { |r| r["size"].to_i }
        @reports_with_errors = all_reports.count { |r| !r["err_log"].nil? }
        @latest_report_mtime = all_reports.first&.dig("mtime")

        @filter_job_id = params["job_id"].to_s.strip
        @filter_query = params["q"].to_s.strip

        filtered = all_reports
        filtered = filtered.select { |r| r["job_id"] == @filter_job_id } unless @filter_job_id.empty?
        unless @filter_query.empty?
          needle = @filter_query.downcase
          filtered = filtered.select do |r|
            r["filename"].to_s.downcase.include?(needle) ||
              r["job_id"].to_s.downcase.include?(needle) ||
              r["job_name"].to_s.downcase.include?(needle)
          end
        end

        @reports = filtered
        @notice = params["notice"]
        @error = params["error"]
        return erb :reports
      end

      safe_path = resolve_safe_report_path(params["file"])
      halt 403, t("ui.errors.report_forbidden") unless safe_path

      content = File.read(safe_path)
      if params["download"] == "1"
        safe_filename = File.basename(safe_path).gsub(/[^A-Za-z0-9._-]/, "_")
        content_type "text/markdown; charset=utf-8"
        headers "Content-Disposition" => "attachment; filename=\"#{safe_filename}\""
        return content
      end

      if params["view"] == "raw" || safe_path.end_with?(".err.log")
        content_type "text/plain; charset=utf-8"
        return content
      end

      @report_path = safe_path
      @report_name = File.basename(safe_path)
      @page_title = @report_name
      @report_size = File.size(safe_path)
      @report_mtime = File.mtime(safe_path).iso8601
      @raw_url = report_url(safe_path, raw: true)
      @download_url = report_url(safe_path, download: true)
      err_candidate = inspector.err_log_for_report(safe_path)
      @err_url = err_candidate ? report_url(err_candidate, raw: true) : nil
      @rendered_html = MarkdownRenderer.render(content)
      erb :report
    end

    post "/reports/delete" do
      safe_path = resolve_safe_report_path(params["file"])
      halt 403, t("ui.errors.report_forbidden") unless safe_path

      name = File.basename(safe_path)
      if inspector.delete_report!(safe_path)
        redirect "/reports?notice=#{URI.encode_www_form_component(t("ui.reports.notice_deleted", name: name))}"
      else
        redirect "/reports?error=#{URI.encode_www_form_component(t("ui.errors.report_delete_failed"))}"
      end
    end

    get "/system" do
      @page_title = t("ui.system.title")
      @doctor = inspector.doctor_report(scheduler: cron_manager)
      @agents = @doctor["agents"]
      erb :system
    end

    get "/cron" do
      @page_title = t("ui.cron.title", backend: cron_manager.backend)
      @preview = cron_manager.preview
      @current = cron_manager.current_user_crontab
      @cron_installed = @current[:ok] && (
        @current[:content].include?("BEGIN KLIM MANAGED BLOCK") ||
        @current[:content].include?("BEGIN AGY-AUDIT-MANAGER") ||
        @current[:content].include?("io.klim.") ||
        @current[:content].include?("\\Klim\\")
      )
      @notice = params["notice"]
      @error = params["error"]
      erb :cron
    end

    post "/cron/install" do
      res = cron_manager.install!
      if res[:ok]
        redirect "/cron?notice=#{URI.encode_www_form_component(t("ui.cron.notice_installed", backend: cron_manager.backend))}"
      else
        msg = res[:stderr].to_s.strip
        msg = t("ui.cron.error_install", code: res[:exit_code]) if msg.empty?
        redirect "/cron?error=#{URI.encode_www_form_component(msg)}"
      end
    end

    post "/cron/remove" do
      res = cron_manager.remove!
      if res[:ok]
        redirect "/cron?notice=#{URI.encode_www_form_component(t("ui.cron.notice_removed"))}"
      else
        msg = res[:stderr].to_s.strip
        msg = t("ui.cron.error_remove", code: res[:exit_code]) if msg.empty?
        redirect "/cron?error=#{URI.encode_www_form_component(msg)}"
      end
    end

    get "/logs" do
      @page_title = t("ui.logs.title")
      @ui_log = inspector.read_log("ui-spawn")
      @cron_log = inspector.read_log("cron")
      @notice = params["notice"]
      @error = params["error"]
      erb :logs
    end

    post "/logs/:key/clear" do
      halt 404, t("ui.errors.log_not_found") unless inspector.clear_log!(params["key"])

      redirect "/logs?notice=#{URI.encode_www_form_component(t("ui.logs.notice_cleared", key: params["key"]))}"
    end

    get "/prompts" do
      @page_title = t("ui.prompts.title")
      @prompts = prompt_store.all
      @notice = params["notice"]
      @error = params["error"]
      erb :prompts
    end

    get "/prompts/new" do
      @page_title = t("ui.prompts.new_title")
      @creating = true
      @agents = AgentRegistry.all_with_status
      @prefill_intent = params["intent"].to_s.strip
      @prompt = { "id" => "", "title" => "", "description" => "", "content" => "" }
      @error = nil
      erb :prompt_form
    end

    post "/prompts" do
      begin
        saved = prompt_store.save(params, creating: true)
        redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_created", title: saved["title"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.prompts.new_title")
        @creating = true
        @prompt = {
          "id" => params["id"].to_s,
          "title" => params["title"].to_s,
          "description" => params["description"].to_s,
          "content" => params["content"].to_s
        }
        @error = e.message
        status 422
        erb :prompt_form
      end
    end

    get "/prompts/:id/edit" do
      @prompt = prompt_store.find(params["id"])
      halt 404, t("ui.errors.prompt_not_found") unless @prompt

      @page_title = t("ui.prompts.edit_title", title: @prompt["title"])
      @creating = false
      @error = nil
      erb :prompt_form
    end

    post "/prompts/:id" do
      existing = prompt_store.find(params["id"])
      halt 404, t("ui.errors.prompt_not_found") unless existing

      begin
        merged = params.merge("id" => existing["id"])
        saved = prompt_store.save(merged, creating: false)
        redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_updated", title: saved["title"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.prompts.edit_title", title: existing["title"])
        @creating = false
        @prompt = {
          "id" => existing["id"],
          "title" => params["title"].to_s,
          "description" => params["description"].to_s,
          "content" => params["content"].to_s
        }
        @error = e.message
        status 422
        erb :prompt_form
      end
    end

    post "/prompts/:id/delete" do
      deleted = begin
        prompt_store.delete(params["id"])
      rescue AuditManager::ValidationError
        false
      end
      halt 404, t("ui.errors.prompt_not_found") unless deleted

      redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_deleted", id: params["id"]))}"
    end

    get "/api/prompts" do
      content_type :json
      JSON.generate(prompt_store.all)
    end

    get "/scripts" do
      @page_title = t("ui.scripts.title")
      @scripts = script_store.all
      @jobs = job_store.all
      @notice = params["notice"]
      @error = params["error"]
      erb :scripts
    end

    get "/scripts/new" do
      @page_title = t("ui.scripts.new_title")
      @creating = true
      @agents = AgentRegistry.all_with_status
      @prefill_intent = params["intent"].to_s.strip
      @templates = script_store.templates
      @script = { "name" => "", "content" => @templates["agy_readonly"] }
      @error = nil
      erb :script_form
    end

    post "/scripts" do
      begin
        saved = script_store.save(params["name"].to_s.strip, params["content"], creating: true)
        redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_created", name: saved["filename"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.scripts.new_title")
        @creating = true
        @templates = script_store.templates
        @script = { "name" => params["name"].to_s, "content" => params["content"].to_s }
        @error = e.message
        status 422
        erb :script_form
      end
    end

    get "/scripts/:name/edit" do
      begin
        @script = script_store.find(params["name"])
      rescue AuditManager::ValidationError
        @script = nil
      end
      halt 404, t("ui.errors.script_not_found") unless @script

      @page_title = t("ui.scripts.edit_title", name: @script["filename"] || "#{@script["name"]}#{config.default_script_ext}")
      @creating = false
      @templates = script_store.templates
      @error = nil
      erb :script_form
    end

    post "/scripts/:name" do
      existing = begin
        script_store.find(params["name"])
      rescue AuditManager::ValidationError
        nil
      end
      halt 404, t("ui.errors.script_not_found") unless existing

      begin
        saved = script_store.save(existing["name"], params["content"], creating: false)
        redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_updated", name: saved["filename"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.scripts.edit_title", name: existing["filename"] || "#{existing["name"]}#{config.default_script_ext}")
        @creating = false
        @templates = script_store.templates
        @script = { "name" => existing["name"], "filename" => existing["filename"], "content" => params["content"].to_s }
        @error = e.message
        status 422
        erb :script_form
      end
    end

    post "/scripts/:name/delete" do
      deleted = begin
        script_store.delete(params["name"])
      rescue AuditManager::ValidationError
        false
      end
      halt 404, t("ui.errors.script_not_found") unless deleted

      redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_deleted", name: "#{params["name"]}#{config.default_script_ext}"))}"
    end

    get "/chains" do
      @page_title = t("ui.chains.page_title")
      @chains = chain_store.all
      @jobs_by_id = job_store.all.each_with_object({}) { |j, h| h[j["id"]] = j }
      @latest_runs = @chains.each_with_object({}) { |c, h| h[c["id"]] = chain_store.latest_run(c["id"]) }
      @notice = params["notice"]
      erb :chains
    end

    get "/chains/new" do
      @page_title = t("ui.chains.new_title")
      @creating = true
      @jobs = job_store.all
      @agents = AgentRegistry.all_with_status
      @prefill_intent = params["intent"].to_s.strip
      @chain = {
        "id" => "",
        "name" => "",
        "description" => "",
        "enabled" => true,
        "steps" => [],
        "cron_expr" => "",
        "stop_on_error" => true,
        "handoff_mode" => "best_effort"
      }
      @error = nil
      erb :chain_form
    end

    post "/chains" do
      begin
        attrs = {
          "id" => params["id"],
          "name" => params["name"],
          "description" => params["description"],
          "enabled" => params["enabled"] == "on",
          "steps" => Array(params["steps"]).reject(&:empty?),
          "cron_expr" => params["cron_expr"],
          "stop_on_error" => params["stop_on_error"] == "on",
          "handoff_mode" => params["handoff_mode"]
        }
        saved = chain_store.save(attrs, creating: true)
        redirect "/chains?notice=#{URI.encode_www_form_component(t("ui.chains.notice_created", name: saved["name"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.chains.new_title")
        @creating = true
        @jobs = job_store.all
        @agents = AgentRegistry.all_with_status
        @chain = {
          "id" => params["id"].to_s,
          "name" => params["name"].to_s,
          "description" => params["description"].to_s,
          "enabled" => params["enabled"] == "on",
          "steps" => Array(params["steps"]).reject(&:empty?),
          "cron_expr" => params["cron_expr"].to_s,
          "stop_on_error" => params["stop_on_error"] == "on",
          "handoff_mode" => params["handoff_mode"].to_s
        }
        @error = e.message
        status 422
        erb :chain_form
      end
    end

    get "/chains/:id/edit" do
      @chain = chain_store.find(params["id"])
      halt 404, t("ui.errors.chain_not_found") unless @chain

      @page_title = t("ui.chains.edit_title", name: @chain["name"])
      @creating = false
      @jobs = job_store.all
      @agents = AgentRegistry.all_with_status
      @error = nil
      erb :chain_form
    end

    post "/chains/:id" do
      existing = chain_store.find(params["id"])
      halt 404, t("ui.errors.chain_not_found") unless existing

      begin
        attrs = {
          "id" => existing["id"],
          "name" => params["name"],
          "description" => params["description"],
          "enabled" => params["enabled"] == "on",
          "steps" => Array(params["steps"]).reject(&:empty?),
          "cron_expr" => params["cron_expr"],
          "stop_on_error" => params["stop_on_error"] == "on",
          "handoff_mode" => params["handoff_mode"]
        }
        saved = chain_store.save(attrs, creating: false)
        redirect "/chains?notice=#{URI.encode_www_form_component(t("ui.chains.notice_updated", name: saved["name"]))}"
      rescue AuditManager::ValidationError => e
        @page_title = t("ui.chains.edit_title", name: existing["name"])
        @creating = false
        @jobs = job_store.all
        @agents = AgentRegistry.all_with_status
        @chain = {
          "id" => existing["id"],
          "name" => params["name"].to_s,
          "description" => params["description"].to_s,
          "enabled" => params["enabled"] == "on",
          "steps" => Array(params["steps"]).reject(&:empty?),
          "cron_expr" => params["cron_expr"].to_s,
          "stop_on_error" => params["stop_on_error"] == "on",
          "handoff_mode" => params["handoff_mode"].to_s
        }
        @error = e.message
        status 422
        erb :chain_form
      end
    end

    post "/chains/:id/run" do
      chain = chain_store.find(params["id"])
      halt 404, t("ui.errors.chain_not_found") unless chain

      dry_run = params["dry_run"] == "1"
      pid = spawn_chain_runner(chain["id"], dry_run: dry_run)
      key = dry_run ? "ui.chains.notice_dry_run_started" : "ui.chains.notice_run_started"
      redirect "/chains?notice=#{URI.encode_www_form_component(t(key, name: chain["name"], pid: pid))}"
    end

    post "/chains/:id/toggle" do
      chain = chain_store.toggle_enabled!(params["id"])
      halt 404, t("ui.errors.chain_not_found") unless chain

      key = chain["enabled"] ? "ui.chains.notice_enabled" : "ui.chains.notice_paused"
      redirect "/chains?notice=#{URI.encode_www_form_component(t(key, name: chain["name"]))}"
    end

    post "/chains/:id/delete" do
      deleted = begin
        chain_store.delete(params["id"])
      rescue AuditManager::ValidationError
        false
      end
      halt 404, t("ui.errors.chain_not_found") unless deleted

      redirect "/chains?notice=#{URI.encode_www_form_component(t("ui.chains.notice_deleted", id: params["id"]))}"
    end

    get "/chains/:id/runs" do
      @chain = chain_store.find(params["id"])
      halt 404, t("ui.errors.chain_not_found") unless @chain

      @runs = chain_store.list_runs(@chain["id"], limit: 30)
      @selected_run =
        if params["run_id"] && !params["run_id"].to_s.strip.empty?
          chain_store.read_run(@chain["id"], params["run_id"])
        else
          @runs.first
        end
      @page_title = t("ui.chains.runs_title", name: @chain["name"])
      erb :chain_run
    end

    post "/api/jobs" do
      content_type :json
      payload =
        if request.content_type.to_s.include?("application/json")
          JSON.parse(request.body.read.to_s)
        else
          params
        end

      items =
        if payload.is_a?(Hash) && payload["jobs"].is_a?(Array)
          payload["jobs"]
        elsif payload.is_a?(Hash) && payload["id"]
          [payload]
        else
          []
        end

      if items.empty?
        status 422
        return JSON.generate({ "ok" => false, "error" => "No job definitions provided." })
      end

      created = []
      skipped_existing = []
      errors = []

      items.each do |raw|
        next unless raw.is_a?(Hash)

        id = raw["id"].to_s.strip
        if !id.empty? && job_store.find(id)
          skipped_existing << id
          next
        end

        attrs = {
          "id" => id,
          "name" => raw["name"],
          "repo_dir" => raw["repo_dir"],
          "workspace_mode" => raw["workspace_mode"].to_s.strip.empty? ? "read_only" : raw["workspace_mode"],
          "agent_type" => raw["agent_type"],
          "agent_bin" => raw["agent_bin"],
          "agent_model" => raw["agent_model"],
          "agent_args" => raw["agent_args"],
          "source_type" => raw["source_type"].to_s.strip.empty? ? "prompt" : raw["source_type"],
          "audit_prompt" => raw["audit_prompt"],
          "timeout_sec" => raw["timeout_sec"] || Config::DEFAULT_TIMEOUT_SEC,
          "cron_expr" => raw["cron_expr"].to_s,
          "enabled" => raw.key?("enabled") ? raw["enabled"] : false
        }

        begin
          saved = job_store.save(attrs, creating: true)
          created << saved
        rescue AuditManager::ValidationError => e
          errors << "#{id.empty? ? "(unnamed)" : id}: #{e.message}"
        end
      end

      status(errors.empty? ? 201 : 422)
      JSON.generate({
        "ok" => errors.empty?,
        "created" => created,
        "skipped_existing" => skipped_existing,
        "errors" => errors
      })
    rescue JSON::ParserError
      status 400
      JSON.generate({ "ok" => false, "error" => "Invalid JSON request body." })
    end

    post "/api/chains/draft" do
      handle_draft_request do |payload|
        chain_drafter.draft(
          intent: payload["intent"],
          agent_type: payload["agent_type"],
          agent_args: payload["agent_args"]
        )
      end
    end

    post "/api/jobs/draft" do
      handle_draft_request do |payload|
        resource_drafter.draft_job(
          intent: payload["intent"],
          agent_type: payload["agent_type"],
          agent_args: payload["agent_args"]
        )
      end
    end

    post "/api/prompts/draft" do
      handle_draft_request do |payload|
        resource_drafter.draft_prompt(
          intent: payload["intent"],
          agent_type: payload["agent_type"],
          agent_args: payload["agent_args"]
        )
      end
    end

    post "/api/scripts/draft" do
      handle_draft_request do |payload|
        resource_drafter.draft_script(
          intent: payload["intent"],
          agent_type: payload["agent_type"],
          agent_args: payload["agent_args"]
        )
      end
    end

    get "/api/agents" do
      content_type :json
      JSON.generate(AgentRegistry.all_with_status)
    end

    get "/api/repo-inspect" do
      content_type :json
      JSON.generate(GitInspector.inspect_detailed(params["path"]))
    end

    post "/api/script-check" do
      content_type :json
      res = script_store.check_syntax(params["content"].to_s)
      JSON.generate(res)
    end

    not_found do
      existing = Array(response.body).join
      next existing unless existing.strip.empty?

      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Not found." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>404</title></head>" \
          "<body style=\"font-family:system-ui,sans-serif;padding:2rem\"><h1>404</h1><p>Not found.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end

    error do
      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Internal server error." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>500</title></head>" \
          "<body style=\"font-family:system-ui,sans-serif;padding:2rem\"><h1>500</h1><p>Internal server error.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end
  end
end

AuditManager::DashboardApp.run! if $PROGRAM_NAME == __FILE__
