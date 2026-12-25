# frozen_string_literal: true

require_relative "lib/audit_manager/web/server"

run AuditManager::Web::Server.build_app
