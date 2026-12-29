# frozen_string_literal: true

ENV["RACK_ENV"] = "test"

require "minitest/autorun"
require "minitest/mock"
require "rack/test"
require "tmpdir"
require "fileutils"
require "open3"
require "stringio"
require "timeout"
require "etc"
require "socket"
require_relative "../lib/audit_manager"
require_relative "../bin/ui"

class AuditManagerTestCase < Minitest::Test
  include Rack::Test::Methods

  def app
    @probe_app || AuditManager::DashboardApp
  end

  # The app only permits loopback Host headers (DNS-rebinding hardening);
  # drive requests as a local browser would instead of Rack::Test's
  # default example.org host.
  def default_host
    "127.0.0.1"
  end

  # Env keys that steer data-dir / locale / dry-run resolution. Web helpers
  # build Config without an explicit dir, so KLIM_DATA_DIR must point at the
  # temp dir or UI tests would read/write the developer's real data dir.
  ISOLATED_ENV_KEYS = %w[
    AUDIT_DATA_DIR KLIM_DATA_DIR KLIM_LANG AUDIT_DRY_RUN KLIM_NO_UPDATE_CHECK
    KLIM_INLINE_REPORT_MAX_BYTES KLIM_DRAFT_TIMEOUT_SEC KLIM_HANDOFF_DATA_MAX_BYTES
    KLIM_FETCH_BEFORE_RUN KLIM_REQUIRE_CLEAN_REPO KLIM_AUTOCOMMIT KLIM_RUN_HOOKS
  ].freeze

  def setup
    @tmp_dir = Dir.mktmpdir("kilim-audit-test-")
    @data_dir = File.join(@tmp_dir, "data")
    @repo_dir = File.join(@tmp_dir, "sample_repo")
    FileUtils.mkdir_p(@repo_dir)
    init_temp_git_repo(@repo_dir)

    @prev_env = ISOLATED_ENV_KEYS.to_h { |key| [key, ENV[key]] }
    @prev_locale = Thread.current[:klim_locale]
    ENV["AUDIT_DATA_DIR"] = @data_dir
    ENV["KLIM_DATA_DIR"] = @data_dir
    ENV["KLIM_NO_UPDATE_CHECK"] = "1"
    ENV.delete("KLIM_LANG")
    ENV.delete("AUDIT_DRY_RUN")
    ENV.delete("KLIM_INLINE_REPORT_MAX_BYTES")
    ENV.delete("KLIM_DRAFT_TIMEOUT_SEC")
    ENV.delete("KLIM_HANDOFF_DATA_MAX_BYTES")
    ENV.delete("KLIM_FETCH_BEFORE_RUN")
    ENV.delete("KLIM_REQUIRE_CLEAN_REPO")
    ENV.delete("KLIM_AUTOCOMMIT")
    ENV.delete("KLIM_RUN_HOOKS")
    @probe_app = nil
    Thread.current[:klim_locale] = nil
    @config = AuditManager::Config.new(data_dir: @data_dir)
    @config.bootstrap!

    # Unsafe requests must carry a trusted Origin now that CSRF validation
    # fails closed; drive web tests as a same-origin browser would.
    header "Origin", "http://127.0.0.1"
  end

  def teardown
    ISOLATED_ENV_KEYS.each do |key|
      @prev_env[key].nil? ? ENV.delete(key) : ENV[key] = @prev_env[key]
    end
    Thread.current[:klim_locale] = @prev_locale
    @probe_app = nil
    FileUtils.rm_rf(@tmp_dir)
  end

  # Reconstructs the dashboard JavaScript source from the ordered script tags
  # in views/layout.erb so behavior tests exercise the real shipped modules.
  # Each shipped module is wrapped in its own strict-mode IIFE with explicit
  # window.KlimUI exports; flattening those boundaries into one IIFE lets the
  # Node harnesses evaluate ordered snippets with the original helper names.
  def app_js_source
    layout = File.read(File.expand_path("../views/layout.erb", __dir__))
    paths = layout.scan(%r{<script src="(/(?:js/[^"]+|app)\.js)" defer></script>}).flatten
    raise "no dashboard scripts declared in layout.erb" if paths.empty?

    namespace_wiring = /\A  (?:var KlimUI = window\.KlimUI \|\| \(window\.KlimUI = \{\}\);|var (?:t|clearFieldValidity|checkScriptSyntax|bindAiDraft) = KlimUI\.\w+;|KlimUI\.\w+ = \w+;)\n/
    body = paths.map do |path|
      content = File.read(File.expand_path("../public#{path}", __dir__))
      content = content.sub(/\A\(function \(\) \{\n  "use strict";\n\n/, "").sub(/\}\)\(\);\s*\z/, "")
      content = content.lines.grep_v(namespace_wiring).join
      content.gsub("window.KlimUI.", "")
    end
    "(function () {\n  \"use strict\";\n\n" + body.join + "})();\n"
  end

  # Concatenates the stylesheets imported by public/style.css in cascade order.
  def style_css_source
    index = File.read(File.expand_path("../public/style.css", __dir__))
    imports = index.scan(/@import\s+"([^"]+)";/).flatten
    raise "no stylesheets imported by public/style.css" if imports.empty?

    imports.map { |rel| File.read(File.expand_path("../public/#{rel}", __dir__)) }.join
  end

  private

  def create_sample_job(id = "sample-local-audit", repo_dir: @repo_dir)
    AuditManager::JobStore.new(@config).save({
                                               "id" => id,
                                               "name" => "Sample Local Repo Audit",
                                               "enabled" => true,
                                               "repo_dir" => repo_dir,
                                               "source_type" => "prompt",
                                               "agent_type" => "agy",
                                               "audit_prompt" => "Perform a read-only audit on this repository.",
                                               "timeout_sec" => 300,
                                               "cron_expr" => "0 2 * * *"
                                             })
  end

  def run_cli(argv)
    out = StringIO.new
    err = StringIO.new
    code = AuditManager::CLI.new(argv, config: @config, stdout: out, stderr: err).run
    [code, out.string, err.string]
  end

  def init_temp_git_repo(dir)
    # Host git config (commit.gpgsign, global core.hooksPath, ...) must never
    # break fixture commits. Isolate system/global config and point hooks at an
    # empty directory inside .git/ (no /dev/null so this works on Windows).
    git_env = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(dir, ".empty-gitconfig"),
      "GIT_AUTHOR_NAME" => "Test User",
      "GIT_AUTHOR_EMAIL" => "test@example.local",
      "GIT_COMMITTER_NAME" => "Test User",
      "GIT_COMMITTER_EMAIL" => "test@example.local"
    }
    git = lambda do |*args|
      out, err, status = Open3.capture3(git_env, "git", *args, chdir: dir)
      raise "fixture git #{args.join(" ")} failed in #{dir}: #{err.strip}" unless status.success?

      out
    end

    hooks_dir = File.join(dir, ".git", "inert-hooks")
    git.call("init")
    FileUtils.mkdir_p(hooks_dir)
    inert_flags = ["-c", "commit.gpgSign=false", "-c", "core.hooksPath=#{File.expand_path(hooks_dir)}"]
    git.call(*inert_flags, "config", "user.email", "test@example.local")
    git.call(*inert_flags, "config", "user.name", "Test User")
    File.write(File.join(dir, "README.md"), "# Temp Repo\n")
    git.call(*inert_flags, "add", "README.md")
    git.call(*inert_flags, "commit", "-m", "Initial commit")
  end
end
