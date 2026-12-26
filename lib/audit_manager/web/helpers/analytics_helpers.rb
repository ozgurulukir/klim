# frozen_string_literal: true

module AuditManager
  module Web
    module Helpers
      # Grouping and breakdown aggregations behind dashboard/report views.
      module AnalyticsHelpers
        def running_job_ids(jobs = job_store.all)
          jobs.each_with_object([]) do |job, list|
            list << job["id"] if inspector.job_running?(job["id"])
          end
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
      end
    end
  end
end
