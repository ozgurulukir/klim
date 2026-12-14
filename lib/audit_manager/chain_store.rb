# frozen_string_literal: true

require "json"
require "fileutils"
require "time"

module AuditManager
  # Persists linear chain definitions in <data_dir>/chains.json and reads chain run artifacts.
  class ChainStore
    CHAIN_ID_REGEX = /\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/
    ALLOWED_HANDOFF_MODES = %w[best_effort strict].freeze

    def initialize(config)
      @config = config
      @config.bootstrap!
      @job_store = JobStore.new(@config)
    end

    def all
      return [] unless File.exist?(@config.chains_file)

      JSON.parse(File.read(@config.chains_file)).map { |chain| hydrate_defaults(chain) }
    rescue JSON::ParserError
      []
    end

    def find(chain_id)
      all.find { |c| c["id"] == chain_id }
    end

    def enabled_chains
      all.select { |c| c["enabled"] == true }
    end

    def save(attrs, creating: false)
      chain = normalize_and_validate(attrs)

      with_lock do
        chains = all
        idx = chains.index { |c| c["id"] == chain["id"] }
        if creating && idx
          raise ValidationError, "Cannot create chain '#{chain["id"]}' because it already exists. To fix, choose a unique chain ID."
        end

        now = Time.now.utc.iso8601
        if idx
          chain["created_at"] = chains[idx]["created_at"] || now
          chain["updated_at"] = now
          chains[idx] = chain
        else
          chain["created_at"] = now
          chain["updated_at"] = now
          chains << chain
        end

        write_chains!(chains)
      end

      chain
    end

    def delete(chain_id)
      validate_chain_id!(chain_id)

      with_lock do
        chains = all
        return false unless chains.any? { |c| c["id"] == chain_id }

        chains.reject! { |c| c["id"] == chain_id }
        write_chains!(chains)
        true
      end
    end

    def toggle_enabled!(chain_id)
      validate_chain_id!(chain_id)

      with_lock do
        chains = all
        chain = chains.find { |c| c["id"] == chain_id }
        return nil unless chain

        chain["enabled"] = !chain["enabled"]
        chain["updated_at"] = Time.now.utc.iso8601
        write_chains!(chains)
        chain
      end
    end

    def chain_dir(chain_id)
      validate_chain_id!(chain_id)
      File.join(@config.chains_dir, chain_id)
    end

    def runs_dir(chain_id)
      File.join(chain_dir(chain_id), "runs")
    end

    def latest_run(chain_id)
      latest_file = File.join(chain_dir(chain_id), "latest.json")
      return nil unless File.file?(latest_file)

      pointer = JSON.parse(File.read(latest_file))
      read_run(chain_id, pointer["chain_run_id"])
    rescue JSON::ParserError, ValidationError
      nil
    end

    def list_runs(chain_id, limit: 20)
      dir = runs_dir(chain_id)
      return [] unless Dir.exist?(dir)

      manifests = Dir.children(dir).sort.reverse.first(limit).filter_map do |run_id|
        read_run(chain_id, run_id)
      end
      manifests.sort_by { |m| m["started_at"].to_s }.reverse
    rescue ValidationError
      []
    end

    def read_run(chain_id, chain_run_id)
      validate_chain_id!(chain_id)
      return nil unless chain_run_id.to_s.match?(CHAIN_ID_REGEX)

      manifest_path = File.join(runs_dir(chain_id), chain_run_id, "manifest.json")
      return nil unless File.file?(manifest_path)

      JSON.parse(File.read(manifest_path))
    rescue JSON::ParserError
      nil
    end

    private

    def normalize_and_validate(attrs)
      id = attrs["id"].to_s.strip
      validate_chain_id!(id)

      name = attrs["name"].to_s.strip
      raise ValidationError, "Cannot save chain because name is empty. To fix, enter a chain name." if name.empty?

      steps = parse_steps(attrs["steps"])
      if steps.empty?
        raise ValidationError, "Cannot save chain because steps are empty. To fix, select at least one existing job."
      end

      missing = steps.reject { |job_id| @job_store.find(job_id) }.uniq
      unless missing.empty?
        raise ValidationError, "Cannot save chain because job(s) do not exist: #{missing.join(", ")}. To fix, create those jobs first."
      end

      handoff_mode = attrs["handoff_mode"].to_s.strip
      handoff_mode = "best_effort" if handoff_mode.empty?
      unless ALLOWED_HANDOFF_MODES.include?(handoff_mode)
        raise ValidationError, "Cannot save chain because handoff_mode '#{handoff_mode}' is invalid. To fix, choose 'best_effort' or 'strict'."
      end

      {
        "id" => id,
        "name" => name,
        "description" => attrs["description"].to_s.strip,
        "enabled" => truthy?(attrs.key?("enabled") ? attrs["enabled"] : true),
        "steps" => steps,
        "cron_expr" => attrs["cron_expr"].to_s.strip,
        "stop_on_error" => truthy?(attrs.key?("stop_on_error") ? attrs["stop_on_error"] : true),
        "handoff_mode" => handoff_mode
      }
    end

    def parse_steps(raw)
      list =
        case raw
        when Array then raw
        when String then raw.split(/[\s,]+/)
        else []
        end
      list.map { |s| s.to_s.strip }.reject(&:empty?)
    end

    def hydrate_defaults(chain)
      hydrated = chain.dup
      hydrated["description"] ||= ""
      hydrated["steps"] = Array(hydrated["steps"]).map(&:to_s).reject(&:empty?)
      hydrated["cron_expr"] = hydrated["cron_expr"].to_s.strip
      hydrated["stop_on_error"] = true if hydrated["stop_on_error"].nil?
      hydrated["handoff_mode"] = "best_effort" unless ALLOWED_HANDOFF_MODES.include?(hydrated["handoff_mode"])
      hydrated["enabled"] = true if hydrated["enabled"].nil?
      hydrated
    end

    def validate_chain_id!(chain_id)
      return if chain_id.to_s.match?(CHAIN_ID_REGEX)

      raise ValidationError, "Cannot use chain_id '#{chain_id}'. To fix, use 1-64 characters matching [a-zA-Z0-9_-]."
    end

    def truthy?(val)
      return true if val == true
      return false if val == false || val.nil?

      %w[1 true on yes].include?(val.to_s.strip.downcase)
    end

    def write_chains!(chains)
      @config.ensure_directories!
      tmp_path = "#{@config.chains_file}.tmp.#{Process.pid}.#{Thread.current.object_id}"
      File.write(tmp_path, JSON.pretty_generate(chains) + "\n")
      File.rename(tmp_path, @config.chains_file)
    end

    def with_lock(&block)
      @config.ensure_directories!
      lock_path = File.join(@config.locks_dir, "chains.json.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
        f.flock(File::LOCK_EX)
        block.call
      ensure
        f.flock(File::LOCK_UN)
      end
    end
  end
end
