# frozen_string_literal: true

require_relative "test_helper"

class DocsContractTest < AuditManagerTestCase
  def test_documented_cli_flags_match_implementation
    documented_names = {
      "run" => "klim run [JOB_ID]",
      "reports" => "klim reports [JOB_ID]"
    }
    checked = []
    cli_source = File.read(File.expand_path("../lib/audit_manager/cli_commands.rb", __dir__))
    cli_source.scan(/^    def cmd_([a-z_]+)\b/).flatten.each do |command|
      flags = cli_command_flags(command)
      next if flags.empty? # dispatch-only commands declare flags in their subcommand handlers

      ["docs/api-and-data-contracts.md", "docs/api-and-data-contracts.tr.md",
       "skills/klim/references/cli-reference.md"].each do |doc|
        row = documented_command_row(doc, documented_names.fetch(command, "klim #{command}"))
        flags.each do |flag|
          assert_includes row, flag, "#{doc} must document #{flag} for klim #{command}"
        end
      end
      checked << command
    end
    assert_operator checked.size, :>=, 9, "expected flags for at least 9 CLI commands, found #{checked.join(", ")}"
  end

  def test_gemspec_packages_all_runtime_entry_points
    spec = Gem::Specification.load(File.expand_path("../klim.gemspec", __dir__))
    assert spec, "klim.gemspec must load"

    %w[
      config.ru
      exe/klim
      bin/klim
      bin/runner.rb
      bin/ui.rb
      bin/default_agent_runner.sh
      bin/default_agent_runner.ps1
      bin/setup_cron.sh
    ].each do |path|
      assert_includes spec.files, path, "klim.gemspec must package #{path}"
    end
  end

  def test_documented_workspace_modes_match_allowed_modes
    allowed = AuditManager::JobStore::ALLOWED_WORKSPACE_MODES
    refute_empty allowed, "JobStore::ALLOWED_WORKSPACE_MODES must not be empty"

    non_mode_identifiers = %w[worktree_branch worktree_dir worktree_path]
    %w[skills/klim/SKILL.md skills/klim/references/cli-reference.md].each do |relative|
      doc = File.read(File.expand_path("../#{relative}", __dir__))
      documented = (doc.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq - non_mode_identifiers).sort
      assert_equal allowed.sort, documented,
                   "#{relative} workspace modes drifted from JobStore::ALLOWED_WORKSPACE_MODES: " \
                   "missing=#{(allowed - documented).join(", ")}, extra=#{(documented - allowed).join(", ")}"
    end

    canonical_row = documented_command_row("skills/klim/references/cli-reference.md", "klim jobs create")
    assert_includes canonical_row, "--workspace",
                    "skills/klim/references/cli-reference.md klim jobs create row must document --workspace"
    row_modes = canonical_row.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq.sort
    assert_equal allowed.sort, row_modes,
                 "skills/klim/references/cli-reference.md klim jobs create --workspace modes drifted from " \
                 "JobStore::ALLOWED_WORKSPACE_MODES: " \
                 "missing=#{(allowed - row_modes).join(", ")}, extra=#{(row_modes - allowed).join(", ")}"

    cli_source = File.read(File.expand_path("../lib/audit_manager/cli_commands.rb", __dir__))
    workspace_help = cli_workspace_help_definition(cli_source)
    assert workspace_help, "jobs create --workspace OptionParser definition is missing"
    help_modes = workspace_help.scan(/\b(?:read_only|worktree_[a-z_]+)\b/).uniq.sort
    assert_equal allowed.sort, help_modes,
                 "jobs create --workspace help drifted from JobStore::ALLOWED_WORKSPACE_MODES: " \
                 "missing=#{(allowed - help_modes).join(", ")}, extra=#{(help_modes - allowed).join(", ")}"
  end

  def test_documented_update_subcommands_match_cli_surface
    ["docs/api-and-data-contracts.md", "docs/api-and-data-contracts.tr.md"].each do |doc|
      jobs_row = documented_command_row(doc, "klim jobs <action>")
      assert_includes jobs_row, "`update`", "#{doc} jobs row must list update"
      assert_includes jobs_row, "--confirm-workspace-mode", "#{doc} jobs row must document --confirm-workspace-mode"
      assert_includes documented_command_row(doc, "klim chains <action>"), "`update`", "#{doc} chains row must list update"
      assert_includes documented_command_row(doc, "klim prompts <action>"), "`update`", "#{doc} prompts row must list update"
    end

    {
      "klim jobs update <id>" => %w[--confirm-workspace-mode --dry-run --json],
      "klim chains update <id>" => %w[--stop-on-error --continue-on-error --dry-run --json],
      "klim prompts update <id>" => %w[--title --content --dry-run --json]
    }.each do |command, flags|
      row = documented_command_row("skills/klim/references/cli-reference.md", command)
      flags.each do |flag|
        assert_includes row, flag, "skills cli-reference #{command} row must document #{flag}"
      end
    end
  end

  def test_documented_http_endpoints_match_implemented_routes
    route_files = Dir[File.expand_path("../lib/audit_manager/web/routes/*.rb", __dir__)]
    routes_source = route_files.map { |file| File.read(file) }.join("\n")
    implemented = routes_source.scan(/app\.(get|post|put|delete|patch)\s+"([^"]+)"/).uniq
    refute_empty implemented

    ["docs/api-and-data-contracts.md", "docs/api-and-data-contracts.tr.md"].each do |doc|
      lines = File.readlines(File.expand_path("../#{doc}", __dir__))
      implemented.each do |method, path|
        documented = lines.any? do |line|
          line.match?(/^\|\s*#{method.upcase}\s*\|/) && line.include?(path)
        end
        assert documented, "#{doc} must document #{method.upcase} #{path}"
      end
    end
  end

  def test_skill_frontmatter_versions_match_gem_version
    %w[skills/klim/SKILL.md skills/klim-scheduling/SKILL.md].each do |relative|
      content = File.read(File.expand_path("../#{relative}", __dir__))
      frontmatter = content[/\A---\s*\n(.*?)\n---/m, 1]
      assert frontmatter, "#{relative} has no YAML frontmatter"

      match = frontmatter.match(/^\s*version:\s*"([^"]+)"/)
      assert match, "#{relative} frontmatter has no version"
      assert_equal AuditManager::VERSION, match[1], "#{relative} frontmatter version must match gem version"
    end
  end

  def test_security_policy_current_release_line_matches_gem_version
    content = File.read(File.expand_path("../SECURITY.md", __dir__))
    row = content.lines.find { |line| line.start_with?("|") && line.include?("Current release line") }
    assert row, "SECURITY.md must mark a current release line"

    match = row.match(/`(\d+\.\d+)\.x`/)
    assert match, "SECURITY.md current release line must name a `major.minor.x` line"
    expected = AuditManager::VERSION.split(".").first(2).join(".")
    assert_equal expected, match[1], "SECURITY.md current release line must match gem version"
  end

  def test_no_prompt_library_or_example_job_chain_json_assets
    spec = Gem::Specification.load(File.expand_path("../klim.gemspec", __dir__))
    assert spec, "klim.gemspec must load"

    forbidden = spec.files.select do |path|
      path.start_with?("data/") ||
        path.match?(%r{\Aexamples/.*\.json\z}) ||
        path.match?(/(?:job|chain|prompt)s?[-_].*\.json\z/i)
    end
    assert_empty forbidden,
                 "klim.gemspec must not package data/** or example job/chain/prompt JSON assets: #{forbidden.join(", ")}"

    root = File.expand_path("..", __dir__)
    out, _err, status = Open3.capture3("git", "ls-files", "data", chdir: root)
    skip "not a git repo" unless status.success?

    tracked = out.lines.map(&:strip).reject(&:empty?)
    assert_empty tracked, "tracked files under data/ must stay empty: #{tracked.join(", ")}"
  rescue Errno::ENOENT
    nil
  end

  def test_config_reference_env_vars_match_between_english_and_turkish
    english = documented_env_var_names("docs/config-reference.md")
    turkish = documented_env_var_names("docs/config-reference.tr.md")
    refute_empty english, "no env vars found in English config reference"

    separator = ", "
    assert_equal english, turkish,
                 "EN/TR config reference env vars drifted: " \
                 "only EN=#{(english - turkish).join(separator)}, " \
                 "only TR=#{(turkish - english).join(separator)}"
  end

  private

  # Long flags declared by cmd_<name> in the CLI implementation.
  def cli_command_flags(name)
    source = File.read(File.expand_path("../lib/audit_manager/cli_commands.rb", __dir__))
    body = source[/^    def cmd_#{name}\b.*?(?=^    def |\z)/m]
    raise "cmd_#{name} not found" unless body

    body.scan(/--[a-z][a-z-]*/).uniq
  end

  # OptionParser definition for jobs create --workspace, including wrapped lines.
  def cli_workspace_help_definition(source)
    lines = source.lines
    start = lines.index { |line| line.match?(/o\.on\(.*["']--workspace MODE["']/) }
    return nil unless start

    definition = +""
    depth = 0
    quote = nil
    escaped = false
    lines[start..].each do |line|
      definition << line
      line.each_char do |char|
        if quote
          if escaped
            escaped = false
          elsif char == "\\"
            escaped = true
          elsif char == quote
            quote = nil
          end
        elsif ['"', "'"].include?(char)
          quote = char
        elsif ["(", "{"].include?(char)
          depth += 1
        elsif [")", "}"].include?(char)
          depth -= 1
        end
      end
      break if depth <= 0
    end
    definition
  end

  def documented_command_row(doc, command)
    text = File.read(File.expand_path("../#{doc}", __dir__))
    row = text.lines.find { |line| line.start_with?("| `#{command}`") }
    raise "no table row for #{command} in #{doc}" unless row

    row
  end

  # Env-var names in the first cell of the first two tables (app env vars and
  # script env vars) of a config reference. Aliases in one cell are included;
  # column counts differ between EN and TR, so they are intentionally ignored.
  def documented_env_var_names(doc)
    text = File.read(File.expand_path("../#{doc}", __dir__))
    tables = []
    current = []
    text.each_line do |line|
      if line.start_with?("|")
        current << line
      elsif !current.empty?
        tables << current
        current = []
      end
    end
    tables << current unless current.empty?

    tables.first(2).flat_map do |rows|
      rows.flat_map { |row| row.split("|")[1].to_s.scan(/`((?:AUDIT|KLIM)_[A-Z0-9_]+)`/).flatten }
    end.uniq.sort
  end
end
