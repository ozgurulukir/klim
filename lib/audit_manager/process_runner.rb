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

    def capture(*cmd, chdir:, env: {})
      Open3.capture3(build_child_env(chdir, env), *cmd, chdir: chdir)
    end

    def run(cmd, chdir:, timeout_sec:, env: {})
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
        out_reader = Thread.new { stdout.read }
        err_reader = Thread.new { stderr.read }

        if wait_thr.join(timeout_sec).nil?
          timed_out = true
          terminate_process_group(wait_thr.pid)
          wait_thr.join(2)
        end

        stdout_str = out_reader.value.to_s
        stderr_str = err_reader.value.to_s
        exit_code = timed_out ? nil : wait_thr.value.exitstatus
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
