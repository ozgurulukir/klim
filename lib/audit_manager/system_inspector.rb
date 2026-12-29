# frozen_string_literal: true

require "rbconfig"
require_relative "resource_id"

module AuditManager
  # Read-only runtime inspection for job locks, reports, diagnostics, and whitelisted logs.
  class SystemInspector
    ALLOWED_LOGS = {
      "ui-spawn" => "ui-spawn.log",
      "cron" => "cron.log"
    }.freeze
    # Internal locks in <locks_dir> that are never job or chain run locks.
    INTERNAL_LOCK_STEMS = %w[chains chains.json repos.json].freeze
    INTERNAL_LOCK_PREFIXES = %w[_ log-].freeze
    TAIL_CHUNK_BYTES = 64 * 1024
    MAX_TAIL_SCAN_BYTES = 1 * 1024 * 1024
    MAX_TAIL_LINES = 2_000

    def initialize(config)
      @config = config
      @report_store = ReportStore.new(config)
    end

    def job_running?(job_id)
      return false unless ResourceId.valid?(job_id.to_s)

      lock_probe_result(File.join(@config.locks_dir, "#{job_id}.lock"))
    end

    def chain_running?(chain_id)
      return false unless ResourceId.valid?(chain_id.to_s)

      lock_probe_result(File.join(@config.locks_dir, "chain-#{chain_id}.lock"))
    end

    # Currently held (or unreadable/unknown) job and chain run locks.
    # Entries with an unknown probe state are included so they are never
    # reported as idle; unheld lock files are omitted.
    def active_runs
      probe_lock_entries.filter_map do |entry|
        next if entry["state"] == :idle

        public_lock_entry(entry)
      end
    end

    # Both active and stale job/chain lock files for `klim locks`.
    # `active` is nil when the probe state is unknown (symlink/unreadable).
    def lock_entries
      probe_lock_entries.map do |entry|
        public_lock_entry(entry).merge(
          "active" => case entry["state"]
                      when :active then true
                      when :idle   then false
                      end
        )
      end
    end

    # Fail-safe check used by GC: any active or unknown chain lock, or an
    # unreadable locks directory, means a chain may be running.
    def any_chain_running?
      return false unless Dir.exist?(@config.locks_dir)

      Dir.children(@config.locks_dir).any? do |entry|
        kind, _id = classify_lock_entry(entry)
        next false unless kind == "chain"

        lock_state(File.join(@config.locks_dir, entry)) != :idle
      rescue Errno::ENOENT
        false
      rescue SystemCallError
        true
      end
    rescue Errno::ENOENT
      # The locks dir vanished during enumeration: no chain locks can be held.
      false
    rescue SystemCallError
      # Enumeration itself failed (e.g. unreadable locks dir): fail safe
      # and assume a chain may be running so GC deletes nothing.
      true
    end

    def latest_report_path(job)
      @report_store.latest_report_path(job)
    end

    def err_log_for_report(report_file)
      @report_store.err_log_for_report(report_file)
    end

    def nonempty_err_log_for_report(report_file)
      @report_store.nonempty_err_log_for_report(report_file)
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
      return empty_log_payload(key, filename) if File.symlink?(path)
      return empty_log_payload(key, filename) unless File.file?(path)

      File.open(path, read_open_flags) do |file|
        stat = file.stat
        return empty_log_payload(key, filename) unless stat.file?

        count = tail_lines.to_i.clamp(0, MAX_TAIL_LINES)
        tail = read_tail_lines_from_io(file, count, size: stat.size)
        {
          key: key,
          filename: filename,
          exists: true,
          total_lines: count_lines_from_io(file),
          shown_lines: tail.size,
          size_bytes: stat.size,
          updated_at: stat.mtime,
          lines: tail,
          content: tail.join("\n")
        }
      end
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENXIO
      empty_log_payload(key, filename)
    end

    # Walks backwards from EOF in bounded chunks, so a multi-gigabyte log
    # never allocates more than one chunk plus the requested tail.
    def read_tail_lines(path, count, max_scan_bytes: MAX_TAIL_SCAN_BYTES)
      return [] if count <= 0 || File.symlink?(path)
      return [] unless File.file?(path)

      File.open(path, read_open_flags) do |file|
        stat = file.stat
        return [] unless stat.file?

        read_tail_lines_from_io(file, count, size: stat.size, max_scan_bytes: max_scan_bytes)
      end
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENXIO
      []
    end

    def count_lines(path)
      return 0 if File.symlink?(path)
      return 0 unless File.file?(path)

      File.open(path, read_open_flags) do |file|
        return 0 unless file.stat.file?

        count_lines_from_io(file)
      end
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENXIO
      0
    end

    def clear_log!(key)
      filename = ALLOWED_LOGS[key.to_s]
      return false unless filename

      @config.ensure_directories!
      path = File.join(@config.logs_dir, filename)
      LogWriter.with_lock(path) do
        return false if File.symlink?(path)

        flags = File::WRONLY | File::CREAT | File::TRUNC | nofollow_flag
        File.open(path, flags, 0o600) { |_file| nil }
      end
      true
    rescue Errno::ELOOP
      false
    end

    private

    def lock_probe_result(lock_path)
      case lock_state(lock_path)
      when :active  then true
      when :unknown then :unknown
      else false
      end
    end

    # Returns :active (exclusive holder), :idle (unheld lock file or missing),
    # or :unknown (symlink/unreadable). A shared non-blocking probe detects an
    # active exclusive holder without claiming the lock or reporting other
    # read-only probes as a running job.
    def lock_state(lock_path)
      return :unknown if File.symlink?(lock_path)
      return :idle unless File.exist?(lock_path)

      mode = Platform.windows? ? File::RDWR : File::RDONLY
      mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      File.open(lock_path, mode) do |f|
        if f.flock(File::LOCK_SH | File::LOCK_NB)
          f.flock(File::LOCK_UN)
          :idle
        else
          :active
        end
      end
    rescue Errno::ENOENT
      :idle
    rescue SystemCallError
      # A lock we cannot even open is not evidence of an idle run. Callers
      # treat :unknown as busy so a duplicate run is never started.
      :unknown
    end

    def probe_lock_entries
      return [] unless Dir.exist?(@config.locks_dir)

      entries = Dir.children(@config.locks_dir).filter_map do |entry|
        kind, id = classify_lock_entry(entry)
        next unless kind

        path = File.join(@config.locks_dir, entry)
        { "kind" => kind, "id" => id, "lock_file" => path, "state" => lock_state(path) }
      rescue Errno::ENOENT
        nil
      rescue SystemCallError
        { "kind" => kind, "id" => id, "lock_file" => path, "state" => :unknown }
      end
      entries.sort_by { |entry| entry["lock_file"] }
    rescue SystemCallError
      []
    end

    def classify_lock_entry(name)
      return nil unless name.is_a?(String) && name.valid_encoding? && name.end_with?(".lock")

      stem = name.delete_suffix(".lock")
      return nil if INTERNAL_LOCK_STEMS.include?(stem)
      return nil if INTERNAL_LOCK_PREFIXES.any? { |prefix| stem.start_with?(prefix) }
      return nil if stem.include?(".")

      if stem.start_with?("chain-")
        id = stem.delete_prefix("chain-")
        return ["chain", id] if ResourceId.valid?(id)

        return nil
      end

      return ["job", stem] if ResourceId.valid?(stem)

      nil
    end

    def public_lock_entry(entry)
      result = {
        "kind" => entry["kind"],
        "id" => entry["id"],
        "lock_file" => entry["lock_file"]
      }
      result["status"] = "unknown" if entry["state"] == :unknown
      result
    end

    def read_tail_lines_from_io(io, count, size: nil, max_scan_bytes: MAX_TAIL_SCAN_BYTES)
      return [] if count <= 0

      position = size || io.stat.size
      scanned = 0
      chunks = []
      newlines = 0
      while position.positive? && newlines <= count && scanned < max_scan_bytes
        length = [TAIL_CHUNK_BYTES, position, max_scan_bytes - scanned].min
        position -= length
        io.seek(position, IO::SEEK_SET)
        chunk = io.read(length).to_s.b
        break if chunk.empty?

        scanned += chunk.bytesize
        newlines += chunk.count("\n")
        chunks << chunk
      end
      return [] if chunks.empty?

      buffer = chunks.reverse.join
      buffer.force_encoding(Encoding::UTF_8).scrub.lines(chomp: true).last(count) || []
    end

    def count_lines_from_io(io)
      io.seek(0, IO::SEEK_SET)
      newlines = 0
      last_byte = nil
      while (chunk = io.read(TAIL_CHUNK_BYTES))
        newlines += chunk.count("\n")
        last_byte = chunk.getbyte(-1)
      end
      newlines + (last_byte && last_byte != 0x0A ? 1 : 0)
    end

    def empty_log_payload(key, filename)
      {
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

    def read_open_flags
      File::RDONLY | File::BINARY | nofollow_flag | nonblock_flag
    end

    def nofollow_flag
      defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0
    end

    def nonblock_flag
      defined?(File::NONBLOCK) ? File::NONBLOCK : 0
    end
  end
end
