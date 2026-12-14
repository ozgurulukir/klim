# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  # Atomic file writes (temp file + rename with cleanup on failure) and exclusive file locking.
  module AtomicFile
    module_function

    def write_text(path, content, mode: nil)
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp.#{Process.pid}.#{Thread.current.object_id}"
      File.write(tmp, content)
      File.chmod(mode, tmp) if mode
      File.rename(tmp, path)
    rescue StandardError
      FileUtils.rm_f(tmp) if tmp
      raise
    end

    def write_json(path, payload)
      write_text(path, "#{JSON.pretty_generate(payload)}\n")
    end

    def with_lock(lock_path)
      FileUtils.mkdir_p(File.dirname(lock_path))
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |file|
        file.flock(File::LOCK_EX)
        yield
      ensure
        file.flock(File::LOCK_UN)
      end
    end
  end
end
