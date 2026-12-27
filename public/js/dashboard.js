(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var t = KlimUI.t;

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
        if (paused) {
          clearTimeout(timer);
          timer = null;
        } else {
          schedule(3000);
        }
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
      if (paused) return;
      if (document.hidden || focusInField() || (document.querySelector && document.querySelector("dialog[open]"))) {
        schedule(3000);
        return;
      }

      fetch("/api/status", { cache: "no-store" })
        .then(function (r) { return r.json(); })
        .then(function (data) {
          if (paused) return;
          if (document.hidden || focusInField() || (document.querySelector && document.querySelector("dialog[open]"))) {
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
          if (paused) return;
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

  KlimUI.initLivePolling = initLivePolling;
  KlimUI.initTurkishValidation = initTurkishValidation;
})();
