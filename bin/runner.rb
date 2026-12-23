#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require_relative "../lib/audit_manager"

begin
  config = AuditManager::Config.new
  runner = AuditManager::Runner.new(config: config)

  job_id = ARGV[0]
  results = job_id ? [runner.run_job(job_id)] : runner.run_all

  results.each do |res|
    puts JSON.generate(res)
  end

  failed = results.any? { |r| %w[error timeout].include?(r["status"]) }
  exit(failed ? 1 : 0)
rescue AuditManager::ValidationError => e
  warn "Error: #{AuditManager::LogSanitizer.sanitize_message(e.message)}"
  exit 2
rescue StandardError => e
  warn "Error: #{AuditManager::LogSanitizer.sanitize_message(e.message)}"
  exit 1
end
