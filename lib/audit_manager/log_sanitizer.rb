# frozen_string_literal: true

module AuditManager
  # Normalizes diagnostic text (exception messages, tool output) before it
  # is written to a log line viewed by the operator (the dashboard server
  # log, cron.log, ui-spawn.log). Exception messages can embed newlines
  # (e.g. multi-line git stderr) and other control characters, including
  # ANSI/OSC escape sequences and bidi controls from attacker-influenced
  # paths or tool output. Normalize to UTF-8 first (the \p{Cc} match below
  # raises on non-UTF-8 encodings), strip whole escape sequences, collapse
  # CR/LF and Unicode line separators to a single space so one error stays
  # one log line and cannot inject fake log entries, remove remaining
  # C0/C1/DEL controls (tab becomes a space), and strip bidi controls (see
  # BIDI_CONTROLS). Overlong messages are truncated with an ellipsis.
  # Escape-sequence quantifiers are possessive so crafted ESC[000... input
  # cannot trigger polynomial backtracking.
  module LogSanitizer
    # Cap sanitized log messages so a huge exception message cannot flood
    # a log file with one unbounded line.
    MAX_CHARS = 1000

    # The Unicode Bidi_Control characters (U+061C, U+200E-U+200F,
    # U+202A-U+202E, U+2066-U+2069) can reorder how a path or URL in a log
    # line is displayed, spoofing its apparent text. They have no
    # legitimate role in a single-line diagnostic message, so strip them.
    # U+FEFF (BOM / zero-width no-break space) is stripped for the same
    # reason: invisible mid-line with no legitimate use. ZWJ (U+200D) and
    # ZWNJ (U+200C) are deliberately preserved: they are meaningful in
    # emoji sequences and Indic/Persian/Arabic text.
    BIDI_CONTROLS = /[\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069\uFEFF]/

    def self.sanitize_message(message)
      text = message.to_s
      begin
        # Encode before scrubbing: scrub raises on truncated UTF-16/32
        # input, while encode with replacement handles it.
        sanitized = text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: " ").scrub(" ")
      rescue EncodingError
        sanitized = text.dup.force_encoding(Encoding::UTF_8).scrub(" ")
      end
      sanitized = sanitized.gsub(/\x1B(?:\[[0-?]*+[ -\/]*+[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)?|[ -\/]*+[0-~])/, "")
      sanitized = sanitized.gsub(/[\r\n\u0085\u2028\u2029]+/, " ")
      sanitized = sanitized.gsub(/[\p{Cc}]/) { |char| char == "\t" ? " " : "" }
      sanitized = sanitized.gsub(BIDI_CONTROLS, "")
      return sanitized if sanitized.length <= MAX_CHARS

      "#{sanitized[0, MAX_CHARS - 3]}..."
    end
  end
end
