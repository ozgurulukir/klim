# frozen_string_literal: true

module AuditManager
  module Web
    module Middleware
      # Applies baseline security headers to every Rack response, including
      # static assets, 404s, 500s, and early halts from before filters.
      class SecurityHeaders
        def initialize(app, headers:)
          @app = app
          @headers = headers.dup.freeze
        end

        def call(env)
          status, res_headers, body = @app.call(env)
          @headers.each { |key, value| res_headers[key] ||= value }
          [status, res_headers, body]
        end
      end
    end
  end
end
