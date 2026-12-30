# frozen_string_literal: true

require_relative "test_helper"

class StoresTest < AuditManagerTestCase
  def test_bootstrap_initializes_empty_stores_and_requires_explicit_prompt
    assert_path_exists @config.jobs_file
    job_store = AuditManager::JobStore.new(@config)
    assert_empty job_store.all

    prompt_store = AuditManager::PromptStore.new(@config)
    assert_path_exists @config.prompts_file
    assert_empty prompt_store.all

    err = assert_raises(AuditManager::ValidationError) do
      job_store.save({
                       "id" => "missing-prompt-job",
                       "name" => "Missing Prompt Job",
                       "repo_dir" => @repo_dir,
                       "source_type" => "prompt",
                       "audit_prompt" => "   ",
                       "timeout_sec" => 60
                     })
    end
    assert_includes err.message, "audit_prompt is empty"
  end

  def test_job_store_saves_inline_and_file_jobs_with_validation
    store = AuditManager::JobStore.new(@config)

    inline_job = store.save(
      {
        "id" => "proj-inline",
        "name" => "Inline Test",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "agy_bin" => "agy",
        "audit_prompt" => "Check repo",
        "source_type" => "inline",
        "timeout_sec" => "60",
        "cron_expr" => "*/30 * * * *"
      },
      inline_script: "#!/usr/bin/env bash\necho '# Inline OK'\n",
      creating: true
    )

    assert_equal "inline", inline_job["source_type"]
    assert_equal "agy", inline_job["agent_bin"]
    refute inline_job.key?("agy_bin"), "saved jobs must not emit legacy agy_bin key"
    assert_path_exists inline_job["script_path"]
    assert File.executable?(inline_job["script_path"]) unless AuditManager::Platform.windows?
    assert_includes store.read_inline_script("proj-inline"), "Inline OK"

    ext_script = File.join(@tmp_dir, "ext.sh")
    File.write(ext_script, "#!/usr/bin/env bash\necho '# File OK'\n")
    File.chmod(0o755, ext_script)

    file_job = store.save(
      {
        "id" => "proj-file",
        "name" => "File Test",
        "enabled" => true,
        "repo_dir" => @repo_dir,
        "source_type" => "file",
        "script_path" => ext_script,
        "timeout_sec" => "60"
      },
      creating: true
    )

    assert_equal "file", file_job["source_type"]
    assert_equal ext_script, file_job["script_path"]

    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "../bad", "name" => "Bad", "repo_dir" => @repo_dir, "source_type" => "file", "script_path" => ext_script, "timeout_sec" => "30" }, creating: true)
    end
  end

  def test_job_store_persists_and_validates_base_ref
    store = AuditManager::JobStore.new(@config)
    base = { "id" => "base-ref-job", "name" => "Base Ref", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 }

    saved = store.save(base.merge("base_ref" => "origin/main"), creating: true)
    assert_equal "origin/main", saved["base_ref"]
    assert_equal "origin/main", store.find("base-ref-job")["base_ref"]

    # Empty means HEAD and must survive a legacy record written before the
    # field existed (hydrate_defaults backfills "").
    legacy = JSON.parse(File.read(@config.jobs_file)).first
    legacy.delete("base_ref")
    File.write(@config.jobs_file, JSON.generate([legacy]))
    assert_equal "", store.find("base-ref-job")["base_ref"]

    # Lexical gate mirrors git check-ref-format: option-like, range, reflog,
    # and operator characters are rejected at save time.
    ["-main", "a..b", "main@{1}", "main:foo", "main~1", "main^", "a b", "/main", "main/", ".hidden", "a/.b", "a.lock", "a//b"].each do |bad_ref|
      err = assert_raises(AuditManager::ValidationError, bad_ref) do
        store.save(base.merge("id" => "bad-ref-job", "base_ref" => bad_ref), creating: true)
      end
      assert_includes err.message, "base_ref"
    end
    assert_nil store.find("bad-ref-job")
  end

  def test_job_store_save_and_validate_reject_unsafe_agent_args
    store = AuditManager::JobStore.new(@config)
    base = { "id" => "safe-args-job", "name" => "Safe Args", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 }

    [
      ["-C /tmp/evil", "Cannot use directory override flag"],
      ["--cd /tmp/evil", "Cannot use directory override flag"],
      ["--yolo", "Cannot use sandbox/approval override flag"],
      ["--dangerously-skip-permissions", "Cannot use sandbox/approval override flag"],
      ["--", "Cannot use '--' in agent_args"],
      ["--model 'unterminated", "Invalid agent_args syntax"]
    ].each do |args, expected|
      err = assert_raises(AuditManager::ValidationError, args) do
        store.save(base.merge("agent_args" => args), creating: true)
      end
      assert_includes err.message, expected
      err = assert_raises(AuditManager::ValidationError, args) do
        store.validate(base.merge("agent_args" => args))
      end
      assert_includes err.message, expected
    end

    # Per-agent validation must use the effective agent_type, not just the default.
    err = assert_raises(AuditManager::ValidationError) do
      store.save(base.merge("agent_type" => "codex", "agent_args" => "-c model=o3"), creating: true)
    end
    assert_includes err.message, "Cannot use sandbox/approval override flag"

    assert_empty store.all
    saved = store.save(base.merge("agent_args" => "--model gpt-5"), creating: true)
    assert_equal "--model gpt-5", saved["agent_args"]
    assert_equal "--model gpt-5", store.find("safe-args-job")["agent_args"]
  end

  def test_job_store_script_validation_precedes_workspace_mode
    store = AuditManager::JobStore.new(@config)
    err = assert_raises(AuditManager::ValidationError) do
      store.save(
        {
          "id" => "multi-fault",
          "name" => "Multi Fault",
          "repo_dir" => @repo_dir,
          "source_type" => "inline",
          "workspace_mode" => "bogus",
          "timeout_sec" => "60"
        },
        inline_script: "",
        creating: true
      )
    end
    assert_includes err.message, "script content is empty"
  end

  def test_corrupt_store_files_raise_instead_of_being_wiped_on_save
    File.write(@config.jobs_file, "{not json\n")
    store = AuditManager::JobStore.new(@config)
    assert_raises(AuditManager::ValidationError) { store.all }
    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "survivor", "name" => "Survivor", "repo_dir" => @repo_dir,
                   "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 }, creating: true)
    end
    assert_equal "{not json\n", File.read(@config.jobs_file)

    # Wrong top-level shape is corruption too, not an empty store.
    File.write(@config.prompts_file, JSON.generate({ "id" => "x" }))
    assert_raises(AuditManager::ValidationError) { AuditManager::PromptStore.new(@config).all }

    File.write(@config.chains_file, JSON.generate([1, 2, 3]))
    assert_raises(AuditManager::ValidationError) { AuditManager::ChainStore.new(@config).all }
  end

  def test_invalid_utf8_store_files_raise_actionable_validation_error
    # JSON.parse accepts invalid UTF-8 inside JSON strings, so a single bad byte
    # in the hand-editable jobs.json used to slip past the shape check, reach
    # JobStore#hydrate_defaults, and raise ArgumentError from .strip mid-request
    # (HTTP 500 on every dashboard route). The shared load_records boundary now
    # rejects undecodable bytes and refuses to overwrite the store.
    invalid_jobs_json = "[{\"id\":\"bad\",\"name\":\"x\",\"repo_dir\":\"/tmp\",\"agent_type\":\"\xFF\"}]\n".b
    File.binwrite(@config.jobs_file, invalid_jobs_json)
    store = AuditManager::JobStore.new(@config)

    error = assert_raises(AuditManager::ValidationError) { store.all }
    assert_includes error.message, "not valid UTF-8"
    assert_includes error.message, "To fix"

    assert_raises(AuditManager::ValidationError) do
      store.save({ "id" => "survivor", "name" => "Survivor", "repo_dir" => @repo_dir,
                   "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 }, creating: true)
    end
    assert_equal invalid_jobs_json, File.binread(@config.jobs_file)

    # The same guard covers the other array-of-object stores.
    File.binwrite(@config.prompts_file, "[{\"id\":\"bad\xFF\",\"title\":\"x\"}]\n".b)
    assert_raises(AuditManager::ValidationError) { AuditManager::PromptStore.new(@config).all }
  end

  def test_stores_use_private_file_modes_and_bootstrap_is_atomic_shape
    skip "POSIX file mode bits are not enforced on Windows" if AuditManager::Platform.windows?
    assert_equal 0o700, File.stat(@config.data_dir).mode & 0o777
    assert_equal 0o600, File.stat(@config.jobs_file).mode & 0o777
    prompt_store = AuditManager::PromptStore.new(@config)
    prompt_store.save({ "id" => "mode-prompt", "title" => "Mode", "content" => "body" })
    assert_equal 0o600, File.stat(@config.prompts_file).mode & 0o777
  end

  def test_inline_and_library_scripts_use_separate_namespaces
    scripts = AuditManager::ScriptStore.new(@config)
    scripts.save("shared", "#!/usr/bin/env bash\necho library\n")

    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "shared", "name" => "Shared Inline", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho inline-job\n", creating: true)

    inline_path = jobs.script_path_for("shared")
    assert_includes File.read(inline_path), "inline-job"
    assert_equal "#!/usr/bin/env bash\necho library\n", scripts.find("shared")["content"]
    assert_equal(["shared"], scripts.all.map { |s| s["name"] })

    # Switching away from inline removes the job script, not the library one.
    jobs.save({ "id" => "shared", "name" => "Shared Inline", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "now a prompt", "timeout_sec" => 30 })
    refute_path_exists inline_path
    assert_equal "#!/usr/bin/env bash\necho library\n", scripts.find("shared")["content"]
  end

  def test_missing_inline_script_never_falls_back_to_same_named_library_script
    scripts = AuditManager::ScriptStore.new(@config)
    scripts.save("myjob", "#!/usr/bin/env bash\necho SECRET_LIBRARY_SCRIPT\n")

    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "myjob", "name" => "Inline Job", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho INLINE_SCRIPT\n", creating: true)
    inline_path = jobs.script_path_for("myjob")
    FileUtils.rm_f(inline_path)

    assert_equal @config.default_inline_script, jobs.read_inline_script("myjob")

    # A failed jobs.json write must not roll back with the library script either.
    original_write_json = AuditManager::AtomicFile.method(:write_json)
    fail_write = lambda do |path, payload|
      raise Errno::ENOSPC, "No space left on device" if path == @config.jobs_file

      original_write_json.call(path, payload)
    end
    assert_raises(Errno::ENOSPC) do
      AuditManager::AtomicFile.stub(:write_json, fail_write) do
        jobs.save({ "id" => "myjob", "name" => "Inline Job", "repo_dir" => @repo_dir,
                    "source_type" => "inline", "timeout_sec" => 60 },
                  inline_script: "#!/usr/bin/env bash\necho UPDATED_INLINE_SCRIPT\n")
      end
    end
    refute_path_exists inline_path
    assert_equal "#!/usr/bin/env bash\necho SECRET_LIBRARY_SCRIPT\n", scripts.find("myjob")["content"]
  end

  def test_legacy_inline_script_path_migrates_to_inline_namespace
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "legacy-job", "name" => "Legacy", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("legacy-job")
    current = jobs.script_path_for("legacy-job")
    FileUtils.mv(current, legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    assert_includes jobs.read_inline_script("legacy-job"), "legacy"

    jobs.migrate_legacy_inline_scripts!

    migrated = jobs.all.first
    assert_equal current, migrated["script_path"]
    assert_path_exists migrated["script_path"]
    refute_path_exists legacy
    assert_includes jobs.read_inline_script("legacy-job"), "legacy"
  end

  def test_legacy_migration_neither_copies_nor_deletes_escaping_symlink
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "legacy-job", "name" => "Legacy", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("legacy-job")
    current = jobs.script_path_for("legacy-job")
    FileUtils.mv(current, legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    outside = File.join(@tmp_dir, "outside-secret.sh")
    File.write(outside, "#!/bin/sh\necho SECRET_DATA\n")
    FileUtils.rm_f(legacy)
    begin
      File.symlink(outside, legacy)
    rescue NotImplementedError, Errno::EPERM, Errno::EACCES
      skip "symlinks are not permitted on this platform"
    end

    jobs.migrate_legacy_inline_scripts!

    refute_path_exists current, "escaping symlink target must not be copied into the inline namespace"
    assert File.symlink?(legacy), "escaping symlink must not be deleted by migration"
    assert_equal outside, File.readlink(legacy)

    jobs.save({ "id" => "other-job", "name" => "Other", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "hi", "timeout_sec" => 30 },
              creating: true)

    refute_path_exists current, "saving an unrelated job must not copy escaping symlink target"
    assert File.symlink?(legacy), "saving an unrelated job must not delete escaping symlink"
    assert_equal outside, File.readlink(legacy)
  end

  def test_job_store_all_does_not_modify_legacy_inline_scripts
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "pure-read", "name" => "Pure Read", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("pure-read")
    current = jobs.script_path_for("pure-read")
    FileUtils.mv(current, legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    jobs.all
    jobs.find("pure-read")
    jobs.enabled_jobs

    assert_path_exists legacy, "reads must not delete the legacy script"
    refute_path_exists current, "reads must not create the inline namespace script"
  end

  def test_legacy_migration_cannot_clobber_concurrent_save
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "migrate-race", "name" => "Migrate Race", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho legacy\n", creating: true)

    legacy = jobs.legacy_script_path_for("migrate-race")
    FileUtils.mv(jobs.script_path_for("migrate-race"), legacy)
    records = JSON.parse(File.read(@config.jobs_file))
    records.first["script_path"] = legacy
    File.write(@config.jobs_file, JSON.pretty_generate(records))

    original_binread = File.method(:binread)
    at_legacy_read = Queue.new
    release_migration = Queue.new
    first_read_lock = Mutex.new
    first_read = true
    # Pause only the first legacy read: if the lock were removed, a second
    # blocked caller would deadlock instead of failing the assertion cleanly.
    paused_binread = lambda do |path, *args|
      pause = first_read_lock.synchronize do
        if first_read && path == legacy
          first_read = false
          true
        else
          false
        end
      end
      if pause
        at_legacy_read << true
        Timeout.timeout(5) { release_migration.pop }
      end
      result = original_binread.call(path, *args)
      # Windows text-mode writes expand LF to CRLF; normalize the migrated
      # copy so the content comparison behaves like POSIX binary writes.
      if AuditManager::Platform.windows? && path == jobs.script_path_for("migrate-race")
        result = result.gsub("\r\n".b, "\n".b)
      end
      result
    end

    saver_at_lock = Queue.new
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    observed_with_lock = lambda do |lock_path, &block|
      saver_at_lock << true if lock_path.end_with?("_jobs_store.lock")
      original_with_lock.call(lock_path, &block)
    end

    # Windows does not preserve POSIX 0o755, so emulate the executable-mode
    # check that lets migration remove the legacy copy.
    original_stat = File.method(:stat)
    stat_with_posix_mode = lambda do |path|
      stat = original_stat.call(path)
      AuditManager::Platform.windows? && path == jobs.script_path_for("migrate-race") ? Struct.new(:mode).new(0o755) : stat
    end

    errors = [nil, nil]
    File.stub(:binread, paused_binread) do
      File.stub(:stat, stat_with_posix_mode) do
        AuditManager::AtomicFile.stub(:with_lock, observed_with_lock) do
          migrator = Thread.new do
            jobs.migrate_legacy_inline_scripts!
          rescue StandardError => e
            errors[0] = e
          end
          Timeout.timeout(5) { at_legacy_read.pop }

          saver = Thread.new do
            jobs.save({ "id" => "migrate-race", "name" => "Migrate Race", "repo_dir" => @repo_dir,
                        "source_type" => "inline", "timeout_sec" => 30 },
                      inline_script: "#!/usr/bin/env bash\necho NEWVERSION\n")
          rescue StandardError => e
            errors[1] = e
          end

          # Wait until the contender reaches lock acquisition before opening
          # the gate, so the race is actually exercised.
          Timeout.timeout(5) { saver_at_lock.pop }
          release_migration << true
          [migrator, saver].each { |thread| Timeout.timeout(10) { thread.join } }
        end
      end
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_nil errors[1], errors[1]&.full_message.to_s
    assert_includes jobs.read_inline_script("migrate-race"), "NEWVERSION"
    refute_path_exists legacy
  end

  def test_script_store_rejects_symlink_escape_and_survives_dangling_links
    scripts = AuditManager::ScriptStore.new(@config)
    outside = File.join(@tmp_dir, "outside-secret.sh")
    File.write(outside, "secret\n")
    File.symlink(outside, File.join(@config.scripts_dir, "leak.sh"))
    File.symlink(File.join(@tmp_dir, "missing-target.sh"), File.join(@config.scripts_dir, "broken.sh"))

    assert_nil scripts.find("leak")
    assert_empty(scripts.all.select { |s| s["name"] == "leak" })
    assert_empty(scripts.all.select { |s| s["name"] == "broken" })

    assert scripts.delete("broken")
    refute File.symlink?(File.join(@config.scripts_dir, "broken.sh"))
  end

  def test_script_store_all_finds_scripts_under_glob_metacharacter_data_dir
    glob_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "data[1]"))
    glob_config.bootstrap!
    store = AuditManager::ScriptStore.new(glob_config)
    store.save("hello", "#!/usr/bin/env bash\necho hello\n")

    names = store.all.map { |script| script["name"] }
    assert_equal ["hello"], names
  end

  def test_script_store_all_lists_uppercase_extension_and_survives_vanishing_dir
    # Manually placed uppercase-extension scripts were listed by Windows
    # glob (and count as clash candidates); keep listing them.
    File.write(File.join(@config.scripts_dir, "Upper.SH"), "#!/usr/bin/env bash\necho upper\n")
    store = AuditManager::ScriptStore.new(@config)
    names = store.all.map { |script| script["name"] }
    assert_equal ["Upper"], names

    # A scripts dir removed between the exist? check and enumeration must
    # list nothing (like glob) instead of raising Errno::ENOENT.
    Dir.stub(:children, ->(*) { raise Errno::ENOENT }) do
      assert_equal [], store.all
    end

    # Non-ENOENT errors (e.g. EACCES) must propagate instead of masking an outage.
    Dir.stub(:children, ->(*) { raise Errno::EACCES, "Permission denied" }) do
      assert_raises(Errno::EACCES) { store.all }
    end

    # Invalid-encoding directory entries are skipped consistently with
    # case_insensitive_script_entry instead of raising.
    bad_entry = "bad\xFF.sh".dup.force_encoding(Encoding::UTF_8)
    Dir.stub(:children, ->(*) { [bad_entry, "Upper.SH"] }) do
      assert_equal(["Upper"], store.all.map { |script| script["name"] })
    end
  end

  def test_job_and_chain_stores_validate_cron_expr_on_save
    jobs = AuditManager::JobStore.new(@config)
    chains = AuditManager::ChainStore.new(@config)

    err = assert_raises(AuditManager::ValidationError) do
      jobs.save({
                  "id" => "bad-cron-job",
                  "name" => "Bad Cron",
                  "repo_dir" => @repo_dir,
                  "source_type" => "prompt",
                  "audit_prompt" => "hi",
                  "timeout_sec" => 30,
                  "cron_expr" => "61 2 * * *"
                }, creating: true)
    end
    assert_includes err.message, "cron_expr"

    saved_job = jobs.save({
                            "id" => "good-cron-job",
                            "name" => "Good Cron",
                            "repo_dir" => @repo_dir,
                            "source_type" => "prompt",
                            "audit_prompt" => "hi",
                            "timeout_sec" => 30,
                            "cron_expr" => ""
                          }, creating: true)
    assert_equal AuditManager::Config::DEFAULT_CRON_EXPR, saved_job["cron_expr"]

    chain_err = assert_raises(AuditManager::ValidationError) do
      chains.save({
                    "id" => "bad-cron-chain",
                    "name" => "Bad Cron Chain",
                    "steps" => ["good-cron-job"],
                    "cron_expr" => "not a cron"
                  }, creating: true)
    end
    assert_includes chain_err.message, "cron_expr"

    saved_chain = chains.save({
                                "id" => "good-cron-chain",
                                "name" => "Good Cron Chain",
                                "steps" => ["good-cron-job"],
                                "cron_expr" => ""
                              }, creating: true)
    assert_equal "", saved_chain["cron_expr"]
  end

  def test_chain_store_preloads_job_ids_once_when_validating_steps
    jobs = AuditManager::JobStore.new(@config)
    %w[step-a step-b step-c].each do |id|
      jobs.save({
                  "id" => id,
                  "name" => id,
                  "repo_dir" => @repo_dir,
                  "source_type" => "prompt",
                  "audit_prompt" => "hi",
                  "timeout_sec" => 30
                }, creating: true)
    end

    chains = AuditManager::ChainStore.new(@config)
    inner_store = chains.instance_variable_get(:@job_store)
    all_calls = 0
    find_calls = 0
    orig_all = inner_store.method(:all)
    orig_find = inner_store.method(:find)
    all_spy = lambda do
      all_calls += 1
      orig_all.call
    end
    find_spy = lambda do |id|
      find_calls += 1
      orig_find.call(id)
    end
    inner_store.stub(:all, all_spy) do
      inner_store.stub(:find, find_spy) do
        chains.save({
                      "id" => "multi-step-chain",
                      "name" => "Multi Step",
                      "steps" => %w[step-a step-b step-c]
                    }, creating: true)
      end
    end

    assert_equal 1, all_calls
    assert_equal 0, find_calls
  end

  def test_script_store_concurrent_creates_with_same_name_allow_only_one
    scripts = AuditManager::ScriptStore.new(@config)
    body = "#!/usr/bin/env bash\necho racer\n"

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    original_with_lock = AuditManager::AtomicFile.method(:with_lock)
    first_at_write = Queue.new
    second_at_lock = Queue.new
    release_first = Queue.new
    calls = 0
    calls_lock = Mutex.new
    lock_calls = 0

    # Pause the first create inside the locked critical section. A second
    # create must block on the store lock, re-check existence, and fail
    # instead of overwriting the first writer's script.
    blocking_write = lambda do |path, content, **kwargs|
      is_first = calls_lock.synchronize do
        calls += 1
        calls == 1
      end
      if is_first
        first_at_write << true
        Timeout.timeout(5) { release_first.pop }
      end
      original_write_text.call(path, content, **kwargs)
    end
    observed_with_lock = lambda do |lock_path, &block|
      is_second = calls_lock.synchronize do
        lock_calls += 1
        lock_calls == 2
      end
      second_at_lock << true if is_second
      original_with_lock.call(lock_path, &block)
    end

    results = [nil, nil]
    errors = [nil, nil]

    scripts.stub(:check_syntax, { ok: true, error: nil }) do
      AuditManager::AtomicFile.stub(:write_text, blocking_write) do
        AuditManager::AtomicFile.stub(:with_lock, observed_with_lock) do
          writer_one = Thread.new do
            results[0] = scripts.save("racer", body, creating: true)
          rescue StandardError => e
            errors[0] = e
          end

          Timeout.timeout(5) { first_at_write.pop }

          writer_two = Thread.new do
            results[1] = scripts.save("racer", body, creating: true)
          rescue StandardError => e
            errors[1] = e
          end

          # Ensure the contender has entered the contended section before
          # releasing the first writer.
          Timeout.timeout(5) { second_at_lock.pop }
          release_first << true
          [writer_one, writer_two].each { |thread| Timeout.timeout(10) { thread.join } }
        end
      end
    end

    assert_nil errors[0], errors[0]&.full_message.to_s
    assert_equal 1, results.compact.size, "exactly one concurrent create must succeed"
    assert_kind_of AuditManager::ValidationError, errors[1]
    assert_includes errors[1].message, "already exists"
    assert_includes File.read(scripts.find("racer")["path"]), "echo racer"
  end

  def test_deleting_file_job_preserves_library_script_at_legacy_path
    jobs = AuditManager::JobStore.new(@config)
    legacy = jobs.legacy_script_path_for("file-lib")
    File.write(legacy, "#!/usr/bin/env bash\necho library\n")

    jobs.save({ "id" => "file-lib", "name" => "File Lib", "repo_dir" => @repo_dir,
                "source_type" => "file", "script_path" => legacy, "timeout_sec" => 30 }, creating: true)
    assert_path_exists legacy
    assert jobs.delete("file-lib")
    assert_path_exists legacy, "deleting a file job must not remove its library script"
  end

  def test_deleting_inline_job_removes_legacy_script
    jobs = AuditManager::JobStore.new(@config)
    legacy = jobs.legacy_script_path_for("inline-legacy")
    File.write(legacy, "#!/usr/bin/env bash\necho inline\n")
    record = { "id" => "inline-legacy", "source_type" => "inline", "script_path" => legacy }

    jobs.stub(:all, [record]) do
      assert jobs.delete("inline-legacy")
    end
    refute_path_exists legacy, "deleting an inline job must remove its legacy script"
  end

  def test_failed_job_write_rolls_back_inline_script
    jobs = AuditManager::JobStore.new(@config)
    inline_path = jobs.script_path_for("rollback-job")

    AuditManager::AtomicFile.stub(:write_json, ->(*_args) { raise "disk full" }) do
      err = assert_raises(RuntimeError) do
        jobs.save({ "id" => "rollback-job", "name" => "Rollback", "repo_dir" => @repo_dir,
                    "source_type" => "inline", "timeout_sec" => 30 },
                  inline_script: "#!/usr/bin/env bash\necho rollback\n", creating: true)
      end
      assert_equal "disk full", err.message
    end
    refute_path_exists inline_path, "inline script must be rolled back when the job write fails"
  end

  def test_script_store_checks_powershell_syntax_with_valid_and_invalid_scripts
    ps_bin = AuditManager::AgentRegistry.resolve_binary("pwsh") || AuditManager::AgentRegistry.resolve_binary("powershell")
    skip "PowerShell is not installed" unless ps_bin

    scripts = AuditManager::ScriptStore.new(@config)
    valid = "$x = 1\nWrite-Output $x\n"
    invalid = "if ($x -eq 1 { Write-Output $x\n"
    assert_equal({ ok: true, error: nil }, scripts.check_syntax(valid, ext: ".ps1"))
    invalid_result = scripts.check_syntax(invalid, ext: ".ps1")
    refute invalid_result[:ok]
    refute_includes invalid_result[:error].to_s, "The file could not be read"

    # Force the .ps1 extension on every platform so save() exercises the
    # PowerShell checker regardless of the platform's default script ext.
    File.write(File.join(@config.scripts_dir, "ps-syntax.ps1"), "")
    assert_includes scripts.save("ps-syntax", valid)["content"], "Write-Output $x"
    err = assert_raises(AuditManager::ValidationError) { scripts.save("ps-syntax", invalid) }
    assert_includes err.message, "syntax check failed"
  end

  def test_script_store_serializes_concurrent_delete_and_save
    scripts = AuditManager::ScriptStore.new(@config)
    scripts.save("racy", "#!/usr/bin/env bash\necho v1\n")
    script_path = File.join(@config.scripts_dir, "racy#{@config.default_script_ext}")

    original_write_text = AuditManager::AtomicFile.method(:write_text)
    at_write = Queue.new
    release_write = Queue.new
    paused_write = lambda do |path, content, **kwargs|
      if path == script_path
        at_write << true
        release_write.pop
      end
      original_write_text.call(path, content, **kwargs)
    end

    saver = nil
    deleter = nil
    AuditManager::AtomicFile.stub(:write_text, paused_write) do
      saver = Thread.new { scripts.save("racy", "#!/usr/bin/env bash\necho v2\n") }
      Timeout.timeout(5) { at_write.pop }
      deleter_started = Queue.new
      deleter = Thread.new do
        deleter_started << true
        scripts.delete("racy")
      end
      Timeout.timeout(5) { deleter_started.pop }
      sleep 0.05
      assert_predicate deleter, :alive?, "delete must block on the store lock while save holds it"
      assert_path_exists script_path
      release_write << true
      Timeout.timeout(10) { [saver, deleter].each(&:join) }
    end

    assert_nil scripts.find("racy"), "the queued delete should remove the saved script cleanly"
    refute_path_exists script_path
  end

  def test_job_store_unreadable_inline_script_raises_and_is_not_overwritten
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "unreadable-inline", "name" => "Unreadable", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho custom-script\n", creating: true)
    script_path = jobs.script_path_for("unreadable-inline")
    original_binread = File.method(:binread)
    deny_binread = lambda do |path, *args|
      raise Errno::EACCES, "Permission denied" if File.basename(path) == File.basename(script_path)

      original_binread.call(path, *args)
    end

    err = assert_raises(AuditManager::ValidationError) do
      File.stub(:binread, deny_binread) { jobs.read_inline_script("unreadable-inline") }
    end
    assert_includes err.message, "Cannot read inline script"

    # A source-type change must fail loudly rather than silently rolling back
    # to the default template or overwriting the custom script.
    save_err = assert_raises(AuditManager::ValidationError) do
      File.stub(:binread, deny_binread) do
        jobs.save({ "id" => "unreadable-inline", "name" => "Unreadable", "repo_dir" => @repo_dir,
                    "source_type" => "prompt", "audit_prompt" => "new prompt", "timeout_sec" => 30 })
      end
    end
    assert_includes save_err.message, "Cannot read inline script"
    assert_equal "inline", jobs.find("unreadable-inline")["source_type"]
    assert_includes File.read(script_path), "custom-script"
  end

  def test_job_store_reads_inline_script_raw_bytes_for_utf8_normalization
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "raw-inline", "name" => "Raw Inline", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho ok\n", creating: true)
    # Hand-edited on disk: invalid UTF-8 bytes and CRLF must reach
    # TextNormalizer as raw bytes (no locale transcoding or text-mode CRLF
    # translation at the IO layer), then be scrubbed to valid UTF-8.
    File.binwrite(jobs.script_path_for("raw-inline"), "#!/usr/bin/env bash\r\necho \xFF\r\n".b)

    content = jobs.read_inline_script("raw-inline")
    assert_predicate content, :valid_encoding?
    assert_includes content, "echo \uFFFD"
    assert_includes content, "\r\n"
  end

  def test_job_store_delete_toggle_and_source_change_refuse_while_job_is_running
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                "source_type" => "inline", "enabled" => true, "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho original\n", creating: true)
    lock_path = File.join(@config.job_locks_dir, "running-edit.lock")

    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      [
        -> { jobs.delete("running-edit") },
        -> { jobs.toggle_enabled!("running-edit") },
        lambda do
          jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                      "source_type" => "prompt", "audit_prompt" => "changed", "timeout_sec" => 30 })
        end
      ].each do |action|
        err = assert_raises(AuditManager::ValidationError) { action.call }
        assert_includes err.message, "currently running"
      end
      post "/jobs/running-edit/toggle"
      assert_equal 409, last_response.status
      assert_includes last_response.body, "run is in progress"
      refute_includes last_response.body, "Job not found"

      post "/jobs/running-edit/delete"
      assert_equal 409, last_response.status
      assert_includes last_response.body, "run is in progress"
      refute_includes last_response.body, "Job not found"

      assert_equal true, jobs.find("running-edit")["enabled"]
      assert_includes jobs.read_inline_script("running-edit"), "original"
      lock.flock(File::LOCK_UN)
    end

    post "/jobs/missing-job/toggle"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Job not found"
    post "/jobs/missing-job/delete"
    assert_equal 404, last_response.status
    assert_includes last_response.body, "Job not found"

    assert_equal false, jobs.toggle_enabled!("running-edit")["enabled"]
    jobs.save({ "id" => "running-edit", "name" => "Running Edit", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "changed", "timeout_sec" => 30 })
    refute_path_exists jobs.script_path_for("running-edit")
    assert jobs.delete("running-edit")
  end

  def test_job_store_with_job_lock_uses_try_exclusive_lock_retry
    jobs = AuditManager::JobStore.new(@config)
    jobs.save({ "id" => "transient-lock", "name" => "Transient Lock", "repo_dir" => @repo_dir,
                "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 },
              creating: true)
    lock_path = File.join(@config.job_locks_dir, "transient-lock.lock")
    called = false
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |probe|
      assert probe.flock(File::LOCK_SH | File::LOCK_NB)
      releaser = Thread.new do
        sleep(0.002)
        probe.flock(File::LOCK_UN)
      end
      jobs.send(:with_job_lock!, "transient-lock", action: "update") { called = true }
      releaser.join
    end
    assert called, "with_job_lock! must retry past a brief shared probe lock"
  end

  def test_read_text_file_rejects_non_utf8_with_empathetic_validation_error
    cli = AuditManager::CLI.new([], config: @config)
    binary_path = File.join(@tmp_dir, "binary.txt")
    File.binwrite(binary_path, "bad\xff\xfe".b)

    error = assert_raises(AuditManager::ValidationError) do
      cli.send(:read_text_file!, binary_path, "prompt body")
    end
    assert_includes error.message, "prompt body"
    assert_includes error.message, "UTF-8"
    assert_includes error.message, "To fix"

    valid_path = File.join(@tmp_dir, "valid.txt")
    File.binwrite(valid_path, "hello\r\nworld\n".b)
    assert_equal "hello\nworld\n", cli.send(:read_text_file!, valid_path, "prompt body")
  end

  def test_resource_id_shared_validation_normalize_and_clash
    assert AuditManager::ResourceId.valid?("job-1_A")
    refute AuditManager::ResourceId.valid?("bad id")
    refute AuditManager::ResourceId.valid?("a" * 65)
    refute AuditManager::ResourceId.valid?(nil)
    refute AuditManager::ResourceId.valid?(:"job-1")
    assert_equal "job-1", AuditManager::ResourceId.normalize(" job-1 ")
    assert_equal "123", AuditManager::ResourceId.normalize(123)
    records = [{ "id" => "Audit" }, { "id" => "other" }]
    assert_equal "Audit", AuditManager::ResourceId.clash_for(records, "audit")["id"]
    assert_nil AuditManager::ResourceId.clash_for(records, "missing")
    mixed_records = [{}, "Audit", 42, { "id" => "Audit" }]
    assert_equal({ "id" => "Audit" }, AuditManager::ResourceId.clash_for(mixed_records, "audit"))
    assert_nil AuditManager::ResourceId.clash_for([nil, "Audit", 42, {}], "audit")
    err = assert_raises(AuditManager::ValidationError) { AuditManager::ResourceId.validate!("bad id", label: "job ID") }
    assert_includes err.message, "Cannot use job ID 'bad id'"
  end

  def test_atomic_file_read_utf8_json_bounds_and_rejects_invalid
    good = File.join(@tmp_dir, "good.json")
    File.write(good, JSON.generate({ "a" => 1 }))
    assert_equal({ "a" => 1 }, AuditManager::AtomicFile.read_utf8_json(good))

    invalid = File.join(@tmp_dir, "invalid.json")
    File.binwrite(invalid, "{\"a\":\"\xFF\"}".b)
    assert_nil AuditManager::AtomicFile.read_utf8_json(invalid)

    oversized = File.join(@tmp_dir, "oversized.json")
    File.write(oversized, JSON.generate({ "pad" => "x" * 64 }))
    assert_nil AuditManager::AtomicFile.read_utf8_json(oversized, max_bytes: 16)

    assert_nil AuditManager::AtomicFile.read_utf8_json(File.join(@tmp_dir, "missing.json"))

    empty = File.join(@tmp_dir, "empty.json")
    File.write(empty, "")
    assert_nil AuditManager::AtomicFile.read_utf8_json(empty)
  end

  def test_id_validators_reject_invalid_utf8_with_validation_error
    bad = "bad\xFFid".dup.force_encoding(Encoding::UTF_8)
    jobs = AuditManager::JobStore.new(@config)
    prompts = AuditManager::PromptStore.new(@config)
    scripts = AuditManager::ScriptStore.new(@config)
    chains = AuditManager::ChainStore.new(@config)
    runner = AuditManager::Runner.new(config: @config)
    chain_runner = AuditManager::ChainRunner.new(config: @config)
    scheduler = AuditManager::Scheduler.new(@config)
    inspector = AuditManager::SystemInspector.new(config: @config)
    reports = AuditManager::ReportStore.new(@config)
    worktrees = AuditManager::WorktreeManager.new(config: @config)

    assert_raises(AuditManager::ValidationError) { jobs.script_path_for(bad) }
    assert_raises(AuditManager::ValidationError) { jobs.delete(bad) }
    assert_raises(AuditManager::ValidationError) { jobs.save({ "id" => bad, "name" => "Bad" }) }
    assert_raises(AuditManager::ValidationError) { prompts.delete(bad) }
    assert_raises(AuditManager::ValidationError) { prompts.save({ "id" => bad, "title" => "Bad", "content" => "x" }) }
    assert_raises(AuditManager::ValidationError) { scripts.find(bad) }
    assert_raises(AuditManager::ValidationError) { scripts.save(bad, "echo hi\n") }
    assert_raises(AuditManager::ValidationError) { scripts.delete(bad) }
    assert_raises(AuditManager::ValidationError) { chains.delete(bad) }
    assert_raises(AuditManager::ValidationError) { chains.chain_dir(bad) }
    assert_raises(AuditManager::ValidationError) { chains.save({ "id" => bad, "name" => "Bad" }) }
    assert_raises(AuditManager::ValidationError) { runner.send(:validate_job_id!, bad) }
    assert_raises(AuditManager::ValidationError) { chain_runner.send(:validate_chain_id!, bad) }
    assert_raises(AuditManager::ValidationError) do
      worktrees.with_isolated_worktree(repo_dir: @repo_dir, job_id: bad, timestamp_tag: "20261223-120000")
    end

    refute scheduler.send(:valid_scheduled_id?, { "id" => bad }, :job, :linux)
    assert_nil scheduler.send(:launchd_plist_path, { "id" => bad }, :job)
    refute inspector.job_running?(bad)
    assert_nil reports.latest_report_path({ "id" => bad })
    assert_nil reports.send(:infer_job_id_from_filename, "audit-#{bad}-20261223-120000.md")
  end

  def test_case_insensitive_id_collisions_are_rejected
    jobs = AuditManager::JobStore.new(@config)
    job_attrs = { "id" => "Audit", "name" => "Audit", "repo_dir" => @repo_dir,
                  "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 }
    jobs.save(job_attrs, creating: true)
    err = assert_raises(AuditManager::ValidationError) { jobs.save(job_attrs.merge("id" => "audit"), creating: true) }
    assert_includes err.message, "conflicts"
    assert_raises(AuditManager::ValidationError) { jobs.save(job_attrs.merge("id" => "audit")) }
    assert_equal 1, jobs.all.size

    prompts = AuditManager::PromptStore.new(@config)
    prompts.save({ "id" => "PromptOne", "title" => "One", "content" => "one" }, creating: true)
    err = assert_raises(AuditManager::ValidationError) do
      prompts.save({ "id" => "promptone", "title" => "Another", "content" => "two" })
    end
    assert_includes err.message, "conflicts"
    assert_equal 1, prompts.all.size

    scripts = AuditManager::ScriptStore.new(@config)
    scripts.stub(:check_syntax, { ok: true, error: nil }) do
      scripts.save("MyScript", "echo hi\n", creating: true)
      err = assert_raises(AuditManager::ValidationError) { scripts.save("myscript", "echo hi\n", creating: true) }
      assert_match(/conflicts|already exists/, err.message)
      assert_raises(AuditManager::ValidationError) { scripts.save("myscript", "echo hi\n") }
    end
    assert_equal(["MyScript"], scripts.all.map { |s| s["name"] })

    create_sample_job("sample-local-audit")
    chains = AuditManager::ChainStore.new(@config)
    chains.save({ "id" => "ChainOne", "name" => "One", "steps" => ["sample-local-audit"] }, creating: true)
    err = assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "chainone", "name" => "Two", "steps" => ["sample-local-audit"] }, creating: true)
    end
    assert_includes err.message, "conflicts"
    assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "chainone", "name" => "Two", "steps" => ["sample-local-audit"] })
    end
    assert_equal(["ChainOne"], chains.all.map { |c| c["id"] })
  end

  def test_script_store_supports_injected_command_runner
    calls = []
    ok_status = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)

    ok_runner = lambda do |*cmd|
      calls << cmd
      ["", "", ok_status]
    end
    store = AuditManager::ScriptStore.new(@config, command_runner: ok_runner)
    res = store.check_syntax("echo hi\n", ext: ".sh")
    assert_equal({ ok: true, error: nil }, res)
    assert_equal 1, calls.size
    assert_equal "-n", calls.first[1]

    fail_runner = ->(*_cmd) { ["", "syntax error near unexpected token", fail_status] }
    failing_store = AuditManager::ScriptStore.new(@config, command_runner: fail_runner)
    bad = failing_store.check_syntax("if true; then\n", ext: ".sh")
    assert_equal false, bad[:ok]
    assert_includes bad[:error], "syntax error"
  end

  def test_resource_id_boundaries_normalize_edge_cases_and_message_wording
    assert AuditManager::ResourceId.valid?("a" * 64), "exactly 64 characters must be valid"
    assert AuditManager::ResourceId.valid?("a"), "a single character must be valid"
    refute AuditManager::ResourceId.valid?("a" * 65)
    refute AuditManager::ResourceId.valid?("-leading-dash")
    refute AuditManager::ResourceId.valid?("_leading_underscore")
    refute AuditManager::ResourceId.valid?("")
    refute AuditManager::ResourceId.valid?(123)

    assert_equal "", AuditManager::ResourceId.normalize(nil)
    assert_equal "jobx", AuditManager::ResourceId.normalize(:jobx)
    invalid = "bad\xFFid".dup.force_encoding(Encoding::UTF_8)
    normalized = AuditManager::ResourceId.normalize(invalid)
    assert_equal invalid.bytes, normalized.bytes, "invalid-UTF-8 input falls back to to_s for the validation error"
    refute AuditManager::ResourceId.valid?(normalized)

    ["a" * 65, "-bad", ""].each do |bad_id|
      err = assert_raises(AuditManager::ValidationError) { AuditManager::ResourceId.validate!(bad_id, label: "chain ID") }
      assert_includes err.message, "Cannot use chain ID"
      assert_includes err.message, "1-64 characters"
      assert_includes err.message, "starting with a letter or digit"
    end

    # The legacy store constants stay pinned to the single source of truth.
    assert_same AuditManager::ResourceId::PATTERN, AuditManager::JobStore::JOB_ID_REGEX
    assert_same AuditManager::ResourceId::PATTERN, AuditManager::ChainStore::CHAIN_ID_REGEX
    assert_same AuditManager::ResourceId::PATTERN, AuditManager::PromptStore::PROMPT_ID_REGEX
    assert_same AuditManager::ResourceId::PATTERN, AuditManager::ScriptStore::SCRIPT_NAME_REGEX
  end

  def test_atomic_file_load_records_refuses_oversized_store_file
    oversized = File.join(@tmp_dir, "oversized.json")
    File.binwrite(oversized, "x" * (AuditManager::AtomicFile::MAX_JSON_BYTES + 1))
    err = assert_raises(AuditManager::ValidationError) do
      AuditManager::AtomicFile.load_records(oversized, "jobs.json")
    end
    assert_includes err.message, "exceeds #{AuditManager::AtomicFile::MAX_JSON_BYTES} bytes"
    assert_includes err.message, "will not overwrite"

    normal = File.join(@tmp_dir, "normal.json")
    File.write(normal, JSON.generate([{ "id" => "a" }]))
    assert_equal [{ "id" => "a" }], AuditManager::AtomicFile.load_records(normal, "jobs.json")
  end

  def test_chain_store_read_run_rejects_symlinked_manifests_and_run_dirs
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "symlink-manifest-chain", "name" => "Symlink Manifest",
                       "steps" => ["sample-local-audit"] }, creating: true)

    runs_dir = chain_store.runs_dir("symlink-manifest-chain")
    run_dir = File.join(runs_dir, "run-1")
    FileUtils.mkdir_p(run_dir)
    outside = File.join(@tmp_dir, "outside-manifest.json")
    File.write(outside, JSON.generate({ "chain_run_id" => "run-1", "status" => "ok", "started_at" => "t1" }))
    File.write(File.join(chain_store.chain_dir("symlink-manifest-chain"), "latest.json"),
               JSON.generate({ "chain_run_id" => "run-1" }))
    begin
      File.symlink(outside, File.join(run_dir, "manifest.json"))
    rescue NotImplementedError, Errno::EPERM, Errno::EACCES
      skip "symlinks are not permitted on this platform"
    end

    assert_nil chain_store.read_run("symlink-manifest-chain", "run-1"), "escaping manifest symlink must not be followed"
    assert_nil chain_store.latest_run("symlink-manifest-chain")
    assert_empty chain_store.list_runs("symlink-manifest-chain")

    FileUtils.rm_f(File.join(run_dir, "manifest.json"))
    real_manifest = File.join(run_dir, "manifest.json")
    File.write(real_manifest, JSON.generate({ "chain_run_id" => "run-1", "status" => "ok", "started_at" => "t1" }))
    assert_equal "ok", chain_store.read_run("symlink-manifest-chain", "run-1")["status"]

    # Even a contained symlink on manifest.json or on the run dir is rejected,
    # matching build_incomplete_run's symlink guard.
    contained_link_dir = File.join(runs_dir, "run-2")
    FileUtils.mkdir_p(contained_link_dir)
    File.symlink(real_manifest, File.join(contained_link_dir, "manifest.json"))
    assert_nil chain_store.read_run("symlink-manifest-chain", "run-2")

    File.symlink(run_dir, File.join(runs_dir, "run-3"))
    assert_nil chain_store.read_run("symlink-manifest-chain", "run-3")
  end

  def test_chain_store_latest_run_rejects_symlinked_latest_json
    create_sample_job("sample-local-audit")
    chain_store = AuditManager::ChainStore.new(@config)
    chain_store.save({ "id" => "symlink-latest-chain", "name" => "Symlink Latest",
                       "steps" => ["sample-local-audit"] }, creating: true)

    chain_dir = chain_store.chain_dir("symlink-latest-chain")
    latest_file = File.join(chain_dir, "latest.json")
    run_dir = File.join(chain_store.runs_dir("symlink-latest-chain"), "run-1")
    FileUtils.mkdir_p(run_dir)
    File.write(File.join(run_dir, "manifest.json"),
               JSON.generate({ "chain_run_id" => "run-1", "status" => "ok", "started_at" => "t1" }))
    File.write(latest_file, JSON.generate({ "chain_run_id" => "run-1" }))
    assert_equal "ok", chain_store.latest_run("symlink-latest-chain")["status"]

    outside = File.join(@tmp_dir, "outside-latest.json")
    File.write(outside, JSON.generate({ "chain_run_id" => "run-1" }))
    begin
      FileUtils.rm_f(latest_file)
      File.symlink(outside, latest_file)
    rescue NotImplementedError, Errno::EPERM, Errno::EACCES
      skip "symlinks are not permitted on this platform"
    end
    assert_nil chain_store.latest_run("symlink-latest-chain"), "escaping latest.json symlink must not be followed"

    # Even a contained symlink to a valid pointer inside chain_dir is rejected.
    contained_target = File.join(chain_dir, "real-latest.json")
    FileUtils.cp(outside, contained_target)
    FileUtils.rm_f(latest_file)
    File.symlink(contained_target, latest_file)
    assert_nil chain_store.latest_run("symlink-latest-chain")
  end

  def test_script_store_find_and_save_normalize_invalid_utf8_content
    scripts = AuditManager::ScriptStore.new(@config)
    bad_bytes = "#!/usr/bin/env bash\necho \xFF\n".b

    File.binwrite(File.join(@config.scripts_dir, "binary.sh"), bad_bytes)
    found = scripts.find("binary")
    assert_predicate found["content"], :valid_encoding?, "find must return valid UTF-8"
    assert_includes found["content"], "\uFFFD"
    assert_includes found["content"], "echo"

    saved = scripts.save("scrubbed", bad_bytes)
    assert_predicate saved["content"], :valid_encoding?
    assert_includes saved["content"], "\uFFFD"
    assert_equal saved["content"], File.read(saved["path"])

    tagged = bad_bytes.dup.force_encoding(Encoding::UTF_8)
    refute_predicate tagged, :valid_encoding?
    assert_equal saved["content"], scripts.save("scrubbed", tagged)["content"]
    assert_equal true, scripts.check_syntax(tagged, ext: ".sh")[:ok]
  end

  def test_store_validation_raises_validation_error_on_invalid_utf8_fields
    bad = "bogus\xFF".dup.force_encoding(Encoding::UTF_8)
    jobs = AuditManager::JobStore.new(@config)
    prompts = AuditManager::PromptStore.new(@config)
    scripts = AuditManager::ScriptStore.new(@config)
    chains = AuditManager::ChainStore.new(@config)
    create_sample_job("sample-local-audit")

    base = { "id" => "utf8-job", "name" => "UTF-8 Job", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 }

    [
      base.merge("id" => bad),
      base.merge("source_type" => bad),
      base.merge("agent_type" => bad),
      base.merge("workspace_mode" => bad),
      base.merge("cron_expr" => bad)
    ].each do |attrs|
      assert_raises(AuditManager::ValidationError) { jobs.save(attrs, creating: true) }
    end

    assert_raises(AuditManager::ValidationError) { prompts.save({ "id" => bad, "title" => "T", "content" => "c" }) }
    assert_raises(AuditManager::ValidationError) { scripts.save(bad, "echo hi\n") }
    assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "utf8-chain", "name" => "UTF-8 Chain", "steps" => [bad] })
    end
    assert_raises(AuditManager::ValidationError) do
      chains.save({ "id" => "utf8-chain", "name" => "UTF-8 Chain", "steps" => ["sample-local-audit"],
                    "handoff_mode" => bad })
    end
  end

  def test_store_validation_normalizes_invalid_utf8_text_fields
    dirty = "a\xFFb".dup.force_encoding(Encoding::UTF_8)
    jobs = AuditManager::JobStore.new(@config)
    prompts = AuditManager::PromptStore.new(@config)
    chains = AuditManager::ChainStore.new(@config)
    create_sample_job("sample-local-audit")

    job = jobs.save({ "id" => "utf8-text-job", "name" => dirty, "repo_dir" => @repo_dir,
                      "source_type" => "prompt", "audit_prompt" => dirty,
                      "agent_model" => dirty, "agent_args" => dirty, "base_ref" => dirty,
                      "context_report_path" => "a\xFF.md".dup.force_encoding(Encoding::UTF_8),
                      "timeout_sec" => 30 }, creating: true)
    assert(job.values.all? { |v| !v.is_a?(String) || v.valid_encoding? })
    assert_includes job["name"], "\uFFFD"

    prompt = prompts.save({ "id" => "utf8-text-prompt", "title" => dirty,
                            "description" => dirty, "content" => "#{dirty}\r\nbody" })
    assert(prompt.values.all? { |v| !v.is_a?(String) || v.valid_encoding? })
    assert_includes prompt["content"], "\uFFFD"

    chain = chains.save({ "id" => "utf8-text-chain", "name" => dirty, "description" => dirty,
                          "steps" => ["sample-local-audit"] }, creating: true)
    assert(chain.values.all? { |v| !v.is_a?(String) || v.valid_encoding? })
    assert_includes chain["name"], "\uFFFD"

    jobs.save({ "id" => "utf8-inline-job", "name" => "UTF-8 Inline", "repo_dir" => @repo_dir,
                "source_type" => "inline", "timeout_sec" => 30 },
              inline_script: "#!/usr/bin/env bash\necho \xFF\n".b, creating: true)
    assert_includes jobs.read_inline_script("utf8-inline-job"), "\uFFFD"
  end

  def test_job_store_sanitizes_user_input_in_validation_error_messages
    jobs = AuditManager::JobStore.new(@config)
    tricky = "bad\n\e[31mFAKE\e[0m"
    base = { "id" => "sanitized-job", "name" => "Sanitized", "repo_dir" => @repo_dir,
             "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 }

    [
      ["source_type", base.merge("source_type" => tricky)],
      ["agent_type", base.merge("agent_type" => tricky)],
      ["workspace_mode", base.merge("workspace_mode" => tricky)]
    ].each do |field, attrs|
      error = assert_raises(AuditManager::ValidationError) { jobs.save(attrs, creating: true) }
      assert_includes error.message, field
      assert_includes error.message, "FAKE"
      refute_includes error.message, "\n", "#{field} error must stay on one line"
      refute_includes error.message, "\e[", "#{field} error must strip escape sequences"
    end

    report_file = File.join(@tmp_dir, "bad\n\e[31mreport\e[0m")
    File.write(report_file, "not a directory")
    error = assert_raises(AuditManager::ValidationError) { jobs.save(base.merge("report_dir" => report_file), creating: true) }
    assert_includes error.message, "report_dir"
    refute_includes error.message, "\n"
    refute_includes error.message, "\e["
  end

  def test_chain_store_prompt_blocks_and_max_duration_sec
    AuditManager::JobStore.new(@config).save(
      { "id" => "budget-job", "name" => "Budget Job", "repo_dir" => @repo_dir,
        "source_type" => "prompt", "audit_prompt" => "check", "timeout_sec" => 30 },
      creating: true
    )
    chains = AuditManager::ChainStore.new(@config)
    base = { "id" => "prompt-budget-chain", "name" => "Prompt Budget Chain", "steps" => ["budget-job"] }

    saved = chains.save(base.merge("prompt_preamble" => "PRE {{chain_id}}", "prompt_suffix" => "SUF", "max_duration_sec" => "600"), creating: true)
    assert_equal "PRE {{chain_id}}", saved["prompt_preamble"]
    assert_equal "SUF", saved["prompt_suffix"]
    assert_equal 600, saved["max_duration_sec"]
    loaded = chains.find("prompt-budget-chain")
    assert_equal "PRE {{chain_id}}", loaded["prompt_preamble"]
    assert_equal "SUF", loaded["prompt_suffix"]
    assert_equal 600, loaded["max_duration_sec"]

    defaults = chains.save(base.merge("id" => "prompt-defaults-chain"), creating: true)
    assert_equal "", defaults["prompt_preamble"]
    assert_equal "", defaults["prompt_suffix"]
    assert_equal 0, defaults["max_duration_sec"]

    too_long = "x" * (AuditManager::ChainStore::MAX_PROMPT_BLOCK_BYTES + 1)
    assert_raises(AuditManager::ValidationError) { chains.validate(base.merge("prompt_preamble" => too_long)) }
    assert_raises(AuditManager::ValidationError) { chains.validate(base.merge("prompt_suffix" => too_long)) }
    assert_raises(AuditManager::ValidationError) { chains.validate(base.merge("prompt_preamble" => 123)) }

    ["-1", "1.5", "abc", "1e3", 1.5, -5, AuditManager::Config::MAX_CHAIN_DURATION_SEC + 1].each do |bad|
      assert_raises(AuditManager::ValidationError, "expected #{bad.inspect} to be rejected") do
        chains.validate(base.merge("max_duration_sec" => bad))
      end
    end
    error = assert_raises(AuditManager::ValidationError) { chains.validate(base.merge("max_duration_sec" => "bad\n\e[31mX\e[0m")) }
    refute_includes error.message, "\n"
    refute_includes error.message, "\e["

    # Hand-edited chains.json with malformed fields hydrates safely.
    AuditManager::AtomicFile.write_json(@config.chains_file, [
                                          base.merge("id" => "legacy-budget", "max_duration_sec" => "oops",
                                                     "prompt_preamble" => nil, "prompt_suffix" => 42)
                                        ])
    legacy = chains.find("legacy-budget")
    assert_equal 0, legacy["max_duration_sec"]
    assert_equal "", legacy["prompt_preamble"]
    assert_equal "", legacy["prompt_suffix"]

    AuditManager::AtomicFile.write_json(@config.chains_file, [
                                          base.merge("id" => "oversized-prompt", "prompt_preamble" => too_long, "prompt_suffix" => too_long)
                                        ])
    oversized = chains.find("oversized-prompt")
    assert_equal "", oversized["prompt_preamble"]
    assert_equal "", oversized["prompt_suffix"]
  end

  def test_repo_profile_store_persists_profiles_and_token_values
    store = AuditManager::RepoProfileStore.new(@config)
    assert_equal({}, store.all)
    assert_nil store.find(@repo_dir)
    assert_equal "", store.token_values(@repo_dir)["repo.gates"]

    profile = store.save({
                           "repo_dir" => @repo_dir,
                           "base_ref" => "origin/main",
                           "default_branch" => "main",
                           "gh_slug" => "acme/widgets",
                           "gates" => ["bundle exec rubocop", "bundle exec rake test"],
                           "invariants" => ["no secrets"],
                           "test_isolation" => "use isolated worktrees"
                         })
    assert_equal AuditManager::WorktreeManager.canonical_path(@repo_dir), profile["repo_dir"]
    assert_equal profile, store.find("#{@repo_dir}/.")

    tokens = store.token_values(@repo_dir)
    assert_equal "origin/main", tokens["repo.base_ref"]
    assert_equal "main", tokens["repo.default_branch"]
    assert_equal "acme/widgets", tokens["repo.gh_slug"]
    assert_equal "- bundle exec rubocop\n- bundle exec rake test", tokens["repo.gates"]
    assert_equal "- no secrets", tokens["repo.invariants"]
    assert_equal "use isolated worktrees", tokens["repo.test_isolation"]
    assert_equal 6, tokens.size
    assert File.file?(@config.repos_file)
    assert File.file?(File.join(@config.locks_dir, "repos.json.lock"))

    assert store.delete(@repo_dir)
    refute store.delete(@repo_dir)
    assert_nil store.find(@repo_dir)
    assert_equal "", store.token_values(@repo_dir)["repo.gates"]

    assert_raises(AuditManager::ValidationError) { store.save({ "repo_dir" => @repo_dir, "gh_slug" => "not-a-slug" }) }
    assert_raises(AuditManager::ValidationError) { store.save({ "repo_dir" => @repo_dir, "gates" => ["x"] * (AuditManager::RepoProfileStore::MAX_ARRAY_ITEMS + 1) }) }
    assert_raises(AuditManager::ValidationError) { store.save({ "repo_dir" => @repo_dir, "base_ref" => "x" * (AuditManager::RepoProfileStore::MAX_FIELD_BYTES + 1) }) }
    assert_raises(AuditManager::ValidationError) { store.save({ "name" => "missing repo_dir" }) }

    # Corrupt or oversized repos.json fails closed instead of being wiped.
    File.write(@config.repos_file, "{not json")
    error = assert_raises(AuditManager::ValidationError) { store.all }
    assert_includes error.message, "repos.json"
    assert_equal "{not json", File.read(@config.repos_file)
  end

  def test_atomic_file_with_locked_open_retries_after_inode_replacement
    skip "unlinking an open file is not supported on Windows" if AuditManager::Platform.windows?

    path = File.join(@tmp_dir, "inode-swap.lock")
    original_open = AuditManager::AtomicFile.method(:open_lock_file)
    calls = 0
    swap_open = lambda do |target, **kwargs|
      calls += 1
      file = original_open.call(target, **kwargs)
      if calls == 1
        File.unlink(target)
        File.write(target, "replacement\n")
      end
      file
    end
    outcome = nil
    claimed = AuditManager::AtomicFile.stub(:open_lock_file, swap_open) do
      AuditManager::AtomicFile.with_locked_open(path) { |_file| outcome = :claimed }
    end
    assert_equal 2, calls, "a replaced inode must be re-opened before yielding"
    assert_equal true, claimed
    assert_equal :claimed, outcome
  end

  def test_open_lock_file_readonly_never_creates_missing_file_on_windows
    path = File.join(@tmp_dir, "vanished.lock")
    AuditManager::Platform.stub(:windows?, true) do
      assert_raises(Errno::ENOENT) { AuditManager::AtomicFile.open_lock_file(path, readonly: true) }
      refute_path_exists path
      claimed = AuditManager::AtomicFile.with_locked_open(path, readonly: true) { flunk "missing lock must not be claimed" }
      assert_equal false, claimed
      refute_path_exists path
    end
  end
end
