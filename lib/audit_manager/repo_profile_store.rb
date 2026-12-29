# frozen_string_literal: true

require "json"
require_relative "atomic_file"
require_relative "log_sanitizer"
require_relative "text_normalizer"
require_relative "worktree_manager"

module AuditManager
  # Per-repository profile (<data_dir>/repos.json) supplying reusable values
  # for {{repo.*}} chain prompt tokens. Keyed by canonical repo path.
  class RepoProfileStore
    MAX_JSON_BYTES = AtomicFile::MAX_JSON_BYTES
    MAX_FIELD_BYTES = 4096
    MAX_ARRAY_ITEMS = 16
    MAX_ITEM_BYTES = 512
    MAX_PROFILE_BYTES = 16_384
    GH_SLUG_REGEX = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}
    STRING_FIELDS = %w[base_ref default_branch gh_slug test_isolation].freeze
    ARRAY_FIELDS = %w[gates invariants].freeze
    TOKEN_FIELDS = (ARRAY_FIELDS + STRING_FIELDS).freeze

    def initialize(config)
      @config = config
    end

    def all
      read_profiles.to_h do |path, profile|
        [canonicalize(path), hydrate_profile(profile, canonicalize(path))]
      end
    end

    def find(repo_dir)
      return nil if repo_dir.to_s.strip.empty?

      all[canonicalize(repo_dir)]
    end

    def save(attrs)
      attrs = TextNormalizer.normalize_value(attrs)
      unless attrs.is_a?(Hash)
        raise ValidationError, "Cannot save repo profile because attributes must be a Hash. To fix, supply a JSON object with repo_dir and profile fields."
      end

      repo_dir = attrs["repo_dir"] || attrs["path"]
      if repo_dir.to_s.strip.empty?
        raise ValidationError, "Cannot save repo profile because repo_dir is empty. To fix, supply the target repository directory."
      end

      key = canonicalize(repo_dir)
      profile = normalize_profile(attrs, key)
      with_lock do
        profiles = read_profiles
        profiles[key] = profile
        write_profiles!(profiles)
      end
      profile
    end

    def delete(repo_dir)
      return false if repo_dir.to_s.strip.empty?

      key = canonicalize(repo_dir)
      with_lock do
        profiles = read_profiles
        return false unless profiles.key?(key)

        profiles.delete(key)
        write_profiles!(profiles)
        true
      end
    end

    # Keys are bare token names without the {{ }} delimiters; empty profile
    # fields expand to "" so unknown/missing values never inject text.
    def token_values(repo_dir)
      profile = find(repo_dir) || {}
      TOKEN_FIELDS.to_h do |field|
        ["repo.#{field}", field_value_for_token(profile[field])]
      end
    end

    private

    def canonicalize(path)
      WorktreeManager.canonical_path(path.to_s)
    end

    def read_profiles
      return {} unless File.exist?(@config.repos_file)

      parsed = AtomicFile.read_utf8_json(@config.repos_file, max_bytes: MAX_JSON_BYTES)
      unless parsed.is_a?(Hash)
        raise ValidationError, "Cannot read #{@config.repos_file} because it is corrupt or exceeds #{MAX_JSON_BYTES} bytes. " \
                               "To fix, restore #{@config.repos_file} from a backup or remove it to start empty; Klim will not overwrite it."
      end
      parsed
    end

    def write_profiles!(profiles)
      @config.ensure_directories!
      AtomicFile.write_json(@config.repos_file, profiles)
    end

    def with_lock(&)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "repos.json.lock"), &)
    end

    def hydrate_profile(profile, key)
      source = profile.is_a?(Hash) ? profile : {}
      result = { "repo_dir" => key }
      STRING_FIELDS.each do |field|
        result[field] = source[field].is_a?(String) ? TextNormalizer.to_utf8(source[field]) : ""
      end
      ARRAY_FIELDS.each do |field|
        result[field] = source[field].is_a?(Array) ? source[field].map { |item| TextNormalizer.to_utf8(item.to_s) } : []
      end
      result
    end

    def normalize_profile(attrs, key)
      profile = { "repo_dir" => key }
      STRING_FIELDS.each { |field| profile[field] = normalize_string_field(attrs[field], field) }
      ARRAY_FIELDS.each { |field| profile[field] = normalize_array_field(attrs[field], field) }
      if JSON.generate(profile).bytesize > MAX_PROFILE_BYTES
        raise ValidationError, "Cannot save repo profile because it exceeds #{MAX_PROFILE_BYTES} bytes. To fix, shorten the profile fields and retry."
      end

      profile
    end

    def normalize_string_field(raw, field)
      return "" if raw.nil? || raw == ""

      unless raw.is_a?(String)
        raise ValidationError, "Cannot save repo profile because #{field} must be a String. To fix, supply plain UTF-8 text."
      end

      text = TextNormalizer.to_utf8(raw).strip
      if text.bytesize > MAX_FIELD_BYTES
        raise ValidationError, "Cannot save repo profile because #{field} exceeds #{MAX_FIELD_BYTES} bytes. To fix, shorten #{field}."
      end
      if field == "gh_slug" && !text.empty? && !text.match?(GH_SLUG_REGEX)
        raise ValidationError, "Cannot save repo profile because gh_slug '#{LogSanitizer.sanitize_message(text)}' is not in owner/repo format. To fix, use '<owner>/<repo>'."
      end

      text
    end

    def normalize_array_field(raw, field)
      return [] if raw.nil? || raw == "" || raw == []

      list =
        case raw
        when Array then raw
        when String then raw.split(/\r?\n/).map(&:strip).reject(&:empty?)
        else
          raise ValidationError, "Cannot save repo profile because #{field} must be an Array of Strings. To fix, supply a list of short strings."
        end
      if list.size > MAX_ARRAY_ITEMS
        raise ValidationError, "Cannot save repo profile because #{field} contains more than #{MAX_ARRAY_ITEMS} items. To fix, use at most #{MAX_ARRAY_ITEMS} items."
      end

      list.filter_map do |item|
        unless item.is_a?(String)
          raise ValidationError, "Cannot save repo profile because #{field} must contain only Strings. To fix, supply plain UTF-8 text items."
        end

        text = TextNormalizer.to_utf8(item).strip
        if text.bytesize > MAX_ITEM_BYTES
          raise ValidationError, "Cannot save repo profile because an item in #{field} exceeds #{MAX_ITEM_BYTES} bytes. To fix, shorten the item."
        end

        text.empty? ? nil : text
      end
    end

    def field_value_for_token(value)
      case value
      when Array then value.empty? ? "" : "- #{value.join("\n- ")}"
      when String then value
      else ""
      end
    end
  end
end
