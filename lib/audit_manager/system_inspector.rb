# frozen_string_literal: true

require "rbconfig"
require "set"

module AuditManager
  # Read-only runtime inspection for job locks, reports, diagnostics, and whitelisted logs.
  class SystemInspector
    ALLOWED_LOGS = {
      "ui-spawn" => "ui-spawn.log",
      "cron" => "cron.log"
    }.freeze

    def initialize(config)
      @config = config
    end

    def job_running?(job_id)
      return false unless job_id.to_s.match?(JobStore::JOB_ID_REGEX)

      lock_path = File.join(@config.locks_dir, "#{job_id}.lock")
      return false unless File.exist?(lock_path)

      File.open(lock_path, File::RDWR) do |f|
        if f.flock(File::LOCK_EX | File::LOCK_NB)
          f.flock(File::LOCK_UN)
          false
        else
          true
        end
      end
    rescue SystemCallError
      false
    end

    def latest_report_path(job)
      return nil unless job.is_a?(Hash) && job["id"].to_s.match?(JobStore::JOB_ID_REGEX)

      report_dir = File.expand_path(job["report_dir"] || @config.reports_dir)
      latest = File.join(report_dir, "latest-#{job["id"]}.md")
      return nil unless File.exist?(latest)

      File.realpath(latest)
    rescue SystemCallError
      nil
    end

    def err_log_for_report(report_file)
      return nil if report_file.to_s.empty?

      candidate = report_file.sub(/\.md\z/, ".err.log")
      File.file?(candidate) ? candidate : nil
    end

    def list_reports(roots, jobs: [], runs: [])
      jobs_by_id = jobs.each_with_object({}) { |j, h| h[j["id"]] = j }
      runs_by_path = {}
      runs.each do |run|
        rf = run["report_file"].to_s
        next if rf.empty? || !File.file?(rf)

        real = File.realpath(rf)
        runs_by_path[real] ||= run
      rescue SystemCallError
        next
      end

      latest_targets = Set.new
      jobs.each do |job|
        lp = latest_report_path(job)
        latest_targets << lp if lp
      end

      seen = Set.new
      items = []

      roots.each do |root|
        next unless Dir.exist?(root)

        Dir.glob(File.join(root, "*.md")).each do |entry|
          basename = File.basename(entry)
          if basename.start_with?("latest-")
            next if File.symlink?(entry)

            inferred = basename.delete_prefix("latest-").delete_suffix(".md")
            next if Dir.glob(File.join(root, "audit-#{inferred}-*.md")).any?
          end
          next unless File.file?(entry)

          real = File.realpath(entry)
          next if seen.include?(real)

          seen << real
          run = runs_by_path[real]
          inferred_job_id = run&.dig("job_id") || infer_job_id_from_filename(basename)
          job = inferred_job_id ? jobs_by_id[inferred_job_id] : nil
          stat = File.stat(real)
          err_path = err_log_for_report(real)

          items << {
            "path" => real,
            "filename" => File.basename(real),
            "size" => stat.size,
            "mtime" => stat.mtime.iso8601,
            "mtime_epoch" => stat.mtime.to_f,
            "job_id" => inferred_job_id,
            "job_name" => run&.dig("job_name") || job&.dig("name"),
            "status" => run&.dig("status"),
            "agent_type" => run&.dig("agent_type") || job&.dig("agent_type"),
            "err_log" => err_path,
            "is_latest" => latest_targets.include?(real)
          }
        rescue SystemCallError
          next
        end
      end

      items.sort_by { |item| -item["mtime_epoch"] }
    end

    def delete_report!(safe_path)
      return false unless safe_path && File.file?(safe_path)
      return false unless safe_path.end_with?(".md", ".err.log")

      dir = File.dirname(safe_path)
      err_path = safe_path.end_with?(".md") ? err_log_for_report(safe_path) : nil

      File.delete(safe_path)
      File.delete(err_path) if err_path && File.file?(err_path)

      # Clean up broken latest-*.md symlinks pointing to the deleted report
      if Dir.exist?(dir)
        Dir.glob(File.join(dir, "latest-*.md")).each do |link|
          next unless File.symlink?(link)

          target = File.expand_path(File.readlink(link), dir)
          File.delete(link) if target == safe_path && !File.exist?(link)
        rescue SystemCallError
          next
        end
      end

      true
    rescue SystemCallError
      false
    end

    def doctor_report(scheduler:)
      @config.ensure_directories!
      sched_bin =
        case scheduler.backend
        when :task_scheduler then "schtasks"
        when :launchd        then "launchctl"
        else "crontab"
        end

      agents = AgentRegistry.all_with_status
      {
        "version" => AuditManager::VERSION,
        "ruby_version" => RUBY_VERSION,
        "platform" => Platform.os.to_s,
        "host_os" => RbConfig::CONFIG["host_os"],
        "data_dir" => @config.data_dir,
        "data_dir_writable" => File.writable?(@config.data_dir),
        "git_path" => AgentRegistry.resolve_binary("git"),
        "scheduler_backend" => scheduler.backend.to_s,
        "scheduler_bin" => sched_bin,
        "scheduler_available" => !AgentRegistry.resolve_binary(sched_bin).nil?,
        "agents" => agents,
        "installed_agents_count" => agents.count { |a| a["installed"] }
      }
    end

    def read_log(key, tail_lines: 200)
      filename = ALLOWED_LOGS[key.to_s]
      return nil unless filename

      path = File.join(@config.logs_dir, filename)
      return { key: key, filename: filename, exists: false, content: "" } unless File.file?(path)

      lines = File.readlines(path, chomp: true)
      {
        key: key,
        filename: filename,
        exists: true,
        total_lines: lines.size,
        content: lines.last(tail_lines).join("\n")
      }
    end

    def clear_log!(key)
      filename = ALLOWED_LOGS[key.to_s]
      return false unless filename

      @config.ensure_directories!
      path = File.join(@config.logs_dir, filename)
      File.write(path, "")
      true
    end

    private

    def infer_job_id_from_filename(filename)
      if (m = filename.match(/\Aaudit-(.+)-\d{8}-\d{6}\.md\z/))
        m[1]
      elsif (m = filename.match(/\Alatest-(.+)\.md\z/))
        m[1]
      end
    end
  end
end
