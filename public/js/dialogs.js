(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

  // 9. Confirm dialogs: forms carrying data-confirm="message". Capture
  // phase so a declined confirm marks the event prevented before the
  // per-form submit-feedback handler (section 5) sees it.
  function initConfirmForms() {
    var dialog = document.getElementById("confirm-dialog");
    var messageEl = document.getElementById("confirm-dialog-message");
    var pendingForm = null;
    var pendingTrigger = null;
    var approvedForm = null;

    function focusFormField(form) {
      if (!form || typeof form.querySelector !== "function") return;
      var target = form.querySelector(
        'input:not([type="hidden"]):not([disabled]):not([type="submit"]):not([type="button"]):not([type="reset"]):not([hidden]), ' +
        'select:not([disabled]):not([hidden]), textarea:not([disabled]):not([hidden]), ' +
        '[role="status"]:not([hidden]), [data-submit-status]:not([hidden])'
      );
      // Inline delete forms have no editable field; fall back to main content
      // (tabindex="-1") so focus never drops to <body>.
      if (!target || typeof target.focus !== "function") {
        target = document.getElementById("main-content");
      }
      if (target && typeof target.focus === "function") target.focus();
    }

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
        // closeDialog() restored focus to the submit button, which submit
        // feedback then disables; keep focus inside the form (WCAG 2.4.3).
        focusFormField(form);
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

  KlimUI.initConfirmForms = initConfirmForms;
  KlimUI.initPrintButtons = initPrintButtons;
})();
