# frozen_string_literal: true

require "rack/utils"
require "time"

module AuditManager
  module Web
    module Helpers
      # HTML escaping, labels, and display formatting for dashboard views.
      # Self-contained: MAX_DISPLAY_DURATION_SEC lives here (not in the core
      # Helpers module) so this submodule loads standalone; the core module
      # re-exports it as an alias.
      module FormattingHelpers
        # Durations above a few years are treated as corrupt values; chain totals
        # legitimately exceed a day, so the guard must not clamp at 24 hours.
        MAX_DISPLAY_DURATION_SEC = 10 * 365 * 24 * 60 * 60
        def h(text)
          Rack::Utils.escape_html(text.to_s)
        end

        def status_badge_class(status)
          case status.to_s
          when "ok" then "badge-ok"
          when "error", "invalid_output" then "badge-error"
          when "timeout", "aborted", "interrupted" then "badge-timeout"
          when "skipped_locked", "skipped_by_handoff", "skipped", "incomplete" then "badge-locked"
          else "badge-neutral"
          end
        end

        def status_label(status)
          key = "status.#{status}"
          translated = t(key)
          translated == key ? status.to_s : translated
        end

        def source_type_label(source_type)
          key = "source_type.#{source_type}"
          translated = t(key)
          translated == key ? source_type.to_s : translated
        end

        def nav_active?(prefix)
          path = request.path_info
          return path == "/" if prefix == "/"

          path == prefix || path.start_with?("#{prefix}/")
        end

        def page_title
          base = "Klim · #{t("brand.subtitle")}"
          @page_title ? "#{@page_title} · #{base}" : base
        end

        def format_bytes(bytes)
          n = bytes.to_i
          if n < 1024
            "#{n} B"
          elsif n < 1024 * 1024
            format("%.1f KB", n / 1024.0)
          else
            format("%.1f MB", n / (1024.0 * 1024.0))
          end
        end

        # One compact duration format across dashboard, chains, runs and logs:
        # 12.4s for sub-minute values, "13m 31s" / "1h 5m 3s" / "1d 1h 3m" for
        # longer ones. Returns nil for missing or non-Numeric values (including
        # numeric strings, matching HistoryStore#valid_duration) so callers
        # show "—".
        def format_duration(seconds)
          return nil unless seconds.is_a?(Numeric)

          value = begin
            seconds.to_f
          rescue RangeError, TypeError
            nil
          end
          return nil unless value&.finite? && value >= 0
          return "0.0s" if value.zero?

          rounded = [value.round, MAX_DISPLAY_DURATION_SEC].min
          return format("%.1fs", value) if rounded < 60

          hours, remainder = rounded.divmod(3600)
          days, hours = hours.divmod(24)
          minutes, secs = remainder.divmod(60)
          parts = []
          parts << "#{days}d" if days.positive?
          parts << "#{hours}h" if hours.positive?
          parts << "#{minutes}m" if minutes.positive? || (days.zero? && hours.zero?)
          parts << "#{secs}s" if secs.positive? || parts.empty?
          parts.join(" ")
        end

        # Server-rendered absolute title for <time>, localized to the active UI
        # locale and carrying the same offset as the ISO value. Falls back to the
        # raw text when the timestamp cannot be parsed.
        def format_absolute_time(iso)
          raw = iso.to_s
          Time.iso8601(raw).strftime(t("ui.common.time_title_format"))
        rescue ArgumentError, TypeError
          raw
        end
      end
    end
  end
end
