# frozen_string_literal: true

require "json"

module AuditManager
  module Web
    module Routes
      module API
        MAX_BULK_CREATE_JOBS = 500

        def self.registered(app)
          app.post "/api/jobs" do
            payload = parse_json_or_params
            unless payload.is_a?(Hash)
              return json_response({ "ok" => false, "error" => "Request body must be a JSON object." }, status: 400)
            end

            items =
              if payload["jobs"].is_a?(Array)
                payload["jobs"]
              elsif payload["id"]
                [payload]
              else
                []
              end

            if items.empty?
              return json_response({ "ok" => false, "error" => "No job definitions provided." }, status: 422)
            end

            if items.size > MAX_BULK_CREATE_JOBS
              return json_response(
                {
                  "ok" => false,
                  "error" => "Cannot create #{items.size} jobs because the batch limit is #{MAX_BULK_CREATE_JOBS}. " \
                             "To fix, split the request into smaller batches."
                },
                status: 413
              )
            end

            existing_records = job_store.all
            existing_ids = existing_records.to_set { |j| j["id"] }
            skipped_existing = []
            errors = []
            # Validate the whole batch before writing so one bad item cannot
            # leave partial jobs behind, matching /reports/bulk_delete.
            pending = []

            items.each do |raw|
              unless raw.is_a?(Hash)
                errors << "(invalid item): each job must be a JSON object."
                next
              end

              id = raw["id"].to_s.strip
              if !id.empty? && existing_ids.include?(id)
                skipped_existing << id
                next
              end

              attrs = {
                "id" => id,
                "name" => raw["name"],
                "repo_dir" => raw["repo_dir"],
                "workspace_mode" => raw["workspace_mode"].to_s.strip.empty? ? Config::DEFAULT_WORKSPACE_MODE : raw["workspace_mode"],
                "agent_type" => raw["agent_type"],
                "agent_bin" => raw["agent_bin"],
                "agent_model" => raw["agent_model"],
                "agent_args" => raw["agent_args"],
                "base_ref" => raw["base_ref"],
                "source_type" => raw["source_type"].to_s.strip.empty? ? Config::DEFAULT_SOURCE_TYPE : raw["source_type"],
                "audit_prompt" => raw["audit_prompt"],
                "context_report_path" => raw["context_report_path"],
                "script_path" => raw["script_path"],
                "timeout_sec" => raw["timeout_sec"] || Config::DEFAULT_TIMEOUT_SEC,
                "cron_expr" => raw["cron_expr"].to_s,
                "enabled" => raw.key?("enabled") ? raw["enabled"] : Config::DEFAULT_JOB_ENABLED
              }

              begin
                if Jobs.requires_workspace_consent?(attrs["workspace_mode"], previous_mode: Config::DEFAULT_WORKSPACE_MODE) &&
                   payload["confirm_workspace_mode"] != "1"
                  raise AuditManager::ValidationError,
                        "Cannot create job '#{id}' in workspace_mode '#{attrs["workspace_mode"]}' without confirm_workspace_mode=1."
                end
                effective_agent = AuditManager::AgentRegistry.effective_agent_type(attrs["agent_type"], default: config.default_agent_type)
                AuditManager::AgentDrafter.validate_draft_agent_args!(attrs["agent_args"], agent_type: effective_agent)
                validated = job_store.validate(attrs, inline_script: raw["inline_script"])
                clash = AuditManager::ResourceId.clash_for(existing_records, validated["id"])
                if clash
                  raise AuditManager::ValidationError,
                        "Cannot save job '#{validated["id"]}' because it conflicts with existing job '#{clash["id"]}' " \
                        "on case-insensitive filesystems. To fix, choose a different job ID."
                end
                existing_ids.add(validated["id"])
                existing_records << { "id" => validated["id"] }
                pending << [attrs, raw["inline_script"]]
              rescue AuditManager::ValidationError => e
                errors << "#{id.empty? ? "(unnamed)" : id}: #{e.message}"
              end
            end

            unless errors.empty?
              return json_response(
                { "ok" => false, "created" => [], "skipped_existing" => skipped_existing, "errors" => errors },
                status: 422
              )
            end

            created = []
            pending.each do |attrs, inline_script|
              created << job_store.save(attrs, inline_script: inline_script, creating: true)
            rescue AuditManager::ValidationError => e
              id = attrs["id"].to_s.strip
              errors << "#{id.empty? ? "(unnamed)" : id}: #{e.message}"
            end

            json_response(
              {
                "ok" => errors.empty?,
                "created" => created,
                "skipped_existing" => skipped_existing,
                "errors" => errors
              },
              status: errors.empty? ? 201 : 422
            )
          rescue JSON::ParserError, EncodingError, ArgumentError
            json_response({ "ok" => false, "error" => "Invalid JSON request body." }, status: 400)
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

          app.get "/api/status" do
            jobs = job_store.all
            snapshot = history_store.status_snapshot
            json_response(
              {
                running_job_ids: running_job_ids(jobs),
                total_runs: snapshot[:total],
                last_run_at: snapshot[:last_run_at],
                active_runs: inspector.active_runs
              }
            )
          end

          app.get "/api/prompts" do
            json_response(prompt_store.all)
          end

          app.get "/api/agents" do
            json_response(AgentRegistry.all_with_status)
          end

          # POST (not GET) so verify_same_origin! applies: a cross-site page
          # must not be able to trigger inspection of an attacker-placed repo.
          app.post "/api/repo-inspect" do
            requested = begin
              params["path"].to_s.strip
            rescue ArgumentError
              nil
            end
            return json_response({ "ok" => false, "error" => "Invalid path." }, status: 400) if requested.nil?

            # Allowed roots mirror exactly what the job form can offer: the Klim
            # install root, every configured job's repo_dir, and the local repos
            # the quick-pick dropdown discovers (GitInspector.discover_local_repos).
            # Without the discovered set, picking a fresh repo in the dropdown
            # made Verify Repo fail with "not a configured local repository"
            # even though the UI itself offered that path.
            # Discovery is best-effort: an undecodable home path or other
            # discovery failure must fall back to the remaining roots (403 for
            # anything outside them), never surface as a 500.
            discovered =
              begin
                GitInspector.discover_local_repos
              rescue StandardError
                # Discovery only widens the allowed set; any failure drops it
                # so the endpoint fails closed on the remaining roots.
                []
              end
            allowed = ([config.root_dir] + job_store.all.map { |j| j["repo_dir"].to_s } + discovered).uniq.filter_map do |dir|
              File.realpath(dir)
            rescue SystemCallError, ArgumentError, EncodingError
              nil
            end
            if requested.empty?
              return json_response({ "ok" => false, "error" => "Path is required." }, status: 403)
            end

            # expand_path/realpath raise ArgumentError on NUL bytes and on
            # over-long names; treat those as a bad request instead of a 500.
            expanded = begin
              File.expand_path(requested)
            rescue ArgumentError
              nil
            end
            return json_response({ "ok" => false, "error" => "Invalid path." }, status: 400) if expanded.nil?

            real = begin
              File.realpath(requested)
            rescue StandardError
              expanded
            end
            # Only the root itself and its descendants are allowed. An
            # ancestor of a configured root is not authorized, even when it
            # happens to be a Git repository.
            contained = allowed.any? { |root| path_within_root?(real, root) }
            # Nonexistent paths are inert (inspect_detailed returns early).
            # Existing paths must stay inside an allowed root even when they
            # are Git repositories: a .git directory alone is not authority.
            exists = begin
              File.exist?(real)
            rescue ArgumentError, SystemCallError
              # Unrepresentable / unreadable paths cannot be inspected.
              nil
            end
            return json_response({ "ok" => false, "error" => "Invalid path." }, status: 400) if exists.nil?
            unless contained || !exists
              return json_response({ "ok" => false, "error" => "Path is not a configured local repository." }, status: 403)
            end

            json_response(GitInspector.inspect_detailed(real))
          end

          app.post "/api/script-check" do
            raw_ext = params["ext"].to_s.strip.downcase
            ext = %w[.sh .ps1].include?(raw_ext) ? raw_ext : config.default_script_ext
            res = script_store.check_syntax(params["content"].to_s, ext: ext)
            json_response(res)
          end
        end
      end
    end
  end
end
