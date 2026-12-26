(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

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

  KlimUI.initReportsBulkActions = initReportsBulkActions;
})();
