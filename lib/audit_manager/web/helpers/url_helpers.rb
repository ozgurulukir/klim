# frozen_string_literal: true

require "uri"

module AuditManager
  module Web
    module Helpers
      # URL builders for dashboard, reports, jobs, and sorting/filter chips.
      module UrlHelpers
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

        def dashboard_sort_header(column, label, extra_class: "")
          active = @sort == column
          direction = @sort_dir == "asc" ? "ascending" : "descending"
          aria_sort = active ? direction : "none"
          indicator = active ? { "ascending" => "↑", "descending" => "↓" }.fetch(direction) : "↕"
          classes = ["sortable-col", extra_class].reject(&:empty?).join(" ")
          link = %(<a class="sort-link" href="#{h(dashboard_sort_url(column))}" aria-label="#{h(t("ui.dashboard.sort_by", column: label))}">#{h(label)} <span class="sort-indicator" aria-hidden="true">#{indicator}</span></a>)
          %(<th scope="col" class="#{classes}" aria-sort="#{aria_sort}">#{link}</th>)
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
      end
    end
  end
end
