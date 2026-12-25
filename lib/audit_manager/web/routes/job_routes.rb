# frozen_string_literal: true

require "uri"

module AuditManager
  module Web
    module Routes
      module Jobs
        WORKSPACE_MODE_RANK = {
          "read_only" => 0,
          "worktree_write" => 1,
          "worktree_autonomous" => 2
        }.freeze

        def self.requires_workspace_consent?(requested_mode, previous_mode:)
          requested_rank = WORKSPACE_MODE_RANK.fetch(requested_mode.to_s.strip, 0)
          previous_rank = WORKSPACE_MODE_RANK.fetch(previous_mode.to_s.strip, 0)
          requested_rank > 0 && requested_rank > previous_rank
        end

        def self.return_path(referer)
          ref = referer.to_s
          return "/" if ref.empty?

          URI.parse(ref).path == "/jobs" ? "/jobs" : "/"
        rescue URI::InvalidURIError
          "/"
        end

        def self.registered(app)
          app.get "/jobs" do
            @page_title = t("ui.jobs.index_title")
            @all_jobs = job_store.all
            @all_chains = chain_store.all
            @running_ids = running_job_ids(@all_jobs)
            @chain_refs = Hash.new { |hash, key| hash[key] = [] }
            @all_chains.each do |chain|
              chain["steps"].uniq.each { |job_id| @chain_refs[job_id] << chain["name"] }
            end
            @summary = history_store.dashboard_summary

            raw_group = params["group"].to_s.strip
            @group_by = %w[none repo chain].include?(raw_group) ? raw_group : "none"
            @filter_query = params["q"].to_s.strip
            raw_status = params["status"].to_s.strip
            @filter_status = %w[enabled paused running].include?(raw_status) ? raw_status : ""
            @filter_repo = params["repo"].to_s.strip
            @filter_agent = params["agent"].to_s.strip

            @available_repos = @all_jobs.map { |j| j["repo_dir"].to_s }.reject(&:empty?).uniq.sort_by { |p| File.basename(p).downcase }
            @available_agents = @all_jobs.map { |j| (j["agent_type"] || config.default_agent_type).to_s }.reject(&:empty?).uniq.sort

            filtered = @all_jobs
            case @filter_status
            when "enabled"
              filtered = filtered.select { |j| j["enabled"] == true }
            when "paused"
              filtered = filtered.reject { |j| j["enabled"] == true }
            when "running"
              filtered = filtered.select { |j| @running_ids.include?(j["id"]) }
            end
            filtered = filtered.select { |j| j["repo_dir"].to_s == @filter_repo } unless @filter_repo.empty?
            unless @filter_agent.empty?
              filtered = filtered.select { |j| (j["agent_type"] || config.default_agent_type).to_s == @filter_agent }
            end
            unless @filter_query.empty?
              needle = AuditManager::TextNormalizer.fold_search(@filter_query)
              filtered = filtered.select do |j|
                AuditManager::TextNormalizer.fold_search(j["name"]).include?(needle) ||
                  AuditManager::TextNormalizer.fold_search(j["id"]).include?(needle) ||
                  AuditManager::TextNormalizer.fold_search(j["repo_dir"]).include?(needle)
              end
            end

            @jobs = filtered
            @job_groups =
              if @group_by == "none"
                []
              else
                build_job_groups(@jobs, group_by: @group_by, chains: @all_chains, running_ids: @running_ids)
              end
            @enabled_count = @all_jobs.count { |j| j["enabled"] == true }
            @paused_count = @all_jobs.size - @enabled_count
            @notice = params["notice"]
            @error = params["error"]
            erb :jobs
          end

          app.get "/jobs/new" do
            @page_title = t("ui.jobs.new_title")
            @creating = true
            @initial_workspace_mode = Config::DEFAULT_WORKSPACE_MODE
            @confirm_workspace_mode = false
            @prefill_intent = params["intent"].to_s.strip
            @error = nil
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
              agent_bin = config.default_agent_bin_for(agent_type)
              @job = {
                "id" => "",
                "name" => "",
                "enabled" => true,
                "repo_dir" => job_store.default_repo_dir,
                "workspace_mode" => Config::DEFAULT_WORKSPACE_MODE,
                "agent_type" => agent_type,
                "agent_bin" => agent_bin,
                "agent_model" => "",
                "agent_args" => "",
                "audit_prompt" => selected_prompt ? selected_prompt["content"] : "",
                "source_type" => Config::DEFAULT_SOURCE_TYPE,
                "script_path" => "",
                "timeout_sec" => Config::DEFAULT_TIMEOUT_SEC,
                "report_dir" => config.reports_dir,
                "cron_expr" => Config::DEFAULT_CRON_EXPR
              }
              @inline_script = config.default_inline_script
            end
            erb :job_form
          end

          app.post "/jobs" do
            if Jobs.requires_workspace_consent?(params["workspace_mode"], previous_mode: Config::DEFAULT_WORKSPACE_MODE) && params["confirm_workspace_mode"] != "1"
              raise AuditManager::ValidationError, t("ui.jobs.error_workspace_consent")
            end

            effective_agent = AuditManager::AgentRegistry.effective_agent_type(params["agent_type"], default: config.default_agent_type)
            AuditManager::AgentDrafter.validate_draft_agent_args!(params["agent_args"], agent_type: effective_agent)
            job = job_store.save(AuditManager::JobStore.sanitize_web_attrs(params),
                                 inline_script: params["inline_script"], creating: true)
            redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_created", name: job["name"]))}"
          rescue AuditManager::ValidationError => e
            @page_title = t("ui.jobs.new_title")
            @creating = true
            @initial_workspace_mode = Config::DEFAULT_WORKSPACE_MODE
            @confirm_workspace_mode = params["confirm_workspace_mode"] == "1"
            load_job_form_helpers
            @job = params
            @inline_script = params["inline_script"].to_s
            @error = e.message
            status 422
            erb :job_form
          end

          app.post "/jobs/run-all" do
            enabled_count = job_store.enabled_jobs.size
            if enabled_count.zero?
              redirect "/?error=#{URI.encode_www_form_component(t("ui.jobs.error_no_enabled"))}"
            end

            dry_run = params["dry_run"] == "1"
            pid = spawn_runner(dry_run: dry_run)
            mode = dry_run ? " (dry-run)" : ""
            redirect "/?notice=#{URI.encode_www_form_component("#{t("ui.jobs.notice_started_all")} (#{enabled_count}#{mode}, PID #{pid})")}"
          end

          app.get "/jobs/:id/edit" do
            @job = job_store.find(params["id"])
            halt 404, t("ui.errors.job_not_found") unless @job

            @page_title = t("ui.jobs.edit_title", name: @job["name"])
            @creating = false
            @initial_workspace_mode = @job["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : @job["workspace_mode"].to_s
            @confirm_workspace_mode = @initial_workspace_mode != Config::DEFAULT_WORKSPACE_MODE
            @error = nil
            load_job_form_helpers
            @inline_script =
              if @job["source_type"] == "inline"
                job_store.read_inline_script(@job["id"])
              else
                config.default_inline_script
              end
            erb :job_form
          end

          app.post "/jobs/:id" do
            existing = job_store.find(params["id"])
            halt 404, t("ui.errors.job_not_found") unless existing

            previous_mode = existing["workspace_mode"].to_s.empty? ? Config::DEFAULT_WORKSPACE_MODE : existing["workspace_mode"].to_s
            begin
              if Jobs.requires_workspace_consent?(params["workspace_mode"], previous_mode: previous_mode) && params["confirm_workspace_mode"] != "1"
                raise AuditManager::ValidationError, t("ui.jobs.error_workspace_consent")
              end

              effective_agent = AuditManager::AgentRegistry.effective_agent_type(params["agent_type"], default: config.default_agent_type)
              AuditManager::AgentDrafter.validate_draft_agent_args!(params["agent_args"], agent_type: effective_agent)
              merged = AuditManager::JobStore.sanitize_web_attrs(params).merge("id" => existing["id"])
              job = job_store.save(merged, inline_script: params["inline_script"], creating: false)
              redirect "/?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_updated", name: job["name"]))}"
            rescue AuditManager::ValidationError => e
              @page_title = t("ui.jobs.edit_title", name: existing["name"])
              @creating = false
              @initial_workspace_mode = previous_mode
              @confirm_workspace_mode = params["confirm_workspace_mode"] == "1"
              load_job_form_helpers
              @job = params.merge("id" => existing["id"])
              @inline_script = params["inline_script"].to_s
              @error = e.message
              status 422
              erb :job_form
            end
          end

          app.post "/jobs/:id/toggle" do
            # An unknown / malformed id raises ValidationError; the UI answer
            # for that is the same 404 as a missing job.
            job = begin
              job_store.toggle_enabled!(params["id"])
            rescue AuditManager::JobLockedError
              halt 409, t("ui.errors.job_locked")
            rescue AuditManager::ValidationError
              nil
            end
            halt 404, t("ui.errors.job_not_found") unless job

            state = job["enabled"] ? t("status.enabled") : t("status.paused")
            redirect "#{Jobs.return_path(request.referer)}?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_toggled", name: job["name"], state: state))}"
          end

          app.post "/jobs/:id/delete" do
            deleted = begin
              job_store.delete(params["id"])
            rescue AuditManager::JobLockedError
              halt 409, t("ui.errors.job_locked")
            rescue AuditManager::ValidationError
              false
            end
            halt 404, t("ui.errors.job_not_found") unless deleted

            redirect "#{Jobs.return_path(request.referer)}?notice=#{URI.encode_www_form_component(t("ui.jobs.notice_deleted", id: params["id"]))}"
          end

          app.post "/jobs/:id/run" do
            job = job_store.find(params["id"])
            halt 404, t("ui.errors.job_not_found") unless job

            dry_run = params["dry_run"] == "1"
            pid = spawn_runner(job["id"], dry_run: dry_run)
            mode = dry_run ? " [dry-run]" : ""

            redirect "#{Jobs.return_path(request.referer)}?notice=#{URI.encode_www_form_component("#{t("ui.jobs.notice_started", name: job["name"])}#{mode} (PID #{pid})")}"
          end
        end
      end
    end
  end
end
