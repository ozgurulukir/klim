# frozen_string_literal: true

require "json"
require "uri"

module AuditManager
  module Web
    module Routes
      module Dashboard
        MAX_BULK_DELETE_FILES = 500

        def self.registered(app)
          app.get "/lang/:locale" do
            loc = AuditManager::I18n.normalize_locale(params["locale"]) || AuditManager::I18n::DEFAULT_LOCALE
            response.set_cookie("klim_lang", value: loc, path: "/", same_site: :lax)
            ref = request.referer.to_s
            target =
              if ref.empty?
                "/"
              else
                uri = URI.parse(ref)
                safe_path = uri.path.to_s
                if safe_path.start_with?("/") && !safe_path.start_with?("//")
                  uri.query ? "#{safe_path}?#{uri.query}" : safe_path
                else
                  "/"
                end
              end
            redirect target
          rescue URI::InvalidURIError
            redirect "/"
          end

          app.get "/" do
            @page_title = t("ui.dashboard.title")
            @jobs = job_store.all
            @chains = chain_store.all
            @running_ids = running_job_ids(@jobs)
            @filter_job_id = params["job_id"].to_s.strip
            raw_status = params["status"].to_s.strip
            @filter_status = %w[ok error timeout skipped_locked].include?(raw_status) ? raw_status : ""
            @sort = %w[time duration].include?(params["sort"].to_s) ? params["sort"].to_s : "time"
            @sort_dir = %w[asc desc].include?(params["sort_dir"].to_s) ? params["sort_dir"].to_s : "desc"

            has_list_query = !@filter_job_id.empty? || !@filter_status.empty? ||
                             params.key?("page") || params.key?("per_page") ||
                             params.key?("sort") || params.key?("sort_dir")
            raw_view = params["view"].to_s.strip
            @view_mode =
              if %w[overview list].include?(raw_view)
                raw_view
              elsif has_list_query
                "list"
              else
                "overview"
              end

            @per_page = [25, 50, 100].include?(params["per_page"].to_i) ? params["per_page"].to_i : 25
            requested_page = [params["page"].to_i, 1].max

            # One locked read keeps the summary, filtered count and visible page
            # on the same history snapshot even when a run appends concurrently.
            page_limit = @view_mode == "overview" ? 200 : @per_page
            page_offset = @view_mode == "overview" ? 0 : (requested_page - 1) * @per_page
            @total_filtered_runs, @runs = history_store.dashboard_page(
              limit: page_limit,
              offset: page_offset,
              job_id: @filter_job_id,
              status: @filter_status,
              sort: @sort,
              sort_dir: @sort_dir
            ) do |summary, status_counts|
              @summary = summary
              @status_counts = status_counts
            end
            @total_pages = [(@total_filtered_runs.to_f / @per_page).ceil, 1].max
            @page = requested_page.clamp(1, @total_pages)

            @enabled_jobs_count = @jobs.count { |j| j["enabled"] == true }
            @success_rate = @summary["total"].to_i.positive? ? ((@summary["ok"].to_f / @summary["total"]) * 100).round(1) : nil

            if @view_mode == "overview"
              @recent_activity = @runs.first(8)
              @attention_runs = @runs.select { |r| %w[error timeout].include?(r["status"]) }.first(5)
              @repo_health = build_repo_health(@jobs, @runs)
              @agent_breakdown = build_agent_breakdown(@jobs, @runs)
            end

            @notice = params["notice"]
            @error = params["error"]
            erb :dashboard
          end

          app.get "/health" do
            json_response({ status: "ok", jobs_count: job_store.all.size })
          end

          app.get "/api/status" do
            jobs = job_store.all
            snapshot = history_store.status_snapshot
            json_response(
              {
                running_job_ids: running_job_ids(jobs),
                total_runs: snapshot[:total],
                last_run_at: snapshot[:last_run_at]
              }
            )
          end

          app.get "/reports" do
            if params["file"].to_s.strip.empty?
              @page_title = t("ui.reports.title")
              @jobs = job_store.all
              all_reports = inspector.list_reports(allowed_report_roots, jobs: @jobs, runs: history_store.all(limit: 200))

              @reports_total = all_reports.size
              @reports_total_bytes = all_reports.sum { |r| r["size"].to_i }
              @reports_with_errors = all_reports.count { |r| r["err_log_size"].to_i.positive? }
              @latest_report_mtime = all_reports.first&.dig("mtime")

              @filter_job_id = params["job_id"].to_s.strip
              @filter_query = params["q"].to_s.strip
              @group_by = %w[none repo job].include?(params["group"]) ? params["group"] : "none"
              @per_page = [25, 50, 100].include?(params["per_page"].to_i) ? params["per_page"].to_i : 25

              filtered = all_reports
              filtered = filtered.select { |r| r["job_id"] == @filter_job_id } unless @filter_job_id.empty?
              unless @filter_query.empty?
                # Plain downcase breaks Turkish dotted/dotless I: "İ".downcase
                # becomes "i\u0307" and "ı" stays dotless, so fold both to "i"
                # on the query and the haystack alike.
                fold = ->(text) { text.to_s.downcase.gsub("i\u0307", "i").gsub("ı", "i") }
                needle = fold.call(@filter_query)
                filtered = filtered.select do |r|
                  fold.call(r["filename"]).include?(needle) ||
                    fold.call(r["job_id"]).include?(needle) ||
                    fold.call(r["job_name"]).include?(needle)
                end
              end

              @total_filtered_reports = filtered.size
              @total_pages = [(@total_filtered_reports.to_f / @per_page).ceil, 1].max
              requested_page = [params["page"].to_i, 1].max
              @page = requested_page.clamp(1, @total_pages)
              @reports = filtered.slice((@page - 1) * @per_page, @per_page) || []
              @report_groups = build_report_groups(@reports, group_by: @group_by)
              @notice = params["notice"]
              @error = params["error"]
              return erb :reports
            end

            safe_path = resolve_safe_report_path(params["file"])
            halt 403, t("ui.errors.report_forbidden") unless safe_path

            content = report_store.read_safe_text(safe_path)
            if params["download"] == "1"
              safe_filename = File.basename(safe_path).gsub(/[^A-Za-z0-9._-]/, "_")
              download_type = safe_path.end_with?(".err.log") ? "text/plain; charset=utf-8" : "text/markdown; charset=utf-8"
              content_type download_type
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

          app.post "/reports/delete" do
            safe_path = resolve_safe_report_path(params["file"])
            halt 403, t("ui.errors.report_forbidden") unless safe_path

            name = File.basename(safe_path)
            if inspector.delete_report!(safe_path)
              redirect "/reports?notice=#{URI.encode_www_form_component(t("ui.reports.notice_deleted", name: name))}"
            else
              redirect "/reports?error=#{URI.encode_www_form_component(t("ui.errors.report_delete_failed"))}"
            end
          end

          app.post "/reports/bulk_delete" do
            # Validate every path before deleting anything so a traversal
            # attempt cannot cause a partial deletion. Nested hashes/arrays in
            # report_files[] are rejected instead of reaching Pathname.new.
            files = params["report_files"]
            unless files.is_a?(Array) && !files.empty? && files.all?(String)
              halt 400, t("ui.errors.report_delete_failed")
            end
            if files.size > MAX_BULK_DELETE_FILES
              halt 400, t("ui.errors.report_bulk_delete_too_many", limit: MAX_BULK_DELETE_FILES)
            end

            safe_paths = files.map do |requested|
              path = resolve_safe_report_path(requested)
              halt 403, t("ui.errors.report_forbidden") unless path

              path
            end.uniq

            @filter_query = params["q"].to_s.strip
            @filter_job_id = params["job_id"].to_s.strip
            @group_by = %w[none repo job].include?(params["group"]) ? params["group"] : "none"
            @per_page = [25, 50, 100].include?(params["per_page"].to_i) ? params["per_page"].to_i : 25
            @page = [params["page"].to_i, 1].max
            return_path = reports_url(page: @page)
            separator = return_path.include?("?") ? "&" : "?"

            deleted = safe_paths.count { |path| inspector.delete_report!(path) }
            message =
              if deleted == safe_paths.size
                t("ui.reports.notice_bulk_deleted", count: deleted)
              else
                t("ui.reports.notice_bulk_deleted_partial", deleted: deleted, total: safe_paths.size)
              end
            redirect "#{return_path}#{separator}notice=#{URI.encode_www_form_component(message)}"
          end

          app.get "/system" do
            @page_title = t("ui.system.title")
            @doctor = inspector.doctor_report(scheduler: cron_manager)
            @agents = @doctor["agents"]
            @update_status = cached_update_status
            @notice = params["notice"]
            @error = params["error"]
            erb :system
          end

          app.post "/system/check-updates" do
            info = update_checker.check!(force: true)
            case info["status"]
            when "update_available"
              msg = t("ui.system.notice_update_available", latest: info["latest_version"], current: info["current_version"])
              redirect "/system?notice=#{URI.encode_www_form_component(msg)}"
            when "up_to_date"
              msg = t("ui.system.notice_up_to_date", current: info["current_version"])
              redirect "/system?notice=#{URI.encode_www_form_component(msg)}"
            when "disabled"
              msg = t("ui.system.notice_update_disabled")
              redirect "/system?notice=#{URI.encode_www_form_component(msg)}"
            else
              msg = t("ui.system.error_update_check", error: info["error"] || "unknown error")
              redirect "/system?error=#{URI.encode_www_form_component(msg)}"
            end
          end

          app.get "/cron" do
            @page_title = t("ui.cron.title", backend: cron_manager.backend)
            @preview = cron_manager.preview
            @current = cron_manager.status
            state_info = cron_manager.install_state(
              preview: @preview, current: @current, truncated_note: t("ui.cron.diff_truncated")
            )
            @cron_state = state_info[:state]
            @cron_diff = (state_info[:diff] || []).join("\n")
            @cron_malformed_block = state_info[:malformed_block] == true
            @cron_installed = state_info[:installed] == true ||
                              %i[up_to_date differs installed_other].include?(@cron_state) ||
                              @cron_malformed_block
            @excluded_paused_jobs = begin
              job_store.all.count { |job| job["enabled"] != true }
            rescue SystemCallError, AuditManager::ValidationError
              0
            end
            @excluded_paused_chains = begin
              chain_store.all.count { |chain| chain["enabled"] != true && !chain["cron_expr"].to_s.strip.empty? }
            rescue SystemCallError, AuditManager::ValidationError
              0
            end
            @notice = params["notice"]
            @error = params["error"]
            erb :cron
          end

          app.post "/cron/install" do
            res = cron_manager.install!
            if res[:ok]
              redirect "/cron?notice=#{URI.encode_www_form_component(t("ui.cron.notice_installed", backend: cron_manager.backend))}"
            else
              msg = AuditManager::TextNormalizer.to_utf8(res[:stderr]).strip
              msg = t("ui.cron.error_install", code: res[:exit_code]) if msg.empty?
              redirect "/cron?error=#{URI.encode_www_form_component(msg)}"
            end
          end

          app.post "/cron/remove" do
            res = cron_manager.remove!
            if res[:ok]
              redirect "/cron?notice=#{URI.encode_www_form_component(t("ui.cron.notice_removed"))}"
            else
              msg = AuditManager::TextNormalizer.to_utf8(res[:stderr]).strip
              msg = t("ui.cron.error_remove", code: res[:exit_code]) if msg.empty?
              redirect "/cron?error=#{URI.encode_www_form_component(msg)}"
            end
          end

          app.get "/logs" do
            @page_title = t("ui.logs.title")
            @ui_log = inspector.read_log("ui-spawn")
            @cron_log = inspector.read_log("cron")
            @logs = [@ui_log, @cron_log]
            requested_source = params["source"].to_s
            @active_log = @logs.find { |l| l[:key] == requested_source } || @ui_log
            @log_entries = Dashboard.parse_log_entries(@active_log, report_store, allowed_report_roots)
            @log_poll_state = history_store.status_snapshot
            @log_running_ids = running_job_ids(job_store.all)
            @notice = params["notice"]
            @error = params["error"]
            erb :logs
          end

          app.post "/logs/:key/clear" do
            halt 404, t("ui.errors.log_not_found") unless inspector.clear_log!(params["key"])

            source = URI.encode_www_form_component(params["key"].to_s)
            notice = URI.encode_www_form_component(t("ui.logs.notice_cleared", key: params["key"]))
            redirect "/logs?source=#{source}&notice=#{notice}"
          end
        end

        def self.parse_log_entries(log, report_store = nil, allowed_roots = nil)
          lines = Array(log[:lines])
          return [] if lines.empty?

          store, roots = default_report_context(report_store, allowed_roots)
          offset = [log[:total_lines].to_i - lines.size, 0].max
          entries = []
          lines.each_with_index do |line, idx|
            trimmed = line.to_s.strip
            next if trimmed.empty?

            entries << build_log_entry(trimmed, line, offset + idx + 1, report_store: store, allowed_roots: roots)
          end
          entries.reverse
        end

        CHAIN_SUMMARY_LOG_REGEX = /\AChain\s+(\S+)\s+run=(\S+)\s+status=(\S+)\s+duration=([0-9.]+)s\z/
        CHAIN_STEP_LOG_REGEX = /\A\[(\d+)\]\s+(\S+)\s+status=(\S+)\s+duration=([0-9.]+)s\s+handoff=(\S+)(?:\s+report=(.+))?\z/

        def self.build_log_entry(trimmed, raw_line, line_number, report_store: nil, allowed_roots: nil)
          if trimmed.start_with?("{") && trimmed.end_with?("}")
            parsed = JSON.parse(trimmed)
            return build_json_entry(parsed, raw_line, line_number, report_store: report_store, allowed_roots: allowed_roots) if parsed.is_a?(Hash)
          end

          chain_entry = build_chain_log_entry(trimmed, raw_line, line_number, report_store: report_store, allowed_roots: allowed_roots)
          return chain_entry if chain_entry

          build_text_entry(raw_line, line_number)
        rescue JSON::ParserError
          build_text_entry(raw_line, line_number)
        end

        def self.build_json_entry(parsed, raw_line, line_number, report_store: nil, allowed_roots: nil)
          report_file = parsed["report_file"].to_s
          {
            kind: :json,
            line_number: line_number,
            status: parsed["status"]&.to_s,
            timestamp: parsed["timestamp"]&.to_s,
            title: (parsed["job_name"] || parsed["job_id"] || parsed["chain_name"] || parsed["chain_id"] || parsed["event"] || "JSON").to_s,
            subtitle: (parsed["job_id"] && parsed["job_name"] && parsed["job_id"] != parsed["job_name"] ? parsed["job_id"] : parsed["chain_id"])&.to_s,
            agent: parsed["agent_type"]&.to_s,
            workspace_mode: parsed["workspace_mode"]&.to_s,
            # Untrusted JSON: duration_sec may be an object and exit_code a
            # boolean. Coerce so the view's to_f / to_i never blow up.
            duration_sec: coerce_numeric(parsed["duration_sec"]),
            exit_code: coerce_numeric(parsed["exit_code"]),
            repo_dir: parsed["repo_dir"]&.to_s,
            report_file: valid_report_path?(report_file, report_store: report_store, allowed_roots: allowed_roots) ? report_file : nil,
            error: parsed["error"]&.to_s,
            pretty_json: JSON.pretty_generate(parsed),
            raw: raw_line
          }
        end

        def self.build_chain_log_entry(trimmed, raw_line, line_number, report_store: nil, allowed_roots: nil)
          if (m = CHAIN_SUMMARY_LOG_REGEX.match(trimmed))
            payload = { "type" => "chain_run", "chain_id" => m[1], "run_id" => m[2], "status" => m[3], "duration_sec" => m[4].to_f }
            return {
              kind: :json,
              line_number: line_number,
              status: m[3],
              timestamp: nil,
              title: m[1],
              subtitle: m[2],
              agent: "chain",
              workspace_mode: nil,
              duration_sec: m[4].to_f,
              exit_code: nil,
              repo_dir: nil,
              report_file: nil,
              error: nil,
              pretty_json: JSON.pretty_generate(payload),
              raw: raw_line
            }
          end

          if (m = CHAIN_STEP_LOG_REGEX.match(trimmed))
            report_file = m[6].to_s.strip
            payload = {
              "type" => "chain_step",
              "step_index" => m[1].to_i,
              "job_id" => m[2],
              "status" => m[3],
              "duration_sec" => m[4].to_f,
              "handoff" => m[5],
              "report_file" => report_file.empty? ? nil : report_file
            }.compact
            return {
              kind: :json,
              line_number: line_number,
              status: m[3],
              timestamp: nil,
              title: "[#{m[1]}] #{m[2]}",
              subtitle: "handoff=#{m[5]}",
              agent: "chain step",
              workspace_mode: nil,
              duration_sec: m[4].to_f,
              exit_code: nil,
              repo_dir: nil,
              report_file: valid_report_path?(report_file, report_store: report_store, allowed_roots: allowed_roots) ? report_file : nil,
              error: nil,
              pretty_json: JSON.pretty_generate(payload),
              raw: raw_line
            }
          end

          nil
        end

        # Log payloads are untrusted JSON: duration_sec may be an object and
        # exit_code a boolean. Only real numerics survive, so views can call
        # to_f / to_i safely.
        def self.coerce_numeric(value)
          case value
          when Numeric then value
          when String
            # Keep integers integral so exit codes render as "127", not "127.0".
            value.match?(/\A-?\d+\z/) ? Integer(value, 10) : Float(value, exception: false)
          end
        end

        def self.default_report_context(report_store, allowed_roots)
          store = report_store || AuditManager::ReportStore.new(AuditManager::Config.new)
          roots = allowed_roots || store.allowed_roots
          [store, roots]
        end

        def self.valid_report_path?(report_file, report_store: nil, allowed_roots: nil)
          path = report_file.to_s
          return false if path.strip.empty? || !path.valid_encoding?
          return false unless path.end_with?(*ReportStore::ALLOWED_EXTENSIONS)

          store, roots = default_report_context(report_store, allowed_roots)
          reports_dir = store.resolve_report_dir({})
          candidate = File.absolute_path?(path) ? File.expand_path(path) : File.expand_path(path, reports_dir)
          candidate_roots = roots + [reports_dir]
          return false unless candidate_roots.any? { |root| store.inside_root?(candidate, root) }

          !store.resolve_safe_path(path, allowed_roots: roots).nil?
        rescue ArgumentError, EncodingError, SystemCallError
          # NUL bytes / over-long names raise ArgumentError, unreadable
          # directories raise SystemCallError: treat as "not a report".
          false
        end

        def self.build_text_entry(raw_line, line_number)
          level =
            if raw_line.match?(/\b(error|fatal|exception|failed|traceback)\b/i)
              "error"
            elsif raw_line.match?(/\b(warn|warning|timeout)\b/i)
              "warn"
            else
              "info"
            end
          {
            kind: :text,
            line_number: line_number,
            level: level,
            raw: raw_line
          }
        end
      end
    end
  end
end
