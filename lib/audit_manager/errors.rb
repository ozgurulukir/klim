# frozen_string_literal: true

module AuditManager
  # Base error class for all Klim / AuditManager domain exceptions.
  class Error < StandardError; end

  # Raised when user-supplied configuration, IDs, or resource attributes fail validation.
  class ValidationError < Error; end
end
