(function () {
  "use strict";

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
