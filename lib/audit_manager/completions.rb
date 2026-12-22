# frozen_string_literal: true

module AuditManager
  # Generates shell completion scripts for bash, zsh, fish, and PowerShell (pwsh).
  module Completions
    SUPPORTED_SHELLS = %w[bash zsh fish pwsh].freeze

    module_function

    def generate(shell)
      normalized = shell.to_s.strip.downcase
      normalized = "pwsh" if normalized == "powershell"

      case normalized
      when "bash" then bash_script
      when "zsh"  then zsh_script
      when "fish" then fish_script
      when "pwsh" then pwsh_script
      else
        raise ValidationError,
              "Cannot generate completion for '#{shell}' because it is unsupported. " \
              "To fix, choose one of: #{SUPPORTED_SHELLS.join(", ")}."
      end
    end

    def bash_script
      <<~BASH
        # bash completion for klim
        # Source with: eval "$(klim completion bash)"
        _klim_completions() {
          local cur prev cmd subcmd lang_offset word_idx
          cur="${COMP_WORDS[COMP_CWORD]}"
          prev="${COMP_WORDS[COMP_CWORD-1]}"

          # A leading --lang / --lang=<value> is a global option; skip it when
          # resolving the command and subcommand words.
          lang_offset=0
          if [[ "${COMP_WORDS[1]:-}" == "--lang" ]]; then
            lang_offset=2
          elif [[ "${COMP_WORDS[1]:-}" == --lang=* ]]; then
            lang_offset=1
          fi
          word_idx=$((COMP_CWORD - lang_offset))
          cmd="${COMP_WORDS[$((1 + lang_offset))]:-}"
          subcmd="${COMP_WORDS[$((2 + lang_offset))]:-}"

          local top_cmds="run status doctor jobs chain chains prompts agents history reports cron schedule gc ui completion version help"

          if [[ ${word_idx} -eq 1 ]]; then
            COMPREPLY=( $(compgen -W "${top_cmds} --lang" -- "${cur}") )
            return 0
          fi

          case "${prev}" in
            --lang)
              COMPREPLY=( $(compgen -W "en tr" -- "${cur}") )
              return 0
              ;;
            --agent)
              COMPREPLY=( $(compgen -W "$(klim __complete agents 2>/dev/null)" -- "${cur}") )
              return 0
              ;;
            --source)
              COMPREPLY=( $(compgen -W "$(klim __complete sources 2>/dev/null)" -- "${cur}") )
              return 0
              ;;
            --prompt-id)
              COMPREPLY=( $(compgen -W "$(klim __complete prompts 2>/dev/null)" -- "${cur}") )
              return 0
              ;;
            --job)
              COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              return 0
              ;;
            --status)
              COMPREPLY=( $(compgen -W "$(klim __complete statuses 2>/dev/null)" -- "${cur}") )
              return 0
              ;;
            --repo|--report-dir)
              COMPREPLY=( $(compgen -d -- "${cur}") )
              return 0
              ;;
            --script|--inline-file|--file)
              COMPREPLY=( $(compgen -f -- "${cur}") )
              return 0
              ;;
          esac

          case "${cmd}" in
            run)
              if [[ "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--all --dry-run --json -a -n -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            status|agents)
              COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              ;;
            doctor)
              COMPREPLY=( $(compgen -W "--json -j --no-update-check" -- "${cur}") )
              ;;
            version)
              COMPREPLY=( $(compgen -W "--check -c --json -j" -- "${cur}") )
              ;;
            jobs)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create delete enable disable" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --name --repo --agent --bin --model --args --source --workspace --script --inline-file --prompt --context-report --prompt-id --cron --timeout --report-dir --disabled --json" -- "${cur}") )
              elif [[ "${subcmd}" == "list" ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              elif [[ "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            chains|chain)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create delete enable disable run runs" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --name --description --steps --cron --handoff --continue-on-error --disabled --json" -- "${cur}") )
              elif [[ "${subcmd}" == "run" && "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--dry-run --json -n -j" -- "${cur}") )
              elif [[ "${subcmd}" == "runs" && "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--limit --json -l -j" -- "${cur}") )
              elif [[ "${subcmd}" == "list" || "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete chains 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            prompts)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create delete" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --title --description --content --file --json" -- "${cur}") )
              elif [[ "${subcmd}" == "list" ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              elif [[ "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete prompts 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            history)
              COMPREPLY=( $(compgen -W "--job --status --limit --json -l -j" -- "${cur}") )
              ;;
            reports)
              if [[ "${cur}" == -* ]]; then
                COMPREPLY=( $(compgen -W "--path" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            cron|schedule)
              COMPREPLY=( $(compgen -W "preview install remove status" -- "${cur}") )
              ;;
            gc)
              COMPREPLY=( $(compgen -W "--dry-run --json -n -j" -- "${cur}") )
              ;;
            ui)
              COMPREPLY=( $(compgen -W "--host --port" -- "${cur}") )
              ;;
            completion)
              COMPREPLY=( $(compgen -W "bash zsh fish pwsh" -- "${cur}") )
              ;;
          esac
        }

        complete -F _klim_completions klim
      BASH
    end

    def zsh_script
      <<~'ZSH'
        #compdef klim
        # zsh completion for klim
        # Load with: eval "$(klim completion zsh)"

        _klim_jobs() {
          local -a jobs
          jobs=(${(f)"$(klim __complete jobs 2>/dev/null)"})
          _describe 'job' jobs
        }

        _klim_prompts() {
          local -a prompts
          prompts=(${(f)"$(klim __complete prompts 2>/dev/null)"})
          _describe 'prompt' prompts
        }

        _klim_chains() {
          local -a chains
          chains=(${(f)"$(klim __complete chains 2>/dev/null)"})
          _describe 'chain' chains
        }

        _klim_agents() {
          local -a agents
          agents=(${(f)"$(klim __complete agents 2>/dev/null)"})
          _describe 'agent' agents
        }

        _klim() {
          local -a commands
          commands=(
            'run:Run a single job or all enabled jobs'
            'status:Show summary metrics and data directory'
            'doctor:Check OS, Ruby, data dir, git, scheduler, and agents'
            'jobs:Manage jobs (list, show, create, delete, enable, disable)'
            'chains:Manage and run linear job chains'
            'chain:Alias for chains'
            'prompts:Manage reusable prompts'
            'agents:List supported headless agents'
            'history:Inspect run history'
            'reports:Show latest job report'
            'cron:Manage user-level crontab'
            'schedule:Manage user-level scheduler (alias of cron)'
            'gc:Remove stale ephemeral worktrees'
            'ui:Start optional local Web UI'
            'completion:Print shell completion script'
            'version:Print version'
            'help:Show help'
            '--lang:Set locale (en, tr)'
          )

          # A leading --lang / --lang=<value> is a global option; skip it when
          # resolving the command and subcommand words.
          local lang_offset=0
          if [[ "$words[2]" == "--lang" ]]; then
            lang_offset=2
          elif [[ "$words[2]" == --lang=* ]]; then
            lang_offset=1
          fi
          local cmd_idx=$((2 + lang_offset))
          local sub_idx=$((3 + lang_offset))
          local cur_idx=$((CURRENT - lang_offset))

          if (( cur_idx == 2 )); then
            _describe 'command' commands
            return
          fi

          case "$words[cmd_idx]" in
            run)
              _arguments \
                '(-a --all)'{-a,--all}'[Run all enabled jobs]' \
                '(-n --dry-run)'{-n,--dry-run}'[Dry-run without invoking agents or scripts]' \
                '(-j --json)'{-j,--json}'[Emit JSON output]' \
                '1:job:_klim_jobs'
              ;;
            status|agents)
              _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            doctor)
              _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '--no-update-check[Skip RubyGems update check]'
              ;;
            version)
              _arguments '(-c --check)'{-c,--check}'[Check RubyGems for a newer release]' '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            jobs)
              if (( cur_idx == 3 )); then
                local -a subcmds=(list show create delete enable disable)
                _describe 'jobs subcommand' subcmds
              else
                case "$words[sub_idx]" in
                  show|delete|enable|disable)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '1:job:_klim_jobs'
                    ;;
                  create)
                    _arguments \
                      '--id[Unique job ID]:id:' \
                      '--name[Display name]:name:' \
                      '--repo[Target repository directory]:dir:_files -/' \
                      '--agent[Headless agent]:agent:_klim_agents' \
                      '--bin[Agent CLI binary]:bin:' \
                      '--model[Model identifier]:model:' \
                      '--args[Extra CLI arguments]:args:' \
                      '--source[Execution source]:source:(prompt inline file)' \
                      '--workspace[Workspace mode]:mode:(read_only worktree_write worktree_autonomous)' \
                      '--script[Script path]:file:_files' \
                      '--inline-file[Inline script file]:file:_files' \
                      '--prompt[Prompt text]:text:' \
                      '--context-report[Inline saved report]:file:_files' \
                      '--prompt-id[Prompt ID]:prompt:_klim_prompts' \
                      '--cron[Cron expression]:cron:' \
                      '--timeout[Timeout in seconds]:sec:' \
                      '--report-dir[Report output directory]:dir:_files -/' \
                      '--disabled[Create disabled]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                  list)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                esac
              fi
              ;;
            chains|chain)
              if (( cur_idx == 3 )); then
                local -a subcmds=(list show create delete enable disable run runs)
                _describe 'chains subcommand' subcmds
              else
                case "$words[sub_idx]" in
                  create)
                    _arguments \
                      '--id[Unique chain ID]:id:' \
                      '--name[Display name]:name:' \
                      '--description[Description]:desc:' \
                      '--steps[Job IDs]:steps:' \
                      '--cron[Cron expression]:cron:' \
                      '--handoff[Handoff mode]:mode:(best_effort strict)' \
                      '--continue-on-error[Continue on step failure]' \
                      '--disabled[Create disabled]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                  run)
                    _arguments '(-n --dry-run)'{-n,--dry-run}'[Dry-run]' '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
                    ;;
                  runs)
                    _arguments '(-l --limit)'{-l,--limit}'[Max records]:count:' '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
                    ;;
                  show|delete|enable|disable)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
                    ;;
                  list)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                esac
              fi
              ;;
            prompts)
              if (( cur_idx == 3 )); then
                local -a subcmds=(list show create delete)
                _describe 'prompts subcommand' subcmds
              else
                case "$words[sub_idx]" in
                  show|delete)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '1:prompt:_klim_prompts'
                    ;;
                  create)
                    _arguments \
                      '--id[Unique prompt ID]:id:' \
                      '--title[Prompt title]:title:' \
                      '--description[Short description]:desc:' \
                      '--content[Prompt body]:text:' \
                      '--file[Read prompt body from file]:file:_files' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                  list)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                esac
              fi
              ;;
            history)
              _arguments \
                '--job[Filter by job ID]:job:_klim_jobs' \
                '--status[Filter by status]:status:(ok error timeout skipped_locked)' \
                '(-l --limit)'{-l,--limit}'[Max records]:count:' \
                '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            reports)
              _arguments '--path[Print latest report path only]' '1:job:_klim_jobs'
              ;;
            cron|schedule)
              local -a actions=(preview install remove status)
              _describe 'cron action' actions
              ;;
            gc)
              _arguments '(-n --dry-run)'{-n,--dry-run}'[Report stale worktrees without removing them]' '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            ui)
              _arguments '--host[Bind address]:host:' '--port[Listen port]:port:'
              ;;
            completion)
              local -a shells=(bash zsh fish pwsh)
              _describe 'shell' shells
              ;;
          esac
        }

        compdef _klim klim
      ZSH
    end

    def fish_script
      <<~FISH
        # fish completion for klim
        # Load with: klim completion fish | source

        complete -c klim -f

        # Top-level commands
        complete -c klim -n "__fish_use_subcommand" -a "run" -d "Run a single job or all enabled jobs"
        complete -c klim -n "__fish_use_subcommand" -a "status" -d "Show summary metrics"
        complete -c klim -n "__fish_use_subcommand" -a "doctor" -d "Check environment and dependencies"
        complete -c klim -n "__fish_use_subcommand" -a "jobs" -d "Manage jobs"
        complete -c klim -n "__fish_use_subcommand" -a "chains" -d "Manage and run linear job chains"
        complete -c klim -n "__fish_use_subcommand" -a "chain" -d "Alias for chains"
        complete -c klim -n "__fish_use_subcommand" -a "prompts" -d "Manage reusable prompts"
        complete -c klim -n "__fish_use_subcommand" -a "agents" -d "List supported headless agents"
        complete -c klim -n "__fish_use_subcommand" -a "history" -d "Inspect run history"
        complete -c klim -n "__fish_use_subcommand" -a "reports" -d "Show latest job report"
        complete -c klim -n "__fish_use_subcommand" -a "cron" -d "Manage user-level scheduler"
        complete -c klim -n "__fish_use_subcommand" -a "schedule" -d "Manage user-level scheduler"
        complete -c klim -n "__fish_use_subcommand" -a "gc" -d "Remove stale ephemeral worktrees"
        complete -c klim -n "__fish_use_subcommand" -a "ui" -d "Start optional local Web UI"
        complete -c klim -n "__fish_use_subcommand" -a "completion" -d "Print shell completion script"
        complete -c klim -n "__fish_use_subcommand" -a "version" -d "Print version"
        complete -c klim -n "__fish_use_subcommand" -a "help" -d "Show help"
        # --lang / --lang=<value> is global; fish's subcommand builtins skip it
        # when resolving the command word (e.g. `klim --lang tr jobs <TAB>`).
        complete -c klim -n "__fish_use_subcommand" -l lang -r -a "en tr" -d "Locale (en, tr)"

        # run
        complete -c klim -n "__fish_seen_subcommand_from run" -s a -l all -d "Run all enabled jobs"
        complete -c klim -n "__fish_seen_subcommand_from run" -s n -l dry-run -d "Dry-run without invoking agents or scripts"
        complete -c klim -n "__fish_seen_subcommand_from run" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from run" -a "(klim __complete jobs 2>/dev/null)"

        # status, doctor & agents
        complete -c klim -n "__fish_seen_subcommand_from status agents" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from doctor" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from doctor" -l no-update-check -d "Skip RubyGems update check"

        # version
        complete -c klim -n "__fish_seen_subcommand_from version" -s c -l check -d "Check RubyGems for a newer release"
        complete -c klim -n "__fish_seen_subcommand_from version" -s j -l json -d "Emit JSON output"

        # jobs
        complete -c klim -n "__fish_seen_subcommand_from jobs; and not __fish_seen_subcommand_from list show create delete enable disable" -a "list show create delete enable disable"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from show delete enable disable" -a "(klim __complete jobs 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l id -r -d "Unique job ID"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l repo -r -a "(__fish_complete_directories)" -d "Target repo dir"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l agent -r -a "(klim __complete agents 2>/dev/null)" -d "Headless agent"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l bin -r -d "Agent CLI binary"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l model -r -d "Model identifier"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l args -r -d "Extra CLI arguments"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l source -r -a "prompt inline file" -d "Execution source"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l workspace -r -a "read_only worktree_write worktree_autonomous" -d "Workspace mode"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l script -r -F -d "Script file path"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l inline-file -r -F -d "Inline script file"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l prompt -r -d "Task prompt text"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l context-report -r -F -d "Inline saved Markdown report"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l prompt-id -r -a "(klim __complete prompts 2>/dev/null)" -d "Saved prompt ID"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l timeout -r -d "Timeout in seconds"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l report-dir -r -a "(__fish_complete_directories)" -d "Report output directory"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l disabled -d "Create disabled"
        complete -c klim -n "__fish_seen_subcommand_from jobs" -s j -l json -d "Emit JSON output"

        # chains
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and not __fish_seen_subcommand_from list show create delete enable disable run runs" -a "list show create delete enable disable run runs"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from show delete enable disable run runs" -a "(klim __complete chains 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l id -r -d "Unique chain ID"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l description -r -d "Description"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l steps -r -a "(klim __complete jobs 2>/dev/null)" -d "Job IDs in this chain"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l handoff -r -a "best_effort strict" -d "Handoff mode"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l continue-on-error -d "Continue on step failure"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l disabled -d "Create disabled"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -s n -l dry-run -d "Dry-run without invoking agents or scripts"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from runs" -s l -l limit -r -d "Max records"
        complete -c klim -n "__fish_seen_subcommand_from chains chain" -s j -l json -d "Emit JSON output"

        # prompts
        complete -c klim -n "__fish_seen_subcommand_from prompts; and not __fish_seen_subcommand_from list show create delete" -a "list show create delete"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from show delete" -a "(klim __complete prompts 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l id -r -d "Unique prompt ID"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l title -r -d "Prompt title"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l description -r -d "Short description"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l content -r -d "Prompt body"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l file -r -F -d "Read prompt body from file"
        complete -c klim -n "__fish_seen_subcommand_from prompts" -s j -l json -d "Emit JSON output"

        # history
        complete -c klim -n "__fish_seen_subcommand_from history" -l job -r -a "(klim __complete jobs 2>/dev/null)" -d "Filter by job ID"
        complete -c klim -n "__fish_seen_subcommand_from history" -l status -r -a "ok error timeout skipped_locked" -d "Filter by status"
        complete -c klim -n "__fish_seen_subcommand_from history" -s l -l limit -r -d "Max records"
        complete -c klim -n "__fish_seen_subcommand_from history" -s j -l json -d "Emit JSON output"

        # reports
        complete -c klim -n "__fish_seen_subcommand_from reports" -l path -d "Print latest report path only"
        complete -c klim -n "__fish_seen_subcommand_from reports" -a "(klim __complete jobs 2>/dev/null)"

        # cron, schedule, gc, ui, completion
        complete -c klim -n "__fish_seen_subcommand_from cron schedule" -a "preview install remove status"
        complete -c klim -n "__fish_seen_subcommand_from gc" -s n -l dry-run -d "Report stale worktrees without removing them"
        complete -c klim -n "__fish_seen_subcommand_from gc" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from ui" -l host -r -d "Bind address"
        complete -c klim -n "__fish_seen_subcommand_from ui" -l port -r -d "Listen port"
        complete -c klim -n "__fish_seen_subcommand_from completion" -a "bash zsh fish pwsh"
      FISH
    end

    def pwsh_script
      <<~PWSH
        # PowerShell (pwsh) completion for klim
        # Load with: klim completion pwsh | Out-String | Invoke-Expression

        Register-ArgumentCompleter -Native -CommandName klim -ScriptBlock {
            param($wordToComplete, $commandAst, $cursorPosition)

            $elements = @($commandAst.CommandElements | ForEach-Object { $_.Extent.Text })
            $trailingSpace = $cursorPosition -gt $commandAst.Extent.EndOffset -or
                             ($commandAst.Extent.Text.Length -gt 0 -and $wordToComplete -eq '')

            $tokens = if ($elements.Count -gt 1) { $elements[1..($elements.Count - 1)] } else { @() }
            if (-not $trailingSpace -and $tokens.Count -gt 0) {
                $tokens = if ($tokens.Count -gt 1) { $tokens[0..($tokens.Count - 2)] } else { @() }
            }

            # A leading --lang / --lang=<value> is a global option; skip it
            # when resolving the command and subcommand words.
            $langOffset = 0
            if ($tokens.Count -ge 1) {
                if ($tokens[0] -eq '--lang') { $langOffset = 2 }
                elseif ($tokens[0] -like '--lang=*') { $langOffset = 1 }
            }
            $cmd = if ($tokens.Count -ge (1 + $langOffset)) { $tokens[$langOffset] } else { '' }
            $subcmd = if ($tokens.Count -ge (2 + $langOffset)) { $tokens[1 + $langOffset] } else { '' }
            $prev = if ($tokens.Count -ge 1) { $tokens[$tokens.Count - 1] } else { '' }
            if ($cmd -eq 'chain') { $cmd = 'chains' }

            $dynamic = {
                param($topic)
                try {
                    (& klim __complete $topic 2>$null) | Where-Object { $_ -and $_.Trim() -ne '' }
                } catch {
                    @()
                }
            }

            $candidates = switch ($prev) {
                '--lang'      { @('en', 'tr') }
                '--agent'     { & $dynamic 'agents' }
                '--source'    { & $dynamic 'sources' }
                '--prompt-id' { & $dynamic 'prompts' }
                '--job'       { & $dynamic 'jobs' }
                '--status'    { & $dynamic 'statuses' }
                default       { $null }
            }

            if ($null -eq $candidates) {
                if ($cmd -eq '') {
                    $candidates = @('run', 'status', 'doctor', 'jobs', 'chains', 'chain', 'prompts', 'agents', 'history', 'reports', 'cron', 'schedule', 'gc', 'ui', 'completion', 'version', 'help', '--lang')
                } else {
                    $candidates = switch ($cmd) {
                        'run' {
                            if ($wordToComplete -like '-*') { @('--all', '--dry-run', '--json', '-a', '-n', '-j') }
                            else { & $dynamic 'jobs' }
                        }
                        'status' { @('--json', '-j') }
                        'doctor' { @('--json', '-j', '--no-update-check') }
                        'agents' { @('--json', '-j') }
                        'version' { @('--check', '-c', '--json', '-j') }
                        'jobs' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'delete', 'enable', 'disable')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--name', '--repo', '--agent', '--bin', '--model', '--args', '--source', '--workspace', '--script', '--inline-file', '--prompt', '--context-report', '--prompt-id', '--cron', '--timeout', '--report-dir', '--disabled', '--json')
                            } elseif ($subcmd -eq 'list' -or $wordToComplete -like '-*') {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'jobs'
                            }
                        }
                        'chains' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'delete', 'enable', 'disable', 'run', 'runs')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--name', '--description', '--steps', '--cron', '--handoff', '--continue-on-error', '--disabled', '--json')
                            } elseif ($subcmd -eq 'run' -and $wordToComplete -like '-*') {
                                @('--dry-run', '--json', '-n', '-j')
                            } elseif ($subcmd -eq 'runs' -and $wordToComplete -like '-*') {
                                @('--limit', '--json', '-l', '-j')
                            } elseif ($subcmd -eq 'list' -or $wordToComplete -like '-*') {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'chains'
                            }
                        }
                        'prompts' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'delete')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--title', '--description', '--content', '--file', '--json')
                            } elseif ($subcmd -eq 'list' -or $wordToComplete -like '-*') {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'prompts'
                            }
                        }
                        'history'    { @('--job', '--status', '--limit', '--json', '-l', '-j') }
                        'reports'    { if ($wordToComplete -like '-*') { @('--path') } else { & $dynamic 'jobs' } }
                        'cron'       { @('preview', 'install', 'remove', 'status') }
                        'schedule'   { @('preview', 'install', 'remove', 'status') }
                        'gc'         { @('--dry-run', '--json', '-n', '-j') }
                        'ui'         { @('--host', '--port') }
                        'completion' { @('bash', 'zsh', 'fish', 'pwsh') }
                        default      { @() }
                    }
                }
            }

            $candidates | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
            }
        }
      PWSH
    end
  end
end
