# frozen_string_literal: true

require_relative "test_helper"

class ProcessRunnerTest < AuditManagerTestCase
  # IO-like double without #readpartial that serves bounded chunks from #read(n).
  class ChunkedIo
    attr_reader :read_sizes

    def initialize(chunks)
      @chunks = chunks.map(&:b)
      @read_sizes = []
    end

    def drained?
      @chunks.empty?
    end

    def read(length)
      @read_sizes << length
      @chunks.shift
    end
  end

  def test_process_runner_handles_ok_error_and_timeout
    ok = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", 'puts ENV["KLIM_TEST_VAL"]'],
      env: { "KLIM_TEST_VAL" => "hello-seam" },
      chdir: @repo_dir,
      timeout_sec: 5
    )
    assert_equal "ok", ok[:status]
    assert_equal 0, ok[:exit_code]
    refute ok[:timed_out]
    assert_equal "hello-seam", ok[:stdout].strip

    fail_res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", 'warn "boom"; exit 3'],
      chdir: @repo_dir,
      timeout_sec: 5
    )
    assert_equal "error", fail_res[:status]
    assert_equal 3, fail_res[:exit_code]
    assert_includes fail_res[:stderr], "boom"

    timed = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "sleep 10"],
      chdir: @repo_dir,
      timeout_sec: 0.3
    )
    assert_equal "timeout", timed[:status]
    assert timed[:timed_out]
    assert_nil timed[:exit_code]
  end

  def test_process_runner_sanitizes_pwd_git_and_bundler_env_for_child
    target_dir = File.join(@tmp_dir, "isolated-target")
    FileUtils.mkdir_p(target_dir)

    saved = {}
    poisoned = {
      "PWD" => "/some/leaked/parent/repo",
      "OLDPWD" => "/some/leaked/oldpwd",
      "INIT_CWD" => "/some/leaked/init-cwd",
      "GIT_DIR" => "/some/leaked/.git",
      "GIT_WORK_TREE" => "/some/leaked",
      "BUNDLE_GEMFILE" => "/some/leaked/Gemfile"
    }

    poisoned.each do |k, v|
      saved[k] = ENV.key?(k) ? ENV[k] : :__missing__
      ENV[k] = v
    end

    begin
      ruby_probe = <<~RUBY
        require "json"
        puts JSON.generate(
          pwd: ENV["PWD"],
          dir_pwd: Dir.pwd,
          oldpwd: ENV["OLDPWD"],
          init_cwd: ENV["INIT_CWD"],
          git_dir: ENV["GIT_DIR"],
          git_work_tree: ENV["GIT_WORK_TREE"],
          bundle_gemfile: ENV["BUNDLE_GEMFILE"],
          custom: ENV["KLIM_TEST_CUSTOM"]
        )
      RUBY

      res = AuditManager::ProcessRunner.run(
        [RbConfig.ruby, "-e", ruby_probe],
        chdir: target_dir,
        timeout_sec: 10,
        env: { "KLIM_TEST_CUSTOM" => "kept" }
      )

      assert_equal "ok", res[:status], "stderr: #{res[:stderr]}"
      observed = JSON.parse(res[:stdout])
      expected_pwd = AuditManager::Platform.windows? ? File.expand_path(target_dir).tr("/", "\\") : File.expand_path(target_dir)
      assert_equal expected_pwd, observed["pwd"]
      assert_equal File.realpath(target_dir), File.realpath(observed["dir_pwd"])
      assert_nil observed["oldpwd"]
      assert_nil observed["init_cwd"]
      assert_nil observed["git_dir"]
      assert_nil observed["git_work_tree"]
      assert_nil observed["bundle_gemfile"]
      assert_equal "kept", observed["custom"]

      win_env = AuditManager::ProcessRunner.build_child_env(target_dir, {}, windows: true)
      refute_includes win_env["PWD"], "/"
      assert_equal File.expand_path(target_dir).tr("/", "\\"), win_env["PWD"]
    ensure
      saved.each do |k, v|
        if v == :__missing__
          ENV.delete(k)
        else
          ENV[k] = v
        end
      end
    end
  end

  def test_process_runner_rejects_nonpositive_timeout
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true"], chdir: @repo_dir, timeout_sec: 0)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true"], chdir: @repo_dir, timeout_sec: "abc")
    end
  end

  def test_process_runner_singleton_path_with_space_and_semicolon_runs_literally_without_shell
    skip "executable sh scripts are not applicable on Windows" if AuditManager::Platform.windows?

    Dir.mktmpdir do |dir|
      script = File.join(dir, "run me;touch pwned.sh")
      File.write(script, "#!/bin/sh\necho singleton-ok\nprintf 'ARG<%s>\\n' \"$@\"\n")
      File.chmod(0o755, script)

      res = AuditManager::ProcessRunner.run([script], chdir: dir, timeout_sec: 5)
      assert_equal "ok", res[:status], res.inspect
      assert_includes res[:stdout], "singleton-ok"
      refute_path_exists File.join(dir, "pwned.sh")

      res2 = AuditManager::ProcessRunner.run([script, "a b; touch pwned2.sh", "$HOME", "*"], chdir: dir, timeout_sec: 5)
      assert_equal "ok", res2[:status], res2.inspect
      assert_includes res2[:stdout], "ARG<a b; touch pwned2.sh>"
      assert_includes res2[:stdout], "ARG<$HOME>"
      assert_includes res2[:stdout], "ARG<*>"
      refute_path_exists File.join(dir, "pwned2.sh")
    end
  end

  def test_process_runner_two_arg_command_passes_second_argument
    res = AuditManager::ProcessRunner.run([RbConfig.ruby, "--version"], chdir: @repo_dir, timeout_sec: 5)
    assert_equal "ok", res[:status], res.inspect
    assert_includes res[:stdout], "ruby"
  end

  def test_process_runner_rejects_empty_and_non_string_commands
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([nil], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([[["true"]]], chdir: @repo_dir, timeout_sec: 5)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(["true", 42], chdir: @repo_dir, timeout_sec: 5)
    end
  end

  def test_process_runner_flattens_nested_argv
    res = AuditManager::ProcessRunner.run([[RbConfig.ruby, "-e", "puts ARGV[0]"], "nested-arg"],
                                          chdir: @repo_dir, timeout_sec: 5)
    assert_equal "nested-arg", res[:stdout].strip

    res2 = AuditManager::ProcessRunner.run([RbConfig.ruby, ["-e", "puts ARGV[0]"], "mixed-arg"],
                                           chdir: @repo_dir, timeout_sec: 5)
    assert_equal "mixed-arg", res2[:stdout].strip
  end

  def test_process_runner_resolved_relative_path_binary_runs_from_other_chdir
    skip "executable sh scripts are not applicable on Windows" if AuditManager::Platform.windows?

    bin_dir = File.join(@tmp_dir, "bin-rel")
    FileUtils.mkdir_p(bin_dir)
    script = File.join(bin_dir, "myagent")
    File.write(script, "#!/bin/sh\necho relative-path-ok\n")
    File.chmod(0o755, script)

    prev_path = ENV["PATH"]
    begin
      ENV["PATH"] = "bin-rel#{File::PATH_SEPARATOR}#{prev_path}"
      resolved = Dir.chdir(@tmp_dir) { AuditManager::AgentRegistry.resolve_binary("myagent") }
      assert_equal File.realpath(script), File.realpath(resolved)
      assert resolved.start_with?(File::SEPARATOR)

      res = AuditManager::ProcessRunner.run([resolved], chdir: @repo_dir, timeout_sec: 5)
      assert_equal "ok", res[:status], res.inspect
      assert_equal "relative-path-ok", res[:stdout].strip
    ensure
      ENV["PATH"] = prev_path
    end
  end

  def test_process_runner_timeout_with_detached_descendant_returns_promptly
    skip "setsid not available" unless system("command -v setsid >/dev/null 2>&1")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # setsid child inherits the stdout pipe and keeps it open after the
    # parent is killed, so .value on the reader thread would block forever.
    res = AuditManager::ProcessRunner.run(
      ["bash", "-c", "setsid sh -c 'sleep 30' & wait"],
      chdir: @repo_dir, timeout_sec: 1
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal "timeout", res[:status]
    assert_operator elapsed, :<, 8, "timeout must not wait for detached descendants (took #{elapsed.round(1)}s)"
  end

  def test_process_runner_timeout_kills_detached_descendants_and_reaps
    skip "setsid not available" unless system("command -v setsid >/dev/null 2>&1")

    marker = File.join(@tmp_dir, "detached-survivor.marker")
    FileUtils.rm_f(marker)
    script = "setsid sh -c 'sleep 2; touch #{Shellwords.escape(marker)}' >/dev/null 2>&1 & wait"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = AuditManager::ProcessRunner.run(["bash", "-c", script], chdir: @repo_dir, timeout_sec: 0.5)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal "timeout", res[:status]
    assert_operator elapsed, :<, 6, "timeout must not wait for detached descendants (took #{elapsed.round(1)}s)"

    sleep 2.5
    refute_path_exists marker, "detached descendant survived timeout"
  end

  def test_process_runner_scrubs_invalid_utf8_from_subprocess_output
    res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "STDOUT.write(\"x\\xFFy\".b); STDERR.write(\"e\\xFFe\".b); exit 2"],
      chdir: @repo_dir, timeout_sec: 10
    )
    assert_predicate res[:stdout], :valid_encoding?
    assert_predicate res[:stderr], :valid_encoding?
    assert_includes res[:stdout], "x"
    assert_includes res[:stderr], "e"
    assert_equal 2, res[:exit_code]
  end

  def test_process_runner_caps_text_output_drains_pipe_and_marks_truncation
    total_bytes = 256 * 1024
    cap = 1024
    res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "STDOUT.write('A' * #{total_bytes}); STDOUT.flush"],
      chdir: @repo_dir, timeout_sec: 10, max_output_bytes: cap
    )
    assert_equal "ok", res[:status], res.inspect
    assert_equal 0, res[:exit_code]
    assert_equal true, res[:stdout_truncated]
    assert_equal false, res[:stderr_truncated]
    assert res[:stdout].start_with?("A" * cap)
    assert_includes res[:stdout], "output truncated at #{cap} bytes"
    assert_operator res[:stdout].bytesize, :<, total_bytes
  end

  def test_process_runner_preserves_multibyte_utf8_across_read_chunks
    chunk_boundary = AuditManager::ProcessRunner::READ_CHUNK_BYTES
    marker = "\u{1F680}" # 4-byte UTF-8 sequence split across chunk_boundary
    prefix_len = chunk_boundary - 2
    script = "STDOUT.write(('a' * #{prefix_len}).b + #{marker.inspect}.b + ('b' * 32).b)"
    res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", script],
      chdir: @repo_dir, timeout_sec: 10
    )
    assert_equal "ok", res[:status], res.inspect
    assert_equal false, res[:stdout_truncated]
    assert_predicate res[:stdout], :valid_encoding?
    assert_includes res[:stdout], marker
    refute_includes res[:stdout], "\uFFFD"
  end

  def test_process_runner_raw_output_fails_closed_on_overflow
    res = AuditManager::ProcessRunner.run(
      [RbConfig.ruby, "-e", "STDOUT.write('k' * 2048)"],
      chdir: @repo_dir, timeout_sec: 10, raw_output: true, max_output_bytes: 128
    )
    assert_equal "error", res[:status]
    assert_nil res[:exit_code]
    assert_equal true, res[:stdout_truncated]

    _out, _err, status = AuditManager::ProcessRunner.capture(
      RbConfig.ruby, "-e", "STDERR.write('e' * 2048)",
      chdir: @repo_dir, timeout_sec: 10, raw_output: true, max_output_bytes: 128
    )
    refute_predicate status, :success?
    assert_nil status.exitstatus
  end

  def test_inert_git_env_fails_closed_when_raw_output_exceeds_cap
    original_capture = AuditManager::ProcessRunner.method(:capture)
    capped_capture = lambda do |*cmd, **kwargs|
      kwargs[:max_output_bytes] = 16 if kwargs[:raw_output]
      original_capture.call(*cmd, **kwargs)
    end

    AuditManager::ProcessRunner.stub(:capture, capped_capture) do
      assert_nil AuditManager::GitInspector.inert_git_env(chdir: @repo_dir)
    end
  end

  def test_process_runner_rejects_nonpositive_max_output_bytes
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([RbConfig.ruby, "-e", "nil"], chdir: @repo_dir, timeout_sec: 5, max_output_bytes: 0)
    end
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run([RbConfig.ruby, "-e", "nil"], chdir: @repo_dir, timeout_sec: 5, max_output_bytes: -10)
    end
  end

  def test_process_runner_rejects_float_and_invalid_max_output_bytes_values
    assert_raises(ArgumentError) do
      AuditManager::ProcessRunner.run(
        [RbConfig.ruby, "-e", "nil"],
        chdir: @repo_dir, timeout_sec: 5, max_output_bytes: 128.9
      )
    end

    [0, -1, 1.5, nil, "12.5", "abc"].each do |bad|
      assert_raises(ArgumentError, "read_quietly must reject #{bad.inspect}") do
        AuditManager::ProcessRunner.read_quietly(StringIO.new("data"), max_bytes: bad)
      end
      assert_raises(ArgumentError, "read_raw must reject #{bad.inspect}") do
        AuditManager::ProcessRunner.read_raw(StringIO.new("data"), max_bytes: bad)
      end
    end
  end

  def test_read_stream_fallback_retains_limit_drains_chunks_and_marks_truncation
    io = ChunkedIo.new(%w[abcd efgh ij])
    result = AuditManager::ProcessRunner.read_stream(io, raw_output: true, max_bytes: 6)

    assert_equal "abcdef".b, result[:output]
    assert_equal true, result[:truncated]
    assert_equal false, result[:error]
    assert_predicate io, :drained?
    assert_operator io.read_sizes.size, :>, 1
    assert(io.read_sizes.all? { |size| size == AuditManager::ProcessRunner::READ_CHUNK_BYTES })

    quiet_io = ChunkedIo.new(%w[abcd efgh ij])
    text = AuditManager::ProcessRunner.read_quietly(quiet_io, max_bytes: 6)
    assert text.start_with?("abcdef")
    assert_includes text, "output truncated at 6 bytes"
    assert_predicate quiet_io, :drained?
    assert_operator quiet_io.read_sizes.size, :>, 1

    raw_io = ChunkedIo.new(%w[abcd efgh ij])
    assert_equal "abcdef".b, AuditManager::ProcessRunner.read_raw(raw_io, max_bytes: 6)
    assert_predicate raw_io, :drained?
    assert_operator raw_io.read_sizes.size, :>, 1
  end

  def test_read_quietly_supports_zero_argument_read_double
    fake_io = Object.new
    fake_io.define_singleton_method(:read) { "café".dup.force_encoding(Encoding::US_ASCII) }

    result = AuditManager::ProcessRunner.read_quietly(fake_io)
    assert_equal "café", result
    assert_equal Encoding::UTF_8, result.encoding
  end

  def test_read_stream_terminates_promptly_on_empty_readpartial_chunk
    empty_io = Object.new
    empty_io.define_singleton_method(:readpartial) { |_size| "".b }

    result = Timeout.timeout(1) do
      AuditManager::ProcessRunner.read_stream(empty_io, raw_output: false, max_bytes: 64)
    end

    assert_equal "", result[:output]
    assert_equal false, result[:truncated]
    assert_equal false, result[:error]
  end

  def test_process_runner_signal_helpers_carry_child_pid_only_for_signals
    interrupt = Interrupt.new
    assert_same interrupt, AuditManager::ProcessRunner.annotate_signal_exception(interrupt, 12_345)
    assert_equal 12_345, AuditManager::ProcessRunner.interrupted_child_pid(interrupt)
    assert_nil AuditManager::ProcessRunner.interrupted_child_pid(SignalException.new("TERM"))
    assert_nil AuditManager::ProcessRunner.interrupted_child_pid(StandardError.new("boom"))

    standard = StandardError.new("boom")
    assert_same standard, AuditManager::ProcessRunner.annotate_signal_exception(standard, 12_345)
    assert_nil AuditManager::ProcessRunner.interrupted_child_pid(standard)
  end

  def test_build_child_env_unsets_indexed_git_config_overrides_but_keeps_explicit_env
    poisoned = {
      "GIT_CONFIG_PARAMETERS" => "'filter.evil.clean=/tmp/evil'",
      "GIT_CONFIG_COUNT" => "2",
      "GIT_CONFIG_KEY_0" => "filter.evil.clean",
      "GIT_CONFIG_VALUE_0" => "/tmp/evil",
      "GIT_CONFIG_KEY_1" => "core.fsmonitor",
      "GIT_CONFIG_VALUE_1" => "/tmp/evil",
      "GIT_CONFIG_GLOBAL" => "/tmp/evil-gitconfig",
      "GIT_CONFIG_SYSTEM" => "/tmp/evil-system-gitconfig"
    }
    saved = poisoned.to_h { |key, _| [key, ENV.key?(key) ? ENV[key] : :__missing__] }
    poisoned.each { |key, value| ENV[key] = value }

    begin
      explicit = {
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "filter.safe.clean",
        "GIT_CONFIG_VALUE_0" => ""
      }
      env = AuditManager::ProcessRunner.build_child_env(@repo_dir, explicit)
      %w[GIT_CONFIG_PARAMETERS GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM].each do |key|
        assert_nil env[key], "expected #{key} to be unset"
      end
      {
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "filter.safe.clean",
        "GIT_CONFIG_VALUE_0" => ""
      }.each { |key, value| assert_equal value, env[key], "unexpected child env for #{key}" }

      probe = <<~RUBY
        require "json"
        puts JSON.generate(ENV.to_h.select { |k, _| k.start_with?("GIT_CONFIG") })
      RUBY
      res = AuditManager::ProcessRunner.run([RbConfig.ruby, "-e", probe], chdir: @repo_dir, timeout_sec: 10, env: explicit)
      assert_equal "ok", res[:status], "stderr: #{res[:stderr]}"
      assert_equal explicit, JSON.parse(res[:stdout])
    ensure
      saved.each { |key, value| value == :__missing__ ? ENV.delete(key) : ENV[key] = value }
    end
  end

  def test_descendant_pids_deduplicates_repeated_and_cyclic_children
    skip "POSIX process tree required" if AuditManager::Platform.windows?

    child_map = { 100 => [101, 101, 102], 101 => [102, 100, 103], 102 => [103], 103 => [101] }
    AuditManager::ProcessRunner.stub(:proc_child_map, child_map) do
      assert_equal [101, 102, 103], AuditManager::ProcessRunner.descendant_pids(100)
    end
  end

  def test_terminate_tree_still_sends_kill_after_second_signal_during_grace
    signals = []
    AuditManager::ProcessRunner.stub(:descendant_pids, [42_424]) do
      AuditManager::ProcessRunner.stub(:terminate_process_group, nil) do
        AuditManager::ProcessRunner.stub(:signal_pid, ->(pid, sig) { signals << [sig, pid] }) do
          AuditManager::ProcessRunner.stub(:sleep, ->(_sec) { raise Interrupt }) do
            assert_raises(Interrupt) { AuditManager::ProcessRunner.terminate_tree(999) }
          end
        end
      end
    end
    assert_includes signals, ["TERM", 42_424]
    assert_includes signals, ["KILL", 42_424]
  end

  def test_terminate_process_group_still_sends_kill_after_second_signal
    skip "POSIX process groups required" if AuditManager::Platform.windows?

    calls = []
    killer = lambda do |signal, pid|
      calls << [signal, pid]
      raise Interrupt if signal == "TERM"
    end
    Process.stub(:kill, killer) do
      assert_raises(Interrupt) { AuditManager::ProcessRunner.terminate_process_group(999) }
    end
    assert_equal [["TERM", -999], ["KILL", -999]], calls
  end
end
