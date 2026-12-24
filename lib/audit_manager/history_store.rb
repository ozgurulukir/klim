# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  class HistoryStore
    MAX_BYTES = 5 * 1024 * 1024
    KEEP_RECORDS = 5_000
    TAIL_CHUNK_BYTES = 64 * 1024
    SNAPSHOT_CACHE_MUTEX = Mutex.new
    SNAPSHOT_CACHE_MAX_ENTRIES = 64
    @snapshot_cache = {}

    class << self
      def cached_snapshot(path, stamp)
        SNAPSHOT_CACHE_MUTEX.synchronize do
          entry = @snapshot_cache[path]
          entry && entry[:stamp] == stamp ? entry[:snapshot] : nil
        end
      end

      def store_snapshot(path, stamp, snapshot)
        SNAPSHOT_CACHE_MUTEX.synchronize do
          @snapshot_cache.shift while @snapshot_cache.size >= SNAPSHOT_CACHE_MAX_ENTRIES && !@snapshot_cache.key?(path)
          stored = snapshot.dup
          stored[:last_run_at] = stored[:last_run_at].dup.freeze if stored[:last_run_at].is_a?(String)
          @snapshot_cache[path] = { stamp: stamp, snapshot: stored.freeze }
        end
      end

      def invalidate_cache(path)
        expanded = File.expand_path(path)
        SNAPSHOT_CACHE_MUTEX.synchronize { @snapshot_cache.delete(expanded) }
      end
    end

    def initialize(config)
      @config = config
      @config.ensure_directories!
    end

    def append(record)
      line = JSON.generate(record) + "\n"
      with_exclusive_lock do
        File.open(@config.history_file, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |f|
          f.write(line)
          f.flush
        end
        self.class.invalidate_cache(@config.history_file)
        begin
          trim_if_oversized_locked
        rescue SystemCallError => e
          # The record is already durable. Signal retention separately so a
          # caller can keep the run result instead of mistaking this for a
          # failed persistence and writing a duplicate error record.
          raise RetentionError, "History retention failed after the record was persisted: #{e.message}"
        end
      end
      record
    end

    def all(limit: nil)
      return [] unless File.exist?(@config.history_file)

      return [] if limit && limit <= 0
      return tail(limit) if limit

      entries = []
      with_shared_lock do
        File.open(@config.history_file, File::RDONLY) do |file|
          file.each_line do |line|
            parsed = parse_record_line(line)
            entries << parsed if parsed
          end
        end
      end

      entries.reverse!
      entries
    end

    # Newest-first records without reading the whole file: seeks backwards
    # from EOF in bounded chunks and stops once `limit` valid records exist.
    def tail(limit)
      return [] if limit <= 0
      return [] unless File.exist?(@config.history_file)

      entries = []
      with_shared_lock do
        return [] unless File.exist?(@config.history_file)

        File.open(@config.history_file, File::RDONLY | File::BINARY) do |file|
          position = file.stat.size
          remainder_chunks = []

          while position.positive? && entries.size < limit
            length = [TAIL_CHUNK_BYTES, position].min
            position -= length
            file.seek(position, IO::SEEK_SET)
            chunk = file.read(length).to_s.b
            break if chunk.empty?

            last_nl = chunk.rindex("\n")
            if last_nl.nil?
              remainder_chunks << chunk
              next
            end

            tail_piece = chunk.byteslice((last_nl + 1)..)
            pending = assemble_line(remainder_chunks, tail_piece)
            unless pending.empty?
              parsed = parse_record_line(pending)
              entries << parsed if parsed
              break if entries.size >= limit
            end

            first_nl = chunk.index("\n")
            if first_nl < last_nl
              middle = chunk.byteslice((first_nl + 1)...last_nl)
              middle.split("\n").reverse_each do |line|
                parsed = parse_record_line(line)
                next unless parsed

                entries << parsed
                break if entries.size >= limit
              end
              break if entries.size >= limit
            end

            head_piece = chunk.byteslice(0, first_nl)
            if position.positive?
              remainder_chunks << head_piece unless head_piece.empty?
            elsif !head_piece.empty?
              parsed = parse_record_line(head_piece)
              entries << parsed if parsed && entries.size < limit
            end
          end

          if entries.size < limit && !remainder_chunks.empty?
            parsed = parse_record_line(remainder_chunks.reverse.join)
            entries << parsed if parsed
          end
        end
      end
      entries
    rescue Errno::ENOENT
      []
    end

    # Single-pass valid-record count and latest timestamp, cached by file
    # identity so polling `/api/status` avoids re-parsing unchanged history.
    def status_snapshot
      return { total: 0, last_run_at: nil } unless File.exist?(@config.history_file)

      path = File.expand_path(@config.history_file)
      with_shared_lock do
        return { total: 0, last_run_at: nil } unless File.exist?(path)

        File.open(path, File::RDONLY | File::BINARY) do |file|
          stamp = file_stamp(file.stat)
          cached = self.class.cached_snapshot(path, stamp)
          return cached.dup if cached

          snapshot = scan_status_snapshot(file)
          self.class.store_snapshot(path, stamp, snapshot)
          snapshot.dup
        end
      end
    rescue SystemCallError
      { total: 0, last_run_at: nil }
    end

    # Count only valid parsed records, matching `all` and `summary` so
    # `/api/status` total_runs never disagrees with the visible history.
    def count
      status_snapshot[:total]
    end

    def summary(records = nil)
      runs = (records || all).grep(Hash)
      total = runs.size
      counts = { "ok" => 0, "error" => 0, "timeout" => 0, "skipped_locked" => 0 }
      durations = []
      last_by_job = {}

      runs.each do |run|
        next unless run.is_a?(Hash)

        status = run["status"].to_s
        counts[status] = (counts[status] || 0) + 1
        durations << run["duration_sec"].to_f if run["duration_sec"].is_a?(Numeric)

        jid = run["job_id"]
        last_by_job[jid] ||= run if jid
      end

      avg_duration = durations.empty? ? 0.0 : (durations.sum / durations.size).round(2)

      {
        "total" => total,
        "ok" => counts["ok"],
        "error" => counts["error"],
        "timeout" => counts["timeout"],
        "skipped_locked" => counts["skipped_locked"],
        "avg_duration_sec" => avg_duration,
        "last_run_at" => runs.first&.dig("timestamp"),
        "last_by_job" => last_by_job
      }
    end

    private

    # All append/trim/read operations coordinate on a stable lock file rather
    # than the history inode: retention replaces the file via rename, so the
    # inode changes and locking it would let a reader wait on the wrong file.
    # Readers take LOCK_SH across the whole read+parse window (#71); writers
    # take LOCK_EX. A reader therefore never observes a partial rewrite.
    def lock_path
      File.join(@config.locks_dir, "_history_store.lock")
    end

    def with_exclusive_lock(&)
      AtomicFile.with_lock(lock_path, &)
    end

    def with_shared_lock
      FileUtils.mkdir_p(File.dirname(lock_path))
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_SH)
        yield
      ensure
        file.flock(File::LOCK_UN)
      end
    end

    def assemble_line(remainder_chunks, tail_piece)
      return tail_piece if remainder_chunks.empty?

      remainder_chunks << tail_piece unless tail_piece.empty?
      assembled = remainder_chunks.reverse.join
      remainder_chunks.clear
      assembled
    end

    def file_stamp(stat)
      [stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
    end

    def scan_status_snapshot(file)
      total = 0
      last_run_at = nil
      file.each_line do |line|
        parsed = parse_record_line(line)
        next unless parsed

        total += 1
        last_run_at = parsed["timestamp"]
      end
      { total: total, last_run_at: last_run_at }
    end

    def parse_record_line(line)
      text = line.dup.force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      stripped = text.strip
      return nil if stripped.empty?

      parsed = JSON.parse(stripped)
      parsed if parsed.is_a?(Hash)
    rescue JSON::ParserError, EncodingError, ArgumentError
      nil
    end

    # Retention: once the file grows past MAX_BYTES, build the retained lines
    # in a temp file and atomically rename it over the history file. Caller
    # must already hold `with_exclusive_lock` so append and trim execute as
    # one atomic critical section (AtomicFile.with_lock is not reentrant).
    def trim_if_oversized_locked
      path = @config.history_file
      return unless File.exist?(path) && File.size(path) > MAX_BYTES

      lines = File.binread(path).lines
      kept = retained_lines(lines)
      return if kept == lines

      tmp = "#{path}.tmp.#{Process.pid}.#{Thread.current.object_id}"
      begin
        File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |f|
          kept.each { |line| f.write(line.b) }
          f.flush
        end
        File.rename(tmp, path)
        self.class.invalidate_cache(path)
      ensure
        FileUtils.rm_f(tmp)
      end
    end

    # Keep the newest KEEP_RECORDS lines, walking newest-to-oldest so a single
    # oversized line cannot wipe out the whole history. An oversized newest line
    # is capped into a valid JSON record; other oversized lines are skipped.
    def retained_lines(lines)
      kept = []
      bytes = 0
      lines.last(KEEP_RECORDS).reverse_each.with_index do |line, index|
        candidate = index.zero? ? cap_oversized_line(line) : line
        next unless candidate && candidate.bytesize <= MAX_BYTES
        next if bytes + candidate.bytesize > MAX_BYTES

        kept << candidate
        bytes += candidate.bytesize
      end
      kept.reverse
    end

    def cap_oversized_line(line)
      return line if line.bytesize <= MAX_BYTES

      text = line.dup.force_encoding(Encoding::UTF_8)
      return nil unless text.valid_encoding?

      record = JSON.parse(text.strip)
      return nil unless record.is_a?(Hash)

      loop do
        excess = JSON.generate(record).bytesize + 1 - MAX_BYTES
        break if excess <= 0

        key, value = record.select { |_, v| v.is_a?(String) && !v.empty? }.max_by { |_, v| v.bytesize }
        return nil unless key

        # Shrink the longest string field with margin for JSON escaping.
        keep = [value.bytesize - excess - 16, 0].max
        new_value = value.byteslice(0, keep).scrub("")
        return nil if new_value == value

        record[key] = new_value
      end
      JSON.generate(record) + "\n"
    rescue JSON::ParserError, EncodingError, ArgumentError
      nil
    end
  end
end
