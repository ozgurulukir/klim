# frozen_string_literal: true

require "open3"
require "fileutils"
require "rbconfig"
require "cgi"
require "digest"
require_relative "text_normalizer"

module AuditManager
  # User-level multi-platform job scheduler:
  # - Linux:   user crontab (`crontab -l` / `crontab -`)
  # - macOS:   user LaunchAgents (`~/Library/LaunchAgents/io.klim.<id>.plist` + `launchctl`)
  # - Windows: Windows Task Scheduler (`schtasks.exe`, user-level `\Klim\<id>`)
  class Scheduler
    CRON_BEGIN = "# BEGIN KLIM MANAGED BLOCK"
    CRON_END = "# END KLIM MANAGED BLOCK"
    LEGACY_CRON_BEGIN = "# BEGIN AGY-AUDIT-MANAGER"
    LEGACY_CRON_END = "# END AGY-AUDIT-MANAGER"
    LINUX_LAUNCHER_NAME = "cron-run.sh"
    LAUNCHD_PREFIX = "io.klim"
    WINDOWS_FOLDER = "Klim"
    WINDOWS_LAUNCHERS_DIR = "launchers"
    # schtasks.exe rejects /TR values longer than 261 characters.
    WINDOWS_TR_MAX_LENGTH = 261
    DIFF_MAX_CELLS = 250_000
    DIFF_MAX_LINES = 200
    WINDOWS_STEP_CRON_ERROR =
      "schtasks cannot represent '*/N' steps exactly because MINUTE/HOURLY tasks have no fixed start time (/ST); " \
      "use an explicit numeric minute and hour schedule"
    WINDOWS_MISSING_FOLDER_ERROR = /cannot find (?:the )?(?:path|file) specified|task folder .* does not exist|folder .* (?:not found|does not exist)|no such (?:file|directory)/i
    WINDOWS_TASK_MISSING_ERROR = /(?:specified )?task (?:name )?.*does not exist|cannot find (?:the )?(?:task|system)\b/i
    WINDOWS_ACCESS_DENIED_ERROR = /access is denied|permission denied|insufficient privileges/i
    DAYS_OF_WEEK = %w[SUN MON TUE WED THU FRI SAT].freeze
    DEFAULT_POSIX_PATH = "/usr/local/bin:/usr/bin:/bin"
    # Numeric bounds for the five cron fields. Weekday keeps 7 as a valid
    # Sunday alias (0 and 7 both mean Sunday) so callers can normalize it.
    CRON_FIELD_LIMITS = [
      { name: "minute", min: 0, max: 59 },
      { name: "hour", min: 0, max: 23 },
      { name: "day-of-month", min: 1, max: 31 },
      { name: "month", min: 1, max: 12 },
      { name: "weekday", min: 0, max: 7 }
    ].freeze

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

    # Extracts the managed block(s) (markers included) from crontab text. Both
    # the current and legacy AGY-AUDIT-MANAGER markers are recognized so an
    # older install is not reported as "not installed". Unbalanced,
    # out-of-order or mismatched markers return nil instead of crashing or
    # showing a misleading diff; install_state distinguishes that malformed
    # case (markers present but no valid block) from a marker-less crontab.
    def managed_block(text)
      lines = self.class.send(:normalize_diff_lines, text)
      ranges = managed_block_ranges(lines)
      return nil if ranges.nil? || ranges.empty?

      ranges.map { |range| lines[range].join("\n") }.join("\n")
    rescue ValidationError
      nil
    end

    # Marker predicates shared with callers that probe raw crontab lines:
    # match after strip, and never raise on invalid-UTF-8 input.
    def managed_begin?(line)
      !!managed_begin_family(line)
    end

    def managed_end?(line)
      !!managed_end_family(line)
    end

    # Compares the generated preview with the current scheduler status and
    # returns the state rendered on the schedule page plus the unified diff.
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

    # Minimal unified line diff (LCS) with 3 lines of context, no external gem.
    # Returns [] when the two texts are identical. truncated_note is an
    # optional %{shown}/%{total} template for the truncation line; the
    # English default applies when it is nil.
    def self.unified_diff(old_text, new_text, context: 3, truncated_note: nil)
      old_lines = normalize_diff_lines(old_text)
      new_lines = normalize_diff_lines(new_text)
      return [] if old_lines == new_lines

      ops =
        if old_lines.size * new_lines.size > DIFF_MAX_CELLS
          old_lines.map { |line| [:delete, line] } + new_lines.map { |line| [:add, line] }
        else
          lcs_ops(old_lines, new_lines)
        end

      build_unified_hunks(ops, context: context, truncated_note: truncated_note)
    end

    def self.normalize_diff_lines(text)
      TextNormalizer.to_utf8(text).gsub("\r\n", "\n").gsub("\r", "\n").split("\n", -1).tap do |lines|
        lines.pop if lines.last == ""
      end
    end
    private_class_method :normalize_diff_lines

    def self.lcs_ops(old_lines, new_lines)
      m = old_lines.size
      n = new_lines.size
      dp = Array.new(m + 1) { Array.new(n + 1, 0) }
      m.downto(1) do |i|
        n.downto(1) do |j|
          dp[i - 1][j - 1] = old_lines[i - 1] == new_lines[j - 1] ? dp[i][j] + 1 : [dp[i][j - 1], dp[i - 1][j]].max
        end
      end

      ops = []
      i = 0
      j = 0
      while i < m && j < n
        if old_lines[i] == new_lines[j]
          ops << [:equal, old_lines[i]]
          i += 1
          j += 1
        elsif dp[i + 1][j] >= dp[i][j + 1]
          ops << [:delete, old_lines[i]]
          i += 1
        else
          ops << [:add, new_lines[j]]
          j += 1
        end
      end
      ops.concat(old_lines[i..].map { |line| [:delete, line] }) if i < m
      ops.concat(new_lines[j..].map { |line| [:add, line] }) if j < n
      ops
    end
    private_class_method :lcs_ops

    def self.build_unified_hunks(ops, context:, truncated_note: nil)
      ranges = []
      ops.each_index do |idx|
        next unless ops[idx][0] != :equal

        from = [idx - context, 0].max
        to = [idx + context, ops.size - 1].min
        if ranges.empty? || from > ranges.last[1] + 1
          ranges << [from, to]
        else
          ranges.last[1] = to
        end
      end
      return [] if ranges.empty?

      total_lines = 2 + ranges.sum { |from, to| 1 + (to - from + 1) }
      truncated = total_lines > DIFF_MAX_LINES
      shown = truncated ? DIFF_MAX_LINES - 1 : total_lines

      old_before = [0]
      new_before = [0]
      ops.each do |entry|
        op = entry[0]
        old_before << (old_before.last + (op == :add ? 0 : 1))
        new_before << (new_before.last + (op == :delete ? 0 : 1))
      end

      prefixes = { equal: " ", delete: "-", add: "+" }
      lines = ["--- current", "+++ preview"]
      ranges.each do |from, to|
        break if lines.size >= shown

        old_count = old_before[to + 1] - old_before[from]
        new_count = new_before[to + 1] - new_before[from]
        # Unified-diff headers name the line before an empty range, so a
        # zero count keeps the 0-based position instead of adding one.
        old_start = old_count.zero? ? old_before[from] : old_before[from] + 1
        new_start = new_count.zero? ? new_before[from] : new_before[from] + 1
        lines << "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@"
        (from..to).each do |idx|
          break if lines.size >= shown

          entry = ops[idx]
          lines << "#{prefixes[entry[0]]}#{entry[1]}"
        end
      end
      return lines unless truncated

      template = truncated_note || "... diff truncated (showing %{shown} of %{total} lines) ..."
      values = { "shown" => shown.to_s, "total" => total_lines.to_s }
      note = template.gsub(/%\{(\w+)\}/) { |match| values.fetch(match[2...-1], match) }
      lines + [note]
    end
    private_class_method :build_unified_hunks

    # Parse 5-field cron expression into structured parts. Invalid input is
    # rejected rather than coerced to a default, so callers can never install
    # a schedule the operator did not intend.
    def self.parse_cron(expr)
      parts = validate_cron_fields(expr.to_s.strip.split(/\s+/))
      { minute: parts[0], hour: parts[1], day: parts[2], month: parts[3], weekday: parts[4] }
    end

    def self.valid_cron_expr?(expr)
      parse_cron(expr)
      true
    rescue ValidationError, EncodingError, ArgumentError
      false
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

    # Build a macOS launchd plist XML string for a single job or chain.
    def build_launchd_plist(item, kind = :job)
      label_suffix = kind == :chain ? "chain.#{item["id"]}" : item["id"]
      label = "#{LAUNCHD_PREFIX}.#{label_suffix}"
      log_file = File.join(@config.logs_dir, "cron.log")
      program_args = kind == :chain ? chain_command_argv(item["id"]) : job_command_argv(item["id"])
      cal = cron_to_launchd_calendar(parse_cron(item["cron_expr"]))

      args_xml = program_args.map { |a| "      <string>#{CGI.escapeHTML(a)}</string>" }.join("\n")
      cal_xml = cal.map { |k, v| "      <key>#{k}</key>\n      <integer>#{v}</integer>" }.join("\n")

      <<~PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>#{CGI.escapeHTML(label)}</string>
          <key>ProgramArguments</key>
          <array>
        #{args_xml}
          </array>
          <key>EnvironmentVariables</key>
          <dict>
            <key>KLIM_DATA_DIR</key>
            <string>#{CGI.escapeHTML(@config.data_dir)}</string>
            <key>PATH</key>
            <string>#{CGI.escapeHTML(ENV.fetch("PATH", DEFAULT_POSIX_PATH))}</string>
          </dict>
          <key>StartCalendarInterval</key>
          <dict>
        #{cal_xml}
          </dict>
          <key>StandardOutPath</key>
          <string>#{CGI.escapeHTML(log_file)}</string>
          <key>StandardErrorPath</key>
          <string>#{CGI.escapeHTML(log_file)}</string>
        </dict>
        </plist>
      PLIST
    end

    # Build a Windows schtasks.exe argument array for creating a single job or chain.
    # Preview passes write_launcher: false so it stays read-only; install writes
    # the per-task launcher that /TR points at.
    def build_schtasks_create_args(item, kind = :job, options = {})
      task_slug = windows_task_slug(item, kind)
      raise ValidationError, "Cannot schedule #{kind} '#{item["id"]}' on Windows because its id is invalid." unless task_slug

      task_name = "\\#{WINDOWS_FOLDER}\\#{task_slug}"
      cron = parse_cron(item["cron_expr"])
      tr = windows_task_command(item["id"], kind: kind, write_launcher: options[:write_launcher] || false)

      args = ["schtasks", "/Create", "/F", "/TN", task_name, "/TR", tr]
      args.concat(cron_to_schtasks_schedule(cron))
      args
    end

    private

    # Single source of truth for cron field validation. Raises ValidationError
    # with a specific reason; callers decide whether to skip, warn or fall
    # back. Rejects non-five-field input, alphabetic junk (including L and ?),
    # descending ranges and out-of-bounds numbers instead of silently
    # substituting defaults.
    def self.validate_cron_fields(parts)
      unless parts.size == 5
        raise ValidationError, "cron_expr must have exactly five fields (minute hour day month weekday); got #{parts.size}."
      end

      parts.each_with_index do |field, index|
        unless field.match?(%r{\A[\d*/,-]+\z})
          raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has invalid characters; " \
                                 "only digits, '*', '/', ',' and '-' are allowed (values like 'L' or '?' are not supported)."
        end
        field.split(",", -1).each do |segment|
          # A complete grammar check precedes the numeric checks: otherwise
          # malformed shapes like "1-", "-1", "**/2" or an empty list item
          # ("1,,2") reach the token splitters and either crash or are wrongly
          # accepted and written verbatim into a crontab that cron rejects.
          unless segment.match?(%r{\A(?:\*|\d+(?:-\d+)?)(?:/\d+)?\z})
            raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has invalid segment '#{segment}'; " \
                                   "expected '*', a number, a number range or an ascending range, optionally with a '/step' (for example '1-5/2')."
          end
          main = segment.split("/", 2).first
          main.split("-").each_cons(2) do |start, finish|
            if start.to_i > finish.to_i
              raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has a descending range #{start}-#{finish}; ranges must be ascending."
            end
          end
        end
        validate_cron_field_bounds(field, index, CRON_FIELD_LIMITS[index])
      end

      parts
    end

    # Checks every numeric token in a field against its allowed range: plain
    # values, comma-list items, range endpoints and step divisors. A step of
    # zero or larger than the field maximum is rejected so no renderer ever
    # receives an impossible schedule.
    def self.validate_cron_field_bounds(field, index, limit)
      field.split(",", -1).each do |segment|
        main, step = segment.split("/", 2)
        # validate_cron_fields checks the grammar first; use to_s so a
        # malformed segment can never raise NoMethodError here.
        if step && !(step.match?(/\A\d+\z/) && step.to_i.between?(1, limit[:max]))
          raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has step '#{step}' outside allowed range 1-#{limit[:max]} for #{limit[:name]}."
        end

        main.to_s.split("-").each do |token|
          next unless token.match?(/\A\d+\z/)

          value = token.to_i
          next if value.between?(limit[:min], limit[:max])

          raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has value #{token} outside allowed range #{limit[:min]}-#{limit[:max]} for #{limit[:name]}."
        end
      end
    end
    private_class_method :validate_cron_fields, :validate_cron_field_bounds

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

    # --- Linux (user crontab) ---

    # Stored cron_expr is hand-editable jobs.json data, so it must never
    # reach the crontab raw. Validate with the same rules as the other
    # backends; invalid input falls back to the default schedule and emits a
    # warning, never a silent substitution.
    def validated_cron_expr(raw, item: nil, kind: nil)
      cron = self.class.parse_cron(raw)
      cron.values_at(:minute, :hour, :day, :month, :weekday).join(" ")
    rescue ValidationError, EncodingError, ArgumentError => e
      label = item.is_a?(Hash) ? "#{kind} '#{item["id"]}' " : ""
      cron_warnings << LogSanitizer.sanitize_message(
        "Warning: #{label}cron_expr '#{raw}' is invalid: #{e.message} " \
        "Fell back to the default schedule #{Config::DEFAULT_CRON_EXPR}."
      )
      Config::DEFAULT_CRON_EXPR
    end

    def linux_launcher_path
      File.join(@config.data_dir, LINUX_LAUNCHER_NAME)
    end

    def linux_launcher_content
      data_dir = cron_env_value(@config.data_dir)
      path_val = cron_env_value(ENV.fetch("PATH", DEFAULT_POSIX_PATH))
      [
        "#!/bin/sh",
        "export KLIM_DATA_DIR=#{shell_quote_posix(data_dir)}",
        "export PATH=#{shell_quote_posix(path_val)}",
        "exec #{shell_quote_posix(RbConfig.ruby)} #{shell_quote_posix(klim_executable)} \"$@\""
      ].join("\n") + "\n"
    end

    def write_linux_launcher
      @config.ensure_directories!
      path = linux_launcher_path
      AtomicFile.write_text(path, linux_launcher_content, mode: 0o700)
      path
    end

    def remove_linux_launcher
      FileUtils.rm_f(linux_launcher_path)
    end

    def render_linux_block
      # Validate env values upfront so preview fails closed on control chars
      # even though they live in the per-data-dir launcher instead of global
      # crontab assignments (which would leak into unrelated user jobs).
      cron_env_value(@config.data_dir)
      cron_env_value(ENV.fetch("PATH", DEFAULT_POSIX_PATH))

      lines = [CRON_BEGIN]
      launcher = linux_launcher_path
      log_file = File.join(@config.logs_dir, "cron.log")
      scheduled_items.each do |item, kind|
        next unless valid_scheduled_id?(item, kind, :linux)

        expr = validated_cron_expr(item["cron_expr"], item: item, kind: kind)
        argv = kind == :chain ? [launcher, "chains", "run", item["id"]] : [launcher, "run", item["id"]]
        # "%" is a newline delimiter in crontab command fields: escaping it
        # keeps hand-edited paths containing % from injecting extra lines.
        cmd = argv.map { |a| escape_cron_percent(shell_quote_posix(a)) }.join(" ")
        lines << "#{expr} #{cmd} >> #{escape_cron_percent(shell_quote_posix(log_file))} 2>&1"
      end
      lines << CRON_END
      lines.join("\n") + "\n"
    end

    # Re-applies the save-time id allowlist at every scheduler sink: stored
    # ids come from hand-editable JSON, not from JobStore validation.
    def valid_scheduled_id?(item, kind, platform)
      id = item["id"]
      regex = kind == :chain ? ChainStore::CHAIN_ID_REGEX : JobStore::JOB_ID_REGEX
      return true if id.is_a?(String) && id.valid_encoding? && id.match?(regex)

      (@schedule_warnings ||= []) << LogSanitizer.sanitize_message(
        "Skipped #{kind} with invalid id '#{id}' while rendering #{platform} schedule."
      )
      false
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

    # Rejects CR/LF and control characters fail-closed in env values that are
    # exported inside cron-run.sh via shell_quote_posix.
    def cron_env_value(raw)
      text = raw.to_s
      if text.match?(/[\r\n\u2028\u2029\p{Cc}]/)
        raise ValidationError, "Cannot render crontab because an environment value contains control characters. To fix, remove newlines from KLIM_DATA_DIR/PATH."
      end

      text
    end

    def preview_linux
      @schedule_warnings = []
      @cron_warnings = []
      block = render_linux_block
      stderr = (schedule_warnings + cron_warnings).join("\n")
      ok = schedule_warnings.empty?
      { ok: ok, exit_code: ok ? 0 : 1, stdout: block, stderr: stderr, backend: :crontab, platform: :linux }
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :crontab, platform: :linux }
    end

    # Shared by install and remove so concurrent Klim processes cannot
    # interleave their read-modify-write cycles and clobber each other's
    # managed-block updates or unrelated crontab lines. The user crontab is
    # per-user, so the lock lives in the user's home rather than the data dir:
    # two processes with different KLIM_DATA_DIR values must serialize on the
    # same lock.
    def user_scheduler_lock_path(filename, action)
      home = Platform.resolve_home.to_s
      raise ValidationError, "Cannot #{action} because HOME is not set. To fix, set HOME (or USERPROFILE on Windows) to your user home directory." if home.empty?

      File.join(home, filename)
    end

    def linux_crontab_lock_path
      user_scheduler_lock_path(".klim-linux-crontab.lock", "modify the user crontab")
    end

    # Serializes read-modify-write cycles on user LaunchAgents / Windows Task
    # Scheduler tasks so concurrent Klim processes cannot interleave and
    # delete each other's freshly installed entries. These schedules are
    # per-user, so the lock lives in the user's home rather than the data dir:
    # two processes with different KLIM_DATA_DIR values must serialize on the
    # same lock.
    def scheduler_mutation_lock_path
      user_scheduler_lock_path(".klim-#{@os}-scheduler.lock", "modify user scheduled tasks")
    end

    def install_linux!
      AtomicFile.with_lock(linux_crontab_lock_path) do
        crontab = read_user_crontab
        return crontab_read_failure(crontab) unless crontab[:ok]

        content = validate_crontab_utf8!(crontab[:content], "read the user crontab")
        @schedule_warnings = []
        @cron_warnings = []
        block = render_linux_block
        unless schedule_warnings.empty?
          stderr = (schedule_warnings + cron_warnings).reject { |s| s.to_s.strip.empty? }.join("\n")
          return { ok: false, exit_code: 1, stdout: "", stderr: stderr, backend: :crontab, platform: :linux }
        end

        updated = replace_or_append_managed_block(content, block)
        launcher_existed = File.exist?(linux_launcher_path)
        write_linux_launcher
        result = write_user_crontab(updated)
        remove_linux_launcher if !result[:ok] && !launcher_existed
        result[:stderr] = [result[:stderr], *cron_warnings].reject { |s| s.to_s.strip.empty? }.join("\n")
        result
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :crontab, platform: :linux }
    end

    def remove_linux!
      AtomicFile.with_lock(linux_crontab_lock_path) do
        crontab = read_user_crontab
        return crontab_read_failure(crontab) unless crontab[:ok]

        content = validate_crontab_utf8!(crontab[:content], "read the user crontab")
        result = write_user_crontab(strip_managed_block(content))
        remove_linux_launcher if result[:ok]
        result
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :crontab, platform: :linux }
    end

    def crontab_read_failure(crontab)
      { ok: false, exit_code: 1, stdout: "", stderr: crontab[:error], backend: :crontab, platform: :linux }
    end

    # crontab -l stdout is external, untrusted bytes: a single
    # non-UTF-8 byte (e.g. a comment written under a legacy POSIX locale)
    # makes String#strip and regex operations raise Encoding::CompatibilityError
    # or ArgumentError in the dashboard and CLI. Validate stdout once at the
    # read boundary (it round-trips into a rewrite) and raise an actionable
    # ValidationError instead of crashing. Stderr is only ever displayed, so
    # callers scrub it with TextNormalizer instead: strictly validating it
    # would mask the real crontab error (e.g. "no crontab for user") behind
    # a misleading invalid-UTF-8 message.
    def validate_crontab_utf8!(text, action)
      normalized = text.to_s.dup.force_encoding(Encoding::UTF_8)
      return normalized if normalized.valid_encoding?

      raise ValidationError,
            "Cannot #{action} because it contains invalid UTF-8. " \
            "To fix, edit the crontab with 'crontab -e' and remove or convert non-UTF-8 bytes, " \
            "or set a UTF-8 locale (e.g. LANG=C.UTF-8)."
    end

    def status_linux
      stdout, stderr, st = @command_runner.call("crontab", "-l")
      if st.success?
        { ok: true, content: validate_crontab_utf8!(stdout, "read the user crontab"), backend: :crontab, platform: :linux }
      else
        { ok: false, content: "", error: TextNormalizer.to_utf8(stderr).strip,
          backend: :crontab, platform: :linux }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, content: "", error: e.message, backend: :crontab, platform: :linux }
    end

    # Distinguishes "no crontab yet" (exit 1, empty output) from a real
    # failure (e.g. permission denied): the latter must abort install so
    # a failed read can never wipe an existing crontab.
    def read_user_crontab
      stdout, stderr, st = @command_runner.call("crontab", "-l")
      return { ok: true, content: validate_crontab_utf8!(stdout, "read the user crontab") } if st.success?

      safe_stderr = TextNormalizer.to_utf8(stderr)
      return { ok: true, content: "" } if safe_stderr.match?(/no crontab for/i)

      { ok: false, content: "", error: safe_stderr.strip.empty? ? "crontab -l failed" : safe_stderr.strip }
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, content: "", error: e.message }
    end

    def write_user_crontab(content)
      _out, stderr, st = @command_runner.call("crontab", "-", stdin_data: content)
      # Stderr is only ever displayed, never rewritten, so scrub it instead
      # of strictly validating: a non-UTF-8 byte in a failure message must
      # not mask the real crontab error behind an invalid-UTF-8 one.
      safe_stderr = TextNormalizer.to_utf8(stderr)
      {
        ok: st.success?,
        exit_code: st.exitstatus,
        stdout: st.success? ? "Updated user crontab.\n" : "",
        stderr: safe_stderr,
        backend: :crontab,
        platform: :linux
      }
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :crontab, platform: :linux }
    end

    # Replaces the existing managed block in-place so surrounding user crontab
    # entries and env assignments (MAILTO, SHELL, PATH) keep their exact order.
    # Appends only when no managed block is present yet.
    def replace_or_append_managed_block(text, block)
      lines = text.each_line.to_a
      ranges = managed_block_ranges(lines)
      return text.strip.empty? ? block : "#{text.rstrip}\n\n#{block}" if ranges.empty?

      replacement = block.each_line.to_a
      first_range = ranges.first
      extra_ranges = ranges[1..] || []
      out = []
      idx = 0
      while idx < lines.length
        if idx == first_range.begin
          out.concat(replacement)
          idx = first_range.end + 1
        elsif (extra = extra_ranges.find { |r| r.begin == idx })
          idx = extra.end + 1
        else
          out << lines[idx]
          idx += 1
        end
      end
      out.join
    end

    # An unmatched or out-of-order marker must not swallow unrelated lines:
    # validate the full marker sequence first and refuse to touch the crontab
    # unless every END closes a matching earlier BEGIN.
    def strip_managed_block(text)
      lines = text.each_line.to_a
      managed_block_ranges(lines)

      depth = 0
      kept = []
      lines.each do |line|
        if managed_begin_family(line)
          depth += 1
          next
        end
        if managed_end_family(line)
          depth -= 1
          next
        end
        kept << line if depth.zero?
      end
      kept.join
    end

    # Returns top-level managed block line ranges (start_idx..end_idx), or
    # raises ValidationError when markers are unbalanced, out of order, or pair
    # a BEGIN with an END from a different marker family. Nested blocks fall
    # inside their outermost range.
    def managed_block_ranges(lines)
      stack = []
      ranges = []
      lines.each_with_index do |line, idx|
        begin_family = managed_begin_family(line)
        end_family = managed_end_family(line)
        if begin_family
          stack << [begin_family, idx]
        elsif end_family
          if stack.empty?
            raise ValidationError, "Cannot modify crontab because KLIM managed block markers are out of order " \
                                   "(an END appears before its BEGIN). To fix, edit the crontab manually and remove or reorder the stray marker."
          end
          open_family, start_idx = stack.pop
          if open_family != end_family
            raise ValidationError, "Cannot modify crontab because KLIM managed block markers are mismatched " \
                                   "(a BEGIN is closed by an END from a different marker family). To fix, edit the crontab manually and align the markers."
          end
          ranges << (start_idx..idx) if stack.empty?
        end
      end
      unless stack.empty?
        raise ValidationError, "Cannot modify crontab because KLIM managed block markers are unbalanced " \
                               "(#{stack.size} unclosed BEGIN). To fix, edit the crontab manually and remove the stray marker."
      end
      ranges
    end

    def managed_begin_family(line)
      return nil unless line.valid_encoding?

      case line.strip
      when CRON_BEGIN then :klim
      when LEGACY_CRON_BEGIN then :legacy
      end
    end

    def managed_end_family(line)
      return nil unless line.valid_encoding?

      case line.strip
      when CRON_END then :klim
      when LEGACY_CRON_END then :legacy
      end
    end

    def managed_marker_present?(text)
      self.class.send(:normalize_diff_lines, text).any? do |line|
        managed_begin_family(line) || managed_end_family(line)
      end
    end

    # --- macOS (user LaunchAgents) ---

    def launch_agents_dir
      home = Platform.resolve_home.to_s
      raise ValidationError, "Cannot install LaunchAgents because HOME is not set. To fix, set HOME to your user home directory." if home.empty?

      File.join(home, "Library", "LaunchAgents")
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

    # Stored ids are hand-editable jobs.json/chains.json data, so they must
    # never reach the LaunchAgent plist path raw: an id such as
    # "x/../../evil" would escape launch_agents_dir on install. Re-apply
    # the save-time id allowlist at this sink (mirroring validated_cron_expr
    # for the Linux block); invalid items are skipped and reported instead
    # of aborting the valid ones.
    def launchd_plist_path(item, kind)
      id = item["id"]
      regex = kind == :chain ? ChainStore::CHAIN_ID_REGEX : JobStore::JOB_ID_REGEX
      return nil unless id.is_a?(String) && id.valid_encoding? && id.match?(regex)

      suffix = kind == :chain ? "chain.#{id}" : id
      File.join(launch_agents_dir, "#{LAUNCHD_PREFIX}.#{suffix}.plist")
    end

    def invalid_launchd_id_message(item, kind)
      LogSanitizer.sanitize_message(
        "Skipped #{kind} with invalid id '#{item["id"]}': " \
        "id must start with a letter or digit and contain only letters, digits, '-' or '_'."
      )
    end

    # launchctl/schtasks can emit bytes in a legacy locale; normalize both
    # streams before any strip, regex, CSV or line matching operation.
    def capture3_utf8(*, **)
      stdout, stderr, status = @command_runner.call(*, **)
      [TextNormalizer.to_utf8(stdout), TextNormalizer.to_utf8(stderr), status]
    end

    def preview_macos
      chunks = []
      skipped = []
      scheduled_items.each do |item, kind|
        path = launchd_plist_path(item, kind)
        if path.nil?
          skipped << invalid_launchd_id_message(item, kind)
          next
        end

        warning = cron_warning(item, kind, :macos)
        if warning
          skipped << warning
          # Never preview a schedule launchd cannot represent exactly.
          next
        end
        next unless valid_cron_expr?(item["cron_expr"])

        chunks << "# #{path}\n#{build_launchd_plist(item, kind)}"
      end
      out =
        if chunks.empty? && skipped.empty?
          "# No enabled jobs or chains.\n"
        elsif chunks.empty?
          "# No valid enabled jobs or chains.\n"
        else
          chunks.join("\n")
        end
      ok = skipped.empty?
      { ok: ok, exit_code: ok ? 0 : 1, stdout: out, stderr: skipped.join("\n"), backend: :launchd, platform: :macos }
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :launchd, platform: :macos }
    end

    def install_macos!
      AtomicFile.with_lock(scheduler_mutation_lock_path) do
        FileUtils.mkdir_p(launch_agents_dir)
        @config.ensure_directories!
        installed = []
        errors = []

        desired_paths = []
        scheduled_items.each do |item, kind|
          path = launchd_plist_path(item, kind)
          if path.nil?
            errors << invalid_launchd_id_message(item, kind)
            next
          end
          warning = cron_warning(item, kind, :macos)
          if warning
            errors << warning
            # Skip writes and exclude from desired_paths so a stale plist for
            # this item is cleaned up instead of firing with wrong semantics.
            next
          end
          next unless valid_cron_expr?(item["cron_expr"])

          desired_paths << path
          AtomicFile.write_text(path, build_launchd_plist(item, kind))
          capture3_utf8("launchctl", "unload", path)
          _o, err, st = capture3_utf8("launchctl", "load", "-w", path)
          if st.success?
            installed << path
          else
            errors << "#{item["id"]}: #{err.strip}"
          end
        end

        # Convergent install: managed plists for jobs/chains that are no
        # longer enabled (or were deleted) must not keep firing.
        matching_child_paths(launch_agents_dir, prefix: "#{LAUNCHD_PREFIX}.", suffix: ".plist").each do |path|
          next if desired_paths.include?(path)

          capture3_utf8("launchctl", "unload", path)
          FileUtils.rm_f(path)
          installed << "Removed stale #{path}"
        end

        {
          ok: errors.empty?,
          exit_code: errors.empty? ? 0 : 1,
          stdout: installed.map { |p| "Installed #{p}\n" }.join,
          stderr: errors.join("\n"),
          backend: :launchd,
          platform: :macos
        }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :launchd, platform: :macos }
    end

    def remove_macos!
      AtomicFile.with_lock(scheduler_mutation_lock_path) do
        removed = []
        matching_child_paths(launch_agents_dir, prefix: "#{LAUNCHD_PREFIX}.", suffix: ".plist").each do |path|
          capture3_utf8("launchctl", "unload", path)
          FileUtils.rm_f(path)
          removed << path
        end
        {
          ok: true,
          exit_code: 0,
          stdout: removed.empty? ? "No Klim LaunchAgents found.\n" : removed.map { |p| "Removed #{p}\n" }.join,
          stderr: "",
          backend: :launchd,
          platform: :macos
        }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :launchd, platform: :macos }
    end

    def status_macos
      stdout, stderr, st = capture3_utf8("launchctl", "list")
      if st.success?
        filtered = stdout.lines.select { |l| l.include?(LAUNCHD_PREFIX) }.join
        { ok: true, content: filtered, backend: :launchd, platform: :macos }
      else
        { ok: false, content: "", error: stderr.strip, backend: :launchd, platform: :macos }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, content: "", error: e.message, backend: :launchd, platform: :macos }
    end

    def cron_to_launchd_calendar(cron)
      cal = {}
      cal["Minute"] = cron[:minute].to_i if cron[:minute] =~ /\A\d+\z/
      cal["Hour"] = cron[:hour].to_i if cron[:hour] =~ /\A\d+\z/
      cal["Day"] = cron[:day].to_i if cron[:day] =~ /\A\d+\z/
      cal["Month"] = cron[:month].to_i if cron[:month] =~ /\A\d+\z/
      if cron[:weekday] =~ /\A\d+\z/
        # Cron treats 7 as an alias for Sunday (0); launchd accepts only 0-6.
        # Normalize at this single rendering sink so preview, install and
        # status/diff output never emit an out-of-range Weekday key.
        weekday = cron[:weekday].to_i
        cal["Weekday"] = weekday == 7 ? 0 : weekday
      end
      # An empty calendar means "run every minute" in launchd, which is the
      # exact semantics of "* * * * *". Never inject Minute=0: that would
      # silently turn an every-minute job into an hourly one.
      cal
    end

    # --- Windows (Task Scheduler / schtasks.exe) ---

    # schtasks /TR is limited to 261 characters and cannot hold a full
    # install-time PATH plus Ruby/entrypoint/args. Write a small per-task
    # launcher under the user data dir and point /TR at that launcher instead.
    # When the data dir path itself is not cmd-safe the launcher is written to a
    # relocated directory (see windows_launcher_dir) so /TR stays representable.
    def windows_task_command(id, kind: :job, write_launcher: false)
      slug = windows_task_slug({ "id" => id }, kind)
      raise ValidationError, "Cannot create a Windows scheduled task for #{kind} '#{id}' because its id is invalid." unless slug

      launcher_path = windows_launcher_path(slug).tr("/", "\\")
      bad_char = windows_cmd_unsafe_char(launcher_path)
      if bad_char
        description = bad_char == "%" ? "a percent character (%)" : "an exclamation mark (!)"
        raise ValidationError, "Cannot create a Windows scheduled task for #{kind} '#{id}' because the launcher path '#{launcher_path}' contains " \
                               "#{description} and schtasks /TR runs `cmd.exe`, which cannot preserve it. " \
                               "To fix, set LOCALAPPDATA (or KLIM_DATA_DIR) to a path without '%' or '!'."
      end
      # Defense in depth: windows_quote_arg applies the same strict rejection.
      quoted_launcher = windows_quote_arg(launcher_path, label: "launcher path")
      # /TR is a command line: always quote the launcher path even when it
      # contains no whitespace or metacharacters.
      tr = quoted_launcher.start_with?('"') ? quoted_launcher : "\"#{quoted_launcher}\""
      if tr.length > WINDOWS_TR_MAX_LENGTH
        raise ValidationError, "Cannot create a Windows scheduled task for #{kind} '#{id}' because the /TR value is #{tr.length} characters " \
                               "(schtasks allows at most #{WINDOWS_TR_MAX_LENGTH}). " \
                               "To fix, shorten the launcher path: use a shorter KLIM_DATA_DIR " \
                               "(and, when it contains '%' or '!', a shorter LOCALAPPDATA)."
      end

      write_windows_launcher(slug, windows_launcher_content(id, kind: kind)) if write_launcher
      tr
    end

    # Directory that holds the per-task launcher. A cmd-safe data dir keeps the
    # original `<data_dir>/launchers` layout (existing tasks keep working); an
    # unsafe one relocates under a fixed, hash-keyed user-level root so the
    # launcher path never inherits '%' or '!' from the data dir.
    def windows_launcher_dir
      return File.join(@config.data_dir, WINDOWS_LAUNCHERS_DIR) if windows_cmd_safe_path?(@config.data_dir)

      key = File.expand_path(@config.data_dir.to_s)
      key = key.downcase if @os == :windows
      File.join(windows_safe_launcher_root, Digest::SHA256.hexdigest(key)[0, 16])
    end

    # Fixed, cmd-safe, user-level root independent of @config.data_dir, so a
    # relocated launcher never travels through the unsafe data dir. Stubbable
    # seam: tests must never write into the developer's real home. Blank or
    # whitespace-only env values are treated as unset (mirroring
    # Platform.default_data_dir), so a stray-space LOCALAPPDATA cannot become a
    # bogus relative launcher root; relative roots fail closed.
    def windows_safe_launcher_root
      base = ENV["LOCALAPPDATA"].to_s.strip
      if base.empty?
        appdata = ENV["APPDATA"].to_s.strip
        if appdata.empty?
          home = Platform.resolve_home.to_s
          if home.empty?
            raise ValidationError, "Cannot create a Windows scheduled task because HOME is not set. " \
                                   "To fix, set LOCALAPPDATA (or HOME/USERPROFILE on Windows)."
          end

          base = File.join(home, "AppData", "Local")
        else
          base = appdata
        end
      end
      unless windows_absolute_path?(base)
        raise ValidationError, "Cannot create a Windows scheduled task because the launcher root '#{base}' is not an absolute path. " \
                               "To fix, set LOCALAPPDATA (or APPDATA) to an absolute path."
      end

      File.join(base, "klim-launchers")
    end

    # Accept POSIX absolute paths plus Windows drive/UNC roots so a Windows
    # launcher root validates the same way on a non-Windows test host.
    def windows_absolute_path?(path)
      File.absolute_path?(path) || path.match?(%r{\A[A-Za-z]:[\\/]}) || path.start_with?("\\\\")
    end

    def windows_launcher_path(slug)
      File.join(windows_launcher_dir, "#{slug}.cmd")
    end

    def windows_launcher_content(id, kind: :job)
      argv = kind == :chain ? chain_command_argv(id) : job_command_argv(id)
      argv = [resolve_windows_ruby_bin(argv[0]), *argv[1..]] unless argv.empty?
      # The launcher runs `setlocal DisableDelayedExpansion` first, so '!' is
      # literal throughout; '%' still expands in a batch file and is escaped as
      # '%%' by windows_batch_escape_percent (via windows_env_assignment and the
      # batch-mode argv quoting below).
      quoted = argv.map { |a| windows_quote_arg(a, batch: true) }.join(" ")
      [
        "@echo off",
        "setlocal DisableDelayedExpansion",
        windows_env_assignment("KLIM_DATA_DIR", @config.data_dir),
        windows_env_assignment("PATH", ENV.fetch("PATH", "")),
        quoted
      ].join("\r\n") + "\r\n"
    end

    def write_windows_launcher(slug, content)
      AtomicFile.write_text(windows_launcher_path(slug), content)
    end

    # Remove launcher scripts whose scheduled task is no longer present,
    # including legacy names left by earlier Klim versions. The active launcher
    # dir may be the relocated (hashed) one, so the legacy
    # `<data_dir>/launchers` directory is swept too whenever it differs. Only
    # files with safe single-segment names are considered so a stray file in the
    # user data dir can never be used for path traversal.
    def cleanup_windows_launchers(active_slugs)
      dirs = [windows_launcher_dir, File.join(@config.data_dir, WINDOWS_LAUNCHERS_DIR)].uniq
      dirs.each do |dir|
        matching_child_paths(dir, prefix: "", suffix: ".cmd", case_insensitive: true).each do |path|
          slug = File.basename(path).sub(/\.cmd\z/i, "")
          next unless slug.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,100}\z/)
          next if active_slugs.include?(slug)

          FileUtils.rm_f(path)
        end
      end
    end

    # schtasks /Query on a missing \Klim\ folder fails with a path-not-found
    # error. Treat only that as "no managed tasks"; access denied and other
    # real errors must still surface.
    def windows_missing_folder_error?(err)
      windows_matching_non_access_error?(err, WINDOWS_MISSING_FOLDER_ERROR)
    end

    # schtasks delete failures for an already-removed task match the shared
    # path/file-missing patterns or explicit task-missing messages, while
    # unrelated "cannot find ..." errors (e.g. user profile or token errors)
    # and access-denied errors stay hard failures.
    def windows_task_missing_error?(err)
      windows_matching_non_access_error?(err, WINDOWS_MISSING_FOLDER_ERROR, WINDOWS_TASK_MISSING_ERROR)
    end

    def windows_matching_non_access_error?(err, *patterns)
      text = err.to_s
      return false if text.match?(WINDOWS_ACCESS_DENIED_ERROR)

      patterns.any? { |pattern| text.match?(pattern) }
    end

    def windows_task_names_from_csv(output)
      output.to_s.each_line.filter_map do |line|
        name = line.split(",").first.to_s.delete('"').strip
        name unless name.empty?
      end
    end

    # Batch files expand '%VAR%'; '%%' is the literal-percent escape. This is
    # only valid inside the launcher (a batch file), never for /TR, which is a
    # `cmd.exe /c` command line where '%%' would stay two characters.
    def windows_batch_escape_percent(value)
      value.to_s.gsub("%", "%%")
    end

    # '%' and '!' cannot be passed through schtasks /TR because cmd.exe expands
    # them (the launcher's `setlocal DisableDelayedExpansion` only protects the
    # launcher-internal lines, not /TR itself).
    def windows_cmd_unsafe_char(text)
      str = text.to_s
      return "%" if str.include?("%")
      return "!" if str.include?("!")

      nil
    end

    # A path is cmd-safe when it carries neither '%' nor '!' and is non-empty.
    def windows_cmd_safe_path?(path)
      str = path.to_s
      !str.empty? && windows_cmd_unsafe_char(str).nil?
    end

    # cmd.exe `set VAR="value"` stores the quotes literally, unlike argv
    # quoting. Quote the whole assignment instead so the value stays clean.
    # This is batch-file content (after `setlocal DisableDelayedExpansion`), so
    # '%' is escaped as '%%' and '!' is left literal.
    def windows_env_assignment(name, value)
      text = windows_batch_escape_percent(value.to_s.gsub(/[\r\n\p{Cc}"]/, ""))
      "set \"#{name}=#{text}\""
    end

    # Minimal cmd.exe quoting: wrap in quotes when the token contains
    # whitespace, a quote, backslash, or cmd.exe metacharacter; double
    # embedded quotes because cmd.exe has no backslash escape for a quote
    # inside a quoted argument.
    #
    # batch: true targets launcher-internal lines (which run after
    # `setlocal DisableDelayedExpansion`): '%' is escaped as '%%' and '!' is
    # allowed. batch: false targets the schtasks /TR value, which runs
    # `cmd.exe /c` with no such guarantees, so '%' and '!' are rejected
    # fail-closed instead.
    def windows_quote_arg(raw, batch: false, label: "command argument")
      text = if batch
               windows_batch_escape_percent(raw.to_s.gsub(/[\r\n\p{Cc}]/, ""))
             else
               reject_cmd_expansion_chars!(raw, label).gsub(/[\r\n\p{Cc}]/, "")
             end
      text = text.gsub('"', '""')
      text.match?(/[\s"^\\&|<>()]/) ? "\"#{text}\"" : text
    end

    # schtasks /TR runs `cmd.exe /c ...`, not a batch file: '%%' does not
    # escape a literal percent there and '%VAR%' still expands. '!' also
    # expands when delayed expansion is enabled via /V:ON or the registry.
    # Launcher-internal lines are written with windows_quote_arg(batch: true)
    # instead, because they run after `setlocal DisableDelayedExpansion`.
    # Fail closed rather than silently change a value the operator did not intend.
    def reject_cmd_expansion_chars!(value, label)
      text = value.to_s
      if text.include?("%")
        raise ValidationError,
              "Cannot create a Windows scheduled task because #{label} contains a percent character (%). " \
              "To fix, use a value without '%' because cmd.exe cannot preserve a literal percent at the command line."
      end
      if text.include?("!")
        raise ValidationError,
              "Cannot create a Windows scheduled task because #{label} contains an exclamation mark (!). " \
              "To fix, use a value without '!' because cmd.exe can expand '!VAR!' when delayed expansion is enabled."
      end

      text
    end

    # Namespace jobs and chains so a job named 'chain-foo' can never collide
    # with chain 'foo'. IDs are allowlisted to <=64 safe characters, so these
    # slugs are always valid schtasks /TN and launcher file names.
    def windows_task_slug(item, kind)
      return nil unless valid_scheduled_id?(item, kind, :windows)

      prefix = kind == :chain ? "klim-chain-" : "klim-job-"
      "#{prefix}#{item["id"]}"
    end

    def resolve_windows_ruby_bin(ruby_bin)
      return ruby_bin unless ruby_bin.to_s.downcase.end_with?("ruby.exe")

      rubyw = File.join(File.dirname(ruby_bin), "rubyw.exe")
      File.exist?(rubyw) ? rubyw : ruby_bin
    end

    # Which schedule kind cron_to_schtasks_schedule emits for a parsed cron.
    # Shared with cron_limitation so a field dropped by the conversion is
    # always reported instead of silently changing the run frequency.
    def schtasks_schedule_kind(cron)
      return :minute if cron[:minute].match?(%r{\A\*/\d+\z})
      return :hour if cron[:hour].match?(%r{\A\*/\d+\z})
      return :weekly if cron[:weekday] != "*" && cron[:weekday].match?(/\A[0-6](?:-[0-6])?\z/)

      :daily
    end

    # Cron fields actually encoded by the chosen schtasks schedule.
    def schtasks_represented_fields(cron)
      case schtasks_schedule_kind(cron)
      when :minute then [:minute]
      when :hour then [:hour]
      when :weekly then %i[weekday hour minute]
      else %i[hour minute]
      end
    end

    def cron_to_schtasks_schedule(cron)
      case schtasks_schedule_kind(cron)
      when :minute
        ["/SC", "MINUTE", "/MO", cron[:minute].match(%r{\A\*/(\d+)\z})[1]]
      when :hour
        ["/SC", "HOURLY", "/MO", cron[:hour].match(%r{\A\*/(\d+)\z})[1]]
      when :weekly
        match = cron[:weekday].match(/\A([0-6])(?:-([0-6]))?\z/)
        days =
          if match[2]
            (match[1].to_i..match[2].to_i).map { |d| DAYS_OF_WEEK[d] }.join(",")
          else
            DAYS_OF_WEEK[match[1].to_i]
          end
        ["/SC", "WEEKLY", "/D", days, "/ST", schtasks_start_time(cron)]
      else
        ["/SC", "DAILY", "/ST", schtasks_start_time(cron)]
      end
    end

    def schtasks_start_time(cron)
      hour = cron[:hour].match?(/\A\d+\z/) ? format("%02d", cron[:hour].to_i) : "02"
      minute = cron[:minute].match?(/\A\d+\z/) ? format("%02d", cron[:minute].to_i) : "00"
      "#{hour}:#{minute}"
    end

    def preview_windows
      @schedule_warnings = []
      lines = []
      warnings = []
      scheduled_items.each do |item, kind|
        warning = cron_warning(item, kind, :windows)
        if warning
          warnings << warning
          # Never preview a task whose schedule cannot be represented exactly.
          next
        end
        next unless windows_task_slug(item, kind)
        next unless valid_cron_expr?(item["cron_expr"])

        begin
          # /TR already arrives wrapped in quotes (windows_task_command);
          # never re-quote it, or copy-pasted preview output gets ""..."".
          lines << build_schtasks_create_args(item, kind).map { |a|
            already_quoted = a.length >= 2 && a.start_with?('"') && a.end_with?('"')
            a.include?(" ") && !already_quoted ? "\"#{a}\"" : a
          }.join(" ")
        rescue ValidationError => e
          warnings << LogSanitizer.sanitize_message(e.message)
        end
      end
      warnings = (warnings + schedule_warnings).uniq
      out = lines.empty? ? "REM No enabled jobs or chains.\n" : lines.join("\n") + "\n"
      ok = warnings.empty?
      { ok: ok, exit_code: ok ? 0 : 1, stdout: out, stderr: warnings.join("\n"), backend: :task_scheduler, platform: :windows }
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: LogSanitizer.sanitize_message(e.message), backend: :task_scheduler, platform: :windows }
    end

    def install_windows!
      AtomicFile.with_lock(scheduler_mutation_lock_path) do
        @schedule_warnings = []
        outputs = []
        errors = []
        desired_names = []
        scheduled_items.each do |item, kind|
          slug = windows_task_slug(item, kind)
          unless slug
            errors << invalid_launchd_id_message(item, kind)
            next
          end
          warning = cron_warning(item, kind, :windows)
          if warning
            errors << warning
            # Skip writes and leave the name out of desired_names so a stale
            # task with the wrong schedule is removed by convergence.
            next
          end
          next unless valid_cron_expr?(item["cron_expr"])

          begin
            cmd = build_schtasks_create_args(item, kind, write_launcher: true)
          rescue ValidationError => e
            errors << LogSanitizer.sanitize_message(e.message)
            # Leave the name out of desired_names so a stale task with an
            # outdated command is removed by convergence.
            next
          end

          desired_names << "\\#{WINDOWS_FOLDER}\\#{slug}"
          out, err, st = capture3_utf8(*cmd)
          if st.success?
            outputs << out.strip
          else
            errors << "#{item["id"]}: #{err.strip}"
          end
        end
        errors = (errors + schedule_warnings).uniq

        # Convergent install: query all tasks in our folder and delete those
        # that no longer have a scheduled definition (disabled/deleted jobs).
        query_out, query_err, query_st = capture3_utf8("schtasks", "/Query", "/TN", "\\#{WINDOWS_FOLDER}\\", "/FO", "CSV", "/NH")
        failed_deletes = []
        desired_slugs = desired_names.map { |n| n.delete_prefix("\\#{WINDOWS_FOLDER}\\") }
        if query_st.success?
          windows_task_names_from_csv(query_out).each do |name|
            next if desired_names.include?(name)

            _o, err, st = capture3_utf8("schtasks", "/Delete", "/TN", name, "/F")
            if st.success?
              outputs << "Removed stale #{name}"
            elsif !windows_task_missing_error?(err)
              errors << "#{name}: #{err.strip}"
              failed_deletes << name
            end
          end
          active_slugs = desired_slugs + failed_deletes.map { |n| n.delete_prefix("\\#{WINDOWS_FOLDER}\\") }
          cleanup_windows_launchers(active_slugs)
        elsif windows_missing_folder_error?(query_err)
          cleanup_windows_launchers(desired_slugs)
        else
          # Enumeration failed for a real reason: leave launchers untouched
          # so tasks we could not inspect keep their working command lines.
          errors << "Cannot enumerate stale #{WINDOWS_FOLDER} tasks: #{query_err.strip}"
        end

        {
          ok: errors.empty?,
          exit_code: errors.empty? ? 0 : 1,
          stdout: outputs.join("\n") + (outputs.empty? ? "" : "\n"),
          stderr: errors.join("\n"),
          backend: :task_scheduler,
          platform: :windows
        }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :task_scheduler, platform: :windows }
    end

    def remove_windows!
      AtomicFile.with_lock(scheduler_mutation_lock_path) do
        outputs = []
        errors = []
        # Enumerate the managed folder rather than the current stores: a
        # deleted/disabled job's task would otherwise never be removed.
        query_out, query_err, query_st = capture3_utf8("schtasks", "/Query", "/TN", "\\#{WINDOWS_FOLDER}\\", "/FO", "CSV", "/NH")
        unless query_st.success?
          if windows_missing_folder_error?(query_err)
            cleanup_windows_launchers([])
            return { ok: true, exit_code: 0, stdout: "No Klim scheduled tasks found.\n", stderr: "",
                     backend: :task_scheduler, platform: :windows }
          end
          return { ok: false, exit_code: 1, stdout: "", stderr: query_err.strip, backend: :task_scheduler, platform: :windows }
        end

        remaining_names = []
        windows_task_names_from_csv(query_out).each do |name|
          out, err, st = capture3_utf8("schtasks", "/Delete", "/TN", name, "/F")
          if st.success? || windows_task_missing_error?(err)
            outputs << out.strip unless out.to_s.strip.empty?
          else
            errors << "#{name}: #{err.strip}"
            remaining_names << name
          end
        end
        cleanup_windows_launchers(remaining_names.map { |n| n.delete_prefix("\\#{WINDOWS_FOLDER}\\") })
        {
          ok: errors.empty?,
          exit_code: errors.empty? ? 0 : 1,
          stdout: outputs.join("\n") + (outputs.empty? ? "" : "\n"),
          stderr: errors.join("\n"),
          backend: :task_scheduler,
          platform: :windows
        }
      end
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :task_scheduler, platform: :windows }
    end

    def status_windows
      AtomicFile.with_lock(scheduler_mutation_lock_path) do
        stdout, stderr, st = capture3_utf8("schtasks", "/Query", "/TN", "\\#{WINDOWS_FOLDER}\\", "/FO", "LIST")
        if st.success?
          { ok: true, content: stdout, backend: :task_scheduler, platform: :windows }
        elsif windows_missing_folder_error?(stderr)
          { ok: true, content: "", backend: :task_scheduler, platform: :windows }
        else
          { ok: false, content: "", error: stderr.strip, backend: :task_scheduler, platform: :windows }
        end
      end
    # scheduler_mutation_lock_path raises ValidationError when HOME is unset.
    rescue SystemCallError, ValidationError, EncodingError, ArgumentError => e
      { ok: false, content: "", error: e.message, backend: :task_scheduler, platform: :windows }
    end

    def shell_quote_posix(str)
      "'#{str.to_s.gsub("'", "'\\\\''")}'"
    end

    # In a crontab command field '%' is a newline delimiter, so escape it as
    # '\%'. Backslash is only special to cron immediately before '%'; escaping
    # backslashes as well would corrupt hand-edited paths and env values.
    def escape_cron_percent(str)
      str.to_s.chars.map { |ch| ch.ord == "%".ord ? "\\%" : ch }.join
    end
  end
end
