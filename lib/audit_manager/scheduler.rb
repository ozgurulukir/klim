# frozen_string_literal: true

require "open3"
require "fileutils"
require "rbconfig"
require "cgi"

module AuditManager
  # User-level multi-platform job scheduler:
  # - Linux:   user crontab (`crontab -l` / `crontab -`)
  # - macOS:   user LaunchAgents (`~/Library/LaunchAgents/io.klim.<id>.plist` + `launchctl`)
  # - Windows: Windows Task Scheduler (`schtasks.exe`, user-level `\Klim\<id>`)
  class Scheduler
    CRON_BEGIN = "# BEGIN KLIM MANAGED BLOCK"
    CRON_END = "# END KLIM MANAGED BLOCK"
    LAUNCHD_PREFIX = "io.klim"
    WINDOWS_FOLDER = "Klim"
    DAYS_OF_WEEK = %w[SUN MON TUE WED THU FRI SAT].freeze

    attr_reader :os

    def initialize(config, os: Platform.os)
      @config = config
      @os = os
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

    # Parse 5-field cron expression into structured parts.
    def parse_cron(expr)
      parts = expr.to_s.strip.split(/\s+/)
      parts = %w[0 2 * * *] unless parts.size == 5
      { minute: parts[0], hour: parts[1], day: parts[2], month: parts[3], weekday: parts[4] }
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
            <string>#{CGI.escapeHTML(ENV.fetch("PATH", "/usr/local/bin:/usr/bin:/bin"))}</string>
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
    def build_schtasks_create_args(item, kind = :job)
      task_slug = kind == :chain ? "chain-#{item["id"]}" : item["id"]
      task_name = "\\#{WINDOWS_FOLDER}\\#{task_slug}"
      cron = parse_cron(item["cron_expr"])
      tr = windows_task_command(item["id"], kind: kind)

      args = ["schtasks", "/Create", "/F", "/TN", task_name, "/TR", tr]
      args.concat(cron_to_schtasks_schedule(cron))
      args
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

    # --- Linux (user crontab) ---

    # Stored cron_expr is hand-editable jobs.json data, so it must never
    # reach the crontab raw: a newline would inject extra cron lines
    # into the installed block. Emit only the five-field shape parse_cron
    # enforces on the other platforms, with each field limited to cron
    # field characters; anything else falls back to the default schedule.
    def validated_cron_expr(raw)
      parts = raw.to_s.strip.split(/\s+/)
      return Config::DEFAULT_CRON_EXPR unless parts.size == 5
      return Config::DEFAULT_CRON_EXPR unless parts.all? { |field| field.match?(/\A[\d*\/,\-A-Za-z]+\z/) }

      parts.join(" ")
    end

    def render_linux_block
      lines = [
        CRON_BEGIN,
        "KLIM_DATA_DIR=#{@config.data_dir}",
        "PATH=#{ENV.fetch("PATH", "/usr/local/bin:/usr/bin:/bin")}"
      ]
      log_file = File.join(@config.logs_dir, "cron.log")
      scheduled_items.each do |item, kind|
        expr = validated_cron_expr(item["cron_expr"])
        argv = kind == :chain ? chain_command_argv(item["id"]) : job_command_argv(item["id"])
        cmd = argv.map { |a| shell_quote_posix(a) }.join(" ")
        lines << "#{expr} #{cmd} >> #{shell_quote_posix(log_file)} 2>&1"
      end
      lines << CRON_END
      lines.join("\n") + "\n"
    end

    def preview_linux
      { ok: true, exit_code: 0, stdout: render_linux_block, stderr: "", backend: :crontab, platform: :linux }
    end

    def install_linux!
      existing = read_user_crontab
      cleaned = strip_managed_block(existing)
      updated = cleaned.strip.empty? ? render_linux_block : "#{cleaned.rstrip}\n\n#{render_linux_block}"
      write_user_crontab(updated)
    end

    def remove_linux!
      existing = read_user_crontab
      cleaned = strip_managed_block(existing)
      write_user_crontab(cleaned)
    end

    def status_linux
      stdout, stderr, st = Open3.capture3("crontab", "-l")
      if st.success?
        { ok: true, content: stdout, backend: :crontab, platform: :linux }
      else
        { ok: false, content: "", error: stderr.strip, backend: :crontab, platform: :linux }
      end
    rescue Errno::ENOENT => e
      { ok: false, content: "", error: e.message, backend: :crontab, platform: :linux }
    end

    def read_user_crontab
      stdout, _stderr, st = Open3.capture3("crontab", "-l")
      st.success? ? stdout : ""
    rescue Errno::ENOENT
      ""
    end

    def write_user_crontab(content)
      _out, stderr, st = Open3.capture3("crontab", "-", stdin_data: content)
      {
        ok: st.success?,
        exit_code: st.exitstatus,
        stdout: st.success? ? "Updated user crontab.\n" : "",
        stderr: stderr,
        backend: :crontab,
        platform: :linux
      }
    rescue Errno::ENOENT => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :crontab, platform: :linux }
    end

    def strip_managed_block(text)
      in_block = false
      kept = []
      text.each_line do |line|
        if line.strip == CRON_BEGIN || line.strip == "# BEGIN AGY-AUDIT-MANAGER"
          in_block = true
          next
        end
        if line.strip == CRON_END || line.strip == "# END AGY-AUDIT-MANAGER"
          in_block = false
          next
        end
        kept << line unless in_block
      end
      kept.join
    end

    # --- macOS (user LaunchAgents) ---

    def launch_agents_dir
      File.join(Platform.resolve_home, "Library", "LaunchAgents")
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
      return nil unless id.is_a?(String) && id.match?(regex)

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
    end

    def install_macos!
      FileUtils.mkdir_p(launch_agents_dir)
      @config.ensure_directories!
      installed = []
      errors = []

      scheduled_items.each do |item, kind|
        path = launchd_plist_path(item, kind)
        if path.nil?
          errors << invalid_launchd_id_message(item, kind)
          next
        end
        File.write(path, build_launchd_plist(item, kind))
        Open3.capture3("launchctl", "unload", path)
        _o, err, st = Open3.capture3("launchctl", "load", "-w", path)
        if st.success?
          installed << path
        else
          errors << "#{item["id"]}: #{err.strip}"
        end
      end

      {
        ok: errors.empty?,
        exit_code: errors.empty? ? 0 : 1,
        stdout: installed.map { |p| "Installed #{p}\n" }.join,
        stderr: errors.join("\n"),
        backend: :launchd,
        platform: :macos
      }
    rescue Errno::ENOENT => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :launchd, platform: :macos }
    end

    def remove_macos!
      pattern = File.join(launch_agents_dir, "#{LAUNCHD_PREFIX}.*.plist")
      removed = []
      Dir.glob(pattern).each do |path|
        Open3.capture3("launchctl", "unload", path)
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
    rescue Errno::ENOENT => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :launchd, platform: :macos }
    end

    def status_macos
      stdout, stderr, st = Open3.capture3("launchctl", "list")
      if st.success?
        filtered = stdout.lines.select { |l| l.include?(LAUNCHD_PREFIX) }.join
        { ok: true, content: filtered, backend: :launchd, platform: :macos }
      else
        { ok: false, content: "", error: stderr.strip, backend: :launchd, platform: :macos }
      end
    rescue Errno::ENOENT => e
      { ok: false, content: "", error: e.message, backend: :launchd, platform: :macos }
    end

    def cron_to_launchd_calendar(cron)
      cal = {}
      cal["Minute"] = cron[:minute].to_i if cron[:minute] =~ /\A\d+\z/
      cal["Hour"] = cron[:hour].to_i if cron[:hour] =~ /\A\d+\z/
      cal["Day"] = cron[:day].to_i if cron[:day] =~ /\A\d+\z/
      cal["Month"] = cron[:month].to_i if cron[:month] =~ /\A\d+\z/
      cal["Weekday"] = cron[:weekday].to_i if cron[:weekday] =~ /\A\d+\z/
      cal["Minute"] = 0 if cal.empty?
      cal
    end

    # --- Windows (Task Scheduler / schtasks.exe) ---

    def windows_task_command(id, kind: :job)
      argv = kind == :chain ? chain_command_argv(id) : job_command_argv(id)
      argv = [resolve_windows_ruby_bin(argv[0]), *argv[1..]] unless argv.empty?
      argv.map { |a| a.include?(" ") ? "\"#{a}\"" : a }.join(" ")
    end

    def resolve_windows_ruby_bin(ruby_bin)
      return ruby_bin unless ruby_bin.to_s.downcase.end_with?("ruby.exe")

      rubyw = File.join(File.dirname(ruby_bin), "rubyw.exe")
      File.exist?(rubyw) ? rubyw : ruby_bin
    end

    def cron_to_schtasks_schedule(cron)
      if cron[:minute] =~ %r{\A\*/(\d+)\z}
        return ["/SC", "MINUTE", "/MO", Regexp.last_match(1)]
      end
      if cron[:hour] =~ %r{\A\*/(\d+)\z}
        return ["/SC", "HOURLY", "/MO", Regexp.last_match(1)]
      end

      hour = cron[:hour] =~ /\A\d+\z/ ? format("%02d", cron[:hour].to_i) : "02"
      minute = cron[:minute] =~ /\A\d+\z/ ? format("%02d", cron[:minute].to_i) : "00"
      start_time = "#{hour}:#{minute}"

      if cron[:weekday] != "*" && cron[:weekday] =~ /\A([0-6])(?:-([0-6]))?\z/
        days =
          if Regexp.last_match(2)
            (Regexp.last_match(1).to_i..Regexp.last_match(2).to_i).map { |d| DAYS_OF_WEEK[d] }.join(",")
          else
            DAYS_OF_WEEK[Regexp.last_match(1).to_i]
          end
        return ["/SC", "WEEKLY", "/D", days, "/ST", start_time]
      end

      ["/SC", "DAILY", "/ST", start_time]
    end

    def preview_windows
      lines = scheduled_items.map do |item, kind|
        build_schtasks_create_args(item, kind).map { |a| a.include?(" ") ? "\"#{a}\"" : a }.join(" ")
      end
      out = lines.empty? ? "REM No enabled jobs or chains.\n" : lines.join("\n") + "\n"
      { ok: true, exit_code: 0, stdout: out, stderr: "", backend: :task_scheduler, platform: :windows }
    end

    def install_windows!
      outputs = []
      errors = []
      scheduled_items.each do |item, kind|
        cmd = build_schtasks_create_args(item, kind)
        out, err, st = Open3.capture3(*cmd)
        if st.success?
          outputs << out.strip
        else
          errors << "#{item["id"]}: #{err.strip}"
        end
      end
      {
        ok: errors.empty?,
        exit_code: errors.empty? ? 0 : 1,
        stdout: outputs.join("\n") + (outputs.empty? ? "" : "\n"),
        stderr: errors.join("\n"),
        backend: :task_scheduler,
        platform: :windows
      }
    rescue Errno::ENOENT => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :task_scheduler, platform: :windows }
    end

    def remove_windows!
      outputs = []
      errors = []
      task_slugs = @job_store.all.map { |j| j["id"] } + @chain_store.all.map { |c| "chain-#{c["id"]}" }
      task_slugs.each do |slug|
        task_name = "\\#{WINDOWS_FOLDER}\\#{slug}"
        out, err, st = Open3.capture3("schtasks", "/Delete", "/TN", task_name, "/F")
        if st.success?
          outputs << out.strip
        elsif !err.include?("cannot find")
          errors << "#{slug}: #{err.strip}"
        end
      end
      {
        ok: errors.empty?,
        exit_code: errors.empty? ? 0 : 1,
        stdout: outputs.join("\n") + (outputs.empty? ? "" : "\n"),
        stderr: errors.join("\n"),
        backend: :task_scheduler,
        platform: :windows
      }
    rescue Errno::ENOENT => e
      { ok: false, exit_code: 1, stdout: "", stderr: e.message, backend: :task_scheduler, platform: :windows }
    end

    def status_windows
      stdout, stderr, st = Open3.capture3("schtasks", "/Query", "/TN", "\\#{WINDOWS_FOLDER}\\", "/FO", "LIST")
      if st.success?
        { ok: true, content: stdout, backend: :task_scheduler, platform: :windows }
      else
        { ok: false, content: "", error: stderr.strip, backend: :task_scheduler, platform: :windows }
      end
    rescue Errno::ENOENT => e
      { ok: false, content: "", error: e.message, backend: :task_scheduler, platform: :windows }
    end

    def shell_quote_posix(str)
      "'#{str.to_s.gsub("'", "'\\\\''")}'"
    end
  end
end
