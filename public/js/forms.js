(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

  // Shared bash syntax check for the job and script forms.
  // msgs: { checking, ok, err, fail }
  function checkScriptSyntax(contentEl, statusEl, msgs) {
    if (!contentEl || !statusEl) return;
    statusEl.className = "helper-status subtle";
    statusEl.textContent = msgs.checking;
    var body = new URLSearchParams();
    body.set("content", contentEl.value);
    fetch("/api/script-check", { method: "POST", body: body })
      .then(function (r) { return r.json(); })
      .then(function (data) {
        if (data.ok) {
          statusEl.className = "helper-status text-ok";
          statusEl.textContent = msgs.ok;
        } else {
          statusEl.className = "helper-status text-err";
          statusEl.textContent = msgs.err + (data.error || "unknown error");
        }
      })
      .catch(function () {
        statusEl.className = "helper-status text-err";
        statusEl.textContent = msgs.fail;
      });
  }

  // Shared AI-draft flow for the job/prompt/script/chain forms. Each form
  // supplies a fill(draft, data) callback that copies the draft into its
  // fields and may return a suffix appended to the success message.
  function bindAiDraft(fill, defaultEndpoint) {
    var btn = document.getElementById("ai-draft-btn");
    if (!btn) return;
    btn.addEventListener("click", function () {
      runAiDraft(fill, defaultEndpoint);
    });
  }

  function runAiDraft(fill, defaultEndpoint) {
    var panel = document.getElementById("ai-draft-panel");
    var intentEl = document.getElementById("ai_draft_intent");
    var agentEl = document.getElementById("ai_draft_agent");
    var argsEl = document.getElementById("ai_draft_args");
    var btn = document.getElementById("ai-draft-btn");
    var statusEl = document.getElementById("ai-draft-status");
    if (!panel || !intentEl || !agentEl || !btn || !statusEl) return;

    var intent = intentEl.value.trim();
    if (!intent) {
      statusEl.hidden = false;
      statusEl.className = "ai-draft-status alert alert-error";
      statusEl.textContent = panel.getAttribute("data-msg-empty") || "Please enter an intent.";
      return;
    }

    var agentType = agentEl.value;
    var origLabel = btn.textContent;
    btn.disabled = true;
    btn.textContent = (panel.getAttribute("data-msg-loading") || "Drafting with %{agent}...").replace("%{agent}", agentType);
    statusEl.hidden = false;
    statusEl.className = "ai-draft-status alert alert-notice";
    statusEl.textContent = (panel.getAttribute("data-msg-waiting") || "Drafting with %{agent}...").replace("%{agent}", agentType);

    fetch(panel.getAttribute("data-endpoint") || defaultEndpoint || "/api/jobs/draft", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        intent: intent,
        agent_type: agentType,
        agent_args: argsEl ? argsEl.value.trim() : ""
      })
    })
      .then(function (res) {
        return res.json().then(function (data) {
          if (!res.ok || !data.ok) throw new Error(data.error || "Draft request failed");
          return data;
        });
      })
      .then(function (data) {
        var extra = fill(data.draft || {}, data) || "";
        var msg = (panel.getAttribute("data-msg-success") || "Form filled by %{agent}.").replace("%{agent}", data.agent_type || agentType);
        if (data.notes) msg += " " + data.notes;
        msg += extra;
        statusEl.className = "ai-draft-status alert alert-notice";
        statusEl.textContent = msg;
      })
      .catch(function (err) {
        statusEl.className = "ai-draft-status alert alert-error";
        statusEl.textContent = err.message || String(err);
      })
      .then(function () {
        btn.disabled = false;
        btn.textContent = origLabel;
      });
  }

  KlimUI.checkScriptSyntax = checkScriptSyntax;
  KlimUI.bindAiDraft = bindAiDraft;
})();
