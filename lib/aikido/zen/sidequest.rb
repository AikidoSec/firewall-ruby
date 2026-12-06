# frozen_string_literal: true

require "ipaddr"
require "set"
require "timeout"
require "concurrent"

module Aikido::Zen
  class Sidequest
    MAX_RESPONSE_TIMEOUT_MS = 1_000
    MAX_BODY_SIZE_BYTES = 32 * 1024

    Snapshot = Struct.new(
      :updated_at, :enabled, :ips,
      :response_timeout_ms, :max_body_size_bytes, :max_inflight_requests,
      keyword_init: true
    )

    class Attempt
      attr_reader :settings

      def initialize(settings)
        @settings = settings
      end

      def call_backend_within_deadline(deadline)
        return if deadline.passed?

        completion = @http_completion = Concurrent::IVar.new
        # Keep the app's request context out of Sidequest HTTP calls.
        Thread.new do
          timeout = deadline.remaining
          response = Timeout.timeout(timeout) { yield timeout } if timeout.positive?
        rescue
          nil
        ensure
          completion.set(response)
        end
        completion.value(deadline.remaining)
      rescue ThreadError
        @http_completion = nil
        nil
      end

      def release_when_finished(&release)
        # Rack can fall through before a timed-out HTTP call finishes cleaning up.
        if @http_completion
          @http_completion.add_observer(&release)
        else
          release.call
        end
      end
    end

    def initialize
      @snapshot = nil
      @updates = Mutex.new
      @inflight = 0
      @inflight_lock = Mutex.new
    end

    def apply_config(data)
      return unless data

      snapshot = Snapshot.new(
        updated_at: data["updatedAt"],
        enabled: data["enabled"],
        ips: data["sidequestIPs"].to_set,
        response_timeout_ms: [data["responseTimeoutMs"], MAX_RESPONSE_TIMEOUT_MS].min,
        max_body_size_bytes: [data["maxBodySizeBytes"], MAX_BODY_SIZE_BYTES].min,
        max_inflight_requests: data["maxInflightRequests"]
      )

      @updates.synchronize do
        @snapshot = snapshot if @snapshot.nil? || snapshot.updated_at > @snapshot.updated_at
      end
    end

    def apply_ip_changes(data)
      @updates.synchronize do
        current = @snapshot
        return unless current && data["updatedAt"] > current.updated_at

        ips = (current.ips - data["removed"]) | data["added"]
        @snapshot = Snapshot.new(**current.to_h, updated_at: data["updatedAt"], ips: ips)
      end
    end

    def updated_at
      @snapshot&.updated_at
    end

    def config_if_newer(known_updated_at)
      snapshot = @snapshot
      return unless snapshot
      return if known_updated_at && snapshot.updated_at <= known_updated_at

      {
        "updatedAt" => snapshot.updated_at,
        "enabled" => snapshot.enabled,
        "sidequestIPs" => snapshot.ips.to_a,
        "responseTimeoutMs" => snapshot.response_timeout_ms,
        "maxBodySizeBytes" => snapshot.max_body_size_bytes,
        "maxInflightRequests" => snapshot.max_inflight_requests
      }
    end

    def sidequest_ip?(ip, settings = @snapshot)
      return false unless settings&.enabled

      settings.ips.include?(normalize_ip(ip))
    end

    def settings
      @snapshot
    end

    def within_inflight_limit(settings = @snapshot)
      return unless settings

      @inflight_lock.synchronize do
        return if @inflight >= settings.max_inflight_requests

        @inflight += 1
      end

      attempt = Attempt.new(settings)
      begin
        yield attempt
      ensure
        attempt.release_when_finished { @inflight_lock.synchronize { @inflight -= 1 } }
      end
    end

    private

    def normalize_ip(ip)
      address = IPAddr.new(ip)
      address = address.native if address.ipv4_mapped?
      address.to_s
    rescue IPAddr::Error
      nil
    end
  end
end
