# frozen_string_literal: true

require_relative "test_helper"

class WorktreeTest < AuditManagerTestCase
  def test_worktree_write_isolation_local_commit_and_cleanup
    # Codex sandbox flag switches based on workspace_mode
    ro_cmd = AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi", workspace_mode: "read_only")
    ww_cmd = AuditManager::AgentRegistry.build_command(agent_type: "codex", agent_bin: "codex", prompt: "hi", workspace_mode: "worktree_write")
    assert_equal %w[codex exec -s read-only -- hi], ro_cmd
    assert_equal %w[codex exec -s workspace-write -- hi], ww_cmd

    job_store = AuditManager::JobStore.new(@config)
    runner = AuditManager::Runner.new(config: @config)

    # 1) Job that writes a file inside isolated worktree
    writer_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      echo "# Fix Applied"
      echo "WORKTREE_MODE=${AUDIT_WORKSPACE_MODE}"
      echo "fixed line" > fixed_by_agent.txt
    SH
    job_store.save(
      {
        "id" => "wt-fix-job",
        "name" => "Worktree Fix Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: writer_script,
      creating: true
    )

    rec = runner.run_job("wt-fix-job")
    assert_equal "ok", rec["status"]
    assert_equal "worktree_write", rec["workspace_mode"]
    assert rec["worktree_branch"].to_s.start_with?("klim/wt-fix-job/")
    assert_equal 1, rec["changed_files_count"]

    # Main repo working tree must remain 100% untouched!
    refute_path_exists File.join(@repo_dir, "fixed_by_agent.txt")
    main_status, = Open3.capture3("git", "status", "--porcelain", chdir: @repo_dir)
    assert_equal "", main_status.strip

    # Isolated branch must exist and contain the committed file
    branch_files, _, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", rec["worktree_branch"], chdir: @repo_dir)
    assert_predicate st, :success?
    assert_includes branch_files, "fixed_by_agent.txt"

    # Temporary worktree directory must be cleaned up
    assert_equal [], Dir.children(@config.worktrees_dir)

    # Report must contain Worktree Summary + diff stat
    report_body = File.read(rec["report_file"])
    assert_includes report_body, "## Worktree Summary"
    assert_includes report_body, rec["worktree_branch"]
    assert_includes report_body, "fixed_by_agent.txt"

    # 2) No-change run cleans up both worktree AND empty branch
    noop_script = "#!/usr/bin/env bash\necho '# No changes needed'\n"
    job_store.save(
      {
        "id" => "wt-noop-job",
        "name" => "Worktree Noop Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: noop_script,
      creating: true
    )

    noop_rec = runner.run_job("wt-noop-job")
    assert_equal "ok", noop_rec["status"]
    assert_nil noop_rec["worktree_branch"]
    branches_out, = Open3.capture3("git", "branch", "--list", "klim/wt-noop-job/*", chdir: @repo_dir)
    assert_equal "", branches_out.strip

    # 3) Chain: Step 1 (worktree_write) -> Step 2 (worktree_write) continues from Step 1's branch
    step2_wt_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      test -f fixed_by_agent.txt
      test -n "${KLIM_PREV_WORKTREE_BRANCH}"
      echo "step 2 addition" > step2_followup.txt
      echo "# Step 2 Built On Step 1 (${KLIM_PREV_WORKTREE_BRANCH})"
    SH
    job_store.save(
      {
        "id" => "wt-step2-job",
        "name" => "Worktree Step 2",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: step2_wt_script,
      creating: true
    )
    AuditManager::ChainStore.new(@config).save(
      {
        "id" => "wt-chain",
        "name" => "Worktree Chain",
        "steps" => %w[wt-fix-job wt-step2-job],
        "enabled" => false
      },
      creating: true
    )
    wt_manifest = AuditManager::ChainRunner.new(config: @config).run_chain("wt-chain")
    assert_equal "ok", wt_manifest["status"]
    step1_branch = wt_manifest["steps"][0]["worktree_branch"]
    step2_branch = wt_manifest["steps"][1]["worktree_branch"]
    refute_nil step1_branch
    refute_nil step2_branch
    step2_files, _, st2 = Open3.capture3("git", "ls-tree", "-r", "--name-only", step2_branch, chdir: @repo_dir)
    assert_predicate st2, :success?
    assert_includes step2_files, "fixed_by_agent.txt"
    assert_includes step2_files, "step2_followup.txt"
    refute_path_exists File.join(@repo_dir, "step2_followup.txt")

    # 4) ResourceDrafter auto-detects worktree_write for fix/implement intent
    ENV["AUDIT_DRY_RUN"] = "1"
    drafter = AuditManager::ResourceDrafter.new(config: @config)
    draft = drafter.draft_job(intent: "Kod review yap ve bulguları düzelt", agent_type: "agy")
    assert_equal "worktree_write", draft.dig("draft", "workspace_mode")
  end

  def test_worktree_job_base_ref_cuts_branch_from_configured_ref
    git_env = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(@repo_dir, ".empty-gitconfig"),
      "GIT_AUTHOR_NAME" => "Test User",
      "GIT_AUTHOR_EMAIL" => "test@example.local",
      "GIT_COMMITTER_NAME" => "Test User",
      "GIT_COMMITTER_EMAIL" => "test@example.local"
    }
    git = lambda do |*args|
      out, err, status = Open3.capture3(git_env, "git", *args, chdir: @repo_dir)
      raise "fixture git failed: #{err.strip}" unless status.success?

      out
    end
    # HEAD (second commit) gains head_only.txt; base_ref points at the first
    # commit, so the run must NOT see it. A remote-tracking ref is faked with
    # update-ref to prove `origin/main` style values resolve verbatim.
    first_commit = git.call("rev-parse", "HEAD").strip
    File.write(File.join(@repo_dir, "head_only.txt"), "head only\n")
    git.call("add", "head_only.txt")
    git.call("commit", "-m", "head only")
    git.call("update-ref", "refs/remotes/origin/main", first_commit)

    job_store = AuditManager::JobStore.new(@config)
    writer_script = <<~SH
      #!/usr/bin/env bash
      set -euo pipefail
      test ! -f head_only.txt
      test "${AUDIT_BASE_REF}" = "origin/main"
      echo "BASE=${AUDIT_BASE_REF}" > base_seen.txt
    SH
    job_store.save(
      {
        "id" => "base-ref-wt-job",
        "name" => "Base Ref Worktree Job",
        "repo_dir" => @repo_dir,
        "workspace_mode" => "worktree_write",
        "source_type" => "inline",
        "base_ref" => "origin/main",
        "timeout_sec" => 30,
        "enabled" => false
      },
      inline_script: writer_script,
      creating: true
    )

    rec = AuditManager::Runner.new(config: @config).run_job("base-ref-wt-job")
    assert_equal "ok", rec["status"]
    assert_equal "origin/main", rec["worktree_base_ref"]
    assert_equal "job", rec["worktree_base_source"]

    branch_files, _, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", rec["worktree_branch"], chdir: @repo_dir)
    assert_predicate st, :success?
    assert_includes branch_files, "base_seen.txt"
    refute_includes branch_files, "head_only.txt"

    report_body = File.read(rec["report_file"])
    assert_includes report_body, "**Base Ref:** `origin/main` (source: job)"
  end

  def test_security_confinement_for_worktree_chain_and_agent_drafter
    wm = AuditManager::WorktreeManager.new(@config)

    # 1) WorktreeManager rejects a subdirectory of a Git repo (prevents parent-repo escape)
    sub_dir = File.join(@repo_dir, "nested-sub")
    FileUtils.mkdir_p(sub_dir)
    err = assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: sub_dir, job_id: "safe-job", timestamp_tag: "20261214-200000") { |_wt| nil }
    end
    assert_includes err.message, "not the Git repository root"

    # 2) WorktreeManager rejects traversal job_id and invalid timestamp_tag
    assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "../escape", timestamp_tag: "20261214-200000") { |_wt| nil }
    end
    assert_raises(AuditManager::ValidationError) do
      wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "safe-job", timestamp_tag: "../bad") { |_wt| nil }
    end

    # 3) ChainRunner rejects tampered chains.json with traversal job_id before mkdir_p
    tampered = [{ "id" => "bad-chain", "name" => "Bad", "enabled" => true, "steps" => ["../../escape"], "handoff_mode" => "best_effort", "stop_on_error" => true }]
    File.write(@config.chains_file, JSON.pretty_generate(tampered))
    assert_raises(AuditManager::ValidationError) do
      AuditManager::ChainRunner.new(config: @config).run_chain("bad-chain")
    end
    refute Dir.exist?(File.join(@config.chains_dir, "escape"))

    # 4) AgentDrafter blocks directory-override CLI flags
    drafter = AuditManager::AgentDrafter.new(config: @config)
    %w[--dir=/etc -C\ /tmp --cwd=/root --add-dir\ /etc].each do |bad_args|
      assert_raises(AuditManager::ValidationError) do
        drafter.request_json(prompt: "hi", agent_type: "agy", agent_args: bad_args)
      end
    end
  end

  def test_worktree_autonomous_validation_agent_flags_and_prompt_guardrails
    store = AuditManager::JobStore.new(@config)
    saved = store.save({
                         "id" => "auto-pr-job",
                         "name" => "Auto PR Job",
                         "enabled" => true,
                         "repo_dir" => @repo_dir,
                         "source_type" => "prompt",
                         "workspace_mode" => "worktree_autonomous",
                         "agent_type" => "claude",
                         "audit_prompt" => "Resolve issue and open PR",
                         "timeout_sec" => 120,
                         "cron_expr" => "0 2 * * *"
                       })
    assert_equal "worktree_autonomous", saved["workspace_mode"]

    err = assert_raises(AuditManager::ValidationError) do
      store.save(saved.merge("id" => "bad-mode-job", "workspace_mode" => "yolo_push"))
    end
    assert_includes err.message, "worktree_autonomous"

    claude_cmd = AuditManager::AgentRegistry.build_command(
      agent_type: "claude",
      agent_bin: "claude",
      prompt: "test",
      workspace_mode: "worktree_autonomous"
    )
    assert_includes claude_cmd, "--permission-mode"
    assert_includes claude_cmd, "acceptEdits"

    codex_cmd = AuditManager::AgentRegistry.build_command(
      agent_type: "codex",
      agent_bin: "codex",
      prompt: "test",
      workspace_mode: "worktree_autonomous",
      workdir: @repo_dir
    )
    assert_includes codex_cmd, "workspace-write"

    runner = AuditManager::Runner.new(config: @config)
    prompt = runner.send(
      :build_contextual_prompt,
      "Resolve #12 and open PR",
      @repo_dir,
      { "commit" => { "hash" => "abc1234", "message" => "init" }, "dirty_tree" => false },
      worktree: { path: @repo_dir, branch: "klim/auto-pr/20261215-a1b2", base_commit: "abc1234", reused_branch: true },
      workspace_mode: "worktree_autonomous"
    )
    assert_includes prompt, "workspace_mode: worktree_autonomous"
    assert_includes prompt, "(continued chain branch)"
    assert_includes prompt, "push to THIS isolated branch"
    assert_includes prompt, "Do NOT force-push"
    assert_includes prompt, "main`/`master"
    # Trailer/identity guidance is opt-in (default OFF): by default Klim says
    # nothing about trailers or commit identity, so an operator's own global
    # agent instructions keep applying.
    refute_includes prompt, "Co-Authored-By:"
    refute_includes prompt, "Signed-off-by:"
  end

  def test_contextual_prompt_no_commit_trailers_opt_in
    runner = AuditManager::Runner.new(config: @config)
    git_info = { "commit" => { "hash" => "abc1234", "message" => "init" }, "dirty_tree" => false }
    worktree = { path: @repo_dir, branch: "klim/auto-pr/20261215-a1b2", base_commit: "abc1234" }

    ENV["KLIM_NO_COMMIT_TRAILERS"] = "1"
    prompt = runner.send(
      :build_contextual_prompt, "Resolve #12 and open PR", @repo_dir, git_info,
      worktree: worktree, workspace_mode: "worktree_write"
    )
    assert_includes prompt, "Do NOT add `Co-Authored-By:`"
    assert_includes prompt, "Signed-off-by:"
    assert_includes prompt, "do NOT change the repository's commit identity"
  ensure
    ENV.delete("KLIM_NO_COMMIT_TRAILERS")
  end

  def test_worktree_manager_continue_branch_reuses_and_protects_klim_branch
    manager = AuditManager::WorktreeManager.new(@config)

    # Reject continuing non-klim branches (e.g., main/master)
    err = assert_raises(AuditManager::ValidationError) do
      manager.with_isolated_worktree(
        repo_dir: @repo_dir,
        job_id: "step-two",
        timestamp_tag: "20261215-190001",
        continue_branch: "master"
      ) { |_wt| nil }
    end
    assert_includes err.message, "only isolated 'klim/<job>/<tag>' branches"

    first = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-one",
      timestamp_tag: "20261215-190000"
    ) do |wt|
      File.write(File.join(wt[:path], "first.txt"), "one\n")
    end
    assert first["kept_branch"]
    refute first["reused_branch"]
    branch = first["branch"]

    # Continuing with new changes commits on the same branch
    second = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-two",
      timestamp_tag: "20261215-190002",
      continue_branch: branch
    ) do |wt|
      assert_equal branch, wt[:branch]
      assert wt[:reused_branch]
      assert_path_exists File.join(wt[:path], "first.txt")
      File.write(File.join(wt[:path], "second.txt"), "two\n")
    end
    assert_equal branch, second["branch"]
    assert second["reused_branch"]
    assert second["kept_branch"]
    assert_equal ["second.txt"], second["changed_files"]

    # Continuing with 0 changes must STILL preserve the existing branch
    third = manager.with_isolated_worktree(
      repo_dir: @repo_dir,
      job_id: "step-three",
      timestamp_tag: "20261215-190003",
      continue_branch: branch
    ) do |_wt|
      nil
    end
    assert_equal branch, third["branch"]
    assert third["reused_branch"]
    assert third["kept_branch"]
    assert_empty third["changed_files"]

    _out, _err, st = Open3.capture3("git", "show-ref", "--verify", "refs/heads/#{branch}", chdir: @repo_dir)
    assert_predicate st, :success?, "reused branch must remain intact after zero-change step"
  end

  def test_worktree_no_hooks_dir_is_private_memoized_and_empty
    dir = AuditManager::WorktreeManager.no_hooks_dir
    assert Dir.exist?(dir)
    assert_equal dir, AuditManager::WorktreeManager.no_hooks_dir
    assert_empty Dir.children(dir)
    assert_equal 0o700, File.stat(dir).mode & 0o777 unless AuditManager::Platform.windows?
  end

  def test_worktree_no_hooks_dir_recreates_when_missing_or_replaced_with_symlink
    original = AuditManager::WorktreeManager.no_hooks_dir
    FileUtils.rm_rf(original)
    recreated = AuditManager::WorktreeManager.no_hooks_dir
    refute_equal original, recreated
    assert Dir.exist?(recreated)
    refute File.symlink?(recreated)

    target = File.join(@tmp_dir, "symlink-hook-target")
    FileUtils.mkdir_p(target)
    FileUtils.rm_rf(recreated)
    File.symlink(target, recreated)
    begin
      replaced = AuditManager::WorktreeManager.no_hooks_dir
      refute_equal recreated, replaced
      assert Dir.exist?(replaced)
      refute File.symlink?(replaced)
    ensure
      FileUtils.rm_f(recreated)
    end
  end

  def test_worktree_branch_selection_retries_collision_and_rollback_preserves_preexisting_branch
    manager = AuditManager::WorktreeManager.new(@config)
    tag = "20261224-120000"
    colliding_branch = "klim/collision-job/#{tag}-aaaaaaaa"
    _out, err, st = Open3.capture3("git", "branch", colliding_branch, chdir: @repo_dir)
    assert_predicate st, :success?, err

    hex_values = ["aaaaaaaa", "bbbbbbbb"]
    result = SecureRandom.stub(:hex, ->(n) { n == 4 ? hex_values.shift : "123456" * 2 }) do
      manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "collision-job", timestamp_tag: tag) do |_wt|
        nil
      end
    end
    assert_equal "klim/collision-job/#{tag}-bbbbbbbb", result["branch"]
    _out, _err, check_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{colliding_branch}", chdir: @repo_dir)
    assert_predicate check_st, :success?, "pre-existing colliding branch must remain intact"

    # Simulate losing a race at CAS creation: another process creates the
    # candidate branch right before our update-ref. The next candidate wins
    # and the raced branch stays untouched.
    original_capture = AuditManager::ProcessRunner.method(:capture)
    raced_branch = "klim/collision-job/#{tag}-cccccccc"
    raced_cas = lambda do |*args, **kwargs|
      candidate_arg = args.find { |a| a.to_s.start_with?("refs/heads/klim/collision-job/#{tag}-") }
      if args.include?("update-ref") && candidate_arg == "refs/heads/#{raced_branch}"
        original_capture.call("git", "branch", raced_branch, chdir: @repo_dir)
        ["", "fatal: reference already exists\n", AuditManager::ProcessRunner::ResultStatus.new(128)]
      else
        original_capture.call(*args, **kwargs)
      end
    end
    race_hex = ["cccccccc", "dddddddd"]
    raced_result = SecureRandom.stub(:hex, ->(n) { n == 4 ? race_hex.shift : "654321" * 2 }) do
      AuditManager::ProcessRunner.stub(:capture, raced_cas) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "collision-job", timestamp_tag: tag) do |_wt|
          nil
        end
      end
    end
    assert_equal "klim/collision-job/#{tag}-dddddddd", raced_result["branch"]
    _out, _err, race_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{raced_branch}", chdir: @repo_dir)
    assert_predicate race_st, :success?, "branch created by a racing process must not be deleted"
  end

  def test_worktree_df_ref_collision_retries_next_candidate_without_deleting_refs
    manager = AuditManager::WorktreeManager.new(@config)
    tag = "20261224-124000"
    df_candidate = "klim/df-job/#{tag}-aaaaaaaa"
    df_ref = "refs/heads/#{df_candidate}/sub"
    _out, err, st = Open3.capture3("git", "update-ref", df_ref, "HEAD", chdir: @repo_dir)
    assert_predicate st, :success?, err

    hex_values = %w[aaaaaaaa bbbbbbbb]
    result = nil
    _out, err_log = capture_io do
      result = SecureRandom.stub(:hex, ->(n) { n == 4 ? hex_values.shift : "123456" * 2 }) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "df-job", timestamp_tag: tag) { |_wt| nil }
      end
    end
    assert_empty err_log
    assert_equal "klim/df-job/#{tag}-bbbbbbbb", result["branch"]
    _out, _err, check_st = Open3.capture3("git", "show-ref", "--verify", "--quiet", df_ref, chdir: @repo_dir)
    assert_predicate check_st, :success?, "D/F-conflicting ref must remain intact"
  end

  def test_worktree_update_ref_genuine_error_fails_fast
    manager = AuditManager::WorktreeManager.new(@config)
    original_capture = AuditManager::ProcessRunner.method(:capture)
    genuine_failure = lambda do |*args, **kwargs|
      if args.include?("update-ref")
        ["", "fatal: update_ref failed: invalid object\n", AuditManager::ProcessRunner::ResultStatus.new(128)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    err = AuditManager::ProcessRunner.stub(:capture, genuine_failure) do
      assert_raises(AuditManager::ValidationError) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "genuine-ref-job",
                                       timestamp_tag: "20261224-124100") { |_wt| flunk "block must not run" }
      end
    end
    assert_includes err.message, "invalid object"
  end

  def test_worktree_zero_oid_for_propagates_validation_error
    wm = AuditManager::WorktreeManager.new(@config)
    original_capture = wm.method(:git_capture)
    inert_boom = AuditManager::ValidationError.new("inert git configuration could not be read")
    failing_capture = lambda do |*args, **kwargs|
      raise inert_boom if args.include?("--show-object-format")

      original_capture.call(*args, **kwargs)
    end

    err = wm.stub(:git_capture, failing_capture) do
      assert_raises(AuditManager::ValidationError) do
        wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "zero-oid-job",
                                  timestamp_tag: "20261224-124200") { |_wt| flunk "block must not run" }
      end
    end
    assert_equal "inert git configuration could not be read", err.message
    assert_empty Dir.children(@config.worktrees_dir)
    branches, _out, st = Open3.capture3("git", "branch", "--list", "klim/zero-oid-job/*", chdir: @repo_dir)
    assert_predicate st, :success?
    assert_empty branches.strip
  end

  def test_worktree_cas_branch_creation_in_sha256_repo
    sha256_repo = File.join(@tmp_dir, "sha256_repo")
    FileUtils.mkdir_p(sha256_repo)
    _out, err, st = Open3.capture3("git", "init", "--object-format=sha256", sha256_repo)
    skip "local git lacks sha256 support: #{err.strip}" unless st.success?

    git_env = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(sha256_repo, ".empty-gitconfig"),
      "GIT_AUTHOR_NAME" => "Test User",
      "GIT_AUTHOR_EMAIL" => "test@example.local",
      "GIT_COMMITTER_NAME" => "Test User",
      "GIT_COMMITTER_EMAIL" => "test@example.local"
    }
    git = lambda do |*args|
      out, e, s = Open3.capture3(git_env, "git", *args, chdir: sha256_repo)
      raise "sha256 fixture git #{args.join(" ")} failed: #{e.strip}" unless s.success?

      out
    end
    git.call("config", "user.name", "Test User")
    git.call("config", "user.email", "test@example.local")
    File.write(File.join(sha256_repo, "README.md"), "# SHA-256 Repo\n")
    git.call("add", "README.md")
    git.call("commit", "-m", "Initial commit")

    tag = "20261224-124300"
    colliding = "klim/sha256-job/#{tag}-aaaaaaaa"
    git.call("branch", colliding)

    wm = AuditManager::WorktreeManager.new(@config)
    assert_equal "0" * 64, wm.send(:zero_oid_for, sha256_repo)

    hex_values = %w[aaaaaaaa bbbbbbbb]
    result = SecureRandom.stub(:hex, ->(n) { n == 4 ? hex_values.shift : "123456" * 2 }) do
      wm.with_isolated_worktree(repo_dir: sha256_repo, job_id: "sha256-job", timestamp_tag: tag) do |wt|
        File.write(File.join(wt[:path], "sha256.txt"), "sha256\n")
      end
    end
    assert_equal "klim/sha256-job/#{tag}-bbbbbbbb", result["branch"]
    assert_equal ["sha256.txt"], result["changed_files"]
    assert_empty Dir.children(@config.worktrees_dir)
    _out, _err, check_st = Open3.capture3("git", "show-ref", "--verify", "--quiet", "refs/heads/#{colliding}", chdir: sha256_repo)
    assert_predicate check_st, :success?, "pre-existing candidate branch must remain intact"
  end

  def test_worktree_localized_update_ref_failure_preserves_preexisting_branch_and_retries
    manager = AuditManager::WorktreeManager.new(@config)
    tag = "20261224-121000"
    preexisting = "klim/localized-job/#{tag}-aaaaaaaa"
    _out, err, st = Open3.capture3("git", "branch", preexisting, chdir: @repo_dir)
    assert_predicate st, :success?, err

    original_capture = AuditManager::ProcessRunner.method(:capture)
    localized = lambda do |*args, **kwargs|
      if args.include?("update-ref") && args.any? { |a| a.to_s.include?("aaaaaaaa") }
        ["", "fatal: 参照 'refs/heads/x' は既に存在します\n", AuditManager::ProcessRunner::ResultStatus.new(128)]
      else
        original_capture.call(*args, **kwargs)
      end
    end
    hex_values = ["aaaaaaaa", "bbbbbbbb"]
    result = nil
    _out, err_log = capture_io do
      AuditManager::ProcessRunner.stub(:capture, localized) do
        SecureRandom.stub(:hex, ->(n) { n == 4 ? hex_values.shift : "abcdef" * 2 }) do
          result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "localized-job", timestamp_tag: tag) do |_wt|
            nil
          end
        end
      end
    end
    assert_empty err_log
    assert_equal "klim/localized-job/#{tag}-bbbbbbbb", result["branch"]
    _out, _err, check_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{preexisting}", chdir: @repo_dir)
    assert_predicate check_st, :success?, "pre-existing branch must be preserved despite localized update-ref failure"
  end

  def test_worktree_invalid_base_ref_preserves_existing_candidate_branch
    manager = AuditManager::WorktreeManager.new(@config)
    tag = "20261224-122000"
    candidate = "klim/bad-base-job/#{tag}-aaaaaaaa"
    _out, err, st = Open3.capture3("git", "branch", candidate, chdir: @repo_dir)
    assert_predicate st, :success?, err

    hex_values = ["aaaaaaaa"]
    err = SecureRandom.stub(:hex, ->(n) { n == 4 ? hex_values.shift : "123456" * 2 }) do
      assert_raises(AuditManager::ValidationError) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "bad-base-job", timestamp_tag: tag,
                                       base_ref: "does-not-exist-ref") { |_wt| flunk "block must not run" }
      end
    end
    assert_includes err.message, "does-not-exist-ref"
    _out, _err, check_st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{candidate}", chdir: @repo_dir)
    assert_predicate check_st, :success?, "candidate branch must never be deleted when base_ref resolution fails"
  end

  def test_worktree_all_branch_candidates_colliding_raises_validation_error
    manager = AuditManager::WorktreeManager.new(@config)
    tag = "20261224-123000"
    candidates = %w[aaaaaaaa bbbbbbbb cccccccc dddddddd eeeeeeee]
    candidates.each do |suffix|
      _out, err, st = Open3.capture3("git", "branch", "klim/all-collide-job/#{tag}-#{suffix}", chdir: @repo_dir)
      assert_predicate st, :success?, err
    end

    values = candidates.dup
    err = SecureRandom.stub(:hex, ->(n) { n == 4 ? values.shift : "123456" * 2 }) do
      assert_raises(AuditManager::ValidationError) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "all-collide-job", timestamp_tag: tag) { |_wt| flunk "block must not run" }
      end
    end
    assert_includes err.message, "after 5 attempts"
    candidates.each do |suffix|
      _out, _err, st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/klim/all-collide-job/#{tag}-#{suffix}", chdir: @repo_dir)
      assert_predicate st, :success?, "pre-existing candidate #{suffix} must remain intact"
    end
  end

  def test_worktree_no_hooks_dir_uses_given_data_dir_and_memoization_is_bounded
    data_dir = @config.data_dir
    dir = AuditManager::WorktreeManager.no_hooks_dir(data_dir)
    assert Dir.exist?(dir)
    assert_equal File.expand_path(data_dir), File.dirname(dir)
    assert_empty Dir.children(dir)
    assert_equal 0o700, File.stat(dir).mode & 0o777 unless AuditManager::Platform.windows?
    assert_equal dir, AuditManager::WorktreeManager.no_hooks_dir(data_dir)

    registry = AuditManager::WorktreeManager.instance_variable_get(:@no_hooks_dirs)
    size = registry.size
    FileUtils.rm_rf(dir)
    recreated = AuditManager::WorktreeManager.no_hooks_dir(data_dir)
    refute_equal dir, recreated
    assert_equal size, registry.size
  end

  def test_worktree_no_hooks_dir_claims_owner_lock_before_creating_dir
    @config.ensure_directories!
    prefix = AuditManager::WorktreeManager::NO_HOOKS_DIR_PREFIX
    original_mkdir = Dir.method(:mkdir)
    gc_ran = false
    stub_mkdir = lambda do |path, *args|
      if path.to_s.include?(prefix)
        assert_path_exists "#{path}.lock", "owner lock must be claimed before the hooks dir exists"
        result = original_mkdir.call(path, *args)
        summary = AuditManager::WorktreeGC.new(@config).run
        assert_empty summary["removed_no_hooks"]
        assert_equal [File.basename(path)], summary["skipped_active_no_hooks"]
        gc_ran = true
        result
      else
        original_mkdir.call(path, *args)
      end
    end

    dir = Dir.stub(:mkdir, stub_mkdir) do
      AuditManager::WorktreeManager.no_hooks_dir(@config.data_dir)
    end

    assert gc_ran
    assert Dir.exist?(dir)
    assert_path_exists "#{dir}.lock"
  ensure
    FileUtils.rm_f("#{dir}.lock") if dir
    FileUtils.rm_rf(dir) if dir
  end

  def test_worktree_no_hooks_dir_falls_back_to_tmpdir_when_owner_lock_fails
    @config.ensure_directories!
    prefix = "#{@config.data_dir}/#{AuditManager::WorktreeManager::NO_HOOKS_DIR_PREFIX}"
    original_new = File.method(:new)
    deny_lock = lambda do |path, *args, **kwargs|
      if path.to_s.start_with?(prefix) && path.to_s.end_with?(".lock")
        raise Errno::EACCES, "owner lock denied"
      end

      original_new.call(path, *args, **kwargs)
    end

    dir = File.stub(:new, deny_lock) do
      AuditManager::WorktreeManager.no_hooks_dir(@config.data_dir)
    end

    assert Dir.exist?(dir)
    assert_empty Dir.children(dir)
    assert_equal File.realpath(Dir.tmpdir), File.realpath(File.dirname(dir))
    assert_empty Dir.children(@config.data_dir).grep(/\Aklim-no-hooks-/),
                 "a failed owner lock must not leave an unprotected hooks dir in the data dir"

    summary = AuditManager::WorktreeGC.new(@config).run
    assert_empty summary["removed_no_hooks"]
    assert Dir.exist?(dir)
  end

  def test_worktree_git_capture_fails_closed_when_inert_env_unavailable
    wm = AuditManager::WorktreeManager.new(@config)
    unavailable = ->(**_kwargs) {}
    AuditManager::GitInspector.stub(:inert_git_env, unavailable) do
      assert_raises(AuditManager::ValidationError) do
        wm.send(:git_capture, "status", chdir: @repo_dir)
      end
    end

    # nil was not cached as {}: the real env resolves on the next call.
    _out, _err, st = wm.send(:git_capture, "rev-parse", "--show-toplevel", chdir: @repo_dir)
    assert_predicate st, :success?
  end

  def test_worktree_finalize_commit_is_inert_to_hooks_and_fsmonitor
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    marker_dir = File.join(@tmp_dir, "markers")
    FileUtils.mkdir_p(marker_dir)
    %w[prepare-commit-msg post-commit].each do |hook_name|
      hook = File.join(@repo_dir, ".git", "hooks", hook_name)
      File.write(hook, "#!/bin/sh\ntouch \"#{File.join(marker_dir, hook_name)}\"\n")
      File.chmod(0o755, hook)
    end
    fsmonitor = File.join(marker_dir, "fsmonitor.sh")
    File.write(fsmonitor, "#!/bin/sh\ntouch \"#{File.join(marker_dir, "fsmonitor")}\"\nexit 0\n")
    File.chmod(0o755, fsmonitor)
    _out, err, st = Open3.capture3("git", "config", "core.fsmonitor", fsmonitor, chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "inert-commit-job",
                                            timestamp_tag: "20261222-140000") do |wt|
      File.write(File.join(wt[:path], "inert.txt"), "inert\n")
    end

    assert_equal ["inert.txt"], result["changed_files"]
    refute_path_exists File.join(marker_dir, "prepare-commit-msg")
    refute_path_exists File.join(marker_dir, "post-commit")
    refute_path_exists File.join(marker_dir, "fsmonitor")
  end

  def test_worktree_finalize_commits_untracked_files_despite_status_config
    _out, err, st = Open3.capture3("git", "config", "status.showUntrackedFiles", "no", chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "untracked-job",
                                            timestamp_tag: "20261222-170000") do |wt|
      File.write(File.join(wt[:path], "agent_new.txt"), "new\n")
    end

    assert_equal ["agent_new.txt"], result["changed_files"]
    files_out, _err, files_st = Open3.capture3("git", "ls-tree", "-r", "--name-only", result["branch"], chdir: @repo_dir)
    assert_predicate files_st, :success?
    assert_includes files_out.lines.map(&:strip), "agent_new.txt"
  end

  def test_worktree_finalize_commit_uses_repo_identity
    # Klim's finalize commit must carry the target repo's own configured
    # identity (here the fixture's local user.name/user.email), never a
    # Klim-substituted author.
    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "identity-repo-job",
                                            timestamp_tag: "20261222-180000") do |wt|
      File.write(File.join(wt[:path], "identity.txt"), "identity\n")
    end

    assert_equal ["identity.txt"], result["changed_files"]
    ident_out, _err, ident_st = Open3.capture3("git", "log", "-1", "--format=%an|%ae|%cn|%ce",
                                               result["branch"], chdir: @repo_dir)
    assert_predicate ident_st, :success?
    assert_equal "Test User|test@example.local|Test User|test@example.local", ident_out.strip
  end

  def test_worktree_finalize_commit_honors_env_identity_override
    # An operator may pin a dedicated bot identity for scheduled runs via
    # KLIM_COMMIT_USER_NAME / KLIM_COMMIT_USER_EMAIL; each applies independently.
    ENV["KLIM_COMMIT_USER_NAME"] = "Klim Bot"
    ENV["KLIM_COMMIT_USER_EMAIL"] = "klim@localhost"
    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "identity-env-job",
                                            timestamp_tag: "20261222-190000") do |wt|
      File.write(File.join(wt[:path], "identity.txt"), "identity\n")
    end

    ident_out, _err, ident_st = Open3.capture3("git", "log", "-1", "--format=%an|%ae|%cn|%ce",
                                               result["branch"], chdir: @repo_dir)
    assert_predicate ident_st, :success?
    assert_equal "Klim Bot|klim@localhost|Klim Bot|klim@localhost", ident_out.strip
  ensure
    ENV.delete("KLIM_COMMIT_USER_NAME")
    ENV.delete("KLIM_COMMIT_USER_EMAIL")
  end

  def test_worktree_cleanup_failure_does_not_mask_original_error
    wm = AuditManager::WorktreeManager.new(@config)
    cleanup_boom = ->(*) { raise "cleanup exploded" }
    wm.stub(:cleanup_worktree!, cleanup_boom) do
      # An in-flight exception preserves the worktree, so cleanup is skipped
      # and cannot mask the agent's error.
      worktree_path = nil
      _out, err_log = capture_io do
        err = assert_raises(RuntimeError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-guard-job",
                                    timestamp_tag: "20261222-150000") do |wt|
            worktree_path = wt[:path]
            File.write(File.join(wt[:path], "agent_work.txt"), "keep\n")
            raise "agent exploded"
          end
        end
        assert_equal "agent exploded", err.message
      end
      assert_empty err_log
      assert_path_exists File.join(worktree_path, "agent_work.txt")
    end

    # On normal completion cleanup runs; a sanitizer failure must not mask it.
    sanitizer_boom = ->(_message) { raise "sanitizer exploded" }
    AuditManager::LogSanitizer.stub(:sanitize_message, sanitizer_boom) do
      wm.stub(:cleanup_worktree!, cleanup_boom) do
        _out2, err_log2 = capture_io do
          err2 = assert_raises(RuntimeError) do
            wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-guard-two",
                                      timestamp_tag: "20261222-160000") { |_wt| nil }
          end
          assert_equal "cleanup exploded", err2.message
        end
        assert_includes err_log2, "worktree cleanup failed"
      end
    end
  end

  def test_worktree_preserves_changes_on_any_exception_or_interrupt
    [StandardError, Interrupt, SystemExit].each_with_index do |error_class, idx|
      worktree_path = nil
      branch = nil
      err = assert_raises(error_class) do
        AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
          repo_dir: @repo_dir, job_id: "preserve-#{idx}-job", timestamp_tag: "20261223-120000"
        ) do |wt|
          worktree_path = wt[:path]
          branch = wt[:branch]
          File.write(File.join(wt[:path], "agent_work.txt"), "do not delete\n")
          raise error_class, "agent interrupted"
        end
      end
      assert_equal "agent interrupted", err.message
      assert_path_exists File.join(worktree_path, "agent_work.txt")
      assert_path_exists File.join(@config.worktree_meta_dir, "#{File.basename(worktree_path)}.json")
      branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", branch, chdir: @repo_dir)
      assert_predicate br_st, :success?
      assert_includes branches, branch
    end
  end

  def test_worktree_success_inside_rescue_block_still_cleans_up
    # $ERROR_INFO still holds the outer rescue's exception while the inner
    # ensure runs; completion must be tracked locally so a successful run
    # called from a rescue block is not wrongly preserved.
    result = nil
    begin
      raise "outer unrelated error"
    rescue RuntimeError
      result = AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
        repo_dir: @repo_dir, job_id: "rescue-block-job", timestamp_tag: "20261224-000000"
      ) { |_wt| nil }
    end

    refute result["kept_branch"]
    refute result["preserve_worktree"]
    assert_empty Dir.children(@config.worktrees_dir)
    branches, _err, br_st = Open3.capture3("git", "branch", "--list", result["branch"], chdir: @repo_dir)
    assert_predicate br_st, :success?
    assert_empty branches.strip, "temporary branch must be deleted after a clean run inside rescue"
  end

  def test_worktree_creation_failure_rolls_back_partial_worktree_after_hook
    wm = AuditManager::WorktreeManager.new(@config)
    original_capture = AuditManager::ProcessRunner.method(:capture)
    hook_failure = lambda do |*args, **kwargs|
      res = original_capture.call(*args, **kwargs)
      if args[0] == "git" && args.include?("worktree") && args.include?("add")
        # Simulate a failing post-checkout hook: git already created the
        # worktree directory, branch and admin entry before returning failure.
        [res[0], "post-checkout hook failed\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        res
      end
    end

    err = nil
    _out, err_log = capture_io do
      AuditManager::ProcessRunner.stub(:capture, hook_failure) do
        err = assert_raises(AuditManager::ValidationError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "hook-rollback-job",
                                    timestamp_tag: "20261223-130000") { |_wt| flunk "block must not run" }
        end
      end
    end
    assert_includes err.message, "post-checkout hook failed"
    assert_empty err_log, "rollback must not emit warnings when cleanup succeeds"
    assert_empty Dir.children(@config.worktrees_dir), "partial worktree directory must be removed"
    assert_empty Dir.children(@config.worktree_meta_dir)
    branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", "klim/hook-rollback-job/*", chdir: @repo_dir)
    assert_predicate br_st, :success?
    assert_empty branches.strip, "partial branch must be deleted"
    worktrees, _wt_err, wt_st = Open3.capture3("git", "worktree", "list", chdir: @repo_dir)
    assert_predicate wt_st, :success?
    assert_equal 1, worktrees.lines.size, "worktree admin entry must be pruned"
  end

  def test_worktree_creation_failure_keeps_reused_branch_and_rolls_back_directory
    manager = AuditManager::WorktreeManager.new(@config)
    first = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "reuse-rollback-job",
                                           timestamp_tag: "20261223-140000") do |wt|
      File.write(File.join(wt[:path], "keep.txt"), "keep\n")
    end
    branch = first["branch"]

    original_capture = AuditManager::ProcessRunner.method(:capture)
    hook_failure = lambda do |*args, **kwargs|
      res = original_capture.call(*args, **kwargs)
      if args[0] == "git" && args.include?("worktree") && args.include?("add")
        [res[0], "post-checkout hook failed\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        res
      end
    end

    _out, err_log = capture_io do
      AuditManager::ProcessRunner.stub(:capture, hook_failure) do
        err = assert_raises(AuditManager::ValidationError) do
          manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "reuse-rollback-job",
                                         timestamp_tag: "20261223-140000", continue_branch: branch) { |_wt| flunk "block must not run" }
        end
        assert_includes err.message, "post-checkout hook failed"
      end
    end
    assert_empty err_log
    assert_empty Dir.children(@config.worktrees_dir)
    assert_empty Dir.children(@config.worktree_meta_dir)
    branches, _br_err, br_st = Open3.capture3("git", "branch", "--list", branch, chdir: @repo_dir)
    assert_predicate br_st, :success?
    assert_includes branches, branch, "reused branch must never be deleted on rollback"
    worktrees, _wt_err, wt_st = Open3.capture3("git", "worktree", "list", chdir: @repo_dir)
    assert_predicate wt_st, :success?
    assert_equal 1, worktrees.lines.size
  end

  def test_worktree_write_with_symlinked_data_dir
    link_dir = File.join(@tmp_dir, "data-link")
    File.symlink(@data_dir, link_dir)
    linked_config = AuditManager::Config.new(data_dir: link_dir)

    store = AuditManager::JobStore.new(linked_config)
    store.save({ "id" => "symlink-wt-job", "name" => "Symlink WT", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > wt_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: linked_config).run_job("symlink-wt-job")
    assert_equal "ok", rec["status"], rec.inspect
    assert_equal false, File.exist?(File.join(@repo_dir, "wt_file.txt"))
  end

  def test_worktree_commit_bypasses_target_repo_pre_commit_hooks
    hook = File.join(@repo_dir, ".git", "hooks", "pre-commit")
    File.write(hook, "#!/usr/bin/env bash\necho rejected >&2\nexit 1\n")
    File.chmod(0o755, hook)

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "hook-job", "name" => "Hook Job", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > hook_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: @config).run_job("hook-job")
    assert_equal "ok", rec["status"], rec.inspect
    assert_equal 0, rec["exit_code"]
    assert_empty Dir.children(@config.worktrees_dir)
    assert_empty Dir.children(@config.worktree_meta_dir)
  end

  def test_worktree_finalize_failure_preserves_full_git_output_in_err_log
    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "finalize-fail-job", "name" => "Finalize Fail", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > fail_file.txt\n", creating: true)

    long_stdout = (1..40).map { |i| format("HOOK_STDOUT_LINE_%02d_%s", i, "x" * 40) }.join("\n") + "\n"
    long_stderr = (1..40).map { |i| format("HOOK_STDERR_LINE_%02d_%s", i, "y" * 40) }.join("\n") + "\n"
    original_capture = AuditManager::ProcessRunner.method(:capture)
    commit_capture = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        [long_stdout, long_stderr, AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    rec = AuditManager::ProcessRunner.stub(:capture, commit_capture) do
      AuditManager::Runner.new(config: @config).run_job("finalize-fail-job")
    end
    assert_equal "error", rec["status"]
    assert_includes File.read(rec["report_file"]), "git commit"

    err_log = rec["report_file"].sub(/\.md\z/, ".err.log")
    assert File.file?(err_log), "expected .err.log for failed finalize commit"
    err_text = File.read(err_log)
    assert_includes err_text, "HOOK_STDOUT_LINE_01"
    assert_includes err_text, "HOOK_STDOUT_LINE_40"
    assert_includes err_text, "HOOK_STDERR_LINE_01"
    assert_includes err_text, "HOOK_STDERR_LINE_40"
    assert_operator err_text.bytesize, :>, long_stdout.bytesize + long_stderr.bytesize

    branches, _err, st = Open3.capture3("git", "branch", "--list", "klim/finalize-fail-job/*", chdir: @repo_dir)
    assert_predicate st, :success?
    refute_empty branches.strip, "failed commit must preserve the klim branch instead of deleting it"
    refute_empty Dir.children(@config.worktrees_dir), "failed commit must preserve the worktree"
    assert_equal 1, Dir.children(@config.worktree_meta_dir).size, "manifest must remain for preserved worktree"
  end

  def test_worktree_directory_path_stays_short_and_metadata_tracks_job
    long_job_id = "j" * 64
    captured = nil
    manifest = nil
    result = AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
      repo_dir: @repo_dir, job_id: long_job_id, timestamp_tag: "20261222-120000"
    ) do |wt|
      captured = wt
      manifest_path = File.join(@config.worktree_meta_dir, "#{File.basename(wt[:path])}.json")
      manifest = JSON.parse(File.read(manifest_path))
      File.write(File.join(wt[:path], "note.txt"), "hello\n")
    end

    assert_match(/\A[0-9a-f]{12}\z/, File.basename(captured[:path]))
    assert_match(%r{\Aklim/#{long_job_id}/20261222-120000-[0-9a-f]{8}\z}, result["branch"])
    assert_equal long_job_id, manifest["job_id"]
    assert_equal result["branch"], manifest["branch"]
    assert_equal @repo_dir, manifest["repo_dir"]
    assert_equal "20261222-120000", manifest["timestamp_tag"]
    assert_equal captured[:path], manifest["worktree_dir"]
    assert_empty Dir.children(@config.worktree_meta_dir)
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_gc_chain_running_detects_lock_under_glob_metacharacter_data_dir
    glob_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "data[1]"))
    glob_config.bootstrap!
    gc = AuditManager::WorktreeGC.new(glob_config)
    refute gc.send(:chain_running?)

    File.open(File.join(glob_config.chain_locks_dir, "demo.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
      assert lock.flock(File::LOCK_EX | File::LOCK_NB)
      assert gc.send(:chain_running?), "a held chain lock must be detected even when the data dir contains [1]"
    end
    refute gc.send(:chain_running?)
  end

  def test_gc_chain_running_fails_safe_when_locks_dir_unreadable
    gc = AuditManager::WorktreeGC.new(@config)
    # Enumeration failure other than a vanished dir: assume a chain may be
    # running so GC deletes nothing.
    Dir.stub(:children, ->(*) { raise Errno::EACCES }) do
      assert gc.send(:chain_running?)
    end
    # A vanished locks dir cannot hold locks.
    Dir.stub(:children, ->(*) { raise Errno::ENOENT }) do
      refute gc.send(:chain_running?)
    end
  end

  def test_gc_chain_running_handles_symlink_and_readonly_locks
    @config.ensure_directories!
    gc = AuditManager::WorktreeGC.new(@config)
    dangling_link = File.join(@config.chain_locks_dir, "symlink.lock")
    File.symlink(File.join(@tmp_dir, "nonexistent-target.lock"), dangling_link)
    begin
      assert gc.send(:chain_running?), "dangling chain lock symlink must fail safe as running"
    ensure
      FileUtils.rm_f(dangling_link)
    end

    skip "chmod-based permission checks do not apply to root" if Process.uid.zero? || AuditManager::Platform.windows?

    ro_lock = File.join(@config.chain_locks_dir, "readonly.lock")
    File.write(ro_lock, "")
    begin
      File.chmod(0o400, ro_lock)
      refute gc.send(:chain_running?), "idle 0400 chain lock must probe cleanly on POSIX"
    ensure
      File.chmod(0o600, ro_lock)
      FileUtils.rm_f(ro_lock)
    end
  end

  def test_gc_no_hooks_reaps_orphan_dir_with_released_owner_lock
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    # A released lock (owner crashed/SIGKILLed) marks the dir as orphaned.
    File.open("#{dir}.lock", File::RDWR | File::CREAT, 0o600) { |f| f.flock(File::LOCK_EX) }

    summary = AuditManager::WorktreeGC.new(@config).run

    assert_includes summary["removed_no_hooks"], File.basename(dir)
    refute_path_exists dir
    refute_path_exists "#{dir}.lock"
  end

  def test_gc_no_hooks_keeps_dir_with_held_owner_lock
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    File.open("#{dir}.lock", File::RDWR | File::CREAT, 0o600) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      summary = AuditManager::WorktreeGC.new(@config).run
      assert_includes summary["skipped_active_no_hooks"], File.basename(dir)
      assert_empty summary["removed_no_hooks"]
      assert_path_exists dir
    end
  ensure
    FileUtils.rm_f("#{dir}.lock") if dir
    FileUtils.rm_rf(dir) if dir
  end

  def test_gc_no_hooks_reaps_legacy_dir_only_after_grace_period
    @config.ensure_directories!
    aged = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    fresh = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    old = Time.now - (AuditManager::WorktreeGC::NO_HOOKS_ORPHAN_GRACE_SECONDS + 60)
    File.utime(old, old, aged)

    summary = AuditManager::WorktreeGC.new(@config).run

    assert_includes summary["removed_no_hooks"], File.basename(aged)
    refute_path_exists aged
    assert_includes summary["skipped_active_no_hooks"], File.basename(fresh)
    assert_path_exists fresh
  ensure
    FileUtils.rm_rf(aged) if aged
    FileUtils.rm_rf(fresh) if fresh
  end

  def test_gc_no_hooks_dry_run_reports_without_deleting
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    File.open("#{dir}.lock", File::RDWR | File::CREAT, 0o600) { |f| f.flock(File::LOCK_EX) }

    summary = AuditManager::WorktreeGC.new(@config).run(dry_run: true)

    assert summary["dry_run"]
    assert_includes summary["removed_no_hooks"], File.basename(dir)
    assert_path_exists dir
    assert_path_exists "#{dir}.lock"
  ensure
    FileUtils.rm_f("#{dir}.lock") if dir
    FileUtils.rm_rf(dir) if dir
  end

  def test_gc_no_hooks_skips_symlinked_entry
    @config.ensure_directories!
    target = File.join(@tmp_dir, "no-hooks-target")
    FileUtils.mkdir_p(target)
    link = File.join(@config.data_dir, "klim-no-hooks-linked")
    File.symlink(target, link)

    summary = AuditManager::WorktreeGC.new(@config).run

    assert_equal [File.basename(link)], summary["skipped_unsafe_no_hooks"]
    assert_empty summary["skipped_unsafe"]
    assert File.symlink?(link), "symlink must be left in place"
    assert_path_exists target
  ensure
    FileUtils.rm_f(link) if link
  end

  def test_gc_no_hooks_skips_symlinked_owner_lock
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    name = File.basename(dir)
    lock = "#{dir}.lock"
    File.symlink(File.join(@tmp_dir, "missing-owner.lock"), lock)

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal [name], summary["skipped_unsafe_no_hooks"]
    assert_empty summary["skipped_unsafe"]
    assert_empty summary["failed"]

    code, out, err = run_cli(["gc"])
    assert_equal 0, code, err
    assert_includes out, "Skipped unsafe hooks path #{name}"
    assert_includes out, "skipped_unsafe_no_hooks=1"
    assert Dir.exist?(dir)
    assert File.symlink?(lock)
  ensure
    FileUtils.rm_f(lock) if lock
    FileUtils.rm_rf(dir) if dir
  end

  def test_gc_cli_separates_unsafe_worktree_and_hooks_paths
    @config.ensure_directories!
    outside = File.join(@tmp_dir, "unsafe-target")
    FileUtils.mkdir_p(outside)
    worktree_link = File.join(@config.worktrees_dir, "escape-worktree")
    hooks_link = File.join(@config.data_dir, "klim-no-hooks-escape")
    File.symlink(outside, worktree_link)
    File.symlink(outside, hooks_link)

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal ["escape-worktree"], summary["skipped_unsafe"]
    assert_equal ["klim-no-hooks-escape"], summary["skipped_unsafe_no_hooks"]

    code, out, err = run_cli(["gc"])
    assert_equal 0, code, err
    assert_includes out, "Skipped unsafe worktree path escape-worktree"
    assert_includes out, "Skipped unsafe hooks path klim-no-hooks-escape"
  ensure
    FileUtils.rm_f(worktree_link) if worktree_link
    FileUtils.rm_f(hooks_link) if hooks_link
  end

  def test_gc_no_hooks_under_glob_metacharacter_data_dir
    glob_config = AuditManager::Config.new(data_dir: File.join(@tmp_dir, "data[1]*?{x}"))
    glob_config.bootstrap!
    live = AuditManager::WorktreeManager.no_hooks_dir(glob_config.data_dir)
    assert_equal File.expand_path(glob_config.data_dir), File.dirname(live)
    assert_path_exists "#{live}.lock"

    orphan = Dir.mktmpdir("klim-no-hooks-", glob_config.data_dir)
    File.open("#{orphan}.lock", File::RDWR | File::CREAT, 0o600) { |f| f.flock(File::LOCK_EX) }

    summary = AuditManager::WorktreeGC.new(glob_config).run

    assert_equal [File.basename(orphan)], summary["removed_no_hooks"]
    assert_equal [File.basename(live)], summary["skipped_active_no_hooks"]
    assert Dir.exist?(live)
    refute_path_exists orphan
  ensure
    FileUtils.rm_f("#{orphan}.lock") if orphan
    FileUtils.rm_rf(orphan) if orphan
  end

  def test_gc_no_hooks_keeps_live_manager_dir
    @config.ensure_directories!
    live = AuditManager::WorktreeManager.no_hooks_dir(@config.data_dir)
    assert Dir.exist?(live)

    summary = AuditManager::WorktreeGC.new(@config).run

    assert_includes summary["skipped_active_no_hooks"], File.basename(live)
    assert_empty summary["removed_no_hooks"]
    assert Dir.exist?(live), "the live hooks dir must survive GC"
  end

  def test_gc_no_hooks_removes_stray_owner_lock_without_dir
    @config.ensure_directories!
    stray = File.join(@config.data_dir, "klim-no-hooks-stranded.lock")
    File.open(stray, File::RDWR | File::CREAT, 0o600) { |f| f.flock(File::LOCK_EX) }

    summary = AuditManager::WorktreeGC.new(@config).run

    assert_includes summary["removed_no_hooks"], File.basename(stray)
    refute_path_exists stray
  end

  def test_gc_no_hooks_keeps_held_stray_owner_lock
    @config.ensure_directories!
    stray = File.join(@config.data_dir, "klim-no-hooks-held.lock")
    File.open(stray, File::RDWR | File::CREAT, 0o600) do |f|
      assert f.flock(File::LOCK_EX | File::LOCK_NB)
      summary = AuditManager::WorktreeGC.new(@config).run
      refute_includes summary["removed_no_hooks"], File.basename(stray)
      assert_path_exists stray
    end
  ensure
    FileUtils.rm_f(stray) if stray
  end

  def test_gc_no_hooks_records_failed_no_hooks_when_removal_fails
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    old = Time.now - (AuditManager::WorktreeGC::NO_HOOKS_ORPHAN_GRACE_SECONDS + 60)
    File.utime(old, old, dir)
    name = File.basename(dir)

    # A failed removal must land in the dedicated failed_no_hooks key (strings),
    # never in the worktree-shaped failed key (name/job_id hashes).
    FileUtils.stub(:rm_rf, ->(*) {}) do
      summary = AuditManager::WorktreeGC.new(@config).run
      assert_equal [name], summary["failed_no_hooks"]
      assert_empty summary["failed"]
      assert_empty summary["removed_no_hooks"]
    end

    assert_path_exists dir
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def test_gc_cli_reports_no_hooks_removal_failure_with_exit_one
    @config.ensure_directories!
    dir = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    old = Time.now - (AuditManager::WorktreeGC::NO_HOOKS_ORPHAN_GRACE_SECONDS + 60)
    File.utime(old, old, dir)
    name = File.basename(dir)

    FileUtils.stub(:rm_rf, ->(*) {}) do
      code, out, err = run_cli(["gc", "--json"])
      assert_equal 1, code, err
      summary = JSON.parse(out)
      assert_equal [name], summary["failed_no_hooks"]
      assert_empty summary["failed"]

      code, out, err = run_cli(["gc"])
      assert_equal 1, code, err
      assert_includes out, "Failed to remove orphan hooks dir #{name}"
      assert_includes out, "failed_no_hooks=1"
    end

    assert_path_exists dir
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def test_gc_rejects_symlink_manifest_and_symlink_job_lock
    @config.ensure_directories!
    name = "symlinkmeta0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)

    outside_manifest = File.join(@tmp_dir, "outside.json")
    AuditManager::AtomicFile.write_json(outside_manifest, {
                                          "worktree_dir" => entry,
                                          "job_id" => "gc-sym-meta",
                                          "branch" => "klim/gc-sym-meta/20261224-120000-12345678",
                                          "repo_dir" => @repo_dir,
                                          "timestamp_tag" => "20261224-120000",
                                          "created_at" => "2026-12-24T12:00:00Z"
                                        })
    manifest_link = File.join(@config.worktree_meta_dir, "#{name}.json")
    File.symlink(outside_manifest, manifest_link)

    gc = AuditManager::WorktreeGC.new(@config)
    assert_nil gc.send(:read_meta, name, entry)
    summary = gc.run
    assert_includes summary["skipped_unknown"], name
    assert Dir.exist?(entry)

    FileUtils.rm_f(manifest_link)
    write_worktree_manifest(name, job_id: "gc-sym-lock", repo_dir: @repo_dir)
    job_lock_link = File.join(@config.job_locks_dir, "gc-sym-lock.lock")
    File.symlink(File.join(@tmp_dir, "missing-job.lock"), job_lock_link)
    begin
      summary = gc.run
      assert_equal([name], summary["skipped_active"].map { |i| i["name"] })
      assert Dir.exist?(entry)
    ensure
      FileUtils.rm_f(job_lock_link)
    end
  end

  def test_gc_invalid_utf8_manifest_does_not_abort_sweep_or_no_hooks_cleanup
    @config.ensure_directories!
    bad_name = "badutf80001"
    bad_entry = File.join(@config.worktrees_dir, bad_name)
    FileUtils.mkdir_p(bad_entry)
    bad_manifest = File.join(@config.worktree_meta_dir, "#{bad_name}.json")
    File.binwrite(bad_manifest,
                  "{\"job_id\":\"job1\",\"worktree_dir\":\"/tmp/\xFF\",\"repo_dir\":\"/tmp\"}\n".b)

    good_name = "goodutf80001"
    good_entry = File.join(@config.worktrees_dir, good_name)
    FileUtils.mkdir_p(good_entry)
    write_worktree_manifest(good_name, job_id: "gc-utf8-good", repo_dir: @repo_dir)
    orphan_hooks = Dir.mktmpdir("klim-no-hooks-", @config.data_dir)
    File.open("#{orphan_hooks}.lock", File::RDWR | File::CREAT, 0o600) { |f| f.flock(File::LOCK_EX) }

    gc = AuditManager::WorktreeGC.new(@config)
    assert_nil gc.send(:read_meta, bad_name, bad_entry)

    dry = gc.run(dry_run: true)
    assert_includes dry["skipped_unknown"], bad_name
    assert_includes dry["removed"].map { |i| i["name"] }, good_name
    assert_includes dry["removed_no_hooks"], File.basename(orphan_hooks)

    summary = gc.run
    assert_includes summary["skipped_unknown"], bad_name
    assert_includes summary["removed"].map { |i| i["name"] }, good_name
    assert_includes summary["removed_no_hooks"], File.basename(orphan_hooks)
    refute_path_exists good_entry
    refute_path_exists orphan_hooks
    assert Dir.exist?(bad_entry), "corrupt manifest must never authorize deleting its worktree"
    assert_path_exists bad_manifest
  end

  def test_gc_skips_oversized_manifest_without_deleting_worktree
    @config.ensure_directories!
    name = "oversizemeta001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    manifest_path = File.join(@config.worktree_meta_dir, "#{name}.json")
    File.write(manifest_path, JSON.generate(
                                {
                                  "job_id" => "gc-oversize", "worktree_dir" => entry, "repo_dir" => @repo_dir,
                                  "pad" => "x" * AuditManager::WorktreeGC::MAX_META_BYTES
                                }
                              ))

    gc = AuditManager::WorktreeGC.new(@config)
    assert_nil gc.send(:read_meta, name, entry)
    summary = gc.run
    assert_includes summary["skipped_unknown"], name
    assert Dir.exist?(entry), "oversized manifest must never authorize deleting its worktree"
    assert_path_exists manifest_path
  end

  def test_gc_invalid_utf8_filenames_are_skipped_scrubbed_and_never_deleted
    @config.ensure_directories!
    # ASCII-8BIT-forced names simulate LANG=C, where Dir.children tags
    # names as binary and valid_encoding? alone would let them through.
    bad_worktree_name = "bad\xFFworktree".dup.force_encoding(Encoding::ASCII_8BIT)
    bad_worktree = File.join(@config.worktrees_dir, bad_worktree_name)
    FileUtils.mkdir_p(bad_worktree)
    File.write(File.join(bad_worktree, "keep.txt"), "keep\n")

    bad_manifest_name = "bad\xFFmanifest.json".dup.force_encoding(Encoding::ASCII_8BIT)
    bad_manifest = File.join(@config.worktree_meta_dir, bad_manifest_name)
    File.write(bad_manifest, "{}\n")

    bad_data_name = "bad\xFFdata".dup.force_encoding(Encoding::ASCII_8BIT)
    bad_data_entry = File.join(@config.data_dir, bad_data_name)
    FileUtils.mkdir_p(bad_data_entry)

    summary = AuditManager::WorktreeGC.new(@config).run

    # JSON generation must not raise JSON::GeneratorError on the summary.
    parsed = JSON.parse(JSON.pretty_generate(summary))
    assert_includes parsed["skipped_unsafe"], "bad\uFFFDworktree"
    assert_includes parsed["skipped_unsafe"], "bad\uFFFDmanifest.json"
    assert_includes parsed["skipped_unsafe_no_hooks"], "bad\uFFFDdata"
    assert_empty summary["removed"]
    assert Dir.exist?(bad_worktree)
    assert_path_exists File.join(bad_worktree, "keep.txt")
    assert_path_exists bad_manifest
    assert Dir.exist?(bad_data_entry)
  end

  def test_gc_skips_pruning_when_job_lock_is_claimed_after_initial_probe
    @config.ensure_directories!
    name = "racelock0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    write_worktree_manifest(name, job_id: "gc-race-job", repo_dir: @repo_dir)

    gc = AuditManager::WorktreeGC.new(@config)
    inspector = gc.instance_variable_get(:@inspector)
    lock_path = File.join(@config.job_locks_dir, "gc-race-job.lock")
    locked = Queue.new
    release = Queue.new
    holder = nil
    begin
      # Simulate Runner acquiring the job lock between job_running? and pruning.
      inspector.stub(:job_running?, lambda { |_job_id|
        holder = Thread.new do
          File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |f|
            locked << f.flock(File::LOCK_EX | File::LOCK_NB)
            release.pop
          ensure
            f.flock(File::LOCK_UN)
          end
        end
        assert locked.pop
        false
      }) do
        summary = gc.run
        assert_equal([name], summary["skipped_active"].map { |i| i["name"] })
        assert_empty summary["removed"]
      end
      assert Dir.exist?(entry)
    ensure
      release << true
      holder&.join
    end
  end

  def test_gc_removes_stale_worktrees_and_preserves_active_locked_runs
    original_capture = AuditManager::ProcessRunner.method(:capture)
    failing_commit = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        ["", "simulated hook failure\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    manager = AuditManager::WorktreeManager.new(@config)
    AuditManager::ProcessRunner.stub(:capture, failing_commit) do
      assert_raises(AuditManager::WorktreeFinalizeError) do
        manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gc-stale-job", timestamp_tag: "20261222-120000") do |wt|
          File.write(File.join(wt[:path], "stale.txt"), "changed\n")
        end
      end
    end
    assert_equal 1, Dir.children(@config.worktrees_dir).size
    stale_name = Dir.children(@config.worktrees_dir).first
    stale_branch = JSON.parse(File.read(File.join(@config.worktree_meta_dir, "#{stale_name}.json")))["branch"]

    File.open(File.join(@config.job_locks_dir, "gc-active-job.lock"), File::RDWR | File::CREAT, 0o600) do |active_lock|
      assert active_lock.flock(File::LOCK_EX | File::LOCK_NB)
      AuditManager::ProcessRunner.stub(:capture, failing_commit) do
        assert_raises(AuditManager::WorktreeFinalizeError) do
          manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gc-active-job", timestamp_tag: "20261222-130000") do |wt|
            File.write(File.join(wt[:path], "active.txt"), "changed\n")
          end
        end
      end
      active_name = Dir.children(@config.worktrees_dir).find { |n| n != stale_name }
      refute_nil active_name, "expected a worktree for the active locked job"

      code, out, err = run_cli(["gc", "--dry-run", "--json"])
      assert_equal 0, code, err
      preview = JSON.parse(out)
      assert_equal true, preview["dry_run"]
      assert_equal([stale_name], preview["removed"].map { |i| i["name"] })
      assert_equal([active_name], preview["skipped_active"].map { |i| i["name"] })
      assert Dir.exist?(File.join(@config.worktrees_dir, stale_name))

      code, out, err = run_cli(["gc", "--json"])
      assert_equal 0, code, err
      summary = JSON.parse(out)
      assert_equal([stale_name], summary["removed"].map { |i| i["name"] })
      assert_equal([active_name], summary["skipped_active"].map { |i| i["name"] })
      refute Dir.exist?(File.join(@config.worktrees_dir, stale_name))
      refute_path_exists File.join(@config.worktree_meta_dir, "#{stale_name}.json")
      assert Dir.exist?(File.join(@config.worktrees_dir, active_name))
      assert_path_exists File.join(@config.worktree_meta_dir, "#{active_name}.json")
    end

    branches, _err, st = Open3.capture3("git", "branch", "--list", stale_branch, chdir: @repo_dir)
    assert_predicate st, :success?
    refute_empty branches.strip, "GC must preserve the klim branch with agent changes"
  end

  def test_gc_skips_unsafe_and_unknown_worktree_entries
    outside = File.join(@tmp_dir, "outside-target")
    FileUtils.mkdir_p(outside)
    FileUtils.touch(File.join(outside, "keep.txt"))
    File.symlink(outside, File.join(@config.worktrees_dir, "escape-link"))
    FileUtils.mkdir_p(File.join(@config.worktrees_dir, "legacy-unknown"))

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal ["escape-link"], summary["skipped_unsafe"]
    assert_equal ["legacy-unknown"], summary["skipped_unknown"]
    assert_path_exists File.join(outside, "keep.txt")
    assert Dir.exist?(File.join(@config.worktrees_dir, "legacy-unknown"))
  end

  def test_gc_preserves_manifest_and_reports_failure_when_removal_fails
    name = "failstale0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    File.write(File.join(entry, "change.txt"), "uncommitted\n")
    manifest_path = write_worktree_manifest(name, job_id: "gc-fail-job", repo_dir: @repo_dir)

    noop_rm_rf = ->(_path) {}
    FileUtils.stub(:rm_rf, noop_rm_rf) do
      code, out, err = run_cli(["gc"])
      assert_equal 1, code, err
      assert_includes out, "Failed to remove stale worktree #{name}"
      assert_includes out, "failed=1"
    end

    assert Dir.exist?(entry)
    assert_path_exists manifest_path

    FileUtils.stub(:rm_rf, noop_rm_rf) do
      code, out, err = run_cli(["gc", "--json"])
      assert_equal 1, code, err
      summary = JSON.parse(out)
      assert_equal [{ "name" => name, "job_id" => "gc-fail-job" }], summary["failed"]
      assert_empty summary["removed"]
      assert_empty summary["pruned_repos"]
    end
  end

  def test_gc_removes_orphan_manifests_only_when_worktree_dir_is_gone
    name = "orphan0001"
    manifest_path = write_worktree_manifest(name, job_id: "orphan-job", repo_dir: @repo_dir)
    non_json = File.join(@config.worktree_meta_dir, "notes.txt")
    File.write(non_json, "keep\n")
    outside = File.join(@tmp_dir, "outside.json")
    File.write(outside, "{}")
    symlink_manifest = File.join(@config.worktree_meta_dir, "linked.json")
    File.symlink(outside, symlink_manifest)

    code, out, err = run_cli(["gc", "--dry-run", "--json"])
    assert_equal 0, code, err
    preview = JSON.parse(out)
    assert_equal [name], preview["removed_manifests"]
    assert_path_exists manifest_path

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal [name], summary["removed_manifests"]
    refute_path_exists manifest_path
    assert_path_exists non_json
    assert_path_exists outside
    assert File.symlink?(symlink_manifest)
  end

  def test_gc_removes_stale_worktree_created_through_symlinked_data_dir
    link_dir = File.join(@tmp_dir, "data-link")
    File.symlink(@data_dir, link_dir)
    linked_config = AuditManager::Config.new(data_dir: link_dir)

    original_capture = AuditManager::ProcessRunner.method(:capture)
    failing_commit = lambda do |*args, **kwargs|
      if args[0] == "git" && args.include?("commit")
        ["", "simulated hook failure\n", AuditManager::ProcessRunner::ResultStatus.new(1)]
      else
        original_capture.call(*args, **kwargs)
      end
    end

    AuditManager::ProcessRunner.stub(:capture, failing_commit) do
      assert_raises(AuditManager::WorktreeFinalizeError) do
        AuditManager::WorktreeManager.new(linked_config).with_isolated_worktree(
          repo_dir: @repo_dir, job_id: "gc-symlink-job", timestamp_tag: "20261222-120000"
        ) { |wt| File.write(File.join(wt[:path], "symlinked.txt"), "changed\n") }
      end
    end

    name = Dir.children(@config.worktrees_dir).first
    refute_nil name, "expected preserved worktree from symlinked data dir"
    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal([name], summary["removed"].map { |item| item["name"] })
    refute Dir.exist?(File.join(@config.worktrees_dir, name))
    refute_path_exists File.join(@config.worktree_meta_dir, "#{name}.json")
  end

  def test_gc_does_not_report_pruned_repo_when_repo_dir_missing
    name = "missingrepo0001"
    entry = File.join(@config.worktrees_dir, name)
    FileUtils.mkdir_p(entry)
    manifest_path = write_worktree_manifest(name, job_id: "gc-missing-repo-job", repo_dir: File.join(@tmp_dir, "gone-repo"))

    code, out, err = run_cli(["gc", "--json"])
    assert_equal 0, code, err
    summary = JSON.parse(out)
    assert_equal([name], summary["removed"].map { |item| item["name"] })
    assert_empty summary["pruned_repos"]
    refute Dir.exist?(entry)
    refute_path_exists manifest_path
  end

  def test_worktree_write_fails_fast_on_core_bare_repository
    _out, err, st = Open3.capture3("git", "config", "--local", "core.bare", "true", chdir: @repo_dir)
    assert_predicate st, :success?, err

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "bare-job", "name" => "Bare Job", "enabled" => true,
                 "repo_dir" => @repo_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > bare_file.txt\n", creating: true)

    rec = AuditManager::Runner.new(config: @config).run_job("bare-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "core.bare=true"
    assert_includes report, "git config --local core.bare false"
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_worktree_write_rejects_genuine_bare_repository_without_modifying_config
    bare_dir = File.join(@tmp_dir, "bare.git")
    _out, err, st = Open3.capture3("git", "init", "--bare", bare_dir)
    assert_predicate st, :success?, err

    store = AuditManager::JobStore.new(@config)
    store.save({ "id" => "genuine-bare-job", "name" => "Genuine Bare", "enabled" => true,
                 "repo_dir" => bare_dir, "source_type" => "inline", "timeout_sec" => 60,
                 "workspace_mode" => "worktree_write" },
               inline_script: "#!/usr/bin/env bash\necho changed > bare_file.txt\n", creating: true)

    config_before = File.read(File.join(bare_dir, "config"))
    rec = AuditManager::Runner.new(config: @config).run_job("genuine-bare-job")
    assert_equal "error", rec["status"]
    report = File.read(rec["report_file"])
    assert_includes report, "bare Git repository"
    assert_includes report, "repo_dir"
    assert_includes report, "working tree"
    refute_includes report, "git config --local core.bare false"
    assert_equal config_before, File.read(File.join(bare_dir, "config"))
  end

  def test_worktree_commit_ignores_repository_gpg_signing_config
    signer = File.join(@tmp_dir, "broken-gpg.sh")
    File.write(signer, "#!/bin/sh\necho 'gpg failed to sign the data' >&2\nexit 1\n")
    File.chmod(0o755, signer)
    _out, err, st = Open3.capture3("git", "config", "gpg.program", signer, chdir: @repo_dir)
    assert_predicate st, :success?, err
    _out, err, st = Open3.capture3("git", "config", "commit.gpgsign", "true", chdir: @repo_dir)
    assert_predicate st, :success?, err

    manager = AuditManager::WorktreeManager.new(@config)
    result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "gpg-job", timestamp_tag: "20261221-190000") do |wt|
      File.write(File.join(wt[:path], "signed_anyway.txt"), "committed\n")
    end

    assert_match(%r{\Aklim/gpg-job/20261221-190000-[0-9a-f]{8}\z}, result["branch"])
    assert_equal ["signed_anyway.txt"], result["changed_files"]

    files_out, err, st = Open3.capture3("git", "ls-tree", "-r", "--name-only", result["branch"], chdir: @repo_dir)
    assert_predicate st, :success?, err
    assert_includes files_out, "signed_anyway.txt"
    refute_path_exists File.join(@repo_dir, "signed_anyway.txt")
    assert_empty Dir.children(@config.worktrees_dir)
  end

  def test_worktree_manager_cleanup_surfaces_permission_and_out_of_path_failures
    wm = AuditManager::WorktreeManager.new(@config)
    @config.ensure_directories!

    outside = File.join(@tmp_dir, "outside-worktree")
    FileUtils.mkdir_p(outside)
    err = assert_raises(AuditManager::CleanupError) do
      wm.send(:cleanup_worktree!, @repo_dir, outside, "klim/any/branch", keep_branch: false)
    end
    assert_includes err.message, "outside"
    assert Dir.exist?(outside)

    inside = File.join(@config.worktrees_dir, "probe")
    FileUtils.mkdir_p(inside)
    boom = Errno::EACCES.new(inside)
    AuditManager::ProcessRunner.stub(:capture, ->(*_args, **_kwargs) { raise boom }) do
      err2 = assert_raises(AuditManager::CleanupError) do
        wm.send(:cleanup_worktree!, @repo_dir, inside, "klim/any/branch", keep_branch: false)
      end
      assert_includes err2.message, "EACCES"
    end

    failure = AuditManager::CleanupError.new("cleanup exploded")
    wm.stub(:cleanup_worktree!, ->(*) { raise failure }) do
      _out, err3_log = capture_io do
        err3 = assert_raises(AuditManager::CleanupError) do
          wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-probe", timestamp_tag: "20261217-120000") { |_wt| nil }
        end
        assert_includes err3.message, "cleanup exploded"
      end
      assert_includes err3_log, "cleanup exploded"
    end
  end

  def test_worktree_cleanup_preserves_manifest_when_directory_removal_fails
    wm = AuditManager::WorktreeManager.new(@config)
    worktree_path = nil
    manifest_path = nil
    original_within_check = wm.method(:ensure_within_worktrees_dir!)
    # Fail only after the worktree directory exists, forcing cleanup down its
    # rm_rf fallback; stubbing rm_rf to a no-op leaves the directory in place.
    fail_when_present = lambda do |path|
      raise AuditManager::ValidationError, "simulated symlink mismatch" if File.exist?(path)

      original_within_check.call(path)
    end

    FileUtils.stub(:rm_rf, ->(*_args, **_kwargs) {}) do
      wm.stub(:ensure_within_worktrees_dir!, fail_when_present) do
        err = nil
        _out, err_log = capture_io do
          err = assert_raises(AuditManager::CleanupError) do
            wm.with_isolated_worktree(repo_dir: @repo_dir, job_id: "cleanup-manifest", timestamp_tag: "20261222-120000") do |wt|
              worktree_path = wt[:path]
              manifest_path = File.join(@config.worktree_meta_dir, "#{File.basename(worktree_path)}.json")
              File.write(File.join(worktree_path, "keep.txt"), "x\n")
            end
          end
        end
        assert_includes err.message, File.basename(worktree_path)
        assert_includes err.message, "still exists"
        assert_includes err_log, "still exists"
        assert Dir.exist?(worktree_path), "worktree directory must remain when removal fails"
        assert_path_exists manifest_path
        assert_equal 1, Dir.children(@config.worktree_meta_dir).size
      end
    end
  end

  def test_worktree_dry_run_skips_repo_inspection_and_real_identifiers
    commit = Open3.capture3("git", "rev-parse", "--short", "HEAD", chdir: @repo_dir).first.strip
    jobs = [{
      "id" => "wt-dry-job", "name" => "WT Dry", "enabled" => true,
      "repo_dir" => @repo_dir, "source_type" => "prompt",
      "workspace_mode" => "worktree_write", "agent_type" => "codex",
      "audit_prompt" => "hi", "timeout_sec" => 30
    }]
    File.write(@config.jobs_file, JSON.pretty_generate(jobs))

    ENV["AUDIT_DRY_RUN"] = "1"
    begin
      result = AuditManager::GitInspector.stub(:inspect_repo, ->(*) { raise "inspect_repo must be skipped in dry-run" }) do
        AuditManager::Runner.new(config: @config).run_job("wt-dry-job")
      end
    ensure
      ENV.delete("AUDIT_DRY_RUN")
    end
    assert_equal "ok", result["status"]
    report = File.read(result["report_file"])
    refute_includes report, @repo_dir
    refute_includes report, commit
    assert_includes report, "Dry-Run Report"
  end

  def test_canonical_candidate_and_canonical_path_resolution_semantics
    real_parent = File.join(@tmp_dir, "real-parent")
    FileUtils.mkdir_p(real_parent)
    link_parent = File.join(@tmp_dir, "link-parent")
    File.symlink(real_parent, link_parent)

    # Parent-only resolution: a symlinked parent resolves, the leaf does not.
    candidate = AuditManager::WorktreeManager.canonical_candidate(File.join(link_parent, "new-dir"))
    assert_equal File.join(File.realpath(real_parent), "new-dir"), candidate

    leaf_link = File.join(real_parent, "leaf-link")
    File.symlink(real_parent, leaf_link)
    assert_equal File.join(File.realpath(real_parent), "leaf-link"),
                 AuditManager::WorktreeManager.canonical_candidate(leaf_link),
                 "canonical_candidate must leave a symlinked leaf unresolved"

    # Full-realpath resolution resolves the leaf too (Runner/ChainRunner use).
    assert_equal File.realpath(real_parent), AuditManager::WorktreeManager.canonical_path(leaf_link)

    # Nonexistent parents/paths fall back to the expanded path.
    missing = File.join(@tmp_dir, "no-such-dir", "child")
    assert_equal File.expand_path(missing), AuditManager::WorktreeManager.canonical_candidate(missing)
    assert_equal File.expand_path(missing), AuditManager::WorktreeManager.canonical_path(missing)
  end

  def test_gc_sweeps_incomplete_chain_runs_only_after_grace_period
    chain_store = AuditManager::ChainStore.new(@config)
    runs_dir = chain_store.runs_dir("gc-chain")
    incomplete = File.join(runs_dir, "20261226-201717-c1d84d")
    completed = File.join(runs_dir, "20261226-201718-deadbeef")
    symlinked = File.join(runs_dir, "20261226-201719-cafebabe")
    FileUtils.mkdir_p(incomplete)
    FileUtils.mkdir_p(completed)
    File.write(File.join(completed, "manifest.json"), JSON.generate({ "status" => "ok" }))
    File.symlink(incomplete, symlinked)

    gc = AuditManager::WorktreeGC.new(@config)
    fresh_dry = gc.run(dry_run: true)
    assert_empty fresh_dry["removed_incomplete_runs"]
    assert_path_exists incomplete

    fresh = gc.run
    assert_empty fresh["removed_incomplete_runs"]
    assert_path_exists incomplete

    old = Time.now - (AuditManager::WorktreeGC::INCOMPLETE_RUN_GRACE_SECONDS + 60)
    File.utime(old, old, incomplete)
    dry = gc.run(dry_run: true)
    assert_equal ["gc-chain/20261226-201717-c1d84d"], dry["removed_incomplete_runs"]
    assert_path_exists incomplete

    # A held chain lock must protect even an old incomplete run dir.
    lock_path = File.join(@config.chain_locks_dir, "gc-chain.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      assert_empty gc.run["removed_incomplete_runs"]
      assert_path_exists incomplete
    end

    summary = gc.run
    assert_equal ["gc-chain/20261226-201717-c1d84d"], summary["removed_incomplete_runs"]
    refute_includes summary["removed_incomplete_runs"], "gc-chain/20261226-201719-cafebabe"
    refute_path_exists incomplete
    assert_path_exists completed
    assert_path_exists File.join(completed, "manifest.json")

    FileUtils.rm_f(File.join(completed, "manifest.json"))
    File.utime(old, old, completed)
    code, out, _err = run_cli(["gc"])
    assert_equal 0, code
    assert_includes out, "Removed incomplete chain run gc-chain/20261226-201718-deadbeef"
    refute_path_exists completed
  end

  def test_fetch_origin_opt_in_runs_inert_fetch_and_fails_with_hint
    manager = AuditManager::WorktreeManager.new(@config)
    original_capture = AuditManager::ProcessRunner.method(:capture)
    fetch_calls = []
    spy = lambda do |*args, **kwargs|
      fetch_calls << [args, kwargs] if args.include?("fetch")
      original_capture.call(*args, **kwargs)
    end

    # Opt-in off: no fetch at all.
    AuditManager::ProcessRunner.stub(:capture, spy) do
      manager.fetch_origin!(@repo_dir)
    end
    assert_empty fetch_calls

    # Opt-in on: one inert `git fetch --prune origin` with fixed remote name.
    ENV["KLIM_FETCH_BEFORE_RUN"] = "1"
    fetch_success = lambda do |*args, **kwargs|
      if args.include?("fetch")
        fetch_calls << [args, kwargs]
        ["", "", AuditManager::ProcessRunner::ResultStatus.new(0)]
      else
        original_capture.call(*args, **kwargs)
      end
    end
    AuditManager::ProcessRunner.stub(:capture, fetch_success) do
      manager.fetch_origin!(@repo_dir)
    end
    assert_equal 1, fetch_calls.size
    args, kwargs = fetch_calls.first
    assert_equal "git", args.first
    assert_includes args, "fetch"
    assert_includes args, "--prune"
    assert_includes args, "origin"
    assert_includes args, "-c"
    assert_includes args, "credential.helper="
    assert_includes args, "core.askPass="
    assert_includes args, "protocol.ext.allow=never"
    assert_includes args, "core.hooksPath=#{AuditManager::WorktreeManager.no_hooks_dir(@config.data_dir)}"
    assert_kind_of Hash, kwargs[:env]
    assert kwargs[:env].key?("GIT_CONFIG_COUNT")
    assert_equal "0", kwargs[:env]["GIT_TERMINAL_PROMPT"]

    failure = lambda do |*f_args, **f_kwargs|
      if f_args.include?("fetch")
        ["", "fatal: could not read from remote repository\n", AuditManager::ProcessRunner::ResultStatus.new(128)]
      else
        original_capture.call(*f_args, **f_kwargs)
      end
    end
    err = AuditManager::ProcessRunner.stub(:capture, failure) do
      assert_raises(AuditManager::ValidationError) { manager.fetch_origin!(@repo_dir) }
    end
    assert_includes err.message, "Cannot fetch origin"
    assert_includes err.message, "KLIM_FETCH_BEFORE_RUN"
  end

  def test_fetch_origin_fails_closed_on_repo_local_exec_config
    ENV["KLIM_FETCH_BEFORE_RUN"] = "1"
    manager = AuditManager::WorktreeManager.new(@config)
    git_env = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(@tmp_dir, ".empty-gitconfig")
    }
    setups = {
      "ext_url" => lambda { |repo, marker|
        Open3.capture3(git_env, "git", "-C", repo, "config", "protocol.ext.allow", "always")
        Open3.capture3(git_env, "git", "-C", repo, "remote", "add", "origin", "ext::touch #{marker}")
      },
      "insteadof_ext" => lambda { |repo, marker|
        Open3.capture3(git_env, "git", "-C", repo, "config", "protocol.ext.allow", "always")
        Open3.capture3(git_env, "git", "-C", repo, "config", "url.ext::touch #{marker} #.insteadOf", "https://example.invalid/")
        Open3.capture3(git_env, "git", "-C", repo, "remote", "add", "origin", "https://example.invalid/repo.git")
      },
      "uploadpack" => lambda { |repo, marker|
        bare = File.join(File.dirname(repo), "bare.git")
        Open3.capture3(git_env, "git", "init", "--bare", bare)
        Open3.capture3(git_env, "git", "-C", repo, "remote", "add", "origin", bare)
        Open3.capture3(git_env, "git", "-C", repo, "config", "remote.origin.uploadpack", "touch #{marker} #")
      },
      "ssh_command" => lambda { |repo, marker|
        Open3.capture3(git_env, "git", "-C", repo, "remote", "add", "origin", "ssh://git@example.invalid/repo.git")
        Open3.capture3(git_env, "git", "-C", repo, "config", "core.sshCommand", "touch #{marker} #")
      }
    }

    setups.each do |label, setup|
      case_dir = File.join(@tmp_dir, "fetch_#{label}")
      repo = File.join(case_dir, "repo")
      marker = File.join(case_dir, "marker")
      FileUtils.mkdir_p(repo)
      init_temp_git_repo(repo)
      setup.call(repo, marker)

      err = assert_raises(AuditManager::ValidationError, "expected #{label} to be rejected") do
        manager.fetch_origin!(repo)
      end
      refute_path_exists marker, "#{label} must not execute repo-local commands"
      assert_includes err.message, "Cannot fetch origin"
      assert_includes err.message, "KLIM_FETCH_BEFORE_RUN"
    end
  end

  def test_autocommit_disabled_preserves_dirty_worktree_and_branch
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    ENV["KLIM_AUTOCOMMIT"] = "0"
    manager = AuditManager::WorktreeManager.new(@config)
    _out, warning = capture_io do
      @result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "no-autocommit-job",
                                               timestamp_tag: "20261229-100000") do |wt|
        File.write(File.join(wt[:path], "leftover.txt"), "uncommitted\n")
      end
    end
    result = @result
    assert_equal true, result["autocommit_skipped"]
    assert_equal true, result["preserve_worktree"]
    assert_equal true, result["kept_branch"]
    assert_path_exists File.join(result["worktree_dir"], "leftover.txt")
    assert_includes warning, "KLIM_AUTOCOMMIT=0"

    status_out, = Open3.capture3("git", "status", "--porcelain", chdir: result["worktree_dir"])
    assert_includes status_out, "leftover.txt"
    head_out, = Open3.capture3("git", "rev-parse", "HEAD", chdir: @repo_dir)
    branch_head, = Open3.capture3("git", "rev-parse", result["branch"], chdir: @repo_dir)
    assert_equal head_out.strip, branch_head.strip, "no commit should have been created on the isolated branch"

    # Agent-made commits are still summarized even when autocommit is off.
    agent_result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "no-autocommit-agent-job",
                                                  timestamp_tag: "20261229-100100") do |wt|
      File.write(File.join(wt[:path], "agent_committed.txt"), "committed\n")
      Open3.capture3("git", "add", "agent_committed.txt", chdir: wt[:path])
      Open3.capture3("git", "-c", "user.name=Test User", "-c", "user.email=test@example.local",
                     "commit", "-m", "agent commit", chdir: wt[:path])
      File.write(File.join(wt[:path], "still_leftover.txt"), "leftover\n")
    end
    assert_equal true, agent_result["autocommit_skipped"]
    assert_equal ["agent_committed.txt"], agent_result["changed_files"]
    assert_includes agent_result["diff_stat"], "agent_committed.txt"
  end

  def test_run_hooks_opt_in_runs_repo_pre_commit_hook_and_omits_no_verify
    skip "sh hook scripts are not applicable on Windows" if AuditManager::Platform.windows?

    marker = File.join(@tmp_dir, "pre-commit-opt-in.marker")
    hook = File.join(@repo_dir, ".git", "hooks", "pre-commit")
    File.write(hook, "#!/bin/sh\ntouch \"#{marker}\"\n")
    File.chmod(0o755, hook)

    ENV["KLIM_RUN_HOOKS"] = "1"
    original_capture = AuditManager::ProcessRunner.method(:capture)
    commit_args = nil
    spy = lambda do |*args, **kwargs|
      commit_args = args if args.include?("commit")
      original_capture.call(*args, **kwargs)
    end
    result = AuditManager::ProcessRunner.stub(:capture, spy) do
      AuditManager::WorktreeManager.new(@config).with_isolated_worktree(
        repo_dir: @repo_dir, job_id: "hooks-opt-in-job", timestamp_tag: "20261229-110000"
      ) do |wt|
        File.write(File.join(wt[:path], "hooked.txt"), "hooked\n")
      end
    end
    assert_equal ["hooked.txt"], result["changed_files"]
    refute_includes commit_args, "--no-verify"
    refute_includes commit_args, "core.hooksPath="
    assert_includes commit_args, "-c"
    assert_includes commit_args, "commit.gpgsign=false"
    assert_path_exists marker
  end

  def test_cleanup_preserved_worktree_and_delete_klim_branch_guards
    manager = AuditManager::WorktreeManager.new(@config)

    assert_raises(AuditManager::ValidationError) do
      manager.cleanup_preserved_worktree!(@repo_dir, File.join(@tmp_dir, "outside-worktree"))
    end
    assert_raises(AuditManager::ValidationError) do
      manager.delete_klim_branch!(@repo_dir, "main")
    end

    ENV["KLIM_AUTOCOMMIT"] = "0"
    _stdout, warning = capture_io do
      @preserved_result = manager.with_isolated_worktree(repo_dir: @repo_dir, job_id: "guard-job", timestamp_tag: "20261229-120000") do |wt|
        File.write(File.join(wt[:path], "leftover.txt"), "keep\n")
      end
    end
    assert_includes warning, "KLIM_AUTOCOMMIT=0"
    preserved_result = @preserved_result

    assert manager.cleanup_preserved_worktree!(@repo_dir, preserved_result["worktree_dir"])
    refute_path_exists preserved_result["worktree_dir"]
    refute_path_exists File.join(@config.worktree_meta_dir, "#{File.basename(preserved_result["worktree_dir"])}.json")
    assert manager.delete_klim_branch!(@repo_dir, preserved_result["branch"])
    _out, _err, st = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{preserved_result["branch"]}", chdir: @repo_dir)
    refute_predicate st, :success?
  end

  private

  def write_worktree_manifest(name, job_id:, repo_dir:)
    entry = File.join(@config.worktrees_dir, name)
    path = File.join(@config.worktree_meta_dir, "#{name}.json")
    AuditManager::AtomicFile.write_json(path, {
                                          "worktree_dir" => entry,
                                          "job_id" => job_id,
                                          "branch" => "klim/#{job_id}/20261222-120000-abcd",
                                          "repo_dir" => repo_dir,
                                          "timestamp_tag" => "20261222-120000",
                                          "created_at" => "2026-12-22T12:00:00Z"
                                        })
    path
  end
end
