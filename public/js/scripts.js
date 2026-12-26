(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});
  var clearFieldValidity = KlimUI.clearFieldValidity;
  var checkScriptSyntax = KlimUI.checkScriptSyntax;
  var bindAiDraft = KlimUI.bindAiDraft;

  // 14. Script form: templates, bash syntax check, AI draft fill.
  function initScriptForm() {
    var form = document.getElementById("script-form");
    if (!form) return;

    var templates = {};
    try {
      templates = JSON.parse(form.getAttribute("data-templates") || "{}");
    } catch (e) {
      templates = {};
    }
    var msgs = {
      checking: form.getAttribute("data-msg-checking") || "",
      ok: form.getAttribute("data-msg-syntax-ok") || "",
      err: form.getAttribute("data-msg-syntax-err") || "",
      fail: form.getAttribute("data-msg-syntax-fail") || ""
    };

    var loadBtn = document.getElementById("load-template-btn");
    if (loadBtn) {
      loadBtn.addEventListener("click", function () {
        var key = document.getElementById("template-select").value;
        if (templates[key]) {
          var ta = document.getElementById("content");
          ta.value = templates[key];
          ta.dispatchEvent(new Event("input", { bubbles: true }));
        }
      });
    }

    var checkBtn = document.getElementById("check-bash-syntax-btn");
    if (checkBtn) {
      checkBtn.addEventListener("click", function () {
        checkScriptSyntax(document.getElementById("content"), document.getElementById("syntax-status"), msgs);
      });
    }

    bindAiDraft(function (d, data) {
      var nameEl = document.getElementById("name");
      var contentEl = document.getElementById("content");
      if (nameEl && !nameEl.readOnly && d.name) { nameEl.value = d.name; clearFieldValidity(nameEl); }
      if (contentEl && typeof d.content === "string") {
        contentEl.value = d.content;
        clearFieldValidity(contentEl);
      }
      var synEl = document.getElementById("syntax-status");
      if (synEl && data.syntax) {
        if (data.syntax.ok) {
          synEl.className = "helper-status text-ok";
          synEl.textContent = msgs.ok;
        } else {
          synEl.className = "helper-status text-err";
          synEl.textContent = msgs.err + (data.syntax.error || "syntax error");
        }
      }
    }, "/api/scripts/draft");
  }

  KlimUI.initScriptForm = initScriptForm;
})();
