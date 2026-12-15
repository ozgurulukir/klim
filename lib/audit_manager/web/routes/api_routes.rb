# frozen_string_literal: true

require "json"

module AuditManager
  module Web
    module Routes
      module API
        def self.registered(app)
          app.post "/api/jobs" do
            content_type :json
            payload = parse_json_or_params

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

          app.post "/api/chains/draft" do
            handle_draft_request do |payload|
              chain_drafter.draft(
                intent: payload["intent"],
                agent_type: payload["agent_type"],
                agent_args: payload["agent_args"]
              )
            end
          end

          app.post "/api/jobs/draft" do
            handle_draft_request do |payload|
              resource_drafter.draft_job(
                intent: payload["intent"],
                agent_type: payload["agent_type"],
                agent_args: payload["agent_args"]
              )
            end
          end

          app.post "/api/prompts/draft" do
            handle_draft_request do |payload|
              resource_drafter.draft_prompt(
                intent: payload["intent"],
                agent_type: payload["agent_type"],
                agent_args: payload["agent_args"]
              )
            end
          end

          app.post "/api/scripts/draft" do
            handle_draft_request do |payload|
              resource_drafter.draft_script(
                intent: payload["intent"],
                agent_type: payload["agent_type"],
                agent_args: payload["agent_args"]
              )
            end
          end

          app.get "/api/agents" do
            content_type :json
            JSON.generate(AgentRegistry.all_with_status)
          end

          app.get "/api/repo-inspect" do
            content_type :json
            JSON.generate(GitInspector.inspect_detailed(params["path"]))
          end

          app.post "/api/script-check" do
            content_type :json
            res = script_store.check_syntax(params["content"].to_s)
            JSON.generate(res)
          end
        end
      end
    end
  end
end
