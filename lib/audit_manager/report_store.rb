# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "log_sanitizer"

module AuditManager
  # Single source of truth for report persistence, latest-pointer management,
  # safe listing, reading, and deletion.
  class ReportStore
    REPORT_FILENAME_REGEX = /\Aaudit-(.+)-(\d{8}-\d{6})(?:-(\d+))?\.md\z/
    LATEST_FILENAME_REGEX = /\Alatest-(.+)\.md\z/
    TIMESTAMP_TAG_REGEX = /\A\d{8}-\d{6}\z/
    ALLOWED_EXTENSIONS = [".md", ".err.log"].freeze

    def initialize(config)
      @config = config
    end

    def resolve_report_dir(job)
      raw_dir = job.is_a?(Hash) ? job["report_dir"].to_s.strip : ""
      File.expand_path(raw_dir.empty? ? @config.reports_dir : raw_dir)
    end

    def write_report(job:, timestamp_tag:, report_body:, stderr: "")
      validate_report_identity!(job, timestamp_tag)
      report_dir = resolve_report_dir(job)
      FileUtils.mkdir_p(report_dir)

      report_path, err_log_path = allocate_report_paths(report_dir, job["id"], timestamp_tag)
      committed = false
      begin
        verify_reserved_path!(report_path, report_dir)
        latest_path = File.join(report_dir, "latest-#{job["id"]}.md")

        AtomicFile.write_text(report_path, sanitize_utf8(report_body.to_s))
        committed = true
        link_latest_report(report_path, latest_path)

        stderr_text = stderr.to_s
        if stderr_text.empty?
          err_log_path = nil
        else
          AtomicFile.write_text(err_log_path, sanitize_utf8(stderr_text))
        end

        {
          report_path: report_path,
          err_log_path: err_log_path,
          latest_path: latest_path
        }
      rescue StandardError
        # Until the atomic rename lands the reserved path is an empty
        # placeholder; drop it so a failed write cannot look like a report.
        FileUtils.rm_f(report_path) unless committed
        raise
      end
    end

    def latest_report_path(job)
      return nil unless job.is_a?(Hash) && job["id"].is_a?(String) &&
                        job["id"].valid_encoding? && job["id"].match?(JobStore::JOB_ID_REGEX)

      report_dir = resolve_report_dir(job)
      return nil unless Dir.exist?(report_dir)

      real_dir = File.realpath(report_dir)
      latest = File.join(real_dir, "latest-#{job["id"]}.md")
      return nil unless File.file?(latest)

      real_target = File.realpath(latest)
      return nil unless inside_root?(real_target, real_dir)

      # Copy fallback (no symlink privilege): latest-<id>.md is a regular
      # copy, so resolve it to the newest real report for the job. Returning
      # the copy path itself never matches list_reports entries, which would
      # leave every report without is_latest: true.
      unless File.symlink?(latest)
        newest = find_newest_job_report(real_dir, job["id"].to_s)
        return newest if newest
      end

      real_target
    rescue SystemCallError, ArgumentError, EncodingError
      nil
    end

    def err_log_for_report(report_file)
      return nil unless report_file.is_a?(String) && report_file.valid_encoding? && report_file.end_with?(".md")

      candidate = report_file.sub(/\.md\z/, ".err.log")
      return nil unless File.file?(candidate)

      real_dir = File.realpath(File.dirname(report_file))
      real_err = File.realpath(candidate)
      return nil unless inside_root?(real_err, real_dir)

      real_err
    rescue SystemCallError, ArgumentError, EncodingError
      nil
    end

    # Summary rows only link stderr when there is content; an empty file is
    # still available (and linked) from the report detail view.
    def nonempty_err_log_for_report(report_file)
      path = err_log_for_report(report_file)
      return nil unless path

      safe_file_size(path).positive? ? path : nil
    rescue SystemCallError, ArgumentError, EncodingError
      nil
    end

    def allowed_roots(jobs = [])
      roots = [@config.reports_dir] + jobs.map { |j| j["report_dir"].to_s }
      roots.uniq.filter_map do |dir|
        next if dir.empty? || !dir.valid_encoding? || !Dir.exist?(dir)

        File.realpath(dir)
      rescue SystemCallError, ArgumentError, EncodingError
        nil
      end
    end

    def resolve_safe_path(requested_path, allowed_roots:)
      return nil unless requested_path.is_a?(String) && !requested_path.strip.empty?

      candidate =
        if Pathname.new(requested_path).absolute?
          requested_path
        else
          File.join(@config.reports_dir, requested_path)
        end

      return nil unless File.file?(candidate)

      real = File.realpath(candidate)
      return nil unless real.end_with?(*ALLOWED_EXTENSIONS)

      allowed_roots.any? { |root| inside_root?(real, root) } ? real : nil
    rescue SystemCallError, ArgumentError, EncodingError, TypeError
      nil
    end

    def list_reports(roots, jobs: [], runs: [])
      jobs_by_id = jobs.to_h { |j| [j["id"], j] }
      runs_by_path = index_runs_by_realpath(runs)
      latest_targets = jobs.filter_map { |job| latest_report_path(job) }.to_set

      seen = Set.new
      items = []

      roots.each do |root|
        next unless Dir.exist?(root)

        real_root = File.realpath(root)
        md_entries = Dir.children(real_root).select do |name|
          name.valid_encoding? && !name.include?("\uFFFD") && name.end_with?(".md")
        end
        job_ids_with_reports = md_entries.filter_map { |n| n[REPORT_FILENAME_REGEX, 1] }.to_set

        md_entries.each do |basename|
          entry = File.join(real_root, basename)
          next if skip_latest_entry?(basename, entry, job_ids_with_reports)
          next unless File.file?(entry)

          real = File.realpath(entry)
          next unless inside_root?(real, real_root)
          next if seen.include?(real)

          seen << real
          items << build_report_item(real, basename, runs_by_path, jobs_by_id, latest_targets)
        rescue SystemCallError, ArgumentError, EncodingError
          next
        end
      rescue SystemCallError, ArgumentError, EncodingError
        next
      end

      items.sort_by { |item| -item["mtime_epoch"] }
    end

    def delete_report!(safe_path)
      return false unless safe_path && File.file?(safe_path)
      return false unless safe_path.end_with?(*ALLOWED_EXTENSIONS)

      dir = File.dirname(safe_path)
      basename = File.basename(safe_path)
      err_path = safe_path.end_with?(".md") ? err_log_path_for_deletion(safe_path) : nil

      File.delete(safe_path)
      begin
        File.delete(err_path) if err_path && (File.file?(err_path) || File.symlink?(err_path))
      rescue SystemCallError
        # Best-effort cleanup: the report itself is already gone, so the
        # latest pointer must still be reconciled even if the err log remains.
      end

      reconcile_latest_pointer!(dir, safe_path, basename) if safe_path.end_with?(".md")
      true
    rescue SystemCallError, ArgumentError, EncodingError
      false
    end

    # Reports and error logs are untrusted agent/script output. Strip terminal
    # escape sequences at the shared read boundary so every display path
    # (CLI, dashboard raw/download/HTML, chain handoff) gets inert text.
    def read_safe_text(path)
      LogSanitizer.strip_escape_sequences(sanitize_utf8(File.binread(path)))
    end

    def infer_job_id_from_filename(filename)
      return nil unless filename.is_a?(String) && filename.valid_encoding?

      m = filename.match(REPORT_FILENAME_REGEX) || filename.match(LATEST_FILENAME_REGEX)
      m&.[](1)
    rescue ArgumentError, EncodingError
      nil
    end

    def link_latest_report(report_path, latest_path)
      tmp_link = "#{latest_path}.tmp.#{Process.pid}.#{Thread.current.object_id}"
      File.symlink(File.basename(report_path), tmp_link)
      File.rename(tmp_link, latest_path)
    rescue Errno::EACCES, Errno::EPERM, NotImplementedError
      FileUtils.rm_f(tmp_link) if tmp_link
      AtomicFile.write_text(latest_path, File.binread(report_path))
    rescue StandardError
      FileUtils.rm_f(tmp_link) if tmp_link
      raise
    end

    def inside_root?(real_path, real_root)
      prefix = real_root.end_with?(File::SEPARATOR) ? real_root : "#{real_root}#{File::SEPARATOR}"
      real_path.start_with?(prefix)
    end

    private

    # Deletion must unlink the candidate path, not the target it resolves to:
    # an in-root error-log symlink would otherwise delete an unrelated file.
    # Containment is still checked via lstat + realpath, and escaping links
    # are rejected. Dangling symlinks directly inside `real_dir` are still
    # unlinked (only the link itself is removed). `err_log_for_report` keeps
    # its read contract unchanged.
    def err_log_path_for_deletion(safe_path)
      candidate = safe_path.sub(/\.md\z/, ".err.log")
      stat = File.lstat(candidate)
      return nil unless stat.symlink? || stat.file?

      real_dir = File.realpath(File.dirname(safe_path))
      begin
        real_candidate = File.realpath(candidate)
      rescue Errno::ENOENT
        return nil unless stat.symlink?

        return File.realpath(File.dirname(candidate)) == real_dir ? candidate : nil
      end
      return nil unless inside_root?(real_candidate, real_dir)

      candidate
    rescue SystemCallError
      nil
    end

    def validate_report_identity!(job, timestamp_tag)
      id = job.is_a?(Hash) ? job["id"] : nil
      unless id.is_a?(String) && id.valid_encoding? && id.match?(JobStore::JOB_ID_REGEX)
        raise ValidationError, "Cannot write report because job id is invalid. To fix, use only letters, digits, '-' or '_' (max 64 chars)."
      end
      return if timestamp_tag.is_a?(String) && timestamp_tag.valid_encoding? && timestamp_tag.match?(TIMESTAMP_TAG_REGEX)

      raise ValidationError, "Cannot write report because timestamp_tag is invalid. To fix, use the YYYYMMDD-HHMMSS format."
    end

    def verify_reserved_path!(report_path, report_dir)
      real_dir = File.realpath(report_dir)
      return if inside_root?(File.realpath(report_path), real_dir)

      raise ValidationError, "Cannot write report because the report path resolves outside report_dir. To fix, check report_dir for escaping symlinks."
    end

    def allocate_report_paths(report_dir, job_id, timestamp_tag)
      suffix = 1
      loop do
        stem = suffix == 1 ? "audit-#{job_id}-#{timestamp_tag}" : "audit-#{job_id}-#{timestamp_tag}-#{suffix}"
        md_path = File.join(report_dir, "#{stem}.md")
        err_path = File.join(report_dir, "#{stem}.err.log")
        # Reserve the .md path atomically. Two concurrent writers can never
        # claim the same stem, so no report is silently overwritten.
        return [md_path, err_path] if AtomicFile.reserve_path(md_path)

        suffix += 1
      end
    end

    def index_runs_by_realpath(runs)
      runs.each_with_object({}) do |run, map|
        rf = run["report_file"].to_s
        next if rf.empty? || !File.file?(rf)

        real = File.realpath(rf)
        map[real] ||= run
      rescue SystemCallError, ArgumentError, EncodingError
        next
      end
    end

    def skip_latest_entry?(basename, entry, job_ids_with_reports)
      return false unless basename.valid_encoding? && !basename.include?("\uFFFD") && basename.start_with?("latest-")
      return true if File.symlink?(entry)

      inferred = basename.delete_prefix("latest-").delete_suffix(".md")
      job_ids_with_reports.include?(inferred)
    end

    def build_report_item(real, basename, runs_by_path, jobs_by_id, latest_targets)
      run = runs_by_path[real]
      inferred_job_id = run&.dig("job_id") || infer_job_id_from_filename(basename)
      job = inferred_job_id ? jobs_by_id[inferred_job_id] : nil
      stat = File.stat(real)
      err_log = err_log_for_report(real)

      {
        "path" => real,
        "filename" => File.basename(real),
        "size" => stat.size,
        "mtime" => stat.mtime.iso8601,
        "mtime_epoch" => stat.mtime.to_f,
        "job_id" => inferred_job_id,
        "job_name" => run&.dig("job_name") || job&.dig("name"),
        "repo_dir" => run&.dig("repo_dir") || job&.dig("repo_dir"),
        "status" => run&.dig("status"),
        "agent_type" => run&.dig("agent_type") || job&.dig("agent_type"),
        "err_log" => err_log,
        "err_log_size" => err_log ? safe_file_size(err_log) : 0,
        "is_latest" => latest_targets.include?(real)
      }
    end

    def safe_file_size(path)
      File.size(path)
    rescue SystemCallError, ArgumentError, EncodingError
      0
    end

    def reconcile_latest_pointer!(dir, deleted_path, deleted_basename)
      return unless Dir.exist?(dir)

      job_id = infer_job_id_from_filename(deleted_basename)
      if job_id&.valid_encoding? && job_id.match?(JobStore::JOB_ID_REGEX)
        reconcile_job_latest!(dir, job_id, deleted_path)
      end

      cleanup_broken_symlinks!(dir, deleted_path)
    end

    def reconcile_job_latest!(dir, job_id, deleted_path)
      latest_path = File.join(dir, "latest-#{job_id}.md")
      latest_exists = File.symlink?(latest_path) || File.file?(latest_path)
      return unless latest_exists

      points_to_deleted =
        if File.symlink?(latest_path)
          target = File.expand_path(File.readlink(latest_path), dir)
          target == deleted_path || !File.exist?(latest_path)
        else
          # Copy fallback (e.g. Windows without symlink privilege): always refresh
          # to the newest remaining report or remove if none remain.
          true
        end
      return unless points_to_deleted

      newest = find_newest_job_report(dir, job_id)
      if newest
        link_latest_report(newest, latest_path)
      else
        FileUtils.rm_f(latest_path)
      end
    rescue SystemCallError
      nil
    end

    def find_newest_job_report(dir, job_id)
      real_dir = File.realpath(dir)
      candidates = Dir.children(real_dir).filter_map do |name|
        next unless name.valid_encoding? && !name.include?("\uFFFD")

        m = name.match(REPORT_FILENAME_REGEX)
        next unless m && m[1] == job_id

        full = File.join(real_dir, name)
        next unless File.file?(full) && !File.symlink?(full)

        [File.mtime(full).to_f, m[2], m[3].to_i, full]
      rescue SystemCallError, ArgumentError, EncodingError
        nil
      end

      candidates.max_by { |mtime, ts, seq, _| [mtime, ts, seq] }&.last
    end

    def cleanup_broken_symlinks!(dir, deleted_path)
      Dir.children(dir).each do |name|
        next unless name.valid_encoding? && !name.include?("\uFFFD") && name.start_with?("latest-") && name.end_with?(".md")

        link = File.join(dir, name)
        next unless File.symlink?(link)

        target = File.expand_path(File.readlink(link), dir)
        File.delete(link) if target == deleted_path && !File.exist?(link)
      rescue SystemCallError, ArgumentError, EncodingError
        next
      end
    end

    def sanitize_utf8(str)
      str.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
    end
  end
end
