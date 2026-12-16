# frozen_string_literal: true

require "open3"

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

    def capture(*cmd, chdir:, env: {}, timeout_sec: 60)
      res = run(cmd, chdir: chdir, timeout_sec: timeout_sec, env: env)
      status = ResultStatus.new(res[:timed_out] ? nil : res[:exit_code])
      [res[:stdout], res[:stderr], status]
    end

    def run(cmd, chdir:, timeout_sec:, env: {})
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

      child_env = build_child_env(chdir, env)
      popen_args = [child_env, *cmd]
      Open3.popen3(*popen_args, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        out_reader = Thread.new { read_quietly(stdout) }
        err_reader = Thread.new { read_quietly(stderr) }

        if wait_thr.join(timeout).nil?
          timed_out = true
          terminate_process_group(wait_thr.pid)
          unless wait_thr.join(2)
            terminate_process_group(wait_thr.pid)
            wait_thr.join(2)
          end
        end

        # A detached descendant (setsid/daemonized agent) can keep the pipe
        # write ends open after the child exits or is killed; reading the
        # reader threads unconditionally would block past the timeout while
        # the caller holds the job lock. Drain with bounded deadlines.
        stdout_str = drain_reader(out_reader, stdout)
        stderr_str = drain_reader(err_reader, stderr)
        exit_code = timed_out ? nil : wait_thr.value&.exitstatus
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

    def read_quietly(io)
      io.read.to_s
    rescue StandardError
      ""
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
