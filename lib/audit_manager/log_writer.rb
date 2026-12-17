# frozen_string_literal: true

require "fileutils"

module AuditManager
  # Bounds append-only log files written by the OS scheduler and the detached
  # UI runner so reads and disk usage stay predictable on long-lived installs.
  module LogWriter
    MAX_BYTES = 5 * 1024 * 1024

    module_function

    def rotate_if_needed!(path, max_bytes: MAX_BYTES)
      return false unless File.file?(path)
      return false if File.size(path) <= max_bytes

      rotated = "#{path}.1"
      FileUtils.rm_f(rotated)
      File.rename(path, rotated)
      File.write(path, "")
      true
    rescue SystemCallError
      false
    end
  end
end
