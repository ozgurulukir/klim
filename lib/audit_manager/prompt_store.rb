# frozen_string_literal: true

require "json"
require "fileutils"
require "time"

module AuditManager
  # Manages reusable task prompts stored atomically in data/prompts.json.
  class PromptStore
    PROMPT_ID_REGEX = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

    def initialize(config)
      @config = config
      bootstrap!
    end

    def bootstrap!
      @config.ensure_directories!
      return if File.exist?(@config.prompts_file)

      with_lock do
        write_prompts!([]) unless File.exist?(@config.prompts_file)
      end
    end

    def all
      AtomicFile.load_records(@config.prompts_file, "prompts.json")
    end

    def find(prompt_id)
      all.find { |p| p["id"] == prompt_id }
    end

    def save(attrs, creating: false)
      prompt = normalize_and_validate(attrs)

      with_lock do
        prompts = all
        idx = prompts.index { |p| p["id"] == prompt["id"] }
        if creating && idx
          raise ValidationError, "Cannot create prompt '#{prompt["id"]}' because it already exists. To fix, choose a unique prompt ID."
        end

        if idx.nil?
          clash = prompts.find do |p|
            p["id"].is_a?(String) && p["id"].valid_encoding? && p["id"].casecmp?(prompt["id"])
          end
          if clash
            raise ValidationError, "Cannot save prompt '#{prompt["id"]}' because it conflicts with existing prompt '#{clash["id"]}'. To fix, choose a different prompt ID."
          end
        end

        if idx
          prompts[idx] = prompt
        else
          prompts << prompt
        end

        write_prompts!(prompts)
      end

      prompt
    end

    def delete(prompt_id)
      validate_id!(prompt_id)

      with_lock do
        prompts = all
        removed = prompts.reject! { |p| p["id"] == prompt_id }
        return false unless removed

        write_prompts!(prompts)
        true
      end
    end

    private

    def normalize_and_validate(attrs)
      raw_id = attrs["id"]
      id = raw_id.is_a?(String) && raw_id.valid_encoding? ? raw_id.strip : raw_id.to_s
      validate_id!(id)

      title = attrs["title"].to_s.strip
      raise ValidationError, "Cannot save prompt because title is empty. To fix, enter a prompt title." if title.empty?

      content = attrs["content"].to_s.gsub("\r\n", "\n")
      raise ValidationError, "Cannot save prompt because content is empty. To fix, enter prompt instructions." if content.strip.empty?

      content += "\n" unless content.end_with?("\n")

      description = attrs["description"].to_s.strip

      {
        "id" => id,
        "title" => title,
        "description" => description,
        "content" => content,
        "updated_at" => Time.now.iso8601
      }
    end

    def validate_id!(prompt_id)
      return if prompt_id.is_a?(String) && prompt_id.valid_encoding? && prompt_id.match?(PROMPT_ID_REGEX)

      raise ValidationError, "Cannot use prompt ID '#{LogSanitizer.sanitize_message(prompt_id)}' because it contains invalid characters. To fix, use only letters, digits, '-' or '_'."
    end

    def write_prompts!(prompts)
      @config.ensure_directories!
      AtomicFile.write_json(@config.prompts_file, prompts)
    end

    def with_lock(&)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "_prompts_store.lock"), &)
    end
  end
end
