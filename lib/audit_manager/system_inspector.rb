# frozen_string_literal: true

require "rbconfig"

module AuditManager
  # Read-only runtime inspection for job locks, reports, diagnostics, and whitelisted logs.
  class SystemInspector
    ALLOWED_LOGS = {
      "ui-spawn" => "ui-spawn.log",
      "cron" => "cron.log"
    }.freeze

    def initialize(config)
      @config = config
      @report_store = ReportStore.new(config)
    end

    def job_running?(job_id)
      return false unless job_id.to_s.valid_encoding? && job_id.to_s.match?(JobStore::JOB_ID_REGEX)

      lock_path = File.join(@config.locks_dir, "#{job_id}.lock")
      return :unknown if File.symlink?(lock_path)
      return false unless File.exist?(lock_path)

      mode = Platform.windows? ? File::RDWR : File::RDONLY
      mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      File.open(lock_path, mode) do |f|
        # Shared probe: detects an active exclusive holder without claiming the
        # lock exclusively or reporting other read-only probes as a running job.
        if f.flock(File::LOCK_SH | File::LOCK_NB)
          f.flock(File::LOCK_UN)
          false
        else
          true
        end
      end
    rescue Errno::ENOENT
      false
    rescue SystemCallError
      # A lock we cannot even open is not evidence of an idle job. Callers
      # treat :unknown as busy so a duplicate run is never started.
      :unknown
    end

    def latest_report_path(job)
      @report_store.latest_report_path(job)
    end

    def err_log_for_report(report_file)
      @report_store.err_log_for_report(report_file)
    end

    def list_reports(roots, jobs: [], runs: [])
      @report_store.list_reports(roots, jobs: jobs, runs: runs)
    end

    def delete_report!(safe_path)
      @report_store.delete_report!(safe_path)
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
      unless File.file?(path)
        return {
          key: key,
          filename: filename,
          exists: false,
          total_lines: 0,
          shown_lines: 0,
          size_bytes: 0,
          updated_at: nil,
          lines: [],
          content: ""
        }
      end

      stat = File.stat(path)
      count = tail_lines.to_i.clamp(0, 2_000)
      tail = read_tail_lines(path, count)
      {
        key: key,
        filename: filename,
        exists: true,
        total_lines: count_lines(path),
        shown_lines: tail.size,
        size_bytes: stat.size,
        updated_at: stat.mtime,
        lines: tail,
        content: tail.join("\n")
      }
    end

    # Walks backwards from EOF in bounded chunks, so a multi-gigabyte log
    # never allocates more than one chunk plus the requested tail.
    def read_tail_lines(path, count)
      return [] if count <= 0

      chunk_size = 64 * 1024
      position = File.size(path)
      buffer = +""
      newlines = 0
      while position.positive? && newlines <= count
        length = [chunk_size, position].min
        position -= length
        File.open(path, "rb") do |f|
          f.seek(position)
          chunk = f.read(length).to_s
          newlines += chunk.count("\n")
          buffer = chunk + buffer
        end
      end
      buffer.force_encoding(Encoding::UTF_8).scrub.lines(chomp: true).last(count) || []
    end

    def count_lines(path)
      newlines = 0
      last_byte = nil
      File.open(path, "rb") do |f|
        while (chunk = f.read(64 * 1024))
          newlines += chunk.count("\n")
          last_byte = chunk.getbyte(-1)
        end
      end
      newlines + (last_byte && last_byte != 0x0A ? 1 : 0)
    end

    def clear_log!(key)
      filename = ALLOWED_LOGS[key.to_s]
      return false unless filename

      @config.ensure_directories!
      path = File.join(@config.logs_dir, filename)
      File.write(path, "")
      true
    end
  end
end
