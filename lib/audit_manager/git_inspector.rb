# frozen_string_literal: true

module AuditManager
  module GitInspector
    # Repo-local config and .gitattributes can turn read-only inspection into
    # code execution: core.fsmonitor runs a command, an index refresh can fire
    # a post-index-change hook, and clean/smudge/process filters run when git
    # compares file contents. Neutralize discovered filters with environment
    # overrides (highest precedence) and disable the remaining exec paths. A
    # repo relying on a clean filter for normalization may read as dirty; that
    # is the deliberate trade-off for inert inspection of untrusted repos.
    INERT_GIT_OPTIONS = %w[
      -c core.fsmonitor=false
      --no-optional-locks
      --no-pager
      -c log.showSignature=false
    ].freeze
    FILTER_KEY = /\Afilter\.(.+)\.(clean|smudge|process|required)\z/i

    module_function

    # Filter names may contain '=', which a `-c key=value` argument cannot
    # express. GIT_CONFIG_* passes key and value as separate values so every
    # discovered driver is neutralized regardless of its name.
    def inert_git_env(chdir:)
      out, _err, status = ProcessRunner.capture("git", "config", "--list", "--null", chdir: chdir)
      return {} unless status.success?

      overrides = out.split("\0").filter_map do |entry|
        key, _value = entry.split("\n", 2)
        match = FILTER_KEY.match(key.to_s)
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
    end

    def capture_inert_git(*args, chdir:)
      ProcessRunner.capture("git", *INERT_GIT_OPTIONS, *args, chdir: chdir, env: inert_git_env(chdir: chdir))
    end

    def inspect_repo(repo_dir)
      return default_info unless Dir.exist?(repo_dir)

      inside, _err, status = capture_inert_git("rev-parse", "--is-inside-work-tree", chdir: repo_dir)
      return default_info unless status.success? && inside.strip == "true"

      hash_out, _err, hash_st = capture_inert_git("rev-parse", "--short", "HEAD", chdir: repo_dir)
      msg_out, _err, msg_st = capture_inert_git("log", "-1", "--pretty=%s", chdir: repo_dir)
      porcelain_out, _err, st_st = capture_inert_git("status", "--porcelain", chdir: repo_dir)

      commit_hash = hash_st.success? ? hash_out.strip : nil
      commit_msg = msg_st.success? ? msg_out.strip : nil
      dirty_tree = st_st.success? ? !porcelain_out.strip.empty? : false

      {
        "dirty_tree" => dirty_tree,
        "commit" => {
          "hash" => commit_hash,
          "message" => commit_msg
        }
      }
    rescue Errno::ENOENT, SystemCallError
      default_info
    end

    def inspect_detailed(repo_dir)
      raw = repo_dir.to_s.strip
      return { "exists" => false, "is_git_repo" => false, "path" => raw, "branch" => nil }.merge(default_info) if raw.empty?

      expanded = File.expand_path(raw)
      return { "exists" => false, "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info) unless Dir.exist?(expanded)

      inside, _err, status = capture_inert_git("rev-parse", "--is-inside-work-tree", chdir: expanded)
      unless status.success? && inside.strip == "true"
        return { "exists" => true, "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info)
      end

      branch_out, _err, br_st = capture_inert_git("rev-parse", "--abbrev-ref", "HEAD", chdir: expanded)
      info = inspect_repo(expanded)
      info.merge(
        "exists" => true,
        "is_git_repo" => true,
        "path" => expanded,
        "branch" => br_st.success? ? branch_out.strip : nil
      )
    rescue Errno::ENOENT, SystemCallError
      { "exists" => Dir.exist?(expanded), "is_git_repo" => false, "path" => expanded, "branch" => nil }.merge(default_info)
    end

    def discover_local_repos(roots: nil, limit: 100)
      search_roots = roots || default_discovery_roots
      found = []

      search_roots.each do |root|
        next unless root && Dir.exist?(root)

        found << File.expand_path(root) if Dir.exist?(File.join(root, ".git"))
        Dir.children(root).sort.each do |entry|
          next if entry.start_with?(".")

          child = File.join(root, entry)
          next unless Dir.exist?(child)

          found << File.expand_path(child) if Dir.exist?(File.join(child, ".git"))
          break if found.size >= limit
        end
        break if found.size >= limit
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
