#!/usr/bin/env ruby
# frozen_string_literal: true

begin
  require_relative "../lib/audit_manager/web/dashboard_app"
rescue AuditManager::ValidationError => e
  warn AuditManager::LogSanitizer.sanitize_message(e.message)
  exit 2
end

AuditManager::DashboardApp.run! if $PROGRAM_NAME == __FILE__
