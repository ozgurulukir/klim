(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var t = KlimUI.t;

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
            try {
              ta.select();
              if (!document.execCommand("copy")) {
                throw new Error("copy command failed");
              }
            } finally {
              document.body.removeChild(ta);
            }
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
          // Disabling the focused submit button drops focus to <body>;
          // move it to an editable field or status element instead (WCAG 2.4.3).
          var hadFocus = document.activeElement === btn;
          btn.disabled = true;
          btn.textContent = label;
          if (hadFocus) focusFormField(form);
        }
      });
    });
  }

  function focusFormField(form) {
    if (!form || typeof form.querySelector !== "function") return;
    var target = form.querySelector(
      'input:not([type="hidden"]):not([disabled]):not([type="submit"]):not([type="button"]):not([type="reset"]):not([hidden]), ' +
      'select:not([disabled]):not([hidden]), textarea:not([disabled]):not([hidden]), ' +
      '[role="status"]:not([hidden]), [data-submit-status]:not([hidden])'
    );
    if (!target || typeof target.focus !== "function") {
      target = document.getElementById("main-content");
    }
    if (target && typeof target.focus === "function") target.focus();
  }

  // 6. Code & prompt textarea ergonomics (Ctrl+Tab inserts 2 spaces for code + live line counter).
  // Plain Tab must keep its native focus-moving behavior (WCAG 2.1.2).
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
          if (e.key === "Tab" && e.ctrlKey && !e.shiftKey && !e.altKey && !e.metaKey) {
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

  KlimUI.formatTimestamps = formatTimestamps;
  KlimUI.initAlerts = initAlerts;
  KlimUI.initCopyButtons = initCopyButtons;
  KlimUI.initDirtyForms = initDirtyForms;
  KlimUI.initSubmitFeedback = initSubmitFeedback;
  KlimUI.initCodeTextareas = initCodeTextareas;
})();
