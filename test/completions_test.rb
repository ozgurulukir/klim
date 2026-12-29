# frozen_string_literal: true

require_relative "test_helper"

class CompletionsTest < AuditManagerTestCase
  def test_shell_completions_and_dynamic_candidates
    %w[bash zsh fish pwsh powershell].each do |shell|
      code, out, err = run_cli(["completion", shell])
      assert_equal 0, code, "completion #{shell} failed: #{err}"
      refute_empty out
      assert_includes out, "klim"
    end

    # Verify generated bash completion syntax with bash -n
    _code, bash_out, _err = run_cli(["completion", "bash"])
    _o, bash_err, status = Open3.capture3("bash", "-n", stdin_data: bash_out)
    assert_predicate status, :success?, "Generated bash completion has syntax error: #{bash_err}"

    # Verify unsupported shell returns exit code 2
    code, _out, err = run_cli(["completion", "tcsh"])
    assert_equal 2, code
    assert_includes err, "unsupported"

    # Verify dynamic __complete helper
    AuditManager::PromptStore.new(@config).save({
                                                  "id" => "repo-audit",
                                                  "title" => "Repo Audit",
                                                  "content" => "Perform a read-only repository audit."
                                                })
    create_sample_job("sample-local-audit")

    code, out, _err = run_cli(["__complete", "agents"])
    assert_equal 0, code
    assert_equal %w[agy claude codex opencode gemini custom], out.lines.map(&:strip)

    code, out, _err = run_cli(["__complete", "prompts"])
    assert_equal 0, code
    assert_includes out.lines.map(&:strip), "repo-audit"

    code, out, _err = run_cli(["__complete", "jobs"])
    assert_equal 0, code
    assert_includes out.lines.map(&:strip), "sample-local-audit"
  end

  def test_completion_lang_positions_and_value_option_candidates
    bash = AuditManager::Completions.generate("bash")

    # --lang is global and may appear anywhere before `--`.
    assert_equal %w[en tr], bash_completion_candidates(bash, ["klim", "--lang", ""])
    assert_equal %w[en tr], bash_completion_candidates(bash, ["klim", "jobs", "--lang", ""])
    assert_includes bash_completion_candidates(bash, ["klim", "--lang", "tr", ""]), "jobs"
    assert_includes bash_completion_candidates(bash, ["klim", "--lang=tr", ""]), "jobs"
    assert_equal %w[list show create update delete enable disable],
                 bash_completion_candidates(bash, ["klim", "jobs", "--lang", "tr", ""])
    assert_includes bash_completion_candidates(bash, ["klim", "jobs", "--lang", "tr", "create", ""]), "--name"
    assert_includes bash_completion_candidates(bash, ["klim", "jobs", "update", "--"]), "--confirm-workspace-mode"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "update", "--"]), "--stop-on-error"
    assert_includes bash_completion_candidates(bash, ["klim", "prompts", "update", "--"]), "--dry-run"

    # Value-taking options own the next token even when they have no candidates.
    %w[--id --name --cron --timeout --title --steps --limit --host --port].each do |flag|
      assert_empty bash_completion_candidates(bash, ["klim", "jobs", "create", flag, ""]),
                   "bash must not offer flags in the value position of #{flag}"
    end
    assert_empty bash_completion_candidates(bash, ["klim", "jobs", "create", "--lang", "tr", "--name", ""])
    assert_equal %w[agy claude], bash_completion_candidates(bash, ["klim", "jobs", "create", "--agent", ""])

    # `--` ends option parsing, including global --lang.
    assert_equal %w[j1 j2], bash_completion_candidates(bash, ["klim", "run", "--", ""])
    assert_empty bash_completion_candidates(bash, ["klim", "run", "--", "-"])
    refute_includes bash_completion_candidates(bash, ["klim", "--", ""]), "--lang"

    refute_includes AuditManager::Completions.generate("zsh"), "lang_offset"
    assert_includes AuditManager::Completions.generate("fish"), "__fish_klim_use_subcommand"
  end

  def test_pwsh_completion_lang_and_value_option_candidates
    skip "pwsh is not available" unless pwsh_completion_available?

    pwsh = AuditManager::Completions.generate("pwsh")
    lines = ["klim --lang ", "klim jobs --lang ", "klim --lang tr ", "klim --lang=tr ",
             "klim jobs --lang tr ", "klim jobs --lang tr create ",
             "klim jobs create --name ", "klim jobs create --lang tr --name ",
             "klim jobs create --agent ", "klim run -- ", "klim -- ",
             *%w[--id --name --cron --timeout --title --steps --limit --host --port].map do |flag|
               "klim jobs create #{flag} "
             end]
    results = pwsh_completion_candidates(pwsh, lines)

    assert_equal %w[en tr], results["klim --lang "]
    assert_equal %w[en tr], results["klim jobs --lang "]
    assert_includes results["klim --lang tr "], "jobs"
    assert_includes results["klim --lang=tr "], "jobs"
    assert_equal %w[list show create update delete enable disable], results["klim jobs --lang tr "]
    assert_includes results["klim jobs --lang tr create "], "--name"
    assert_equal %w[agy claude], results["klim jobs create --agent "]
    assert_equal %w[j1 j2], results["klim run -- "]
    assert_empty results["klim -- "]
    %w[--id --name --cron --timeout --title --steps --limit --host --port].each do |flag|
      assert_empty results["klim jobs create #{flag} "],
                   "pwsh must not offer flags in the value position of #{flag}"
    end
    assert_empty results["klim jobs create --lang tr --name "]
  end

  def test_zsh_completion_lang_and_double_dash_behavior
    skip "zsh is not available" unless zsh_completion_available?

    zsh = AuditManager::Completions.generate("zsh")
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang", ""]), "DESCRIBE:locale:en tr"
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "--lang", ""]), "DESCRIBE:locale:en tr"
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang", "tr", ""]).join("\n"),
                    "--lang:Set locale (en, tr)"
    assert_includes zsh_completion_behavior(zsh, ["klim", "--lang=tr", ""]).join("\n"),
                    "--lang:Set locale (en, tr)"
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "--lang", "tr", ""]),
                    "DESCRIBE:jobs subcommand:list show create update delete enable disable"
    assert_empty zsh_completion_behavior(zsh, ["klim", "--", ""])
  end

  def test_fish_completion_lang_and_double_dash_behavior
    skip "fish is not available" unless fish_completion_available?

    fish = AuditManager::Completions.generate("fish")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim --lang ")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim jobs --lang ")
    assert_equal %w[en tr], fish_completion_candidates(fish, "klim jobs create --lang ")
    assert_includes fish_completion_candidates(fish, "klim --lang tr "), "jobs"
    assert_includes fish_completion_candidates(fish, "klim --lang=tr "), "jobs"
    jobs_subcommands = fish_completion_candidates(fish, "klim jobs --lang tr ")
    %w[create delete disable enable list show update].each do |subcommand|
      assert_includes jobs_subcommands, subcommand
    end
    refute_includes fish_completion_candidates(fish, "klim -- "), "--lang"
    assert_empty fish_completion_candidates(fish, "klim jobs create --lang tr --name ")
  end

  def test_completion_scripts_match_cli_surface
    bash = AuditManager::Completions.generate("bash")
    assert_includes bash, "COMPREPLY"
    assert_includes bash, 'compgen -W "list show create update delete enable disable run runs validate"'
    refute_includes bash, "CURRENT"
    refute_includes bash, "_describe"

    zsh = AuditManager::Completions.generate("zsh")
    refute_includes zsh, "COMP_CWORD"
    refute_includes zsh, "COMPREPLY"
    refute_includes zsh, "compgen"
    assert_includes zsh, "schedule:Manage user-level scheduler"
    assert_includes zsh, "--workspace"

    fish = AuditManager::Completions.generate("fish")
    %w[workspace bin model timeout report-dir].each { |flag| assert_includes fish, "-l #{flag}" }
    assert_includes fish, "__fish_seen_subcommand_from chains"

    # Every long option declared by the CLI must appear in every completion
    # script; otherwise tab completion drifts from the accepted surface.
    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    declared_flags = %w[
      all dry-run json no-update-check check context-report id name repo agent bin model args source
      workspace base-ref script inline-file prompt prompt-id cron timeout report-dir disabled title description
      content file job status limit path host port steps handoff continue-on-error lang
      confirm-workspace-mode enabled stop-on-error fetch require-clean
      preamble-file suffix-file max-duration cleanup check-refs strict exclusive prune
    ]
    declared_flags.each do |flag|
      scripts.each do |shell, script|
        pattern = if shell == "fish"
                    /(?<![-\w])-l #{Regexp.escape(flag)}(?![-\w])/
                  else
                    /(?<![-\w])--#{Regexp.escape(flag)}(?![-\w])/
                  end
        assert_match pattern, script, "#{shell} completion is missing #{shell == "fish" ? "-l #{flag}" : "--#{flag}"}"
      end
    end

    # The `chain` alias, `locks`, and the version short flag are part of the surface too.
    scripts.each do |shell, script|
      assert_includes script, "chain", "#{shell} completion is missing the chain alias"
      assert_includes script, "locks", "#{shell} completion is missing the locks command"
      assert_includes script, "validate", "#{shell} completion is missing the chains validate subcommand"
    end
    assert_includes scripts["bash"], "-c"
    assert_includes scripts["zsh"], "-c"
    assert_includes scripts["fish"], "-s c"
    assert_includes scripts["pwsh"], "-c"

    # Completion scanners and the CLI share one value-taking option list.
    assert_equal AuditManager::Completions::VALUE_TAKING_OPTIONS,
                 AuditManager::CLI::VALUE_TAKING_OPTIONS
    %w[bash zsh pwsh].each do |shell|
      AuditManager::Completions::COMPLETION_VALUE_OPTIONS.each do |option|
        assert_includes scripts[shell], option, "#{shell} completion scanner is missing #{option}"
      end
    end
  end

  def test_base_ref_and_interrupted_completion_parity
    assert_includes AuditManager::Completions::VALUE_TAKING_OPTIONS, "--base-ref"
    assert_includes AuditManager::CLI::VALUE_TAKING_OPTIONS, "--base-ref"

    code, out, err = run_cli(["__complete", "statuses"])
    assert_equal 0, code, err
    assert_equal AuditManager::VALID_STATUSES, out.lines.map(&:strip)

    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    %w[bash zsh fish pwsh].each do |shell|
      assert_includes scripts[shell], "base-ref", "#{shell} completion is missing --base-ref"
    end
    assert_includes scripts["zsh"], "status:(ok error timeout skipped_locked interrupted)"
    assert_includes scripts["fish"], '-a "ok error timeout skipped_locked interrupted"'

    bash = scripts["bash"]
    assert_includes bash_completion_candidates(bash, ["klim", "jobs", "create", "--"]), "--base-ref"
    assert_includes bash_completion_candidates(bash, ["klim", "jobs", "update", "--"]), "--base-ref"
    assert_empty bash_completion_candidates(bash, ["klim", "jobs", "create", "--base-ref", ""])
    assert_empty bash_completion_candidates(bash, ["klim", "jobs", "update", "--base-ref", ""])
  end

  def test_base_ref_and_interrupted_zsh_completion
    skip "zsh is not available" unless zsh_completion_available?

    zsh = AuditManager::Completions.generate("zsh")
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "create", "--"]).join("\n"), "--base-ref"
    assert_includes zsh_completion_behavior(zsh, ["klim", "jobs", "update", "--"]).join("\n"), "--base-ref"
    assert_includes zsh_completion_behavior(zsh, ["klim", "history", "--status", ""]).join("\n"), "interrupted"
  end

  def test_base_ref_and_interrupted_fish_completion
    skip "fish is not available" unless fish_completion_available?

    fish = AuditManager::Completions.generate("fish")
    assert_includes fish_completion_candidates(fish, "klim jobs create --"), "--base-ref"
    assert_includes fish_completion_candidates(fish, "klim jobs update --"), "--base-ref"
    assert_includes fish_completion_candidates(fish, "klim history --status "), "interrupted"
  end

  def test_base_ref_pwsh_completion
    skip "pwsh is not available" unless pwsh_completion_available?

    results = pwsh_completion_candidates(
      AuditManager::Completions.generate("pwsh"),
      ["klim jobs create ", "klim jobs update ", "klim jobs create --base-ref "]
    )
    assert_includes results["klim jobs create "], "--base-ref"
    assert_includes results["klim jobs update "], "--base-ref"
    assert_empty results["klim jobs create --base-ref "]
  end

  def test_fetch_and_require_clean_completion_parity
    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    %w[bash zsh fish pwsh].each do |shell|
      %w[fetch require-clean].each do |flag|
        token = shell == "fish" ? "-l #{flag}" : "--#{flag}"
        assert_includes scripts[shell], token, "#{shell} completion is missing #{token}"
      end
    end

    bash = scripts["bash"]
    %w[--fetch --require-clean].each do |flag|
      assert_includes bash_completion_candidates(bash, ["klim", "run", "--"]), flag
      assert_includes bash_completion_candidates(bash, ["klim", "chains", "run", "--"]), flag
    end
  end

  def test_chain_preamble_suffix_max_duration_and_cleanup_completion_parity
    %w[--preamble-file --suffix-file --max-duration].each do |flag|
      assert_includes AuditManager::Completions::VALUE_TAKING_OPTIONS, flag
      assert_includes AuditManager::CLI::VALUE_TAKING_OPTIONS, flag
    end

    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    %w[bash zsh fish pwsh].each do |shell|
      %w[preamble-file suffix-file max-duration cleanup].each do |flag|
        token = shell == "fish" ? "-l #{flag}" : "--#{flag}"
        assert_includes scripts[shell], token, "#{shell} completion is missing #{token}"
      end
    end

    bash = scripts["bash"]
    %w[--preamble-file --suffix-file --max-duration].each do |flag|
      assert_includes bash_completion_candidates(bash, ["klim", "chains", "create", "--"]), flag
      assert_includes bash_completion_candidates(bash, ["klim", "chains", "update", "--"]), flag
    end
    %w[--preamble-file --suffix-file].each do |flag|
      assert_includes bash_completion_candidates(bash, ["klim", "chains", "create", flag, ""]), "README.md"
    end
    assert_empty bash_completion_candidates(bash, ["klim", "chains", "create", "--max-duration", ""])
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "run", "--"]), "--cleanup"
  end

  def test_locks_and_chain_validation_completion_parity
    scripts = %w[bash zsh fish pwsh].to_h { |shell| [shell, AuditManager::Completions.generate(shell)] }
    %w[bash zsh fish pwsh].each do |shell|
      %w[check-refs strict exclusive prune].each do |flag|
        token = shell == "fish" ? "-l #{flag}" : "--#{flag}"
        assert_includes scripts[shell], token, "#{shell} completion is missing #{token}"
      end
    end

    bash = scripts["bash"]
    assert_includes bash_completion_candidates(bash, ["klim", ""]), "locks"
    assert_includes bash_completion_candidates(bash, ["klim", "locks", "--"]), "--prune"
    assert_includes bash_completion_candidates(bash, ["klim", "locks", "--"]), "--json"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", ""]), "validate"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "create", "--"]), "--strict"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "update", "--"]), "--strict"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "run", "--"]), "--exclusive"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "validate", "--"]), "--check-refs"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "validate", "--"]), "--file"
    assert_includes bash_completion_candidates(bash, ["klim", "chains", "validate", "--file", ""]), "README.md"
  end

  def test_cli_history_ui_completion_and_cron_reject_leftover_and_unknown_arguments
    {
      ["history", "extra"] => "Unexpected arguments: extra",
      ["history", "--bogus"] => "invalid option: --bogus",
      ["completion", "bash", "extra"] => "Unexpected arguments: extra",
      ["completion", "bash", "--bogus"] => "invalid option: --bogus",
      ["cron", "preview", "--bogus"] => "invalid option: --bogus",
      ["cron", "status", "--json"] => "invalid option: --json",
      ["cron", "install", "extra"] => "Unexpected arguments: extra",
      ["cron", "remove", "--json"] => "invalid option: --json"
    }.each do |argv, expected|
      code, out, err = run_cli(argv)
      assert_equal 2, code, "#{argv.inspect}: #{err}"
      assert_empty out
      assert_includes err, expected
    end

    # Reject before exec so a regression cannot replace the test process.
    [["ui", "--port", "4599", "extra"], ["ui", "--bogus"], ["ui", "--version"]].each do |argv|
      out = StringIO.new
      err = StringIO.new
      cli = AuditManager::CLI.new(argv, config: @config, stdout: out, stderr: err)
      code = cli.stub(:exec, ->(*) { flunk "ui exec'd despite invalid arguments: #{argv.inspect}" }) { cli.run }
      assert_equal 2, code, "#{argv.inspect}: #{err.string}"
      assert_empty out.string
      assert_includes err.string, "Error:"
    end
  end

  private

  def bash_completion_candidates(script, words)
    quoted = words.map { |word| "'#{word}'" }.join(" ")
    harness = <<~BASH
      klim() {
        case "$2" in
          jobs) printf 'j1\\nj2\\n' ;;
          agents) printf 'agy\\nclaude\\n' ;;
          prompts) printf 'p1\\n' ;;
          sources) printf 'prompt\\ninline\\nfile\\n' ;;
          statuses) printf 'ok\\nerror\\n' ;;
        esac
      }
      eval "COMP_WORDS=(#{quoted})"
      COMP_CWORD=#{words.length - 1}
      _klim_completions
      printf '%s\\n' "${COMPREPLY[@]}"
    BASH
    out, err, status = Open3.capture3("bash", "-s", stdin_data: "#{script.gsub("\r\n", "\n")}\n#{harness}")
    assert_predicate status, :success?, "bash completion harness failed: #{err}"
    out.lines.map(&:strip).reject(&:empty?)
  end

  def pwsh_completion_available?
    return @pwsh_available unless @pwsh_available.nil?

    @pwsh_available = system("pwsh", "--version", out: File::NULL, err: File::NULL)
  end

  def pwsh_completion_candidates(script, lines)
    script_path = File.join(@tmp_dir, "klim-completion.pwsh")
    harness_path = File.join(@tmp_dir, "pwsh-completion-harness.ps1")
    File.write(script_path, script)
    File.write(harness_path, <<~PWSH)
      param($scriptPath)
      function Register-ArgumentCompleter {
          param([switch]$Native, $CommandName, $ScriptBlock)
          $global:__klimCompleter = $ScriptBlock
      }
      function klim {
          param($cmd, $topic)
          switch ($topic) {
              'jobs' { 'j1'; 'j2' }
              'agents' { 'agy'; 'claude' }
              'prompts' { 'p1' }
              'sources' { 'prompt'; 'inline'; 'file' }
              'statuses' { 'ok'; 'error' }
          }
      }
      Invoke-Expression (Get-Content -Raw $scriptPath)
      foreach ($line in $args) {
          $ast = [System.Management.Automation.Language.Parser]::ParseInput($line, [ref]$null, [ref]$null)
          $cmdAst = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
          $results = & $global:__klimCompleter '' $cmdAst $line.Length
          Write-Output '__KLIM_CASE__'
          $results | ForEach-Object { $_.CompletionText }
      }
    PWSH
    out, err, status = Open3.capture3("pwsh", "-NoProfile", "-File", harness_path, script_path, *lines)
    assert_predicate status, :success?, "pwsh completion harness failed: #{err}"
    chunks = out.split("__KLIM_CASE__").drop(1).map { |chunk| chunk.lines.map(&:strip).reject(&:empty?) }
    assert_equal lines.length, chunks.length, "Unexpected pwsh harness output: #{out}"
    lines.zip(chunks).to_h
  end

  def zsh_completion_available?
    return @zsh_available unless @zsh_available.nil?

    @zsh_available = system("zsh", "--version", out: File::NULL, err: File::NULL)
  end

  def zsh_completion_behavior(script, words)
    script_path = File.join(@tmp_dir, "klim-completion.zsh")
    File.write(script_path, script.gsub("\r\n", "\n"))
    harness = <<~ZSH
      compdef() { : }
      _describe() { printf 'DESCRIBE:%s:%s\\n' "$1" "${(P)2}"; }
      _arguments() { printf 'ARGUMENTS:%s\\n' "$*"; }
      klim() { :; }
      source '#{script_path}'
      words=(#{words.map { |word| "'#{word}'" }.join(" ")})
      CURRENT=${#words}
      _klim
    ZSH
    out, err, status = Open3.capture3("zsh", "-c", harness.gsub("\r\n", "\n"))
    assert_predicate status, :success?, "zsh completion harness failed: #{err}"
    out.lines.map(&:strip).reject(&:empty?)
  end

  def fish_completion_available?
    return @fish_available unless @fish_available.nil?

    @fish_available = system("fish", "--version", out: File::NULL, err: File::NULL)
  end

  def fish_completion_candidates(script, command_line)
    script_path = File.join(@tmp_dir, "klim-completion.fish")
    File.write(script_path, script.gsub("\r\n", "\n"))
    harness = <<~FISH
      function klim
          switch "$2"
              case jobs
                  printf 'j1\\nj2\\n'
              case agents
                  printf 'agy\\nclaude\\n'
              case prompts
                  printf 'p1\\n'
              case sources
                  printf 'prompt\\ninline\\nfile\\n'
              case statuses
                  printf 'ok\\nerror\\n'
          end
      end
      source '#{script_path}'
      complete -C '#{command_line}'
    FISH
    out, err, status = Open3.capture3("fish", "-c", harness.gsub("\r\n", "\n"))
    assert_predicate status, :success?, "fish completion harness failed: #{err}"
    out.lines.map { |line| line.split("\t").first.strip }.reject(&:empty?)
  end
end
