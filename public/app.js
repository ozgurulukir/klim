(function () {
  "use strict";

  // Slugify for id fields (Turkish characters folded to ASCII).
  window.klimSlugify = function (text) {
    var map = { "ç": "c", "ğ": "g", "ı": "i", "İ": "i", "ö": "o", "ş": "s", "ü": "u", "Ç": "c", "Ğ": "g", "Ö": "o", "Ş": "s", "Ü": "u" };
    return String(text || "")
      .replace(/[çğıİöşüÇĞÖŞÜ]/g, function (ch) { return map[ch] || ch; })
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 64);
  };

  // BEGIN agent preview assembly (pure; shared by the job form and node tests)
  window.klimHasFlagInArgs = function (rawArgs, flags) {
    if (!rawArgs) return false;
    var tokens = rawArgs.trim().split(/\s+/);
    return tokens.some(function (tok) {
      var head = tok.split("=")[0];
      var names = [];
      if (head.indexOf("--") === 0) {
        names = [head];
      } else if (/^-[A-Za-z]/.test(head)) {
        names = [head];
        if (head.length > 2) names.push(head.slice(0, 2));
      }
      return names.some(function (name) { return flags.indexOf(name) !== -1; });
    });
  };

  // Renders the job-form command preview from an AgentRegistry preview_spec.
  // opts: { bin, model, args, repoDir, writeMode }. No DOM access, so the
  // test suite can execute this exact assembly under node.
  window.klimBuildCommandPreview = function (spec, opts) {
    spec = spec || {};
    opts = opts || {};
    var hasFlag = window.klimHasFlagInArgs;
    var components = {
      prefix: spec.prefix || [],
      model: spec.model_flag && opts.model ? [spec.model_flag, opts.model] : [],
      args: opts.args ? [opts.args] : [],
      write_mode: opts.writeMode && spec.write_mode_flag && !hasFlag(opts.args, spec.write_mode_suppress_flags || []) ? spec.write_mode_flag : [],
      read_only: !opts.writeMode && spec.read_only_flag ? spec.read_only_flag : [],
      sandbox: [],
      dir: [],
      prompt: spec.prompt_args || ['"<prompt>"']
    };
    if (spec.sandbox && spec.sandbox.flag && (!opts.writeMode || !hasFlag(opts.args, spec.sandbox.suppress_flags || []))) {
      components.sandbox = [spec.sandbox.flag, opts.writeMode ? spec.sandbox.write_value : spec.sandbox.read_only_value];
    }
    if (spec.dir_flag && opts.repoDir && !hasFlag(opts.args, spec.dir_suppress_flags || [])) {
      components.dir = [spec.dir_flag, opts.repoDir];
    }
    var order = spec.order || ["prefix", "model", "args", "write_mode", "read_only", "sandbox", "dir", "prompt"];
    var parts = [opts.bin];
    order.forEach(function (name) {
      (components[name] || []).forEach(function (tok) { parts.push(tok); });
    });
    return parts;
  };
  // END agent preview assembly

  // Client-side strings. There is no global t() in the browser, so these
  // mirror the ui.js.* keys from locales/en.yml and locales/tr.yml and are
  // selected using the locale carried by the <html> element.
  var I18N_STRINGS = {
    en: {
      "ui.js.clipboard_copied": "Copied",
      "ui.js.clipboard_failed": "Could not copy",
      "ui.js.line_char_count": "%{lines} lines · %{chars} characters",
      "ui.js.poll_pause": "Pause",
      "ui.js.poll_resume": "Resume monitoring",
      "ui.js.validation_value_missing": "Please fill out this field.",
      "ui.js.validation_pattern_mismatch": "Please enter a valid format.",
      "ui.js.validation_range_underflow": "Value must be at least %{min}.",
      "ui.js.validation_range_overflow": "Value must be at most %{max}.",
      "ui.js.validation_bad_input": "Please enter a valid number.",
      "ui.js.chain_move_up": "Move step %{step} up",
      "ui.js.chain_move_down": "Move step %{step} down",
      "ui.js.chain_remove": "Remove step %{step}",
      "ui.js.chain_step_select": "Job for step %{step}",
      "ui.js.confirm_title": "Please confirm",
      "ui.js.time_just_now": "just now",
      "ui.js.time_minutes_ago": "%{count}m ago",
      "ui.js.time_hours_ago": "%{count}h ago",
      "ui.js.time_days_ago": "%{count}d ago",
      "ui.js.suggested_mode_read_only": "Read-only",
      "ui.js.suggested_mode_worktree_write": "Worktree write",
      "ui.js.suggested_mode_worktree_autonomous": "Autonomous",
      "ui.js.suggested_mode_hint_worktree_write": "Creates local commits on an isolated klim/... branch; never pushes to remotes.",
      "ui.js.suggested_mode_hint_worktree_autonomous": "May push its isolated klim/... branch and open or merge PRs via gh/glab."
    },
    tr: {
      "ui.js.clipboard_copied": "Kopyalandı",
      "ui.js.clipboard_failed": "Kopyalanamadı",
      "ui.js.line_char_count": "%{lines} satır · %{chars} karakter",
      "ui.js.poll_pause": "Duraklat",
      "ui.js.poll_resume": "İzlemeyi Sürdür",
      "ui.js.validation_value_missing": "Lütfen bu alanı doldurun.",
      "ui.js.validation_pattern_mismatch": "Lütfen geçerli bir biçim girin.",
      "ui.js.validation_range_underflow": "Değer en az %{min} olmalıdır.",
      "ui.js.validation_range_overflow": "Değer en fazla %{max} olmalıdır.",
      "ui.js.validation_bad_input": "Lütfen geçerli bir sayı girin.",
      "ui.js.chain_move_up": "%{step}. adımı yukarı taşı",
      "ui.js.chain_move_down": "%{step}. adımı aşağı taşı",
      "ui.js.chain_remove": "%{step}. adımı kaldır",
      "ui.js.chain_step_select": "%{step}. adım için iş",
      "ui.js.confirm_title": "Lütfen onaylayın",
      "ui.js.time_just_now": "az önce",
      "ui.js.time_minutes_ago": "%{count} dk önce",
      "ui.js.time_hours_ago": "%{count} saat önce",
      "ui.js.time_days_ago": "%{count} gün önce",
      "ui.js.suggested_mode_read_only": "Salt-okunur",
      "ui.js.suggested_mode_worktree_write": "Worktree yazma",
      "ui.js.suggested_mode_worktree_autonomous": "Otonom",
      "ui.js.suggested_mode_hint_worktree_write": "İzole klim/... dalında yerel commit oluşturur; uzak depoya asla push yapmaz.",
      "ui.js.suggested_mode_hint_worktree_autonomous": "İzole klim/... dalını pushlayabilir ve gh/glab ile PR açıp merge edebilir."
    }
  };

  var i18nBridgeCache = { raw: null, parsed: {} };

  function serverI18nStrings() {
    var root = document.documentElement;
    var encoded = root && root.getAttribute("data-i18n");
    if (!encoded) return {};
    if (i18nBridgeCache.raw === encoded) return i18nBridgeCache.parsed;
    var parsed = {};
    try {
      parsed = JSON.parse(encoded) || {};
    } catch (e) {
      parsed = {};
    }
    i18nBridgeCache = { raw: encoded, parsed: parsed };
    return parsed;
  }

  function t(key, vars) {
    var root = document.documentElement;
    var locale = ((root && (root.getAttribute("data-locale") || root.lang)) || "en").split("-")[0];
    var serverStrings = serverI18nStrings();
    // The bridge carries per-locale leaf keys (e.g. poll_pause) while the
    // built-in dict is keyed by full names (ui.js.poll_pause); resolve both.
    var shortKey = key.replace(/^ui\.js\./, "");
    var text = (serverStrings[locale] || {})[shortKey];
    if (text === undefined) text = (serverStrings.en || {})[shortKey];
    if (text === undefined) text = (I18N_STRINGS[locale] || {})[key];
    if (text === undefined) text = (I18N_STRINGS.en || {})[key];
    if (text === undefined) return key;
    if (vars) {
      Object.keys(vars).forEach(function (name) {
        text = text.split("%{" + name + "}").join(String(vars[name]));
      });
    }
    return text;
  }

  // Clear a stale custom validity message and notify dirty tracking/listeners
  // after a programmatic value change (AI drafts, auto-slug, step builder).
  // Pass notify=false when the field's own input listener must not interpret
  // a programmatic update as a user edit.
  function clearFieldValidity(field, notify) {
    if (!field || typeof field.setCustomValidity !== "function") return;
    field.setCustomValidity("");
    if (notify === false) return;
    field.dispatchEvent(new Event("input", { bubbles: true }));
    field.dispatchEvent(new Event("change", { bubbles: true }));
  }

  // 1. Format <time data-iso="..."> using user's locale via Intl.DateTimeFormat
  // with relative wording for recent timestamps; the full ISO date stays in title.
  function formatTimestamps() {
    var nodes = document.querySelectorAll("time[data-iso]");
    if (!nodes.length || typeof Intl === "undefined") return;

    var root = document.documentElement;
    var locale = root.getAttribute("data-intl-locale") || (root.lang === "tr" ? "tr-TR" : "en-US");
    var formatter = new Intl.DateTimeFormat(locale, {
      year: "numeric",
      month: "short",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false
    });
    var now = Date.now();

    nodes.forEach(function (el) {
      var iso = el.getAttribute("data-iso");
      if (!iso) return;
      if (!el.getAttribute("title")) el.setAttribute("title", iso);
      var parsed = new Date(iso);
      if (isNaN(parsed.getTime())) return;

      var elapsed = now - parsed.getTime();
      var relative = null;
      // Clamp small negative elapsed (clock skew) to "just now"; large
      // future stamps keep the absolute date below.
      if (elapsed >= -60000 && elapsed < 7 * 24 * 60 * 60 * 1000) {
        var minutes = Math.floor(elapsed / 60000);
        var hours = Math.floor(elapsed / 3600000);
        var days = Math.floor(elapsed / 86400000);
        if (minutes < 1) relative = t("ui.js.time_just_now");
        else if (minutes < 60) relative = t("ui.js.time_minutes_ago", { count: minutes });
        else if (hours < 24) relative = t("ui.js.time_hours_ago", { count: hours });
        else relative = t("ui.js.time_days_ago", { count: days });
      }
      el.textContent = relative || formatter.format(parsed);
    });
  }

  // 2. Dismissible alerts & strip notice/error query params so reload does not replay them
  function initAlerts() {
    document.querySelectorAll("[data-dismiss-alert]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        var alertBox = btn.closest(".alert");
        if (alertBox) alertBox.remove();
      });
    });

    if (window.history && typeof window.history.replaceState === "function") {
      var url = new URL(window.location.href);
      if (url.searchParams.has("notice") || url.searchParams.has("error")) {
        url.searchParams.delete("notice");
        url.searchParams.delete("error");
        window.history.replaceState({}, document.title, url.pathname + url.search + url.hash);
      }
    }
  }

  // 3. Clipboard copy buttons (data-copy-target="#id", data-copy-text="...", or data-copy-url="/reports?...")
  function initCopyButtons() {
    document.querySelectorAll("[data-copy-target], [data-copy-text], [data-copy-url]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        var originalText = btn.textContent;
        var resolveText;

        if (btn.hasAttribute("data-copy-text")) {
          resolveText = Promise.resolve(btn.getAttribute("data-copy-text") || "");
        } else if (btn.hasAttribute("data-copy-target")) {
          var target = document.querySelector(btn.getAttribute("data-copy-target"));
          resolveText = Promise.resolve(target ? target.textContent : "");
        } else if (btn.hasAttribute("data-copy-url")) {
          btn.disabled = true;
          resolveText = fetch(btn.getAttribute("data-copy-url")).then(function (r) {
            if (!r.ok) throw new Error("fetch failed");
            return r.text();
          });
        }

        if (!resolveText) return;

        resolveText
          .then(function (text) {
            if (navigator.clipboard && navigator.clipboard.writeText) {
              return navigator.clipboard.writeText(text);
            }
            var ta = document.createElement("textarea");
            ta.value = text;
            ta.setAttribute("readonly", "");
            ta.style.position = "fixed";
            ta.style.opacity = "0";
            document.body.appendChild(ta);
            ta.select();
            document.execCommand("copy");
            document.body.removeChild(ta);
          })
          .then(function () {
            btn.disabled = false;
            btn.textContent = t("ui.js.clipboard_copied");
            setTimeout(function () {
              btn.textContent = originalText;
            }, 1800);
          })
          .catch(function () {
            btn.disabled = false;
            btn.textContent = t("ui.js.clipboard_failed");
            setTimeout(function () {
              btn.textContent = originalText;
            }, 1800);
          });
      });
    });
  }

  // 4. Unsaved changes warning on forms marked with data-track-dirty
  function initDirtyForms() {
    var dirty = false;

    document.querySelectorAll("form[data-track-dirty]").forEach(function (form) {
      form.addEventListener("input", function () {
        dirty = true;
      });
      form.addEventListener("change", function () {
        dirty = true;
      });
      form.addEventListener("submit", function () {
        dirty = false;
      });
    });

    window.addEventListener("beforeunload", function (e) {
      if (!dirty) return;
      e.preventDefault();
      e.returnValue = "";
    });
  }

  // 5. Submit feedback (prevents accidental double submits)
  function initSubmitFeedback() {
    document.querySelectorAll("form[data-submitting-label]").forEach(function (form) {
      form.addEventListener("submit", function (e) {
        if (e.defaultPrevented) return;
        var label = form.getAttribute("data-submitting-label");
        var btn = form.querySelector('button[type="submit"]');
        if (btn && label) {
          btn.disabled = true;
          btn.textContent = label;
        }
      });
    });
  }

  // 6. Code & prompt textarea ergonomics (Tab inserts 2 spaces for code + live line counter)
  function initCodeTextareas() {
    document.querySelectorAll("textarea.code-input, textarea[data-line-counter]").forEach(function (ta) {
      var counterId = ta.getAttribute("data-line-counter");
      var counterEl = counterId ? document.getElementById(counterId) : null;

      function updateCount() {
        if (!counterEl) return;
        var lines = ta.value === "" ? 0 : ta.value.split("\n").length;
        counterEl.textContent = t("ui.js.line_char_count", { lines: lines, chars: ta.value.length });
      }

      if (ta.classList.contains("code-input")) {
        ta.addEventListener("keydown", function (e) {
          if (e.key === "Tab" && !e.shiftKey && !e.ctrlKey && !e.metaKey) {
            e.preventDefault();
            var start = ta.selectionStart;
            var end = ta.selectionEnd;
            ta.value = ta.value.substring(0, start) + "  " + ta.value.substring(end);
            ta.selectionStart = ta.selectionEnd = start + 2;
            ta.dispatchEvent(new Event("input", { bubbles: true }));
          }
        });
      }

      ta.addEventListener("input", updateCount);
      updateCount();
    });
  }

  // 7. Adaptive live polling on the dashboard. Runs even when no banner is
  // present (i.e. nothing is running yet) so a newly started job is noticed.
  function initLivePolling() {
    var isDashboard = Boolean(document.body && document.body.dataset && document.body.dataset.page === "dashboard");
    if (!isDashboard) return;

    var toggleBtn = document.getElementById("live-poll-toggle");
    var paused = false;
    var timer = null;
    // Seed from the server-rendered dashboard state instead of waiting for the
    // first poll: a job finishing during the initial 3s window would otherwise
    // be absorbed into the baseline and leave a stale "Running" banner.
    var pollState = document.getElementById("dashboard-poll-state");
    var baseline = pollState ? {
      total: parseInt(pollState.getAttribute("data-total-runs") || "0", 10) || 0,
      running: (pollState.getAttribute("data-running-ids") || "").split(",").filter(Boolean).sort().join(","),
      lastRunAt: pollState.getAttribute("data-last-run-at") || null
    } : null;

    if (toggleBtn) {
      toggleBtn.addEventListener("click", function () {
        paused = !paused;
        toggleBtn.textContent = paused ? t("ui.js.poll_resume") : t("ui.js.poll_pause");
      });
    }

    function focusInField() {
      var el = document.activeElement;
      if (!el || !el.tagName) return false;
      var tag = el.tagName.toLowerCase();
      return tag === "input" || tag === "textarea" || tag === "select";
    }

    function schedule(delay) {
      clearTimeout(timer);
      timer = setTimeout(poll, delay);
    }

    function poll() {
      if (paused || document.hidden || focusInField() || (document.querySelector && document.querySelector("dialog[open]"))) {
        schedule(3000);
        return;
      }

      fetch("/api/status", { cache: "no-store" })
        .then(function (r) { return r.json(); })
        .then(function (data) {
          if (paused || document.hidden || focusInField() || (document.querySelector && document.querySelector("dialog[open]"))) {
            schedule(3000);
            return;
          }
          var running = (data.running_job_ids || []).slice().sort().join(",");
          var current = { total: data.total_runs, running: running, lastRunAt: data.last_run_at || null };
          if (baseline === null) {
            baseline = current;
          } else if (current.total !== baseline.total || current.running !== baseline.running || current.lastRunAt !== baseline.lastRunAt) {
            window.location.reload();
            return;
          }
          schedule(current.running ? 3000 : 12000);
        })
        .catch(function () {
          // Ignore transient polling errors; retry at the idle cadence.
          schedule(12000);
        });
    }

    schedule(3000);
  }

  // 8. Turkish native validation messages (replaces browser English "Please fill out this field.")
  // Delegated so chain-step rows cloned from <template> after DOMContentLoaded
  // get the same validation; `invalid` does not bubble, so listen in capture phase.
  function initTurkishValidation() {
    document.addEventListener("invalid", function (e) {
      var field = e.target;
      if (!field || !field.validity || typeof field.setCustomValidity !== "function") return;
      var v = field.validity;
      if (v.valueMissing) {
        field.setCustomValidity(t("ui.js.validation_value_missing"));
      } else if (v.patternMismatch) {
        field.setCustomValidity(field.getAttribute("data-pattern-msg") || t("ui.js.validation_pattern_mismatch"));
      } else if (v.rangeUnderflow) {
        field.setCustomValidity(t("ui.js.validation_range_underflow", { min: field.min }));
      } else if (v.rangeOverflow) {
        field.setCustomValidity(t("ui.js.validation_range_overflow", { max: field.max }));
      } else if (v.badInput) {
        field.setCustomValidity(t("ui.js.validation_bad_input"));
      } else {
        field.setCustomValidity("");
      }
    }, true);

    function clearValidity(e) {
      if (e.target && typeof e.target.setCustomValidity === "function") {
        e.target.setCustomValidity("");
      }
    }
    document.addEventListener("input", clearValidity);
    document.addEventListener("change", clearValidity);
  }

  // 9. Confirm dialogs: forms carrying data-confirm="message". Capture
  // phase so a declined confirm marks the event prevented before the
  // per-form submit-feedback handler (section 5) sees it.
  function initConfirmForms() {
    var dialog = document.getElementById("confirm-dialog");
    var messageEl = document.getElementById("confirm-dialog-message");
    var pendingForm = null;
    var pendingTrigger = null;
    var approvedForm = null;

    function closeDialog() {
      if (dialog && typeof dialog.close === "function" && dialog.open) dialog.close();
      pendingForm = null;
      if (pendingTrigger && typeof pendingTrigger.focus === "function") pendingTrigger.focus();
      pendingTrigger = null;
    }

    if (dialog && typeof dialog.showModal === "function") {
      var cancelBtn = dialog.querySelector("[data-confirm-cancel]");
      var acceptBtn = dialog.querySelector("[data-confirm-accept]");

      if (cancelBtn) cancelBtn.addEventListener("click", closeDialog);
      if (acceptBtn) acceptBtn.addEventListener("click", function () {
        var form = pendingForm;
        closeDialog();
        if (!form) return;
        approvedForm = form;
        var trigger = form.querySelector('button[type="submit"]');
        if (typeof form.requestSubmit === "function") form.requestSubmit(trigger);
        else form.submit();
        setTimeout(function () { approvedForm = null; }, 0);
      });
      dialog.addEventListener("cancel", function (e) {
        e.preventDefault();
        closeDialog();
      });
      dialog.addEventListener("click", function (e) {
        if (e.target !== dialog || typeof dialog.getBoundingClientRect !== "function") return;
        var rect = dialog.getBoundingClientRect();
        // A click on the dialog's own padding also has e.target === dialog;
        // only coordinates outside the box mean the user hit the backdrop.
        var outside = e.clientX < rect.left || e.clientX > rect.right ||
          e.clientY < rect.top || e.clientY > rect.bottom;
        if (outside) closeDialog();
      });
    }

    document.addEventListener("submit", function (e) {
      var form = e.target;
      if (!form || !form.hasAttribute || !form.hasAttribute("data-confirm")) return;
      if (approvedForm === form) {
        approvedForm = null;
        return;
      }
      var message = form.getAttribute("data-confirm") || "";
      if (dialog && typeof dialog.showModal === "function") {
        e.preventDefault();
        if (dialog.open) return;
        pendingForm = form;
        pendingTrigger = e.submitter || form.querySelector('button[type="submit"]');
        if (messageEl) messageEl.textContent = message;
        dialog.showModal();
        var cancelBtn = dialog.querySelector("[data-confirm-cancel]");
        if (cancelBtn && typeof cancelBtn.focus === "function") cancelBtn.focus();
      } else if (!window.confirm(message)) {
        e.preventDefault();
      }
    }, true);
  }

  // 10. Print buttons (data-print)
  function initPrintButtons() {
    document.querySelectorAll("[data-print]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        window.print();
      });
    });
  }

  // 11. Unified log workbench: structured/raw mode toggle, synchronized search,
  // wrap toggle, and live match count.
  function initLogs() {
    document.querySelectorAll("[data-log-workbench]").forEach(function (root) {
      var searchInput = root.querySelector("[data-log-search]");
      var countEl = root.querySelector("[data-log-count]");
      var structuredWrap = root.querySelector("[data-log-structured]");
      var rawWrap = root.querySelector("[data-log-raw]");
      var emptyFilterEl = root.querySelector("[data-log-empty-filter]");
      var pre = root.querySelector("[data-raw-log]");
      var wrapBtn = root.querySelector("[data-log-wrap]");
      var modeBtns = root.querySelectorAll("[data-log-mode]");
      var items = Array.prototype.slice.call(root.querySelectorAll("[data-log-item]"));
      var labelNoMatch = root.getAttribute("data-label-no-match") || "No matches.";

      root.querySelectorAll("[data-stop-summary]").forEach(function (link) {
        link.addEventListener("click", function (e) {
          e.stopPropagation();
        });
      });

      if (!pre || !structuredWrap || !rawWrap) return;

      var rawFull = pre.textContent;
      var rawLines = rawFull.split("\n");
      var totalCount = countEl ? parseInt(countEl.getAttribute("data-total"), 10) || items.length : items.length;
      var mode = "structured";
      var wrapped = true;

      function setMode(nextMode, syncUrl) {
        mode = nextMode === "raw" ? "raw" : "structured";
        var isRaw = mode === "raw";
        structuredWrap.hidden = isRaw;
        rawWrap.hidden = !isRaw;
        if (wrapBtn) wrapBtn.hidden = !isRaw;
        modeBtns.forEach(function (btn) {
          var active = btn.getAttribute("data-log-mode") === mode;
          btn.classList.toggle("is-active", active);
          btn.setAttribute("aria-pressed", active ? "true" : "false");
        });
        if (syncUrl && window.history && window.history.replaceState) {
          try {
            var url = new URL(window.location.href);
            if (isRaw) {
              url.searchParams.set("view", "raw");
            } else {
              url.searchParams.delete("view");
            }
            window.history.replaceState(null, "", url.toString());
          } catch (_) {
            // Ignore URL sync failures in restricted environments.
          }
        }
      }

      function applyFilter() {
        var q = searchInput ? searchInput.value.trim().toLowerCase() : "";
        var matchedItems = 0;

        items.forEach(function (el) {
          var hay = el.getAttribute("data-search-text") || "";
          var hit = !q || hay.indexOf(q) !== -1;
          el.hidden = !hit;
          if (hit) matchedItems += 1;
        });

        if (emptyFilterEl) {
          emptyFilterEl.hidden = matchedItems > 0 || !q;
        }

        if (!q) {
          pre.textContent = rawFull;
        } else {
          var matchedRaw = rawLines.filter(function (line) {
            return line.toLowerCase().indexOf(q) !== -1;
          });
          pre.textContent = matchedRaw.length ? matchedRaw.join("\n") : labelNoMatch;
        }

        if (countEl) {
          countEl.textContent = matchedItems + " / " + totalCount;
        }
      }

      modeBtns.forEach(function (btn) {
        btn.addEventListener("click", function () {
          setMode(btn.getAttribute("data-log-mode"), true);
        });
      });

      if (wrapBtn) {
        wrapBtn.addEventListener("click", function () {
          wrapped = !wrapped;
          pre.classList.toggle("is-wrapped", wrapped);
          pre.classList.toggle("code-block-scroll", !wrapped);
          wrapBtn.setAttribute("aria-pressed", wrapped ? "true" : "false");
          wrapBtn.classList.toggle("is-active", wrapped);
        });
        wrapBtn.classList.toggle("is-active", wrapped);
      }

      if (searchInput) {
        searchInput.addEventListener("input", applyFilter);
      }

      try {
        var params = new URLSearchParams(window.location.search);
        if (params.get("view") === "raw") {
          setMode("raw", false);
        }
      } catch (_) {
        // Default to structured view.
      }
    });
  }

  // Shared bash syntax check for the job and script forms.
  // msgs: { checking, ok, err, fail }
  function checkScriptSyntax(contentEl, statusEl, msgs) {
    if (!contentEl || !statusEl) return;
    statusEl.className = "helper-status subtle";
    statusEl.textContent = msgs.checking;
    var body = new URLSearchParams();
    body.set("content", contentEl.value);
    fetch("/api/script-check", { method: "POST", body: body })
      .then(function (r) { return r.json(); })
      .then(function (data) {
        if (data.ok) {
          statusEl.className = "helper-status text-ok";
          statusEl.textContent = msgs.ok;
        } else {
          statusEl.className = "helper-status text-err";
          statusEl.textContent = msgs.err + (data.error || "unknown error");
        }
      })
      .catch(function () {
        statusEl.className = "helper-status text-err";
        statusEl.textContent = msgs.fail;
      });
  }

  // Shared AI-draft flow for the job/prompt/script/chain forms. Each form
  // supplies a fill(draft, data) callback that copies the draft into its
  // fields and may return a suffix appended to the success message.
  function bindAiDraft(fill, defaultEndpoint) {
    var btn = document.getElementById("ai-draft-btn");
    if (!btn) return;
    btn.addEventListener("click", function () {
      runAiDraft(fill, defaultEndpoint);
    });
  }

  function runAiDraft(fill, defaultEndpoint) {
    var panel = document.getElementById("ai-draft-panel");
    var intentEl = document.getElementById("ai_draft_intent");
    var agentEl = document.getElementById("ai_draft_agent");
    var argsEl = document.getElementById("ai_draft_args");
    var btn = document.getElementById("ai-draft-btn");
    var statusEl = document.getElementById("ai-draft-status");
    if (!panel || !intentEl || !agentEl || !btn || !statusEl) return;

    var intent = intentEl.value.trim();
    if (!intent) {
      statusEl.hidden = false;
      statusEl.className = "ai-draft-status alert alert-error";
      statusEl.textContent = panel.getAttribute("data-msg-empty") || "Please enter an intent.";
      return;
    }

    var agentType = agentEl.value;
    var origLabel = btn.textContent;
    btn.disabled = true;
    btn.textContent = (panel.getAttribute("data-msg-loading") || "Drafting with %{agent}...").replace("%{agent}", agentType);
    statusEl.hidden = false;
    statusEl.className = "ai-draft-status alert alert-notice";
    statusEl.textContent = (panel.getAttribute("data-msg-waiting") || "Drafting with %{agent}...").replace("%{agent}", agentType);

    fetch(panel.getAttribute("data-endpoint") || defaultEndpoint || "/api/jobs/draft", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        intent: intent,
        agent_type: agentType,
        agent_args: argsEl ? argsEl.value.trim() : ""
      })
    })
      .then(function (res) {
        return res.json().then(function (data) {
          if (!res.ok || !data.ok) throw new Error(data.error || "Draft request failed");
          return data;
        });
      })
      .then(function (data) {
        var extra = fill(data.draft || {}, data) || "";
        var msg = (panel.getAttribute("data-msg-success") || "Form filled by %{agent}.").replace("%{agent}", data.agent_type || agentType);
        if (data.notes) msg += " " + data.notes;
        msg += extra;
        statusEl.className = "ai-draft-status alert alert-notice";
        statusEl.textContent = msg;
      })
      .catch(function (err) {
        statusEl.className = "ai-draft-status alert alert-error";
        statusEl.textContent = err.message || String(err);
      })
      .then(function () {
        btn.disabled = false;
        btn.textContent = origLabel;
      });
  }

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

  // 13. Prompt form: title -> id slug while creating, AI draft fill.
  function initPromptForm() {
    var form = document.getElementById("prompt-form");
    if (!form) return;

    var idFromAi = false;
    if (form.getAttribute("data-creating") === "true") {
      var titleInput = document.getElementById("title");
      var idInput = document.getElementById("id");
      if (titleInput && idInput) {
        var userEdited = idInput.value.trim().length > 0;
        idInput.addEventListener("input", function () {
          userEdited = idInput.value.trim().length > 0;
        });
        titleInput.addEventListener("input", function () {
          if (!userEdited && !idFromAi) {
            idInput.value = window.klimSlugify(titleInput.value);
            clearFieldValidity(idInput, false);
          }
        });
      }
    }

    bindAiDraft(function (d) {
      var idEl = document.getElementById("id");
      var titleEl = document.getElementById("title");
      var descEl = document.getElementById("description");
      var contentEl = document.getElementById("content");
      if (idEl && !idEl.readOnly && d.id) {
        idEl.value = d.id;
        idFromAi = true;
        clearFieldValidity(idEl);
      }
      if (titleEl && d.title) { titleEl.value = d.title; clearFieldValidity(titleEl); }
      if (descEl && typeof d.description === "string") { descEl.value = d.description; clearFieldValidity(descEl); }
      if (contentEl && typeof d.content === "string") {
        contentEl.value = d.content;
        clearFieldValidity(contentEl);
      }
    }, "/api/prompts/draft");
  }

  // 14. Script form: templates, bash syntax check, AI draft fill.
  function initScriptForm() {
    var form = document.getElementById("script-form");
    if (!form) return;

    var templates = {};
    try {
      templates = JSON.parse(form.getAttribute("data-templates") || "{}");
    } catch (e) {
      templates = {};
    }
    var msgs = {
      checking: form.getAttribute("data-msg-checking") || "",
      ok: form.getAttribute("data-msg-syntax-ok") || "",
      err: form.getAttribute("data-msg-syntax-err") || "",
      fail: form.getAttribute("data-msg-syntax-fail") || ""
    };

    var loadBtn = document.getElementById("load-template-btn");
    if (loadBtn) {
      loadBtn.addEventListener("click", function () {
        var key = document.getElementById("template-select").value;
        if (templates[key]) {
          var ta = document.getElementById("content");
          ta.value = templates[key];
          ta.dispatchEvent(new Event("input", { bubbles: true }));
        }
      });
    }

    var checkBtn = document.getElementById("check-bash-syntax-btn");
    if (checkBtn) {
      checkBtn.addEventListener("click", function () {
        checkScriptSyntax(document.getElementById("content"), document.getElementById("syntax-status"), msgs);
      });
    }

    bindAiDraft(function (d, data) {
      var nameEl = document.getElementById("name");
      var contentEl = document.getElementById("content");
      if (nameEl && !nameEl.readOnly && d.name) { nameEl.value = d.name; clearFieldValidity(nameEl); }
      if (contentEl && typeof d.content === "string") {
        contentEl.value = d.content;
        clearFieldValidity(contentEl);
      }
      var synEl = document.getElementById("syntax-status");
      if (synEl && data.syntax) {
        if (data.syntax.ok) {
          synEl.className = "helper-status text-ok";
          synEl.textContent = msgs.ok;
        } else {
          synEl.className = "helper-status text-err";
          synEl.textContent = msgs.err + (data.syntax.error || "syntax error");
        }
      }
    }, "/api/scripts/draft");
  }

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
      btn.textContent = panel.getAttribute("data-msg-creating-jobs") || "Creating jobs...";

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
          return res.json().then(function (data) {
            if (!res.ok && !data) {
              throw new Error("Failed to create jobs");
            }
            return data;
          });
        })
        .then(function (data) {
          var created = Array.isArray(data.created) ? data.created : [];
          var errors = Array.isArray(data.errors) ? data.errors : [];
          var failed = data.ok === false || errors.length > 0;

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

  // 16. Accessible collapsed navigation below 960px. Without JS the toggle
  // stays hidden and the full nav remains visible (progressive enhancement).
  function initNavToggle() {
    var toggle = document.getElementById("nav-toggle");
    var nav = document.getElementById("main-nav");
    if (!toggle || !nav) return;

    var mq = window.matchMedia ? window.matchMedia("(max-width: 960px)") : null;

    function setOpen(open, restoreFocus) {
      nav.classList.toggle("is-open", open);
      toggle.setAttribute("aria-expanded", open ? "true" : "false");
      if (!open && restoreFocus && typeof toggle.focus === "function") toggle.focus();
    }

    toggle.addEventListener("click", function () {
      setOpen(toggle.getAttribute("aria-expanded") !== "true");
    });

    nav.addEventListener("click", function (e) {
      if (e.target && e.target.closest && e.target.closest("a")) setOpen(false);
    });

    document.addEventListener("keydown", function (e) {
      if (e.key !== "Escape" || toggle.getAttribute("aria-expanded") !== "true") return;
      // A native <dialog> handles Escape itself; don't also collapse the nav.
      if (document.querySelector && document.querySelector("dialog[open]")) return;
      setOpen(false, true);
    });

    if (mq) {
      var onChange = function (event) {
        if (event.matches) return;
        var active = document.activeElement;
        var focusInNav = active && typeof nav.contains === "function" && nav.contains(active);
        var toggleFocused = active === toggle;
        setOpen(false, false);
        if (focusInNav || toggleFocused) {
          var target = focusInNav && active !== nav && typeof active.focus === "function"
            ? active
            : (nav.querySelector && nav.querySelector("a"));
          if (target && typeof target.focus === "function") target.focus();
          else if (typeof toggle.focus === "function") toggle.focus();
        }
      };
      if (typeof mq.addEventListener === "function") mq.addEventListener("change", onChange);
      else if (typeof mq.addListener === "function") mq.addListener(onChange);
    }
  }

  // 17. Report archive bulk selection: select-all checkbox and submit gating.
  function initReportsBulkActions() {
    var selectAlls = Array.prototype.slice.call(document.querySelectorAll("[data-reports-select-all]"));
    var checkboxes = Array.prototype.slice.call(document.querySelectorAll("[data-report-file-checkbox]"));
    var deleteBtn = document.querySelector("[data-bulk-delete-btn]");
    if (checkboxes.length === 0) return;

    function boxesForSelectAll(toggle) {
      var table = typeof toggle.closest === "function" ? toggle.closest("table") : null;
      if (!table) return checkboxes;
      return Array.prototype.slice.call(table.querySelectorAll("[data-report-file-checkbox]"));
    }

    function syncState() {
      var checked = checkboxes.filter(function (box) { return box.checked; }).length;
      if (deleteBtn) deleteBtn.disabled = checked === 0;
      selectAlls.forEach(function (toggle) {
        var scope = boxesForSelectAll(toggle);
        var scopeChecked = scope.filter(function (box) { return box.checked; }).length;
        toggle.checked = scope.length > 0 && scopeChecked === scope.length;
        toggle.indeterminate = scopeChecked > 0 && scopeChecked < scope.length;
      });
    }

    selectAlls.forEach(function (toggle) {
      toggle.addEventListener("change", function () {
        boxesForSelectAll(toggle).forEach(function (box) { box.checked = toggle.checked; });
        syncState();
      });
    });
    checkboxes.forEach(function (box) {
      box.addEventListener("change", syncState);
    });
    syncState();
  }

  // 18. Optional auto-refresh for the log workbench. Shares /api/status with
  // the dashboard poll and pauses while a search field is focused so typing
  // is never interrupted by a reload.
  function initLogAutoRefresh() {
    var isLogs = Boolean(document.body && document.body.dataset && document.body.dataset.page === "logs");
    if (!isLogs) return;

    var btn = document.querySelector("[data-log-auto-refresh]");
    var pollState = document.getElementById("log-poll-state");
    if (!btn) return;

    var baseline = pollState ? {
      total: parseInt(pollState.getAttribute("data-total-runs") || "0", 10) || 0,
      running: (pollState.getAttribute("data-running-ids") || "").split(",").filter(Boolean).sort().join(","),
      lastRunAt: pollState.getAttribute("data-last-run-at") || null
    } : null;
    var enabled = false;
    var timer = null;

    function focusInField() {
      var el = document.activeElement;
      if (!el || !el.tagName) return false;
      var tag = el.tagName.toLowerCase();
      return tag === "input" || tag === "textarea" || tag === "select";
    }

    function schedule(delay) {
      clearTimeout(timer);
      timer = setTimeout(poll, delay);
    }

    function poll() {
      if (!enabled) return;
      if (document.hidden || focusInField()) {
        schedule(3000);
        return;
      }

      fetch("/api/status", { cache: "no-store" })
        .then(function (r) { return r.json(); })
        .then(function (data) {
          if (!enabled) return;
          if (document.hidden || focusInField()) {
            schedule(3000);
            return;
          }
          var running = (data.running_job_ids || []).slice().sort().join(",");
          var current = { total: data.total_runs, running: running, lastRunAt: data.last_run_at || null };
          if (baseline === null) {
            baseline = current;
          } else if (current.total !== baseline.total || current.running !== baseline.running || current.lastRunAt !== baseline.lastRunAt) {
            window.location.reload();
            return;
          }
          schedule(3000);
        })
        .catch(function () {
          if (!enabled) return;
          schedule(3000);
        });
    }

    btn.addEventListener("click", function () {
      enabled = !enabled;
      btn.setAttribute("aria-pressed", enabled ? "true" : "false");
      var label = t(enabled ? "ui.js.log_auto_refresh_on" : "ui.js.log_auto_refresh_off");
      btn.setAttribute("aria-label", label);
      btn.setAttribute("title", label);
      btn.classList.toggle("is-active", enabled);
      if (enabled) schedule(3000);
      else clearTimeout(timer);
    });
  }

  function initJobGroups() {
    var buttons = document.querySelectorAll("[data-job-groups-action]");
    if (!buttons.length) return;
    buttons.forEach(function (btn) {
      btn.addEventListener("click", function () {
        var open = btn.getAttribute("data-job-groups-action") === "expand";
        document.querySelectorAll("details.job-group").forEach(function (el) {
          el.open = open;
        });
      });
    });
  }

  document.addEventListener("DOMContentLoaded", function () {
    document.documentElement.classList.add("js");
    initNavToggle();
    formatTimestamps();
    initAlerts();
    initCopyButtons();
    initDirtyForms();
    initSubmitFeedback();
    initCodeTextareas();
    initLivePolling();
    initTurkishValidation();
    initConfirmForms();
    initPrintButtons();
    initLogs();
    initReportsBulkActions();
    initLogAutoRefresh();
    initJobGroups();
    initJobForm();
    initPromptForm();
    initScriptForm();
    initChainForm();
    if (typeof setInterval === "function") {
      setInterval(function () {
        if (!document.hidden) formatTimestamps();
      }, 60000);
    }
    if (typeof document.addEventListener === "function") {
      document.addEventListener("visibilitychange", function () {
        if (!document.hidden) formatTimestamps();
      });
    }
  });
})();
