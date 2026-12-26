# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require_relative "../atomic_file"
require_relative "../text_normalizer"

module AuditManager
  class Scheduler
    # Linux user crontab backend: managed-block rendering, preview, install,
    # removal and status via `crontab -l` / `crontab -`.
    module CrontabBackend
      CRON_BEGIN = "# BEGIN KLIM MANAGED BLOCK"
      CRON_END = "# END KLIM MANAGED BLOCK"
      LEGACY_CRON_BEGIN = "# BEGIN AGY-AUDIT-MANAGER"
      LEGACY_CRON_END = "# END AGY-AUDIT-MANAGER"
      LINUX_LAUNCHER_NAME = "cron-run.sh"

      # Extracts the managed block(s) (markers included) from crontab text. Both
      # the current and legacy AGY-AUDIT-MANAGER markers are recognized so an
      # older install is not reported as "not installed". Unbalanced,
      # out-of-order or mismatched markers return nil instead of crashing or
      # showing a misleading diff; install_state distinguishes that malformed
      # case (markers present but no valid block) from a marker-less crontab.
      def managed_block(text)
        lines = UnifiedDiff.normalize_diff_lines(text)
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

      private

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

      def linux_crontab_lock_path
        user_scheduler_lock_path(".klim-linux-crontab.lock", "modify the user crontab")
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
        UnifiedDiff.normalize_diff_lines(text).any? do |line|
          managed_begin_family(line) || managed_end_family(line)
        end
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
end
