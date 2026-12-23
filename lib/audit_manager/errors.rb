# frozen_string_literal: true

module AuditManager
  # Base error class for all Klim / AuditManager domain exceptions.
  class Error < StandardError; end

  # Raised when user-supplied configuration, IDs, or resource attributes fail validation.
  class ValidationError < Error; end

  # Raised when a job cannot be modified or deleted because it is currently running.
  class JobLockedError < ValidationError; end

  # Raised when an isolated worktree could not be cleaned up after a run.
  class CleanupError < Error; end

  # Raised when a worktree finalize git command fails. Carries the raw,
  # untruncated stdout/stderr so the run's .err.log retains full hook output.
  class WorktreeFinalizeError < ValidationError
    attr_reader :raw_output

    def initialize(message, raw_output: "")
      super(message)
      @raw_output = raw_output
    end
  end

  # Raised when a script job's interpreter (pwsh/bash) is not on PATH.
  class MissingInterpreterError < Error; end

  # Raised when retention/trim fails after the primary record was persisted.
  # Callers can treat this as non-fatal to the run whose data is already safe.
  class RetentionError < Error; end
end
