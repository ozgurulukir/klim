# frozen_string_literal: true

module AuditManager
  module Web
    module Helpers
      # Background runner/chain process spawning for the dashboard.
      module ProcessHelpers
        def spawn_runner(*, dry_run: false)
          runner_path = File.join(settings.root, "bin", "runner.rb")
          spawn_log = File.join(config.logs_dir, "ui-spawn.log")
          config.ensure_directories!
          LogWriter.rotate_if_needed!(spawn_log)

          env = build_spawn_env(dry_run: dry_run)

          pid = Process.spawn(
            env,
            RbConfig.ruby,
            runner_path,
            *,
            chdir: settings.root,
            out: [spawn_log, "a"],
            err: [spawn_log, "a"]
          )
          Process.detach(pid)
          pid
        end

        def spawn_chain_runner(chain_id, dry_run: false)
          cli_path = File.join(settings.root, "exe", "klim")
          spawn_log = File.join(config.logs_dir, "ui-spawn.log")
          config.ensure_directories!
          LogWriter.rotate_if_needed!(spawn_log)

          env = build_spawn_env(dry_run: dry_run)

          pid = Process.spawn(
            env,
            RbConfig.ruby,
            cli_path,
            "chains",
            "run",
            chain_id.to_s,
            chdir: settings.root,
            out: [spawn_log, "a"],
            err: [spawn_log, "a"]
          )
          Process.detach(pid)
          pid
        end

        def build_spawn_env(dry_run: false)
          AuditManager::ProcessRunner.build_child_env(
            settings.root,
            {
              "KLIM_DATA_DIR" => config.data_dir,
              "AUDIT_DATA_DIR" => config.data_dir,
              # nil unsets the key in the child; leaving it out would inherit an
              # AUDIT_DRY_RUN=1 from the dashboard process into normal runs.
              "AUDIT_DRY_RUN" => dry_run ? "1" : nil
            }
          )
        end
      end
    end
  end
end
