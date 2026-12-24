# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"

module AuditManager
  # Bounds append-only log files written by the OS scheduler and the detached
  # UI runner so reads and disk usage stay predictable on long-lived installs.
  module LogWriter
    MAX_BYTES = 5 * 1024 * 1024
    MAX_ARCHIVES = 5

    module_function

    # Non-reentrant: nested same-path acquisition deadlocks.
    def with_lock(path, &)
      AtomicFile.with_lock(lock_path_for(path), &)
    end

    def rotate_if_needed!(path, max_bytes: MAX_BYTES, max_archives: MAX_ARCHIVES)
      with_lock(path) do
        # Re-check under the lock: another caller may have rotated the log
        # while we waited, leaving a fresh (small) file at `path`.
        return false unless File.file?(path)
        return false if File.size(path) <= max_bytes

        rotated = "#{path}.1"
        # Preserve the previous backup in a uniquely named archive instead of
        # overwriting it, then prune the oldest archives beyond MAX_ARCHIVES
        # so long-lived installs stay bounded. A unique suffix avoids depending
        # on rename-over-existing semantics, which differ across platforms.
        File.rename(rotated, archive_path(path)) if File.exist?(rotated)
        File.rename(path, rotated)
        AtomicFile.write_text(path, "")
        prune_archives!(rotated, max_archives: max_archives)
        true
      end
    rescue SystemCallError
      false
    end

    # Removes the oldest archives under the caller's rotation lock. Directory
    # enumeration avoids glob metacharacters in hand-edited log paths.
    def prune_archives!(rotated, max_archives:)
      dir = File.dirname(rotated)
      prefix = "#{File.basename(rotated)}."
      archives = Dir.children(dir).filter_map do |entry|
        next unless entry.start_with?(prefix)

        path = File.join(dir, entry)
        [File.mtime(path), path]
      rescue SystemCallError
        nil
      end
      return if archives.size <= max_archives

      oldest = archives.sort_by { |mtime, path| [mtime, path] }.first(archives.size - max_archives).map(&:last)
      oldest.each { |path| FileUtils.rm_f(path) }
    end

    # One lock per log path, under the log's own data dir locks directory.
    # Deriving it from the log path keeps the lock in the same configured data
    # dir as the log, so callers with differing config/env overrides still
    # coordinate on the same lock. The path digest keeps names bounded and
    # collision-free for distinct logs. AtomicFile.with_lock creates the
    # directory if needed.
    def lock_path_for(path)
      logs_dir = File.dirname(File.expand_path(path.to_s))
      locks_dir = File.join(File.dirname(logs_dir), "locks")
      digest = Digest::SHA256.hexdigest(File.expand_path(path.to_s)).slice(0, 16)
      File.join(locks_dir, "log-#{digest}.lock")
    end
    private_class_method :lock_path_for, :prune_archives!

    def archive_path(path)
      "#{path}.1.#{Process.pid}.#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}.#{SecureRandom.hex(4)}"
    end
    private_class_method :archive_path
  end
end
