# frozen_string_literal: true

require "open3"

module AuditManager
  # Cross-platform external command execution with process-group isolation and timeout termination.
  module ProcessRunner
    module_function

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

      popen_args = env.empty? ? cmd : [env, *cmd]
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
