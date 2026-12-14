# frozen_string_literal: true

require "open3"
require "fileutils"
require "securerandom"

module AuditManager
  # Manages ephemeral Git worktrees for isolated `worktree_write` job runs.
  # Never touches the user's active branch or working tree, and never pushes to remotes.
  class WorktreeManager
    def initialize(config)
      @config = config
    end

    # Creates an isolated git worktree on a new branch `klim/<job_id>/<tag>`,
    # yields { path:, branch:, base_commit: }, commits any resulting changes locally
    # on that isolated branch, removes the worktree directory (and deletes the branch
    # if no changes were made), and returns a summary hash.
    def with_isolated_worktree(repo_dir:, job_id:, timestamp_tag:, base_ref: "HEAD")
      unless Dir.exist?(repo_dir)
        raise ValidationError, "Cannot create worktree because repo_dir does not exist: #{repo_dir}"
      end

      ref = base_ref.to_s.strip
      ref = "HEAD" if ref.empty?
      if ref.start_with?("-")
        raise ValidationError, "Cannot create worktree because base_ref '#{ref}' is invalid."
      end

      base_commit, err, st = Open3.capture3("git", "rev-parse", "--verify", "#{ref}^{commit}", chdir: repo_dir)
      unless st.success?
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' has no valid commit for '#{ref}': #{err.strip}"
      end
      base_commit = base_commit.strip

      @config.ensure_directories!
      suffix = SecureRandom.hex(2)
      branch = "klim/#{job_id}/#{timestamp_tag}-#{suffix}"
      worktree_path = File.join(@config.worktrees_dir, "#{job_id}-#{timestamp_tag}-#{suffix}")

      _out, add_err, add_st = Open3.capture3("git", "worktree", "add", "-b", branch, worktree_path, base_commit, chdir: repo_dir)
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

      porcelain, _e, st = Open3.capture3("git", "status", "--porcelain", chdir: worktree_path)
      if st.success? && !porcelain.strip.empty?
        Open3.capture3("git", "add", "-A", chdir: worktree_path)
        Open3.capture3(
          "git",
          "-c", "user.name=Klim Bot",
          "-c", "user.email=klim@localhost",
          "commit",
          "-m", "klim(#{job_id}): automated changes from run #{timestamp_tag}",
          chdir: worktree_path
        )
      end

      ahead_out, _e2, ahead_st = Open3.capture3("git", "rev-list", "--count", "#{base_commit}..HEAD", chdir: worktree_path)
      commits_ahead = ahead_st.success? ? ahead_out.strip.to_i : 0
      return unless commits_ahead > 0

      diff_stat, _e3, _s3 = Open3.capture3("git", "diff", "--stat", "#{base_commit}..HEAD", chdir: worktree_path)
      files_out, _e4, _s4 = Open3.capture3("git", "diff", "--name-only", "#{base_commit}..HEAD", chdir: worktree_path)
      head_out, _e5, _s5 = Open3.capture3("git", "rev-parse", "--short", "HEAD", chdir: worktree_path)

      result["kept_branch"] = true
      result["head_commit"] = head_out.strip unless head_out.strip.empty?
      result["changed_files"] = files_out.lines.map(&:strip).reject(&:empty?)
      result["diff_stat"] = diff_stat.to_s.strip
    end

    def cleanup_worktree!(repo_dir, worktree_path, branch, keep_branch:)
      Open3.capture3("git", "worktree", "remove", "--force", worktree_path, chdir: repo_dir)
      FileUtils.rm_rf(worktree_path) if Dir.exist?(worktree_path)
      Open3.capture3("git", "worktree", "prune", chdir: repo_dir)
      Open3.capture3("git", "branch", "-D", branch, chdir: repo_dir) unless keep_branch
    rescue StandardError
      nil
    end
  end
end
