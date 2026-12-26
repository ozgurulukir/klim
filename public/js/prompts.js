(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var clearFieldValidity = KlimUI.clearFieldValidity;
  var bindAiDraft = KlimUI.bindAiDraft;

  // 13. Prompt form: title -> id slug while creating, AI draft fill.
  function initPromptForm() {
    var form = document.getElementById("prompt-form");
    if (!form) return;

    var idFromAi = false;
    if (form.getAttribute("data-creating") === "true") {
      var titleInput = document.getElementById("title");
      var idInput = document.getElementById("id");
      if (titleInput && idInput) {
        var userEdited = idInput.value.trim().length > 0;
        idInput.addEventListener("input", function () {
          userEdited = idInput.value.trim().length > 0;
        });
        titleInput.addEventListener("input", function () {
          if (!userEdited && !idFromAi) {
            idInput.value = window.klimSlugify(titleInput.value);
            clearFieldValidity(idInput, false);
          }
        });
      }
    }

    bindAiDraft(function (d) {
      var idEl = document.getElementById("id");
      var titleEl = document.getElementById("title");
      var descEl = document.getElementById("description");
      var contentEl = document.getElementById("content");
      if (idEl && !idEl.readOnly && d.id) {
        idEl.value = d.id;
        idFromAi = true;
        clearFieldValidity(idEl);
      }
      if (titleEl && d.title) { titleEl.value = d.title; clearFieldValidity(titleEl); }
      if (descEl && typeof d.description === "string") { descEl.value = d.description; clearFieldValidity(descEl); }
      if (contentEl && typeof d.content === "string") {
        contentEl.value = d.content;
        clearFieldValidity(contentEl);
      }
    }, "/api/prompts/draft");
  }

  KlimUI.initPromptForm = initPromptForm;
})();
