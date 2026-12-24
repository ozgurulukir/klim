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

    def read_repo_summary(repo_dir, env:)
      hash_out, _err, hash_st = capture_inert_git("rev-parse", "--short", "HEAD", chdir: repo_dir, env: env)
      msg_out, _err, msg_st = capture_inert_git("log", "-1", "--pretty=%s", chdir: repo_dir, env: env)
      porcelain_out, _err, st_st = capture_inert_git("status", "--porcelain", "--ignore-submodules=all", chdir: repo_dir, env: env)

      commit_hash = hash_st.success? ? scrub_output(hash_out).strip : nil
      commit_msg = msg_st.success? ? scrub_output(msg_out).strip : nil
      dirty_tree = st_st.success? ? !scrub_output(porcelain_out).strip.empty? : false

      {
        "dirty_tree" => dirty_tree,
        "commit" => {
          "hash" => commit_hash,
          "message" => commit_msg
        }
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
      info = read_repo_summary(expanded, env: env)
      info.merge(
        "exists" => true,
        "is_git_repo" => true,
        "path" => expanded,
        "branch" => br_st.success? ? scrub_output(branch_out).strip : nil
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
        }
      }
    end
  end
end
