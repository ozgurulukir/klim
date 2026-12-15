# frozen_string_literal: true

require "fileutils"
require "securerandom"

module AuditManager
  # Manages ephemeral Git worktrees for isolated `worktree_write` job runs.
  # Never touches the user's active branch or working tree, and never pushes to remotes.
  class WorktreeManager
    SAFE_TAG_REGEX = /\A[a-zA-Z0-9_-]{1,64}\z/

    def initialize(config)
      @config = config
    end

    # Creates an isolated git worktree on a new branch `klim/<job_id>/<tag>`,
    # yields { path:, branch:, base_commit: }, commits any resulting changes locally
    # on that isolated branch, removes the worktree directory (and deletes the branch
    # if no changes were made), and returns a summary hash.
    def with_isolated_worktree(repo_dir:, job_id:, timestamp_tag:, base_ref: "HEAD")
      unless job_id.to_s.match?(JobStore::JOB_ID_REGEX)
        raise ValidationError, "Cannot create worktree because job_id '#{job_id}' is invalid."
      end
      unless timestamp_tag.to_s.match?(SAFE_TAG_REGEX)
        raise ValidationError, "Cannot create worktree because timestamp_tag '#{timestamp_tag}' is invalid."
      end
      unless Dir.exist?(repo_dir)
        raise ValidationError, "Cannot create worktree because repo_dir does not exist: #{repo_dir}"
      end

      top_out, top_err, top_st = ProcessRunner.capture("git", "rev-parse", "--show-toplevel", chdir: repo_dir)
      unless top_st.success?
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' is not a Git repository: #{top_err.strip}"
      end
      if File.realpath(top_out.strip) != File.realpath(repo_dir)
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' is not the Git repository root (root is '#{top_out.strip}'). To fix, point repo_dir to the repository root."
      end

      ref = base_ref.to_s.strip
      ref = "HEAD" if ref.empty?
      if ref.start_with?("-")
        raise ValidationError, "Cannot create worktree because base_ref '#{ref}' is invalid."
      end

      base_commit, err, st = ProcessRunner.capture("git", "rev-parse", "--verify", "#{ref}^{commit}", chdir: repo_dir)
      unless st.success?
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' has no valid commit for '#{ref}': #{err.strip}"
      end
      base_commit = base_commit.strip

      @config.ensure_directories!
      suffix = SecureRandom.hex(2)
      branch = "klim/#{job_id}/#{timestamp_tag}-#{suffix}"
      worktree_path = File.expand_path(File.join(@config.worktrees_dir, "#{job_id}-#{timestamp_tag}-#{suffix}"))
      ensure_within_worktrees_dir!(worktree_path)

      _out, add_err, add_st = ProcessRunner.capture("git", "worktree", "add", "-b", branch, worktree_path, base_commit, chdir: repo_dir)
      unless add_st.success?
        raise ValidationError, "Cannot create git worktree '#{branch}': #{add_err.strip}"
      end

      result = {
        "branch" => branch,
        "kept_branch" => false,
        "base_commit" => base_commit[0, 7],
        "head_commit" => base_commit[0, 7],
        "changed_files" => [],
        "diff_stat" => ""
      }

      begin
        yield({ path: worktree_path, branch: branch, base_commit: base_commit })
        finalize_changes!(worktree_path, base_commit, job_id, timestamp_tag, result)
      ensure
        cleanup_worktree!(repo_dir, worktree_path, branch, keep_branch: result["kept_branch"])
      end

      result
    end

    private

    def finalize_changes!(worktree_path, base_commit, job_id, timestamp_tag, result)
      return unless Dir.exist?(worktree_path)

      porcelain, _e, st = ProcessRunner.capture("git", "status", "--porcelain", chdir: worktree_path)
      if st.success? && !porcelain.strip.empty?
        ProcessRunner.capture("git", "add", "-A", chdir: worktree_path)
        ProcessRunner.capture(
          "git",
          "-c", "user.name=Klim Bot",
          "-c", "user.email=klim@localhost",
          "commit",
          "-m", "klim(#{job_id}): automated changes from run #{timestamp_tag}",
          chdir: worktree_path
        )
      end

      ahead_out, _e2, ahead_st = ProcessRunner.capture("git", "rev-list", "--count", "#{base_commit}..HEAD", chdir: worktree_path)
      commits_ahead = ahead_st.success? ? ahead_out.strip.to_i : 0
      return unless commits_ahead > 0

      diff_stat, _e3, _s3 = ProcessRunner.capture("git", "diff", "--stat", "#{base_commit}..HEAD", chdir: worktree_path)
      files_out, _e4, _s4 = ProcessRunner.capture("git", "diff", "--name-only", "#{base_commit}..HEAD", chdir: worktree_path)
      head_out, _e5, _s5 = ProcessRunner.capture("git", "rev-parse", "--short", "HEAD", chdir: worktree_path)

      result["kept_branch"] = true
      result["head_commit"] = head_out.strip unless head_out.strip.empty?
      result["changed_files"] = files_out.lines.map(&:strip).reject(&:empty?)
      result["diff_stat"] = diff_stat.to_s.strip
    end

    def ensure_within_worktrees_dir!(path)
      root = File.realpath(@config.worktrees_dir)
      expanded = File.expand_path(path)
      return if expanded.start_with?("#{root}#{File::SEPARATOR}")

      raise ValidationError, "Cannot use worktree path outside '#{root}'."
    end

    def cleanup_worktree!(repo_dir, worktree_path, branch, keep_branch:)
      ensure_within_worktrees_dir!(worktree_path)
      ProcessRunner.capture("git", "worktree", "remove", "--force", worktree_path, chdir: repo_dir)
      FileUtils.rm_rf(worktree_path) if Dir.exist?(worktree_path)
      ProcessRunner.capture("git", "worktree", "prune", chdir: repo_dir)
      ProcessRunner.capture("git", "branch", "-D", branch, chdir: repo_dir) unless keep_branch
    rescue StandardError
      nil
    end
  end
end
