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
    ].freeze

    # Bundler variables that can leak Klim's own Gemfile into target repos.
    BUNDLER_UNSET_ENV_KEYS = %w[
      BUNDLE_GEMFILE
      BUNDLE_BIN_PATH
      BUNDLER_SETUP
      BUNDLER_VERSION
    ].freeze

    UNSET_ENV_KEYS = (CONTEXT_UNSET_ENV_KEYS + BUNDLER_UNSET_ENV_KEYS).freeze

    module_function

    def build_child_env(chdir, env = {}, windows: Platform.windows?)
      sanitized = {}
      UNSET_ENV_KEYS.each { |key| sanitized[key] = nil }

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

    def capture(*cmd, chdir:, env: {}, timeout_sec: 60, raw_output: false)
      res = run(cmd, chdir: chdir, timeout_sec: timeout_sec, env: env, raw_output: raw_output)
      status = ResultStatus.new(res[:timed_out] ? nil : res[:exit_code])
      [res[:stdout], res[:stderr], status]
    end

    def run(cmd, chdir:, timeout_sec:, env: {}, raw_output: false)
      timeout = Float(timeout_sec, exception: false)
      if timeout.nil? || timeout <= 0
        raise ArgumentError, "timeout_sec must be a positive number of seconds (got #{timeout_sec.inspect})"
      end

      stdout_str = +""
      stderr_str = +""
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
        out_reader = Thread.new { raw_output ? read_raw(stdout) : read_quietly(stdout) }
        err_reader = Thread.new { raw_output ? read_raw(stderr) : read_quietly(stderr) }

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
        stdout_str = drain_reader(out_reader, stdout)
        stderr_str = drain_reader(err_reader, stderr)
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
      end

      status =
        if timed_out
          "timeout"
        elsif exit_code == 0
          "ok"
        else
          "error"
        end

      {
        stdout: stdout_str,
        stderr: stderr_str,
        exit_code: exit_code,
        timed_out: timed_out,
        status: status
      }
    end

    # Subprocess bytes are not guaranteed valid UTF-8 (agents, git output,
    # scripts in any locale). Normalize at the read boundary so every consumer
    # -- draft parsing, report/handoff extraction, stderr logging -- can use
    # ordinary string operations without encoding exceptions.
    def read_quietly(io)
      AuditManager::TextNormalizer.to_utf8(io.read.to_s)
    rescue StandardError
      ""
    end

    # Raw byte capture for callers that must inspect undecodable config keys
    # before deciding to fail closed. Callers must validate encoding before
    # any string or regex operation on the returned bytes.
    def read_raw(io)
      io.read.to_s.b
    rescue StandardError
      "".b
    end

    def drain_reader(thread, io)
      return thread.value.to_s if thread.join(2)

      begin
        io.close
      rescue StandardError
        nil
      end
      return thread.value.to_s if thread.join(1)

      thread.kill
      thread.join(1)
      ""
    rescue StandardError
      ""
    end

    # Kills the direct child's process group plus any descendant that escaped
    # into its own group/session (setsid, daemonized agents). Parentage survives
    # setsid, so enumerating descendants before signalling reaches those too.
    def terminate_tree(root_pid)
      descendants = descendant_pids(root_pid)
      terminate_process_group(root_pid)
      descendants.each { |pid| signal_pid(pid, "TERM") }
      sleep 0.3
      descendants.each { |pid| signal_pid(pid, "KILL") }
    end

    def descendant_pids(root_pid)
      return [] if Platform.windows? || root_pid.nil?

      children = File.directory?("/proc") ? proc_child_map : nil
      found = []
      queue = [root_pid]
      until queue.empty?
        parent = queue.shift
        kids = children ? (children[parent] || []) : pgrep_children(parent)
        kids.each do |pid|
          next if pid == root_pid || found.include?(pid)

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
        Process.kill("TERM", -pid)
        sleep 0.5
        Process.kill("KILL", -pid)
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
