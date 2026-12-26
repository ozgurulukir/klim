# frozen_string_literal: true

require_relative "../text_normalizer"

module AuditManager
  class Scheduler
    # Minimal unified line diff (LCS) with 3 lines of context, no external gem.
    module UnifiedDiff
      DIFF_MAX_CELLS = 250_000
      DIFF_MAX_LINES = 200

      class << self
        # Returns [] when the two texts are identical. truncated_note is an
        # optional %{shown}/%{total} template for the truncation line; the
        # English default applies when it is nil.
        def unified_diff(old_text, new_text, context: 3, truncated_note: nil)
          old_lines = normalize_diff_lines(old_text)
          new_lines = normalize_diff_lines(new_text)
          return [] if old_lines == new_lines

          ops =
            if old_lines.size * new_lines.size > DIFF_MAX_CELLS
              old_lines.map { |line| [:delete, line] } + new_lines.map { |line| [:add, line] }
            else
              lcs_ops(old_lines, new_lines)
            end

          build_unified_hunks(ops, context: context, truncated_note: truncated_note)
        end

        def normalize_diff_lines(text)
          TextNormalizer.to_utf8(text).gsub("\r\n", "\n").gsub("\r", "\n").split("\n", -1).tap do |lines|
            lines.pop if lines.last == ""
          end
        end

        def lcs_ops(old_lines, new_lines)
          m = old_lines.size
          n = new_lines.size
          dp = Array.new(m + 1) { Array.new(n + 1, 0) }
          m.downto(1) do |i|
            n.downto(1) do |j|
              dp[i - 1][j - 1] = old_lines[i - 1] == new_lines[j - 1] ? dp[i][j] + 1 : [dp[i][j - 1], dp[i - 1][j]].max
            end
          end

          ops = []
          i = 0
          j = 0
          while i < m && j < n
            if old_lines[i] == new_lines[j]
              ops << [:equal, old_lines[i]]
              i += 1
              j += 1
            elsif dp[i + 1][j] >= dp[i][j + 1]
              ops << [:delete, old_lines[i]]
              i += 1
            else
              ops << [:add, new_lines[j]]
              j += 1
            end
          end
          ops.concat(old_lines[i..].map { |line| [:delete, line] }) if i < m
          ops.concat(new_lines[j..].map { |line| [:add, line] }) if j < n
          ops
        end

        def build_unified_hunks(ops, context:, truncated_note: nil)
          ranges = []
          ops.each_index do |idx|
            next unless ops[idx][0] != :equal

            from = [idx - context, 0].max
            to = [idx + context, ops.size - 1].min
            if ranges.empty? || from > ranges.last[1] + 1
              ranges << [from, to]
            else
              ranges.last[1] = to
            end
          end
          return [] if ranges.empty?

          total_lines = 2 + ranges.sum { |from, to| 1 + (to - from + 1) }
          truncated = total_lines > DIFF_MAX_LINES
          shown = truncated ? DIFF_MAX_LINES - 1 : total_lines

          old_before = [0]
          new_before = [0]
          ops.each do |entry|
            op = entry[0]
            old_before << (old_before.last + (op == :add ? 0 : 1))
            new_before << (new_before.last + (op == :delete ? 0 : 1))
          end

          prefixes = { equal: " ", delete: "-", add: "+" }
          lines = ["--- current", "+++ preview"]
          ranges.each do |from, to|
            break if lines.size >= shown

            old_count = old_before[to + 1] - old_before[from]
            new_count = new_before[to + 1] - new_before[from]
            # Unified-diff headers name the line before an empty range, so a
            # zero count keeps the 0-based position instead of adding one.
            old_start = old_count.zero? ? old_before[from] : old_before[from] + 1
            new_start = new_count.zero? ? new_before[from] : new_before[from] + 1
            lines << "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@"
            (from..to).each do |idx|
              break if lines.size >= shown

              entry = ops[idx]
              lines << "#{prefixes[entry[0]]}#{entry[1]}"
            end
          end
          return lines unless truncated

          template = truncated_note || "... diff truncated (showing %{shown} of %{total} lines) ..."
          values = { "shown" => shown.to_s, "total" => total_lines.to_s }
          note = template.gsub(/%\{(\w+)\}/) { |match| values.fetch(match[2...-1], match) }
          lines + [note]
        end

        private :lcs_ops, :build_unified_hunks
      end
    end
  end
end
