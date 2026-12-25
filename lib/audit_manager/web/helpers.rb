# frozen_string_literal: true

require "json"
require "rbconfig"
require "time"
require "uri"

module AuditManager
  module Web
    module Helpers
      SAFE_HTTP_METHODS = %w[GET HEAD OPTIONS].freeze
      LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1 [::1]].freeze
      MAX_JSON_BODY_BYTES = 2 * 1024 * 1024
      # Durations above a few years are treated as corrupt values; chain totals
      # legitimately exceed a day, so the guard must not clamp at 24 hours.
      MAX_DISPLAY_DURATION_SEC = 10 * 365 * 24 * 60 * 60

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
          halt status, message
        end
      end

      # Reject invalid UTF-8 in query/form params at the request boundary so
      # downstream string operations cannot raise ArgumentError (HTTP 500).
      def reject_invalid_param_encoding!
        return unless invalid_utf8_value?(params)

        render_error(400, "Invalid UTF-8 in request parameters.")
      end

      def invalid_utf8_value?(value)
        case value
        when String
          !value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        when Array
          value.any? { |item| invalid_utf8_value?(item) }
        when Hash
          value.any? { |key, item| invalid_utf8_value?(key) || invalid_utf8_value?(item) }
        else
          false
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
        return nil if report_file.to_s.empty?
        # /reports only serves paths under the configured report roots, so a
        # link for anything else would always 403. Gate it here instead.
        return nil unless resolve_safe_report_path(report_file)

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

      # One compact duration format across dashboard, chains, runs and logs:
      # 12.4s for sub-minute values, "13m 31s" / "1h 5m 3s" / "1d 1h 3m" for
      # longer ones. Returns nil for missing or non-Numeric values (including
      # numeric strings, matching HistoryStore#valid_duration) so callers
      # show "—".
      def format_duration(seconds)
        return nil unless seconds.is_a?(Numeric)

        value = begin
          seconds.to_f
        rescue RangeError, TypeError
          nil
        end
        return nil unless value&.finite? && value >= 0
        return "0.0s" if value.zero?

        rounded = [value.round, MAX_DISPLAY_DURATION_SEC].min
        return format("%.1fs", value) if rounded < 60

        hours, remainder = rounded.divmod(3600)
        days, hours = hours.divmod(24)
        minutes, secs = remainder.divmod(60)
        parts = []
        parts << "#{days}d" if days.positive?
        parts << "#{hours}h" if hours.positive?
        parts << "#{minutes}m" if minutes.positive? || (days.zero? && hours.zero?)
        parts << "#{secs}s" if secs.positive? || parts.empty?
        parts.join(" ")
      end

      # Server-rendered absolute title for <time>, localized to the active UI
      # locale and carrying the same offset as the ISO value. Falls back to the
      # raw text when the timestamp cannot be parsed.
      def format_absolute_time(iso)
        raw = iso.to_s
        Time.iso8601(raw).strftime(t("ui.common.time_title_format"))
      rescue ArgumentError, TypeError
        raw
      end

      def dashboard_page_url(page_num)
        dashboard_url(page: page_num)
      end

      def reports_page_url(page_num)
        reports_url(page: page_num)
      end

      def reports_url(page: nil, group: @group_by)
        q = []
        q << "group=#{URI.encode_www_form_component(group.to_s)}" if group && group != "none"
        q << "q=#{URI.encode_www_form_component(@filter_query)}" unless @filter_query.to_s.empty?
        q << "job_id=#{URI.encode_www_form_component(@filter_job_id)}" unless @filter_job_id.to_s.empty?
        q << "per_page=#{@per_page}" unless @per_page == 25
        q << "page=#{page}" if page && page > 1
        q.empty? ? "/reports" : "/reports?#{q.join("&")}"
      end

      def dashboard_sort_url(column)
        next_dir = @sort == column && @sort_dir == "desc" ? "asc" : "desc"
        dashboard_url(sort: column, sort_dir: next_dir, page: 1)
      end

      def dashboard_url(sort: @sort, sort_dir: @sort_dir, page: nil, status: @filter_status, view: @view_mode)
        q = []
        q << "view=#{URI.encode_www_form_component(view.to_s)}" if view && view != "overview"
        q << "job_id=#{URI.encode_www_form_component(@filter_job_id)}" unless @filter_job_id.to_s.empty?
        q << "status=#{URI.encode_www_form_component(status)}" unless status.to_s.empty?
        q << "per_page=#{@per_page}" unless @per_page == 25
        q << "sort=#{URI.encode_www_form_component(sort.to_s)}" if sort && sort != "time"
        q << "sort_dir=#{URI.encode_www_form_component(sort_dir.to_s)}" if sort_dir && sort_dir != "desc"
        q << "page=#{page}" if page && page > 1
        q.empty? ? "/" : "/?#{q.join("&")}"
      end

      # Clicking the active status chip clears the status filter while keeping
      # the job and sort parameters and resetting pagination to the first page.
      def status_chip_url(status)
        next_status = @filter_status == status ? nil : status
        dashboard_url(status: next_status, page: 1, view: next_status ? "list" : @view_mode)
      end

      def build_repo_health(jobs, recent_runs)
        by_repo = {}
        jobs.each do |job|
          repo = job["repo_dir"].to_s
          next if repo.empty?

          entry = by_repo[repo] ||= {
            "repo_dir" => repo,
            "label" => File.basename(repo),
            "jobs_count" => 0,
            "enabled_count" => 0,
            "runs_count" => 0,
            "ok_count" => 0,
            "last_status" => nil,
            "last_run_at" => nil
          }
          entry["jobs_count"] += 1
          entry["enabled_count"] += 1 if job["enabled"] == true
        end

        recent_runs.each do |run|
          repo = run["repo_dir"].to_s
          next if repo.empty?

          entry = by_repo[repo] ||= {
            "repo_dir" => repo,
            "label" => File.basename(repo),
            "jobs_count" => 0,
            "enabled_count" => 0,
            "runs_count" => 0,
            "ok_count" => 0,
            "last_status" => nil,
            "last_run_at" => nil
          }
          entry["runs_count"] += 1
          entry["ok_count"] += 1 if run["status"] == "ok"
          if entry["last_run_at"].nil?
            entry["last_run_at"] = run["timestamp"]
            entry["last_status"] = run["status"]
          end
        end

        by_repo.each_value do |entry|
          entry["success_rate"] = entry["runs_count"].positive? ? ((entry["ok_count"].to_f / entry["runs_count"]) * 100).round(0) : nil
        end
        by_repo.values.sort_by { |e| [-e["runs_count"], -e["jobs_count"], e["label"].downcase] }.first(8)
      end

      def build_agent_breakdown(jobs, recent_runs)
        by_agent = {}
        jobs.each do |job|
          agent = (job["agent_type"] || config.default_agent_type).to_s
          next if agent.empty?

          entry = by_agent[agent] ||= {
            "agent" => agent,
            "jobs_count" => 0,
            "runs_count" => 0,
            "ok_count" => 0,
            "duration_sum" => 0.0,
            "duration_count" => 0
          }
          entry["jobs_count"] += 1
        end

        recent_runs.each do |run|
          agent = run["agent_type"].to_s
          next if agent.empty?

          entry = by_agent[agent] ||= {
            "agent" => agent,
            "jobs_count" => 0,
            "runs_count" => 0,
            "ok_count" => 0,
            "duration_sum" => 0.0,
            "duration_count" => 0
          }
          entry["runs_count"] += 1
          entry["ok_count"] += 1 if run["status"] == "ok"
          if run["duration_sec"].is_a?(Numeric)
            entry["duration_sum"] += run["duration_sec"].to_f
            entry["duration_count"] += 1
          end
        end

        by_agent.each_value do |entry|
          entry["success_rate"] = entry["runs_count"].positive? ? ((entry["ok_count"].to_f / entry["runs_count"]) * 100).round(0) : nil
          entry["avg_duration_sec"] = entry["duration_count"].positive? ? (entry["duration_sum"] / entry["duration_count"]).round(1) : nil
        end
        by_agent.values.sort_by { |e| [-e["runs_count"], -e["jobs_count"], e["agent"]] }
      end

      def dashboard_sort_header(column, label, extra_class: "")
        active = @sort == column
        direction = @sort_dir == "asc" ? "ascending" : "descending"
        aria_sort = active ? direction : "none"
        indicator = active ? { "ascending" => "↑", "descending" => "↓" }.fetch(direction) : "↕"
        classes = ["sortable-col", extra_class].reject(&:empty?).join(" ")
        link = %(<a class="sort-link" href="#{h(dashboard_sort_url(column))}" aria-label="#{h(t("ui.dashboard.sort_by", column: label))}">#{h(label)} <span class="sort-indicator" aria-hidden="true">#{indicator}</span></a>)
        %(<th scope="col" class="#{classes}" aria-sort="#{aria_sort}">#{link}</th>)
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

      def spawn_runner(*, dry_run: false)
        runner_path = File.join(settings.root, "bin", "runner.rb")
        spawn_log = File.join(config.logs_dir, "ui-spawn.log")
        config.ensure_directories!
        LogWriter.rotate_if_needed!(spawn_log)

        env = build_spawn_env(dry_run: dry_run)

        pid = Process.spawn(
          env,
          RbConfig.ruby,
          runner_path,
          *,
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
        AuditManager::ProcessRunner.build_child_env(
          settings.root,
          {
            "KLIM_DATA_DIR" => config.data_dir,
            "AUDIT_DATA_DIR" => config.data_dir,
            # nil unsets the key in the child; leaving it out would inherit an
            # AUDIT_DRY_RUN=1 from the dashboard process into normal runs.
            "AUDIT_DRY_RUN" => dry_run ? "1" : nil
          }
        )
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

      def jobs_url(group: nil, query: nil, status: nil, repo: nil, agent: nil)
        g = group.nil? ? @group_by.to_s : group.to_s
        q = query.nil? ? @filter_query.to_s : query.to_s
        s = status.nil? ? @filter_status.to_s : status.to_s
        r = repo.nil? ? @filter_repo.to_s : repo.to_s
        a = agent.nil? ? @filter_agent.to_s : agent.to_s

        parts = []
        parts << "group=#{URI.encode_www_form_component(g)}" if %w[repo chain].include?(g)
        parts << "q=#{URI.encode_www_form_component(q)}" unless q.empty?
        parts << "status=#{URI.encode_www_form_component(s)}" unless s.empty?
        parts << "repo=#{URI.encode_www_form_component(r)}" unless r.empty?
        parts << "agent=#{URI.encode_www_form_component(a)}" unless a.empty?
        parts.empty? ? "/jobs" : "/jobs?#{parts.join("&")}"
      end

      def build_job_groups(jobs, group_by:, chains:, running_ids:)
        running_set = running_ids.to_h { |id| [id, true] }
        case group_by
        when "repo"
          build_repo_job_groups(jobs, running_set)
        when "chain"
          build_chain_job_groups(jobs, chains, running_set)
        else
          []
        end
      end

      def build_repo_job_groups(jobs, running_set)
        grouped = jobs.group_by { |j| j["repo_dir"].to_s }
        grouped.keys.sort_by { |path| [path.empty? ? 1 : 0, File.basename(path).downcase, path.downcase] }.map do |path|
          list = grouped[path]
          {
            "key" => path.empty? ? "__unassigned__" : path,
            "kind" => "repo",
            "title" => path.empty? ? t("ui.jobs.unassigned_repo") : File.basename(path),
            "subtitle" => path,
            "jobs" => list,
            "step_numbers" => {},
            "enabled_count" => list.count { |j| j["enabled"] == true },
            "running_count" => list.count { |j| running_set[j["id"]] }
          }
        end
      end

      def build_chain_job_groups(jobs, chains, running_set)
        jobs_by_id = jobs.to_h { |j| [j["id"], j] }
        assigned_ids = {}
        groups = []

        chains.sort_by { |c| c["name"].to_s.downcase }.each do |chain|
          step_numbers = Hash.new { |h, k| h[k] = [] }
          ordered_jobs = []
          Array(chain["steps"]).each_with_index do |job_id, idx|
            job = jobs_by_id[job_id]
            next unless job

            ordered_jobs << job unless step_numbers.key?(job_id)
            step_numbers[job_id] << (idx + 1)
            assigned_ids[job_id] = true
          end
          next if ordered_jobs.empty?

          groups << {
            "key" => "chain-#{chain["id"]}",
            "kind" => "chain",
            "chain_id" => chain["id"],
            "chain_enabled" => chain["enabled"] == true,
            "title" => chain["name"],
            "subtitle" => chain["id"],
            "jobs" => ordered_jobs,
            "step_numbers" => step_numbers,
            "enabled_count" => ordered_jobs.count { |j| j["enabled"] == true },
            "running_count" => ordered_jobs.count { |j| running_set[j["id"]] }
          }
        end

        standalone = jobs.reject { |j| assigned_ids[j["id"]] }
        unless standalone.empty?
          groups << {
            "key" => "__standalone__",
            "kind" => "standalone",
            "title" => t("ui.jobs.standalone_group"),
            "subtitle" => "",
            "jobs" => standalone,
            "step_numbers" => {},
            "enabled_count" => standalone.count { |j| j["enabled"] == true },
            "running_count" => standalone.count { |j| running_set[j["id"]] }
          }
        end

        groups
      end

      def build_chain_repo_groups(chains, jobs_by_id:)
        grouped = Hash.new { |h, k| h[k] = [] }
        chains.each do |chain|
          repos = Array(chain["steps"]).filter_map { |sid| jobs_by_id[sid]&.dig("repo_dir").to_s }
                                       .reject(&:empty?).uniq
          key =
            if repos.empty?
              "__unassigned__"
            elsif repos.size == 1
              repos.first
            else
              "__multi__"
            end
          grouped[key] << chain
        end

        sorted_keys = grouped.keys.sort_by do |key|
          if key == "__multi__"
            [1, "", ""]
          elsif key == "__unassigned__"
            [2, "", ""]
          else
            [0, File.basename(key).downcase, key.downcase]
          end
        end

        sorted_keys.map do |key|
          list = grouped[key]
          kind = key.start_with?("__") ? "special" : "repo"
          title =
            case key
            when "__multi__" then t("ui.chains.multi_repo_group")
            when "__unassigned__" then t("ui.jobs.unassigned_repo")
            else File.basename(key)
            end
          {
            "key" => key,
            "kind" => kind,
            "title" => title,
            "subtitle" => kind == "repo" ? key : "",
            "chains" => list,
            "enabled_count" => list.count { |c| c["enabled"] == true }
          }
        end
      end

      def build_report_groups(reports, group_by:)
        case group_by
        when "repo"
          build_repo_report_groups(reports)
        when "job"
          build_job_report_groups(reports)
        else
          []
        end
      end

      def build_repo_report_groups(reports)
        grouped = reports.group_by { |rep| rep["repo_dir"].to_s }
        sorted_keys = grouped.keys.sort_by do |repo|
          repo.empty? ? [1, "", ""] : [0, File.basename(repo).downcase, repo.downcase]
        end

        sorted_keys.map do |repo|
          list = grouped[repo]
          {
            "key" => repo.empty? ? "unassigned" : repo,
            "kind" => "repo",
            "title" => repo.empty? ? t("ui.jobs.unassigned_repo") : File.basename(repo),
            "subtitle" => repo,
            "reports" => list,
            "total_bytes" => list.sum { |r| r["size"].to_i }
          }
        end
      end

      def build_job_report_groups(reports)
        grouped = reports.group_by { |rep| rep["job_id"].to_s }
        sorted_keys = grouped.keys.sort_by do |job_id|
          if job_id.empty?
            [1, "", ""]
          else
            first = grouped[job_id].first
            label = (first["job_name"] || job_id).to_s.downcase
            [0, label, job_id.downcase]
          end
        end

        sorted_keys.map do |job_id|
          list = grouped[job_id]
          first = list.first
          {
            "key" => job_id.empty? ? "unassigned" : job_id,
            "kind" => "job",
            "title" => job_id.empty? ? t("ui.reports.unassigned_job") : (first["job_name"] || job_id),
            "subtitle" => job_id,
            "reports" => list,
            "total_bytes" => list.sum { |r| r["size"].to_i }
          }
        end
      end

      def halt_csrf!(message)
        render_error(403, message)
      end
    end
  end
end
