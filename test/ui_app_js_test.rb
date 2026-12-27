# frozen_string_literal: true

require_relative "test_helper"

class UiAppJsTest < AuditManagerTestCase
  def test_layout_loads_all_shipped_js_modules_in_order
    layout = File.read(File.expand_path("../views/layout.erb", __dir__))
    scripts = layout.scan(%r{<script src="(/(?:js/[^"]+|app)\.js)" defer></script>}).flatten
    shipped = Dir.glob(File.expand_path("../public/js/*.js", __dir__)).map { |p| "/js/#{File.basename(p)}" }

    assert_equal shipped.sort, scripts.select { |src| src.start_with?("/js/") }.sort,
                 "layout must declare every shipped JS module exactly once"
    assert_equal "/app.js", scripts.last, "bootstrap script must load after all modules"
    assert_equal 0, scripts.index("/js/core.js"), "core helpers must load first"
    scripts.each do |src|
      content = File.read(File.expand_path("../public#{src}", __dir__))
      assert_match(/\A\(function \(\) \{\n  "use strict";\n\n/, content,
                   "#{src} must isolate declarations in a strict-mode IIFE")
      assert_match(/\}\)\(\);\s*\z/, content, "#{src} must close its module IIFE")
    end
  end

  def test_js_modules_do_not_leak_globals_and_bootstrap_uses_namespace
    skip "node is required to test public/js module isolation" unless host_tool_available?("node")

    layout = File.read(File.expand_path("../views/layout.erb", __dir__))
    scripts = layout.scan(%r{<script src="(/(?:js/[^"]+|app)\.js)" defer></script>}).flatten
    expected = %w[
      t clearFieldValidity checkScriptSyntax bindAiDraft formatTimestamps
      initAlerts initCopyButtons initDirtyForms initSubmitFeedback initCodeTextareas
      initLivePolling initTurkishValidation initConfirmForms initPrintButtons
      initLogs initReportsBulkActions initLogAutoRefresh initJobGroups
      initJobForm initPromptForm initScriptForm initChainForm initNavToggle
    ]

    harness = <<~JS
      var fs = require("fs");
      var vm = require("vm");
      var root = process.argv[2];
      var scripts = JSON.parse(process.argv[3]);
      var expected = JSON.parse(process.argv[4]);
      var domReady = null;
      global.setInterval = function () {};
      global.window = global;
      global.document = {
        addEventListener: function (type, fn) { if (type === "DOMContentLoaded") domReady = fn; },
        documentElement: { classList: { add: function () {} }, getAttribute: function () { return null; } },
        getElementById: function () { return null; },
        querySelector: function () { return null; },
        querySelectorAll: function () { return []; }
      };
      scripts.forEach(function (src) {
        vm.runInThisContext(fs.readFileSync(root + "/public" + src, "utf8"), { filename: src });
      });
      var leaked = expected.filter(function (name) {
        return Object.prototype.hasOwnProperty.call(global, name);
      });
      var exported = expected.filter(function (name) {
        return typeof global.KlimUI[name] === "function";
      });
      var called = [];
      expected.forEach(function (name) {
        global.KlimUI[name] = function () { called.push(name); };
      });
      domReady();
      process.stdout.write(JSON.stringify({ leaked: leaked, exported: exported, called: called }));
    JS

    root = File.expand_path("..", __dir__)
    expected_calls = %w[
      initNavToggle formatTimestamps initAlerts initCopyButtons initDirtyForms initSubmitFeedback
      initCodeTextareas initLivePolling initTurkishValidation initConfirmForms initPrintButtons
      initLogs initReportsBulkActions initLogAutoRefresh initJobGroups initJobForm initPromptForm
      initScriptForm initChainForm
    ]
    Dir.mktmpdir("klim-js-isolation-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, harness)
      out, err, status = Open3.capture3("node", harness_path, root, JSON.generate(scripts), JSON.generate(expected))
      assert_predicate status, :success?, "node isolation harness failed: #{err}"
      result = JSON.parse(out)
      assert_empty result["leaked"], "module declarations must not leak into global scope"
      assert_equal expected.sort, result["exported"].sort, "every shared helper must be exported on window.KlimUI"
      assert_equal expected_calls, result["called"], "bootstrap must invoke all initializers in order"
    end
  end

  def test_app_js_job_creation_flows_send_consent_and_seed_clone_slug
    skip "node is required to test public/app.js" unless host_tool_available?("node")

    app_js = app_js_source
    validity_start = app_js.index("  function clearFieldValidity(field, notify) {")
    validity_end = app_js.index("  // 1. Format <time data-iso=", validity_start)
    slug_start = app_js.index("    // Auto-slug: name -> id while creating")
    slug_end = app_js.index("    var agentTypeSel = document.getElementById(\"agent_type\");")
    create_start = app_js.index("    function createSuggestedJobs() {")
    create_end = app_js.index("    // Delegation covers rows cloned from the template")
    assert validity_start && validity_end && validity_start < validity_end, "clearFieldValidity not found"
    assert slug_start && slug_end && slug_start < slug_end, "auto-slug block not found"
    assert create_start && create_end && create_start < create_end, "createSuggestedJobs block not found"

    validity_code = app_js[validity_start...validity_end]
    slug_code = app_js[slug_start...slug_end]
    create_code = app_js[create_start...create_end]

    Dir.mktmpdir("klim-js-job-flows-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, <<~JS)
        var validityCode = process.argv[2];
        var slugCode = process.argv[3];
        var createCode = process.argv[4];
        var mode = process.argv[5];
        var captured = { options: [], steps: null, body: null, status: null, statusClass: null };

        global.Event = function (type) { this.type = type; };
        eval(validityCode);

        function makeField(id, value) {
          return {
            id: id, value: value, readOnly: false, checked: false,
            customValidity: "not-cleared", listeners: {},
            setCustomValidity: function (msg) { this.customValidity = msg; },
            addEventListener: function (event, fn) { this.listeners[event] = fn; },
            dispatchEvent: function (e) {
              if (this.listeners[e.type]) this.listeners[e.type](e);
              return true;
            }
          };
        }

        var nameInput = makeField("name", "My Job (Copy)");
        var idInput = makeField("id", "");
        var form = { getAttribute: function () { return "true"; } };
        global.document = { getElementById: function (id) {
          if (id === "name") return nameInput;
          if (id === "id") return idInput;
          return null;
        } };
        global.window = { klimSlugify: function (text) {
          return String(text || "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
        } };
        var idFromAi = false;
        eval(slugCode);

        if (mode === "slug") {
          var seeded = { id: idInput.value, validity: idInput.customValidity,
                         listeners: Object.keys(idInput.listeners) };
          // Subsequent name edits must keep updating the auto-generated slug.
          nameInput.value = "My Job";
          nameInput.dispatchEvent(new Event("input"));
          seeded.afterNameEdit = idInput.value;
          // A deliberate edit to the id must stop auto-slug updates.
          idInput.value = "custom-id";
          idInput.dispatchEvent(new Event("input"));
          nameInput.value = "Another Job";
          nameInput.dispatchEvent(new Event("input"));
          seeded.afterManualId = idInput.value;
          process.stdout.write(JSON.stringify(seeded));
        } else {
          var panel = { getAttribute: function () { return "Created jobs: %{jobs}"; } };
          var btn = { textContent: "Create jobs", disabled: false };
          var box = { hidden: false };
          var statusEl = { hidden: true, className: "", textContent: "" };
          global.document = { getElementById: function (id) {
            return { "ai-draft-panel": panel, "ai-draft-status": statusEl,
                     "ai-create-jobs-btn": btn, "ai-draft-suggested": box }[id] || null;
          } };
          var pendingSuggestedJobs = [{ id: "suggested-write", workspace_mode: "worktree_write" }];
          var pendingPlannedSteps = ["suggested-write"];
          global.appendJobOption = function (job) { captured.options.push(job.id); };
          global.setSteps = function (steps) { captured.steps = steps; };
          global.fetch = function (url, opts) {
            captured.body = JSON.parse(opts.body);
            var payload = mode === "partial"
              ? { ok: false, created: [{ id: "saved-one" }], errors: ["one failed"] }
              : { ok: true, created: [{ id: "suggested-write" }], errors: [] };
            return Promise.resolve({ ok: mode !== "partial", json: function () { return Promise.resolve(payload); } });
          };
          eval(createCode);
          process.on("exit", function () {
            captured.status = statusEl.textContent;
            captured.statusClass = statusEl.className;
            process.stdout.write(JSON.stringify(captured));
          });
          // Trigger via the delegation-free binding installed below.
          triggerCreate();
        }

        function triggerCreate() {
          // The eval'd function declaration is visible in this scope.
          createSuggestedJobs();
        }
      JS
      slug_out, slug_err, slug_status = Open3.capture3("node", harness_path, validity_code, slug_code, create_code, "slug")
      assert_predicate slug_status, :success?, "node harness failed: #{slug_err}"
      slug_result = JSON.parse(slug_out)
      assert_equal "my-job-copy", slug_result["id"]
      assert_equal "", slug_result["validity"], "seeding a clone slug must clear custom validity"
      assert_includes slug_result["listeners"], "input"
      assert_equal "my-job", slug_result["afterNameEdit"], "auto-slug must keep following name edits"
      assert_equal "custom-id", slug_result["afterManualId"], "manual id edits must stop auto-slug"

      %w[success partial].each do |mode|
        out, err, status = Open3.capture3("node", harness_path, validity_code, slug_code, create_code, mode)
        assert_predicate status, :success?, "node harness failed: #{err}"
        result = JSON.parse(out)
        assert_equal "1", result["body"]["confirm_workspace_mode"], mode
        suggested_ids = result["body"]["jobs"].map { |job| job["id"] }
        assert_equal ["suggested-write"], suggested_ids
        if mode == "success"
          assert_equal ["suggested-write"], result["options"]
          assert_equal ["suggested-write"], result["steps"]
          assert_includes result["status"], "suggested-write"
        else
          assert_equal ["saved-one"], result["options"], "partial successes must be adopted"
          assert_equal ["suggested-write"], result["steps"]
          assert_includes result["status"], "one failed"
          assert_includes result["status"], "saved-one"
          assert_includes result["statusClass"], "error"
        end
      end
    end
  end

  def test_app_js_prompt_slug_consent_validity_and_dynamic_step_validation
    app_js = app_js_source
    slice = lambda do |start_marker, end_marker, start_from = 0|
      from = app_js.index(start_marker, start_from)
      to = app_js.index(end_marker, from)
      assert from && to && from < to, "app.js snippet not found: #{start_marker}"
      app_js[from...to]
    end

    validity_code = slice.call("  function clearFieldValidity(field, notify) {", "  // 1. Format <time data-iso=")
    turkish_code = slice.call("  // 8. Turkish native validation messages", "  // 9. Confirm dialogs")
    consent_code = slice.call("    function syncWorkspaceConsent(userChanged) {", "    var wsModeSel = document.getElementById(\"workspace_mode\");")
    prompt_slug_code = slice.call("  // 13. Prompt form: title -> id slug while creating, AI draft fill.", "  // 14. Script form: templates, bash syntax check, AI draft fill.")

    harness = <<~JS
      var validityCode = process.argv[2];
      var turkishCode = process.argv[3];
      var consentCode = process.argv[4];
      var promptSlugCode = process.argv[5];
      var mode = process.argv[6];
      global.Event = function (type) { this.type = type; };
      eval(validityCode);

      function makeField(id, value) {
        return {
          id: id, value: value, readOnly: false, checked: false, required: false,
          customValidity: "stale-error", listeners: {},
          setCustomValidity: function (msg) { this.customValidity = msg; },
          addEventListener: function (event, fn) { this.listeners[event] = fn; },
          dispatchEvent: function (e) {
            if (this.listeners[e.type]) this.listeners[e.type](e);
            return true;
          },
          getAttribute: function (name) { return this.attrs ? this.attrs[name] : null; }
        };
      }

      if (mode === "prompt-slug") {
        var titleInput = makeField("title", "My Prompt");
        var idInput = makeField("id", "");
        var form = { getAttribute: function () { return "true"; } };
        global.document = { getElementById: function (id) {
          return { "prompt-form": form, "title": titleInput, "id": idInput }[id] || null;
        } };
        global.window = { klimSlugify: function (text) {
          return String(text || "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
        } };
        var idFromAi = false;
        global.bindAiDraft = function () {};
        eval(promptSlugCode);
        initPromptForm();
        titleInput.dispatchEvent(new Event("input"));
        var first = { id: idInput.value, validity: idInput.customValidity };
        titleInput.value = "Second Title";
        titleInput.dispatchEvent(new Event("input"));
        first.afterEdit = idInput.value;
        process.stdout.write(JSON.stringify(first));
      } else if (mode === "consent") {
        var wsEl = makeField("workspace_mode", "read_only");
        var box = { hidden: false, classList: { toggle: function () {} },
                    attrs: { "data-msg-write": "Write warning", "data-label-write": "I agree" },
                    getAttribute: function (name) { return this.attrs[name] || ""; } };
        var textEl = { textContent: "" };
        var labelEl = { textContent: "" };
        var checkEl = makeField("confirm_workspace_mode", "");
        global.document = { getElementById: function (id) {
          return { "workspace_mode": wsEl, "workspace-consent-box": box,
                   "workspace-consent-text": textEl, "workspace-consent-label": labelEl,
                   "confirm_workspace_mode": checkEl }[id] || null;
        } };
        var WORKSPACE_RANK = { read_only: 0, worktree_write: 1, worktree_autonomous: 2 };
        eval(consentCode);
        syncWorkspaceConsent(false);
        var readOnly = { validity: checkEl.customValidity, hidden: box.hidden, required: checkEl.required };
        checkEl.customValidity = "stale-error";
        wsEl.value = "worktree_write";
        syncWorkspaceConsent(true);
        readOnly.writeValidity = checkEl.customValidity;
        readOnly.writeRequired = checkEl.required;
        process.stdout.write(JSON.stringify(readOnly));
      } else {
        var listeners = {};
        global.document = {
          addEventListener: function (event, fn) { listeners[event] = fn; }
        };
        function t(key) { return key === "ui.js.validation_value_missing" ? "Lütfen bu alanı doldurun." : key; }
        eval(turkishCode);
        initTurkishValidation();
        var dynamicSelect = makeField("chain-step-select-1", "");
        dynamicSelect.validity = { valueMissing: true };
        listeners.invalid({ target: dynamicSelect });
        var invalidMsg = dynamicSelect.customValidity;
        listeners.input({ target: dynamicSelect });
        process.stdout.write(JSON.stringify({
          listeners: Object.keys(listeners),
          invalidMsg: invalidMsg,
          afterInput: dynamicSelect.customValidity
        }));
      }
    JS

    prompt = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "prompt-slug")
    assert_equal "my-prompt", prompt["id"]
    assert_equal "", prompt["validity"]
    assert_equal "second-title", prompt["afterEdit"], "prompt auto-slug must keep following title edits"

    consent = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "consent")
    assert_equal "", consent["validity"], "switching to read_only must clear stale custom validity"
    assert_equal true, consent["hidden"]
    assert_equal false, consent["required"]
    assert_equal "", consent["writeValidity"], "switching to a consent mode must clear stale validity too"
    assert_equal true, consent["writeRequired"]

    dynamic = run_node_harness(harness, validity_code, turkish_code, consent_code, prompt_slug_code, "dynamic-validation")
    assert_includes dynamic["listeners"], "invalid"
    assert_equal "Lütfen bu alanı doldurun.", dynamic["invalidMsg"], "cloned chain-step selects must get localized invalid messages"
    assert_equal "", dynamic["afterInput"]
  end

  def test_app_js_polling_baseline_and_repo_inspect_errors
    app_js = app_js_source
    slice = lambda do |start_marker, end_marker|
      from = app_js.index(start_marker)
      to = app_js.index(end_marker, from)
      assert from && to && from < to, "app.js snippet not found: #{start_marker}"
      app_js[from...to]
    end

    poll_code = slice.call("  // 7. Adaptive live polling on the dashboard.", "  // 8. Turkish native validation messages")
    inspect_code = slice.call("    function inspectRepo() {", "    function pickLocalRepo() {")

    harness = <<~JS
      var pollCode = process.argv[2];
      var inspectCode = process.argv[3];
      var mode = process.argv[4];
      var state = JSON.parse(process.argv[5]);
      var origSetTimeout = global.setTimeout;
      var captured = { reloaded: false, delays: [] };

      if (mode.indexOf("poll-") === 0) {
        var page = mode === "poll-report-page" ? "reports" : "dashboard";
        global.document = {
          body: { dataset: { page: page } },
          hidden: false,
          activeElement: null,
          querySelector: function (sel) {
            if (mode === "poll-dialog-open" && sel === "dialog[open]") return {};
            return mode === "poll-report-page" && sel === 'form[action="/jobs/run-all"]' ? {} : null;
          },
          getElementById: function (id) {
            if (mode === "poll-report-page" && id === "dashboard-runs") return {};
            if (id === "dashboard-poll-state") return {
              getAttribute: function (name) {
                var key = name.replace(/^data-/, "");
                return state.rendered[key] === undefined ? null : String(state.rendered[key]);
              }
            };
            return null;
          }
        };
        global.window = { location: { reload: function () { captured.reloaded = true; } } };
        global.fetch = function () {
          return Promise.resolve({ ok: true, json: function () { return Promise.resolve(state.api); } });
        };
        global.setTimeout = function (fn, delay) {
          captured.delays.push(delay);
          captured.next = fn;
          return 1;
        };
        global.clearTimeout = function () {};
        eval(pollCode);
        initLivePolling();
        if (captured.next) captured.next();
        origSetTimeout(function () {
          global.setTimeout = origSetTimeout;
          process.stdout.write(JSON.stringify(captured));
        }, 0);
      } else {
        var el = { className: "", textContent: "" };
        var i18n = {
          enterDir: "Enter a dir", checkingRepo: "Checking",
          dirMissing: "Directory not found: ", notGitRepo: "Not git",
          repoOk: "Repo OK", branch: "branch", tree: "tree",
          dirty: "dirty", clean: "clean",
          repoReqFail: "Repository verification request failed."
        };
        global.document = { getElementById: function (id) {
          if (id === "repo_dir") return { value: "/some/path" };
          if (id === "repo-status") return el;
          return null;
        } };
        global.fetch = function () {
          return Promise.resolve({ ok: mode !== "forbidden", json: function () { return Promise.resolve(state.api); } });
        };
        eval(inspectCode);
        inspectRepo();
        origSetTimeout(function () {
          process.stdout.write(JSON.stringify({ className: el.className, textContent: el.textContent }));
        }, 0);
      }
    JS

    rendered = { "total-runs" => 5, "running-ids" => "job-a", "last-run-at" => "2026-01-01T00:00:00Z" }
    unchanged_state = { "rendered" => rendered, "api" => { "total_runs" => 5, "running_job_ids" => ["job-a"], "last_run_at" => "2026-01-01T00:00:00Z" } }
    unchanged = run_node_harness(harness, poll_code, inspect_code, "poll-unchanged", JSON.generate(unchanged_state))
    assert_equal false, unchanged["reloaded"], "unchanged status must not reload"
    assert_equal [3000, 3000], unchanged["delays"]

    changed_state = { "rendered" => rendered, "api" => { "total_runs" => 6, "running_job_ids" => [], "last_run_at" => "2026-01-01T00:00:03Z" } }
    changed = run_node_harness(harness, poll_code, inspect_code, "poll-changed", JSON.generate(changed_state))
    assert_equal true, changed["reloaded"], "a run completing before the first poll must trigger reload"

    report_page = run_node_harness(harness, poll_code, inspect_code, "poll-report-page", JSON.generate(changed_state))
    assert_equal false, report_page["reloaded"], "report pages must not poll even if spoofed DOM elements exist"
    assert_empty report_page["delays"]

    dialog_open = run_node_harness(harness, poll_code, inspect_code, "poll-dialog-open", JSON.generate(changed_state))
    assert_equal false, dialog_open["reloaded"], "an open dialog must not be reloaded away by live polling"
    assert_equal [3000, 3000], dialog_open["delays"]

    forbidden_state = { "api" => { "ok" => false, "error" => "Path is not a configured local repository." } }
    forbidden = run_node_harness(harness, poll_code, inspect_code, "forbidden", JSON.generate(forbidden_state))
    assert_equal "helper-status text-err", forbidden["className"]
    assert_equal "Path is not a configured local repository.", forbidden["textContent"]

    missing = run_node_harness(harness, poll_code, inspect_code, "missing", JSON.generate({ "api" => { "exists" => false } }))
    assert_equal "helper-status text-err", missing["className"]
    assert_equal "Directory not found: /some/path", missing["textContent"]
    refute_includes missing["textContent"], "undefined"

    ok_state = { "api" => { "exists" => true, "is_git_repo" => true, "branch" => "main", "commit" => { "hash" => "abc123" }, "dirty_tree" => false } }
    ok = run_node_harness(harness, poll_code, inspect_code, "ok", JSON.generate(ok_state))
    assert_equal "helper-status text-ok", ok["className"]
    assert_includes ok["textContent"], "Repo OK"
  end

  def test_render_suggested_jobs_displays_workspace_mode_and_implications
    skip "node is required to test public/app.js" unless host_tool_available?("node")

    app_js = app_js_source
    render_start = app_js.index("    function renderSuggestedJobs(jobs, plannedSteps) {")
    render_end = app_js.index("    function createSuggestedJobs() {")
    assert render_start && render_end && render_start < render_end, "renderSuggestedJobs block not found"
    render_code = app_js[render_start...render_end]

    jobs = [
      { "id" => "ro-job", "name" => "Read job", "agent_type" => "claude", "workspace_mode" => "read_only" },
      { "id" => "write-job", "name" => "Write job", "agent_type" => "codex", "workspace_mode" => "worktree_write" },
      { "id" => "auto-job", "name" => "Auto job", "agent_type" => "agy", "workspace_mode" => "worktree_autonomous" },
      { "id" => "weird-job", "name" => "Weird job", "agent_type" => "gemini", "workspace_mode" => "bogus_mode" }
    ]

    Dir.mktmpdir("klim-js-suggested-jobs-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, <<~JS)
        var renderCode = process.argv[2];
        var jobs = JSON.parse(process.argv[3]);
        var labels = {
          "ui.js.suggested_mode_read_only": "Read-only",
          "ui.js.suggested_mode_worktree_write": "Worktree write",
          "ui.js.suggested_mode_worktree_autonomous": "Autonomous",
          "ui.js.suggested_mode_hint_worktree_write": "WRITE IMPLICATION",
          "ui.js.suggested_mode_hint_worktree_autonomous": "AUTONOMOUS IMPLICATION"
        };
        var requestedKeys = [];
        function t(key) { requestedKeys.push(key); return labels[key] || key; }

        function makeEl() {
          return {
            className: "", textContent: "", hidden: false, children: [],
            appendChild: function (child) { this.children.push(child); }
          };
        }
        var list = makeEl();
        var box = makeEl();
        global.document = {
          createElement: function () { return makeEl(); },
          getElementById: function (id) {
            return { "ai-draft-suggested": box, "ai-draft-suggested-list": list }[id] || null;
          }
        };
        var pendingSuggestedJobs = null;
        var pendingPlannedSteps = null;
        eval(renderCode);
        renderSuggestedJobs(jobs, []);

        function texts(el) { return [el.textContent].concat(el.children.map(texts)); }
        function classes(el) { return [el.className].concat(el.children.map(classes)); }
        process.stdout.write(JSON.stringify({
          boxHidden: box.hidden,
          requestedKeys: requestedKeys,
          items: list.children.map(function (item) {
            return { texts: texts(item), classes: classes(item) };
          })
        }));
      JS
      out, err, status = Open3.capture3("node", harness_path, render_code, JSON.generate(jobs))
      assert_predicate status, :success?, "node harness failed: #{err}"
      result = JSON.parse(out)

      refute result["boxHidden"]
      assert_equal 4, result["items"].length
      items = result["items"]
      texts = items.map { |item| item["texts"].flatten.join(" ") }
      classes = items.map { |item| item["classes"].flatten }

      assert_includes texts[0], "Read-only"
      refute_includes texts[0], "WRITE IMPLICATION"
      assert_includes classes[0], "badge badge-neutral"

      assert_includes texts[1], "Worktree write"
      assert_includes texts[1], "WRITE IMPLICATION"
      assert_includes classes[1], "badge badge-warn"

      assert_includes texts[2], "Autonomous"
      assert_includes texts[2], "AUTONOMOUS IMPLICATION"

      assert_includes texts[3], "Read-only", "unknown modes must fall back to read-only"
      refute_includes texts[3], "WRITE IMPLICATION"
      refute_includes texts[3], "bogus_mode"
      refute_includes classes[3].join(" "), "bogus_mode"

      assert_includes result["requestedKeys"], "ui.js.suggested_mode_worktree_write"
      assert_includes result["requestedKeys"], "ui.js.suggested_mode_hint_worktree_write"
    end
  end

  def test_js_t_resolves_leaf_bridge_keys_for_turkish
    # The bridge uses leaf keys (poll_pause); t() must strip the ui.js. prefix
    # and read them, not just the fully-qualified keys in its built-in dict.
    bridge = { "en" => { "poll_pause" => "Pause" }, "tr" => { "poll_pause" => "Duraklat" } }
    assert_equal "Duraklat", run_app_js_t("tr", bridge, "ui.js.poll_pause")
    assert_equal "Pause", run_app_js_t("en", bridge, "ui.js.poll_pause")
  end

  def test_renumber_always_assigns_select_id_without_placeholder_guard
    app_js = app_js_source
    refute_match(/indexOf\("__INDEX__"\)/, app_js, "renumber must not guard id assignment on the template placeholder")
    assert_includes app_js, 'sel.id = "chain-step-select-" + idx;'
  end

  def test_relative_timestamps_use_localized_strings_and_keep_iso_title
    app_js = app_js_source
    t_code = app_js[/  var i18nBridgeCache = .*?\n  function t\(key, vars\) \{.*?\n  \}\n/m]
    format_code = app_js[%r{  // 1\. Format <time data-iso=.*?\n  \}\n}m]
    assert t_code && format_code, "timestamp formatting snippets not found"

    bridge = AuditManager::I18n.translations.transform_values { |v| v.dig("ui", "js") || {} }
    harness = <<~JS
      var tCode = process.argv[2];
      var formatCode = process.argv[3];
      var locale = process.argv[4];
      var bridge = process.argv[5];
      var RealDate = Date;
      var nowMs = RealDate.parse("2026-12-24T12:00:00Z");
      global.Date = function (value) { return arguments.length ? new RealDate(value) : new RealDate(nowMs); };
      global.Date.now = function () { return nowMs; };
      global.Date.parse = RealDate.parse;
      global.document = {
        documentElement: {
          lang: locale,
          getAttribute: function (name) {
            if (name === "data-locale") return locale;
            if (name === "data-intl-locale") return locale === "tr" ? "tr-TR" : "en-US";
            if (name === "data-i18n") return bridge;
            return null;
          }
        },
        querySelectorAll: function () { return nodes; }
      };
      function makeTime(iso, title) {
        return { attrs: { "data-iso": iso, title: title || iso }, textContent: iso,
          getAttribute: function (k) { return this.attrs[k] || null; },
          setAttribute: function (k, v) { this.attrs[k] = v; } };
      }
      var nodes = [
        makeTime("2026-12-24T12:00:00Z"),
        makeTime("2026-12-24T11:58:00Z"),
        makeTime("2026-12-24T10:00:00Z"),
        makeTime("2026-12-22T12:00:00Z"),
        makeTime("2020-01-01T00:00:00Z"),
        makeTime("2026-12-24T12:00:30Z"),
        makeTime("2026-12-24T12:02:00Z")
      ];
      eval(tCode);
      eval(formatCode);
      formatTimestamps();
      process.stdout.write(JSON.stringify({
        texts: nodes.map(function (n) { return n.textContent; }),
        titles: nodes.map(function (n) { return n.getAttribute("title"); })
      }));
    JS
    en = run_node_harness(harness, t_code, format_code, "en", JSON.generate(bridge))
    assert_equal ["just now", "2m ago", "2h ago", "2d ago"], en["texts"][0, 4]
    refute_match(/ago/, en["texts"][4], "older timestamps must fall back to absolute formatting")
    assert_equal ["2026-12-24T12:00:00Z", "2026-12-24T11:58:00Z", "2026-12-24T10:00:00Z"], en["titles"][0, 3]
    assert_equal "just now", en["texts"][5], "small future timestamps (clock skew) must read as just now"
    refute_match(/ago|just now/, en["texts"][6], "large future timestamps must fall back to absolute formatting")

    tr = run_node_harness(harness, t_code, format_code, "tr", JSON.generate(bridge))
    assert_equal ["az önce", "2 dk önce", "2 saat önce", "2 gün önce"], tr["texts"][0, 4]
    assert_equal "2020-01-01T00:00:00Z", tr["titles"][4]
    assert_equal "az önce", tr["texts"][5]
  end

  def test_confirm_dialog_handles_cancel_escape_accept_and_fallback
    app_js = app_js_source
    confirm_start = app_js.index("  // 9. Confirm dialogs:")
    confirm_end = app_js.index("  // 10. Print buttons", confirm_start)
    confirm_code = confirm_start && confirm_end ? app_js[confirm_start...confirm_end] : nil
    assert confirm_code, "confirm dialog snippet not found"

    harness = <<~JS
      var confirmCode = process.argv[2];
      var mode = process.argv[3];
      var listeners = {};
      var dialogListeners = {};
      var captured = { prevented: [], submitted: 0, message: null, focused: [], dialogOpen: false, confirms: 0 };
      var trigger = { focus: function () { captured.focused.push("trigger"); } };
      var btnListeners = {};
      var cancelBtn = { focus: function () { captured.focused.push("cancel"); },
        addEventListener: function (type, fn) { btnListeners["cancel-" + type] = fn; },
        click: function () { btnListeners["cancel-click"](); } };
      var acceptBtn = { addEventListener: function (type, fn) { btnListeners["accept-" + type] = fn; },
        click: function () { btnListeners["accept-click"](); } };
      var dialog = mode === "no-dialog" ? null : {
        open: false,
        showModal: function () { this.open = true; captured.dialogOpen = true; },
        close: function () { this.open = false; },
        addEventListener: function (type, fn) { dialogListeners[type] = fn; },
        querySelector: function (sel) { return sel.indexOf("cancel") >= 0 ? cancelBtn : acceptBtn; },
        getBoundingClientRect: function () { return { left: 100, right: 540, top: 80, bottom: 400 }; }
      };
      var messageEl = { textContent: "" };
      var form = {
        hasAttribute: function (name) { return name === "data-confirm"; },
        getAttribute: function () { return "Delete job 'Demo'?"; },
        querySelector: function () { return trigger; },
        requestSubmit: function () { captured.submitted += 1; submit(); }
      };
      global.document = {
        getElementById: function (id) {
          if (id === "confirm-dialog") return dialog;
          if (id === "confirm-dialog-message") return messageEl;
          return null;
        },
        addEventListener: function (type, fn) { listeners[type] = fn; }
      };
      global.window = { confirm: function () { captured.confirms += 1; return mode === "fallback-accept"; } };
      global.setTimeout = function (fn) { fn(); };
      eval(confirmCode);
      initConfirmForms();

      function submit() {
        var e = { target: form, submitter: trigger, prevented: false,
          preventDefault: function () { this.prevented = true; } };
        listeners.submit(e);
        captured.prevented.push(e.prevented);
      }
      submit();
      captured.message = messageEl.textContent;
      if (mode === "cancel" && dialog) cancelBtn.click();
      if (mode === "escape" && dialog) dialogListeners.cancel({ preventDefault: function () {} });
      if (mode === "accept" && dialog) {
        captured.openAfterShow = dialog.open;
        acceptBtn.click();
        captured.openAfterAccept = dialog.open;
      }
      if (mode === "backdrop" && dialog) dialogListeners.click({ target: dialog, clientX: 10, clientY: 10 });
      if (mode === "padding" && dialog) dialogListeners.click({ target: dialog, clientX: 110, clientY: 90 });
      captured.openAfterMode = dialog ? dialog.open : null;
      process.stdout.write(JSON.stringify(captured));
    JS
    cancel = run_node_harness(harness, confirm_code, "cancel")
    assert_equal [true], cancel["prevented"]
    assert_equal "Delete job 'Demo'?", cancel["message"]
    assert_equal true, cancel["dialogOpen"]
    assert_equal %w[cancel trigger], cancel["focused"], "cancel must focus cancel button then restore trigger focus"
    assert_equal 0, cancel["submitted"]

    escape = run_node_harness(harness, confirm_code, "escape")
    assert_equal [true], escape["prevented"]
    assert_equal %w[cancel trigger], escape["focused"]
    assert_equal 0, escape["submitted"]

    accept = run_node_harness(harness, confirm_code, "accept")
    assert_equal [true, false], accept["prevented"], "approved submit must pass through to submit feedback"
    assert_equal 1, accept["submitted"]

    fallback = run_node_harness(harness, confirm_code, "no-dialog")
    assert_equal [true], fallback["prevented"]
    assert_equal 1, fallback["confirms"]
    assert_equal 0, fallback["submitted"]

    backdrop = run_node_harness(harness, confirm_code, "backdrop")
    assert_equal false, backdrop["openAfterMode"], "clicking the backdrop must close the dialog"

    padding = run_node_harness(harness, confirm_code, "padding")
    assert_equal true, padding["openAfterMode"], "clicking dialog padding must not close the dialog"
  end

  def test_nav_toggle_updates_aria_expanded_and_closes_on_escape_or_link
    app_js = app_js_source
    nav_code = app_js[%r{  // 16\. Accessible collapsed navigation.*?\n  \}\n}m]
    assert nav_code, "nav toggle snippet not found"

    harness = <<~JS
      var navCode = process.argv[2];
      var listeners = {};
      var docListeners = {};
      var toggleAttrs = { "aria-expanded": "false" };
      var captured = { expanded: [], classes: [], focused: 0, mediaChange: null };
      var toggle = {
        getAttribute: function (k) { return toggleAttrs[k]; },
        setAttribute: function (k, v) { toggleAttrs[k] = v; captured.expanded.push(v); },
        addEventListener: function (type, fn) { listeners[type] = fn; },
        focus: function () { captured.focused += 1; }
      };
      var nav = {
        classList: { toggle: function (name, on) { captured.classes.push(on); } },
        addEventListener: function (type, fn) { listeners["nav-" + type] = fn; }
      };
      global.document = {
        getElementById: function (id) { return id === "nav-toggle" ? toggle : id === "main-nav" ? nav : null; },
        addEventListener: function (type, fn) { docListeners[type] = fn; }
      };
      var mqListeners = [];
      global.window = { matchMedia: function () { return {
        addEventListener: function (type, fn) { mqListeners.push(fn); }
      }; } };
      eval(navCode);
      initNavToggle();
      listeners.click();
      listeners["nav-click"]({ target: { closest: function () { return { tag: "A" }; } } });
      listeners.click();
      docListeners.keydown({ key: "Escape" });
      captured.finalExpanded = toggleAttrs["aria-expanded"];
      process.stdout.write(JSON.stringify(captured));
    JS
    result = run_node_harness(harness, nav_code)
    assert_equal %w[true false true false], result["expanded"]
    assert_equal [true, false, true, false], result["classes"]
    assert_equal "false", result["finalExpanded"]
    assert_equal 1, result["focused"], "Escape must restore focus to the toggle"
  end

  def test_nav_toggle_respects_open_dialog_and_restores_focus_on_desktop_resize
    app_js = app_js_source
    nav_code = app_js[%r{  // 16\. Accessible collapsed navigation.*?\n  \}\n}m]
    assert nav_code, "nav toggle snippet not found"

    harness = <<~JS
      var navCode = process.argv[2];
      var scenario = process.argv[3];
      var listeners = {};
      var docListeners = {};
      var mqListeners = [];
      var toggleAttrs = { "aria-expanded": "false" };
      var captured = { focused: [] };
      var toggle = {
        getAttribute: function (k) { return toggleAttrs[k]; },
        setAttribute: function (k, v) { toggleAttrs[k] = v; },
        addEventListener: function (type, fn) { listeners[type] = fn; },
        focus: function () { captured.focused.push("toggle"); }
      };
      var firstLink = { focus: function () { captured.focused.push("first-link"); } };
      var navLink = { focus: function () { captured.focused.push("nav-link"); } };
      var nav = {
        classList: { toggle: function () {} },
        addEventListener: function (type, fn) { listeners["nav-" + type] = fn; },
        contains: function (el) { return el === nav || el === navLink; },
        querySelector: function () { return firstLink; }
      };
      var doc = {
        activeElement: null,
        getElementById: function (id) { return id === "nav-toggle" ? toggle : id === "main-nav" ? nav : null; },
        addEventListener: function (type, fn) { docListeners[type] = fn; },
        querySelector: function (sel) {
          return scenario === "dialog-open" && sel === "dialog[open]" ? { open: true } : null;
        }
      };
      global.document = doc;
      global.window = { matchMedia: function () { return {
        addEventListener: function (type, fn) { mqListeners.push(fn); }
      }; } };
      eval(navCode);
      initNavToggle();
      listeners.click();
      if (scenario === "dialog-open") {
        docListeners.keydown({ key: "Escape" });
        captured.expanded = toggleAttrs["aria-expanded"];
      } else if (scenario === "resize-from-link") {
        doc.activeElement = navLink;
        mqListeners[0]({ matches: false });
        captured.expanded = toggleAttrs["aria-expanded"];
      } else if (scenario === "resize-from-toggle") {
        doc.activeElement = toggle;
        mqListeners[0]({ matches: false });
        captured.expanded = toggleAttrs["aria-expanded"];
      }
      process.stdout.write(JSON.stringify(captured));
    JS
    dialog_open = run_node_harness(harness, nav_code, "dialog-open")
    assert_equal "true", dialog_open["expanded"], "Escape must not collapse nav while a dialog is open"
    assert_equal [], dialog_open["focused"]

    from_link = run_node_harness(harness, nav_code, "resize-from-link")
    assert_equal "false", from_link["expanded"]
    assert_equal ["nav-link"], from_link["focused"], "desktop resize must keep focus on the focused nav link"

    from_toggle = run_node_harness(harness, nav_code, "resize-from-toggle")
    assert_equal "false", from_toggle["expanded"]
    assert_equal ["first-link"], from_toggle["focused"], "desktop resize must move focus off the hidden toggle"
  end

  def test_timestamp_interval_skips_hidden_documents_and_caches_i18n_bridge
    harness = <<~JS
      var appPath = process.argv[2];
      var bridge = JSON.stringify({ en: { time_just_now: "just now" } });
      var calls = { parse: 0 };
      var originalParse = JSON.parse;
      JSON.parse = function () { calls.parse += 1; return originalParse.apply(JSON, arguments); };
      var node = {
        attrs: { "data-iso": new Date().toISOString() },
        textContent: "",
        getAttribute: function (k) { return this.attrs[k] || null; },
        setAttribute: function (k, v) { this.attrs[k] = v; }
      };
      var intervalFn = null;
      var domReady = null;
      global.document = {
        hidden: true,
        documentElement: {
          classList: { add: function () {} },
          getAttribute: function (name) {
            if (name === "data-i18n") return bridge;
            if (name === "data-intl-locale") return "en-US";
            return null;
          },
          lang: "en"
        },
        addEventListener: function (type, fn) { if (type === "DOMContentLoaded") domReady = fn; },
        getElementById: function () { return null; },
        querySelector: function () { return null; },
        querySelectorAll: function (sel) { return sel === "time[data-iso]" ? [node, node, node] : []; }
      };
      global.window = global;
      global.addEventListener = function () {};
      global.setInterval = function (fn) { intervalFn = fn; };
      require(appPath);
      domReady();
      var parseAfterFirst = calls.parse;
      document.hidden = true;
      intervalFn();
      var parseWhileHidden = calls.parse;
      document.hidden = false;
      intervalFn();
      process.stdout.write(JSON.stringify({
        parseAfterFirst: parseAfterFirst,
        parseWhileHidden: parseWhileHidden,
        parseAfterVisible: calls.parse,
        text: node.textContent
      }));
    JS
    Dir.mktmpdir("klim-js-app-") do |dir|
      app_path = File.join(dir, "app.js")
      File.write(app_path, app_js_source)
      result = run_node_harness(harness, app_path)
      assert_equal 1, result["parseAfterFirst"], "data-i18n bridge must be parsed once, not per <time>"
      assert_equal result["parseAfterFirst"], result["parseWhileHidden"], "hidden ticks must skip formatting"
      assert_equal result["parseAfterFirst"], result["parseAfterVisible"], "visible ticks must reuse cached bridge"
      assert_equal "just now", result["text"]
    end
  end

  def test_reports_bulk_selection_syncs_select_all_and_delete_button
    app_js = app_js_source
    from = app_js.index("  // 17. Report archive bulk selection:")
    to = app_js.index('  document.addEventListener("DOMContentLoaded"', from)
    assert from && to && from < to, "bulk selection snippet not found"
    bulk_code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var listeners = {};
      function checkbox() {
        return { checked: false, indeterminate: false,
          addEventListener: function (type, fn) { listeners["box" + this.id + ":" + type] = fn; } };
      }
      var boxes = [checkbox(), checkbox(), checkbox()];
      boxes.forEach(function (b, i) { b.id = i; });
      var selectAll = checkbox();
      selectAll.addEventListener = function (type, fn) { listeners["all:" + type] = fn; };
      var deleteBtn = { disabled: true };
      global.document = {
        querySelector: function (sel) {
          if (sel === "[data-reports-select-all]") return selectAll;
          if (sel === "[data-bulk-delete-btn]") return deleteBtn;
          return null;
        },
        querySelectorAll: function (sel) {
          if (sel === "[data-report-file-checkbox]") return boxes;
          if (sel === "[data-reports-select-all]") return [selectAll];
          return [];
        }
      };
      eval(code);
      initReportsBulkActions();
      var initial = { disabled: deleteBtn.disabled, checked: selectAll.checked };
      boxes[0].checked = true;
      listeners["box0:change"]();
      var partial = { disabled: deleteBtn.disabled, checked: selectAll.checked, indeterminate: selectAll.indeterminate };
      selectAll.checked = true;
      listeners["all:change"]();
      var all = { disabled: deleteBtn.disabled, checked: boxes.every(function (b) { return b.checked; }) };
      process.stdout.write(JSON.stringify({ initial: initial, partial: partial, all: all }));
    JS
    result = run_node_harness(harness, bulk_code)
    assert_equal true, result["initial"]["disabled"]
    assert_equal false, result["partial"]["disabled"]
    assert_equal false, result["partial"]["checked"]
    assert_equal true, result["partial"]["indeterminate"]
    assert_equal false, result["all"]["disabled"]
    assert_equal true, result["all"]["checked"]
  end

  def test_log_auto_refresh_toggles_and_pauses_while_search_is_focused
    app_js = app_js_source
    from = app_js.index("  // 18. Optional auto-refresh for the log workbench.")
    to = app_js.index('  document.addEventListener("DOMContentLoaded"', from)
    assert from && to && from < to, "log auto-refresh snippet not found"
    log_code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var api = JSON.parse(process.argv[4]);
      function t(key) { return key === "ui.js.log_auto_refresh_on" ? "Auto-refresh on" : "Auto-refresh off"; }
      var attrs = {
        "data-total-runs": "2", "data-running-ids": "", "data-last-run-at": "2026-01-01T00:00:00Z"
      };
      var origSetTimeout = global.setTimeout;
      var captured = { reloaded: false, delays: [], pressed: [], labels: [] };
      var clickFn = null;
      var btn = {
        attrs: { "aria-pressed": "false" },
        classList: { toggle: function () {} },
        setAttribute: function (k, v) {
          this.attrs[k] = v;
          if (k === "aria-pressed") captured.pressed.push(v);
          if (k === "aria-label") captured.labels.push(v);
        },
        addEventListener: function (type, fn) { if (type === "click") clickFn = fn; }
      };
      global.document = {
        body: { dataset: { page: mode === "dashboard" ? "dashboard" : "logs" } },
        hidden: false,
        activeElement: mode === "focused" ? { tagName: "INPUT" } : { tagName: "BODY" },
        querySelector: function (sel) { return sel === "[data-log-auto-refresh]" ? btn : null; },
        getElementById: function (id) {
          if (id !== "log-poll-state") return null;
          return { getAttribute: function (k) { return attrs[k] || null; } };
        }
      };
      global.window = { location: { reload: function () { captured.reloaded = true; } } };
      global.fetch = function () {
        return Promise.resolve({ ok: true, json: function () { return Promise.resolve(api); } });
      };
      global.setTimeout = function (fn, delay) {
        captured.delays.push(delay);
        captured.next = fn;
        return 1;
      };
      global.clearTimeout = function () {};
      eval(code);
      initLogAutoRefresh();
      if (captured.delays.length) captured.delays = [];
      if (clickFn) clickFn();
      if (captured.next) captured.next();
      origSetTimeout(function () {
        process.stdout.write(JSON.stringify(captured));
      }, 0);
    JS
    unchanged = { "total_runs" => 2, "running_job_ids" => [], "last_run_at" => "2026-01-01T00:00:00Z" }
    result = run_node_harness(harness, log_code, "logs", JSON.generate(unchanged))
    assert_equal ["true"], result["pressed"], "toggle must start off and enable on click"
    assert_equal "Auto-refresh on", result["labels"].last
    assert_includes result["delays"], 3000
    assert_equal false, result["reloaded"]

    focused = run_node_harness(harness, log_code, "focused", JSON.generate(unchanged))
    assert_includes focused["delays"], 3000, "focused search must reschedule without fetching"
    assert_equal false, focused["reloaded"]

    changed = { "total_runs" => 3, "running_job_ids" => [], "last_run_at" => "2026-01-01T00:00:03Z" }
    updated = run_node_harness(harness, log_code, "logs", JSON.generate(changed))
    assert_equal true, updated["reloaded"], "new runs must trigger a log refresh"

    dashboard = run_node_harness(harness, log_code, "dashboard", JSON.generate(changed))
    assert_empty dashboard["delays"], "logs poller must not run on the dashboard"
  end

  def test_log_auto_refresh_in_flight_disable_does_not_reload_or_reschedule
    app_js = app_js_source
    from = app_js.index("  // 18. Optional auto-refresh for the log workbench.")
    to = app_js.index('  document.addEventListener("DOMContentLoaded"', from)
    assert from && to && from < to, "log auto-refresh snippet not found"
    log_code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var api = JSON.parse(process.argv[4]);
      function t(key) { return key === "ui.js.log_auto_refresh_on" ? "Auto-refresh on" : "Auto-refresh off"; }
      var attrs = {
        "data-total-runs": "2", "data-running-ids": "", "data-last-run-at": "2026-01-01T00:00:00Z"
      };
      var origSetTimeout = global.setTimeout;
      var captured = { reloaded: false, delays: [], pressed: [], classes: [] };
      var clickFn = null;
      var btn = {
        attrs: { "aria-pressed": "false" },
        classList: { toggle: function (name, on) { captured.classes.push([name, on]); } },
        setAttribute: function (k, v) {
          this.attrs[k] = v;
          if (k === "aria-pressed") captured.pressed.push(v);
        },
        addEventListener: function (type, fn) { if (type === "click") clickFn = fn; }
      };
      global.document = {
        body: { dataset: { page: "logs" } },
        hidden: false,
        activeElement: { tagName: "BODY" },
        querySelector: function (sel) { return sel === "[data-log-auto-refresh]" ? btn : null; },
        getElementById: function (id) {
          if (id !== "log-poll-state") return null;
          return { getAttribute: function (k) { return attrs[k] || null; } };
        }
      };
      global.window = { location: { reload: function () { captured.reloaded = true; } } };
      var resolveFetch = null;
      var rejectFetch = null;
      global.fetch = function () {
        return new Promise(function (resolve, reject) { resolveFetch = resolve; rejectFetch = reject; });
      };
      global.setTimeout = function (fn, delay) {
        captured.delays.push(delay);
        captured.next = fn;
        return 1;
      };
      global.clearTimeout = function () {};
      eval(code);
      initLogAutoRefresh();
      captured.delays = [];
      clickFn();
      if (captured.next) captured.next();
      captured.delays = [];
      if (mode.indexOf("race-") === 0) clickFn();
      if (mode === "focus-changed") global.document.activeElement = { tagName: "INPUT" };
      captured.delays = [];
      if (mode === "race-changed" || mode === "enabled-changed" || mode === "focus-changed") {
        resolveFetch({ ok: true, json: function () { return Promise.resolve(api); } });
      } else {
        rejectFetch(new Error("offline"));
      }
      origSetTimeout(function () {
        origSetTimeout(function () {
          process.stdout.write(JSON.stringify(captured));
        }, 0);
      }, 0);
    JS
    changed = { "total_runs" => 3, "running_job_ids" => [], "last_run_at" => "2026-01-01T00:00:03Z" }

    race_changed = run_node_harness(harness, log_code, "race-changed", JSON.generate(changed))
    assert_equal %w[true false], race_changed["pressed"]
    assert_equal [["is-active", true], ["is-active", false]], race_changed["classes"]
    assert_equal false, race_changed["reloaded"], "disabling during an in-flight fetch must cancel the reload"
    assert_empty race_changed["delays"], "disabling during an in-flight fetch must not schedule a stray timer"

    race_error = run_node_harness(harness, log_code, "race-error", JSON.generate(changed))
    assert_equal false, race_error["reloaded"]
    assert_empty race_error["delays"], "a rejected in-flight fetch must not reschedule after disable"

    enabled_error = run_node_harness(harness, log_code, "enabled-error", JSON.generate(changed))
    assert_equal [3000], enabled_error["delays"], "a failed fetch must still retry while enabled"

    enabled_changed = run_node_harness(harness, log_code, "enabled-changed", JSON.generate(changed))
    assert_equal true, enabled_changed["reloaded"], "an in-flight fetch must reload when still enabled"

    focus_changed = run_node_harness(harness, log_code, "focus-changed", JSON.generate(changed))
    assert_equal false, focus_changed["reloaded"], "focusing the log search during an in-flight fetch must cancel the reload"
    assert_equal [3000], focus_changed["delays"], "focusing during an in-flight fetch must reschedule instead of reloading"
  end

  def test_create_suggested_jobs_http_error_preserves_drafts
    skip "node is required to test public/js/chains.js" unless host_tool_available?("node")

    app_js = app_js_source
    from = app_js.index("    function createSuggestedJobs() {")
    to = app_js.index("    // Delegation covers rows cloned from the template", from)
    assert from && to && from < to, "createSuggestedJobs snippet not found"
    create_code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var captured = { options: [], steps: null, bodies: [] };
      var panel = { getAttribute: function () { return "Created jobs: %{jobs}"; } };
      var btn = { textContent: "Create jobs", disabled: false };
      var box = { hidden: false };
      var statusEl = { hidden: true, className: "", textContent: "" };
      global.document = { getElementById: function (id) {
        return { "ai-draft-panel": panel, "ai-draft-status": statusEl,
                 "ai-create-jobs-btn": btn, "ai-draft-suggested": box }[id] || null;
      } };
      var pendingSuggestedJobs = [{ id: "draft-1", workspace_mode: "read_only" }];
      var pendingPlannedSteps = ["draft-1"];
      global.appendJobOption = function (job) { captured.options.push(job.id); };
      global.setSteps = function (steps) { captured.steps = steps; };
      global.fetch = function (url, opts) {
        captured.bodies.push(JSON.parse(opts.body));
        return Promise.resolve({
          ok: false,
          json: function () {
            return mode === "non-json"
              ? Promise.reject(new Error("Unexpected token"))
              : Promise.resolve({ detail: "Internal Server Error" });
          }
        });
      };
      eval(code);
      createSuggestedJobs();
      process.on("exit", function () {
        captured.status = statusEl.textContent;
        captured.statusClass = statusEl.className;
        captured.boxHidden = box.hidden;
        captured.drafts = pendingSuggestedJobs.length;
        captured.btnDisabled = btn.disabled;
        process.stdout.write(JSON.stringify(captured));
      });
    JS

    %w[json-error non-json].each do |mode|
      result = run_node_harness(harness, create_code, mode)
      assert_includes result["statusClass"], "error", "#{mode} must be reported as an error"
      assert_equal "Failed to create jobs", result["status"], "#{mode} must not claim Created jobs: OK"
      assert_equal false, result["boxHidden"], "#{mode} must keep suggested drafts visible"
      assert_equal 1, result["drafts"], "#{mode} must not clear pendingSuggestedJobs"
      assert_empty result["options"], "#{mode} must not adopt jobs"
      assert_equal false, result["btnDisabled"], "button must be re-enabled"
    end
  end

  def test_code_textarea_plain_tab_moves_focus_and_ctrl_tab_indents
    skip "node is required to test public/js/common.js" unless host_tool_available?("node")

    app_js = app_js_source
    from = app_js.index("  // 6. Code & prompt textarea ergonomics")
    to = app_js.index("  // 7. Adaptive live polling", from)
    assert from && to && from < to, "initCodeTextareas snippet not found"
    code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var listeners = {};
      var ta = {
        value: "line", selectionStart: 4, selectionEnd: 4,
        classList: { contains: function (name) { return name === "code-input"; } },
        getAttribute: function () { return null; },
        addEventListener: function (type, fn) { listeners[type] = fn; },
        dispatchEvent: function () { return true; }
      };
      global.Event = function (type) { this.type = type; };
      global.document = {
        getElementById: function () { return null; },
        querySelectorAll: function () { return [ta]; }
      };
      function t(key) { return key; }
      eval(code);
      initCodeTextareas();
      var plain = { key: "Tab", ctrlKey: false, shiftKey: false, altKey: false, metaKey: false,
        prevented: false, preventDefault: function () { this.prevented = true; } };
      listeners.keydown(plain);
      var afterPlain = ta.value;
      var ctrl = { key: "Tab", ctrlKey: true, shiftKey: false, altKey: false, metaKey: false,
        prevented: false, preventDefault: function () { this.prevented = true; } };
      listeners.keydown(ctrl);
      process.stdout.write(JSON.stringify({
        plainPrevented: plain.prevented, afterPlain: afterPlain,
        ctrlPrevented: ctrl.prevented, afterCtrl: ta.value, caret: ta.selectionStart
      }));
    JS
    result = run_node_harness(harness, code)
    assert_equal false, result["plainPrevented"], "plain Tab must move focus naturally (WCAG 2.1.2)"
    assert_equal "line", result["afterPlain"]
    assert_equal true, result["ctrlPrevented"], "Ctrl+Tab must insert indentation"
    assert_equal "line  ", result["afterCtrl"]
    assert_equal 6, result["caret"]
  end

  def test_inspect_repo_ignores_stale_responses
    skip "node is required to test public/js/jobs.js" unless host_tool_available?("node")

    app_js = app_js_source
    from = app_js.index("    function inspectRepo() {")
    to = app_js.index("    function pickLocalRepo() {", from)
    assert from && to && from < to, "inspectRepo snippet not found"
    code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var el = { className: "", textContent: "" };
      var i18n = { enterDir: "Enter a dir", checkingRepo: "Checking",
        dirMissing: "Directory not found: ", notGitRepo: "Not git",
        repoOk: "Repo OK", branch: "branch", tree: "tree",
        dirty: "dirty", clean: "clean", repoReqFail: "Request failed" };
      global.document = { getElementById: function (id) {
        if (id === "repo_dir") return { value: "/repo" };
        if (id === "repo-status") return el;
        return null;
      } };
      var pending = [];
      global.fetch = function () {
        return new Promise(function (resolve) { pending.push(resolve); });
      };
      eval(code);
      inspectRepo();
      inspectRepo();
      var okResponse = { ok: true, json: function () {
        return Promise.resolve({ exists: true, is_git_repo: true, branch: "main",
                                 commit: { hash: "abc" }, dirty_tree: false });
      } };
      var errResponse = { ok: false, json: function () {
        return Promise.resolve({ ok: false, error: "Denied" });
      } };
      // The second (newer) request resolves first; the older one resolves last.
      pending[1](mode === "newer-error" ? errResponse : okResponse);
      setTimeout(function () {
        pending[0](mode === "newer-error" ? okResponse : errResponse);
        setTimeout(function () {
          process.stdout.write(JSON.stringify({ className: el.className, textContent: el.textContent }));
        }, 0);
      }, 0);
    JS
    stale_ok = run_node_harness(harness, code, "newer-ok")
    assert_equal "helper-status text-ok", stale_ok["className"], "newer success must win over older error"
    stale_err = run_node_harness(harness, code, "newer-error")
    assert_equal "helper-status text-err", stale_err["className"], "newer error must win over older success"
    assert_equal "Denied", stale_err["textContent"]
  end

  def test_dashboard_pause_cancels_in_flight_polling
    skip "node is required to test public/js/dashboard.js" unless host_tool_available?("node")

    app_js = app_js_source
    from = app_js.index("  // 7. Adaptive live polling on the dashboard.")
    to = app_js.index("  // 8. Turkish native validation messages", from)
    assert from && to && from < to, "initLivePolling snippet not found"
    code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var captured = { delays: [], reloaded: false, clears: 0 };
      var toggleFn = null;
      var toggleBtn = { textContent: "Pause",
        addEventListener: function (type, fn) { if (type === "click") toggleFn = fn; } };
      global.document = {
        body: { dataset: { page: "dashboard" } }, hidden: false, activeElement: null,
        querySelector: function () { return null; },
        getElementById: function (id) {
          if (id === "live-poll-toggle") return toggleBtn;
          if (id === "dashboard-poll-state") return { getAttribute: function () { return null; } };
          return null;
        }
      };
      global.window = { location: { reload: function () { captured.reloaded = true; } } };
      var resolveFetch = null;
      var rejectFetch = null;
      var origSetTimeout = global.setTimeout;
      global.fetch = function () {
        return new Promise(function (resolve, reject) { resolveFetch = resolve; rejectFetch = reject; });
      };
      global.setTimeout = function (fn, delay) { captured.delays.push(delay); captured.next = fn; return 1; };
      global.clearTimeout = function () { captured.clears += 1; };
      function t(key) { return key; }
      eval(code);
      initLivePolling();
      captured.delays = [];
      captured.next();
      toggleFn();
      var delaysAfterPause = captured.delays.length;
      if (mode === "error") rejectFetch(new Error("offline"));
      else resolveFetch({ ok: true, json: function () {
        return Promise.resolve({ total_runs: 99, running_job_ids: [], last_run_at: null });
      } });
      origSetTimeout(function () {
        captured.delaysAfterPause = delaysAfterPause;
        captured.toggleLabel = toggleBtn.textContent;
        process.stdout.write(JSON.stringify(captured));
      }, 0);
    JS
    %w[success error].each do |mode|
      result = run_node_harness(harness, code, mode)
      assert_equal 0, result["delaysAfterPause"], "pausing must not schedule further polls (#{mode})"
      assert_equal false, result["reloaded"], "paused poll must not reload (#{mode})"
      assert_equal "ui.js.poll_resume", result["toggleLabel"]
      assert_operator result["clears"], :>=, 1, "pausing must clear the pending timer"
    end
  end

  def test_confirm_accept_and_submit_feedback_keep_focus_in_form
    skip "node is required to test public/js" unless host_tool_available?("node")

    app_js = app_js_source
    confirm_from = app_js.index("  // 9. Confirm dialogs:")
    confirm_to = app_js.index("  // 10. Print buttons", confirm_from)
    feedback_from = app_js.index("  // 5. Submit feedback")
    feedback_to = app_js.index("  // 6. Code & prompt textarea ergonomics", feedback_from)
    assert confirm_from && confirm_to && feedback_from && feedback_to, "focus snippets not found"
    confirm_code = app_js[confirm_from...confirm_to]
    feedback_code = app_js[feedback_from...feedback_to]

    harness = <<~JS
      var confirmCode = process.argv[2];
      var feedbackCode = process.argv[3];
      var mode = process.argv[4];
      var listeners = {};
      var formListeners = {};
      var focused = [];
      var submitBtn = { textContent: "Delete", disabled: false,
        focus: function () { focused.push("submit"); } };
      var field = { focus: function () { focused.push("field"); } };
      var form = {
        hasAttribute: function (name) { return name === "data-confirm"; },
        getAttribute: function (name) { return name === "data-confirm" ? "Delete?" : "Deleting…"; },
        querySelector: function (sel) {
          if (sel === 'button[type="submit"]') return submitBtn;
          if (mode !== "inline" && sel.indexOf("input") === 0) return field;
          return null;
        },
        addEventListener: function (type, fn) { formListeners[type] = fn; },
        requestSubmit: function () {
          var e = { target: form, submitter: submitBtn, defaultPrevented: false,
            preventDefault: function () { this.defaultPrevented = true; } };
          formListeners.submit(e);
        }
      };
      var cancelBtn = { addEventListener: function () {}, focus: function () { focused.push("cancel"); } };
      var acceptFn = null;
      var acceptBtn = { addEventListener: function (type, fn) { if (type === "click") acceptFn = fn; } };
      var dialog = {
        open: false,
        showModal: function () { this.open = true; },
        close: function () { this.open = false; },
        addEventListener: function () {},
        querySelector: function (sel) { return sel.indexOf("cancel") >= 0 ? cancelBtn : acceptBtn; }
      };
      global.document = {
        activeElement: submitBtn,
        getElementById: function (id) {
          if (id === "confirm-dialog") return dialog;
          if (id === "confirm-dialog-message") return { textContent: "" };
          if (id === "main-content") return { focus: function () { focused.push("main"); } };
          return null;
        },
        addEventListener: function (type, fn) { listeners[type] = fn; },
        querySelectorAll: function () { return [form]; }
      };
      global.setTimeout = function (fn) { fn(); };
      eval(feedbackCode);
      eval(confirmCode);
      initSubmitFeedback();
      initConfirmForms();
      if (mode === "direct") {
        formListeners.submit({ target: form, defaultPrevented: false,
          preventDefault: function () { this.defaultPrevented = true; } });
      } else {
        listeners.submit({ target: form, submitter: submitBtn, defaultPrevented: false,
          preventDefault: function () { this.defaultPrevented = true; } });
        acceptFn();
      }
      process.stdout.write(JSON.stringify({ focused: focused, btnDisabled: submitBtn.disabled }));
    JS
    direct = run_node_harness(harness, confirm_code, feedback_code, "direct")
    assert_equal ["field"], direct["focused"], "disabling a focused submit button must move focus to a form field"
    assert_equal true, direct["btnDisabled"]

    accepted = run_node_harness(harness, confirm_code, feedback_code, "accept")
    assert_equal "field", accepted["focused"].last, "confirm accept must leave focus on a form field"

    inline = run_node_harness(harness, confirm_code, feedback_code, "inline")
    assert_equal "main", inline["focused"].last, "inline forms without fields must fall back to main content"
  end

  def test_clipboard_fallback_checks_result_and_always_removes_textarea
    skip "node is required to test public/js/common.js" unless host_tool_available?("node")

    app_js = app_js_source
    from = app_js.index("  // 3. Clipboard copy buttons")
    to = app_js.index("  // 4. Unsaved changes warning", from)
    assert from && to && from < to, "initCopyButtons snippet not found"
    code = app_js[from...to]

    harness = <<~JS
      var code = process.argv[2];
      var mode = process.argv[3];
      var listeners = {};
      var appended = 0;
      var removed = 0;
      var btn = { textContent: "Copy", disabled: false,
        hasAttribute: function (name) { return name === "data-copy-text"; },
        getAttribute: function () { return "secret"; },
        addEventListener: function (type, fn) { listeners[type] = fn; } };
      var ta = { value: "", style: {}, setAttribute: function () {}, select: function () {} };
      global.document = {
        querySelectorAll: function () { return [btn]; },
        createElement: function () { return ta; },
        body: {
          appendChild: function () { appended += 1; },
          removeChild: function () { removed += 1; }
        },
        execCommand: function () {
          if (mode === "throws") throw new Error("denied");
          return mode === "success";
        }
      };
      global.navigator = {};
      function t(key) { return key === "ui.js.clipboard_copied" ? "Copied" : "Copy failed"; }
      eval(code);
      initCopyButtons();
      listeners.click();
      setTimeout(function () {
        process.stdout.write(JSON.stringify({ text: btn.textContent, appended: appended, removed: removed }));
      }, 0);
    JS
    failed = run_node_harness(harness, code, "false")
    assert_equal "Copy failed", failed["text"], "false execCommand must not report Copied"
    assert_equal 1, failed["appended"]
    assert_equal 1, failed["removed"], "hidden textarea must be removed"

    thrown = run_node_harness(harness, code, "throws")
    assert_equal "Copy failed", thrown["text"]
    assert_equal 1, thrown["removed"], "hidden textarea must be removed even on exception"

    ok = run_node_harness(harness, code, "success")
    assert_equal "Copied", ok["text"]
    assert_equal 1, ok["removed"]
  end

  def test_css_cascade_contrast_and_token_cleanup
    css = style_css_source
    dashboard_css = File.read(File.expand_path("../public/css/dashboard_v2.css", __dir__))
    reports_css = File.read(File.expand_path("../public/css/reports.css", __dir__))

    refute_includes css, "--accent-hover", "unused token must be removed"
    refute_match(/^\s*divide-y\s*:/, css, "divide-y is not a valid CSS property")
    assert_match(/\.breakdown-row \+ \.breakdown-row\s*\{[^}]*border-top:\s*1px solid var\(--border\);/m, css)

    alert_close = css[/^\.alert-close\s*\{[^}]*\}/m]
    assert alert_close, ".alert-close rule not found"
    refute_match(/opacity\s*:/, alert_close, "alert-close must inherit full alert contrast (WCAG 1.4.3)")
    assert_match(/color:\s*inherit;/, alert_close)

    refute_includes reports_css, "metrics-strip-4", "responsive strip rules must live in one file"
    widths = dashboard_css.scan(/@media \(max-width: (\d+)px\)\s*\{\s*\.metrics-strip-4/m).flatten.map(&:to_i)
    assert_equal [960, 768], widths, "metrics-strip-4 media queries must be in descending width order"
    assert_operator dashboard_css.index("max-width: 960px"), :<, dashboard_css.index("max-width: 900px")
    assert_operator dashboard_css.index("max-width: 900px"), :<, dashboard_css.index("max-width: 768px")

    defined_tokens = css.scan(/(--[a-z0-9-]+)\s*:/).flatten.uniq
    used_tokens = css.scan(/var\((--[a-z0-9-]+)/).flatten.uniq
    assert_empty used_tokens - defined_tokens, "undefined CSS custom properties found"

    luminance = lambda do |hex|
      channels = hex.scan(/../).map { |v| v.to_i(16) / 255.0 }
      linear = channels.map { |v| v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055)**2.4 }
      (0.2126 * linear[0]) + (0.7152 * linear[1]) + (0.0722 * linear[2])
    end
    contrast = lambda do |fg, bg|
      light, dark = [luminance.call(fg), luminance.call(bg)].sort.reverse
      (light + 0.05) / (dark + 0.05)
    end
    { "14532D" => "ECFDF3", "7F1D1D" => "FEF2F2", "B45309" => "FFFBEB",
      "BBF7D0" => "123322", "FECACA" => "3B1A1D", "FDE68A" => "3A2A12" }.each do |fg, bg|
      assert_operator contrast.call(fg, bg), :>=, 4.5,
                      "inherited .alert-close color ##{fg} on ##{bg} must meet WCAG 1.4.3"
    end
  end

  private

  # True when `name` can be spawned from PATH on this host. On Windows,
  # Open3 resolves PATHEXT extensions (e.g. node -> node.exe), so include them
  # here to avoid skipping tests that would actually run.
  def host_tool_available?(name)
    exts = AuditManager::Platform.windows? ? (ENV.fetch("PATHEXT", ".EXE;.CMD;.BAT;.COM").split(";") + [""]) : [""]
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |dir|
      exts.any? { |ext| File.executable?(File.join(dir, "#{name}#{ext}")) }
    end
  end

  # Runs the real browser t() from public/app.js under node with a stubbed
  # <html> carrying the given locale and data-i18n bridge, and returns t(key).
  def run_app_js_t(locale, bridge, key)
    skip "node is required to test the JavaScript i18n bridge" unless host_tool_available?("node")

    app_js = app_js_source
    tail = app_js.rindex("})();")
    raise "unexpected app.js structure" unless tail

    instrumented = app_js[0...tail] + "  globalThis.__klim_t = t;\n" + app_js[tail..]

    Dir.mktmpdir("klim-js-t-") do |dir|
      app_path = File.join(dir, "app.js")
      harness_path = File.join(dir, "harness.js")
      File.write(app_path, instrumented)
      File.write(harness_path, <<~JS)
        var locale = process.argv[2];
        var bridge = process.argv[3];
        var key = process.argv[4];
        var appPath = process.argv[5];
        global.window = global;
        global.document = {
          addEventListener: function () {},
          documentElement: {
            getAttribute: function (name) {
              if (name === "data-locale") return locale;
              if (name === "data-i18n") return bridge;
              return null;
            },
            lang: locale
          }
        };
        require(appPath);
        process.stdout.write(String(globalThis.__klim_t(key)));
      JS
      out, err, status = Open3.capture3("node", harness_path, locale, JSON.generate(bridge), key, app_path)
      assert_predicate status, :success?, "node harness failed: #{err}"
      out
    end
  end

  # Runs a node harness against real snippets extracted from public/app.js and
  # returns its JSON stdout. Keeps browser-logic regressions testable without
  # adding a JS test framework dependency.
  def run_node_harness(harness_js, *args)
    path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
    node_available = path_dirs.any? do |dir|
      %w[node node.exe node.cmd].any? { |name| File.executable?(File.join(dir, name)) }
    end
    skip "node is required to test public/app.js behavior" unless node_available

    Dir.mktmpdir("klim-js-harness-") do |dir|
      harness_path = File.join(dir, "harness.js")
      File.write(harness_path, harness_js)
      out, err, status = Open3.capture3("node", harness_path, *args)
      assert_predicate status, :success?, "node harness failed: #{err}"
      JSON.parse(out)
    end
  end
end
