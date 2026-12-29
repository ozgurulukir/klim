# frozen_string_literal: true

require "rbconfig"
require_relative "cli_commands"
require_relative "cli_chain_commands"

module AuditManager
  # Canonical run-history statuses, shared by the CLI filter and completions.
  VALID_STATUSES = %w[ok error timeout skipped_locked interrupted].freeze

  # Headless CLI entrypoint for Klim (`bin/klim`).
  class CLI
    include CLICommands
    include CLIChainCommands

    PASSIVE_NOTICE_COMMANDS = %w[
      status locks jobs chains chain prompts agents history reports cron schedule
    ].freeze

    # Options whose following token is a required value. The global --lang
    # extractor must skip those tokens so a value such as `--lang=tr` stays
    # with the option that owns it. Shared with shell completion generators.
    VALUE_TAKING_OPTIONS = Completions::VALUE_TAKING_OPTIONS

    # Entrypoint used by exe/klim and bin/klim: construction (which bootstraps
    # the data dir) happens outside #run, so rescue bootstrap failures here as
    # well and keep the output to one sanitized line without a backtrace.
    def self.main(argv)
      new(argv).run
    rescue SignalException => e
      # Interrupted runs already persisted their report/manifest; exit with a
      # signal-conventional status instead of dumping a raw backtrace.
      warn "Klim: #{LogSanitizer.sanitize_message(e.message)}"
      128 + (e.signo || 2).to_i
    rescue OptionParser::ParseError, ValidationError, SystemCallError, EncodingError, ArgumentError => e
      warn "Error: #{LogSanitizer.sanitize_message(e.message)}"
      2
    end

    def initialize(argv, config: nil, stdout: $stdout, stderr: $stderr, update_checker: nil)
      @argv = argv.dup
      @config = config || AuditManager::Config.new
      @stdout = stdout
      @stderr = stderr
      @update_checker = update_checker
    end

    def run
      extract_global_locale!
      return print_help(0) if @argv.empty?

      cmd = @argv.shift
      json_requested = @argv.include?("--json") || @argv.include?("-j")
      code =
        case cmd
        when "run"                   then cmd_run(@argv)
        when "status"                then cmd_status(@argv)
        when "locks"                 then cmd_locks(@argv)
        when "doctor"                then cmd_doctor(@argv)
        when "jobs"                  then cmd_jobs(@argv)
        when "chains", "chain"       then cmd_chains(@argv)
        when "prompts"               then cmd_prompts(@argv)
        when "agents"                then cmd_agents(@argv)
        when "history"               then cmd_history(@argv)
        when "reports"               then cmd_reports(@argv)
        when "cron", "schedule"      then cmd_cron(@argv)
        when "gc"                    then cmd_gc(@argv)
        when "ui"                    then cmd_ui(@argv)
        when "completion"            then cmd_completion(@argv)
        when "__complete"            then cmd_internal_complete(@argv)
        when "version", "-v", "--version"
          cmd_version(@argv)
        when "help", "-h", "--help"
          print_help(0)
        else
          @stderr.puts "Unknown command '#{LogSanitizer.sanitize_message(cmd)}'. Run 'klim --help' for usage."
          2
        end

      maybe_print_update_notice(cmd, json_requested: json_requested) if code == 0
      code
    rescue OptionParser::ParseError, AuditManager::ValidationError, SystemCallError, EncodingError, ArgumentError => e
      @stderr.puts "Error: #{LogSanitizer.sanitize_message(e.message)}"
      2
    end

    private

    def job_store
      @job_store ||= AuditManager::JobStore.new(@config)
    end

    def prompt_store
      @prompt_store ||= AuditManager::PromptStore.new(@config)
    end

    def chain_store
      @chain_store ||= AuditManager::ChainStore.new(@config)
    end

    def history_store
      @history_store ||= AuditManager::HistoryStore.new(@config)
    end

    def runner
      @runner ||= AuditManager::Runner.new(config: @config)
    end

    def chain_runner
      @chain_runner ||= AuditManager::ChainRunner.new(config: @config)
    end

    def update_checker
      @update_checker ||= AuditManager::UpdateChecker.new(@config)
    end

    def extract_global_locale!
      # A `--` marker ends global option scanning: everything after it belongs
      # to the command handler, even if it looks like `--lang=tr`.
      limit = @argv.index("--") || @argv.length
      index = 0
      while index < limit
        token = @argv[index].to_s
        if token == "--lang"
          apply_global_locale!(@argv[index + 1])
          @argv.slice!(index, 2)
          limit -= 2
        elsif token.start_with?("--lang=")
          apply_global_locale!(token.split("=", 2).last)
          @argv.slice!(index, 1)
          limit -= 1
        else
          index += skip_option_value?(token) ? 2 : 1
        end
      end
    end

    def apply_global_locale!(value)
      if value.to_s.empty? || value.to_s.start_with?("-")
        raise ValidationError, "--lang requires a value. To fix, pass --lang en or --lang=tr."
      end

      locale = I18n.normalize_locale(value)
      unless locale
        raise ValidationError,
              "Unknown locale '#{LogSanitizer.sanitize_message(value)}'. Supported locales: #{I18n::SUPPORTED_LOCALES.join(", ")}."
      end

      I18n.locale = locale
    end

    def skip_option_value?(token)
      return false if token.include?("=")
      return true if VALUE_TAKING_OPTIONS.include?(token)
      return false unless token.start_with?("--")

      # OptionParser accepts unique long-option prefixes; mirror that so an
      # abbreviated value-taking option still keeps its following value token.
      VALUE_TAKING_OPTIONS.one? { |option| option.start_with?(token) }
    end

    def cmd_completion(args)
      rest = build_option_parser("Usage: klim completion <#{Completions::SUPPORTED_SHELLS.join("|")}>").parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      shell = rest.first
      if shell.to_s.empty?
        @stderr.puts "Usage: klim completion <#{Completions::SUPPORTED_SHELLS.join("|")}>"
        return 2
      end

      @stdout.write Completions.generate(shell)
      0
    end

    def cmd_internal_complete(args)
      topic = args.first.to_s
      items =
        case topic
        when "jobs"     then job_store.all.map { |j| j["id"] }
        when "chains"   then chain_store.all.map { |c| c["id"] }
        when "prompts"  then prompt_store.all.map { |p| p["id"] }
        when "agents"   then AgentRegistry::ALLOWED_IDS
        when "shells"   then Completions::SUPPORTED_SHELLS
        when "statuses" then VALID_STATUSES
        when "sources"  then %w[prompt inline file]
        else []
        end
      items.each { |item| @stdout.puts item }
      0
    rescue StandardError
      0
    end

    def parse_json_flag(args, banner, keep_rest: false)
      json_mode = false
      parser = build_option_parser(banner) do |o|
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      if keep_rest
        parser.parse!(args)
      else
        rest = parser.parse(args)
        raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?
      end
      json_mode
    end

    def with_dry_run(enabled)
      return yield unless enabled

      previous = ENV["AUDIT_DRY_RUN"]
      ENV["AUDIT_DRY_RUN"] = "1"
      yield
    ensure
      if enabled
        if previous.nil?
          ENV.delete("AUDIT_DRY_RUN")
        else
          ENV["AUDIT_DRY_RUN"] = previous
        end
      end
    end

    # Temporarily sets an opt-in env var for one CLI invocation, restoring the
    # previous value (or deleting it) on exit even if the command raises.
    def with_env(key, value, enabled: true)
      return yield unless enabled

      previous = ENV[key]
      ENV[key] = value
      yield
    ensure
      if enabled
        previous.nil? ? ENV.delete(key) : ENV[key] = previous
      end
    end

    def maybe_print_update_notice(cmd, json_requested:)
      return if json_requested
      return unless PASSIVE_NOTICE_COMMANDS.include?(cmd)
      return unless @stderr.respond_to?(:tty?) && @stderr.tty?

      info = update_checker.cached_status
      return unless info["update_available"]

      @stderr.puts "Update available: v#{info["current_version"]} -> v#{info["latest_version"]} (run: #{info["update_command"]})"
    rescue StandardError
      nil
    end

    def print_help(code)
      @stdout.puts <<~HELP
        klim #{AuditManager::VERSION} - Headless multi-repo coding-agent job manager

        Usage:
          klim <command> [subcommand] [options]

        Commands:
          run [JOB_ID]       Run a single job or all enabled jobs (--all, --dry-run, --fetch, --require-clean, --json)
          status             Show summary metrics and data directory (--json)
          locks              Inspect active and stale run locks (--json, --prune)
          doctor             Check OS, Ruby, data dir, git, scheduler, and agents (--json)
          jobs               Manage jobs (list, show, create, update, delete, enable, disable)
          chains             Manage & run linear job chains (list, show, create, update, delete, enable, disable, run, runs, validate)
          chain              Alias for chains (same subcommands)
          prompts            Manage reusable prompts (list, show, create, update, delete)
          agents             List supported headless agents and local availability (--json)
          history            Inspect run history (--job, --status, --limit, --json)
          reports [JOB_ID]   Show latest report for a job or list report paths (--path)
          cron               Manage user-level crontab (preview, install, remove, status)
          gc                 Remove stale ephemeral worktrees (--dry-run, --json)
          ui                 Start optional local Web UI (--host, --port)
          completion <shell> Print shell completion script (bash, zsh, fish, pwsh)
          version            Print version (--check, --json)
          help               Show this help

        Environment:
          KLIM_LANG              UI/seed language: en (default) or tr
          KLIM_DATA_DIR          Override runtime data directory (OS default: XDG / App Support / LocalAppData)
          KLIM_NO_UPDATE_CHECK=1 Disable update checks and notices
          AUDIT_DATA_DIR         Legacy alias for KLIM_DATA_DIR
          AUDIT_DRY_RUN=1        Skip external agent invocation and custom scripts during runs
      HELP
      code
    end
  end
end
