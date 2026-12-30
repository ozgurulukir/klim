# frozen_string_literal: true

require_relative "text_normalizer"

module AuditManager
  module GitInspector
    # Repo-local config and .gitattributes can turn read-only inspection into
    # code execution: core.fsmonitor runs a command, an index refresh can fire
    # a post-index-change hook, and clean/smudge/process filters run when git
    # compares file contents. Neutralize discovered filters with environment
    # overrides (highest precedence) and disable the remaining exec paths. A
    # repo relying on a clean filter for normalization may read as dirty; that
    # is the deliberate trade-off for inert inspection of untrusted repos.
    # Submodule state is ignored during inspection because submodule-local
    # filters are never enumerated here. Inspection requires git >= 2.31
    # (the GIT_CONFIG_* environment overrides are ignored below it) and fails
    # closed there; transform-filter repos (e.g. Git LFS) may report dirty.
    UNSET_ENV = Object.new.freeze
    INERT_GIT_OPTIONS = %w[
      -c core.fsmonitor=false
      --no-optional-locks
      --no-pager
      -c log.showSignature=false
    ].freeze
    FILTER_KEY = /\Afilter\.(.+)\.(clean|smudge|process|required)\z/i

    module_function

    # Git output is raw subprocess bytes: repo-local i18n.logOutputEncoding or
    # a non-UTF-8 commit message can make downstream string operations raise.
    # Normalize at the boundary, mirroring the config-output handling below.
    def scrub_output(value)
      TextNormalizer.to_utf8(value)
    end

    def git_version_at_least?(version_output, minimum = [2, 31])
      text = scrub_output(version_output)
      match = /\Agit version (\d+)\.(\d+)/.match(text)
      return false unless match

      major = match[1].to_i
      minor = match[2].to_i
      major > minimum[0] || (major == minimum[0] && minor >= minimum[1])
    end

    def git_supports_env_config?
      # Key memoization by PATH and never cache ENOENT so a transient PATH
      # change (or installing git while the UI runs) does not permanently disable
      # inert inspection for the process lifetime.
      current_path = ENV["PATH"].to_s
      if !@git_supports_env_config.nil? && @git_supports_env_config_path == current_path
        return @git_supports_env_config
      end

      out, _err, status = ProcessRunner.capture("git", "version", chdir: ".")
      supported = status.success? && git_version_at_least?(out)
      @git_supports_env_config_path = current_path
      @git_supports_env_config = supported
    rescue SystemCallError
      false
    end

    def inert_unavailable_result
      ["", "inert git inspection unavailable", ProcessRunner::ResultStatus.new(1)]
    end

    # Filter names may contain '=', which a `-c key=value` argument cannot
    # express. GIT_CONFIG_* passes key and value as separate values so every
    # discovered driver is neutralized regardless of its name. Config keys are
    # raw bytes; an undecodable key would be scrubbed to U+FFFD and its
    # override would no longer match git's key, so fail closed instead.
    def inert_git_env(chdir:)
      out, _err, status = ProcessRunner.capture("git", "--no-pager", "-c", "core.fsmonitor=false", "config", "--list", "--null",
                                                chdir: chdir, timeout_sec: 10, raw_output: true)
      return nil unless status.success?

      keys = out.split("\0").map do |entry|
        key, _value = entry.split("\n", 2)
        key.to_s.dup.force_encoding(Encoding::UTF_8)
      end
      return nil unless keys.all?(&:valid_encoding?)

      overrides = keys.filter_map do |key|
        match = FILTER_KEY.match(key)
        next unless match

        setting = match[2].downcase
        ["filter.#{match[1]}.#{setting}", setting == "required" ? "false" : ""]
      end

      env = { "GIT_CONFIG_COUNT" => overrides.size.to_s }
      overrides.each_with_index do |(key, value), index|
        env["GIT_CONFIG_KEY_#{index}"] = key
        env["GIT_CONFIG_VALUE_#{index}"] = value
      end
      env
    rescue SystemCallError
      nil
    end

    def capture_inert_git(*, chdir:, env: UNSET_ENV)
      return inert_unavailable_result unless git_supports_env_config?

      resolved_env = env.equal?(UNSET_ENV) ? inert_git_env(chdir: chdir) : env
      return inert_unavailable_result if resolved_env.nil?

      ProcessRunner.capture("git", *INERT_GIT_OPTIONS, *, chdir: chdir, env: resolved_env)
    end

    # Repo-local config entries that can execute commands during `git fetch`:
    # ext:: transport (directly or via url.*.insteadOf rewriting),
    # remote.*.uploadpack (multi-valued, so `-c` cannot override it, and it
    # runs even for local/filesystem remotes), and core.sshCommand. Returns
    # the offending keys so fetch callers can fail closed; nil means the
    # config could not be read inertly (including truncated raw output, which
    # ProcessRunner reports as an unsuccessful status).
    def unsafe_fetch_config(repo_dir)
      out, _err, status = ProcessRunner.capture("git", "--no-pager", "-c", "core.fsmonitor=false",
                                                "--no-optional-locks", "config", "--local", "--list", "--null",
                                                chdir: repo_dir, timeout_sec: 10, raw_output: true)
      return nil unless status.success?

      out.split("\0").filter_map do |entry|
        raw_key, raw_value = entry.split("\n", 2)
        key = raw_key.to_s
        unsafe_fetch_key?(key.downcase, raw_value.to_s) ? key : nil
      end.uniq
    rescue SystemCallError
      nil
    end

    def unsafe_fetch_key?(key, value)
      return true if key == "protocol.ext.allow" && !%w[never false].include?(value.strip.downcase)
      return true if key.start_with?("remote.") && key.end_with?(".uploadpack")
      return true if key == "core.sshcommand" && !value.strip.empty?
      return true if key.start_with?("url.") && key.end_with?(".insteadof") && key[4..].downcase.start_with?("ext::")

      false
    end
    private_class_method :unsafe_fetch_key?

    # The remote's default branch as recorded by the last fetch
    # (refs/remotes/origin/HEAD), falling back to the local HEAD branch.
    # Returns nil for detached/unborn HEAD so callers can tell "unknown" apart
    # from a real branch name.
    def default_branch(repo_dir, env: UNSET_ENV)
      resolved = env.equal?(UNSET_ENV) ? inert_git_env(chdir: repo_dir) : env
      return nil if resolved.nil?

      resolve_default_branch(repo_dir, env: resolved)
    end

    # Resolves the default branch to a concrete revspec, preferring the
    # remote-tracking ref (origin/<branch>), then the local branch, then HEAD.
    def default_base_ref(repo_dir, env: UNSET_ENV)
      resolved = env.equal?(UNSET_ENV) ? inert_git_env(chdir: repo_dir) : env
      return "HEAD" if resolved.nil?

      branch = resolve_default_branch(repo_dir, env: resolved)
      if branch
        _out, _err, remote_st = capture_inert_git("rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}",
                                                  chdir: repo_dir, env: resolved)
        return "origin/#{branch}" if remote_st.success?

        _out, _err, local_st = capture_inert_git("rev-parse", "--verify", "--quiet", "refs/heads/#{branch}",
                                                 chdir: repo_dir, env: resolved)
        return branch if local_st.success?
      end
      "HEAD"
    end

    # `head_branch` lets callers reuse an already-probed local branch (e.g.
    # inspect_detailed's `rev-parse --abbrev-ref HEAD`) without spawning git
    # again.
    def resolve_default_branch(repo_dir, env:, head_branch: :__probe__)
      origin_out, _err, st = capture_inert_git("symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD",
                                               chdir: repo_dir, env: env)
      if st.success?
        branch = scrub_output(origin_out).strip.sub(%r{\Aorigin/}, "")
        return branch unless branch.empty? || branch == "HEAD"
      end

      if head_branch == :__probe__
        head_out, _err, head_st = capture_inert_git("symbolic-ref", "--quiet", "--short", "HEAD",
                                                    chdir: repo_dir, env: env)
        return nil unless head_st.success?

        head_branch = scrub_output(head_out).strip
      end
      head_branch.nil? || head_branch.empty? || head_branch == "HEAD" ? nil : head_branch
    end
    private_class_method :resolve_default_branch

    # One `git log` call yields both the short hash and subject, keeping
    # inspect_detailed within its subprocess budget when default_branch is
    # added. Callers that already probed either value can pass it in.
    def read_repo_summary(repo_dir, env:, commit_result: nil, default_branch_name: :__probe__)
      commit_result ||= capture_inert_git("log", "-1", "--pretty=%h%x00%s", chdir: repo_dir, env: env)
      commit_out, _err, commit_st = commit_result
      commit_hash = nil
      commit_msg = nil
      if commit_st.success?
        raw_hash, raw_msg = scrub_output(commit_out).split("\0", 2)
        commit_hash = raw_hash.to_s.strip
        commit_hash = nil if commit_hash.empty?
        commit_msg = raw_msg.to_s.strip
      end
      porcelain_out, _err, st_st = capture_inert_git("status", "--porcelain", "--ignore-submodules=all", chdir: repo_dir, env: env)
      dirty_tree = st_st.success? ? !scrub_output(porcelain_out).strip.empty? : false
      default_branch_name = resolve_default_branch(repo_dir, env: env) if default_branch_name == :__probe__

      {
        "dirty_tree" => dirty_tree,
        "commit" => {
          "hash" => commit_hash,
          "message" => commit_msg
        },
        "default_branch" => default_branch_name
      }
    end
    private_class_method :read_repo_summary

    def inspect_repo(repo_dir)
      return default_info unless Dir.exist?(repo_dir)

      env = inert_git_env(chdir: repo_dir)
      inside, _err, status = capture_inert_git("rev-parse", "--is-inside-work-tree", chdir: repo_dir, env: env)
      return default_info unless status.success? && scrub_output(inside).strip == "true"

      read_repo_summary(repo_dir, env: env)
    rescue SystemCallError, EncodingError
      default_info
    end

    def inspect_detailed(repo_dir)
      raw = repo_dir.to_s.strip
      return { "exists" => false, "is_git_repo" => false, "path" => raw, "branch" => nil }.merge(default_info) if raw.empty?

      expanded = File.expand_path(raw)
      return { "exists" => false, "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info) unless Dir.exist?(expanded)

      env = inert_git_env(chdir: expanded)
      inside, _err, status = capture_inert_git("rev-parse", "--is-inside-work-tree", chdir: expanded, env: env)
      unless status.success? && scrub_output(inside).strip == "true"
        return { "exists" => true, "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info)
      end

      branch_out, _err, br_st = capture_inert_git("rev-parse", "--abbrev-ref", "HEAD", chdir: expanded, env: env)
      branch = br_st.success? ? scrub_output(branch_out).strip : nil
      default_branch_name = resolve_default_branch(expanded, env: env, head_branch: branch)
      info = read_repo_summary(expanded, env: env, default_branch_name: default_branch_name)
      info.merge(
        "exists" => true,
        "is_git_repo" => true,
        "path" => expanded,
        "branch" => branch
      )
    rescue SystemCallError, EncodingError
      { "exists" => Dir.exist?(expanded), "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info)
    end

    def discover_local_repos(roots: nil, limit: 100)
      search_roots = roots || default_discovery_roots
      max = limit.to_i
      found = []
      return [] if max <= 0

      search_roots.each do |root|
        break if found.size >= max
        next unless root && Dir.exist?(root)

        if Dir.exist?(File.join(root, ".git"))
          found << File.expand_path(root)
          break if found.size >= max
        end
        Dir.children(root).sort.each do |entry|
          break if found.size >= max
          next if entry.start_with?(".")

          child = File.join(root, entry)
          next unless Dir.exist?(child)

          found << File.expand_path(child) if Dir.exist?(File.join(child, ".git"))
        end
        break if found.size >= max
      rescue SystemCallError
        next
      end

      found.uniq.sort
    end

    def default_discovery_roots
      home = Platform.resolve_home.to_s
      return [] if home.empty?

      candidates = [
        File.join(home, "Projects"),
        File.join(home, "projects"),
        File.join(home, "Developer"),
        File.join(home, "source", "repos"),
        File.join(home, "src"),
        File.join(home, "workspace"),
        File.join(home, "code")
      ]
      candidates.select { |d| Dir.exist?(d) }
    rescue ArgumentError
      []
    end

    def default_info
      {
        "dirty_tree" => false,
        "commit" => {
          "hash" => nil,
          "message" => nil
        },
        "default_branch" => nil
      }
    end
  end
end
