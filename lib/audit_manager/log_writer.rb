# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"

module AuditManager
  # Bounds append-only log files written by the OS scheduler and the detached
  # UI runner so reads and disk usage stay predictable on long-lived installs.
  module LogWriter
    MAX_BYTES = 5 * 1024 * 1024

    module_function

    def rotate_if_needed!(path, max_bytes: MAX_BYTES)
      AtomicFile.with_lock(lock_path_for(path)) do
        # Re-check under the lock: another caller may have rotated the log
        # while we waited, leaving a fresh (small) file at `path`.
        return false unless File.file?(path)
        return false if File.size(path) <= max_bytes

        rotated = "#{path}.1"
        # Preserve the previous backup instead of deleting it. Nothing ever
        # removes a rotated file, so concurrent callers cannot destroy each
        # other's backups. A unique suffix avoids depending on
        # rename-over-existing semantics, which differ across platforms.
        File.rename(rotated, archive_path(path)) if File.exist?(rotated)
        File.rename(path, rotated)
        AtomicFile.write_text(path, "")
        true
      end
    rescue SystemCallError
      false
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
    private_class_method :lock_path_for

    def archive_path(path)
      "#{path}.1.#{Process.pid}.#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}.#{SecureRandom.hex(4)}"
    end
    private_class_method :archive_path
  end
end
