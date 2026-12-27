# frozen_string_literal: true

require "open3"
require_relative "text_normalizer"

module AuditManager
  # Cross-platform external command execution with process-group isolation and timeout termination.
  module ProcessRunner
    # Environment variables that can leak the parent process's working directory
    # or Git repository context into child processes.
    CONTEXT_UNSET_ENV_KEYS = %w[
      OLDPWD
      INIT_CWD
      GIT_DIR
      GIT_WORK_TREE
      GIT_INDEX_FILE
      GIT_COMMON_DIR
      GIT_OBJECT_DIRECTORY
      GIT_ALTERNATE_OBJECT_DIRECTORIES
      GIT_SUPER_PREFIX
      GIT_CONFIG_PARAMETERS
      GIT_CONFIG_COUNT
      GIT_CONFIG_GLOBAL
      GIT_CONFIG_SYSTEM
    ].freeze

    # Indexed GIT_CONFIG_KEY_<n> / GIT_CONFIG_VALUE_<n> overrides carry an
    # arbitrary index, so unset every inherited key with one of these prefixes.
    CONTEXT_UNSET_ENV_PREFIXES = %w[GIT_CONFIG_KEY_ GIT_CONFIG_VALUE_].freeze

    # Bundler variables that can leak Klim's own Gemfile into target repos.
    BUNDLER_UNSET_ENV_KEYS = %w[
      BUNDLE_GEMFILE
      BUNDLE_BIN_PATH
      BUNDLER_SETUP
      BUNDLER_VERSION
    ].freeze

    UNSET_ENV_KEYS = (CONTEXT_UNSET_ENV_KEYS + BUNDLER_UNSET_ENV_KEYS).freeze
    READ_CHUNK_BYTES = 64 * 1024
    # Per-stream cap: stdout and stderr are each capped separately at this limit.
    DEFAULT_MAX_OUTPUT_BYTES = 4 * 1024 * 1024
    TRUNCATION_MARKER = "\n...[output truncated at %<limit>d bytes]...\n"

    module_function

    def build_child_env(chdir, env = {}, windows: Platform.windows?)
      sanitized = {}
      UNSET_ENV_KEYS.each { |key| sanitized[key] = nil }
      ENV.each_key do |key|
        sanitized[key] = nil if CONTEXT_UNSET_ENV_PREFIXES.any? { |prefix| key.start_with?(prefix) }
      end

      if ENV["RUBYOPT"].to_s.include?("bundler/setup")
        orig_rubyopt = ENV["BUNDLER_ORIG_RUBYOPT"].to_s
        sanitized["RUBYOPT"] = orig_rubyopt.empty? || orig_rubyopt == "BUNDLER_ENVIRONMENT_PRESERVER_INTENTIONALLY_NIL" ? nil : orig_rubyopt
      end

      if chdir && !chdir.to_s.empty?
        expanded = File.expand_path(chdir)
        sanitized["PWD"] = windows ? expanded.tr("/", "\\") : expanded
      end
      sanitized.merge(env || {})
    end

    # Minimal Process::Status stand-in for capture results.
    ResultStatus = Struct.new(:exitstatus) do
      def success?
        exitstatus == 0
      end
    end

    def capture(*cmd, chdir:, env: {}, timeout_sec: 60, raw_output: false, max_output_bytes: DEFAULT_MAX_OUTPUT_BYTES)
      res = run(cmd, chdir: chdir, timeout_sec: timeout_sec, env: env,
                     raw_output: raw_output, max_output_bytes: max_output_bytes)
      status = ResultStatus.new(res[:timed_out] ? nil : res[:exit_code])
      [res[:stdout], res[:stderr], status]
    end

    def run(cmd, chdir:, timeout_sec:, env: {}, raw_output: false, max_output_bytes: DEFAULT_MAX_OUTPUT_BYTES)
      timeout = Float(timeout_sec, exception: false)
      if timeout.nil? || timeout <= 0
        raise ArgumentError, "timeout_sec must be a positive number of seconds (got #{timeout_sec.inspect})"
      end

      max_bytes = validate_max_bytes!(max_output_bytes)

      out_res = empty_reader_result(raw_output: raw_output)
      err_res = empty_reader_result(raw_output: raw_output)
      timed_out = false
      exit_code = nil

      spawn_opts = { chdir: chdir }
      if Platform.windows?
        spawn_opts[:new_pgroup] = true
      else
        spawn_opts[:pgroup] = true
      end

      argv = cmd.flat_map { |part| part.is_a?(Array) ? part : [part] }
      raise ArgumentError, "cmd must contain at least one argument" if argv.empty?
      unless argv.all?(String)
        raise ArgumentError, "cmd arguments must all be Strings (got #{argv.inspect})"
      end

      # Always hand Open3 an argv array. A single-element command list would be
      # treated as a command line and run through the platform shell, which
      # lets an executable script path (or its arguments) be reinterpreted as
      # shell syntax. Spawn interprets a bare array as [cmdname, argv0, *args],
      # so pass the [cmdname, argv0] pair explicitly: a singleton stays a
      # literal path and arguments are never dropped or shifted into argv0.
      child_env = build_child_env(chdir, env)
      popen_args = [child_env, [argv.first, argv.first], *argv[1..]]
      Open3.popen3(*popen_args, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        out_reader = Thread.new { read_stream_with_limit(stdout, raw_output: raw_output, limit: max_bytes) }
        err_reader = Thread.new { read_stream_with_limit(stderr, raw_output: raw_output, limit: max_bytes) }

        if wait_thr.join(timeout).nil?
          timed_out = true
          terminate_tree(wait_thr.pid)
          unless wait_thr.join(2)
            terminate_tree(wait_thr.pid)
            wait_thr.join(2)
          end
        end

        # A detached descendant (setsid/daemonized agent) can keep the pipe
        # write ends open after the child exits or is killed; reading the
        # reader threads unconditionally would block past the timeout while
        # the caller holds the job lock. Drain with bounded deadlines.
        out_res = drain_reader(out_reader, stdout, raw_output: raw_output)
        err_res = drain_reader(err_reader, stderr, raw_output: raw_output)
        # Always reap, including the timeout path, so no zombie is left behind.
        # A child stuck in uninterruptible sleep cannot be reaped; stop waiting
        # and record the documented unknown status instead of hanging.
        if wait_thr.join(1)
          final_status = wait_thr.value
          exit_code = timed_out ? nil : final_status&.exitstatus
        else
          wait_thr.kill
          wait_thr.join(1)
          exit_code = nil
        end
      rescue SignalException => e
        # SIGINT/SIGTERM unwinds the parent without a normal return; Open3's
        # own ensure calls wait_thr.join, so terminate the isolated child
        # pgroup to avoid hanging or leaving an agent running unattended.
        # Keep the pid on the exception so callers can name it in the
        # interrupted run report and manifest.
        annotate_signal_exception(e, wait_thr.pid)
        terminate_tree(wait_thr.pid)
        raise
      end

      # Raw callers (e.g. GitInspector.inert_git_env) must never trust a partial
      # or unreadable config dump; fail closed on overflow or stream error.
      raw_failed = raw_output && (out_res[:truncated] || out_res[:error] || err_res[:truncated] || err_res[:error])
      exit_code = nil if raw_failed

      status =
        if timed_out
          "timeout"
        elsif exit_code == 0
          "ok"
        else
          "error"
        end

      {
        stdout: out_res[:output],
        stderr: err_res[:output],
        exit_code: exit_code,
        timed_out: timed_out,
        status: status,
        stdout_truncated: out_res[:truncated],
        stderr_truncated: err_res[:truncated]
      }
    end

    # Accept an Integer or a decimal integer String only. Floats, non-integer
    # Numerics, nil, zero and negatives are rejected instead of being truncated
    # or clamped by Integer()/to_i.
    def validate_max_bytes!(raw)
      value =
        case raw
        when Integer
          raw
        when String
          stripped = raw.strip
          stripped.match?(/\A[+-]?\d+\z/) ? Integer(stripped, 10, exception: false) : nil
        end

      if value.nil? || value <= 0
        raise ArgumentError, "max_output_bytes must be a positive integer (got #{raw.inspect})"
      end

      value
    end

    # Legacy text helper. It returns only the output string: truncation and
    # stream-error flags are discarded (truncated text carries the marker).
    # Callers that must fail closed on overflow or read errors should use
    # `run`, `capture`, or `read_stream` and inspect their result hash.
    #
    # Subprocess bytes are not guaranteed valid UTF-8 (agents, git output,
    # scripts in any locale). Normalize once after capping raw bytes so
    # multi-byte characters spanning read chunks remain intact.
    def read_quietly(io, max_bytes: DEFAULT_MAX_OUTPUT_BYTES)
      read_stream(io, raw_output: false, max_bytes: max_bytes)[:output]
    end

    # Legacy raw helper. It returns only the raw byte string and discards the
    # truncation/error flags from `read_stream`; direct callers that need
    # fail-closed behavior must use `run`, `capture`, or `read_stream`.
    # Callers must validate encoding before any string or regex operation on
    # the returned bytes.
    def read_raw(io, max_bytes: DEFAULT_MAX_OUTPUT_BYTES)
      read_stream(io, raw_output: true, max_bytes: max_bytes)[:output]
    end

    def read_stream(io, raw_output:, max_bytes: DEFAULT_MAX_OUTPUT_BYTES)
      read_stream_with_limit(io, raw_output: raw_output, limit: validate_max_bytes!(max_bytes))
    end

    # Internal reader used by `run` after `max_output_bytes` has already been
    # validated once; expects a positive Integer limit.
    def read_stream_with_limit(io, raw_output:, limit:)
      bytes, truncated = read_bounded_bytes(io, max_bytes: limit)
      if raw_output
        { output: bytes, truncated: truncated, error: false }
      else
        text = AuditManager::TextNormalizer.to_utf8(bytes)
        text = "#{text}#{format(TRUNCATION_MARKER, limit: limit)}" if truncated
        { output: text, truncated: truncated, error: false }
      end
    rescue StandardError
      empty_reader_result(raw_output: raw_output, error: true)
    end
    private_class_method :read_stream_with_limit

    # Retains up to max_bytes while continuing to drain the pipe so the child
    # process cannot block on a full write buffer. Expects a validated positive
    # Integer limit. Falls back to bounded #read chunks only when an IO-like
    # double does not implement #readpartial.
    def read_bounded_bytes(io, max_bytes:)
      buffer = +""
      buffer.force_encoding(Encoding::BINARY)
      truncated = false

      if io.respond_to?(:readpartial)
        loop do
          chunk = io.readpartial(READ_CHUNK_BYTES)
          break if chunk.nil? || chunk.empty?

          truncated = true if append_bounded(buffer, chunk, max_bytes)
        end
      else
        truncated = read_bounded_fallback(io, buffer, max_bytes)
      end
      [buffer, truncated]
    rescue EOFError
      [buffer, truncated]
    end

    # Appends as much of `chunk` as fits under `limit`; returns true when any
    # part of the chunk (or the whole chunk after the limit is full) was
    # discarded.
    def append_bounded(buffer, chunk, limit)
      bin = chunk.encoding == Encoding::BINARY ? chunk : chunk.b
      if buffer.bytesize < limit
        remaining = limit - buffer.bytesize
        if bin.bytesize <= remaining
          buffer << bin
          return false
        end

        buffer << bin.byteslice(0, remaining)
      end
      true
    end

    # Drains an IO-like object without #readpartial in bounded chunks. A
    # zero-argument #read double (ArgumentError on the first length argument)
    # falls back to a single bare #read, then slices and marks truncation.
    def read_bounded_fallback(io, buffer, limit)
      truncated = false
      chunked = true
      first_attempt = true

      loop do
        chunk =
          begin
            io.read(READ_CHUNK_BYTES)
          rescue ArgumentError
            raise unless chunked && first_attempt

            chunked = false
            io.read
          end
        first_attempt = false
        break if chunk.nil? || chunk.empty?

        truncated = true if append_bounded(buffer, chunk, limit)
        break unless chunked
      end
      truncated
    end

    def empty_reader_result(raw_output:, error: false)
      { output: raw_output ? "".b : "", truncated: false, error: error }
    end

    def drain_reader(thread, io, raw_output: false)
      return normalize_reader_result(thread.value, raw_output: raw_output) if thread.join(2)

      begin
        io.close
      rescue StandardError
        nil
      end
      return normalize_reader_result(thread.value, raw_output: raw_output) if thread.join(1)

      thread.kill
      thread.join(1)
      empty_reader_result(raw_output: raw_output, error: true)
    rescue StandardError
      empty_reader_result(raw_output: raw_output, error: true)
    end

    def normalize_reader_result(value, raw_output:)
      return value if value.is_a?(Hash) && value.key?(:output)

      { output: raw_output ? value.to_s.b : value.to_s, truncated: false, error: false }
    end

    # Carries the in-flight child pid on a SignalException through the unwind
    # so Runner/ChainRunner can record which agent process was interrupted.
    def annotate_signal_exception(error, pid)
      return error unless error.is_a?(SignalException)

      error.instance_variable_set(:@klim_child_pid, pid)
      error
    end

    def interrupted_child_pid(error)
      return nil unless error.is_a?(SignalException)

      error.instance_variable_get(:@klim_child_pid)
    end

    # Kills the direct child's process group plus any descendant that escaped
    # into its own group/session (setsid, daemonized agents). Parentage survives
    # setsid, so enumerating descendants before signalling reaches those too.
    def terminate_tree(root_pid)
      descendants = descendant_pids(root_pid)
      begin
        terminate_process_group(root_pid)
        descendants.each { |pid| signal_pid(pid, "TERM") }
        sleep 0.3
      ensure
        # A second signal during the grace sleep must not skip the KILL pass.
        descendants.each { |pid| signal_pid(pid, "KILL") }
      end
    end

    def descendant_pids(root_pid)
      return [] if Platform.windows? || root_pid.nil?

      children = File.directory?("/proc") ? proc_child_map : nil
      found = []
      seen = Set.new
      queue = [root_pid]
      until queue.empty?
        parent = queue.shift
        kids = children ? (children[parent] || []) : pgrep_children(parent)
        kids.each do |pid|
          next if pid == root_pid || !seen.add?(pid)

          found << pid
          queue << pid
        end
      end
      found
    rescue StandardError
      []
    end

    def proc_child_map
      map = {}
      Dir.glob("/proc/[0-9]*/stat").each do |path|
        content = begin
          File.read(path)
        rescue SystemCallError
          next
        end
        close_idx = content.rindex(")")
        next unless close_idx

        pid = File.basename(File.dirname(path)).to_i
        ppid = content[(close_idx + 1)..].to_s.split[1].to_i
        (map[ppid] ||= []) << pid if ppid.positive?
      end
      map
    end

    def pgrep_children(parent)
      out, status = Open3.capture2("pgrep", "-P", parent.to_s)
      status.success? ? out.split.map(&:to_i) : []
    rescue SystemCallError
      []
    end

    def signal_pid(pid, signal)
      Process.kill(signal, pid)
    rescue Errno::ESRCH, Errno::EPERM, Errno::ENOENT
      nil
    end

    def terminate_process_group(pid)
      if Platform.windows?
        Open3.capture3("taskkill", "/T", "/F", "/PID", pid.to_s)
      else
        begin
          Process.kill("TERM", -pid)
          sleep 0.5
        ensure
          Process.kill("KILL", -pid)
        end
      end
    rescue Errno::ESRCH, Errno::EPERM, Errno::ENOENT
      begin
        Process.kill("KILL", pid)
      rescue StandardError
        nil
      end
    end
  end
end
