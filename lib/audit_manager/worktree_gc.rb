# frozen_string_literal: true

require "fileutils"
require "json"

module AuditManager
  # Removes stale ephemeral worktrees left behind by interrupted or failed runs.
  # Active job and chain locks are never touched, and branches are preserved so
  # agent changes on `klim/...` branches remain inspectable.
  class WorktreeGC
    LEGACY_DIR_REGEX = /\A([a-zA-Z0-9][a-zA-Z0-9_-]{0,63})-\d{8}-\d{6}-[0-9a-f]{4}\z/

    def initialize(config)
      @config = config
      @inspector = SystemInspector.new(config)
    end

    def run(dry_run: false)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "_worktree_gc.lock")) do
        collect(dry_run: dry_run)
      end
    end

    private

    def collect(dry_run:)
      summary = {
        "dry_run" => dry_run,
        "removed" => [],
        "skipped_active" => [],
        "skipped_unknown" => [],
        "skipped_unsafe" => [],
        "pruned_repos" => []
      }
      return summary unless Dir.exist?(@config.worktrees_dir)

      chain_busy = chain_running?
      Dir.children(@config.worktrees_dir).sort.each do |name|
        entry = File.join(@config.worktrees_dir, name)
        unless safe_worktree_path?(entry)
          summary["skipped_unsafe"] << name
          next
        end

        meta = read_meta(name, entry)
        job_id = meta ? meta["job_id"].to_s : legacy_job_id(name)
        if chain_busy || (job_id && @inspector.job_running?(job_id) != false)
          summary["skipped_active"] << { "name" => name, "job_id" => job_id }
          next
        end
        unless meta && job_id
          summary["skipped_unknown"] << name
          next
        end

        repo_dir = meta["repo_dir"].to_s
        if dry_run
          summary["removed"] << { "name" => name, "job_id" => job_id, "dry_run" => true }
          next
        end

        prune_stale_worktree!(entry, repo_dir)
        summary["removed"] << { "name" => name, "job_id" => job_id }
        if repo_dir && !summary["pruned_repos"].include?(repo_dir)
          summary["pruned_repos"] << repo_dir
        end
      end
      summary
    end

    def safe_worktree_path?(path)
      return false if File.symlink?(path)

      root = File.realpath(@config.worktrees_dir)
      expanded = File.expand_path(path)
      real_parent = File.realpath(File.dirname(expanded))
      candidate = File.join(real_parent, File.basename(expanded))
      candidate.start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def read_meta(name, entry)
      path = File.join(@config.worktree_meta_dir, "#{name}.json")
      return nil unless File.file?(path)

      parsed = JSON.parse(File.read(path))
      return nil unless parsed.is_a?(Hash)
      return nil unless parsed["job_id"].to_s.match?(JobStore::JOB_ID_REGEX)
      return nil unless File.expand_path(parsed["worktree_dir"].to_s) == File.expand_path(entry)

      parsed
    rescue JSON::ParserError, SystemCallError
      nil
    end

    def legacy_job_id(name)
      match = name.match(LEGACY_DIR_REGEX)
      match && match[1]
    end

    def chain_running?
      return false unless Dir.exist?(@config.locks_dir)

      Dir.glob(File.join(@config.locks_dir, "chain-*.lock")).any? do |path|
        File.open(path, File::RDWR) do |file|
          !file.flock(File::LOCK_EX | File::LOCK_NB)
        end
      rescue SystemCallError
        true
      end
    end

    def prune_stale_worktree!(entry, repo_dir)
      if repo_dir && Dir.exist?(repo_dir)
        ProcessRunner.capture("git", "worktree", "remove", "--force", entry, chdir: repo_dir)
        ProcessRunner.capture("git", "worktree", "prune", chdir: repo_dir)
      end
      FileUtils.rm_rf(entry)
      FileUtils.rm_f(File.join(@config.worktree_meta_dir, "#{File.basename(entry)}.json"))
    end
  end
end
