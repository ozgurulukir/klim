# frozen_string_literal: true

require "cgi"
require "fileutils"
require_relative "../atomic_file"

module AuditManager
  class Scheduler
    # macOS user LaunchAgents backend: plist generation and launchctl management.
    module LaunchdBackend
      LAUNCHD_PREFIX = "io.klim"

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

      private

      def launch_agents_dir
        home = Platform.resolve_home.to_s
        raise ValidationError, "Cannot install LaunchAgents because HOME is not set. To fix, set HOME to your user home directory." if home.empty?

        File.join(home, "Library", "LaunchAgents")
      end

      # Stored ids are hand-editable jobs.json/chains.json data, so they must
      # never reach the LaunchAgent plist path raw: an id such as
      # "x/../../evil" would escape launch_agents_dir on install. Re-apply
      # the save-time id allowlist at this sink (mirroring validated_cron_expr
      # for the Linux block); invalid items are skipped and reported instead
      # of aborting the valid ones.
      def launchd_plist_path(item, kind)
        id = item["id"]
        return nil unless ResourceId.valid?(id)

        suffix = kind == :chain ? "chain.#{id}" : id
        File.join(launch_agents_dir, "#{LAUNCHD_PREFIX}.#{suffix}.plist")
      end

      def invalid_launchd_id_message(item, kind)
        LogSanitizer.sanitize_message(
          "Skipped #{kind} with invalid id '#{item["id"]}': " \
          "id must start with a letter or digit and contain only letters, digits, '-' or '_'."
        )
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
    end
  end
end
