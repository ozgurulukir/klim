# frozen_string_literal: true

require "uri"

module AuditManager
  module Web
    module Helpers
      # CSRF/origin checks and request-encoding guards for the dashboard.
      # Self-contained: the HTTP-method/host constants live here (not in the
      # core Helpers module) so this submodule loads standalone; the core
      # module re-exports them as aliases.
      module SecurityHelpers
        SAFE_HTTP_METHODS = %w[GET HEAD OPTIONS].freeze
        LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1 [::1]].freeze
        def verify_same_origin!
          return if SAFE_HTTP_METHODS.include?(request.request_method)

          # Fetch Metadata is authoritative when present: only same-origin is
          # trustworthy for a state-changing request. cross-site, same-site,
          # none, and unknown values are rejected rather than falling back to
          # client-supplied Origin/Referer.
          fetch_site = request.env["HTTP_SEC_FETCH_SITE"].to_s.strip.downcase
          unless fetch_site.empty?
            halt_csrf!("Cross-site request blocked.") unless fetch_site == "same-origin"
            return
          end

          origin = request.env["HTTP_ORIGIN"]
          if origin
            halt_csrf!("Cross-origin request blocked.") unless trusted_origin?(origin)
            return
          end

          referer = request.env["HTTP_REFERER"]
          if referer && !referer.empty?
            halt_csrf!("Cross-origin referer blocked.") unless trusted_origin?(referer)
            return
          end

          # No trustworthy signal: fail closed instead of accepting the mutation.
          halt_csrf!("Origin or Referer header required for state-changing requests.")
        end

        def trusted_origin?(raw_url)
          cleaned = raw_url.to_s.strip
          return false if cleaned.empty? || cleaned.downcase == "null"

          uri = URI.parse(cleaned)
          return false if uri.userinfo
          return false unless %w[http https].include?(uri.scheme)
          return false unless uri.scheme.to_s.downcase == request.scheme.to_s.downcase

          req_host = request.host.to_s.downcase
          uri_host = uri.host.to_s.downcase
          same_host = (uri_host == req_host) || (loopback_host?(uri_host) && loopback_host?(req_host))
          same_host && (uri.port == request.port)
        rescue URI::InvalidURIError
          false
        end

        def loopback_host?(host)
          LOOPBACK_HOSTS.include?(host.to_s.downcase)
        end

        def halt_csrf!(message)
          render_error(403, message)
        end

        # Reject invalid UTF-8 in query/form params at the request boundary so
        # downstream string operations cannot raise ArgumentError (HTTP 500).
        def reject_invalid_param_encoding!
          return unless invalid_utf8_value?(params)

          render_error(400, "Invalid UTF-8 in request parameters.")
        end

        def invalid_utf8_value?(value)
          case value
          when String
            !value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          when Array
            value.any? { |item| invalid_utf8_value?(item) }
          when Hash
            value.any? { |key, item| invalid_utf8_value?(key) || invalid_utf8_value?(item) }
          else
            false
          end
        end
      end
    end
  end
end
