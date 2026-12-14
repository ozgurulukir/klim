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
  end
end
