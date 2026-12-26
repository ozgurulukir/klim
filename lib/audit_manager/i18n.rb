# frozen_string_literal: true

require "yaml"

module AuditManager
  # Lightweight, dependency-free i18n with English ("en") as canonical default
  # and Turkish ("tr") as secondary locale.
  module I18n
    DEFAULT_LOCALE = "en"
    SUPPORTED_LOCALES = %w[en tr].freeze
    INTL_LOCALES = { "en" => "en-US", "tr" => "tr-TR" }.freeze
    LOCALES_DIR = File.expand_path("../../locales", __dir__)

    module_function

    def normalize_locale(value)
      raw = value.to_s.strip.downcase
      return nil if raw.empty?

      primary = raw.split(/[-_.]/).first
      SUPPORTED_LOCALES.include?(primary) ? primary : nil
    end

    # BCP 47 tag for browser Intl APIs; the <html> bridge carries this so
    # client-side date formatting matches the server's active locale.
    def intl_locale(value = nil)
      INTL_LOCALES.fetch(normalize_locale(value) || locale, INTL_LOCALES[DEFAULT_LOCALE])
    end

    def detect_from_accept_language(header)
      return nil if header.to_s.strip.empty?

      ranked = []
      header.to_s.split(",").each_with_index do |part, index|
        tag, *params = part.split(";")
        locale = normalize_locale(tag)
        next unless locale

        quality = quality_value(params)
        next unless quality.positive?

        ranked << [quality, index, locale]
      end
      return nil if ranked.empty?

      ranked.min_by { |quality, index, _locale| [-quality, index] }.last
    end

    # RFC 9110 quality values: an absent q means 1.0 and q=0 is unacceptable.
    # Malformed or out-of-range values are treated as unacceptable.
    def quality_value(params)
      q_param = params.map(&:strip).find { |param| param.downcase.start_with?("q=") }
      return 1.0 unless q_param

      value = Float(q_param.split("=", 2).last.strip)
      return 0.0 unless value.finite? && value.between?(0.0, 1.0)

      value
    rescue ArgumentError, TypeError
      0.0
    end

    def locale
      Thread.current[:klim_locale] || normalize_locale(ENV["KLIM_LANG"]) || DEFAULT_LOCALE
    end

    def locale=(value)
      Thread.current[:klim_locale] = normalize_locale(value)
    end

    def with_locale(loc)
      previous = Thread.current[:klim_locale]
      Thread.current[:klim_locale] = normalize_locale(loc) || DEFAULT_LOCALE
      yield
    ensure
      Thread.current[:klim_locale] = previous
    end

    def translations
      @translations ||= SUPPORTED_LOCALES.to_h do |loc|
        [loc, load_locale(loc)]
      end
    end

    # JS bridge payload for server-rendered pages: only the active locale,
    # merged over the English fallback keys so client-side `t()` resolves
    # every key without embedding all locales in every response.
    def js_translations(locale = nil)
      target = normalize_locale(locale) || self.locale
      en_raw = dig_key(translations[DEFAULT_LOCALE], %w[ui js])
      active_raw = dig_key(translations[target], %w[ui js])
      en_js = en_raw.is_a?(Hash) ? en_raw : {}
      active_js = active_raw.is_a?(Hash) ? active_raw : {}
      merged = target == DEFAULT_LOCALE ? en_js.dup : en_js.merge(active_js)
      merged = merged.transform_values { |v| v.is_a?(String) ? v.dup : v }
      { target => merged }
    end

    def load_locale(loc)
      path = File.join(LOCALES_DIR, "#{loc}.yml")
      return {} unless File.file?(path)

      data = YAML.safe_load_file(path, aliases: true)
      data.is_a?(Hash) ? data : {}
    rescue Psych::Exception, SystemCallError
      {}
    end

    def reload!
      @translations = nil
      translations
    end

    def t(key, locale: nil, **vars)
      target = normalize_locale(locale) || self.locale
      parts = key.to_s.split(".")

      value = dig_key(translations[target], parts)
      value = dig_key(translations[DEFAULT_LOCALE], parts) if value.nil? && target != DEFAULT_LOCALE
      return key.to_s if value.nil?

      text = value.to_s
      return text if vars.empty?

      values = vars.transform_keys(&:to_s)

      # Single-pass replacement: gsub with a block keeps backslashes in
      # interpolated values literal (`%{name}` = `a\1b` must not become
      # `ab`) and prevents one variable's value from being re-substituted
      # as another variable's placeholder.
      text.gsub(/%\{(\w+)\}/) do |match|
        key = match[2...-1]
        values.key?(key) ? values[key].to_s : match
      end
    end

    def dig_key(hash, parts)
      return nil unless hash.is_a?(Hash)

      parts.reduce(hash) do |current, segment|
        return nil unless current.is_a?(Hash)

        current[segment]
      end
    end
  end
end
