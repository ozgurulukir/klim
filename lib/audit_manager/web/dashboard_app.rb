# frozen_string_literal: true

require "json"
require "sinatra/base"
require_relative "../../audit_manager"
require_relative "helpers"
require_relative "routes/dashboard_routes"
require_relative "routes/job_routes"
require_relative "routes/library_routes"
require_relative "routes/chain_routes"
require_relative "routes/api_routes"

module AuditManager
  class DashboardApp < Sinatra::Base
    set :root, File.expand_path("../../..", __dir__)
    set :views, File.join(settings.root, "views")
    set :public_folder, File.join(settings.root, "public")
    set :bind, ENV["KLIM_UI_HOST"] || ENV.fetch("AUDIT_UI_HOST", "127.0.0.1")
    set :port, Integer(ENV["KLIM_UI_PORT"] || ENV.fetch("AUDIT_UI_PORT", "4567"))
    set :server, :puma
    set :protection, except: :json_csrf
    set :show_exceptions, false

    SECURITY_HEADERS = {
      "X-Frame-Options" => "DENY",
      "X-Content-Type-Options" => "nosniff",
      "Referrer-Policy" => "same-origin",
      "Content-Security-Policy" => [
        "default-src 'self'",
        "script-src 'self' 'unsafe-inline'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data:",
        "font-src 'self'",
        "connect-src 'self'",
        "object-src 'none'",
        "base-uri 'self'",
        "frame-ancestors 'none'"
      ].join("; ")
    }.freeze

    helpers Web::Helpers

    before do
      headers(SECURITY_HEADERS)
      verify_same_origin!
      requested = AuditManager::I18n.normalize_locale(params["lang"])
      if requested
        response.set_cookie("klim_lang", value: requested, path: "/", same_site: :lax)
      end
      resolved = requested ||
                 AuditManager::I18n.normalize_locale(request.cookies["klim_lang"]) ||
                 AuditManager::I18n.normalize_locale(ENV["KLIM_LANG"]) ||
                 AuditManager::I18n.detect_from_accept_language(request.env["HTTP_ACCEPT_LANGUAGE"]) ||
                 AuditManager::I18n::DEFAULT_LOCALE
      AuditManager::I18n.locale = resolved
      config.bootstrap!
    end

    after do
      AuditManager::I18n.locale = nil
    end

    register Web::Routes::Dashboard
    register Web::Routes::Jobs
    register Web::Routes::Library
    register Web::Routes::Chains
    register Web::Routes::API

    not_found do
      existing = Array(response.body).join
      next existing unless existing.strip.empty?

      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Not found." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>404</title></head>" \
          "<body style=\"font-family:system-ui,sans-serif;padding:2rem\"><h1>404</h1><p>Not found.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end

    error do
      if request.path_info.start_with?("/api/")
        content_type :json
        JSON.generate({ "ok" => false, "error" => "Internal server error." })
      else
        content_type :html
        "<!DOCTYPE html><html lang=\"#{h(current_locale)}\"><head><meta charset=\"utf-8\"><title>500</title></head>" \
          "<body style=\"font-family:system-ui,sans-serif;padding:2rem\"><h1>500</h1><p>Internal server error.</p>" \
          "<p><a href=\"/\">Back to Dashboard</a></p></body></html>"
      end
    end
  end
end
