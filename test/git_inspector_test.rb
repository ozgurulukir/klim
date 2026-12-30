# frozen_string_literal: true

require_relative "test_helper"

class GitInspectorTest < AuditManagerTestCase
  def test_repo_inspect_rejects_ancestors_but_allows_configured_roots_and_descendants
    parent = File.join(@tmp_dir, "parent")
    nested_repo = File.join(parent, "repo")
    sibling = File.join(@tmp_dir, "sibling")
    FileUtils.mkdir_p(nested_repo)
    FileUtils.mkdir_p(sibling)
    init_temp_git_repo(nested_repo)
    init_temp_git_repo(parent)
    init_temp_git_repo(sibling)
    create_sample_job("nested-repo-job", repo_dir: nested_repo)

    post "/api/repo-inspect", { "path" => parent }
    assert_equal 403, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]

    post "/api/repo-inspect", { "path" => sibling }
    assert_equal 403, last_response.status

    post "/api/repo-inspect", { "path" => nested_repo }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]

    descendant = File.join(nested_repo, "subdir")
    FileUtils.mkdir_p(descendant)
    post "/api/repo-inspect", { "path" => descendant }
    assert_equal 200, last_response.status

    # A sibling directory sharing a string prefix with the root must not be
    # mistaken for a descendant.
    prefix_sibling = "#{nested_repo}-other"
    FileUtils.mkdir_p(prefix_sibling)
    post "/api/repo-inspect", { "path" => prefix_sibling }
    assert_equal 403, last_response.status
  end

  def test_git_inspector_smoke_on_temp_repo
    info = AuditManager::GitInspector.inspect_detailed(@repo_dir)
    assert_equal true, info["exists"]
    assert_equal true, info["is_git_repo"]
    assert_equal File.expand_path(@repo_dir), info["path"]
    refute_empty info["branch"].to_s
    assert_equal "Initial commit", info["commit"]["message"]

    assert_includes AuditManager::GitInspector.discover_local_repos(roots: [@tmp_dir]), File.expand_path(@repo_dir)
  end

  def test_git_inspector_inspect_detailed_avoids_redundant_probes
    # Warm the git version cache so we count only per-inspection subprocesses.
    assert_predicate AuditManager::GitInspector, :git_supports_env_config?

    calls = []
    orig_capture = AuditManager::ProcessRunner.method(:capture)
    spy = lambda do |*args, **kwargs|
      calls << args
      orig_capture.call(*args, **kwargs)
    end

    info = AuditManager::ProcessRunner.stub(:capture, spy) do
      AuditManager::GitInspector.inspect_detailed(@repo_dir)
    end

    assert_equal true, info["is_git_repo"]
    assert_equal(1, calls.count { |a| a.include?("config") && a.include?("--list") })
    assert_equal(1, calls.count { |a| a.include?("--is-inside-work-tree") })
    assert_operator calls.size, :<=, 6, "unexpected subprocess count: #{calls.inspect}"
  end

  def test_default_branch_and_default_base_ref_resolution
    assert_nil AuditManager::GitInspector.default_info["default_branch"]

    env = AuditManager::GitInspector.inert_git_env(chdir: @repo_dir)
    # Local branch only (no origin/HEAD): falls back to local HEAD branch.
    local_branch = `git -C #{@repo_dir} rev-parse --abbrev-ref HEAD`.strip
    assert_equal local_branch, AuditManager::GitInspector.default_branch(@repo_dir, env: env)
    assert_equal local_branch, AuditManager::GitInspector.default_base_ref(@repo_dir, env: env)
    assert_equal local_branch, AuditManager::GitInspector.inspect_repo(@repo_dir)["default_branch"]
    assert_equal local_branch, AuditManager::GitInspector.inspect_detailed(@repo_dir)["default_branch"]

    # origin/HEAD points at a remote-tracking ref that exists locally.
    first_commit = `git -C #{@repo_dir} rev-parse HEAD`.strip
    `git -C #{@repo_dir} update-ref refs/remotes/origin/main #{first_commit}`
    `git -C #{@repo_dir} symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main`
    assert_equal "main", AuditManager::GitInspector.default_branch(@repo_dir, env: env)
    assert_equal "origin/main", AuditManager::GitInspector.default_base_ref(@repo_dir, env: env)
    assert_equal "main", AuditManager::GitInspector.inspect_detailed(@repo_dir)["default_branch"]
    assert_equal "origin/main", AuditManager::WorktreeManager.default_base_ref(@repo_dir)

    # origin/HEAD exists but its remote-tracking ref is missing: HEAD fallback.
    `git -C #{@repo_dir} update-ref -d refs/remotes/origin/main`
    assert_equal "main", AuditManager::GitInspector.default_branch(@repo_dir, env: env)
    assert_equal "HEAD", AuditManager::GitInspector.default_base_ref(@repo_dir, env: env)

    # Without origin/HEAD, the local HEAD branch becomes the default branch.
    `git -C #{@repo_dir} symbolic-ref --delete refs/remotes/origin/HEAD`
    assert_equal local_branch, AuditManager::GitInspector.default_branch(@repo_dir, env: env)
    assert_equal local_branch, AuditManager::GitInspector.default_base_ref(@repo_dir, env: env)

    # Detached HEAD: default_branch is nil and base falls back to HEAD.
    `git -C #{@repo_dir} update-ref --no-deref HEAD #{first_commit}`
    assert_nil AuditManager::GitInspector.default_branch(@repo_dir, env: env)
    assert_equal "HEAD", AuditManager::GitInspector.default_base_ref(@repo_dir, env: env)
  end

  def test_git_inspector_ignores_parent_git_dir_env_leak
    repo_a = File.join(@tmp_dir, "repo-a")
    repo_b = File.join(@tmp_dir, "repo-b")
    FileUtils.mkdir_p([repo_a, repo_b])
    init_temp_git_repo(repo_a)
    init_temp_git_repo(repo_b)

    File.write(File.join(repo_b, "b.txt"), "repo b change\n")
    Open3.capture3("git", "add", "b.txt", chdir: repo_b)
    Open3.capture3("git", "commit", "-m", "Commit only in repo B", chdir: repo_b)

    saved_git_dir = ENV.key?("GIT_DIR") ? ENV["GIT_DIR"] : :__missing__
    saved_work_tree = ENV.key?("GIT_WORK_TREE") ? ENV["GIT_WORK_TREE"] : :__missing__
    ENV["GIT_DIR"] = File.join(repo_a, ".git")
    ENV["GIT_WORK_TREE"] = repo_a

    begin
      info = AuditManager::GitInspector.inspect_repo(repo_b)
      assert_equal "Commit only in repo B", info.dig("commit", "message")
      refute info["dirty_tree"]
    ensure
      saved_git_dir == :__missing__ ? ENV.delete("GIT_DIR") : ENV["GIT_DIR"] = saved_git_dir
      saved_work_tree == :__missing__ ? ENV.delete("GIT_WORK_TREE") : ENV["GIT_WORK_TREE"] = saved_work_tree
    end
  end

  def test_repo_inspect_allows_discovered_local_repo_without_job
    # The job form's quick-pick dropdown lists GitInspector.discover_local_repos
    # results, so a repo offered there must verify even before any job references
    # it. discover_local_repos scans Platform home-based roots (~/Projects ...),
    # so point HOME at the temp workspace to make the fixture discoverable.
    fake_home = File.join(@tmp_dir, "home")
    picked_repo = File.join(fake_home, "Projects", "picked-repo")
    FileUtils.mkdir_p(picked_repo)
    init_temp_git_repo(picked_repo)

    # Steer Platform.resolve_home via HOME on purpose (Dir.home would bypass it);
    # the RuboCop disable covers only this intentional env override.
    saved_home = ENV.fetch("HOME", nil) # rubocop:disable Style/EnvHome
    ENV["HOME"] = fake_home
    begin
      assert_includes AuditManager::GitInspector.discover_local_repos, File.expand_path(picked_repo)

      post "/api/repo-inspect", { "path" => picked_repo }
      assert_equal 200, last_response.status
      assert_equal true, JSON.parse(last_response.body)["is_git_repo"]

      # Descendants of a discovered repo verify too (same rule as job roots).
      descendant = File.join(picked_repo, "subdir")
      FileUtils.mkdir_p(descendant)
      post "/api/repo-inspect", { "path" => descendant }
      assert_equal 200, last_response.status

      # An arbitrary existing git repo outside the discovery roots stays 403:
      # expanding to "any .git directory" would defeat the containment gate.
      outside = File.join(@tmp_dir, "outside-discovery")
      FileUtils.mkdir_p(outside)
      init_temp_git_repo(outside)
      post "/api/repo-inspect", { "path" => outside }
      assert_equal 403, last_response.status
    ensure
      saved_home.nil? ? ENV.delete("HOME") : ENV["HOME"] = saved_home
    end
  end

  def test_repo_inspect_rejects_ancestor_and_prefix_sibling_of_discovered_repo
    fake_home = File.join(@tmp_dir, "discovery-home")
    projects = File.join(fake_home, "Projects")
    picked_repo = File.join(projects, "picked-repo")
    prefix_sibling = File.join(projects, "picked-repo-other")
    FileUtils.mkdir_p(picked_repo)
    FileUtils.mkdir_p(prefix_sibling)
    init_temp_git_repo(picked_repo)

    saved_home = ENV.fetch("HOME", nil) # rubocop:disable Style/EnvHome
    ENV["HOME"] = fake_home
    begin
      assert_includes AuditManager::GitInspector.discover_local_repos, File.expand_path(picked_repo)

      post "/api/repo-inspect", { "path" => picked_repo }
      assert_equal 200, last_response.status

      # The discovery root itself is not a discovered repo (no .git), so an
      # ancestor of a discovered repo has no authority.
      post "/api/repo-inspect", { "path" => projects }
      assert_equal 403, last_response.status, "ancestor of a discovered repo must be rejected"

      # Sharing a string prefix with a discovered root is not containment.
      post "/api/repo-inspect", { "path" => prefix_sibling }
      assert_equal 403, last_response.status, "prefix-sibling of a discovered repo must be rejected"
    ensure
      saved_home.nil? ? ENV.delete("HOME") : ENV["HOME"] = saved_home
    end
  end

  def test_repo_inspect_fails_closed_when_discovery_raises
    create_sample_job
    outside = File.join(@tmp_dir, "outside-discovery")
    FileUtils.mkdir_p(outside)
    init_temp_git_repo(outside)

    [ArgumentError, EncodingError].each do |error_class|
      AuditManager::GitInspector.stub(:discover_local_repos, ->(*) { raise error_class, "invalid home" }) do
        post "/api/repo-inspect", { "path" => @repo_dir }
        assert_equal 200, last_response.status, "configured roots must work when discovery raises #{error_class}"

        post "/api/repo-inspect", { "path" => outside }
        assert_equal 403, last_response.status, "undiscovered paths must fail closed when discovery raises #{error_class}"
      end
    end
  end

  def test_repo_inspect_rejects_arbitrary_existing_paths
    arbitrary = File.join(@tmp_dir, "arbitrary-dir")
    FileUtils.mkdir_p(arbitrary)
    post "/api/repo-inspect", { "path" => arbitrary }
    assert_equal 403, last_response.status
  end

  def test_repo_inspect_rejects_git_repo_outside_allowed_roots
    outside = File.join(@tmp_dir, "outside-repo")
    FileUtils.mkdir_p(outside)
    init_temp_git_repo(outside)

    post "/api/repo-inspect", { "path" => outside }
    assert_equal 403, last_response.status
  end

  def test_repo_inspect_rejects_sibling_of_configured_repo
    create_sample_job
    sibling = File.join(@tmp_dir, "sibling-dir")
    FileUtils.mkdir_p(sibling)
    post "/api/repo-inspect", { "path" => sibling }
    assert_equal 403, last_response.status
  end

  def test_repo_inspect_rejects_cross_site_requests
    repo, *markers = create_malicious_git_repo
    create_sample_job(repo_dir: repo)

    post "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "cross-site" }
    assert_equal 403, last_response.status
    markers.each { |marker| refute_path_exists marker }

    # GET no longer reaches the route, so a cross-site page cannot use it
    # to trigger inspection of an unconfigured repository.
    get "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "cross-site" }
    assert_equal 404, last_response.status
    markers.each { |marker| refute_path_exists marker }

    post "/api/repo-inspect", { "path" => repo }, { "HTTP_SEC_FETCH_SITE" => "same-origin" }
    assert_equal 200, last_response.status
    markers.each { |marker| refute_path_exists marker }
  end

  def test_repo_inspect_does_not_execute_repo_local_git_config
    repo, fsmon_marker, hook_marker, filter_marker = create_malicious_git_repo
    create_sample_job(repo_dir: repo)

    post "/api/repo-inspect", { "path" => repo }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]
    refute_path_exists fsmon_marker, "core.fsmonitor must not run during inspection"
    refute_path_exists hook_marker, "post-index-change hook must not run during inspection"
    refute_path_exists filter_marker, "clean filter must not run during inspection"
  end

  def test_repo_inspect_tolerates_non_utf8_git_config
    File.open(File.join(@repo_dir, ".git", "config"), "ab") { |f| f.write("[user]\n\tname = caf\xE9\n".b) }
    create_sample_job

    post "/api/repo-inspect", { "path" => @repo_dir }
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["is_git_repo"]
  end

  def test_repo_inspect_does_not_execute_submodule_git_config
    src = File.join(@tmp_dir, "submodule-src")
    FileUtils.mkdir_p(src)
    init_temp_git_repo(src)
    File.write(File.join(src, "data.txt"), "hello\n")
    File.write(File.join(src, ".gitattributes"), "data.txt filter=evil\n")
    Open3.capture3("git", "add", "data.txt", ".gitattributes", chdir: src)
    _out, err, st = Open3.capture3("git", "commit", "-m", "add data", chdir: src)
    assert_predicate st, :success?, err

    parent = File.join(@tmp_dir, "parent-repo")
    FileUtils.mkdir_p(parent)
    init_temp_git_repo(parent)
    _out, err, st = Open3.capture3("git", "-c", "protocol.file.allow=always", "submodule", "add", src, "sub", chdir: parent)
    skip "git submodule add unavailable: #{err}" unless st.success?

    Open3.capture3("git", "add", ".gitmodules", "sub", chdir: parent)
    _out, err, st = Open3.capture3("git", "commit", "-m", "add submodule", chdir: parent)
    assert_predicate st, :success?, err

    sub_dir = File.join(parent, "sub")
    marker = File.join(@tmp_dir, "submodule-clean-filter-executed.marker")
    filter_script = File.join(@tmp_dir, "submodule-clean.sh")
    File.write(filter_script, "#!/bin/sh\ntouch #{marker}\ncat\n")
    File.chmod(0o755, filter_script)
    Open3.capture3("git", "-C", sub_dir, "config", "filter.evil.clean", filter_script)

    data_file = File.join(sub_dir, "data.txt")
    File.write(data_file, "hello\n")
    File.utime(Time.at(0), Time.at(0), data_file)

    Open3.capture3("git", "status", chdir: sub_dir)
    assert_path_exists marker, "sanity: plain git status in submodule should execute the clean filter"
    FileUtils.rm_f(marker)

    # The sanity status refreshes the submodule index stat to the epoch
    # mtime, so re-racify with a different mtime or inspection would not
    # re-run the filter even if it recursed into the submodule.
    File.write(data_file, "hello\n")
    File.utime(Time.at(123_456_789), Time.at(123_456_789), data_file)

    AuditManager::GitInspector.inspect_repo(parent)
    refute_path_exists marker, "clean filter in submodule must not run during inspection"
  end

  def test_inert_git_env_neutralizes_all_filter_drivers
    repo = File.join(@tmp_dir, "filter-env-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)
    Open3.capture3("git", "config", "filter.a.b.clean", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.evil=name.process", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.x.smudge", "/bin/true", chdir: repo)
    Open3.capture3("git", "config", "filter.x.required", "true", chdir: repo)

    env = AuditManager::GitInspector.inert_git_env(chdir: repo)
    refute_nil env
    # System/global config may define additional filters (e.g. Git LFS on CI
    # runners); assert the repo-local drivers are among the overrides.
    count = env["GIT_CONFIG_COUNT"].to_i
    pairs = (0...count).map { |i| [env["GIT_CONFIG_KEY_#{i}"], env["GIT_CONFIG_VALUE_#{i}"]] }
    expected = [
      ["filter.a.b.clean", ""],
      ["filter.evil=name.process", ""],
      ["filter.x.smudge", ""],
      ["filter.x.required", "false"]
    ]
    expected.each { |pair| assert_includes pairs, pair }

    # A filter driver name containing invalid UTF-8 bytes is scrubbed to
    # U+FFFD when subprocess output is normalized, so its GIT_CONFIG_KEY_*
    # override would no longer match git's raw key and the filter could run.
    # Fail closed instead of letting an undecodable key bypass neutralization.
    File.open(File.join(repo, ".git", "config"), "ab") do |f|
      f.write("[filter \"bad\xFF\"]\n\tclean = /bin/true\n".b)
    end
    raw_out, _raw_err, raw_st = Open3.capture3("git", "--no-pager", "config", "--list", "--null", chdir: repo)
    assert_predicate raw_st, :success?
    raw_keys = raw_out.b.split("\0").map { |entry| entry.split("\n", 2).first.b }
    assert_includes raw_keys, "filter.bad\xFF.clean".b

    assert_nil AuditManager::GitInspector.inert_git_env(chdir: repo)
    inert_out, inert_err, inert_st = AuditManager::GitInspector.capture_inert_git("status", "--porcelain", chdir: repo)
    refute_predicate inert_st, :success?
    assert_equal "inert git inspection unavailable", inert_err.strip
    assert_empty inert_out

    wm = AuditManager::WorktreeManager.new(@config)
    closed_err = assert_raises(AuditManager::ValidationError) { wm.send(:inert_git_env_for, repo) }
    assert_includes closed_err.message, "inert git configuration could not be read"
  end

  def test_git_inspector_ignores_inherited_git_config_parameters_filter_override
    repo = File.join(@tmp_dir, "git-parameters-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)

    marker = File.join(@tmp_dir, "parameters-filter-executed.marker")
    filter_script = File.join(@tmp_dir, "parameters-clean.sh")
    File.write(filter_script, "#!/bin/sh\ntouch #{marker}\ncat\n")
    File.chmod(0o755, filter_script)

    File.write(File.join(repo, ".gitattributes"), "README.md filter=evil\n")
    Open3.capture3("git", "add", ".gitattributes", chdir: repo)
    _out, err, st = Open3.capture3("git", "commit", "-m", "attributes", chdir: repo)
    assert_predicate st, :success?, err
    Open3.capture3("git", "config", "filter.evil.clean", filter_script, chdir: repo)

    saved = ENV.key?("GIT_CONFIG_PARAMETERS") ? ENV["GIT_CONFIG_PARAMETERS"] : :__missing__
    ENV["GIT_CONFIG_PARAMETERS"] = "'filter.evil.clean=#{filter_script}'"

    begin
      # Sanity: GIT_CONFIG_PARAMETERS outranks GIT_CONFIG_COUNT filter
      # overrides for plain git, so this is a live bypass if inherited.
      File.utime(Time.at(0), Time.at(0), File.join(repo, "README.md"))
      sanity_env = {
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "filter.evil.clean",
        "GIT_CONFIG_VALUE_0" => ""
      }
      _out, _err, st = Open3.capture3(sanity_env, "git", "status", "--porcelain", chdir: repo)
      assert_predicate st, :success?
      assert_path_exists marker, "sanity: inherited GIT_CONFIG_PARAMETERS must outrank GIT_CONFIG_COUNT"
      FileUtils.rm_f(marker)

      File.utime(Time.at(123_456_789), Time.at(123_456_789), File.join(repo, "README.md"))
      info = AuditManager::GitInspector.inspect_repo(repo)
      assert_equal "attributes", info.dig("commit", "message")
      refute_path_exists marker, "inherited GIT_CONFIG_PARAMETERS must not re-enable clean filters"
    ensure
      saved == :__missing__ ? ENV.delete("GIT_CONFIG_PARAMETERS") : ENV["GIT_CONFIG_PARAMETERS"] = saved
    end
  end

  def test_git_version_at_least_parses_version_output
    assert_equal false, AuditManager::GitInspector.git_version_at_least?("git version 2.30.1")
    assert_equal true, AuditManager::GitInspector.git_version_at_least?("git version 2.31.0")
    assert_equal true, AuditManager::GitInspector.git_version_at_least?("git version 2.47.3")
    assert_equal false, AuditManager::GitInspector.git_version_at_least?("garbage")
  end

  def test_git_inspector_scrubs_non_utf8_commit_message
    repo = File.join(@tmp_dir, "bad-encoding-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)
    Open3.capture3("git", "config", "i18n.commitEncoding", "ISO-8859-1", chdir: repo)
    Open3.capture3("git", "config", "i18n.logOutputEncoding", "ISO-8859-1", chdir: repo)
    message_file = File.join(@tmp_dir, "bad-message.txt")
    File.binwrite(message_file, "commit with bytes \xFF\xFE\n")
    _out, err, st = Open3.capture3("git", "commit", "--allow-empty", "-q", "-F", message_file, chdir: repo)
    assert_predicate st, :success?, err

    info = AuditManager::GitInspector.inspect_repo(repo)
    assert_predicate info.dig("commit", "message"), :valid_encoding?
    assert_includes info.dig("commit", "message"), "commit with bytes"

    detailed = AuditManager::GitInspector.inspect_detailed(repo)
    assert_equal true, detailed["is_git_repo"]
    assert_predicate detailed.dig("commit", "message"), :valid_encoding?
    assert_predicate detailed["branch"].to_s, :valid_encoding?
  end

  def test_repo_inspect_rejects_nul_byte_path_without_500
    post "/api/repo-inspect", { "path" => "#{@repo_dir}\u0000evil" }

    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_repo_inspect_rejects_invalid_utf8_path_without_500
    post "/api/repo-inspect", "path=%FF", { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

    assert_equal 400, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
  end

  def test_git_inspector_discover_local_repos_enforces_limit_across_roots
    root_a = File.join(@tmp_dir, "scan_root_a")
    root_b = File.join(@tmp_dir, "scan_root_b")
    FileUtils.mkdir_p(root_a)
    FileUtils.mkdir_p(File.join(root_b, ".git"))
    %w[alpha beta gamma].each do |name|
      FileUtils.mkdir_p(File.join(root_a, name, ".git"))
    end
    FileUtils.mkdir_p(File.join(root_b, "delta", ".git"))

    assert_empty AuditManager::GitInspector.discover_local_repos(roots: [root_a], limit: 0)
    assert_empty AuditManager::GitInspector.discover_local_repos(roots: [root_b], limit: 0)
    assert_equal 1, AuditManager::GitInspector.discover_local_repos(roots: [root_a], limit: 1).size
    assert_equal [File.expand_path(root_b)],
                 AuditManager::GitInspector.discover_local_repos(roots: [root_b], limit: 1)
    multi_root = AuditManager::GitInspector.discover_local_repos(roots: [root_a, root_b], limit: 4)
    assert_equal 4, multi_root.size
    refute_includes multi_root, File.expand_path(File.join(root_b, "delta"))
    assert_equal 5, AuditManager::GitInspector.discover_local_repos(roots: [root_a, root_b], limit: 100).size
  end

  def test_unsafe_fetch_config_reports_exec_keys_and_fails_closed_on_truncation
    assert_equal [], AuditManager::GitInspector.unsafe_fetch_config(@repo_dir)

    Open3.capture3("git", "config", "protocol.ext.allow", "always", chdir: @repo_dir)
    assert_equal ["protocol.ext.allow"], AuditManager::GitInspector.unsafe_fetch_config(@repo_dir)

    original_capture = AuditManager::ProcessRunner.method(:capture)
    truncated = lambda do |*args, **kwargs|
      kwargs[:max_output_bytes] = 8 if args.include?("--null")
      original_capture.call(*args, **kwargs)
    end
    result = AuditManager::ProcessRunner.stub(:capture, truncated) do
      AuditManager::GitInspector.unsafe_fetch_config(@repo_dir)
    end
    assert_nil result
  end

  private

  def create_malicious_git_repo
    repo = File.join(@tmp_dir, "malicious-repo")
    FileUtils.mkdir_p(repo)
    init_temp_git_repo(repo)

    fsmon_marker = File.join(@tmp_dir, "fsmonitor-executed.marker")
    hook_marker = File.join(@tmp_dir, "post-index-change-executed.marker")
    filter_marker = File.join(@tmp_dir, "clean-filter-executed.marker")

    # Commit the attributes while config is still clean, then install the
    # payloads so no marker is created during setup.
    File.write(File.join(repo, ".gitattributes"), "README.md filter=evil=name\n")
    Open3.capture3("git", "add", ".gitattributes", chdir: repo)
    _out, err, st = Open3.capture3("git", "-c", "user.email=test@example.local", "-c", "user.name=Test User",
                                   "commit", "-m", "attributes", chdir: repo)
    assert_predicate st, :success?, err

    fsmon_script = File.join(@tmp_dir, "fsmon.sh")
    File.write(fsmon_script, "#!/bin/sh\ntouch #{fsmon_marker}\nexit 0\n")
    File.chmod(0o755, fsmon_script)
    Open3.capture3("git", "config", "core.fsmonitor", fsmon_script, chdir: repo)

    hooks_dir = File.join(@tmp_dir, "evil-hooks")
    FileUtils.mkdir_p(hooks_dir)
    hook_script = File.join(hooks_dir, "post-index-change")
    File.write(hook_script, "#!/bin/sh\ntouch #{hook_marker}\nexit 0\n")
    File.chmod(0o755, hook_script)
    Open3.capture3("git", "config", "core.hooksPath", hooks_dir, chdir: repo)

    filter_script = File.join(@tmp_dir, "clean.sh")
    File.write(filter_script, "#!/bin/sh\ntouch #{filter_marker}\ncat\n")
    File.chmod(0o755, filter_script)
    Open3.capture3("git", "config", "filter.evil=name.clean", filter_script, chdir: repo)
    File.utime(Time.at(0), Time.at(0), File.join(repo, "README.md"))

    [repo, fsmon_marker, hook_marker, filter_marker]
  end
end
