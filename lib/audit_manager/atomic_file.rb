# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  # Atomic file writes (temp file + rename with cleanup on failure) and exclusive file locking.
  module AtomicFile
    # Hand-edited JSON artifacts are small; refuse to buffer oversized ones.
    MAX_JSON_BYTES = 5 * 1024 * 1024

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
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |_f| nil }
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

      # Read raw bytes and validate UTF-8 before parsing. JSON.parse accepts
      # invalid UTF-8 inside JSON strings and returns strings tagged UTF-8
      # whose bytes are undecodable, so a hand-edited store (or one written by
      # an external tool) later raises ArgumentError from .strip/regex during
      # request handling. Rejecting undecodable bytes once here routes every
      # array-of-object store through the same actionable ValidationError path
      # as corrupt JSON, instead of a 500 mid-request.
      # Bounded like `read_utf8_json`: store files are hand-edited JSON
      # arrays and never legitimately approach this size, so refuse to
      # buffer an oversized file into memory instead of parsing it.
      text = File.open(path, "rb") { |file| file.read(MAX_JSON_BYTES + 1) }.to_s
      if text.bytesize > MAX_JSON_BYTES
        raise ValidationError, "Cannot read #{label} because it exceeds #{MAX_JSON_BYTES} bytes. To fix, restore #{label} from a backup or remove the file to start empty; Klim will not overwrite it."
      end

      text = text.dup.force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        raise ValidationError, "Cannot read #{label} because it is not valid UTF-8. To fix, restore #{label} from a backup or remove the file to start empty; Klim will not overwrite it."
      end

      parsed = JSON.parse(text)
      unless parsed.is_a?(Array) && parsed.all?(Hash)
        raise ValidationError, "Cannot read #{label} because it does not contain a JSON array of objects. To fix, restore #{label} from a backup or remove the file to start empty."
      end

      parsed
    rescue JSON::ParserError => e
      raise ValidationError, "Cannot read #{label} because it is corrupt (#{e.message}). To fix, restore #{label} from a backup; Klim will not overwrite it."
    rescue Errno::ENOENT
      []
    end

    # Bounded UTF-8 JSON object reader for hand-editable artifacts (chain
    # run manifests, worktree metadata). JSON.parse accepts invalid UTF-8
    # inside strings, so validate the raw bytes before parsing to keep
    # undecodable strings out of callers; oversized or malformed files
    # read as nil instead of raising into unrelated sweeps/listings.
    def read_utf8_json(path, max_bytes: MAX_JSON_BYTES)
      raw = File.open(path, "rb") { |file| file.read(max_bytes + 1) }.to_s.dup
      return nil if raw.bytesize > max_bytes

      raw.force_encoding(Encoding::UTF_8)
      return nil unless raw.valid_encoding?

      parsed = JSON.parse(raw)
      parsed.is_a?(Hash) ? parsed : nil
    rescue JSON::ParserError, SystemCallError, EncodingError, ArgumentError
      nil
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

    # Non-blocking exclusive claim with a brief bounded retry. Shared status
    # probes (LOCK_SH | LOCK_NB) conflict with LOCK_EX while held for a few
    # microseconds; retrying lets a real run start without recording a false
    # skipped_locked, while a genuine exclusive holder still blocks throughout.
    def try_exclusive_lock(file, attempts: 8, retry_delay: 0.001)
      attempts.times do |attempt|
        return true if file.flock(File::LOCK_EX | File::LOCK_NB)

        sleep(retry_delay) if attempt < attempts - 1
      end
      false
    end

    # Opens the path fresh on each attempt, claims flock, and verifies the
    # locked inode is still the one at `path` before yielding the open file.
    # A concurrent `klim locks --prune` unlinks the file while holding LOCK_EX;
    # a launcher that opened the old inode before the unlink must not claim it
    # afterwards. Returns true when the lock was claimed, false on contention
    # or repeated inode replacement.
    def with_locked_open(path, shared: false, blocking: false, readonly: false, attempts: 8, retry_delay: 0.001)
      mode = shared ? File::LOCK_SH : File::LOCK_EX
      attempts.times do |attempt|
        file = open_lock_file(path, readonly: readonly)
        begin
          claimed = file.flock(blocking ? mode : mode | File::LOCK_NB)
          matched = claimed && same_inode?(path, file)
          if matched
            begin
              yield file
              return true
            ensure
              file.flock(File::LOCK_UN)
            end
          end
        ensure
          file.close unless file.closed?
        end
        sleep(retry_delay) if attempt < attempts - 1
      end
      false
    rescue Errno::ENOENT
      raise unless readonly

      false
    end

    def open_lock_file(path, readonly: false)
      flags = if readonly
                Platform.windows? ? File::RDWR : File::RDONLY
              else
                File::RDWR | File::CREAT
              end
      flags |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      File.open(path, flags, 0o600)
    end

    def same_inode?(path, file)
      File.lstat(path).ino == file.stat.ino
    rescue SystemCallError
      false
    end
  end
end
