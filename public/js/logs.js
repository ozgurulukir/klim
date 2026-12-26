(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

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

  KlimUI.initLogs = initLogs;
})();
