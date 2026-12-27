(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var clearFieldValidity = KlimUI.clearFieldValidity;
  var checkScriptSyntax = KlimUI.checkScriptSyntax;
  var bindAiDraft = KlimUI.bindAiDraft;

  // 12. Job form: agent preview, repo inspect, prompt presets, source
  // mode, cron presets, syntax check, AI draft. Server data (agent
  // profiles, prompt presets, i18n strings) rides on the form element
  // as JSON data attributes.
  function initJobForm() {
    var form = document.getElementById("job-form");
    if (!form) return;

    function parseJsonAttribute(name) {
      try {
        return JSON.parse(form.getAttribute(name) || "{}");
      } catch (e) {
        return {};
      }
    }

    var agentProfiles = parseJsonAttribute("data-agent-profiles");
    var promptPresets = parseJsonAttribute("data-prompt-presets");
    var i18n = parseJsonAttribute("data-i18n");

    function updateCommandPreview() {
      var type = document.getElementById("agent_type").value;
      var bin = document.getElementById("agent_bin").value.trim() || (agentProfiles[type] && agentProfiles[type].default_bin) || "<agent_bin>";
      var model = document.getElementById("agent_model").value.trim();
      var args = document.getElementById("agent_args").value.trim();
      var repoDirEl = document.getElementById("repo_dir");
      var repoDir = repoDirEl ? repoDirEl.value.trim() : "";
      var wsEl = document.getElementById("workspace_mode");
      var writeMode = wsEl && (wsEl.value === "worktree_write" || wsEl.value === "worktree_autonomous");
      var previewEl = document.getElementById("agent-cmd-preview");
      if (!previewEl) return;

      // Previews are rendered from the backend AgentRegistry preview_spec
      // (carried in data-agent-profiles) by the pure assembly above; no
      // per-agent flags live here.
      var spec = (agentProfiles[type] && agentProfiles[type].preview_spec) || {};
      previewEl.textContent = window.klimBuildCommandPreview(spec, {
        bin: bin, model: model, args: args, repoDir: repoDir, writeMode: writeMode
      }).join(" ");
    }

    function onAgentTypeChange(updateBin) {
      var sel = document.getElementById("agent_type");
      var binInput = document.getElementById("agent_bin");
      var statusEl = document.getElementById("agent-status");
      if (!sel || !statusEl) return;

      var prof = agentProfiles[sel.value];
      if (!prof) return;

      if (updateBin && binInput) {
        var knownDefaults = Object.keys(agentProfiles).map(function (k) { return agentProfiles[k].default_bin; });
        if (!binInput.value.trim() || knownDefaults.indexOf(binInput.value.trim()) !== -1) {
          binInput.value = prof.default_bin || "";
        }
      }

      if (prof.id === "custom") {
        statusEl.className = "helper-status subtle";
        statusEl.textContent = prof.description;
      } else if (prof.installed) {
        statusEl.className = "helper-status text-ok";
        statusEl.textContent = i18n.installedPrefix + prof.resolved_path;
      } else {
        statusEl.className = "helper-status text-warn";
        statusEl.textContent = i18n.notInPath;
      }
      updateCommandPreview();
    }

    function syncPromptPresetState() {
      var current = (document.getElementById("audit_prompt").value || "").trim();
      var matchedKey = null;
      Object.keys(promptPresets).forEach(function (k) {
        if ((promptPresets[k] || "").trim() === current) matchedKey = k;
      });

      document.querySelectorAll("[data-prompt-preset]").forEach(function (btn) {
        var key = btn.getAttribute("data-prompt-preset");
        var isActive = matchedKey !== null && key === matchedKey;
        btn.classList.toggle("is-active", isActive);
        btn.classList.toggle("is-dimmed", matchedKey !== null && !isActive);
        btn.setAttribute("aria-pressed", isActive ? "true" : "false");
      });

      var editLink = document.getElementById("edit-selected-prompt");
      if (editLink) {
        if (matchedKey) {
          editLink.href = "/prompts/" + encodeURIComponent(matchedKey) + "/edit";
          editLink.classList.remove("is-hidden");
        } else {
          editLink.classList.add("is-hidden");
        }
      }
    }

    function applyPromptPreset(key) {
      if (!promptPresets[key]) return;
      var ta = document.getElementById("audit_prompt");
      ta.value = promptPresets[key];
      ta.dispatchEvent(new Event("input", { bubbles: true }));
      syncPromptPresetState();
      ta.focus();
    }

    function toggleSourceType() {
      var checked = document.querySelector('input[name="source_type"]:checked');
      var val = checked ? checked.value : "prompt";

      ["prompt", "inline", "file"].forEach(function (mode) {
        var card = document.getElementById("choice-card-" + mode);
        if (!card) return;
        card.classList.toggle("is-active", val === mode);
        card.classList.toggle("is-dimmed", val !== mode);
      });

      var inlineGroup = document.getElementById("inline-script-group");
      if (inlineGroup) inlineGroup.classList.toggle("is-hidden", val !== "inline");
      var fileGroup = document.getElementById("file-script-group");
      if (fileGroup) fileGroup.classList.toggle("is-hidden", val !== "file");
      syncEditScriptLink();
    }

    function setCronExpr(expr) {
      var input = document.getElementById("cron_expr");
      input.value = expr;
      input.dispatchEvent(new Event("input", { bubbles: true }));
      input.focus();
    }

    function inspectRepo() {
      // Monotonic sequence on the function keeps stale responses from
      // overwriting the status of a newer repository inspection.
      var seq = (inspectRepo.seq || 0) + 1;
      inspectRepo.seq = seq;
      var path = document.getElementById("repo_dir").value.trim();
      var el = document.getElementById("repo-status");
      if (!path) {
        el.className = "helper-status text-err";
        el.textContent = i18n.enterDir;
        return;
      }
      el.className = "helper-status subtle";
      el.textContent = i18n.checkingRepo;
      fetch("/api/repo-inspect", {
        method: "POST",
        body: new URLSearchParams({ path: path })
      })
        .then(function (r) {
          return r.json().then(function (data) {
            return { responseOk: r.ok, data: data };
          });
        })
        .then(function (result) {
          if (seq !== inspectRepo.seq) return;
          var data = result.data || {};
          if (!result.responseOk || data.ok === false) {
            el.className = "helper-status text-err";
            el.textContent = data.error || i18n.repoReqFail;
          } else if (!data.exists) {
            el.className = "helper-status text-err";
            el.textContent = i18n.dirMissing + (data.path || path);
          } else if (!data.is_git_repo) {
            el.className = "helper-status text-warn";
            el.textContent = i18n.notGitRepo;
          } else {
            var tree = data.dirty_tree ? i18n.dirty : i18n.clean;
            var hash = (data.commit && data.commit.hash) ? data.commit.hash : "—";
            el.className = "helper-status text-ok";
            el.textContent = i18n.repoOk + " — " + i18n.branch + ": " + (data.branch || "—") + ", commit: " + hash + ", " + i18n.tree + ": " + tree;
          }
        })
        .catch(function () {
          if (seq !== inspectRepo.seq) return;
          el.className = "helper-status text-err";
          el.textContent = i18n.repoReqFail;
        });
    }

    function pickLocalRepo() {
      var sel = document.getElementById("repo-picker");
      if (sel && sel.value) {
        var input = document.getElementById("repo_dir");
        input.value = sel.value;
        input.dispatchEvent(new Event("input", { bubbles: true }));
        inspectRepo();
      }
    }

    function syncEditScriptLink() {
      var sel = document.getElementById("saved-script-picker");
      var link = document.getElementById("edit-selected-script");
      if (!sel || !link) return;
      var opt = sel.options[sel.selectedIndex];
      var scriptName = opt ? opt.getAttribute("data-script-name") : null;
      if (scriptName) {
        link.href = "/scripts/" + encodeURIComponent(scriptName) + "/edit";
        link.classList.remove("is-hidden");
      } else {
        link.classList.add("is-hidden");
      }
    }

    function pickSavedScript() {
      var sel = document.getElementById("saved-script-picker");
      if (sel && sel.value) {
        var input = document.getElementById("script_path");
        input.value = sel.value;
        input.dispatchEvent(new Event("input", { bubbles: true }));
      }
      syncEditScriptLink();
    }

    // Auto-slug: name -> id while creating, until the user edits id or AI sets it.
    var idFromAi = false;
    if (form.getAttribute("data-creating") === "true") {
      var nameInput = document.getElementById("name");
      var idInput = document.getElementById("id");
      if (nameInput && idInput) {
        var userEditedId = idInput.value.trim().length > 0;
        idInput.addEventListener("input", function () {
          userEditedId = idInput.value.trim().length > 0;
        });
        nameInput.addEventListener("input", function () {
          if (!userEditedId && !idFromAi) {
            idInput.value = window.klimSlugify(nameInput.value);
            clearFieldValidity(idInput, false);
          }
        });
        // Clone flows prefill the name (e.g. "My Job (Copy)") without an
        // id; the input event never fires on load, so seed the slug here.
        if (!userEditedId && !idFromAi && idInput.value.trim().length === 0) {
          var seeded = window.klimSlugify(nameInput.value);
          if (seeded) {
            idInput.value = seeded;
            clearFieldValidity(idInput, false);
          }
        }
      }
    }

    var agentTypeSel = document.getElementById("agent_type");
    if (agentTypeSel) {
      agentTypeSel.addEventListener("change", function () { onAgentTypeChange(true); });
    }
    ["agent_bin", "agent_model", "agent_args", "repo_dir"].forEach(function (id) {
      var el = document.getElementById(id);
      if (!el) return;
      el.addEventListener("input", updateCommandPreview);
      if (id === "repo_dir") el.addEventListener("change", updateCommandPreview);
    });
    var WORKSPACE_RANK = { read_only: 0, worktree_write: 1, worktree_autonomous: 2 };

    function syncWorkspaceConsent(userChanged) {
      var wsEl = document.getElementById("workspace_mode");
      var box = document.getElementById("workspace-consent-box");
      var textEl = document.getElementById("workspace-consent-text");
      var labelEl = document.getElementById("workspace-consent-label");
      var checkEl = document.getElementById("confirm_workspace_mode");
      if (!wsEl || !box || !textEl || !labelEl || !checkEl) return;

      // Switching to a valid mode must drop any stale custom "fill out this
      // field" message left by the native invalid event on the consent box.
      if (typeof checkEl.setCustomValidity === "function") checkEl.setCustomValidity("");
      var mode = wsEl.value || "read_only";
      var initialMode = box.getAttribute("data-initial-mode") || "read_only";
      var rank = WORKSPACE_RANK[mode] || 0;
      var initRank = WORKSPACE_RANK[initialMode] || 0;

      if (rank === 0) {
        box.hidden = true;
        checkEl.required = false;
        checkEl.checked = false;
        return;
      }

      var isAutonomous = mode === "worktree_autonomous";
      box.hidden = false;
      box.classList.toggle("workspace-consent-autonomous", isAutonomous);
      box.classList.toggle("workspace-consent-write", !isAutonomous);
      textEl.textContent = box.getAttribute(isAutonomous ? "data-msg-autonomous" : "data-msg-write") || "";
      labelEl.textContent = box.getAttribute(isAutonomous ? "data-label-autonomous" : "data-label-write") || "";

      if (rank > initRank) {
        checkEl.required = true;
        if (userChanged) checkEl.checked = false;
      } else {
        checkEl.required = false;
        checkEl.checked = true;
      }
    }

    var wsModeSel = document.getElementById("workspace_mode");
    if (wsModeSel) {
      wsModeSel.addEventListener("change", function () {
        updateCommandPreview();
        syncWorkspaceConsent(true);
      });
    }

    var inspectBtn = document.getElementById("inspect-repo-btn");
    if (inspectBtn) inspectBtn.addEventListener("click", inspectRepo);

    var repoPicker = document.getElementById("repo-picker");
    if (repoPicker) repoPicker.addEventListener("change", pickLocalRepo);

    document.querySelectorAll("[data-cron-expr]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        setCronExpr(btn.getAttribute("data-cron-expr"));
      });
    });

    document.querySelectorAll("[data-prompt-preset]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        applyPromptPreset(btn.getAttribute("data-prompt-preset"));
      });
    });

    var auditPromptEl = document.getElementById("audit_prompt");
    if (auditPromptEl) auditPromptEl.addEventListener("input", syncPromptPresetState);

    document.querySelectorAll('input[name="source_type"]').forEach(function (radio) {
      radio.addEventListener("change", toggleSourceType);
    });

    var savedPicker = document.getElementById("saved-script-picker");
    if (savedPicker) savedPicker.addEventListener("change", pickSavedScript);

    var checkInlineBtn = document.getElementById("check-inline-syntax-btn");
    if (checkInlineBtn) {
      checkInlineBtn.addEventListener("click", function () {
        checkScriptSyntax(document.getElementById("inline_script"), document.getElementById("inline-syntax-status"), {
          checking: i18n.checkingSyntax,
          ok: i18n.syntaxOk,
          err: i18n.syntaxErr,
          fail: i18n.syntaxFail
        });
      });
    }

    bindAiDraft(function (d) {
      var setVal = function (id, val) {
        var el = document.getElementById(id);
        if (!el || el.readOnly || val === undefined || val === null) return;
        el.value = String(val);
        if (id === "id") idFromAi = true;
        clearFieldValidity(el);
      };
      setVal("id", d.id);
      setVal("name", d.name);
      if (d.agent_type) {
        setVal("agent_type", d.agent_type);
        onAgentTypeChange(true);
      }
      if (d.agent_bin) setVal("agent_bin", d.agent_bin);
      setVal("agent_model", d.agent_model || "");
      setVal("agent_args", d.agent_args || "");
      setVal("repo_dir", d.repo_dir);
      if (d.workspace_mode) setVal("workspace_mode", d.workspace_mode);
      setVal("timeout_sec", d.timeout_sec);
      setVal("cron_expr", d.cron_expr);
      setVal("audit_prompt", d.audit_prompt);
      var enabledEl = document.querySelector('input[name="enabled"]');
      if (enabledEl && typeof d.enabled === "boolean") {
        enabledEl.checked = d.enabled;
        clearFieldValidity(enabledEl);
      }
      updateCommandPreview();
      syncWorkspaceConsent(true);
      syncPromptPresetState();
    });

    onAgentTypeChange(false);
    syncWorkspaceConsent(false);
    syncPromptPresetState();
    toggleSourceType();
  }

  KlimUI.initJobForm = initJobForm;
})();
