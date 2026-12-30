# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"
require "tmpdir"
require_relative "atomic_file"
require_relative "git_inspector"
require_relative "log_sanitizer"
require_relative "resource_id"

module AuditManager
  # Manages ephemeral Git worktrees for isolated `worktree_write` and
  # `worktree_autonomous` job runs. Never touches the user's active branch or working tree.
  class WorktreeManager
    SAFE_TAG_REGEX = /\A[a-zA-Z0-9_-]{1,64}\z/
    KLIM_BRANCH_REGEX = %r{\Aklim/[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}/[a-zA-Z0-9_-]{1,64}\z}
    # D/F conflicts on refs/heads/... do not create the candidate ref, so
    # branch_exists? alone cannot detect them; update-ref reports them in these forms.
    REF_COLLISION_REGEX = /cannot lock ref|reference already exists|exists; cannot create/
    WORKTREE_MODES = %w[worktree_write worktree_autonomous].freeze
    MAX_BRANCH_SUFFIX_ATTEMPTS = 5
    NO_HOOKS_DIR_PREFIX = "klim-no-hooks-"
    NO_HOOKS_LOCK_ATTEMPTS = 5
    NO_HOOKS_MUTEX = Mutex.new
    @no_hooks_dirs = {}
    @no_hooks_cleanup_registered = false

    def self.worktree_mode?(mode)
      WORKTREE_MODES.include?(mode.to_s)
    end

    def self.autonomous_mode?(mode)
      mode.to_s == "worktree_autonomous"
    end

    def self.klim_branch?(branch)
      branch.to_s.match?(KLIM_BRANCH_REGEX)
    end

    # Resolves the default branch's base revspec using inert git inspection.
    def self.default_base_ref(repo_dir, env: GitInspector::UNSET_ENV)
      GitInspector.default_base_ref(repo_dir, env: env)
    end

    # Canonicalizes a (possibly not-yet-existing) path by resolving the
    # existing parent directory, so symlinked data dirs compare correctly
    # on both sides instead of realpath-root vs unresolved-candidate
    # mismatches. Shared with WorktreeGC.
    def self.canonical_candidate(path)
      expanded = File.expand_path(path)
      real_parent = File.realpath(File.dirname(expanded))
      File.join(real_parent, File.basename(expanded))
    rescue SystemCallError
      expanded
    end

    # Full-realpath variant for paths that are expected to exist (repo dirs
    # compared by Runner/ChainRunner): a symlinked leaf resolves too, unlike
    # `canonical_candidate`, which intentionally leaves the leaf unresolved
    # for not-yet-existing paths. Both fall back to the expanded path.
    def self.canonical_path(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    # An empty directory is the only portable way to point hooksPath at "no
    # hooks"; a missing path makes git fall back to the default hooks dir.
    # Dir.mktmpdir creates a private (0700) unpredictable directory, so
    # another local user/agent cannot plant hooks or a symlink there the
    # way they could in a fixed shared /tmp path. Memoized per process and
    # recreated if deleted or replaced with a symlink; klim never writes hooks
    # into it.
    #
    # Each dir also owns a sibling "<dir>.lock" whose exclusive flock is
    # claimed BEFORE the dir is created, so WorktreeGC can never mistake a live
    # dir for an orphan during the mkdir->lock window. The empty dir itself
    # stays hook-free (core.hooksPath portability relies on it); the lock is
    # what lets WorktreeGC tell a live dir from one orphaned by a crash or
    # SIGKILL, which never runs the at_exit cleanup below.
    def self.no_hooks_dir(base_dir = nil)
      NO_HOOKS_MUTEX.synchronize do
        base = base_dir.to_s.strip.empty? ? Dir.tmpdir : File.expand_path(base_dir.to_s)
        entry = (@no_hooks_dirs ||= {})[base]
        if entry && entry[0] == Process.pid && File.directory?(entry[1]) && !File.symlink?(entry[1])
          return entry[1]
        end

        unless File.directory?(base)
          FileUtils.mkdir_p(base)
          File.chmod(0o700, base) unless Platform.windows?
        end
        dir, lock_file = if (claim = claim_no_hooks_dir(base))[0]
                           claim
                         else
                           # Fail closed: an unprotected dir under `base` could be
                           # reaped by WorktreeGC mid-run. Pre-#253 hook-free dirs
                           # lived in Dir.tmpdir, outside GC's data_dir sweep, so
                           # keep that hook-free isolation as fallback.
                           [Dir.mktmpdir(NO_HOOKS_DIR_PREFIX, Dir.tmpdir), nil]
                         end
        @no_hooks_dirs[base] = [Process.pid, dir, lock_file]
        register_no_hooks_cleanup!
        dir
      end
    end

    # Atomically reserves "<base>/klim-no-hooks-<random>.lock" with an exclusive
    # non-blocking flock, then creates the empty hooks dir. Returns [dir, lock]
    # or [nil, nil] if the owner lock could not be claimed.
    def self.claim_no_hooks_dir(base)
      NO_HOOKS_LOCK_ATTEMPTS.times do
        dir = File.join(base, "#{NO_HOOKS_DIR_PREFIX}#{SecureRandom.hex(12)}")
        lock_file = open_no_hooks_lock("#{dir}.lock")
        next unless lock_file

        unless lock_file.flock(File::LOCK_EX | File::LOCK_NB)
          close_no_hooks_lock(lock_file)
          next
        end

        begin
          Dir.mkdir(dir, 0o700)
          File.chmod(0o700, dir) unless Platform.windows?
          return [dir, lock_file]
        rescue Errno::EEXIST
          close_no_hooks_lock(lock_file)
          FileUtils.rm_f("#{dir}.lock")
          next
        rescue StandardError, NotImplementedError
          close_no_hooks_lock(lock_file)
          FileUtils.rm_rf(dir) if File.directory?(dir) && !File.symlink?(dir)
          FileUtils.rm_f("#{dir}.lock")
          return [nil, nil]
        end
      end
      [nil, nil]
    end
    private_class_method :claim_no_hooks_dir

    def self.open_no_hooks_lock(lock_path)
      mode = File::RDWR | File::CREAT | File::EXCL
      mode |= File::NOFOLLOW if !Platform.windows? && defined?(File::NOFOLLOW)
      # File.new (not File.open) keeps the descriptor open on purpose: the lock
      # is held for the whole process lifetime, so the block form would release
      # it immediately.
      File.new(lock_path, mode, 0o600)
    rescue StandardError, NotImplementedError
      nil
    end
    private_class_method :open_no_hooks_lock

    def self.close_no_hooks_lock(lock_file)
      lock_file.flock(File::LOCK_UN)
      lock_file.close unless lock_file.closed?
    rescue StandardError, NotImplementedError
      nil
    end
    private_class_method :close_no_hooks_lock

    def self.register_no_hooks_cleanup!
      return if @no_hooks_cleanup_registered

      @no_hooks_cleanup_registered = true
      at_exit do
        next unless NO_HOOKS_MUTEX.try_lock

        begin
          entries = (@no_hooks_dirs || {}).values.select { |pid, _, _| pid == Process.pid }
        ensure
          NO_HOOKS_MUTEX.unlock
        end
        entries.each { |_pid, dir, lock_file| cleanup_no_hooks_entry(dir, lock_file) }
      end
    end
    private_class_method :register_no_hooks_cleanup!

    # Best-effort removal that never raises (an at_exit handler must not mask
    # the real exit). The owner lock is released before deletion because
    # Windows cannot delete a file that is still open.
    def self.cleanup_no_hooks_entry(dir, lock_file)
      return if dir.to_s.empty?

      lock_file.close if lock_file && !lock_file.closed?
      FileUtils.rm_rf(dir) if File.directory?(dir) && !File.symlink?(dir)
      FileUtils.rm_f("#{dir}.lock")
    rescue StandardError, NotImplementedError
      nil
    end
    private_class_method :cleanup_no_hooks_entry

    def initialize(config)
      @config = config
    end

    # Opt-in refresh of the `origin` remote before base-ref resolution:
    # `KLIM_FETCH_BEFORE_RUN=1` (or `klim run --fetch` / `klim chains run --fetch`).
    # The remote name is fixed so no user input reaches git argv, and the call
    # inherits ProcessRunner's default timeout and inert environment. Clear
    # credential helpers / askpass so a 401 challenge cannot execute repo-local
    # credential.helper commands, disable terminal prompts, and fail closed on
    # repo-local config that can execute code during fetch (ext:: transport,
    # uploadpack, core.sshCommand, url.*.insteadOf -> ext::).
    def fetch_origin!(repo_dir)
      return unless @config.fetch_before_run?

      unsafe_keys = GitInspector.unsafe_fetch_config(repo_dir)
      if unsafe_keys.nil? || !unsafe_keys.empty?
        detail = if unsafe_keys.nil?
                   "repo-local git configuration could not be read inertly"
                 else
                   "repo-local git configuration sets unsafe fetch keys (#{unsafe_keys.map { |k| LogSanitizer.sanitize_message(k) }.join(", ")})"
                 end
        raise ValidationError,
              "Cannot fetch origin for '#{repo_dir}' because #{detail}. " \
              "To fix, remove those entries from '#{repo_dir}/.git/config' or unset KLIM_FETCH_BEFORE_RUN."
      end

      _out, err, st = git_capture("fetch", "--prune", "origin", chdir: repo_dir,
                                                                git_options: [
                                                                  "-c", "credential.helper=", "-c", "core.askPass=",
                                                                  "-c", "protocol.ext.allow=never"
                                                                ],
                                                                env: { "GIT_TERMINAL_PROMPT" => "0" })
      return if st.success?

      raise ValidationError,
            "Cannot fetch origin for '#{repo_dir}' because git fetch failed: #{LogSanitizer.sanitize_message(err.strip)}. " \
            "To fix, check the 'origin' remote and network access, or unset KLIM_FETCH_BEFORE_RUN."
    end

    # Removes a worktree preserved by a chain step. Refuses paths outside the
    # configured worktrees dir and keeps the isolated branch intact (branch
    # deletion is a separate, explicit helper).
    def cleanup_preserved_worktree!(repo_dir, worktree_dir)
      ensure_within_worktrees_dir!(worktree_dir)
      cleanup_worktree!(repo_dir, worktree_dir, nil, keep_branch: true)
    end

    # Deletes a Klim-managed `klim/<job>/<tag>` branch with inert git. Refuses
    # any other branch name so cleanup can never touch a user's branch.
    def delete_klim_branch!(repo_dir, branch)
      unless self.class.klim_branch?(branch)
        raise ValidationError, "Cannot delete branch '#{LogSanitizer.sanitize_message(branch)}' because it is not a Klim-managed branch. To fix, only delete 'klim/<job>/<tag>' branches."
      end

      _out, err, st = git_capture("branch", "-D", branch, chdir: repo_dir)
      return true if st.success?

      raise CleanupError, "Cannot delete Klim branch '#{LogSanitizer.sanitize_message(branch)}' because git branch -D failed: #{LogSanitizer.sanitize_message(err)}. " \
                          "To fix, inspect the branch in '#{LogSanitizer.sanitize_message(repo_dir)}' and delete it manually."
    end

    # Creates an isolated git worktree on a new branch `klim/<job_id>/<tag>`
    # cut from `base_ref` (a branch, tag, remote-tracking ref, or commit;
    # defaults to HEAD), or attaches an existing `klim/...` branch when
    # `continue_branch` is given (then `base_ref` is ignored and the result
    # reports the continued branch as its base).
    # Yields { path:, branch:, base_commit:, reused_branch:, base_ref: },
    # commits any resulting changes locally on that isolated branch, removes
    # the worktree directory (and deletes newly created branches if no changes
    # were made), and returns a summary hash whose "base_ref" is the revspec
    # the branch was actually cut from (for history/report observability).
    # When given, `interrupt_context` is populated with the preserved worktree
    # result if the block exits abnormally (including Interrupt).
    def with_isolated_worktree(repo_dir:, job_id:, timestamp_tag:, base_ref: "HEAD", continue_branch: nil, base_source: nil, interrupt_context: nil)
      unless ResourceId.valid?(job_id.to_s)
        raise ValidationError, "Cannot create worktree because job_id '#{LogSanitizer.sanitize_message(job_id)}' is invalid."
      end
      unless timestamp_tag.to_s.valid_encoding? && timestamp_tag.to_s.match?(SAFE_TAG_REGEX)
        raise ValidationError, "Cannot create worktree because timestamp_tag '#{LogSanitizer.sanitize_message(timestamp_tag)}' is invalid."
      end
      unless Dir.exist?(repo_dir)
        raise ValidationError, "Cannot create worktree because repo_dir does not exist: #{repo_dir}"
      end

      bare_out, _bare_err, bare_st = git_capture("config", "--local", "--bool", "core.bare", chdir: repo_dir)
      if bare_st.success? && bare_out.strip == "true"
        if File.exist?(File.join(repo_dir, ".git"))
          raise ValidationError, "Cannot create worktree because '#{repo_dir}' has core.bare=true. To fix, run 'git config --local core.bare false' in '#{repo_dir}'."
        end

        raise ValidationError, "Cannot create worktree because '#{repo_dir}' is a bare Git repository with no working tree. To fix, point repo_dir at a normal clone or checkout with a working tree."
      end

      top_out, top_err, top_st = git_capture("rev-parse", "--show-toplevel", chdir: repo_dir)
      unless top_st.success?
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' is not a Git repository: #{top_err.strip}"
      end
      if File.realpath(top_out.strip) != File.realpath(repo_dir)
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' is not the Git repository root (root is '#{top_out.strip}'). To fix, point repo_dir to the repository root."
      end

      @config.ensure_directories!
      # Keep the filesystem path compact: long job IDs plus nested test socket
      # paths can exceed Linux's 108-byte AF_UNIX sun_path limit. The readable
      # job ID and timestamp stay in the branch name and metadata manifest.
      worktree_path = File.expand_path(File.join(@config.worktrees_dir, SecureRandom.hex(6)))
      ensure_within_worktrees_dir!(worktree_path)

      reused_branch = !continue_branch.to_s.strip.empty?
      branch = nil
      branch_state = { branch: nil, preexisting: true }
      creation_succeeded = false
      begin
        if reused_branch
          branch = continue_branch.to_s.strip
          base_commit = attach_existing_branch!(repo_dir, worktree_path, branch)
        else
          base_commit = create_new_branch!(repo_dir, worktree_path, job_id, timestamp_tag, base_ref, branch_state: branch_state)
          branch = branch_state[:branch]
        end
        creation_succeeded = true
      ensure
        # `git worktree add` can fail after creating the directory, branch or
        # admin entry (e.g. via a failing post-checkout hook). Roll back any
        # partial creation so nothing leaks to WorktreeGC as skipped_unknown,
        # while never deleting a branch that already existed beforehand.
        rollback_worktree_creation!(repo_dir, worktree_path, branch_state[:branch], keep_branch: branch_state[:preexisting]) unless creation_succeeded
      end
      result = {
        "branch" => branch,
        "worktree_dir" => worktree_path,
        "repo_dir" => File.expand_path(repo_dir),
        "kept_branch" => reused_branch,
        "reused_branch" => reused_branch,
        "base_ref" => reused_branch ? branch : base_ref.to_s.strip,
        "base_source" => base_source.to_s.strip,
        "base_commit" => base_commit[0, 7],
        "head_commit" => base_commit[0, 7],
        "changed_files" => [],
        "diff_stat" => ""
      }

      completed = false
      begin
        write_worktree_meta!(worktree_path, job_id: job_id, branch: branch, repo_dir: repo_dir, timestamp_tag: timestamp_tag)
        yield({ path: worktree_path, branch: branch, base_commit: base_commit, reused_branch: reused_branch,
                base_ref: result["base_ref"], job_id: job_id })
        finalize_changes!(worktree_path, base_commit, job_id, timestamp_tag, result)
        completed = true
      ensure
        # Any exception or interrupt (including non-StandardError such as
        # Interrupt) skips finalize_changes!, so the worktree may still hold
        # uncommitted agent changes. Preserve both worktree and branch instead
        # of force-removing them; on finalize failure this is already set.
        # Track completion locally: $ERROR_INFO would still hold an outer
        # rescue's exception when this method is called from a rescue block,
        # wrongly preserving a completely successful run.
        unless completed
          result["kept_branch"] = true
          result["preserve_worktree"] = true
          # Preserved worktree details must outlive an Interrupt/SystemExit so
          # Runner and ChainRunner can name them in the interrupted run record.
          interrupt_context[:worktree_result] = result.dup if interrupt_context
        end
        unless result["preserve_worktree"]
          begin
            cleanup_worktree!(repo_dir, worktree_path, branch, keep_branch: result["kept_branch"])
          rescue StandardError => e
            # CleanupError is expected, but a system call or encoding error
            # must not silently skip the cleanup report. The warning is
            # best-effort: a sanitizer failure must not mask the cleanup error.
            begin
              warn("Klim: #{LogSanitizer.sanitize_message(e.message)}")
            rescue StandardError
              warn("Klim: worktree cleanup failed (#{e.class})")
            end
            raise e
          end
        end
      end

      result
    end

    private

    # Best-effort rollback of partial creation; each step is independent so a
    # missing admin entry or branch does not prevent removing the directory,
    # and warnings never mask the original creation error.
    def rollback_worktree_creation!(repo_dir, worktree_path, branch, keep_branch:)
      rollback_step!("git worktree remove --force") do
        git_capture("worktree", "remove", "--force", worktree_path, chdir: repo_dir)
      end
      rollback_step!("worktree directory removal") do
        remove_worktree_dir!(worktree_path) if File.exist?(worktree_path) || File.symlink?(worktree_path)
      end
      rollback_step!("worktree manifest removal") { FileUtils.rm_f(worktree_meta_path(worktree_path)) }
      rollback_step!("git worktree prune") { git_capture("worktree", "prune", chdir: repo_dir) }
      rollback_step!("git branch -D") do
        git_capture("branch", "-D", branch, chdir: repo_dir) unless keep_branch || branch.to_s.empty?
      end
    end

    def rollback_step!(action)
      yield
    rescue StandardError => e
      begin
        warn("Klim: worktree creation rollback failed at #{action}: #{LogSanitizer.sanitize_message(e.message)}")
      rescue StandardError
        warn("Klim: worktree creation rollback failed at #{action} (#{e.class})")
      end
    end

    def attach_existing_branch!(repo_dir, worktree_path, branch)
      unless self.class.klim_branch?(branch)
        raise ValidationError, "Cannot reuse branch '#{branch}' because only isolated 'klim/<job>/<tag>' branches may be continued."
      end

      base_commit, err, st = git_capture("rev-parse", "--verify", "refs/heads/#{branch}^{commit}", chdir: repo_dir)
      unless st.success?
        raise ValidationError, "Cannot reuse branch '#{branch}' because it does not exist locally in '#{repo_dir}': #{err.strip}"
      end

      _out, add_err, add_st = git_capture("worktree", "add", worktree_path, branch, chdir: repo_dir)
      unless add_st.success?
        raise ValidationError, "Cannot attach git worktree for existing branch '#{branch}': #{add_err.strip}"
      end

      base_commit.strip
    end

    def branch_exists?(repo_dir, branch)
      _out, err, st = git_capture("rev-parse", "--verify", "--quiet", "refs/heads/#{branch}", chdir: repo_dir)
      return true if st.success?
      return false if st.exitstatus == 1

      raise ValidationError, "Cannot verify branch '#{branch}' in '#{repo_dir}': #{err.strip}"
    end

    def zero_oid_for(repo_dir)
      # Fail closed: any error here (e.g. ValidationError from an inert git
      # env) must propagate rather than silently using a SHA-1 zero OID.
      out, _err, st = git_capture("rev-parse", "--show-object-format", chdir: repo_dir)
      st.success? && out.strip == "sha256" ? "0" * 64 : "0" * 40
    end

    def create_new_branch!(repo_dir, worktree_path, job_id, timestamp_tag, base_ref, branch_state:)
      ref = base_ref.to_s.strip
      ref = "HEAD" if ref.empty?
      if ref.start_with?("-")
        raise ValidationError, "Cannot create worktree because base_ref '#{ref}' is invalid."
      end

      base_commit, err, st = git_capture("rev-parse", "--verify", "#{ref}^{commit}", chdir: repo_dir)
      unless st.success?
        hint = ref == "HEAD" ? "" : " To fix, check that the ref exists in '#{repo_dir}' (for a remote-tracking ref such as 'origin/main', run 'git fetch' first or opt in with KLIM_FETCH_BEFORE_RUN=1 / --fetch; Klim never fetches on its own otherwise)."
        raise ValidationError, "Cannot create worktree because '#{repo_dir}' has no valid commit for '#{ref}': #{err.strip}.#{hint}"
      end

      base_commit = base_commit.strip
      zero_oid = zero_oid_for(repo_dir)

      MAX_BRANCH_SUFFIX_ATTEMPTS.times do
        candidate = "klim/#{job_id}/#{timestamp_tag}-#{SecureRandom.hex(4)}"
        _out, ref_err, ref_st = git_capture("update-ref", "refs/heads/#{candidate}", base_commit, zero_oid, chdir: repo_dir)
        unless ref_st.success?
          next if ref_err.to_s.match?(REF_COLLISION_REGEX) || branch_exists?(repo_dir, candidate)

          raise ValidationError, "Cannot create branch '#{candidate}' in '#{repo_dir}': #{ref_err.strip}"
        end

        branch_state[:branch] = candidate
        branch_state[:preexisting] = false
        _out, add_err, add_st = git_capture("worktree", "add", worktree_path, candidate, chdir: repo_dir)
        unless add_st.success?
          raise ValidationError, "Cannot create git worktree '#{candidate}': #{add_err.strip}"
        end

        return base_commit
      end

      raise ValidationError, "Cannot create worktree because a unique branch name could not be allocated for job '#{job_id}' after #{MAX_BRANCH_SUFFIX_ATTEMPTS} attempts."
    end

    def finalize_changes!(worktree_path, base_commit, job_id, timestamp_tag, result)
      return unless Dir.exist?(worktree_path)

      # --untracked-files=all overrides any repo-local
      # status.showUntrackedFiles=no, which would hide newly created agent
      # files from this check; the worktree would then be removed as "clean"
      # and the agent's work lost with it.
      porcelain, status_err, st = git_capture("status", "--porcelain", "--untracked-files=all", chdir: worktree_path)
      unless st.success?
        preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git status",
                                                   detail: status_err, raw_output: combined_output("", status_err))
      end

      unless porcelain.strip.empty?
        if @config.autocommit?
          add_out, add_err, add_st = git_capture("add", "-A", chdir: worktree_path)
          unless add_st.success?
            preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git add -A",
                                                       detail: add_err, raw_output: combined_output(add_out, add_err))
          end

          # Route the commit through the same inert git_capture path as
          # `git add`: --no-verify alone still lets fsmonitor, filters and
          # non-verify hooks (prepare-commit-msg, post-commit,
          # reference-transaction, post-index-change) execute repo-local code.
          # With KLIM_RUN_HOOKS=1 the operator opts into the repo's own hooks
          # (core.hooksPath) and --no-verify is dropped; inert env and
          # commit.gpgsign=false still apply.
          # The commit identity is the target repo's own git configuration
          # (local > global user.name/user.email, or GIT_AUTHOR_*/GIT_COMMITTER_*
          # env): Klim never substitutes its own author on the user's branches.
          # An operator may still pin an identity for scheduled runs via the
          # KLIM_COMMIT_USER_NAME / KLIM_COMMIT_USER_EMAIL env vars.
          commit_git_options = ["-c", "commit.gpgsign=false"]
          commit_user_name = ENV["KLIM_COMMIT_USER_NAME"].to_s.strip
          commit_user_email = ENV["KLIM_COMMIT_USER_EMAIL"].to_s.strip
          commit_git_options.push("-c", "user.name=#{commit_user_name}") unless commit_user_name.empty?
          commit_git_options.push("-c", "user.email=#{commit_user_email}") unless commit_user_email.empty?
          commit_args = ["commit"]
          commit_args << "--no-verify" unless @config.run_hooks?
          commit_args.push("-m", "klim(#{job_id}): automated changes from run #{timestamp_tag}")
          commit_out, commit_err, commit_st = git_capture(
            *commit_args,
            chdir: worktree_path,
            # Autonomous commits must never depend on the user's signing setup:
            # the branch is isolated and CI/review re-run checks.
            git_options: commit_git_options,
            allow_hooks: @config.run_hooks?
          )
          unless commit_st.success?
            preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git commit",
                                                       detail: commit_err, raw_output: combined_output(commit_out, commit_err))
          end
        else
          result["autocommit_skipped"] = true
          result["kept_branch"] = true
          result["preserve_worktree"] = true
          warn_sanitized("Autocommit disabled (KLIM_AUTOCOMMIT=0); preserving uncommitted changes in worktree '#{worktree_path}' on branch '#{result["branch"]}' for inspection.")
        end
      end

      ahead_out, ahead_err, ahead_st = git_capture("rev-list", "--count", "#{base_commit}..HEAD", chdir: worktree_path)
      unless ahead_st.success?
        preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git rev-list",
                                                   detail: ahead_err, raw_output: combined_output(ahead_out, ahead_err))
      end
      commits_ahead = ahead_out.strip.to_i
      return unless commits_ahead > 0

      diff_stat, diff_err, diff_st = git_capture("diff", "--stat", "#{base_commit}..HEAD", chdir: worktree_path)
      unless diff_st.success?
        preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git diff",
                                                   detail: diff_err, raw_output: combined_output(diff_stat, diff_err))
      end
      files_out, files_err, files_st = git_capture("diff", "--name-only", "#{base_commit}..HEAD", chdir: worktree_path)
      unless files_st.success?
        preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git diff --name-only",
                                                   detail: files_err, raw_output: combined_output(files_out, files_err))
      end
      head_out, head_err, head_st = git_capture("rev-parse", "--short", "HEAD", chdir: worktree_path)
      unless head_st.success?
        preserve_and_raise!(result, worktree_path, branch: result["branch"], action: "git rev-parse --short HEAD",
                                                   detail: head_err, raw_output: combined_output(head_out, head_err))
      end

      result["kept_branch"] = true
      result["head_commit"] = head_out.strip unless head_out.strip.empty?
      result["changed_files"] = files_out.lines.map(&:strip).reject(&:empty?)
      result["diff_stat"] = diff_stat.to_s.strip
    end

    # Marks the worktree/branch as preserved (cleanup must not delete them)
    # and raises so the run is recorded as failed with the full git output.
    def preserve_and_raise!(result, worktree_path, branch:, action:, detail:, raw_output: "")
      result["kept_branch"] = true
      result["preserve_worktree"] = true
      raise WorktreeFinalizeError.new(
        "Cannot finalize worktree changes because #{action} failed: #{detail.to_s.strip}. To fix, inspect the preserved worktree at '#{worktree_path}' on branch '#{branch}'.",
        raw_output: raw_output
      )
    end

    def warn_sanitized(message)
      warn("Klim: #{LogSanitizer.sanitize_message(message)}")
    rescue StandardError
      warn("Klim: worktree warning could not be displayed")
    end

    def combined_output(stdout, stderr)
      out = stdout.to_s
      err = stderr.to_s
      return "" if out.empty? && err.empty?
      return err if out.empty?
      return out if err.empty?

      out.end_with?("\n") ? "#{out}#{err}" : "#{out}\n#{err}"
    end

    def worktree_meta_path(worktree_path)
      File.join(@config.worktree_meta_dir, "#{File.basename(worktree_path)}.json")
    end

    def write_worktree_meta!(worktree_path, job_id:, branch:, repo_dir:, timestamp_tag:)
      AtomicFile.write_json(worktree_meta_path(worktree_path), {
                              "worktree_dir" => worktree_path,
                              "job_id" => job_id,
                              "branch" => branch,
                              "repo_dir" => File.expand_path(repo_dir),
                              "timestamp_tag" => timestamp_tag,
                              "created_at" => Time.now.utc.iso8601
                            })
    end

    # Every git invocation that touches the worktree or the user's repo goes
    # through here, so untrusted repo-local config cannot execute code:
    # GitInspector neutralizes fsmonitor and clean/smudge/process filters, and
    # core.hooksPath disables prepare-commit-msg, post-commit,
    # reference-transaction and friends (the commit also passes --no-verify
    # unless hooks are explicitly allowed). `allow_hooks: true` (opt-in via
    # KLIM_RUN_HOOKS=1) omits the hooksPath override for the finalize commit
    # only; inert env still applies.
    def git_capture(*, chdir:, git_options: [], allow_hooks: false, env: {})
      inert_env = inert_git_env_for(chdir).merge(env)
      hook_args = allow_hooks ? [] : ["-c", "core.hooksPath=#{self.class.no_hooks_dir(@config.data_dir)}"]
      ProcessRunner.capture("git", *GitInspector::INERT_GIT_OPTIONS, *git_options,
                            *hook_args,
                            *, chdir: chdir, env: inert_env)
    end

    # Fail closed, mirroring GitInspector.capture_inert_git: the
    # GIT_CONFIG_* filter overrides are ignored by git < 2.31 and a nil env
    # means the repo config could not be read inertly, so neither may fall
    # back to running git unprotected. Only successful envs are cached
    # (keyed by expanded path); a nil result is never cached as {}.
    def inert_git_env_for(chdir)
      key = File.expand_path(chdir)
      cache = (@inert_git_env ||= {})
      return cache[key] if cache.key?(key)

      unless GitInspector.git_supports_env_config?
        # git_supports_env_config? swallows spawn errors; re-probe so a
        # missing/unexecutable git surfaces its real error (ENOENT/EACCES)
        # instead of a misleading version error.
        ProcessRunner.capture("git", "version", chdir: chdir)
        raise ValidationError,
              "Cannot run git in '#{chdir}' because inert git configuration requires git >= 2.31. To fix, upgrade git."
      end

      env = GitInspector.inert_git_env(chdir: chdir)
      if env.nil?
        ProcessRunner.capture("git", "version", chdir: chdir)
        raise ValidationError,
              "Cannot run git in '#{chdir}' because inert git configuration could not be read. To fix, check the repository git configuration."
      end

      cache[key] = env
    end

    def ensure_within_worktrees_dir!(path)
      root = File.realpath(@config.worktrees_dir)
      candidate = self.class.canonical_candidate(path)
      return if candidate.start_with?("#{root}#{File::SEPARATOR}")

      raise ValidationError, "Cannot use worktree path outside '#{root}'."
    end

    def remove_worktree_dir!(worktree_path)
      FileUtils.rm_rf(worktree_path)
      return unless File.exist?(worktree_path) || File.symlink?(worktree_path)

      raise CleanupError, "Cannot clean up worktree because '#{LogSanitizer.sanitize_message(worktree_path)}' still exists after removal. To fix, inspect and remove it manually, then retry."
    end

    def cleanup_worktree!(repo_dir, worktree_path, branch, keep_branch:)
      begin
        ensure_within_worktrees_dir!(worktree_path)
      rescue ValidationError
        # Fall back to removing the expanded path when it is textually under
        # the configured worktrees directory; anything else is a real failure.
        expanded_root = File.expand_path(@config.worktrees_dir)
        unless File.expand_path(worktree_path).start_with?("#{expanded_root}#{File::SEPARATOR}")
          raise CleanupError, "Cannot clean up worktree because '#{LogSanitizer.sanitize_message(worktree_path)}' is outside '#{expanded_root}'. To fix, use a path under the configured worktrees directory."
        end

        remove_worktree_dir!(worktree_path)
        FileUtils.rm_f(worktree_meta_path(worktree_path))
        return true
      end
      _out, remove_err, remove_status = git_capture("worktree", "remove", "--force", worktree_path, chdir: repo_dir)
      unless remove_status.success?
        raise CleanupError, "Cannot clean up worktree because git worktree remove failed: #{LogSanitizer.sanitize_message(remove_err)}. To fix, inspect the worktree at '#{LogSanitizer.sanitize_message(worktree_path)}'."
      end

      remove_worktree_dir!(worktree_path)
      FileUtils.rm_f(worktree_meta_path(worktree_path))
      git_capture("worktree", "prune", chdir: repo_dir)
      git_capture("branch", "-D", branch, chdir: repo_dir) unless keep_branch
      true
    rescue CleanupError
      raise
    rescue StandardError => e
      raise CleanupError, "Cannot clean up worktree because #{e.class}: #{LogSanitizer.sanitize_message(e.message)}. To fix, check permissions and retry the run."
    end
  end
end
