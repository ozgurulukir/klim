# frozen_string_literal: true

module AuditManager
  class Scheduler
    # Single source of truth for five-field cron parsing and validation.
    # Invalid input is rejected rather than coerced to a default, so callers
    # can never install a schedule the operator did not intend.
    module CronParser
      # Numeric bounds for the five cron fields. Weekday keeps 7 as a valid
      # Sunday alias (0 and 7 both mean Sunday) so callers can normalize it.
      CRON_FIELD_LIMITS = [
        { name: "minute", min: 0, max: 59 },
        { name: "hour", min: 0, max: 23 },
        { name: "day-of-month", min: 1, max: 31 },
        { name: "month", min: 1, max: 12 },
        { name: "weekday", min: 0, max: 7 }
      ].freeze

      class << self
        def parse_cron(expr)
          parts = validate_cron_fields(expr.to_s.strip.split(/\s+/))
          { minute: parts[0], hour: parts[1], day: parts[2], month: parts[3], weekday: parts[4] }
        end

        def valid_cron_expr?(expr)
          parse_cron(expr)
          true
        rescue ValidationError, EncodingError, ArgumentError
          false
        end

        private

        # Single source of truth for cron field validation. Raises ValidationError
        # with a specific reason; callers decide whether to skip, warn or fall
        # back. Rejects non-five-field input, alphabetic junk (including L and ?),
        # descending ranges and out-of-bounds numbers instead of silently
        # substituting defaults.
        def validate_cron_fields(parts)
          unless parts.size == 5
            raise ValidationError, "cron_expr must have exactly five fields (minute hour day month weekday); got #{parts.size}."
          end

          parts.each_with_index do |field, index|
            unless field.match?(%r{\A[\d*/,-]+\z})
              raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has invalid characters; " \
                                     "only digits, '*', '/', ',' and '-' are allowed (values like 'L' or '?' are not supported)."
            end
            field.split(",", -1).each do |segment|
              # A complete grammar check precedes the numeric checks: otherwise
              # malformed shapes like "1-", "-1", "**/2" or an empty list item
              # ("1,,2") reach the token splitters and either crash or are wrongly
              # accepted and written verbatim into a crontab that cron rejects.
              unless segment.match?(%r{\A(?:\*|\d+(?:-\d+)?)(?:/\d+)?\z})
                raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has invalid segment '#{segment}'; " \
                                       "expected '*', a number, a number range or an ascending range, optionally with a '/step' (for example '1-5/2')."
              end
              main = segment.split("/", 2).first
              main.split("-").each_cons(2) do |start, finish|
                if start.to_i > finish.to_i
                  raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has a descending range #{start}-#{finish}; ranges must be ascending."
                end
              end
            end
            validate_cron_field_bounds(field, index, CRON_FIELD_LIMITS[index])
          end

          parts
        end

        # Checks every numeric token in a field against its allowed range: plain
        # values, comma-list items, range endpoints and step divisors. A step of
        # zero or larger than the field maximum is rejected so no renderer ever
        # receives an impossible schedule.
        def validate_cron_field_bounds(field, index, limit)
          field.split(",", -1).each do |segment|
            main, step = segment.split("/", 2)
            # validate_cron_fields checks the grammar first; use to_s so a
            # malformed segment can never raise NoMethodError here.
            if step && !(step.match?(/\A\d+\z/) && step.to_i.between?(1, limit[:max]))
              raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has step '#{step}' outside allowed range 1-#{limit[:max]} for #{limit[:name]}."
            end

            main.to_s.split("-").each do |token|
              next unless token.match?(/\A\d+\z/)

              value = token.to_i
              next if value.between?(limit[:min], limit[:max])

              raise ValidationError, "cron_expr field #{index + 1} ('#{field}') has value #{token} outside allowed range #{limit[:min]}-#{limit[:max]} for #{limit[:name]}."
            end
          end
        end
      end
    end
  end
end
