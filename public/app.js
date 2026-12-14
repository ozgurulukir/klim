(function () {
  "use strict";

  // 1. Format <time data-iso="..."> using user's locale via Intl.DateTimeFormat
  function formatTimestamps() {
    var nodes = document.querySelectorAll("time[data-iso]");
    if (!nodes.length || typeof Intl === "undefined") return;

    var locale = document.documentElement.lang === "tr" ? "tr-TR" : (navigator.language || "tr-TR");
    var formatter = new Intl.DateTimeFormat(locale, {
      year: "numeric",
      month: "short",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false
    });

    nodes.forEach(function (el) {
      var iso = el.getAttribute("data-iso");
      if (!iso) return;
      var parsed = new Date(iso);
      if (!isNaN(parsed.getTime())) {
        el.textContent = formatter.format(parsed);
      }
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
            btn.textContent = "Kopyalandı";
            setTimeout(function () {
              btn.textContent = originalText;
            }, 1800);
          })
          .catch(function () {
            btn.disabled = false;
            btn.textContent = "Kopyalanamadı";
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
        counterEl.textContent = lines + " satır · " + ta.value.length + " karakter";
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

  // 7. Live status polling on dashboard when at least one job is running
  function initLivePolling() {
    var banner = document.getElementById("live-poll-banner");
    if (!banner) return;

    var initialRuns = parseInt(banner.getAttribute("data-total-runs") || "0", 10);
    var paused = false;
    var toggleBtn = document.getElementById("live-poll-toggle");

    if (toggleBtn) {
      toggleBtn.addEventListener("click", function () {
        paused = !paused;
        toggleBtn.textContent = paused ? "İzlemeyi Sürdür" : "Duraklat";
      });
    }

    var timer = setInterval(function () {
      if (paused || document.hidden) return;
      fetch("/api/status", { cache: "no-store" })
        .then(function (r) { return r.json(); })
        .then(function (data) {
          if (data.total_runs !== initialRuns || (data.running_job_ids && data.running_job_ids.length === 0)) {
            clearInterval(timer);
            window.location.reload();
          }
        })
        .catch(function () {
          // Ignore transient polling errors
        });
    }, 3000);
  }

  // 8. Turkish native validation messages (replaces browser English "Please fill out this field.")
  function initTurkishValidation() {
    document.querySelectorAll("input, select, textarea").forEach(function (field) {
      field.addEventListener("invalid", function () {
        var v = field.validity;
        if (v.valueMissing) {
          field.setCustomValidity("Lütfen bu alanı doldurun.");
        } else if (v.patternMismatch) {
          field.setCustomValidity(field.getAttribute("data-pattern-msg") || "Lütfen geçerli bir biçim girin.");
        } else if (v.rangeUnderflow) {
          field.setCustomValidity("Değer en az " + field.min + " olmalıdır.");
        } else if (v.rangeOverflow) {
          field.setCustomValidity("Değer en fazla " + field.max + " olmalıdır.");
        } else if (v.badInput) {
          field.setCustomValidity("Lütfen geçerli bir sayı girin.");
        }
      });

      field.addEventListener("input", function () {
        field.setCustomValidity("");
      });
      field.addEventListener("change", function () {
        field.setCustomValidity("");
      });
    });
  }

  document.addEventListener("DOMContentLoaded", function () {
    formatTimestamps();
    initAlerts();
    initCopyButtons();
    initDirtyForms();
    initSubmitFeedback();
    initCodeTextareas();
    initLivePolling();
    initTurkishValidation();
  });
})();
