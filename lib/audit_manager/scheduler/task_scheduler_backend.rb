# frozen_string_literal: true

require "digest"
require "fileutils"
require "rbconfig"
require_relative "../atomic_file"

module AuditManager
  class Scheduler
    # Windows Task Scheduler backend: schtasks.exe argument generation,
    # per-task cmd launchers, preview, install, removal and status.
    module TaskSchedulerBackend
      WINDOWS_FOLDER = "Klim"
      WINDOWS_LAUNCHERS_DIR = "launchers"
      # schtasks.exe rejects /TR values longer than 261 characters.
      WINDOWS_TR_MAX_LENGTH = 261
      WINDOWS_STEP_CRON_ERROR =
        "schtasks cannot represent '*/N' steps exactly because MINUTE/HOURLY tasks have no fixed start time (/ST); " \
        "use an explicit numeric minute and hour schedule"
      WINDOWS_MISSING_FOLDER_ERROR = /cannot find (?:the )?(?:path|file) specified|task folder .* does not exist|folder .* (?:not found|does not exist)|no such (?:file|directory)/i
      WINDOWS_TASK_MISSING_ERROR = /(?:specified )?task (?:name )?.*does not exist|cannot find (?:the )?(?:task|system)\b/i
      WINDOWS_ACCESS_DENIED_ERROR = /access is denied|permission denied|insufficient privileges/i
      DAYS_OF_WEEK = %w[SUN MON TUE WED THU FRI SAT].freeze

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
              errors << invalid_scheduled_id_message(item, kind)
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
    end
  end
end
