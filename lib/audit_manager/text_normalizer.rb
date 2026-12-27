# frozen_string_literal: true

module AuditManager
  # Normalizes untrusted subprocess/agent bytes to valid UTF-8 before any
  # string operation. force_encoding keeps already-valid UTF-8 intact even
  # when IO tagged it with a non-UTF-8 external encoding (e.g. LANG=C).
  module TextNormalizer
    module_function

    def to_utf8(value)
      text = value.to_s.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub
    end

    # Recursively normalizes String leaves in untrusted attribute hashes/arrays
    # so downstream .strip, .gsub, and regex operations never raise
    # ArgumentError or Encoding::CompatibilityError on invalid bytes.
    def normalize_value(value)
      case value
      when String then to_utf8(value)
      when Array then value.map { |item| normalize_value(item) }
      when Hash then value.transform_values { |item| normalize_value(item) }
      else value
      end
    end

    # Folds text for case-insensitive search while normalizing Turkish
    # dotted/dotless I ("İ" -> "i\u0307" -> "i", "ı" -> "i") and ensuring
    # valid UTF-8 so downcase never raises ArgumentError.
    def fold_search(value)
      to_utf8(value).downcase.gsub("i\u0307", "i").gsub("ı", "i")
    end
  end
end
