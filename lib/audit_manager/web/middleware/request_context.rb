# frozen_string_literal: true

require "securerandom"

module AuditManager
  module Web
    module Middleware
      # Assigns or echoes a sanitized request ID for every Rack request,
      # exposing it to downstream handlers via env["klim.request_id"] and
      # returning it in the X-Request-Id response header.
      class RequestContext
        VALID_ID = /\A[A-Za-z0-9._-]{1,64}\z/

        def initialize(app)
          @app = app
        end

        def call(env)
          candidate = env["HTTP_X_REQUEST_ID"].to_s.strip
          req_id = candidate.match?(VALID_ID) ? candidate : SecureRandom.hex(8)
          env["klim.request_id"] = req_id
          status, headers, body = @app.call(env)
          headers["X-Request-Id"] = req_id
          [status, headers, body]
        end
      end
    end
  end
end
