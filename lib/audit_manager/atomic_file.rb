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
      # Create the temp file with the target mode from the start so sensitive
      # content is never briefly world-readable under the default umask.
      File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, mode || 0o600) do |f|
        f.write(content)
      end
      File.chmod(mode, tmp) if mode
      File.rename(tmp, path)
    rescue StandardError
      FileUtils.rm_f(tmp) if tmp
      raise
    end

    def write_json(path, payload)
      write_text(path, "#{JSON.pretty_generate(payload)}\n", mode: 0o600)
    end

    # Claim a path with a single atomic O_EXCL create. Concurrent callers
    # can never both succeed, so this closes the check-then-write gap that
    # would otherwise let a second writer overwrite the first one's file.
    # Returns true for the caller that created the file, false if it existed.
    def reserve_path(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |_f| }
      true
    rescue Errno::EEXIST
      false
    end

    # Reads a JSON store file that must contain an array of objects.
    # Missing files read as empty; corrupt or mis-shaped files raise
    # ValidationError so callers refuse to overwrite them on the next save
    # instead of silently wiping the store.
    def load_records(path, label)
      return [] unless File.exist?(path)

      parsed = JSON.parse(File.read(path))
      unless parsed.is_a?(Array) && parsed.all? { |entry| entry.is_a?(Hash) }
        raise ValidationError, "Cannot read #{label} because it does not contain a JSON array of objects. To fix, restore #{label} from a backup or remove the file to start empty."
      end

      parsed
    rescue JSON::ParserError => e
      raise ValidationError, "Cannot read #{label} because it is corrupt (#{e.message}). To fix, restore #{label} from a backup; Klim will not overwrite it."
    rescue Errno::ENOENT
      []
    end

    def with_lock(lock_path)
      FileUtils.mkdir_p(File.dirname(lock_path))
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_EX)
        yield
      ensure
        file.flock(File::LOCK_UN)
      end
    end
  end
end
