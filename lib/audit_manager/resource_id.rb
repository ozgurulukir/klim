# frozen_string_literal: true

require_relative "errors"
require_relative "log_sanitizer"

module AuditManager
  # Single source of truth for resource-ID format validation and
  # case-insensitive clash detection shared by the job, chain, prompt, and
  # script stores (and every other consumer of stored IDs).
  module ResourceId
    PATTERN = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

    module_function

    def valid?(value)
      value.is_a?(String) && value.valid_encoding? && value.match?(PATTERN)
    end

    def validate!(value, label:)
      return value if valid?(value)

      raise ValidationError,
            "Cannot use #{label} '#{LogSanitizer.sanitize_message(value)}' because it is not a valid #{label}. " \
            "To fix, use 1-64 characters starting with a letter or digit, followed by letters, digits, '-' or '_'."
    end

    # Normalizes a raw submitted ID the way every store did inline: strip
    # valid-UTF-8 strings, fall back to `to_s` for anything else so the
    # subsequent validation raises the actionable error.
    def normalize(raw)
      raw.is_a?(String) && raw.valid_encoding? ? raw.strip : raw.to_s
    end

    def same_ignoring_case?(left, right)
      left.is_a?(String) && left.valid_encoding? &&
        right.is_a?(String) && right.valid_encoding? && left.casecmp?(right)
    end

    def clash_for(records, id)
      records.find { |record| record.is_a?(Hash) && same_ignoring_case?(record["id"], id) }
    end
  end
end
