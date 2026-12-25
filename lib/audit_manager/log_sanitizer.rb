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
  # C0/C1/DEL controls (tab becomes a space), and strip invisible Unicode
  # format characters (see INVISIBLE_FORMAT). Overlong messages are
  # truncated with an ellipsis.
  # Escape-sequence quantifiers are possessive so crafted ESC[000... input
  # cannot trigger polynomial backtracking.
  module LogSanitizer
    # Single source of truth for stripping ANSI/OSC/APC/etc. terminal escape
    # sequences from both single-line log messages and multi-line report text.
    ESCAPE_SEQUENCES = %r{\x1B(?:\[[0-?]*+[ -/]*+[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)?|[ -/]*+[0-~])}

    # Cap sanitized log messages so a huge exception message cannot flood
    # a log file with one unbounded line.
    MAX_CHARS = 1000

    # Unicode format characters (general category Cf) are invisible when
    # placed mid-line and can reorder or disguise log text: bidi controls
    # (U+061C, U+200E-U+200F, U+202A-U+202E, U+2066-U+2069), U+FEFF (BOM /
    # zero-width no-break space), U+200B (ZWSP), U+2060 (word joiner),
    # U+00AD (soft hyphen), and friends. None has a legitimate role in a
    # single-line diagnostic message, so strip them all. ZWJ (U+200D) and
    # ZWNJ (U+200C) are deliberately preserved: they are meaningful in
    # emoji sequences and Indic/Persian/Arabic text. The negative lookahead
    # excludes exactly those two from the Cf match.
    INVISIBLE_FORMAT = /(?![\u200C\u200D])\p{Cf}/

    def self.sanitize_message(message)
      text = message.to_s
      begin
        # Encode before scrubbing: scrub raises on truncated UTF-16/32
        # input, while encode with replacement handles it.
        sanitized = text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: " ").scrub(" ")
      rescue EncodingError
        sanitized = text.dup.force_encoding(Encoding::UTF_8).scrub(" ")
      end
      sanitized = sanitized.gsub(ESCAPE_SEQUENCES, "")
      sanitized = sanitized.gsub(/[\r\n\u0085\u2028\u2029]+/, " ")
      sanitized = sanitized.gsub(/\p{Cc}/) { |char| char == "\t" ? " " : "" }
      sanitized = sanitized.gsub(INVISIBLE_FORMAT, "")
      return sanitized if sanitized.length <= MAX_CHARS

      "#{sanitized[0, MAX_CHARS - 3]}..."
    end

    # Strips terminal escape sequences, remaining C0/C1/DEL control bytes, and
    # invisible Unicode format characters (e.g. bidi overrides) from multi-line
    # text displayed to the user (reports, raw views, logs), preserving
    # newlines, tabs, ZWJ/ZWNJ, and all printable content. Unlike
    # sanitize_message, this neither collapses whitespace nor truncates.
    def self.strip_escape_sequences(text)
      sanitized = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
      sanitized = sanitized.gsub(ESCAPE_SEQUENCES, "")
      sanitized = sanitized.gsub(/\p{Cc}/) { |char| ["\n", "\t"].include?(char) ? char : "" }
      sanitized.gsub(INVISIBLE_FORMAT, "")
    end
  end
end
