(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var t = KlimUI.t;
  var clearFieldValidity = KlimUI.clearFieldValidity;
  var bindAiDraft = KlimUI.bindAiDraft;

  // 15. Chain form: step builder plus AI draft / suggested jobs.
  function initChainForm() {
    var container = document.getElementById("chain-steps-container");
    if (!container) return;

    var pendingSuggestedJobs = [];
    var pendingPlannedSteps = [];

    function updateStepMeta(row) {
      if (!row || typeof row.querySelector !== "function") return;
      var sel = row.querySelector("select.chain-step-select");
      var meta = row.querySelector("[data-chain-step-meta]");
      if (!sel || !meta) return;
      var opt = sel.options && sel.selectedIndex >= 0 ? sel.options[sel.selectedIndex] : null;
      if (!opt || !opt.value) {
        meta.innerHTML = "";
        meta.hidden = true;
        return;
      }
      var repo = opt.getAttribute("data-repo") || "";
      var agent = opt.getAttribute("data-agent") || "";
      var timeout = opt.getAttribute("data-timeout") || "";
      meta.innerHTML = "";
      [
        repo ? { text: repo, cls: "badge badge-neutral" } : null,
        agent ? { text: agent, cls: "badge badge-accent" } : null,
        timeout ? { text: timeout + "s", cls: "badge badge-neutral" } : null
      ].forEach(function (item) {
        if (!item) return;
        var span = document.createElement("span");
        span.className = item.cls;
        span.textContent = item.text;
        meta.appendChild(span);
      });
      meta.hidden = meta.childNodes.length === 0;
    }

    function applyStepFiltersToSelect(sel) {
      if (!sel || !sel.options) return;
      var repoEl = document.getElementById("chain-step-repo-filter");
      var searchEl = document.getElementById("chain-step-search");
      var repoFilter = repoEl ? repoEl.value : "";
      var query = searchEl ? searchEl.value.trim().toLowerCase() : "";
      var currentVal = sel.value;

      Array.prototype.forEach.call(sel.options, function (opt) {
        if (!opt.value) {
          opt.hidden = false;
          return;
        }
        var optRepo = opt.getAttribute("data-repo") || "";
        var matchesRepo = !repoFilter || optRepo === repoFilter;
        var matchesQuery = !query || (opt.textContent || "").toLowerCase().indexOf(query) >= 0;
        opt.hidden = !(matchesRepo && matchesQuery) && opt.value !== currentVal;
      });

      var groups = sel.querySelectorAll ? sel.querySelectorAll("optgroup") : [];
      Array.prototype.forEach.call(groups, function (grp) {
        var opts = grp.querySelectorAll ? grp.querySelectorAll("option") : [];
        var anyVisible = Array.prototype.some.call(opts, function (o) { return !o.hidden; });
        grp.hidden = !anyVisible;
      });
    }

    function applyStepFilters() {
      var selects = document.querySelectorAll("#chain-steps-container select.chain-step-select");
      Array.prototype.forEach.call(selects, applyStepFiltersToSelect);
    }

    function renumber() {
      var rows = document.querySelectorAll("#chain-steps-container .chain-step-row");
      rows.forEach(function (row, idx) {
        var n = idx + 1;
        var badge = row.querySelector(".chain-step-num");
        if (badge) badge.textContent = String(n);
        var up = row.querySelector('[data-chain-move="-1"]');
        if (up) {
          up.setAttribute("aria-label", t("ui.js.chain_move_up", { step: n }));
          up.setAttribute("title", t("ui.js.chain_move_up", { step: n }));
        }
        var down = row.querySelector('[data-chain-move="1"]');
        if (down) {
          down.setAttribute("aria-label", t("ui.js.chain_move_down", { step: n }));
          down.setAttribute("title", t("ui.js.chain_move_down", { step: n }));
        }
        var remove = row.querySelector("[data-chain-remove]");
        if (remove) {
          remove.setAttribute("aria-label", t("ui.js.chain_remove", { step: n }));
          remove.setAttribute("title", t("ui.js.chain_remove", { step: n }));
        }
        var sel = row.querySelector("select.chain-step-select");
        if (sel) {
          // Always reassign: after a move/remove rows keep their old numeric
          // ids, so the static <label for="chain-step-select-0"> must be
          // re-pointed at whichever select now occupies row 0.
          sel.id = "chain-step-select-" + idx;
          sel.setAttribute("aria-label", t("ui.js.chain_step_select", { step: n }));
        }
        updateStepMeta(row);
      });
    }

    function addStep() {
      var tpl = document.getElementById("chain-step-template");
      if (!tpl) return;
      var clone = tpl.content.firstElementChild.cloneNode(true);
      var sel = clone.querySelector("select");
      if (sel) {
        sel.value = "";
        applyStepFiltersToSelect(sel);
      }
      container.appendChild(clone);
      renumber();
      if (sel) sel.dispatchEvent(new Event("change", { bubbles: true }));
    }

    function removeStep(btn) {
      var rows = container.querySelectorAll(".chain-step-row");
      if (rows.length <= 1) return;
      var row = btn.closest ? btn.closest(".chain-step-row") : null;
      if (row) row.remove();
      renumber();
      container.dispatchEvent(new Event("change", { bubbles: true }));
    }

    function moveStep(btn, dir) {
      var row = btn.closest ? btn.closest(".chain-step-row") : null;
      if (!row) return;
      var parent = row.parentNode;
      if (dir < 0 && row.previousElementSibling) {
        parent.insertBefore(row, row.previousElementSibling);
      } else if (dir > 0 && row.nextElementSibling) {
        parent.insertBefore(row.nextElementSibling, row);
      }
      renumber();
      container.dispatchEvent(new Event("change", { bubbles: true }));
    }

    function setSteps(stepIds) {
      var tpl = document.getElementById("chain-step-template");
      if (!tpl || !Array.isArray(stepIds) || stepIds.length === 0) return;
      container.innerHTML = "";
      stepIds.forEach(function (jobId) {
        var row = tpl.content.firstElementChild.cloneNode(true);
        var sel = row.querySelector("select");
        if (sel) sel.value = jobId;
        container.appendChild(row);
        if (sel) sel.dispatchEvent(new Event("change", { bubbles: true }));
      });
      renumber();
    }

    function repoBaseName(repoPath) {
      var cleaned = String(repoPath || "").trim().replace(/[\\/]+$/, "");
      if (!cleaned) return "other";
      var parts = cleaned.split(/[\\/]/);
      return parts[parts.length - 1] || "other";
    }

    function appendJobOption(job) {
      var label = job.name + " (" + job.id + " · " + job.agent_type + ")";
      var repo = repoBaseName(job.repo_dir || job.repo_path);
      var tpl = document.getElementById("chain-step-template");
      var selects = Array.prototype.slice.call(document.querySelectorAll("#chain-steps-container select.chain-step-select"));
      if (tpl) {
        var tplSel = tpl.content.querySelector("select.chain-step-select");
        if (tplSel) selects.push(tplSel);
      }
      selects.forEach(function (sel) {
        var exists = Array.prototype.some.call(sel.options, function (o) { return o.value === job.id; });
        if (!exists) {
          var opt = document.createElement("option");
          opt.value = job.id;
          opt.textContent = label;
          opt.setAttribute("data-repo", repo);
          opt.setAttribute("data-agent", job.agent_type || "");
          if (job.timeout_sec) opt.setAttribute("data-timeout", String(job.timeout_sec));
          opt.setAttribute("data-job-id", job.id);
          var group = null;
          if (sel.querySelectorAll) {
            var groups = sel.querySelectorAll("optgroup");
            for (var gi = 0; gi < groups.length; gi += 1) {
              if (groups[gi].getAttribute("data-repo-group") === repo) {
                group = groups[gi];
                break;
              }
            }
            if (!group && groups.length > 0) {
              group = document.createElement("optgroup");
              group.label = repo;
              group.setAttribute("data-repo-group", repo);
              sel.appendChild(group);
            }
          }
          (group || sel).appendChild(opt);
        }
      });
      var repoFilter = document.getElementById("chain-step-repo-filter");
      if (repoFilter && repoFilter.options) {
        var hasRepo = Array.prototype.some.call(repoFilter.options, function (o) { return o.value === repo; });
        if (!hasRepo) {
          var rOpt = document.createElement("option");
          rOpt.value = repo;
          rOpt.textContent = repo;
          repoFilter.appendChild(rOpt);
        }
      }
      applyStepFilters();
    }

    function renderSuggestedJobs(jobs, plannedSteps) {
      pendingSuggestedJobs = Array.isArray(jobs) ? jobs : [];
      pendingPlannedSteps = Array.isArray(plannedSteps) ? plannedSteps : [];

      var box = document.getElementById("ai-draft-suggested");
      var list = document.getElementById("ai-draft-suggested-list");
      if (!box || !list) return;

      list.innerHTML = "";
      if (pendingSuggestedJobs.length === 0) {
        box.hidden = true;
        return;
      }

      var allowedModes = ["read_only", "worktree_write", "worktree_autonomous"];

      pendingSuggestedJobs.forEach(function (job) {
        var item = document.createElement("div");
        item.className = "ai-suggested-item";

        var title = document.createElement("div");
        title.className = "cell-title-row";
        var strong = document.createElement("strong");
        strong.textContent = job.name;
        var idCode = document.createElement("code");
        idCode.textContent = job.id;
        var agentBadge = document.createElement("span");
        agentBadge.className = "badge badge-neutral";
        agentBadge.textContent = job.agent_type;
        // Draft modes come from an AI response; whitelist before using one in a
        // translation key or CSS class so an unexpected value cannot steer them.
        var mode = allowedModes.indexOf(job.workspace_mode) >= 0 ? job.workspace_mode : "read_only";
        var modeBadge = document.createElement("span");
        modeBadge.className = "badge " + (mode === "read_only" ? "badge-neutral" : "badge-warn");
        modeBadge.textContent = t("ui.js.suggested_mode_" + mode);
        title.appendChild(strong);
        title.appendChild(idCode);
        title.appendChild(agentBadge);
        title.appendChild(modeBadge);

        var promptPrev = document.createElement("div");
        promptPrev.className = "cell-sub";
        promptPrev.textContent = (job.audit_prompt || "").slice(0, 140);

        item.appendChild(title);
        item.appendChild(promptPrev);
        if (mode !== "read_only") {
          var modeHint = document.createElement("div");
          modeHint.className = "cell-sub ai-suggested-mode-warn";
          modeHint.textContent = t("ui.js.suggested_mode_hint_" + mode);
          item.appendChild(modeHint);
        }
        list.appendChild(item);
      });

      box.hidden = false;
    }

    function createSuggestedJobs() {
      var panel = document.getElementById("ai-draft-panel");
      var statusEl = document.getElementById("ai-draft-status");
      var btn = document.getElementById("ai-create-jobs-btn");
      var box = document.getElementById("ai-draft-suggested");
      if (!panel || !btn || pendingSuggestedJobs.length === 0) return;

      var origLabel = btn.textContent;
      btn.disabled = true;
      btn.textContent = panel.getAttribute("data-msg-creating-jobs") || "Creating jobs…";

      fetch("/api/jobs", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        // The user has reviewed the drafted suggestions by clicking
        // "Create jobs"; write/autonomous workspace modes require consent.
        body: JSON.stringify({
          jobs: pendingSuggestedJobs,
          confirm_workspace_mode: "1"
        })
      })
        .then(function (res) {
          // A non-2xx response can still carry JSON without ok/errors; keep
          // res.ok so HTTP failures are never reported as success.
          if (!res || typeof res.json !== "function") {
            return { responseOk: Boolean(res && res.ok), data: {} };
          }
          return res.json().then(function (data) {
            return { responseOk: res.ok, data: data || {} };
          }, function () {
            return { responseOk: res.ok, data: {} };
          });
        })
        .then(function (result) {
          var data = result.data || {};
          var created = Array.isArray(data.created) ? data.created : [];
          var errors = Array.isArray(data.errors) ? data.errors : [];
          var failed = !result.responseOk || data.ok === false || errors.length > 0;

          // Always adopt successfully saved jobs, even in a partial batch.
          created.forEach(appendJobOption);
          if (created.length > 0 && pendingPlannedSteps.length > 0) {
            setSteps(pendingPlannedSteps);
          }

          if (statusEl) {
            statusEl.hidden = false;
            if (failed) {
              statusEl.className = "ai-draft-status alert alert-error";
              var errMsg = errors.length > 0 ? errors.join("; ") : (data.error || "Failed to create jobs");
              statusEl.textContent = errMsg + (created.length > 0
                ? " (" + (panel.getAttribute("data-msg-jobs-created") || "Created jobs: %{jobs}").replace("%{jobs}", created.map(function (j) { return j.id; }).join(", ")) + ")"
                : "");
            } else {
              statusEl.className = "ai-draft-status alert alert-notice";
              var tpl = panel.getAttribute("data-msg-jobs-created") || "Created jobs: %{jobs}";
              statusEl.textContent = tpl.replace("%{jobs}", created.map(function (j) { return j.id; }).join(", ") || "OK");
            }
          }

          if (failed) return;
          if (box) box.hidden = true;
          pendingSuggestedJobs = [];
        })
        .catch(function (err) {
          if (statusEl) {
            statusEl.hidden = false;
            statusEl.className = "ai-draft-status alert alert-error";
            statusEl.textContent = err.message || String(err);
          }
        })
        .then(function () {
          btn.disabled = false;
          btn.textContent = origLabel;
        });
    }

    // Delegation covers rows cloned from the template as well.
    container.addEventListener("click", function (e) {
      if (!e.target.closest) return;
      var moveBtn = e.target.closest("[data-chain-move]");
      if (moveBtn) {
        moveStep(moveBtn, parseInt(moveBtn.getAttribute("data-chain-move"), 10));
        return;
      }
      var removeBtn = e.target.closest("[data-chain-remove]");
      if (removeBtn) removeStep(removeBtn);
    });

    container.addEventListener("change", function (e) {
      if (!e.target || !e.target.closest) return;
      var row = e.target.closest(".chain-step-row");
      if (row) updateStepMeta(row);
    });

    var repoFilterEl = document.getElementById("chain-step-repo-filter");
    if (repoFilterEl) repoFilterEl.addEventListener("change", applyStepFilters);

    var searchFilterEl = document.getElementById("chain-step-search");
    if (searchFilterEl) searchFilterEl.addEventListener("input", applyStepFilters);

    var chainIdEl = document.getElementById("chain_id");
    var chainNameEl = document.getElementById("chain_name");
    var chainIdTouched = Boolean(chainIdEl && chainIdEl.value.trim() !== "");
    if (chainIdEl && !chainIdEl.readOnly && chainNameEl) {
      chainIdEl.addEventListener("input", function () {
        chainIdTouched = chainIdEl.value.trim() !== "";
      });
      chainNameEl.addEventListener("input", function () {
        if (!chainIdTouched) {
          chainIdEl.value = window.klimSlugify(chainNameEl.value);
          clearFieldValidity(chainIdEl, false);
        }
      });
    }

    var chainCronEl = document.getElementById("chain_cron");
    var cronPresetBtns = document.querySelectorAll("[data-cron-preset]");
    function syncCronPresets() {
      if (!chainCronEl) return;
      var val = chainCronEl.value.trim();
      Array.prototype.forEach.call(cronPresetBtns, function (btn) {
        btn.classList.toggle("is-active", (btn.getAttribute("data-cron-preset") || "") === val);
      });
    }
    if (chainCronEl && cronPresetBtns.length > 0) {
      Array.prototype.forEach.call(cronPresetBtns, function (btn) {
        btn.addEventListener("click", function () {
          chainCronEl.value = btn.getAttribute("data-cron-preset") || "";
          clearFieldValidity(chainCronEl);
          syncCronPresets();
        });
      });
      chainCronEl.addEventListener("input", syncCronPresets);
      syncCronPresets();
    }

    var addBtn = document.getElementById("chain-add-step-btn");
    if (addBtn) addBtn.addEventListener("click", addStep);

    var createBtn = document.getElementById("ai-create-jobs-btn");
    if (createBtn) createBtn.addEventListener("click", createSuggestedJobs);

    renumber();

    bindAiDraft(function (d, data) {
      var idEl = document.getElementById("chain_id");
      var nameEl = document.getElementById("chain_name");
      var descEl = document.getElementById("chain_description");
      var cronEl = document.getElementById("chain_cron");
      var handoffEl = document.getElementById("chain_handoff_mode");
      var stopEl = document.querySelector('input[name="stop_on_error"]');
      var enabledEl = document.querySelector('input[name="enabled"]');

      if (idEl && !idEl.readOnly && d.id) {
        chainIdTouched = true;
        idEl.value = d.id;
        clearFieldValidity(idEl);
      }
      if (nameEl && d.name) { nameEl.value = d.name; clearFieldValidity(nameEl); }
      if (descEl && typeof d.description === "string") { descEl.value = d.description; clearFieldValidity(descEl); }
      if (cronEl && typeof d.cron_expr === "string") {
        cronEl.value = d.cron_expr;
        clearFieldValidity(cronEl);
        syncCronPresets();
      }
      if (handoffEl && d.handoff_mode) { handoffEl.value = d.handoff_mode; clearFieldValidity(handoffEl); }
      if (stopEl && typeof d.stop_on_error === "boolean") { stopEl.checked = d.stop_on_error; clearFieldValidity(stopEl); }
      if (enabledEl && typeof d.enabled === "boolean") { enabledEl.checked = d.enabled; clearFieldValidity(enabledEl); }
      if (Array.isArray(d.steps) && d.steps.length > 0) setSteps(d.steps);
      renderSuggestedJobs(data.suggested_new_jobs || [], d.planned_steps || d.steps || []);

      if (Array.isArray(data.missing_steps) && data.missing_steps.length > 0) {
        var panel = document.getElementById("ai-draft-panel");
        var msgMissing = (panel && panel.getAttribute("data-msg-missing")) || "Missing jobs:";
        return " (" + msgMissing + " " + data.missing_steps.join(", ") + ")";
      }
      return "";
    }, "/api/chains/draft");
  }

  KlimUI.initChainForm = initChainForm;
})();
