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
rescue SignalException => e
  # Interrupted runs already persisted their report/history row; exit with a
  # signal-conventional status instead of dumping a raw backtrace.
  warn "Klim: #{AuditManager::LogSanitizer.sanitize_message(e.message)}"
  exit(128 + (e.signo || 2).to_i)
rescue AuditManager::ValidationError => e
  warn "Error: #{AuditManager::LogSanitizer.sanitize_message(e.message)}"
  exit 2
rescue StandardError => e
  warn "Error: #{AuditManager::LogSanitizer.sanitize_message(e.message)}"
  exit 1
end
