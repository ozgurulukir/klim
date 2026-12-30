# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "atomic_file"
require_relative "chain_handoff"
require_relative "chain_linter"
require_relative "resource_id"
require_relative "text_normalizer"
require_relative "worktree_manager"

module AuditManager
  # Persists linear chain definitions in <data_dir>/chains.json and reads chain run artifacts.
  class ChainStore
    # Compatibility alias kept for external callers; ResourceId::PATTERN is
    # the single source of truth and no internal caller uses this constant.
    CHAIN_ID_REGEX = ResourceId::PATTERN
    ALLOWED_HANDOFF_MODES = %w[best_effort strict].freeze
    MAX_JSON_BYTES = AtomicFile::MAX_JSON_BYTES
    MAX_PROMPT_BLOCK_BYTES = 16_384

    def initialize(config)
      @config = config
      @job_store = JobStore.new(@config)
    end

    def all
      AtomicFile.load_records(@config.chains_file, "chains.json").map { |chain| hydrate_defaults(chain) }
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

        if idx.nil?
          clash = ResourceId.clash_for(chains, chain["id"])
          if clash
            raise ValidationError, "Cannot save chain '#{chain["id"]}' because it conflicts with existing chain '#{clash["id"]}' on case-insensitive filesystems. To fix, choose a different chain ID."
          end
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

    # Validation-only entry point so dry-run previews can reject the same
    # records a real save would, without writing anything.
    def validate(attrs)
      normalize_and_validate(attrs)
    end

    # Structural errors raise ValidationError as in #validate; semantic checks
    # return sanitized finding hashes for `klim chains validate` / `--strict`.
    def lint(attrs, check_refs: false)
      chain = normalize_and_validate(attrs)
      ChainLinter.new(@config, @job_store).lint(chain, check_refs: check_refs)
    end

    def delete(chain_id)
      validate_chain_id!(chain_id)

      # Chain runs hold locks/chains/<id>.lock for their whole execution and
      # recreate the run directory on each write. Take that same lock
      # non-blockingly first so we never delete artifacts under a live run,
      # then hold it while removing both the definition and its artifacts.
      result = with_chain_lock(chain_id, nonblocking: true) do
        with_lock do
          chains = all
          next false unless chains.any? { |c| c["id"] == chain_id }

          chains.reject! { |c| c["id"] == chain_id }
          write_chains!(chains)
          # Remove run artifacts so reusing the ID cannot expose stale runs.
          FileUtils.rm_rf(chain_dir(chain_id))
          true
        end
      end
      result.nil? ? :locked : result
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

    # Idempotently sets the enabled flag under the store lock so concurrent
    # enable/disable requests cannot flip each other's intended state.
    def set_enabled!(chain_id, enabled)
      validate_chain_id!(chain_id)

      with_lock do
        chains = all
        chain = chains.find { |c| c["id"] == chain_id }
        return nil unless chain

        chain["enabled"] = enabled ? true : false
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
      # Symlinks on latest.json are never followed, matching read_run's guard
      # on manifest.json and build_incomplete_run's containment check.
      return nil if File.symlink?(latest_file)
      return nil unless File.file?(latest_file)

      root = File.realpath(chain_dir(chain_id))
      return nil unless File.realpath(latest_file).start_with?("#{root}#{File::SEPARATOR}")

      pointer = read_utf8_json(latest_file)
      return nil unless pointer

      read_run(chain_id, pointer["chain_run_id"])
    rescue ValidationError, TypeError, NoMethodError, SystemCallError
      nil
    end

    def list_runs(chain_id, limit: 20)
      dir = runs_dir(chain_id)
      return [] unless Dir.exist?(dir)

      manifests = Dir.children(dir).sort.reverse.first(limit).filter_map do |run_id|
        read_run(chain_id, run_id)
      end
      manifests.sort_by { |m| m["started_at"].to_s }.reverse
    rescue ValidationError, Errno::ENOENT
      []
    end

    def read_run(chain_id, chain_run_id)
      validate_chain_id!(chain_id)
      run_id = chain_run_id.to_s
      return nil unless ResourceId.valid?(run_id)

      run_dir = File.join(runs_dir(chain_id), run_id)
      manifest_path = File.join(run_dir, "manifest.json")
      # Symlinks on the run dir or manifest are never followed, matching
      # build_incomplete_run's containment guard for interrupted runs.
      return nil if File.symlink?(run_dir) || File.symlink?(manifest_path)
      return build_incomplete_run(chain_id, run_id, run_dir) unless File.file?(manifest_path)

      root = File.realpath(runs_dir(chain_id))
      return nil unless File.realpath(manifest_path).start_with?("#{root}#{File::SEPARATOR}")

      read_utf8_json(manifest_path)
    rescue ValidationError, SystemCallError
      nil
    end

    private

    # A run directory with no manifest (hard crash, SIGKILL, or an interrupt
    # before persistence) must stay visible instead of silently disappearing
    # from `klim chains runs`. Its mtime gives an approximate start time for
    # ordering and for GC's retention window.
    def build_incomplete_run(chain_id, run_id, run_dir)
      return nil if File.symlink?(run_dir) || !File.directory?(run_dir)

      root = File.realpath(runs_dir(chain_id))
      return nil unless WorktreeManager.canonical_candidate(run_dir).start_with?("#{root}#{File::SEPARATOR}")

      {
        "chain_id" => chain_id,
        "chain_run_id" => run_id,
        "status" => "incomplete",
        "stop_reason" => "interrupted",
        "started_at" => File.mtime(run_dir).utc.iso8601,
        "finished_at" => nil,
        "duration_sec" => nil,
        "run_dir" => run_dir,
        "steps" => []
      }
    rescue SystemCallError
      nil
    end

    def read_utf8_json(path)
      AtomicFile.read_utf8_json(path, max_bytes: MAX_JSON_BYTES)
    end

    def normalize_and_validate(attrs)
      attrs = TextNormalizer.normalize_value(attrs)
      id = ResourceId.normalize(attrs["id"])
      validate_chain_id!(id)

      name = attrs["name"].to_s.strip
      raise ValidationError, "Cannot save chain because name is empty. To fix, enter a chain name." if name.empty?

      steps = parse_steps(attrs["steps"])
      if steps.empty?
        raise ValidationError, "Cannot save chain because steps are empty. To fix, select at least one existing job."
      end

      existing_ids = @job_store.all.to_set { |j| j["id"] }
      missing = steps.reject { |job_id| existing_ids.include?(job_id) }.uniq
      unless missing.empty?
        raise ValidationError, "Cannot save chain because job(s) do not exist: #{missing.join(", ")}. To fix, create those jobs first."
      end

      handoff_mode = attrs["handoff_mode"].to_s.strip
      handoff_mode = Config::DEFAULT_HANDOFF_MODE if handoff_mode.empty?
      unless ALLOWED_HANDOFF_MODES.include?(handoff_mode)
        raise ValidationError, "Cannot save chain because handoff_mode '#{handoff_mode}' is invalid. To fix, choose 'best_effort' or 'strict'."
      end

      handoff_keys = parse_key_list(attrs["handoff_keys"], "handoff_keys")
      handoff_data_keys = parse_key_list(attrs["handoff_data_keys"], "handoff_data_keys")
      prompt_preamble = parse_prompt_block(attrs["prompt_preamble"], "prompt_preamble")
      prompt_suffix = parse_prompt_block(attrs["prompt_suffix"], "prompt_suffix")
      max_duration_sec = parse_max_duration_sec(attrs["max_duration_sec"])

      cron_expr = attrs["cron_expr"].to_s.strip
      Scheduler.parse_cron(cron_expr) unless cron_expr.empty?

      {
        "id" => id,
        "name" => name,
        "description" => attrs["description"].to_s.strip,
        "enabled" => truthy?(attrs.key?("enabled") ? attrs["enabled"] : Config::DEFAULT_CHAIN_ENABLED),
        "steps" => steps,
        "cron_expr" => cron_expr,
        "stop_on_error" => truthy?(attrs.key?("stop_on_error") ? attrs["stop_on_error"] : Config::DEFAULT_CHAIN_STOP_ON_ERROR),
        "handoff_mode" => handoff_mode,
        "handoff_keys" => handoff_keys,
        "handoff_data_keys" => handoff_data_keys,
        "prompt_preamble" => prompt_preamble,
        "prompt_suffix" => prompt_suffix,
        "max_duration_sec" => max_duration_sec
      }
    end

    def parse_prompt_block(raw, label)
      return "" if raw.nil? || raw == ""

      unless raw.is_a?(String)
        raise ValidationError, "Cannot save chain because #{label} must be a String. To fix, supply plain UTF-8 text."
      end

      text = TextNormalizer.to_utf8(raw)
      if text.bytesize > MAX_PROMPT_BLOCK_BYTES
        raise ValidationError, "Cannot save chain because #{label} exceeds #{MAX_PROMPT_BLOCK_BYTES} bytes. To fix, shorten #{label} to at most #{MAX_PROMPT_BLOCK_BYTES} bytes."
      end

      text
    end

    def parse_max_duration_sec(raw)
      return Config::DEFAULT_CHAIN_MAX_DURATION_SEC if raw.nil? || raw == ""

      text =
        if raw.is_a?(Integer)
          raw.to_s
        elsif raw.is_a?(String)
          TextNormalizer.to_utf8(raw).strip
        end
      unless text&.match?(/\A[0-9]+\z/)
        raise ValidationError, "Cannot save chain because max_duration_sec '#{LogSanitizer.sanitize_message(raw.to_s)}' is not a non-negative whole number of seconds. To fix, enter 0 for unlimited or a whole number up to #{Config::MAX_CHAIN_DURATION_SEC}."
      end

      sec = text.to_i
      if sec > Config::MAX_CHAIN_DURATION_SEC
        raise ValidationError, "Cannot save chain because max_duration_sec #{sec} exceeds the maximum of #{Config::MAX_CHAIN_DURATION_SEC} seconds (7 days). To fix, choose a value between 0 and #{Config::MAX_CHAIN_DURATION_SEC}."
      end

      sec
    end

    # Hand-edited chains.json can carry malformed budgets; fall back to the
    # default instead of raising while listing chains or running a different one.
    def hydrate_max_duration_sec(raw)
      return Config::DEFAULT_CHAIN_MAX_DURATION_SEC if raw.nil? || raw == ""

      sec =
        if raw.is_a?(Integer)
          raw
        elsif raw.is_a?(String)
          Integer(TextNormalizer.to_utf8(raw).strip, 10, exception: false)
        end
      return Config::DEFAULT_CHAIN_MAX_DURATION_SEC unless sec&.between?(0, Config::MAX_CHAIN_DURATION_SEC)

      sec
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

    def parse_key_list(raw, label)
      list =
        case raw
        when Array then raw.map { |item| item.is_a?(String) ? item.strip : item }
        when String then raw.split(/[\s,]+/)
        when nil then []
        else
          raise ValidationError, "Cannot save chain because #{label} must be an Array or a comma/space-separated String. To fix, supply key names as a list."
        end
      ChainHandoff.validate_key_list!(list, label: label) || []
    end

    def hydrate_defaults(chain)
      hydrated = chain.is_a?(Hash) ? chain.dup : {}
      hydrated["description"] ||= ""
      hydrated["steps"] = Array(hydrated["steps"]).map(&:to_s).reject(&:empty?)
      hydrated["cron_expr"] = hydrated["cron_expr"].to_s.strip
      hydrated["stop_on_error"] = Config::DEFAULT_CHAIN_STOP_ON_ERROR if hydrated["stop_on_error"].nil?
      hydrated["handoff_mode"] = Config::DEFAULT_HANDOFF_MODE unless ALLOWED_HANDOFF_MODES.include?(hydrated["handoff_mode"])
      hydrated["handoff_keys"] = [] unless hydrated["handoff_keys"].is_a?(Array)
      hydrated["handoff_data_keys"] = [] unless hydrated["handoff_data_keys"].is_a?(Array)
      %w[prompt_preamble prompt_suffix].each do |field|
        text = hydrated[field].is_a?(String) ? TextNormalizer.to_utf8(hydrated[field]) : ""
        hydrated[field] = text.bytesize <= MAX_PROMPT_BLOCK_BYTES ? text : ""
      end
      hydrated["max_duration_sec"] = hydrate_max_duration_sec(hydrated["max_duration_sec"])
      hydrated["enabled"] = Config::DEFAULT_CHAIN_ENABLED if hydrated["enabled"].nil?
      hydrated
    end

    def validate_chain_id!(chain_id)
      ResourceId.validate!(chain_id, label: "chain ID")
    end

    def truthy?(val)
      return true if val == true
      return false if val == false || val.nil?

      %w[1 true on yes].include?(val.to_s.strip.downcase)
    end

    def write_chains!(chains)
      @config.ensure_directories!
      AtomicFile.write_json(@config.chains_file, chains)
    end

    def with_lock(&)
      @config.ensure_directories!
      AtomicFile.with_lock(File.join(@config.locks_dir, "chains.json.lock"), &)
    end

    # ChainRunner uses the same lock path. LOCK_EX | LOCK_NB lets delete
    # refuse immediately while a run is active instead of silently corrupting
    # the in-flight run directory. Returns nil when the lock is contended;
    # #delete translates that into :locked so callers can distinguish it from
    # a missing chain.
    def with_chain_lock(chain_id, nonblocking: false)
      @config.ensure_directories!
      path = File.join(@config.chain_locks_dir, "#{chain_id}.lock")
      result = nil
      claimed = AtomicFile.with_locked_open(path, blocking: !nonblocking) { result = yield }
      claimed ? result : nil
    end
  end
end
