# frozen_string_literal: true

require_relative "lib/audit_manager/version"

Gem::Specification.new do |spec|
  spec.name = "klim"
  spec.version = AuditManager::VERSION
  spec.authors = ["Ozgur Ulukir"]
  spec.summary = "Headless multi-repo coding-agent job manager & local dashboard"
  spec.description = "User-level, cross-platform Ruby CLI and optional local dashboard for scheduling " \
                     "and managing headless coding-agent jobs (agy, claude, codex, opencode, gemini, custom) " \
                     "across local Git repositories with OS-native scheduling (cron, launchd, Task Scheduler)."
  spec.homepage = "https://github.com/ozgurulukir/klim"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/master/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "#{spec.homepage}/issues"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob([
                          "lib/**/*.rb",
                          "locales/**/*.yml",
                          "exe/klim",
                          "bin/klim",
                          "bin/runner.rb",
                          "bin/ui.rb",
                          "bin/default_agent_runner.sh",
                          "bin/default_agent_runner.ps1",
                          "bin/setup_cron.sh",
                          "config.ru",
                          "views/**/*.erb",
                          "public/**/*",
                          "examples/**/*",
                          "docs/**/*.md",
                          "docs/screenshots/*.png",
                          "skills/**/*",
                          "README.md",
                          "README.tr.md",
                          "CHANGELOG.md",
                          "LICENSE"
                        ]).select { |f| File.file?(f) }

  spec.bindir = "exe"
  spec.executables = ["klim"]
  spec.require_paths = ["lib"]

  spec.add_dependency "kramdown", "~> 2.5"
  spec.add_dependency "kramdown-parser-gfm", "~> 1.1"
  spec.add_dependency "puma", ">= 7.2.1", "< 9.0"
  spec.add_dependency "rackup", "~> 2.2"
  spec.add_dependency "sinatra", "~> 4.1"
end
