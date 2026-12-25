# frozen_string_literal: true

require "json"
require "net/http"
require "time"
require "uri"

module AuditManager
  # Lightweight, cache-first update checker against RubyGems.org.
  # Passive reads are strictly local (0ms network cost); live checks use short
  # timeouts and fail gracefully when offline.
  class UpdateChecker
    RUBYGEMS_LATEST_URL = "https://rubygems.org/api/v1/versions/klim/latest.json"
    RELEASES_URL = "https://github.com/ozgurulukir/klim/releases"
    UPDATE_COMMAND = "gem update klim"
    DEFAULT_TTL_SEC = 86_400
    ASYNC_COOLDOWN_SEC = 600
    OPEN_TIMEOUT_SEC = 2
    READ_TIMEOUT_SEC = 3

    @refresh_mutex = Mutex.new
    @refreshing = false
    @last_async_attempt = nil

    class << self
      attr_reader :refresh_mutex
      attr_accessor :refreshing, :last_async_attempt

      def reset_async_state!
        @refresh_mutex.synchronize do
          @refreshing = false
          @last_async_attempt = nil
        end
      end
    end

    def initialize(config, current_version: AuditManager::VERSION, ttl_sec: DEFAULT_TTL_SEC, fetcher: nil,
                   spawner: ->(&blk) { Thread.new(&blk) })
      @config = config
      @current_version = current_version.to_s
      @ttl_sec = ttl_sec
      @fetcher = fetcher
      @spawner = spawner
    end

    def self.disabled?(env: ENV)
      %w[1 true yes on].include?(env["KLIM_NO_UPDATE_CHECK"].to_s.strip.downcase)
    end

    def disabled?
      self.class.disabled?
    end

    # Strictly local read of the cached check result (0ms, no network I/O).
    def cached_status(now: Time.now)
      return result(status: "disabled") if disabled?

      cache = read_cache
      return result(status: "unchecked", stale: true) unless cache

      latest = cache["latest_version"]
      available = self.class.newer_version?(latest, @current_version)
      upgraded_past_cache = self.class.newer_version?(@current_version, latest)
      result(
        status: available ? "update_available" : "up_to_date",
        latest_version: latest,
        checked_at: cache["checked_at"],
        stale: upgraded_past_cache || stale?(cache["checked_at"], now: now)
      )
    end

    # Uses fresh cache unless `force: true`. Falls back gracefully on network errors.
    def check!(force: false, now: Time.now)
      return result(status: "disabled") if disabled?

      unless force
        cached = cached_status(now: now)
        return cached if fresh_cached?(cached)
      end

      latest = fetch_latest_version
      unless latest && Gem::Version.correct?(latest)
        return error_result("Invalid or empty version response from RubyGems.", now: now)
      end

      checked_at = now.utc.iso8601
      write_cache(latest_version: latest, checked_at: checked_at)
      available = self.class.newer_version?(latest, @current_version)
      result(status: available ? "update_available" : "up_to_date", latest_version: latest, checked_at: checked_at)
    rescue StandardError => e
      error_result(LogSanitizer.sanitize_message(e.message), now: now)
    end

    # Triggers at most one non-blocking background refresh when cache is missing or stale.
    # Applies a monotonic cooldown so offline page loads do not repeatedly hit the network.
    def refresh_async_if_stale!(now: Time.now)
      return false if disabled?
      return false if fresh_cached?(cached_status(now: now))

      mono_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      should_spawn = false
      self.class.refresh_mutex.synchronize do
        last = self.class.last_async_attempt
        in_cooldown = last && (mono_now - last) < ASYNC_COOLDOWN_SEC
        unless self.class.refreshing || in_cooldown
          self.class.refreshing = true
          self.class.last_async_attempt = mono_now
          should_spawn = true
        end
      end
      return false unless should_spawn

      @spawner.call do
        check!(force: true)
      rescue StandardError
        nil
      ensure
        self.class.refresh_mutex.synchronize { self.class.refreshing = false }
      end
      true
    end

    def self.newer_version?(latest, current)
      return false unless Gem::Version.correct?(latest.to_s) && Gem::Version.correct?(current.to_s)

      Gem::Version.new(latest.to_s) > Gem::Version.new(current.to_s)
    end

    private

    def fresh_cached?(status_hash)
      %w[up_to_date update_available].include?(status_hash["status"]) && !status_hash["stale"]
    end

    def fetch_latest_version
      return @fetcher.call if @fetcher

      uri = URI.parse(RUBYGEMS_LATEST_URL)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = OPEN_TIMEOUT_SEC
      http.read_timeout = READ_TIMEOUT_SEC

      request = Net::HTTP::Get.new(uri.request_uri)
      request["Accept"] = "application/json"
      request["User-Agent"] = "klim/#{@current_version}"

      response = http.request(request)
      raise "RubyGems API returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      parsed = JSON.parse(response.body.to_s)
      version = parsed.is_a?(Hash) ? parsed["version"].to_s.strip : ""
      version.empty? ? nil : version
    end

    def read_cache
      path = @config.update_check_file
      return nil unless File.file?(path)

      parsed = JSON.parse(File.read(path))
      return nil unless parsed.is_a?(Hash)

      latest = parsed["latest_version"].to_s.strip
      checked_at = parsed["checked_at"].to_s.strip
      return nil unless Gem::Version.correct?(latest) && !checked_at.empty?

      { "latest_version" => latest, "checked_at" => checked_at }
    rescue StandardError
      nil
    end

    def write_cache(latest_version:, checked_at:)
      AtomicFile.write_json(@config.update_check_file, { "latest_version" => latest_version, "checked_at" => checked_at })
    rescue SystemCallError
      nil
    end

    def stale?(checked_at_str, now: Time.now)
      return true if checked_at_str.to_s.empty?

      age = now.to_f - Time.iso8601(checked_at_str).to_f
      return true if age.negative?

      age >= @ttl_sec
    rescue ArgumentError
      true
    end

    def result(status:, latest_version: nil, checked_at: nil, stale: false, error: nil)
      payload = {
        "status" => status,
        "current_version" => @current_version,
        "latest_version" => latest_version,
        "update_available" => status == "update_available" || (status == "error" && self.class.newer_version?(latest_version, @current_version)),
        "checked_at" => checked_at,
        "stale" => stale,
        "update_command" => UPDATE_COMMAND,
        "releases_url" => RELEASES_URL
      }
      payload["error"] = error unless error.nil?
      payload
    end

    def error_result(message, now: Time.now)
      cache = read_cache
      checked_at = cache&.dig("checked_at")
      result(
        status: "error",
        latest_version: cache&.dig("latest_version"),
        checked_at: checked_at,
        stale: stale?(checked_at, now: now),
        error: message
      )
    end
  end
end
