#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "../lib/audit_manager/web/dashboard_app"

AuditManager::DashboardApp.run! if $PROGRAM_NAME == __FILE__
