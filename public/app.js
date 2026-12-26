(function () {
  "use strict";

  document.addEventListener("DOMContentLoaded", function () {
    document.documentElement.classList.add("js");
    window.KlimUI.initNavToggle();
    window.KlimUI.formatTimestamps();
    window.KlimUI.initAlerts();
    window.KlimUI.initCopyButtons();
    window.KlimUI.initDirtyForms();
    window.KlimUI.initSubmitFeedback();
    window.KlimUI.initCodeTextareas();
    window.KlimUI.initLivePolling();
    window.KlimUI.initTurkishValidation();
    window.KlimUI.initConfirmForms();
    window.KlimUI.initPrintButtons();
    window.KlimUI.initLogs();
    window.KlimUI.initReportsBulkActions();
    window.KlimUI.initLogAutoRefresh();
    window.KlimUI.initJobGroups();
    window.KlimUI.initJobForm();
    window.KlimUI.initPromptForm();
    window.KlimUI.initScriptForm();
    window.KlimUI.initChainForm();
    if (typeof setInterval === "function") {
      setInterval(function () {
        if (!document.hidden) window.KlimUI.formatTimestamps();
      }, 60000);
    }
    if (typeof document.addEventListener === "function") {
      document.addEventListener("visibilitychange", function () {
        if (!document.hidden) window.KlimUI.formatTimestamps();
      });
    }
  });
})();
