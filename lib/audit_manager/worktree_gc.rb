# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "git_inspector"
require_relative "resource_id"
require_relative "text_normalizer"
require_relative "worktree_manager"

module AuditManager
  # Removes stale ephemeral worktrees left behind by interrupted or failed runs.
  # Active job and chain locks are never touched, and branches are preserved so
  # agent changes on `klim/...` branches remain inspectable.
  class WorktreeGC
    LEGACY_DIR_REGEX = /\A([a-zA-Z0-9][a-zA-Z0-9_-]{0,63})-\d{8}-\d{6}-[0-9a-f]{4}\z/
    # WorktreeManager.no_hooks_dir names its private hooks dirs with this prefix.
    NO_HOOKS_DIR_PREFIX = WorktreeManager::NO_HOOKS_DIR_PREFIX
    # A lockless no-hooks dir (a pre-lock legacy dir, or one whose owner could
    # not claim a lock) is only reaped once it is this old, so a live but
    # unprotected dir is never deleted prematurely.
    NO_HOOKS_ORPHAN_GRACE_SECONDS = 300
    # Manifest-less chain run dirs left by a hard crash (SIGKILL, power loss)
    # are only swept once older than this grace period, so a live run's dir
    # is never deleted while it is still being populated.
    INCOMPLETE_RUN_GRACE_SECONDS = 300
    # Refuse to load an oversized hand-edited manifest instead of buffering it.
    MAX_META_BYTES = AtomicFile::MAX_JSON_BYTES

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
        "removed_no_hooks" => [],
        "removed_manifests" => [],
        "removed_incomplete_runs" => [],
        "skipped_active" => [],
        "skipped_active_no_hooks" => [],
        "skipped_unknown" => [],
        "skipped_unsafe" => [],
        "skipped_unsafe_no_hooks" => [],
        "pruned_repos" => [],
        "failed" => [],
        "failed_no_hooks" => []
      }
      process_worktrees(summary, dry_run: dry_run)
      sweep_orphan_manifests(summary, dry_run: dry_run)
      sweep_orphan_no_hooks_dirs(summary, dry_run: dry_run)
      sweep_incomplete_chain_runs(summary, dry_run: dry_run)
      summary
    end

    # Dir.children tags names with the filesystem encoding, which is
    # ASCII-8BIT under LANG=C: valid_encoding? is then always true, so
    # undecodable names leak into the summary and `klim gc --json`
    # crashes with JSON::GeneratorError. Force UTF-8 before checking so
    # the guard is encoding-tag independent, and record scrubbed invalid
    # names in the given bucket instead of silently dropping them.
    def valid_utf8_names(names, summary, bucket)
      valid = []
      names.each do |name|
        if name.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          valid << name
        else
          summary[bucket] << TextNormalizer.to_utf8(name)
        end
      end
      valid.sort
    end

    def process_worktrees(summary, dry_run:)
      return unless Dir.exist?(@config.worktrees_dir)

      chain_busy = chain_running?
      valid_utf8_names(Dir.children(@config.worktrees_dir), summary, "skipped_unsafe").each do |name|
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

      valid_utf8_names(Dir.children(@config.worktree_meta_dir), summary, "skipped_unsafe").each do |filename|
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

    # Reaps private hooks dirs orphaned by a crashed/SIGKILLed process, which
    # never ran WorktreeManager's at_exit cleanup. A live dir holds an exclusive
    # flock on its sibling "<dir>.lock"; acquiring that lock (LOCK_EX|LOCK_NB)
    # proves the owner is gone. Dir.children + prefix checks instead of
    # Dir.glob so glob metacharacters in KLIM_DATA_DIR cannot weaken the sweep
    # (see chain_running?).
    def sweep_orphan_no_hooks_dirs(summary, dry_run:)
      return unless Dir.exist?(@config.data_dir)

      valid_utf8_names(Dir.children(@config.data_dir), summary, "skipped_unsafe_no_hooks").each do |name|
        if no_hooks_lock_entry?(name)
          sweep_orphan_no_hooks_lock(name, summary, dry_run: dry_run)
        elsif name.start_with?(NO_HOOKS_DIR_PREFIX)
          sweep_orphan_no_hooks_dir(name, summary, dry_run: dry_run)
        end
      end
    rescue SystemCallError
      # The data dir could not be enumerated (or vanished mid-scan): fail safe
      # and delete nothing.
      nil
    end

    def no_hooks_lock_entry?(name)
      name.start_with?(NO_HOOKS_DIR_PREFIX) && name.end_with?(".lock")
    end

    def sweep_orphan_no_hooks_dir(name, summary, dry_run:)
      dir = File.join(@config.data_dir, name)
      # Never follow a symlink, and only consider direct-child directories.
      if File.symlink?(dir) || !File.directory?(dir)
        summary["skipped_unsafe_no_hooks"] << name
        return
      end

      lock_path = "#{dir}.lock"
      # A symlinked owner lock is untrustworthy: never delete the dir on it.
      if File.symlink?(lock_path)
        summary["skipped_unsafe_no_hooks"] << name
        return
      end

      if File.exist?(lock_path)
        reap_locked_no_hooks_dir(dir, name, lock_path, summary, dry_run: dry_run)
      else
        reap_unlocked_no_hooks_dir(dir, name, summary, dry_run: dry_run)
      end
    rescue Errno::ENOENT
      nil
    rescue SystemCallError
      # Could not prove anything about this entry: keep it and never delete.
      summary["skipped_unsafe_no_hooks"] << name
    end

    def reap_locked_no_hooks_dir(dir, name, lock_path, summary, dry_run:)
      case no_hooks_owner_gone?(lock_path)
      when nil
        # Could not open the lock to probe it: fail safe, delete nothing.
        summary["skipped_unsafe_no_hooks"] << name
      when false
        summary["skipped_active_no_hooks"] << name
      else
        if dry_run
          summary["removed_no_hooks"] << name
        else
          remove_no_hooks_orphan(dir, lock_path, name, summary)
        end
      end
    end

    def reap_unlocked_no_hooks_dir(dir, name, summary, dry_run:)
      # A legacy pre-lock dir (or one whose owner could not claim a lock):
      # only reap once it is comfortably older than any live creation could be.
      if Time.now - File.mtime(dir) < NO_HOOKS_ORPHAN_GRACE_SECONDS
        summary["skipped_active_no_hooks"] << name
        return
      end

      if dry_run
        summary["removed_no_hooks"] << name
        return
      end

      FileUtils.rm_rf(dir)
      if File.exist?(dir) || File.symlink?(dir)
        summary["failed_no_hooks"] << name
      else
        summary["removed_no_hooks"] << name
      end
    end

    # Probes whether the owner lock is free: true means the owning process is
    # gone (orphan), false means it is still held (live), nil means the lock
    # could not be opened (fail safe).
    def no_hooks_owner_gone?(lock_path)
      mode = File::RDWR
      mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      File.open(lock_path, mode) do |file|
        if file.flock(File::LOCK_EX | File::LOCK_NB)
          file.flock(File::LOCK_UN)
          true
        else
          false
        end
      end
    rescue SystemCallError
      # The lock vanished or could not be opened: fail safe.
      nil
    end

    def remove_no_hooks_orphan(dir, lock_path, name, summary)
      FileUtils.rm_rf(dir)
      FileUtils.rm_f(lock_path)
      if File.exist?(dir) || File.symlink?(dir)
        summary["failed_no_hooks"] << name
      else
        summary["removed_no_hooks"] << name
      end
    end

    # Removes a stray "klim-no-hooks-*.lock" whose directory is already gone.
    # Never touches a symlink, and never removes a lock that is still held
    # (which includes this process's own lock, if any).
    def sweep_orphan_no_hooks_lock(name, summary, dry_run:)
      lock_path = File.join(@config.data_dir, name)
      return if File.symlink?(lock_path) || !File.file?(lock_path)

      dir = File.join(@config.data_dir, name.delete_suffix(".lock"))
      return if File.exist?(dir) || File.symlink?(dir)

      owner_gone = no_hooks_owner_gone?(lock_path)
      return if owner_gone.nil? || !owner_gone

      if dry_run
        summary["removed_no_hooks"] << name
        return
      end

      FileUtils.rm_f(lock_path)
      summary["removed_no_hooks"] << name unless File.exist?(lock_path) || File.symlink?(lock_path)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError
      summary["skipped_unsafe_no_hooks"] << name
    end

    # Chain run directories without a manifest are surfaced as `incomplete` by
    # ChainStore; GC removes them once they are old enough that no live run
    # could still be writing into them. Active chain locks always win.
    def sweep_incomplete_chain_runs(summary, dry_run:)
      return unless Dir.exist?(@config.chains_dir)
      return if chain_running?

      valid_utf8_names(Dir.children(@config.chains_dir), summary, "skipped_unsafe").each do |chain_id|
        next unless ResourceId.valid?(chain_id)

        runs_path = File.join(@config.chains_dir, chain_id, "runs")
        next if File.symlink?(File.join(@config.chains_dir, chain_id)) ||
                File.symlink?(runs_path) || !File.directory?(runs_path)

        valid_utf8_names(Dir.children(runs_path), summary, "skipped_unsafe").each do |run_id|
          next unless ResourceId.valid?(run_id)

          run_dir = File.join(runs_path, run_id)
          next if File.symlink?(run_dir) || !File.directory?(run_dir)

          manifest_path = File.join(run_dir, "manifest.json")
          next if File.exist?(manifest_path) || File.symlink?(manifest_path)
          next if Time.now - File.mtime(run_dir) < INCOMPLETE_RUN_GRACE_SECONDS
          next unless safe_incomplete_run_dir?(run_dir, runs_path)

          label = "#{chain_id}/#{run_id}"
          if dry_run
            summary["removed_incomplete_runs"] << label
            next
          end

          FileUtils.rm_rf(run_dir)
          summary["removed_incomplete_runs"] << label unless File.exist?(run_dir) || File.symlink?(run_dir)
        end
      end
    rescue SystemCallError
      nil
    end

    def safe_incomplete_run_dir?(run_dir, runs_path)
      root = File.realpath(runs_path)
      WorktreeManager.canonical_candidate(run_dir).start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def safe_worktree_path?(path)
      return false if File.symlink?(path)

      root = File.realpath(@config.worktrees_dir)
      candidate = WorktreeManager.canonical_candidate(path)
      candidate.start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def safe_manifest_path?(path)
      return false if File.symlink?(path)
      return false unless File.file?(path)

      root = File.realpath(@config.worktree_meta_dir)
      candidate = WorktreeManager.canonical_candidate(path)
      candidate.start_with?("#{root}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def worktree_entry_path(name)
      return nil if name.empty? || name == "." || name == ".." || name.match?(%r{[/\\]})

      entry = File.join(@config.worktrees_dir, name)
      safe_worktree_path?(entry) ? entry : nil
    end

    def read_meta(name, entry)
      path = File.join(@config.worktree_meta_dir, "#{name}.json")
      return nil unless safe_manifest_path?(path)

      parsed = AtomicFile.read_utf8_json(path, max_bytes: MAX_META_BYTES)
      return nil unless parsed
      return nil unless ResourceId.valid?(parsed["job_id"].to_s)

      worktree_dir = parsed["worktree_dir"].to_s
      return nil unless worktree_dir.valid_encoding?
      return nil if worktree_dir.strip.empty?
      return nil unless WorktreeManager.canonical_candidate(worktree_dir) == WorktreeManager.canonical_candidate(entry)

      parsed
    rescue SystemCallError, EncodingError, ArgumentError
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
