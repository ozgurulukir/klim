# frozen_string_literal: true

require "yaml"

module AuditManager
  # Lightweight, dependency-free i18n with English ("en") as canonical default
  # and Turkish ("tr") as secondary locale.
  module I18n
    DEFAULT_LOCALE = "en"
    SUPPORTED_LOCALES = %w[en tr].freeze
    LOCALES_DIR = File.expand_path("../../locales", __dir__)

    module_function

    def normalize_locale(value)
      raw = value.to_s.strip.downcase
      return nil if raw.empty?

      primary = raw.split(/[-_.]/).first
      SUPPORTED_LOCALES.include?(primary) ? primary : nil
    end

    def detect_from_accept_language(header)
      return nil if header.to_s.strip.empty?

      header.to_s.split(",").each do |part|
        tag = part.split(";").first
        matched = normalize_locale(tag)
        return matched if matched
      end
      nil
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
      @translations ||= SUPPORTED_LOCALES.each_with_object({}) do |loc, map|
        path = File.join(LOCALES_DIR, "#{loc}.yml")
        map[loc] = File.file?(path) ? (YAML.safe_load(File.read(path)) || {}) : {}
      end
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
