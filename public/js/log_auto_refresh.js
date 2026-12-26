(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var t = KlimUI.t;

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

  KlimUI.initLogAutoRefresh = initLogAutoRefresh;
})();
