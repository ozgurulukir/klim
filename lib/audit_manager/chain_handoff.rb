# frozen_string_literal: true

require "json"
require_relative "config"
require_relative "text_normalizer"

module AuditManager
  # Extracts and formats structured `klim-handoff` JSON envelopes for linear chains.
  module ChainHandoff
    MAX_INLINE_BYTES = 4096
    MIN_INLINE_JSON_BYTES = 256
    DEFAULT_SEVERITY = "info"
    MAX_DATA_KEYS = 64
    MAX_DATA_DEPTH = 8
    MAX_BLOCKER_BYTES = 300
    MAX_STRING_VALUE_BYTES = 4096
    MAX_HANDOFF_KEY_BYTES = 128
    MAX_HANDOFF_KEYS = 32
    PROSE_SHRINK_CAPS = [400, 200, 100, 40, 0].freeze

    module_function

    # Expands {{token.name}} placeholders against token_values. Unknown tokens
    # stay literal so existing prompts are unaffected. Block-form gsub keeps
    # backslashes in replacement values literal (no regex backreference parsing).
    def expand_tokens(text, token_values)
      values = token_values.is_a?(Hash) ? token_values : {}
      TextNormalizer.to_utf8(text.to_s).gsub(/\{\{([a-zA-Z0-9_.-]+)\}\}/) do |match|
        key = Regexp.last_match(1)
        values.key?(key) ? TextNormalizer.to_utf8(values[key].to_s) : match
      end
    end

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
    # `expected_keys` / `expected_data_keys` enforce required keys on strict chains.
    def extract(text, max_data_bytes: Config::DEFAULT_HANDOFF_DATA_MAX_BYTES, expected_keys: nil, expected_data_keys: nil)
      expected_keys = validate_key_list!(expected_keys, label: "expected handoff keys")
      expected_data_keys = validate_key_list!(expected_data_keys, label: "expected handoff data keys")

      content = TextNormalizer.to_utf8(text.to_s)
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

      normalized = normalize(parsed, max_data_bytes: max_data_bytes)
      missing = missing_required_keys(parsed, normalized["data"], expected_keys, expected_data_keys)
      unless missing.empty?
        return {
          found: true,
          valid: false,
          data: nil,
          error: "Missing required handoff key(s): #{missing.join(", ")}.",
          raw: raw_json
        }
      end

      {
        found: true,
        valid: true,
        data: normalized,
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

    def normalize(hash, max_data_bytes: Config::DEFAULT_HANDOFF_DATA_MAX_BYTES)
      cont = hash.key?("continue") ? (hash["continue"] != false) : true
      severity = TextNormalizer.to_utf8(hash["severity"].to_s).strip
      severity = DEFAULT_SEVERITY if severity.empty?

      capped_data, data_truncated = cap_data(hash["data"].is_a?(Hash) ? hash["data"] : {}, max_data_bytes)

      {
        "continue" => cont,
        "severity" => severity,
        "summary" => TextNormalizer.to_utf8(hash["summary"].to_s).strip,
        "next_focus" => normalize_next_focus(hash["next_focus"]),
        "blocker" => byte_truncate(TextNormalizer.to_utf8(hash["blocker"].to_s).strip, MAX_BLOCKER_BYTES),
        "skip" => hash["skip"] == true,
        "data" => capped_data,
        "data_truncated" => data_truncated
      }
    end

    # Caps an untrusted handoff `data` hash in depth, key/string length, and
    # total serialized bytes. Returns [capped_hash, truncated_bool].
    def cap_data(data, max_bytes)
      limit = [max_bytes.to_i, 1].max
      sanitized, truncated = sanitize_data_value(data, 0)
      sanitized = {} unless sanitized.is_a?(Hash)

      result = {}
      sanitized.each do |key, value|
        candidate = result.merge(key => value)
        if JSON.generate(candidate).bytesize <= limit
          result = candidate
        else
          truncated = true
        end
      end
      [result, truncated]
    end

    def validate_key_list!(keys, label: "handoff keys")
      return nil if keys.nil?

      unless keys.is_a?(Array) && keys.all?(String)
        raise ValidationError, "Cannot validate #{label} because it must be an Array of non-empty Strings. To fix, supply string key names."
      end
      if keys.size > MAX_HANDOFF_KEYS
        raise ValidationError, "Cannot validate #{label} because it contains more than #{MAX_HANDOFF_KEYS} keys. To fix, use at most #{MAX_HANDOFF_KEYS} keys."
      end

      normalized = keys.map { |key| TextNormalizer.to_utf8(key).strip }
      if normalized.any?(&:empty?)
        raise ValidationError, "Cannot validate #{label} because a key is empty. To fix, remove blank key names."
      end
      if normalized.any? { |key| key.bytesize > MAX_HANDOFF_KEY_BYTES }
        raise ValidationError, "Cannot validate #{label} because a key exceeds #{MAX_HANDOFF_KEY_BYTES} bytes. To fix, shorten key names."
      end

      normalized.uniq
    end

    # Returns a valid JSON string whose bytesize is <= max_inline_bytes (clamped
    # to >= 256). Structural reduction replaces oversized `data` with a pointer
    # to the full handoff file and greedily re-adds data keys that still fit.
    def build_inline_handoff_json(handoff, max_inline_bytes, handoff_file: nil)
      limit = [max_inline_bytes.to_i, MIN_INLINE_JSON_BYTES].max
      source = handoff.is_a?(Hash) ? json_safe_value(handoff) : {}
      pretty = JSON.pretty_generate(source)
      return pretty if pretty.bytesize <= limit

      pointer = TextNormalizer.to_utf8(handoff_file).strip
      base = source.except("data")
      base["data"] = {}
      base["data_truncated"] = true
      base["full_handoff_file"] = pointer unless pointer.empty?

      base, best = shrink_to_fit(base, limit, pointer)
      data = source["data"].is_a?(Hash) ? source["data"] : {}
      data.each do |key, value|
        trial = base.merge("data" => base["data"].merge(key => value))
        serialized = serialize_inline_json(trial, limit)
        next unless serialized

        base = trial
        best = serialized
      end
      best || minimal_inline_json(limit, pointer)
    end

    def build_output_instructions(step_index:, total_steps:)
      is_last = step_index >= total_steps
      contract_rule =
        if is_last
          'Final step: "continue" is ignored here (continue: false is a no-op).'
        else
          "continue: false STOPS the chain and skips all remaining steps (skipped_by_handoff). " \
            'Never use it to mean "nothing to do" — put that in summary/next_focus/data and keep continue true. ' \
            'Set "skip": true if this step did no work (the chain continues).'
        end

      <<~CONTRACT
        ---
        Klim Chain Handoff Contract (Step #{step_index}/#{total_steps}):
        Write your normal human-readable Markdown report first, then append this exact fenced JSON block at the very end:
        ```json klim-handoff
        {
          "continue": true,
          "severity": "info|low|medium|high|critical",
          "summary": "1-2 sentence concise summary for the next step",
          "next_focus": ["specific item or file for the next step"],
          "blocker": "",
          "skip": false,
          "data": {}
        }
        ```
        #{contract_rule} "data" is capped at #{Config::DEFAULT_HANDOFF_DATA_MAX_BYTES} bytes by default (KLIM_HANDOFF_DATA_MAX_BYTES); "blocker" is a short string (<= #{MAX_BLOCKER_BYTES} bytes).
        Output raw, unescaped JSON inside the block (do not escape quotes with backslashes).
      CONTRACT
    end

    def build_previous_context(input_payload, prev_report_excerpt: nil, max_inline_bytes: MAX_INLINE_BYTES, handoff_file: nil)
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

      if input_payload["prev_handoff"].is_a?(Hash)
        json_str = build_inline_handoff_json(
          input_payload["prev_handoff"],
          max_inline_bytes,
          handoff_file: handoff_file || input_payload["prev_handoff_file"]
        )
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

    def truncate_bytes(str, limit)
      return str if str.bytesize <= limit

      "#{str.byteslice(0, limit).scrub("")}\n... [truncated at #{limit} bytes]"
    end

    def byte_truncate(str, limit)
      text = TextNormalizer.to_utf8(str.to_s)
      return text if text.bytesize <= limit
      return "" if limit <= 3

      "#{text.byteslice(0, limit - 3).scrub("")}..."
    end

    def normalize_next_focus(raw)
      case raw
      when Array then raw.map { |item| TextNormalizer.to_utf8(item.to_s).strip }.reject(&:empty?)
      when String
        text = TextNormalizer.to_utf8(raw).strip
        text.empty? ? [] : [text]
      else []
      end
    end

    def missing_required_keys(parsed, capped_data, expected_keys, expected_data_keys)
      missing = []
      missing.concat(expected_keys.select { |key| blank_handoff_value?(parsed[key]) }) if expected_keys
      if expected_data_keys
        data_missing = expected_data_keys.select { |key| blank_handoff_value?(capped_data[key]) }
        missing.concat(data_missing.map { |key| "data.#{key}" })
      end
      missing.uniq
    end

    def blank_handoff_value?(value)
      value.nil? || (value.is_a?(String) && value.strip.empty?) ||
        ((value.is_a?(Array) || value.is_a?(Hash)) && value.empty?)
    end

    def sanitize_data_value(value, depth)
      case value
      when String
        text = TextNormalizer.to_utf8(value)
        return [byte_truncate(text, MAX_STRING_VALUE_BYTES), true] if text.bytesize > MAX_STRING_VALUE_BYTES

        [text, false]
      when Numeric, true, false, nil
        [value, false]
      when Array
        return ["[truncated]", true] if depth >= MAX_DATA_DEPTH

        truncated = value.size > MAX_DATA_KEYS
        items = value.first(MAX_DATA_KEYS).map do |item|
          clean, was_truncated = sanitize_data_value(item, depth + 1)
          truncated ||= was_truncated
          clean
        end
        [items, truncated]
      when Hash
        return ["[truncated]", true] if depth >= MAX_DATA_DEPTH

        truncated = value.size > MAX_DATA_KEYS
        result = {}
        value.first(MAX_DATA_KEYS).each do |raw_key, raw_value|
          clean, was_truncated = sanitize_data_value(raw_value, depth + 1)
          truncated ||= was_truncated
          result[TextNormalizer.to_utf8(raw_key.to_s)] = clean
        end
        [result, truncated]
      else
        [TextNormalizer.to_utf8(value.to_s), false]
      end
    end

    def json_safe_value(value)
      case value
      when String then TextNormalizer.to_utf8(value)
      when Numeric, true, false, nil then value
      when Array then value.map { |item| json_safe_value(item) }
      when Hash then value.to_h { |key, item| [TextNormalizer.to_utf8(key.to_s), json_safe_value(item)] }
      else TextNormalizer.to_utf8(value.to_s)
      end
    end

    def serialize_inline_json(hash, limit)
      pretty = JSON.pretty_generate(hash)
      return pretty if pretty.bytesize <= limit

      compact = JSON.generate(hash)
      compact if compact.bytesize <= limit
    end

    def shrink_to_fit(base, limit, pointer)
      candidate = base
      PROSE_SHRINK_CAPS.each do |cap|
        candidate = shrink_prose(base, cap)
        serialized = serialize_inline_json(candidate, limit)
        return [candidate, serialized] if serialized
      end
      %w[next_focus blocker summary].each do |field|
        candidate = candidate.reject { |key, _| key == field }
        serialized = serialize_inline_json(candidate, limit)
        return [candidate, serialized] if serialized
      end
      minimal = minimal_inline_json(limit, pointer)
      return [candidate, minimal] if minimal

      candidate = candidate.except("full_handoff_file")
      serialized = serialize_inline_json(candidate, limit)
      return [candidate, serialized] if serialized

      [candidate, nil]
    end

    def shrink_prose(hash, cap)
      candidate = hash.dup
      %w[severity summary blocker].each do |field|
        candidate[field] = byte_truncate(candidate[field], cap) if candidate[field].is_a?(String)
      end
      if candidate["next_focus"].is_a?(Array)
        candidate["next_focus"] = candidate["next_focus"].map do |item|
          item.is_a?(String) ? byte_truncate(item, cap) : item
        end
      end
      candidate
    end

    def minimal_inline_json(limit, pointer)
      base = { "data" => {}, "data_truncated" => true }
      base["full_handoff_file"] = pointer unless pointer.empty?
      compact = JSON.generate(base)
      return compact if compact.bytesize <= limit

      JSON.generate({ "data" => {}, "data_truncated" => true })
    end
  end
end
