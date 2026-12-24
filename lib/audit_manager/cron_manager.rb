# frozen_string_literal: true

module AuditManager
  # Backwards-compatible facade over the multi-platform AuditManager::Scheduler.
  class CronManager
    def initialize(config, os: Platform.os)
      @scheduler = Scheduler.new(config, os: os)
    end

    def backend = @scheduler.backend
    def platform = @scheduler.os
    def preview = @scheduler.preview
    def install! = @scheduler.install!
    def remove! = @scheduler.remove!
    def current_user_crontab = @scheduler.status
    alias status current_user_crontab

    def managed_block(text) = @scheduler.managed_block(text)

    def install_state(preview: self.preview, current: status, truncated_note: nil)
      @scheduler.install_state(preview: preview, current: current, truncated_note: truncated_note)
    end

    def self.unified_diff(old_text, new_text, context: 3, truncated_note: nil)
      Scheduler.unified_diff(old_text, new_text, context: context, truncated_note: truncated_note)
    end
  end
end
