# frozen_string_literal: true

require "json"
require "optparse"

module AuditManager
  # Chain subcommand handlers for AuditManager::CLI.
  module CLIChainCommands
    private

    def cmd_chains(args)
      action = args.shift || "list"
      case action
      when "list", "ls"   then chains_list(args)
      when "show"         then chains_show(args)
      when "create"       then chains_create(args)
      when "update"       then chains_update(args)
      when "delete", "rm" then chains_delete(args)
      when "enable"       then chains_toggle(args, true)
      when "disable"      then chains_toggle(args, false)
      when "run"          then chains_run(args)
      when "runs"         then chains_runs(args)
      when "validate"     then chains_validate(args)
      else
        raise ValidationError, "Unknown chains subcommand '#{action}'. Expected: list, show, create, update, delete, enable, disable, run, runs, validate."
      end
    end

    def chains_list(args)
      json_mode = parse_json_flag(args, "Usage: klim chains list [--json]")
      chains = chain_store.all
      if json_mode
        @stdout.puts JSON.pretty_generate(chains)
      elsif chains.empty?
        @stdout.puts "No chains configured."
      else
        @stdout.puts format("%-22s %-8s %-12s %-14s %s", "ID", "STATE", "HANDOFF", "CRON", "STEPS")
        chains.each do |chain|
          @stdout.puts format(
            "%-22s %-8s %-12s %-14s %s",
            chain["id"],
            chain["enabled"] ? "enabled" : "paused",
            chain["handoff_mode"],
            chain["cron_expr"].empty? ? "-" : chain["cron_expr"],
            chain["steps"].join(" -> ")
          )
        end
      end
      0
    end

    def chains_show(args)
      json_mode = parse_json_flag(args, "Usage: klim chains show <CHAIN_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      chain_id = args.first
      raise ValidationError, "Cannot show chain because CHAIN_ID is missing. Usage: klim chains show <CHAIN_ID>." if chain_id.to_s.empty?

      chain = chain_store.find(chain_id)
      raise ValidationError, "Chain '#{chain_id}' was not found." unless chain

      if json_mode
        @stdout.puts JSON.pretty_generate(chain)
      else
        @stdout.puts "ID:            #{chain["id"]}"
        @stdout.puts "Name:          #{chain["name"]}"
        @stdout.puts "Enabled:       #{chain["enabled"]}"
        @stdout.puts "Steps:         #{chain["steps"].join(" -> ")}"
        @stdout.puts "Cron:          #{chain["cron_expr"].empty? ? "(none)" : chain["cron_expr"]}"
        @stdout.puts "Handoff Mode:  #{chain["handoff_mode"]}"
        @stdout.puts "Stop on Error: #{chain["stop_on_error"]}"
        @stdout.puts "Max Duration:  #{format_max_duration(chain["max_duration_sec"])}"
        @stdout.puts "Prompt Preamble: #{format_prompt_block(chain["prompt_preamble"])}"
        @stdout.puts "Prompt Suffix:   #{format_prompt_block(chain["prompt_suffix"])}"
        @stdout.puts "Description:   #{chain["description"]}" unless chain["description"].empty?
      end
      0
    end

    def chains_create(args)
      opts = {
        "enabled" => Config::DEFAULT_CHAIN_ENABLED,
        "stop_on_error" => Config::DEFAULT_CHAIN_STOP_ON_ERROR,
        "handoff_mode" => Config::DEFAULT_HANDOFF_MODE,
        "cron_expr" => "",
        "description" => "",
        "prompt_preamble" => "",
        "prompt_suffix" => "",
        "max_duration_sec" => Config::DEFAULT_CHAIN_MAX_DURATION_SEC
      }
      json_mode = false
      strict = false

      parser = build_option_parser("Usage: klim chains create --id ID --name NAME --steps JOB1,JOB2 [--strict] [options]") do |o|
        o.on("--id ID", "Unique chain ID") { |v| opts["id"] = v }
        o.on("--name NAME", "Display name") { |v| opts["name"] = v }
        o.on("--description DESC", "Optional description") { |v| opts["description"] = v }
        o.on("--steps LIST", "Comma-separated ordered job IDs (e.g. audit,review)") { |v| opts["steps"] = v }
        o.on("--cron EXPR", "Optional 5-field cron schedule") { |v| opts["cron_expr"] = v }
        o.on("--handoff MODE", "Handoff mode: best_effort (default) or strict") { |v| opts["handoff_mode"] = v }
        o.on("--max-duration SEC", "Chain wall-clock budget in seconds (0 = unlimited)") { |v| opts["max_duration_sec"] = v }
        o.on("--preamble-file PATH", "Read chain prompt preamble from UTF-8 file") { |v| opts["prompt_preamble"] = read_prompt_file!(v, "--preamble-file") }
        o.on("--suffix-file PATH", "Read chain prompt suffix from UTF-8 file") { |v| opts["prompt_suffix"] = read_prompt_file!(v, "--suffix-file") }
        o.on("--continue-on-error", "Continue remaining steps even if a step fails") { opts["stop_on_error"] = false }
        o.on("--disabled", "Create chain in paused state") { opts["enabled"] = false }
        o.on("--strict", "Refuse to save when chain lint reports errors") { strict = true }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse!(args)
      raise ValidationError, "Unexpected arguments: #{rest.join(" ")}" unless rest.empty?

      enforce_strict_lint!(opts) if strict
      chain = chain_store.save(opts, creating: true)
      if json_mode
        @stdout.puts JSON.pretty_generate(chain)
      else
        @stdout.puts "Created chain '#{chain["id"]}' (#{chain["steps"].join(" -> ")})."
      end
      0
    end

    # Read-modify-write edit of a saved chain definition. Only chains.json
    # is rewritten; historical run manifests under chains/<id>/runs/ are
    # never touched by an update.
    def chains_update(args)
      opts = {}
      dry_run = false
      json_mode = false
      strict = false

      parser = build_option_parser("Usage: klim chains update <CHAIN_ID> [--strict] [options]") do |o|
        o.on("--name NAME", "Display name") { |v| opts["name"] = v }
        o.on("--description DESC", "Optional description") { |v| opts["description"] = v }
        o.on("--steps LIST", "Comma-separated ordered job IDs (e.g. audit,review)") { |v| opts["steps"] = v }
        o.on("--cron EXPR", "Optional 5-field cron schedule") { |v| opts["cron_expr"] = v }
        o.on("--handoff MODE", "Handoff mode: best_effort (default) or strict") { |v| opts["handoff_mode"] = v }
        o.on("--max-duration SEC", "Chain wall-clock budget in seconds (0 = unlimited)") { |v| opts["max_duration_sec"] = v }
        o.on("--preamble-file PATH", "Read chain prompt preamble from UTF-8 file") { |v| opts["prompt_preamble"] = read_prompt_file!(v, "--preamble-file") }
        o.on("--suffix-file PATH", "Read chain prompt suffix from UTF-8 file") { |v| opts["prompt_suffix"] = read_prompt_file!(v, "--suffix-file") }
        o.on("--stop-on-error", "Stop the chain when a step fails") { opts["stop_on_error"] = true }
        o.on("--continue-on-error", "Continue remaining steps even if a step fails") { opts["stop_on_error"] = false }
        o.on("--disabled", "Pause chain") { opts["enabled"] = false }
        o.on("--enabled", "Enable chain") { opts["enabled"] = true }
        o.on("--strict", "Refuse to save when chain lint reports errors") { strict = true }
        o.on("-n", "--dry-run", "Print the merged record without writing") { dry_run = true }
        o.on("-j", "--json", "Emit JSON output") { json_mode = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      chain_id = rest.first
      raise ValidationError, "Cannot update chain because CHAIN_ID is missing. Usage: klim chains update <CHAIN_ID>." if chain_id.to_s.empty?

      existing = chain_store.find(chain_id)
      raise ValidationError, "Chain '#{chain_id}' was not found." unless existing

      if opts.empty?
        raise ValidationError,
              "Cannot update chain '#{chain_id}' because no change was given. To fix, pass at least one field flag such as --description, --steps, or --disabled."
      end

      merged = existing.merge(opts)
      merged["id"] = existing["id"]

      enforce_strict_lint!(merged) if strict

      if dry_run
        chain_store.validate(merged)
        if json_mode
          @stdout.puts JSON.pretty_generate(merged)
        else
          @stdout.puts "ID:            #{merged["id"]}"
          @stdout.puts "Name:          #{merged["name"]}"
          @stdout.puts "Enabled:       #{merged["enabled"]}"
          steps_display = merged["steps"].is_a?(Array) ? merged["steps"].join(" -> ") : merged["steps"].to_s
          @stdout.puts "Steps:         #{steps_display}"
          @stdout.puts "Cron:          #{merged["cron_expr"].to_s.empty? ? "(none)" : merged["cron_expr"]}"
          @stdout.puts "Handoff Mode:  #{merged["handoff_mode"]}"
          @stdout.puts "Stop on Error: #{merged["stop_on_error"]}"
          @stdout.puts "Max Duration:  #{format_max_duration(merged["max_duration_sec"])}"
          @stdout.puts "Prompt Preamble: #{format_prompt_block(merged["prompt_preamble"])}"
          @stdout.puts "Prompt Suffix:   #{format_prompt_block(merged["prompt_suffix"])}"
          @stdout.puts "Description:   #{merged["description"]}" unless merged["description"].to_s.empty?
        end
        return 0
      end

      chain = chain_store.save(merged, creating: false)
      if json_mode
        @stdout.puts JSON.pretty_generate(chain)
      else
        @stdout.puts "Updated chain '#{chain["id"]}' (#{chain["steps"].join(" -> ")})."
      end
      0
    end

    def chains_delete(args)
      json_mode = parse_json_flag(args, "Usage: klim chains delete <CHAIN_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      chain_id = args.first
      raise ValidationError, "Cannot delete chain because CHAIN_ID is missing. Usage: klim chains delete <CHAIN_ID>." if chain_id.to_s.empty?

      deleted = chain_store.delete(chain_id)
      if deleted == :locked
        raise ValidationError, "Cannot delete chain '#{chain_id}' because a run is in progress. To fix, wait for the active run to finish and try again."
      end
      raise ValidationError, "Chain '#{chain_id}' was not found." unless deleted

      if json_mode
        @stdout.puts JSON.pretty_generate({ "deleted" => deleted, "chain_id" => chain_id })
      else
        @stdout.puts "Deleted chain '#{chain_id}'."
      end
      0
    end

    def chains_toggle(args, target_state)
      action = target_state ? "enable" : "disable"
      json_mode = parse_json_flag(args, "Usage: klim chains #{action} <CHAIN_ID> [--json]", keep_rest: true)
      raise ValidationError, "Unexpected arguments: #{args.drop(1).join(" ")}" if args.length > 1

      chain_id = args.first
      raise ValidationError, "Cannot update chain because CHAIN_ID is missing." if chain_id.to_s.empty?

      chain = chain_store.set_enabled!(chain_id, target_state)
      raise ValidationError, "Chain '#{chain_id}' was not found." unless chain

      if json_mode
        @stdout.puts JSON.pretty_generate(chain)
      else
        @stdout.puts "Chain '#{chain["id"]}' is now #{chain["enabled"] ? "enabled" : "paused"}."
      end
      0
    end

    def chains_run(args)
      opts = { dry_run: false, exclusive: false, fetch: false, require_clean: false, cleanup: nil, json: false }
      parser = build_option_parser("Usage: klim chains run <CHAIN_ID> [--dry-run] [--exclusive] [--fetch] [--require-clean] [--cleanup[=success|always]] [--json]") do |o|
        o.on("-n", "--dry-run", "Run without invoking AI agents or custom scripts (AUDIT_DRY_RUN=1)") { opts[:dry_run] = true }
        o.on("--exclusive", "Serialize chain runs with a global chain lock") { opts[:exclusive] = true }
        o.on("--fetch", "Fetch origin before resolving the worktree base (KLIM_FETCH_BEFORE_RUN=1)") { opts[:fetch] = true }
        o.on("--require-clean", "Refuse worktree runs on dirty trees, non-default branches, or detached HEAD (KLIM_REQUIRE_CLEAN_REPO=1)") { opts[:require_clean] = true }
        o.on("--cleanup [MODE]", "Clean up worktrees and klim/... branches (success|always, default success)") do |mode|
          opts[:cleanup] = mode.nil? ? "success" : mode
        end
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      chain_id = rest.first
      raise ValidationError, "Cannot run chain because CHAIN_ID is missing. Usage: klim chains run <CHAIN_ID>." if chain_id.to_s.empty?
      if opts[:cleanup] && !%w[success always].include?(opts[:cleanup])
        raise ValidationError, "Cannot run chain because --cleanup mode '#{LogSanitizer.sanitize_message(opts[:cleanup])}' is invalid. " \
                               "To fix, use 'success' or 'always'."
      end

      manifest = with_dry_run(opts[:dry_run]) do
        with_env("KLIM_FETCH_BEFORE_RUN", "1", enabled: opts[:fetch]) do
          with_env("KLIM_REQUIRE_CLEAN_REPO", "1", enabled: opts[:require_clean]) do
            chain_runner.run_chain(chain_id, exclusive: opts[:exclusive], cleanup: opts[:cleanup])
          end
        end
      end

      if opts[:json]
        @stdout.puts JSON.pretty_generate(manifest)
      else
        @stdout.puts format(
          "Chain %-20s run=%-22s status=%-14s duration=%ss%s",
          manifest["chain_id"],
          manifest["chain_run_id"] || "-",
          manifest["status"],
          manifest["duration_sec"],
          manifest["stop_reason"] ? " stop_reason=#{manifest["stop_reason"]}" : ""
        )
        Array(manifest["steps"]).each do |step|
          handoff_tag = if step["handoff_valid"]
                          "handoff=ok"
                        else
                          (step["handoff_error"] ? "handoff=invalid" : "handoff=none")
                        end
          @stdout.puts format(
            "  [%d] %-20s status=%-18s duration=%-6s %s report=%s",
            step["step_index"],
            step["job_id"],
            step["status"],
            "#{step["duration_sec"]}s",
            handoff_tag,
            step["report_file"] || "-"
          )
        end
        print_cleanup_hint(manifest) unless opts[:cleanup]
      end

      %w[error timeout].include?(manifest["status"]) ? 1 : 0
    end

    def format_max_duration(raw)
      sec = raw.to_i
      sec.positive? ? "#{sec}s" : "(unlimited)"
    end

    def format_prompt_block(raw)
      text = raw.to_s
      text.empty? ? "(none)" : "#{text.bytesize} bytes"
    end

    def read_prompt_file!(path, flag)
      raw = File.binread(path)
      if raw.bytesize > ChainStore::MAX_PROMPT_BLOCK_BYTES
        raise ValidationError, "Cannot read #{flag} because '#{LogSanitizer.sanitize_message(path)}' exceeds #{ChainStore::MAX_PROMPT_BLOCK_BYTES} bytes. To fix, shorten the file and retry."
      end
      unless raw.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        raise ValidationError, "Cannot read #{flag} because '#{LogSanitizer.sanitize_message(path)}' is not valid UTF-8. To fix, save the file as UTF-8 and retry."
      end

      TextNormalizer.to_utf8(raw)
    rescue SystemCallError => e
      raise ValidationError, "Cannot read #{flag} because '#{LogSanitizer.sanitize_message(path)}' could not be read (#{LogSanitizer.sanitize_message(e.message)}). To fix, check the path and permissions."
    end

    # Default (no --cleanup) hint: only show exact follow-up commands when the
    # run actually left a preserved worktree or a Klim-managed branch behind.
    def print_cleanup_hint(manifest)
      steps = Array(manifest["steps"])
      worktrees = steps.map { |step| step["worktree_dir"] }.compact.reject(&:empty?).uniq
      branches = steps.map { |step| step["worktree_branch"] }.compact.select { |branch| WorktreeManager.klim_branch?(branch) }.uniq
      return if worktrees.empty? && branches.empty?

      parts = []
      parts << "klim gc --dry-run" unless worktrees.empty?
      branches.each { |branch| parts << "git branch -D #{branch}" }
      @stdout.puts "Next cleanup: #{parts.join("; ")}"
    end

    def chains_runs(args)
      opts = { limit: 10, json: false }
      parser = build_option_parser("Usage: klim chains runs <CHAIN_ID> [--limit N] [--json]") do |o|
        o.on("-l", "--limit N", Integer, "Max runs to show (default: 10)") { |v| opts[:limit] = [v, 1].max }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)
      raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

      chain_id = rest.first
      raise ValidationError, "Cannot list chain runs because CHAIN_ID is missing. Usage: klim chains runs <CHAIN_ID>." if chain_id.to_s.empty?
      raise ValidationError, "Chain '#{chain_id}' was not found." unless chain_store.find(chain_id)

      runs = chain_store.list_runs(chain_id, limit: opts[:limit])
      if opts[:json]
        @stdout.puts JSON.pretty_generate(runs)
      elsif runs.empty?
        @stdout.puts "No runs recorded for chain '#{chain_id}'."
      else
        @stdout.puts format("%-24s %-12s %-8s %-20s %s", "CHAIN_RUN_ID", "STATUS", "DUR", "STOP_REASON", "STEPS")
        runs.each do |m|
          steps_summary = Array(m["steps"]).map { |s| "#{s["job_id"]}:#{s["status"]}" }.join(" -> ")
          @stdout.puts format(
            "%-24s %-12s %-8s %-20s %s",
            m["chain_run_id"],
            m["status"],
            m["duration_sec"].nil? ? "-" : "#{m["duration_sec"]}s",
            m["stop_reason"] || "-",
            steps_summary
          )
        end
      end
      runs.empty? ? 1 : 0
    end

    def chains_validate(args)
      opts = { check_refs: false, json: false, file: nil }
      parser = build_option_parser("Usage: klim chains validate <CHAIN_ID|--file PATH> [--check-refs] [--json]") do |o|
        o.on("--check-refs", "Resolve each step's base_ref inertly in its repo_dir") { opts[:check_refs] = true }
        o.on("--file PATH", "Lint a candidate chain JSON object before saving") { |v| opts[:file] = v }
        o.on("-j", "--json", "Emit JSON output") { opts[:json] = true }
      end
      rest = parser.parse(args)

      if opts[:file]
        raise ValidationError, "Cannot validate chain with both --file and CHAIN_ID." unless rest.empty?

        attrs = read_chain_file!(opts[:file])
        chain_id = attrs["id"].to_s.empty? ? nil : ResourceId.normalize(attrs["id"].to_s)
      else
        if rest.empty?
          raise ValidationError, "Cannot validate chain because CHAIN_ID or --file PATH is missing. " \
                                 "Usage: klim chains validate <CHAIN_ID|--file PATH> [--check-refs] [--json]."
        end
        raise ValidationError, "Unexpected arguments: #{rest.drop(1).join(" ")}" if rest.length > 1

        chain_id = rest.first
        chain = chain_store.find(chain_id)
        raise ValidationError, "Chain '#{LogSanitizer.sanitize_message(chain_id)}' was not found." unless chain

        attrs = chain
      end

      findings =
        begin
          chain_store.lint(attrs, check_refs: opts[:check_refs])
        rescue ValidationError => e
          [{
            "severity" => "error",
            "code" => "invalid_chain",
            "message" => LogSanitizer.sanitize_message(e.message),
            "hint" => "To fix, correct the chain definition and retry."
          }]
        end

      errors = findings.select { |f| f["severity"] == "error" }
      warnings = findings.select { |f| f["severity"] == "warning" }
      ok = errors.empty?

      if opts[:json]
        @stdout.puts JSON.pretty_generate({
                                            "chain_id" => chain_id,
                                            "errors" => errors,
                                            "warnings" => warnings,
                                            "ok" => ok
                                          })
      else
        label = chain_id ? "Chain '#{chain_id}'" : "Candidate chain"
        @stdout.puts "#{label}: #{ok ? "OK" : "INVALID"} (#{errors.size} error(s), #{warnings.size} warning(s))"
        findings.each { |finding| @stdout.puts format_lint_finding(finding) }
      end

      ok ? 0 : 1
    end

    def enforce_strict_lint!(candidate)
      findings = chain_store.lint(candidate)
      findings.each { |finding| @stderr.puts format_lint_finding(finding) }
      errors = findings.select { |f| f["severity"] == "error" }
      return if errors.empty?

      details = errors.map { |f| "#{f["message"]} #{f["hint"]}".strip }.join(" | ")
      raise ValidationError, "Cannot save chain because lint found #{errors.size} error(s): #{details}"
    end

    def format_lint_finding(finding)
      location = []
      location << "step #{finding["step_index"]}" if finding["step_index"]
      location << "(#{finding["job_id"]})" if finding["job_id"]
      prefix = [finding["severity"].upcase, "[#{finding["code"]}]", *location].join(" ")
      "#{prefix} #{finding["message"]}\n  Hint: #{finding["hint"]}"
    end

    def read_chain_file!(path)
      label = LogSanitizer.sanitize_message(path)
      unless !path.to_s.strip.empty? && !File.symlink?(path) && File.file?(path)
        raise ValidationError, "Cannot read chain file '#{label}' because it is missing or not a regular file. " \
                               "To fix, pass an existing chain JSON file to --file."
      end

      parsed = AtomicFile.read_utf8_json(path, max_bytes: ChainStore::MAX_JSON_BYTES)
      unless parsed
        raise ValidationError, "Cannot read chain file '#{label}' because it is not a valid UTF-8 JSON object " \
                               "within #{ChainStore::MAX_JSON_BYTES} bytes. To fix, supply a single chain JSON object."
      end

      parsed
    rescue SystemCallError => e
      raise ValidationError, "Cannot read chain file '#{label}' (#{LogSanitizer.sanitize_message(e.message)}). " \
                             "To fix, check the path and permissions."
    end
  end
end
