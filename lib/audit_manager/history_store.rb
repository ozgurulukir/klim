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
    DASHBOARD_STATUS_COUNTS = { "ok" => 0, "error" => 0, "timeout" => 0, "skipped_locked" => 0, "interrupted" => 0 }.freeze
    EMPTY_SNAPSHOT = {
      total: 0,
      last_run_at: nil,
      counts: DASHBOARD_STATUS_COUNTS,
      duration_sum: 0.0,
      duration_count: 0,
      last_by_job: {}.freeze
    }.freeze
    @snapshot_cache = {}

    # Shared accumulator for forward snapshot scans and reverse dashboard_page
    # scans. `newest_first` preserves newest-wins semantics for last_run_at and
    # last_by_job regardless of the iteration order.
    class SnapshotAccumulator
      def initialize(newest_first:)
        @newest_first = newest_first
        @total = 0
        @last_run_at = nil
        @last_run_at_set = false
        @counts = DASHBOARD_STATUS_COUNTS.dup
        @duration_sum = 0.0
        @duration_count = 0
        @last_by_job = {}
      end

      def add(parsed)
        @total += 1
        unless @last_run_at_set && @newest_first
          @last_run_at = parsed["timestamp"]
          @last_run_at_set = true
        end

        status = parsed["status"].to_s
        @counts[status] += 1 if @counts.key?(status)

        if parsed["duration_sec"].is_a?(Numeric)
          @duration_sum += parsed["duration_sec"].to_f
          @duration_count += 1
        end

        jid = parsed["job_id"]
        return unless jid

        entry = { "status" => parsed["status"], "timestamp" => parsed["timestamp"] }
        if @newest_first
          @last_by_job[jid] ||= entry
        else
          @last_by_job[jid] = entry
        end
      end

      def to_snapshot
        {
          total: @total,
          last_run_at: @last_run_at,
          counts: @counts,
          duration_sum: @duration_sum,
          duration_count: @duration_count,
          last_by_job: @last_by_job
        }
      end
    end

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
          @snapshot_cache[path] = { stamp: stamp, snapshot: deep_freeze(snapshot) }
        end
      end

      def invalidate_cache(path)
        expanded = File.expand_path(path)
        SNAPSHOT_CACHE_MUTEX.synchronize { @snapshot_cache.delete(expanded) }
      end

      private

      def deep_freeze(value)
        case value
        when Hash
          value.each_with_object({}) { |(key, item), copy| copy[deep_freeze(key)] = deep_freeze(item) }.freeze
        when Array
          value.map { |item| deep_freeze(item) }.freeze
        when String
          value.dup.freeze
        else
          value
        end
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
          each_line_reverse(file) do |line|
            parsed = parse_record_line(line)
            next unless parsed

            entries << parsed
            break if entries.size >= limit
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
      snapshot = load_snapshot
      { total: snapshot[:total], last_run_at: duplicate_string(snapshot[:last_run_at]) }
    end

    # Dashboard view of the same cached single-pass scan. `last_by_job`
    # entries contain only the newest record's `status` and `timestamp`.
    # Accepts a preloaded snapshot so `dashboard_page` can yield a summary
    # derived from its single locked read.
    def dashboard_summary(snapshot = nil)
      snapshot ||= load_snapshot
      duration_count = snapshot[:duration_count]
      avg_duration = duration_count.zero? ? 0.0 : (snapshot[:duration_sum] / duration_count).round(2)
      counts = snapshot[:counts]

      {
        "total" => snapshot[:total],
        "ok" => counts["ok"],
        "error" => counts["error"],
        "timeout" => counts["timeout"],
        "skipped_locked" => counts["skipped_locked"],
        "interrupted" => counts["interrupted"],
        "avg_duration_sec" => avg_duration,
        "last_run_at" => duplicate_string(snapshot[:last_run_at]),
        "last_by_job" => copy_last_by_job(snapshot[:last_by_job])
      }
    end

    # Count valid records matching exact `job_id` / `status` filters (blank
    # filters are ignored). Uses the cached total when nothing is filtered and
    # otherwise scans backwards without retaining parsed records.
    def count_matching(job_id: nil, status: nil)
      job_filter = blank_filter?(job_id) ? nil : job_id
      status_filter = blank_filter?(status) ? nil : status
      return load_snapshot[:total] if job_filter.nil? && status_filter.nil?
      return 0 unless File.exist?(@config.history_file)

      count = 0
      with_shared_lock do
        return 0 unless File.exist?(@config.history_file)

        File.open(@config.history_file, File::RDONLY | File::BINARY) do |file|
          count = count_matching_in_file(file, job_filter, status_filter)
        end
      end
      count
    rescue Errno::ENOENT
      0
    end

    # Newest-first page of essential records matching exact `job_id` /
    # `status` filters. Parses backwards, skipping `offset` matches and
    # stopping as soon as `limit` records have been collected.
    def filtered_page(limit:, offset: 0, job_id: nil, status: nil)
      return [] if limit <= 0
      return [] unless File.exist?(@config.history_file)

      skip = [offset.to_i, 0].max
      job_filter = blank_filter?(job_id) ? nil : job_id
      status_filter = blank_filter?(status) ? nil : status
      entries = []

      with_shared_lock do
        return [] unless File.exist?(@config.history_file)

        File.open(@config.history_file, File::RDONLY | File::BINARY) do |file|
          entries = collect_page(file, limit, skip, job_filter, status_filter)
        end
      end
      entries
    rescue Errno::ENOENT
      []
    end

    # Single locked dashboard read returning [total_matching, page_entries].
    # One reverse pass tallies the snapshot summary, the job-scoped status
    # counts, the filtered total and the requested page slice together, so
    # callers see one consistent view even when a run appends concurrently.
    # Yields the dashboard summary and status counts derived from that pass.
    #
    # Warm-cache fast path: the common unfiltered, unsorted page on an
    # unchanged file is served from the cached snapshot (total/summary) plus
    # a bounded `collect_page` tail read, instead of re-scanning the whole
    # file on every poll. Filtered or sorted views always take the single
    # full pass, which also refreshes the cache. `limit <= 0` short-circuits
    # to `[0, []]` without scanning or yielding.
    def dashboard_page(limit:, offset: 0, job_id: nil, status: nil, sort: nil, sort_dir: nil)
      return [0, []] if limit <= 0

      job_filter = blank_filter?(job_id) ? nil : job_id
      status_filter = blank_filter?(status) ? nil : status
      requested_offset = [offset.to_i, 0].max
      sorted = sort == "duration" || (sort == "time" && sort_dir == "asc")
      result = nil
      missing = false

      with_shared_lock do
        if File.exist?(@config.history_file)
          File.open(@config.history_file, File::RDONLY | File::BINARY) do |file|
            result = warm_cache_page(file, limit, requested_offset, sorted, job_filter, status_filter) ||
                     scan_dashboard_page(file, limit, requested_offset, job_filter, status_filter, sorted, sort, sort_dir)
          end
        else
          missing = true
        end
      end
      if missing
        yield dashboard_summary(EMPTY_SNAPSHOT), Hash.new(0) if block_given?
        return [0, []]
      end

      yield result[:summary], result[:status_counts] if block_given?
      [result[:total], result[:entries]]
    rescue Errno::ENOENT
      if block_given?
        yield dashboard_summary(EMPTY_SNAPSHOT), Hash.new(0)
        return [0, []]
      end
      [0, []]
    end

    # Count only valid parsed records, matching `all` and `summary` so
    # `/api/status` total_runs never disagrees with the visible history.
    def count
      status_snapshot[:total]
    end

    def summary(records = nil)
      runs = (records || all).grep(Hash)
      total = runs.size
      counts = DASHBOARD_STATUS_COUNTS.dup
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
        "interrupted" => counts["interrupted"],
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

    # Shared cached snapshot loader for `status_snapshot` and
    # `dashboard_summary`; `dashboard_page` refreshes the same cache
    # from its single locked pass instead of calling this.
    def load_snapshot
      return EMPTY_SNAPSHOT unless File.exist?(@config.history_file)

      path = File.expand_path(@config.history_file)
      with_shared_lock do
        return EMPTY_SNAPSHOT unless File.exist?(path)

        File.open(path, File::RDONLY | File::BINARY) do |file|
          load_snapshot_locked(file)
        end
      end
    rescue SystemCallError
      EMPTY_SNAPSHOT
    end

    # Caller must hold the shared lock on the history file.
    def load_snapshot_locked(file)
      path = File.expand_path(@config.history_file)
      stamp = file_stamp(file.stat)
      cached = self.class.cached_snapshot(path, stamp)
      return cached if cached

      snapshot = scan_snapshot(file)
      self.class.store_snapshot(path, stamp, snapshot)
      snapshot
    end

    def scan_snapshot(file)
      accumulator = SnapshotAccumulator.new(newest_first: false)
      file.each_line do |line|
        parsed = parse_record_line(line)
        next unless parsed

        accumulator.add(parsed)
      end
      accumulator.to_snapshot
    end

    # Shared backward chunked line iterator yielding raw lines newest-first.
    # Invalid/bad lines are left for `parse_record_line` to reject.
    def each_line_reverse(file, &)
      position = file.stat.size
      remainder_chunks = []

      while position.positive?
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
        yield pending unless pending.empty?

        first_nl = chunk.index("\n")
        if first_nl < last_nl
          middle = chunk.byteslice((first_nl + 1)...last_nl)
          middle.split("\n").reverse_each(&)
        end

        head_piece = chunk.byteslice(0, first_nl)
        if position.positive?
          remainder_chunks << head_piece unless head_piece.empty?
        elsif !head_piece.empty?
          yield head_piece
        end
      end

      yield remainder_chunks.reverse.join unless remainder_chunks.empty?
    end

    def count_matching_in_file(file, job_filter, status_filter)
      count = 0
      each_line_reverse(file) do |line|
        parsed = parse_record_line(line)
        next unless parsed
        next unless record_matches_filters?(parsed, job_filter, status_filter)

        count += 1
      end
      count
    end

    # Serves an unfiltered, unsorted page from the warm snapshot cache when
    # the file stamp still matches; returns nil on any cache miss or when
    # filters/sorting require the full single-pass scan. Caller holds the
    # shared lock, so the stamp cannot change between check and page read.
    def warm_cache_page(file, limit, requested_offset, sorted, job_filter, status_filter)
      return nil if sorted || !job_filter.nil? || !status_filter.nil?

      stamp = file_stamp(file.stat)
      cached = self.class.cached_snapshot(File.expand_path(@config.history_file), stamp)
      return nil unless cached

      total = cached[:total]
      effective_offset = total.positive? && requested_offset >= total ? ((total - 1) / limit) * limit : requested_offset
      {
        total: total,
        entries: collect_page(file, limit, effective_offset, nil, nil),
        summary: dashboard_summary(cached),
        status_counts: cached[:counts].dup
      }
    end

    # Single reverse pass behind `dashboard_page`: builds the snapshot
    # summary fields, job-scoped status counts, filtered total and page in
    # one scan. Sorted views need the full filtered set (bounded by the
    # store's 5 MB / 5000-record retention); unsorted views keep only the
    # requested slice plus the last `limit` matches so an out-of-range
    # offset can still be clamped to the final page after the scan.
    def scan_dashboard_page(file, limit, requested_offset, job_filter, status_filter, sorted, sort, sort_dir)
      stamp = file_stamp(file.stat)
      accumulator = SnapshotAccumulator.new(newest_first: true)
      job_status_counts = Hash.new(0)
      total = 0
      entries = []
      tail_entries = []
      matching = []

      each_line_reverse(file) do |line|
        parsed = parse_record_line(line)
        next unless parsed

        accumulator.add(parsed)
        status = parsed["status"].to_s

        job_matches = record_matches_filters?(parsed, job_filter, nil)
        job_status_counts[status] += 1 if !job_filter.nil? && job_matches
        next unless job_matches && record_matches_filters?(parsed, nil, status_filter)

        index = total
        total += 1
        if sorted
          matching << parsed
        else
          entries << parsed if index >= requested_offset && entries.size < limit
          tail_entries << parsed
          tail_entries.shift while tail_entries.size > limit
        end
      end

      page_offset = total.positive? && requested_offset >= total ? ((total - 1) / limit) * limit : requested_offset
      entries = if sorted
                  sort_matching_entries(matching, sort, sort_dir)[page_offset, limit] || []
                elsif page_offset != requested_offset
                  tail_offset = total - tail_entries.size
                  tail_entries[page_offset - tail_offset, limit] || []
                else
                  entries
                end

      snapshot = accumulator.to_snapshot
      self.class.store_snapshot(File.expand_path(@config.history_file), stamp, snapshot)

      {
        total: total,
        entries: entries,
        summary: dashboard_summary(snapshot),
        status_counts: job_filter.nil? ? snapshot[:counts] : job_status_counts
      }
    end

    def collect_page(file, limit, skip, job_filter, status_filter)
      entries = []
      each_line_reverse(file) do |line|
        parsed = parse_record_line(line)
        next unless parsed
        next unless record_matches_filters?(parsed, job_filter, status_filter)

        if skip.positive?
          skip -= 1
          next
        end

        entries << parsed
        break if entries.size >= limit
      end
      entries
    end

    # Ties keep newest-first order via the original line index.
    def sort_matching_entries(matching, sort, sort_dir)
      if sort == "duration"
        descending = sort_dir != "asc"
        matching.each_with_index.sort do |(a, ai), (b, bi)|
          va = valid_duration(a["duration_sec"])
          vb = valid_duration(b["duration_sec"])
          cmp = if va && vb
                  descending ? vb <=> va : va <=> vb
                elsif va
                  -1
                elsif vb
                  1
                else
                  0
                end
          cmp.zero? ? ai <=> bi : cmp
        end.map(&:first)
      else
        sort_dir == "asc" ? matching.reverse : matching
      end
    end

    def valid_duration(value)
      return nil unless value.is_a?(Numeric)

      seconds = value.to_f
      seconds.finite? && seconds >= 0 ? seconds : nil
    end

    def blank_filter?(value)
      value.nil? || value.to_s.empty?
    end

    def record_matches_filters?(record, job_id, status)
      return false if job_id && record["job_id"] != job_id
      return false if status && record["status"] != status

      true
    end

    def duplicate_string(value)
      value.is_a?(String) ? value.dup : value
    end

    def copy_last_by_job(last_by_job)
      last_by_job.each_with_object({}) do |(jid, entry), copy|
        copy[duplicate_string(jid)] = {
          "status" => duplicate_string(entry["status"]),
          "timestamp" => duplicate_string(entry["timestamp"])
        }
      end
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
