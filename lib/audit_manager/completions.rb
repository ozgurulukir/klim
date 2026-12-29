# frozen_string_literal: true

module AuditManager
  # Generates shell completion scripts for bash, zsh, fish, and PowerShell (pwsh).
  module Completions
    SUPPORTED_SHELLS = %w[bash zsh fish pwsh].freeze

    # Options whose following token is a required value. Shared with the CLI
    # global locale extractor so completion token scanning stays in sync with
    # the accepted option surface.
    VALUE_TAKING_OPTIONS = %w[
      --id --name --repo --agent --bin --model --args --source --workspace --base-ref
      --script --inline-file --prompt --context-report --prompt-id --cron
      --timeout --report-dir --title --description --content --file --job
      --status --limit --host --port --steps --handoff --preamble-file --suffix-file --max-duration -l
    ].freeze

    # Completion scanning must also skip the global --lang value.
    COMPLETION_VALUE_OPTIONS = (["--lang"] + VALUE_TAKING_OPTIONS).freeze

    module_function

    def value_opts_for(shell)
      opts = shell.to_sym == :pwsh ? COMPLETION_VALUE_OPTIONS.map { |opt| "'#{opt}'" } : COMPLETION_VALUE_OPTIONS
      opts.join(shell.to_sym == :pwsh ? ", " : " ")
    end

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
          local cur prev cmd subcmd word_idx token i after_dd skip_next dash_opt
          local value_opts="#{value_opts_for(:bash)}"
          cur="${COMP_WORDS[COMP_CWORD]}"
          prev="${COMP_WORDS[COMP_CWORD-1]}"

          # Resolve command/subcommand before `--`, skipping option values
          # (including the global --lang) wherever they appear.
          local -a tokens=()
          after_dd=0
          skip_next=0
          for ((i = 1; i < COMP_CWORD; i++)); do
            token="${COMP_WORDS[i]}"
            if [[ ${after_dd} -eq 1 || "${token}" == "--" ]]; then
              after_dd=1
              tokens+=("${token}")
              continue
            fi
            if [[ ${skip_next} -eq 1 ]]; then
              skip_next=0
              continue
            fi
            if [[ "${token}" == *=* || " ${value_opts} " == *" ${token} "* ]]; then
              if [[ "${token}" != *=* ]]; then
                skip_next=1
              fi
              continue
            fi
            tokens+=("${token}")
          done

          cmd="${tokens[0]:-}"
          subcmd="${tokens[1]:-}"
          word_idx=$((${#tokens[@]} + 1))

          local top_cmds="run status locks doctor jobs chain chains prompts agents history reports cron schedule gc ui completion version help"

          # A value-taking option owns the next token; never fall through to
          # option flags when it has no dynamic candidates.
          if [[ ${after_dd} -eq 0 ]]; then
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
              --script|--inline-file|--file|--context-report|--preamble-file|--suffix-file)
                COMPREPLY=( $(compgen -f -- "${cur}") )
                return 0
                ;;
            esac
            if [[ " ${value_opts} " == *" ${prev} "* ]]; then
              COMPREPLY=()
              return 0
            fi
          fi

          if [[ ${word_idx} -eq 1 ]]; then
            COMPREPLY=( $(compgen -W "${top_cmds} --lang" -- "${cur}") )
            return 0
          fi

          dash_opt=0
          if [[ ${after_dd} -eq 0 && "${cur}" == -* ]]; then
            dash_opt=1
          fi

          case "${cmd}" in
            run)
              if [[ ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--all --dry-run --fetch --require-clean --json -a -n -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            status|agents)
              COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              ;;
            locks)
              COMPREPLY=( $(compgen -W "--json --prune -j" -- "${cur}") )
              ;;
            doctor)
              COMPREPLY=( $(compgen -W "--json -j --no-update-check" -- "${cur}") )
              ;;
            version)
              COMPREPLY=( $(compgen -W "--check -c --json -j" -- "${cur}") )
              ;;
            jobs)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create update delete enable disable" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --name --repo --agent --bin --model --args --source --workspace --base-ref --script --inline-file --prompt --context-report --prompt-id --cron --timeout --report-dir --disabled --json" -- "${cur}") )
              elif [[ "${subcmd}" == "update" ]]; then
                COMPREPLY=( $(compgen -W "--name --repo --agent --bin --model --args --source --workspace --base-ref --script --inline-file --prompt --context-report --prompt-id --cron --timeout --report-dir --disabled --enabled --confirm-workspace-mode --dry-run --json" -- "${cur}") )
              elif [[ "${subcmd}" == "list" ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              elif [[ ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete jobs 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            chains|chain)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create update delete enable disable run runs validate" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --name --description --steps --cron --handoff --max-duration --preamble-file --suffix-file --continue-on-error --disabled --strict --json" -- "${cur}") )
              elif [[ "${subcmd}" == "update" ]]; then
                COMPREPLY=( $(compgen -W "--name --description --steps --cron --handoff --max-duration --preamble-file --suffix-file --stop-on-error --continue-on-error --disabled --enabled --strict --dry-run --json" -- "${cur}") )
              elif [[ "${subcmd}" == "run" && ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--dry-run --exclusive --fetch --require-clean --cleanup --json -n -j" -- "${cur}") )
              elif [[ "${subcmd}" == "runs" && ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--limit --json -l -j" -- "${cur}") )
              elif [[ "${subcmd}" == "validate" && ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--check-refs --file --json -j" -- "${cur}") )
              elif [[ "${subcmd}" == "list" || ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete chains 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            prompts)
              if [[ ${word_idx} -eq 2 ]]; then
                COMPREPLY=( $(compgen -W "list show create update delete" -- "${cur}") )
              elif [[ "${subcmd}" == "create" ]]; then
                COMPREPLY=( $(compgen -W "--id --title --description --content --file --json" -- "${cur}") )
              elif [[ "${subcmd}" == "update" ]]; then
                COMPREPLY=( $(compgen -W "--title --description --content --file --dry-run --json" -- "${cur}") )
              elif [[ "${subcmd}" == "list" ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              elif [[ ${dash_opt} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "--json -j" -- "${cur}") )
              else
                COMPREPLY=( $(compgen -W "$(klim __complete prompts 2>/dev/null)" -- "${cur}") )
              fi
              ;;
            history)
              COMPREPLY=( $(compgen -W "--job --status --limit --json -l -j" -- "${cur}") )
              ;;
            reports)
              if [[ ${dash_opt} -eq 1 ]]; then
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
      <<~'ZSH'.sub("__VALUE_OPTS__") { value_opts_for(:zsh) }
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
            'locks:Inspect active and stale run locks'
            'doctor:Check OS, Ruby, data dir, git, scheduler, and agents'
            'jobs:Manage jobs (list, show, create, update, delete, enable, disable)'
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
          )

          local -a locales=(en tr)
          local -a value_opts=(__VALUE_OPTS__)
          local prev_raw="${words[CURRENT-1]}"
          local after_dd=0 i token

          # `--` ends global option scanning; --lang is a global option that
          # may appear anywhere before it.
          for (( i = 2; i < CURRENT; i++ )); do
            if [[ "${words[i]}" == "--" ]]; then
              after_dd=1
              break
            fi
          done

          if (( ! after_dd )) && [[ "$prev_raw" == "--lang" ]]; then
            _describe 'locale' locales
            return
          fi

          # Strip global --lang tokens before `--` so command resolution and
          # _arguments see a clean command line with value positions intact.
          local -a stripped=("${words[1]}")
          local skip_next=0 dropped=0
          for (( i = 2; i < CURRENT; i++ )); do
            token="${words[i]}"
            if (( after_dd )) || [[ "$token" == "--" ]]; then
              after_dd=1
              stripped+=("$token")
              continue
            fi
            if (( skip_next )); then
              skip_next=0
              (( ++dropped ))
              continue
            fi
            if [[ "$token" == --lang=* || "$token" == "--lang" ]]; then
              if [[ "$token" == "--lang" ]]; then
                skip_next=1
              fi
              (( ++dropped ))
              continue
            fi
            stripped+=("$token")
          done
          for (( i = CURRENT; i <= ${#words}; i++ )); do
            stripped+=("${words[i]}")
          done
          words=("${stripped[@]}")
          CURRENT=$(( CURRENT - dropped ))

          # Resolve command/subcommand while ignoring option values.
          local -a cmd_tokens=()
          skip_next=0
          for (( i = 2; i < CURRENT; i++ )); do
            token="${words[i]}"
            if [[ "$token" == "--" ]]; then
              break
            fi
            if (( skip_next )); then
              skip_next=0
              continue
            fi
            if [[ "$token" == *=* ]]; then
              continue
            fi
            if [[ " ${value_opts} " == *" ${token} "* ]]; then
              skip_next=1
              continue
            fi
            cmd_tokens+=("$token")
          done

          local cmd="${cmd_tokens[1]:-}"
          local subcmd="${cmd_tokens[2]:-}"
          local cur_idx=$((${#cmd_tokens[@]} + 2))

          if (( cur_idx == 2 )); then
            if (( after_dd )); then
              return
            fi
            commands+=('--lang:Set locale (en, tr)')
            _describe 'command' commands
            return
          fi

          case "$cmd" in
            run)
              _arguments \
                '(-a --all)'{-a,--all}'[Run all enabled jobs]' \
                '(-n --dry-run)'{-n,--dry-run}'[Dry-run without invoking agents or scripts]' \
                '--fetch[Fetch origin before resolving the worktree base]' \
                '--require-clean[Refuse worktree runs on dirty trees, non-default branches, or detached HEAD]' \
                '(-j --json)'{-j,--json}'[Emit JSON output]' \
                '1:job:_klim_jobs'
              ;;
            status|agents)
              _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            locks)
              _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '--prune[Remove unheld stale lock files]'
              ;;
            doctor)
              _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '--no-update-check[Skip RubyGems update check]'
              ;;
            version)
              _arguments '(-c --check)'{-c,--check}'[Check RubyGems for a newer release]' '(-j --json)'{-j,--json}'[Emit JSON output]'
              ;;
            jobs)
              if (( cur_idx == 3 )); then
                local -a subcmds=(list show create update delete enable disable)
                _describe 'jobs subcommand' subcmds
              else
                case "$subcmd" in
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
                      '--base-ref[Worktree base ref]:ref:' \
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
                  update)
                    _arguments \
                      '--name[Display name]:name:' \
                      '--repo[Target repository directory]:dir:_files -/' \
                      '--agent[Headless agent]:agent:_klim_agents' \
                      '--bin[Agent CLI binary]:bin:' \
                      '--model[Model identifier]:model:' \
                      '--args[Extra CLI arguments]:args:' \
                      '--source[Execution source]:source:(prompt inline file)' \
                      '--workspace[Workspace mode]:mode:(read_only worktree_write worktree_autonomous)' \
                      '--base-ref[Worktree base ref]:ref:' \
                      '--script[Script path]:file:_files' \
                      '--inline-file[Inline script file]:file:_files' \
                      '--prompt[Prompt text]:text:' \
                      '--context-report[Inline saved report]:file:_files' \
                      '--prompt-id[Prompt ID]:prompt:_klim_prompts' \
                      '--cron[Cron expression]:cron:' \
                      '--timeout[Timeout in seconds]:sec:' \
                      '--report-dir[Report output directory]:dir:_files -/' \
                      '--disabled[Disable job]' \
                      '--enabled[Enable job]' \
                      '--confirm-workspace-mode[Acknowledge workspace-mode escalation]' \
                      '(-n --dry-run)'{-n,--dry-run}'[Print merged record without writing]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]' \
                      '1:job:_klim_jobs'
                    ;;
                  list)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                  *)
                    _arguments '(-j --json)'{-j,--json}'[Emit JSON output]' '1:job:_klim_jobs'
                    ;;
                esac
              fi
              ;;
            chains|chain)
              if (( cur_idx == 3 )); then
                local -a subcmds=(list show create update delete enable disable run runs validate)
                _describe 'chains subcommand' subcmds
              else
                case "$subcmd" in
                  create)
                    _arguments \
                      '--id[Unique chain ID]:id:' \
                      '--name[Display name]:name:' \
                      '--description[Description]:desc:' \
                      '--steps[Job IDs]:steps:' \
                      '--cron[Cron expression]:cron:' \
                      '--handoff[Handoff mode]:mode:(best_effort strict)' \
                      '--max-duration[Chain wall-clock budget in seconds]:sec:' \
                      '--preamble-file[Read prompt preamble from file]:file:_files' \
                      '--suffix-file[Read prompt suffix from file]:file:_files' \
                      '--continue-on-error[Continue on step failure]' \
                      '--disabled[Create disabled]' \
                      '--strict[Refuse to save when chain lint reports errors]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]'
                    ;;
                  update)
                    _arguments \
                      '--name[Display name]:name:' \
                      '--description[Description]:desc:' \
                      '--steps[Job IDs]:steps:' \
                      '--cron[Cron expression]:cron:' \
                      '--handoff[Handoff mode]:mode:(best_effort strict)' \
                      '--max-duration[Chain wall-clock budget in seconds]:sec:' \
                      '--preamble-file[Read prompt preamble from file]:file:_files' \
                      '--suffix-file[Read prompt suffix from file]:file:_files' \
                      '--stop-on-error[Stop on step failure]' \
                      '--continue-on-error[Continue on step failure]' \
                      '--disabled[Pause chain]' \
                      '--enabled[Enable chain]' \
                      '--strict[Refuse to save when chain lint reports errors]' \
                      '(-n --dry-run)'{-n,--dry-run}'[Print merged record without writing]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]' \
                      '1:chain:_klim_chains'
                    ;;
                  run)
                    _arguments '(-n --dry-run)'{-n,--dry-run}'[Dry-run]' '--exclusive[Serialize chain runs with a global chain lock]' '--fetch[Fetch origin before resolving the worktree base]' '--require-clean[Refuse worktree runs on dirty trees, non-default branches, or detached HEAD]' '--cleanup[Clean up worktrees and klim branches]:mode:(success always)' '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
                    ;;
                  runs)
                    _arguments '(-l --limit)'{-l,--limit}'[Max records]:count:' '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
                    ;;
                  validate)
                    _arguments '--check-refs[Resolve step base_refs inertly]' '--file[Read candidate chain JSON]:file:_files' '(-j --json)'{-j,--json}'[Emit JSON output]' '1:chain:_klim_chains'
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
                local -a subcmds=(list show create update delete)
                _describe 'prompts subcommand' subcmds
              else
                case "$subcmd" in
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
                  update)
                    _arguments \
                      '--title[Prompt title]:title:' \
                      '--description[Short description]:desc:' \
                      '--content[Prompt body]:text:' \
                      '--file[Read prompt body from file]:file:_files' \
                      '(-n --dry-run)'{-n,--dry-run}'[Print merged record without writing]' \
                      '(-j --json)'{-j,--json}'[Emit JSON output]' \
                      '1:prompt:_klim_prompts'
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
                '--status[Filter by status]:status:(ok error timeout skipped_locked interrupted)' \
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

        # `--` ends option parsing; global --lang is valid anywhere before it.
        function __fish_klim_seen_double_dash
            for token in (commandline -xpc)
                if test "$token" = "--"
                    return 0
                end
            end
            return 1
        end

        # __fish_use_subcommand stops at any non-switch token, so it cannot
        # skip a global --lang that appears after the command or subcommand.
        function __fish_klim_use_subcommand
            set -l tokens (commandline -xpc)
            set -e tokens[1]
            set -l skip_next 0
            for token in $tokens
                if test "$token" = "--"
                    return 1
                end
                if test $skip_next -eq 1
                    set skip_next 0
                    continue
                end
                switch "$token"
                    case '--lang=*'
                        continue
                    case '--lang'
                        set skip_next 1
                        continue
                end
                return 1
            end
            return 0
        end

        function __fish_klim_completing_lang
            set -l tokens (commandline -xpc)
            if test (count $tokens) -lt 2
                return 1
            end
            set -l last $tokens[(count $tokens)]
            test "$last" = "--lang"
        end

        # Top-level commands
        complete -c klim -n "__fish_klim_use_subcommand" -a "run" -d "Run a single job or all enabled jobs"
        complete -c klim -n "__fish_klim_use_subcommand" -a "status" -d "Show summary metrics"
        complete -c klim -n "__fish_klim_use_subcommand" -a "locks" -d "Inspect active and stale run locks"
        complete -c klim -n "__fish_klim_use_subcommand" -a "doctor" -d "Check environment and dependencies"
        complete -c klim -n "__fish_klim_use_subcommand" -a "jobs" -d "Manage jobs"
        complete -c klim -n "__fish_klim_use_subcommand" -a "chains" -d "Manage and run linear job chains"
        complete -c klim -n "__fish_klim_use_subcommand" -a "chain" -d "Alias for chains"
        complete -c klim -n "__fish_klim_use_subcommand" -a "prompts" -d "Manage reusable prompts"
        complete -c klim -n "__fish_klim_use_subcommand" -a "agents" -d "List supported headless agents"
        complete -c klim -n "__fish_klim_use_subcommand" -a "history" -d "Inspect run history"
        complete -c klim -n "__fish_klim_use_subcommand" -a "reports" -d "Show latest job report"
        complete -c klim -n "__fish_klim_use_subcommand" -a "cron" -d "Manage user-level scheduler"
        complete -c klim -n "__fish_klim_use_subcommand" -a "schedule" -d "Manage user-level scheduler"
        complete -c klim -n "__fish_klim_use_subcommand" -a "gc" -d "Remove stale ephemeral worktrees"
        complete -c klim -n "__fish_klim_use_subcommand" -a "ui" -d "Start optional local Web UI"
        complete -c klim -n "__fish_klim_use_subcommand" -a "completion" -d "Print shell completion script"
        complete -c klim -n "__fish_klim_use_subcommand" -a "version" -d "Print version"
        complete -c klim -n "__fish_klim_use_subcommand" -a "help" -d "Show help"
        # --lang / --lang=<value> is global and position-independent.
        complete -c klim -n "__fish_klim_use_subcommand; and not __fish_klim_seen_double_dash" -l lang -d "Locale (en, tr)"
        complete -c klim -n "__fish_klim_completing_lang; and not __fish_klim_seen_double_dash" -l lang -r -x -a "en tr" -d "Locale (en, tr)"

        # run
        complete -c klim -n "__fish_seen_subcommand_from run" -s a -l all -d "Run all enabled jobs"
        complete -c klim -n "__fish_seen_subcommand_from run" -s n -l dry-run -d "Dry-run without invoking agents or scripts"
        complete -c klim -n "__fish_seen_subcommand_from run" -l fetch -d "Fetch origin before resolving the worktree base"
        complete -c klim -n "__fish_seen_subcommand_from run" -l require-clean -d "Refuse worktree runs on dirty trees, non-default branches, or detached HEAD"
        complete -c klim -n "__fish_seen_subcommand_from run" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from run" -a "(klim __complete jobs 2>/dev/null)"

        # status, locks, doctor & agents
        complete -c klim -n "__fish_seen_subcommand_from status agents" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from locks" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from locks" -l prune -d "Remove unheld stale lock files"
        complete -c klim -n "__fish_seen_subcommand_from doctor" -s j -l json -d "Emit JSON output"
        complete -c klim -n "__fish_seen_subcommand_from doctor" -l no-update-check -d "Skip RubyGems update check"

        # version
        complete -c klim -n "__fish_seen_subcommand_from version" -s c -l check -d "Check RubyGems for a newer release"
        complete -c klim -n "__fish_seen_subcommand_from version" -s j -l json -d "Emit JSON output"

        # jobs
        complete -c klim -n "__fish_seen_subcommand_from jobs; and not __fish_seen_subcommand_from list show create update delete enable disable" -a "list show create update delete enable disable"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from show update delete enable disable" -a "(klim __complete jobs 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l id -r -d "Unique job ID"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l repo -r -a "(__fish_complete_directories)" -d "Target repo dir"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l agent -r -a "(klim __complete agents 2>/dev/null)" -d "Headless agent"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l bin -r -d "Agent CLI binary"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l model -r -d "Model identifier"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l args -r -d "Extra CLI arguments"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l source -r -a "prompt inline file" -d "Execution source"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l workspace -r -a "read_only worktree_write worktree_autonomous" -d "Workspace mode"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l base-ref -r -d "Worktree base ref"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l script -r -F -d "Script file path"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l inline-file -r -F -d "Inline script file"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l prompt -r -d "Task prompt text"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l context-report -r -F -d "Inline saved Markdown report"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l prompt-id -r -a "(klim __complete prompts 2>/dev/null)" -d "Saved prompt ID"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l timeout -r -d "Timeout in seconds"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l report-dir -r -a "(__fish_complete_directories)" -d "Report output directory"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from create" -l disabled -d "Create disabled"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l repo -r -a "(__fish_complete_directories)" -d "Target repo dir"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l agent -r -a "(klim __complete agents 2>/dev/null)" -d "Headless agent"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l bin -r -d "Agent CLI binary"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l model -r -d "Model identifier"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l args -r -d "Extra CLI arguments"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l source -r -a "prompt inline file" -d "Execution source"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l workspace -r -a "read_only worktree_write worktree_autonomous" -d "Workspace mode"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l base-ref -r -d "Worktree base ref"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l script -r -F -d "Script file path"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l inline-file -r -F -d "Inline script file"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l prompt -r -d "Task prompt text"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l context-report -r -F -d "Inline saved Markdown report"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l prompt-id -r -a "(klim __complete prompts 2>/dev/null)" -d "Saved prompt ID"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l timeout -r -d "Timeout in seconds"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l report-dir -r -a "(__fish_complete_directories)" -d "Report output directory"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l disabled -d "Disable job"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l enabled -d "Enable job"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -l confirm-workspace-mode -d "Acknowledge workspace-mode escalation"
        complete -c klim -n "__fish_seen_subcommand_from jobs; and __fish_seen_subcommand_from update" -s n -l dry-run -d "Print merged record without writing"
        complete -c klim -n "__fish_seen_subcommand_from jobs" -s j -l json -d "Emit JSON output"

        # chains
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and not __fish_seen_subcommand_from list show create update delete enable disable run runs validate" -a "list show create update delete enable disable run runs validate"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from show update delete enable disable run runs validate" -a "(klim __complete chains 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l id -r -d "Unique chain ID"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l description -r -d "Description"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l steps -r -a "(klim __complete jobs 2>/dev/null)" -d "Job IDs in this chain"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l handoff -r -a "best_effort strict" -d "Handoff mode"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l max-duration -r -d "Chain wall-clock budget in seconds"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l preamble-file -r -F -d "Read prompt preamble from file"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l suffix-file -r -F -d "Read prompt suffix from file"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l continue-on-error -d "Continue on step failure"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l disabled -d "Create disabled"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from create" -l strict -d "Refuse to save when chain lint reports errors"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l name -r -d "Display name"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l description -r -d "Description"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l steps -r -a "(klim __complete jobs 2>/dev/null)" -d "Job IDs in this chain"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l cron -r -d "Cron expression"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l handoff -r -a "best_effort strict" -d "Handoff mode"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l max-duration -r -d "Chain wall-clock budget in seconds"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l preamble-file -r -F -d "Read prompt preamble from file"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l suffix-file -r -F -d "Read prompt suffix from file"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l stop-on-error -d "Stop on step failure"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l continue-on-error -d "Continue on step failure"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l disabled -d "Pause chain"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l enabled -d "Enable chain"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -l strict -d "Refuse to save when chain lint reports errors"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from update" -s n -l dry-run -d "Print merged record without writing"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -s n -l dry-run -d "Dry-run without invoking agents or scripts"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -l exclusive -d "Serialize chain runs with a global chain lock"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -l fetch -d "Fetch origin before resolving the worktree base"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -l require-clean -d "Refuse worktree runs on dirty trees, non-default branches, or detached HEAD"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from run" -l cleanup -r -a "success always" -d "Clean up worktrees and klim branches"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from runs" -s l -l limit -r -d "Max records"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from validate" -l check-refs -d "Resolve step base_refs inertly"
        complete -c klim -n "__fish_seen_subcommand_from chains chain; and __fish_seen_subcommand_from validate" -l file -r -F -d "Read candidate chain JSON"
        complete -c klim -n "__fish_seen_subcommand_from chains chain" -s j -l json -d "Emit JSON output"

        # prompts
        complete -c klim -n "__fish_seen_subcommand_from prompts; and not __fish_seen_subcommand_from list show create update delete" -a "list show create update delete"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from show update delete" -a "(klim __complete prompts 2>/dev/null)"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l id -r -d "Unique prompt ID"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l title -r -d "Prompt title"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l description -r -d "Short description"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l content -r -d "Prompt body"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from create" -l file -r -F -d "Read prompt body from file"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from update" -l title -r -d "Prompt title"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from update" -l description -r -d "Short description"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from update" -l content -r -d "Prompt body"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from update" -l file -r -F -d "Read prompt body from file"
        complete -c klim -n "__fish_seen_subcommand_from prompts; and __fish_seen_subcommand_from update" -s n -l dry-run -d "Print merged record without writing"
        complete -c klim -n "__fish_seen_subcommand_from prompts" -s j -l json -d "Emit JSON output"

        # history
        complete -c klim -n "__fish_seen_subcommand_from history" -l job -r -a "(klim __complete jobs 2>/dev/null)" -d "Filter by job ID"
        complete -c klim -n "__fish_seen_subcommand_from history" -l status -r -a "ok error timeout skipped_locked interrupted" -d "Filter by status"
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

            $allTokens = @(if ($elements.Count -gt 1) { $elements[1..($elements.Count - 1)] } else { @() })
            if (-not $trailingSpace -and $allTokens.Count -gt 0) {
                $allTokens = @(if ($allTokens.Count -gt 1) { $allTokens[0..($allTokens.Count - 2)] } else { @() })
            }

            $valueOpts = @(#{value_opts_for(:pwsh)})
            $afterDoubleDash = $false
            foreach ($token in $allTokens) {
                if ($token -eq '--') { $afterDoubleDash = $true; break }
            }
            $prev = if ($allTokens.Count -ge 1) { $allTokens[$allTokens.Count - 1] } else { '' }

            # Resolve command/subcommand before `--`, skipping global --lang
            # and option values wherever they appear.
            $tokens = @()
            $skipNext = $false
            foreach ($token in $allTokens) {
                if ($token -eq '--') { break }
                if ($skipNext) { $skipNext = $false; continue }
                if ($token -like '*=*') { continue }
                if ($valueOpts -contains $token) { $skipNext = $true; continue }
                $tokens += $token
            }
            $cmd = if ($tokens.Count -ge 1) { $tokens[0] } else { '' }
            $subcmd = if ($tokens.Count -ge 2) { $tokens[1] } else { '' }
            if ($cmd -eq 'chain') { $cmd = 'chains' }

            $dynamic = {
                param($topic)
                try {
                    (& klim __complete $topic 2>$null) | Where-Object { $_ -and $_.Trim() -ne '' }
                } catch {
                    @()
                }
            }

            # Distinguish "value-taking option with no candidates" (handled)
            # from "no value handler" so option flags are never emitted in a
            # value position.
            $handledValue = (-not $afterDoubleDash) -and ($valueOpts -contains $prev)
            $candidates = if ($handledValue) {
                switch ($prev) {
                    '--lang'      { @('en', 'tr'); break }
                    '--agent'     { @(& $dynamic 'agents'); break }
                    '--source'    { @(& $dynamic 'sources'); break }
                    '--prompt-id' { @(& $dynamic 'prompts'); break }
                    '--job'       { @(& $dynamic 'jobs'); break }
                    '--status'    { @(& $dynamic 'statuses'); break }
                    default       { @() }
                }
            } else {
                $null
            }

            $optionPrefix = (-not $afterDoubleDash) -and ($wordToComplete -like '-*')
            if (-not $handledValue) {
                if ($cmd -eq '') {
                    if ($afterDoubleDash) {
                        $candidates = @()
                    } else {
                        $candidates = @('run', 'status', 'locks', 'doctor', 'jobs', 'chains', 'chain', 'prompts', 'agents', 'history', 'reports', 'cron', 'schedule', 'gc', 'ui', 'completion', 'version', 'help', '--lang')
                    }
                } else {
                    $candidates = switch ($cmd) {
                        'run' {
                            if ($optionPrefix) { @('--all', '--dry-run', '--fetch', '--require-clean', '--json', '-a', '-n', '-j') }
                            else { & $dynamic 'jobs' }
                        }
                        'status' { @('--json', '-j') }
                        'locks' { @('--json', '--prune', '-j') }
                        'doctor' { @('--json', '-j', '--no-update-check') }
                        'agents' { @('--json', '-j') }
                        'version' { @('--check', '-c', '--json', '-j') }
                        'jobs' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'update', 'delete', 'enable', 'disable')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--name', '--repo', '--agent', '--bin', '--model', '--args', '--source', '--workspace', '--base-ref', '--script', '--inline-file', '--prompt', '--context-report', '--prompt-id', '--cron', '--timeout', '--report-dir', '--disabled', '--json')
                            } elseif ($subcmd -eq 'update') {
                                @('--name', '--repo', '--agent', '--bin', '--model', '--args', '--source', '--workspace', '--base-ref', '--script', '--inline-file', '--prompt', '--context-report', '--prompt-id', '--cron', '--timeout', '--report-dir', '--disabled', '--enabled', '--confirm-workspace-mode', '--dry-run', '--json')
                            } elseif ($subcmd -eq 'list' -or $optionPrefix) {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'jobs'
                            }
                        }
                        'chains' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'update', 'delete', 'enable', 'disable', 'run', 'runs', 'validate')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--name', '--description', '--steps', '--cron', '--handoff', '--max-duration', '--preamble-file', '--suffix-file', '--continue-on-error', '--disabled', '--strict', '--json')
                            } elseif ($subcmd -eq 'update') {
                                @('--name', '--description', '--steps', '--cron', '--handoff', '--max-duration', '--preamble-file', '--suffix-file', '--stop-on-error', '--continue-on-error', '--disabled', '--enabled', '--strict', '--dry-run', '--json')
                            } elseif ($subcmd -eq 'run' -and $optionPrefix) {
                                @('--dry-run', '--exclusive', '--fetch', '--require-clean', '--cleanup', '--json', '-n', '-j')
                            } elseif ($subcmd -eq 'runs' -and $optionPrefix) {
                                @('--limit', '--json', '-l', '-j')
                            } elseif ($subcmd -eq 'validate' -and $optionPrefix) {
                                @('--check-refs', '--file', '--json', '-j')
                            } elseif ($subcmd -eq 'list' -or $optionPrefix) {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'chains'
                            }
                        }
                        'prompts' {
                            if ($subcmd -eq '') {
                                @('list', 'show', 'create', 'update', 'delete')
                            } elseif ($subcmd -eq 'create') {
                                @('--id', '--title', '--description', '--content', '--file', '--json')
                            } elseif ($subcmd -eq 'update') {
                                @('--title', '--description', '--content', '--file', '--dry-run', '--json')
                            } elseif ($subcmd -eq 'list' -or $optionPrefix) {
                                @('--json', '-j')
                            } else {
                                & $dynamic 'prompts'
                            }
                        }
                        'history'    { @('--job', '--status', '--limit', '--json', '-l', '-j') }
                        'reports'    { if ($optionPrefix) { @('--path') } else { & $dynamic 'jobs' } }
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
