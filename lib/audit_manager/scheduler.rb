# frozen_string_literal: true

require "open3"
require_relative "resource_id"
require_relative "text_normalizer"

require_relative "scheduler/cron_parser"
require_relative "scheduler/unified_diff"
require_relative "scheduler/crontab_backend"
require_relative "scheduler/launchd_backend"
require_relative "scheduler/task_scheduler_backend"

module AuditManager
  # User-level multi-platform job scheduler:
  # - Linux:   user crontab (`crontab -l` / `crontab -`)
  # - macOS:   user LaunchAgents (`~/Library/LaunchAgents/io.klim.<id>.plist` + `launchctl`)
  # - Windows: Windows Task Scheduler (`schtasks.exe`, user-level `\Klim\<id>`)
  class Scheduler
    # Backward-compatible constant aliases: definitions live with their modules.
    CRON_BEGIN = CrontabBackend::CRON_BEGIN
    CRON_END = CrontabBackend::CRON_END
    LEGACY_CRON_BEGIN = CrontabBackend::LEGACY_CRON_BEGIN
    LEGACY_CRON_END = CrontabBackend::LEGACY_CRON_END
    LINUX_LAUNCHER_NAME = CrontabBackend::LINUX_LAUNCHER_NAME
    LAUNCHD_PREFIX = LaunchdBackend::LAUNCHD_PREFIX
    WINDOWS_FOLDER = TaskSchedulerBackend::WINDOWS_FOLDER
    WINDOWS_LAUNCHERS_DIR = TaskSchedulerBackend::WINDOWS_LAUNCHERS_DIR
    WINDOWS_TR_MAX_LENGTH = TaskSchedulerBackend::WINDOWS_TR_MAX_LENGTH
    WINDOWS_STEP_CRON_ERROR = TaskSchedulerBackend::WINDOWS_STEP_CRON_ERROR
    WINDOWS_MISSING_FOLDER_ERROR = TaskSchedulerBackend::WINDOWS_MISSING_FOLDER_ERROR
    WINDOWS_TASK_MISSING_ERROR = TaskSchedulerBackend::WINDOWS_TASK_MISSING_ERROR
    WINDOWS_ACCESS_DENIED_ERROR = TaskSchedulerBackend::WINDOWS_ACCESS_DENIED_ERROR
    DAYS_OF_WEEK = TaskSchedulerBackend::DAYS_OF_WEEK
    DIFF_MAX_CELLS = UnifiedDiff::DIFF_MAX_CELLS
    DIFF_MAX_LINES = UnifiedDiff::DIFF_MAX_LINES
    CRON_FIELD_LIMITS = CronParser::CRON_FIELD_LIMITS
    DEFAULT_POSIX_PATH = "/usr/local/bin:/usr/bin:/bin"

    include CrontabBackend
    include LaunchdBackend
    include TaskSchedulerBackend

    attr_reader :os

    def initialize(config, os: Platform.os, command_runner: ->(*args, **kwargs) { Open3.capture3(*args, **kwargs) })
      @config = config
      @os = os
      @command_runner = command_runner
      @job_store = JobStore.new(@config)
      @chain_store = ChainStore.new(@config)
    end

    def backend
      case @os
      when :windows then :task_scheduler
      when :macos   then :launchd
      else :crontab
      end
    end

    def preview
      case backend
      when :task_scheduler then preview_windows
      when :launchd        then preview_macos
      else preview_linux
      end
    end

    def install!
      LogWriter.rotate_if_needed!(File.join(@config.logs_dir, "cron.log"))
      case backend
      when :task_scheduler then install_windows!
      when :launchd        then install_macos!
      else install_linux!
      end
    end

    def remove!
      case backend
      when :task_scheduler then remove_windows!
      when :launchd        then remove_macos!
      else remove_linux!
      end
    end

    def status
      case backend
      when :task_scheduler then status_windows
      when :launchd        then status_macos
      else status_linux
      end
    end

    def install_state(preview: self.preview, current: status, truncated_note: nil)
      return { state: :error, diff: nil, installed: false } unless current[:ok]

      if backend == :crontab
        current_block = managed_block(current[:content])
        unless current_block
          # A begin marker without its end (hand edit) must not read as
          # "not installed": markers are present, so report the malformed
          # block as unavailable instead of claiming no block exists.
          if managed_marker_present?(current[:content])
            return { state: :error, diff: nil, malformed_block: true, installed: true }
          end

          return { state: :error, diff: nil, installed: false } unless preview[:ok]

          return { state: :not_installed, diff: nil, installed: false }
        end

        # Preview health must not hide an installed block: the Remove action
        # only needs scheduler state, not the generated preview.
        return { state: :error, diff: nil, installed: true } unless preview[:ok]

        preview_block = managed_block(preview[:stdout])
        return { state: :error, diff: nil, installed: true } unless preview_block

        diff = self.class.unified_diff(current_block, preview_block, truncated_note: truncated_note)
        state = diff.empty? ? :up_to_date : :differs
        { state: state, diff: diff, installed: true }
      else
        # launchd/schtasks previews are plist XML or CLI commands rather than a
        # crontab managed block. Detect installed entries via platform markers
        # and skip the line diff instead of comparing unrelated formats.
        marker = backend == :launchd ? LAUNCHD_PREFIX : "\\#{WINDOWS_FOLDER}\\"
        installed = TextNormalizer.to_utf8(current[:content]).include?(marker)
        return { state: :error, diff: nil, installed: installed } unless preview[:ok]

        state = installed ? :installed_other : :not_installed
        { state: state, diff: nil, installed: installed }
      end
    end

    def self.unified_diff(old_text, new_text, context: 3, truncated_note: nil)
      UnifiedDiff.unified_diff(old_text, new_text, context: context, truncated_note: truncated_note)
    end

    def self.parse_cron(expr)
      CronParser.parse_cron(expr)
    end

    def self.valid_cron_expr?(expr)
      CronParser.valid_cron_expr?(expr)
    end

    def parse_cron(expr)
      self.class.parse_cron(expr)
    end

    # Returns nil when expr is exactly representable on platform, otherwise a
    # short reason naming the limitation (including validation failures).
    def cron_limitation(expr, platform)
      cron = parse_cron(expr)
      case platform
      when :macos
        # An empty StartCalendarInterval runs every minute, so "* * * * *"
        # is exactly representable and needs no warning.
        # launchd ANDs Day+Weekday while cron ORs them. Two calendar entries
        # would express OR but would also double-run on overlap and complicate
        # convergent install, so warn and let the operator split the schedule.
        if cron[:day] != "*" && cron[:weekday] != "*"
          return "day-of-month and day-of-week are both set; launchd requires both to match (AND) whereas cron matches either (OR)"
        end
        unless %i[minute hour day month weekday].all? { |k| cron[k].match?(/\A(?:\d+|\*)\z/) }
          return "launchd StartCalendarInterval supports only single numbers or '*' per field; steps, ranges and lists are not exact"
        end

        nil
      when :windows
        # An hour step with a wildcard minute still needs an explicit reason:
        # the general shape check below rejects '*' minute.
        if cron[:hour].match?(%r{\A\*/\d+\z}) && cron[:minute] == "*"
          return WINDOWS_STEP_CRON_ERROR
        end
        unless cron[:minute].match?(%r{\A(?:\d+|\*/\d+)\z}) &&
               cron[:hour].match?(%r{\A(?:\d+|\*|\*/\d+)\z}) &&
               cron[:day] == "*" && cron[:month] == "*" &&
               (cron[:weekday] == "*" || cron[:weekday].match?(/\A[0-6](?:-[0-6])?\z/))
          return "schtasks supports only numeric or step minute/hour values and a single or ascending weekday range, with '*' day and month"
        end

        # A daily/weekly task fires once at a fixed /ST time, so a wildcard
        # hour is replaced by 02:00: an hourly job would silently become a
        # once-daily/once-weekly job. Minute/step schedules cover every hour
        # and do not drop it.
        kind = schtasks_schedule_kind(cron)
        if %i[daily weekly].include?(kind) && cron[:hour] == "*"
          return "schtasks would silently drop hour when converted to the #{kind} schedule"
        end

        # A step schedule encodes only one field; the daily/weekly schedules
        # encode hour/minute (and weekday). Any other constrained field is
        # silently discarded by the conversion, so it must be reported.
        represented = schtasks_represented_fields(cron)
        dropped = %i[minute hour day month weekday].reject do |field|
          represented.include?(field) || cron[field] == "*"
        end
        unless dropped.empty?
          return "schtasks would silently drop #{dropped.join(" and ")} when converted to the #{schtasks_schedule_kind(cron)} schedule"
        end

        # A MINUTE/HOURLY task has no fixed start time (/ST), so '*/N' cannot
        # preserve the cron phase (and steps that do not divide 60 change the
        # daily frequency). Reject rather than anchor to install time.
        if cron[:minute].match?(%r{\A\*/\d+\z}) || cron[:hour].match?(%r{\A\*/\d+\z})
          return WINDOWS_STEP_CRON_ERROR
        end

        nil
      end
    rescue ValidationError, EncodingError, ArgumentError => e
      e.message
    end

    def cron_natively_supported?(expr, platform)
      cron_limitation(expr, platform).nil?
    end

    def valid_cron_expr?(expr)
      self.class.valid_cron_expr?(expr)
    end

    # Returns the reason a schedule cannot be installed exactly on the
    # platform, or nil when it is safe to install. The platform installers
    # skip items with a reason so no mis-scheduled entry is ever created.
    def cron_warning(item, kind, platform)
      reason = cron_limitation(item["cron_expr"], platform)
      return nil unless reason

      LogSanitizer.sanitize_message(
        "Warning: Skipped #{kind} '#{item["id"]}' because cron_expr '#{item["cron_expr"]}' is not fully supported by #{platform}: " \
        "#{reason.delete_suffix(".")}. Use a fixed five-field numeric schedule for exact timing."
      )
    end

    private

    def enabled_jobs
      @job_store.enabled_jobs
    end

    def scheduled_chains
      @chain_store.enabled_chains.reject { |c| c["cron_expr"].to_s.strip.empty? }
    end

    def scheduled_items
      enabled_jobs.map { |j| [j, :job] } + scheduled_chains.map { |c| [c, :chain] }
    end

    def klim_executable
      exe = File.join(@config.root_dir, "exe", "klim")
      return exe if File.file?(exe)

      bin = File.join(@config.root_dir, "bin", "klim")
      return bin if File.file?(bin)

      File.join(@config.root_dir, "bin", "runner.rb")
    end

    def job_command_argv(job_id)
      entry = klim_executable
      if entry.end_with?("runner.rb")
        [RbConfig.ruby, entry, job_id]
      else
        [RbConfig.ruby, entry, "run", job_id]
      end
    end

    def chain_command_argv(chain_id)
      [RbConfig.ruby, klim_executable, "chains", "run", chain_id]
    end

    # Re-applies the save-time id allowlist at every scheduler sink: stored
    # ids come from hand-editable JSON, not from JobStore validation.
    def valid_scheduled_id?(item, kind, platform)
      id = item["id"]
      return true if ResourceId.valid?(id)

      (@schedule_warnings ||= []) << LogSanitizer.sanitize_message(
        "Skipped #{kind} with invalid id '#{id}' while rendering #{platform} schedule."
      )
      false
    end

    def invalid_scheduled_id_message(item, kind)
      LogSanitizer.sanitize_message(
        "Skipped #{kind} with invalid id '#{item["id"]}': " \
        "id must start with a letter or digit and contain only letters, digits, '-' or '_'."
      )
    end

    def schedule_warnings
      @schedule_warnings ||= []
    end

    # Invalid cron_expr falls back to a safe default rather than blocking the
    # whole crontab, so these warnings are reported but do not fail preview or
    # install (unlike invalid ids/env values, which do).
    def cron_warnings
      @cron_warnings ||= []
    end

    def user_scheduler_lock_path(filename, action)
      home = Platform.resolve_home.to_s
      raise ValidationError, "Cannot #{action} because HOME is not set. To fix, set HOME (or USERPROFILE on Windows) to your user home directory." if home.empty?

      File.join(home, filename)
    end

    def scheduler_mutation_lock_path
      user_scheduler_lock_path(".klim-#{@os}-scheduler.lock", "modify user scheduled tasks")
    end

    # Lists full paths of direct children of `dir` whose names start with
    # `prefix` and end with `suffix`. Dir.children + string checks instead
    # of Dir.glob: glob metacharacters ([ ] * ? { }) in a hand-edited
    # HOME/KLIM_DATA_DIR would otherwise silently skip cleanup (matching
    # LogWriter.prune_archives!). A missing directory lists nothing, like
    # glob did.
    def matching_child_paths(dir, prefix:, suffix:, case_insensitive: false)
      return [] unless Dir.exist?(dir)

      prefix_cmp = case_insensitive ? prefix.downcase(:ascii) : prefix
      suffix_cmp = case_insensitive ? suffix.downcase(:ascii) : suffix
      Dir.children(dir).filter_map do |entry|
        next unless entry.valid_encoding?

        entry_cmp = case_insensitive ? entry.downcase(:ascii) : entry
        next unless entry_cmp.start_with?(prefix_cmp) && entry_cmp.end_with?(suffix_cmp)
        next unless entry.bytesize >= prefix.bytesize + suffix.bytesize

        File.join(dir, entry)
      end
    rescue Errno::ENOENT
      []
    end

    # launchctl/schtasks can emit bytes in a legacy locale; normalize both
    # streams before any strip, regex, CSV or line matching operation.
    def capture3_utf8(*, **)
      stdout, stderr, status = @command_runner.call(*, **)
      [TextNormalizer.to_utf8(stdout), TextNormalizer.to_utf8(stderr), status]
    end
  end
end
