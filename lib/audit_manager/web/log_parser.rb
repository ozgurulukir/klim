# frozen_string_literal: true

require "json"

module AuditManager
  module Web
    # Parses dashboard log lines (JSON records, chain summary/step lines,
    # plain text) into structured entries and validates report paths
    # against the allowed roots. Extracted from Dashboard routes so the
    # parsing and path-safety rules can be tested without HTTP routing.
    module LogParser
      module_function

      def parse_log_entries(log, report_store = nil, allowed_roots = nil)
        lines = Array(log[:lines])
        return [] if lines.empty?

        store, roots = default_report_context(report_store, allowed_roots)
        offset = [log[:total_lines].to_i - lines.size, 0].max
        entries = []
        lines.each_with_index do |line, idx|
          trimmed = line.to_s.strip
          next if trimmed.empty?

          entries << build_log_entry(trimmed, line, offset + idx + 1, report_store: store, allowed_roots: roots)
        end
        entries.reverse
      end

      CHAIN_SUMMARY_LOG_REGEX = /\AChain\s+(\S+)\s+run=(\S+)\s+status=(\S+)\s+duration=([0-9.]+)s\z/
      CHAIN_STEP_LOG_REGEX = /\A\[(\d+)\]\s+(\S+)\s+status=(\S+)\s+duration=([0-9.]+)s\s+handoff=(\S+)(?:\s+report=(.+))?\z/

      def build_log_entry(trimmed, raw_line, line_number, report_store: nil, allowed_roots: nil)
        if trimmed.start_with?("{") && trimmed.end_with?("}")
          parsed = JSON.parse(trimmed)
          return build_json_entry(parsed, raw_line, line_number, report_store: report_store, allowed_roots: allowed_roots) if parsed.is_a?(Hash)
        end

        chain_entry = build_chain_log_entry(trimmed, raw_line, line_number, report_store: report_store, allowed_roots: allowed_roots)
        return chain_entry if chain_entry

        build_text_entry(raw_line, line_number)
      rescue JSON::ParserError
        build_text_entry(raw_line, line_number)
      end

      def build_json_entry(parsed, raw_line, line_number, report_store: nil, allowed_roots: nil)
        report_file = parsed["report_file"].to_s
        {
          kind: :json,
          line_number: line_number,
          status: parsed["status"]&.to_s,
          timestamp: parsed["timestamp"]&.to_s,
          title: (parsed["job_name"] || parsed["job_id"] || parsed["chain_name"] || parsed["chain_id"] || parsed["event"] || "JSON").to_s,
          subtitle: (parsed["job_id"] && parsed["job_name"] && parsed["job_id"] != parsed["job_name"] ? parsed["job_id"] : parsed["chain_id"])&.to_s,
          agent: parsed["agent_type"]&.to_s,
          workspace_mode: parsed["workspace_mode"]&.to_s,
          # Untrusted JSON: duration_sec may be an object and exit_code a
          # boolean. Coerce so the view's to_f / to_i never blow up.
          duration_sec: coerce_numeric(parsed["duration_sec"]),
          exit_code: coerce_numeric(parsed["exit_code"]),
          repo_dir: parsed["repo_dir"]&.to_s,
          report_file: valid_report_path?(report_file, report_store: report_store, allowed_roots: allowed_roots) ? report_file : nil,
          error: parsed["error"]&.to_s,
          pretty_json: JSON.pretty_generate(parsed),
          raw: raw_line
        }
      end

      def build_chain_log_entry(trimmed, raw_line, line_number, report_store: nil, allowed_roots: nil)
        if (m = CHAIN_SUMMARY_LOG_REGEX.match(trimmed))
          payload = { "type" => "chain_run", "chain_id" => m[1], "run_id" => m[2], "status" => m[3], "duration_sec" => m[4].to_f }
          return {
            kind: :json,
            line_number: line_number,
            status: m[3],
            timestamp: nil,
            title: m[1],
            subtitle: m[2],
            agent: "chain",
            workspace_mode: nil,
            duration_sec: m[4].to_f,
            exit_code: nil,
            repo_dir: nil,
            report_file: nil,
            error: nil,
            pretty_json: JSON.pretty_generate(payload),
            raw: raw_line
          }
        end

        if (m = CHAIN_STEP_LOG_REGEX.match(trimmed))
          report_file = m[6].to_s.strip
          payload = {
            "type" => "chain_step",
            "step_index" => m[1].to_i,
            "job_id" => m[2],
            "status" => m[3],
            "duration_sec" => m[4].to_f,
            "handoff" => m[5],
            "report_file" => report_file.empty? ? nil : report_file
          }.compact
          return {
            kind: :json,
            line_number: line_number,
            status: m[3],
            timestamp: nil,
            title: "[#{m[1]}] #{m[2]}",
            subtitle: "handoff=#{m[5]}",
            agent: "chain step",
            workspace_mode: nil,
            duration_sec: m[4].to_f,
            exit_code: nil,
            repo_dir: nil,
            report_file: valid_report_path?(report_file, report_store: report_store, allowed_roots: allowed_roots) ? report_file : nil,
            error: nil,
            pretty_json: JSON.pretty_generate(payload),
            raw: raw_line
          }
        end

        nil
      end

      # Log payloads are untrusted JSON: duration_sec may be an object and
      # exit_code a boolean. Only real numerics survive, so views can call
      # to_f / to_i safely.
      def coerce_numeric(value)
        case value
        when Numeric then value
        when String
          # Keep integers integral so exit codes render as "127", not "127.0".
          value.match?(/\A-?\d+\z/) ? Integer(value, 10) : Float(value, exception: false)
        end
      end

      def default_report_context(report_store, allowed_roots)
        store = report_store || AuditManager::ReportStore.new(AuditManager::Config.new)
        roots = allowed_roots || store.allowed_roots
        [store, roots]
      end

      def valid_report_path?(report_file, report_store: nil, allowed_roots: nil)
        path = report_file.to_s
        return false if path.strip.empty? || !path.valid_encoding?
        return false unless path.end_with?(*ReportStore::ALLOWED_EXTENSIONS)

        store, roots = default_report_context(report_store, allowed_roots)
        reports_dir = store.resolve_report_dir({})
        candidate = File.absolute_path?(path) ? File.expand_path(path) : File.expand_path(path, reports_dir)
        candidate_roots = roots + [reports_dir]
        return false unless candidate_roots.any? { |root| store.inside_root?(candidate, root) }

        !store.resolve_safe_path(path, allowed_roots: roots).nil?
      rescue ArgumentError, EncodingError, SystemCallError
        # NUL bytes / over-long names raise ArgumentError, unreadable
        # directories raise SystemCallError: treat as "not a report".
        false
      end

      def build_text_entry(raw_line, line_number)
        level =
          if raw_line.match?(/\b(error|fatal|exception|failed|traceback)\b/i)
            "error"
          elsif raw_line.match?(/\b(warn|warning|timeout)\b/i)
            "warn"
          else
            "info"
          end
        {
          kind: :text,
          line_number: line_number,
          level: level,
          raw: raw_line
        }
      end
    end
  end
end
