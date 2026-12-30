# frozen_string_literal: true

require "json"
require "fileutils"
require "pathname"
require_relative "agent_registry"
require_relative "resource_id"
require_relative "text_normalizer"

module AuditManager
  class JobStore
    # Compatibility alias kept for external callers; ResourceId::PATTERN is
    # the single source of truth and no internal caller uses this constant.
    JOB_ID_REGEX = ResourceId::PATTERN
    ALLOWED_SOURCE_TYPES = %w[prompt inline file].freeze
    ALLOWED_WORKSPACE_MODES = %w[read_only worktree_write worktree_autonomous].freeze
    # report_dir is server-controlled. Persisting a client-supplied value
    # would register it as a report-access root and allow reads/deletes
    # outside the configured reports directory.
    WEB_IGNORED_ATTRS = %w[report_dir].freeze
    WORKSPACE_MODE_RANK = {
      "read_only" => 0,
      "worktree_write" => 1,
      "worktree_autonomous" => 2
    }.freeze
    # Opt-in worktree base: the revspec the isolated `klim/...` branch is cut
    # from when no chain step supplies an earlier branch. Mirrors the ref
    # rules git enforces on branch names (check-ref-format): no leading `-`
    # (option injection), no `..`/`@{`/control/space characters, no `~`/`^`/
    # `:`/`?`/`*`/`[`/`\\`, and no component starting with `.`, ending with
    # `.lock`, or empty. Resolution and the final `rev-parse` happen at run
    # time in WorktreeManager; this is the save-time lexical gate.
    BASE_REF_MAX_BYTES = 255
    BASE_REF_INVALID = /[[:cntrl:] ~^:?*\[\\]|@{|\.\.|\/\/|\A\/|\/\z|\A\.|\/\.|\.lock(?:\/|\z)|\A-/
    # Bound read-only script inspection during chain lint.
    MAX_LINT_SCRIPT_BYTES = 1024 * 1024

    # Single source of truth for workspace-mode escalation consent, shared by
    # the web form/API and the headless `klim jobs update` command.
    def self.requires_workspace_consent?(requested_mode, previous_mode:)
      requested_rank = WORKSPACE_MODE_RANK.fetch(requested_mode.to_s.strip, 0)
      previous_rank = WORKSPACE_MODE_RANK.fetch(previous_mode.to_s.strip, 0)
      requested_rank > 0 && requested_rank > previous_rank
    end

    def self.sanitize_web_attrs(attrs)
      attrs.reject { |key, _| WEB_IGNORED_ATTRS.include?(key.to_s) }
    end

    def initialize(config)
      @config = config
    end

    def all
      load_jobs.map { |job| hydrate_defaults(job) }
    end

    def find(job_id)
      all.find { |j| j["id"] == job_id }
    end

    def enabled_jobs
      all.select { |j| j["enabled"] == true }
    end

    # Default target repo for new jobs/drafts: the first configured job's
    # repo, otherwise the current working directory (never Klim's install dir).
    def default_repo_dir
      all.first&.dig("repo_dir") || Dir.pwd
    end

    def script_path_for(job_id)
      validate_job_id!(job_id)
      File.join(@config.inline_scripts_dir, "#{job_id}#{@config.default_script_ext}")
    end

    # Legacy location before inline scripts got their own namespace.
    def legacy_script_path_for(job_id)
      validate_job_id!(job_id)
      File.join(@config.scripts_dir, "#{job_id}#{@config.default_script_ext}")
    end

    def read_inline_script(job_id, legacy_owned: nil)
      legacy_owned = legacy_inline_record?(job_id) if legacy_owned.nil?
      read_inline_script_content(job_id, legacy_owned: legacy_owned) || @config.default_inline_script
    end

    # Read-only prompt/script text backing a job, used by chain lint.
    # Returns nil for missing, symlinked, unreadable, or oversized custom
    # scripts so callers fail closed instead of treating a step as harmless.
    def script_content(job)
      return nil unless job.is_a?(Hash)

      if job["source_type"].to_s == "prompt"
        return TextNormalizer.to_utf8(job["audit_prompt"].to_s)
      end

      path = job["script_path"].to_s
      return nil if path.empty? || File.symlink?(path) || !File.file?(path)

      real = job["source_type"].to_s == "inline" ? contained_script_realpath(path) : File.realpath(path)
      return nil unless real && File.file?(real)

      raw = File.open(real, "rb") { |file| file.read(MAX_LINT_SCRIPT_BYTES + 1) }.to_s
      return nil if raw.bytesize > MAX_LINT_SCRIPT_BYTES

      TextNormalizer.to_utf8(raw)
    rescue SystemCallError, EncodingError, ArgumentError, ValidationError
      nil
    end

    def save(attrs, inline_script: nil, creating: false)
      inline_script = TextNormalizer.to_utf8(inline_script)
      job = normalize_and_validate(attrs, inline_script: inline_script)

      with_job_lock!(job["id"], action: "update") do
        with_lock do
          migrate_legacy_inline_scripts_locked!
          jobs = all
          idx = jobs.index { |j| j["id"] == job["id"] }
          if creating && idx
            raise ValidationError, "Cannot create job '#{job["id"]}' because it already exists. To fix, choose a unique job ID."
          end

          if idx.nil?
            clash = ResourceId.clash_for(jobs, job["id"])
            if clash
              raise ValidationError, "Cannot save job '#{job["id"]}' because it conflicts with existing job '#{clash["id"]}' on case-insensitive filesystems. To fix, choose a different job ID."
            end
          end

          previous = idx ? jobs[idx] : nil
          legacy_owned = legacy_owned_record?(previous, job_id: job["id"])
          previous_had_inline_file = previous && previous["source_type"] == "inline" &&
                                     (File.exist?(script_path_for(job["id"])) ||
                                       (legacy_owned && File.exist?(legacy_script_path_for(job["id"]))))
          # Read the exact prior content for rollback; never fall back to the
          # default template, which would overwrite a custom unreadable script.
          previous_inline = previous_had_inline_file ? read_inline_script_content(job["id"], legacy_owned: legacy_owned) : nil
          begin
            if job["source_type"] == "inline"
              write_inline_script!(job["id"], inline_script.to_s)
              job["script_path"] = script_path_for(job["id"])
            end

            if idx
              jobs[idx] = job
            else
              jobs << job
            end

            write_jobs!(jobs)
          rescue StandardError
            # Roll the inline script back so a failed record write cannot
            # leave script content diverged from the stored job definition.
            restore_inline_script!(job["id"], previous_inline) if job["source_type"] == "inline"
            raise
          end

          # A job that stopped being inline must not leave its old script behind.
          if previous_had_inline_file && job["source_type"] != "inline"
            remove_inline_scripts!(job["id"], legacy_owned: legacy_owned)
          end
        end
      end

      job
    end

    # Validation-only entry point so dry-run previews can reject the same
    # records a real save would, without writing anything.
    def validate(attrs, inline_script: nil)
      normalize_and_validate(attrs, inline_script: TextNormalizer.to_utf8(inline_script))
    end

    def delete(job_id)
      validate_job_id!(job_id)

      with_job_lock!(job_id, action: "delete") do
        with_lock do
          jobs = all
          target = jobs.find { |j| j["id"] == job_id }
          return false unless target

          jobs.reject! { |j| j["id"] == job_id }
          write_jobs!(jobs)
          # Remove the inline script regardless of the current source_type so
          # stale files from an earlier inline period cannot survive deletion.
          remove_inline_scripts!(job_id, legacy_owned: legacy_owned_record?(target, job_id: job_id))
          true
        end
      end
    end

    def toggle_enabled!(job_id)
      update_enabled!(job_id) { |job| !job["enabled"] }
    end

    # Idempotent enable/disable used by the CLI: updates only the enabled flag
    # under the per-job and store locks, never rewriting inline script content.
    def set_enabled!(job_id, enabled)
      update_enabled!(job_id) { |_job| enabled ? true : false }
    end

    # Moves legacy inline scripts into scripts/inline/ under the store lock.
    # Unlike `all`, this mutates the filesystem; read-only callers never
    # trigger a write. Both paths are re-checked inside the lock so a
    # concurrent save cannot be clobbered by a stale migration.
    def migrate_legacy_inline_scripts!
      with_lock { migrate_legacy_inline_scripts_locked! }
    end

    private

    def contained_script_realpath(path)
      real = File.realpath(path)
      scripts_root = File.realpath(@config.scripts_dir)
      real.start_with?("#{scripts_root}#{File::SEPARATOR}") ? real : nil
    end

    # Reads the first existing inline script without ever substituting the
    # default template. Only genuinely missing paths are skipped; permission or
    # IO errors fail loudly so a custom script is never silently overwritten.
    # The legacy scripts/<id>.sh path belongs to the inline job only when the
    # stored record still points at it; otherwise it is the library namespace.
    def read_inline_script_content(job_id, legacy_owned: false)
      paths = [script_path_for(job_id)]
      paths << legacy_script_path_for(job_id) if legacy_owned
      paths.each do |path|
        next unless File.exist?(path)

        real = contained_script_realpath(path)
        unless real
          raise ValidationError, "Cannot read inline script for job '#{job_id}' because it resolves outside the scripts directory. To fix, remove the escaping symlink."
        end

        return TextNormalizer.to_utf8(File.binread(real))
      rescue Errno::ENOENT, Errno::ENOTDIR
        next
      end
      nil
    rescue SystemCallError => e
      raise ValidationError, "Cannot read inline script for job '#{job_id}' (#{e.message}). To fix, check file permissions or remove the broken script file."
    end

    def legacy_inline_record?(job_id)
      legacy_owned_record?(find(job_id), job_id: job_id)
    end

    def legacy_owned_record?(record, job_id:)
      return false unless record.is_a?(Hash) && record["source_type"] == "inline"

      record["script_path"] == legacy_script_path_for(job_id)
    end

    def update_enabled!(job_id, &decide)
      validate_job_id!(job_id)

      with_job_lock!(job_id, action: "update") do
        with_lock do
          jobs = all
          job = jobs.find { |j| j["id"] == job_id }
          return nil unless job

          job["enabled"] = decide.call(job)
          write_jobs!(jobs)
          job
        end
      end
    end

    # Runner holds locks/jobs/<job_id>.lock for an entire run. Take that same
    # lock non-blockingly before mutating a job or its inline script so delete,
    # toggle, and source-type changes cannot race a live run.
    def with_job_lock!(job_id, action:)
      @config.ensure_directories!
      path = File.join(@config.job_locks_dir, "#{job_id}.lock")
      result = nil
      claimed = AtomicFile.with_locked_open(path) { result = yield }
      return result if claimed

      raise JobLockedError, "Cannot #{action} job '#{job_id}' because it is currently running. To fix, wait for the run to finish and try again."
    end

    def load_jobs
      AtomicFile.load_records(@config.jobs_file, "jobs.json")
    end

    def normalize_and_validate(attrs, inline_script:)
      attrs = TextNormalizer.normalize_value(attrs)
      id = ResourceId.normalize(attrs["id"])
      validate_job_id!(id)

      name = require_present!(attrs["name"], "Cannot save job because name is empty. To fix, enter a job name.")
      repo_dir = require_present!(attrs["repo_dir"], "Cannot save job because repo_dir is empty. To fix, specify a local directory path.")
      source_type = validate_source_type!(attrs["source_type"])
      agent_type, agent_bin = resolve_agent_fields(attrs)
      agent_args = attrs["agent_args"].to_s.strip
      AgentRegistry.validate_agent_args!(agent_args, agent_type: agent_type)
      timeout_sec = validate_timeout!(attrs["timeout_sec"])
      script_path = resolve_script_path(source_type, id: id, attrs: attrs, inline_script: inline_script)
      workspace_mode = validate_workspace_mode!(attrs["workspace_mode"])

      audit_prompt = attrs["audit_prompt"].to_s
      if source_type == "prompt" && audit_prompt.strip.empty?
        raise ValidationError, "Cannot save job because audit_prompt is empty. To fix, enter a prompt or pass --prompt / --prompt-id."
      end

      report_dir = validate_report_dir!(attrs["report_dir"])

      cron_expr = attrs["cron_expr"].to_s.strip
      cron_expr = Config::DEFAULT_CRON_EXPR if cron_expr.empty?
      Scheduler.parse_cron(cron_expr)

      {
        "id" => id,
        "name" => name,
        "enabled" => parse_bool(attrs["enabled"]),
        "repo_dir" => File.expand_path(repo_dir),
        "workspace_mode" => workspace_mode,
        "agent_type" => agent_type,
        "agent_bin" => agent_bin,
        "agent_model" => attrs["agent_model"].to_s.strip,
        "agent_args" => agent_args,
        "base_ref" => validate_base_ref!(attrs["base_ref"]),
        "audit_prompt" => audit_prompt,
        "context_report_path" => validate_context_report_path!(attrs["context_report_path"]),
        "source_type" => source_type,
        "script_path" => script_path,
        "timeout_sec" => timeout_sec,
        "report_dir" => report_dir,
        "cron_expr" => cron_expr
      }
    end

    # Opt-in: a previously generated report whose Markdown is appended to
    # the prompt. Stored as a path only; resolution/containment happens at
    # run time via ReportStore#resolve_safe_path.
    # Opt-in: a git revspec (branch, remote-tracking ref, tag, or commit)
    # the isolated worktree branch is cut from on runs that no chain step
    # supplies an earlier branch for. Empty means the repo's current HEAD.
    # Stored as a name only; resolution/containment happens at run time via
    # WorktreeManager's inert `rev-parse --verify`.
    def validate_base_ref!(raw)
      ref = raw.to_s.strip
      return "" if ref.empty?
      unless ref.valid_encoding? && ref.bytesize <= BASE_REF_MAX_BYTES && !ref.match?(BASE_REF_INVALID)
        raise ValidationError, "Cannot save job because base_ref '#{LogSanitizer.sanitize_message(ref)}' is not a valid Git branch, tag, or commit reference. " \
                               "To fix, use a plain ref such as 'origin/main', 'main', or a commit hash without spaces or revision operators."
      end

      ref
    end

    def validate_context_report_path!(raw)
      path = raw.to_s.strip
      return "" if path.empty?
      raise ValidationError, "Cannot save job because context_report_path must be a .md file. To fix, use a report path ending in .md." unless path.end_with?(".md")

      path
    end

    def require_present!(raw, message)
      val = raw.to_s.strip
      raise ValidationError, message if val.empty?

      val
    end

    def validate_report_dir!(raw)
      report_dir = raw.to_s.strip
      report_dir = @config.reports_dir if report_dir.empty?
      expanded = File.expand_path(report_dir)

      if Pathname.new(expanded).root?
        raise ValidationError, "Cannot save job because report_dir cannot be the filesystem root ('#{expanded}'). To fix, choose a dedicated directory."
      end

      if File.exist?(expanded) && !File.directory?(expanded)
        raise ValidationError, "Cannot save job because report_dir '#{LogSanitizer.sanitize_message(expanded)}' is a file, not a directory. To fix, choose a directory path."
      end

      expanded
    end

    def validate_source_type!(raw)
      source_type = raw.to_s.strip
      source_type = Config::DEFAULT_SOURCE_TYPE if source_type.empty?
      return source_type if ALLOWED_SOURCE_TYPES.include?(source_type)

      raise ValidationError, "Cannot save job because source_type '#{LogSanitizer.sanitize_message(source_type)}' is invalid. To fix, choose 'prompt', 'inline', or 'file'."
    end

    def resolve_agent_fields(attrs)
      agent_type = attrs["agent_type"].to_s.strip
      agent_type = @config.default_agent_type if agent_type.empty?
      unless AgentRegistry.valid?(agent_type)
        raise ValidationError, "Cannot save job because agent_type '#{LogSanitizer.sanitize_message(agent_type)}' is invalid. To fix, choose one of: #{AgentRegistry::ALLOWED_IDS.join(", ")}."
      end

      agent_bin = attrs["agent_bin"].to_s.strip
      agent_bin = attrs["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = @config.default_agent_bin_for(agent_type) if agent_bin.empty?
      if agent_bin.empty?
        raise ValidationError, "Cannot save custom agent job because agent_bin is empty. To fix, enter a CLI executable name or path."
      end

      [agent_type, agent_bin]
    end

    def validate_timeout!(raw)
      text = raw.to_s.strip
      return Config::DEFAULT_TIMEOUT_SEC if text.empty?

      timeout_sec = Integer(text, 10, exception: false)
      return timeout_sec if timeout_sec&.between?(Config::MIN_TIMEOUT_SEC, Config::MAX_TIMEOUT_SEC)

      raise ValidationError, "Cannot save job because timeout_sec must be between #{Config::MIN_TIMEOUT_SEC} and #{Config::MAX_TIMEOUT_SEC}. To fix, enter a valid number of seconds."
    end

    def validate_workspace_mode!(raw)
      workspace_mode = raw.to_s.strip
      workspace_mode = Config::DEFAULT_WORKSPACE_MODE if workspace_mode.empty?
      return workspace_mode if ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      raise ValidationError, "Cannot save job because workspace_mode '#{LogSanitizer.sanitize_message(workspace_mode)}' is invalid. To fix, choose one of: #{ALLOWED_WORKSPACE_MODES.join(", ")}."
    end

    def resolve_script_path(source_type, id:, attrs:, inline_script:)
      case source_type
      when "prompt"
        nil
      when "inline"
        if inline_script.to_s.strip.empty?
          raise ValidationError, "Cannot save inline job because script content is empty. To fix, provide a bash script."
        end

        script_path_for(id)
      else
        raw_path = attrs["script_path"].to_s.strip
        if raw_path.empty?
          raise ValidationError, "Cannot save file job because script_path is empty. To fix, provide an existing script path."
        end

        File.expand_path(raw_path)
      end
    end

    def hydrate_defaults(job)
      return job unless job.is_a?(Hash)

      agent_type = job["agent_type"].to_s.strip
      agent_type = @config.default_agent_type unless AgentRegistry.valid?(agent_type)
      agent_bin = job["agent_bin"].to_s.strip
      agent_bin = job["agy_bin"].to_s.strip if agent_bin.empty?
      agent_bin = @config.default_agent_bin_for(agent_type) if agent_bin.empty?

      workspace_mode = job["workspace_mode"].to_s.strip
      workspace_mode = Config::DEFAULT_WORKSPACE_MODE unless ALLOWED_WORKSPACE_MODES.include?(workspace_mode)

      source_type = job["source_type"].to_s.strip
      source_type = Config::DEFAULT_SOURCE_TYPE unless ALLOWED_SOURCE_TYPES.include?(source_type)

      hydrated = job.except("agy_bin").merge(
        "workspace_mode" => workspace_mode,
        "source_type" => source_type,
        "agent_type" => agent_type,
        "agent_bin" => agent_bin,
        "agent_model" => job["agent_model"].to_s,
        "agent_args" => job["agent_args"].to_s,
        "base_ref" => job["base_ref"].to_s
      )
      rewrite_legacy_inline_path!(hydrated)
      hydrated
    end

    # Pure in-memory rewrite: report the inline namespace path once the
    # migrated file exists. No filesystem mutation happens on a read; the
    # copy/delete lives in migrate_legacy_inline_scripts_locked!.
    def rewrite_legacy_inline_path!(job)
      return unless job["source_type"] == "inline" && ResourceId.valid?(job["id"].to_s)

      legacy = legacy_script_path_for(job["id"])
      current = script_path_for(job["id"])
      return unless job["script_path"] == legacy

      job["script_path"] = current if File.exist?(current)
    end

    def migrate_legacy_inline_scripts_locked!
      load_jobs.each { |record| migrate_record_inline_script!(record) }
    end

    def migrate_record_inline_script!(job)
      return unless job.is_a?(Hash) && job["source_type"] == "inline" && ResourceId.valid?(job["id"].to_s)

      legacy = legacy_script_path_for(job["id"])
      current = script_path_for(job["id"])
      return unless job["script_path"] == legacy
      return if File.exist?(current)
      # A symlink at the legacy path must never be followed: copying its
      # target would leak a file from outside scripts_dir into the inline
      # namespace with executable mode, and rm_f below would delete the
      # link. Check symlink? before file? and verify realpath containment
      # (mirroring read_inline_script_content) before reading.
      return if File.symlink?(legacy)
      return unless File.file?(legacy)

      real = contained_script_realpath(legacy)
      return unless real

      content = File.binread(real)
      write_inline_script!(job["id"], content)
      written = File.binread(current)
      written = written.gsub("\r\n", "\n") if Platform.windows?
      return unless written == inline_content(content)
      # Windows synthesizes executable modes, so an exact 0755 check fails
      # there; trust the write on Windows and check executability on POSIX.
      return unless Platform.windows? || File.executable?(current)

      # Move semantics: the pre-split file belonged to this inline job, so
      # the legacy copy must not survive as a phantom library script.
      # Re-check the link so a path swapped in after the verified read is
      # never unlinked through the migration.
      FileUtils.rm_f(legacy) unless File.symlink?(legacy)
    rescue SystemCallError
      nil
    end

    def restore_inline_script!(job_id, content)
      if content.nil?
        remove_inline_scripts!(job_id)
      else
        write_inline_script!(job_id, content)
      end
    rescue StandardError
      nil
    end

    # Removes the job-owned inline script. The legacy top-level path is only
    # removed when the stored record still points at it (pre-split file);
    # otherwise that path is the library namespace and may be a user's
    # unrelated library script with the same name.
    def remove_inline_scripts!(job_id, legacy_owned: false)
      FileUtils.rm_f(script_path_for(job_id))
      FileUtils.rm_f(legacy_script_path_for(job_id)) if legacy_owned
    rescue StandardError
      nil
    end

    def validate_job_id!(job_id)
      ResourceId.validate!(job_id, label: "job ID")
    end

    def parse_bool(val)
      return val if [true, false].include?(val)
      return Config::DEFAULT_JOB_ENABLED if val.nil?

      %w[true 1 on yes].include?(val.to_s.strip.downcase)
    end

    def write_inline_script!(job_id, content)
      @config.ensure_directories!
      path = script_path_for(job_id)
      AtomicFile.write_text(path, inline_content(content), mode: 0o755)
    end

    def inline_content(content)
      normalized = TextNormalizer.to_utf8(content).gsub("\r\n", "\n")
      normalized += "\n" unless normalized.end_with?("\n")
      normalized
    end

    def write_jobs!(jobs)
      @config.ensure_directories!
      AtomicFile.write_json(@config.jobs_file, jobs)
    end

    def with_lock(&)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "_jobs_store.lock"), &)
    end
  end
end
