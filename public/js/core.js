(function () {
  "use strict";

  var KlimUI = window.KlimUI || (window.KlimUI = {});

  // Slugify for id fields (Turkish characters folded to ASCII).
  window.klimSlugify = function (text) {
    var map = { "ç": "c", "ğ": "g", "ı": "i", "İ": "i", "ö": "o", "ş": "s", "ü": "u", "Ç": "c", "Ğ": "g", "Ö": "o", "Ş": "s", "Ü": "u" };
    return String(text || "")
      .replace(/[çğıİöşüÇĞÖŞÜ]/g, function (ch) { return map[ch] || ch; })
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 64);
  };

  // BEGIN agent preview assembly (pure; shared by the job form and node tests)
  window.klimHasFlagInArgs = function (rawArgs, flags) {
    if (!rawArgs) return false;
    var tokens = rawArgs.trim().split(/\s+/);
    return tokens.some(function (tok) {
      var head = tok.split("=")[0];
      var names = [];
      if (head.indexOf("--") === 0) {
        names = [head];
      } else if (/^-[A-Za-z]/.test(head)) {
        names = [head];
        if (head.length > 2) names.push(head.slice(0, 2));
      }
      return names.some(function (name) { return flags.indexOf(name) !== -1; });
    });
  };

  // Renders the job-form command preview from an AgentRegistry preview_spec.
  // opts: { bin, model, args, repoDir, writeMode }. No DOM access, so the
  // test suite can execute this exact assembly under node.
  window.klimBuildCommandPreview = function (spec, opts) {
    spec = spec || {};
    opts = opts || {};
    var hasFlag = window.klimHasFlagInArgs;
    var components = {
      prefix: spec.prefix || [],
      model: spec.model_flag && opts.model ? [spec.model_flag, opts.model] : [],
      args: opts.args ? [opts.args] : [],
      write_mode: opts.writeMode && spec.write_mode_flag && !hasFlag(opts.args, spec.write_mode_suppress_flags || []) ? spec.write_mode_flag : [],
      read_only: !opts.writeMode && spec.read_only_flag ? spec.read_only_flag : [],
      sandbox: [],
      dir: [],
      prompt: spec.prompt_args || ['"<prompt>"']
    };
    if (spec.sandbox && spec.sandbox.flag && (!opts.writeMode || !hasFlag(opts.args, spec.sandbox.suppress_flags || []))) {
      components.sandbox = [spec.sandbox.flag, opts.writeMode ? spec.sandbox.write_value : spec.sandbox.read_only_value];
    }
    if (spec.dir_flag && opts.repoDir && !hasFlag(opts.args, spec.dir_suppress_flags || [])) {
      components.dir = [spec.dir_flag, opts.repoDir];
    }
    var order = spec.order || ["prefix", "model", "args", "write_mode", "read_only", "sandbox", "dir", "prompt"];
    var parts = [opts.bin];
    order.forEach(function (name) {
      (components[name] || []).forEach(function (tok) { parts.push(tok); });
    });
    return parts;
  };
  // END agent preview assembly

  // Client-side strings. There is no global t() in the browser, so these
  // mirror the ui.js.* keys from locales/en.yml and locales/tr.yml and are
  // selected using the locale carried by the <html> element.
  var I18N_STRINGS = {
    en: {
      "ui.js.clipboard_copied": "Copied",
      "ui.js.clipboard_failed": "Could not copy",
      "ui.js.line_char_count": "%{lines} lines · %{chars} characters",
      "ui.js.poll_pause": "Pause",
      "ui.js.poll_resume": "Resume monitoring",
      "ui.js.validation_value_missing": "Please fill out this field.",
      "ui.js.validation_pattern_mismatch": "Please enter a valid format.",
      "ui.js.validation_range_underflow": "Value must be at least %{min}.",
      "ui.js.validation_range_overflow": "Value must be at most %{max}.",
      "ui.js.validation_bad_input": "Please enter a valid number.",
      "ui.js.chain_move_up": "Move step %{step} up",
      "ui.js.chain_move_down": "Move step %{step} down",
      "ui.js.chain_remove": "Remove step %{step}",
      "ui.js.chain_step_select": "Job for step %{step}",
      "ui.js.confirm_title": "Please confirm",
      "ui.js.time_just_now": "just now",
      "ui.js.time_minutes_ago": "%{count}m ago",
      "ui.js.time_hours_ago": "%{count}h ago",
      "ui.js.time_days_ago": "%{count}d ago",
      "ui.js.suggested_mode_read_only": "Read-only",
      "ui.js.suggested_mode_worktree_write": "Worktree write",
      "ui.js.suggested_mode_worktree_autonomous": "Autonomous",
      "ui.js.suggested_mode_hint_worktree_write": "Creates local commits on an isolated klim/... branch; never pushes to remotes.",
      "ui.js.suggested_mode_hint_worktree_autonomous": "May push its isolated klim/... branch and open or merge PRs via gh/glab."
    },
    tr: {
      "ui.js.clipboard_copied": "Kopyalandı",
      "ui.js.clipboard_failed": "Kopyalanamadı",
      "ui.js.line_char_count": "%{lines} satır · %{chars} karakter",
      "ui.js.poll_pause": "Duraklat",
      "ui.js.poll_resume": "İzlemeyi Sürdür",
      "ui.js.validation_value_missing": "Lütfen bu alanı doldurun.",
      "ui.js.validation_pattern_mismatch": "Lütfen geçerli bir biçim girin.",
      "ui.js.validation_range_underflow": "Değer en az %{min} olmalıdır.",
      "ui.js.validation_range_overflow": "Değer en fazla %{max} olmalıdır.",
      "ui.js.validation_bad_input": "Lütfen geçerli bir sayı girin.",
      "ui.js.chain_move_up": "%{step}. adımı yukarı taşı",
      "ui.js.chain_move_down": "%{step}. adımı aşağı taşı",
      "ui.js.chain_remove": "%{step}. adımı kaldır",
      "ui.js.chain_step_select": "%{step}. adım için iş",
      "ui.js.confirm_title": "Lütfen onaylayın",
      "ui.js.time_just_now": "az önce",
      "ui.js.time_minutes_ago": "%{count} dk önce",
      "ui.js.time_hours_ago": "%{count} saat önce",
      "ui.js.time_days_ago": "%{count} gün önce",
      "ui.js.suggested_mode_read_only": "Salt-okunur",
      "ui.js.suggested_mode_worktree_write": "Worktree yazma",
      "ui.js.suggested_mode_worktree_autonomous": "Otonom",
      "ui.js.suggested_mode_hint_worktree_write": "İzole klim/... dalında yerel commit oluşturur; uzak depoya asla push yapmaz.",
      "ui.js.suggested_mode_hint_worktree_autonomous": "İzole klim/... dalını pushlayabilir ve gh/glab ile PR açıp merge edebilir."
    }
  };

  var i18nBridgeCache = { raw: null, parsed: {} };

  function serverI18nStrings() {
    var root = document.documentElement;
    var encoded = root && root.getAttribute("data-i18n");
    if (!encoded) return {};
    if (i18nBridgeCache.raw === encoded) return i18nBridgeCache.parsed;
    var parsed = {};
    try {
      parsed = JSON.parse(encoded) || {};
    } catch (e) {
      parsed = {};
    }
    i18nBridgeCache = { raw: encoded, parsed: parsed };
    return parsed;
  }

  function t(key, vars) {
    var root = document.documentElement;
    var locale = ((root && (root.getAttribute("data-locale") || root.lang)) || "en").split("-")[0];
    var serverStrings = serverI18nStrings();
    // The bridge carries per-locale leaf keys (e.g. poll_pause) while the
    // built-in dict is keyed by full names (ui.js.poll_pause); resolve both.
    var shortKey = key.replace(/^ui\.js\./, "");
    var text = (serverStrings[locale] || {})[shortKey];
    if (text === undefined) text = (serverStrings.en || {})[shortKey];
    if (text === undefined) text = (I18N_STRINGS[locale] || {})[key];
    if (text === undefined) text = (I18N_STRINGS.en || {})[key];
    if (text === undefined) return key;
    if (vars) {
      Object.keys(vars).forEach(function (name) {
        text = text.split("%{" + name + "}").join(String(vars[name]));
      });
    }
    return text;
  }

  // Clear a stale custom validity message and notify dirty tracking/listeners
  // after a programmatic value change (AI drafts, auto-slug, step builder).
  // Pass notify=false when the field's own input listener must not interpret
  // a programmatic update as a user edit.
  function clearFieldValidity(field, notify) {
    if (!field || typeof field.setCustomValidity !== "function") return;
    field.setCustomValidity("");
    if (notify === false) return;
    field.dispatchEvent(new Event("input", { bubbles: true }));
    field.dispatchEvent(new Event("change", { bubbles: true }));
  }

  KlimUI.t = t;
  KlimUI.clearFieldValidity = clearFieldValidity;
})();
