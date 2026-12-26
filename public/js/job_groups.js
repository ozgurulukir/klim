(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

  function initJobGroups() {
    var buttons = document.querySelectorAll("[data-job-groups-action]");
    if (!buttons.length) return;
    buttons.forEach(function (btn) {
      btn.addEventListener("click", function () {
        var open = btn.getAttribute("data-job-groups-action") === "expand";
        document.querySelectorAll("details.job-group").forEach(function (el) {
          el.open = open;
        });
      });
    });
  }

  KlimUI.initJobGroups = initJobGroups;
})();
