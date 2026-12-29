# frozen_string_literal: true

require "json"
require_relative "text_normalizer"

module AuditManager
  # Extracts and formats structured `klim-handoff` JSON envelopes for linear chains.
  module ChainHandoff
    MAX_INLINE_BYTES = 4096
    DEFAULT_SEVERITY = "info"

    module_function

    # Linear-time (O(n)) scanner for the last fenced ```json [tag] ... ``` block.
    # Tracks line-start state and the next newline monotonically so backtick-heavy
    # lines never trigger repeated forward/backward scans.
    def extract_last_fenced_json(content, required_tag: nil)
      str = AuditManager::TextNormalizer.to_utf8(content.to_s)
      tag_down = required_tag.to_s.strip.downcase
      pos = 0
      scanned_up_to = 0
      blank_prefix = true
      nl_idx = str.index("\n", 0)
      last_block = nil

      while (open_idx = str.index("```", pos))
        # Each character belongs to exactly one segment, so updating the
        # line-start state here is O(n) across the entire scan.
        segment = str[scanned_up_to...open_idx]
        if (nl = segment.rindex("\n"))
          blank_prefix = true
          segment = segment[(nl + 1)..] || ""
        end
        blank_prefix &&= segment.match?(/\A[ \t]*\z/)
        scanned_up_to = open_idx

        nl_idx = str.index("\n", open_idx + 3) if nl_idx.nil? || nl_idx < open_idx + 3
        break unless nl_idx

        if blank_prefix
          header = str[(open_idx + 3)...nl_idx].chomp("\r").strip
          tokens = header.split

          if tokens[0]&.downcase == "json" && (tag_down.empty? || tokens[1]&.downcase == tag_down)
            close_idx = line_start_fence_index(str, nl_idx + 1)
            break unless close_idx

            last_block = str[(nl_idx + 1)...close_idx].strip
            pos = close_idx + 3
            next
          end
        end

        pos = open_idx + 3
      end

      last_block
    end

    # Finds the closing fence on its own line at or after `from_idx`, so inline
    # triple backticks inside JSON strings cannot truncate the block.
    def line_start_fence_index(str, from_idx)
      match = str.match(/(?:\A|\n)[ \t]*```/, from_idx - 1)
      match && (match.end(0) - 3)
    end

    # Parse a fenced `json klim-handoff` block from a Markdown report (or a raw JSON object).
    # Returns { found:, valid:, data:, error:, raw: }.
    def extract(text)
      content = AuditManager::TextNormalizer.to_utf8(text.to_s)
      fenced = extract_last_fenced_json(content, required_tag: "klim-handoff")

      raw_json =
        if fenced
          fenced
        elsif raw_json_handoff?(content)
          content.strip
        end

      if raw_json.nil?
        return { found: false, valid: false, data: nil, error: nil, raw: nil }
      end

      parsed = parse_handoff_json(raw_json)
      unless parsed.is_a?(Hash)
        return {
          found: true,
          valid: false,
          data: nil,
          error: "klim-handoff payload must be a JSON object.",
          raw: raw_json
        }
      end

      {
        found: true,
        valid: true,
        data: normalize(parsed),
        error: nil,
        raw: raw_json
      }
    rescue JSON::ParserError, EncodingError => e
      {
        found: true,
        valid: false,
        data: nil,
        error: "Invalid JSON in klim-handoff block: #{e.message}",
        raw: raw_json
      }
    end

    # Some agents serialize the handoff envelope as a JSON string, escaping the
    # inner object quotes ({\"continue\": true}). Try exactly one layer of JSON
    # string decoding when the block opens with escaped object quotes, then fall
    # back to quote-only unescaping for blocks with raw literal newlines.
    # Anything else still fails loudly with a JSON::ParserError.
    def parse_handoff_json(raw_json)
      JSON.parse(raw_json)
    rescue JSON::ParserError
      stripped = raw_json.strip
      raise unless stripped.match?(/\A\{\s*\\"/)

      decode_escaped_handoff(stripped)
    end

    def decode_escaped_handoff(stripped)
      inner_json = JSON.parse("\"#{stripped}\"")
      JSON.parse(inner_json)
    rescue JSON::ParserError
      JSON.parse(stripped.gsub('\\"', '"'))
    end

    def normalize(hash)
      cont = hash.key?("continue") ? (hash["continue"] != false) : true
      severity = hash["severity"].to_s.strip
      severity = DEFAULT_SEVERITY if severity.empty?

      next_focus =
        case hash["next_focus"]
        when Array then hash["next_focus"].map(&:to_s).reject(&:empty?)
        when String then hash["next_focus"].strip.empty? ? [] : [hash["next_focus"].strip]
        else []
        end

      data = hash["data"].is_a?(Hash) ? hash["data"] : {}

      {
        "continue" => cont,
        "severity" => severity,
        "summary" => hash["summary"].to_s.strip,
        "next_focus" => next_focus,
        "data" => data
      }
    end

    def build_output_instructions(step_index:, total_steps:)
      is_last = step_index >= total_steps
      next_hint = is_last ? "Set \"continue\": false (final step)." : "Set \"continue\": false ONLY if no further steps are needed."

      <<~CONTRACT
        ---
        Klim Chain Handoff Contract (Step #{step_index}/#{total_steps}):
        Write your normal human-readable Markdown report first, then append this exact fenced JSON block at the very end:
        ```json klim-handoff
        {
          "continue": #{!is_last},
          "severity": "info|low|medium|high|critical",
          "summary": "1-2 sentence concise summary for the next step",
          "next_focus": ["specific item or file for the next step"],
          "data": {}
        }
        ```
        #{next_hint} Output raw, unescaped JSON inside the block (do not escape quotes with backslashes).
      CONTRACT
    end

    def build_previous_context(input_payload, prev_report_excerpt: nil, max_inline_bytes: MAX_INLINE_BYTES)
      return "" unless input_payload["prev_job_id"]

      lines = [
        "---",
        "Klim Chain Previous Step Input (Step #{input_payload["step_index"]}/#{input_payload["total_steps"]}):",
        "- Chain: #{input_payload["chain_id"]} (run: #{input_payload["chain_run_id"]})",
        "- Previous Job: #{input_payload["prev_job_id"]} (status: #{input_payload["prev_status"]})",
        "- Previous Report Path: #{input_payload["prev_report_file"] || "N/A"}"
      ]
      if input_payload["prev_worktree_branch"] && !input_payload["prev_worktree_branch"].to_s.strip.empty?
        lines << "- Previous Worktree Branch: #{input_payload["prev_worktree_branch"]} (inspect with: git show #{input_payload["prev_worktree_branch"]})"
      end

      if input_payload["prev_handoff_file"] && !input_payload["prev_handoff_file"].to_s.strip.empty?
        lines << "- Full Handoff File: #{input_payload["prev_handoff_file"]}"
      end

      if input_payload["prev_handoff"].is_a?(Hash)
        json_str = inline_handoff_json(input_payload["prev_handoff"], max_inline_bytes)
        lines << "- Structured Handoff JSON:"
        lines << "```json"
        lines << json_str
        lines << "```"
      elsif !prev_report_excerpt.to_s.strip.empty?
        lines << "- Previous Report Excerpt (fallback — no structured handoff block found):"
        lines << truncate_bytes(prev_report_excerpt.to_s.strip, max_inline_bytes)
      end

      lines.join("\n") + "\n"
    end

    def raw_json_handoff?(content)
      stripped = content.strip
      stripped.start_with?("{") && stripped.end_with?("}") &&
        (stripped.include?('"summary"') || stripped.include?('"continue"') || stripped.include?('"next_focus"'))
    end

    # Serialize a handoff envelope for inlining in the next step's prompt.
    # When the envelope is larger than the inline limit it is truncated
    # structurally - long strings are capped, long arrays keep their first
    # items, and a "truncated" flag is added - so the inlined block is always
    # valid JSON, never a half-serialized object cut mid-token. The complete
    # envelope stays in the handoff file named in the context lines.
    def inline_handoff_json(handoff, limit)
      json_str = JSON.pretty_generate(handoff)
      return json_str if json_str.bytesize <= limit

      string_limit = 1000
      array_limit = 20
      loop do
        truncated = truncate_value(handoff, string_limit: string_limit, array_limit: array_limit)
        truncated = truncated.merge("truncated" => true) if truncated.is_a?(Hash)
        json_str = JSON.pretty_generate(truncated)
        return json_str if json_str.bytesize <= limit
        break if string_limit <= 40 && array_limit <= 1

        string_limit = [string_limit / 2, 40].max
        array_limit = [array_limit / 2, 1].max
      end

      # Even a heavily capped envelope can exceed a very small limit (for
      # example many keys). Fall back to the fields the next step acts on.
      summary = handoff["summary"].to_s
      fallback = {
        "continue" => handoff.key?("continue") ? handoff["continue"] : true,
        "severity" => handoff["severity"].to_s.empty? ? DEFAULT_SEVERITY : handoff["severity"],
        "summary" => summary.bytesize > 200 ? "#{summary.byteslice(0, 200).scrub("")}... [truncated]" : summary,
        "next_focus" => [],
        "data" => {},
        "truncated" => true
      }
      json_str = JSON.pretty_generate(fallback)
      json_str.bytesize <= limit ? json_str : JSON.generate({ "truncated" => true })
    end

    def truncate_value(value, string_limit:, array_limit:)
      case value
      when String
        value.bytesize > string_limit ? "#{value.byteslice(0, string_limit).scrub("")}... [truncated]" : value
      when Array
        kept = value.first(array_limit).map { |item| truncate_value(item, string_limit: string_limit, array_limit: array_limit) }
        kept << "... [truncated]" if value.size > array_limit
        kept
      when Hash
        value.transform_values { |item| truncate_value(item, string_limit: string_limit, array_limit: array_limit) }
      else
        value
      end
    end

    def truncate_bytes(str, limit)
      return str if str.bytesize <= limit

      "#{str.byteslice(0, limit).scrub("")}\n... [truncated at #{limit} bytes]"
    end
  end
end
