# frozen_string_literal: true

require "uri"

module AuditManager
  module Web
    module Routes
      module Chains
        def self.registered(app)
          app.get "/chains" do
            @page_title = t("ui.chains.page_title")
            @chains = chain_store.all
            @jobs_by_id = job_store.all.to_h { |j| [j["id"], j] }
            @latest_runs = @chains.to_h { |c| [c["id"], chain_store.latest_run(c["id"])] }
            raw_group = params["group"].to_s.strip
            @group_by = %w[none repo].include?(raw_group) ? raw_group : "none"
            @chain_groups =
              if @group_by == "repo"
                build_chain_repo_groups(@chains, jobs_by_id: @jobs_by_id)
              else
                []
              end
            @notice = params["notice"]
            @error = params["error"]
            erb :chains
          end

          app.get "/chains/new" do
            @page_title = t("ui.chains.new_title")
            @creating = true
            @jobs = job_store.all
            @agents = AgentRegistry.all_with_status
            @prefill_intent = params["intent"].to_s.strip
            @chain = {
              "id" => "",
              "name" => "",
              "description" => "",
              "enabled" => Config::DEFAULT_CHAIN_ENABLED,
              "steps" => [],
              "cron_expr" => "",
              "stop_on_error" => Config::DEFAULT_CHAIN_STOP_ON_ERROR,
              "handoff_mode" => Config::DEFAULT_HANDOFF_MODE
            }
            @error = nil
            erb :chain_form
          end

          app.post "/chains" do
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

          app.get "/chains/:id/edit" do
            @chain = chain_store.find(params["id"])
            halt 404, t("ui.errors.chain_not_found") unless @chain

            @page_title = t("ui.chains.edit_title", name: @chain["name"])
            @creating = false
            @jobs = job_store.all
            @agents = AgentRegistry.all_with_status
            @error = nil
            erb :chain_form
          end

          app.post "/chains/:id" do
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
              saved = chain_store.save(existing.merge(attrs), creating: false)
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

          app.post "/chains/:id/run" do
            chain = chain_store.find(params["id"])
            halt 404, t("ui.errors.chain_not_found") unless chain

            jobs_by_id = job_store.all.to_h { |job| [job["id"], job] }
            missing = chain["steps"].reject { |job_id| jobs_by_id.key?(job_id) }.uniq
            unless missing.empty?
              msg = t("ui.chains.error_missing_jobs", name: chain["name"], ids: missing.join(", "))
              redirect "/chains?error=#{URI.encode_www_form_component(msg)}"
            end

            dry_run = params["dry_run"] == "1"
            pid = spawn_chain_runner(chain["id"], dry_run: dry_run)
            key = dry_run ? "ui.chains.notice_dry_run_started" : "ui.chains.notice_run_started"
            redirect "/chains?notice=#{URI.encode_www_form_component(t(key, name: chain["name"], pid: pid))}"
          end

          app.post "/chains/:id/toggle" do
            chain = begin
              chain_store.toggle_enabled!(params["id"])
            rescue AuditManager::ValidationError
              nil
            end
            halt 404, t("ui.errors.chain_not_found") unless chain

            key = chain["enabled"] ? "ui.chains.notice_enabled" : "ui.chains.notice_paused"
            redirect "/chains?notice=#{URI.encode_www_form_component(t(key, name: chain["name"]))}"
          end

          app.post "/chains/:id/delete" do
            deleted = begin
              chain_store.delete(params["id"])
            rescue AuditManager::ValidationError
              false
            end
            halt 409, t("ui.errors.chain_delete_locked") if deleted == :locked
            halt 404, t("ui.errors.chain_not_found") unless deleted

            redirect "/chains?notice=#{URI.encode_www_form_component(t("ui.chains.notice_deleted", id: params["id"]))}"
          end

          app.get "/chains/:id/runs" do
            @chain = chain_store.find(params["id"])
            halt 404, t("ui.errors.chain_not_found") unless @chain

            @runs = chain_store.list_runs(@chain["id"], limit: 30)
            run_id = params["run_id"].to_s
            halt 400, "Invalid run_id encoding." unless run_id.valid_encoding?

            @selected_run =
              if params["run_id"] && !run_id.strip.empty?
                chain_store.read_run(@chain["id"], run_id)
              else
                @runs.first
              end
            @page_title = t("ui.chains.runs_title", name: @chain["name"])
            erb :chain_run
          end
        end
      end
    end
  end
end
