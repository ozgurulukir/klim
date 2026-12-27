# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "resource_id"
require_relative "text_normalizer"

module AuditManager
  # Manages reusable task prompts stored atomically in data/prompts.json.
  class PromptStore
    # Compatibility alias kept for external callers; ResourceId::PATTERN is
    # the single source of truth and no internal caller uses this constant.
    PROMPT_ID_REGEX = ResourceId::PATTERN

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
          clash = ResourceId.clash_for(prompts, prompt["id"])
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

    # Validation-only entry point so dry-run previews can reject the same
    # records a real save would, without writing anything.
    def validate(attrs)
      normalize_and_validate(attrs)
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
      attrs = TextNormalizer.normalize_value(attrs)
      id = ResourceId.normalize(attrs["id"])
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
      ResourceId.validate!(prompt_id, label: "prompt ID")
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
