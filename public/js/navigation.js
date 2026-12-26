(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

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

  KlimUI.initNavToggle = initNavToggle;
})();
