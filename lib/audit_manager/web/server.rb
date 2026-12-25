# frozen_string_literal: true

require_relative "dashboard_app"

module AuditManager
  module Web
    module Server
      module_function

      def build_app(config: nil, env: ENV, host: nil, port: nil)
        resolved_host = Platform.ui_host(env: env, override: host)
        resolved_port = Platform.validate_ui_port!(Platform.ui_port(env: env, override: port))
        DashboardApp.build(config: config, env: env, bind: resolved_host, port: resolved_port)
      end

      def start!(config: nil, env: ENV, host: nil, port: nil)
        build_app(config: config, env: env, host: host, port: port).run!
      end
    end
  end
end
