# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "git_inspector"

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
        "removed_manifests" => [],
        "skipped_active" => [],
        "skipped_unknown" => [],
        "skipped_unsafe" => [],
        "pruned_repos" => [],
        "failed" => []
      }
      process_worktrees(summary, dry_run: dry_run)
      sweep_orphan_manifests(summary, dry_run: dry_run)
      summary
    end

    def process_worktrees(summary, dry_run:)
      return unless Dir.exist?(@config.worktrees_dir)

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

        outcome = with_job_prune_lock(job_id) do
          prune_stale_worktree!(entry, repo_dir)
        end
        unless outcome
          summary["skipped_active"] << { "name" => name, "job_id" => job_id }
          next
        end
        unless outcome[:removed]
          summary["failed"] << { "name" => name, "job_id" => job_id }
          next
        end

        summary["removed"] << { "name" => name, "job_id" => job_id }
        if outcome[:pruned] && !summary["pruned_repos"].include?(repo_dir)
          summary["pruned_repos"] << repo_dir
        end
      end
    end

    def sweep_orphan_manifests(summary, dry_run:)
      return unless Dir.exist?(@config.worktree_meta_dir)

      Dir.children(@config.worktree_meta_dir).sort.each do |filename|
        next unless filename.end_with?(".json")

        manifest_path = File.join(@config.worktree_meta_dir, filename)
        next unless safe_manifest_path?(manifest_path)

        name = filename.delete_suffix(".json")
        entry = worktree_entry_path(name)
        next unless entry
        next if File.exist?(entry) || File.symlink?(entry)

        if dry_run
          summary["removed_manifests"] << name
          next
        end

        FileUtils.rm_f(manifest_path)
        next if File.exist?(manifest_path) || File.symlink?(manifest_path)

        summary["removed_manifests"] << name
      end
    end

    def safe_worktree_path?(path)
      return false if File.symlink?(path)

      root = File.realpath(@config.worktrees_dir)
      candidate = canonical_candidate(path)
      candidate.start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def safe_manifest_path?(path)
      return false if File.symlink?(path)
      return false unless File.file?(path)

      root = File.realpath(@config.worktree_meta_dir)
      candidate = canonical_candidate(path)
      candidate.start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def worktree_entry_path(name)
      return nil if name.empty? || name == "." || name == ".." || name.match?(%r{[/\\]})

      entry = File.join(@config.worktrees_dir, name)
      safe_worktree_path?(entry) ? entry : nil
    end

    # Canonicalizes a (possibly not-yet-existing) path by resolving the
    # existing parent, so symlinked data dirs compare correctly on both sides.
    def canonical_candidate(path)
      expanded = File.expand_path(path)
      real_parent = File.realpath(File.dirname(expanded))
      File.join(real_parent, File.basename(expanded))
    rescue SystemCallError
      expanded
    end

    def read_meta(name, entry)
      path = File.join(@config.worktree_meta_dir, "#{name}.json")
      return nil unless safe_manifest_path?(path)

      parsed = JSON.parse(File.read(path))
      return nil unless parsed.is_a?(Hash)
      return nil unless parsed["job_id"].to_s.valid_encoding? && parsed["job_id"].to_s.match?(JobStore::JOB_ID_REGEX)

      worktree_dir = parsed["worktree_dir"].to_s
      return nil if worktree_dir.strip.empty?
      return nil unless canonical_candidate(worktree_dir) == canonical_candidate(entry)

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

      mode = lock_probe_mode
      # Dir.children + prefix/suffix checks instead of Dir.glob: glob
      # metacharacters ([ ] * ? { }) in KLIM_DATA_DIR would otherwise
      # silently miss live chain locks and weaken GC protection.
      Dir.children(@config.locks_dir).any? do |entry|
        next false unless entry.start_with?("chain-") && entry.end_with?(".lock")

        path = File.join(@config.locks_dir, entry)
        next true if File.symlink?(path)

        File.open(path, mode) do |file|
          if file.flock(File::LOCK_SH | File::LOCK_NB)
            file.flock(File::LOCK_UN)
            false
          else
            true
          end
        end
      rescue Errno::ENOENT
        false
      rescue SystemCallError
        true
      end
    rescue Errno::ENOENT
      # The locks dir vanished between the exist? check and enumeration:
      # no chain locks can be held under a missing directory.
      false
    rescue SystemCallError
      # Enumeration itself failed (e.g. unreadable locks dir): fail safe
      # and assume a chain may be running so GC deletes nothing.
      true
    end

    def lock_probe_mode
      mode = Platform.windows? ? File::RDWR : File::RDONLY
      mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      mode
    end

    def with_job_prune_lock(job_id)
      lock_path = File.join(@config.locks_dir, "#{job_id}.lock")
      return nil if File.symlink?(lock_path)

      open_mode = File::RDWR | File::CREAT
      open_mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      lock_file = open_job_lock(lock_path, open_mode)
      return nil unless lock_file

      begin
        return nil unless AtomicFile.try_exclusive_lock(lock_file)

        begin
          yield
        ensure
          lock_file.flock(File::LOCK_UN)
        end
      ensure
        lock_file.close unless lock_file.closed?
      end
    end

    def open_job_lock(lock_path, open_mode)
      File.open(lock_path, open_mode, 0o600)
    rescue SystemCallError
      nil
    end

    # Route git calls through the inert helper so repo-local fsmonitor,
    # filters and hooks (e.g. reference-transaction on prune) cannot execute
    # code during GC of a possibly untrusted repo. capture_inert_git fails
    # closed (failure status) instead of running git unprotected.
    def git_capture(*, chdir:)
      GitInspector.capture_inert_git("-c", "core.hooksPath=#{WorktreeManager.no_hooks_dir(@config.data_dir)}", *, chdir: chdir)
    end

    def prune_stale_worktree!(entry, repo_dir)
      repo_exists = !repo_dir.empty? && Dir.exist?(repo_dir)
      if repo_exists
        git_capture("worktree", "remove", "--force", entry, chdir: repo_dir)
      end
      FileUtils.rm_rf(entry)
      return { removed: false, pruned: false } if File.exist?(entry) || File.symlink?(entry)

      FileUtils.rm_f(File.join(@config.worktree_meta_dir, "#{File.basename(entry)}.json"))
      pruned = false
      if repo_exists
        _out, _err, prune_status = git_capture("worktree", "prune", chdir: repo_dir)
        pruned = prune_status.success?
      end
      { removed: true, pruned: pruned }
    end
  end
end
